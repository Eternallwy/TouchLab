package dev.leo.touchlab;

import android.app.Activity;
import android.content.Intent;
import android.content.res.Configuration;
import android.graphics.Color;
import android.graphics.Typeface;
import android.graphics.drawable.GradientDrawable;
import android.graphics.drawable.RippleDrawable;
import android.content.res.ColorStateList;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.os.SystemClock;
import android.view.*;
import android.view.inputmethod.InputMethodManager;
import android.widget.*;
import java.io.OutputStream;
import java.util.List;

/** Only an explicit connection request in the realtime page opens a network connection. */
public final class MainActivity extends Activity {
    static final int INK = 0xFF142F3A, MUTED = 0xFF526777, JADE = 0xFF07665D,
            WHITE = Color.WHITE, PALE = 0xFFE2F2EC, BG = 0xFFF3F6FA;
    static final int FILL = ViewGroup.LayoutParams.MATCH_PARENT, AUTO = ViewGroup.LayoutParams.WRAP_CONTENT;
    private static final int SAVE = 51, SCAN = 52, LIVE = 3;
    private final LivePanel link = new LivePanel(this);
    private final GestureEngine gestures = new GestureEngine();
    private final TouchAudit audit = new TouchAudit();
    private boolean probing, direct;
    private final int[] padOffset = new int[2];
    private ImeProbe ime;
    private List<String> codecs;
    private LabExport pendingFile;
    private LinearLayout page, codecList;
    private TextView summary, totals, events, trial, traceButton, touchStats;
    private TouchSurface surface;
    private int tab = LIVE;
    private boolean product = true;
    private PairHome home;
    private boolean expanded, resumed;
    private final Handler ui = new Handler(Looper.getMainLooper());
    private final Runnable focusTimeout = () -> {
        if (tab == LIVE && link.active() && !hasWindowFocus())
            endLive("窗口持续失焦，实时连接已断开。");
    };

    @Override protected void onCreate(Bundle state) {
        super.onCreate(state);
        if (state!=null) {
            product = state.getBoolean("product",true);
            tab = product ? LIVE : 0;
            link.restoreDiagnostics(state);
            if (state.getBoolean("pairingPage")) tab=LIVE;
        }
        if (Build.VERSION.SDK_INT >= 30) getWindow().setDecorFitsSystemWindows(false);
        ime = new ImeProbe(this, this::updateIme);
        render();
        new Thread(() -> {
            List<String> result = CodecProbe.scan();
            runOnUiThread(() -> {
                codecs = result;
                if (!isDestroyed() && codecList != null) showCodecs();
            });
        }, "codec-inventory").start();
    }
    @Override protected void onSaveInstanceState(Bundle state) {
        super.onSaveInstanceState(state);
        state.putBoolean("pairingPage",tab==LIVE);
        state.putBoolean("product",product);
        link.saveDiagnostics(state);
    }
    @Override public void onMultiWindowModeChanged(boolean inMultiWindowMode, Configuration config) {
        super.onMultiWindowModeChanged(inMultiWindowMode,config);
        if (inMultiWindowMode && tab == LIVE) {
            endLive("已进入分屏或小窗，实时连接已断开。");
            return;
        }
        if (inMultiWindowMode && expanded) {
            select(0,false);
            toast("请退出分屏或小窗后再测全屏手势");
        }
    }
    @Override protected void onResume() {
        super.onResume();
        resumed = true;
        if (tab == 1) ime.resume();
        bars();
    }
    @Override protected void onPause() {
        resumed = false;
        if (surface != null) surface.interrupt("应用离开前台");
        endLive("已离开触界，实时连接已断开。");
        ime.stop();
        super.onPause();
    }
    @Override public void onConfigurationChanged(Configuration config) {
        super.onConfigurationChanged(config);
        if (surface != null) surface.interrupt("屏幕布局改变");
        // The existing SurfaceView follows its parent size. Rebuilding the
        // page would discard the single video subscription for this pairing.
        if (tab == LIVE && link.active() && !isInMultiWindowMode()) {
            page.requestLayout();
            page.requestApplyInsets();
            bars();
            return;
        }
        if (tab == LIVE) {
            link.close("已进入分屏或小窗，实时连接已断开。");
            expanded = false;
        }
        ime.stop();
        render();
    }
    @Override public void onWindowFocusChanged(boolean focus) {
        super.onWindowFocusChanged(focus);
        ui.removeCallbacks(focusTimeout);
        if (link.desktop != null) link.desktop.focusChanged(focus);
        if (focus) {
            bars();
            if (tab == LIVE && surface != null) surface.invalidate();
        }
        else {
            if (surface != null) surface.interrupt("窗口失焦");
            // Rotation may briefly transfer focus to the system. Immediately
            // mask the display and cancel input, but keep the approved sockets.
            if (liveForeground() && link.active()) {
                if (surface != null) surface.invalidate();
                ui.postDelayed(focusTimeout,1500);
            } else endLive("窗口失焦，实时连接已断开。");
        }
    }
    @Override public void onBackPressed() {
        if (product) {
            if (link.desktop != null) link.desktop.back();
            else if (home == null || !home.back()) super.onBackPressed();
            return;
        }
        if (expanded && tab == LIVE) endLive("按返回键结束连接。");
        else if (expanded || tab != 0) select(0,false);
        else { product = true; tab = LIVE; render(); }
    }

