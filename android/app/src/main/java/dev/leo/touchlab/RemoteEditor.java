package dev.leo.touchlab;

import android.annotation.TargetApi;
import android.content.Context;
import android.graphics.Color;
import android.os.Build;
import android.os.SystemClock;
import android.text.Editable;
import android.text.InputType;
import android.view.KeyEvent;
import android.view.inputmethod.BaseInputConnection;
import android.view.inputmethod.EditorInfo;
import android.view.inputmethod.InputConnection;
import android.view.inputmethod.InputConnectionWrapper;
import android.view.inputmethod.InputMethodManager;
import android.view.inputmethod.TextAttribute;
import android.widget.EditText;
import java.util.function.BooleanSupplier;

/** Ephemeral editor for one verified target. There is no remote document copy. */
final class RemoteEditor extends EditText {
    private final ImeCommit commit;
    private final ImeCommit.Sink sink;
    private final boolean retainContext;
    private boolean attached = true;
    private ImeCommit.ShowRetry showRetry;
    private int connection;
    private final Runnable forgetEcho = () -> commitForget();
    private void commitForget() { commit.forget(); }

    RemoteEditor(Context context,boolean multiline,ImeCommit.Sink sink) {
        this(context,multiline,false,sink);
    }

    RemoteEditor(Context context,boolean multiline,boolean retainContext,ImeCommit.Sink sink) {
        super(context);
        this.sink = sink;
        this.retainContext = retainContext;
        commit = new ImeCommit(multiline,sink);
        setSaveEnabled(false);
        setImportantForAutofill(IMPORTANT_FOR_AUTOFILL_NO_EXCLUDE_DESCENDANTS);
        if (Build.VERSION.SDK_INT >= 29)
            setImportantForContentCapture(IMPORTANT_FOR_CONTENT_CAPTURE_NO_EXCLUDE_DESCENDANTS);
        setInputType(InputType.TYPE_CLASS_TEXT | (multiline ? InputType.TYPE_TEXT_FLAG_MULTI_LINE : 0));
        setImeOptions(EditorInfo.IME_FLAG_NO_EXTRACT_UI | EditorInfo.IME_FLAG_NO_FULLSCREEN
                | EditorInfo.IME_FLAG_NO_PERSONALIZED_LEARNING
                | (multiline ? EditorInfo.IME_ACTION_NONE : EditorInfo.IME_ACTION_DONE));
        setMaxLines(1);
        setLongClickable(false);
        setBackgroundColor(Color.TRANSPARENT);
        setTextColor(PadStyle.INK);
        setHint("使用平板输入法");
        setHintTextColor(PadStyle.MUTED);
        setTextSize(16);
        setFocusableInTouchMode(true);
        if (retainContext) {
            setCursorVisible(false);
            setTextColor(Color.TRANSPARENT);
            setImportantForAccessibility(IMPORTANT_FOR_ACCESSIBILITY_NO);
        }
        setContentDescription("向 Mac 输入");
        setOnFocusChangeListener((v,focused) -> { if (!focused) cancelShowRetry(); });
    }

    private boolean canShow(BooleanSupplier current) {
        return attached && hasFocus() && hasWindowFocus() && isAttachedToWindow()
                && isShown() && current.getAsBoolean();
    }

    void show(BooleanSupplier current) {
        showRetry = new ImeCommit.ShowRetry(SystemClock.elapsedRealtime());
        requestFocus();
        post(() -> {
            if (canShow(current))
                getContext().getSystemService(InputMethodManager.class).showSoftInput(this,0);
        });
        postDelayed(() -> {
            if (showRetry.take(SystemClock.elapsedRealtime(),canShow(current)))
                getContext().getSystemService(InputMethodManager.class).showSoftInput(this,0);
        },ImeCommit.ShowRetry.DELAY_MS);
    }

    void cancelShowRetry() {
        if (showRetry != null) showRetry.cancel();
    }

    @Override protected void onDetachedFromWindow() {
        cancelShowRetry();
        super.onDetachedFromWindow();
    }

    void revoke() {
        if (!attached) return;
        attached = false;
        cancelShowRetry();
        ++connection;
        commit.revoke();
        removeCallbacks(forgetEcho);
        getText().clear();
        getContext().getSystemService(InputMethodManager.class).hideSoftInputFromWindow(getWindowToken(),0);
        clearFocus();
    }

