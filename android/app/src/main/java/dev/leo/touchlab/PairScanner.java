package dev.leo.touchlab;

import android.Manifest;
import android.app.Activity;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.graphics.ImageFormat;
import android.hardware.Camera;
import android.os.Bundle;
import android.os.Handler;
import android.os.HandlerThread;
import android.view.Gravity;
import android.view.SurfaceHolder;
import android.view.SurfaceView;
import android.view.WindowManager;
import android.graphics.Canvas;
import android.graphics.Paint;
import android.graphics.drawable.GradientDrawable;
import android.view.View;
import android.widget.FrameLayout;
import android.widget.TextView;
import android.widget.Toast;

import com.google.zxing.BinaryBitmap;
import com.google.zxing.PlanarYUVLuminanceSource;
import com.google.zxing.ReaderException;
import com.google.zxing.common.HybridBinarizer;
import com.google.zxing.qrcode.QRCodeReader;

/** Local QR-only capture. No URI intents, file access or camera use on the pairing form. */
@SuppressWarnings("deprecation")
public final class PairScanner extends Activity implements SurfaceHolder.Callback {
    static final int DENIED = RESULT_FIRST_USER;
    private static final int ACCESS = 17;
    private final HandlerThread capture = new HandlerThread("pair-camera");
    private Handler worker;
    private SurfaceView preview;
    private FrameLayout frame;
    private boolean resumed, available;
    private volatile int generation;
    private Camera camera; // confined to capture
    private final QRCodeReader reader = new QRCodeReader();

    static void start(Activity host,int request) {
        host.startActivityForResult(new Intent(host,PairScanner.class), request);
    }
    static String result(Intent data) { return data.getStringExtra("pair"); }

    @Override protected void onCreate(Bundle saved) {
        super.onCreate(saved);
        getWindow().addFlags(WindowManager.LayoutParams.FLAG_SECURE);
        capture.start();
        worker = new Handler(capture.getLooper());
        frame = new FrameLayout(this);
        frame.setBackgroundColor(PadStyle.BG);
        preview = new SurfaceView(this);
        frame.addView(preview);
        preview.getHolder().addCallback(this);
        frame.addView(new View(this) {
            private final Paint paint = new Paint(Paint.ANTI_ALIAS_FLAG);
            @Override protected void onDraw(Canvas canvas) {
                int w = getWidth(), h = getHeight();
                float half = Math.min(dp(168),Math.min(w,h)*.26f);
                float x = w/2f, y = h/2f;
                paint.setStyle(Paint.Style.FILL);
                paint.setColor(0x99070b11);
                canvas.drawRect(0,0,w,y-half,paint);
                canvas.drawRect(0,y+half,w,h,paint);
                canvas.drawRect(0,y-half,x-half,y+half,paint);
                canvas.drawRect(x+half,y-half,w,y+half,paint);
                paint.setStrokeWidth(dp(3));
                paint.setStrokeCap(Paint.Cap.ROUND);
                paint.setColor(PadStyle.ACCENT);
                for (int i=0; i<4; i++) {
                    float sx = (i & 1)==0 ? -1 : 1, sy = i<2 ? -1 : 1;
                    float left = x+sx*half, top = y+sy*half;
                    float arm = Math.min(dp(48),half*.3f);
                    canvas.drawLine(left,top,left-sx*arm,top,paint);
                    canvas.drawLine(left,top,left,top-sy*arm,paint);
                }
            }
        },-1,-1);
        TextView help = label("将 Mac 上的二维码放入框内");
        GradientDrawable chip = new GradientDrawable();
        chip.setColor(0xed12171d);
        chip.setCornerRadius(dp(12));
        help.setBackground(chip);
        FrameLayout.LayoutParams p = new FrameLayout.LayoutParams(-2,-2,Gravity.BOTTOM | Gravity.CENTER_HORIZONTAL);
        p.bottomMargin = Math.min(dp(92),getResources().getDisplayMetrics().heightPixels/12);
        frame.addView(help,p);
        TextView cancel = label("×   取消");
        cancel.setOnClickListener(v -> finish());
        FrameLayout.LayoutParams start = new FrameLayout.LayoutParams(-2,-2,Gravity.TOP | Gravity.START);
        start.topMargin = dp(36);
        start.leftMargin = dp(20);
        frame.addView(cancel,start);
        TextView guide = label("扫码帮助");
        guide.setOnClickListener(v -> Toast.makeText(this,"将摄像头对准 Mac 的触界二维码，保持稳定。二维码有效期 2 分钟。",Toast.LENGTH_LONG).show());
        FrameLayout.LayoutParams end = new FrameLayout.LayoutParams(-2,-2,Gravity.TOP | Gravity.END);
        end.topMargin = dp(36);
        end.rightMargin = dp(20);
        frame.addView(guide,end);
        setContentView(frame);
        if (!allowed()) requestPermissions(new String[]{Manifest.permission.CAMERA},ACCESS);
    }
    private int dp(int value) { return Math.round(value*getResources().getDisplayMetrics().density); }
    private TextView label(String text) {
        TextView label = new TextView(this);
        label.setText(text);
        label.setTextColor(PadStyle.INK);
        label.setGravity(Gravity.CENTER);
        label.setTextSize(16);
        label.setMinHeight(dp(48));
        label.setPadding(dp(20),dp(12),dp(20),dp(12));
        return label;
    }
    private boolean allowed() {
        return checkSelfPermission(Manifest.permission.CAMERA)==PackageManager.PERMISSION_GRANTED;
    }
    @Override public void onRequestPermissionsResult(int code,String[] permissions,int[] grant) {
        super.onRequestPermissionsResult(code,permissions,grant);
        if (code != ACCESS) return;
        if (!allowed()) { setResult(DENIED); finish(); return; }
        startIfReady();
    }
    @Override public void surfaceCreated(SurfaceHolder holder) { available = true; startIfReady(); }
    @Override public void surfaceChanged(SurfaceHolder holder,int format,int w,int h) {}
    @Override public void surfaceDestroyed(SurfaceHolder holder) { available = false; stopCamera(); }
    @Override protected void onResume() { super.onResume(); resumed = true; startIfReady(); }
    @Override protected void onPause() { resumed = false; stopCamera(); super.onPause(); }
    @Override protected void onDestroy() { capture.quitSafely(); super.onDestroy(); }