    void openLab() { select(0,false); }
    void productStatus(String message) { if (home != null) home.status(message); }
    void hideKeyboard() {
        getSystemService(InputMethodManager.class).hideSoftInputFromWindow(page.getWindowToken(),0);
    }
    boolean liveForeground() {
        return tab == LIVE && resumed && !isInMultiWindowMode()
                && !isFinishing() && !isDestroyed();
    }
    boolean liveReady() { return liveForeground() && hasWindowFocus(); }
    void scanPair() {
        if (!liveReady()) { toast("请先退出分屏或小窗"); return; }
        hideKeyboard();
        try { PairScanner.start(this,SCAN); }
        catch (RuntimeException e) { toast("无法扫码，请手动输入配对信息"); }
    }
    void enterLive() {
        expanded = true;
        render();
    }
    void refreshLive(boolean interrupt) {
        if (surface == null || tab != LIVE) return;
        if (link.desktop != null) link.desktop.connectionChanged();
        if (interrupt) {
            surface.interrupt(link.lastAck);
            if (link.recoveredUntil!=0)
                surface.postInvalidateDelayed(Math.max(0,link.recoveredUntil-SystemClock.uptimeMillis()));
        }
        surface.postInvalidateOnAnimation();
    }
    void endLive(String reason) {
        if (tab != LIVE) return;
        ui.removeCallbacks(focusTimeout);
        boolean paired = link.active();
        if (surface != null) surface.interrupt(reason);
        link.close(reason);
        if (expanded) {
            expanded = false;
            render();
        }
        if (home != null && paired) home.ended(reason);
    }
    @Override public void dump(String prefix, java.io.FileDescriptor fd, java.io.PrintWriter writer, String[] args) {
        if (args!=null && args.length==1 && "touchlab-stats".equals(args[0])) {
            writer.println(prefix+"TouchLab  "+link.liveStats());
            return;
        }
        if (args!=null && args.length==1 && "touchlab-last-stats".equals(args[0])) {
            writer.println(prefix+"TouchLab  "+link.report());
            return;
        }
        super.dump(prefix,fd,writer,args);
    }

    @Override protected void onDestroy() {
        ui.removeCallbacks(focusTimeout);
        link.close("窗口关闭，实时连接已断开。");
        super.onDestroy();
    }

