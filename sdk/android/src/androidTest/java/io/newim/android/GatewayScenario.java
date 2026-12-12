package io.newim.android;

import android.app.Activity;
import android.app.Instrumentation;
import android.content.Context;
import android.content.Intent;
import android.os.Looper;

import org.json.JSONArray;
import org.json.JSONObject;

import java.io.File;
import java.io.FileInputStream;
import java.io.IOException;
import java.io.InputStream;
import java.net.URI;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.ExecutionException;
import java.util.concurrent.LinkedBlockingQueue;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicInteger;

import okhttp3.Call;
import okhttp3.Interceptor;
import okhttp3.OkHttpClient;
import okhttp3.Response;

final class GatewayScenario {
    private static final String FRIEND_ACCOUNT = "sdk_bridge_bob";
    private static final String FRIEND_REMARK = "手机备注";
    private static final String FIRST_TOKEN = "synthetic:android_first";
    private static final String ROTATED_TOKEN = "synthetic:android_rotated";
    private static final String RECOVERED_TOKEN = "synthetic:android_recovered";
    private static final String LATE_TOKEN = "synthetic:android_late";
    private final Instrumentation test;
    private final Context app;
    private final URI endpoint;
    private final String account;
    private final String room;
    private final String initial;
    private final String renewal;
    private final String peer;
    private final long expiresAt;

    private final LinkedBlockingQueue<NewIMSession.Event> events = new LinkedBlockingQueue<>();
    private final LinkedBlockingQueue<NewIMSession.Event> registrations = new LinkedBlockingQueue<>();
    private final LinkedBlockingQueue<String> causes = new LinkedBlockingQueue<>();
    private final LinkedBlockingQueue<DeviceLifecycle.Change> network = new LinkedBlockingQueue<>();
    private final List<String> observed = new ArrayList<>();
    private final ServerOrigin origin;

    GatewayScenario(Instrumentation test) throws Exception {
        this.test = test;
        app = test.getTargetContext();
        JSONObject config = readConfig(app);
        endpoint = URI.create(config.getString("endpoint"));
        origin = new ServerOrigin(endpoint);
        account = config.getString("account");
        room = config.getString("room");
        initial = config.getString("initial");
        renewal = config.getString("renewal");
        peer = config.getString("peer");
        expiresAt = config.getLong("expires") * 1000;
    }

