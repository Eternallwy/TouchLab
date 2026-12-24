package dev.leo.touchlab;

import android.annotation.SuppressLint;
import android.content.Context;
import android.graphics.Canvas;
import android.graphics.Paint;
import android.graphics.RectF;
import android.graphics.Typeface;
import android.os.Build;
import android.os.SystemClock;
import android.view.HapticFeedbackConstants;
import android.view.MotionEvent;
import android.view.View;

/** Shared touch surface. Only an explicitly paired live session has a motion sink. */
final class TouchSurface extends View {
    private final GestureEngine g;
    private final TouchAudit audit;
    private LivePanel panel;
    private LiveMotion live;
    private long downAt=-1;
    private long pointerDeadline;
    private final Runnable pointerTimer = () -> {
        pointerDeadline=0;
        if (panel==null || panel.video==null || panel.motion!=live || !currentTouch()) return;
        if (panel.video.tickPointer(SystemClock.uptimeMillis())) {
            performHapticFeedback(HapticFeedbackConstants.LONG_PRESS);
        }
        invalidate();
    };
    private final Runnable deadline = this::expireMotion;

    private void expireMotion() {
        if (live != null && live.expired(SystemClock.uptimeMillis())) {
            // The three-finger recognizer starts on every DOWN. Its limit
            // must not retire a separate, still-confirmed one-finger drag.
            if (panel.motion==live && panel.video!=null && !panel.video.dragging()) cancelDirect();
            shown = 0;
            invalidate();
        }
    }
    private final Paint p = new Paint(Paint.ANTI_ALIAS_FLAG);
    private final float density;
    private final int[] ids = new int[5];
    private final float[] xs = new float[5], ys = new float[5];
    private final RectF exitTarget = new RectF();
    private final RectF switchTarget = new RectF(), toggleTarget = new RectF();
    private final RectF alignmentTarget = new RectF();
    private final RectF toolbar = new RectF();
    private final RectF recoveryTarget = new RectF();
    private RectF pressed;
    private boolean minimized;
    private int shown;
    // Keep control taps out of the measurements. If more fingers arrive,
    // deliver the original first pointer before forwarding the next frame.
    private MotionEvent pendingTap;
    private final boolean expanded;
    private final Runnable onExit, onResult;
    private static final int INK = 0xFF152F3B, MUTE = 0xFF526C7C, JADE = 0xFF056C61,
            ALERT = 0xFFA74428, SOFT = 0xFFEAF4F1;
    private static final int[] MARKS = {JADE,0xFF2464C8,0xFF8742B5,0xFFCB5A21,0xFFAA2F55};

    TouchSurface(Context c, LivePanel link, Runnable exit) {
        this(c,link.motion.engine,true,exit,() -> {},null);
        this.panel = link;
        this.live = link.motion;
        setKeepScreenOn(true);
        setContentDescription("共享画面支持点按、单指移动、长按拖动、双指滚动或缩放。三指横滑切换桌面，上下滑动查看窗口。轻点帧率旁的按钮切换匀速、标准或刷新对齐。系统返回可断开。");
    }

    TouchSurface(Context c, GestureEngine engine, boolean expanded, Runnable onExit, Runnable onResult,
                 TouchAudit audit) {
        super(c);
        density = getResources().getDisplayMetrics().density;
        this.g = engine;
        this.audit = audit;
        this.expanded = expanded;
        this.onExit = onExit;
        this.onResult = onResult;
        setContentDescription(audit != null ? "三指排查。三指自然落下，横滑过半后松开。"
                : expanded ? g.checks.next() : "三指手势测试区。进入全屏后记录六项动作。");
        setImportantForAccessibility(IMPORTANT_FOR_ACCESSIBILITY_YES);
    }

    void interrupt(String reason) {
        if (live!=null && panel.motion==live && pendingTap!=null && pressed==switchTarget
                && panel.recovering()) panel.blockedInput();
        // A connectivity check cannot turn a local exit / collapse press into
        // remote input. Keep only its local UP path, never its original DOWN.
        downAt=-1;
        if (live==null || !panel.quietReset || pressed==switchTarget) releaseTap();
        cancelDirect();
        if (audit != null) audit.interrupt(reason);
        if (!g.active()) return;
        if (live != null) {
            removeCallbacks(deadline);
            live.interrupt(SystemClock.uptimeMillis(),reason);
        } else g.interrupt(SystemClock.uptimeMillis(), reason);
        shown = 0;
        post(onResult);
        invalidate();
    }

    private void cancelDirect() {
        removeCallbacks(pointerTimer);
        pointerDeadline=0;
        if (panel!=null && panel.video!=null && panel.motion==live) panel.video.cancelDirect();
    }

