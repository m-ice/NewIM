package io.newim.android;

/** Stable status of a session or native operation. */
public final class NewIMException extends IllegalStateException {
    public static final int INVALID_INPUT = 1;
    public static final int CLOSED = 2;
    public static final int BUSY = 3;
    public static final int STORE_UNAVAILABLE = 6;
    public static final int INTERNAL_FAILURE = 7;

    private final int status;

    NewIMException(int status) {
        super("NewIM operation failed (" + status + ")");
        this.status = status;
    }

    public int getStatus() {
        return status;
    }
}
