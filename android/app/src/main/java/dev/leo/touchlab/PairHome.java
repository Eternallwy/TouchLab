package dev.leo.touchlab;

import android.os.SystemClock;
import android.view.Gravity;
import android.view.View;
import android.widget.FrameLayout;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.TextView;
import static dev.leo.touchlab.PadStyle.*;

/** No credentials in view state. A scan is only a proposal until the user confirms it. */
final class PairHome extends FrameLayout {
    private final MainActivity host;
    private final LivePanel panel;
    private final PadStyle ui;
    private String invitation, confirmation;
    private boolean help, waiting, error;
    private long deadline;
    private TextView subtitle;
    private final Runnable tick = this::countdown;

    PairHome(MainActivity host,LivePanel panel) {
        super(host);
        this.host = host;
        this.panel = panel;
        ui = new PadStyle(host);
        setBackgroundColor(BG);
        setMotionEventSplittingEnabled(false);
        home();
    }

    private void home() {
        invitation = confirmation = null;
        waiting = help = error = false;
        show("连接你的 Mac","在 Mac 菜单栏打开触界，点「发起连接」。",0,
                "扫码连接",R.drawable.ic_scan,host::scanPair,false);
    }

    boolean back() {
        if (waiting) cancel();
        else if (help || error || invitation != null) home();
        else return false;
        return true;
    }

    void scanned(String scan) {
        if (scan == null) { home(); return; }
        if (!scan.startsWith("TLP1|")) {
            fail("版本不兼容","请在 Mac 打开正式版「发起连接」。旧版实验入口位于「连接帮助」。");
            return;
        }
        String raw = scan.substring(5);
        try {
            if (raw.startsWith("TL5|")) confirmation = new RoomClaim(raw).confirmation();
            else if (MeshSession.isMeshCode(raw)) confirmation = new MeshSession.Code(raw).confirmation;
            else {
                LiveWire.Invite local = new LiveWire.Invite(raw);
                if (local.peer.getAddress().isLoopbackAddress()) throw new IllegalArgumentException();
                confirmation = "局域网 · "+local.peer.getAddress().getHostAddress()+":"+local.peer.getPort();
            }
        } catch (Exception invalid) { fail("二维码无效","请在 Mac 重新生成二维码。"); return; }
        invitation = raw;
        help = error = false;
        show("连接这台 Mac？","请确认这是你刚才扫码的设备。共享屏幕和控制权限由 Mac 决定。\n"
                +confirmation,R.drawable.ic_mac,"请求连接",R.drawable.ic_link,this::request,false);
    }

    private void request() {
        if (invitation == null || waiting || panel.active()) return;
        if (!host.liveReady()) { fail("无法连接","请退出分屏或小窗后重试。"); return; }
        String raw = invitation;
        invitation = confirmation = null;
        waiting = true;
        deadline = 0;
        show("正在连接 Mac","正在建立安全连接…",0,"取消请求",0,this::cancel,false);
        panel.joinProduct(raw);
    }

    private void cancel() {
        panel.close("已取消连接。");
        home();
    }

    void status(String info) {
        if (!waiting) return;
        if (info.equals("请在 Mac 上确认本次连接")) {
            deadline = SystemClock.elapsedRealtime()+60_000;
            show("等待 Mac 确认","请在 Mac 上选择屏幕和权限。",0,"取消请求",0,this::cancel,false);
            countdown();
        } else if (deadline == 0) subtitle.setText(info);
    }

    private void countdown() {
        if (!waiting || deadline == 0) return;
        long seconds = Math.max(0,(deadline-SystemClock.elapsedRealtime()+999)/1000);
        subtitle.setText("请在 Mac 上选择屏幕和权限。\n"+seconds+" 秒后请求失效");
        if (seconds > 0) postDelayed(tick,500);
    }

    @Override protected void onDetachedFromWindow() {
        invitation = confirmation = null;
        removeCallbacks(tick);
        super.onDetachedFromWindow();
    }

    void fail(String title,String reason) {
        invitation = confirmation = null;
        waiting = help = false;
        error = true;
        show(title,reason,R.drawable.ic_info,"重新扫码",R.drawable.ic_scan,host::scanPair,false);
    }

