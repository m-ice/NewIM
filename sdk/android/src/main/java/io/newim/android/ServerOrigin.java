package io.newim.android;

import java.io.File;
import java.net.URI;
import java.net.URISyntaxException;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;
import java.util.Locale;
import java.util.regex.Pattern;

final class ServerOrigin {
    private static final Pattern API = Pattern.compile("/api/v1/[a-z0-9/-]+");
    private static final Pattern SETTINGS =
            Pattern.compile("/api/v1/conversations/[A-Za-z0-9_-]{1,128}/settings");
    final URI uri;

    ServerOrigin(URI server) {
        String path = server.getRawPath();
        if (!"https".equalsIgnoreCase(server.getScheme()) || server.getHost() == null
                || server.getRawUserInfo() != null || server.getRawQuery() != null
                || server.getRawFragment() != null || !(path.isEmpty() || path.equals("/"))
                || server.getPort() == 0 || server.getPort() > 65535) {
            throw new IllegalArgumentException("Expected an HTTPS gateway origin");
        }
        uri = address("https", server.getHost().toLowerCase(Locale.ROOT),
                server.getPort() == 443 ? -1 : server.getPort(), null);
    }

    File accountDirectory(File root, String account) {
        final byte[] digest;
        try {
            digest = MessageDigest.getInstance("SHA-256")
                    .digest((uri + "\n" + account).getBytes(StandardCharsets.UTF_8));
        } catch (NoSuchAlgorithmException impossible) {
            throw new AssertionError(impossible);
        }
        StringBuilder key = new StringBuilder(digest.length * 2);
        for (byte value : digest) {
            key.append(Character.forDigit((value >>> 4) & 15, 16))
                    .append(Character.forDigit(value & 15, 16));
        }
        return new File(root, key.toString());
    }

    URI endpoint(String path, boolean socket) {
        boolean allowed = isSettingsPath(path) ? !socket : API.matcher(path).matches() && !path.contains("//");
        if (!allowed) {
            throw new IllegalArgumentException("Invalid NewIM gateway path");
        }
        return address(socket ? "wss" : "https", uri.getHost(), uri.getPort(), path);
    }

    static boolean isSettingsPath(String path) { return SETTINGS.matcher(path).matches(); }

    static boolean isFriendPath(String path) { return path.startsWith("/api/v1/friends/"); }

    private static URI address(String scheme, String host, int port, String path) {
        try {
            return new URI(scheme, null, host, port, path, null, null);
        } catch (URISyntaxException invalid) {
            throw new IllegalArgumentException("Invalid NewIM gateway address");
        }
    }
}