    @Override public boolean dispatchTouchEvent(MotionEvent event) {
        if (tab == LIVE && expanded && !liveReady()) return true;
        TouchSurface pad = surface;
        if (!probing || pad == null || audit.done()) return super.dispatchTouchEvent(event);
        GestureEngine.Action action = TouchSurface.actionOf(event);
        if (action == null) return super.dispatchTouchEvent(event);
        if (action == GestureEngine.Action.DOWN) {
            if (audit.tracking()) pad.interrupt("新一轮落指");
            direct = false;
            if (audit.stage() == TouchAudit.Stage.DIRECT) {
                pad.getLocationInWindow(padOffset);
                float x = event.getX()-padOffset[0], y = event.getY()-padOffset[1];
                direct = x >= 0 && y >= 0 && x < pad.getWidth() && y < pad.getHeight();
            }
        }
        audit.window(action,event.getEventTime(),event.getPointerCount());
        // Choose exactly one route for the entire sequence, including CANCEL.
        boolean handled;
        if (direct) {
            MotionEvent local = MotionEvent.obtain(event);
            try {
                local.offsetLocation(-padOffset[0],-padOffset[1]);
                handled = pad.dispatchTouchEvent(local);
            } finally {
                local.recycle();
            }
        } else {
            handled = super.dispatchTouchEvent(event);
        }
        if (pad == surface && (action == GestureEngine.Action.CANCEL || action == GestureEngine.Action.UP
                || action == GestureEngine.Action.LOST)) {
            audit.afterDispatch();
            pad.interrupt("入口已结束");
            pad.invalidate();
        }
        return handled;
    }
    private void bars() {
        if (Build.VERSION.SDK_INT >= 30) {
            WindowInsetsController ctl = getWindow().getInsetsController();
            if (ctl == null) return;
            int light = WindowInsetsController.APPEARANCE_LIGHT_STATUS_BARS
                    | WindowInsetsController.APPEARANCE_LIGHT_NAVIGATION_BARS;
            ctl.setSystemBarsAppearance(product ? 0 : light,light);
            ctl.setSystemBarsBehavior(WindowInsetsController.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE);
            if (expanded) ctl.hide(WindowInsets.Type.systemBars());
            else ctl.show(WindowInsets.Type.systemBars());
        } else {
            int flags = product ? 0 : View.SYSTEM_UI_FLAG_LIGHT_STATUS_BAR | View.SYSTEM_UI_FLAG_LIGHT_NAVIGATION_BAR;
            if (expanded) flags |= View.SYSTEM_UI_FLAG_FULLSCREEN | View.SYSTEM_UI_FLAG_HIDE_NAVIGATION
                    | View.SYSTEM_UI_FLAG_IMMERSIVE_STICKY | View.SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN
                    | View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION | View.SYSTEM_UI_FLAG_LAYOUT_STABLE;
            getWindow().getDecorView().setSystemUiVisibility(flags);
        }
    }
    private void select(int which, boolean full) {
        select(which,full,false);
    }
    private void select(int which, boolean full, boolean probe) {
        if (full && isInMultiWindowMode()) {
            toast("请退出分屏或小窗后再测全屏手势");
            return;
        }
        if (surface != null) surface.interrupt("离开触控区");
        if (tab == 1 || tab == LIVE) hideKeyboard();
        if (tab == 1) ime.stop();
        if (tab == LIVE) link.close("已离开实时手势页面。");
        product = false;
        tab = which;
        expanded = full;
        probing = full && probe;
        direct = false;
        if (probing) audit.startSession();
        render();
    }
    int dp(int value) { return Math.round(getResources().getDisplayMetrics().density*value); }
    LinearLayout stack(boolean row) {
        LinearLayout l = new LinearLayout(this);
        l.setOrientation(row ? LinearLayout.HORIZONTAL : LinearLayout.VERTICAL);
        if (row) l.setGravity(Gravity.CENTER_VERTICAL);
        l.setMotionEventSplittingEnabled(false);
        return l;
    }
    void place(LinearLayout parent, View v, int w, int h, float weight, int top) {
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(w,h,weight);
        lp.topMargin = dp(top);
        parent.addView(v,lp);
    }
    private void gap(LinearLayout row, int size) { row.addView(new Space(this),dp(size),1); }
    GradientDrawable panel(int color,int radius) {
        GradientDrawable d = new GradientDrawable();
        d.setColor(color);
        d.setCornerRadius(dp(radius));
        return d;
    }
    TextView label(String s, int size, int tone, boolean strong) {
        TextView t = new TextView(this);
        t.setText(s);
        t.setTextSize(size);
        t.setTextColor(tone);
        t.setLineSpacing(dp(2),1);
        if (strong) t.setTypeface(Typeface.DEFAULT_BOLD);
        return t;
    }
    TextView button(String name, boolean filled, Runnable action) {
        TextView t = label(name,14,filled ? WHITE : JADE,true);
        t.setSingleLine();
        t.setGravity(Gravity.CENTER);
        t.setPadding(dp(13),0,dp(13),0);
        t.setMinHeight(dp(46));
        t.setBackground(new RippleDrawable(ColorStateList.valueOf(0x33007970),
                panel(filled ? JADE : WHITE,14),null));
        t.setFocusable(true);
        t.setOnClickListener(v -> action.run());
        return t;
    }
    private void render() {
        home = null;
        getWindow().setSoftInputMode(WindowManager.LayoutParams.SOFT_INPUT_STATE_ALWAYS_HIDDEN
                | (expanded && product ? WindowManager.LayoutParams.SOFT_INPUT_ADJUST_NOTHING
                : WindowManager.LayoutParams.SOFT_INPUT_ADJUST_RESIZE));
        if (product || tab==LIVE && expanded) getWindow().addFlags(WindowManager.LayoutParams.FLAG_SECURE);
        else getWindow().clearFlags(WindowManager.LayoutParams.FLAG_SECURE);
        boolean wide = getResources().getConfiguration().screenWidthDp >= 780;
        int pad = wide ? 24 : 12;
        page = stack(false);
        page.setBackgroundColor(product ? PadStyle.BG : expanded && tab==LIVE ? Color.BLACK : expanded ? WHITE : BG);
        page.setFocusableInTouchMode(true);
        page.requestFocus();
        if (Build.VERSION.SDK_INT >= 30) {
            page.setOnApplyWindowInsetsListener((v,insets) -> {
                int types = expanded ? WindowInsets.Type.displayCutout() :
                        WindowInsets.Type.systemBars() | WindowInsets.Type.displayCutout() | WindowInsets.Type.ime();
                android.graphics.Insets i = insets.getInsets(types);
                v.setPadding(i.left,i.top,i.right,i.bottom);
                return insets;
            });
        }
        codecList = null;
        surface = null;
        touchStats = null;
        summary = totals = events = trial = traceButton = null;
        if (expanded) {
            if (tab == LIVE) surface = new TouchSurface(this,link,() -> endLive("点按「断开」结束连接。"));
            else surface = new TouchSurface(this,probing ? audit.engine : gestures,true,
                        () -> select(0,false),() -> {},probing ? audit : null);
            place(page,tab==LIVE ? link.fullScreen(surface) : surface,FILL,0,1,0);
        } else if (product) {
            home = new PairHome(this,link);
            place(page,home,FILL,0,1,0);
        } else {
            LinearLayout wrap = stack(false);
            wrap.setPadding(dp(pad),dp(10),dp(pad),dp(12));
            place(page,wrap,FILL,0,1,0);
            LinearLayout header = stack(true);
            ImageView logo = new ImageView(this);
            logo.setImageDrawable(getApplicationInfo().loadIcon(getPackageManager()));
            header.addView(logo,dp(36),dp(36));
            gap(header,10);
            TextView title = label(wide ? "触界 · 手势实验室  v0.2.5" : "触界  v0.2.5",wide?18:16,INK,true);
            place(header,title,0,AUTO,1,0);
            LinearLayout tabs = stack(true);
            String[] names = {"触点","输入法","解码器","实时手势"};
            for (int n : new int[]{0,LIVE,1,2}) {
                if (n != 0) gap(tabs,5);
                TextView t = button(names[n], n == tab, () -> { if (n!=tab) select(n,false); });
                t.setSelected(tab == n);
                t.setPadding(dp(4),0,dp(4),0);
                place(tabs,t,wide ? dp(n == LIVE ? 94 : 76) : 0,AUTO,wide ? 0 : (n == LIVE ? 1.3f : 1),0);
            }
            if (wide) {
                header.addView(tabs);
                gap(header,20);
            }
            if (tab != LIVE) header.addView(button("导出结果",false,this::saveReport));
            wrap.addView(header,FILL,AUTO);
            if (!wide) place(wrap,tabs,FILL,AUTO,0,7);
            if (tab==LIVE) link.showDisconnect(wrap);
            if (tab==0) buildTouch(wrap,wide);
            else {
                ScrollView scroll = new ScrollView(this);
                scroll.setFillViewport(true);
                LinearLayout list = stack(false);
                list.setPadding(0,0,0,dp(32));
                scroll.addView(list,FILL,AUTO);
                place(wrap,scroll,FILL,0,1,12);
                if (tab == 1) buildIme(list);
                else if (tab == LIVE) link.build(list);
                else buildCodecs(list);
            }
        }
        setContentView(page);
        page.requestApplyInsets();
        if (tab == 1 && resumed) ime.resume();
        bars();
    }

