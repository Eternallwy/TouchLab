import Combine
import SwiftUI
import AppKit

struct InputPanel:View {
    @ObservedObject var run:Session
    @LocalState private var original = ""
    @LocalState private var active = ""
    @LocalState private var text = ""
    @LocalState private var feedback = "先选择输入源，检查输入框中的第一个字。"
    @LocalState private var request: UUID?
    @FocusState private var editing:Bool
    private let clock = Timer.publish(every:0.4,on:.main,in:.common).autoconnect()

    private func choose(_ id:String) {
        let token = UUID()
        request = token
        editing = true
        guard Languages.select(id) else {
            feedback = "切换失败，请确认系统已添加对应输入源"
            run.log(feedback)
            return
        }
        feedback = "等待系统回读…"
        DispatchQueue.main.asyncAfter(deadline:.now()+0.25) {
            guard request == token else { return }
            active = Languages.current
            feedback = "目标 \(Languages.name(id))  ·  回读 \(Languages.name(active))  ·  \(id == active ? "一致" : "未匹配")"
            run.log(feedback)
        }
    }

    var body: some View {
        VStack(alignment:.leading,spacing:18) {
            Label("当前输入源  \(Languages.name(active))",systemImage:"globe").font(.title2.weight(.medium))
            Text("选择后会实际切换当前 Mac 的输入源。可以随时恢复进入本页时的输入源。")
            HStack {
                Button("简体拼音") { choose(Languages.chinese) }.disabled(!Languages.installed(Languages.chinese))
                Button("ABC") { choose(Languages.abc) }.disabled(!Languages.installed(Languages.abc))
                Spacer()
                Button("恢复原输入源") { choose(original) }.disabled(original.isEmpty)
            }.controlSize(.large)
            Text(feedback).foregroundStyle(.secondary)
            Divider()
            Text("本地试打").font(.headline)
            TextField("例如「更新完成」或 git status",text:$text)
                .textFieldStyle(.roundedBorder).controlSize(.large).focused($editing)
                .onSubmit { feedback = "收到独立回车，未发送消息或执行命令" }
            HStack {
                Text("试打内容只显示在本页，离开即清空。").foregroundStyle(.secondary)
                Spacer()
                Button("清空") { text = ""; editing = true }
            }
        }.padding(24).background(.white,in:RoundedRectangle(cornerRadius:16))
        .onAppear { original = Languages.current; active = original }
        .onReceive(clock) { _ in active = Languages.current }
        .onDisappear { request = nil; text = "" }
    }
}

struct ProbePanel:View {
    @ObservedObject var probes: Diagnostics
    @LocalState private var pending: ProbeAction?
    @LocalState private var showingPrivacyPreview = false
    private func select(_ item: ProbeAction) {
        if item.warning != nil { pending = item }
        else { pending = nil; probes.start(item) }
    }

    var body: some View {
        VStack(alignment:.leading,spacing:16) {
            HStack(spacing: 8) {
                ForEach(ProbeAction.allCases, id: \.self) { item in
                    if item == .locked { Divider().frame(height:20) }
                    Button(item.title) { select(item) }.fixedSize()
                }
            }.controlSize(.large).disabled(probes.running)
            if let item = pending, let warning = item.warning {
                VStack(alignment:.leading, spacing:10) {
                    Label("准备检查 · \(item.title)", systemImage:"exclamationmark.triangle").font(.headline)
                    Text(warning).fixedSize(horizontal:false,vertical:true)
                    HStack {
                        Spacer()
                        Button("取消") { pending = nil }
                        Button("开始检查") {
                            guard pending == item, !probes.running else { return }
                            pending = nil
                            probes.start(item)
                        }.buttonStyle(.borderedProminent)
                    }.controlSize(.large)
                }
                .padding(16).background(.white,in:RoundedRectangle(cornerRadius:14))
                .overlay(RoundedRectangle(cornerRadius:14).stroke(Color.orange.opacity(0.65)))
            }
            HStack {
                Text(probes.heading).font(.headline)
                if probes.running {
                    ProgressView().controlSize(.small)
                    TimelineView(.periodic(from:probes.started, by:1)) { tick in
                        let elapsed = max(0, Int(tick.date.timeIntervalSince(probes.started)))
                        Text("\(elapsed) 秒").monospacedDigit().foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button("停止检查") { probes.stop() }.disabled(!probes.running || probes.stage == .stopping)
            }
            ScrollViewReader { scroll in
                ScrollView {
                    Text(probes.output).font(.system(size:13,design:.monospaced))
                        .lineSpacing(5).textSelection(.enabled)
                        .frame(maxWidth:.infinity,alignment:.leading)
                    Color.clear.frame(height:1).id("end")
                }
                .onChange(of:probes.output) { _,_ in scroll.scrollTo("end") }
            }.padding(18).background(.white,in:RoundedRectangle(cornerRadius:14))
            if pending == nil && probes.stage == .needsAccess {
                HStack(spacing: 10) {
                    if !probes.requestedScreenAccess {
                        Button("请求录屏授权") { probes.askForScreenAccess() }
                            .buttonStyle(.borderedProminent)
                    }
                    Button("打开录屏设置") {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    Button("在访达中显示当前版本") { NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL]) }
                    Button("重新检查权限") { probes.recheckScreenAccess() }
                }
            }
            if pending == nil && !probes.choices.isEmpty {
                HStack(spacing: 6) {
                    Text("现场观察").fontWeight(.medium)
                    ForEach(probes.choices, id: \.self) { choice in
                        Button(choice) { probes.observation = choice }
                            .disabled(probes.observation == choice)
                    }
                }
            }
            HStack(spacing: 12) {
                Button("预览隐私页", systemImage: "eye") { showingPrivacyPreview = true }
                    .disabled(probes.running)
                Text("预览无需录屏授权。请在 Mac 旁操作锁屏、遮罩与静音检查。")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .sheet(isPresented: $showingPrivacyPreview) { PrivacyPreviewSheet() }
        .onExitCommand {
            if pending != nil { pending = nil }
            else { probes.stop() }
        }
    }
}

// A local preview never creates a covering window or starts the capture helper.
struct PrivacyPreviewSheet: View {
    @Environment(\.dismiss) private var dismiss
    @LocalState private var wide = false
    private static let laptop = PrivacyPage.image(width: 1512, height: 982)
    private static let external = PrivacyPage.image(width: 1600, height: 900)
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("隐私页预览").font(.title2.bold())
                Spacer()
                Picker("显示比例", selection: $wide) {
                    Text("笔记本").tag(false)
                    Text("16 ∶ 9").tag(true)
                }.pickerStyle(.segmented).labelsHidden().frame(width: 175)
            }
            if let image = wide ? Self.external : Self.laptop {
                Image(decorative: image, scale: 1)
                    .resizable().scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .frame(width: 638, height: 415)
                    .accessibilityLabel("深色背景、锁形图标、隐私模式和触界标识")
            } else {
                Text("无法绘制隐私页").frame(width: 638, height: 415)
            }
            HStack {
                Text("仅预览外观。未遮挡桌面，未启动录屏。").foregroundStyle(.secondary)
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }.padding(22)
    }
}
