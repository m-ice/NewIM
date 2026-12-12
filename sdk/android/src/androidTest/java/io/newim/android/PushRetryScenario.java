package io.newim.android;

import org.json.JSONException;
import org.json.JSONObject;

import java.io.File;
import java.io.IOException;
import java.net.URI;
import java.util.Collections;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.LinkedBlockingQueue;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicInteger;

import okhttp3.CipherSuite;
import okhttp3.Handshake;
import okhttp3.OkHttpClient;
import okhttp3.Protocol;
import okhttp3.Request;
import okhttp3.Response;
import okhttp3.ResponseBody;
import okhttp3.TlsVersion;
import okio.Buffer;

final class PushRetryScenario {
    private static final class Wait implements FcmPush.LogoutWaiter {
        Boolean confirmed;

        @Override
        public void complete(boolean confirmed) {
            this.confirmed = confirmed;
        }
    }

    private final LinkedBlockingQueue<Runnable> callbacks = new LinkedBlockingQueue<>();
    private final LinkedBlockingQueue<String> events = new LinkedBlockingQueue<>();
    private final CountDownLatch firstDelete = new CountDownLatch(1);
    private final CountDownLatch releaseDelete = new CountDownLatch(1);
    private final CountDownLatch rotationSent = new CountDownLatch(1);
    private final CountDownLatch releaseRotation = new CountDownLatch(1);
    private final CountDownLatch followedRotationSent = new CountDownLatch(1);
    private final CountDownLatch releaseFollowedRotation = new CountDownLatch(1);
    private final CountDownLatch logoutPutSent = new CountDownLatch(1);
    private final CountDownLatch releaseLogoutPut = new CountDownLatch(1);
    private final AtomicInteger logoutPuts = new AtomicInteger();
    private final AtomicInteger deletes = new AtomicInteger();
    private final AtomicInteger puts = new AtomicInteger();
    private final AtomicInteger revokedPuts = new AtomicInteger();
    private final AtomicInteger followedPuts = new AtomicInteger();
    private final LinkedBlockingQueue<String> versions = new LinkedBlockingQueue<>();
    private final LinkedBlockingQueue<String> retryTokens = new LinkedBlockingQueue<>();
    private final CountDownLatch uncertainPut = new CountDownLatch(1);
    private final CountDownLatch releaseUncertainPut = new CountDownLatch(1);
    private final AtomicInteger latestWrites = new AtomicInteger();
    private static final String ROTATION_BEARER = "fixture_rotation_session";

    void run(File directory) throws Exception {
        ServerOrigin origin = new ServerOrigin(URI.create("https://fcm-fixture.invalid"));
        try (HttpTransport http = new HttpTransport(new OkHttpClient.Builder()
                .addInterceptor(chain -> respond(chain.request())))) {
            long expiry = System.currentTimeMillis() + 60_000;
            logoutAndRetry(directory, origin, http, expiry);
            verifyRegistrationChanges(directory, origin, http, expiry);
            File pending = new File(directory.getParentFile(), "logout-pending");
            require(pending.mkdir(), "create a separate registration directory");
            logoutDuringRegistration(pending, origin, http);
            File rotation = new File(directory.getParentFile(), "rotate-uncertain");
            require(rotation.mkdir(), "create a separate token rotation directory");
            retryLatestToken(rotation, origin, http);
        } finally {
            releaseDelete.countDown();
            releaseRotation.countDown();
            releaseFollowedRotation.countDown();
            releaseLogoutPut.countDown();
            releaseUncertainPut.countDown();
        }
    }

    private FcmPush openPush(File directory, ServerOrigin origin, HttpTransport http) throws IOException {
        return new FcmPush(new FcmRegistration(directory), http, origin, callbacks::add, new FcmPush.Listener() {
            @Override
            public void event(String type) {
                events.add(type);
            }

            @Override
            public void rejected(String operation) {
                throw new AssertionError("unexpected credential rejection");
            }
        });
    }

