package dev.leo.touchlab;

import android.content.Context;
import android.graphics.Color;
import android.graphics.Rect;
import android.os.Handler;
import android.os.Looper;
import android.os.SystemClock;
import android.view.Choreographer;
import android.view.Display;
import android.view.Gravity;
import android.view.MotionEvent;
import android.view.Surface;
import android.view.SurfaceHolder;
import android.view.SurfaceView;
import android.view.ViewConfiguration;
import android.widget.FrameLayout;

/** The secure video surface is always below the one full-screen gesture target. */
final class LiveVideo extends FrameLayout implements VideoClient.Listener, SurfaceHolder.Callback {
    private final Handler ui = new Handler(Looper.getMainLooper());
    private final SurfaceView screen;
    private final TouchSurface touch;
    private final VideoClient channel;
    private final VideoDecoder decoder;
    private final LiveClient client;
    private final DirectTouch direct;
    private final boolean product;
    private RemoteDesktop desktop;
    private int renderedToken, renderedFrame, submittedToken;
    boolean product() { return product; }

    void attach(RemoteDesktop controller) {
        desktop = controller;
        addView(desktop,new LayoutParams(-1,-1));
    }

    Rect bounds() {
        return new Rect(screen.getLeft(),screen.getTop(),screen.getRight(),screen.getBottom());
    }

    void pan(int pixels) { screen.setTranslationY(-pixels); }

    synchronized boolean validEpoch(int generation) { return presentation.accepts(generation); }

    synchronized boolean valid(int generation) {
        return !closed && presentation.accepts(generation) && mode() == VideoPresentation.Mode.PICTURE
                && renderedToken == presentation.token() && output != null && output.isValid();
    }

    // Called on the UI thread by the actual codec render callback. A submitted
    // output or a completed video packet alone must never unlock input.
    synchronized void rendered(int token, Surface target, int frame) {
        if (!product || closed || !presentation.sharing() || token != presentation.token()
                || output != target || !target.isValid()) return;
        renderedToken = token;
        renderedFrame = frame;
        ui.post(this::confirmPicture);
    }

    private void confirmPicture() {
        int frame, generation;
        synchronized (this) {
            if (desktop == null || renderedFrame == 0 || submittedToken != renderedToken
                    || !valid(epoch) || screen.isLayoutRequested() || !screen.isLaidOut() || !hasWindowFocus()) return;
            int[] size = VideoPresentation.fit(videoWidth,videoHeight,getWidth(),getHeight());
            if (screen.getWidth() != size[0] || screen.getHeight() != size[1]) return;
            frame = renderedFrame;
            generation = epoch;
            renderedFrame = 0;
        }
        desktop.rendered(generation,frame);
    }

    @Override public void onWindowFocusChanged(boolean focus) {
        super.onWindowFocusChanged(focus);
        if (focus && product) ui.post(this::confirmPicture);
    }
    private int epoch;
    private boolean switching;

    // Only the UI thread reads or writes this presentation state.
    String notice = "等待 Mac 共享画面";
    int fps;
    private int videoWidth, videoHeight;
    private final VideoPresentation.SubmissionRate submissionRate = new VideoPresentation.SubmissionRate();
    private volatile int rateHint;
    private final Rect visible = new Rect();
    private final Runnable refreshRate = this::sampleRate;
    private final Choreographer.FrameCallback pulse = this::samplePulse;
    private final Runnable checkDrag = this::confirmDrag;
    private final VideoPresentation presentation = new VideoPresentation();
    private final Runnable refreshAfterLayout = () -> requestRefresh(presentation.token());
    volatile int display, count;
    private int width, height, resizes, restores, recoveries, waits;
    private Surface output;
    private volatile boolean closed;

