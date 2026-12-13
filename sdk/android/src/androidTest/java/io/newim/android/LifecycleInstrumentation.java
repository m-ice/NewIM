package io.newim.android;

import android.app.Activity;
import android.app.Instrumentation;
import android.content.Intent;
import android.net.ConnectivityManager;
import android.net.Network;
import android.net.NetworkCapabilities;
import android.os.Build;
import android.os.Bundle;
import android.os.ParcelFileDescriptor;

import org.json.JSONObject;

import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.InputStream;
import java.net.URI;
import java.nio.charset.StandardCharsets;
import java.util.UUID;
import java.util.concurrent.LinkedBlockingQueue;
import java.util.concurrent.TimeUnit;

public final class LifecycleInstrumentation extends Instrumentation {
    private static final String ACCOUNT = "android_instrumentation";

    private String mode;

    @Override
    public void onCreate(Bundle arguments) {
        super.onCreate(arguments);
        mode = arguments.getString("mode", "lifecycle");
        start();
    }

    @Override
    public void onStart() {
        Bundle result = new Bundle();
        try {
            require("1".equals(shell("getprop ro.kernel.qemu").trim()), "requires Android emulator");
            String success;
            switch (mode) {
                case "lifecycle":
                    verifyStore();
                    verifyLifecycle();
                    success = "NewIM Android lifecycle and native storage passed";
                    break;
                case "interop":
                    verifyInterop();
                    success = "NewIM Android Java and Kotlin session APIs passed";
                    break;
                case "push":
                    new PushStorageScenario(getTargetContext()).run();
                    success = "NewIM Android push storage and notification markers passed";
                    break;
                case "gateway":
                    new GatewayScenario(this).run(false);
                    success = "NewIM Android TLS gateway session and push passed";
                    break;
                case "gateway-http-401":
                    new GatewayScenario(this).run(true);
                    success = "NewIM Android verified send rejection stopped stale push";
                    break;
                case "push-reopen":
                    new GatewayScenario(this).reopenAfterOptOut();
                    success = "NewIM Android FCM opt-out survived process restart";
                    break;
                default:
                    throw new IllegalArgumentException("Unknown instrumentation mode");
            }
            result.putString("stream", "\n" + success + "\n");
            finish(Activity.RESULT_OK, result);
        } catch (Exception | AssertionError failure) {
            String location = "";
            for (StackTraceElement frame : failure.getStackTrace()) {
                if (frame.getClassName().startsWith("io.newim.android.")) {
                    location = " at " + frame;
                    break;
                }
            }
            result.putString("stream", "\n" + failure + location + "\n");
            finish(Activity.RESULT_CANCELED, result);
        }
    }

    private void verifyInterop() throws Exception {
        URI endpoint = URI.create("https://interop.invalid");
        String account = UUID.randomUUID().toString();
        try (NewIMSession session = NewIMSession.open(getTargetContext(), endpoint, account,
                (requested, cause) -> { throw new AssertionError("transport started in background"); },
                event -> {})) {
            session.selectConversation(null).get(5, TimeUnit.SECONDS);
            try (NewIMSession ignored = NewIMSession.open(getTargetContext(), endpoint, account,
                    (requested, cause) -> null, event -> {})) {
                throw new AssertionError("store lock was not exclusive");
            } catch (NewIMException expected) {
                require(expected.getStatus() == NewIMException.BUSY, "public busy status");
            }
            session.close();
            try {
                session.resume();
                throw new AssertionError("closed session accepted a request");
            } catch (NewIMException expected) {
                require(expected.getStatus() == NewIMException.CLOSED, "public closed status");
            }
        }
        KotlinInterop.verifyPublicSession(getTargetContext(), endpoint, account);
    }

    private void verifyStore() throws Exception {
        File base = getTargetContext().getNoBackupFilesDir().getCanonicalFile();
        File account = new File(base, "newim-test-" + UUID.randomUUID());
        try (NativeEventLoop loop = new NativeEventLoop(account, ACCOUNT)) {
            try (NativeEventLoop ignored = new NativeEventLoop(account, ACCOUNT)) {
                throw new AssertionError("second handle opened the same storage");
            } catch (NewIMException expected) {
                require(expected.getStatus() == 3, "busy status for shared store");
            }
            LinkedBlockingQueue<String> events = new LinkedBlockingQueue<>();
            loop.step(new JSONObject().put("type", "network_available"), event -> events.add(event.getString("type")));
            require("credentials_required".equals(events.poll()), "native credential action");
            require(events.isEmpty(), "native action queue drained");
        }
        KotlinInterop.verifyReopen(account, ACCOUNT);
        try (NativeEventLoop ignored = new NativeEventLoop(account, "another_account")) {
            throw new AssertionError("a different account opened the same storage");
        } catch (NewIMException expected) {
            require(expected.getStatus() == 6, "storage rejects another account");
        }
    }

