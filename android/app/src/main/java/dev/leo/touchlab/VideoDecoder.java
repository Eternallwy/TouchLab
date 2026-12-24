package dev.leo.touchlab;

import android.media.MediaCodec;
import android.media.MediaCodecInfo;
import android.media.MediaCodecList;
import android.media.MediaFormat;
import android.os.Build;
import android.view.Surface;
import java.io.IOException;
import java.nio.ByteBuffer;
import java.util.function.BooleanSupplier;

/** A single worker owns the codec. No pixels pass through the UI or gesture threads. */
final class VideoDecoder extends Thread {
    private static final String AVC = MediaFormat.MIMETYPE_VIDEO_AVC;
    // Mac encodes without B frames. A decoder that can output in decode
    // order need not hold the last picture until the next access unit.
    private static final String DECODE_ORDER = "vendor.qti-ext-dec-picture-order.enable";
    private final LiveVideo view;
    private final boolean relay443;
    private final BooleanSupplier fast;
    private final AvcFrame.Pending queue;
    private final Object renderGate = new Object();
    private Surface surface;
    private volatile int session;
    private volatile boolean closed;

    // Worker-only codec state.
    private MediaCodec codec;
    private volatile ControlTarget.Frames firstRender;
    private AvcFrame.Config config;
    private final MediaCodec.BufferInfo info = new MediaCodec.BufferInfo();
    private final AvcFrame.DecodeWindow window = new AvcFrame.DecodeWindow();
    private final AvcFrame.SourceClock sourceClock = new AvcFrame.SourceClock();
    private final AvcFrame.RenderClock renderClock = new AvcFrame.RenderClock();
    private final AvcFrame.ArrivalClock arrivalClock = new AvcFrame.ArrivalClock();
    private volatile boolean timedRelease = true;
    private volatile long pulseUs;
    private volatile int periodUs;
    private volatile int relayPeriodUs, displayHz;
    private long relayWaitUs, relayPeakUs;
    private int separatedPairs;
    private int closeTargets, pendingTarget, relayBacklog;
    private long previousRelayTarget;
    private enum Policy {
        STEADY("匀速"), STANDARD("标准"), ALIGNED("刷新对齐");
        final String label;
        Policy(String label) { this.label = label; }
    }
    private volatile Policy policy = Policy.STEADY;
    private Policy applied;
    private boolean appliedFast;
    private int alignedFrames, pacedFrames, earlyFrames, catchups;
    private long heldUs;

    void refreshPulse(long frameNs, float hz) {
        periodUs = AvcFrame.RenderClock.periodUs(hz);
        if (relay443) {
            relayPeriodUs = AvcFrame.RenderClock.relayPeriodUs(hz);
            displayHz = Math.round(hz);
        }
        pulseUs = frameNs/1000;
    }

    String displayMode() { return policy.label; }
    boolean aligned() { return policy!=Policy.STANDARD; }
    boolean steady() { return policy==Policy.STEADY; }
    synchronized void toggleAlignment() {
        policy = steady() ? Policy.STANDARD : aligned() ? Policy.STEADY : Policy.ALIGNED;
        notifyAll();
    }

    private Policy currentPolicy() {
        Policy selected = policy;
        boolean useFast = fast.getAsBoolean();
        if (selected!=applied || useFast!=appliedFast) {
            applied = selected;
            appliedFast = useFast;
            previousRelayTarget = 0;
            arrivalClock.reset();
            renderClock.changeMode();
        }
        return selected;
    }
    private int active = -1, width, height, lastInputFrame;
    private long lastInputPts;
    private int outputWidth, outputHeight, decodedWidth, decodedHeight;
    private boolean presented, decodeOrder, disableDecodeOrder;

    // Aggregate counters only. Never save frame data, display names or addresses.
    private final int[] latency = new int[1001];
    private final int[] rendered = new int[1001];
    private int renderCount;
    private final int[] ahead = new int[5];
    private int slow;
    private int outputs, skipped, errors, stalls, refreshes;
    private String mode = "暂无解码输出";