    LiveVideo(Context context, LiveClient client, TouchSurface touch) {
        super(context);
        this.touch = touch;
        this.client = client;
        product = client.product();
        direct = new DirectTouch((kind,phase,generation,live,x,y,u,v) -> {
            int before = client.lastTap();
            client.pointer(kind,phase,generation,live,x,y,u,v);
            if (desktop != null && kind == DirectTouch.TAP && client.lastTap() > before)
                desktop.tapped(client.lastTap());
        });
        setBackgroundColor(Color.BLACK);
        setMotionEventSplittingEnabled(false);
        screen = new SurfaceView(context);
        screen.setSecure(true);
        screen.setImportantForAccessibility(IMPORTANT_FOR_ACCESSIBILITY_NO);
        addView(screen,new LayoutParams(-1,-1,Gravity.CENTER));
        addView(touch,new LayoutParams(-1,-1));
        channel = client.video(this);
        decoder = new VideoDecoder(this,client.relay443(),client::fastVideo);
        if (channel == null) {
            notice = "仅手势连接，未启用画面回传";
            return;
        }
        screen.getHolder().addCallback(this);
        decoder.start();
        channel.start();
    }

    VideoPresentation.Mode mode() {
        return closed ? VideoPresentation.Mode.WAITING : presentation.mode();
    }

    boolean aligned() { return decoder.aligned(); }
    String displayMode() { return decoder.displayMode(); }

    void toggleAlignment() {
        if (closed || channel==null) return;
        decoder.toggleAlignment();
        updateRateHint();
        updatePulse();
        touch.invalidate();
    }

    // A hint for this Surface only. Android decides whether to honor it.
    // Never select a device-wide display mode or alter touch sampling.
    private void updateRateHint() {
        if (android.os.Build.VERSION.SDK_INT<30) return;
        int request = 0;
        Display display = getDisplay();
        if (mode()==VideoPresentation.Mode.PICTURE && display!=null) {
            Display.Mode current = display.getMode();
            for (Display.Mode candidate : display.getSupportedModes()) {
                if (candidate.getPhysicalWidth()!=current.getPhysicalWidth()
                        || candidate.getPhysicalHeight()!=current.getPhysicalHeight()) continue;
                int hz = Math.round(candidate.getRefreshRate());
                if (hz>60) request = Math.max(request,Math.min(120,hz));
            }
        }
        if (request==rateHint) return;
        Surface surface = screen.getHolder().getSurface();
        if (surface==null || !surface.isValid()) { rateHint=0; return; }
        try {
            surface.setFrameRate(request,Surface.FRAME_RATE_COMPATIBILITY_DEFAULT);
            rateHint = request;
        } catch (RuntimeException unsupported) {
            // The Surface may be disappearing; decoding remains independent.
        }
    }

    private void updatePulse() {
        Choreographer frames = Choreographer.getInstance();
        frames.removeFrameCallback(pulse);
        if (aligned() && mode()==VideoPresentation.Mode.PICTURE) frames.postFrameCallback(pulse);
    }

    // A sparse UI sample supplies the refresh phase. Never block input waiting
    // for a decoder output, or drive the Surface with artificial video frames.
    private void samplePulse(long frameNs) {
        if (mode()!=VideoPresentation.Mode.PICTURE || !aligned()) return;
        decoder.refreshPulse(frameNs,reportViewport());
        boolean moving = submissionRate.changed(decoder.submitted()) || fps>0;
        if (decoder.steady() || moving) {
            // Keep the phase valid for the first short swipe after a static
            // desktop. There is no video submission on an idle pulse.
            int interval = decoder.steady() ? (moving ? 100 : 320) : 200;
            Choreographer.getInstance().postFrameCallbackDelayed(pulse,interval);
        }
    }

    synchronized String pictureSummary() {
        if (!valid(epoch) || submittedToken != presentation.token()) return "等待画面";
        return submissionRate.summary(submittedToken,videoWidth,videoHeight,SystemClock.uptimeMillis());
    }

    private void startRate(int token) {
        fps = 0;
        submissionRate.start(token,decoder.submitted(),SystemClock.uptimeMillis());
        ui.removeCallbacks(refreshRate);
        ui.postDelayed(refreshRate,1000);
    }

