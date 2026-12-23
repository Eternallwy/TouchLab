package dev.leo.touchlab;

import java.util.ArrayList;
import static dev.leo.touchlab.GestureEngine.Action;

/** Physical pixels on an offset, letterboxed desktop. No Android or network calls. */
public final class DirectTouchTest {
    private final ArrayList<Integer> kinds=new ArrayList<>(), phases=new ArrayList<>();
    private final ArrayList<float[]> points=new ArrayList<>();
    private boolean actual;
    private final DirectTouch touch=new DirectTouch((kind,phase,epoch,live,x,y,u,v) -> {
        assert epoch==17 && live==actual;
        kinds.add(kind);
        phases.add(phase);
        points.add(new float[]{x,y,u,v});
    });

    private void down(float x,float y) {
        touch.down(0,0,7,x,y,100,50,1000,500,17,actual,8,500);
    }
    private void one(Action a,long t,float x,float y) {
        touch.event(a,t,t,1,7,x,y,-1,0,0);
    }
    private void two(Action a,long t,float x,float y,float r,float s) {
        // Pointer indices may change when fingers are added or lifted.
        touch.event(a,t,t,2,8,r,s,7,x,y);
    }
    private void take(int kind,int phase,float x,float y,float u,float v) {
        assert !kinds.isEmpty() && kinds.remove(0)==kind;
        assert phases.remove(0)==phase;
        float[] data=points.remove(0), expected={x,y,u,v};
        for (int i=0;i<4;i++) assert Math.abs(data[i]-expected[i])<.00001f : data[i];
    }
    private void empty() { assert kinds.isEmpty() : kinds; }

    private void tapAndMove() {
        down(600,300);
        one(Action.MOVE,30,604,300);
        empty();
        one(Action.UP,60,606,301);
        take(DirectTouch.TAP,DirectTouch.END,.5f,.5f,.5f,.5f);
        for (int[] bar : new int[][]{{99,200},{600,49},{1100,300},{400,550}}) {
            down(bar[0],bar[1]);
            one(Action.UP,10,600,300);
        }
        down(100,50);
        one(Action.UP,2,100,50);
        take(DirectTouch.TAP,DirectTouch.END,0,0,0,0);
        down(600,300);
        touch.historical(25,700,300);
        assert !touch.tick(500);
        one(Action.UP,40,600,300);
        down(600,300);
        touch.event(Action.UP,50,351,1,7,600,300,-1,0,0);
        down(600,300);
        one(Action.MOVE,20,Float.NaN,300);
        one(Action.UP,50,600,300);
        empty();

        actual=true;
        down(200,150);
        one(Action.MOVE,15,300,350);
        assert !touch.tick(500) && !touch.armed();
        one(Action.MOVE,700,700,250);
        one(Action.UP,720,700,250);
        take(DirectTouch.MOVE,DirectTouch.BEGIN,.1f,.2f,.2f,.6f);
        take(DirectTouch.MOVE,DirectTouch.UPDATE,.1f,.2f,.6f,.4f);
        take(DirectTouch.MOVE,DirectTouch.END,.1f,.2f,.6f,.4f);
        // Android delivered a batched move just after the delayed haptic.
        down(600,300);
        assert touch.tick(530);
        touch.historical(520,650,300);
        one(Action.MOVE,540,700,300);
        one(Action.UP,550,700,300);
        take(DirectTouch.MOVE,DirectTouch.BEGIN,.5f,.5f,.6f,.5f);
        take(DirectTouch.MOVE,DirectTouch.END,.5f,.5f,.6f,.5f);
        empty();
    }

    private void drag() {
        down(600,300);
        one(Action.MOVE,490,605,304);
        assert !touch.tick(499) && touch.tick(500) && touch.armed() && !touch.tick(501);
        one(Action.UP,600,602,300);
        down(600,300);
        one(Action.UP,500,600,300);
        empty();
        down(600,300);
        assert touch.tick(500);
        one(Action.MOVE,550,607,300);
        empty();
        one(Action.MOVE,600,650,300);
        one(Action.UP,650,700,400);
        take(DirectTouch.DRAG,DirectTouch.BEGIN,.5f,.5f,.55f,.5f);
        take(DirectTouch.DRAG,DirectTouch.END,.5f,.5f,.6f,.7f);

        for (int reason=0;reason<6;reason++) {
            down(600,300);
            assert touch.tick(500);
            one(Action.MOVE,510,650,300);
            switch (reason) {
                case 0: touch.cancel(); break; // Rotation, mode, epoch, decoder or focus change.
                case 1: one(Action.LOST,520,660,300); break;
                case 2: one(Action.CANCEL,520,660,300); break;
                case 3: touch.event(Action.ADD,520,520,3,7,660,300,8,900,300); break;
                case 4: one(Action.MOVE,520,Float.NaN,300); break;
                default: touch.event(Action.UP,520,1000,1,7,650,300,-1,0,0);
            }
            one(Action.UP,530,600,300);
            touch.cancel();
            take(DirectTouch.DRAG,DirectTouch.BEGIN,.5f,.5f,.55f,.5f);
            take(DirectTouch.DRAG,DirectTouch.CANCEL,.5f,.5f,.55f,.5f);
            empty();
        }
    }

