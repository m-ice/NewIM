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
final class DeviceLifecycle extends ConnectivityManager.NetworkCallback
        implements AutoCloseable, DefaultLifecycleObserver {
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
    private final BroadcastReceiver receiver = new BroadcastReceiver() {
        @Override
        public void onReceive(Context context, Intent intent) {
            refresh();
        }
    };

    private boolean started;
    private boolean closed;
    private Network defaultNetwork;
    private boolean hasInternet;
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
                connectivity.registerDefaultNetworkCallback(this);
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
    public void onAvailable(Network network) {
        main.post(() -> {
            if (!started || network.equals(defaultNetwork)) {
                return;
            }
            defaultNetwork = network;
            hasInternet = false;
            // Only API 26+ guarantees a capabilities callback after onAvailable.
            if (Build.VERSION.SDK_INT < 26) {
                hasInternet = supportsInternet(connectivity.getNetworkCapabilities(network));
                refresh();
            }
        });
    }

    @Override
    public void onCapabilitiesChanged(Network network, NetworkCapabilities capabilities) {
        boolean available = supportsInternet(capabilities);
        main.post(() -> {
            if (started && network.equals(defaultNetwork)) {
                hasInternet = available;
                refresh();
            }
        });
    }

    @Override
    public void onLost(Network network) {
        main.post(() -> {
            // A synchronous lookup can still return the network just lost.
            if (started && network.equals(defaultNetwork)) {
                defaultNetwork = null;
                hasInternet = false;
                refresh();
            }
        });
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
            connectivity.unregisterNetworkCallback(this);
        }
        app.unregisterReceiver(receiver);
        main.removeCallbacksAndMessages(null);
        defaultNetwork = null;
        hasInternet = false;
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
        if (Build.VERSION.SDK_INT >= 24) {
            return hasInternet ? defaultNetwork : null;
        }
        Network network = connectivity.getActiveNetwork();
        return network != null && supportsInternet(connectivity.getNetworkCapabilities(network)) ? network : null;
    }

    private static boolean supportsInternet(NetworkCapabilities capabilities) {
        // The gateway can be on a private network without Android's public validation probe.
        return capabilities != null && capabilities.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET);
    }

    private static void requireMainThread() {
        if (Looper.myLooper() != Looper.getMainLooper()) {
            throw new IllegalStateException("NewIM lifecycle requires the main thread");
        }
    }
}
