import AppKit
import Combine
import SwiftUI

private typealias SleepState<Value> = SwiftUI.State<Value>
private let ink = Color(red: 0.07, green: 0.16, blue: 0.17)
private let sea = Color(red: 0.02, green: 0.39, blue: 0.35)
private let fog = Color(red: 0.94, green: 0.96, blue: 0.954)
private let dim = Color(red: 0.33, green: 0.42, blue: 0.42)
private let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.1.5"

@main struct SleepLab: App {
    init() {
        if CommandLine.arguments.dropFirst().elementsEqual(["--screen-preflight"]) {
            let allowed = CGPreflightScreenCaptureAccess()
            print("触界 · 熄屏对照 v\(version) · 屏幕录制预检  \(allowed ? "已授权" : "未确认授权")")
            fflush(stdout)
            exit(allowed ? 0 : 1)
        }
    }

    var body: some Scene {
        Window("触界 · 熄屏对照", id: "sleep") {
            SleepPanel()
                .frame(minWidth: 738, minHeight: 558)
                .preferredColorScheme(.light).tint(sea)
        }
        .defaultSize(width: 810, height: 630)
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentMinSize)
    }
}

private struct SleepPanel: View {
    @StateObject private var probes = Diagnostics()
    @SleepState private var allowed = false
    @SleepState private var requested = false
    @SleepState private var copyStatus = ""

    private func refreshPermission() {
        allowed = CGPreflightScreenCaptureAccess()
    }

    private func copyReport() {
        guard !probes.running, probes.action == .asleep else { return }
        var lines = ["触界 · 熄屏对照  v\(version)", ProcessInfo.processInfo.operatingSystemVersionString,
                     probes.started.formatted(), probes.heading, probes.output]
        if !probes.choices.isEmpty { lines.append("现场观察 · \(probes.observation ?? "未填写")") }
        let board = NSPasteboard.general
        board.clearContents()
        copyStatus = board.setString(lines.joined(separator: "\n"), forType: .string) ? "已复制" : "复制失败"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 13) {
                Image(systemName: "moon.stars.fill")
                    .font(.system(size: 22)).foregroundStyle(Color(red: 0.65, green: 0.99, blue: 0.86))
                    .frame(width: 46, height: 46).background(sea, in: RoundedRectangle(cornerRadius: 13))
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline) {
                        Text("触界 · 熄屏对照").font(.system(size: 23, weight: .semibold))
                        Text("v\(version)").font(.callout).foregroundStyle(dim)
                    }
                    Text("请在这台 Mac 旁操作。检查可能点亮屏幕，不保存画面。").foregroundStyle(dim)
                }
                Spacer()
                if probes.running {
                    Button("停止检查") { probes.stop() }
                        .buttonStyle(.borderedProminent).tint(.orange)
                        .disabled(probes.stage == .stopping).keyboardShortcut(.cancelAction)
                } else {
                    Button("开始检查") {
                        refreshPermission()
                        guard allowed, !probes.running else { return }
                        copyStatus = ""
                        probes.start(.asleep)
                    }.buttonStyle(.borderedProminent).disabled(!allowed)
                }
            }.controlSize(.large)

            VStack(alignment: .leading, spacing: 12) {
                permissionRow
                Divider()
                step(1, "等下方显示「准备完成」，在 \(SleepCheck.lockLimit) 秒内按 ⌃⌘Q 手动锁屏。")
                step(2, "两屏都黑后等 \(SleepCheck.afterDark) 秒再解锁，期间不要碰键鼠。若未全黑，锁屏满 \(SleepCheck.waitLimit + 5) 秒后解锁。")
            }.padding(17).background(.white, in: RoundedRectangle(cornerRadius: 15))

            reportView

            HStack {
                if probes.choices.isEmpty {
                    Text("检查结束后，请记录解锁前哪块屏幕曾自行亮起。").foregroundStyle(dim)
                } else {
                    Picker("现场观察", selection: $probes.observation) {
                        Text("请选择").tag(nil as String?)
                        ForEach(probes.choices, id: \.self) { choice in
                            Text(choice).tag(Optional(choice))
                        }
                    }.fixedSize().onChange(of: probes.observation) { _, _ in copyStatus = "" }
                }
                Spacer()
                Text(copyStatus).foregroundStyle(dim)
                Button("复制本次报告", systemImage: "doc.on.doc", action: copyReport)
                    .disabled(probes.running || probes.action == nil)
            }.controlSize(.large)
        }
        .padding(.horizontal, 24).padding(.top, 35).padding(.bottom, 20)
        .foregroundStyle(ink).background(fog)
        .onAppear { refreshPermission() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshPermission()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in probes.stop() }
        .onDisappear { probes.stop() }
    }

    private var permissionRow: some View {
        HStack(spacing: 10) {
            Label(allowed ? "屏幕录制已授权" : "尚未确认录屏权限",
                  systemImage: allowed ? "checkmark.shield.fill" : "lock.shield")
                .font(.headline).foregroundStyle(allowed ? sea : ink)
            if requested && !allowed {
                Text("请在系统设置中允许录屏，按提示重新打开应用。")
                    .font(.callout).foregroundStyle(dim).fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            if !allowed {
                if requested {
                    Button("打开系统设置") {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                } else {
                    Button("请求录屏授权") {
                        requested = true
                        _ = CGRequestScreenCaptureAccess()
                        refreshPermission()
                    }
                }
            }
            Button("重新检查权限", action: refreshPermission)
        }.disabled(probes.running)
    }

    private func step(_ number: Int, _ instruction: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text("\(number)").font(.system(size: 12, weight: .bold, design: .rounded))
                .foregroundStyle(sea).frame(width: 21, height: 21).background(fog, in: Circle())
            Text(instruction).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var reportView: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(probes.heading).font(.headline)
                if probes.running {
                    ProgressView().controlSize(.small)
                    TimelineView(.periodic(from: probes.started, by: 1)) { tick in
                        Text("\(max(0, Int(tick.date.timeIntervalSince(probes.started)))) 秒")
                            .monospacedDigit().foregroundStyle(dim)
                    }
                }
                Spacer()
                Text("A  整屏    /    B  排除触界自身").font(.callout).foregroundStyle(dim)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    Text(probes.stage == .idle ? "等待开始。熄屏后将逐屏检查采集结果。" : probes.output)
                        .font(.system(size: 13, design: .monospaced)).lineSpacing(5).textSelection(.enabled)
                        .foregroundStyle(probes.stage == .idle ? dim : ink)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Color.clear.frame(height: 1).id("end")
                }
                .onChange(of: probes.output) { _, _ in proxy.scrollTo("end", anchor: .bottom) }
            }
            .padding(16).background(.white, in: RoundedRectangle(cornerRadius: 15))
        }
    }
}
