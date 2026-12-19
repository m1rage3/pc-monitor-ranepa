import SwiftUI

struct DashboardView: View {
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("pcAddress") private var savedAddress = ""
    @StateObject private var monitor = MonitorModel()
    @State private var editingAddress = false
    @State private var captureCode: CaptureCode?

    private var address: MonitorAddress? { MonitorAddress(savedAddress) }
    private var activeAddress: MonitorAddress? { scenePhase == .active ? address : nil }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                if let address {
                    connection(address)
                    Divider()
                    metrics
                    if monitor.connection == .online, monitor.latest?.captureAvailable == true {
                        Divider()
                        captureControls(address)
                    }
                } else {
                    Text("Монитор ПК")
                        .font(.largeTitle.bold())
                        .accessibilityAddTraits(.isHeader)
                    ConnectionForm(connect: connect)
                }
            }
            .frame(maxWidth: address == nil ? 460 : 960, alignment: .leading)
            .padding(22)
            .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
        .task(id: activeAddress) {
            if let activeAddress { await monitor.poll(activeAddress) }
        }
        .sheet(isPresented: $editingAddress) {
            NavigationStack {
                ScrollView {
                    ConnectionForm(address: savedAddress, code: captureCode, connect: connect)
                        .frame(maxWidth: 460)
                        .padding(22)
                }
                .navigationTitle("Подключение")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Закрыть") { editingAddress = false }
                    }
                }
            }
            .preferredColorScheme(.light)
        }
        .tint(.primary)
        .preferredColorScheme(.light)
    }

    private func connection(_ address: MonitorAddress) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(monitor.latest?.computerName ?? "Монитор ПК")
                    .font(.title.bold())
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button { editingAddress = true } label: {
                    Image(systemName: "gearshape")
                        .font(.title3)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Настройки подключения")
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { connectionDetails(address) }
                VStack(alignment: .leading, spacing: 4) { connectionDetails(address) }
            }
            .font(.subheadline)
            if let detail = status.detail {
                Text(detail).font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func connectionDetails(_ address: MonitorAddress) -> some View {
        Label(status.title, systemImage: status.icon)
        Text(address.description).monospacedDigit().foregroundStyle(.secondary)
    }

    private var status: (title: String, icon: String, detail: String?) {
        switch monitor.connection {
        case .connecting:
            ("Подключение…", "arrow.triangle.2.circlepath", nil)
        case .online:
            ("На связи", "checkmark.circle.fill", nil)
        case .waitingForSample:
            ("Ждём данные", "clock", "Компьютер подключён")
        case .offline:
            ("Нет связи", "wifi.slash", "Перепроверить адрес")
        case .incompatible:
            ("Ошибка данных", "exclamationmark.circle", "Проверить порт.")
        }
    }

    private var metrics: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .firstTextBaseline) {
                Text("Нагрузка").font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                Text("Последняя минута").font(.caption).foregroundStyle(.secondary)
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 200), spacing: 24)], spacing: 20) {
                metric("CPU", value: { $0.cpuPercent })
                metric("GPU", value: { $0.gpuPercent })
                metric("RAM", detail: memoryUsage, value: { $0.memory?.percent })
            }
        }
    }

    private var memoryUsage: String? {
        guard let memory = monitor.latest?.memory, memory.percent != nil else { return nil }
        let format = ByteCountFormatStyle(style: .binary, allowedUnits: .gb)
        return "\(Int64(clamping: memory.usedBytes).formatted(format)) из \(Int64(clamping: memory.totalBytes).formatted(format))"
    }

    private func metric(_ name: String, detail: String? = nil, value: (Metrics) -> Double?) -> some View {
        let samples = monitor.history.map { sample -> Double? in
            guard let number = value(sample), (0...100).contains(number) else { return nil }
            return number
        }
        let current = samples.last ?? nil
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(name)
                Spacer()
                Text(current.map { ($0 / 100).formatted(.percent.precision(.fractionLength(0))) } ?? "—")
                    .font(.title2.weight(.semibold).monospacedDigit())
            }
            Sparkline(values: samples)
                .frame(height: 42)
                .accessibilityHidden(true)
            if let detail {
                Text(detail).font(.caption).foregroundStyle(.secondary)
            } else if current == nil && monitor.latest != nil {
                Text("Датчик недоступен").font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .accessibilityElement(children: .combine)
    }

    private func captureControls(_ address: MonitorAddress) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Захват NVIDIA").font(.headline).accessibilityAddTraits(.isHeader)
            if let captureCode {
                HStack(spacing: 8) {
                    ForEach(CaptureCommand.allCases) { command in
                        Button {
                            Task { await monitor.send(command, address: address, code: captureCode) }
                        } label: {
                            VStack(spacing: 6) {
                                Image(systemName: command.symbol)
                                Text(command == .replay ? "Повтор" : command.title).font(.caption)
                            }
                            .frame(maxWidth: .infinity, minHeight: 52)
                        }
                        .accessibilityLabel(command.title)
                        .accessibilityHint(command.accessibilityHint)
                    }
                }
                .buttonStyle(.bordered)
                .disabled(monitor.isSendingCommand)
                if monitor.isSendingCommand {
                    ProgressView("Отправка команды…")
                } else if let feedback = monitor.commandFeedback {
                    Label(feedback.text, systemImage: feedback.isError ? "exclamationmark.circle" : "checkmark")
                        .font(.footnote)
                }
            } else {
                Button("Ввести код захвата") { editingAddress = true }
                    .buttonStyle(.bordered)
            }
        }
    }

    private func connect(_ newAddress: MonitorAddress, code: CaptureCode?) {
        if newAddress != address || code != captureCode { monitor.clearCommandFeedback() }
        if newAddress != address { monitor.reset() }
        captureCode = code
        savedAddress = newAddress.description
        editingAddress = false
    }
}

