import SwiftUI
import AppKit
import Combine
// Use the property wrapper on CLT installations without SwiftUIMacros.
typealias LocalState<Value> = SwiftUI.State<Value>


let ink = Color(red:0.07,green:0.16,blue:0.17)
let sea = Color(red:0.02,green:0.39,blue:0.35)
let aqua = Color(red:0.65,green:0.99,blue:0.86)
let fog = Color(red:0.94,green:0.96,blue:0.954)
let dim = Color(red:0.33,green:0.42,blue:0.42)

#if !OFFSCREEN
// Launch Services gives the installed bundle its own permission identity.
// Only the supervised instance exits when its private launcher disappears.
private func superviseTrial() {
    let env = ProcessInfo.processInfo.environment
    guard let raw = env["TOUCHLAB_TRIAL_PARENT"] else { return }
    guard let parent = Int32(raw), parent > 1,
          let path = env["TOUCHLAB_MESH_FILE"], path.hasSuffix("/mesh-session")
    else { exit(1) }
    let lease = URL(fileURLWithPath:path).deletingLastPathComponent().appendingPathComponent("app-lease").path
    guard FileManager.default.fileExists(atPath:lease), kill(parent, 0) == 0 else { exit(1) }
    let timer = Timer(timeInterval:0.4,repeats:true) { timer in
        if !FileManager.default.fileExists(atPath:lease) || (kill(parent,0) != 0 && errno == ESRCH) {
            timer.invalidate()
            NSApplication.shared.terminate(nil)
        }
    }
    RunLoop.main.add(timer,forMode:.common)
    let screen = CGPreflightScreenCaptureAccess() ? "screen-ok" : "screen-unconfirmed"
    let control = CGPreflightPostEventAccess() ? "control-ok" : "control-unconfirmed"
    print("TL_PHASE app-ready \(screen) \(control)")
    fflush(stdout)
}

@main struct LabApp: App {
    @NSApplicationDelegateAdaptor(HostLifetime.self) private var lifetime

    init() {
        if CommandLine.arguments.dropFirst().elementsEqual(["--editor-check"]) {
            _ = NSApplication.shared
            EditorCheck.run()
            exit(0)
        }
        // Launch with open -n -g --stdout ... --args --screen-preflight to check
        // the installed app's identity without a window, a prompt, or any stream.
        if CommandLine.arguments.dropFirst().elementsEqual(["--desktop-preflight"]) {
            _ = NSApplication.shared
            let screen = CGPreflightScreenCaptureAccess()
            let input = CGPreflightPostEventAccess()
            print("辅助功能 \(AXIsProcessTrusted() ? "已授权" : "未授权") · 独立空间 \(NSScreen.screensHaveSeparateSpaces ? "已开启" : "未开启")")
            print("触界 v\(labVersion) · 屏幕录制 \(screen ? "已授权" : "未确认授权") · 控制桌面 \(input ? "已授权" : "未确认授权")")
            fflush(stdout)
            exit(screen && input ? 0 : 1)
        }
        if CommandLine.arguments.dropFirst().elementsEqual(["--screen-preflight"]) {
            let allowed = CGPreflightScreenCaptureAccess()
            print("触界 v\(labVersion) · 屏幕录制预检  \(allowed ? "已授权" : "未确认授权")")
            fflush(stdout)
            exit(allowed ? 0 : 1)
        }
        superviseTrial()
    }