    private void sampleRate() {
        if (mode()!=VideoPresentation.Mode.PICTURE) return;
        reportViewport();
        fps = submissionRate.sample(presentation.token(),decoder.submitted(),SystemClock.uptimeMillis());
        if (fps>0) updatePulse();
        touch.invalidate();
        ui.postDelayed(refreshRate,1000);
    }

    synchronized void switchDisplay() {
        if (!closed && presentation.sharing() && count > 1 && !switching) {
            switching = true;
            cancelDirect();
            channel.switchDisplay();
        }
    }

    // Serialize the last possible pointer send with revocation, even if the UI
    // thread has not yet drawn the waiting screen for a new epoch.
    synchronized void cancelDirect() {
        ui.removeCallbacks(checkDrag);
        direct.cancel(DirectTouch.Reason.VIEW);
        client.cancelPointers();
    }

    synchronized boolean dragging() { return direct.kind()==DirectTouch.DRAG; }
    synchronized boolean blocksSwipe() { return direct.blocksSwipe(); }
    synchronized int dragOwner() { return direct.dragOwner(); }

    // A stationary finger may produce no MotionEvent for many seconds. Renew
    // only from the UI thread while the same visible surface owns this drag.
    private synchronized void confirmDrag() {
        if (!dragging()) return;
        if (pointerReady() && client.confirmDrag()) ui.postDelayed(checkDrag,250);
        else {
            direct.cancel(DirectTouch.Reason.VIEW);
            touch.invalidate();
        }
    }

    private boolean pointerReady() {
        return (!product || client.canControl(epoch)) && !switching && mode()==VideoPresentation.Mode.PICTURE && presentation.accepts(epoch)
                && client.pointerSupported() && output!=null && output.isValid()
                && hasWindowFocus() && !screen.isLayoutRequested();
    }

    synchronized long pointer(MotionEvent e, GestureEngine.Action action, boolean blocked, boolean live) {
        if (action!=GestureEngine.Action.DOWN && !direct.active()) return 0;
        int n=e.getPointerCount();
        if (n<1 || n>2 || (action==GestureEngine.Action.DOWN && n!=1)) {
            ui.removeCallbacks(checkDrag);
            direct.cancel(n>2 && dragging() ? DirectTouch.Reason.MULTIPLE : DirectTouch.Reason.CONTACT);
            return 0;
        }
        if (!pointerReady()) {
            direct.cancel(DirectTouch.Reason.VIEW);
            return 0;
        }
        long now=SystemClock.uptimeMillis();
        boolean wasDragging=dragging();
        if (action==GestureEngine.Action.DOWN) {
            if (blocked) { direct.cancel(DirectTouch.Reason.TOOLBAR); return 0; }
            // SurfaceView and touch share a parent. Use the laid-out pixel bounds,
            // including letterbox offsets, never the panel or the coded image size.
            direct.down(e.getEventTime(),now,e.getPointerId(0),e.getX(),e.getY(),
                    screen.getLeft()-touch.getLeft(),Math.round(screen.getY())-touch.getTop(),
                    screen.getWidth(),screen.getHeight(),epoch,live,
                    ViewConfiguration.get(getContext()).getScaledTouchSlop(),ViewConfiguration.getLongPressTimeout());
        } else {
            if (n==1 && action==GestureEngine.Action.MOVE) {
                for (int i=0;i<e.getHistorySize();i++)
                    direct.historical(e.getHistoricalEventTime(i),e.getHistoricalX(i),e.getHistoricalY(i));
            }
            direct.event(action,e.getEventTime(),now,n,e.getPointerId(0),e.getX(),e.getY(),
                    n==2 ? e.getPointerId(1) : -1,n==2 ? e.getX(1) : 0,n==2 ? e.getY(1) : 0,blocked,
                    n==2 && e.getActionIndex()<n ? e.getPointerId(e.getActionIndex()) : -1);
        }
        if (wasDragging!=dragging()) {
            ui.removeCallbacks(checkDrag);
            if (dragging()) ui.postDelayed(checkDrag,250);
        }
        return direct.deadline();
    }

