package io.newim.android;

import android.content.Context;
import android.os.Handler;
import android.os.Looper;

import org.json.JSONException;
import org.json.JSONObject;

import java.io.File;
import java.io.IOException;
import java.net.URI;
import java.util.HashMap;
import java.util.Map;
import java.util.Objects;
import java.util.concurrent.ExecutionException;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import java.util.concurrent.FutureTask;
import java.util.concurrent.ScheduledThreadPoolExecutor;
import java.util.concurrent.TimeUnit;

import io.netty.channel.nio.NioEventLoopGroup;
import okhttp3.Call;

/** One account at one gateway origin. Events are delivered on the Android main thread. */
public final class NewIMSession implements AutoCloseable {
    @FunctionalInterface
    public interface CredentialProvider {
        /** Called off the main thread. Return a current bearer for this account. */
        Credential get(String account, String cause) throws Exception;
    }

    @FunctionalInterface
    public interface Listener {
        void onEvent(Event event);
    }

    public static final class Credential {
        private final String bearer;
        private final long expiresAtMs;

        public Credential(String bearer, long expiresAtMs) {
            if (bearer == null || bearer.isEmpty() || bearer.length() > 8192) {
                throw new IllegalArgumentException("Invalid NewIM bearer");
            }
            for (int i = 0; i < bearer.length(); i++) {
                if (bearer.charAt(i) < 33 || bearer.charAt(i) > 126) {
                    throw new IllegalArgumentException("Invalid NewIM bearer");
                }
            }
            this.bearer = bearer;
            this.expiresAtMs = expiresAtMs;
        }
    }

    public static final class Event {
        private final String type;
        private final String json;

        private Event(String type, String json) {
            this.type = type;
            this.json = json;
        }

        public String getType() { return type; }
        public String getJson() { return json; }
    }

    private static final class LogoutResult extends FutureTask<Boolean> implements FcmPush.LogoutWaiter {
        private Boolean confirmed;
        private Future<?> timeout;
        private boolean submitted;

        LogoutResult() {
            super(() -> false);
        }

        @Override
        public void complete(boolean confirmed) {
            this.confirmed = confirmed;
            if (timeout != null) timeout.cancel(false);
            if (submitted) set(confirmed);
        }

        void submitted() {
            submitted = true;
            if (confirmed != null) set(confirmed);
        }

        void failed(Exception failure) {
            setException(failure);
        }
    }

    private final Handler main = new Handler(Looper.getMainLooper());
    private final ScheduledThreadPoolExecutor worker;
    private final ExecutorService authWorker;
    private final NativeEventLoop nativeLoop;
    private final HttpTransport http;
    private final FcmPush push;
    private final DeviceLifecycle lifecycle;
    private final ServerOrigin origin;
    private final String account;
    private final CredentialProvider credentials;
    private final Listener listener;

    // Session operations and asynchronous completions are serialized on worker.
    private final Map<String, Runnable> requests = new HashMap<>();
    private Credential credential;
    private String credentialOperation;
    private NioEventLoopGroup socketGroup;
    private GatewaySocket socket;
    private String socketOperation;
    private Future<?> shutdown;
    private volatile boolean closing;

    /** Opens app-private storage. Call from a background thread to avoid disk I/O on the UI thread. */
    public static NewIMSession open(Context context, URI server, String account,
                                    CredentialProvider credentials, Listener listener) throws IOException {
        return open(context, server, account, credentials, listener, null);
    }

    static NewIMSession open(Context context, URI server, String account, CredentialProvider credentials,
                             Listener listener, HttpTransport transport) throws IOException {
        return new NewIMSession(context.getApplicationContext(), new ServerOrigin(server),
                Objects.requireNonNull(account), Objects.requireNonNull(credentials),
                Objects.requireNonNull(listener), transport);
    }

