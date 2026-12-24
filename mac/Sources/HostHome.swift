import SwiftUI
import Combine
import AppKit
import ApplicationServices

private let brandTint = Color(red:46/255,green:196/255,blue:182/255)
private let buttonInk = Color(red:14/255,green:16/255,blue:19/255)

private struct BrandButton: ButtonStyle {
    @Environment(\.isEnabled) var enabled
    var large = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size:large ? 14 : 13,weight:.semibold))
            .foregroundStyle(enabled ? buttonInk : .secondary)
            .padding(.horizontal,large ? 25 : 14).frame(height:large ? 36 : 29)
            .background(enabled ? brandTint : Color.secondary.opacity(0.12),in:RoundedRectangle(cornerRadius:7))
            .opacity(configuration.isPressed ? 0.72 : 1)
    }
}

struct HostHome: View {
    @StateObject private var shell = HostMenu()
    var body: some View {
        HostContent(shell:shell,receiver:shell.receiver,video:shell.receiver.video)
            .background(HostAccessor(shell:shell))
            .preferredColorScheme(shell.light)
    }
}

private struct HostContent: View {
    @ObservedObject var shell: HostMenu
    @ObservedObject var receiver: LiveReceiver
    @ObservedObject var video: VideoShare
    @Environment(\.colorScheme) var scheme
    @LocalState private var now = Date()
    @LocalState private var confirmStop = false
    private let pulse = Timer.publish(every:1,on:.main,in:.common).autoconnect()
    private var dark: Bool { scheme == .dark }
    private var accent: Color { dark ? brandTint : Color(red:0.04,green:0.42,blue:0.39) }
    private var base: Color { dark ? Color(red:0.125,green:0.137,blue:0.157) : Color(red:0.961,green:0.965,blue:0.973) }
    private var surface: Color { dark ? Color(red:0.164,green:0.18,blue:0.21) : .white }

    var body: some View {
        let _ = now
        VStack(spacing:0) {
            header
            switch receiver.stage {
            case .off: idle
            case .joining:
                VStack(spacing:18) {
                    ProgressView()
                    Text("正在准备连接…").font(.title2.weight(.semibold))
                    Text(receiver.note).foregroundStyle(.secondary)
                    Button("取消",action:shell.stop)
                }.padding(36)
            case .inviting: invite
            case .pending: authorization(manage:false)
            case .connected:
                if let product = receiver.product {
                    if shell.page == .manage { authorization(manage:true) }
                    else { ActiveHost(shell:shell,product:product,video:video,session:shell.session) }
                }
            }
        }
        .frame(width:474)
        .background(base)
        .tint(accent)
        .onReceive(pulse) { now = $0 }
        .onReceive(NotificationCenter.default.publisher(for:NSApplication.didBecomeActiveNotification)) { _ in
            now = Date()
        }
        .onChange(of:receiver.stage) { _,_ in confirmStop = false }
        .background {
            if receiver.stage != .off {
                Button("停止",action:shell.stop).keyboardShortcut(".",modifiers:[.command,.control,.option]).hidden()
            }
        }
        .alert("停止共享所有屏幕？",isPresented:$confirmStop) {
            Button("取消",role:.cancel) {}
            Button("停止共享",role:.destructive,action:shell.stop)
        } message: { Text("Pad 将与这台 Mac 断开，再次连接需要重新扫码。") }
    }

    private var header: some View {
        ZStack {
            HStack(spacing:6) {
                Image(nsImage:NSApp.applicationIconImage).resizable().frame(width:23,height:23)
                Text("触界").fontWeight(.semibold)
            }
            HStack(spacing:13) {
                Spacer()
                Button { shell.light = dark ? .light : .dark } label: {
                    Image(systemName:dark ? "sun.max" : "moon")
                }.help("切换明暗外观")
                if receiver.stage == .off {
                    Button(action:shell.settings) { Image(systemName:"gearshape") }.help("设置")
                }
            }.buttonStyle(.plain).foregroundStyle(.secondary)
        }.frame(height:46).padding(.horizontal,18)
    }

    private func tile(_ icon: String, large: Bool = false) -> some View {
        Image(systemName:icon).font(.system(size:large ? 27 : 16,weight:.medium))
            .foregroundStyle(accent).frame(width:large ? 58 : 34,height:large ? 58 : 34)
            .background(brandTint.opacity(0.14),in:RoundedRectangle(cornerRadius:large ? 16 : 9))
    }

