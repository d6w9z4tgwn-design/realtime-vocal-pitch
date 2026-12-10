import AppKit
import AVFoundation
import Darwin
import SwiftUI

private struct AudioDevice: Decodable {
    let name: String
    let maxInputChannels: Int
    let maxOutputChannels: Int
}

private struct DeviceList: Decodable {
    let devices: [AudioDevice]
    let defaultInput: Int
    let defaultOutput: Int
}

private enum ProcessingMode: String, CaseIterable, Identifiable {
    case separation = "ボーカル分離＋ピッチ変更"
    case pitch = "ピッチ変更のみ"

    var id: Self { self }
}

@MainActor
private final class AudioController: ObservableObject {
    @Published private(set) var devices: [AudioDevice] = []
    @Published var input = -1
    @Published var output = -1
    @Published var mode: ProcessingMode = .separation
    @Published var cents = 0.0
    @Published private(set) var busy = false
    @Published private(set) var running = false
    @Published private(set) var scanning = false
    @Published private(set) var status = "デバイスを読み込んでいます…"
    @Published private(set) var error = false

    private let folder = Bundle.main.bundleURL.appendingPathComponent("Contents/Resources")
    private var engine: Process?
    private var controls: Pipe?
    private var diagnostics: Pipe?
    private var incompleteLine = Data()
    private var engineError = ""
    private var stopping = false
    private var lastPitch: Double?

    var inputs: [Int] { devices.indices.filter { devices[$0].maxInputChannels > 0 } }
    var outputs: [Int] { devices.indices.filter { devices[$0].maxOutputChannels >= 2 } }
    var canStart: Bool { inputs.contains(input) && outputs.contains(output) && !scanning }

    private func makeProcess(_ arguments: [String]) -> Process {
        let process = Process()
        process.executableURL = folder.appendingPathComponent("engine/bin/python")
        process.currentDirectoryURL = folder
        var environment = ProcessInfo.processInfo.environment
        environment["TORCH_HOME"] = folder.appendingPathComponent("models").path
        environment["RUBBERBAND_LIBRARY"] = folder.appendingPathComponent("librubberband.3.dylib").path
        environment["PYTHONNOUSERSITE"] = "1"
        environment["PYTHONDONTWRITEBYTECODE"] = "1"
        process.environment = environment
        process.arguments = ["-u", folder.appendingPathComponent("realtime.py").path] + arguments
        return process
    }

