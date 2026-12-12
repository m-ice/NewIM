package uts.sdk.modules.newimSession

import android.content.Context
import android.os.Handler
import android.os.Looper
import io.newim.android.NewIMException
import io.newim.android.NewIMSession
import java.io.IOException
import java.net.URI
import java.util.UUID
import java.util.concurrent.ExecutionException
import java.util.concurrent.Executor
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.TimeoutException
import java.util.concurrent.atomic.AtomicInteger
import org.json.JSONException
import org.json.JSONObject

object NewIMAndroid {
    private val main = Handler(Looper.getMainLooper())
    private val worker = Executors.newSingleThreadExecutor { task -> Thread(task, "newim-uniapp") }
    private val commands = AtomicInteger()
    private val accountEvents = setOf(
        "conversation_settings", "conversation_settings_failed", "friend_result", "friend_failed",
        "friends_synced", "cached_friends"
    )

    @Volatile
    private var current: Session? = null

    private class Session(val id: String, listener: (String, String, String) -> Unit) {
        @Volatile
        var listener: ((String, String, String) -> Unit)? = listener

        // The platform command executor owns the SDK handle and sets logout state.
        var sdk: NewIMSession? = null
        @Volatile
        var loggedOut = false
        val credentials = CredentialRequests(Executor { main.post(it) }, { request, account, cause ->
            deliver(this, "credential_required", JSONObject().put("type", "credential_required").put("request", request)
                .put("account", account).put("cause", cause).toString())
        })

        fun invalidate() {
            listener = null
            credentials.close()
        }
    }

    @Synchronized
    fun open(context: Context?, origin: String, account: String, listener: (String, String, String) -> Unit): String {
        val session = Session(UUID.randomUUID().toString(), listener)
        val previous = current
        current = session
        previous?.invalidate()
        worker.execute {
            try {
                previous?.sdk?.close()
                if (current === session) {
                    val app = requireNotNull(context).applicationContext
                    session.sdk = NewIMSession.open(app, URI.create(origin), account,
                        session.credentials::acquire) { event -> deliver(session, event.type, event.json) }
                }
            } catch (error: Exception) {
                openFailed(session, status(error))
            } catch (_: LinkageError) {
                openFailed(session, "internal_failure")
            }
        }
        return session.id
    }

    @Synchronized
    fun close(id: String): Boolean {
        val session = current?.takeIf { it.id == id } ?: return false
        current = null
        session.invalidate()
        worker.execute { session.sdk?.close() }
        return true
    }

    @Synchronized
    fun provideCredential(id: String, request: String, bearer: String, expiry: String): Boolean =
        current?.takeIf { it.id == id && !it.loggedOut }?.credentials?.provide(request, bearer, expiry) ?: false

    @Synchronized
    fun rejectCredential(id: String, request: String): Boolean =
        current?.takeIf { it.id == id && !it.loggedOut }?.credentials?.reject(request) ?: false

    @Synchronized
    fun invoke(id: String, method: String, json: String, result: (String) -> Unit) {
        val session = current?.takeIf { it.id == id }
        if (session == null || session.loggedOut) {
            reply(result, "closed")
            return
        }
        // A hostile or broken consumer should not be able to enqueue unbounded command bodies.
        if (method.length > 32 || json.length > 256 * 1024) {
            reply(result, "invalid_input")
            return
        }
        if (commands.get() >= 64) {
            reply(result, "busy")
            return
        }
        commands.incrementAndGet()
        worker.execute {
            val code = try {
                val sdk = session.sdk
                if (current !== session || sdk == null || session.loggedOut) {
                    "closed"
                } else {
                    val args = JSONObject(json)
                    if (method == "logout") {
                        session.loggedOut = true
                        session.credentials.close()
                    }
                    dispatch(sdk, method, args)
                    ""
                }
            } catch (error: Exception) {
                status(error)
            } catch (_: LinkageError) {
                "internal_failure"
            }
            main.post {
                commands.decrementAndGet()
                complete(result, if (current === session) code else "closed")
            }
        }
    }

    private fun reply(result: (String) -> Unit, code: String) {
        main.post { complete(result, code) }
    }

    private fun complete(result: (String) -> Unit, code: String) {
        try {
            result(code)
        } catch (_: Exception) {
            // A consumer may already have released its command callback.
        }
    }

