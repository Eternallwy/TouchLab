package dev.leo.touchlab;

import android.annotation.TargetApi;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.content.BroadcastReceiver;
import android.graphics.Color;
import android.os.Build;
import android.os.SystemClock;
import android.provider.Settings;
import android.text.InputType;
import android.view.KeyEvent;
import android.view.View;
import android.view.WindowInsets;
import android.view.inputmethod.*;
import android.widget.EditText;
import java.util.ArrayDeque;
import java.util.LinkedHashMap;
import java.util.Map;

/** Never copies IME text, composition, key names, private commands or extras into a log. */
final class ImeProbe {
    static final String BAIDU = "com.baidu.input_mi";
    private final Context context;
    private final Runnable redraw;
    private final Map<String,Integer> counts = new LinkedHashMap<>();
    private final ArrayDeque<String> trail = new ArrayDeque<>();
    private final InputMethodManager ime;
    private long start = SystemClock.uptimeMillis();
    private int sequence, transitions;
    private InputMethodSubtype previous;
    private boolean listening, sampled, baidu;
    private String keyboard = "待测";
    private ImeTrial.Signal language;
    private ImeTrial trial = new ImeTrial();

    ImeProbe(Context c, Runnable redraw) {
        context = c;
        ime = c.getSystemService(InputMethodManager.class);
        this.redraw = redraw;
    }

    private final BroadcastReceiver receiver = new BroadcastReceiver() {
        @Override public void onReceive(Context c, Intent i) {
            if (Intent.ACTION_INPUT_METHOD_CHANGED.equals(i.getAction())) {
                trial.interrupt("系统输入法变化");
                event("系统输入法变更通知");
                sample();
            }
        }
    };

    private final Runnable poll = new Runnable() {
        @Override public void run() {
            if (!listening) return;
            sample();
            if (trial.active() && !editing()) {
                trial.interrupt("键盘已收起或失焦");
                event("键盘已收起或失焦");
            }
            editor.postDelayed(this, 150);
        }
    };
    private ProbeEditor editor;

    EditText createEditor() {
        editor = new ProbeEditor(context);
        return editor;
    }

    void resume() {
        if (listening || editor == null) return;
        listening = true;
        IntentFilter filter = new IntentFilter(Intent.ACTION_INPUT_METHOD_CHANGED);
        if (Build.VERSION.SDK_INT >= 33) context.registerReceiver(receiver, filter, Context.RECEIVER_NOT_EXPORTED);
        else context.registerReceiver(receiver, filter);
        sampled = false;
        poll.run();
    }
    void stop() {
        trial.interrupt("已离开输入框");
        if (listening) context.unregisterReceiver(receiver);
        listening = false;
        if (editor != null) {
            editor.removeCallbacks(poll);
            editor.getText().clear();
        }
    }

    void reset() {
        start = SystemClock.uptimeMillis();
        sequence = transitions = 0;
        sampled = false;
        previous = null;
        trial = new ImeTrial();
        counts.clear();
        trail.clear();
        if (editor != null) {
            editor.getText().clear();
            if (editor.hasFocus()) ime.restartInput(editor);
        }
        sample();
    }

    private void sample() {
        try {
            String id;
            if (Build.VERSION.SDK_INT >= 34) {
                InputMethodInfo info = ime.getCurrentInputMethodInfo();
                id = info == null ? null : info.getId();
            } else {
                id = null;
            }
            if (id == null) id = Settings.Secure.getString(context.getContentResolver(), Settings.Secure.DEFAULT_INPUT_METHOD);
            baidu = id != null && id.startsWith(BAIDU + "/");
            String name = id == null ? "未知键盘" : baidu ? "百度输入法小米版" : "其他键盘";
            InputMethodSubtype type = ime.getCurrentInputMethodSubtype();
            String locale = type == null ? "" : type.getLanguageTag();
            if (type != null && (locale == null || locale.isEmpty())) locale = type.getLocale();
            ImeTrial.Signal current = type == null ? ImeTrial.Signal.EMPTY : ImeTrial.Signal.locale(locale);
            boolean change = sampled && (!java.util.Objects.equals(previous, type) || language != current);
            if (!sampled || change || !keyboard.equals(name)) {
                if (sampled && !keyboard.equals(name)) trial.interrupt("键盘已改变");
                language = current;
                keyboard = name;
                previous = type;
                sampled = true;
                if (change) transitions++;
                event((change ? "子类型变化 · " : "子类型采样 · ") + language.name);
            }
        } catch (RuntimeException ignored) {
            // Never reuse the last good reading when a fresh query failed.
            sampled = baidu = false;
            previous = null;
            keyboard = "未知键盘";
            trial.interrupt("子类型不可读");
            if (language != ImeTrial.Signal.FAILED) {
                language = ImeTrial.Signal.FAILED;
                event("子类型不可读");
            }
        }
    }

