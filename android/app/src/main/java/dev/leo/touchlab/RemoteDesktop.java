package dev.leo.touchlab;

import android.graphics.Rect;
import android.os.Build;
import android.os.SystemClock;
import android.view.Gravity;
import android.view.MotionEvent;
import android.view.View;
import android.view.WindowInsets;
import android.widget.FrameLayout;
import android.widget.HorizontalScrollView;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.TextView;
import java.security.GeneralSecurityException;
import java.util.Arrays;
import java.util.Comparator;
import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;
import static dev.leo.touchlab.PadStyle.*;

/** Foreground product session. Display authorization, focus and local overlays are UI-thread owned. */
final class RemoteDesktop extends FrameLayout implements SessionStream.Listener, AutoCloseable {
    final int attempt;
    private final MainActivity host;
    private final LivePanel link;
    private final TouchSurface touch;
    private final LiveVideo video;
    private final LiveClient client;
    private final SessionStream stream;
    private final PadStyle ui;
    private final ControlTarget target = new ControlTarget();
    private final ControlTarget.PauseHint pauseHint = new ControlTarget.PauseHint();
    private final FrameLayout chrome;
    private enum Sheet { NONE, SELECT, GESTURES, QUALITY, LEAVE, ASK }
    private Sheet sheet = Sheet.NONE;
    private boolean closed, manual, timedOut, fallback, lostScreen, tools, speed;
    private boolean unconfirmedAction, editorInterrupted, gestureInterrupted;
    private long waitSince, stoppedAt, editAt, requestedAt;
    private static final String NO_SWIPE = "此屏暂不支持三指切换，点按和滚动仍可用";
    private static final String UNCERTAIN = "上次操作结果未确认，请先核对，勿重复操作";
    private long uncertainUntil, editorRevokedUntil;
    private final Runnable poll = this::tick;
    private View handle, banner, floating, keyBar;
    private RemoteEditor editor;
    private TextView editStatus;
    private boolean multiline, imeSeen, imeVisible, manualOpening, shortcuts;
    private int imeBottom, pan;
    private final int[] rect = new int[4];
    private final Rect hit = new Rect();
    private int frames, confirmed, grants, committed, rejected, visibleImes;
    private int keyboardRequests, manualIme;
    private int inputPauses, automaticResumes, earlyTargets, quietResumes;
    private long inputRevision;
    private long worstIme;

    RemoteDesktop(MainActivity host,LivePanel link,TouchSurface touch,LiveVideo video,LiveClient client,
                  LiveWire.Invite invite,MeshSession mesh,int generation) throws GeneralSecurityException {
        super(host);
        this.host = host;
        this.link = link;
        this.touch = touch;
        this.video = video;
        this.client = client;
        attempt = generation;
        ui = new PadStyle(host);
        stream = new SessionStream(invite,client.clientId(),mesh,this);
        setMotionEventSplittingEnabled(false);
        setImportantForAutofill(IMPORTANT_FOR_AUTOFILL_NO_EXCLUDE_DESCENDANTS);
        chrome = new FrameLayout(host);
        chrome.setMotionEventSplittingEnabled(false);
        addView(chrome,new LayoutParams(FILL,FILL));
        if (Build.VERSION.SDK_INT >= 30) {
            setOnApplyWindowInsetsListener((v,insets) -> {
                // Floating keyboards can be visible without a bottom inset.
                updateInsets(insets.getInsets(WindowInsets.Type.ime()).bottom,insets.isVisible(WindowInsets.Type.ime()));
                return insets;
            });
        } else {
            getViewTreeObserver().addOnGlobalLayoutListener(() -> {
                if (closed || editor == null) return;
                Rect frame = new Rect();
                getWindowVisibleDisplayFrame(frame);
                int bottom = getRootView().getHeight() - frame.bottom;
                updateInsets(bottom > ui.dp(100) ? bottom : 0,bottom > ui.dp(100));
            });
        }
    }

    void start() {
        waitSince = now();
        paint();
        stream.start();
        postDelayed(poll,100);
    }

    String stats() {
        return "PAD_SESSION frame="+frames+" control="+confirmed+" focus="+grants+" edited="+committed
                +" rejected="+rejected+" ime="+visibleImes+" imeMaxMs="+worstIme
                +" inputPauses="+inputPauses+" autoResume="+automaticResumes+" earlyTarget="+earlyTargets
                +" quietResumes="+quietResumes+"\n"
                +"PAD_KEYBOARD keyboardRequests="+keyboardRequests+" manualIme="+manualIme+"\n";
    }

    private static long now() { return SystemClock.elapsedRealtime(); }

    void receive(byte[] ciphertext) { stream.receive(ciphertext); }

    @Override public void failed() {
        if (!closed && link.desktop == this) host.endLive("安全会话已中断，请重新扫码。");
    }

    @Override public void close() {
        if (closed) return;
        closed = true;
        removeCallbacks(poll);
        client.target(0,false);
        stream.close();
        target.suspend();
        hideEditor(false);
        chrome.removeAllViews();
        setBackgroundColor(BG);
    }

    private static int number(Object value,boolean signed) throws JSONException {
        if (!(value instanceof Long)) throw new JSONException("Integer required");
        long n = (Long)value;
        if (n > Integer.MAX_VALUE || n < (signed ? Integer.MIN_VALUE : 0)) throw new JSONException("Range");
        return (int)n;
    }
    private static int integer(JSONObject obj,String name) throws JSONException { return number(obj.get(name),false); }
    private static boolean flag(JSONObject obj,String name) throws JSONException {
        if (!(obj.get(name) instanceof Boolean)) throw new JSONException("Boolean required");
        return obj.getBoolean(name);
    }