    VideoDecoder(LiveVideo view, boolean relay443, BooleanSupplier fast) {
        super("TouchLab-AVC");
        this.view = view;
        this.relay443 = relay443;
        this.fast = fast;
        queue = new AvcFrame.Pending(relay443);
    }

    synchronized void reset(int token, Surface target) {
        synchronized (renderGate) { session = token; }
        surface = target;
        queue.reset();
        notifyAll();
    }

    synchronized boolean offer(AvcFrame frame) {
        boolean request = queue.offer(frame,fast.getAsBoolean());
        notifyAll();
        return request;
    }

    synchronized void shutdown() {
        synchronized (renderGate) { closed = true; }
        queue.reset();
        surface = null;
        notifyAll();
    }

    private boolean current() { return !closed && session == active; }

    @Override public void run() {
        try {
            while (true) {
                int token;
                Surface target;
                AvcFrame frame;
                boolean drainFirst;
                synchronized (this) {
                    while (current() && queue.empty() && !window.pending()) wait();
                    if (current() && queue.empty()) {
                        int delay = window.idleWaitMs(nowUs());
                        if (delay>0) wait(delay);
                    }
                    if (closed) return;
                    token = session;
                    target = surface;
                    frame = queue.poll();
                    drainFirst = relay443 && frame!=null && !frame.key && queue.size()>=3 && fast.getAsBoolean();
                }
                if (token!=active) {
                    release();
                    active = token;
                }
                try {
                    // In a UDP burst, release ready output before asking the
                    // codec for another input buffer. Never wait for output here.
                    if (drainFirst && current() && window.pending()) drain(0,true);
                    if (frame!=null && current()) feed(frame,target);
                    if (window.pending() && current()) {
                        drain(frame==null ? 3000 : 0,false);
                        if (frame==null && needsRefresh()) view.requestStill(active,lastInputFrame);
                    }
                } catch (IOException | RuntimeException failure) {
                    if (current()) {
                        // Some drivers accept the format but fail on the first
                        // buffer. Retry the next IDR with standard options.
                        if (decodeOrder) disableDecodeOrder = true;
                        synchronized (this) { errors++; }
                        view.failed(active,codec==null ? "无法启动 H.264 解码，手势仍可用" : "正在重新同步画面");
                    }
                    release();
                }
            }
        } catch (InterruptedException done) {
            interrupt();
        } finally {
            release();
        }
    }

    private static long nowUs() { return System.nanoTime()/1000; }

    private synchronized boolean needsRefresh() {
        if (!current() || !queue.empty() || !window.requestRefresh(nowUs())) return false;
        refreshes++;
        return true;
    }

    private void release() {
        firstRender = null;
        if (codec!=null) {
            try { codec.release(); } catch (RuntimeException ignored) {}
            codec = null;
        }
        config = null;
        decodeOrder = false;
        window.reset();
        sourceClock.reset();
        renderClock.reset();
        previousRelayTarget = 0;
        arrivalClock.reset();
        presented = false;
    }

