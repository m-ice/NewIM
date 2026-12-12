package io.newim.flutter;

import android.content.Context;
import android.content.Intent;
import android.os.Handler;
import android.os.Looper;

import java.io.IOException;
import java.net.URI;
import java.util.HashMap;
import java.util.Locale;
import java.util.Map;
import java.util.concurrent.ArrayBlockingQueue;
import java.util.concurrent.ExecutionException;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicInteger;

import io.flutter.embedding.engine.plugins.FlutterPlugin;
import io.flutter.embedding.engine.plugins.activity.ActivityAware;
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding;
import io.flutter.plugin.common.EventChannel;
import io.flutter.plugin.common.MethodCall;
import io.flutter.plugin.common.MethodChannel;
import io.flutter.plugin.common.PluginRegistry;
import io.newim.android.NewIMException;
import io.newim.android.NewIMNotifications;
import io.newim.android.NewIMSession;

public final class NewIMFlutterPlugin implements FlutterPlugin, ActivityAware {
    private static final int VERSION = 1;
    private final PluginRegistry.NewIntentListener newIntent = this::notification;
    private ActivityPluginBinding activity;
    private Engine engine;
    private Authorization authorization;

    /** Bind credentials to the HTTPS origin authorized by the host. */
    public void setCredentialProvider(URI gateway, NewIMSession.CredentialProvider provider) {
        Authorization value = new Authorization(origin(gateway), provider);
        authorization = value;
        if (engine != null) engine.authorization = value;
    }

    /** Forward an authorized Firebase token from the host. It remains in the platform SDK. */
    public void setFcmToken(String token) {
        if (engine != null) engine.setToken(token);
    }

    /** Forward system notification permission to this engine's current and future sessions. */
    public void setFcmRegistrationAllowed(boolean allowed) {
        if (engine != null) engine.setFcmPermission(allowed);
    }

    @Override
    public void onAttachedToEngine(FlutterPluginBinding binding) {
        engine = new Engine(binding, authorization);
    }

    @Override
    public void onDetachedFromEngine(FlutterPluginBinding binding) {
        detachActivity();
        engine.detach();
        engine = null;
    }

    @Override
    public void onAttachedToActivity(ActivityPluginBinding binding) {
        activity = binding;
        binding.addOnNewIntentListener(newIntent);
        notification(binding.getActivity().getIntent());
    }

    @Override
    public void onReattachedToActivityForConfigChanges(ActivityPluginBinding binding) {
        activity = binding;
        binding.addOnNewIntentListener(newIntent);
    }

    @Override
    public void onDetachedFromActivityForConfigChanges() {
        detachActivity();
    }

    @Override
    public void onDetachedFromActivity() {
        detachActivity();
    }

    private void detachActivity() {
        if (activity != null) {
            activity.removeOnNewIntentListener(newIntent);
            activity = null;
        }
    }

    private boolean notification(Intent intent) {
        if (engine == null || NewIMNotifications.syncMarker(intent) == null) return false;
        engine.notification();
        return true;
    }

    private static final class Engine implements MethodChannel.MethodCallHandler, EventChannel.StreamHandler {
        private final MethodChannel methods;
        private final EventChannel events;
        private final Context context;
        private final Handler main = new Handler(Looper.getMainLooper());
        private final ExecutorService worker = Executors.newSingleThreadExecutor(
                task -> new Thread(task, "newim-flutter"));
        private final AtomicInteger pendingFcmRevocations = new AtomicInteger();
        private volatile boolean detached;
        private volatile Account current;
        private volatile Authorization authorization;
        private EventChannel.EventSink sink;
        // Token and launch-marker processing share the account executor.
        private String token;
        private Boolean fcmAllowed;
        private boolean notificationPending;

        Engine(FlutterPluginBinding binding, Authorization authorization) {
            this.authorization = authorization;
            context = binding.getApplicationContext();
            methods = new MethodChannel(binding.getBinaryMessenger(), "io.newim/flutter/session");
            events = new EventChannel(binding.getBinaryMessenger(), "io.newim/flutter/events");
            methods.setMethodCallHandler(this);
            events.setStreamHandler(this);
        }

