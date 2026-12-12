package io.newim.reference_flutter

import android.content.Intent
import com.google.firebase.messaging.FirebaseMessagingService

internal const val FCM_TOKEN_CHANGED = "io.newim.reference_flutter.FCM_TOKEN_CHANGED"

class ReferenceMessagingService : FirebaseMessagingService() {
    override fun onNewToken(token: String) {
        sendBroadcast(Intent(FCM_TOKEN_CHANGED).setPackage(packageName))
    }
}
