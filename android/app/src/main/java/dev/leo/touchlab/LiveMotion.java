package dev.leo.touchlab;

/** One connection, one recognizer. All calls on the UI thread. Sink only enqueues. */
final class LiveMotion {
    interface Sink { void motion(int phase, int axis, float progress); }
    static final int LIMIT_MS = 30000;
    private static final int MAX_INPUT_DELAY_MS = 300;
    final GestureEngine engine = new GestureEngine(false);
    final Contact contact = new Contact();
    private final Sink sink;
    private boolean open, closed;
    private float last;
    private int axis;
    int begun, completed, cancelled;
    private long changed, boundary, steady;
    private final Feedback preview = new Feedback(), actual = new Feedback();

    LiveMotion(Sink sink) { this.sink = sink; }

    // A recovered connection alone says nothing about a previously sent END.
    enum Outcome {
        NONE(""), UNKNOWN("操作结果未确认"), COMPLETED("上次三指已确认完成"), ABORTED("上次三指已中止");
        final String text;
        Outcome(String text) { this.text=text; }

        Outcome recovered(float progress) {
            if (progress==LiveClient.RESOLVED_END) return COMPLETED;
            if (progress==LiveClient.SEALED_END) return ABORTED;
            return this;
        }
    }

    // A recognizer can be reset while Android still owns a pressed stroke.
    // This state is only for notices. It never authorizes or replays input.
    static final class Contact {
        private boolean held, blocked;

        void down() { held=true; blocked=false; }
        void release() { held=blocked=false; }
        void interrupt() { blocked=held; }
        boolean held() { return held; }
        boolean needsLift() { return blocked; }

        String message(boolean waiting, boolean paused, Outcome outcome) {
            if (waiting) {
                String state=paused ? "高延迟，输入暂停" : "正在确认连接";
                if (outcome!=Outcome.NONE) state+="，"+outcome.text;
                return blocked ? state+"，请先抬手" : state;
            }
            if (outcome!=Outcome.NONE) return blocked ? outcome.text+"，请先抬手" : "连接已恢复，"+outcome.text;
            return blocked ? "请先抬手，再重新落指" : "连接已恢复";
        }
    }

    void event(GestureEngine.Action action, long time, long delivered, int id, int count, float cx, float cy,
               float width, float height) {
        if (closed) return;
        // MotionEvent and the foreground dispatch clock use Android uptime. A
        // delayed UP after a UI stall must never complete a now-stale gesture.
        if (delivered - time > MAX_INPUT_DELAY_MS) {
            interrupt(delivered,"触摸事件延迟，请重新落指");
            return;
        }
        if (action == GestureEngine.Action.DOWN && engine.active()) interrupt(time,"新一轮落指");
        if (expired(delivered)) return;
        if (!Float.isFinite(cx) || !Float.isFinite(cy) || width <= 0 || height <= 0) {
            interrupt(time,"触点不可用");
            return;
        }
        engine.event(action,time,id,count,cx,cy,width,height);
        if (!engine.active()) {
            finish(engine.phase == GestureEngine.Phase.ENDED);
            return;
        }
        if (engine.axis == GestureEngine.Axis.NONE) return;
        // The axis may first be resolved by the three-contact frame of POINTER_UP.
        // Remaining fingers cannot steer or finish the gesture after this frame.
        if (!open) {
            axis = engine.axis == GestureEngine.Axis.HORIZONTAL ? LiveClient.HORIZONTAL : LiveClient.VERTICAL;
            open = true;
            begun++;
            last = 0;
            sink.motion(LiveClient.BEGIN,axis,0);
        }
        if (engine.progress != last) {
            last = engine.progress;
            changed++;
            sink.motion(LiveClient.UPDATE,axis,last);
        } else if (count==GestureEngine.SWIPE_FINGERS) {
            // Count the first lift sample, never the frozen two/one-finger tail.
            if (last==0 || Math.abs(last)==1) boundary++;
            else steady++;
        }
    }

    boolean expired(long time) {
        if (!engine.active() || time - engine.started < LIMIT_MS) return false;
        interrupt(time,"手势超过 30 秒");
        return true;
    }

    private void finish(boolean commit) {
        if (!open) return;
        open = false;
        if (commit) completed++; else cancelled++;
        sink.motion(commit ? LiveClient.END : LiveClient.CANCEL,axis,last);
    }

    void interrupt(long time, String reason) {
        engine.interrupt(time,reason);
        finish(false);
    }

    void close(long time, String reason) {
        closed = true;
        interrupt(time,reason);
    }

    void reply(boolean live, String info, int rtt) {
        if (!closed) (live ? actual : preview).record(info,rtt);
    }

    String report() {
        return "\n最近一次实时连接 · 平板发起 " + begun + " 次，提交 " + completed
                + " 次，取消 " + cancelled + " 次。\n"
                + "三指采样 · 进度变化 "+changed+" 次，边界未变 "+boundary+" 次，区间未变 "+steady+" 次。\n"
                + preview.summary("预演") + actual.summary("实测")
                + "往返只计手势进度包发出至 Mac 回执，不含空闲心跳与结束包。回执不代表屏幕已显示。\n";
    }

    // Bounded storage even on a long connection. Keep integer-ms samples so the
    // distribution can be read without retaining a sequence of movement events.
    private static final class Feedback {
        final int[] histogram = new int[1001];
        int samples, end, cancel, abort;
        void record(String info, int rtt) {
            if (LiveClient.ACTIVE_ACK.equals(info) && rtt >= 0 && rtt < histogram.length) {
                histogram[rtt]++;
                samples++;
            } else if (LiveClient.COMPLETED.equals(info)) end++;
            else if (LiveClient.RETRACTED.equals(info)) cancel++;
            else if (LiveClient.ABORTED.equals(info)) abort++;
        }
        private int percentile(int p) {
            long left = (samples * (long)p + 99) / 100;
            for (int i = 0; i < histogram.length; i++) if ((left -= histogram[i]) <= 0) return i;
            throw new IllegalStateException();
        }
        String summary(String mode) {
            String stats = samples == 0 ? "尚无进度回执" :
                    "进度回执 " + samples + " 次，往返中位数 " + percentile(50) + " ms，P95 "
                            + percentile(95) + " ms，最长 " + percentile(100) + " ms";
            return mode + " · " + stats + "。Mac 回复完成 " + end
                    + " 次，取消 " + cancel + " 次，中止 " + abort + " 次。\n";
        }
    }
}
