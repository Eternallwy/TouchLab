package dev.leo.touchlab;

import android.media.MediaCodecInfo;
import android.media.MediaCodecList;
import android.os.Build;
import java.util.ArrayList;
import java.util.List;

/** Reports advertised capabilities only. No codec instance, files or network. */
final class CodecProbe {
    private static final String[] TYPES = {"video/avc", "video/hevc", "video/av01"};
    private static final String[] LABELS = {"H.264 / AVC", "H.265 / HEVC", "AV1"};

    static List<String> scan() {
        List<String> rows = new ArrayList<>();
        try {
            MediaCodecInfo[] codecs = new MediaCodecList(MediaCodecList.REGULAR_CODECS).getCodecInfos();
            for (int i=0; i<TYPES.length; i++) {
                int before = rows.size();
                for (MediaCodecInfo codec : codecs) {
                    if (codec.isEncoder() || (Build.VERSION.SDK_INT >= 29 && codec.isAlias())) continue;
                    for (String type : codec.getSupportedTypes()) {
                        if (!TYPES[i].equalsIgnoreCase(type)) continue;
                        String acceleration = Build.VERSION.SDK_INT < 29 ? "硬件类型未知" :
                                codec.isHardwareAccelerated() ? "硬件加速" :
                                codec.isSoftwareOnly() ? "软件解码" : "未标注硬件加速";
                        String title = LABELS[i] + "  ·  " + acceleration;
                        try {
                            MediaCodecInfo.CodecCapabilities cap = codec.getCapabilitiesForType(type);
                            String low = Build.VERSION.SDK_INT < 30 ? "系统未提供接口" :
                                    cap.isFeatureSupported(MediaCodecInfo.CodecCapabilities.FEATURE_LowLatency)
                                            ? "声明支持" : "未声明";
                            MediaCodecInfo.VideoCapabilities video = cap.getVideoCapabilities();
                            rows.add(title + "\n" + codec.getName() + "\n低延迟模式  " + low
                                    + "\n1080p60 " + rate(video,1920,1080)
                                    + "    1440p60 " + rate(video,2560,1440) + "    4K60 " + rate(video,3840,2160));
                        } catch (RuntimeException e) {
                            rows.add(title + "\n" + codec.getName() + "  ·  参数读取失败");
                        }
                        break;
                    }
                }
                if (rows.size() == before) rows.add(LABELS[i] + "\n系统未列出常规解码器");
            }
        } catch (RuntimeException e) {
            rows.add("系统解码器清单读取不完整");
        }
        return rows;
    }
    private static String rate(MediaCodecInfo.VideoCapabilities video, int w, int h) {
        try {
            return video == null ? "未知" : video.areSizeAndRateSupported(w,h,60.0) ? "支持" : "未声明";
        } catch (RuntimeException e) {
            return "未知";
        }
    }
}