    private void dragOwnership() {
        for (int finish=0; finish<7; finish++) {
            down(600,300);
            assert touch.tick(500);
            one(Action.MOVE,510,650,300);
            take(DirectTouch.DRAG,DirectTouch.BEGIN,.5f,.5f,.55f,.5f);
            assert touch.dragOwner()==7 && touch.blocksSwipe();
            // A second pointer can arrive at index 0 outside the picture.
            touch.event(Action.ADD,520,520,2,8,0,0,7,660,300,false,8);
            touch.event(Action.MOVE,530,530,2,8,0,0,7,700,350,false,-1);
            take(DirectTouch.DRAG,DirectTouch.UPDATE,.5f,.5f,.6f,.6f);
            assert touch.dragOwner()==7 && touch.blocksSwipe() : "extra contact stole the drag";
            if (finish<=1) {
                touch.event(finish==0?Action.REMOVE:Action.LOST,540,540,2,7,710,350,8,0,0,false,8);
                assert touch.dragOwner()==7;
                one(Action.MOVE,31000,800,300);
                one(Action.UP,32000,800,300);
                take(DirectTouch.DRAG,DirectTouch.UPDATE,.5f,.5f,.7f,.5f);
                take(DirectTouch.DRAG,DirectTouch.END,.5f,.5f,.7f,.5f);
            } else {
                if (finish==2) touch.event(Action.REMOVE,540,540,2,8,0,0,7,666,300,false,7);
                if (finish==3) touch.event(Action.LOST,540,540,2,7,666,300,8,0,0,false,7);
                if (finish==4) touch.event(Action.MOVE,540,540,1,8,850,300,-1,0,0);
                if (finish==5) touch.event(Action.CANCEL,540,540,2,7,666,300,8,0,0,false,8);
                if (finish==6) touch.event(Action.ADD,540,540,3,7,666,300,8,0,0,false,9);
                take(DirectTouch.DRAG,finish==2?DirectTouch.END:DirectTouch.CANCEL,.5f,.5f,.6f,.6f);
                touch.event(Action.UP,550,550,1,8,850,300,-1,0,0);
            }
            assert !touch.active() && touch.dragOwner()==-1 && !touch.blocksSwipe();
            empty();
        }
        assert touch.report().contains("拖动中额外触点 · 加入 7 次，离开 2 次");
    }

    private void pair() {
        down(500,300);
        two(Action.ADD,20,500,300,700,300);
        assert !touch.tick(110);
        two(Action.REMOVE,120,500,300,920,300);
        one(Action.UP,130,500,300);
        empty();

        down(500,300);
        two(Action.ADD,20,500,300,700,300);
        two(Action.MOVE,55,510,270,710,270);
        empty();
        assert !touch.blocksSwipe() : "two settling fingers prevent a swipe";
        assert !touch.tick(20+DirectTouch.SETTLE_MS);
        assert touch.blocksSwipe() : "active scroll must own the stroke";
        two(Action.MOVE,140,480,250,760,250);
        two(Action.REMOVE,150,400,200,800,200);
        one(Action.MOVE,160,650,200);
        one(Action.UP,170,650,200);
        take(DirectTouch.SCROLL,DirectTouch.BEGIN,.5f,.5f,.01f,-.06f);
        take(DirectTouch.SCROLL,DirectTouch.UPDATE,.5f,.5f,.02f,-.1f);
        take(DirectTouch.SCROLL,DirectTouch.END,.5f,.5f,.02f,-.1f);
        empty();

        down(500,300);
        two(Action.ADD,20,500,300,700,300);
        two(Action.MOVE,120,450,300,750,300);
        assert touch.blocksSwipe() : "active pinch must own the stroke";
        two(Action.MOVE,130,500,380,800,380); // Translation cannot change a locked pinch.
        two(Action.MOVE,140,595,300,605,300);
        two(Action.REMOVE,160,580,300,620,300);
        one(Action.UP,200,800,380);
        take(DirectTouch.PINCH,DirectTouch.BEGIN,.5f,.5f,1.5f,0);
        take(DirectTouch.PINCH,DirectTouch.UPDATE,.5f,.5f,.125f,0);
        take(DirectTouch.PINCH,DirectTouch.END,.5f,.5f,.125f,0);

        down(575,300);
        two(Action.ADD,15,575,300,625,300);
        two(Action.MOVE,45,200,300,1000,300);
        two(Action.REMOVE,49,200,300,1000,300);
        one(Action.UP,80,200,300);
        take(DirectTouch.PINCH,DirectTouch.BEGIN,.5f,.5f,8,0);
        take(DirectTouch.PINCH,DirectTouch.END,.5f,.5f,8,0);
        empty();
    }