    @Override public void message(String type,JSONObject obj) throws JSONException {
        if (closed) return;
        switch (type) {
            case "screens": screens(obj); break;
            case "target": target(obj); break;
            case "control": control(obj); break;
            case "focus": case "blur": focusReply(obj,type.equals("focus")); break;
            case "edited":
                if (target.edited(integer(obj,"epoch"),integer(obj,"focus"),integer(obj,"seq"),flag(obj,"ok"))) {
                    if (target.focus() == 0) {
                        rejected++;
                        hideEditor(false);
                        paint();
                        notice(UNCERTAIN);
                    } else {
                        committed++;
                        editAt = target.outstanding() == 0 ? 0 : now();
                        if (editAt == 0 && editStatus != null) editStatus.setText("输入到 Mac");
                        if (editAt == 0 && editor == null && target.manualKeyboard()) {
                            boolean reopen = target.keyboardAfterEdits();
                            blur(false);
                            if (reopen) keyboard();
                        }
                    }
                }
                break;
            case "notice":
                String text = obj.getString("message");
                switch (text) {
                    case "Mac 未允许控制": case "暂时无法切换屏幕": case "请重新选择屏幕":
                        sheet = Sheet.NONE;
                        paint();
                        notice(text);
                        break;
                    case "请先把鼠标移到另一块屏幕": case "暂时无法验证，请稍后重试":
                    case "请在 Mac 上验证此屏的三指切换":
                        notice(NO_SWIPE);
                        break;
                    case "未能独立切换所选屏幕，已暂停三指切换":
                    case "请在 Mac 开启显示器独立空间": case "三指切换需要共享全部显示器":
                    case "请点按目标屏幕上的窗口": case "请在 Mac 上输入": case "已暂停控制":
                    case "Mac 端需要辅助功能权限": notice(text); break;
                    default: break; // No arbitrary peer strings in UI or diagnostics.
                }
                break;
            case "closed": host.endLive("Mac 已停止共享。"); break;
            default: throw new JSONException("Unexpected session message");
        }
    }

    private void screens(JSONObject obj) throws JSONException {
        JSONArray entries = obj.getJSONArray("screens");
        if (entries.length() < 1 || entries.length() > 32) throw new JSONException("Displays");
        ControlTarget.Screen[] screens = new ControlTarget.Screen[entries.length()];
        for (int i=0; i<entries.length(); i++) {
            JSONObject s = entries.getJSONObject(i);
            screens[i] = new ControlTarget.Screen(integer(s,"token"),s.getString("name"),
                    integer(s,"w"),integer(s,"h"),number(s.get("x"),true),number(s.get("y"),true));
        }
        Arrays.sort(screens,Comparator.comparingInt((ControlTarget.Screen a) -> a.x).thenComparingInt(a -> a.y));
        int prior = target.visible();
        if (!target.offer(screens,integer(obj,"epoch"),flag(obj,"live"))) return;
        stopInput();
        manual = timedOut = false;
        waitSince = 0;
        lostScreen = prior != 0 && target.find(prior) == null;
        if (screens.length == 1 && !lostScreen) select(screens[0].token,false);
        else { sheet = Sheet.SELECT; paint(); }
    }

    private void select(int token,boolean restore) {
        stopInput();
        fallback = restore;
        lostScreen = false;
        int id = target.select(token);
        waitSince = now();
        timedOut = false;
        sheet = Sheet.NONE;
        if (stream.send("select","token",token,"epoch",target.epoch(),"id",id)) paint();
    }

    private void target(JSONObject obj) throws JSONException {
        // The ordered lane can overtake the UDP worker's recovery callback.
        if (link.reconnecting() || !host.liveReady()) connectionChanged();
        if (!target.target(integer(obj,"id"),integer(obj,"token"),integer(obj,"epoch"),
                flag(obj,"live"),flag(obj,"swipe"))) return;
        stopInput();
        if (manual) { target.suspend(); return; }
        timedOut = false;
        sheet = Sheet.NONE;
        waitSince = now();
        paint();
        maybeFrame();
    }

    void surfaceReset() {
        if (closed) return;
        stopInput();
        if (target.surfaceReset() && !manual) {
            // A video-only outage can produce hidden -> sharing on the
            // same epoch while the independent control heartbeat stays live.
            if (waitSince == 0) waitSince = now();
            if (video.validEpoch(target.epoch())) { resume(); return; }
        }
        if (!manual && target.desired() != 0) paint();
    }

    void rendered(int epoch,int frame) {
        if (closed || !video.valid(epoch)) return;
        target.rendered(epoch,frame);
        maybeFrame();
    }

    private void maybeFrame() {
        if (manual || target.interrupted() || !host.liveReady() || !video.valid(target.epoch())) return;
        int frame = target.frameToConfirm();
        if (frame > 0) {
            frames++;
            stream.send("frame","id",target.request(),"epoch",target.epoch(),"frame",frame);
        }
    }

    private void control(JSONObject obj) throws JSONException {
        if (manual || target.interrupted() || link.reconnecting() || !host.liveReady() || !video.valid(target.epoch())
                || (obj.has("token") && integer(obj,"token") != target.desired())) return;
        int id = integer(obj,"id"), epoch = integer(obj,"epoch");
        boolean live = flag(obj,"live"), swipe = flag(obj,"swipe");
        if (obj.has("held")) {
            boolean held = flag(obj,"held");
            boolean paused = target.inputPaused();
            int tap = target.tap(), keyboard = target.keyboard(), focus = target.focus(), pending = target.outstanding();
            if (!obj.has("token") || !target.hold(id,integer(obj,"token"),epoch,live,swipe,held)) return;
            if (held) {
                client.target(0,false);
                if (!paused) freezeInput(tap,keyboard,focus,pending);
            } else {
                client.target(epoch,swipe);
                connectionChanged();
            }
            return;
        }
        boolean update = target.ready();
        boolean revoked = target.swipe() && !swipe;
        boolean keyboard = Boolean.TRUE.equals(obj.opt("keyboard"));
        boolean manualInput = keyboard && Boolean.TRUE.equals(obj.opt("manualKeyboard"));
        boolean extended = manualInput && Boolean.TRUE.equals(obj.opt("shortcuts"));
        boolean lostExtension = shortcuts && !extended;
        boolean modeChanged = manualInput != target.manualKeyboard();
        boolean keyboardChanged = keyboard != target.keyboardSupported();
        if (!target.confirm(id,epoch,live,swipe,keyboard,manualInput) || target.held()) return;
        shortcuts = extended;
        client.target(target.live() ? target.epoch() : 0,target.swipe());
        if (update) {
            if (revoked && link.motion.engine.active() && link.motion.engine.peak >= GestureEngine.SWIPE_FINGERS)
                touch.interrupt("三指切换已暂停");
            if (modeChanged || lostExtension || (!keyboard && target.keyboard() > 0)) blur(false);
            else if (sheet == Sheet.GESTURES || (tools && keyboardChanged)) paint();
            return;
        }
        confirmed++;
        inputRevision = client.inputRevision();
        waitSince = 0;
        timedOut = false;
        tools = !target.live();
        paint();
        if (target.live() && fallback) notice("切换超时，已恢复"+name());
        fallback = false;
    }