    private boolean editing() {
        if (editor == null || !editor.hasFocus() || !editor.hasWindowFocus()) return false;
        if (Build.VERSION.SDK_INT < 30) return ime.isActive(editor);
        WindowInsets insets = editor.getRootWindowInsets();
        return insets != null && insets.isVisible(WindowInsets.Type.ime());
    }

    void markLanguage(boolean chinese) {
        if (!listening) return;
        sample(); // The most recent poll may predate the actual switch.
        String detail;
        if (!editing()) detail = trial.reject("请点输入框打开键盘");
        else if (!sampled) detail = trial.reject("系统子类型不可读");
        else if (!baidu) detail = trial.reject("请确认使用百度输入法小米版");
        else detail = trial.mark(chinese, language, previous);
        event("中英标记", "中英标记 · " + detail);
    }

    String trialSummary() { return trial.summary(); }

    private void inputEvent(String type) {
        if (listening) trial.edit();
        event(type);
    }
    // A keyboard can reset an empty composition while switching modes. Log
    // that callback, but let actual buffer changes invalidate the comparison.
    private void textEvent(CharSequence value, String type) {
        if (value == null || value.length() == 0) event(type);
        else inputEvent(type);
    }

    private void event(String type) {
        event(type, type);
    }
    private void event(String type, String detail) {
        if (!listening) return;
        counts.put(type, counts.getOrDefault(type,0)+1);
        if (trail.size() >= 160) trail.removeFirst();
        trail.addLast("#" + (++sequence) + "  +" + (SystemClock.uptimeMillis()-start) + " ms    " + detail);
        redraw.run();
    }

    String summary() {
        return keyboard + "    子类型 " + (language == null ? "待测" : language.name) + "    变化 " + transitions + " 次";
    }
    String recent(int limit) {
        StringBuilder s = new StringBuilder();
        java.util.Iterator<String> items = trail.descendingIterator();
        while (items.hasNext() && limit-- > 0) {
            if (s.length() != 0) s.append('\n');
            s.append(items.next());
        }
        return s.length() == 0 ? "尚无事件" : s.toString();
    }
    String totals() {
        StringBuilder s = new StringBuilder();
        for (Map.Entry<String,Integer> e : counts.entrySet()) {
            if (s.length() > 0) s.append("     ");
            s.append(e.getKey()).append(" × ").append(e.getValue());
        }
        return s.toString();
    }
    String report() {
        StringBuilder s = new StringBuilder(summary()).append('\n').append(totals()).append('\n').append(trial.report())
                .append("\n每 150 ms 读取系统子类型，无法据此直接确认键盘内的中英状态。\n最近 160 次事件，按发生顺序排列。\n");
        for (String item : trail) s.append(item).append('\n');
        return s.toString();
    }

    private static String kind(CharSequence text) {
        if (text == null || text.length()==0) return "空提交";
        for (int i=0; i<text.length(); i++) {
            char ch = text.charAt(i);
            if (ch=='\n' || ch=='\r') return text.length()==1 ? "提交换行" : "提交含换行";
        }
        return "提交文字";
    }