    void run(boolean verifyHttp401) throws Exception {
        Intent intent = new Intent(app, LifecycleActivity.class).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
        Activity screen = test.startActivitySync(intent);
        DeviceLifecycle monitor = new DeviceLifecycle(app, network::add);
        test.runOnMainSync(monitor::start);
        SendGate gate = verifyHttp401 ? new SendGate(initial) : null;
        try (GatewayTestTrust trust = new GatewayTestTrust(app);
             HttpTransport transport = new HttpTransport(trust.http());
             HttpTransport sessionHttp = new HttpTransport(sessionBuilder(trust, gate));
             NewIMSession session = NewIMSession.open(app, endpoint, account, this::credential, this::record,
                     sessionHttp)) {
            require(network.poll(10, TimeUnit.SECONDS) == DeviceLifecycle.Change.AVAILABLE, "foreground network");
            require(http(transport, "/api/v1/users/me", "GET", "", initial).status == 200, "trusted TLS profile probe");
            session.selectConversation(room).get(5, TimeUnit.SECONDS);
            event("ready");
            messagesEventually(session, "android_initial");
            if (!verifyHttp401) {
                createFriendCache(session, transport);
            }

            session.setFcmToken(FIRST_TOKEN).get(5, TimeUnit.SECONDS);
            event("push_registered");
            String firstVersion = version(initial);
            session.setFcmToken(ROTATED_TOKEN).get(5, TimeUnit.SECONDS);
            event("push_registered");
            String rotatedVersion = version(initial);
            require(Long.parseLong(rotatedVersion) > Long.parseLong(firstVersion), "FCM rotation advances version");
            verifyStaleDelete(transport, firstVersion, rotatedVersion);

            session.send(wire("android_outbound")).get(5, TimeUnit.SECONDS);
            JSONObject ack = event("send_ack");
            require("android_outbound".equals(ack.getString("clientMsgId"))
                            && "2".equals(ack.getString("conversationSeq")), "durable outbound receipt");

            peerSend(transport, "android_live");
            messagesEventually(session, "android_initial", "android_outbound", "android_live");
            events.clear();
            String marker = NewIMNotifications.syncMarker(new Intent().putExtra("newim", "sync")
                    .putExtra("conversationId", "ignored"));
            session.syncFromNotification(marker).get(5, TimeUnit.SECONDS);
            event("directory_changed");
            if (gate != null) {
                gate.armed = true;
                session.send(wire("android_rejected_send")).get(5, TimeUnit.SECONDS);
                require(gate.entered.await(8, TimeUnit.SECONDS), "ordinary send reached real HTTP transport");
            }

            test.runOnMainSync(() -> require(screen.moveTaskToBack(true), "background transition"));
            require(network.poll(10, TimeUnit.SECONDS) == DeviceLifecycle.Change.LOST, "background network gate");
            peerSend(transport, "android_session_rotate");
            long deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(10);
            int status;
            do {
                status = http(transport, "/api/v1/users/me", "GET", "", initial).status;
                if (status != 401) {
                    Thread.sleep(75);
                }
            } while (status != 401 && System.nanoTime() < deadline);
            require(status == 401, "fixture revoked the initial credential");
            if (gate != null) {
                session.listConversations(null, 10).get(5, TimeUnit.SECONDS);
                gate.release.countDown();
                require(gate.rejected.await(8, TimeUnit.SECONDS), "ordinary send returned verified 401");
                waitForCredentialRejection(session);
                session.setFcmToken(RECOVERED_TOKEN).get(5, TimeUnit.SECONDS);
                Thread.sleep(500);
                require(gate.oldPush.get() == 0, "ordinary 401 stopped auxiliary requests with rejected bearer");
            } else {
                session.setFcmToken(RECOVERED_TOKEN).get(5, TimeUnit.SECONDS);
                waitForCredentialRejection(session);
            }
            event("authorization_pending");
            events.clear();

            test.runOnMainSync(() -> app.startActivity(intent));
            require(network.poll(10, TimeUnit.SECONDS) == DeviceLifecycle.Change.AVAILABLE, "foreground restored");
            event("ready");
            messagesEventually(session, "android_initial", "android_outbound", "android_live", "android_session_rotate");
            require(new ArrayList<>(causes).equals(Arrays.asList("missing", "rejected")),
                    "credential recovery sequence " + causes);
            event("push_registered");
            require(Long.parseLong(version(renewal)) > Long.parseLong(rotatedVersion), "FCM recovered under renewed bearer");

            session.setFcmNotificationPermission(false).get(5, TimeUnit.SECONDS);
            event("push_unregistered");
            require(!registration().disabled() && !registration().outstanding(),
                    "system permission revoked the token and preserved the account preference");
            session.setFcmToken(LATE_TOKEN).get(5, TimeUnit.SECONDS);
            session.enableFcmRegistration().get(5, TimeUnit.SECONDS);
            session.setFcmNotificationPermission(true).get(5, TimeUnit.SECONDS);
            require(registrations.poll(500, TimeUnit.MILLISECONDS) == null && !registration().outstanding(),
                    "regrant requires a fresh token callback");
            session.setFcmToken(RECOVERED_TOKEN).get(5, TimeUnit.SECONDS);
            event("push_registered");

            session.logout().get(5, TimeUnit.SECONDS);
            event("push_unregistered");
            require(!registration().disabled() && !registration().outstanding(),
                    "logout removed the registration and preserved the account preference");
            events.clear();
            session.resume().get(5, TimeUnit.SECONDS);
            session.setFcmToken(RECOVERED_TOKEN).get(5, TimeUnit.SECONDS);
            event("ready");
            event("push_registered");
            require(!registration().disabled() && registration().outstanding(),
                    "explicit resume registered again without changing the account preference");

            session.disableFcmRegistration().get(5, TimeUnit.SECONDS);
            event("push_unregistered");
            require(registration().disabled() && !registration().outstanding(), "FCM cleanup verified and saved");
        } finally {
            if (gate != null) {
                gate.release.countDown();
            }
            test.runOnMainSync(() -> {
                monitor.close();
                screen.finish();
            });
        }
    }