        @Override
        public void onListen(Object arguments, EventChannel.EventSink listener) {
            sink = listener;
            HashMap<String, Object> ready = new HashMap<>();
            ready.put("version", VERSION);
            ready.put("type", "stream_ready");
            listener.success(ready);
        }

        @Override
        public void onCancel(Object arguments) {
            sink = null;
            if (!detached) worker.execute(() -> {
                if (current != null) close(current);
            });
        }

        @Override
        public void onMethodCall(MethodCall call, MethodChannel.Result result) {
            if (detached) {
                result.error("closed", null, null);
                return;
            }
            if (!(call.arguments instanceof Map)) {
                result.error("invalid_input", null, null);
                return;
            }
            Map<?, ?> args = (Map<?, ?>) call.arguments;
            if (!Integer.valueOf(VERSION).equals(args.get("version"))) {
                result.error("unsupported_version", null, null);
                return;
            }
            worker.execute(() -> {
                try {
                    String id = string(args, "session");
                    if (id.isEmpty() || id.length() > 64) throw new Failure("invalid_input");
                    String body = perform(call.method, id, args);
                    Map<String, Object> reply = envelope(id, body);
                    main.post(() -> {
                        if (!detached) result.success(reply);
                    });
                } catch (Exception error) {
                    String code = code(error);
                    main.post(() -> {
                        if (!detached) result.error(code, null, null);
                    });
                }
            });
        }

        private String perform(String method, String id, Map<?, ?> args) throws Exception {
            if (detached) throw new Failure("closed");
            if (method.equals("open")) {
                open(id, string(args, "origin"), string(args, "account"));
                return null;
            }
            Account account = current;
            if (method.equals("close")) {
                if (account != null && account.id.equals(id)) close(account);
                return null;
            }
            if (account == null || !account.id.equals(id)) throw new Failure("closed");
            NewIMSession sdk = account.sdk;
            switch (method) {
                case "selectConversation": await(sdk.selectConversation(optionalString(args, "conversationId"))); break;
                case "refreshDirectory": await(sdk.refreshDirectory()); break;
                case "getConversationSettings":
                    await(sdk.getConversationSettings(string(args, "requestId"), string(args, "conversationId")));
                    break;
                case "updateConversationSettings":
                    await(sdk.updateConversationSettings(string(args, "requestId"), string(args, "conversationId"),
                            string(args, "expectedVersion"), optionalBoolean(args, "pinned"),
                            optionalBoolean(args, "muted"), optionalString(args, "draft")));
                    break;
                case "friendRequest":
                    await(sdk.friendRequest(string(args, "requestId"), string(args, "requestJson")));
                    break;
                case "syncFriends":
                    await(sdk.syncFriends(string(args, "requestId"),
                            Boolean.TRUE.equals(optionalBoolean(args, "refresh")), limit(args)));
                    break;
                case "listCachedFriends":
                    await(sdk.listCachedFriends(string(args, "requestId"), string(args, "collection"),
                            optionalString(args, "afterId"), optionalString(args, "afterRequestId"), limit(args)));
                    break;
                case "send": await(sdk.send(string(args, "frame"))); break;
                case "resumeSend": await(sdk.resumeSend(string(args, "clientId"))); break;
                case "dismissSend": await(sdk.dismissSend(string(args, "clientId"))); break;
                case "resume":
                    await(sdk.resume());
                    if (detached || pendingFcmRevocations.get() != 0) break;
                    if (fcmAllowed != null) auxiliary(account, () -> sdk.setFcmNotificationPermission(fcmAllowed));
                    if (token != null && canForwardFcmToken()) {
                        auxiliary(account, () -> sdk.setFcmToken(token));
                    }
                    break;
                case "logout":
                    Object wait = args.get("waitForPushCleanup");
                    if (wait != null && !(wait instanceof Boolean)) throw new Failure("invalid_input");
                    account.ready = false;
                    if (Boolean.TRUE.equals(wait)) {
                        if (!await(sdk.logoutAndWaitForPushCleanup())) throw new Failure("push_cleanup_unconfirmed");
                    } else {
                        await(sdk.logout());
                    }
                    break;
                case "enablePushRegistration": await(sdk.enableFcmRegistration()); break;
                case "disablePushRegistration": await(sdk.disableFcmRegistration()); break;
                case "syncFromNotification": await(sdk.syncFromNotification(string(args, "marker"))); break;
                case "listConversations":
                    return read(account, "conversations",
                            () -> sdk.listConversations(optionalString(args, "after"), limit(args),
                                    Boolean.TRUE.equals(optionalBoolean(args, "pinnedFirst"))));
                case "listMessages":
                    return read(account, "messages",
                            () -> sdk.listMessages(string(args, "conversationId"), optionalString(args, "after"), limit(args)));
                case "listPending":
                    return read(account, "pending",
                            () -> sdk.listPending(optionalString(args, "after"), limit(args)));
                default: throw new Failure("unsupported_method");
            }
            return null;
        }