    private void yieldToSwipe() {
        for (int t : new int[]{20,270,550}) {
            down(500,300);
            if (t>500) assert touch.tick(500);
            two(Action.ADD,t,502,300,700,300);
            two(Action.MOVE,t+20,526,300,724,300);
            assert !touch.blocksSwipe() : "uncommitted pair should yield to third contact";
            touch.event(Action.ADD,t+40,t+40,3,7,526,300,8,724,300);
            assert !touch.tick(t+150);
            touch.event(Action.MOVE,t+180,t+180,3,7,300,300,8,500,300);
            touch.event(Action.REMOVE,t+200,t+200,3,7,300,300,8,500,300);
            two(Action.MOVE,t+220,400,300,600,300);
            two(Action.REMOVE,t+230,400,300,600,300);
            one(Action.MOVE,t+300,800,300);
            one(Action.UP,t+340,800,300);
            empty();
        }
        // Exceeding the swipe count then falling back to two contacts
        // cannot resurrect a scroll or tap after either recognizer yields.
        down(500,300);
        two(Action.ADD,20,502,300,700,300);
        touch.event(Action.ADD,30,30,3,7,526,300,8,724,300);
        touch.event(Action.ADD,40,40,4,7,526,300,8,724,300);
        touch.event(Action.MOVE,150,150,4,7,300,300,8,500,300);
        touch.event(Action.REMOVE,160,160,4,7,300,300,8,500,300);
        touch.event(Action.REMOVE,170,170,3,7,300,300,8,500,300);
        two(Action.MOVE,190,400,300,600,300);
        two(Action.REMOVE,200,400,300,600,300);
        one(Action.UP,210,400,300);
        empty();
        down(500,300);
        two(Action.ADD,40,500,300,700,300);
        two(Action.MOVE,160,540,300,740,300);
        assert touch.blocksSwipe() : "scroll lost ownership before third contact";
        touch.event(Action.ADD,170,170,3,7,540,300,8,740,300);
        take(DirectTouch.SCROLL,DirectTouch.BEGIN,.5f,.5f,.04f,0);
        take(DirectTouch.SCROLL,DirectTouch.CANCEL,.5f,.5f,.04f,0);
        assert !touch.blocksSwipe() && !touch.active();
        down(500,300);
        two(Action.ADD,20,500,300,700,300);
        two(Action.MOVE,120,450,300,750,300);
        assert touch.blocksSwipe();
        touch.event(Action.ADD,130,130,3,7,450,300,8,750,300);
        touch.event(Action.REMOVE,140,140,3,7,450,300,8,750,300);
        two(Action.REMOVE,150,450,300,750,300);
        one(Action.UP,160,450,300);
        take(DirectTouch.PINCH,DirectTouch.BEGIN,.5f,.5f,1.5f,0);
        take(DirectTouch.PINCH,DirectTouch.CANCEL,.5f,.5f,1.5f,0);
        assert !touch.blocksSwipe() && !touch.active();
        empty();
    }

