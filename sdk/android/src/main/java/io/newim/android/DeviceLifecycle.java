package io.newim.android;

import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.net.ConnectivityManager;
import android.net.Network;
import android.net.NetworkCapabilities;
import android.os.Build;
import android.os.Handler;
import android.os.Looper;
import android.os.PowerManager;

import androidx.lifecycle.DefaultLifecycleObserver;
import androidx.lifecycle.Lifecycle;
import androidx.lifecycle.LifecycleOwner;
import androidx.lifecycle.ProcessLifecycleOwner;

/** Observes Android state on the main thread and reports only effective network changes. */
final class DeviceLifecycle implements AutoCloseable, DefaultLifecycleObserver {
    enum Change {
        AVAILABLE("network_available"), CHANGED("network_changed"), LOST("network_lost");

        final String event;

        Change(String event) {
            this.event = event;
        }
    }

    interface Listener {
        void onChange(Change change);
    }

    private final Context app;
    private final Handler main = new Handler(Looper.getMainLooper());
    private final ConnectivityManager connectivity;
    private final PowerManager power;
    private final Lifecycle lifecycle;
    private final Listener listener;
    private final Runnable refreshOnMain = this::refresh;
    private final ConnectivityManager.NetworkCallback callback = new ConnectivityManager.NetworkCallback() {
        @Override
        public void onAvailable(Network network) {
            main.post(refreshOnMain);
        }

        @Override
        public void onLost(Network network) {
            main.post(refreshOnMain);
        }

        @Override
        public void onCapabilitiesChanged(Network network, NetworkCapabilities capabilities) {
            main.post(refreshOnMain);
        }
    };
    private final BroadcastReceiver receiver = new BroadcastReceiver() {
        @Override
        public void onReceive(Context context, Intent intent) {
            refresh();
        }
    };

    private boolean started;
    private boolean closed;
    private Network active;

    DeviceLifecycle(Context context, Listener listener) {
        app = context.getApplicationContext();
        connectivity = app.getSystemService(ConnectivityManager.class);
        power = app.getSystemService(PowerManager.class);
        lifecycle = ProcessLifecycleOwner.get().getLifecycle();
        this.listener = listener;
    }

    void start() {
        requireMainThread();
        if (closed || started) {
            return;
        }
        IntentFilter changes = new IntentFilter(PowerManager.ACTION_DEVICE_IDLE_MODE_CHANGED);
        if (Build.VERSION.SDK_INT < 24) {
            changes.addAction(ConnectivityManager.CONNECTIVITY_ACTION);
        }
        if (Build.VERSION.SDK_INT >= 33) {
            app.registerReceiver(receiver, changes, Context.RECEIVER_NOT_EXPORTED);
        } else {
            app.registerReceiver(receiver, changes);
        }
        try {
            if (Build.VERSION.SDK_INT >= 24) {
                connectivity.registerDefaultNetworkCallback(callback);
            }
        } catch (RuntimeException error) {
            app.unregisterReceiver(receiver);
            throw error;
        }
        started = true;
        lifecycle.addObserver(this);
        refresh();
    }

    @Override
    public void onStart(LifecycleOwner owner) {
        refresh();
    }

    @Override
    public void onStop(LifecycleOwner owner) {
        refresh();
    }

    @Override
    public void close() {
        requireMainThread();
        closed = true;
        if (!started) {
            return;
        }
        started = false;
        lifecycle.removeObserver(this);
        if (Build.VERSION.SDK_INT >= 24) {
            connectivity.unregisterNetworkCallback(callback);
        }
        app.unregisterReceiver(receiver);
        main.removeCallbacks(refreshOnMain);
        active = null;
    }

    private void refresh() {
        if (!started) {
            return;
        }
        Network next = network();
        if (active == null ? next == null : active.equals(next)) {
            return;
        }
        Change change = next == null ? Change.LOST : active == null ? Change.AVAILABLE : Change.CHANGED;
        active = next;
        listener.onChange(change);
    }

    private Network network() {
        if (!lifecycle.getCurrentState().isAtLeast(Lifecycle.State.STARTED) || power.isDeviceIdleMode()) {
            return null;
        }
        Network network = connectivity.getActiveNetwork();
        NetworkCapabilities capabilities = network == null ? null : connectivity.getNetworkCapabilities(network);
        // The gateway can be on a private network without Android's public validation probe.
        return capabilities != null && capabilities.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
                ? network : null;
    }

    private static void requireMainThread() {
        if (Looper.myLooper() != Looper.getMainLooper()) {
            throw new IllegalStateException("NewIM lifecycle requires the main thread");
        }
    }
}