    private NewIMSession(Context app, ServerOrigin origin, String account, CredentialProvider credentials,
                         Listener listener, HttpTransport transport) throws IOException {
        this.origin = origin;
        this.account = account;
        this.credentials = credentials;
        this.listener = listener;
        File base = app.getNoBackupFilesDir().getCanonicalFile();
        File directory = origin.accountDirectory(base, account);
        nativeLoop = new NativeEventLoop(directory, account);
        FcmRegistration registration;
        try {
            registration = new FcmRegistration(directory);
        } catch (IOException failure) {
            nativeLoop.close();
            throw failure;
        }
        http = transport == null ? new HttpTransport() : transport;
        push = new FcmPush(registration, http, origin, this::post, new FcmPush.Listener() {
            @Override
            public void event(String type) {
                notifyListener(NewIMSession.event(type));
            }

            @Override
            public void rejected(String operation) {
                rejectAuxiliaryCredential(operation);
            }
        });
        worker = new ScheduledThreadPoolExecutor(1, work -> new Thread(work, "newim-session"));
        worker.setRemoveOnCancelPolicy(true);
        worker.setContinueExistingPeriodicTasksAfterShutdownPolicy(false);
        authWorker = Executors.newSingleThreadExecutor(work -> new Thread(work, "newim-credentials"));
        lifecycle = new DeviceLifecycle(app, change -> post(event(change.event)));
        worker.scheduleWithFixedDelay(() -> {
            if (credential != null && credential.expiresAtMs <= System.currentTimeMillis()) {
                clearCredential();
                notifyListener(event("authorization_pending"));
            }
            deliver(event("tick"));
            push.synchronize();
        }, 1, 1, TimeUnit.SECONDS);
        main.post(() -> {
            if (!closing) {
                try {
                    lifecycle.start();
                } catch (RuntimeException unavailable) {
                    notifyListener(event("adapter_error", "status", -1));
                }
            }
        });
    }

    public Future<Void> selectConversation(String conversationId) {
        return submit(event("select_conversation", "conversationId", conversationId));
    }

    public Future<Void> refreshDirectory() { return submit(event("refresh_directory")); }

    /** A completed future means the local operation finished. A server ACK arrives as send_ack. */
    public Future<Void> send(String frame) { return submit(event("queue_send", "body", frame)); }

    public Future<Void> resumeSend(String clientId) {
        return submit(event("resume_send", "clientId", clientId));
    }

    public Future<Void> dismissSend(String clientId) {
        return submit(event("dismiss_send", "clientId", clientId));
    }

    public Future<Void> listConversations(String after, int limit) {
        return list("list_conversations", null, after, limit);
    }

    public Future<Void> listConversations(String after, int limit, boolean pinnedFirst) {
        if (!pinnedFirst) return listConversations(after, limit);
        return submit(event("list_conversations", "after", after, "limit", limit, "pinnedFirst", true));
    }

    public Future<Void> getConversationSettings(String requestId, String conversationId) {
        return submit(event("get_conversation_settings", "requestId", requestId, "conversationId", conversationId));
    }

    public Future<Void> updateConversationSettings(String requestId, String conversationId,
            String expectedVersion, Boolean pinned, Boolean muted, String draft) {
        return submit(event("update_conversation_settings", "requestId", requestId, "conversationId", conversationId,
                "expectedVersion", expectedVersion, "pinned", pinned, "muted", muted, "draft", draft));
    }

    /** The request object uses the native friend operation fields. Results arrive through the listener. */
    public Future<Void> friendRequest(String requestId, String requestJson) {
        try {
            return submit(event("friend_request", "requestId", requestId, "request", new JSONObject(requestJson)));
        } catch (JSONException invalid) {
            throw new IllegalArgumentException("Invalid NewIM friend request");
        }
    }

    public Future<Void> syncFriends(String requestId, boolean refresh, Integer limit) {
        return submit(event("sync_friends", "requestId", requestId, "refresh", refresh, "limit", limit));
    }

    public Future<Void> listCachedFriends(String requestId, String collection, String afterId,
            String afterRequestId, int limit) {
        return submit(event("list_cached_friends", "requestId", requestId, "collection", collection,
                "afterId", afterId, "afterRequestId", afterRequestId, "limit", limit));
    }

    public Future<Void> listMessages(String conversationId, String after, int limit) {
        return list("list_messages", conversationId, after, limit);
    }

    public Future<Void> listPending(String after, int limit) {
        return list("list_pending", null, after, limit);
    }

    public Future<Void> syncFromNotification(String marker) {
        return submit(event("notification", "marker", marker));
    }

    public synchronized Future<Void> resume() {
        requireOpen();
        return worker.submit(() -> {
            step(event("resume"));
            push.resume();
            return null;
        });
    }

    public Future<Void> takeMetrics() { return submit(event("take_metrics")); }

    /** Pass the current Firebase token, including updates from onNewToken. */
    public synchronized Future<Void> setFcmToken(String token) {
        requireOpen();
        String validated = FcmRegistration.requireToken(token);
        return worker.submit(() -> {
            push.setToken(validated);
            return null;
        });
    }

    /** Updates OS notification permission independently of the saved account preference. */
    public synchronized Future<Void> setFcmNotificationPermission(boolean allowed) {
        requireOpen();
        return worker.submit(() -> {
            push.setPermission(allowed);
            return null;
        });
    }