    private func row(_ icon: String,_ title: String,_ detail: String) -> some View {
        HStack(spacing:13) {
            tile(icon)
            VStack(alignment:.leading,spacing:4) {
                Text(title).fontWeight(.semibold)
                Text(detail).font(.system(size:12)).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            }
            Spacer()
        }
    }

    @ViewBuilder private var idle: some View {
        switch shell.page {
        case .welcome,.home:
            VStack(spacing:14) {
                Image(nsImage:NSApp.applicationIconImage).resizable().frame(width:86,height:86)
                Text("用 Pad 操作这台 Mac").font(.system(size:25,weight:.semibold))
                Text("扫码连接，让熟悉的桌面触手可及。").foregroundStyle(.secondary)
                VStack(spacing:19) {
                    row("display.2","选中哪块屏，就控制哪块屏","不必先把鼠标移过去。")
                    row("keyboard","直接用 Pad 键盘输入","点按支持的输入框，按习惯打字。")
                    row("lock.shield","每次连接由你确认","随时从菜单栏停止共享。")
                }.padding(.vertical,12).frame(width:315)
                if !shell.error.isEmpty { Text(shell.error).foregroundStyle(.secondary) }
                if shell.page == .welcome {
                    Button("开始设置",action:shell.access).buttonStyle(BrandButton(large:true))
                } else {
                    Button(action:shell.begin) { Label("发起连接",systemImage:"qrcode") }
                        .buttonStyle(BrandButton(large:true)).keyboardShortcut("n")
                    Button("检查权限",action:shell.access).buttonStyle(.link)
                }
            }.padding(.horizontal,32).padding(.bottom,30)
        case .access:
            permissions
        case .help:
            VStack(spacing:21) {
                Text("连接你的 Pad").font(.title.weight(.semibold))
                row("qrcode","在这里发起连接","在 Pad 打开触界，扫描 Mac 上的新二维码。")
                row("ipad","选择屏幕和权限","要使用手势和键盘，请在 Mac 选择「允许控制」。")
                row("stop.circle","随时停止共享","点菜单栏的「停止」，或按 ⌃⌥⌘ .。")
                Button("发起连接",action:shell.begin).buttonStyle(BrandButton())
            }.padding(28)
        case .settings:
            HostPreferences(shell:shell)
        case .ended,.manage:
            VStack(spacing:16) {
                tile("checkmark.shield",large:true)
                Text("连接已结束").font(.title2.weight(.semibold))
                Text(receiver.note).multilineTextAlignment(.center).foregroundStyle(.secondary)
                HStack {
                    Button("返回") { shell.page = .home }
                    Button("发起新连接",action:shell.begin).buttonStyle(BrandButton())
                }.padding(.top,7)
            }.padding(30)
        }
    }

    private var permissions: some View {
        let record = CGPreflightScreenCaptureAccess()
        let events = CGPreflightPostEventAccess()
        let ax = AXIsProcessTrusted()
        return VStack(alignment:.leading,spacing:18) {
            Text("检查访问权限").font(.system(size:23,weight:.semibold))
            Text("只有你确认共享后，Pad 才能看到选中的屏幕。").foregroundStyle(.secondary)
            VStack(spacing:14) {
                permission("display","屏幕与系统音频录制","共享画面，不申请麦克风。",record) {
                    DispatchQueue.global().async { _ = CGRequestScreenCaptureAccess() }
                    settings("ScreenCapture")
                }
                Divider()
                permission("cursorarrow","控制桌面",events ? "发送点按、拖动与手势。" : GestureAccessError.settingsPath,events) {
                    _ = CGRequestPostEventAccess()
                    if ProcessInfo.processInfo.operatingSystemVersion.majorVersion < 27 {
                        settings("Accessibility")
                    } else if let url = URL(string:"x-apple.systempreferences:com.apple.preference.security?Privacy") {
                        NSWorkspace.shared.open(url)
                    }
                }
                Divider()
                permission("keyboard","辅助功能","确认目标窗口和普通输入框。",ax) { settings("Accessibility") }
            }.padding(16).background(surface,in:RoundedRectangle(cornerRadius:11))
            Text("如系统提示重新打开应用，请退出触界后重开。仅查看只需要录屏权限。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            HStack {
                Button("返回") { shell.page = .home }
                Spacer()
                Button(record ? "发起连接" : "重新检查") {
                    if record { shell.begin() } else { now = Date() }
                }.buttonStyle(BrandButton())
            }
        }.padding(.horizontal,27).padding(.bottom,24)
    }

