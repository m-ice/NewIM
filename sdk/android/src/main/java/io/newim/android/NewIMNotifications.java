package io.newim.android;

import android.content.Intent;
import android.os.BadParcelableException;

import java.util.Map;

/** Reads the sync marker from an FCM callback or notification launch intent. */
public final class NewIMNotifications {
    private static final String KEY = "newim";
    private static final String SYNC = "sync";

    private NewIMNotifications() {}

    public static String syncMarker(Intent intent) {
        try {
            return intent != null && SYNC.equals(intent.getStringExtra(KEY)) ? SYNC : null;
        } catch (BadParcelableException invalid) {
            return null;
        }
    }

    public static String syncMarker(Map<String, String> data) {
        return data != null && SYNC.equals(data.get(KEY)) ? SYNC : null;
    }
}