private struct ConnectionForm: View {
    @State private var input: String
    @State private var codeInput: String
    let connect: (MonitorAddress, CaptureCode?) -> Void

    init(address: String = "", code: CaptureCode? = nil,
         connect: @escaping (MonitorAddress, CaptureCode?) -> Void) {
        _input = State(initialValue: address)
        _codeInput = State(initialValue: code?.displayed ?? "")
        self.connect = connect
    }

    private var invalidCode: Bool {
        !codeInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && CaptureCode(codeInput) == nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            Text("Запустить PC Monitor на Windows.")
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 8) {
                Text("Адрес компьютера").font(.headline)
                TextField("192.168.1.42:8765", text: $input)
                    .accessibilityLabel("IPv4-адрес и порт")
                    #if os(iOS)
                    .keyboardType(.numbersAndPunctuation)
                    #endif
                    .fieldStyle()
                if !input.isEmpty && MonitorAddress(input) == nil {
                    Text("Локальный IPv4-адрес. Порт 8765 можно пропустить.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            VStack(alignment: .leading, spacing: 8) {
                Text("Код захвата").font(.headline)
                SecureField("Необязательно", text: $codeInput)
                    .accessibilityLabel("Код захвата, необязательно")
                    #if os(iOS)
                    .keyboardType(.asciiCapable)
                    .textInputAutocapitalization(.characters)
                    #endif
                    .fieldStyle()
                if invalidCode {
                    Text("Введите 16 символов из строки Capture code.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            Button(action: submit) {
                Text("Подключить")
                    .font(.headline)
                    .frame(maxWidth: .infinity, minHeight: 52)
                    .foregroundStyle(.background)
                    .background(.primary, in: RoundedRectangle(cornerRadius: 14))
            }
            .buttonStyle(.plain)
            .disabled(MonitorAddress(input) == nil || invalidCode)
        }
        .autocorrectionDisabled()
        .submitLabel(.go)
        .onSubmit(submit)
    }

    private func submit() {
        guard let address = MonitorAddress(input), !invalidCode else { return }
        connect(address, CaptureCode(codeInput))
    }
}

private extension View {
    func fieldStyle() -> some View {
        self.textFieldStyle(.plain)
            .padding(.horizontal, 16)
            .frame(minHeight: 52)
            .background(.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 14))
    }
}

private struct Sparkline: View {
    let values: [Double?]

    var body: some View {
        Canvas { context, size in
            let step = (size.width - 6) / CGFloat(MonitorModel.historyLimit - 1)
            let offset = MonitorModel.historyLimit - values.count
            var line = Path()
            var last: CGPoint?
            for (index, value) in values.enumerated() {
                guard let value else {
                    last = nil
                    continue
                }
                let point = CGPoint(x: 3 + CGFloat(index + offset) * step,
                                    y: 3 + (1 - value / 100) * (size.height - 6))
                if last == nil { line.move(to: point) } else { line.addLine(to: point) }
                last = point
            }
            context.stroke(line, with: .color(.primary), style: StrokeStyle(lineWidth: 2, lineJoin: .round))
            if let last {
                let dot = CGRect(x: last.x - 3, y: last.y - 3, width: 6, height: 6)
                context.fill(Path(ellipseIn: dot), with: .color(.primary))
            }
        }
        .background(alignment: .bottom) { Divider() }
    }
}
