package dev.leo.touchlab;

import android.os.Bundle;
import android.os.Build;
import android.os.SystemClock;
import android.net.wifi.WifiManager;
import android.text.InputFilter;
import android.text.InputType;
import android.text.Editable;
import android.text.TextWatcher;
import android.view.View;
import android.view.inputmethod.EditorInfo;
import android.widget.EditText;
import android.widget.LinearLayout;
import android.widget.TextView;

import static dev.leo.touchlab.MainActivity.*;

/** Owns the foreground connection. Only closed-session diagnostics survive recreation. */
final class LivePanel {
    private final MainActivity host;
    private EditText address, key;
    private TextView notice, scan, request;
    private String status = "先在 Mac 打开「平板联调」，点「开始配对」。";
    private LiveClient client;
    private MeshSession mesh;
    private RoomClaim claim;
    private boolean product;
    private LiveWire.Invite invite;
    volatile RemoteDesktop desktop;
    private int generation;
    private String summary = "", previous = "", details = "", disconnect = "";
    private String lastAttempt = "", priorAttempt = "";
    private long connectedAt;
    private WifiManager.WifiLock sessionWifi;
    private String wifiResult = "未请求";
    private boolean confirming;
    boolean quietReset;
    boolean inputInterrupted;
    LiveMotion.Outcome outcome = LiveMotion.Outcome.NONE;
    long recoveredUntil;
    LiveMotion motion;
    LiveVideo video;
    boolean live;
    int rttMs = -1;
    float receipt;
    String lastAck = "等待第一次滑动";
    String pointerNotice;
    long pointerNoticeUntil;
    private int finished, cancelled, aborted;

    LivePanel(MainActivity host) { this.host = host; }

    // isHeld() describes our lock. It cannot verify radio power management.
    private boolean wifiHeld() {
        return sessionWifi!=null && sessionWifi.isHeld();
    }

    // From an explicit foreground connection request through close(), including
    // approval and route selection. No CPU lock or Wi-Fi setting changes.
    private void acquireWifi() {
        if (wifiHeld()) return;
        wifiResult = "不可用";
        if (Build.VERSION.SDK_INT < 29) return;
        try {
            WifiManager wifi = host.getApplicationContext().getSystemService(WifiManager.class);
            if (wifi == null) return;
            WifiManager.WifiLock lock = wifi.createWifiLock(WifiManager.WIFI_MODE_FULL_LOW_LATENCY,
                    "TouchLab:Live");
            lock.setReferenceCounted(false);
            lock.acquire();
            sessionWifi = lock;
            wifiResult = "已请求";
        } catch (RuntimeException unsupported) {
            wifiResult = "未获支持";
        }
    }

    private void releaseWifi() {
        WifiManager.WifiLock lock = sessionWifi;
        sessionWifi = null;
        if (lock != null) {
            try { lock.release(); }
            catch (RuntimeException unavailable) { wifiResult = "释放时系统服务不可用"; }
        }
    }

    // Same anonymous counters as export, for a live check via Android's
    // activity dump. Never include the pairing form, keys or screen data.
    String liveStats() {
        if (client == null || motion == null)
            return mesh==null ? "无实时连接" : "私网连接中\n"+mesh.pairingStats()+meshReport();
        return "持续时间 "+(SystemClock.uptimeMillis()-connectedAt)+" 毫秒，低延迟 Wi-Fi "+wifiResult+"。\n"
                +"PAD_WIFI held="+(wifiHeld() ? 1 : 0)+"\n"
                +client.connectionReport()+motion.report()+(video==null ? "" : video.linkStats())
                +pointerReport()+(desktop == null ? "" : desktop.stats())+meshReport();
    }
    MeshSession mesh() { return mesh; }
    String route() { return mesh==null ? "" : mesh.stats().route; }
    private String meshReport() {
        if (mesh==null) return "";
        MeshSession.Stats stats=mesh.stats();
        String discovery=mesh.discovery();
        return "组网方式 · "+mesh.policy()+"\n私网线路 · "+stats.route+"\n"+stats.line()+"\n"
                +(discovery.isEmpty() ? "" : discovery+"\n");
    }
    private String pointerReport() {
        if (finished+cancelled+aborted==0) return "";
        return "直接触控回执 · Mac 完成 "+finished+" 次，取消 "+cancelled+" 次，中止 "+aborted+" 次。\n";
    }
    boolean active() { return client!=null || mesh!=null || claim!=null; }
    boolean inputPaused() { return client!=null && !client.recovering() && client.inputPaused(); }
    boolean reconnecting() { return confirming || (client!=null && client.recovering()); }
    boolean recovering() { return reconnecting() || (client!=null && client.inputPaused()); }
    boolean acceptsDown(long down) {
        return (!product || desktop!=null && desktop.touchAllowed()) && !confirming && client!=null && client.acceptsDown(SystemClock.uptimeMillis()-down);
    }

