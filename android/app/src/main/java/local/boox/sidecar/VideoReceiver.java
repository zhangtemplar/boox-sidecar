package local.boox.sidecar;

import android.graphics.SurfaceTexture;
import android.media.MediaCodec;
import android.media.MediaFormat;
import android.os.Build;
import android.os.Handler;
import android.os.HandlerThread;
import android.util.Base64;
import android.view.Surface;
import org.json.JSONArray;
import org.json.JSONObject;
import java.io.DataInputStream;
import java.io.IOException;
import java.nio.ByteBuffer;
import java.util.concurrent.ArrayBlockingQueue;
import java.util.concurrent.ScheduledThreadPoolExecutor;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicReference;
import java.util.concurrent.atomic.AtomicLong;

/** Independent network reader and asynchronous hardware decoder; no bitmap queue. */
final class VideoReceiver {
    interface Listener {
        void ready(int width, int height);
        void failed(String reason);
    }
    private static final class State {
        final Object owner;
        final String capture;
        final SurfaceTexture texture;
        volatile boolean stopped;
        volatile PinnedClient client;
        final AtomicLong frames = new AtomicLong();
        State(Object owner, String capture, SurfaceTexture texture) { this.owner = owner; this.capture = capture; this.texture = texture; }
        void stop() { stopped = true; PinnedClient connection = client; if (connection != null) connection.cancel(); }
    }
    private final ScheduledThreadPoolExecutor worker = new ScheduledThreadPoolExecutor(1);
    private volatile State active;
    synchronized boolean matches(Object owner, String capture, SurfaceTexture texture) {
        State state = active;
        return state != null && !state.stopped && state.owner == owner && state.capture.equals(capture) && state.texture == texture;
    }
    long frames() { State state = active; return state == null ? 0 : state.frames.get(); }
    synchronized void start(Object owner, String capture, SurfaceTexture texture, String endpoint, String token, String pin,
                            CodecInventory.Decoder selection, int width, int height, Listener listener) {
        if (matches(owner, capture, texture)) return;
        stop();
        State state = new State(owner, capture, texture);
        active = state;
        worker.execute(() -> receive(state, endpoint, token, pin, selection, width, height, listener));
    }
    synchronized void stop() {
        State previous = active; active = null;
        if (previous != null) previous.stop();
        worker.getQueue().clear();
    }
    synchronized void close() { stop(); worker.shutdownNow(); }
    private boolean current(State state) { return active == state && !state.stopped; }