    private void open(AvcFrame frame, AvcFrame.Config csd, Surface target) throws IOException {
        width = frame.width;
        height = frame.height;
        outputWidth = width;
        outputHeight = height;
        MediaCodecInfo[] devices = new MediaCodecList(MediaCodecList.REGULAR_CODECS).getCodecInfos();
        // Prefer a low-latency decoder even if a regular one appears first. Some vendors
        // advertise low latency but reject the option on particular resolutions.
        int first = Build.VERSION.SDK_INT>=31 && !disableDecodeOrder ? 2 : Build.VERSION.SDK_INT>=30 ? 1 : 0;
        for (int attempt=first;attempt>=0;attempt--) {
            for (MediaCodecInfo candidate : devices) {
                if (!current() || !target.isValid()) return;
                if (attempt==2 && !candidate.getName().startsWith("c2.qti.")) continue;
                if (candidate.isEncoder() || (Build.VERSION.SDK_INT>=29 &&
                        (candidate.isAlias() || !candidate.isHardwareAccelerated()))) continue;
                try {
                    MediaCodecInfo.CodecCapabilities caps = candidate.getCapabilitiesForType(AVC);
                    if (attempt>0 && !caps.isFeatureSupported(MediaCodecInfo.CodecCapabilities.FEATURE_LowLatency))
                        continue;
                    MediaCodecInfo.VideoCapabilities video = caps.getVideoCapabilities();
                    if (!video.isSizeSupported(width,height)) continue;
                    MediaFormat format = MediaFormat.createVideoFormat(AVC,width,height);
                    format.setByteBuffer("csd-0",ByteBuffer.wrap(csd.sps));
                    format.setByteBuffer("csd-1",ByteBuffer.wrap(csd.pps));
                    format.setInteger(MediaFormat.KEY_PRIORITY,0);
                    format.setInteger(MediaFormat.KEY_MAX_INPUT_SIZE,VideoWire.MAX_FRAME);
                    if (attempt>0) format.setInteger(MediaFormat.KEY_LOW_LATENCY,1);
                    // Request hardware capacity, not a forced playback rate.
                    // The final plain-codec retry omits optional tuning.
                    if (attempt>0 && video.areSizeAndRateSupported(width,height,120))
                        format.setInteger(MediaFormat.KEY_OPERATING_RATE,120);
                    codec = MediaCodec.createByCodecName(candidate.getName());
                    if (attempt==2) {
                        if (!codec.getSupportedVendorParameters().contains(DECODE_ORDER)) {
                            release();
                            continue;
                        }
                        format.setInteger(DECODE_ORDER,1);
                    }
                    codec.configure(format,target,null,0);
                    // With timed release the Surface's desired timestamp is no
                    // longer the assembly PTS. Measure from the original media
                    // timestamp, not from callback dispatch on the main looper.
                    try {
                        ControlTarget.Frames receipts = new ControlTarget.Frames();
                        firstRender = receipts;
                        int token = active;
                        codec.setOnFrameRenderedListener((c,pts,ns) -> {
                            if (closed || receipts != firstRender || token != session) return;
                            recordRender(pts,ns);
                            int number = receipts.rendered(pts);
                            if (number > 0) view.rendered(token,target,number);
                        },
                                new android.os.Handler(android.os.Looper.getMainLooper()));
                    } catch (RuntimeException unsupported) {
                        // Product input requires proof of presentation. Another
                        // hardware decoder may still provide rendering callbacks.
                        if (view.product()) throw unsupported;
                    }
                    codec.start();
                    decodeOrder = attempt==2;
                    config = csd;
                    synchronized (this) {
                        mode = candidate.getName() + (attempt==2 ? " · 低延迟顺序输出" : attempt==1 ? " · 低延迟模式" : " · 常规模式")
                                + " · " + width + "×" + height;
                    }
                    return;
                } catch (IOException | RuntimeException unsupported) {
                    release();
                }
            }
        }
        throw new IOException("no usable AVC decoder");
    }

    // Only an idle decoder can wait for an early picture. A newly queued
    // frame, display reset, mode change or shutdown immediately wakes it.
    // Never sleep with a codec buffer or the presentation gate held.
    private synchronized long inputSlot(AvcFrame frame) throws InterruptedException {
        if (!current() || !timedRelease) return 0;
        Policy selected = currentPolicy();
        long tick = sourceClock.observe(frame);
        renderClock.cadence(tick);
        arrivalClock.cadence(tick);
        if (selected!=Policy.STEADY) return 0;
        // TL4 reserves timestamps only after decoding. Whether this is
        // the last picture of a burst isn't known at input time.
        if (relay443) return arrivalClock.relaySlot(frame,appliedFast);
        long slot = arrivalClock.slot(frame);
        long now = nowUs();
        if (!AvcFrame.RenderClock.fresh(now,pulseUs,periodUs)) return 0;
        long delay = AvcFrame.ArrivalClock.holdUs(now,slot,frame.key,window.pending() || !queue.empty());
        delay = Math.min(delay,frame.arrivedUs+AvcFrame.ArrivalClock.MAX_HOLD_US-now);
        if (delay>=500) {
            wait(delay/1000,(int)(delay%1000)*1000);
            heldUs += nowUs()-now;
            earlyFrames++;
        }
        return slot;
    }

