package io.newim.reference_flutter

import android.Manifest
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.ApplicationInfo
import android.content.pm.PackageManager
import android.os.Build
import android.os.Bundle
import android.util.Log
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import com.google.firebase.FirebaseApp
import com.google.firebase.messaging.FirebaseMessaging
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import io.newim.android.NewIMSession
import io.newim.flutter.NewIMFlutterPlugin
import org.json.JSONObject
import java.io.File
import java.net.URI

class MainActivity : FlutterActivity() {
    private var newIMPlugin: NewIMFlutterPlugin? = null
    private var fixtureChannel: MethodChannel? = null
    private var messaging: FirebaseMessaging? = null
    private var requestedNotifications = false
    private var tokenRequest = 0
    private var submittedToken: String? = null
    private val tokenUpdates = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            refreshFcmToken()
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        if (FirebaseApp.getApps(this).none { it.name == FirebaseApp.DEFAULT_APP_NAME }) return
        messaging = FirebaseMessaging.getInstance()
        ContextCompat.registerReceiver(this, tokenUpdates, IntentFilter(FCM_TOKEN_CHANGED),
            ContextCompat.RECEIVER_NOT_EXPORTED)
        reportNotificationPermission(notificationsAllowed())
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val plugin = flutterEngine.plugins.get(NewIMFlutterPlugin::class.java) as? NewIMFlutterPlugin
            ?: return
        newIMPlugin = plugin
        submittedToken = null
        if (applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE == 0) return

        if (resources.getIdentifier("newim_fixture_ca", "raw", packageName) != 0) {
            val channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, FIXTURE_CHANNEL)
            fixtureChannel = channel
            channel.setMethodCallHandler { call, result ->
                if (call.method == "loadCredentials") {
                    result.success(configureCredentials(plugin, fixture = true))
                } else {
                    result.notImplemented()
                }
            }
        } else {
            configureCredentials(plugin, fixture = false)
        }
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        fixtureChannel?.setMethodCallHandler(null)
        fixtureChannel = null
        super.cleanUpFlutterEngine(flutterEngine)
    }

    private fun configureCredentials(plugin: NewIMFlutterPlugin, fixture: Boolean): Boolean {
        val file = File(filesDir, "newim-reference-credentials.json")
        val configured = runCatching { readCredentials(file) }.getOrNull() ?: return false
        val gateway = runCatching { URI(configured.getString("gateway")) }.getOrNull() ?: return false
        if (!"https".equals(gateway.scheme, ignoreCase = true) || gateway.host.isNullOrEmpty() ||
            gateway.userInfo != null || gateway.query != null || gateway.fragment != null ||
            (fixture && gateway.host != "127.0.0.1")
        ) return false

        plugin.setCredentialProvider(gateway) { account, _ ->
            val current = readCredentials(file)
            require(current.getString("account") == account &&
                URI(current.getString("gateway")) == gateway)
            NewIMSession.Credential(current.getString("bearer"), current.getLong("expires_at_ms"))
        }
        if (gateway.host == "127.0.0.1" && configured.optBoolean("push_fixture") &&
            FirebaseApp.getApps(this).none { it.name == FirebaseApp.DEFAULT_APP_NAME }
        ) {
            plugin.setFcmRegistrationAllowed(true)
            plugin.setFcmToken("newim_flutter_fixture")
        }
        return true
    }

    override fun onResume() {
        super.onResume()
        if (messaging == null) return
        if (notificationsAllowed()) {
            refreshFcmToken()
        } else {
            reportNotificationPermission(false)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU && !requestedNotifications &&
                checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) {
                requestedNotifications = true
                requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), NOTIFICATION_REQUEST)
            }
        }
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == NOTIFICATION_REQUEST) refreshFcmToken()
    }

    override fun onDestroy() {
        if (messaging != null) unregisterReceiver(tokenUpdates)
        messaging = null
        newIMPlugin = null
        super.onDestroy()
    }

    private fun notificationsAllowed() = NotificationManagerCompat.from(this).areNotificationsEnabled()

    private fun reportNotificationPermission(allowed: Boolean) {
        newIMPlugin?.setFcmRegistrationAllowed(allowed)
        if (!allowed) submittedToken = null
    }

    private fun refreshFcmToken() {
        val fcm = messaging ?: return
        val allowed = notificationsAllowed()
        reportNotificationPermission(allowed)
        if (!allowed) return
        val request = ++tokenRequest
        fcm.token.addOnCompleteListener { result ->
            if (request != tokenRequest || messaging !== fcm || !notificationsAllowed()) return@addOnCompleteListener
            if (!result.isSuccessful) {
                Log.w("NewIM", "FCM token retrieval failed")
                return@addOnCompleteListener
            }
            val plugin = newIMPlugin ?: return@addOnCompleteListener
            val token = result.result
            if (!token.isNullOrEmpty() && submittedToken != token) {
                plugin.setFcmToken(token)
                submittedToken = token
            }
        }
    }

    private fun readCredentials(file: File): JSONObject {
        require(file.length() in 1..16384)
        return JSONObject(file.readText())
    }

    private companion object {
        const val NOTIFICATION_REQUEST = 7401
        const val FIXTURE_CHANNEL = "io.newim.reference_flutter/test_fixture"
    }
}
