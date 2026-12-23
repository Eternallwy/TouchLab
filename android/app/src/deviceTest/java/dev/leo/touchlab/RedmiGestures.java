package dev.leo.touchlab;

import android.os.Handler;
import android.os.Looper;
import android.os.SystemClock;
import android.view.InputDevice;
import android.view.MotionEvent;
import android.view.View;
import android.view.ViewConfiguration;

import java.util.function.Consumer;

/** Device test only. Deliver local touch events to one paired preview view. */
final class RedmiGestures {
    private static final String[] GROUPS = {"三指", "drag", "scroll"};
    private static final int SWIPE_FINGERS = 3;
    private enum Edge {
        DRAG, DRAG_UP_OUTSIDE, DRAG_EXIT_RETURN, SCROLL, SCROLL_LIFT_OUTSIDE,
        SCROLL_EXIT_RETURN, SCROLL_TOOLBAR, SCROLL_THIRD, SCROLL_CANCEL, SCROLL_THIRD_SWIPE
    }
    private static final Edge[] EDGES = Edge.values();
    private final boolean edge, stress;
    private static final int STILL_AT = 28_000, STILL_MS = 3_000;
    private static final int REPS = 10;
    private final TouchSurface surface;
    private final View screen;
    private final LivePanel panel;
    private final Consumer<String> status;
    private final Runnable done;
    private final Handler ui = new Handler(Looper.getMainLooper());
    private final Runnable tick = this::step;
    private final MotionEvent.PointerProperties[] properties = new MotionEvent.PointerProperties[SWIPE_FINGERS];
    private final MotionEvent.PointerCoords[] coords = new MotionEvent.PointerCoords[SWIPE_FINGERS];
    private boolean started, ended, still;
    private boolean dispatching;
    boolean ownEvent() { return dispatching; }
    private int group, rep, count, fingers, hold, duration;
    private long down, readyAt, waitingSince;
    private float left, top, width, height, span;
    private int screenWidth, screenHeight;

    RedmiGestures(TouchSurface surface, View screen, LivePanel panel, Consumer<String> status, Runnable done,
                  String mode) {
        edge = "edge".equals(mode);
        stress = "stress".equals(mode);
        if (stress) group = 1; // drag, scroll, three-finger swipe
        this.surface = surface;
        this.screen = screen;
        this.panel = panel;
        this.status = status;
        this.done = done;
        for (int i=0; i<properties.length; i++) {
            properties[i] = new MotionEvent.PointerProperties();
            properties[i].id = i;
            properties[i].toolType = MotionEvent.TOOL_TYPE_FINGER;
            coords[i] = new MotionEvent.PointerCoords();
            coords[i].pressure = 1;
            coords[i].size = .08f;
        }
    }

    void start() {
        if (Looper.myLooper()!=Looper.getMainLooper()) { ui.post(this::start); return; }
        if (started || ended) return;
        started = true;
        ui.post(tick);
    }

    void stop() {
        if (Looper.myLooper()!=Looper.getMainLooper()) { ui.postAtFrontOfQueue(this::stop); return; }
        finish("stopped");
    }

    private void log(String message) {
        status.accept("t=" + SystemClock.uptimeMillis() + " " + message);
    }

    private String label() {
        return (edge ? "edge" : GROUPS[group])+" "+(rep+1)+(edge ? " "+EDGES[rep] : "");
    }

    private boolean longDrag() {
        return stress && group==1 && rep==0;
    }

    private boolean preview() {
        return panel.active() && !panel.live && panel.motion!=null && panel.video!=null
                && screen.getParent()==panel.video && surface.getParent()==panel.video
                && surface.isShown() && screen.isShown() && surface.hasWindowFocus();
    }

    private void finish(String reason) {
        if (ended) return;
        ended = true;
        ui.removeCallbacks(tick);
        if (count>0) {
            cancel();
            log(label()+" end "+reason);
        }
        log("run "+reason);
        done.run();
    }