    // Check the original DOWN, including when a timer or delayed UP races
    // recovery before the main thread has received the network notification.
    private boolean currentTouch() {
        if (live==null) return true;
        if (downAt<0 && pendingTap==null) return false;
        if (downAt>=0 && panel.motion==live && panel.acceptsDown(downAt)) return true;
        if (panel.motion==live) {
            panel.blockedInput();
            invalidate();
            if (panel.recoveredUntil>0)
                postInvalidateDelayed(Math.max(0,panel.recoveredUntil-SystemClock.uptimeMillis()));
        }
        interrupt("连接状态改变，请重新落指");
        return false;
    }

    private void direct(MotionEvent e, GestureEngine.Action action) {
        if (panel==null || panel.video==null || panel.motion!=live) return;
        // The first two contacts of a verification swipe must not move the
        // Mac pointer off the other display before its third contact lands.
        if (panel.desktop!=null && panel.desktop.checkingSwipe()) return;
        // pointer() cancels direct input on the third contact. Check ownership
        // first so a committed drag, scroll or pinch cannot turn into a swipe.
        if (action==GestureEngine.Action.ADD && e.getPointerCount()==GestureEngine.SWIPE_FINGERS
                && panel.video.blocksSwipe()) {
            live.interrupt(e.getEventTime(),"拖动、滚动或缩放中加入第三指，请重新落指");
        }
        boolean blocked=false;
        int owner=panel.video.dragOwner();
        for (int i=0;i<e.getPointerCount();i++) {
            if (owner>=0 && e.getPointerId(i)!=owner) continue;
            if (toolbar.contains(e.getX(i)/density,e.getY(i)/density)) { blocked=true; break; }
        }
        long next=panel.video.pointer(e,action,blocked,panel.live);
        if (next==pointerDeadline) return;
        removeCallbacks(pointerTimer);
        pointerDeadline=next;
        if (next!=0) postDelayed(pointerTimer,Math.max(0,next-SystemClock.uptimeMillis()));
    }

    @Override public void onWindowFocusChanged(boolean focused) {
        super.onWindowFocusChanged(focused);
        // During a focus transfer Android may never deliver the last UP.
        // MainActivity still interrupts the gesture and masks the screen.
        if (!focused && live!=null) live.contact.release();
    }

    @Override protected void onDetachedFromWindow() {
        if (live!=null) live.contact.release();
        if (live != null) interrupt("触控区已移除");
        releaseTap();
        super.onDetachedFromWindow();
    }

    private void releaseTap() {
        if (pendingTap == null) return;
        pendingTap.recycle();
        pendingTap = null;
        pressed = null;
    }

    private RectF target(float x, float y) {
        if (exitTarget.contains(x,y)) return exitTarget;
        if (switchTarget.contains(x,y)) return switchTarget;
        if (toggleTarget.contains(x,y)) return toggleTarget;
        if (alignmentTarget.contains(x,y)) return alignmentTarget;
        return null;
    }

    private void frame(MotionEvent e, GestureEngine.Action a, int history) {
        int n = e.getPointerCount();
        int which = e.getActionIndex();
        int id = which < n ? e.getPointerId(which) : -1;
        float cx = 0, cy = 0;
        shown = 0;
        for (int i = 0; i < n; i++) {
            float x = (history < 0 ? e.getX(i) : e.getHistoricalX(i, history)) / density;
            float y = (history < 0 ? e.getY(i) : e.getHistoricalY(i, history)) / density;
            cx += x; cy += y;
            if (shown == 5 || ((a == GestureEngine.Action.REMOVE || a == GestureEngine.Action.UP) && i == which)) continue;
            xs[shown] = x;
            ys[shown] = y;
            ids[shown++] = e.getPointerId(i);
        }
        long time = history < 0 ? e.getEventTime() : e.getHistoricalEventTime(history);
        cx /= Math.max(1,n);
        cy /= Math.max(1,n);
        if (live == null) g.event(a,time,id,n,cx,cy,getWidth()/density,getHeight()/density,expanded);
        else {
            live.event(a,time,SystemClock.uptimeMillis(),id,n,cx,cy,getWidth()/density,getHeight()/density);
            if (a == GestureEngine.Action.DOWN || !g.active()) removeCallbacks(deadline);
            if (a == GestureEngine.Action.DOWN && g.active())
                postDelayed(deadline,Math.max(0,time + LiveMotion.LIMIT_MS-SystemClock.uptimeMillis()));
        }
        if (!g.active()) shown = 0;
    }

