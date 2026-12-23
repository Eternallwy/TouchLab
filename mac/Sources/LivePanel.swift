import AppKit
import SwiftUI

struct LivePanel: View {
    @ObservedObject var run: Session
    @ObservedObject var receiver: LiveReceiver

    private var title: String {
        switch receiver.stage {
        case .off: return "等待开始"
        case .joining: return "正在接入私网"
        case .inviting: return "等待平板扫码"
        case .pending: return "平板请求连接"
        case .connected: return "已连接  ·  " + receiver.peer
        }
    }

    var body: some View {
        VStack(alignment:.leading, spacing:15) {
            HStack(spacing:14) {
                Image(systemName:receiver.stage == .off ? "wifi" : "ipad.landscape")
                    .font(.title2).foregroundStyle(sea)
                    .frame(width:44,height:44).background(fog,in:Circle())
                VStack(alignment:.leading, spacing:4) {
                    Text(title).font(.title3.weight(.semibold)).monospacedDigit()
                    Text(receiver.note)
                        .font(.callout).foregroundStyle(dim).fixedSize(horizontal:false, vertical:true)
                    if let status = receiver.meshStatus {
                        Text(status).font(.caption).monospacedDigit().foregroundStyle(sea)
                            .fixedSize(horizontal:false,vertical:true)
                    }
                }
                Spacer(minLength:8)
                if receiver.stage == .off {
                    Button {
                        run.resetSurface()
                        receiver.start(run)
                    } label: {
                        Label("开始配对",systemImage:"qrcode")
                    }.buttonStyle(.borderedProminent).tint(sea)
                } else {
                    Button { receiver.stop() } label: {
                        Label(receiver.stage == .connected ? "停止联调" : "停止配对", systemImage:"stop.circle")
                    }.keyboardShortcut(.cancelAction).help("停止接收并退出实测。窗口激活时可按 Esc。")
                }
            }.controlSize(.large).padding(16).background(.white,in:RoundedRectangle(cornerRadius:14))
            switch receiver.stage {
            case .off: instructions
            case .joining:
                ProgressView("正在注册本次私网节点…")
                    .frame(maxWidth:.infinity,minHeight:200)
            case .inviting: invitation
            case .pending: approval(receiver.invitationID)
            case .connected:
                ConnectedPad(run:run,receiver:receiver,id:receiver.invitationID)
                    .id(receiver.invitationID)
            }
        }
        .onDisappear {
            if receiver.stage != .off { receiver.stop() }
        }
        .onReceive(NotificationCenter.default.publisher(for:NSWindow.willCloseNotification)) { note in
            guard receiver.stage != .off, let window = note.object as? NSWindow,
                  window.canBecomeMain, !window.isSheet, !(window is NSPanel) else { return }
            receiver.stop()
        }
    }

    private func instruction(_ icon: String, _ heading: String, _ body: String) -> some View {
        HStack(alignment:.top,spacing:18) {
            Image(systemName:icon).font(.system(size:21)).foregroundStyle(sea)
                .frame(width:40,height:40).background(fog,in:RoundedRectangle(cornerRadius:11))
            VStack(alignment:.leading,spacing:6) {
                Text(heading).font(.headline)
                Text(body).foregroundStyle(dim).fixedSize(horizontal:false,vertical:true)
            }
        }
    }

    private var instructions: some View {
        VStack(alignment:.leading,spacing:20) {
            instruction("qrcode.viewfinder","用平板扫码",
                        "点击「开始配对」，在平板的「实时手势」页扫码并请求连接。核对后，在本机允许连接。")
            Divider()
            instruction("display","先共享，再预演",
                        "把触界窗口放在共享屏幕上，点击「共享画面」。在平板上轻点、长按拖动或双指滑动，观察 Mac 面板上的位置与动作。")
            Divider()
            instruction("rectangle.on.rectangle","再试真实桌面",
                        "在 Mac 单独开启实测。单指滑动移指针，长按再拖动。双指滚动或缩放应用内容，三指横滑切换桌面。")
        }.padding(22).frame(maxWidth:.infinity,alignment:.leading)
            .background(.white,in:RoundedRectangle(cornerRadius:14))
    }

    // Two rows of four groups make manual entry possible without copying
    // the shared secret to a system or cloud clipboard.
    private var groupedKey: String {
        let key = Array(receiver.code.uppercased())
        guard key.count == 32 else { return "—" }
        return [0,16].map { offset in
            (0..<4).map { index in
                let i = offset + index*4
                return String(key[i..<(i+4)])
            }.joined(separator:"  ")
        }.joined(separator:"\n")
    }