    void blockedInput() {
        // The network thread can be ahead of either UI callback. An attempted
        // touch turns a quiet check into an explicit interruption immediately.
        if (motion!=null) motion.contact.interrupt();
        long now=SystemClock.uptimeMillis();
        if (!inputInterrupted && now>=recoveredUntil) outcome=LiveMotion.Outcome.NONE;
        if (recovering()) inputInterrupted=true;
        else recoveredUntil=now+2400;
    }

    void saveDiagnostics(Bundle state) {
        if (!lastAttempt.isEmpty()) state.putStringArray("meshAttempts",new String[]{lastAttempt,priorAttempt});
        if (!summary.isEmpty()) state.putStringArray("linkDiagnostics",
                new String[]{disconnect,summary,details,previous});
    }

    void restoreDiagnostics(Bundle state) {
        String[] attempts=state.getStringArray("meshAttempts");
        if (attempts!=null && attempts.length==2) {
            lastAttempt=attempts[0];
            priorAttempt=attempts[1];
        }
        String[] saved=state.getStringArray("linkDiagnostics");
        if (saved==null || saved.length!=4) return;
        disconnect=saved[0];
        summary=saved[1];
        details=saved[2];
        previous=saved[3];
    }

    // Separate from the editable form and its transient pairing status.
    void showDisconnect(LinearLayout parent) {
        if (disconnect.isEmpty()) return;
        TextView banner = host.label("上次连接已断开  ·  "+disconnect.replace("，请重新配对","")
                +"\n在 Mac 点「开始配对」后重新扫码。诊断记录见「触点 → 导出结果」。",15,0xFF84351A,true);
        banner.setBackground(host.panel(0xFFFFEADD,14));
        banner.setPadding(host.dp(16),host.dp(12),host.dp(16),host.dp(12));
        host.place(parent,banner,FILL,AUTO,0,10);
    }

    private EditText field(String hint, boolean secret) {
        EditText t = new EditText(host);
        t.setTextSize(16);
        t.setTextColor(INK);
        t.setHintTextColor(MUTED);
        t.setHint(hint);
        t.setSingleLine();
        t.setSaveEnabled(false);
        t.setImportantForAutofill(View.IMPORTANT_FOR_AUTOFILL_NO);
        t.setInputType(InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS |
                (secret ? InputType.TYPE_TEXT_VARIATION_PASSWORD : InputType.TYPE_TEXT_VARIATION_URI));
        t.setImeOptions(EditorInfo.IME_FLAG_NO_PERSONALIZED_LEARNING | EditorInfo.IME_FLAG_NO_EXTRACT_UI |
                (secret ? EditorInfo.IME_ACTION_DONE : EditorInfo.IME_ACTION_NEXT));
        t.setFilters(new InputFilter[]{new InputFilter.LengthFilter(secret ? MeshSession.MAX_CODE : 128)});
        t.setBackground(host.panel(BG,12));
        t.setPadding(host.dp(14),0,host.dp(14),0);
        t.setMinHeight(host.dp(50));
        return t;
    }

