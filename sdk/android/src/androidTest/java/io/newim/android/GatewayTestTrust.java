package io.newim.android;

import android.content.Context;
import android.os.Build;

import java.io.IOException;
import java.io.InputStream;
import java.security.GeneralSecurityException;
import java.security.KeyStore;
import java.security.cert.Certificate;
import java.security.cert.CertificateFactory;

import javax.net.ssl.SSLContext;
import javax.net.ssl.TrustManagerFactory;
import javax.net.ssl.X509TrustManager;

import okhttp3.OkHttpClient;

/** Gives the Android 6 test process the fixture trust anchor supplied by the test APK. */
final class GatewayTestTrust implements AutoCloseable {
    private SSLContext previous;
    private SSLContext context;
    private X509TrustManager manager;

    GatewayTestTrust(Context app) throws GeneralSecurityException, IOException {
        if (Build.VERSION.SDK_INT >= 24) {
            return;
        }
        int resource = app.getResources().getIdentifier("newim_fixture_ca", "raw", app.getPackageName());
        Certificate certificate;
        try (InputStream input = app.getResources().openRawResource(resource)) {
            certificate = CertificateFactory.getInstance("X.509").generateCertificate(input);
        }
        KeyStore roots = KeyStore.getInstance(KeyStore.getDefaultType());
        roots.load(null, null);
        roots.setCertificateEntry("fixture", certificate);
        TrustManagerFactory factory = TrustManagerFactory.getInstance(TrustManagerFactory.getDefaultAlgorithm());
        factory.init(roots);
        manager = (X509TrustManager) factory.getTrustManagers()[0];
        context = SSLContext.getInstance("TLS");
        context.init(null, new X509TrustManager[] {manager}, null);
        previous = SSLContext.getDefault();
        // The SDK's WebSocket uses the process default SSLContext.
        SSLContext.setDefault(context);
    }

    OkHttpClient.Builder http() {
        OkHttpClient.Builder builder = new OkHttpClient.Builder();
        if (context != null) {
            builder.sslSocketFactory(context.getSocketFactory(), manager);
        }
        return builder;
    }

    @Override
    public void close() {
        if (previous != null) {
            SSLContext.setDefault(previous);
        }
    }
}