    private void flush() {
        if (!attached || !commit.available()) return;
        Editable text = getText();
        if (BaseInputConnection.getComposingSpanStart(text) >= 0) return;
        String value = text.toString();
        long now = SystemClock.uptimeMillis();
        String keep = "";
        if (retainContext) keep = commit.update(value,now);
        else if (!value.isEmpty()) commit.commit(value,now);
        if (!attached) return;
        if (!value.equals(keep)) {
            text.delete(0,value.length()-keep.length());
            setSelection(keep.length());
            getContext().getSystemService(InputMethodManager.class).updateSelection(this,keep.length(),keep.length(),-1,-1);
        }
        removeCallbacks(forgetEcho);
        postDelayed(forgetEcho,41);
    }

    private boolean composing() {
        return BaseInputConnection.getComposingSpanStart(getText()) >= 0;
    }

    void shortcut(ImeCommit.Shortcut key) {
        if (!attached || !hasWindowFocus()) return;
        // A delayed finishComposingText must not commit into a new selection
        // or field after Tab, Escape, a cursor move or a Mac shortcut.
        ++connection;
        BaseInputConnection.removeComposingSpans(getText());
        getText().clear();
        commit.shortcut(key);
        if (attached) {
            requestFocus();
            getContext().getSystemService(InputMethodManager.class).restartInput(this);
        }
    }

    @Override public boolean onTextContextMenuItem(int id) { return false; }
    @Override public boolean onKeyPreIme(int keyCode, KeyEvent event) {
        if (keyCode == KeyEvent.KEYCODE_BACK) cancelShowRetry();
        if (attached && keyCode == KeyEvent.KEYCODE_BACK && event.getAction() == KeyEvent.ACTION_UP) {
            sink.dismiss();
            return true;
        }
        return super.onKeyPreIme(keyCode,event);
    }

    // Hardware keys are handled by this editor only while focused. The remote
    // peer never sees local system shortcuts, keyboard suggestions or rich data.
    @Override public boolean onKeyDown(int code,KeyEvent event) {
        if (!attached || !hasFocus()) return super.onKeyDown(code,event);
        boolean modified = event.isCtrlPressed() || event.isAltPressed() || event.isMetaPressed();
        if (retainContext && modified) return false;
        if (!modified && !composing()) {
            long now = SystemClock.uptimeMillis();
            if (code == KeyEvent.KEYCODE_DEL) {
                if (getText().length() == 0) commit.backspace(now,false);
                else deleteLast();
                return true;
            }
            if (code == KeyEvent.KEYCODE_ENTER || code == KeyEvent.KEYCODE_NUMPAD_ENTER) {
                enter(now,false);
                return true;
            }
            int cp = event.getUnicodeChar();
            if (cp > 0 && Character.isValidCodePoint(cp)) {
                getText().append(new String(Character.toChars(cp)));
                setSelection(length());
                flush();
                return true;
            }
        }
        boolean result = super.onKeyDown(code,event);
        flush();
        return result;
    }

    private void deleteLast() {
        Editable local = getText();
        local.delete(ImeCommit.lastCluster(local),local.length());
        setSelection(local.length());
        flush();
    }

    private void enter(long now,boolean softKey) {
        if (softKey && commit.suppress(10,now)) return;
        if (retainContext) {
            commit.clearContext();
            getText().clear();
            getContext().getSystemService(InputMethodManager.class).updateSelection(this,0,0,-1,-1);
        }
        commit.enter(now,softKey);
    }

    @Override public InputConnection onCreateInputConnection(EditorInfo attrs) {
        if (!attached) return null;
        InputConnection base = super.onCreateInputConnection(attrs);
        if (base == null) return null;
        int serial = ++connection;
        if (Build.VERSION.SDK_INT >= 34) return new Modern34(base,serial);
        if (Build.VERSION.SDK_INT >= 33) return new Modern33(base,serial);
        return new Bound(base,serial);
    }