    private void stopInput() {
        shortcuts = false;
        pauseHint.clear();
        editorInterrupted = gestureInterrupted = false;
        editorRevokedUntil = 0;
        client.target(0,false);
        touch.interrupt("屏幕或控制权限改变");
        if (target.keyboard() > 0 || target.resumingKeyboard()) cancelEditor();
        hideEditor(false);
        target.blur();
        editAt = 0;
    }

    private void freezeInput(int tap,int keyboard,int focus,int pending) {
        // The host may revoke the editor immediately before its hold.
        long time = now();
        unconfirmedAction |= client.takeUnknownRelease() || pending > 0 || time < uncertainUntil;
        editorInterrupted |= editor != null || keyboard != 0 || time < editorRevokedUntil;
        editorRevokedUntil = 0;
        gestureInterrupted |= link.motion.contact.held() || link.motion.engine.active() || (tap != 0 && focus == 0);
        pauseHint.begin(time,editorInterrupted || gestureInterrupted || unconfirmedAction);
        inputPauses++;
        touch.interrupt("控制已暂停，请重新落指");
        if (shortcuts && editor != null && !unconfirmedAction && sheet == Sheet.NONE
                && host.liveReady() && video.valid(target.epoch())
                && target.rememberKeyboard(keyboard,focus,pending,time,client.markKeyboardPause())) {
            // Remove the old InputConnection and composition immediately. The
            // host may retain its identity only for a short same-field check.
            tools = true;
        } else sendBlur(tap,keyboard,focus);
        editAt = 0;
        hideEditor(false);
        // Avoid removing local controls under a finger during a quiet gap.
        if (pauseHint.visible() || (focus != 0 && tools)) paint();
    }

    private void resume() {
        if (closed || target.desired() == 0 || target.interrupted()) return;
        boolean automatic = !manual;
        manual = false;
        stopInput();
        target.suspend();
        waitSince = now();
        sheet = Sheet.NONE;
        timedOut = false;
        if (automatic && target.request() > 0 && target.epoch() > 0) {
            automaticResumes++;
            stream.send("resume","id",target.request(),"epoch",target.epoch());
        } else stream.send("resume");
        paint();
    }

    private void pause() {
        manual = true;
        stopInput();
        target.suspend();
        waitSince = 0;
        stream.send("pause");
        paint();
    }

    void focusChanged(boolean focus) {
        if (closed) return;
        if (!focus) blur(false);
        connectionChanged();
    }

    void viewportChanged() {
        if (closed) return;
        blur(false);
        if (target.ready()) resume();
        else paint();
    }

    void connectionChanged() {
        if (closed || target.desired() == 0 || manual) return;
        if (link.reconnecting() || !host.liveReady()) {
            if (target.interrupted()) return;
            stoppedAt = now();
            boolean unknown = target.outstanding() > 0;
            stopInput();
            target.interrupt();
            sheet = Sheet.NONE;
            paint();
            if (unknown) notice("请在 Mac 画面核对上次输入");
            return;
        }
        if (target.interrupted()) {
            if (link.inputPaused()) return;
            if (target.finishInterruption()) {
                earlyTargets++;
                waitSince = now();
                paint();
                maybeFrame();
            } else resume();
            return;
        }
        if (target.resumingKeyboard() && (!video.valid(target.epoch()) || target.resumeExpired(now()))) {
            blur(false);
            editorInterrupted = true;
        }
        if (!target.ready() || !target.live() || target.held()) return;
        int epoch = target.epoch();
        long revision = client.inputRevision();
        boolean fresh = link.live && client.canControl(epoch);
        // Even if a fresh echo overtook the UI poll, a pre-gap IME or
        // finger must never continue on the renewed input lease.
        if (!target.inputPaused() && (!fresh || inputRevision != revision)) {
            int tap = target.tap(), keyboard = target.keyboard(), focus = target.focus(), pending = target.outstanding();
            target.pauseInput();
            freezeInput(tap,keyboard,focus,pending);
        }
        if (target.inputPaused() && target.resumeInput(epoch,video.valid(epoch),fresh)) {
            inputRevision = revision;
            boolean redraw = pauseHint.visible();
            pauseHint.clear();
            if (redraw || tools) paint();
            else quietResumes++;
        }
        if (target.active() && (client.takeUnknownRelease() || unconfirmedAction)) {
            if (target.resumingKeyboard()) blur(false);
            unconfirmedAction = false;
            editorInterrupted = gestureInterrupted = false;
            notice(UNCERTAIN);
        } else if (target.resumingKeyboard()) {
            if (target.canResumeKeyboard(now(),client.keyboardHeartbeat()) && touchAllowed()) {
                editorInterrupted = gestureInterrupted = false;
                requestKeyboard(target.previousFocus());
            }
        } else if (target.active() && (editorInterrupted || gestureInterrupted)) {
            if (editorInterrupted) notice(target.manualKeyboard() ? "控制已恢复，请重新打开键盘"
                    : "控制已恢复，请重新点按 Mac 输入框");
            else notice("控制已恢复，请先抬起所有手指，再重新滑动");
            editorInterrupted = gestureInterrupted = false;
        }
    }

    private void tick() {
        if (closed) return;
        connectionChanged();
        long time = now();
        if (target.inputPaused() && pauseHint.reveal(time,false)) paint();
        if (target.interrupted()) {
            if (time-stoppedAt >= 10_000) { host.endLive("网络中断已超过 10 秒，连接已结束。"); return; }
        } else if (waitSince > 0 && time-waitSince >= (target.count() > 0 ? 3000 : 10000)) {
            waitSince = 0;
            if (target.count() == 0) { host.endLive("等待共享授权超时，请重新扫码。"); return; }
            if (!fallback && target.visible() != 0 && target.visible() != target.desired()
                    && target.find(target.visible()) != null) select(target.visible(),true);
            else { timedOut = true; stopInput(); target.suspend(); paint(); }
        }
        if (editor == null && pan > 0 && !link.motion.contact.held()) restorePan();
        if (target.outstanding() > 0 && editAt > 0 && time-editAt >= 2000) {
            blur(false);
            notice("请在 Mac 画面核对上次输入");
        }
        expireFocus(time);
        postDelayed(poll,100);
    }

