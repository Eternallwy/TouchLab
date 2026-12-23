package dev.leo.touchlab;

import java.util.LinkedHashMap;
import java.util.Map;

/** Evidence from finished three-contact attempts on the full-screen test page only. */
final class FullscreenChecks {
    enum Task {
        LEFT("左滑", "三指向左滑过一半后松开"),
        RIGHT("右滑", "三指向右滑过一半后松开"),
        UP("上滑", "三指向上滑过一半后松开"),
        DOWN("下滑", "三指向下滑过一半后松开"),
        RETURN("停住回拉", "横滑到 50%，停 1 秒，拉回起点再松开"),
        SPLIT("分批抬手", "滑过一半，先抬一指，稍等再抬其余两指");

        final String label, instruction;
        Task(String label, String instruction) { this.label = label; this.instruction = instruction; }
    }
    private static final Task[] TASKS = Task.values();
    private final int[] evidence = new int[TASKS.length];
    private int attempts, cancelled, interrupted, incomplete;
    private final Map<String,String> files = new LinkedHashMap<>();
    private final Map<String,Integer> rounds = new LinkedHashMap<>();

    int round(Task task) { return evidence[task.ordinal()]; }
    int done() {
        int n = 0;
        for (int count : evidence) if (count > 0) n++;
        return n;
    }
    String next() {
        for (Task task : TASKS) if (round(task) == 0) return task.instruction;
        return "已记录全部动作，退出全屏后可导出结果";
    }
    String summary() { return "全屏 " + done() + " / " + TASKS.length; }

    // Called synchronously before the next DOWN can overwrite the last attempt.
    void record(GestureEngine g, long hold, boolean split) {
        attempts++;
        boolean horizontal = g.axis == GestureEngine.Axis.HORIZONTAL;
        boolean playable = horizontal && g.lastTraceNumber == g.attempts && !g.lastTrace.isEmpty();
        String key = null;
        if (g.phase == GestureEngine.Phase.CANCELLED) {
            if (g.systemCancelled) cancelled++;
            else interrupted++;
            key = "interrupted";
        } else if (g.phase == GestureEngine.Phase.INCOMPLETE) {
            incomplete++;
        } else if (g.phase == GestureEngine.Phase.ENDED) {
            Task task = horizontal ? (g.progress < 0 ? Task.LEFT : Task.RIGHT)
                                   : (g.progress < 0 ? Task.UP : Task.DOWN);
            evidence[task.ordinal()] = g.attempts;
            if (split) evidence[Task.SPLIT.ordinal()] = g.attempts;
            if (horizontal) key = task == Task.LEFT ? "left" : "right";
        } else if (horizontal && g.phase == GestureEngine.Phase.RETRACTED) {
            // One gesture has to meet all three conditions. A brief partial drag
            // and a separate stationary hold do not establish a successful return.
            if (hold >= 1000 && g.reversed && Math.abs(g.progress) <= .10f) {
                evidence[Task.RETURN.ordinal()] = g.attempts;
                key = "return";
            } else {
                key = "cancel";
            }
        }
        if (key != null && horizontal) {
            // At most one recent horizontal trace per outcome. Never associate
            // a stale replay with a newer overlong test.
            if (playable) {
                files.put(key, g.lastTrace);
                rounds.put(key, g.attempts);
            } else {
                files.remove(key);
                rounds.remove(key);
            }
        }
    }

    Map<String,String> traces() {
        Map<String,String> snapshot = new LinkedHashMap<>();
        for (Map.Entry<String,String> e : files.entrySet())
            snapshot.put(e.getKey() + "-" + rounds.get(e.getKey()) + ".tsv", e.getValue());
        return snapshot;
    }

    String report() {
        StringBuilder out = new StringBuilder(summary()).append(" 项有记录，共 ").append(attempts)
                .append(" 轮。系统取消 ").append(cancelled).append("，其他中断 ").append(interrupted)
                .append("，触点或方向未齐 ").append(incomplete).append("。\n");
        for (Task task : TASKS) {
            out.append(task.label).append("  ");
            if (round(task) == 0) out.append("待测");
            else out.append("第 ").append(round(task)).append(" 轮");
            out.append('\n');
        }
        out.append("仅核对本机触点。完成全部动作也不能排除偶发系统取消。")
           .append("\n离线回放可在 Mac 的「桌面手势」中手动载入横滑 TSV。实时手势另行统计。");
        if (files.isEmpty()) out.append("\n暂无可回放的全屏横滑。");
        else for (String name : traces().keySet()) out.append('\n').append(name);
        return out.append("\n").toString();
    }
}