    private void buildTouch(LinearLayout root,boolean wide) {
        LinearLayout line = stack(true);
        TextView title = label(gestures.checks.summary(),wide ? 21:15,INK,true);
        title.setSingleLine();
        place(line,title,0,AUTO,1,0);
        traceButton = button("保存轨迹",false,this::saveTrace);
        line.addView(traceButton);
        gap(line,8);
        TextView probe = button("三指排查",true,() -> select(0,true,true));
        boolean compact = getResources().getConfiguration().screenWidthDp < 520;
        if (!compact) {
            line.addView(probe);
            gap(line,8);
        }
        line.addView(button("进入全屏",false,() -> select(0,true)));
        place(root,line,FILL,AUTO,0,wide ? 19 : 8);
        if (compact) place(root,probe,FILL,AUTO,0,6);
        surface = new TouchSurface(this,gestures,false,() -> {},this::updateTouch,null);
        place(root,surface,FILL,0,1,10);
        touchStats = label("",13,MUTED,false);
        touchStats.setMaxLines(2);
        place(root,touchStats,FILL,AUTO,0,9);
        updateTouch();
    }
    private void updateTouch() {
        if (touchStats==null) return;
        GestureEngine g = gestures;
        boolean ready = !g.lastTrace.isEmpty();
        traceButton.setEnabled(ready);
        traceButton.setAlpha(ready ? 1f : .55f);
        String latest = ready ? "可保存第 " + g.lastTraceNumber + " 轮横滑" : "横滑后可保存轨迹";
        String next = g.checks.done() == 6 ? "六项已记录，可继续测输入法或导出结果" : "全屏下一项  " + g.checks.next();
        if (!audit.exitSummary().isEmpty()) next = audit.exitSummary();
        touchStats.setText(next + "\n共 " + g.attempts + " 轮    三指到达 " + g.threeSeen
                + "    系统取消 " + g.systemCancels + "    " + latest);
    }
    LinearLayout card(LinearLayout list,int top) {
        LinearLayout l = stack(false);
        l.setPadding(dp(18),dp(14),dp(18),dp(16));
        l.setBackground(panel(WHITE,18));
        place(list,l,FILL,AUTO,0,top);
        return l;
    }
    private void buildIme(LinearLayout list) {
        LinearLayout live = card(list,0);
        LinearLayout bar = stack(true);
        summary = label("",15,JADE,true);
        place(bar,summary,0,AUTO,1,0);
        bar.addView(button("清空记录",false,ime::reset));
        live.addView(bar,FILL,AUTO);
        EditText input = ime.createEditor();
        input.setBackground(panel(PALE,12));
        input.setTextSize(15);
        input.setPadding(dp(14),0,dp(14),0);
        place(live,input,FILL,dp(53),0,4);
        LinearLayout marks = stack(true);
        TextView zh = button("键盘显示中",true,() -> ime.markLanguage(true));
        TextView en = button("键盘显示英",true,() -> ime.markLanguage(false));
        zh.setFocusable(false);
        en.setFocusable(false);
        place(marks,zh,0,AUTO,1,0);
        gap(marks,10);
        place(marks,en,0,AUTO,1,0);
        place(live,marks,FILL,AUTO,0,10);
        trial = label("",14,JADE,true);
        place(live,trial,FILL,AUTO,0,9);
        events = label("",14,INK,false);
        events.setLineSpacing(dp(4),1);
        place(live,events,FILL,AUTO,0,12);
        totals = label("",13,MUTED,false);
        place(live,totals,FILL,AUTO,0,10);
        LinearLayout guide = card(list,10);
        guide.addView(label("百度输入法小米版 · 测试步骤",17,INK,true));
        place(guide,label("1    先别打字。按键盘实际显示点上方「键盘显示中」或「键盘显示英」。在键盘上切换语言后再标记，切回再标记一次。上方按钮只做记录。\n"
                + "2    用无敏感信息的测试词，分别试点选候选词、回车选词、选词后立即按回车。最新事件排在最上面。\n"
                + "3    点「导出结果」后再清空记录。文本只在当前输入框临时处理，离开页面时清除。报告不包含输入内容。\n\n"
                + "每 150 毫秒查看一次系统子类型，可能漏掉很快的变化。子类型不一定是键盘内部的中英状态。"
                + "没有变化时，请记录键盘实际显示的语言。",14,MUTED,false),FILL,AUTO,0,10);
        updateIme();
    }
    private void updateIme() {
        if (summary == null) return;
        summary.setText(ime.summary());
        trial.setText(ime.trialSummary());
        totals.setText(ime.totals());
        events.setText(ime.recent(6));
    }
    private void buildCodecs(LinearLayout list) {
        LinearLayout c = card(list,0);
        c.addView(label("视频解码能力",19,INK,true));
        place(c,label(device(),14,JADE,false),FILL,AUTO,0,8);
        place(c,label("以下是系统声明的能力。低延迟、分辨率和帧率分别查询，尚未实测能否同时达到。",14,MUTED,false),FILL,AUTO,0,8);
        codecList = stack(false);
        list.addView(codecList,FILL,AUTO);
        showCodecs();
    }
    private void showCodecs() {
        codecList.removeAllViews();
        if (codecs == null) {
            place(codecList,label("正在读取解码器…",15,MUTED,false),FILL,AUTO,0,18);
            return;
        }
        for (String info : codecs) {
            String[] parts = info.split("\n",2);
            LinearLayout row = card(codecList,10);
            row.addView(label(parts[0],16,INK,true));
            if (parts.length==2) place(row,label(parts[1],14,MUTED,false),FILL,AUTO,0,5);
        }
    }