        private void open(String id, String origin, String username) throws Exception {
            if (current != null) throw new Failure("busy");
            URI requested = origin(URI.create(origin));
            Authorization credentials = authorization;
            if (credentials == null || !credentials.origin.equals(requested)) {
                throw new Failure("credentials_unavailable");
            }
            Account account = new Account(id);
            current = account;
            try {
                account.sdk = NewIMSession.open(context, requested, username, credentials.provider,
                        event -> receive(account, event));
                if (!detached && fcmAllowed != null && (!fcmAllowed || pendingFcmRevocations.get() == 0)) {
                    await(account.sdk.setFcmNotificationPermission(fcmAllowed));
                }
                if (token != null && canForwardFcmToken()) await(account.sdk.setFcmToken(token));
            } catch (Exception failure) {
                close(account);
                throw failure;
            }
        }

        private void close(Account account) {
            if (account.sdk != null) account.sdk.close();
            if (current == account) current = null;
        }

        private String read(Account account, String type, Command request) throws Exception {
            Page page = new Page(type);
            account.read = page;
            try {
                await(request.submit());
                String body = page.result.poll(10, TimeUnit.SECONDS);
                if (body == null) {
                    close(account);
                    throw new Failure("invalid_response");
                }
                return body;
            } finally {
                account.read = null;
            }
        }

        private void receive(Account account, NewIMSession.Event event) {
            if (detached || current != account) return;
            String type = event.getType();
            if (type.equals("authorization_pending") && !account.ready) return;
            Page page = account.read;
            if (page != null && page.type.equals(type)) {
                page.result.offer(event.getJson());
                return;
            }
            if (sink != null) sink.success(envelope(account.id, event.getJson()));
            if (type.equals("ready")) {
                account.ready = true;
                worker.execute(() -> flushNotification(account));
            } else if (type.equals("unavailable") || type.equals("authorization_pending")) {
                account.ready = false;
            }
        }

        private boolean canForwardFcmToken() {
            return !detached && pendingFcmRevocations.get() == 0 && !Boolean.FALSE.equals(fcmAllowed);
        }

        void setToken(String value) {
            if (detached) return;
            worker.execute(() -> {
                if (!canForwardFcmToken()) return;
                token = value;
                Account account = current;
                if (account != null) auxiliary(account, () -> account.sdk.setFcmToken(value));
            });
        }

        void setFcmPermission(boolean allowed) {
            if (detached) return;
            if (!allowed) pendingFcmRevocations.incrementAndGet();
            worker.execute(() -> {
                if (!allowed) {
                    token = null;
                    pendingFcmRevocations.decrementAndGet();
                }
                if (Boolean.valueOf(allowed).equals(fcmAllowed)) return;
                fcmAllowed = allowed;
                Account account = current;
                if (account != null) auxiliary(account, () -> account.sdk.setFcmNotificationPermission(allowed));
            });
        }

        void notification() {
            if (detached) return;
            worker.execute(() -> {
                notificationPending = true;
                Account account = current;
                if (account != null) flushNotification(account);
            });
        }