    private void feed(AvcFrame frame, Surface target) throws IOException, InterruptedException {
        int offset = 0;
        if (frame.key) {
            AvcFrame.Config csd = frame.config();
            if (csd==null) throw new IOException("missing SPS/PPS or IDR");
            offset = csd.offset;
            if (!csd.same(config)) {
                release();
                open(frame,csd,target);
            }
        }
        if (!current() || codec==null) return;
        long slot = inputSlot(frame);
        if (!current()) return;
        boolean optional = window.optionalRefresh(frame.key);
        int index;
        while (window.full() || (index=codec.dequeueInputBuffer(1000))<0) {
            if (!current()) return;
            if (window.pending()) drain(1000,true);
            // A single solicited IDR may be waiting behind the held tail. It
            // must not manufacture a stall while the desktop is otherwise idle.
            if (optional) {
                synchronized (this) {
                    if (!current()) return;
                    if (queue.empty()) {
                        wait(Math.max(1,window.idleWaitMs(nowUs())));
                        continue;
                    }
                }
                optional = false;
            }
            if (window.inputBlocked(nowUs())) {
                synchronized (this) { stalls++; }
                throw new IOException("no input buffer");
            }
        }
        ByteBuffer input = codec.getInputBuffer(index);
        int length = frame.data.length-offset;
        if (input==null || input.capacity()<length) throw new IOException("short input buffer");
        input.clear();
        input.put(frame.data,offset,length);
        if (!current()) return;
        if (firstRender != null) firstRender.add(frame.arrivedUs,frame.number);
        codec.queueInputBuffer(index,0,length,frame.arrivedUs,frame.key ? MediaCodec.BUFFER_FLAG_KEY_FRAME : 0);
        window.queued(frame.arrivedUs,nowUs(),frame.key,slot);
        lastInputFrame = frame.number;
        lastInputPts = frame.arrivedUs;
    }

    // A decoder can report padded storage dimensions. Its inclusive crop
    // rectangle describes the actual picture submitted to the Surface.
    private static int pixels(MediaFormat format, String size, String start, String end, int fallback) {
        int full = format.containsKey(size) ? format.getInteger(size) : fallback;
        if (full<=0) return fallback;
        if (format.containsKey(start) && format.containsKey(end)) {
            int min = format.getInteger(start), max = format.getInteger(end);
            if (min>=0 && max>=min && max<full) return max-min+1;
        }
        return full;
    }