    synchronized boolean tickPointer(long now) {
        if (!pointerReady()) { direct.cancel(DirectTouch.Reason.VIEW); return false; }
        return direct.tick(now);
    }

    synchronized boolean dragReady() { return direct.armed(); }

    synchronized String pointerStatus() {
        if (!client.pointerSupported()) return "仅三指";
        if (direct.armed()) return "准备拖动";
        switch (direct.kind()) {
            case DirectTouch.MOVE: return "移动指针";
            case DirectTouch.DRAG: return "正在拖动";
            case DirectTouch.SCROLL: return "双指滚动";
            case DirectTouch.PINCH: return "应用缩放";
            default: return null;
        }
    }

    @Override protected void onMeasure(int widthSpec, int heightSpec) {
        super.onMeasure(widthSpec,heightSpec);
        int w = getMeasuredWidth(), h = getMeasuredHeight();
        if (videoWidth<=0 || videoHeight<=0 || w<=0 || h<=0) return;
        // Measure in this pass. By onSizeChanged the children have already
        // been measured, and a layout request then may leave the portrait
        // rectangle in place until some unrelated view asks for layout.
        int[] size = VideoPresentation.fit(videoWidth,videoHeight,w,h);
        screen.measure(MeasureSpec.makeMeasureSpec(size[0],MeasureSpec.EXACTLY),
                       MeasureSpec.makeMeasureSpec(size[1],MeasureSpec.EXACTLY));
        // Gravity.CENTER positions the measured video. The full-size touch
        // layer maps input against the resulting screen bounds.
    }

    @Override protected void onLayout(boolean changed, int l, int t, int r, int b) {
        super.onLayout(changed,l,t,r,b);
        if (product) confirmPicture();
        reportViewport();
    }

    // Read the visible input layer after layout. The secure SurfaceView may
    // already be letterboxed for a previous source or the other orientation.
    private float reportViewport() {
        Display display = getDisplay();
        if (closed || channel==null || display==null) return 0;
        float hz = display.getRefreshRate();
        // IME insets translate just the picture, never the advertised viewport.
        if (product) channel.viewport(touch.getWidth(),touch.getHeight(),hz);
        else if (touch.getLocalVisibleRect(visible)) channel.viewport(visible.width(),visible.height(),hz);
        return hz;
    }

    @Override protected void onSizeChanged(int w, int h, int oldW, int oldH) {
        super.onSizeChanged(w,h,oldW,oldH);
        if (!closed && oldW>0 && oldH>0 && w>0 && h>0 && (w!=oldW || h!=oldH)) {
            resizes++;
            if (mode()==VideoPresentation.Mode.PICTURE) startRate(presentation.token());
            touch.interrupt("屏幕尺寸改变");
            if (desktop != null) desktop.viewportChanged();
            // A stationary desktop may send no new frame after a surface resize.
            // Coalesce the inset and rotation callbacks without resetting the codec.
            ui.removeCallbacks(refreshAfterLayout);
            ui.postDelayed(refreshAfterLayout,100);
        }
    }

    synchronized void requestRefresh(int token) {
        if (!closed && token==presentation.token() && presentation.sharing() && output!=null)
            channel.requestKeyframe();
    }

    synchronized void requestStill(int token, int frame) {
        if (!closed && token==presentation.token() && presentation.sharing() && output!=null)
            channel.requestStill(epoch,frame);
    }

    // These callbacks never touch MediaCodec, wait for a frame or block gesture dispatch.
    @Override public synchronized void surfaceCreated(SurfaceHolder holder) {
        if (closed) return;
        output = holder.getSurface();
        if (presentation.sharing()) {
            restores++;
            presentation.restart(false);
            resetDecoder("正在恢复画面");
            channel.requestKeyframe();
        }
    }

