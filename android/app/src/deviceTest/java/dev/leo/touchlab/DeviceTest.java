package dev.leo.touchlab;

import android.app.Activity;
import android.app.Instrumentation;
import android.os.Bundle;
import android.os.SystemClock;
import android.view.View;
import java.io.BufferedReader;
import java.io.InputStreamReader;
import java.lang.reflect.Field;
import java.lang.reflect.Method;
import java.net.InetSocketAddress;
import java.net.Socket;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;
import java.util.function.BooleanSupplier;

/** Installed separately. Instrument only this test package and its own preview surface. */
public final class DeviceTest extends Instrumentation {
    private static final String SELF = "dev.leo.touchlab.devicetest";
    private final StringBuilder events = new StringBuilder();
    private final CountDownLatch finished = new CountDownLatch(1);
    private final CountDownLatch resumed = new CountDownLatch(1);
    private int bridge;
    private String source;
    private String mode;
    private boolean outage, network, stream, product;
    private MainActivity host;
    private LivePanel panel;
    private MeshSession mesh;
    private RedmiGestures gestures;
    private boolean complete;

    @Override public void onCreate(Bundle args) {
        super.onCreate(args);
        bridge = Integer.parseInt(args.getString("bridge","0"));
        source=args.getString("source","");
        mode=args.getString("mode","normal");
        outage="1".equals(args.getString("outage"));
        network="true".equals(args.getString("network"));
        stream="true".equals(args.getString("stream"));
        product="true".equals(args.getString("product"));
        start();
    }

    // Access the application's own private views in the test APK only.
    private static Object field(Object owner,String name) {
        try {
            Field f=owner.getClass().getDeclaredField(name);
            f.setAccessible(true);
            return f.get(owner);
        } catch (ReflectiveOperationException e) { throw new IllegalStateException(name,e); }
    }
    private static void selectLive(MainActivity host) {
        try {
            Method select=MainActivity.class.getDeclaredMethod("select",int.class,boolean.class);
            select.setAccessible(true);
            select.invoke(host,(Integer)field(host,"LIVE"),false);
        } catch (ReflectiveOperationException e) { throw new IllegalStateException("select",e); }
    }

    // Never pass an invitation via instrumentation args. LAN invitations
    // come from the Wi-Fi test host. Mesh codes can also use a local reverse pipe.
    private String invite() throws Exception {
        if (bridge<1024 || bridge>65535 || !SELF.equals(getTargetContext().getPackageName())
                || !("127.0.0.1".equals(source) || MeshSession.privateAddress(source)))
            throw new IllegalArgumentException("invalid target");
        try (Socket s=new Socket()) {
            s.connect(new InetSocketAddress(source,bridge),5000);
            s.setSoTimeout(3000);
            BufferedReader in=new BufferedReader(new InputStreamReader(s.getInputStream(),"US-ASCII"));
            StringBuilder buffer=new StringBuilder();
            for (int c; (c=in.read())!=-1 && c!='\n' && c!='\r'; ) {
                if (buffer.length()>=MeshSession.MAX_CODE) throw new IllegalArgumentException();
                buffer.append((char)c);
            }
            String line=buffer.toString();
            if (MeshSession.isMeshCode(line)) {
                new MeshSession.Code(line);
                return line;
            }
            if ("127.0.0.1".equals(source) || !new LiveWire.Invite(line).peer.getAddress().equals(s.getInetAddress()))
                throw new IllegalArgumentException("private LAN only");
            return line;
        }
    }
    private void await(BooleanSupplier condition,int ms,String label) throws Exception {
        long end=SystemClock.uptimeMillis()+ms;
        boolean[] ready={false};
        do {
            runOnMainSync(()->ready[0]=condition.getAsBoolean());
            if (ready[0]) return;
            Thread.sleep(80);
        } while (SystemClock.uptimeMillis()<end);
        throw new IllegalStateException(label);
    }
    private void begin() {
        View screen=(View)field(panel.video,"screen");
        TouchSurface touch=(TouchSurface)field(host,"surface");
        gestures=new RedmiGestures(touch,screen,panel,event->{
            events.append(event).append('\n');
            if (event.endsWith("run complete")) complete=true;
        },finished::countDown,mode);
        // Cancel the benchmark on real input. Do not forward the manual event.
        touch.setOnTouchListener((view,event)->{
            if (gestures.ownEvent()) return false;
            gestures.stop();
            return true;
        });
        // Let the simulated idle outage finish first. A real touch can still
        // stop this test during the wait. Never force a reconnect here.
        if (outage) touch.postDelayed(gestures::start,4500);
        else gestures.start();
    }
    @Override public void callActivityOnResume(Activity activity) {
        super.callActivityOnResume(activity);
        if (activity instanceof MainActivity && SELF.equals(activity.getPackageName())) {
            host=(MainActivity)activity;
            resumed.countDown();
        }
    }

