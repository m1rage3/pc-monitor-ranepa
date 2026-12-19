import Foundation
import SwiftUI
import Combine

@MainActor
final class MonitorModel: ObservableObject {
    enum Connection {
        case connecting, online, waitingForSample, offline, incompatible
    }

    struct CommandFeedback {
        let text: String
        let isError: Bool
    }

    static let historyLimit = 60

    @Published private(set) var connection: Connection = .connecting
    @Published private(set) var latest: Metrics?
    @Published private(set) var history: [Metrics] = []

    @Published private(set) var isSendingCommand = false
    @Published private(set) var commandFeedback: CommandFeedback?

    private var commandRevision = 0
    private let client: MetricsClient

    init(client: MetricsClient = MetricsClient()) {
        self.client = client
    }

    func poll(_ address: MonitorAddress) async {
        guard !Task.isCancelled else { return }
        reset(to: .connecting)
        let clock = ContinuousClock()
        while !Task.isCancelled {
            let nextPoll = clock.now + .seconds(1)
            do {
                let metrics = try await client.fetch(from: address)
                try Task.checkCancellation()
                latest = metrics
                history.append(metrics)
                if history.count > Self.historyLimit {
                    history.removeFirst()
                }
                connection = .online
            } catch {
                guard !Task.isCancelled else { return }
                switch error {
                case MetricsRequestError.unavailable:
                    reset(to: .waitingForSample)
                case MetricsRequestError.unexpectedResponse, is DecodingError:
                    reset(to: .incompatible)
                default:
                    reset(to: .offline)
                }
            }

            do {
                try await clock.sleep(until: nextPoll)
            } catch {
                return
            }
        }
    }

    func send(_ command: CaptureCommand, address: MonitorAddress, code: CaptureCode) async {
        guard !isSendingCommand,
              connection == .online,
              latest?.captureAvailable == true else { return }
        let revision = commandRevision
        isSendingCommand = true
        commandFeedback = nil
        defer { isSendingCommand = false }

        let feedback: CommandFeedback
        do {
            try await client.send(command, to: address, code: code)
            feedback = CommandFeedback(text: "На ПК отправлено \(command.shortcut)", isError: false)
        } catch let error as CommandRequestError {
            feedback = CommandFeedback(text: error.message, isError: true)
        } catch {
            feedback = CommandFeedback(text: "Нет ответа от ПК. Проверьте результат на компьютере.", isError: true)
        }
        if revision == commandRevision {
            commandFeedback = feedback
        }
    }

    func clearCommandFeedback() {
        commandRevision += 1
        commandFeedback = nil
    }

    func reset(to connection: Connection = .connecting) {
        self.connection = connection
        latest = nil
        history.removeAll()
    }
}