    void ended(String reason) {
        if (reason.contains("超时") || reason.contains("6 秒")) fail("连接已超时",reason);
        else if (reason.contains("过期")) fail("二维码已过期",reason);
        else if (reason.contains("繁忙")) fail("服务器繁忙",reason);
        else if (reason.contains("未允许")) fail("Mac 未允许连接",reason);
        else if (reason.contains("锁定")) fail("Mac 已锁定",reason);
        else if (!reason.contains("结束") && !reason.contains("断开") && !reason.contains("停止"))
            fail("无法连接",reason);
        else {
            error = true;
            waiting = help = false;
            show("共享已结束",reason,0,"返回首页",0,this::home,true);
        }
    }

    private int width(int limit) {
        return Math.min(limit,Math.max(220,getResources().getConfiguration().screenWidthDp-44));
    }

    private LinearLayout body() {
        removeCallbacks(tick);
        removeAllViews();
        ScrollView scroll = new ScrollView(host);
        scroll.setFillViewport(true);
        LinearLayout column = ui.stack(false);
        scroll.addView(column,FILL,AUTO);
        FrameLayout.LayoutParams fill = new FrameLayout.LayoutParams(FILL,FILL);
        fill.topMargin = ui.dp(76);
        fill.bottomMargin = ui.dp(62);
        addView(scroll,fill);
        TextView left = invitation == null && !waiting ? ui.brand()
                : ui.action("返回",R.drawable.ic_back,INK,this::back);
        ui.add(this,left,AUTO,52,Gravity.START|Gravity.TOP,28,14);
        if (!waiting) ui.add(this,ui.action("连接帮助",R.drawable.ic_help,INK,this::guide),
                AUTO,52,Gravity.END|Gravity.TOP,25,14);
        return column;
    }

    private void show(String title,String note,int icon,String cta,int actionIcon,Runnable action,boolean closed) {
        LinearLayout column = body();
        if (waiting) ui.place(column,ui.ring(GREEN),82,82,0);
        else if (icon != 0) {
            View tile = ui.symbol(icon,ACCENT,34);
            tile.setPadding(ui.dp(17),ui.dp(17),ui.dp(17),ui.dp(17));
            tile.setBackground(host.panel(0xff1c3738,19));
            ui.place(column,tile,68,68,0);
        } else {
            int wide = width(closed ? 254 : 334);
            ui.place(column,new PairArt(host,closed),wide,wide*198/348,0);
        }
        ui.place(column,ui.label(title,28,INK,true),AUTO,AUTO,22);
        subtitle = ui.label(note,16,MUTED,false);
        subtitle.setLineSpacing(ui.dp(6),1);
        ui.place(column,subtitle,width(556),AUTO,12);
        TextView button = waiting ? ui.action(cta,actionIcon,INK,action) : ui.primary(cta,actionIcon,action);
        if (waiting) button.setBackground(ui.box(BG,LINE,12));
        ui.place(column,button,238,56,32);
        if (invitation != null || error && !closed)
            ui.place(column,ui.action(error ? "返回首页" : "取消",0,MUTED,this::home),AUTO,AUTO,6);
        else if (!closed && !waiting) {
            TextView policy = ui.label("端到端加密　·　每次连接需 Mac 确认",13,MUTED,false);
            ui.leading(policy,R.drawable.ic_lock,16,MUTED);
            ui.add(this,policy,AUTO,42,Gravity.BOTTOM|Gravity.CENTER_HORIZONTAL,0,15);
        }
    }

    private void guide() {
        invitation = confirmation = null;
        help = true;
        LinearLayout column = body();
        LinearLayout card = ui.panel();
        ui.header(card,"如何连接 Mac",this::home);
        ui.detail(card,R.drawable.ic_mac,"在 Mac 上发起连接","点菜单栏的触界图标，选择「发起连接」。");
        ui.detail(card,R.drawable.ic_scan,"用 Pad 扫码","将相机对准二维码，2 分钟内有效。");
        ui.detail(card,R.drawable.ic_shield,"在 Mac 上确认","60 秒内选择共享屏幕和权限，点「允许本次」。");
        ui.line(card);
        ui.place(card,ui.primary("去扫码",R.drawable.ic_scan,host::scanPair),FILL,54,16);
        ui.place(column,card,width(580),AUTO,0);
        ui.place(column,ui.action("手势实验室",0,MUTED,host::openLab),AUTO,48,6);
    }
}
