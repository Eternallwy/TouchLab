package dev.leo.touchlab;

/** Single/double-contact gestures on one visible video rectangle. The independent
 * three-contact recognizer shares the initial contacts. Times use Android uptime. */
final class DirectTouch {
    interface Sink {
        void pointer(int kind,int phase,int epoch,boolean live,float x,float y,float u,float v);
    }
    static final int TAP=1, MOVE=2, DRAG=3, SCROLL=4, PINCH=5;
    static final int BEGIN=1, UPDATE=2, END=3, CANCEL=4;
    // A short settling interval lets the third finger land. A quick
    // two-finger swipe can still finish on the first lift without a delayed replay.
    static final int SETTLE_MS=90;
    private static final int MAX_DELAY_MS=300;
    private final Sink sink;
    private final int[] counts = new int[6];
    enum Reason {
        SYSTEM("系统取消或丢指"), STALE("触摸过期或乱序"), CONTACT("触点数或编号变化"),
        OWNER_LOST("原拖动触点消失或编号异常"), MULTIPLE("出现三个及以上触点"),
        OUTSIDE("移出画面"), TOOLBAR("进入工具栏"), VIEW("共享或视图变化"), RESET("手势重置");
        final String title;
        Reason(String title) { this.title=title; }
    }
    private final int[][] cancellations = new int[6][Reason.values().length];
    private int cancelled, actual, preview;
    private int heldDrags, heldScrolls, extraContacts, secondaryLifts;
    private boolean outsideDuringMove;
    private int fingers, first, second, kind, epoch;
    private float left, top, width, height, slop;
    private float ax, ay, bx, by, span, x, y, u, v;
    private float px,py,qx,qy;
    private long last, holdAt, timer;
    private boolean armed, live;

    DirectTouch(Sink sink) { this.sink = sink; }

    boolean active() { return fingers!=0; }
    boolean armed() { return armed && kind==0; }
    long deadline() { return timer; }
    int kind() { return kind; }
    boolean blocksSwipe() { return kind==DRAG || kind==SCROLL || kind==PINCH; }
    int dragOwner() { return kind==DRAG ? first : -1; }

    void down(long time,long delivered,int id,float px,float py,
              int left,int top,int width,int height,int epoch,boolean live,int slop,int holdMs) {
        cancel();
        this.left=left;
        this.top=top;
        this.width=width;
        this.height=height;
        this.slop=Math.max(1,slop);
        if (epoch<=0 || width<=0 || height<=0 || id<0 || holdMs<=0 ||
                delivered-time>MAX_DELAY_MS || !inside(px,py)) return;
        this.epoch=epoch;
        this.live=live;
        last=time;
        holdAt=timer=time+holdMs;
        first=id;
        fingers=1;
        ax=px;
        ay=py;
        x=(px-left)/width;
        y=(py-top)/height;
    }

    private boolean inside(float px,float py) {
        return px>=left && py>=top && px<left+width && py<top+height;
    }

    // A true result asks the view for one long-press haptic and a drag hint.
    boolean tick(long now) {
        if (timer==0 || now<timer) return false;
        if (now-timer>MAX_DELAY_MS) { cancel(); return false; }
        timer=0;
        if (fingers==1) {
            armed=true;
            holdAt=now;
            return true;
        }
        if (fingers==2) pair();
        return false;
    }

    /** Coalesced touch history can contain a pre-hold excursion even if the
     * newest sample has returned to the start. Never replay that history. */
    void historical(long time,float px,float py) {
        // A MOVE batch can be delivered after the haptic even though the
        // finger had already started moving before the callback ran.
        if (fingers==1 && kind==0 && (!armed || time<holdAt) && distance(px-ax,py-ay)>slop) {
            timer=0;
            armed=false;
        }
    }

    // The departing pointer is still present in REMOVE. Once a finger lifts we
    // ignore all trailing contacts until a new DOWN, including any later ADD.
    void event(GestureEngine.Action action,long time,long delivered,int n,
               int id0,float x0,float y0,int id1,float x1,float y1) {
        event(action,time,delivered,n,id0,x0,y0,id1,x1,y1,false);
    }