    @Override public void onStart() {
        String stage="invite";
        String failure="";
        try {
            if (product) {
                stage="local-product";
                if (!SELF.equals(getTargetContext().getPackageName()) || stream || network || bridge != 0)
                    throw new IllegalArgumentException();
                ProductDeviceTest.parser();
                events.append("PAD_LOCAL parser=ok\n");
                stage="editor";
                startActivitySync(new android.content.Intent(getTargetContext(),MainActivity.class)
                        .addFlags(android.content.Intent.FLAG_ACTIVITY_NEW_TASK));
                if (!resumed.await(5,TimeUnit.SECONDS)) throw new IllegalStateException();
                await(host::hasWindowFocus,4000,stage);
                runOnMainSync(() -> complete = ProductDeviceTest.editor(host,events));
                return;
            }
            String pairing=invite();
            if (stream) {
                stage="stream";
                if (network || !pairing.startsWith("TL4|")) throw new IllegalArgumentException();
                StreamProbe probe=new StreamProbe();
                mesh=new MeshSession(probe);
                try {
                    complete=probe.run(mesh,new java.io.File(getTargetContext().getApplicationInfo().nativeLibraryDir,
                            "libtouchmesh.so"),getTargetContext().getCacheDir(),pairing);
                } finally {
                    events.append(probe.report(complete));
                }
                return;
            }
            if (network) {
                stage="network";
                if (!MeshSession.isRemoteCode(pairing)) throw new IllegalArgumentException();
                NetworkProbe probe=new NetworkProbe();
                mesh=new MeshSession(probe);
                probe.run(mesh,new java.io.File(getTargetContext().getApplicationInfo().nativeLibraryDir,
                        "libtouchmesh.so"),getTargetContext().getCacheDir(),pairing);
                events.append("NET_DONE control=10 video=10\n");
                complete=true;
                return;
            }
            boolean privateNetwork=MeshSession.isMeshCode(pairing);
            int videoWait=privateNetwork ? (new MeshSession.Code(pairing).startupSeconds()+15)*1000 : 12000;
            stage="launch";
            if (!resumed.await(8,TimeUnit.SECONDS)) throw new IllegalStateException(stage);
            await(host::hasWindowFocus,4000,stage);
            stage="pair";
            boolean[] confirmed={false};
            runOnMainSync(()->{
                selectLive(host);
                panel=(LivePanel)field(host,"link");
                panel.scanned(pairing);
                // Scanning only fills the form. Joining before confirmation is a regression.
                if (panel.active()) return;
                confirmed[0]=((View)field(panel,"request")).performClick();
                mesh=panel.mesh();
            });
            if (!confirmed[0] || (privateNetwork && mesh==null)) throw new IllegalStateException(stage);
            stage="video";
            await(()->!panel.active() || (host.liveReady() && !panel.live && panel.video!=null
                    && panel.video.mode()==VideoPresentation.Mode.PICTURE
                    && panel.video.getWidth()>0),videoWait,stage);
            Thread.sleep(500);
            runOnMainSync(()->{
                if (panel.active() && panel.video!=null && !panel.live) begin();
            });
            if (gestures==null) throw new IllegalStateException(stage);
            stage="gestures";
            if (!finished.await(75,TimeUnit.SECONDS)) throw new IllegalStateException(stage);
            Thread.sleep(1000);
        } catch (Exception e) {
            failure=stage+" "+e.getClass().getSimpleName();
        } finally {
            if (!network && !stream && host!=null) runOnMainSync(()->{
                if (gestures!=null) gestures.stop();
                if (panel!=null) {
                    if (!panel.active() || panel.live) complete=false;
                    host.endLive("独立测试结束");
                    events.append(panel.report());
                }
                host.finish();
            });
            if (mesh!=null) {
                try {
                    if (!mesh.awaitClosed(3000)) { mesh.close(); complete=false; }
                } catch (InterruptedException interrupted) {
                    mesh.close();
                    complete=false;
                    Thread.currentThread().interrupt();
                }
                if (!mesh.failure().isEmpty()) {
                    complete=false;
                    events.append("PAD_MESH_ERROR ").append(mesh.failure()).append('\n');
                }
                events.append(mesh.stats().line()).append('\n');
            }
            Bundle status=new Bundle();
            status.putString("stream","\n"+events+"\nPROBE "+(complete && failure.isEmpty() ? "DONE" : "STOP "+failure)+"\n");
            finish(complete && failure.isEmpty() ? Activity.RESULT_OK : Activity.RESULT_CANCELED,status);
        }
    }
}