    private func settings(_ area: String) {
        if let url = URL(string:"x-apple.systempreferences:com.apple.preference.security?Privacy_"+area) {
            NSWorkspace.shared.open(url)
        }
    }
    private func permission(_ icon:String,_ title:String,_ detail:String,_ ok:Bool,
                            action:@escaping()->Void) -> some View {
        HStack {
            row(icon,title,detail)
            if ok { Label("已允许",systemImage:"checkmark.circle.fill").foregroundStyle(accent).font(.caption) }
            else { Button("打开设置",action:action) }
        }
    }

    private var invite: some View {
        let left = receiver.secondsRemaining
        return VStack(spacing:13) {
            Text("连接这台 Mac").font(.system(size:23,weight:.semibold))
            Text("打开 Pad 上的触界，扫描下方二维码。").foregroundStyle(.secondary)
            ZStack {
                Circle().stroke(brandTint.opacity(0.18),lineWidth:6)
                Circle().trim(from:0,to:Double(left)/120)
                    .stroke(brandTint,style:StrokeStyle(lineWidth:6,lineCap:.round)).rotationEffect(.degrees(-90))
                if let qr = receiver.qr {
                    Image(nsImage:qr).interpolation(.none).resizable().frame(width:209,height:209)
                        .clipShape(RoundedRectangle(cornerRadius:8)).privacySensitive()
                }
            }.frame(width:306,height:306).padding(.vertical,6)
            Label(String(format:"%02d:%02d 后失效",left/60,left%60),systemImage:"clock").monospacedDigit()
            Divider().padding(.top,5)
            HStack {
                Label("仅限本次，连接需要你确认",systemImage:"lock").foregroundStyle(.secondary).font(.caption)
                Spacer()
                Button("取消",action:shell.stop).keyboardShortcut(.cancelAction)
            }
        }.padding(.horizontal,28).padding(.bottom,20)
    }

