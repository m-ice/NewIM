package io.newim.android;

import android.content.Context;
import android.content.Intent;
import android.system.Os;

import org.json.JSONException;

import java.io.File;
import java.io.IOException;
import java.util.Collections;
import java.util.UUID;

final class PushStorageScenario {
    private final Context app;

    PushStorageScenario(Context app) {
        this.app = app;
    }

    void run() throws Exception {
        File root = new File(app.getNoBackupFilesDir().getCanonicalFile(), "fcm-test-" + UUID.randomUUID());
        require(root.mkdir(), "prepare test directory");
        try {
            registerAndReopen(root);
            markers();
            File retry = new File(root, "retry");
            require(retry.mkdir(), "prepare retry directory");
            new PushRetryScenario().run(retry);
        } finally {
            File[] files = root.listFiles();
            if (files != null) {
                for (File file : files) {
                    if (file.isDirectory()) {
                        new File(file, "fcm-registration").delete();
                    }
                    file.delete();
                }
            }
            root.delete();
        }
    }

    private void registerAndReopen(File root) throws Exception {
        String bearer = "test_bearer";
        FcmRegistration record = new FcmRegistration(root);
        require(!record.disabled() && !record.outstanding(), "fresh push state");
        record.beginPut();

        FcmRegistration pending = new FcmRegistration(root);
        require(pending.outstanding() && pending.versionForDelete(bearer) == null, "uncertain PUT survives reopen");
        pending.setDisabled(true);
        require(new FcmRegistration(root).disabled(), "disabled preference survives reopen");
        try {
            pending.registered(bearer, "{\"version\":7}");
            throw new AssertionError("numeric JSON version accepted");
        } catch (JSONException expected) {
            require(new FcmRegistration(root).outstanding(), "invalid version preserved uncertainty");
        }
        pending.registered(bearer, "{\"version\":\"7\"}");
        FcmRegistration installed = new FcmRegistration(root);
        require(installed.disabled() && "7".equals(installed.versionForDelete(bearer)), "PUT keeps opt-out preference");
        require(installed.versionForDelete("another_bearer") == null, "DELETE is bound to the correct credential");
        installed.beginPut();
        installed.registered(bearer, "{\"version\":\"8\"}");
        require("8".equals(new FcmRegistration(root).versionForDelete(bearer)), "rotated version persists");
        try {
            installed.unregistered(bearer, "7");
            throw new AssertionError("wrong registration version removed state");
        } catch (IOException expected) {
            require(installed.outstanding(), "wrong version preserved state");
        }
        installed.unregistered(bearer, "8");
        FcmRegistration disabled = new FcmRegistration(root);
        require(disabled.disabled() && !disabled.outstanding(), "versioned deletion persists");
        disabled.setDisabled(false);
        require(!new FcmRegistration(root).disabled(), "explicit reenable persists");

        File state = new File(root, "fcm-registration");
        File redirected = new File(root, "fixture-file");
        require(state.renameTo(redirected), "prepare alternate file");
        Os.symlink(redirected.getAbsolutePath(), state.getAbsolutePath());
        try {
            new FcmRegistration(root);
            throw new AssertionError("push state followed a symlink");
        } catch (IOException expected) {
            require(redirected.isFile(), "alternate file preserved");
        }
    }

    private void markers() {
        Intent tap = new Intent().putExtra("newim", "sync").putExtra("conversationId", "ignored");
        require("sync".equals(NewIMNotifications.syncMarker(tap)), "notification click extracts only the sync marker");
        require("sync".equals(NewIMNotifications.syncMarker(Collections.singletonMap("newim", "sync"))),
                "foreground Firebase data extracts sync marker");
        require(NewIMNotifications.syncMarker(new Intent().putExtra("newim", "message")) == null, "unknown marker");
        require(NewIMNotifications.syncMarker(new Intent().putExtra("newim", 1)) == null, "non-string marker");
        require(NewIMNotifications.syncMarker(Collections.singletonMap("conversationId", "ignored")) == null, "missing marker");
        FcmRegistration.requireToken("synthetic:android_rotation");
        try {
            FcmRegistration.requireToken("token with space");
            throw new AssertionError("invalid token passed validation");
        } catch (NewIMException expected) {
            require(expected.getStatus() == NewIMException.INVALID_INPUT, "stable invalid input status");
        }
    }

    private static void require(boolean condition, String problem) {
        if (!condition) {
            throw new AssertionError(problem);
        }
    }
}