    private var invitation: some View {
        HStack(spacing:24) {
            if let qr = receiver.qr {
                Image(nsImage:qr).interpolation(.none).resizable()
                    .aspectRatio(1,contentMode:.fit).frame(width:244,height:244)
                    .accessibilityLabel("本次连接的限时配对码").privacySensitive()
            }
            VStack(alignment:.leading,spacing:12) {
                Text("平板「实时手势」→「扫码配对」").font(.headline)
                if receiver.mesh != nil {
                    Text("扫码后核对本次私网连接。无法扫码时，可复制完整配对码。")
                        .foregroundStyle(dim).fixedSize(horizontal:false,vertical:true)
                    Button { receiver.copyInvitation() } label: {
                        Label("复制完整配对码",systemImage:"doc.on.doc")
                    }
                } else {
                    localCode
                }
                Label("请勿分享配对码或截图",systemImage:"lock.shield")
                    .font(.callout).foregroundStyle(sea)
            }.frame(maxWidth:.infinity,alignment:.leading)
        }.padding(22).background(.white,in:RoundedRectangle(cornerRadius:14))
    }

    @ViewBuilder private var localCode: some View {
        Text("核对地址后点「请求连接」。也可手动输入下方两项。")
            .foregroundStyle(dim).fixedSize(horizontal:false,vertical:true)
        VStack(alignment:.leading,spacing:6) {
            Text("Mac 地址和端口").font(.callout).foregroundStyle(dim)
            Text(receiver.address).font(.system(size:18,weight:.medium,design:.monospaced))
        }
        VStack(alignment:.leading,spacing:6) {
            Text("本次配对密钥 · 32 位").font(.callout).foregroundStyle(dim)
            Text(groupedKey).font(.system(size:17,weight:.medium,design:.monospaced))
                .lineSpacing(4).fixedSize().privacySensitive()
        }
    }

    private func approval(_ id: UUID) -> some View {
        VStack(alignment:.leading,spacing:16) {
            Label("来自平板的连接请求",systemImage:"ipad.landscape").font(.headline).foregroundStyle(sea)
            Text(receiver.peer).font(.system(size:24,weight:.semibold,design:.monospaced))
            Text("只接受你刚在平板上发起的请求。允许后先进入预演，画面共享和实测须在 Mac 上分别开启。")
                .foregroundStyle(dim).fixedSize(horizontal:false,vertical:true)
            HStack {
                Spacer()
                Button("拒绝并停止") { receiver.stop() }
                Button("允许连接") { receiver.approve(id) }
                    .buttonStyle(.borderedProminent).tint(sea)
            }.controlSize(.large)
        }.padding(22).background(.white,in:RoundedRectangle(cornerRadius:14))
    }
}

private struct ConnectedPad: View {
    @ObservedObject var run: Session
    @ObservedObject var receiver: LiveReceiver
    let id: UUID
    @LocalState private var confirm = false