    private void logoutAndRetry(File directory, ServerOrigin origin, HttpTransport http, long expiry) throws Exception {
        try (FcmPush push = openPush(directory, origin, http)) {
            push.authorize("1", "retiring_a", expiry);
            push.setToken("fixture_first");
            next("push_registered");

            push.logout();
            require(firstDelete.await(5, TimeUnit.SECONDS), "first DELETE dispatched");
            push.authorize("2", "newer_b", expiry);
            Wait abandoned = new Wait();
            require(push.logout(abandoned), "the first waiter owns the cleanup deadline");
            push.expireLogoutCleanup(abandoned);
            require(Boolean.FALSE.equals(abandoned.confirmed), "an abandoned owner releases its wait");

            Wait confirmed = new Wait();
            require(push.logout(confirmed), "a later waiter can start a new deadline");
            Wait joined = new Wait();
            require(!push.logout(joined), "the joined waiter keeps the active deadline");
            push.logout();
            require(confirmed.confirmed == null && joined.confirmed == null, "another logout ended the pending waits");
            push.invalidate("stale_operation");
            push.expireLogoutCleanup(abandoned);
            require(confirmed.confirmed == null && joined.confirmed == null, "a stale failure ended the pending waits");
            releaseDelete.countDown();
            next("push_registration_retry");
            require(confirmed.confirmed == null && joined.confirmed == null, "a retryable failure ended the logout waits");
            while (events.peek() != null) {
                require("push_cleanup_unconfirmed".equals(events.remove()), "only uncertainty before confirmed cleanup");
            }
            drive(push, "push_unregistered", 8);
            require(Boolean.TRUE.equals(confirmed.confirmed), "confirmed cleanup completed the logout wait");
            require(Boolean.TRUE.equals(joined.confirmed), "the later caller observed confirmed cleanup");
            require(deletes.get() == 2 && versions.size() == 2
                            && "41".equals(versions.poll()) && "41".equals(versions.poll()),
                    "both attempts used the original version");
            FcmRegistration afterLogout = new FcmRegistration(directory);
            require(!afterLogout.outstanding(), "successful retry cleared persisted registration");
            require(!afterLogout.disabled(), "logout must preserve the enabled push preference");
            push.setToken("fixture_late_logout");
            push.authorize("late", "retired_session", expiry);
            require(callbacks.poll(250, TimeUnit.MILLISECONDS) == null && puts.get() == 1,
                    "late callbacks did not register after logout");
        }
    }

    private void verifyRegistrationChanges(File directory, ServerOrigin origin, HttpTransport http, long expiry)
            throws Exception {
        try (FcmPush push = openPush(directory, origin, http)) {
            push.authorize("3", "accepted_c", expiry);
            push.setToken("fixture_third");
            next("push_registered");

            push.setToken("fixture_revoked");
            require(rotationSent.await(5, TimeUnit.SECONDS), "rotation dispatched");
            push.setPermission(false);
            File unavailable = new File(directory.getParentFile(), "retry-unavailable");
            require(directory.renameTo(unavailable), "pause access to registration storage");
            try {
                releaseRotation.countDown();
                next("push_registration_retry");
                require("push_cleanup_unconfirmed".equals(events.poll()), "cleanup waited for local storage");
            } finally {
                require(unavailable.renameTo(directory), "restore registration storage");
            }
            drive(push, "push_unregistered", 8);
            require(revokedPuts.get() == 1 && deletes.get() == 3 && "42".equals(versions.poll()),
                    "rejected rotation left the prior version available for deletion");
            require(!new FcmRegistration(directory).outstanding(), "permission cleanup cleared persisted registration");

            push.setPermission(true);
            push.setToken("fixture_third");
            next("push_registered");
            push.invalidate("3");
            push.setToken("fixture_fourth");
            require(callbacks.poll(250, TimeUnit.MILLISECONDS) == null && puts.get() == 3,
                    "invalidated credentials cannot start another registration");
            push.disable();
            require("push_cleanup_unconfirmed".equals(events.poll()), "cleanup reported without reusing a rejected bearer");

            push.enable();
            push.authorize("4", "accepted_c", expiry);
            next("push_registered");
            push.setToken("fixture_followed");
            require(followedRotationSent.await(5, TimeUnit.SECONDS), "second rotation dispatched");
            push.disable();
            releaseFollowedRotation.countDown();
            next("push_registration_retry");
            require("push_cleanup_unconfirmed".equals(events.poll()), "follow-up kept cleanup unconfirmed");
            FcmRegistration reopened = new FcmRegistration(directory);
            require(reopened.disabled() && reopened.outstanding() && reopened.versionForDelete("accepted_c") == null,
                    "account opt-out preserved the uncertain rotation on disk");
            long deadline = System.nanoTime() + TimeUnit.MILLISECONDS.toNanos(5500);
            while (System.nanoTime() < deadline) {
                push.synchronize();
                require(callbacks.poll(100, TimeUnit.MILLISECONDS) == null, "opt-out stopped further requests");
            }
            require(followedPuts.get() == 1 && deletes.get() == 3,
                    "follow-up rejection did not clear the pending write or send another request");
            push.logout();
            require(new FcmRegistration(directory).disabled(), "logout must preserve explicit opt-out");
        }
    }