    void event(GestureEngine.Action action,long time,long delivered,int n,
               int id0,float x0,float y0,int id1,float x1,float y1,boolean toolbar) {
        event(action,time,delivered,n,id0,x0,y0,id1,x1,y1,toolbar,-1);
    }

    void event(GestureEngine.Action action,long time,long delivered,int n,
               int id0,float x0,float y0,int id1,float x1,float y1,boolean toolbar,int changedId) {
        if (!active()) return;
        if (action==GestureEngine.Action.CANCEL || (action==GestureEngine.Action.LOST && !(kind==DRAG && n==2))) {
            cancel(Reason.SYSTEM); return;
        }
        if (time<last || delivered-time>MAX_DELAY_MS) { cancel(Reason.STALE); return; }
        if (n<1 || n>2) { cancel(n>2 && kind==DRAG ? Reason.MULTIPLE : Reason.CONTACT); return; }
        last=time;
        if (n==2 && id1==first) {
            int id=id0; id0=id1; id1=id;
            float tx=x0, ty=y0; x0=x1; y0=y1; x1=tx; y1=ty;
        }
        if (id0!=first || (n==2 && (id1<0 || id1==first))) {
            cancel(kind==DRAG ? Reason.OWNER_LOST : Reason.CONTACT);
            return;
        }
        // Once the mouse is down, one extra contact must not steal its
        // coordinates or turn the drag into a scroll. Android may reorder
        // indices and still includes a departing pointer in POINTER_UP.
        if (kind==DRAG && n==2) {
            if (action==GestureEngine.Action.ADD && changedId==id1) {
                extraContacts++;
                return;
            }
            if (action==GestureEngine.Action.REMOVE || action==GestureEngine.Action.LOST) {
                if (changedId==id1) { secondaryLifts++; return; }
                if (changedId==first && action==GestureEngine.Action.REMOVE) {
                    send(END,u,v);
                    clear();
                } else cancel(action==GestureEngine.Action.LOST ? Reason.SYSTEM : Reason.OWNER_LOST);
                return;
            }
            if (action!=GestureEngine.Action.MOVE) { cancel(Reason.OWNER_LOST); return; }
            n=1;
        }
        if (!Float.isFinite(x0) || !Float.isFinite(y0)
                || (n==2 && (!Float.isFinite(x1) || !Float.isFinite(y1)))) {
            cancel(Reason.OUTSIDE); return;
        }
        // Only an established gesture owns a contact crossing the edge.
        // Never start an action in a letterbox or send a toolbar coordinate.
        boolean outside=toolbar || !inside(x0,y0) || (n==2 && !inside(x1,y1));
        if (outside && kind!=DRAG && kind!=SCROLL) {
            cancel(toolbar ? Reason.TOOLBAR : Reason.OUTSIDE);
            return;
        }
        if (action==GestureEngine.Action.ADD) {
            if (fingers!=1 || n!=2 || kind==DRAG) { cancel(Reason.CONTACT); return; }
            if (kind==MOVE) cancelKind(Reason.CONTACT);
            kind=0;
            armed=false;
            fingers=2;
            second=id1;
            ax=px=x0; ay=py=y0; bx=qx=x1; by=qy=y1;
            span=distance(ax-bx,ay-by);
            x=((ax+bx)*.5f-left)/width;
            y=((ay+by)*.5f-top)/height;
            timer=time+SETTLE_MS;
            return;
        }
        if (n!=fingers || (n==2 && id1!=second)) { cancel(Reason.CONTACT); return; }
        if (outside && !outsideDuringMove) {
            if (kind==DRAG) heldDrags++; else heldScrolls++;
        }
        if (action==GestureEngine.Action.MOVE) {
            outsideDuringMove=outside;
            if (outside) return;
            if (n==1) single(x0,y0,time);
            else {
                px=x0; py=y0; qx=x1; qy=y1;
                if (time>=timer) { timer=0; pair(); }
            }
        } else if (action==GestureEngine.Action.UP && n==1) {
            if (kind==DRAG && (outside || outsideDuringMove)) send(END,u,v);
            else if (kind!=0) send(END,(x0-left)/width,(y0-top)/height);
            else if (timer!=0 && time<holdAt && distance(x0-ax,y0-ay)<=slop) {
                kind=TAP;
                send(END,x,y);
            }
            clear();
        } else if (action==GestureEngine.Action.REMOVE && n==2) {
            // Use the last true MOVE, never the jump caused by a lifted fingertip.
            if (timer!=0) pair();
            if (kind!=0) send(END,u,v);
            clear();
        } else cancel();
    }