    static GestureEngine.Action actionOf(MotionEvent e) {
        int mask = e.getActionMasked();
        if (Build.VERSION.SDK_INT >= 33 && (e.getFlags() & MotionEvent.FLAG_CANCELED) != 0
                && (mask == MotionEvent.ACTION_POINTER_UP || mask == MotionEvent.ACTION_UP))
            return GestureEngine.Action.LOST;
        switch (mask) {
            case MotionEvent.ACTION_DOWN: return GestureEngine.Action.DOWN;
            case MotionEvent.ACTION_POINTER_DOWN: return GestureEngine.Action.ADD;
            case MotionEvent.ACTION_MOVE: return GestureEngine.Action.MOVE;
            case MotionEvent.ACTION_POINTER_UP: return GestureEngine.Action.REMOVE;
            case MotionEvent.ACTION_UP: return GestureEngine.Action.UP;
            case MotionEvent.ACTION_CANCEL: return GestureEngine.Action.CANCEL;
            default: return null;
        }
    }
    @SuppressLint("ClickableViewAccessibility")
    @Override public boolean onTouchEvent(MotionEvent e) {
        GestureEngine.Action action = actionOf(e);
        if (action == null) return true;
        int mask = e.getActionMasked();
        // Observe physical release even for swallowed events, canceled final
        // UPs and strokes invalidated by a network callback. POINTER_UP still
        // leaves at least one contact, including after palm rejection.
        if (live!=null && (mask==MotionEvent.ACTION_UP || mask==MotionEvent.ACTION_CANCEL
                || mask==MotionEvent.ACTION_DOWN)) {
            if (live.contact.needsLift()) invalidate();
            live.contact.release();
        }
        if (panel != null && panel.desktop != null && !panel.desktop.remoteTouch(e)) {
            interrupt("本地控件或屏幕边缘");
            return true;
        }
        if (audit != null) audit.view(action,e.getEventTime(),e.getPointerCount());
        if (mask == MotionEvent.ACTION_DOWN) {
            if (live != null && (g.active() || downAt>=0)) interrupt("新一轮落指");
            getParent().requestDisallowInterceptTouchEvent(true);
            releaseTap();
            // Test the event timestamp: a tap on the notice can arrive after
            // the main thread has already removed it. Swallow the whole stroke.
            if (live!=null && panel.desktop == null && !panel.recovering() && e.getEventTime()<panel.recoveredUntil
                    && recoveryArea(getWidth()/density,false).contains(e.getX()/density,e.getY()/density)) {
                downAt=-1;
                return true;
            }
            downAt=e.getEventTime();
            if (expanded) pressed = target(e.getX()/density,e.getY()/density);
            if (live!=null && (pressed==null || pressed==switchTarget)) live.contact.down();
            if (pressed==switchTarget && !currentTouch()) return true;
            if (pressed != null) {
                if (pressed==alignmentTarget) downAt=-1;
                pendingTap = MotionEvent.obtain(e);
                return true;
            }
        } else if (pendingTap != null) {
            if (mask == MotionEvent.ACTION_CANCEL || (action == GestureEngine.Action.LOST && e.getPointerCount() == 1)) {
                releaseTap();
                return true;
            }
            if (e.getPointerCount() == 1 && pressed.contains(e.getX()/density, e.getY()/density)) {
                if (mask == MotionEvent.ACTION_UP) {
                    RectF tapped = pressed;
                    releaseTap();
                    if (tapped==exitTarget) onExit.run();
                    else if (tapped==toggleTarget) {
                        minimized = !minimized;
                        invalidate();
                    } else if (tapped==alignmentTarget) {
                        if (panel.motion==live && panel.video!=null) panel.video.toggleAlignment();
                        invalidate();
                    } else if (currentTouch() && panel.video!=null) panel.video.switchDisplay();
                }
                return true;
            }
            // A local display preference owns the whole stroke. Swallow a
            // slide out or additional fingers without replaying its DOWN.
            if (pressed==alignmentTarget) {
                releaseTap();
                return true;
            }
            if (live!=null && mask!=MotionEvent.ACTION_UP && !live.contact.held()) live.contact.down();
            if (!currentTouch()) return true;
            if (audit == null || !audit.done()) frame(pendingTap, GestureEngine.Action.DOWN, -1);
            releaseTap();
        }
        if (!currentTouch()) return true;
        if (audit != null && !audit.tracking()) return true;
        // Only the actual event can start a pointer sequence. A replayed toolbar
        // press above belongs solely to the independent three-finger recognizer.
        if (live!=null) {
            // A MOVE or UP can reach the UI before the scheduled deadline.
            expireMotion();
            direct(e,action);
        }
        // Historical points still belong in exported traces. A live frame carries only
        // the newest absolute position so batched events cannot add replay latency.
        if (mask == MotionEvent.ACTION_MOVE && live == null)
            for (int h = 0; h < e.getHistorySize(); h++) frame(e, action, h);
        int previous = g.attempts;
        frame(e, action, -1);
        // A refresh may have begun between validating the touch and submitting
        // its terminal action. Check before forgetting the original DOWN.
        if ((action==GestureEngine.Action.UP || action==GestureEngine.Action.REMOVE) && !currentTouch())
            return true;
        // A palm rejection can mark only the secondary POINTER_UP canceled.
        // Keep the initial DOWN exclusively while the owner is still dragging.
        boolean extraLost = action==GestureEngine.Action.LOST && mask==MotionEvent.ACTION_POINTER_UP &&
                live!=null && panel.motion==live && panel.video!=null && panel.video.dragging();
        if (action==GestureEngine.Action.CANCEL || (action==GestureEngine.Action.LOST && !extraLost) ||
                action==GestureEngine.Action.UP) downAt=-1;
        if (g.attempts != previous) {
            if (expanded && audit == null && live == null) setContentDescription(g.checks.next());
            post(onResult);
        }
        postInvalidateOnAnimation();
        return true;
    }