    private boolean expireFocus(long time) {
        if (!target.focusExpired(time-requestedAt)) return false;
        boolean requested = target.keyboard() != 0;
        blur(false);
        if (requested) notice("输入位置确认超时，请检查当前屏幕后重新打开键盘");
        return true;
    }

    boolean touchAllowed() {
        return sheet == Sheet.NONE && !closed && !manual && host.liveReady() && link.live && !link.reconnecting()
                && target.active() && video.valid(target.epoch()) && client.canControl(target.epoch())
                && client.inputRevision() == inputRevision;
    }

    @Override public boolean dispatchTouchEvent(MotionEvent event) {
        // This overlay sees DOWN before the video surface, including taps on
        // local tools and screen edges. Don't rebuild tools under that finger.
        if (event.getActionMasked() == MotionEvent.ACTION_DOWN && (target.resumingKeyboard()
                || (target.keyboard() != 0 && (target.focus() == 0 || target.keyboardAfterEdits())))) {
            if (target.keyboardAfterEdits()) target.cancelKeyboardWait();
            else {
                cancelEditor();
                target.blur();
                editorInterrupted = false;
            }
            boolean consumed = super.dispatchTouchEvent(event);
            if (banner != null && banner.getTag() == target) {
                chrome.removeView(banner);
                banner = null;
            }
            return consumed;
        }
        return super.dispatchTouchEvent(event);
    }

    private boolean overlaps(View element,MotionEvent event) {
        if (element == null || !element.isShown()) return false;
        element.getHitRect(hit);
        for (int i=0; i<event.getPointerCount(); i++)
            if (hit.contains((int)event.getX(i),(int)event.getY(i))) return true;
        return false;
    }

    boolean remoteTouch(MotionEvent event) {
        int action = event.getActionMasked();
        boolean down = action == MotionEvent.ACTION_DOWN || action == MotionEvent.ACTION_POINTER_DOWN;
        if (!touchAllowed()) {
            if (down && sheet == Sheet.NONE && target.ready() && target.live()) {
                // The worker can close the gate between UI polls. Reject this
                // DOWN even if a recovery receipt races connectionChanged().
                gestureInterrupted = true;
                connectionChanged();
                if (target.inputPaused() && pauseHint.reveal(now(),true)) paint();
            }
            restorePan();
            return false;
        }
        if (overlaps(floating,event) || overlaps(handle,event)
                || (down && overlaps(banner,event)) || overlaps(keyBar,event)) {
            restorePan();
            return false;
        }
        if (down) {
            int i = event.getActionIndex();
            int edge = ui.dp(24);
            int x = (int)event.getX(i), y = (int)event.getY(i);
            if (x < edge || y < edge || x >= getWidth()-edge || y >= getHeight()-edge
                    || !video.bounds().contains(x,y+pan)) return false;
            if (action == MotionEvent.ACTION_DOWN) {
                editorRevokedUntil = 0;
                blur(true);
                if (tools) { tools = false; paint(); }
                fade();
            } else if (event.getPointerCount() == GestureEngine.SWIPE_FINGERS && !target.swipe()) {
                notice(NO_SWIPE);
                return false;
            }
        }
        if (action == MotionEvent.ACTION_UP || action == MotionEvent.ACTION_CANCEL) restorePan();
        return true;
    }

    void tapped(int stroke) {
        if (!touchAllowed()) return;
        target.tapped(stroke);
        if (!target.manualKeyboard()) requestedAt = now();
    }

    private void keyboard() {
        if (!touchAllowed()) {
            connectionChanged();
            if (target.inputPaused() && pauseHint.reveal(now(),true)) paint();
            return;
        }
        if (target.focus() != 0) {
            if (!target.manualKeyboard()) {
                requestedAt = now();
                showEditor(true);
                return;
            }
            if (target.waitForEdits()) {
                notice("正在确认上次输入…");
                banner.setTag(target);
                return;
            }
            blur(false);
        }
        if (!target.canRequestKeyboard()) return;
        requestKeyboard(0);
    }

    private void requestKeyboard(int resumeFocus) {
        int seq = target.requestKeyboard();
        if (seq == 0) {
            notice("正在确认刚才的点按…");
            return;
        }
        requestedAt = now();
        boolean sent;
        if (resumeFocus > 0) sent = stream.send("keyboard","id",target.request(),"token",target.visible(),
                "epoch",target.epoch(),"seq",seq,"tap",target.lastScreenTap(),"resumeFocus",resumeFocus);
        else if (target.manualKeyboard()) sent = stream.send("keyboard","id",target.request(),"token",target.visible(),
                "epoch",target.epoch(),"seq",seq,"tap",target.lastScreenTap());
        else sent = stream.send("keyboard","id",target.request(),"token",target.visible(),"epoch",target.epoch(),"seq",seq);
        if (sent) {
            if (resumeFocus == 0) keyboardRequests++;
            notice(resumeFocus > 0 ? "正在恢复键盘…" : "正在确认 Mac 输入位置…");
            banner.setTag(target);
        } else target.blur();
    }

    private void focusReply(JSONObject obj,boolean grant) throws JSONException {
        if (target.resumeExpired(now())) {
            blur(false);
            notice("键盘恢复超时，请重新打开键盘");
            return;
        }
        if (expireFocus(now())) return; // The reply may overtake the next UI poll.
        // A manual reply must echo a positive integer and tap=0. A tap
        // reply must omit keyboard, even when the two counters coincide.
        boolean manualReply = obj.has("keyboard");
        if (manualReply != (target.keyboard() > 0 || target.resumingKeyboard())) return;
        try {
            int seq = manualReply ? integer(obj,"keyboard") : 0;
            int epoch = integer(obj,"epoch"), tap = integer(obj,"tap"), focus = integer(obj,"focus");
            if (!grant && tap == 0 && target.revokedBeforeHold(epoch,seq,focus)) {
                blur(false);
                return;
            }
            if (seq != target.keyboard() || epoch != target.epoch() || tap != target.tap()) return;
            boolean resuming = target.resumingKeyboard();
            if (grant) {
                if (!touchAllowed() || !target.currentSource(client.lastTap()) || target.focus() != 0 || focus == 0)
                    return;
                readEditor(obj);
                if (!target.grant(epoch,tap,seq,focus)) return;
                grants++;
                showEditor(manualReply && !resuming);
                return;
            }
            ControlTarget.Revocation result = target.revoked(epoch,tap,seq,focus);
            if (result == ControlTarget.Revocation.STALE) return;
            boolean typing = editor != null;
            if (typing) editorRevokedUntil = now()+2600;
            editAt = 0;
            hideEditor(false);
            paint();
            if (result == ControlTarget.Revocation.UNCONFIRMED) {
                rejected++;
                notice(UNCERTAIN);
            } else if (result == ControlTarget.Revocation.DENIED) {
                notice(resuming ? "输入位置已改变，请重新打开键盘" : "请点按当前屏幕的输入位置，再打开键盘");
            } else if (typing) notice(target.manualKeyboard() ? "输入已取消，请确认输入位置后重新打开键盘"
                    : "输入已取消，请重新点按输入框");
        } catch (JSONException malformed) {
            if (!manualReply) throw malformed;
            // No new focus was installed. The bounded request will expire.
        }
    }