    void build(LinearLayout list) {
        int side = Math.max(0,(host.getResources().getConfiguration().screenWidthDp - 780)/2);
        list.setPadding(host.dp(side),0,host.dp(side),host.dp(32));
        LinearLayout card = host.card(list,0);
        LinearLayout title = host.stack(true);
        host.place(title,host.label("连接 Mac",21,INK,true),0,AUTO,1,0);
        TextView lan = host.label("局域网 / 远程",13,JADE,true);
        lan.setBackground(host.panel(PALE,16));
        lan.setPadding(host.dp(13),host.dp(6),host.dp(13),host.dp(6));
        title.addView(lan);
        card.addView(title,FILL,AUTO);
        notice = host.label(status,15,JADE,false);
        host.place(card,notice,FILL,AUTO,0,10);
        scan = host.button("扫码配对",true,host::scanPair);
        host.place(card,scan,FILL,AUTO,0,14);
        host.place(card,host.label("Mac 地址和端口（局域网）",14,INK,true),FILL,AUTO,0,16);
        address = field("例如 192.168.1.8:54321",false);
        host.place(card,address,FILL,AUTO,0,6);
        host.place(card,host.label("本次配对密钥",14,INK,true),FILL,AUTO,0,14);
        key = field("32 位密钥，或粘贴完整配对码",true);
        // Pasted TL4 invitations need the same pre-connection disclosure as
        // a scan. Parsing is local. Only the request button starts networking.
        key.addTextChangedListener(new TextWatcher() {
            private boolean showing;
            @Override public void beforeTextChanged(CharSequence s,int start,int count,int after) {}
            @Override public void onTextChanged(CharSequence s,int start,int before,int count) {}
            @Override public void afterTextChanged(Editable text) {
                if (active()) return;
                String value=text.toString().trim();
                if (value.startsWith("TL4|")) {
                    showing=true;
                    try { showInvitation(new MeshSession.Code(value)); }
                    catch (IllegalArgumentException invalid) { status("请核对完整的远程配对码。"); }
                } else if (showing) {
                    showing=false;
                    status("请扫码或粘贴完整配对码。");
                }
            }
        });
        host.place(card,key,FILL,AUTO,0,6);
        request = host.button("请求连接",true,this::toggle);
        host.place(card,request,FILL,AUTO,0,14);

        LinearLayout guide = host.card(list,12);
        guide.addView(host.label("直接触控与三指手势",16,INK,true));
        host.place(guide,host.label("扫描自己 Mac 上的配对码，核对后点「请求连接」。远程配对无需填写地址。Mac 点「允许连接」后，平板会自动进入全屏。"
                + "自动选路时，顶部显示最近收到数据的线路。若同时收到直连和中继数据，会显示「混合」。"
                + "先用预演检查手势。在 Mac 开启实测后，触控会直接操作 Mac。"
                + "\n\n在 Mac 点「共享画面」后，轻点即可点击，单指滑动只移动指针。长按看到提示后再移动，可拖动项目或选择文字。"
                + "双指滑动可滚动页面，捏合可缩放应用内容。三指横滑切换桌面，上滑打开调度中心，下滑查看当前应用窗口。"
                + "仅在 Mac 允许切屏时显示切屏按钮。横竖屏切换时请重新落指，无需再次配对。离开页面、进入分屏或切到后台会断开。"
                + "\n\n小米平板若触发截屏，可在「游戏加速」里仅为触界关闭三指截屏。",
                14,MUTED,false),FILL,AUTO,0,8);
    }

    void scanned(String value) {
        if (active() || key == null) return;
        if (MeshSession.isMeshCode(value)) {
            try {
                MeshSession.Code code=new MeshSession.Code(value);
                address.setText("");
                key.setText(value);
                showInvitation(code);
            } catch (IllegalArgumentException invalid) {
                wipe();
                status("远程配对码无效，请重新扫码。");
            }
            return;
        }
        String[] pieces = value == null ? new String[0] : value.trim().split("\\|",-1);
        if (pieces.length != 4 || !"TL1".equals(pieces[0]) ||
                !pieces[1].matches("\\d{1,3}(?:\\.\\d{1,3}){3}") || !pieces[2].matches("\\d{1,5}") ||
                !pieces[3].matches("[a-fA-F0-9]{32}")) {
            status(value == null ? "已退出扫码，可手动输入配对信息。" : "无法识别。请扫描 Mac 显示的触界配对码。");
            return;
        }
        address.setText(pieces[1]+":"+pieces[2]);
        key.setText(pieces[3]);
        status("已识别配对码。请核对地址后点「请求连接」。");
    }