    private void cancel() {
        // The normal lifecycle already cancels the original gesture on mode or focus loss.
        if (count>0 && preview() && !panel.recovering()) dispatch(MotionEvent.ACTION_CANCEL);
        count = 0;
    }

    private void step() {
        if (ended) return;
        if (!preview()) { finish("left-preview"); return; }
        long now = SystemClock.uptimeMillis();
        if (panel.recovering() || !panel.acceptsDown(count==0 ? now : down)
                || panel.video.mode()!=VideoPresentation.Mode.PICTURE || screen.isLayoutRequested()) {
            if (count>0) {
                cancel();
                advance("interrupted");
                if (ended) return;
            }
            if (waitingSince==0) waitingSince=now;
            if (now-waitingSince>=5000) { finish("picture-or-link-timeout"); return; }
        } else if (now>=readyAt) {
            waitingSince=0;
            if (count==0) begin(now);
            else if (screenWidth!=screen.getWidth() || screenHeight!=screen.getHeight()) finish("resized");
            else move(now-down);
        }
        if (!ended) ui.postDelayed(tick,16);
    }

    private void begin(long now) {
        if (panel.motion.engine.active()) { finish("touch-busy"); return; }
        float density = surface.getResources().getDisplayMetrics().density;
        screenWidth = screen.getWidth();
        screenHeight = screen.getHeight();
        left = screen.getLeft()-surface.getLeft();
        float y = screen.getTop()-surface.getTop();
        width = screenWidth;
        // Keep clear of both the toolbar and the short-lived recovery notice.
        top = Math.max(y,116*density);
        height = y+screenHeight-top;
        if (height<80*density || width<160*density || left<0
                || left+width>surface.getWidth() || top+height>surface.getHeight()) {
            finish("no-safe-video-area");
            return;
        }
        if (rep==0) log((edge ? "edge" : GROUPS[group])+" group start");
        if (edge) {
            Edge test=EDGES[rep];
            fingers=test.ordinal()<=Edge.DRAG_EXIT_RETURN.ordinal() ? 1 : 2;
            hold=fingers==1 ? ViewConfiguration.getLongPressTimeout()+100 : 80;
            duration=test==Edge.SCROLL_THIRD_SWIPE ? 1120 : 660;
            span=Math.min(.42f*surface.getWidth(),280*density);
            down=now;
            edgePosition(test,0);
            log(label()+" start");
            if (ended) return;
            count=1;
            dispatch(MotionEvent.ACTION_DOWN);
            return;
        }
        fingers = group==0 ? SWIPE_FINGERS : group==1 ? 1 : 2;
        hold = group==1 ? ViewConfiguration.getLongPressTimeout()+100 : 80;
        span = Math.min(.42f*surface.getWidth(),280*density);
        duration = group==0 ? (rep==5 ? 1900 : 580+(rep%3)*90) : group==1 ? (longDrag() ? 36_000 : 960) : 800;
        down=now;
        position(0);
        log(GROUPS[group]+" "+(rep+1)+" start"+(group==0 && rep==5 ? " retract" : ""));
        if (ended) return;
        count=1;
        dispatch(MotionEvent.ACTION_DOWN);
    }