    func refresh() {
        guard !busy && !scanning else { return }
        scanning = true
        error = false
        status = "デバイスを読み込んでいます…"
        let process = makeProcess(["--list-devices-json"])
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
        } catch {
            finishScan(nil, message: "音声処理環境を開けません。README.md のセットアップ手順を確認してください。")
            return
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            let list = process.terminationStatus == 0 ? try? decoder.decode(DeviceList.self, from: data) : nil
            DispatchQueue.main.async { [weak self] in
                self?.finishScan(list, message: "入出力デバイスを取得できませんでした。")
            }
        }
    }

    private func finishScan(_ list: DeviceList?, message: String) {
        scanning = false
        guard let list else {
            error = true
            status = message
            return
        }
        let oldInput = devices.indices.contains(input) ? devices[input].name : nil
        let oldOutput = devices.indices.contains(output) ? devices[output].name : nil
        devices = list.devices

        let virtualInput = inputs.first { devices[$0].name.localizedCaseInsensitiveContains("BlackHole") }
        let defaultInput = inputs.contains(list.defaultInput) ? list.defaultInput : inputs.first
        input = inputs.first { devices[$0].name == oldInput }
            ?? (mode == .separation ? virtualInput : nil) ?? defaultInput ?? -1

        let otherOutputs = outputs.filter { $0 != input }
        let defaultOutput = otherOutputs.contains(list.defaultOutput) ? list.defaultOutput : otherOutputs.first
        output = outputs.first { devices[$0].name == oldOutput } ?? defaultOutput ?? outputs.first ?? -1
        error = !canStart
        status = canStart ? "準備完了" : "利用可能な入出力デバイスを接続してください。"
    }

    func start() {
        guard canStart && !busy else { return }
        busy = true
        error = false
        stopping = false
        status = "入力の使用許可を確認しています…"
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            launch()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.busy else { return }
                    if granted {
                        self.launch()
                    } else {
                        self.permissionDenied()
                    }
                }
            }
        default:
            permissionDenied()
        }
    }

    private func permissionDenied() {
        busy = false
        error = true
        status = "システム設定 → プライバシーとセキュリティ → マイクで、このアプリの入力を許可してください。"
    }

    private func launch() {
        guard busy && engine == nil else { return }
        var arguments = ["--control-stdin", "--input", String(input), "--output", String(output),
                         "--cents", String(cents)]
        if mode == .pitch { arguments.append("--pitch-only") }
        let process = makeProcess(arguments)
        let inputPipe = Pipe()
        let outputPipe = Pipe()
        process.standardInput = inputPipe
        process.standardOutput = outputPipe
        process.standardError = outputPipe
        engine = process
        controls = inputPipe
        diagnostics = outputPipe
        incompleteLine.removeAll()
        engineError = ""
        lastPitch = cents
        status = mode == .separation ? "分離モデルを読み込んでいます…" : "音声デバイスを開いています…"

        outputPipe.fileHandleForReading.readabilityHandler = { [weak self, weak process] handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil }
            DispatchQueue.main.async { [weak self, weak process] in
                guard let self, let process, self.engine === process else { return }
                self.receive(data)
            }
        }
        process.terminationHandler = { [weak self] process in
            DispatchQueue.main.async { [weak self] in
                self?.finished(process)
            }
        }
        do {
            try process.run()
        } catch {
            engineError = "音声処理を起動できませんでした。"
            finished(process, launchFailed: true)
        }
    }

    private func receive(_ data: Data) {
        incompleteLine.append(data)
        while let end = incompleteLine.firstIndex(of: 10) {
            let line = String(decoding: incompleteLine[..<end], as: UTF8.self)
            incompleteLine.removeSubrange(...end)
            if line == "READY", !stopping {
                running = true
                status = "処理中"
                updatePitch()
            } else if line.hasPrefix("エラー:") {
                engineError = line
            } else if line.hasPrefix("音切れの累計:"), running, !stopping {
                status = line
            }
        }
    }

    func updatePitch() {
        guard running && !stopping && cents.isFinite && abs(cents) <= 1200 && cents != lastPitch,
              let controls else { return }
        do {
            try controls.fileHandleForWriting.write(contentsOf: Data("\(cents)\n".utf8))
            lastPitch = cents
        } catch {
            // The termination handler reports a worker that has already exited.
        }
    }

    func stop() {
        guard busy else { return }
        guard let engine else {
            busy = false
            status = "準備完了"
            return
        }
        stopping = true
        status = "停止しています…"
        if engine.isRunning { engine.interrupt() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self, weak engine] in
            guard let self, let engine, self.engine === engine, engine.isRunning else { return }
            engine.terminate()
        }
    }

    private func finished(_ process: Process, launchFailed: Bool = false) {
        guard engine === process else { return }
        diagnostics?.fileHandleForReading.readabilityHandler = nil
        let succeeded = !launchFailed && process.terminationStatus == 0
        engine = nil
        controls = nil
        diagnostics = nil
        running = false
        busy = false
        error = !stopping && !succeeded
        status = error ? (engineError.isEmpty ? "音声処理が終了しました。入出力デバイスを確認してください。" : engineError)
                       : "停止しました"
        stopping = false
    }

    func shutdown() {
        if let engine, engine.isRunning { engine.terminate() }
    }
}

private struct ContentView: View {
    @ObservedObject var audio: AudioController
    @State private var pitchText = "0"
    @FocusState private var editingPitch: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("リアルタイムボーカル処理")
                .font(.system(.title, design: .default, weight: .semibold))