    private void label(Canvas c, String text, float x, float y, float size, int color, float max, boolean center, boolean bold) {
        p.setStyle(Paint.Style.FILL);
        p.setColor(color);
        p.setTextSize(size);
        p.setTypeface(bold ? Typeface.DEFAULT_BOLD : Typeface.DEFAULT);
        p.setTextAlign(center ? Paint.Align.CENTER : Paint.Align.LEFT);
        if (p.measureText(text) > max) {
            int take = p.breakText(text, true, Math.max(0,max - p.measureText("…")), null);
            text = text.substring(0,take) + "…";
        }
        c.drawText(text,x,y-(p.descent()+p.ascent())/2,p);
    }

    private void box(Canvas c, float left, float top, float right, float bottom, float radius, int color) {
        p.setColor(color);
        p.setStyle(Paint.Style.FILL);
        c.drawRoundRect(left, top, right, bottom, radius, radius, p);
    }

    private void guide(Canvas canvas, float w, float y) {
        float width = Math.min(600, w - 24);
        float step = width / 6;
        float x = (w - width) / 2;
        for (FullscreenChecks.Task task : FullscreenChecks.Task.values()) {
            boolean captured = g.checks.round(task) > 0;
            box(canvas,x+2,y-15,x+step-2,y+15,10,captured ? JADE : 0xFFE7EFF2);
            String name = task.label;
            if (step < 67 && name.length() > 2) name = task == FullscreenChecks.Task.RETURN ? "回拉" : "分批";
            label(canvas,name,x+step/2,y,step<67 ? 12 : 14,captured ? 0xFFFFFFFF : MUTE,step-6,true,true);
            x += step;
        }
    }