    private void readEditor(JSONObject obj) throws JSONException {
        JSONArray bounds = obj.getJSONArray("rect");
        if (bounds.length() != 4) throw new JSONException("Focus rectangle");
        for (int i=0; i<4; i++) {
            rect[i] = number(bounds.get(i),false);
            if (rect[i] > LiveWire.SCALE) throw new JSONException("Focus rectangle");
        }
        if (rect[2] == 0 || rect[3] == 0 || rect[0]+rect[2] > LiveWire.SCALE+1
                || rect[1]+rect[3] > LiveWire.SCALE+1) throw new JSONException("Focus rectangle");
        multiline = flag(obj,"multiline");
    }

    private void sendBlur(int tap,int keyboard,int focus) {
        if (keyboard > 0)
            stream.send("blur","epoch",target.epoch(),"tap",0,"keyboard",keyboard,"focus",focus);
        else if (tap > 0) stream.send("blur","epoch",target.epoch(),"tap",tap,"focus",focus);
    }

    private void cancelEditor() {
        if (target.resumingKeyboard() && target.keyboard() == 0)
            sendBlur(0,target.previousKeyboard(),target.previousFocus());
        else sendBlur(target.tap(),target.keyboard(),target.focus());
    }

    private void blur(boolean holdPan) {
        if (!target.hasSource() && !target.resumingKeyboard() && editor == null) return;
        cancelEditor();
        target.blur();
        editAt = 0;
        hideEditor(holdPan);
        if (!closed) paint();
    }

    private void edit(int epoch,int focus,String operation,String text) {
        if (editor == null || !target.matches(epoch,focus)) return;
        if (operation.equals("shortcut") && (!target.manualKeyboard() || !shortcuts)) return;
        if (!touchAllowed()) {
            rejected++;
            editorInterrupted = true;
            connectionChanged();
            return;
        }
        int seq = target.allocateEdit(focus);
        if (seq == 0) {
            blur(false);
            notice("输入待确认，请核对后再试");
            return;
        }
        if (target.outstanding() == 1) {
            editAt = now();
            editStatus.setText("发送中…");
        }
        if (text == null) stream.send("edit","epoch",epoch,"focus",focus,"seq",seq,"op",operation);
        else stream.send("edit","epoch",epoch,"focus",focus,"seq",seq,"op",operation,"text",text);
    }

    private void showEditor(boolean fromKeyboard) {
        if (editor != null || target.focus() == 0 || !touchAllowed()) return;
        int epoch = target.epoch(), focus = target.focus();
        manualOpening = fromKeyboard;
        tools = false;
        imeSeen = false;
        boolean extended = target.manualKeyboard() && shortcuts;
        editor = new RemoteEditor(host,multiline,extended,new ImeCommit.Sink() {
            @Override public boolean room(int count) { return target.matches(epoch,focus) && target.room(count); }
            @Override public void edit(String operation,String text) {
                RemoteDesktop.this.edit(epoch,focus,operation,text);
            }
            @Override public void invalid() {
                notice("无法输入这段文字，请分次输入普通文本");
            }
            @Override public void dismiss() { dismissEditor(); }
        });
        LinearLayout bar = ui.stack(true);
        bar.setPadding(ui.dp(16),0,ui.dp(12),0);
        bar.setBackgroundColor(0xff171b21);
        editStatus = ui.label("输入到 Mac",14,ACCENT,false);
        editStatus.setMinWidth(ui.dp(110));
        ui.leading(editStatus,R.drawable.ic_keyboard,20,ACCENT);
        bar.addView(editStatus);
        RemoteEditor current = editor;
        if (extended) {
            // Keep the private IME context off the visible action strip.
            ui.place(bar,current,1,1,0);
            HorizontalScrollView scroll = new HorizontalScrollView(host);
            scroll.setHorizontalScrollBarEnabled(false);
            scroll.setHorizontalFadingEdgeEnabled(true);
            scroll.setFadingEdgeLength(ui.dp(12));
            LinearLayout keys = ui.stack(true);
            for (ImeCommit.Shortcut key : ImeCommit.Shortcut.values()) {
                TextView button = ui.action(key.label,0,INK,() -> {
                    if (editor == current && shortcuts && target.matches(epoch,focus) && touchAllowed())
                        current.shortcut(key);
                });
                button.setContentDescription(key.description);
                keys.addView(button);
            }
            scroll.addView(keys,AUTO,ui.dp(48));
            ui.fill(bar,scroll);
            editStatus.setOnClickListener(v -> current.show(() -> editor == current && touchAllowed()));
        } else {
            editor.setPadding(ui.dp(20),0,0,0);
            ui.fill(bar,editor);
        }
        bar.addView(ui.action("收起",R.drawable.ic_down,INK,this::dismissEditor));
        keyBar = bar;
        ui.add(this,bar,FILL,52,Gravity.BOTTOM,0,0);
        paint();
        positionEditor();
        requestApplyInsets();
        current.show(() -> editor == current && link.desktop == this
                && target.matches(epoch,focus) && target.currentSource(client.lastTap()) && touchAllowed());
    }

    private void hideEditor(boolean holdPan) {
        if (editor != null) {
            RemoteEditor old = editor;
            editor = null;
            old.revoke();
            removeView(keyBar);
            keyBar = null;
            editStatus = null;
            imeSeen = false;
        }
        if (!holdPan) restorePan();
    }

    private void restorePan() {
        if (editor == null) {
            pan = 0;
            video.pan(0);
        }
    }

    private void dismissEditor() {
        if (editor == null) return;
        tools = true;
        if (target.manualKeyboard() && target.outstanding() == 0) {
            blur(false);
            return;
        }
        hideEditor(false);
        paint();
    }