    void reopenAfterOptOut() throws Exception {
        Intent intent = new Intent(app, LifecycleActivity.class).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
        Activity screen = test.startActivitySync(intent);
        LinkedBlockingQueue<DeviceLifecycle.Change> network = new LinkedBlockingQueue<>();
        DeviceLifecycle monitor = new DeviceLifecycle(app, network::add);
        try (GatewayTestTrust trust = new GatewayTestTrust(app);
             HttpTransport transport = new HttpTransport(trust.http());
             NewIMSession session = NewIMSession.open(app, endpoint, account,
                (requested, cause) -> {
                    causes.add(cause);
                    return new NewIMSession.Credential(renewal, Math.min(expiresAt, System.currentTimeMillis() + 10_000));
                }, this::record, transport)) {
            test.runOnMainSync(monitor::start);
            require(network.poll(10, TimeUnit.SECONDS) == DeviceLifecycle.Change.AVAILABLE, "foreground network gate");
            require(registration().disabled(), "opt-out on cold start");
            session.setFcmNotificationPermission(false).get(5, TimeUnit.SECONDS);
            session.setFcmNotificationPermission(true).get(5, TimeUnit.SECONDS);
            session.setFcmToken(LATE_TOKEN).get(5, TimeUnit.SECONDS);
            event("ready");
            verifyFriendCacheAfterReopen(session);
            require(registrations.poll(2, TimeUnit.SECONDS) == null, "late Firebase callback did not register");
            FcmRegistration persisted = registration();
            require(persisted.disabled() && !persisted.outstanding(), "no pending write after restart");
            int providersBeforeExpiry = causes.size();
            test.runOnMainSync(() -> require(screen.moveTaskToBack(true), "background before credential expiry"));
            require(network.poll(10, TimeUnit.SECONDS) == DeviceLifecycle.Change.LOST, "background network gate");
            event("authorization_pending");
            require(causes.size() == providersBeforeExpiry, "expiry is visible before network authorization resumes");
            try {
                session.listCachedFriends("expired", "friends", null, null, 1).get(5, TimeUnit.SECONDS);
                throw new AssertionError("expired credentials cannot read the friend cache");
            } catch (ExecutionException failure) {
                require(failure.getCause() instanceof NewIMException &&
                        ((NewIMException) failure.getCause()).getStatus() == NewIMException.BUSY,
                        "expired friend read is unavailable");
            }
        } finally {
            test.runOnMainSync(() -> {
                monitor.close();
                screen.finish();
            });
        }
    }

    private void createFriendCache(NewIMSession session, HttpTransport transport) throws Exception {
        HttpTransport.Result rejection = http(transport, "/api/v1/friends/list", "POST", "{}", "invalid");
        require(rejection.status == 401 && new JSONObject(rejection.body).getJSONObject("error")
                .getString("code").equals("AUTH_INVALID_TOKEN"), "verified friend authentication rejection");
        String application = "android_friend_application";
        JSONObject applied = friend(session, "apply", new JSONObject().put("operation", "apply")
                .put("requestId", application).put("peerId", FRIEND_ACCOUNT));
        require(applied.getJSONObject("application").getString("state").equals("pending"), "friend application");

        JSONObject duplicate = new JSONObject().put("operation", "apply")
                .put("requestId", "android_duplicate_application").put("peerId", FRIEND_ACCOUNT);
        session.friendRequest("duplicate_apply", duplicate.toString()).get(5, TimeUnit.SECONDS);
        JSONObject denied = friendEvent("friend_failed", "duplicate_apply");
        require(denied.getString("operation").equals("apply")
                        && denied.getString("code").equals("FRIEND_APPLICATION_PENDING"),
                "duplicate friend application propagated the gateway error");

        String approval = new JSONObject().put("applicantId", account).put("requestId", application)
                .put("decision", "accept").toString();
        require(http(transport, "/api/v1/friends/applications/respond", "POST", approval, peer).status == 200,
                "peer accepted the friend application");
        friend(session, "remark", new JSONObject().put("operation", "remark")
                .put("peerId", FRIEND_ACCOUNT).put("remark", FRIEND_REMARK));
        String revision = syncFriends(session);
        require(assertFriendCache(cachedFriends(session, "before_reopen")).equals(revision),
                "friend cache reached the published revision");
    }

    private void verifyFriendCacheAfterReopen(NewIMSession session) throws Exception {
        String revision = assertFriendCache(cachedFriends(session, "after_reopen"));
        JSONObject removed = friend(session, "remove",
                new JSONObject().put("operation", "remove").put("peerId", FRIEND_ACCOUNT));
        require(removed.getBoolean("removed"), "friend removal committed");
        String resumed = syncFriends(session);
        require(Long.parseLong(resumed) == Long.parseLong(revision) + 1, "friend delta resumed at stored revision");
        JSONObject view = cachedFriends(session, "after_remove");
        require(view.getString("revision").equals(resumed) && view.getJSONArray("items").length() == 0,
                "removed friend was cleared from the committed cache");
    }