    @Override protected void onDraw(Canvas canvas) {
        long now = SystemClock.uptimeMillis();
        float w = getWidth()/density, h = getHeight()/density;
        if (w < 80 || h < 80 || (live!=null && !hasWindowFocus())) {
            if (live!=null) canvas.drawColor(0xFF000000);
            return;
        }
        canvas.save();
        canvas.scale(density,density);
        boolean shortView = h < 330;
        float inset = w < 460 ? 16 : 27, mid = w/2;
        exitTarget.setEmpty();
        switchTarget.setEmpty();
        toggleTarget.setEmpty();
        alignmentTarget.setEmpty();
        toolbar.setEmpty();
        if (live != null && panel.video!=null) {
            LiveVideo video = panel.video;
            VideoPresentation.Mode mode = video.mode();
            if (panel.desktop != null) {
                if (mode == VideoPresentation.Mode.WAITING || mode == VideoPresentation.Mode.GESTURES)
                    canvas.drawColor(PadStyle.BG);
                if (mode == VideoPresentation.Mode.PICTURE && shown == 1 && video.dragReady()) {
                    float x=Math.max(64,Math.min(w-64,xs[0]));
                    float y=ys[0]>125 ? ys[0]-52 : Math.min(h-22,ys[0]+54);
                    box(canvas,x-58,y-19,x+58,y+19,12,PadStyle.LAYER);
                    label(canvas,"移动即可拖动",x,y,14,PadStyle.ACCENT,106,true,true);
                }
                canvas.restore();
                return;
            }
            if (mode != VideoPresentation.Mode.GESTURES) {
                if (mode == VideoPresentation.Mode.WAITING) {
                    // Fully cover any previous display until the new surface has a frame.
                    canvas.drawColor(0xFF0D161A);
                    label(canvas,video.notice,mid,h/2,16,0xFFD0E6E3,w-36,true,false);
                } else if (mode == VideoPresentation.Mode.RECOVERING) {
                    float half = Math.min(146,mid-12);
                    box(canvas,mid-half,h-59,mid+half,h-19,20,0xE811232B);
                    label(canvas,"正在恢复画面",mid,h-39,14,0xFFFFFFFF,2*half-20,true,false);
                }
                if (mode==VideoPresentation.Mode.PICTURE && shown==1 && video.dragReady()) {
                    float x=Math.max(64,Math.min(w-64,xs[0]));
                    float y=ys[0]>125 ? ys[0]-52 : Math.min(h-22,ys[0]+54);
                    box(canvas,x-58,y-19,x+58,y+19,19,0xEB11232B);
                    label(canvas,"移动即可拖动",x,y,14,0xFF83E9D1,106,true,true);
                }
                drawVideoControls(canvas,w,video);
                drawRecovery(canvas,w,now);
                canvas.restore();
                return;
            }
        }
        box(canvas,0,0,w,h,expanded ? 0:20,0xFFFFFFFF);
        if (live != null) {
            drawLive(canvas,w,h,now);
            drawContacts(canvas,w);
            drawRecovery(canvas,w,now);
            canvas.restore();
            if (g.active() && !g.lifting && g.fingers()==GestureEngine.SWIPE_FINGERS) postInvalidateDelayed(60);
            return;
        }
        float bottom = h-(shortView ? 52 : 88);
        p.setColor(0xFFDEE9EB);
        for (float i=mid%22 + 11;i<w-8;i+=22)
            for (float y=62;y<bottom-8;y+=22) canvas.drawCircle(i,y,.95f,p);

        label(canvas,"触点  " + g.fingers() + " / " + GestureEngine.SWIPE_FINGERS,inset,30,15,INK,110,false,true);
        if (audit == null && w > 390) label(canvas,"峰值 " + g.peak + " 指", inset+110,30,13,MUTE,96,false,false);
        if (expanded) {
            if (audit != null && w >= 410) label(canvas,"三指排查",mid,30,15,JADE,110,true,true);
            if (audit == null && w >= 570) label(canvas,g.checks.summary(),mid,30,15,JADE,140,true,true);
            exitTarget.set(w-inset-104,6,w-inset,54);
            box(canvas,exitTarget.left,10,exitTarget.right,50,20,SOFT);
            label(canvas,"退出全屏",exitTarget.centerX(),30,14,JADE,95,true,true);
        } else label(canvas,"本机测量",w-inset-34,30,13,MUTE,80,true,false);

        boolean guided = expanded && h >= 390;
        if (guided && audit == null) guide(canvas,w,80);
        long delay = audit == null ? 0 : audit.cueDelay(now);
        boolean ready = audit != null && audit.stage() == TouchAudit.Stage.LEAD
                && audit.tracking() && delay == 0;
        if (audit != null && guided) {
            float r = Math.min(230,mid-inset);
            box(canvas,mid-r,60,mid+r,100,18,ready ? JADE : 0xFFE7EFF2);
            label(canvas,audit.heading(),mid,80,16,ready ? 0xFFFFFFFF : INK,r*2-20,true,true);
        }
        int tone = g.phase == GestureEngine.Phase.CANCELLED || g.phase == GestureEngine.Phase.INCOMPLETE ? ALERT : JADE;
        if (audit != null) tone = ready ? JADE : delay > 0 ? ALERT : INK;
        float y = (bottom + (guided ? 105 : 50)) / 2;
        float half = Math.min(270, w * .32f);
        boolean horizontal = g.axis == GestureEngine.Axis.HORIZONTAL;
        boolean vertical = g.axis == GestureEngine.Axis.VERTICAL;
        if (bottom >= 144) {
            String prompt = audit == null ? g.status() : audit.instruction(now);
            label(canvas,prompt,mid,y - (shortView ? 30:50),w<400 ? 16:22,tone,w-inset*2,true,true);
            box(canvas,mid-half,y-4,mid+half,y+4,4,0xFFD8E6E7);
            for (int i=-1; i<2; i++) {
                float t = mid + i*half/2;
                box(canvas,t-1,y-9,t+1,y+9,1,0xFFA3BCBB);
            }
            p.setColor(tone);
            float current = mid+half*(audit != null && !g.active() ? 0 : g.progress);
            box(canvas,Math.min(current,mid),y-4,Math.max(current,mid),y+4,4,tone);
            canvas.drawCircle(current,y,9,p);
            p.setColor(0xFFFFFFFF);
            canvas.drawCircle(current,y,4,p);
            label(canvas,vertical ? "上" : "左",mid-half-24,y,14,MUTE,30,true,false);
            label(canvas,vertical ? "下" : "右",mid+half+24,y,14,MUTE,30,true,false);
            long held = g.hold(now);
            String readout = (horizontal ? "横向 " : "纵向 ") + (int)(Math.abs(g.progress)*100)
                    + "%     半程停留 " + held/1000 + "." + (held/100)%10 + " 秒";
            if (g.axis == GestureEngine.Axis.NONE) readout = expanded ? g.checks.next() : "进入全屏后记录六项动作";
            if (expanded && !g.active() && h < 425) readout = g.checks.next();
            if (audit != null) readout = !guided && !audit.done() ? audit.heading() : audit.readout();
            label(canvas,readout,mid,y+(shortView ? 30:41),14,MUTE,w-inset*2,true,false);
            if (h >= 425) {
                String hint = "仅检查本机触点，不会操作 Mac";
                if (expanded && g.axis != GestureEngine.Axis.NONE)
                    hint = g.active() && !g.lifting && horizontal && held >= 1000
                            && Math.abs(g.progress) > .10f && Math.abs(g.progress) <= .70f
                            ? "已停满 1 秒，拉回到 10% 以内再松开" : g.checks.next();
                if (audit != null) hint = audit.previous();
                label(canvas,hint,mid,y+76,14,JADE,w-inset*2,true,true);
            }
        } else {
            label(canvas,audit != null ? audit.instruction(now) : g.status()+"  "+(int)(g.progress*100)+"%",
                    mid,h*.46f,16,tone,w-inset*2,true,true);
        }
        box(canvas,12,bottom,w-12,h-12,12,0xFFF2F7F8);
        if (!shortView) label(canvas,audit == null ? "触点顺序   + 落下   − 抬起   @ 毫秒" : "上一次 · 两处收到的触点",
                26,bottom+22,12,MUTE,w-52,false,true);
        String order = audit == null ? g.order() : audit.lastResult();
        label(canvas,order.isEmpty() ? "在这里放下手指，查看编号和时间" : order,
                26,bottom+(shortView ? 20:49),13,INK,w-52,false,false);
        drawContacts(canvas,w);
        canvas.restore();
        if (delay > 0) postInvalidateDelayed(delay);
        if (g.active() && !g.lifting && g.fingers()==GestureEngine.SWIPE_FINGERS) postInvalidateDelayed(60);
    }

