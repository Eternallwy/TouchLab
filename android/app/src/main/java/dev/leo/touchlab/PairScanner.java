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
import android.widget.Button;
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
        frame.setBackgroundColor(0xff102329);
        preview = new SurfaceView(this);
        frame.addView(preview);
        preview.getHolder().addCallback(this);
        TextView help = new TextView(this);
        help.setText("对准 Mac 上的触界配对码\n仅在本机识别，不保存画面");
        help.setTextSize(17);
        help.setTextColor(0xffffffff);
        help.setGravity(Gravity.CENTER);
        help.setPadding(20,80,20,32);
        help.setBackgroundColor(0xc0102329);
        frame.addView(help,new FrameLayout.LayoutParams(-1,-2,Gravity.TOP));
        Button cancel = new Button(this);
        cancel.setText("返回手动输入");
        cancel.setOnClickListener(v -> finish());
        FrameLayout.LayoutParams p = new FrameLayout.LayoutParams(-2,-2,Gravity.BOTTOM | Gravity.CENTER_HORIZONTAL);
        p.bottomMargin = (int)(getResources().getDisplayMetrics().density*52);
        frame.addView(cancel,p);
        setContentView(frame);
        if (!allowed()) requestPermissions(new String[]{Manifest.permission.CAMERA},ACCESS);
    }
    private boolean allowed() {
        return checkSelfPermission(Manifest.permission.CAMERA)==PackageManager.PERMISSION_GRANTED;
    }
    @Override public void onRequestPermissionsResult(int code,String[] permissions,int[] grant) {
        super.onRequestPermissionsResult(code,permissions,grant);
        if (code != ACCESS) return;
        if (!allowed()) { finish(); return; }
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
            Toast.makeText(this,"无法使用相机，可手动输入配对信息。",Toast.LENGTH_LONG).show();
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
                    if ((value.startsWith("TL1|") && value.length()<=128)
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
