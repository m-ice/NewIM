package io.newim.android;

import android.os.SystemClock;

import org.json.JSONException;
import org.json.JSONObject;

import java.io.IOException;
import java.util.ArrayList;
import java.util.List;

import okhttp3.Call;

/** Serializes registration changes on the account's session worker. */
final class FcmPush implements AutoCloseable {
    interface Dispatcher {
        void post(Runnable callback);
    }

    interface Listener {
        void event(String type);
        void rejected(String operation);
    }

    interface LogoutWaiter {
        void complete(boolean confirmed);
    }

    private static final class Authorization {
        final String operation;
        final String bearer;
        final long expiresAt;

        Authorization(String operation, String bearer, long expiresAt) {
            this.operation = operation;
            this.bearer = bearer;
            this.expiresAt = expiresAt;
        }

        boolean fresh(long now) {
            return now < expiresAt;
        }
    }

    private static final class Attempt {
        final Authorization authorization;
        final boolean put;
        final String value;
        final boolean newPendingPut;
        boolean putStopped;
        int dispatches;
        HttpTransport.Result responseToSave;

        Attempt(Authorization authorization, boolean put, String value, boolean newPendingPut) {
            this.authorization = authorization;
            this.put = put;
            this.value = value;
            this.newPendingPut = newPendingPut;
        }
    }

    private final FcmRegistration record;
    private final HttpTransport http;
    private final ServerOrigin origin;
    private final Dispatcher dispatcher;
    private final Listener listener;

    private Authorization current;
    private Authorization retiring;
    private String token;
    private String registeredToken;
    private Authorization registeredWith;
    private boolean disabled;
    private boolean loggedOut;
    private List<LogoutWaiter> logoutWaiters;
    private boolean permissionAllowed = true;
    private boolean cleanupReported;
    private long retryAt;
    private Attempt attempt;
    private Call inFlight;

    FcmPush(FcmRegistration record, HttpTransport http, ServerOrigin origin, Dispatcher dispatcher, Listener listener) {
        this.record = record;
        this.http = http;
        this.origin = origin;
        this.dispatcher = dispatcher;
        this.listener = listener;
        disabled = record.disabled();
    }

    void authorize(String operation, String bearer, long expiresAt) {
        if (loggedOut) {
            return;
        }
        current = new Authorization(operation, bearer, expiresAt);
        retryAt = 0;
        synchronize();
    }

    void clearAuthorization() {
        current = null;
        registeredWith = null;
    }

    void invalidate(String operation) {
        boolean invalidated = false;
        if (current != null && operation.equals(current.operation)) {
            clearAuthorization();
            invalidated = true;
        }
        if (retiring != null && operation.equals(retiring.operation)) {
            retiring = null;
            invalidated = true;
        }
        if (attempt != null && operation.equals(attempt.authorization.operation)) {
            attempt = null;
            invalidated = true;
            if (inFlight != null) {
                inFlight.cancel();
                inFlight = null;
            }
        }
        if (invalidated) unconfirmed(retiring == null && current == null);
    }

    void setToken(String token) {
        if (loggedOut || !permissionAllowed) {
            return;
        }
        this.token = token;
        synchronize();
    }

    void setPermission(boolean allowed) {
        if (permissionAllowed == allowed) {
            return;
        }
        permissionAllowed = allowed;
        if (!allowed) {
            token = null;
            stopPendingPut();
        }
        cleanupReported = false;
        retryAt = 0;
        synchronize();
    }

    void enable() throws IOException {
        record.setDisabled(false);
        disabled = false;
        cleanupReported = false;
        retryAt = 0;
        synchronize();
    }

    void disable() throws IOException {
        if (!disabled) {
            cleanupReported = false;
        }
        disabled = true;
        stopPendingPut();
        retryAt = 0;
        record.setDisabled(true);
        synchronize();
    }

    void resume() {
        finishLogoutCleanup(false);
        loggedOut = false;
    }

    void logout() {
        logout(null);
    }

    boolean logout(LogoutWaiter waiter) {
        if (logoutWaiters != null) {
            if (waiter != null) logoutWaiters.add(waiter);
            return false;
        }
        if (waiter != null) {
            logoutWaiters = new ArrayList<>();
            logoutWaiters.add(waiter);
        }
        long now = System.currentTimeMillis();
        if (retiring == null || !retiring.fresh(now)) {
            retiring = null;
            if (attempt != null && attempt.authorization.fresh(now)) {
                retiring = attempt.authorization;
            } else if (current != null && current.fresh(now)) {
                retiring = current;
            }
        }
        clearAuthorization();
        token = null;
        if (!registrationBlocked()) {
            cleanupReported = false;
        }
        loggedOut = true;
        stopPendingPut();
        retryAt = 0;
        synchronize();
        return logoutWaiters != null;
    }