    private void drain(long waitUs, boolean feeding) {
        // An input already polled by the worker is absent from both queues.
        int inHand = feeding ? 1 : 0;
        int newest = -1, discarded = 0;
        long timestamp = 0;
        while (current()) {
            int index = codec.dequeueOutputBuffer(info,waitUs);
            waitUs = 0;
            if (index==MediaCodec.INFO_TRY_AGAIN_LATER) break;
            if (index==MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                MediaFormat format = codec.getOutputFormat();
                outputWidth = pixels(format,MediaFormat.KEY_WIDTH,"crop-left","crop-right",width);
                outputHeight = pixels(format,MediaFormat.KEY_HEIGHT,"crop-top","crop-bottom",height);
            }
            if (index<0) continue;
            if ((info.flags & MediaCodec.BUFFER_FLAG_CODEC_CONFIG)!=0) {
                codec.releaseOutputBuffer(index,false);
                continue;
            }
            discarded += window.completed(info.presentationTimeUs);
            if (newest>=0) {
                codec.releaseOutputBuffer(newest,false);
                discarded++;
            }
            newest = index;
            timestamp = info.presentationTimeUs;
            // Drain each of the last three fresh pictures individually.
            // Retain latest-only catch-up for a backlog or a late output.
            if ((relay443 || periodUs>0 && periodUs<=11_111) && policy==Policy.STEADY && timedRelease && discarded==0
                    && window.pendingCount()<=2 && nowUs()-timestamp<20_000) {
                synchronized (this) { if (inHand+queue.size()+window.pendingCount()<=2) break; }
            }
        }
        if (newest<0) return;
        Policy selected = currentPolicy();
        boolean paced = false, catchup = false;
        boolean steadyRelay = relay443 && selected==Policy.STEADY;
        int behind = 0;
        boolean closeTarget = false, previousPending = false;
        long reservedUs = 0;
        if (steadyRelay) synchronized (this) {
            behind = discarded>0 ? 2 : inHand+queue.size()+window.pendingCount();
        }
        // Serialize only the final render decision with epoch changes. Normal input
        // and gesture traffic never wait for a MediaCodec call on this gate.
        synchronized (renderGate) {
            if (!current()) return;
            if (timedRelease) {
                long now = nowUs(), target;
                if (steadyRelay) {
                    int period = relayPeriodUs;
                    target = renderClock.relayTargetUs(now,timestamp,window.completedSlotUs(),behind,pulseUs,period,appliedFast);
                    previousPending = previousRelayTarget>now;
                    closeTarget = previousRelayTarget>0 && target-previousRelayTarget<period;
                    previousRelayTarget = target;
                    paced = renderClock.paced;
                    if (paced) reservedUs = target-now;
                    catchup = window.completedSlotUs()>0 && !paced;
                } else if (selected==Policy.STEADY) {
                    target = renderClock.steadyTargetUs(now,timestamp,window.completedSlotUs(),
                            window.pendingCount(),pulseUs,periodUs);
                    paced = renderClock.paced;
                    catchup = window.completedSlotUs()>0 && (!paced || target<=now);
                } else {
                    long pulse = selected==Policy.ALIGNED ? pulseUs : 0;
                    target = renderClock.targetUs(now,timestamp,window.pendingCount(),pulse,periodUs);
                }
                try {
                    codec.releaseOutputBuffer(newest,target*1000L);
                } catch (RuntimeException rejected) {
                    // The codec may already own this index. Restart via the
                    // normal IDR path, then use immediate release thereafter.
                    timedRelease = false;
                    throw rejected;
                }
            } else codec.releaseOutputBuffer(newest,true);
        }
        long now = nowUs();
        synchronized (this) {
            if (current()) queue.submitted(timestamp,now,
                    !window.pending() && timestamp==lastInputPts ? lastInputFrame : 0);
            skipped += discarded;
            outputs++;
            decodedWidth = outputWidth;
            decodedHeight = outputHeight;
            if (timedRelease && renderClock.aligned) alignedFrames++;
            if (paced) pacedFrames++;
            relayWaitUs += reservedUs;
            if (steadyRelay && paced && renderClock.separatedPair) separatedPairs++;
            if (steadyRelay && closeTarget) closeTargets++;
            if (steadyRelay && previousPending) pendingTarget++;
            if (steadyRelay && behind>=2) relayBacklog++;
            relayPeakUs = Math.max(relayPeakUs,reservedUs);
            if (catchup) catchups++;
            ahead[window.pendingCount()]++;
            if (now-timestamp>=100_000) slow++;
            latency[(int)Math.max(0,Math.min(1000,(now-timestamp+500)/1000))]++;
        }
        if (!presented) {
            presented = true;
            view.presented(active,outputWidth,outputHeight);
        }
    }

    synchronized int submitted() { return outputs; }

