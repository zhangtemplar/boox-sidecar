package local.boox.sidecar;

import android.media.MediaCodecInfo;
import android.media.MediaCodecList;
import android.media.MediaFormat;
import android.os.Build;
import android.util.Log;
import java.util.ArrayList;
import java.util.List;

/** Use firmware declarations, never CPU/model guesses, to select hardware decoding. */
final class CodecInventory {
    static final class Decoder {
        final String codec, name, mime;
        final boolean lowLatency;
        Decoder(String codec, String name, String mime, boolean lowLatency) {
            this.codec = codec; this.name = name; this.mime = mime; this.lowLatency = lowLatency;
        }
    }
    private final List<MediaCodecInfo> hardware = new ArrayList<>();
    CodecInventory() {
        if (Build.VERSION.SDK_INT < 29) return;
        try {
            for (MediaCodecInfo info : new MediaCodecList(MediaCodecList.REGULAR_CODECS).getCodecInfos()) {
                if (!info.isEncoder() && !info.isAlias() && info.isHardwareAccelerated() && !info.isSoftwareOnly()) hardware.add(info);
            }
        } catch (RuntimeException exception) { Log.w("BooxSidecar", "Hardware codec enumeration unavailable."); }
    }
    Decoder select(String preference, int width, int height, int bitrate, List<String> offered) {
        if ("jpeg".equals(preference) || width < 2 || height < 2 || (long) width * height > 8_000_000) return null;
        for (String codec : new String[]{"h264", "hevc"}) {
            if (!"auto".equals(preference) && !codec.equals(preference) || !offered.contains(codec)) continue;
            String mime = "h264".equals(codec) ? MediaFormat.MIMETYPE_VIDEO_AVC : MediaFormat.MIMETYPE_VIDEO_HEVC;
            for (MediaCodecInfo info : hardware) {
                try {
                    MediaCodecInfo.CodecCapabilities capabilities = info.getCapabilitiesForType(mime);
                    if (capabilities.isFeatureRequired(MediaCodecInfo.CodecCapabilities.FEATURE_SecurePlayback)) continue;
                    if (!capabilities.getVideoCapabilities().getBitrateRange().contains(bitrate) || !capabilities.getVideoCapabilities().areSizeAndRateSupported(width, height, 60)) continue;
                    MediaFormat format = MediaFormat.createVideoFormat(mime, width, height);
                    format.setInteger(MediaFormat.KEY_FRAME_RATE, 60);
                    format.setInteger(MediaFormat.KEY_PROFILE, "h264".equals(codec)
                            ? MediaCodecInfo.CodecProfileLevel.AVCProfileMain : MediaCodecInfo.CodecProfileLevel.HEVCProfileMain);
                    format.setInteger(MediaFormat.KEY_LEVEL, "h264".equals(codec)
                            ? MediaCodecInfo.CodecProfileLevel.AVCLevel52 : MediaCodecInfo.CodecProfileLevel.HEVCMainTierLevel51);
                    if (!capabilities.isFormatSupported(format)) continue;
                    boolean lowLatency = Build.VERSION.SDK_INT >= 30
                            && capabilities.isFeatureSupported(MediaCodecInfo.CodecCapabilities.FEATURE_LowLatency);
                    Log.i("BooxSidecar", "Hardware decoder: " + info.getName() + " " + width + "x" + height + " @60, lowLatency=" + lowLatency);
                    return new Decoder(codec, info.getName(), mime, lowLatency);
                } catch (IllegalArgumentException ignored) { }
            }
        }
        return null;
    }
}