    /** Reenables push after the application has authorized notification delivery. */
    public synchronized Future<Void> enableFcmRegistration() {
        requireOpen();
        return worker.submit(() -> {
            push.enable();
            return null;
        });
    }

    /** Persists opt-out. Server confirmation arrives as push_unregistered. */
    public synchronized Future<Void> disableFcmRegistration() {
        requireOpen();
        return worker.submit(() -> {
            push.disable();
            return null;
        });
    }

    public synchronized Future<Void> logout() {
        requireOpen();
        return worker.submit(() -> {
            logoutOnWorker(null);
            return null;
        });
    }

    /** Pending callers share the same cleanup result / 等待中的调用共用同一次退订结果。 */
    public synchronized Future<Boolean> logoutAndWaitForPushCleanup() {
        requireOpen();
        LogoutResult result = new LogoutResult();
        worker.execute(() -> {
            try {
                if (logoutOnWorker(result)) {
                    synchronized (this) {
                        if (!closing) {
                            result.timeout = worker.schedule(() -> push.expireLogoutCleanup(result),
                                    12, TimeUnit.SECONDS);
                        }
                    }
                    if (result.timeout == null) push.expireLogoutCleanup(result);
                }
                result.submitted();
            } catch (Exception failure) {
                result.failed(failure);
                push.expireLogoutCleanup(result);
            }
        });
        return result;
    }

    private boolean logoutOnWorker(FcmPush.LogoutWaiter waiter) throws JSONException {
        try {
            return push.logout(waiter);
        } finally {
            clearCredential();
            step(event("logout"));
        }
    }

    @Override
    public void close() {
        Future<?> complete;
        synchronized (this) {
            if (shutdown == null) {
                closing = true;
                shutdown = worker.submit(this::release);
                worker.shutdown();
                main.post(lifecycle::close);
            }
            complete = shutdown;
        }
        boolean interrupted = false;
        try {
            while (true) {
                try {
                    complete.get();
                    return;
                } catch (InterruptedException waitAgain) {
                    interrupted = true;
                }
            }
        } catch (ExecutionException failure) {
            throw new IllegalStateException("NewIM session release failed", failure.getCause());
        } finally {
            if (interrupted) {
                Thread.currentThread().interrupt();
            }
        }
    }

    private void release() {
        try {
            for (Runnable cancel : requests.values()) {
                cancel.run();
            }
            requests.clear();
            clearCredential();
            push.close();
            closeSocket();
            if (socketGroup != null) {
                socketGroup.shutdownGracefully(0, 1, TimeUnit.SECONDS);
            }
            authWorker.shutdownNow();
            http.close();
        } finally {
            nativeLoop.close();
        }
    }

    private Future<Void> list(String type, String conversation, String after, int limit) {
        JSONObject input = event(type, "limit", limit);
        add(input, "after", after);
        add(input, "conversationId", conversation);
        return submit(input);
    }

    private synchronized Future<Void> submit(JSONObject input) {
        requireOpen();
        return worker.submit(() -> {
            step(input);
            return null;
        });
    }

    private void requireOpen() {
        if (closing) {
            throw new NewIMException(NewIMException.CLOSED);
        }
    }

    private void post(JSONObject input) {
        post(() -> deliver(input));
    }

    private synchronized void post(Runnable task) {
        if (!closing) {
            worker.execute(task);
        }
    }

    private void step(JSONObject input) throws JSONException {
        nativeLoop.step(input, this::perform);
    }

    private void deliver(JSONObject input) {
        try {
            step(input);
        } catch (NewIMException status) {
            notifyListener(event("adapter_error", "status", status.getStatus()));
        } catch (JSONException failure) {
            notifyListener(event("adapter_error", "status", -1));
        }
    }

    private void perform(JSONObject output) throws JSONException {
        String type = output.getString("type");
        switch (type) {
            case "credentials_required":
                if (credential != null) notifyListener(event("authorization_pending"));
                requestCredentials(output.getString("operation"), output.getString("cause"));
                break;
            case "http":
            case "metrics":
                requestHttp(output.has("operation") ? output.getString("operation") : null,
                        output.getString("method"), output.getString("path"), output.getString("body"));
                break;
            case "open_socket":
                openSocket(output.getString("operation"), output.getString("path"), output.getString("subprotocol"));
                break;
            case "subscribe":
                subscribe(output.getString("operation"), output.getString("body"));
                break;
            case "cancel":
                cancel(output.getString("operation"));
                break;
            default:
                notifyListener(output);
        }
    }

