import CryptoKit
import Foundation

struct Metrics: Decodable {
    struct Memory: Decodable {
        let usedBytes: UInt64
        let totalBytes: UInt64
        
        var percent: Double? {
            guard totalBytes > 0, usedBytes <= totalBytes else { return nil }
            return Double(usedBytes) / Double(totalBytes) * 100
    }
        
        var description: String? {
            guard percent != nil else { return nil }
            let gibibyte = 1_073_741_824.0
            let precision = FloatingPointFormatStyle<Double>.number.precision(.fractionLength(1))
            let used = (Double(usedBytes) / gibibyte).formatted(precision)
            let total = (Double(totalBytes) / gibibyte).formatted(precision)
            return "\(used) из \(total) гб занято)"
        }
}
        let computerName: String
        let captureAvailable: Bool?
        let cpuPercent: Double?
        let gpuPercent: Double?
        let memory: Memory?

        static func decode(_ data: Data) throws -> Metrics {
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            return try decoder.decode(Metrics.self, from: data)
        }
    }

    struct MonitorAddress: Hashable, Sendable {
        let host: String
        let port: Int

        init?(_ value: String) {
            let parts = value.trimmingCharacters(in: .whitespacesAndNewlines)
                .split(separator: ":", omittingEmptySubsequences: false)
            guard let address = parts.first, parts.count <= 2 else { return nil }
            let octets = address.split(separator: ".", omittingEmptySubsequences: false)
            let numbers = octets.compactMap(Self.parseNumber)
            guard octets.count == 4, numbers.count == 4,
                  numbers.allSatisfy({ (0...255).contains($0) }) else { return nil }

            switch (numbers[0], numbers[1]) {
            case (10, _), (127, _), (169, 254), (172, 16...31), (192, 168):
                break
            default:
                return nil
            }

            let port = parts.count == 1 ? 8765 : Self.parseNumber(parts[1])
            guard let port, (1...65535).contains(port) else { return nil }
            self.host = numbers.map(String.init).joined(separator: ".")
            self.port = port
        }

        var description: String {
            "\(host):\(port)"
        }

        func url(path: String) -> URL {
            URL(string: "http://\(description)\(path)")!
        }

        private static func parseNumber(_ component: Substring) -> Int? {
            guard !component.isEmpty,
                  component.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
            return Int(component)
        }
    }

    enum CaptureCommand: String, CaseIterable, Identifiable {
        case record, screenshot, replay

        var id: Self { self }
        var path: String { "/capture/\(rawValue)" }

        var title: String {
            switch self {
            case .record: "Запись"
            case .screenshot: "Снимок"
            case .replay: "Сохранить повтор"
            }
        }

        var symbol: String {
            switch self {
            case .record: "record.circle"
            case .screenshot: "camera"
            case .replay: "arrow.counterclockwise"
            }
        }

        var shortcut: String {
            switch self {
            case .record: "Alt+F9"
            case .screenshot: "Alt+F1"
            case .replay: "Alt+F10"
            }
        }

        var accessibilityHint: String {
            switch self {
            case .record: "Начать или остановить запись на ПК"
            case .screenshot: "Сделать снимок экрана ПК"
            case .replay: "Сохранить последние минуты из буфера NVIDIA"
            }
        }
    }

    struct CaptureCode: Equatable {
        let value: String

        init?(_ input: String) {
            let code = input.uppercased().filter { !$0.isWhitespace && $0 != "-" }
            guard code.count == 16, code.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return nil }
            value = code
        }

        var displayed: String {
            var groups: [String] = []
            var rest = value[...]
            while !rest.isEmpty {
                groups.append(String(rest.prefix(4)))
                rest = rest.dropFirst(4)
            }
            return groups.joined(separator: "-")
        }
    }

    enum CommandRequestError: String, Error, Decodable {
        case invalidSignature = "invalid_signature"
        case clockMismatch = "clock_mismatch"
        case alreadySent = "already_sent"
        case keysHeld = "keys_held"
        case inputFailed = "input_failed"
        case unsupported = "not_found"
        case unknown

        var message: String {
            switch self {
            case .invalidSignature: "Код захвата не подошёл. Возьмите новый код из окна программы на ПК."
            case .clockMismatch: "Проверьте, что на ПК и iPhone включена автоматическая установка времени."
            case .alreadySent: "ПК уже получил эту команду."
            case .keysHeld: "Отпустите на ПК Alt, Ctrl, Shift, Win и функциональную клавишу, затем попробуйте снова."
            case .inputFailed: "Windows не отправила сочетание. Запустите программу в открытом сеансе рабочего стола."
            case .unsupported: "Обновите программу «Монитор ПК» на Windows."
            case .unknown: "ПК вернул неожиданный ответ. Проверьте результат на ПК перед повтором."
            }
        }

        private struct Response: Decodable {
            let error: CommandRequestError
        }

        static func decode(_ data: Data) -> Self {
            (try? JSONDecoder().decode(Response.self, from: data).error) ?? .unknown
        }
    }

    enum MetricsRequestError: Error {
        case unavailable
        case unexpectedResponse
    }

    final class MetricsClient: NSObject, URLSessionTaskDelegate {
        private let session: URLSession

        override convenience init() {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 4
            configuration.timeoutIntervalForResource = 5
            configuration.urlCache = nil
            self.init(session: URLSession(configuration: configuration))
        }

        init(session: URLSession) {
            self.session = session
            super.init()
        }

        func fetch(from address: MonitorAddress) async throws -> Metrics {
            let (data, response) = try await session.data(from: address.url(path: "/metrics"), delegate: self)
            guard let response = response as? HTTPURLResponse else {
                throw MetricsRequestError.unexpectedResponse
            }
            if response.statusCode == 503 {
                throw MetricsRequestError.unavailable
            }
            guard response.statusCode == 200 else {
                throw MetricsRequestError.unexpectedResponse
            }
            return try Metrics.decode(data)
        }

        func send(_ command: CaptureCommand, to address: MonitorAddress, code: CaptureCode) async throws {
            var request = URLRequest(url: address.url(path: command.path))
            request.httpMethod = "POST"
            let timestamp = String(Int(Date().timeIntervalSince1970))
            let nonce = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            let message = Data("\(timestamp)\n\(nonce)\n\(command.path)".utf8)
            let signature = HMAC<SHA256>.authenticationCode(
                for: message, using: SymmetricKey(data: Data(code.value.utf8))
            )
            let hexSignature = signature.map { String(format: "%02x", Int($0)) }.joined()

            request.setValue(timestamp, forHTTPHeaderField: "X-PC-Monitor-Time")
            request.setValue(nonce, forHTTPHeaderField: "X-PC-Monitor-Nonce")
            request.setValue(hexSignature, forHTTPHeaderField: "X-PC-Monitor-Signature")

            let (data, response) = try await session.data(for: request, delegate: self)
            guard let response = response as? HTTPURLResponse else {
                throw CommandRequestError.unknown
            }
            if response.statusCode == 404 || response.statusCode == 501 {
                throw CommandRequestError.unsupported
            }
            guard response.statusCode == 204 else {
                throw CommandRequestError.decode(data)
            }
        }


    func urlSession(
            _ session: URLSession, task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
            completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }
