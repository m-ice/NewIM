package io.newim.android;

import org.json.JSONException;
import org.json.JSONObject;

import java.io.File;
import java.nio.charset.StandardCharsets;
import java.util.Random;

/** Encodes host events and drains each native result on the owning SDK worker. */
final class NativeEventLoop implements AutoCloseable {
    interface Handler {
        void accept(JSONObject event) throws JSONException;
    }

    private final NativeBridge bridge;
    private final Random jitter = new Random();
    private long now;

    NativeEventLoop(File root, String account) {
        bridge = new NativeBridge(root, account);
    }

    void step(JSONObject input, Handler handler) throws JSONException {
        now = Math.max(now, System.currentTimeMillis());
        JSONObject envelope = new JSONObject()
                .put("nowMs", now)
                .put("random", jitter.nextLong() & Long.MAX_VALUE)
                .put("event", input);
        int status = bridge.submit(envelope.toString().getBytes(StandardCharsets.UTF_8));
        byte[] bytes;
        while ((bytes = bridge.poll()) != null) {
            handler.accept(new JSONObject(new String(bytes, StandardCharsets.UTF_8)));
        }
        if (status != NativeBridge.OK) {
            throw new NewIMException(status);
        }
    }

    @Override
    public void close() {
        bridge.close();
    }
}
