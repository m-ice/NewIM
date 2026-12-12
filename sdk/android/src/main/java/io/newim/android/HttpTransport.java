package io.newim.android;

import java.io.IOException;
import java.nio.ByteBuffer;
import java.nio.charset.CharacterCodingException;
import java.nio.charset.CodingErrorAction;
import java.nio.charset.StandardCharsets;
import java.util.List;
import java.util.concurrent.TimeUnit;

import okhttp3.Call;
import okhttp3.Callback;
import okhttp3.MediaType;
import okhttp3.OkHttpClient;
import okhttp3.Request;
import okhttp3.RequestBody;
import okhttp3.Response;
import okhttp3.ResponseBody;
import okio.BufferedSource;

final class HttpTransport implements AutoCloseable {
    static final int MAX_BODY = 512 * 1024 - 4096;
    private static final MediaType JSON = MediaType.get("application/json");

    interface Reply {
        void onReply(Result result, String failure);
    }

    static final class Result {
        final int status;
        final String body;
        final String trace;
        final boolean followedUp;

        Result(int status, String body, String trace, boolean followedUp) {
            this.status = status;
            this.body = body;
            this.trace = trace;
            this.followedUp = followedUp;
        }
    }

    private final OkHttpClient client;

    HttpTransport() {
        this(new OkHttpClient.Builder());
    }

    HttpTransport(OkHttpClient.Builder builder) {
        client = builder.followRedirects(false)
                .followSslRedirects(false)
                .retryOnConnectionFailure(false)
                .connectTimeout(10, TimeUnit.SECONDS)
                .callTimeout(20, TimeUnit.SECONDS)
                .build();
    }

    Call request(ServerOrigin origin, String path, String method, String body, String bearer) {
        boolean allowed = ServerOrigin.isSettingsPath(path)
                ? method.equals("PATCH") || (method.equals("GET") && body.isEmpty())
                : !method.equals("PATCH");
        if (!allowed) throw new IllegalArgumentException("Invalid NewIM settings request");
        RequestBody payload = method.equals("GET") ? null : RequestBody.create(body, JSON);
        Request request = new Request.Builder().url(origin.endpoint(path, false).toString())
                .header("Authorization", "Bearer " + bearer)
                .method(method, payload)
                .build();
        return client.newCall(request);
    }

    void execute(Call call, int maximumBytes, Reply completion) {
        call.enqueue(new Callback() {
            @Override
            public void onFailure(Call request, IOException error) {
                completion.onReply(null, "temporary");
            }

            @Override
            public void onResponse(Call request, Response response) {
                try (Response reply = response) {
                    completion.onReply(read(reply, maximumBytes), null);
                } catch (InvalidBody invalid) {
                    completion.onReply(null, "protocol");
                } catch (IOException failure) {
                    completion.onReply(null, "temporary");
                }
            }
        });
    }

    private Result read(Response response, int limit) throws IOException {
        if (response.handshake() == null) {
            throw new InvalidBody();
        }
        int status = response.code();
        boolean followedUp = response.priorResponse() != null;
        if (status == 401) {
            String text = "";
            if (ServerOrigin.isFriendPath(response.request().url().encodedPath())) {
                try {
                    text = readBody(response.body(), Math.min(limit, 4096));
                } catch (IOException ignored) {
                    // A missing error body still carries the verified authentication rejection.
                }
            }
            return new Result(status, text, null, followedUp);
        }
        List<String> traces = response.headers("X-NewIM-Trace-Id");
        String trace = traces.size() == 1 ? traces.get(0) : null;
        return new Result(status, readBody(response.body(), limit), trace, followedUp);
    }

    private static String readBody(ResponseBody body, int limit) throws IOException {
        if (body == null) {
            return "";
        }
        BufferedSource source = body.source();
        if (body.contentLength() > limit || source.request((long) limit + 1)) {
            throw new InvalidBody();
        }
        try {
            return utf8(ByteBuffer.wrap(source.readByteArray()));
        } catch (CharacterCodingException invalid) {
            throw new InvalidBody();
        }
    }

    static String utf8(ByteBuffer bytes) throws CharacterCodingException {
        return StandardCharsets.UTF_8.newDecoder()
                .onMalformedInput(CodingErrorAction.REPORT)
                .onUnmappableCharacter(CodingErrorAction.REPORT)
                .decode(bytes).toString();
    }

    @Override
    public void close() {
        client.dispatcher().cancelAll();
        client.connectionPool().evictAll();
        client.dispatcher().executorService().shutdown();
    }

    private static final class InvalidBody extends IOException {}
}