    private RectF recoveryArea(float width, boolean waiting) {
        float mid=width/2, half=Math.min(mid-10,waiting ? 161 : 132);
        recoveryTarget.set(mid-half,68,mid+half,110);
        return recoveryTarget;
    }

    private void drawRecovery(Canvas canvas, float width, long now) {
        boolean waiting=panel.recovering();
        boolean lift=live.contact.needsLift();
        if (!lift && (waiting ? !panel.inputInterrupted : now>=panel.recoveredUntil)) return;
        RectF r=recoveryArea(width,waiting);
        boolean warn=waiting || lift || panel.outcome==LiveMotion.Outcome.UNKNOWN;
        box(canvas,r.left,r.top,r.right,r.bottom,21,warn ? 0xFA763319 : 0xFA065D55);
        String message=live.contact.message(waiting,panel.inputPaused(),panel.outcome);
        // Keep the final lift instruction visible alongside a delayed outcome.
        float size=Math.min(14,(r.width()-14)/message.length());
        label(canvas,message,r.centerX(),89,size,0xFFFFFFFF,r.width()-14,true,true);
    }

    private void drawVideoControls(Canvas c, float w, LiveVideo video) {
        int white = 0xFFFFFFFF, black = 0xDF11232B;
        int modeColor = panel.live ? 0xFFFFB691 : 0xFF83E9D1;
        String mode = panel.live ? "实测" : "预演";
        boolean waiting=panel.recovering();
        float right = w-10, y = 31;
        if (minimized) {
            toggleTarget.set(right-104,7,right,55);
            toolbar.set(toggleTarget);
            box(c,toggleTarget.left,12,right,50,19,black);
            label(c,mode+(panel.inputPaused() ? " · 高延迟" : waiting ? " · 确认中" : " · 展开"),toggleTarget.centerX(),y,13,modeColor,94,true,true);
            return;
        }
        boolean canSwitch=video.count>1 && !(waiting && panel.inputInterrupted);
        boolean wide = w >= (canSwitch ? 640 : 540);
        float button = wide ? 72 : Math.min(54,(w-20)/(canSwitch ? 6 : 5));
        exitTarget.set(right-button,7,right,55);
        toggleTarget.set(exitTarget.left-button,7,exitTarget.left,55);
        float edge = toggleTarget.left;
        if (canSwitch) {
            switchTarget.set(edge-(wide ? 108 : button),7,edge,55);
            edge = switchTarget.left;
        }
        alignmentTarget.set(edge-(wide ? 78 : button),7,edge,55);
        edge = alignmentTarget.left;
        float left = Math.max(10,edge-(wide ? 316 : 144));
        toolbar.set(left,7,right,55);
        box(c,left,10,right,52,21,black);
        float badge = wide ? 135 : Math.min(48,(edge-left)*.43f);
        if (wide) mode += panel.live ? " · 会控制桌面" : " · 不操作桌面";
        label(c,mode,left+badge/2,y,13,modeColor,badge-4,true,true);
        String rate = video.fps>0 ? video.fps+" fps" : "已连接";
        String route=panel.route();
        if (!route.isEmpty()) rate=route+" · "+rate;
        if (wide && panel.rttMs>=0) rate += (route.isEmpty() ? "   往返 " : " · ")+panel.rttMs+" ms";
        if (panel.inputPaused()) rate=wide ? "延迟过高 · 输入暂停" : "高延迟";
        else if (waiting) rate=panel.inputInterrupted ? "输入暂停" : "正在确认";
        else if (video.mode()==VideoPresentation.Mode.PICTURE) {
            String action=video.pointerStatus();
            if (action==null && SystemClock.uptimeMillis()<panel.pointerNoticeUntil) action=panel.pointerNotice;
            if (action!=null) rate=wide && video.fps>0 ? action+" · "+video.fps+" fps" : action;
        }
        label(c,rate,(left+badge+edge)/2,y,13,white,edge-left-badge-6,true,false);
        boolean aligned = video.aligned();
        box(c,alignmentTarget.left+2,15,alignmentTarget.right-2,47,16,aligned ? JADE : 0xFF314B57);
        String displayMode = video.displayMode();
        label(c,!wide && "刷新对齐".equals(displayMode) ? "对齐" : displayMode,
                alignmentTarget.centerX(),y,13,white,alignmentTarget.width()-8,true,true);
        if (canSwitch) {
            String next = wide ? "切屏  "+video.display+"/"+video.count : "切屏";
            label(c,next,switchTarget.centerX(),y,14,white,switchTarget.width()-4,true,true);
        }
        label(c,"收起",toggleTarget.centerX(),y,14,white,button-4,true,true);
        label(c,"断开",exitTarget.centerX(),y,14,0xFFFFB691,button-4,true,true);
    }

