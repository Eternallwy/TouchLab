package dev.leo.touchlab;

import java.util.ArrayDeque;
import static dev.leo.touchlab.GestureEngine.Action;

/** Compare the Activity's input with delivery to its sole fullscreen View. */
final class TouchAudit {
    enum Stage {
        NATURAL("自然落指"), LEAD("一指先落"), DIRECT("直达触控区"), DONE("排查结束");
        final String label;
        Stage(String label) { this.label = label; }
    }
    static final int ROUNDS = 3;
    static final long CUE_MS = 200;
    final GestureEngine engine = new GestureEngine();
    private final ArrayDeque<String> rows = new ArrayDeque<>();
    private int session, trials, received, swipes, missingInView, earlyCancels;
    private Stage stage = Stage.DONE;
    private Stage tested = Stage.NATURAL;
    private String baseline = "", last = "";
    private Endpoint entry, area;
    private long start;
    private int before;

    // A CANCEL can include pointers whose DOWN was never delivered. Never
    // infer arrival from that count, nor overwrite a child's early CANCEL.
    private static final class Endpoint {
        int peak;
        int fingers;
        boolean lifting, broken;
        long second = -1, third = -1, terminal = -1;
        Action end;
        void see(Action action, long t, int count) {
            if (end != null) return;
            if (action == Action.DOWN || action == Action.ADD) {
                fingers++;
                if (lifting || count != fingers || (action == Action.DOWN) != (fingers == 1)) broken = true;
                peak = Math.max(peak,count);
                if (count == 2 && second < 0) second = t;
                if (count == 3 && third < 0) third = t;
            } else if (action == Action.REMOVE || action == Action.UP) {
                lifting = true;
                if (count != fingers || (action == Action.UP) != (fingers == 1)) broken = true;
                fingers--;
            } else if (action == Action.MOVE && count != fingers) broken = true;
            if (action == Action.UP || action == Action.CANCEL || action == Action.LOST) {
                end = action;
                terminal = t;
            }
        }
        boolean threeUp() { return peak == GestureEngine.SWIPE_FINGERS && third >= 0 && end == Action.UP && !broken && fingers == 0; }
        String status() {
            String name = end == Action.UP ? (broken ? "序列不全" : "抬手") : end == Action.CANCEL ? "取消"
                    : end == Action.LOST ? "单指取消" : "无结束";
            return peak + "指" + name;
        }
        String detail() {
            String text = status() + " · 2/3 指 @" + second + "/" + third
                    + " · " + (end == null ? "未收到终止" : end + "@" + terminal);
            if (second >= 0 && third >= 0) text += " · 2→3 " + (third-second);
            if (end == Action.CANCEL || end == Action.LOST) {
                if (third >= 0) text += " · 3→取消 " + (terminal-third);
                else if (second >= 0) text += " · 2→取消 " + (terminal-second);
            }
            return text;
        }
    }

    void startSession() {
        interrupt("重新排查");
        session++;
        earlyCancels = 0;
        baseline = last = "";
        begin(Stage.NATURAL);
    }
    private void begin(Stage next) {
        trials = received = swipes = missingInView = 0;
        stage = tested = next;
    }
    Stage stage() { return stage; }
    boolean done() { return stage == Stage.DONE; }
    boolean tracking() { return entry != null; }