    private void move(long age) {
        if (edge) { moveEdge(age); return; }
        if (count<fingers) {
            count++;
            dispatch(MotionEvent.ACTION_POINTER_DOWN | ((count-1)<<MotionEvent.ACTION_POINTER_INDEX_SHIFT));
            return;
        }
        if (age<hold) return;
        long elapsed=age-hold;
        if (longDrag()) {
            // A finger at rest sends no MOVE events. Cross 30 seconds this
            // way, then move again before lifting the same finger.
            if (elapsed>=STILL_AT && elapsed<STILL_AT+STILL_MS) {
                if (!still) log(label()+" stationary");
                still=true;
                return;
            }
            if (still) log(label()+" resumed");
            still=false;
        }
        position(Math.min(duration,elapsed));
        if (longDrag() && elapsed>=8000 && (elapsed<8350 || count==2)) {
            // A second fingertip briefly rests on the image. The original
            // owner continues moving throughout, including the lift frame.
            if (count==1) {
                coords[1].x=left+width*.84f;
                coords[1].y=top+height*.5f;
                count=2;
                dispatch(MotionEvent.ACTION_POINTER_DOWN | (1<<MotionEvent.ACTION_POINTER_INDEX_SHIFT));
            } else if (elapsed>=8350) {
                dispatch(MotionEvent.ACTION_POINTER_UP | (1<<MotionEvent.ACTION_POINTER_INDEX_SHIFT));
                count=1;
            } else dispatch(MotionEvent.ACTION_MOVE);
            if (panel.video.dragOwner()!=properties[0].id) finish("drag-owner-changed");
            return;
        }
        dispatch(MotionEvent.ACTION_MOVE);
        if (elapsed<duration || ended) return;
        String result = panel.video.pointerStatus();
        while (count>1) {
            dispatch(MotionEvent.ACTION_POINTER_UP | ((count-1)<<MotionEvent.ACTION_POINTER_INDEX_SHIFT));
            count--;
        }
        dispatch(MotionEvent.ACTION_UP);
        count=0;
        advance(group==0 ? panel.motion.engine.phase.name()+" peak="+panel.motion.engine.peak : String.valueOf(result));
    }

    private void advance(String result) {
        log(label()+" end "+result);
        readyAt=SystemClock.uptimeMillis()+280;
        if (edge) {
            if (++rep==EDGES.length) {
                log("edge group end");
                finish("complete");
            }
            return;
        }
        int repetitions = stress ? (group==1 ? 4 : 6) : REPS;
        if (++rep<repetitions) return;
        log(GROUPS[group]+" group end");
        rep=0;
        readyAt+=400;
        if (group==(stress ? 0 : GROUPS.length-1)) finish("complete");
        else group=(group+1)%GROUPS.length;
    }

    private static float ease(float t) {
        return t*t*(3-2*t);
    }

    // Prefer a real letterbox. If the presentation fills this axis, only the
    // local view receives the off-screen coordinate. It is never a new DOWN.
    private void outside(int index) {
        if (left+width<surface.getWidth()) coords[index].x=left+width+1;
        else coords[index].y=top+height+1;
    }

    private void edgePosition(Edge test,long ms) {
        float t=ease(ms/(float)duration);
        float x=left+width*.5f, y=top+height*.5f;
        if (test==Edge.SCROLL_THIRD_SWIPE) {
            // A scroll has already started. Adding a third finger and then
            // moving sideways must not switch Spaces within this sequence.
            y+=height*.17f*ease(Math.min(1,ms/230f));
            x+=span*(ease(Math.max(0,(ms-460)/660f))-.5f)*.76f;
        } else if (fingers==1) {
            x+=width*(t-.5f)*.35f;
        } else {
            y+=height*(t-.5f)*.48f;
        }
        for (int i=0;i<coords.length;i++) {
            coords[i].x=x+(fingers==1 ? 0 : i-(test==Edge.SCROLL_THIRD_SWIPE ? 1f : .5f))*width*.065f;
            coords[i].y=y;
        }
        if (ms>=350 && ms<495) {
            if (test==Edge.DRAG_EXIT_RETURN) outside(0);
            if (test==Edge.SCROLL_EXIT_RETURN) outside(1);
            if (test==Edge.SCROLL_TOOLBAR) {
                float density=surface.getResources().getDisplayMetrics().density;
                // Aim for the label over the image in landscape, not the side bars.
                // In portrait the toolbar can lie entirely above the letterbox.
                boolean wide=surface.getWidth()>=540*density;
                float right=surface.getWidth()-10*density;
                float start=Math.max(10*density,right-(wide ? 460 : 252)*density);
                float from=Math.max(left,start), to=Math.min(left+width,right);
                if (to-from<20*density) { from=start; to=right; }
                float y0=Math.max(top+height-screenHeight,7*density);
                float y1=Math.min(top+height,55*density);
                for (int i=0;i<2;i++) {
                    coords[i].x=from+(to-from)*(.34f+.20f*i);
                    coords[i].y=y1>y0 ? (y0+y1)*.5f : 31*density;
                }
            }
        }
    }

