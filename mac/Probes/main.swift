import AppKit
import Foundation

#if SLEEP_LAB
let help = """
触界 · 熄屏对照
  asleep   仅现场手动锁屏，全部熄屏后对照 A 整屏和 B 排除触界自身，最长 \(SleepCheck.watchdog) 秒。
在应用中点击开始。测试不保存画面，不自动锁屏或解锁。
"""
let limits = ["asleep": SleepCheck.watchdog]
#else
let help = """
TouchProbes  ·  Mac 本地兼容性检查
  status   显示器、芯片、屏幕权限预检，未申请授权
  codecs   用合成画面试编码，无需采集权限
  locked   现场手动锁屏后新建画面采集，最长 45 秒
  asleep   预读显示器列表，提示后手动锁屏，全部熄屏后才新建采集，最长 \(SleepCheck.watchdog) 秒
  masks    两块以上扩展屏显示隐私页，按 Esc 取消，最长 12 秒
  audio    捕捉系统音频并请求暂时阻止外放，等就绪后手动播放 3 秒短片
后 4 项仅在现场明确选择时运行。测试不保存画面或声音。音频退出后外放恢复。
"""

let limits = ["status": 6, "codecs": 20, "locked": 45, "asleep": SleepCheck.watchdog, "masks": 12, "audio": 45]
#endif

// A blocked framework call (including a privacy prompt) must not leave the probe running.
private func watchdog(_ seconds: Int) {
    DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .seconds(seconds)) {
        let message = "探测超时，结束进程。请确认屏幕、音频均已恢复。\n"
        _ = message.withCString { Darwin.write(STDOUT_FILENO, $0, strlen($0)) }
        _exit(1)
    }
}

let command = CommandLine.arguments.dropFirst()
guard command.count == 1, let action = command.first,
      let limit = limits[action] else {
    report(help)
    exit(command.isEmpty || (command.count == 1 && ["-h", "--help", "help"].contains(command.first!)) ? 0 : 2)
}
watchdog(limit)
let cancellation = Cancellation()
report("检查工具已启动。")

do {
    switch action {
    #if !SLEEP_LAB
    case "status": try inspectSystem()
    case "codecs": try inspectEncoders()
    case "audio": try inspectAudio()
    #endif
    default:
        // Run the real AppKit event loop for window ordering and local Esc handling.
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { @MainActor in
            do {
                try cancellation.check()
                if !CGPreflightScreenCaptureAccess() {
                    #if SLEEP_LAB
                    report("未确认录屏权限。请在系统设置中允许 TouchLab-Sleep 录屏，退出并重开后再试。无需锁屏。")
                    #else
                    report("检查工具未确认录屏授权，本次未采集。若主程序已通过预检，请重开同一副本核对「显示器与权限」。")
                    #endif
                    exit(1)
                }
                #if SLEEP_LAB
                try await inspectLocked(waitForSleep: true)
                #else
                if action == "masks" { try await inspectMasks() }
                else { try await inspectLocked(waitForSleep: action == "asleep") }
                #endif
                exit(0)
            } catch {
                report("未完成  \(explain(error))")
                exit(1)
            }
        }
        app.run()
        exit(1)
    }
} catch {
    report("未完成  \(explain(error))")
    exit(1)
}

final class Cancellation {
    private let lock = NSLock()
    private var requested = false
    private var sources = [DispatchSourceSignal]()

    init() {
        for sig in [SIGINT, SIGTERM, SIGHUP] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .global(qos: .userInitiated))
            source.setEventHandler { [weak self] in self?.cancel() }
            sources.append(source)
            source.resume()
        }
    }
    func cancel() {
        lock.lock()
        defer { lock.unlock() }
        if !requested {
            requested = true
            watchdog(2)
        }
    }
    func check() throws {
        lock.lock()
        defer { lock.unlock() }
        if requested { throw ProbeError("已取消") }
    }
}