    private void requestCredentials(String operation, String cause) {
        clearCredential();
        Future<?> provider = authWorker.submit(() -> {
            try {
                Credential candidate = credentials.get(account, cause);
                post(() -> verifyCredential(operation, candidate));
            } catch (Exception failure) {
                post(() -> finishFailure(operation, "temporary"));
            }
        });
        requests.put(operation, () -> provider.cancel(true));
    }

    private void verifyCredential(String operation, Credential candidate) {
        if (!requests.containsKey(operation)) {
            return;
        }
        if (candidate == null || candidate.expiresAtMs <= System.currentTimeMillis()) {
            finishFailure(operation, "expired");
            return;
        }
        Call call = http.request(origin, "/api/v1/users/me", "GET", "", candidate.bearer);
        requests.put(operation, call::cancel);
        http.execute(call, 16 * 1024, (reply, failure) ->
                post(() -> finishCredential(operation, candidate, reply, failure)));
    }

    private void finishCredential(String operation, Credential candidate,
                                  HttpTransport.Result reply, String failure) {
        if (requests.remove(operation) == null) {
            return;
        }
        if (failure != null || reply.status != 200) {
            fail(operation, failure != null ? failure : reply.status == 401 ? "unauthorized" : "temporary");
            return;
        }
        try {
            JSONObject body = new JSONObject(reply.body);
            if (body.getInt("version") != 1 || !account.equals(body.getJSONObject("profile").getString("userId"))) {
                fail(operation, "unauthorized");
                return;
            }
            if (candidate.expiresAtMs <= System.currentTimeMillis()) {
                fail(operation, "expired");
                return;
            }
            credential = candidate;
            credentialOperation = operation;
            step(event("credentials", "operation", operation, "account", account,
                    "expiresAtMs", candidate.expiresAtMs, "verified", true));
            if (operation.equals(credentialOperation)) {
                push.authorize(operation, candidate.bearer, candidate.expiresAtMs);
            }
        } catch (JSONException malformed) {
            clearCredential();
            fail(operation, "protocol");
        } catch (NewIMException status) {
            clearCredential();
            notifyListener(event("adapter_error", "status", status.getStatus()));
        }
    }

    private void clearCredential() {
        credential = null;
        credentialOperation = null;
        push.clearAuthorization();
    }

    private boolean invalidateCredential(String operation) {
        if (operation == null) {
            return false;
        }
        boolean isCurrent = operation.equals(credentialOperation);
        if (isCurrent) {
            clearCredential();
        }
        push.invalidate(operation);
        return isCurrent;
    }

    private void rejectAuxiliaryCredential(String operation) {
        if (invalidateCredential(operation)) {
            deliver(event("credentials_rejected", "operation", operation, "verified", true));
            notifyListener(event("authorization_pending"));
        }
    }

    private void requestHttp(String operation, String method, String path, String body) {
        if (credential == null || credential.expiresAtMs <= System.currentTimeMillis()) {
            if (operation != null) {
                String reason = credential == null ? "unauthorized" : "expired";
                post(() -> fail(operation, reason));
            }
            return;
        }
        final Call call;
        try {
            call = http.request(origin, path, method, body, credential.bearer);
        } catch (IllegalArgumentException invalid) {
            if (operation != null) {
                post(() -> fail(operation, "protocol"));
            }
            return;
        }
        if (operation != null) {
            requests.put(operation, call::cancel);
        }
        String authorization = credentialOperation;
        boolean discardCancelledReply = ServerOrigin.isSettingsPath(path) || ServerOrigin.isFriendPath(path);
        http.execute(call, HttpTransport.MAX_BODY, (reply, failure) ->
                post(() -> finishHttp(operation, authorization, discardCancelledReply, reply, failure)));
    }

    private void finishHttp(String operation, String authorization, boolean discardCancelledReply,
            HttpTransport.Result reply, String failure) {
        boolean pending = operation != null && requests.remove(operation) != null;
        if (discardCancelledReply && !pending) return;
        boolean rejected = false;
        if (reply != null && reply.status == 401) {
            if (pending) {
                rejected = invalidateCredential(authorization);
            } else {
                rejectAuxiliaryCredential(authorization);
            }
        }
        if (pending) {
            if (failure != null) {
                fail(operation, failure);
            } else {
                deliver(event("http", "operation", operation, "status", reply.status,
                        "verified", true, "body", reply.body, "traceId", reply.trace));
            }
        }
        if (rejected) notifyListener(event("authorization_pending"));
    }