    private fun openFailed(session: Session, code: String) {
        main.post {
            try {
                deliver(session, "adapter_error", JSONObject().put("type", "adapter_error")
                    .put("code", code).toString())
            } finally {
                close(session.id)
            }
        }
    }

    private fun deliver(session: Session, type: String, json: String) {
        if (current !== session) return
        if (session.loggedOut && type in accountEvents) return
        try {
            session.listener?.invoke(session.id, type, json)
        } catch (_: Exception) {
            // A consumer exception must not interrupt delivery of subsequent native events.
        }
    }

    private fun dispatch(sdk: NewIMSession, method: String, args: JSONObject) {
        val result = when (method) {
            "selectConversation" -> sdk.selectConversation(args.optionalString("conversationId"))
            "refreshDirectory" -> sdk.refreshDirectory()
            "send" -> sdk.send(args.string("frame"))
            "resumeSend" -> sdk.resumeSend(args.string("clientId"))
            "dismissSend" -> sdk.dismissSend(args.string("clientId"))
            "listConversations" -> sdk.listConversations(
                args.optionalString("after"), args.limit(),
                (args.opt("pinnedFirst") ?: false) as? Boolean ?: throw IllegalArgumentException()
            )
            "getConversationSettings" -> sdk.getConversationSettings(
                args.string("requestId"), args.string("conversationId")
            )
            "updateConversationSettings" -> sdk.updateConversationSettings(
                args.string("requestId"), args.string("conversationId"), args.string("expectedVersion"),
                args.optionalBoolean("pinned"), args.optionalBoolean("muted"), args.optionalString("draft")
            )
            "friendRequest" -> sdk.friendRequest(args.string("requestId"), args.getJSONObject("request").toString())
            "syncFriends" -> sdk.syncFriends(
                args.string("requestId"),
                (args.opt("refresh") ?: false) as? Boolean ?: throw IllegalArgumentException(),
                args.limit()
            )
            "listCachedFriends" -> sdk.listCachedFriends(
                args.string("requestId"), args.string("collection"),
                args.optionalString("afterId"), args.optionalString("afterRequestId"), args.limit()
            )
            "listMessages" -> sdk.listMessages(args.string("conversationId"), args.optionalString("after"), args.limit())
            "listPending" -> sdk.listPending(args.optionalString("after"), args.limit())
            "resume" -> sdk.resume()
            "takeMetrics" -> sdk.takeMetrics()
            "syncFromNotification" -> sdk.syncFromNotification(args.string("marker"))
            "setPushToken" -> sdk.setFcmToken(args.string("token"))
            "setPushNotificationPermission" -> sdk.setFcmNotificationPermission(
                args.get("allowed") as? Boolean ?: throw IllegalArgumentException()
            )
            "enablePushRegistration" -> sdk.enableFcmRegistration()
            "disablePushRegistration" -> sdk.disableFcmRegistration()
            "logout" -> sdk.logout()
            else -> throw UnsupportedOperationException()
        }
        result.get(15, TimeUnit.SECONDS)
    }

    private fun JSONObject.string(name: String): String =
        get(name) as? String ?: throw IllegalArgumentException()

    private fun JSONObject.optionalString(name: String): String? = if (isNull(name)) null else string(name)

    private fun JSONObject.optionalBoolean(name: String): Boolean? =
        if (isNull(name)) null else get(name) as? Boolean ?: throw IllegalArgumentException()

    private fun JSONObject.limit(): Int = get("limit") as? Int ?: throw IllegalArgumentException()

    private fun status(error: Throwable): String = when (error) {
        is ExecutionException -> error.cause?.let(::status) ?: "internal_failure"
        is NewIMException -> when (error.status) {
            NewIMException.INVALID_INPUT -> "invalid_input"
            NewIMException.CLOSED -> "closed"
            NewIMException.BUSY -> "busy"
            NewIMException.STORE_UNAVAILABLE -> "store_unavailable"
            else -> "internal_failure"
        }
        is IllegalArgumentException, is JSONException -> "invalid_input"
        is UnsupportedOperationException -> "unsupported_method"
        is IOException -> "store_unavailable"
        is TimeoutException -> "busy"
        else -> "internal_failure"
    }
}