    private synchronized void recordRender(long ptsUs, long renderedNs) {
        if (closed || ptsUs <= 0 || renderedNs/1000 < ptsUs || ptsUs == Long.MAX_VALUE) return;
        long ms = (renderedNs/1000-ptsUs+500)/1000;
        rendered[(int)Math.min(1000,ms)]++;
        renderCount++;
    }

    private static int percentile(int[] histogram, int count, int p) {
        long left = (count*(long)p+99)/100;
        for (int i=0;i<histogram.length;i++) if ((left-=histogram[i])<=0) return i;
        return 1000;
    }

    synchronized String report() {
        String delay = outputs==0 ? "" : "平板组帧完成至提交显示的中位数 " + percentile(latency,outputs,50)
                + " ms，P95 " + percentile(latency,outputs,95) + " ms。不含采集、网络与屏幕刷新。\n";
        String timing = (timedRelease ? "按时间戳呈现" : "直接呈现") + "，渲染回调 " + renderCount + " 次";
        if (renderCount>0) timing += "，组帧至渲染时间戳中位数 " + percentile(rendered,renderCount,50)
                + " ms，P95 " + percentile(rendered,renderCount,95) + " ms";
        return mode + "\n" + (outputs>0 ? "视频像素 "+decodedWidth+"×"+decodedHeight+"。\n" : "")
                + "提交显示 " + outputs + " 帧，解码前丢弃 " + queue.dropped
                + " 帧，跳过旧输出 " + skipped + " 帧，解码异常 " + errors + " 次。\n"
                + "短时突发额外接收 " + queue.burstFrames + " 帧，解码队列溢出 " + queue.overflows + " 次。\n"
                + (relay443 ? "443 解码 · 第七帧起接收 " + queue.relayExtra + " 帧，队列峰值 " + queue.peak + " 帧。\n" : "")
                + (relay443 ? "443 解码 · 排空后突发额外接收 " + queue.idleExpanded + " 帧。\n" : "")
                + (relay443 ? "443 解码恢复 · 短时衔接 "+queue.bridged+" 帧，等待超限 "+queue.waitOverflows
                        +" 次，容量超限 "+queue.capacityOverflows+" 次。\n" : "")
                + (relay443 ? "443 解码突发 · 扩容接收 "+queue.expanded+" 帧，溢出时最多 "+queue.overflowBytes
                        +" 字节，跨度最长 "+queue.overflowSpanUs+" 微秒，近期有输出 "+queue.recentOverflows
                        +" 次，无输出 "+queue.quietOverflows+" 次。\n" : "")
                + (relay443 ? "443 送显 · 相邻帧分开预约 " + separatedPairs + " 次。\n" : "")
                + (relay443 ? "443 时序 · 上帧尚未到期 "+pendingTarget+" 次，间隔不足一次刷新 "+closeTargets
                        +" 次，积压追赶 "+relayBacklog+" 次。\n" : "")
                + "静止补帧请求 " + refreshes + " 次，输入阻塞重启 " + stalls + " 次。\n" + delay + timing + "。\n"
                + "显示选项 · " + displayMode() + "，对齐提交 " + alignedFrames
                + " 帧，刷新周期 " + (relay443 && steady() ? relayPeriodUs : periodUs) + " 微秒。\n"
                + (relay443 ? "443 传输 · 屏幕报告 "+displayHz+" Hz，匀速预约累计 "+relayWaitUs/1000
                    +" ms，最长 "+relayPeakUs+" 微秒。\n" : "")
                + "匀速调度 · 提前帧等待 " + earlyFrames + " 次，累计 " + heldUs/1000
                + " ms，匀速提交 " + pacedFrames + " 帧，追赶 " + catchups + " 帧。\n"
                + "提交时后续待解码帧数 0 至 4 分布 " + java.util.Arrays.toString(ahead)
                + "，组帧后耗时至少 100 ms 共 " + slow + " 帧。\n";
    }
}