    void window(Action action, long time, int count) {
        if (done()) return;
        if (action == Action.DOWN) {
            interrupt("新一轮落指");
            engine.interrupt(time,"新一轮落指");
            start = time;
            entry = new Endpoint();
            area = new Endpoint();
            before = engine.attempts;
        }
        if (tracking()) entry.see(action,time-start,count);
    }
    void view(Action action, long time, int count) {
        if (tracking()) area.see(action,time-start,count);
    }
    private void record(String result) {
        if (rows.size() == 20) rows.removeFirst();
        rows.addLast("第 " + session + " 组 · " + stage.label + " · " + result
                + "\n  入口 " + entry.detail() + "\n  触控区 " + area.detail());
        entry = area = null;
    }
    void interrupt(String reason) {
        if (!tracking()) return;
        if (entry.peak >= GestureEngine.SWIPE_FINGERS) {
            last = "中断 · " + reason + "，本次不计";
            record(last);
        } else entry = area = null;
    }
    // Run after dispatch. A View's CANCEL alone must not close the Activity trace.
    void afterDispatch() {
        if (!tracking() || entry.end == null) return;
        if (entry.peak < GestureEngine.SWIPE_FINGERS && (entry.end == Action.UP || entry.peak < 2)) {
            entry = area = null;
            return;
        }
        if (entry.peak > GestureEngine.SWIPE_FINGERS) {
            last = "多于三指，本次不计";
            record(last);
            return;
        }
        if (stage == Stage.NATURAL && entry.peak < GestureEngine.SWIPE_FINGERS && entry.end != Action.UP) earlyCancels++;
        boolean paired = entry.threeUp() && area.threeUp();
        boolean swiped = paired && engine.attempts == before + 1
                && engine.phase == GestureEngine.Phase.ENDED && engine.axis == GestureEngine.Axis.HORIZONTAL;
        if (paired) received++;
        if (swiped) swipes++;
        if (entry.threeUp() && !area.threeUp()) missingInView++;
        trials++;
        last = "入口 " + entry.status() + "  ·  触控区 " + area.status();
        String timing = stage != Stage.LEAD ? "" : entry.second < CUE_MS ? " · 提前补指" : " · 达到等待时间";
        record(trials + "/" + ROUNDS + timing + (swiped ? " · 横滑过半" : " · 未完成横滑"));
        if (trials != ROUNDS) return;
        if (stage == Stage.NATURAL && received < ROUNDS) {
            baseline = summary();
            begin(missingInView > 0 ? Stage.DIRECT : Stage.LEAD);
        } else stage = Stage.DONE;
    }

    private String summary() {
        return "三指抬手 " + received + "/" + trials + " · 横滑过半 " + swipes + "/" + trials;
    }
    String heading() {
        return done() ? tested.label + " · 排查结束" : stage.label + "  " + (trials+1) + " / " + ROUNDS;
    }
    long cueDelay(long now) {
        return stage == Stage.LEAD && tracking()
                ? Math.max(0,start+CUE_MS-now) : 0;
    }
    String exitSummary() {
        if (session == 0) return "";
        return "三指排查 · " + tested.label + " · " + summary() + "，可导出结果";
    }
    String instruction(long now) {
        if (done()) return "退出全屏，点「导出结果」";
        if (tracking() && entry.peak >= GestureEngine.SWIPE_FINGERS) return "三指一起横滑过半，再松开";
        if (stage != Stage.LEAD) return "三指自然落下，左右任选一边滑过半";
        if (!tracking()) return "先按住一指，变绿后再补两指";
        return cueDelay(now) > 0 ? "按住第一指，等变绿" : "现在补齐三指，一起横滑过半";
    }
    String readout() {
        if (done()) return summary();
        if (tracking() && entry.peak >= GestureEngine.SWIPE_FINGERS) return "横滑进度  " + (int)(Math.abs(engine.progress)*100) + "%";
        return stage == Stage.LEAD ? "先放一指，另外两指同时落下" : "从屏幕中间开始，每次抬起全部手指";
    }
    String previous() {
        if (done() && earlyCancels > 0) return "自然落指时，有 " + earlyCancels + " 次在第三指前入口已收到取消";
        return baseline.isEmpty() ? "只测本机触点，不会操作 Mac" : "自然落指 · " + baseline;
    }
    String lastResult() { return last.isEmpty() ? "等待第一次横滑" : last; }
    String report() {
        if (session == 0) return "";
        StringBuilder out = new StringBuilder("\n三指排查 · 最近 20 次，时间为入口首指后毫秒，-1 表示未收到。")
                .append("\n一指先落提示等待 ").append(CUE_MS).append(" ms。入口指 Activity，触控区指 View。\n");
        if (!baseline.isEmpty()) out.append("本组自然落指 · ").append(baseline).append('\n');
        out.append("本组").append(tested.label).append(" · ").append(summary()).append('\n');
        for (String row : rows) out.append(row).append('\n');
        return out.toString();
    }
}