    private void drawLive(Canvas c, float w, float h, long now) {
        float mid = w/2, pad = w < 430 ? 12 : 24;
        boolean small = h < 400;
        float top = 61, bottom = h-(small ? 54 : 84);
        int modeColor = panel.live ? ALERT : JADE;
        float badge = Math.min(w < 410 ? 88 : 170,w*.35f);
        box(c,pad,12,pad+badge,48,18,panel.live ? 0xFFFDE9DE : SOFT);
        String mode = panel.live ? "实测 · 会控制桌面" : "预演 · 不操作桌面";
        if (badge < 145) mode = panel.live ? "实测中" : "预演中";
        label(c,mode,pad+badge/2,30,14,modeColor,badge-8,true,true);
        String route=panel.route();
        if (w > 620) label(c,route.isEmpty() ? "实时手势" : "私网 · "+route,mid,30,16,INK,140,true,true);
        exitTarget.set(w-pad-98,6,w-pad,54);
        box(c,exitTarget.left,9,exitTarget.right,51,20,INK);
        label(c,"断开连接",exitTarget.centerX(),30,14,0xFFFFFFFF,86,true,true);
        float space = exitTarget.left-(pad+badge);
        String rtt = panel.rttMs < 0 ? "往返 —" : "往返 " + panel.rttMs + " ms";
        if (w<=620 && !route.isEmpty()) rtt=route+(panel.rttMs<0 ? "" : " "+panel.rttMs+" ms");
        if (panel.inputPaused()) rtt="高延迟";
        else if (panel.recovering()) rtt=panel.inputInterrupted ? "输入暂停" : "正在确认";
        label(c,rtt,exitTarget.left-Math.min(66,space/2),30,13,MUTE,Math.min(118,space-8),true,false);
        box(c,0,top-1,w,top,0,0xFFE3ECEE);

        float half = Math.min(296,(w-2*pad-112)/2);
        float y = (top+bottom)*.5f;
        float sep = Math.min(small ? 18:27, (bottom-top)*.15f);
        boolean vertical = g.axis == GestureEngine.Axis.VERTICAL;
        if (bottom-top >= 115) {
            String headline = g.status();
            if (g.phase == GestureEngine.Phase.ENDED) headline = "平板已提交 · " + g.direction();
            if (g.active() && g.axis != GestureEngine.Axis.NONE && !g.lifting)
                headline = g.direction() + (Math.abs(g.progress) >= .5f ? " · 松开完成" : " · 松开取消");
            int tone = g.phase == GestureEngine.Phase.CANCELLED || g.phase == GestureEngine.Phase.INCOMPLETE
                    ? ALERT : INK;
            label(c,headline,mid,y-2.6f*sep,small ? 17:23,tone,w-pad*2,true,true);
            track(c,"平板",mid,y-sep,half,g.active() ? g.progress : 0,JADE);
            track(c,"Mac",mid,y+sep,half,panel.receipt,0xFF3469B9);
            label(c,vertical ? "上" : "左",mid-half,y+2.55f*sep,13,MUTE,22,true,false);
            label(c,vertical ? "下" : "右",mid+half,y+2.55f*sep,13,MUTE,22,true,false);
            String status = panel.video==null ? "过半松开完成，回拉取消" : panel.video.notice;
            label(c,status,mid,y+2.55f*sep,13,MUTE,2*half-30,true,false);
            if (h >= 490) {
                String tip = g.active() && g.axis != GestureEngine.Axis.NONE
                        ? "手指停住时观察 Mac，蓝色表示 Mac 回执"
                        : "三指横滑切换桌面，上滑看调度中心，下滑看当前应用窗口";
                label(c,tip,mid,y+4.1f*sep,w < 460 ? 12:15,JADE,w-2*pad,true,false);
            }
        } else label(c,g.status(),mid,y,16,INK,w-2*pad,true,true);
        box(c,pad,bottom,w-pad,h-9,14,0xFFF0F6F8);
        String local = "触点 " + g.fingers() + "/" + GestureEngine.SWIPE_FINGERS;
        if (w > 480) local += "    半程停留 " + g.hold(now) + " ms";
        String mac = "Mac 回执  " + panel.lastAck;
        if (w >= 560 || small) {
            float base = (bottom+h-9)*.5f;
            float l = w >= 560 ? w*.49f : 75;
            label(c,local,pad+13,base,13,INK,l-20,false,true);
            label(c,mac,pad+l,base,13,MUTE,w-l-2*pad-8,false,true);
        } else {
            label(c,local,mid,bottom+22,13,INK,w-pad*2-12,true,true);
            label(c,mac,mid,bottom+52,13,MUTE,w-pad*2-12,true,true);
        }
    }