    private void updateInsets(int bottom,boolean visible) {
        imeBottom = bottom;
        imeVisible = visible;
        if (editor == null) return;
        if (visible && !imeSeen) {
            editor.cancelShowRetry();
            imeSeen = true;
            visibleImes++;
            if (manualOpening) manualIme++;
            worstIme = Math.max(worstIme,now()-requestedAt);
        } else if (!visible && imeSeen) {
            RemoteEditor current = editor;
            post(() -> { if (editor == current && !imeVisible) dismissEditor(); });
        }
        positionEditor();
    }

    private void positionEditor() {
        if (editor == null || getHeight() < 1) return;
        Rect picture = video.bounds();
        float sy = picture.height()/(float)LiveWire.SCALE;
        int top = picture.top + Math.round(rect[1]*sy);
        int bottom = Math.round((rect[1]+rect[3])*sy) + picture.top;
        int available = getHeight() - imeBottom - ui.dp(52);
        int margin = ui.dp(24);
        pan = Math.max(0,Math.min(top-margin,bottom+margin-available));
        video.pan(pan);
        keyBar.setTranslationY(-imeBottom);
    }

    void back() {
        if (editor != null) { dismissEditor(); return; }
        if (target.resumingKeyboard()) { blur(false); editorInterrupted = false; return; }
        if (sheet != Sheet.NONE && sheet != Sheet.SELECT) {
            sheet = target.desired() == 0 && target.count() > 0 ? Sheet.SELECT : Sheet.NONE;
            paint();
        } else if (sheet == Sheet.SELECT && target.ready()) {
            sheet = Sheet.NONE;
            paint();
        } else open(Sheet.LEAVE);
    }

    private void open(Sheet next) {
        touch.interrupt("打开本地工具");
        blur(false);
        sheet = next;
        paint();
    }

    private String name() {
        ControlTarget.Screen screen = target.find(target.desired());
        return screen == null ? "屏幕" : screen.name;
    }

    private void paint() {
        if (closed) return;
        chrome.removeAllViews();
        banner = handle = floating = null;
        if (sheet == Sheet.LEAVE) { leave(); return; }
        if (editor != null) return;
        if (target.interrupted()) {
            pending("正在重新连接…","网络波动，请稍候。",BG);
            return;
        }
        if (manual) {
            LinearLayout row = banner();
            TextView label = ui.label("已暂停操作，画面仍在共享",15,INK,false);
            ui.leading(label,R.drawable.ic_pause,21,AMBER);
            row.addView(label);
            row.addView(ui.action("恢复控制",0,ACCENT,this::resume));
            tools = true;
            toolbar();
            return;
        }
        if (sheet == Sheet.SELECT) { choose(); return; }
        if (timedOut) {
            LinearLayout box = modal(420,BG);
            box.addView(ui.label("等待画面超时",20,INK,true));
            ui.place(box,ui.label("没有收到新的画面确认，控制已暂停。",15,MUTED,false),AUTO,AUTO,12);
            ui.place(box,ui.primary("重新选屏",R.drawable.ic_screen,() -> open(Sheet.SELECT)),AUTO,54,22);
            box.addView(disconnect());
            return;
        }
        if (!target.ready()) {
            pending(target.desired() == 0 ? "正在等待共享屏幕…" : "正在显示"+name()+"…",
                    "正在确认 Mac 画面",BG);
            return;
        }
        switch (sheet) {
            case GESTURES: gestures(); return;
            case QUALITY: quality(speed); return;
            case ASK:
                pending("已申请控制","等待 Mac 允许，期间仍为仅查看。",0x95070b11);
                return;
            default: break;
        }
        if (target.inputPaused() && pauseHint.visible()) {
            String onResume = target.resumingKeyboard() ? "控制已暂停，正在恢复键盘…"
                    : target.manualKeyboard() ? "控制已暂停，恢复后请重新打开键盘" : "控制已暂停，恢复后请重新点按输入框";
            String message = unconfirmedAction ? UNCERTAIN : editorInterrupted ? onResume
                    : gestureInterrupted ? "控制已暂停，恢复后请重新落指" : "控制已暂停，正在等待网络恢复";
            TextView label = ui.label(message,15,INK,false);
            ui.leading(label,R.drawable.ic_pause,21,AMBER);
            banner().addView(label);
        } else if (!target.live()) {
            LinearLayout row = banner();
            TextView label = ui.label("仅查看　·　"+name(),15,INK,false);
            ui.leading(label,R.drawable.ic_eye,20,ACCENT);
            row.addView(label);
            row.addView(ui.action("申请控制",0,ACCENT,() -> {
                if (stream.send("ask")) open(Sheet.ASK);
            }));
        }
        if (tools) toolbar();
        else {
            FrameLayout hitArea = new FrameLayout(host);
            View dots = ui.symbol(R.drawable.ic_dot,INK,20);
            dots.setPadding(ui.dp(8),ui.dp(8),ui.dp(8),ui.dp(8));
            dots.setBackground(ui.box(0xf31a1d22,LINE,18));
            ui.add(hitArea,dots,36,36,Gravity.CENTER,0,0);
            hitArea.setContentDescription("展开工具条");
            hitArea.setOnClickListener(v -> {
                touch.interrupt("打开工具条");
                tools = true;
                paint();
            });
            handle = hitArea;
            ui.add(chrome,hitArea,52,52,Gravity.END|Gravity.CENTER_VERTICAL,24,0);
            fade();
        }
    }

    private void fade() {
        View current = handle;
        if (current == null) return;
        current.animate().cancel();
        current.setAlpha(1f);
        current.animate().alpha(.30f).setDuration(240).setStartDelay(4000).start();
    }

    private TextView disconnect() {
        return ui.action("断开",R.drawable.ic_power,ALERT,() -> open(Sheet.LEAVE));
    }