        private void flushNotification(Account account) {
            if (!notificationPending || current != account || !account.ready) return;
            notificationPending = false;
            auxiliary(account, () -> account.sdk.syncFromNotification("sync"));
        }

        private void auxiliary(Account account, Command request) {
            try {
                await(request.submit());
            } catch (Exception error) {
                main.post(() -> {
                    if (!detached && current == account && sink != null) {
                        sink.success(envelope(account.id, "{\"type\":\"adapter_error\",\"status\":-1}"));
                    }
                });
            }
        }

        void detach() {
            detached = true;
            methods.setMethodCallHandler(null);
            events.setStreamHandler(null);
            sink = null;
            worker.execute(() -> {
                if (current != null) close(current);
                authorization = null;
                token = null;
            });
            worker.shutdown();
        }
    }

    private static URI origin(URI uri) {
        String path = uri.getRawPath();
        int port = uri.getPort();
        if (!"https".equalsIgnoreCase(uri.getScheme()) || uri.getHost() == null
                || uri.getRawUserInfo() != null || uri.getRawQuery() != null || uri.getRawFragment() != null
                || !("".equals(path) || "/".equals(path)) || port == 0 || port > 65535) {
            throw new Failure("invalid_input");
        }
        String host = uri.getHost().toLowerCase(Locale.ROOT);
        return URI.create("https://" + host + (port > 0 && port != 443 ? ":" + port : ""));
    }

    private static final class Authorization {
        final URI origin;
        final NewIMSession.CredentialProvider provider;

        Authorization(URI origin, NewIMSession.CredentialProvider provider) {
            this.origin = origin;
            this.provider = provider;
        }
    }

    private interface Command {
        Future<Void> submit();
    }

    private static final class Account {
        final String id;
        NewIMSession sdk;
        volatile Page read;
        volatile boolean ready;

        Account(String id) { this.id = id; }
    }

    private static final class Page {
        final String type;
        final ArrayBlockingQueue<String> result = new ArrayBlockingQueue<>(1);

        Page(String type) { this.type = type; }
    }

    private static Map<String, Object> envelope(String id, String body) {
        HashMap<String, Object> value = new HashMap<>();
        value.put("version", VERSION);
        value.put("session", id);
        value.put("body", body);
        return value;
    }

    private static <T> T await(Future<T> completion) throws Exception {
        try {
            return completion.get();
        } catch (ExecutionException failure) {
            if (failure.getCause() instanceof Exception) throw (Exception) failure.getCause();
            throw new Failure("internal_failure");
        } catch (InterruptedException failure) {
            Thread.currentThread().interrupt();
            throw new Failure("closed");
        }
    }

    private static String optionalString(Map<?, ?> args, String name) {
        Object value = args.get(name);
        if (value == null || value instanceof String) return (String) value;
        throw new Failure("invalid_input");
    }

    private static Boolean optionalBoolean(Map<?, ?> args, String name) {
        Object value = args.get(name);
        if (value == null || value instanceof Boolean) return (Boolean) value;
        throw new Failure("invalid_input");
    }

    private static String string(Map<?, ?> args, String name) {
        String value = optionalString(args, name);
        if (value == null) throw new Failure("invalid_input");
        return value;
    }

    private static int limit(Map<?, ?> args) {
        Object value = args.get("limit");
        if (value instanceof Integer) return (Integer) value;
        throw new Failure("invalid_input");
    }

    private static String code(Exception failure) {
        if (failure instanceof Failure) return failure.getMessage();
        if (failure instanceof IllegalArgumentException) return "invalid_input";
        if (failure instanceof IOException) return "store_unavailable";
        if (failure instanceof NewIMException) {
            switch (((NewIMException) failure).getStatus()) {
                case NewIMException.INVALID_INPUT: return "invalid_input";
                case NewIMException.CLOSED: return "closed";
                case NewIMException.BUSY: return "busy";
                case NewIMException.STORE_UNAVAILABLE: return "store_unavailable";
                default: return "internal_failure";
            }
        }
        return "internal_failure";
    }

    private static final class Failure extends RuntimeException {
        Failure(String code) { super(code); }
    }
}
