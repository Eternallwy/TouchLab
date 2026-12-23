import AppKit
import Combine

enum ProbeAction: String, CaseIterable {
    case status, codecs, locked, asleep, masks, audio
    var title: String {
        switch self {
        case .status: return "显示器与权限"
        case .codecs: return "硬件编码"
        case .locked: return "锁屏采集"
        case .asleep: return "熄屏采集"
        case .masks: return "双屏遮罩"
        case .audio: return "声音隔离"
        }
    }
    var needsScreenRecording: Bool { self == .locked || self == .asleep || self == .masks }
    var warning: String? {
        switch self {
        case .status, .codecs: return nil
        case .locked: return "请确保可以在现场解锁。等下方提示后按 ⌃⌘Q 手动锁屏，约 15 秒后再解锁。工具不会自动锁屏或解锁，最长 45 秒。"
        case .asleep: return SleepCheck.prompt
        case .masks: return "请保持解锁，先收起敏感内容。两屏将显示隐私页，最长 12 秒。观察桌面或条纹是否闪现，期间不要点击或输入。按 Esc 可提前结束。"
        case .audio: return "请先暂停所有播放。仅在看到「采集就绪」后，低音量播放 3 秒无敏感内容的短片。请先停播再结束检查，中止时本机可能立即恢复声音。"
        }
    }
}

@MainActor
final class Diagnostics: ObservableObject {
    enum Stage: String {
        case idle = "本机结果", starting = "正在启动", running = "检查中", stopping = "正在停止"
        case stopped = "已停止", completed = "检查完成", failed = "未完成"
        case needsAccess = "未确认录屏权限", accessReady = "录屏预检已通过"
    }
    @Published private(set) var stage: Stage = .idle
    @Published private(set) var output = "选择检查项目。所有测试仅在本机运行。"
    @Published var observation: String?
    private(set) var action: ProbeAction?
    private(set) var started = Date()
    private var previous = ""
    private var process: Process?
    private var unread = Data()
    private var receivedOutput = false
    private let executable: URL?
    private let preflight: () -> Bool
    private let requestAccess: () -> Bool
    @Published private(set) var requestedScreenAccess = false

    init(executable: URL? = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("TouchProbes"),
         preflight: @escaping () -> Bool = { CGPreflightScreenCaptureAccess() },
         requestAccess: @escaping () -> Bool = { CGRequestScreenCaptureAccess() }) {
        self.executable = executable
        self.preflight = preflight
        self.requestAccess = requestAccess
    }

    // A permission check must never start or resume a field test.
    private func displayAccess(_ allowed: Bool) {
        stage = allowed ? .accessReady : .needsAccess
        if allowed {
            output = "当前版本录屏预检已通过。请重新选择检查项目并确认开始。"
        } else {
            let name = Bundle.main.bundleURL.lastPathComponent
            let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
            output = "\(name) · v\(version) 尚未取得录屏权限。本次未开始检查，无需锁屏。\n" +
                "请在「录屏与系统录音」上半区确认当前副本。授权后按系统提示退出并重新打开。\n" +
                "若开关已开仍未通过，旧版签名可能与当前版本不匹配。请核对版本和位置，无需反复开关。"
        }
    }
    func recheckScreenAccess() {
        guard stage == .needsAccess else { return }
        displayAccess(preflight())
    }
    func askForScreenAccess() {
        guard stage == .needsAccess, !requestedScreenAccess else { return }
        if preflight() { displayAccess(true); return }
        requestedScreenAccess = true
        _ = requestAccess()
        displayAccess(preflight())
    }
    var running: Bool { stage == .starting || stage == .running || stage == .stopping }
    static let covered = "两屏全程显示隐私页"
    static let flash = ["内屏有闪现", "外屏有闪现", "两屏都有闪现"]
    var heading: String {
        guard let action else { return stage.rawValue }
        if action == .masks && stage == .completed {
            if observation == Self.covered { return "双屏遮罩 · 解锁状态下通过" }
            if let observation, Self.flash.contains(observation) { return "双屏遮罩 · 现场有闪现，未通过" }
            return "双屏遮罩 · 采集对照通过，待现场确认"
        }
        return "\(action.title) · \(stage.rawValue)"
    }
    var choices: [String] {
        guard !running, receivedOutput else { return [] }
        switch action {
        case .asleep: return ["熄屏后未亮起", "内屏亮起", "外屏亮起", "两屏亮起", "未熄屏或不确定"]
        case .masks: return [Self.covered] + Self.flash + ["未看清"]
        case .audio: return ["短片播放时本机无声", "听到外放", "未播放", "不确定"]
        default: return []
        }
    }
    var summary: String {
        guard !running, let action else { return previous }
        let note = choices.isEmpty ? "" : "\n现场观察 · \(observation ?? "未填写")"
        return String((previous + "\n" + action.rawValue + "  " + heading + "\n" + output + note).suffix(26000))
    }