            GroupBox {
                VStack(alignment: .leading, spacing: 12) {
                    devicePicker("入力", choices: audio.inputs, selection: $audio.input)
                    devicePicker("出力", choices: audio.outputs, selection: $audio.output)
                }
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
            } label: {
                HStack {
                    Text("オーディオデバイス")
                    Spacer()
                    Button("更新", action: audio.refresh)
                        .disabled(audio.busy || audio.scanning)
                }
            }

            Picker("処理モード", selection: $audio.mode) {
                ForEach(ProcessingMode.allCases) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .disabled(audio.busy)

            GroupBox("ピッチ") {
                HStack(alignment: .top, spacing: 10) {
                    VStack(spacing: 5) {
                        Slider(value: Binding(
                            get: { audio.cents },
                            set: { value in
                                let adjusted = (value * 2).rounded() / 2
                                pitchText = formatPitch(adjusted)
                                audio.cents = adjusted
                            }
                        ), in: -1200...1200)
                        .accessibilityLabel("ピッチ")
                        HStack {
                            Text("−12 半音")
                            Spacer()
                            Text("0")
                            Spacer()
                            Text("+12 半音")
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    HStack(spacing: 10) {
                        TextField("セント", text: $pitchText)
                            .labelsHidden()
                            .multilineTextAlignment(.trailing)
                            .frame(width: 72)
                            .focused($editingPitch)
                            .onSubmit { commitPitch() }
                            .accessibilityLabel("ピッチの数値")
                        Text("セント")
                            .foregroundStyle(.secondary)
                        Button("リセット") {
                            editingPitch = false
                            audio.cents = 0
                            pitchText = "0"
                        }
                    }
                }
                .padding(.vertical, 6)
            }

            if audio.mode == .separation {
                Text("ボーカル分離には約2〜3秒の遅延があります。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            HStack(alignment: .center, spacing: 12) {
                Circle()
                    .fill(audio.error ? Color.red : audio.running ? Color.green : Color.secondary)
                    .frame(width: 8, height: 8)
                    .accessibilityHidden(true)
                Text(audio.status)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 10)
                if audio.busy {
                    Button("停止", action: audio.stop)
                        .keyboardShortcut(.cancelAction)
                } else {
                    Button("開始") {
                        commitPitch()
                        audio.start()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!audio.canStart)
                }
            }
            .frame(minHeight: 32)
        }
        .padding(24)
        .frame(width: 570)
        .onAppear(perform: audio.refresh)
        .onChange(of: audio.cents) { value in
            if !editingPitch { pitchText = formatPitch(value) }
            audio.updatePitch()
        }
        .onChange(of: editingPitch) { focused in
            if !focused { commitPitch() }
        }
    }

    private func devicePicker(_ title: String, choices: [Int], selection: Binding<Int>) -> some View {
        Picker(title, selection: selection) {
            if choices.isEmpty { Text("デバイスなし").tag(-1) }
            ForEach(choices, id: \.self) { index in
                Text(audio.devices[index].name).tag(index)
            }
        }
        .disabled(audio.busy || audio.scanning || choices.isEmpty)
    }

    private func commitPitch() {
        let value = Double(pitchText.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "−", with: "-"))
        if let value, value.isFinite, abs(value) <= 1200 { audio.cents = value }
        pitchText = formatPitch(audio.cents)
    }

    private func formatPitch(_ value: Double) -> String { String(format: "%g", value) }
}

@MainActor
private final class AppDelegate: NSObject, NSApplicationDelegate {
    let audio = AudioController()

    func applicationDidFinishLaunching(_ notification: Notification) {
        signal(SIGPIPE, SIG_IGN)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationWillTerminate(_ notification: Notification) { audio.shutdown() }
}

@main
struct RealtimeVocalPitchApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        WindowGroup {
            ContentView(audio: delegate.audio)
        }
        .windowResizability(.contentSize)
    }
}