    private void showInvitation(MeshSession.Code code) {
        status(code.confirmation+"\n请确认配对码来自自己的 Mac，再点「请求连接」。");
    }

    private void status(String message) {
        status = message;
        if (product) host.productStatus(message);
        if (notice != null) notice.setText(message);
    }

    void wipe() { if (key != null) key.setText(""); }

    private void pending(boolean waiting) {
        if (request == null) return;
        address.setEnabled(!waiting);
        key.setEnabled(!waiting);
        scan.setEnabled(!waiting);
        scan.setAlpha(waiting ? .55f : 1f);
        request.setText(waiting ? "取消连接" : "请求连接");
    }

    private void toggle() {
        if (active()) { close("已取消连接。"); return; }
        if (!host.liveReady()) { status("请退出分屏或小窗，回到触界再连接。"); return; }
        String full = key.getText().toString().trim();
        if (MeshSession.isMeshCode(full)) {
            try { joinMesh(new MeshSession.Code(full)); }
            catch (IllegalArgumentException invalid) { status("远程配对码无效，请核对后重试。"); }
            return;
        }
        if (full.startsWith("TL1|")) {
            scanned(full);
            return;
        }
        String[] target = address.getText().toString().trim().replace('：',':').split(":",-1);
        String secret = full.replace(" ","").replace("-","");
        if (target.length != 2 || !target[0].matches("\\d{1,3}(?:\\.\\d{1,3}){3}") ||
                !target[1].matches("\\d{1,5}") || !secret.matches("[0-9a-fA-F]{32}")) {
            status("请核对 Mac 的 IP 地址、端口和 32 位密钥，或重新扫码。");
            return;
        }
        host.hideKeyboard();
        wipe();
        pending(true);
        connect(++generation,"TL1|"+target[0]+"|"+target[1]+"|"+secret,0,false);
    }

    void joinProduct(String pairing) {
        if (active() || !host.liveReady()) return;
        product = true;
        key = address = null;
        request = notice = scan = null;
        if (pairing.startsWith("TL5|")) {
            claim = new RoomClaim(pairing);
            int attempt = ++generation;
            claim.start((code,reason) -> host.runOnUiThread(() -> {
                if (attempt != generation || claim == null) return;
                if (code == null) { host.endLive(reason); return; }
                claim = null;
                joinMesh(code);
            }));
        } else if (MeshSession.isMeshCode(pairing)) joinMesh(new MeshSession.Code(pairing));
        else connect(++generation,pairing,0,false);
    }

    private void joinMesh(MeshSession.Code code) {
        host.hideKeyboard();
        wipe();
        pending(true);
        final String policy=code.auto443 ? "\n"+MeshSession.Code.AUTO_NOTICE : "";
        final String routeProgress=product ? code.routeProgress : "已接入私网，正在等待 Mac…"+policy;
        status(product ? "正在建立实时连接…" : "正在接入私网…"+policy);
        final int attempt=++generation;
        final boolean relay443=code.relay443;
        mesh=new MeshSession(new MeshSession.Listener() {
            @Override public void waiting() {
                host.runOnUiThread(()->{
                    if (attempt==generation) status(routeProgress);
                });
            }
            @Override public void ready(String localInvite,int videoPort) {
                host.runOnUiThread(()->{
                    if (attempt==generation) connect(attempt,localInvite,videoPort,relay443);
                });
            }
            @Override public void session(byte[] ciphertext) {
                RemoteDesktop current = desktop;
                if (current != null && current.attempt == attempt) current.receive(ciphertext);
            }
            @Override public void failed(String reason) {
                host.runOnUiThread(()->{
                    if (attempt==generation) host.endLive(reason);
                });
            }
        });
        try {
            if (product) mesh.enableProduct();
            acquireWifi();
            mesh.start(new java.io.File(host.getApplicationInfo().nativeLibraryDir,"libtouchmesh.so"),
                    host.getCacheDir(),code);
        } catch (RuntimeException failure) { host.endLive("无法启动私网，请检查应用安装状态。"); }
    }