    @Override public synchronized void surfaceDestroyed(SurfaceHolder holder) {
        output = null;
        rateHint = 0;
        if (!closed && presentation.sharing()) {
            presentation.restart(false);
            resetDecoder("等待显示区域恢复");
        }
    }

    @Override public void surfaceChanged(SurfaceHolder holder, int format, int w, int h) {}

    private void resetDecoder(String status) {
        cancelDirect();
        int token = presentation.token();
        if (product) client.target(0,false);
        renderedToken = renderedFrame = submittedToken = 0;
        width = height = 0;
        decoder.reset(token,output);
        ui.post(() -> {
            if (closed || token!=presentation.token()) return;
            ui.removeCallbacks(refreshRate);
            updateRateHint();
            updatePulse();
            notice = status;
            if (desktop != null) desktop.surfaceReset();
            fps = 0;
            touch.invalidate();
        });
    }

    @Override public synchronized void onStatus(int next, int index, int total, int id) {
        if (closed) return;
        display = index+1;
        count = total;
        if (presentation.status(next,id)) {
            switching = false;
            epoch = id;
            if (next==2) waits++;
            resetDecoder(next==0 ? "在 Mac 确认共享并核对录屏授权"
                    : next==1 ? "正在等待首帧" : "正在等待 Mac 确认画面");
        }
    }

    @Override public synchronized void onFrame(byte[] data, boolean key, int w, int h, int id, int number, int sentMs) {
        if (closed || !presentation.accepts(id) || output==null) return;
        if (width!=0 && (w!=width || h!=height)) {
            presentation.restart(false);
            resetDecoder("正在适配新分辨率");
            if (!key) channel.requestKeyframe();
        }
        width = w;
        height = h;
        if (decoder.offer(new AvcFrame(data,key,w,h,number,System.nanoTime()/1000,sentMs))) channel.requestKeyframe();
    }

    synchronized void failed(int token, String message) {
        if (closed || token!=presentation.token() || !presentation.sharing()) return;
        recoveries++;
        presentation.restart(output!=null && output.isValid());
        resetDecoder(message);
        channel.requestKeyframe();
    }

    // The renderer never has to post a UI callback per frame.
    void presented(int token, int w, int h) {
        ui.post(() -> {
            synchronized (LiveVideo.this) {
                if (closed || !presentation.presented(token)) return;
                submittedToken = token;
            }
            if (videoWidth!=w || videoHeight!=h) {
                videoWidth = w;
                videoHeight = h;
                screen.requestLayout();
            }
            if (product) confirmPicture();
            startRate(token);
            updateRateHint();
            updatePulse();
            touch.invalidate();
        });
    }

    String linkStats() {
        if (channel==null) return "";
        String network=channel.report();
        String gestures;
        synchronized (this) { gestures=direct.report(); }
        return network+gestures+decoder.report()
                +rateHintReport()
                +"触控区 "+touch.getWidth()+"×"+touch.getHeight()
                +"，画面区域 "+screen.getWidth()+"×"+screen.getHeight()+"。\n";
    }

    private String rateHintReport() {
        return "视频层刷新率 · "+(rateHint>0 ? "已请求 "+rateHint+" Hz" : "跟随系统")+"。\n";
    }

    String close() {
        String hint = rateHintReport();
        synchronized (this) {
            if (closed) return "";
            cancelDirect();
            closed = true;
            presentation.restart(false);
        }
        updateRateHint();
        screen.setVisibility(INVISIBLE);
        Choreographer.getInstance().removeFrameCallback(pulse);
        ui.removeCallbacks(refreshRate);
        ui.removeCallbacks(refreshAfterLayout);
        touch.invalidate();
        if (channel == null) return "";
        screen.getHolder().removeCallback(this);
        decoder.shutdown();
        channel.close();
        return "\n画面回传\n" + channel.report() + "\n显示尺寸改变 " + resizes +
                " 次，显示区域恢复 " + restores + " 次，等待共享确认 " + waits +
                " 次，解码重同步 " + recoveries + " 次。\n" + decoder.report() + hint + direct.report();
    }
}