    private void toolbar() {
        LinearLayout row = ui.stack(true);
        row.setPadding(ui.dp(6),ui.dp(3),ui.dp(6),ui.dp(3));
        row.setBackground(ui.box(0xfa171b21,LINE,14));
        row.setElevation(ui.dp(6));
        row.setClickable(true);
        boolean compact = getResources().getConfiguration().screenWidthDp < 720;
        if (!manual) {
            TextView name = ui.action(name(),R.drawable.ic_screen,ACCENT,
                    target.count() > 1 ? () -> open(Sheet.SELECT) : null);
            name.setMaxWidth(ui.dp(compact ? 126 : 206));
            name.setEllipsize(android.text.TextUtils.TruncateAt.END);
            row.addView(name);
            if (target.live()) {
                boolean keyboard = target.focus() > 0 || target.canRequestKeyboard();
                tool(row,"键盘",R.drawable.ic_keyboard,keyboard ? ACCENT : MUTED,compact,
                        keyboard ? this::keyboard : null);
                tool(row,"手势",R.drawable.ic_touch,INK,compact,() -> open(Sheet.GESTURES));
            }
            tool(row,"画质",R.drawable.ic_quality,INK,compact,() -> open(Sheet.QUALITY));
            if (target.live()) tool(row,"暂停",R.drawable.ic_pause,INK,compact,this::pause);
        }
        tool(row,"断开",R.drawable.ic_power,ALERT,compact,() -> open(Sheet.LEAVE));
        if (!manual) tool(row,"收起工具条",R.drawable.ic_down,INK,true,() -> { tools = false; paint(); });
        HorizontalScrollView holder = new HorizontalScrollView(host);
        holder.setHorizontalScrollBarEnabled(false);
        holder.addView(row,AUTO,ui.dp(56));
        floating = holder;
        int bottom = Math.max(ui.dp(80),video.getHeight()-video.bounds().bottom+ui.dp(80));
        LayoutParams lp = new LayoutParams(AUTO,ui.dp(56),Gravity.CENTER_HORIZONTAL|Gravity.BOTTOM);
        lp.leftMargin = lp.rightMargin = ui.dp(20);
        lp.bottomMargin = Math.min(bottom,Math.max(ui.dp(24),getHeight()/3));
        chrome.addView(holder,lp);
    }

    private void tool(LinearLayout row,String name,int icon,int color,boolean compact,Runnable task) {
        TextView button = ui.action(compact ? "" : name,icon,color,task);
        button.setContentDescription(name);
        if (task == null) button.setAlpha(.65f);
        row.addView(button);
    }

    private LinearLayout banner() {
        if (banner != null) chrome.removeView(banner);
        LinearLayout row = ui.stack(true);
        row.setMinimumHeight(ui.dp(50));
        row.setBackground(ui.box(0xfa13181f,LINE,14));
        row.setElevation(ui.dp(5));
        row.setClickable(true);
        row.setPadding(ui.dp(16),ui.dp(4),ui.dp(16),ui.dp(4));
        int top = video.bounds().top + ui.dp(38);
        LayoutParams lp = new LayoutParams(AUTO,AUTO,Gravity.TOP|Gravity.CENTER_HORIZONTAL);
        lp.topMargin = Math.min(top,ui.dp(100));
        lp.leftMargin = lp.rightMargin = ui.dp(20);
        chrome.addView(row,lp);
        banner = row;
        return row;
    }

    private void notice(String message) {
        if (closed) return;
        if (UNCERTAIN.equals(message)) uncertainUntil = now()+2600;
        else if (now() < uncertainUntil) message = UNCERTAIN+"\n"+message;
        LinearLayout row = banner();
        TextView label = ui.label(message,15,INK,false);
        ui.leading(label,R.drawable.ic_info,20,ACCENT);
        row.addView(label);
        postDelayed(() -> {
            if (row != banner || closed) return;
            chrome.removeView(row);
            banner = null;
            if (manual || target.interrupted() || target.inputPaused() || !target.live()) paint();
        },2600);
    }

    private LinearLayout modal(int width,int background) {
        chrome.removeAllViews();
        ScrollView overlay = new ScrollView(host);
        overlay.setBackgroundColor(background);
        overlay.setFillViewport(true);
        overlay.setClickable(true);
        FrameLayout wrap = new FrameLayout(host);
        overlay.addView(wrap,FILL,AUTO);
        LinearLayout box = ui.panel();
        int w = Math.max(240,Math.min(width,getResources().getConfiguration().screenWidthDp-40));
        ui.add(wrap,box,w,AUTO,Gravity.CENTER,0,0);
        chrome.addView(overlay,new LayoutParams(FILL,FILL));
        return box;
    }

    private void pending(String title,String note,int background) {
        LinearLayout box = modal(410,background);
        if (background == BG) { box.setBackground(null); box.setElevation(0); }
        ui.place(box,ui.ring(GREEN),64,64,8);
        ui.place(box,ui.label(title,20,INK,true),AUTO,AUTO,18);
        ui.place(box,ui.label(note,15,MUTED,false),AUTO,AUTO,9);
        ui.place(box,sheet == Sheet.ASK ? ui.action("返回查看",0,ACCENT,this::back) : disconnect(),AUTO,48,16);
    }

    private void leave() {
        LinearLayout box = modal(440,target.ready() || manual ? 0xa6070b11 : BG);
        ui.place(box,ui.label("断开与 Mac 的连接？",21,INK,true),AUTO,AUTO,12);
        ui.place(box,ui.label("再次连接时，需要在 Mac 上重新确认。",15,MUTED,false),AUTO,AUTO,12);
        LinearLayout row = ui.stack(true);
        row.addView(ui.action("取消",0,INK,this::back));
        TextView stop = ui.primary("断开",0,() -> host.endLive("已断开与 Mac 的连接。"));
        stop.setTextColor(0xffffffff);
        stop.setBackground(host.panel(0xffbd2633,12));
        ui.place(row,stop,114,50,0);
        ui.place(box,row,AUTO,AUTO,24);
    }

