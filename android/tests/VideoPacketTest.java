package local.boox.sidecar;

import java.io.*;

public final class VideoPacketTest {
    public static void main(String[] args) throws Exception {
        byte[] heartbeat = {0, 0, 0, 1, 0};
        check(VideoPacket.read(input(heartbeat)).type == 0, "Heartbeat framing");
        ByteArrayOutputStream bytes = new ByteArrayOutputStream();
        DataOutputStream out = new DataOutputStream(bytes);
        out.writeInt(23); out.writeByte(2); out.writeLong(42); out.writeLong(123456); out.writeByte(1);
        out.write(new byte[]{0, 0, 0, 1, 0x65});
        byte[] valid = bytes.toByteArray();
        VideoPacket.Frame frame = VideoPacket.read(input(valid)).frame();
        check(frame.sequence == 42 && frame.timestamp == 123456 && frame.sync && frame.nal.length == 5, "Sync frame metadata and NAL");
        fails(() -> VideoPacket.read(input(new byte[]{-1, -1, -1, -1})));
        fails(() -> VideoPacket.read(input(new byte[]{0, -128, 0, 1})));
        fails(() -> VideoPacket.read(input(new byte[]{0, 0, 0, 1, 3})));
        fails(() -> VideoPacket.read(input(new byte[]{0, 0, 0, 2, 0, 0})));
        fails(() -> VideoPacket.read(input(java.util.Arrays.copyOf(valid, valid.length - 1))));
        byte[] flags = valid.clone(); flags[21] = 2;
        fails(() -> VideoPacket.read(input(flags)).frame());
        byte[] nal = valid.clone(); nal[25] = 0;
        fails(() -> VideoPacket.read(input(nal)).frame());
        byte[] negativeTime = valid.clone(); negativeTime[13] = -1;
        fails(() -> VideoPacket.read(input(negativeTime)).frame());
        System.out.println("PASS: video framing, metadata, bounds, truncation and invalid references");
    }
    private static DataInputStream input(byte[] bytes) { return new DataInputStream(new ByteArrayInputStream(bytes)); }
    private interface Action { void run() throws Exception; }
    private static void fails(Action action) throws Exception {
        try { action.run(); } catch (IOException expected) { return; }
        throw new AssertionError("Malformed video accepted");
    }
    private static void check(boolean condition, String message) { if (!condition) throw new AssertionError(message); }
}