    private String device() {
        String version;
        try {
            version = getPackageManager().getPackageInfo(ImeProbe.BAIDU,0).versionName;
        } catch (Exception ignored) { version = "未检测到"; }
        return Build.MANUFACTURER+" "+Build.MODEL+"    Android "+Build.VERSION.RELEASE+" / API "+Build.VERSION.SDK_INT
                + "\n系统构建 "+Build.DISPLAY+"    百度输入法小米版 "+version;
    }
    private void saveReport() {
        StringBuilder data = new StringBuilder("触界 · 手势实验室  0.2.5\n").append(device());
        data.append("\n\n一、触点\n").append(gestures.report())
                .append(audit.report())
                .append(link.report())
                .append("\n二、输入法\n").append(ime.report())
                .append("\n三、解码器声明能力（未经实测）\n");
        if (codecs!=null) for (String codec:codecs) data.append(codec).append("\n\n");
        else data.append("仍在查询\n");
        data.append("此记录仅供诊断。系统取消不一定由多指手势冲突引起。\n");
        save("touchlab-results.zip","application/zip",new LabExport(data.toString(),gestures.checks));
    }
    private void saveTrace() {
        if (!gestures.lastTrace.isEmpty()) save("touchlab-"+gestures.lastTraceNumber+".tsv",
                "text/tab-separated-values",new LabExport(gestures.lastTrace,null));
    }
    private void save(String name,String type,LabExport contents) {
        if (pendingFile != null) return;
        pendingFile = contents;
        try {
            startActivityForResult(new Intent(Intent.ACTION_CREATE_DOCUMENT)
                    .addCategory(Intent.CATEGORY_OPENABLE).setType(type).putExtra(Intent.EXTRA_TITLE,name),SAVE);
        } catch (RuntimeException e) {
            pendingFile = null;
            toast("无法打开系统文件选择器");
        }
    }
    @Override protected void onActivityResult(int code,int result,Intent data) {
        super.onActivityResult(code,result,data);
        if (code == SCAN) {
            if (home != null) {
                if (result == PairScanner.DENIED) home.fail("需要相机权限","请允许触界使用相机后重新扫码。");
                else home.scanned(result == RESULT_OK && data != null ? PairScanner.result(data) : null);
            } else if (tab == LIVE && !expanded)
                link.scanned(result == RESULT_OK && data != null ? PairScanner.result(data) : null);
            return;
        }
        if (code!=SAVE) return;
        LabExport snapshot = pendingFile;
        pendingFile = null;
        if (result != RESULT_OK) return;
        Uri uri = data == null ? null : data.getData();
        if (snapshot == null || uri == null || !"content".equals(uri.getScheme())) {
            toast("未能保存，请重新导出");
            return;
        }
        new Thread(() -> {
            try (OutputStream out = getContentResolver().openOutputStream(uri,"wt")) {
                if (out == null) throw new java.io.IOException();
                snapshot.writeTo(out);
            } catch (Exception e) {
                runOnUiThread(() -> toast("保存失败，请另选位置"));
                return;
            }
            runOnUiThread(() -> toast("已保存到所选位置"));
        },"save-selected-file").start();
    }
    private void toast(String text) {
        Toast.makeText(getApplicationContext(),text,Toast.LENGTH_SHORT).show();
    }
}