    var body: some Scene {
        Window("触界",id:"main") {
            if CommandLine.arguments.contains("--lab") {
                LabView().frame(minWidth:902,minHeight:654)
                    .preferredColorScheme(.light).tint(sea)
            } else {
                HostHome()
            }
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        .restorationBehavior(.disabled)
    }
}

#endif

private struct Glyph: View {
    var body: some View {
        HStack(spacing:3) {
            ForEach([11,20,16,9], id:\.self) { h in
                Capsule().fill(aqua).frame(width:3.5,height:CGFloat(h))
            }
        }.frame(width:38,height:38).background(sea,in:RoundedRectangle(cornerRadius:11))
    }
}

private enum Page: String, CaseIterable {
    case touch = "桌面手势", tablet = "平板联调", keys = "输入源", tests = "影音与锁屏", history = "测试记录"
    var icon:String {
        switch self {
        case .touch: return "hand.draw"
        case .tablet: return "ipad.landscape"
        case .keys: return "keyboard"
        case .tests: return "display.2"
        case .history: return "list.bullet.rectangle"
        }
    }
    var hint:String {
        switch self {
        case .touch: return "拖动或回放横滑轨迹，观察真实空间的切换进度。"
        case .tablet: return "单指点按、长按拖动，双指滚动或捏合，三指切换空间。先预演，再开启实测。"
        case .keys: return "核对 Mac 输入源与首字。这里只验证本机切换。"
        case .tests: return "逐项检查本机能力。不会自动锁屏，也不保存采集内容。"
        case .history: return "仅保留本次运行的记录。手势是否跟手需要现场观察。"
        }
    }
}

struct LabView:View {
    @StateObject private var run = Session()
    @StateObject private var probes = Diagnostics()
    @StateObject private var receiver = LiveReceiver()
    @LocalState private var page:Page = .touch
    @LocalState private var confirm = false
    @LocalState private var check = ""
    private let poll = Timer.publish(every:0.25,on:.main,in:.common).autoconnect()
    private func stopInput(_ reason: GestureFinish) {
        confirm = false
        run.stop(reason)
        run.direct = false
        if receiver.stage != .off { receiver.stop() }
    }
    var body: some View {
        HStack(spacing:0) {
            VStack(alignment:.leading,spacing:7) {
                HStack(spacing:10) {
                    Glyph()
                    VStack(alignment:.leading,spacing:1) {
                        Text("触界").font(.title2.bold())
                        Text("手势实验室").font(.subheadline).foregroundStyle(dim)
                    }
                }.padding(.bottom,27).padding(.leading,10)
                ForEach(Page.allCases,id:\.self) { p in
                    Button {
                        guard p != page else { return }
                        if page == .tablet || p == .tablet {
                            stopInput(.removed)
                            run.resetSurface()
                        } else if page == .touch && run.direct { run.toggle() }
                        page = p
                    } label: {
                        HStack(spacing:11) {
                            Image(systemName:p.icon).font(.system(size:15)).frame(width:21)
                            Text(p.rawValue).fontWeight(.medium)
                            Spacer()
                        }.frame(height:38).padding(.horizontal,12)
                        .background(page == p ? sea.opacity(0.11) : Color.clear,in:RoundedRectangle(cornerRadius:9))
                        .foregroundStyle(page == p ? sea : ink)
                        .contentShape(Rectangle())
                    }.buttonStyle(.plain).disabled((run.running && page != .tablet) || probes.running)
                }
                Spacer()
                VStack(alignment:.leading,spacing:7) {
                    Label(receiver.stage == .off ? "未开启联调" : receiver.stage == .connected ? "平板已连接" : "等待配对",
                          systemImage:receiver.stage == .off ? "lock.shield" : "wifi").foregroundStyle(sea)
                    Text(DockBridge.version).monospacedDigit()
                    Text("测试版  /  v\(labVersion)").foregroundStyle(dim)
                }.font(.callout).padding(.leading,11)
            }.padding(.horizontal,16).padding(.top,44).padding(.bottom,26)
                .frame(width:193).background(.white)
            Divider()
            VStack(alignment:.leading,spacing:18) {
                HStack {
                    VStack(alignment:.leading,spacing:6) {
                        Text(page.rawValue).font(.system(size:25,weight:.semibold))
                        if page == .touch && run.needsGestureAccess {
                            Label("缺少手势权限 · \(GestureAccessError.settingsPath)",systemImage:"lock.fill")
                                .font(.callout.weight(.medium)).foregroundStyle(ink)
                                .fixedSize(horizontal:false,vertical:true)
                        } else if page == .touch {
                            Text(run.vertical ? "当前只测上下滑动。左右滑动请选「左右 · 空间」。" :
                                    "当前只测左右滑动。上下滑动请选「上下 · 窗口」。").foregroundStyle(dim)
                        } else {
                            Text(page.hint).foregroundStyle(dim)
                        }
                    }
                    Spacer()
                    if page == .touch {
                        if run.needsGestureAccess {
                            Button("打开设置") {
                                if let url = URL(string:"x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                                    NSWorkspace.shared.open(url)
                                }
                            }
                            Button("重新检查") { run.recheckGestureAccess() }
                        }
                        Button {
                            if run.direct { run.toggle() } else { confirm = true }
                        } label: {
                            Label(run.direct ? "退出实测" : "开启实测",systemImage: run.direct ? "pause.circle" : "play.circle")
                        }.controlSize(.large).buttonStyle(.borderedProminent)
                            .tint(run.direct ? .orange : sea).disabled(run.running)
                    }
                }
                switch page {
                case .touch: Gestures(run:run)
                case .tablet: LivePanel(run:run, receiver:receiver)
                case .keys: InputPanel(run:run)
                case .tests: ProbePanel(probes:probes)
                case .history:
                    Button("运行事件自检") {
                        do { check = "成功构造并读回 \(try DockBridge.check()) 个事件，未发送给系统。" }
                        catch { check = error.localizedDescription }
                        run.log(check)
                    }.controlSize(.large)
                    ScrollView {
                        Text((run.record.isEmpty ? "暂无手势或输入法记录" : run.record.joined(separator:"\n\n")) + "\n\n" + probes.summary)
                            .frame(maxWidth:.infinity,alignment:.leading).textSelection(.enabled)
                    }.padding(18).background(.white,in:RoundedRectangle(cornerRadius:14))
                    HStack {
                        Text("不含试打文字、屏幕图像或音频").foregroundStyle(dim)
                        Spacer()
                        Button("导出记录…") { run.save(probes.summary) }.buttonStyle(.borderedProminent)
                    }
                }
                Spacer(minLength:0)
            }.padding(.horizontal,28).padding(.bottom,8).padding(.top,38)
                .frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.topLeading).background(fog)
        }
        .foregroundStyle(ink)
        .alert("向当前 Mac 桌面发送手势？",isPresented:$confirm) {
            Button("取消",role:.cancel) {}
            Button("确认开启") { if page == .touch && !run.direct { run.toggle() } }
        } message: { Text("实测需要手势控制权限，可在「\(GestureAccessError.settingsPath)」中核对。开启后，拖动和回放可能切换空间或打开调度中心。按 Esc 可取消当前动作。") }
        .onReceive(NotificationCenter.default.publisher(for:NSApplication.didBecomeActiveNotification)) { _ in
            run.recheckGestureAccess()
        }
        .onReceive(NotificationCenter.default.publisher(for:NSApplication.didResignActiveNotification)) { _ in
            if run.trackingPointer { run.stop(.focus) }
        }
        .onReceive(poll) { _ in if page != .tablet { run.checkTimeout() } }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for:NSWorkspace.activeSpaceDidChangeNotification)) { _ in run.observeChange() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for:NSWorkspace.screensDidSleepNotification)) { _ in stopInput(.sleep) }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for:NSWorkspace.willSleepNotification)) { _ in stopInput(.sleep) }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for:NSWorkspace.sessionDidResignActiveNotification)) { _ in stopInput(.inactive) }
        .onReceive(DistributedNotificationCenter.default().publisher(for:Notification.Name("com.apple.screenIsLocked")).receive(on:RunLoop.main)) { _ in
            stopInput(.inactive)
        }
        .onReceive(NotificationCenter.default.publisher(for:NSApplication.willTerminateNotification)) { _ in stopInput(.closing); probes.stop() }
        .onDisappear { stopInput(.closing); probes.stop() }
        .onExitCommand {
            if page == .tablet { stopInput(.stopped) } else { run.stop() }
            if probes.running { probes.stop() }
        }
    }
}