    void synchronize() {
        if (!record.outstanding()) finishLogoutCleanup(true);
        if (inFlight != null || SystemClock.elapsedRealtime() < retryAt) {
            return;
        }
        try {
            if (disabled && !record.disabled()) {
                record.setDisabled(true);
            }
            long now = System.currentTimeMillis();
            if (retiring != null && !retiring.fresh(now)) {
                retiring = null;
            }
            if (attempt != null) {
                if (attempt.responseToSave != null) {
                    saveResponse(attempt);
                    return;
                }
                Authorization previous = attempt.authorization;
                boolean currentChange = !attempt.put || attempt.value.equals(token);
                if (currentChange && !attempt.putStopped && previous.fresh(now)
                        && (previous == current || previous == retiring)) {
                    send(attempt);
                    return;
                }
                attempt = null;
            }

            boolean remove = registrationBlocked() || retiring != null;
            Authorization authorization = retiring == null ? current : retiring;
            if (authorization == null || !authorization.fresh(now)) {
                unconfirmed(true);
                return;
            }
            if (remove) {
                if (!record.outstanding()) {
                    retiring = null;
                    return;
                }
                String version = record.versionForDelete(authorization.bearer);
                if (version == null) {
                    retiring = null;
                    unconfirmed(true);
                    return;
                }
                attempt = new Attempt(authorization, false, version, false);
            } else {
                if (token == null || (registrationCurrent(authorization) && token.equals(registeredToken))) {
                    return;
                }
                attempt = new Attempt(authorization, true, token, record.beginPut());
            }
            send(attempt);
        } catch (IOException | JSONException failure) {
            retry();
        }
    }

    private boolean registrationCurrent(Authorization authorization) {
        return registeredWith == authorization && !record.hasPendingPut() && !registrationBlocked();
    }

    private boolean registrationBlocked() {
        return disabled || loggedOut || !permissionAllowed;
    }

    private void stopPendingPut() {
        // A started PUT can return a version for deletion, but must not be retried.
        if (attempt != null && attempt.put) {
            attempt.putStopped = true;
        }
    }

    private void send(Attempt next) throws JSONException {
        String field = next.put ? "token" : "version";
        String body = new JSONObject().put("provider", "fcm").put(field, next.value).toString();
        Call call = http.request(origin, FcmRegistration.PATH, next.put ? "PUT" : "DELETE",
                body, next.authorization.bearer);
        inFlight = call;
        ++next.dispatches;
        http.execute(call, 4096, (response, failure) ->
                dispatcher.post(() -> complete(next, call, response)));
    }

    private void complete(Attempt sent, Call call, HttpTransport.Result response) {
        if (inFlight != call) {
            return;
        }
        inFlight = null;
        Authorization authorization = sent.authorization;
        if (response != null && response.status == 401) {
            attempt = null;
            if (authorization == retiring) {
                retiring = null;
                unconfirmed(true);
            }
            if (authorization == current) {
                clearAuthorization();
                listener.rejected(authorization.operation);
            }
            synchronize();
            return;
        }
        int expected = sent.put ? 200 : 204;
        if (response == null || (response.status != expected && !rejectedBeforeWrite(sent, response))) {
            retry();
            return;
        }
        sent.responseToSave = response;
        saveResponse(sent);
    }

    private void saveResponse(Attempt sent) {
        Authorization authorization = sent.authorization;
        HttpTransport.Result response = sent.responseToSave;
        try {
            if (response.status == 429) {
                record.rejectedPut();
            } else if (sent.put) {
                record.registered(authorization.bearer, response.body);
                registeredWith = sent.putStopped ? null : authorization;
                registeredToken = sent.value;
                if (!sent.putStopped && !registrationBlocked() && authorization == current
                        && sent.value.equals(token)) {
                    listener.event("push_registered");
                }
            } else {
                record.unregistered(authorization.bearer, sent.value);
                registeredWith = null;
                registeredToken = null;
                retiring = null;
                cleanupReported = false;
                listener.event("push_unregistered");
            }
            attempt = null;
        } catch (JSONException invalidResponse) {
            sent.responseToSave = null;
            retry();
            return;
        } catch (IOException failureToSave) {
            retry();
            return;
        }
        synchronize();
    }

    private void retry() {
        retryAt = SystemClock.elapsedRealtime() + 5000;
        listener.event("push_registration_retry");
        unconfirmed(false);
    }

    private static boolean rejectedBeforeWrite(Attempt sent, HttpTransport.Result response) {
        if (!sent.put || !sent.putStopped || !sent.newPendingPut || sent.dispatches != 1
                || response == null || response.followedUp || response.status != 429 || response.body == null) {
            return false;
        }
        try {
            return "PUSH_RATE_LIMITED".equals(new JSONObject(response.body).optString("code"));
        } catch (JSONException invalid) {
            return false;
        }
    }

    private void unconfirmed(boolean terminal) {
        if (registrationBlocked() && record.outstanding()) {
            if (!cleanupReported) {
                cleanupReported = true;
                listener.event("push_cleanup_unconfirmed");
            }
            if (terminal) finishLogoutCleanup(false);
        }
    }

    private void finishLogoutCleanup(boolean confirmed) {
        if (logoutWaiters == null) return;
        List<LogoutWaiter> waiters = logoutWaiters;
        logoutWaiters = null;
        for (LogoutWaiter waiter : waiters) waiter.complete(confirmed);
    }

    void expireLogoutCleanup(LogoutWaiter owner) {
        if (logoutWaiters != null && logoutWaiters.get(0) == owner) finishLogoutCleanup(false);
    }

    @Override
    public void close() {
        finishLogoutCleanup(false);
        if (inFlight != null) {
            inFlight.cancel();
            inFlight = null;
        }
        attempt = null;
        token = null;
        registeredToken = null;
        registeredWith = null;
        current = null;
        retiring = null;
    }
}