    private void finishFailure(String operation, String reason) {
        if (requests.remove(operation) != null) {
            fail(operation, reason);
        }
    }

    private void fail(String operation, String reason) {
        deliver(event("transport_failed", "operation", operation, "reason", reason));
    }

    private void openSocket(String operation, String path, String protocol) {
        closeSocket();
        if (credential == null || credential.expiresAtMs <= System.currentTimeMillis()) {
            post(() -> fail(operation, "expired"));
            return;
        }
        try {
            if (socketGroup == null) {
                socketGroup = GatewaySocket.newGroup();
            }
            socket = new GatewaySocket(socketGroup, origin.endpoint(path, true), protocol, credential.bearer,
                    socketListener(operation, protocol, credentialOperation));
            socketOperation = operation;
        } catch (RuntimeException unavailable) {
            post(() -> fail(operation, "temporary"));
        }
    }

    private GatewaySocket.Listener socketListener(String operation, String expectedProtocol, String authorization) {
        return new GatewaySocket.Listener() {
            @Override
            public void opened(String protocol) {
                post(() -> {
                    if (!operation.equals(socketOperation)) {
                        return;
                    }
                    if (!expectedProtocol.equals(protocol)) {
                        socketFailed(operation, "protocol");
                        return;
                    }
                    deliver(event("socket_opened", "operation", operation, "verified", true, "subprotocol", protocol));
                });
            }

            @Override
            public void frame(String body, Runnable processed) {
                post(() -> {
                    try {
                        if (operation.equals(socketOperation)) {
                            deliver(event("frame", "operation", operation, "body", body));
                        }
                    } finally {
                        processed.run();
                    }
                });
            }

            @Override
            public void closed(int code, String reason) {
                post(() -> {
                    boolean active = operation.equals(socketOperation);
                    boolean revoked = false;
                    if (code == 1008 && ("session_revoked".equals(reason) || "device_limit".equals(reason))) {
                        if (active) {
                            revoked = invalidateCredential(authorization);
                        } else {
                            rejectAuxiliaryCredential(authorization);
                        }
                    }
                    if (active) {
                        closeSocket();
                        deliver(event("socket_closed", "operation", operation, "code", code, "reason", reason));
                    }
                    if (revoked) notifyListener(event("authorization_pending"));
                });
            }

            @Override
            public void failed(String reason) {
                post(() -> {
                    boolean rejected = false;
                    if ("unauthorized".equals(reason)) {
                        if (operation.equals(socketOperation)) {
                            rejected = invalidateCredential(authorization);
                        } else {
                            rejectAuxiliaryCredential(authorization);
                        }
                    }
                    socketFailed(operation, reason);
                    if (rejected) notifyListener(event("authorization_pending"));
                });
            }
        };
    }

    private void subscribe(String operation, String body) {
        if (operation.equals(socketOperation)) {
            socket.subscribe(body, written -> post(() -> {
                if (operation.equals(socketOperation)) {
                    if (written) {
                        deliver(event("socket_subscribed", "operation", operation));
                    } else {
                        socketFailed(operation, "temporary");
                    }
                }
            }));
        }
    }

    private void socketFailed(String operation, String reason) {
        if (operation.equals(socketOperation)) {
            closeSocket();
            fail(operation, reason);
        }
    }

    private void cancel(String operation) {
        Runnable request = requests.remove(operation);
        if (request != null) {
            request.run();
        }
        if (operation.equals(socketOperation)) {
            closeSocket();
        }
    }

    private void closeSocket() {
        if (socket != null) {
            socket.close();
            socket = null;
            socketOperation = null;
        }
    }

    private void notifyListener(JSONObject data) {
        Event update = new Event(data.optString("type"), data.toString());
        if (Looper.myLooper() == Looper.getMainLooper()) {
            if (!closing) {
                listener.onEvent(update);
            }
        } else {
            main.post(() -> {
                if (!closing) {
                    listener.onEvent(update);
                }
            });
        }
    }

    private static JSONObject event(String type, Object... fields) {
        JSONObject result = new JSONObject();
        add(result, "type", type);
        for (int i = 0; i < fields.length; i += 2) {
            add(result, (String) fields[i], fields[i + 1]);
        }
        return result;
    }

    private static void add(JSONObject target, String name, Object value) {
        try {
            target.put(name, value);
        } catch (JSONException invalid) {
            throw new IllegalArgumentException("Invalid NewIM event field", invalid);
        }
    }
}