    // Real editable buffer so IMEs can do candidate selection. Keep it transient,
    // invisible, outside autofill, and excluded from hierarchy state restoration.
    private final class ProbeEditor extends EditText {
        ProbeEditor(Context c) {
            super(c);
            setSaveEnabled(false);
            setImportantForAutofill(View.IMPORTANT_FOR_AUTOFILL_NO_EXCLUDE_DESCENDANTS);
            if (Build.VERSION.SDK_INT >= 29) setImportantForContentCapture(View.IMPORTANT_FOR_CONTENT_CAPTURE_NO_EXCLUDE_DESCENDANTS);
            setInputType(InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_FLAG_MULTI_LINE);
            setImeOptions(EditorInfo.IME_FLAG_NO_EXTRACT_UI | EditorInfo.IME_FLAG_NO_PERSONALIZED_LEARNING
                    | EditorInfo.IME_FLAG_NO_FULLSCREEN | EditorInfo.IME_ACTION_NONE);
            setMaxLines(1);
            setCursorVisible(false);
            setLongClickable(false);
            setTextColor(Color.TRANSPARENT);
            setHighlightColor(Color.TRANSPARENT);
            setFocusableInTouchMode(true);
            setContentDescription("点此唤起测试键盘。仅使用测试词，内容不显示。");
        }
        @Override protected void onTextChanged(CharSequence text, int start, int before, int after) {
            super.onTextChanged(text,start,before,after);
            // Also exclude paste and hardware edits that bypass the IME wrapper.
            if (listening && editor == this && trial.edit()) event("输入框内容变化");
        }
        @Override protected void onDraw(android.graphics.Canvas c) {
            // Do not render composing spans; IMEs may override the text color.
            android.graphics.Paint p = getPaint();
            p.setColor(0xFF075F58);
            c.drawText(hasFocus() ? "测试输入框已就绪 · 正文隐藏" : "点这里唤起屏幕键盘",getPaddingLeft(),
                    getHeight() / 2f - (p.ascent()+p.descent())/2,p);
        }
        @Override public InputConnection onCreateInputConnection(EditorInfo outAttrs) {
            InputConnection base = super.onCreateInputConnection(outAttrs);
            if (base == null) return null;
            if (Build.VERSION.SDK_INT >= 34) return new Modern34(base);
            if (Build.VERSION.SDK_INT >= 33) return new Modern33(base);
            return new Capture(base);
        }
    }

    private class Capture extends InputConnectionWrapper {
        Capture(InputConnection base) { super(base, false); }
        @Override public boolean setComposingText(CharSequence s, int pos) {
            textEvent(s,"更新组词");
            return super.setComposingText(s, pos);
        }
        @Override public boolean setComposingRegion(int start, int end) {
            inputEvent("标记组词区");
            return super.setComposingRegion(start, end);
        }
        @Override public boolean finishComposingText() {
            event("结束组词");
            return super.finishComposingText();
        }
        @Override public boolean commitText(CharSequence text,int pos) {
            textEvent(text,kind(text));
            return super.commitText(text,pos);
        }
        @Override public boolean deleteSurroundingText(int before, int after) {
            inputEvent("删除");
            return super.deleteSurroundingText(before, after);
        }
        @Override public boolean deleteSurroundingTextInCodePoints(int before, int after) {
            inputEvent("按码点删除");
            return super.deleteSurroundingTextInCodePoints(before,after);
        }
        @Override public boolean sendKeyEvent(KeyEvent e) {
            if (e.getKeyCode() == KeyEvent.KEYCODE_LANGUAGE_SWITCH) {
                event("语言切换请求");
                return super.sendKeyEvent(e);
            }
            boolean enter = e.getKeyCode() == KeyEvent.KEYCODE_ENTER || e.getKeyCode() == KeyEvent.KEYCODE_NUMPAD_ENTER;
            inputEvent((enter ? "回车" : "其他按键") + (e.getAction() == KeyEvent.ACTION_UP ? "抬起" :
                    e.getAction() == KeyEvent.ACTION_DOWN ? "按下" : "重复"));
            return super.sendKeyEvent(e);
        }
        @Override public boolean performEditorAction(int a) {
            inputEvent(a == EditorInfo.IME_ACTION_SEND ? "编辑动作 · 发送" :
                    a == EditorInfo.IME_ACTION_DONE ? "编辑动作 · 完成" : "其他编辑动作");
            return super.performEditorAction(a);
        }
    }
    @TargetApi(33)
    private class Modern33 extends Capture {
        Modern33(InputConnection base) { super(base); }
        @Override public boolean commitText(CharSequence s, int pos, TextAttribute attrs) {
            textEvent(s,kind(s));
            return super.commitText(s,pos,attrs);
        }
        @Override public boolean setComposingText(CharSequence s,int pos,TextAttribute attrs) {
            textEvent(s,"更新组词");
            return super.setComposingText(s,pos,attrs);
        }
        @Override public boolean setComposingRegion(int start,int end,TextAttribute attrs) {
            inputEvent("标记组词区");
            return super.setComposingRegion(start,end,attrs);
        }
    }
    @TargetApi(34)
    private final class Modern34 extends Modern33 {
        Modern34(InputConnection base) { super(base); }
        @Override public boolean replaceText(int start,int end,CharSequence s,int pos,TextAttribute attrs) {
            inputEvent("替换 · " + kind(s));
            return super.replaceText(start,end,s,pos,attrs);
        }
    }
}