    private void stopCamera() {
        generation++;
        worker.post(this::release);
    }
    private void release() {
        if (camera != null) {
            try { camera.setOneShotPreviewCallback(null); camera.stopPreview(); }
            catch (RuntimeException ignored) {}
            camera.release();
            camera = null;
        }
    }
    private void startIfReady() {
        if (!available || !resumed || !allowed() || isFinishing()) return;
        final int turn = ++generation;
        int display = getWindowManager().getDefaultDisplay().getRotation()*90;
        SurfaceHolder holder = preview.getHolder();
        worker.post(() -> {
            if (generation != turn) return;
            release();
            try {
                Camera.CameraInfo info = new Camera.CameraInfo();
                int id = 0;
                for (;id<Camera.getNumberOfCameras();id++) {
                    Camera.getCameraInfo(id,info);
                    if (info.facing == Camera.CameraInfo.CAMERA_FACING_BACK) break;
                }
                if (id == Camera.getNumberOfCameras()) throw new IllegalStateException();
                camera = Camera.open(id);
                int rotation = (info.orientation-display+360)%360;
                camera.setDisplayOrientation(rotation);
                Camera.Parameters params = camera.getParameters();
                Camera.Size choice = null;
                for (Camera.Size s : params.getSupportedPreviewSizes()) {
                    if (choice == null || Math.abs(s.width-1280)<Math.abs(choice.width-1280)) choice=s;
                }
                if (choice == null) throw new IllegalStateException();
                int width = choice.width, height = choice.height;
                params.setPreviewSize(width,height);
                params.setPreviewFormat(ImageFormat.NV21);
                String focus = Camera.Parameters.FOCUS_MODE_CONTINUOUS_PICTURE;
                if (params.getSupportedFocusModes().contains(focus)) params.setFocusMode(focus);
                camera.setParameters(params);
                runOnUiThread(() -> {
                    if (turn != generation) return;
                    float ratio = rotation%180 == 0 ? (float)width/height : (float)height/width;
                    int w = Math.min(frame.getWidth(), Math.round(frame.getHeight()*ratio));
                    if (w > 0) preview.setLayoutParams(new FrameLayout.LayoutParams(w,Math.round(w/ratio),Gravity.CENTER));
                });
                camera.setPreviewDisplay(holder);
                camera.startPreview();
                next(turn,width,height);
            } catch (Exception e) { fail(turn); }
        });
    }
    private void fail(int turn) {
        release();
        runOnUiThread(() -> {
            if (turn != generation) return;
            Toast.makeText(this,"无法使用相机，请检查权限和摄像头状态。",Toast.LENGTH_LONG).show();
            finish();
        });
    }
    private void next(int turn,int w,int h) {
        if (turn != generation || camera == null) return;
        try {
            camera.setOneShotPreviewCallback((bytes,source) -> {
                if (generation != turn || camera != source) return;
                try {
                    PlanarYUVLuminanceSource y = new PlanarYUVLuminanceSource(bytes,w,h,0,0,w,h,false);
                    String value = reader.decode(new BinaryBitmap(new HybridBinarizer(y))).getText();
                    if ((value.startsWith("TLP1|") && value.length() <= MeshSession.MAX_CODE+5)
                            || (value.startsWith("TL1|") && value.length()<=128)
                            || (MeshSession.isMeshCode(value) && value.length()<=MeshSession.MAX_CODE)) {
                        runOnUiThread(() -> {
                            if (generation != turn) return;
                            setResult(RESULT_OK,new Intent().putExtra("pair",value));
                            finish();
                        });
                        return;
                    }
                } catch (ReaderException | RuntimeException ignored) {
                    // Not a readable code yet.
                } finally { reader.reset(); }
                worker.postDelayed(() -> next(turn,w,h),90);
            });
        } catch (RuntimeException e) { fail(turn); }
    }
}