    private func consume(_ data: Data, finish: Bool = false) {
        if !data.isEmpty {
            if !receivedOutput { output = "" }
            receivedOutput = true
            if stage == .starting { stage = .running }
        }
        unread.append(data)
        while let end = unread.firstIndex(of:10) {
            output += String(decoding:unread[...end],as:UTF8.self)
            unread.removeSubrange(...end)
        }
        if finish { output += String(decoding:unread,as:UTF8.self); unread.removeAll() }
    }

    func start(_ request: ProbeAction) {
        guard !running else { return }
        previous = summary
        action = request
        started = Date()
        observation = nil
        unread = Data()
        receivedOutput = false
        stage = .starting
        output = "已提交「\(request.title)」检查，等待本机工具响应。\n"
        guard let executable, FileManager.default.isExecutableFile(atPath: executable.path) else {
            stage = .failed
            output += "找不到可执行的 TouchProbes，请重新解压完整的 Mac 测试包。"
            return
        }

        if request.needsScreenRecording && !preflight() {
            displayAccess(false)
            return
        }
        let job = Process(), stream = Pipe()
        job.executableURL = executable
        job.arguments = [request.rawValue]
        job.standardOutput = stream
        // Never copy unrelated framework diagnostics or file paths into an exported report.
        job.standardError = FileHandle.nullDevice
        process = job
        let read = stream.fileHandleForReading

        // Spawning can block on system checks. Keep the progress indicator and Stop responsive.
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                try job.run()
            } catch {
                let code = (error as NSError).code
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.process === job else { return }
                    self.process = nil
                    self.stage = .failed
                    self.output += "无法启动 TouchProbes（系统错误 \(code)）。请核对是否解压了完整应用。"
                }
                return
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.process === job else { return }
                if self.stage == .stopping && job.isRunning { job.terminate() }
            }
            while true {
                let data = read.availableData
                if data.isEmpty { break }
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.process === job else { return }
                    self.consume(data)
                }
            }
            job.waitUntilExit()
            DispatchQueue.main.async { [weak self] in
                guard let self, self.process === job else { return }
                self.consume(Data(), finish: true)
                self.process = nil
                if self.stage == .stopping {
                    self.stage = .stopped
                    self.output += "\n本次检查已停止。"
                } else if job.terminationReason == .uncaughtSignal {
                    self.stage = .failed
                    self.output += "\n检查工具异常中断（信号 \(job.terminationStatus)）。"
                } else if job.terminationStatus != 0 || !self.receivedOutput {
                    self.stage = .failed
                    let reason = self.receivedOutput ? "检查未完成" : "检查工具未返回任何结果"
                    self.output += "\n\(reason)（退出码 \(job.terminationStatus)）。"
                } else {
                    self.stage = .completed
                    self.output += "\n检查完成，请核对以上结果。"
                }
            }
        }
    }

    func stop() {
        guard running, stage != .stopping else { return }
        stage = .stopping
        if let job = process, job.isRunning { job.terminate() }
    }
}