    private void verifyLifecycle() throws Exception {
        Intent activity = new Intent(getTargetContext(), LifecycleActivity.class)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
        Activity screen = startActivitySync(activity);
        LinkedBlockingQueue<DeviceLifecycle.Change> events = new LinkedBlockingQueue<>();
        DeviceLifecycle monitor = new DeviceLifecycle(getTargetContext(), events::add);
        boolean wifiEnabled = !"0".equals(shell("settings get global wifi_on").trim());
        boolean dataEnabled = !"0".equals(shell("settings get global mobile_data").trim());
        boolean legacyIdle = Build.VERSION.SDK_INT < 24;
        boolean enableIdle = legacyIdle && "0".equals(shell("dumpsys deviceidle enabled").trim());
        String leaveIdle = legacyIdle ? "dumpsys deviceidle step" : "cmd deviceidle unforce";
        try {
            if (enableIdle) shell("dumpsys deviceidle enable");
            runOnMainSync(monitor::start);
            expect(events, DeviceLifecycle.Change.AVAILABLE, "foreground");
            if (Build.VERSION.SDK_INT >= 24) {
                verifyLossBeforeSystemUpdate(monitor, events);
            }
            runOnMainSync(() -> require(screen.moveTaskToBack(true), "move app to background"));
            expect(events, DeviceLifecycle.Change.LOST, "background");
            runOnMainSync(() -> getTargetContext().startActivity(activity));
            expect(events, DeviceLifecycle.Change.AVAILABLE, "return to foreground");

            shell(legacyIdle ? "dumpsys deviceidle force-idle" : "cmd deviceidle force-idle");
            expect(events, DeviceLifecycle.Change.LOST, "Doze");
            shell(leaveIdle);
            expect(events, DeviceLifecycle.Change.AVAILABLE, "exit Doze");

            shell("svc wifi disable");
            shell("svc data disable");
            expect(events, DeviceLifecycle.Change.LOST, "network disconnected");
            restoreConnectivity(wifiEnabled, dataEnabled);
            expect(events, DeviceLifecycle.Change.AVAILABLE, "network recovered");
        } finally {
            runOnMainSync(monitor::close);
            shell(leaveIdle);
            if (enableIdle) shell("dumpsys deviceidle disable");
            restoreConnectivity(wifiEnabled, dataEnabled);
            runOnMainSync(screen::finish);
        }
    }

    private void verifyLossBeforeSystemUpdate(DeviceLifecycle monitor,
                                              LinkedBlockingQueue<DeviceLifecycle.Change> events)
            throws InterruptedException {
        ConnectivityManager connectivity = getTargetContext().getSystemService(ConnectivityManager.class);
        Network network = connectivity.getActiveNetwork();
        require(network != null, "missing foreground network");
        NetworkCapabilities capabilities = connectivity.getNetworkCapabilities(network);
        require(capabilities != null, "missing foreground capabilities");

        // Keep the system snapshot connected while the callback reports a loss.
        monitor.onLost(network);
        monitor.onCapabilitiesChanged(network, capabilities);
        expect(events, DeviceLifecycle.Change.LOST, "loss before system snapshot changes");
        runOnMainSync(() -> require(events.isEmpty(), "late capabilities restored a lost network"));

        monitor.onAvailable(network);
        monitor.onCapabilitiesChanged(network, capabilities);
        expect(events, DeviceLifecycle.Change.AVAILABLE, "new default network callback");
    }

    private void restoreConnectivity(boolean wifiEnabled, boolean dataEnabled) throws Exception {
        if (wifiEnabled) {
            shell("svc wifi enable");
        }
        if (dataEnabled) {
            shell("svc data enable");
        }
    }

    private String shell(String command) throws Exception {
        try (InputStream input = new ParcelFileDescriptor.AutoCloseInputStream(
                getUiAutomation().executeShellCommand(command))) {
            ByteArrayOutputStream output = new ByteArrayOutputStream();
            byte[] bytes = new byte[1024];
            int count;
            while ((count = input.read(bytes)) != -1) {
                output.write(bytes, 0, count);
            }
            return new String(output.toByteArray(), StandardCharsets.UTF_8);
        }
    }

    private static void expect(LinkedBlockingQueue<DeviceLifecycle.Change> events,
                               DeviceLifecycle.Change expected, String description) throws InterruptedException {
        long deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(20);
        DeviceLifecycle.Change change;
        do {
            long remaining = Math.max(0, deadline - System.nanoTime());
            change = events.poll(remaining, TimeUnit.NANOSECONDS);
        } while (change == DeviceLifecycle.Change.CHANGED);
        require(change == expected, description + " expected " + expected + " got " + change);
    }

    private static void require(boolean condition, String problem) {
        if (!condition) {
            throw new AssertionError(problem);
        }
    }
}