    private void single(float px,float py,long time) {
        if (kind==0) {
            if (distance(px-ax,py-ay)<=slop) return;
            timer=0;
            kind=armed && time>=holdAt ? DRAG : MOVE;
            send(BEGIN,(px-left)/width,(py-top)/height);
        } else update((px-left)/width,(py-top)/height);
    }

    private void pair() {
        float dx=px-ax, dy=py-ay, ex=qx-bx, ey=qy-by;
        float tx=(dx+ex)*.5f, ty=(dy+ey)*.5f;
        float spacing=distance(px-qx,py-qy);
        boolean beginning=kind==0;
        if (beginning) {
            float travel=distance(tx,ty), spread=Math.abs(spacing-span);
            if (span>=2*slop && spread>=Math.max(2*slop,.04f*span) && spread>travel*1.25f) {
                kind=PINCH;
            } else if (travel>=slop && spread<travel && dx*ex+dy*ey>0 &&
                    Math.min(distance(dx,dy),distance(ex,ey))>=.5f*slop) {
                kind=SCROLL;
            } else return;
        }
        float a=kind==PINCH ? Math.max(.125f,Math.min(8f,spacing/span)) : tx/width;
        float b=kind==PINCH ? 0 : ty/height;
        if (beginning) send(BEGIN,a,b);
        else update(a,b);
    }

    private static float distance(float x,float y) { return (float)Math.hypot(x,y); }

    private void update(float a,float b) {
        if (a!=u || b!=v) send(UPDATE,a,b);
    }

    private void send(int phase,float a,float b) {
        if (phase==BEGIN || kind==TAP) {
            counts[kind]++;
            if (live) actual++; else preview++;
        } else if (phase==CANCEL) cancelled++;
        u=a; v=b;
        sink.pointer(kind,phase,epoch,live,x,y,u,v);
    }

    private void cancelKind(Reason reason) {
        if (kind==0) return;
        cancellations[kind][reason.ordinal()]++;
        send(CANCEL,u,v);
    }

    void cancel() { cancel(Reason.RESET); }

    void cancel(Reason reason) {
        cancelKind(reason);
        clear();
    }

    private void clear() {
        outsideDuringMove=false;
        fingers=kind=0;
        timer=0;
        armed=false;
    }

    String report() {
        String[] labels={"","点按","移动","拖动","滚动","捏合"};
        StringBuilder reasons=new StringBuilder();
        for (int i=1;i<cancellations.length;i++) {
            for (Reason reason:Reason.values()) {
                int n=cancellations[i][reason.ordinal()];
                if (n>0) reasons.append(labels[i]).append("取消 · ").append(reason.title)
                        .append(" ").append(n).append(" 次。\n");
            }
        }
        return "直接触控 · 预演 "+preview+" 次，实测 "+actual+" 次，中途取消 "+cancelled+" 次。\n"
                +"点按 "+counts[TAP]+" 次，移动 "+counts[MOVE]+" 次，拖动 "+counts[DRAG]
                +" 次，滚动 "+counts[SCROLL]+" 次，捏合 "+counts[PINCH]+" 次。仅统计平板发起的动作。\n"
                +"边界停留 · 拖动 "+heldDrags+" 次，滚动 "+heldScrolls+" 次。\n"
                +"拖动中额外触点 · 加入 "+extraContacts+" 次，离开 "+secondaryLifts+" 次。\n"+reasons;
    }
}