private struct Gestures: View {
    @ObservedObject var run:Session
    @LocalState private var positive = false
    var body: some View {
        VStack(alignment:.leading,spacing:14) {
            HStack {
                Picker("方向",selection:$run.vertical) {
                    Text("左右 · 空间").tag(false)
                    Text("上下 · 窗口").tag(true)
                }.labelsHidden().pickerStyle(.segmented).frame(width:240)
                Spacer()
                if !run.vertical {
                    Toggle("按松手前一帧判定",isOn:$run.useHeldFrame).toggleStyle(.checkbox)
                        .help("仅用于对照。按最后一次按住时的进度判定，可能忽略松手瞬间的回拉。")
                }
                Toggle("反转系统方向",isOn:$run.flipped).toggleStyle(.checkbox)
            }.disabled(run.running)
            MotionSurface(run:run, meter:run.meter).frame(minHeight:205,maxHeight:310)
            HStack(spacing:12) {
                Picker("示例",selection:$positive) {
                    Text(run.vertical ? "上滑" : "左滑").tag(false)
                    Text(run.vertical ? "下滑" : "右滑").tag(true)
                }.labelsHidden().frame(width:76).disabled(run.running)
                Button("半程停留再退回") { run.play(.example(right:positive,commit:false)) }.disabled(run.running)
                Button(run.vertical ? "完成纵滑" : "完整切换") { run.play(.example(right:positive,commit:true)) }.disabled(run.running)
                Spacer()
                Button("停止") { run.stop() }.disabled(!run.running)
                    .keyboardShortcut(.cancelAction)
            }.controlSize(.large)
            HStack(spacing:10) {
                Image(systemName:"ipad.landscape").font(.title2).foregroundStyle(sea)
                VStack(alignment:.leading,spacing:4) {
                    Text("小米平板轨迹").fontWeight(.medium)
                    Text(run.imported.map { "横滑 · \($0.samples.count) 个点 · \($0.duration) ms" } ?? "可载入安卓端保存的横滑 TSV 文件")
                        .font(.callout).foregroundStyle(dim)
                }
                Spacer()
                Button("载入…") { run.read() }.disabled(run.running)
                Button("回放") { if let t = run.imported { run.vertical = false; run.play(t,imported:true) } }
                    .disabled(run.imported == nil || run.running)
            }.padding(15).background(.white,in:RoundedRectangle(cornerRadius:12))
            HStack(alignment:.top,spacing:8) {
                Image(systemName:"info.circle").foregroundStyle(sea)
                Text(run.detail).font(.callout).foregroundStyle(dim)
                    .fixedSize(horizontal:false,vertical:true)
            }.frame(minHeight:32,alignment:.top)
            if !run.running && run.frames > 0 && run.live {
                HStack {
                    Text("现场观察").fontWeight(.medium)
                    ForEach(["符合预期","无响应","方向相反","回弹或误切"],id:\.self) { result in
                        Button(result) { run.verdict = result; run.log("现场判定 · \(result)") }
                            .disabled(run.verdict == result)
                    }
                }
            }
        }
    }

}

