package local.boox.sidecar;

import java.io.DataInputStream;
import java.io.IOException;
import java.util.Arrays;

/** Version-1 binary framing, independent of Android codec and UI APIs. */
final class VideoPacket {
    static final int MAX_BYTES = 8 * 1024 * 1024;
    final int type;
    final byte[] data;
    private VideoPacket(int type, byte[] data) { this.type = type; this.data = data; }
    static VideoPacket read(DataInputStream input) throws IOException {
        int size = input.readInt();
        if (size < 1 || size > MAX_BYTES) throw new IOException("Invalid video packet length.");
        byte[] data = new byte[size];
        input.readFully(data);
        int type = data[0] & 255;
        if (type > 2 || type == 0 && size != 1 || type == 1 && size > 65537 || type == 2 && size < 23)
            throw new IOException("Invalid video packet type or size.");
        return new VideoPacket(type, data);
    }
    Frame frame() throws IOException {
        if (type != 2) throw new IOException("Expected video frame.");
        java.nio.ByteBuffer header = java.nio.ByteBuffer.wrap(data);
        header.get();
        long sequence = header.getLong(), timestamp = header.getLong();
        int flags = header.get() & 255;
        if (sequence < 1 || timestamp < 0 || flags > 1 || data[18] != 0 || data[19] != 0 || data[20] != 0 || data[21] != 1)
            throw new IOException("Invalid video frame header.");
        return new Frame(sequence, timestamp, flags == 1, Arrays.copyOfRange(data, 18, data.length));
    }
    static final class Frame {
        final long sequence, timestamp;
        final boolean sync;
        final byte[] nal;
        Frame(long sequence, long timestamp, boolean sync, byte[] nal) {
            this.sequence = sequence; this.timestamp = timestamp; this.sync = sync; this.nal = nal;
        }
    }
}