    private void choose() {
        boolean first = !target.ready();
        LinearLayout box = modal(720,first ? BG : 0xa6070b11);
        ui.header(box,first ? target.live() ? "选择要控制的屏幕" : "选择要查看的屏幕" : "切换屏幕",
                first ? () -> open(Sheet.LEAVE) : this::back);
        TextView description = ui.label((lostScreen ? "原屏幕已停止共享　·　" : "Mac　·　")
                +"已授权 "+target.count()+" 块屏幕",15,MUTED,false);
        description.setGravity(Gravity.START);
        ui.place(box,description,FILL,AUTO,4);
        HorizontalScrollView scroll = new HorizontalScrollView(host);
        scroll.setFillViewport(true);
        LinearLayout tiles = ui.stack(true);
        scroll.addView(tiles,AUTO,AUTO);
        int available = getResources().getConfiguration().screenWidthDp;
        int maxWidth = Math.max(132,Math.min(280,(available-136)/2));
        boolean stacked = target.count() == 2 && Math.abs((long)target.at(0).y-target.at(1).y)
                > Math.abs((long)target.at(0).x-target.at(1).x);
        if (stacked) tiles.setOrientation(LinearLayout.VERTICAL);
        for (int k=0; k<target.count(); k++) {
            ControlTarget.Screen s = target.at(stacked && target.at(0).y > target.at(1).y ? 1-k : k);
            boolean on = s.token == target.visible() && !first;
            LinearLayout tile = ui.stack(false);
            tile.setBackground(ui.box(on ? 0xff183535 : 0xff252a31,on ? GREEN : 0xff687380,12));
            int icon = s.name.contains("内建") ? R.drawable.ic_mac : R.drawable.ic_screen;
            ui.place(tile,ui.symbol(icon,on ? ACCENT : INK,38),38,38,0);
            ui.place(tile,ui.label(s.name,17,INK,true),AUTO,AUTO,10);
            String subtitle = on ? (target.live() ? "✓  正在控制" : "✓  正在查看") : s.width+" × "+s.height;
            ui.place(tile,ui.label(subtitle,14,on ? ACCENT : MUTED,false),AUTO,AUTO,5);
            tile.setFocusable(true);
            tile.setOnClickListener(v -> { if (on) back(); else select(s.token,false); });
            int height = stacked ? 128 : Math.min(174,Math.max(134,Math.round(maxWidth*s.height/(float)s.width)));
            int width = Math.min(maxWidth,Math.max(132,Math.round(height*s.width/(float)s.height)));
            LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(ui.dp(width),ui.dp(height));
            lp.setMargins(ui.dp(10),ui.dp(7),ui.dp(10),ui.dp(7));
            tiles.addView(tile,lp);
        }
        ui.place(box,scroll,FILL,AUTO,18);
        TextView tip = ui.label(target.live() ? "切换后，操作跟随所选屏幕，不受鼠标位置影响。" : "仅可观看共享画面，无法操作 Mac。",14,MUTED,false);
        ui.leading(tip,target.live() ? R.drawable.ic_cursor : R.drawable.ic_eye,18,MUTED);
        ui.place(box,tip,AUTO,AUTO,20);
        if (first) ui.add(chrome,ui.brand(),AUTO,48,Gravity.START|Gravity.TOP,30,20);
    }

    private void gestures() {
        LinearLayout box = modal(640,0xa6070b11);
        ui.header(box,"手势指南",this::back);
        if (target.inputPaused() && pauseHint.visible()) {
            ui.detail(box,R.drawable.ic_pause,"控制已暂停","恢复后可重新操作，请先抬起所有手指。");
        } else ui.detail(box,R.drawable.ic_screen,"三指横滑",target.swipe()
                ? "在所选屏幕上左右切换桌面。" : NO_SWIPE);
        ui.detail(box,R.drawable.ic_mac,"切换显示器",target.count()>1
                ? "点右侧把手，再点工具条中的屏幕名称，选择另一块已共享的屏幕。"
                : "当前仅共享一屏。可在 Mac「触界」的「管理屏幕」中选择更多屏幕。");
        ui.detail(box,R.drawable.ic_cursor,"单指轻点",target.manualKeyboard()
                ? "点按定位。输入时展开右侧工具条，点「键盘」。"
                : "点按目标。点中支持的普通输入框可调出键盘。");
        ui.detail(box,R.drawable.ic_touch,"长按拖动","按住后移动，抬起手指即可松开。");
        ui.detail(box,R.drawable.ic_touch,"双指滑动","上下滚动页面，双指捏合可缩放内容。");
        ui.detail(box,R.drawable.ic_mac,"三指竖滑",target.swipe()
                ? "上滑打开调度中心，下滑查看当前应用窗口。多屏时系统总览可能同时出现在各屏。"
                : "多屏时需在 Mac 开启独立空间并授权控制全部显示器。");
        ui.line(box);
        ui.place(box,ui.label("从画面中间起手，避免触发系统边缘手势。",14,MUTED,false),AUTO,AUTO,16);
    }

    private void showPicture(TextView label,MeshSession mesh) {
        String latest = video.pictureSummary();
        if (mesh != null) latest += "\n" + mesh.stats().receivedRoute();
        if (!latest.contentEquals(label.getText())) label.setText(latest);
        label.postDelayed(() -> {
            if (!closed && label.isAttachedToWindow() && link.mesh() == mesh) showPicture(label,mesh);
        },1000);
    }

    private void quality(boolean selected) {
        LinearLayout box = modal(500,0x98070b11);
        ui.header(box,"画质偏好",this::back);
        ui.place(box,ui.label("本次连接生效",14,MUTED,false),AUTO,AUTO,4);
        TextView summary = ui.label("",14,MUTED,false);
        ui.place(box,summary,AUTO,AUTO,4);
        showPicture(summary,link.mesh());
        for (int i=0; i<2; i++) {
            boolean fast = i==1;
            ui.line(box);
            LinearLayout row = ui.stack(true);
            LinearLayout details = ui.stack(false);
            details.setGravity(Gravity.START);
            details.addView(ui.label(fast ? "流畅优先" : "清晰优先",16,INK,true));
            TextView note = ui.label(fast ? "允许降低分辨率，减少快速移动时的停顿。" : "保持文字清晰，网络波动时可能降低帧率。",14,MUTED,false);
            note.setGravity(Gravity.START);
            ui.place(details,note,AUTO,AUTO,5);
            ui.fill(row,details);
            row.addView(ui.label(fast == selected ? "◉" : "○",23,fast == selected ? GREEN : MUTED,false));
            row.setMinimumHeight(ui.dp(76));
            row.setOnClickListener(v -> quality(fast));
            ui.place(box,row,FILL,AUTO,6);
        }
        ui.line(box);
        LinearLayout buttons = ui.stack(true);
        TextView current = ui.label(name(),14,MUTED,false);
        current.setGravity(Gravity.START|Gravity.CENTER_VERTICAL);
        ui.leading(current,R.drawable.ic_screen,18,MUTED);
        ui.fill(buttons,current);
        buttons.addView(ui.primary("应用",0,() -> {
            if (stream.send("quality","speed",selected)) {
                speed = selected;
                back();
                notice(selected ? "已选择流畅优先" : "已选择清晰优先");
            }
        }));
        ui.place(box,buttons,FILL,AUTO,20);
    }
}