    private void connect(int attempt,String pairing,int videoPort,boolean relay443) {
        status("正在连接，请在 Mac 上确认这次请求。");
        final MeshSession transport=mesh;
        try {
            client = new LiveClient((state,info,rtt,actual,progress) -> {
                // Let LiveClient send BYE on the same path before stopping it.
                if (state==LiveClient.CLOSED && transport!=null) transport.close();
                host.runOnUiThread(() -> {
                    if (generation != attempt || client == null) return;
                    if (state == LiveClient.WAITING) status(info);
                    else if (state == LiveClient.CLOSED) host.endLive(info);
                    else if (state == LiveClient.CONNECTED) acknowledged(info,rtt,actual,progress);
                });
            },videoPort,relay443,transport==null ? ()->false : transport::fastVideo);
            if (product) {
                client.enableProduct();
                invite = new LiveWire.Invite(pairing);
            }
            if (transport==null) acquireWifi();
            client.connect(pairing);
        } catch (RuntimeException | java.io.IOException failure) {
            if (transport!=null) transport.close();
            host.endLive("无法连接。请核对配对信息和网络后重试。");
        }
    }

    private void acknowledged(String info, int rtt, boolean actual, float progress) {
        if (!host.liveForeground()) { host.endLive("触界已离开前台，连接已断开。"); return; }
        boolean first = motion == null;
        boolean recovering = LiveClient.RECOVERING.equals(info);
        if (recovering || LiveClient.RECOVERED.equals(info)) {
            confirming = recovering;
            live = actual;
            rttMs = rtt;
            // A locally held finger may not have crossed the movement threshold.
            // Conversely, the network can still be waiting for an UP after release.
            if (recovering) {
                outcome = progress==LiveClient.UNKNOWN_REFRESH ? LiveMotion.Outcome.UNKNOWN : LiveMotion.Outcome.NONE;
                if (progress!=LiveClient.IDLE_REFRESH || (!first && (motion.contact.held() || motion.engine.active())))
                    inputInterrupted=true;
                // A later quiet check must not revive a prior success banner.
                recoveredUntil=0;
            } else {
                outcome = outcome.recovered(progress);
                if (outcome!=LiveMotion.Outcome.NONE) inputInterrupted=true;
                if (!first && progress==LiveClient.RESOLVED_END) motion.reply(actual,LiveClient.COMPLETED,-1);
                if (!first && progress==LiveClient.SEALED_END) motion.reply(actual,LiveClient.ABORTED,-1);
            }
            // A queued recovery callback may already have been overtaken by
            // another pause. Keep waiting for a usable connection in that case.
            boolean waiting = recovering();
            if (inputInterrupted) {
                if (!first) motion.contact.interrupt();
                receipt = 0;
                pointerNoticeUntil = 0;
                lastAck = outcome==LiveMotion.Outcome.NONE ? "等待新手势" : outcome.text;
                recoveredUntil = waiting ? 0 : SystemClock.uptimeMillis()+2400;
                if (first) status(waiting ? "正在确认连接" : "连接已恢复");
            }
            if (!first) {
                quietReset=!inputInterrupted;
                host.refreshLive(true);
                quietReset=false;
            }
            if (!waiting) inputInterrupted=false;
            return;
        }
        // A heartbeat arriving mid-rotation is still a valid acknowledgement.
        // If approval itself landed here, enter full screen on the next focused echo.
        if (first && !host.hasWindowFocus()) return;
        if (inputInterrupted && !recovering()) {
            inputInterrupted=false;
            recoveredUntil=SystemClock.uptimeMillis()+2400;
        }
        boolean changed = actual != live;
        live = actual;
        boolean pointer = LiveClient.POINTER_ACK.equals(info) || LiveClient.POINTER_DONE.equals(info)
                || LiveClient.POINTER_CANCELLED.equals(info) || LiveClient.POINTER_ABORTED.equals(info);
        if (!pointer) receipt = progress;
        rttMs = rtt;
        if (first) {
            // Route setup can take a minute. Recheck once on foreground approval.
            acquireWifi();
            connectedAt = SystemClock.uptimeMillis();
            motion = new LiveMotion(client::motion);
            lastAck = "等待第一次滑动";
            finished = cancelled = aborted = 0;
            pointerNoticeUntil = 0;
            notice = scan = request = null;
            key = address = null;
            host.enterLive();
        } else {
            if (!pointer) motion.reply(actual,info,rtt);
            else if (!LiveClient.POINTER_ACK.equals(info)) {
                if (LiveClient.POINTER_DONE.equals(info)) {
                    finished++;
                    pointerNotice = actual ? "Mac 已接收" : "预演已完成";
                } else if (LiveClient.POINTER_CANCELLED.equals(info)) {
                    cancelled++;
                    pointerNotice = "操作已取消";
                } else {
                    aborted++;
                    pointerNotice = "Mac 已中止";
                }
                pointerNoticeUntil = SystemClock.uptimeMillis()+600;
            }
            if (changed) {
                pointerNoticeUntil = 0;
                lastAck = "模式已切换，请重新落指";
            } else if (LiveClient.COMPLETED.equals(info) || LiveClient.RETRACTED.equals(info) || LiveClient.ABORTED.equals(info))
                lastAck = info + "  " + Math.round(progress * 100) + "%";
            host.refreshLive(changed);
        }
    }