    private void receive(State state, String endpoint, String token, String pin, CodecInventory.Decoder selection,
                         int width, int height, Listener listener) {
        if (!current(state)) return;
        HandlerThread callbacks = new HandlerThread("boox-video-codec");
        callbacks.start();
        Handler handler = new Handler(callbacks.getLooper());
        Surface surface = null;
        MediaCodec decoder = null;
        AtomicReference<Exception> fault = new AtomicReference<>();
        ArrayBlockingQueue<Integer> inputs = new ArrayBlockingQueue<>(64);
        AtomicBoolean first = new AtomicBoolean();
        try {
            PinnedClient connection = new PinnedClient(endpoint, token, pin);
            state.client = connection;
            if (!current(state)) { connection.cancel(); return; }
            connection.setTimeouts(2500, 6000);
            try (PinnedClient.VideoBody body = connection.video(selection.codec, state.capture);
                 DataInputStream input = new DataInputStream(body.input)) {
                long lastSequence = 0, lastTimestamp = -1;
                long decoderStartedAt = 0;
                byte[] configuration = null;
                boolean needsSync = true;
                while (current(state)) {
                    VideoPacket packet = VideoPacket.read(input);
                    Exception failure = fault.get();
                    if (failure != null) throw failure;
                    if (decoderStartedAt != 0 && !first.get() && android.os.SystemClock.elapsedRealtime() - decoderStartedAt > 5000)
                        throw new IOException("Hardware decoder did not produce its first frame.");
                    if (packet.type == 0) continue;
                    if (packet.type == 1) {
                        byte[] json = java.util.Arrays.copyOfRange(packet.data, 1, packet.data.length);
                        if (configuration != null) {
                            if (!java.util.Arrays.equals(configuration, json)) throw new IOException("Video configuration changed; reconnect required.");
                            continue;
                        }
                        JSONObject config = new JSONObject(new String(json, java.nio.charset.StandardCharsets.UTF_8));
                        if (config.getInt("version") != 1 || !selection.codec.equals(config.getString("codec"))
                                || !state.capture.equals(config.getString("capture_session"))
                                || config.getInt("width") != width || config.getInt("height") != height)
                            throw new IOException("Video configuration does not match the capture session.");
                        MediaFormat format = MediaFormat.createVideoFormat(selection.mime, width, height);
                        JSONArray csd = config.getJSONArray("csd");
                        if (csd.length() != ("h264".equals(selection.codec) ? 2 : 1)) throw new IOException("Invalid video codec configuration.");
                        for (int index = 0; index < csd.length(); index++) {
                            byte[] bytes = Base64.decode(csd.getString(index), Base64.NO_WRAP);
                            if (bytes.length < 5 || bytes.length > 49152 || bytes[0] != 0 || bytes[1] != 0 || bytes[2] != 0 || bytes[3] != 1)
                                throw new IOException("Invalid codec parameter set.");
                            format.setByteBuffer("csd-" + index, ByteBuffer.wrap(bytes));
                        }
                        format.setInteger(MediaFormat.KEY_FRAME_RATE, 60);
                        format.setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, VideoPacket.MAX_BYTES);
                        format.setInteger(MediaFormat.KEY_PRIORITY, 0);
                        if (Build.VERSION.SDK_INT >= 30 && selection.lowLatency) format.setInteger(MediaFormat.KEY_LOW_LATENCY, 1);
                        surface = new Surface(state.texture);
                        decoder = MediaCodec.createByCodecName(selection.name);
                        decoder.setCallback(new MediaCodec.Callback() {
                            private void fail(Exception exception) {
                                if (current(state)) { fault.compareAndSet(null, exception); connection.cancel(); }
                            }
                            @Override public void onInputBufferAvailable(MediaCodec codec, int index) {
                                if (current(state) && !inputs.offer(index)) fail(new IOException("Decoder input queue exceeded its bound."));
                            }
                            @Override public void onOutputBufferAvailable(MediaCodec codec, int index, MediaCodec.BufferInfo info) {
                                try {
                                    if (!current(state)) return;
                                    codec.releaseOutputBuffer(index, true);
                                    state.frames.incrementAndGet();
                                    if (first.compareAndSet(false, true)) listener.ready(width, height);
                                } catch (IllegalStateException exception) { fail(exception); }
                            }
                            @Override public void onError(MediaCodec codec, MediaCodec.CodecException exception) { fail(exception); }
                            @Override public void onOutputFormatChanged(MediaCodec codec, MediaFormat output) { }
                        }, handler);
                        decoder.configure(format, surface, null, 0);
                        decoder.start();
                        decoderStartedAt = android.os.SystemClock.elapsedRealtime();
                        configuration = json;
                        continue;
                    }
                    if (decoder == null) throw new IOException("Video frame preceded codec configuration.");
                    VideoPacket.Frame frame = packet.frame();
                    if (frame.sequence <= lastSequence || frame.timestamp <= lastTimestamp || needsSync && !frame.sync
                            || lastSequence != 0 && frame.sequence != lastSequence + 1 && !frame.sync)
                        throw new IOException("Missing video reference frame.");
                    Integer slot = inputs.poll(1, TimeUnit.SECONDS);
                    if (!current(state)) break;
                    if (slot == null) throw new IOException("Hardware decoder stopped accepting frames.");
                    ByteBuffer buffer = decoder.getInputBuffer(slot);
                    if (buffer == null || buffer.capacity() < frame.nal.length) throw new IOException("Video frame exceeds decoder input capacity.");
                    buffer.clear(); buffer.put(frame.nal);
                    decoder.queueInputBuffer(slot, 0, frame.nal.length, frame.timestamp, 0);
                    lastSequence = frame.sequence; lastTimestamp = frame.timestamp; needsSync = false;
                }
            }
        } catch (Exception exception) {
            if (current(state)) {
                Exception failure = fault.get();
                listener.failed(failure == null ? exception.getMessage() : failure.getMessage());
            }
        } finally {
            state.stop();
            if (decoder != null) {
                try { decoder.stop(); } catch (IllegalStateException ignored) { }
                decoder.release();
            }
            if (surface != null) surface.release();
            callbacks.quitSafely();
        }
    }
}
