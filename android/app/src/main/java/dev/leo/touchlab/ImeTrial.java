package dev.leo.touchlab;

import java.util.Locale;
import java.util.Objects;

/** Compare manual keyboard labels against simultaneous subtype observations.
 * Only adjacent, opposite labels from a single unedited session are comparable.
 * Subtypes are opaque equality tokens. Never stringify one or inspect its extras.
 */
final class ImeTrial {
    enum Signal {
        ZH("中文"), EN("英文"), EMPTY("无"), UNLABELED("未标注"), OTHER("其他"), FAILED("不可读");
        final String name;
        Signal(String name) { this.name = name; }

        static Signal locale(String locale) {
            if (locale == null || locale.isEmpty()) return UNLABELED;
            String tag = locale.replace('_', '-').toLowerCase(Locale.ROOT);
            if (tag.equals("zh") || tag.startsWith("zh-")) return ZH;
            if (tag.equals("en") || tag.startsWith("en-")) return EN;
            return OTHER;
        }
        boolean known() { return this == ZH || this == EN; }
    }

    private Signal shown, observed;
    private Object subtype;
    private boolean edited, halfway;
    private int marks, repeated, afterEdit, rejected, changedWhileSame;
    private int comparisons, matched, rounds, missing, unchanged, unclassified, conflicting;
    private String hint = "不打字，按键盘当前显示的中或英标记起点";

    boolean active() { return shown != null; }

    void interrupt(String reason) {
        if (shown == null) return;
        shown = observed = null;
        subtype = null;
        halfway = edited = false;
        hint = reason + "，请重新标记起点";
    }

    String reject(String reason) {
        rejected++;
        interrupt(reason);
        hint = reason;
        return "未计入 · " + reason;
    }

    // Composition and key callbacks are evidence of activity, never of language.
    boolean edit() {
        if (shown == null || edited) return false;
        edited = true;
        hint = "已收到编辑事件，下次标记重新起算";
        return true;
    }

    String mark(boolean chinese, Signal current, Object token) {
        Signal actual = chinese ? Signal.ZH : Signal.EN;
        marks++;
        String result;
        if (shown == null) {
            result = "记录起点";
        } else if (edited) {
            afterEdit++;
            halfway = false;
            result = "期间有编辑事件，重新起算";
        } else if (actual == shown) {
            repeated++;
            if (observed != current || !Objects.equals(token, subtype)) {
                changedWhileSame++;
                halfway = false;
                result = "同一标记下子类型变化，重新起算";
            } else result = "重复标记，不计次数";
        } else {
            comparisons++;
            boolean pair = false;
            if (token == null || subtype == null) {
                missing++;
                result = "缺少子类型";
            } else if (current == observed && Objects.equals(token, subtype)) {
                unchanged++;
                result = "子类型未变";
            } else if ((current.known() && current != actual) || (observed.known() && observed != shown)) {
                conflicting++;
                result = "语言与标记矛盾";
            } else if (!current.known() || !observed.known()) {
                unclassified++;
                result = "子类型已变，缺少中英标签";
            } else {
                matched++;
                pair = true;
                if (halfway) rounds++;
                result = halfway ? "中英往返吻合" : "单向吻合";
            }
            halfway = pair && !halfway;
        }
        shown = actual;
        observed = current;
        subtype = token;
        edited = false;
        hint = result + (halfway ? "，请切回再标记" : rounds == 0 ? "，请切换后再标记" : "");
        return "键盘" + actual.name + " · 子类型" + current.name + " · " + result;
    }

    String summary() {
        String verdict;
        if (conflicting + changedWhileSame > 0) verdict = "信号有矛盾";
        else if (comparisons > matched && matched > 0) verdict = "匹配不稳定";
        else if (unclassified > 0) verdict = "缺中英标签";
        else if (unchanged > 0) verdict = "未见切换信号";
        else if (missing > 0) verdict = "缺少子类型";
        else if (rounds > 0) verdict = "往返吻合 " + rounds + " 轮";
        else verdict = "待验证往返";
        return "中英对照 " + comparisons + " 次 · " + verdict + "\n" + hint;
    }

    String report() {
        return summary() + "\n标记 " + marks + " 次，重复 " + repeated + " 次，编辑后重新起算 " + afterEdit
                + " 次，未计入标记 " + rejected + " 次。同一显示下子类型变化 " + changedWhileSame
                + " 次。\n中英切换对照 " + comparisons + " 次，匹配 " + matched + " 次，子类型未变 " + unchanged
                + " 次，缺少子类型 " + missing + " 次，缺中英标签 " + unclassified + " 次，语言矛盾 " + conflicting
                + " 次。连续往返吻合 " + rounds + " 轮。\n仅对照手动标记当时的系统读数，未测切换延迟或 Mac 同步。";
    }
}
