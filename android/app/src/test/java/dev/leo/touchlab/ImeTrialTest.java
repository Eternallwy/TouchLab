package dev.leo.touchlab;

import static dev.leo.touchlab.ImeTrial.Signal.*;

/** JVM-only. No connection to an IME or any physical device. */
public final class ImeTrialTest {
    private static void check(boolean ok) {
        if (!ok) throw new AssertionError();
    }

    private static void expect(ImeTrial t, String... parts) {
        String report = t.report();
        for (String s : parts) {
            if (!report.contains(s)) throw new AssertionError("Expected " + s + " in " + report);
        }
    }

    public static void main(String[] args) {
        check(locale("ZH_CN") == ZH && locale("zh-Hans-CN") == ZH);
        check(locale("en") == EN && locale("en-US") == EN);
        check(locale("english") == OTHER && locale("") == UNLABELED);
        ImeTrial t = new ImeTrial();
        check(!t.edit());
        t.mark(true,ZH,"opaque-zh");
        t.mark(true,ZH,new String("opaque-zh"));
        expect(t,"中英切换对照 0 次","重复 1 次");
        t.mark(false,EN,"opaque-en");
        expect(t,"单向吻合","连续往返吻合 0 轮");
        t.mark(true,ZH,"opaque-zh");
        expect(t,"匹配 2 次","连续往返吻合 1 轮");
        check(!t.report().contains("opaque"));
        t.mark(false,ZH,"opaque-zh");
        expect(t,"子类型未变 1 次","匹配不稳定");

        t = new ImeTrial();
        t.mark(false,EN,1);
        t.mark(true,ZH,2);
        t.mark(false,EN,1);
        expect(t,"中英切换对照 2 次","连续往返吻合 1 轮");
        t = new ImeTrial();
        t.mark(true,ZH,1);
        t.mark(false,ZH,1);
        t.mark(true,ZH,1);
        expect(t,"未见切换信号","子类型未变 2 次","匹配 0 次");
        t = new ImeTrial();
        t.mark(false,EMPTY,null);
        t.mark(true,EMPTY,null);
        t.mark(false,EN,2);
        expect(t,"缺少子类型 2 次","匹配 0 次");
        t = new ImeTrial();
        t.mark(true,UNLABELED,1);
        t.mark(false,OTHER,2);
        expect(t,"子类型已变","缺中英标签 1 次","匹配 0 次");
        t = new ImeTrial();
        t.mark(true,EN,1);
        t.mark(false,ZH,2);
        expect(t,"信号有矛盾","语言矛盾 1 次","匹配 0 次");
        t = new ImeTrial();
        t.mark(true,ZH,1);
        t.mark(true,EN,2);
        expect(t,"信号有矛盾","同一显示下子类型变化 1 次","中英切换对照 0 次");

        t = new ImeTrial();
        t.mark(true,ZH,1);
        check(t.edit() && !t.edit());
        expect(t,"已收到编辑事件");
        t.mark(false,EN,2);
        t.mark(true,ZH,1);
        expect(t,"编辑后重新起算 1 次","中英切换对照 1 次","连续往返吻合 0 轮");
        t.interrupt("键盘已收起");
        check(!t.active());
        t.mark(false,EN,2);
        check(t.active());
        t.mark(true,ZH,1);
        expect(t,"匹配 2 次","连续往返吻合 0 轮");
        t.reject("其他键盘");
        t.mark(false,EN,2);
        expect(t,"未计入标记 1 次","中英切换对照 2 次","连续往返吻合 0 轮");
        t = new ImeTrial();
        t.mark(false,EN,1);
        t.mark(true,ZH,1);
        t.mark(false,EN,1);
        expect(t,"匹配 2 次","连续往返吻合 1 轮");
        System.out.println("PASS   中英双向标记、重复、子类型缺失、矛盾、编辑事件、切换键盘与中断");
    }
}
