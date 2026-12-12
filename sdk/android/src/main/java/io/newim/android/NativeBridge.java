package io.newim.android;

import java.io.File;
import java.nio.charset.StandardCharsets;

final class NativeBridge implements AutoCloseable {
    private static final int ABI_VERSION = 1;
    private static final int MAX_EVENT_BYTES = 1024 * 1024;
    static final int OK = 0;
    private static final int NO_EVENT = 4;
    private static final int BUFFER_TOO_SMALL = 5;

    static {
        System.loadLibrary("newim_jni");
    }

    private long handle;

    NativeBridge(File directory, String account) {
        if (nativeAbiVersion() != ABI_VERSION) {
            throw new IllegalStateException("Unsupported NewIM native ABI");
        }
        long[] result = new long[1];
        int status = nativeOpen(
                directory.getAbsolutePath().getBytes(StandardCharsets.UTF_8),
                account.getBytes(StandardCharsets.UTF_8),
                result);
        if (status != OK) {
            throw new NewIMException(status);
        }
        handle = result[0];
    }

    synchronized int submit(byte[] event) {
        requireOpen();
        return nativeSubmit(handle, event);
    }

    synchronized byte[] poll() {
        requireOpen();
        int[] size = new int[1];
        int status = nativeNext(handle, null, size);
        if (status == NO_EVENT) {
            return null;
        }
        if (status != BUFFER_TOO_SMALL) {
            throw new NewIMException(status);
        }
        if (size[0] <= 0 || size[0] > MAX_EVENT_BYTES) {
            throw new IllegalStateException("Invalid NewIM event size");
        }
        byte[] event = new byte[size[0]];
        status = nativeNext(handle, event, size);
        if (status != OK) {
            throw new NewIMException(status);
        }
        if (size[0] != event.length) {
            throw new IllegalStateException("NewIM event size changed during read");
        }
        return event;
    }

    @Override
    public synchronized void close() {
        if (handle != 0) {
            int status = nativeClose(handle);
            if (status != OK && status != NewIMException.CLOSED) {
                throw new NewIMException(status);
            }
            handle = 0;
        }
    }

    private void requireOpen() {
        if (handle == 0) {
            throw new NewIMException(NewIMException.CLOSED);
        }
    }

    private static native int nativeAbiVersion();
    static native int closeOnExecFlag();
    private static native int nativeOpen(byte[] root, byte[] account, long[] result);
    private static native int nativeSubmit(long handle, byte[] event);
    private static native int nativeNext(long handle, byte[] output, int[] size);
    private static native int nativeClose(long handle);

}
