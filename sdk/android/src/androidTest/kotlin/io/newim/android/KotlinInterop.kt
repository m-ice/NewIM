package io.newim.android

import android.content.Context
import org.json.JSONObject
import java.io.File
import java.net.URI
import java.util.concurrent.TimeUnit

internal object KotlinInterop {
    @JvmStatic
    fun verifyPublicSession(context: Context, endpoint: URI, account: String) {
        NewIMSession.open(context, endpoint, account, { _, _ -> error("unexpected credential request") }, {}).use {
            it.refreshDirectory().get(5, TimeUnit.SECONDS)
            it.logout().get(5, TimeUnit.SECONDS)
        }
    }

    @JvmStatic
    fun verifyReopen(directory: File, account: String) {
        NativeEventLoop(directory, account).use { native ->
            val events = mutableListOf<String>()
            native.step(JSONObject().put("type", "network_available")) {
                events.add(it.getString("type"))
            }
            check(events == listOf("credentials_required")) { "reopened store must authenticate again" }
        }
    }
}