struct MotionSurface: View {
    @ObservedObject var run: Session
    @ObservedObject var meter: MotionMeter
    var tablet = false
    private var vertical: Bool { tablet ? run.tabletVertical : run.vertical }
    private var hint: String {
        if tablet { return run.tabletRunning ? (vertical ? "上下 · 窗口" : "左右 · 空间") : "三指滑动，或在共享画面上点按、拖动与捏合" }
        if run.playing { return "正在回放 · 按 Esc 取消" }
        return run.running ? "松手时，达到一半完成，否则取消" : "从中间按住触控板或鼠标，向\(vertical ? "上或下" : "左或右")拖动"
    }
    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            let span = vertical ? h * 0.32 : w * 0.39
            let reading = meter.reading
            let distance = run.trackingPointer ? run.pointerTravel : reading.fraction * span
            ZStack {
                SurfaceGrid(vertical:vertical,span:span).equatable()
                VStack(alignment:.leading) {
                    HStack {
                        Circle().fill(run.direct ? Color.orange : aqua).frame(width:8,height:8)
                        Text(run.direct ? "实测 · 会控制桌面" : "预演 · 不控制桌面").fontWeight(.medium)
                        Spacer()
                        Text("\(reading.percent)%").font(.system(size:25,weight:.medium,design:.rounded)).monospacedDigit()
                    }
                    Spacer()
                    HStack {
                        Text(hint)
                        Spacer()
                        Text("\(tablet && !run.running && reading.frames == 0 ? "等待触控" : reading.label)  ·  \(reading.frames) 次事件").monospacedDigit()
                    }.font(.callout)
                }.padding(18).foregroundStyle(.white)
                HStack(spacing:6) {
                    ForEach([24,35,31,20],id:\.self) { len in
                        Capsule().fill(aqua).frame(width:7,height:CGFloat(len))
                    }
                }.shadow(color:aqua.opacity(0.4),radius:10)
                    .offset(x:vertical ? 0 : distance,y:vertical ? distance : 0)
            }
            .background(LinearGradient(colors:[ink,Color(red:0.035,green:0.26,blue:0.25)],startPoint:.topLeading,endPoint:.bottomTrailing))
            .clipShape(RoundedRectangle(cornerRadius:18))
            .overlay { if !tablet { DragInput(run:run,span:span) } }
            .transaction { $0.animation = nil }
        }
    }
}

private struct SurfaceGrid: View, Equatable {
    let vertical: Bool
    let span: CGFloat
    var body: some View {
        Canvas { context, size in
            var dots = Path()
            for x in stride(from:18.0,to:size.width,by:20.0) {
                for y in stride(from:18.0,to:size.height,by:20.0) {
                    dots.addEllipse(in:CGRect(x:x,y:y,width:1.5,height:1.5))
                }
            }
            context.fill(dots,with:.color(.white.opacity(0.13)))
            for l in -2...2 {
                let t = span * CGFloat(l) / 2
                let rect = vertical
                    ? CGRect(x:size.width/2-26,y:size.height/2+t,width:52,height:1)
                    : CGRect(x:size.width/2+t,y:size.height/2-27,width:1,height:54)
                context.fill(Path(rect),with:.color(.white.opacity(l == 0 ? 0.5 : 0.24)))
            }
        }
    }
}