    private void logoutDuringRegistration(File directory, ServerOrigin origin, HttpTransport http) throws Exception {
        events.clear();
        try (FcmPush push = openPush(directory, origin, http)) {
            long expiry = System.currentTimeMillis() + 60_000;
            push.authorize("held", "held_logout", expiry);
            push.setToken("fixture_logout_pending");
            require(logoutPutSent.await(5, TimeUnit.SECONDS), "PUT reached the transport");
            push.clearAuthorization();
            push.logout();
            releaseLogoutPut.countDown();
            Runnable saved = callbacks.poll(5, TimeUnit.SECONDS);
            require(saved != null, "late PUT response arrived");
            saved.run();
            Runnable deleted = callbacks.poll(5, TimeUnit.SECONDS);
            require(deleted != null, "late PUT version must be deleted using its original authorization");
            deleted.run();
            require("push_unregistered".equals(events.poll()) && events.isEmpty(),
                    "only confirmed cleanup is published for a late registration");
            require(logoutPuts.get() == 1 && !new FcmRegistration(directory).outstanding(),
                    "late PUT was not retried and no registration remains");

            push.resume();
            push.authorize("resumed", "resumed_session", expiry);
            push.setToken("fixture_resumed_push");
            next("push_registered");
            FcmRegistration resumed = new FcmRegistration(directory);
            require(!resumed.disabled() && resumed.versionForDelete("resumed_session") != null,
                    "explicit resume registered with the current authorization");
        }
    }

    private void retryLatestToken(File directory, ServerOrigin origin, HttpTransport http) throws Exception {
        try (FcmPush push = openPush(directory, origin, http)) {
            push.authorize("rotate", ROTATION_BEARER, System.currentTimeMillis() + 60_000);
            push.setToken("fixture_original");
            next("push_registered");
            require("501".equals(new FcmRegistration(directory).versionForDelete(ROTATION_BEARER)),
                    "original token confirmed");

            push.setToken("fixture_retired");
            require(uncertainPut.await(5, TimeUnit.SECONDS), "intervening token dispatched");
            push.setToken("fixture_original");
            releaseUncertainPut.countDown();
            next("push_registration_retry");
            require(retryTokens.size() == 2, "rotation must not skip the retry delay");
            require(new FcmRegistration(directory).versionForDelete(ROTATION_BEARER) == null,
                    "uncertain result must not expose the previous delete version");
            drive(push, "push_registered", 8);
            require("fixture_original".equals(retryTokens.poll())
                    && "fixture_retired".equals(retryTokens.poll())
                    && "fixture_original".equals(retryTokens.poll()) && retryTokens.isEmpty(),
                    "retry did not send only the latest token");
            require("503".equals(new FcmRegistration(directory).versionForDelete(ROTATION_BEARER)),
                    "retry confirmed the authoritative version");
            push.logout();
            next("push_unregistered");
            require(!new FcmRegistration(directory).outstanding(), "logout removed the latest registration");
        }
    }