    private func screenTile(_ screen: VideoShare.Screen) -> some View {
        let selected = shell.selected.contains(screen.id)
        let builtin = screen.builtin
        return Button {
            if selected { shell.selected.remove(screen.id) } else { shell.selected.insert(screen.id) }
        } label: {
            VStack(spacing:5) {
                ZStack(alignment:.bottom) {
                    if let preview = NSImage(named:"DisplayPreview") {
                        Image(nsImage:preview).resizable()
                            .frame(width:builtin ? 90 : 102,height:56)
                            .overlay(RoundedRectangle(cornerRadius:3).stroke(.black,lineWidth:3))
                    } else { Image(systemName:builtin ? "laptopcomputer" : "display").font(.system(size:43)) }
                    Rectangle().fill(.gray).frame(width:builtin ? 104 : 35,height:4).offset(y:builtin ? 4 : 9)
                }.frame(height:70).padding(.bottom,5)
                Text(builtin ? "内建屏" : (video.screens.filter{ !$0.builtin }.count > 1 ? screen.name : "外接屏"))
                    .fontWeight(.semibold).lineLimit(1)
                Text("\(Int(screen.pixels.width)) × \(Int(screen.pixels.height))").font(.caption).foregroundStyle(.secondary)
            }.frame(maxWidth:.infinity).frame(height:144)
                .background(selected ? brandTint.opacity(dark ? 0.16 : 0.12) : surface,in:RoundedRectangle(cornerRadius:10))
                .overlay(RoundedRectangle(cornerRadius:10).stroke(selected ? accent : .secondary.opacity(0.28),lineWidth:selected ? 1.6 : 1))
                .overlay(alignment:.topTrailing) {
                    Image(systemName:selected ? "checkmark.square.fill" : "square")
                        .foregroundStyle(selected ? accent : .secondary).padding(10)
                }
        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func authorization(manage: Bool) -> some View {
        let left = receiver.secondsRemaining
        let disabled = receiver.approving || (!manage && (left == 0 || shell.selected.isEmpty))
        return VStack(alignment:.leading,spacing:15) {
            HStack(spacing:12) {
                tile(manage ? "display.2" : "ipad")
                VStack(alignment:.leading,spacing:4) {
                    Text(manage ? "管理共享屏幕" : "Pad 请求连接").font(.system(size:18,weight:.semibold))
                    Text(manage ? "取消勾选将停止共享对应屏幕。" : "请确认扫码设备，再勾选要共享的屏幕。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if !manage {
                    ProgressView(value:Double(left),total:60).progressViewStyle(.circular).controlSize(.small)
                    Text(String(format:"%02d:%02d",left/60,left%60)).monospacedDigit()
                }
            }
            HStack {
                Text("共享范围").fontWeight(.semibold)
                Spacer()
                if !manage && video.screens.count > 1 {
                    Button(shell.selected.count == video.screens.count ? "取消全选" : "全选") {
                        shell.selected = shell.selected.count == video.screens.count ? [] : Set(video.screens.map(\.id))
                    }.buttonStyle(.link)
                }
                Text("已选 \(shell.selected.count) 块屏幕").font(.caption).foregroundStyle(.secondary)
            }
            let grid = LazyVGrid(columns:[GridItem(.flexible()),GridItem(.flexible())],spacing:10) {
                ForEach(video.screens) { screenTile($0) }
            }.padding(2)
            if video.screens.count > 2 { ScrollView { grid }.frame(height:220) }
            else { grid }
            if !manage {
                Text("本次权限").fontWeight(.semibold)
                Picker("本次权限",selection:$shell.mayControl) {
                    Label("仅查看",systemImage:"eye").tag(false)
                    Label("允许控制",systemImage:"cursorarrow").tag(true)
                }.labelsHidden().pickerStyle(.segmented).controlSize(.large)
                Text(shell.mayControl ? "可在所选屏幕操作和输入。切换屏幕可能改变 Mac 前台窗口。" : "Pad 只能观看所选屏幕，不能操作这台 Mac。")
                    .font(.system(size:12)).foregroundStyle(.secondary)
                if video.screens.isEmpty {
                    Text("没有检测到可共享的屏幕。").foregroundStyle(.orange)
                } else if !receiver.note.isEmpty && !receiver.note.hasPrefix("请核对平板") {
                    Text(receiver.note).foregroundStyle(.orange).fixedSize(horizontal:false,vertical:true)
                }
            }
            Divider()
            HStack {
                Text(shell.selected.isEmpty ? (manage ? "将停止所有共享" : "请至少选择一块屏幕") : "")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button(manage ? "取消" : "拒绝") {
                    if manage { shell.page = .home } else { shell.stop() }
                }.controlSize(.large).keyboardShortcut(.cancelAction)
                Button(manage ? "应用更改" : (receiver.approving ? "确认中…" : "允许本次")) {
                    if manage {
                        if shell.selected.isEmpty { confirmStop = true }
                        else {
                            receiver.product?.updateScope(video.screens.filter { shell.selected.contains($0.id) })
                            shell.page = .home
                            shell.hide()
                        }
                    } else {
                        receiver.authorize(receiver.invitationID,displays:shell.selected,control:shell.mayControl)
                    }
                }.buttonStyle(BrandButton()).disabled(disabled)
            }
        }.padding(.horizontal,25).padding(.top,10).padding(.bottom,20)
        .disabled(receiver.approving)
        .onChange(of:video.screens) { _,_ in
            if !manage { shell.selected.removeAll() }
        }
    }
}

private struct ActiveHost: View {
    @ObservedObject var shell: HostMenu
    @ObservedObject var product: ProductSession
    @ObservedObject var video: VideoShare
    @ObservedObject var session: Session
    @LocalState private var upgrade = false

    var body: some View {
        VStack(spacing:17) {
            Image(systemName:product.asking ? "cursorarrow" : "display.2").font(.system(size:30))
                .foregroundStyle(brandTint).frame(width:61,height:61)
                .background(brandTint.opacity(0.12),in:RoundedRectangle(cornerRadius:17))
            if product.asking || upgrade {
                Text("允许这台 Pad 控制吗？").font(.title2.weight(.semibold))
                Text("仅限已共享的屏幕。Pad 可以点按、切桌面和输入文字，切换屏幕可能改变前台窗口。")
                    .multilineTextAlignment(.center).foregroundStyle(.secondary)
                HStack {
                    Button("保持仅查看") { upgrade = false; product.setControl(false); shell.hide() }
                    Button("允许本次") {
                        upgrade = false
                        product.setControl(true)
                        if session.direct { shell.hide() }
                    }.buttonStyle(BrandButton())
                }
            } else {
                Text(product.target?.name ?? "共享屏幕").font(.title2.weight(.semibold))
                Text(product.message).foregroundStyle(.secondary).multilineTextAlignment(.center)
                if !product.pathSummary.isEmpty {
                    Text(product.pathSummary).font(.caption).foregroundStyle(.secondary)
                }
                if !video.stats.isEmpty { Text(video.stats).font(.caption).foregroundStyle(.secondary) }
                if session.direct && NSScreen.screens.count > 1 {
                    Divider()
                    if !NSScreen.screensHaveSeparateSpaces {
                        Text("Mac 未开启「显示器具有单独的空间」，无法独立切换桌面。点按和滚动仍跟随所选屏幕。")
                    } else if product.approved.count < NSScreen.screens.count {
                        Text("共享全部显示器后，可三指横滑切桌面、上滑打开调度中心。")
                    } else {
                        Text("三指横滑切换所选屏幕的桌面，上滑打开调度中心。")
                    }
                }
                Divider()
                HStack {
                    Button("管理屏幕",action:shell.manage)
                    Button(session.direct ? "改为仅查看" : "允许控制…") {
                        if session.direct { product.setControl(false) } else { upgrade = true }
                    }
                    Spacer()
                    Button("停止共享",role:.destructive,action:shell.stop).buttonStyle(.borderedProminent).tint(.red)
                }
            }
        }.padding(.horizontal,30).padding(.bottom,26).fixedSize(horizontal:false,vertical:true)
    }
}

private struct HostPreferences: View {
    @ObservedObject var shell: HostMenu
    @LocalState private var ip = ""
    @LocalState private var port = "8443"
    @LocalState private var pin = ""
    @LocalState private var token = ""
    @LocalState private var note = ""
    @LocalState private var remove = false
    var body: some View {
        VStack(alignment:.leading,spacing:15) {
            Text("设置").font(.system(size:23,weight:.semibold))
            HStack {
                Text("外观")
                Spacer()
                Picker("外观",selection:$shell.light) {
                    Text("跟随系统").tag(nil as ColorScheme?)
                    Text("浅色").tag(ColorScheme.light as ColorScheme?)
                    Text("深色").tag(ColorScheme.dark as ColorScheme?)
                }.labelsHidden().frame(width:155)
            }
            HStack { Text("停止共享快捷键"); Spacer(); Text("⌃ ⌥ ⌘ .").fontWeight(.semibold) }
            HStack { Text("屏幕与系统音频录制、辅助功能"); Spacer(); Button("检查",action:shell.access) }
            Divider()
            Text("公网配对服务").font(.headline)
            Text("未登记时使用局域网。登记凭据仅存放在本机钥匙串中。").font(.caption).foregroundStyle(.secondary)
            HStack { TextField("服务 IPv4 地址",text:$ip); TextField("端口",text:$port).frame(width:74) }
            TextField("服务证书 SHA-256 指纹",text:$pin)
            SecureField("主机登记凭据",text:$token)
            if !note.isEmpty { Text(note).font(.caption) }
            HStack {
                Button("移除登记") { remove = true }
                Spacer()
                Button("保存登记") {
                    do {
                        try PairingServiceClient.save(.init(ip:ip,port:UInt16(port) ?? 0,pin:pin,token:token))
                        token = ""
                        note = "已保存，下次连接生效。"
                    } catch { note = error.localizedDescription }
                }
                Button("完成") { shell.page = .home }.buttonStyle(BrandButton())
            }
        }.padding(.horizontal,26).padding(.bottom,24)
        .onAppear {
            if let cfg = try? PairingServiceClient.load() {
                ip = cfg.ip; port = String(cfg.port); pin = cfg.pin
                note = "已登记。更改配置时请重新填写凭据。"
            }
        }
        .alert("从这台 Mac 移除登记？",isPresented:$remove) {
            Button("取消",role:.cancel) {}
            Button("移除",role:.destructive) {
                do {
                    try PairingServiceClient.delete()
                    ip = ""; pin = ""; token = ""; note = "已移除"
                } catch { note = error.localizedDescription }
            }
        }
    }
}
