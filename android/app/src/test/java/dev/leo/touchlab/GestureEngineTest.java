package dev.leo.touchlab;

/** JVM-only regression checks. Run with main(), no Android device or JUnit required. */
public final class GestureEngineTest {
    private final GestureEngine g = new GestureEngine();
    private long time;
    private static final int[] IDS = {9, 3, 17};
    private static void check(boolean ok, String label) {
        if (!ok) throw new AssertionError(label);
    }
    private void feed(GestureEngine.Action a, int id, int count, float x, float y) {
        g.event(a, time += 12, id, count, 500+x, 300+y, 1000, 640);
    }
    private void start() {
        for (int i = 0; i < IDS.length; ++i)
            feed(i == 0 ? GestureEngine.Action.DOWN : GestureEngine.Action.ADD, IDS[i], i+1, 0, 0);
        check(g.fingers() == 3 && g.peak == 3 && g.progress == 0, "three contacts without side effects");
    }
    private void move(float x, float y) { feed(GestureEngine.Action.MOVE, -1, 3, x, y); }
    private void release(float x, float y) {
        feed(GestureEngine.Action.REMOVE, 3, 3, x, y);
        float atLift = g.progress;
        time += 100;
        feed(GestureEngine.Action.REMOVE, 17, 2, 200, -250);
        feed(GestureEngine.Action.MOVE, -1, 1, -500, 100);
        check(g.active() && g.progress == atLift, "frozen after first lift");
        feed(GestureEngine.Action.UP, 9, 1, 300, 0);
        check(!g.active() && g.progress == atLift && g.fingers() == 0, "final lift only");
    }
    private void trace(String end) {
        String[] rows = g.lastTrace.split("\n");
        check(rows.length >= 3 && rows[0].equals("0\tbegin\t0.00000"), "begin");
        int previous = -1;
        for (int i = 0; i < rows.length; i++) {
            String[] values = rows[i].split("\t");
            check(values.length == 3, "columns");
            int t = Integer.parseInt(values[0]);
            check(previous < t, "strict time order");
            previous = t;
            check(values[1].equals(i == 0 ? "begin" : i == rows.length-1 ? end : "update"), "phase");
            check(Math.abs(Double.parseDouble(values[2])) <= 1, "bounded progress");
        }
    }
    private void run() {
        check(GestureEngine.SWIPE_FINGERS == 3, "three contacts required for desktop gestures");
        start();
        move(6, 5); move(45, 44);
        check(g.threeSeen == 1 && g.axis == GestureEngine.Axis.NONE, "jitter and diagonal do not lock");
        move(-140, 10);
        check(g.progress == -.5f && g.hold(time + 1050) == 1050, "negative half hold");
        time += 1100; move(-140, 220); move(90, 100); release(90, 100);
        check(g.axis == GestureEngine.Axis.HORIZONTAL && g.reversed && g.progress == 0, "return locks to original direction");
        check(g.holds == 1 && g.sequential == 1 && g.retracts == 1 && g.order().startsWith("+9@0  +3@12"), "hold and ID order");
        trace("cancel");

        start(); move(480, 30); release(480, 30);
        check(g.phase == GestureEngine.Phase.ENDED && g.progress == 1, "right completion");
        trace("end");
        String right = g.lastTrace;
        start(); move(-100, -190); release(-100, -190);
        start(); move(-30, 195); release(-30, 195);
        check(g.up == 1 && g.down == 1 && g.lastTrace.equals(right), "vertical does not overwrite horizontal trace");

        start(); move(-220, 0);
        feed(GestureEngine.Action.CANCEL, -1, 3, 0, 0);
        feed(GestureEngine.Action.UP, 9, 1, 0, 0);
        check(g.systemCancels == 1 && g.complete == 4 && !g.active(), "system cancellation absorbs stray lifts");
        trace("cancel");

        start(); move(-170, 0);
        feed(GestureEngine.Action.LOST, 17, 3, -170, 0);
        check(g.systemCancels == 2 && g.order().contains("取消#17"), "one pointer cancelled");
        trace("cancel");
        start(); move(-220, 0);
        feed(GestureEngine.Action.REMOVE, 3, 3, -220, 0);
        feed(GestureEngine.Action.ADD, 2, 3, -220, 0);
        check(g.interruptions == 1 && g.complete == 4, "reinserted finger cannot finish");
        trace("cancel");
        start(); move(190, 0);
        feed(GestureEngine.Action.ADD, 8, 4, 210, 0);
        check(g.peak == 4 && !g.active() && g.interruptions == 2 && g.complete == 4, "fourth finger cancels");
        trace("cancel");
        feed(GestureEngine.Action.DOWN, 4, 1, 0, 0);
        feed(GestureEngine.Action.UP, 4, 1, 0, 0);
        check(g.phase == GestureEngine.Phase.INCOMPLETE, "single finger does not commit");
        start(); move(-170, 0); g.interrupt(time, "失去焦点");
        trace("cancel");
        start(); move(120, 0); time += 31000; release(160, 0);
        check(g.lastTrace.isEmpty(), "oversized track dropped without corrupting export");
        start(); move(-200, 0); release(-200, 0); trace("end");
        check(g.lastTrace.contains("-0.71429") && g.report().contains("系统取消 2"), "recovered with valid report");
    }
    public static void main(String[] args) {
        if (args.length == 1 && "--return-tsv".equals(args[0])) {
            GestureEngineTest t = new GestureEngineTest();
            t.start();
            for (int i = 1; i <= 20; i++) t.move(-7 * i, 0);
            t.time += 1000;
            t.move(-140, 0);
            for (int i = 19; i >= 0; i--) t.move(-7 * i, 0);
            t.release(0, 0);
            t.trace("cancel");
            System.out.print(t.g.lastTrace);
            return;
        }
        new GestureEngineTest().run();
        System.out.println("GestureEngineTest passed: three-contact slides, cancellation, hold and trace export.");
    }
}