    private JSONObject friend(NewIMSession session, String id, JSONObject request) throws Exception {
        session.friendRequest(id, request.toString()).get(5, TimeUnit.SECONDS);
        JSONObject reply = friendEvent("friend_result", id);
        require(reply.getString("operation").equals(request.getString("operation")), "matched friend operation");
        return reply.getJSONObject("result");
    }

    private String syncFriends(NewIMSession session) throws Exception {
        for (int page = 0; page < 16; page++) {
            String id = "sync_" + page;
            session.syncFriends(id, false, 1).get(5, TimeUnit.SECONDS);
            JSONObject progress = friendEvent("friends_synced", id);
            if (!progress.getBoolean("hasMore")) return progress.getString("revision");
        }
        throw new AssertionError("friend cache did not finish within the fixture page bound");
    }

    private JSONObject cachedFriends(NewIMSession session, String id) throws Exception {
        session.listCachedFriends(id, "friends", null, null, 1).get(5, TimeUnit.SECONDS);
        JSONObject view = friendEvent("cached_friends", id);
        require(view.getString("collection").equals("friends"), "matched friend cache collection");
        return view;
    }

    private String assertFriendCache(JSONObject view) throws Exception {
        JSONArray items = view.getJSONArray("items");
        require(items.length() == 1, "reopened friend view has one entry");
        JSONObject friend = items.getJSONObject(0);
        require(friend.getJSONObject("profile").getString("userId").equals(FRIEND_ACCOUNT)
                        && friend.getString("remark").equals(FRIEND_REMARK),
                "friend cache restored the peer and private remark");
        return view.getString("revision");
    }

    private JSONObject friendEvent(String type, String id) throws Exception {
        JSONObject reply = event(type);
        require(reply.getString("requestId").equals(id), "matched friend request");
        return reply;
    }

    private static OkHttpClient.Builder sessionBuilder(GatewayTestTrust trust, SendGate gate) {
        OkHttpClient.Builder builder = trust.http();
        if (gate != null) builder.addInterceptor(gate::intercept);
        return builder;
    }

    private FcmRegistration registration() throws IOException {
        File root = origin.accountDirectory(app.getNoBackupFilesDir().getCanonicalFile(), account);
        return new FcmRegistration(root);
    }

    private String version(String bearer) throws IOException {
        String version = registration().versionForDelete(bearer);
        require(version != null, "confirmed FCM version persisted");
        return version;
    }

    private void verifyStaleDelete(HttpTransport transport, String stale, String current) throws Exception {
        String delete = new JSONObject().put("provider", "fcm").put("version", stale).toString();
        require(http(transport, FcmRegistration.PATH, "DELETE", delete, initial).status == 204,
                "stale version deletion accepted idempotently");
        String put = new JSONObject().put("provider", "fcm").put("token", ROTATED_TOKEN).toString();
        HttpTransport.Result response = http(transport, FcmRegistration.PATH, "PUT", put, initial);
        require(response.status == 200 && current.equals(new JSONObject(response.body).getString("version")),
                "stale deletion preserved the rotated registration");
    }

    private void waitForCredentialRejection(NewIMSession session) throws Exception {
        long limit = System.nanoTime() + TimeUnit.SECONDS.toNanos(12);
        while (System.nanoTime() < limit) {
            try {
                session.listConversations(null, 10).get(5, TimeUnit.SECONDS);
            } catch (ExecutionException rejected) {
                Throwable cause = rejected.getCause();
                if (cause instanceof NewIMException && ((NewIMException) cause).getStatus() == NewIMException.BUSY) {
                    return;
                }
                throw rejected;
            }
            Thread.sleep(75);
        }
        throw new AssertionError("verified 401 did not invalidate the offline credential");
    }

    private NewIMSession.Credential credential(String requested, String cause) {
        require(account.equals(requested), "credential account");
        require(Looper.myLooper() != Looper.getMainLooper(), "credential callback executor");
        causes.add(cause);
        return new NewIMSession.Credential(causes.contains("rejected") ? renewal : initial, expiresAt);
    }

    private void record(NewIMSession.Event event) {
        require(Looper.myLooper() == Looper.getMainLooper(), "listener thread");
        if (event.getType().startsWith("push_")) {
            registrations.add(event);
        } else {
            events.add(event);
        }
    }

    private void peerSend(HttpTransport transport, String id) throws Exception {
        require(http(transport, "/api/v1/messages", "POST", wire(id), peer).status == 200, "peer write");
    }

    private String wire(String id) throws Exception {
        return new JSONObject().put("protocolVersion", 1).put("kind", "send")
                .put("body", new JSONObject().put("clientMsgId", id).put("conversationId", room)
                        .put("version", 1).put("type", "text")
                        .put("payload", new JSONObject().put("text", "Android integration message"))).toString();
    }