    private void track(Canvas c,String name,float mid,float y,float half,float value,int color) {
        label(c,name,mid-half-32,y,14,color,46,true,true);
        label(c,(int)(100*value)+"%",mid+half+32,y,14,color,48,true,true);
        box(c,mid-half,y-4,mid+half,y+4,4,0xFFDCE8EC);
        for (int i=-1;i<=1;i++) {
            float x = mid+i*half*.5f;
            box(c,x-1,y-8,x+1,y+8,1,0xFF96AFB7);
        }
        float x = mid+half*value;
        box(c,Math.min(x,mid),y-4,Math.max(x,mid),y+4,4,color);
        c.drawCircle(x,y,8,p);
        p.setColor(0xFFFFFFFF);
        c.drawCircle(x,y,3.5f,p);
    }

    private void drawContacts(Canvas canvas, float w) {
        for (int i=0;i<shown;i++) {
            int color = MARKS[ids[i]%5];
            p.setColor((color & 0x00FFFFFF) | 0x26000000);
            canvas.drawCircle(xs[i],ys[i],31,p);
            p.setStyle(Paint.Style.STROKE);
            p.setStrokeWidth(2f);
            p.setColor(color);
            canvas.drawCircle(xs[i],ys[i],25,p);
            float ay = ys[i] > 65 ? ys[i]-45 : ys[i]+45;
            float ax = Math.max(23, Math.min(w-23,xs[i]));
            box(canvas,ax-21,ay-13,ax+21,ay+13,13,color);
            label(canvas,"#"+ids[i],ax,ay,13,0xFFFFFFFF,40,true,true);
        }
    }
}
