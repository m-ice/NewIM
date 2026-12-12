package io.newim.android;

import android.system.ErrnoException;
import android.system.Os;
import android.system.OsConstants;
import android.system.StructStat;

import org.json.JSONException;
import org.json.JSONObject;

import java.io.File;
import java.io.FileDescriptor;
import java.io.FileOutputStream;
import java.io.IOException;
import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;
import java.util.Arrays;

final class FcmRegistration {
    static final String PATH = "/api/v1/push/registration";
    private static final String SHA256 = "SHA-256";
    private static final int MAX_BYTES = 512;
    // Read the kernel flag from the NDK because OsConstants exposes it from API 27.
    private static final int OPEN_FLAGS = OsConstants.O_RDONLY | OsConstants.O_NOFOLLOW
            | OsConstants.O_NONBLOCK | NativeBridge.closeOnExecFlag();

    private final File root;
    private final File file;
    private Record state;

    private static final class Record {
        final long version;
        final byte[] bearerHash;
        final boolean pendingPut;
        final boolean disabled;

        Record(long version, byte[] bearerHash, boolean pendingPut, boolean disabled) {
            this.version = version;
            this.bearerHash = bearerHash;
            this.pendingPut = pendingPut;
            this.disabled = disabled;
        }
    }

    FcmRegistration(File directory) throws IOException {
        root = directory;
        file = new File(root, "fcm-registration");
        state = load();
    }

    boolean disabled() {
        return state.disabled;
    }

    boolean outstanding() {
        return state.pendingPut || state.version != 0;
    }

    boolean hasPendingPut() {
        return state.pendingPut;
    }

    String versionForDelete(String bearer) {
        if (state.pendingPut || state.version == 0 || !Arrays.equals(state.bearerHash, hash(bearer))) {
            return null;
        }
        return Long.toString(state.version);
    }

    void setDisabled(boolean disabled) throws IOException {
        if (state.disabled != disabled) {
            save(new Record(state.version, state.bearerHash, state.pendingPut, disabled));
        }
    }

    boolean beginPut() throws IOException {
        if (!state.pendingPut) {
            save(new Record(state.version, state.bearerHash, true, state.disabled));
            return true;
        }
        return false;
    }

    void rejectedPut() throws IOException {
        save(new Record(state.version, state.bearerHash, false, state.disabled));
    }

    void registered(String bearer, String response) throws IOException, JSONException {
        JSONObject json = new JSONObject(response);
        Object version = json.get("version");
        if (!(version instanceof String)) {
            throw new JSONException("Invalid FCM registration version");
        }
        long parsed = parseVersion((String) version);
        save(new Record(parsed, hash(bearer), false, state.disabled));
    }

    void unregistered(String bearer, String version) throws IOException {
        if (!version.equals(versionForDelete(bearer))) {
            throw new IOException("FCM registration changed before cleanup");
        }
        save(new Record(0, null, false, state.disabled));
    }

    static String requireToken(String token) {
        if (token == null || token.isEmpty() || token.length() > 4096) {
            throw new NewIMException(NewIMException.INVALID_INPUT);
        }
        for (int i = 0; i < token.length(); ++i) {
            char value = token.charAt(i);
            if (value < 0x21 || value > 0x7e) {
                throw new NewIMException(NewIMException.INVALID_INPUT);
            }
        }
        return token;
    }

    private Record load() throws IOException {
        FileDescriptor descriptor;
        try {
            descriptor = Os.open(file.getPath(), OPEN_FLAGS, 0);
        } catch (ErrnoException failure) {
            if (failure.errno == OsConstants.ENOENT) {
                return new Record(0, null, false, false);
            }
            throw new IOException("Cannot open FCM registration", failure);
        }
        try {
            StructStat stat = Os.fstat(descriptor);
            if (!OsConstants.S_ISREG(stat.st_mode)) {
                throw new IOException("FCM registration must be a regular file");
            }
            if (stat.st_size <= 0 || stat.st_size > MAX_BYTES) {
                return uncertain();
            }
            byte[] bytes = new byte[MAX_BYTES + 1];
            int length = 0;
            while (length < bytes.length) {
                int count = Os.read(descriptor, bytes, length, bytes.length - length);
                if (count <= 0) {
                    break;
                }
                length += count;
            }
            if (length != stat.st_size) {
                return uncertain();
            }
            JSONObject saved = new JSONObject(HttpTransport.utf8(ByteBuffer.wrap(bytes, 0, length)));
            long version = saved.has("version") ? parseVersion(saved.getString("version")) : 0;
            byte[] fingerprint = version == 0 ? null
                    : android.util.Base64.decode(saved.getString("bearerHash"), android.util.Base64.NO_WRAP);
            if (fingerprint != null && fingerprint.length != 32) {
                return uncertain();
            }
            return new Record(version, fingerprint, saved.getBoolean("pendingPut"), saved.getBoolean("disabled"));
        } catch (JSONException | IllegalArgumentException | java.nio.charset.CharacterCodingException corrupt) {
            return uncertain();
        } catch (ErrnoException failure) {
            throw new IOException("Cannot read FCM registration", failure);
        } finally {
            close(descriptor);
        }
    }

    private void save(Record next) throws IOException {
        final byte[] bytes;
        try {
            JSONObject data = new JSONObject().put("pendingPut", next.pendingPut).put("disabled", next.disabled);
            if (next.version != 0) {
                data.put("version", Long.toString(next.version));
                data.put("bearerHash", android.util.Base64.encodeToString(next.bearerHash, android.util.Base64.NO_WRAP));
            }
            bytes = data.toString().getBytes(StandardCharsets.UTF_8);
        } catch (JSONException invalid) {
            throw new IOException("Cannot encode FCM registration", invalid);
        }
        File temporary = File.createTempFile(".fcm-registration-", ".tmp", root);
        try {
            try (FileOutputStream output = new FileOutputStream(temporary)) {
                output.write(bytes);
                output.getFD().sync();
            }
            Os.rename(temporary.getPath(), file.getPath());
            FileDescriptor parent = Os.open(root.getPath(), OPEN_FLAGS, 0);
            try {
                if (!OsConstants.S_ISDIR(Os.fstat(parent).st_mode)) {
                    throw new IOException("FCM registration parent must be a directory");
                }
                Os.fsync(parent);
            } finally {
                close(parent);
            }
            state = next;
        } catch (ErrnoException failure) {
            throw new IOException("Cannot replace FCM registration", failure);
        } finally {
            temporary.delete();
        }
    }

    private static void close(FileDescriptor descriptor) throws IOException {
        try {
            Os.close(descriptor);
        } catch (ErrnoException failure) {
            throw new IOException("Cannot close FCM registration descriptor", failure);
        }
    }

    private static Record uncertain() {
        return new Record(0, null, true, true);
    }

    private static long parseVersion(String value) throws JSONException {
        try {
            long version = Long.parseLong(value);
            if (version > 0 && Long.toString(version).equals(value)) {
                return version;
            }
        } catch (NumberFormatException invalid) {
            // Versions use canonical positive int64 decimal strings.
        }
        throw new JSONException("Invalid FCM registration version");
    }

    private static byte[] hash(String bearer) {
        try {
            return MessageDigest.getInstance(SHA256).digest(bearer.getBytes(StandardCharsets.UTF_8));
        } catch (NoSuchAlgorithmException impossible) {
            throw new AssertionError(impossible);
        }
    }
}