    private HttpTransport.Result http(HttpTransport transport, String path, String method,
                                      String body, String bearer) throws Exception {
        LinkedBlockingQueue<HttpTransport.Result> completed = new LinkedBlockingQueue<>(1);
        Call call = transport.request(origin, path, method, body, bearer);
        transport.execute(call, HttpTransport.MAX_BODY, (reply, failure) ->
                completed.add(reply == null ? new HttpTransport.Result(0, "", failure, false) : reply));
        HttpTransport.Result reply = completed.poll(20, TimeUnit.SECONDS);
        require(reply != null, "TLS request completed");
        require(reply.status != 0, "TLS transport failure " + reply.trace);
        return reply;
    }

    private JSONObject event(String expected) throws Exception {
        long deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(15);
        for (long remaining; (remaining = deadline - System.nanoTime()) > 0;) {
            LinkedBlockingQueue<NewIMSession.Event> queue = expected.startsWith("push_") ? registrations : events;
            NewIMSession.Event event = queue.poll(remaining, TimeUnit.NANOSECONDS);
            if (event == null) {
                break;
            }
            if (observed.size() == 20) {
                observed.remove(0);
            }
            JSONObject data = new JSONObject(event.getJson());
            observed.add(event.getType() + (event.getType().equals("adapter_error") ? ":" + data.optInt("status") : ""));
            if (expected.equals(event.getType())) {
                return data;
            }
        }
        throw new AssertionError("missing " + expected + "; events " + observed + "; credentials " + causes);
    }

    private void messagesEventually(NewIMSession session, String... expected) throws Exception {
        long end = System.nanoTime() + TimeUnit.SECONDS.toNanos(15);
        while (System.nanoTime() < end) {
            session.listMessages(room, null, 20).get(5, TimeUnit.SECONDS);
            JSONArray items = event("messages").getJSONArray("items");
            if (items.length() == expected.length) {
                for (int i = 0; i < expected.length; i++) {
                    JSONObject item = items.getJSONObject(i);
                    require(expected[i].equals(item.getString("clientMsgId"))
                                    && String.valueOf(i + 1).equals(item.getString("conversationSeq")), "message order");
                }
                return;
            }
            Thread.sleep(75);
        }
        throw new AssertionError("expected " + expected.length + " stored messages");
    }

    private static JSONObject readConfig(Context app) throws Exception {
        File file = new File(app.getFilesDir(), "newim-session-fixture.json");
        byte[] content = new byte[8192];
        int count = 0;
        try (InputStream input = new FileInputStream(file)) {
            while (count < content.length) {
                int read = input.read(content, count, content.length - count);
                if (read < 0) {
                    break;
                }
                count += read;
            }
            if (count == content.length) {
                throw new IOException("Fixture config exceeds its bound");
            }
        } finally {
            if (!file.delete()) {
                throw new IOException("Could not remove private fixture config");
            }
        }
        return new JSONObject(new String(content, 0, count, StandardCharsets.UTF_8));
    }

    private static final class SendGate {
        final CountDownLatch entered = new CountDownLatch(1);
        final CountDownLatch release = new CountDownLatch(1);
        final CountDownLatch rejected = new CountDownLatch(1);
        final AtomicInteger oldPush = new AtomicInteger();
        final String authorization;
        volatile boolean armed;

        SendGate(String bearer) {
            authorization = "Bearer " + bearer;
        }

        Response intercept(Interceptor.Chain chain) throws IOException {
            String route = chain.request().url().encodedPath();
            boolean oldBearer = authorization.equals(chain.request().header("Authorization"));
            if (oldBearer && rejected.getCount() == 0 && FcmRegistration.PATH.equals(route)) {
                oldPush.incrementAndGet();
            }
            if (!armed || !oldBearer || !"/api/v1/messages".equals(route)) {
                return chain.proceed(chain.request());
            }
            armed = false;
            entered.countDown();
            try {
                if (!release.await(12, TimeUnit.SECONDS)) {
                    throw new IOException("Fixture did not release ordinary send");
                }
            } catch (InterruptedException interrupted) {
                Thread.currentThread().interrupt();
                throw new IOException("Fixture interrupted", interrupted);
            }
            Response result = chain.proceed(chain.request());
            if (result.code() == 401 && result.handshake() != null) {
                rejected.countDown();
            }
            return result;
        }
    }

    private static void require(boolean condition, String problem) {
        if (!condition) {
            throw new AssertionError(problem);
        }
    }
}