    LiveVideo fullScreen(TouchSurface touch) {
        video = new LiveVideo(host,client,touch);
        if (product) {
            try {
                desktop = new RemoteDesktop(host,this,touch,video,client,invite,mesh,generation);
                video.attach(desktop);
                desktop.start();
            } catch (java.security.GeneralSecurityException invalid) {
                video.post(() -> host.endLive("无法启动安全会话。"));
            }
        }
        return video;
    }

    void close(String reason) {
        wipe();
        releaseWifi();
        if (!active()) return;
        generation++;
        if (claim != null) { claim.cancel(); claim = null; }
        String finalSession = desktop == null ? "" : desktop.stats();
        if (desktop != null) { desktop.close(); desktop = null; }
        product = false;
        invite = null;
        LiveClient ending = client;
        client = null;
        confirming = false;
        inputInterrupted = false;
        outcome = LiveMotion.Outcome.NONE;
        recoveredUntil = 0;
        boolean paired = motion!=null;
        if (!paired && mesh!=null) {
            // Re-scanning a consumed invitation can fail differently. Keep
            // the first outcome without overwriting the last full session.
            priorAttempt=lastAttempt;
            lastAttempt=mesh.pairingStats();
        }
        if (motion != null) {
            long now = SystemClock.uptimeMillis();
            motion.close(now,reason);
            // Reasons are fixed local UI or transport messages, never peer text.
            disconnect = "已断开".equals(reason) || reason.isEmpty() ? "未收到具体原因" : reason;
            previous = summary;
            summary = "断开原因 · "+disconnect+"\n持续时间 "+(now-connectedAt)+" 毫秒。\n"
                    +ending.connectionReport()+"低延迟 Wi-Fi "+wifiResult+"。\n";
            if (mesh!=null) {
                MeshSession.Stats stats=mesh.stats();
                summary+="组网方式 · "+mesh.policy()+"\n私网线路 · "+stats.route+"，接收字节 · 直连 "+stats.direct+"，中继 "+stats.relay
                        +"，其他 "+stats.other+"。\n"+(stats.detailed ? stats.line()+"\n" : "");
            }
            details = motion.report()+finalSession;
            motion = null;
        }
        if (video != null) {
            details += video.close();
            details += pointerReport();
            video = null;
        }
        if (ending!=null) ending.close();
        else if (mesh!=null) mesh.close();
        mesh=null;
        pending(false);
        status(paired ? "请扫描新的配对码，或手动输入本次配对信息。" : reason);
    }

    String report() {
        String attempts=lastAttempt.isEmpty() ? "" : "\n最近一次未完成的私网配对\n"+lastAttempt
                +(priorAttempt.isEmpty() ? "" : "\n前一次未完成的私网配对\n"+priorAttempt);
        if (summary.isEmpty()) return attempts;
        return "\n最近一次连接\n"+summary+details+(previous.isEmpty() ? "" : "\n前一次连接摘要\n"+previous)+attempts;
    }
}