    var body: some View {
        VStack(alignment:.leading,spacing:12) {
            ShareControls(video:receiver.video,receiver:receiver,id:id)
            HStack(spacing:10) {
                Toggle("反转滑动方向",isOn:$run.flipped).toggleStyle(.checkbox).disabled(run.running)
                Spacer()
                if run.needsGestureAccess {
                    Button("打开设置") {
                        if let url = URL(string:"x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    Button("重新检查") { run.recheckGestureAccess() }
                } else {
                    Button("取消本轮") { receiver.cancelGesture() }.disabled(!run.tabletRunning && !receiver.pointing)
                }
                Button {
                    if run.direct {
                        receiver.cancelGesture()
                        if run.direct { run.toggle(); receiver.modeChanged() }
                    } else { confirm = true }
                } label: {
                    Label(run.direct ? "退出实测" : "开启实测",
                          systemImage:run.direct ? "pause.circle" : "play.circle")
                }.buttonStyle(.borderedProminent).tint(run.direct ? .orange : sea)
                    .disabled((run.running || receiver.pointing) && !run.direct)
            }.controlSize(.large)
            PadFeedback(run:run,meter:receiver.pointerMeter)
                .frame(minHeight:142,maxHeight:224)
            Label(receiver.stats.isEmpty ? "等待平板发送手势" : receiver.stats,systemImage:"waveform.path.ecg")
                .monospacedDigit().foregroundStyle(sea)
            if run.needsGestureAccess {
                Label("请核对「\(GestureAccessError.settingsPath)」中的触界权限，返回后点「重新检查」。",systemImage:"lock.fill")
                    .font(.callout).fixedSize(horizontal:false,vertical:true)
            } else {
                Text(run.running ? "进度达到一半后松手可完成，回到起点后松手可取消。" :
                     receiver.pointerMeter.reading == nil ? run.detail :
                     (run.direct ? "实测中。请核对目标应用的响应。点「停止联调」可断开。" : "圆点表示触控位置。确认位置正确后，可在本机开启实测。"))
                    .font(.callout).foregroundStyle(dim).fixedSize(horizontal:false,vertical:true)
            }
        }
        .alert("允许这台平板控制 Mac 桌面？", isPresented:$confirm) {
            Button("取消",role:.cancel) {}
            Button("确认开启") { receiver.confirmLive(id) }
        } message: {
            Text("平板 \(receiver.peer) 可用三指切换空间和查看窗口。共享期间还可在画面上点击、移动鼠标、拖动、滚动和缩放应用内容。点击「停止联调」可立即断开。")
        }
    }
}

// Only this area follows pointer updates. The map uses percentages of the
// shared display so a preview never has to move the physical mouse.
private struct PadFeedback: View {
    @ObservedObject var run: Session
    @ObservedObject var meter: PointerMeter
    var body: some View {
        if let reading = meter.reading {
            let p = reading.sample
            let moving = p.action == .drag || p.action == .move
            let scale = p.action == .pinch ? Double(p.u) / 100_000 : 1
            VStack(alignment:.leading,spacing:9) {
                HStack {
                    Label(run.direct ? "实测 · 会控制桌面" : "预演 · 不控制桌面",
                          systemImage:run.direct ? "cursorarrow.click" : "hand.point.up")
                        .foregroundStyle(run.direct ? Color.orange : aqua)
                    Spacer()
                    Text(p.action.title + " · " + reading.phase).fontWeight(.medium)
                }
                GeometryReader { proxy in
                    let w = max(1,proxy.size.width-18), h = max(1,proxy.size.height-18)
                    let a = CGPoint(x:9+w*CGFloat(p.x)/100_000,y:9+h*CGFloat(p.y)/100_000)
                    let b = moving ? CGPoint(x:9+w*CGFloat(p.u)/100_000,y:9+h*CGFloat(p.v)/100_000) : a
                    let ring = min(54,max(13,27*scale))
                    ZStack(alignment:.topLeading) {
                        RoundedRectangle(cornerRadius:8).fill(.white.opacity(0.06))
                        if moving {
                            Path { path in path.move(to:a); path.addLine(to:b) }
                                .stroke(aqua.opacity(0.72),style:StrokeStyle(lineWidth:2,dash:[4,4]))
                            Circle().stroke(aqua,lineWidth:1).frame(width:10,height:10).position(a)
                        }
                        if p.action == .pinch {
                            Circle().stroke(aqua,lineWidth:1.5).frame(width:ring,height:ring).position(b)
                        }
                        Circle().fill(aqua).frame(width:14,height:14).position(b)
                    }.clipped()
                }
                Text(caption(p)).font(.callout).monospacedDigit()
            }.padding(16).foregroundStyle(.white).background(ink,in:RoundedRectangle(cornerRadius:16))
        } else {
            MotionSurface(run:run,meter:run.meter,tablet:true)
        }
    }
    private func caption(_ p: PointerPayload) -> String {
        switch p.action {
        case .pinch: return String(format:"捏合比例 %.2f× · 由目标应用处理",Double(p.u)/100_000)
        case .scroll: return String(format:"手指位移  横向 %+.1f%%    纵向 %+.1f%%",Double(p.u)/1000,Double(p.v)/1000)
        default: return String(format:"画面位置  横向 %.1f%%    纵向 %.1f%%",Double(p.u)/1000,Double(p.v)/1000)
        }
    }
}

private struct ShareControls: View {
    @ObservedObject var video: VideoShare
    let receiver: LiveReceiver
    let id: UUID
    @LocalState private var prompt = false
    @LocalState private var approved = [VideoShare.Screen]()
    @LocalState private var first: CGDirectDisplayID = 0

    var body: some View {
        VStack(alignment:.leading,spacing:6) {
            if video.sharing {
                HStack {
                    Label(video.note,systemImage:"display").font(.headline).foregroundStyle(sea)
                        .lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button("停止共享") { video.stop() }.controlSize(.large)
                }
                Text(video.stats).monospacedDigit().foregroundStyle(dim).font(.callout)
            } else {
                if video.subscribed {
                    HStack(spacing:10) {
                        if video.screens.isEmpty {
                            Text("未检测到可共享的屏幕").foregroundStyle(dim)
                        } else {
                            Picker("画面",selection:$video.selected) {
                                ForEach(video.screens) { screen in Text(screen.name).tag(screen.id) }
                            }.frame(maxWidth:260)
                        }
                        if video.screens.count > 1 {
                            Toggle("允许平板切屏",isOn:$video.allowSwitch).toggleStyle(.checkbox)
                        }
                        Spacer(minLength:0)
                        if video.permissionNeeded {
                            Button("录屏设置") {
                                if let url = URL(string:"x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                                    NSWorkspace.shared.open(url)
                                }
                            }
                        }
                        Button("共享画面") {
                            approved = video.scope
                            first = video.selected
                            prompt = true
                        }.buttonStyle(.borderedProminent).tint(sea).disabled(video.scope.isEmpty)
                    }
                }
                Text(video.note).font(.callout).foregroundStyle(dim).fixedSize(horizontal:false,vertical:true)
            }
        }
        .padding(12).frame(maxWidth:.infinity,alignment:.leading)
        .background(.white,in:RoundedRectangle(cornerRadius:12))
        .alert("将画面共享给平板 \(receiver.peer)？",isPresented:$prompt) {
            Button("取消",role:.cancel) {}
            Button("确认共享") {
                guard receiver.stage == .connected, receiver.invitationID == id else { return }
                video.start(approved,first:first)
            }
        } message: {
            Text((approved.count > 1 ? "平板可在这些屏幕之间切换：" : "仅共享：")
                 + approved.map(\.name).joined(separator:"、")
                 + "。整个屏幕和通知均可见。本机屏幕保持显示，不传声音。此操作不会改变手势实测状态。")
        }
    }
}
