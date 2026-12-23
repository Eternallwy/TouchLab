package dev.leo.touchlab;

import android.app.Activity;
import android.os.Bundle;
import android.view.Gravity;
import android.widget.TextView;

/** Bounded wait between runs. Never wakes the display or requests unlock. */
public final class ProbeStandby extends Activity {
    @Override public void onCreate(Bundle state) {
        super.onCreate(state);
        TextView info=new TextView(this);
        info.setGravity(Gravity.CENTER);
        info.setBackgroundColor(0xff0a292b);
        info.setTextColor(0xffe2f6ec);
        info.setTextSize(18);
        info.setText("触界  ·  手势测试\n\n等待下一轮回放\n仅在测试窗口内保持亮屏\n\n轻触退出，最长等待 5 分钟");
        info.setKeepScreenOn(true);
        info.setOnClickListener(v->finish());
        info.postDelayed(this::finish,300_000);
        setContentView(info);
    }
}
