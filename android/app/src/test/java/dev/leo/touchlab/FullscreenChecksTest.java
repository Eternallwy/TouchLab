package dev.leo.touchlab;

import static dev.leo.touchlab.GestureEngine.Action.*;
import static dev.leo.touchlab.FullscreenChecks.Task.LEFT;
import static dev.leo.touchlab.FullscreenChecks.Task.RIGHT;
import static dev.leo.touchlab.FullscreenChecks.Task.RETURN;
import static dev.leo.touchlab.FullscreenChecks.Task.SPLIT;

import java.io.ByteArrayInputStream;
import java.io.ByteArrayOutputStream;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Paths;
import java.util.LinkedHashMap;
import java.util.Map;
import java.util.zip.ZipInputStream;
import java.util.zip.ZipEntry;

/** Exercises the same snapshots that are passed to Android's document picker. */
public final class FullscreenChecksTest {
    private final GestureEngine g = new GestureEngine();
    private final FullscreenChecks checks = g.checks;
    private long t;
    private boolean fullscreen = true;

    private static void expect(boolean result, String why) {
        if (!result) throw new AssertionError(why);
    }
    private void point(GestureEngine.Action action, int id, int count, float x, float y) {
        g.event(action,t,id,count,500+x,300+y,1000,640,fullscreen);
    }
    private void start() {
        t += 200;
        point(DOWN,9,1,0,0);
        t += 8; point(ADD,3,2,0,0);
        t += 8; point(ADD,5,3,0,0);
    }
    private void move(int ms, float x, float y) {
        t += ms;
        point(MOVE,-1,3,x,y);
    }
    private void lift(float x, float y, int split) {
        t += 16;
        point(REMOVE,3,3,x,y);
        point(REMOVE,5,2,-200,200);
        t += split;
        point(UP,9,1,-120,100);
    }
    private void swipe(float x, float y, int split) {
        start();
        move(10,x/4,y/4);
        move(40,x,y);
        lift(x,y,split);
    }
    private static byte[] zip(LabExport data) throws Exception {
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        data.writeTo(out);
        return out.toByteArray();
    }
    private static Map<String,String> unpack(byte[] archive) throws Exception {
        Map<String,String> rows = new LinkedHashMap<>();
        try (ZipInputStream zip = new ZipInputStream(new ByteArrayInputStream(archive))) {
            ZipEntry entry;
            byte[] buf = new byte[2048];
            while ((entry = zip.getNextEntry()) != null) {
                ByteArrayOutputStream content = new ByteArrayOutputStream();
                int n;
                while ((n = zip.read(buf)) > 0) content.write(buf,0,n);
                expect(rows.put(entry.getName(), content.toString("UTF-8")) == null,"duplicate zip entry");
            }
        }
        return rows;
    }
    private static void validateTrace(String trace) {
        int last = -1;
        String[] rows = trace.split("\n");
        expect(rows.length >= 3 && rows.length <= 16384 && rows[0].equals("0\tbegin\t0.00000"),"TSV start");
        for (String row : rows) {
            String[] cells = row.split("\t");
            int at = Integer.parseInt(cells[0]);
            expect(at > last && at <= 30000, "strict time order and duration");
            expect(cells.length == 3 && Math.abs(Double.parseDouble(cells[2])) <= 1,"TSV fields");
            last = at;
        }
    }
    private byte[] sample() throws Exception {
        expect(checks.next().contains("三指") && checks.next().contains("左"),"first instruction");
        swipe(-280,0,79);
        expect(checks.round(LEFT)==1 && checks.done()==1 && checks.next().contains("右"),"left and 79 ms");
        swipe(280,0,80);
        expect(checks.round(RIGHT)==2 && checks.round(SPLIT)==2 && checks.done()==3,"right and 80 ms");
        swipe(20,-220,0);
        swipe(-20,220,0);
        expect(checks.round(FullscreenChecks.Task.UP)==3 && checks.round(FullscreenChecks.Task.DOWN)==4
                && checks.done()==5,"vertical directions");
        start();
        move(20,-28,0);
        move(4,-140,0);
        move(1026,0,0);
        lift(0,0,0);
        expect(checks.done()==6 && checks.round(RETURN)==5,"same-attempt hold and return");
        expect(g.lastTrace.contains("24\tupdate\t-0.50000\n1049\tupdate\t-0.50000"),"held sample lost to rate limit");
        LabExport snapshot = new LabExport("触界 · 合成测试\n"+g.report(),checks);
        String raw = new String(zip(new LabExport(g.lastTrace,null)), StandardCharsets.UTF_8);
        expect(raw.equals(g.lastTrace),"single TSV export");
        swipe(-140,0,0);
        expect(checks.traces().containsKey("left-6.tsv") && checks.traces().size()==3,"one file per type");
        byte[] output = zip(snapshot);
        Map<String,String> entries = unpack(output);
        expect(entries.size()==4 && entries.get("touchlab-report.txt").contains("全屏 6 / 6"),"zip summary");
        expect(entries.get("touchlab-report.txt").contains("收到三指 5"),"exported three-finger count");
        expect(entries.get("left-1.tsv").endsWith("end\t-1.00000\n")
                && entries.get("right-2.tsv").endsWith("end\t1.00000\n")
                && entries.get("return-5.tsv").endsWith("cancel\t0.00000\n"),"snapshot changed after picker opened");
        for (String key : entries.keySet()) if (key.endsWith(".tsv")) validateTrace(entries.get(key));
        return output;
    }
    private void rejection() throws Exception {
        fullscreen = false;
        swipe(-240,0,120);
        swipe(0,210,80);
        expect(checks.done()==0 && checks.traces().isEmpty(),"normal page credited");
        fullscreen = true;
        point(DOWN,0,1,0,0); point(ADD,1,2,0,0);
        point(REMOVE,1,2,0,0); point(ADD,4,2,0,0); point(ADD,5,3,0,0);
        expect(!g.active() && g.phase==GestureEngine.Phase.CANCELLED,"replaced early contact");
        start(); point(CANCEL,0,3,0,0);
        expect(unpack(zip(new LabExport(g.report(),checks))).size()==1,"must allow report without a trace");
        start(); move(50,-200,0); point(LOST,9,3,-200,0);
        expect(checks.done()==0 && checks.traces().size()==1 &&
                checks.report().contains("系统取消 2"),"system loss");
        start(); move(50,260,0); g.interrupt(t,"窗口失焦");
        start(); move(50,250,0); point(ADD,0,4,250,0);
        String cancelled = checks.traces().get("interrupted-"+g.attempts+".tsv");
        expect(cancelled!=null && cancelled.endsWith("cancel\t0.89286\n"),"fourth contact exports cancellation");
        point(CANCEL,0,4,250,0);
        point(UP,9,1,250,0);
        expect(checks.done()==0 && checks.traces().size()==1 && checks.report().contains("其他中断 3"),"interruption");
        swipe(139,0,100); swipe(0,-100,80);
        expect(checks.done()==0,"subthreshold or retraction marked complete");
        start(); move(50,140,0); move(999,0,0); lift(0,0,100);
        expect(checks.done()==0,"hold rounded up");
        start(); move(50,140,0); move(1000,30,0); lift(30,0,0);
        expect(checks.done()==0,"did not return close enough");
        start(); move(50,140,0); move(1000,28,0); lift(28,0,0);
        expect(checks.done()==1 && checks.round(RETURN)>0,"1 s and 10 percent boundary");
        start(); move(15,-200,0); move(31000,0,0); lift(0,0,0);
        expect(g.lastTrace.isEmpty() && !checks.traces().containsKey("cancel-"+g.attempts+".tsv"),"overlong");
    }
    private static void timing() {
        GestureEngine.Trace tail = new GestureEngine.Trace(0);
        tail.update(15,.10f); tail.update(15,.20f); tail.update(16,.53f);
        String fast = tail.finish(17,.53f,true);
        validateTrace(fast);
        expect(fast.contains("15\tupdate\t0.20000\n16\tupdate\t0.53000"),"duplicate time or lost last movement");
        GestureEngine.Trace trace = new GestureEngine.Trace(0);
        for (int i=0; i<=30000; i++) trace.update(i,.8f);
        String limit = trace.finish(30000,.8f,true);
        validateTrace(limit);
        expect(limit.endsWith("30000\tend\t0.80000\n"),"30 second boundary");
    }
    public static void main(String[] args) throws Exception {
        byte[] output = new FullscreenChecksTest().sample();
        new FullscreenChecksTest().rejection();
        timing();
        if (args.length==1) Files.write(Paths.get(args[0]),output);
        System.out.println("PASS   全屏六项、取消与中断、停留末帧、分批边界、快滑、30 秒上限及导出快照");
    }
}