    private void moveEdge(long age) {
        Edge test=EDGES[rep];
        long ms=Math.min(duration,Math.max(0,age-hold));
        if (count<fingers) {
            count++;
            dispatch(MotionEvent.ACTION_POINTER_DOWN | ((count-1)<<MotionEvent.ACTION_POINTER_INDEX_SHIFT));
            return;
        }
        if (age<hold) return;
        edgePosition(test,ms);
        if (count==2 && ((test==Edge.SCROLL_THIRD && ms>=360) ||
                         (test==Edge.SCROLL_THIRD_SWIPE && ms>=300))) {
            log(label()+" add-third "+panel.video.pointerStatus());
            count++;
            dispatch(MotionEvent.ACTION_POINTER_DOWN | ((count-1)<<MotionEvent.ACTION_POINTER_INDEX_SHIFT));
            return;
        }
        dispatch(MotionEvent.ACTION_MOVE);
        if (ended || ms<duration) return;
        String before=String.valueOf(panel.video.pointerStatus());
        if (test==Edge.SCROLL_CANCEL) {
            cancel();
            advance(before+" ACTION_CANCEL");
            return;
        }
        if (test==Edge.SCROLL_LIFT_OUTSIDE) outside(1);
        if (test==Edge.DRAG_UP_OUTSIDE) outside(0);
        while (count>1) {
            dispatch(MotionEvent.ACTION_POINTER_UP | ((count-1)<<MotionEvent.ACTION_POINTER_INDEX_SHIFT));
            count--;
        }
        dispatch(MotionEvent.ACTION_UP);
        count=0;
        if (panel.motion.begun!=0) { finish("unexpected-swipe"); return; }
        advance("beforeLift="+before);
    }

    private void position(long ms) {
        float x=left+width*.5f, y=top+height*.5f;
        float sign=rep%2==0 ? -1 : 1;
        float t=ms/(float)duration;
        if (group==0) {
            // One three-finger stroke reaches 58%, holds for 1.1 s, then retracts.
            float travel=rep==5 ? .58f*span*ease(Math.min(1,Math.min(ms,duration-ms)/400f))
                    : Math.min(.9f*span,.48f*width)*ease(t);
            x+=sign*(travel-Math.min(.29f*span,.22f*width));
        } else if (group==1) {
            // The view's own long-press callback must arm the drag before we move.
            float u=ease(Math.min(1,Math.min(ms,duration-ms)/400f));
            if (longDrag()) {
                long moving=ms-Math.max(0,Math.min(STILL_MS,ms-STILL_AT));
                u=ease(1-Math.abs((moving%2400)/1200f-1));
            }
            x+=sign*(u-.5f)*width*.48f;
            y+=(u-.5f)*height*.30f;
        } else {
            y+=sign*(ease(t)-.5f)*height*.60f;
        }
        for (int i=0;i<fingers;i++) {
            coords[i].x=x+(i-(fingers-1)*.5f)*width*.07f;
            coords[i].y=y;
        }
    }

    private void dispatch(int action) {
        if (!preview() || panel.recovering()) return;
        MotionEvent event=MotionEvent.obtain(down,SystemClock.uptimeMillis(),action,count,
                properties,coords,0,0,1,1,0,0,InputDevice.SOURCE_TOUCHSCREEN,0);
        dispatching = true;
        try { surface.dispatchTouchEvent(event); }
        finally { dispatching = false; event.recycle(); }
    }
}