    // Same count as the mixed Redmi report. Compare a valid in-frame scroll
    // with crossing the upper letterbox; the old aggregate alone is ambiguous.
    private void repeated(boolean crossEdge) {
        for (int i=0;i<3;i++) {
            down(600,300);
            assert touch.tick(500);
            one(Action.MOVE,550,700,300);
            one(Action.UP,750,600,300);
            take(DirectTouch.DRAG,DirectTouch.BEGIN,.5f,.5f,.6f,.5f);
            take(DirectTouch.DRAG,DirectTouch.END,.5f,.5f,.5f,.5f);
        }
        for (int i=0;i<9;i++) {
            down(500,300);
            two(Action.ADD,15,500,300,700,300);
            two(Action.MOVE,115,500,230,700,230);
            float y=crossEdge ? 49 : 80;
            two(Action.MOVE,200,500,y,700,y);
            two(Action.REMOVE,220,500,y,700,y);
            one(Action.UP,245,500,y);
            take(DirectTouch.SCROLL,DirectTouch.BEGIN,.5f,.5f,0,-.14f);
            if (!crossEdge) take(DirectTouch.SCROLL,DirectTouch.UPDATE,.5f,.5f,0,-.44f);
            take(DirectTouch.SCROLL,DirectTouch.END,
                    .5f,.5f,0,crossEdge?-.14f:-.44f);
        }
        empty();
        String report=touch.report();
        assert report.contains("拖动 3 次，滚动 9 次") : report;
        assert report.contains("中途取消 0 次") : report;
        assert report.contains("边界停留 · 拖动 0 次，滚动 "+(crossEdge?9:0)+" 次") : report;
    }

    private void boundaries() {
        for(int i=0;i<4;i++) {
            down(600,300);
            assert touch.tick(500);
            one(Action.MOVE,520,700,300);
            take(DirectTouch.DRAG,DirectTouch.BEGIN,.5f,.5f,.6f,.5f);
            if(i==0) one(Action.UP,530,90,300);
            if(i==1) {
                one(Action.MOVE,530,90,300);
                one(Action.MOVE,550,800,300);
                take(DirectTouch.DRAG,DirectTouch.UPDATE,.5f,.5f,.7f,.5f);
                one(Action.UP,570,800,300);
            }
            if(i==2) {
                touch.event(Action.MOVE,530,530,1,7,900,80,-1,0,0,true);
                touch.event(Action.UP,540,540,1,7,900,80,-1,0,0,true);
            }
            if(i==3) {
                one(Action.MOVE,530,90,300);
                one(Action.CANCEL,550,90,300);
            }
            take(DirectTouch.DRAG,i==3 ? DirectTouch.CANCEL : DirectTouch.END,
                    .5f,.5f,i==1?.7f:.6f,.5f);
            empty();
        }
        for (int i=0;i<5;i++) {
            down(500,300);
            two(Action.ADD,10,500,300,700,300);
            two(Action.MOVE,120,500,200,700,200);
            take(DirectTouch.SCROLL,DirectTouch.BEGIN,.5f,.5f,0,-.2f);
            if (i==0) two(Action.REMOVE,130,500,200,700,49);
            if (i==1) {
                touch.event(Action.MOVE,130,130,2,7,500,80,8,700,80,true);
                two(Action.MOVE,140,500,175,700,175);
                take(DirectTouch.SCROLL,DirectTouch.UPDATE,.5f,.5f,0,-.25f);
                two(Action.REMOVE,155,500,175,700,175);
            }
            if (i==2) two(Action.LOST,130,500,200,700,49);
            if (i==3) touch.event(Action.REMOVE,130,130,2,7,500,200,9,700,49);
            if (i==4) touch.event(Action.MOVE,130,440,2,7,500,200,8,700,49);
            take(DirectTouch.SCROLL,i<2 ? DirectTouch.END : DirectTouch.CANCEL,
                    .5f,.5f,0,i==1?-.25f:-.2f);
            one(Action.UP,160,500,175);
            empty();
        }
        down(500,300);
        two(Action.ADD,15,500,300,700,300);
        two(Action.MOVE,30,500,49,700,49);
        two(Action.MOVE,140,500,200,700,200);
        two(Action.REMOVE,150,500,200,700,200);
        empty();
    }

    public static void main(String[] args) {
        new DirectTouchTest().boundaries();
        new DirectTouchTest().repeated(false);
        new DirectTouchTest().repeated(true);
        DirectTouchTest t=new DirectTouchTest();
        t.tapAndMove();
        t.drag();
        new DirectTouchTest().dragOwnership();
        t.pair();
        t.yieldToSwipe();
        String report=t.touch.report();
        assert report.contains("滚动取消 · 触点数或编号变化 1 次") : report;
        assert report.contains("拖动取消 · 系统取消或丢指 2 次") : report;
        assert report.contains("拖动取消 · 移出画面 1 次") : report;
        assert report.contains("拖动取消 · 触摸过期或乱序 1 次") : report;
        System.out.println("DirectTouchTest passed");
    }
}