    private class Bound extends InputConnectionWrapper {
        private final int serial;
        Bound(InputConnection base,int serial) { super(base,false); this.serial = serial; }
        boolean current() { return attached && connection == serial && hasFocus() && hasWindowFocus(); }
        @Override public boolean beginBatchEdit() {
            if (!current()) return false;
            boolean started = super.beginBatchEdit();
            if (started) commit.begin();
            return started;
        }
        @Override public boolean endBatchEdit() {
            if (!current()) return false;
            boolean result = super.endBatchEdit();
            commit.end();
            flush();
            return result;
        }
        @Override public boolean setComposingText(CharSequence text,int pos) {
            return current() && text != null && super.setComposingText(text,pos);
        }
        @Override public boolean setComposingRegion(int a,int b) {
            return current() && super.setComposingRegion(a,b);
        }
        @Override public boolean finishComposingText() {
            if (!current()) return false;
            boolean result = super.finishComposingText();
            flush();
            return result;
        }
        @Override public boolean commitText(CharSequence text,int pos) {
            if (!current() || text == null) return false;
            boolean result = super.commitText(text,pos);
            flush();
            return result;
        }

        @Override public boolean deleteSurroundingText(int before,int after) {
            return delete(before,after,false);
        }
        @Override public boolean deleteSurroundingTextInCodePoints(int before,int after) {
            return delete(before,after,true);
        }
        private boolean delete(int before,int after,boolean points) {
            if (!current() || before < 0 || after < 0) return false;
            Editable local = getText();
            boolean one = before == 1 && after == 0;
            if (composing()) {
                // Android's surrounding-text deletion normally skips the
                // composing span. Never let it reach a previous Mac word.
                if (!one) return false;
                int start = BaseInputConnection.getComposingSpanStart(local);
                int end = BaseInputConnection.getComposingSpanEnd(local);
                if (end <= start) return true;
                String word = local.subSequence(start,end).toString();
                return super.setComposingText(word.substring(0,ImeCommit.lastCluster(word)),1);
            }
            if (local.length() == 0) {
                if (one) {
                    commit.backspace(SystemClock.uptimeMillis(),false);
                    return true;
                }
                return before == 0 && after == 0;
            }
            if (one && getSelectionStart() == local.length() && getSelectionEnd() == local.length()) {
                deleteLast();
                return true;
            }
            boolean result = points ? super.deleteSurroundingTextInCodePoints(before,after)
                    : super.deleteSurroundingText(before,after);
            if (result) flush();
            return result;
        }

        @Override public boolean performEditorAction(int action) {
            if (!current()) return false;
            if (composing()) return finishComposingText();
            if (action == EditorInfo.IME_ACTION_NONE || action == EditorInfo.IME_ACTION_UNSPECIFIED)
                enter(SystemClock.uptimeMillis(),true);
            else sink.dismiss();
            return true;
        }

        @Override public boolean sendKeyEvent(KeyEvent event) {
            if (!current()) return false;
            if (event.getAction() != KeyEvent.ACTION_DOWN) return true;
            if (event.isAltPressed() || event.isCtrlPressed() || event.isMetaPressed()) return false;
            long now = SystemClock.uptimeMillis();
            switch (event.getKeyCode()) {
                case KeyEvent.KEYCODE_DEL:
                    if (commit.suppress(8,now)) return true;
                    if (getText().length() > 0 || composing()) {
                        boolean result = delete(1,0,true);
                        commit.forget();
                        return result;
                    }
                    commit.backspace(now,true);
                    return true;
                case KeyEvent.KEYCODE_ENTER:
                case KeyEvent.KEYCODE_NUMPAD_ENTER:
                    if (composing()) return finishComposingText();
                    enter(now,true);
                    return true;
                default:
                    int cp = event.getUnicodeChar();
                    if (cp <= 0 || !Character.isValidCodePoint(cp)) return false;
                    return commit.suppress(cp,now) || commitText(new String(Character.toChars(cp)),1);
            }
        }
    }

    @TargetApi(33)
    private class Modern33 extends Bound {
        Modern33(InputConnection base,int serial) { super(base,serial); }
        @Override public boolean setComposingText(CharSequence text,int pos,TextAttribute attributes) {
            return setComposingText(text,pos);
        }
        @Override public boolean setComposingRegion(int a,int b,TextAttribute attrs) {
            return setComposingRegion(a,b);
        }
        @Override public boolean commitText(CharSequence text,int pos,TextAttribute attrs) {
            return commitText(text,pos);
        }
    }

    @TargetApi(34)
    private final class Modern34 extends Modern33 {
        Modern34(InputConnection base,int serial) { super(base,serial); }
        @Override public boolean replaceText(int start,int end,CharSequence text,int pos,TextAttribute attrs) {
            if (!current() || start < 0 || end < start || end > getText().length() || text == null)
                return false;
            boolean result = super.replaceText(start,end,text,pos,attrs);
            flush();
            return result;
        }
    }
}