    private Response respond(Request request) throws IOException {
        if (("Bearer " + ROTATION_BEARER).equals(request.header("Authorization"))) {
            return respondToTokenRotation(request);
        }
        int status;
        String body;
        boolean followedUp = false;
        if (request.method().equals("PUT")) {
            String token = payload(request).optString("token");
            if ("fixture_logout_pending".equals(token)) {
                logoutPuts.incrementAndGet();
                logoutPutSent.countDown();
                awaitRelease(releaseLogoutPut, "logout registration");
                status = 200;
                body = "{\"version\":\"900\"}";
            } else if ("fixture_revoked".equals(token)) {
                revokedPuts.incrementAndGet();
                rotationSent.countDown();
                awaitRelease(releaseRotation, "rotation");
                status = 429;
                body = "{\"code\":\"PUSH_RATE_LIMITED\"}";
            } else if ("fixture_followed".equals(token)) {
                followedPuts.incrementAndGet();
                followedRotationSent.countDown();
                awaitRelease(releaseFollowedRotation, "followed rotation");
                status = 429;
                body = "{\"code\":\"PUSH_RATE_LIMITED\"}";
                followedUp = true;
            } else {
                status = 200;
                body = "{\"version\":\"" + (40 + puts.incrementAndGet()) + "\"}";
            }
        } else if (request.method().equals("DELETE") && "900".equals(payload(request).optString("version"))) {
            if (!"Bearer held_logout".equals(request.header("Authorization"))) {
                throw new IOException("Late registration was deleted with the wrong authorization");
            }
            status = 204;
            body = "";
        } else if (request.method().equals("DELETE")) {
            versions.add(payload(request).optString("version"));
            String bearer = request.header("Authorization");
            int count = deletes.incrementAndGet();
            String expectedBearer = count <= 2 ? "Bearer retiring_a" : "Bearer accepted_c";
            if (count > 3 || !expectedBearer.equals(bearer)) {
                throw new IOException("Deletion used an unrelated credential");
            }
            if (count == 1) {
                firstDelete.countDown();
                awaitRelease(releaseDelete, "first DELETE");
                status = 503;
            } else {
                status = 204;
            }
            body = "";
        } else {
            throw new IOException("Unexpected fixture method");
        }
        return reply(request, status, body, followedUp);
    }

    private Response respondToTokenRotation(Request request) throws IOException {
        if (request.method().equals("PUT")) {
            String token = payload(request).optString("token");
            retryTokens.add(token);
            int version = 500 + latestWrites.incrementAndGet();
            if (token.equals("fixture_retired")) {
                uncertainPut.countDown();
                awaitRelease(releaseUncertainPut, "intervening registration");
                return reply(request, 503, "", false);
            }
            return reply(request, 200, "{\"version\":\"" + version + "\"}", false);
        }
        if (request.method().equals("DELETE") && "503".equals(payload(request).optString("version"))) {
            return reply(request, 204, "", false);
        }
        throw new IOException("Token rotation cleanup did not use the latest confirmed version");
    }

    private static Response reply(Request request, int status, String body, boolean followedUp) {
        Handshake verified = Handshake.get(TlsVersion.TLS_1_3, CipherSuite.TLS_AES_128_GCM_SHA256,
                Collections.emptyList(), Collections.emptyList());
        Response.Builder reply = new Response.Builder().request(request).protocol(Protocol.HTTP_1_1)
                .message("test").handshake(verified);
        if (followedUp) {
            reply.priorResponse(reply.code(503).build());
        }
        return reply.code(status).body(ResponseBody.create(body, null)).build();
    }

    private static JSONObject payload(Request request) throws IOException {
        Buffer buffer = new Buffer();
        request.body().writeTo(buffer);
        try {
            return new JSONObject(buffer.readUtf8());
        } catch (JSONException invalid) {
            throw new IOException("Invalid registration fixture payload", invalid);
        }
    }

    private static void awaitRelease(CountDownLatch latch, String operation) throws IOException {
        try {
            if (!latch.await(8, TimeUnit.SECONDS)) {
                throw new IOException("Fixture did not release " + operation);
            }
        } catch (InterruptedException interrupted) {
            Thread.currentThread().interrupt();
            throw new IOException("Fixture interrupted", interrupted);
        }
    }

    private void next(String expected) throws Exception {
        Runnable result = callbacks.poll(5, TimeUnit.SECONDS);
        require(result != null, "registration result " + expected);
        result.run();
        require(expected.equals(events.poll()), "registration event " + expected);
    }

    private void drive(FcmPush push, String expected, int seconds) throws Exception {
        long deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(seconds);
        while (System.nanoTime() < deadline) {
            push.synchronize();
            Runnable next = callbacks.poll(100, TimeUnit.MILLISECONDS);
            if (next != null) {
                next.run();
            }
            if (expected.equals(events.peek())) {
                events.remove();
                return;
            }
        }
        throw new AssertionError("missing " + expected);
    }

    private static void require(boolean condition, String problem) {
        if (!condition) {
            throw new AssertionError(problem);
        }
    }
}
