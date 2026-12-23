package dev.leo.touchlab;

import dev.leo.touchlab.GestureEngine.Action;
import static dev.leo.touchlab.GestureEngine.Action.*;
import static dev.leo.touchlab.TouchAudit.Stage.*;

/** Reproduce dispatch order with synthetic uptime and a real, local gesture engine. */
public final class TouchAuditTest {
    private final TouchAudit audit = new TouchAudit();
    private long now = 10_000;
    private boolean recognize = true;

    private TouchAuditTest() {
        assert audit.done() && audit.report().isEmpty();
        audit.startSession();
    }

    private void dispatch(Action entry, Action view, int count, int dt) {
        now += dt;
        audit.window(entry, now, count);
        if (view != null) audit.view(view, now, count);
        if (view != null && recognize) {
            int id = count - 1; // Last finger down is first up.
            float x = view == DOWN || view == ADD ? 500 : 300;
            audit.engine.event(view, now, id, count, x, 300, 1000, 640);
        }
        audit.afterDispatch();
    }
    private void both(Action action, int count, int dt) {
        dispatch(action, action, count, dt);
    }
    private void two() {
        both(DOWN, 1, 100);
        both(ADD, 2, 8);
    }
    private void three() {
        two();
        both(ADD, 3, 7);
    }
    private void finishSwipe() {
        both(MOVE, 3, 45);
        for (int i = 3; i > 1; i--) both(REMOVE, i, 8);
        both(UP, 1, 8);
    }
    private void swipe() {
        three();
        finishSwipe();
    }
    private void lead() {
        for (int delay = 1; delay <= 3; delay++) {
            two();
            both(CANCEL, 3, delay); // CANCEL count cannot stand in for an absent third DOWN.
            assert !audit.tracking() && audit.lastResult().contains("2指取消");
            assert audit.report().contains("2→取消 " + delay);
            assert !audit.report().contains("2→3");
        }
        assert audit.stage() == LEAD && audit.previous().contains("三指抬手 0/3");
        assert audit.instruction(now).contains("补两指");
        for (int i = 0; i < 3; i++) {
            both(DOWN, 1, 100);
            assert audit.cueDelay(now) == 200 && audit.cueDelay(now + 199) == 1;
            assert audit.instruction(now + 199).contains("等变绿");
            assert audit.cueDelay(now + 200) == 0 && audit.instruction(now + 200).contains("补齐");
            both(ADD, 2, 200);
            both(ADD, 3, 6);
            finishSwipe();
        }
        assert audit.done() && audit.readout().contains("横滑过半 3/3");
        assert audit.previous().contains("3 次") && audit.exitSummary().contains("一指先落");
        assert audit.report().contains("达到等待时间") && audit.report().contains("2→3 6");
    }
    private void direct() {
        two();
        dispatch(ADD, CANCEL, 3, 3);
        assert audit.tracking();
        for (int i = 3; i > 1; i--) dispatch(REMOVE, null, i, 8);
        dispatch(UP, null, 1, 8);
        assert !audit.tracking() && audit.lastResult().contains("入口 3指抬手");
        assert audit.lastResult().contains("触控区 2指取消");
        swipe();
        swipe();
        assert audit.stage() == DIRECT && audit.previous().contains("横滑过半 2/3");
        swipe();
        swipe();
        swipe();
        assert audit.done() && audit.readout().contains("横滑过半 3/3");
    }
    private void cancellations() {
        two();
        dispatch(ADD, CANCEL, 3, 2);
        dispatch(CANCEL, null, 3, 10);
        assert audit.report().contains("入口 3指取消") && audit.report().contains("触控区 2指取消");
        assert audit.report().contains("3→取消 10");
        three();
        both(LOST, 3, 2);
        assert !audit.tracking() && audit.lastResult().contains("3指单指取消");
        String report = audit.report();
        both(CANCEL, 3, 3);
        both(UP, 1, 8); // Late tail must not count again.
        assert audit.stage() == NATURAL && report.equals(audit.report());
        swipe();
        assert audit.stage() == LEAD && audit.previous().contains("三指抬手 1/3");
    }
    private void interruptions() {
        String empty = audit.report();
        both(DOWN, 1, 12);
        both(UP, 1, 8);
        assert !audit.tracking() && empty.equals(audit.report());
        two();
        both(MOVE, 2, 45);
        both(REMOVE, 2, 8);
        both(UP, 1, 8);
        assert !audit.tracking() && empty.equals(audit.report()) : "ordinary two-finger scroll";
        for (String reason : new String[]{"窗口失焦", "退出全屏"}) {
            three();
            audit.interrupt(reason);
            audit.engine.interrupt(now, reason);
            assert !audit.tracking() && audit.report().contains(reason);
        }
        three(); // No terminal event before the next DOWN.
        swipe();
        assert audit.report().contains("新一轮落指");
        swipe();
        assert audit.stage() == NATURAL;
        swipe();
        assert audit.done() && audit.readout().contains("横滑过半 3/3") : audit.report();
    }
    private void natural() {
        swipe();
        swipe();
        swipe();
        assert audit.done() && audit.readout().contains("三指抬手 3/3");
        assert audit.readout().contains("横滑过半 3/3");
        TouchAudit other = new TouchAudit();
        assert other.engine != audit.engine && other.engine.attempts == 0;
        audit.startSession();
        // Observe both endpoints without a fresh engine result. The last
        // horizontal ENDED must not be reused in the new session.
        recognize = false;
        swipe();
        swipe();
        swipe();
        assert audit.done() && audit.readout().contains("横滑过半 0/3");
        assert audit.report().contains("第 2 组");
    }
    private void incomplete() {
        three();
        both(MOVE, 3, 45);
        both(ADD, 4, 4);
        both(REMOVE, 4, 1);
        finishSwipe();
        assert audit.lastResult().contains("多于三指");
        assert audit.engine.phase == GestureEngine.Phase.CANCELLED && audit.engine.interruptions == 1;
        three();
        both(UP, 1, 18);
        assert audit.lastResult().contains("序列不全");
        both(DOWN, 1, 50);
        both(ADD, 2, 3);
        both(CANCEL, 2, 2);
        swipe();
        assert audit.stage() == LEAD && audit.previous().contains("三指抬手 1/3");
    }
    private void exportOnlyAudit() throws Exception {
        // Replay the timing seen at the View on Pad 6 Pro. The Activity side
        // here is synthetic: the previous APK did not instrument that layer.
        int[][] samples = {{15,21,24}, {13,27,30}, {12,20,21}};
        for (int[] sample : samples) {
            both(DOWN,1,100);
            both(ADD,2,sample[0]);
            both(ADD,3,sample[1]-sample[0]);
            both(CANCEL,3,sample[2]-sample[1]);
        }
        assert audit.stage() == LEAD;
        String report = audit.report();
        assert report.contains("15/21 · CANCEL@24") && report.contains("12/20 · CANCEL@21");
        assert report.contains("3→取消 3") && report.contains("3→取消 1");
        LabExport file = new LabExport(report,new FullscreenChecks());
        java.io.ByteArrayOutputStream buffer = new java.io.ByteArrayOutputStream();
        file.writeTo(buffer);
        try (java.util.zip.ZipInputStream zip = new java.util.zip.ZipInputStream(
                new java.io.ByteArrayInputStream(buffer.toByteArray()))) {
            assert zip.getNextEntry().getName().equals("touchlab-report.txt");
            buffer.reset();
            int b;
            while ((b = zip.read()) != -1) buffer.write(b);
            assert report.equals(buffer.toString("UTF-8"));
            assert zip.getNextEntry() == null;
        }
    }
    public static void main(String[] args) throws Exception {
        new TouchAuditTest().lead();
        new TouchAuditTest().direct();
        new TouchAuditTest().cancellations();
        new TouchAuditTest().interruptions();
        new TouchAuditTest().natural();
        new TouchAuditTest().incomplete();
        new TouchAuditTest().exportOnlyAudit();
        System.out.println("PASS   三指排查、入口与视图取消、200 ms 提示、直达分支、中断重开与旧结果隔离");
    }
}
