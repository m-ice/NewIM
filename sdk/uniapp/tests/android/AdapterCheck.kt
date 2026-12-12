package io.newim.uniapp.testhost

import android.app.Activity
import android.app.Instrumentation
import android.content.Intent
import android.os.Bundle
import android.os.Looper
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import org.json.JSONObject
import uts.sdk.modules.newimSession.UTSAndroid
import uts.sdk.modules.newimSession.closeSession
import uts.sdk.modules.newimSession.invokeSession
import uts.sdk.modules.newimSession.openSession
import uts.sdk.modules.newimSession.provideCredential
import uts.sdk.modules.newimSession.rejectCredential
import java.io.File
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.TimeUnit

class AdapterCheck : Instrumentation() {
    private data class Event(val session: String, val type: String, val body: JSONObject)
    private val events = ArrayBlockingQueue<Event>(256)

    override fun onCreate(arguments: Bundle?) {
        super.onCreate(arguments)
        start()
    }

    override fun onStart() {
        super.onStart()
        val result = Bundle()
        var activity: Activity? = null
        try {
            UTSAndroid.context = targetContext.applicationContext
            activity = startActivitySync(Intent(targetContext, TestHost::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
            val setup = JSONObject(File(targetContext.filesDir, "newim-fixture.json").readText())
            runScenario(setup)
            result.putString("stream", "NewIM UTS Android bridge order passed")
            finish(Activity.RESULT_OK, result)
        } catch (error: Exception) {
            val line = error.stackTrace.firstOrNull { it.className == AdapterCheck::class.java.name }?.lineNumber
            result.putString("stream", "NewIM UTS Android bridge failed: " + error.javaClass.simpleName + " " +
                (error as? IllegalStateException)?.message.orEmpty() + " (probe line $line)")
            finish(Activity.RESULT_CANCELED, result)
        } finally {
            activity?.finish()
        }
    }

    private fun runScenario(setup: JSONObject) {
        val origin = setup.getString("origin")
        val first = setup.getJSONObject("first")
        val second = setup.getJSONObject("second")
        checkRetiredHandle(origin, first)
        val firstId = open(origin, first)
        val firstRequest = request(firstId, first)
        check(rejectCredential(firstId, firstRequest)) { "first credential rejection" }
        val expiredRequest = request(firstId, first)
        check(!provideCredential(firstId, expiredRequest, first.getString("bearer"), "0")) { "invalid expiry" }
        val secondRequest = request(firstId, first)
        check(setOf(firstRequest, expiredRequest, secondRequest).size == 3) { "credential request identity" }
        check(!provideCredential(firstId, firstRequest, first.getString("bearer"), first.getString("expiry"))) {
            "retired request was accepted"
        }
        check(!provideCredential(firstId, expiredRequest, first.getString("bearer"), first.getString("expiry"))) {
            "expired request was accepted"
        }
        authorize(firstId, secondRequest, first)
        check(!provideCredential(firstId, secondRequest, first.getString("bearer"), first.getString("expiry"))) {
            "credential completed more than once"
        }
        await(firstId, "ready")
        val friend = acceptFriend(firstId)
        check(command(firstId, "send", "{\"frame\":12}") == "invalid_input") { "typed argument mapping" }
        check(command(firstId, "setPushNotificationPermission", "{\"allowed\":1}") == "invalid_input")
        call(firstId, "setPushNotificationPermission", JSONObject().put("allowed", false))
        call(firstId, "setPushNotificationPermission", JSONObject().put("allowed", true))
        val room = first.getString("room")
        val settingsRequest = JSONObject().put("requestId", "1").put("conversationId", room)
        call(firstId, "getConversationSettings", settingsRequest)
        val initialSettings = await(firstId, "conversation_settings").body
        check(initialSettings.getString("requestId") == "1" &&
            initialSettings.getJSONObject("settings").getString("version") == "0")
        val patch = settingsRequest.put("requestId", "2").put("expectedVersion", "0").put("pinned", 1)
        check(command(firstId, "updateConversationSettings", patch.toString()) == "invalid_input")
        call(firstId, "updateConversationSettings", patch.put("pinned", true).put("draft", "安卓草稿"))
        val savedSettings = await(firstId, "conversation_settings").body
        val settings = savedSettings.getJSONObject("settings")
        check(savedSettings.getString("requestId") == "2" && settings.getString("version") == "1" &&
            settings.getBoolean("pinned") && settings.getString("draft") == "安卓草稿")
        await(firstId, "ready")
        call(firstId, "selectConversation", JSONObject().put("conversationId", room))
        val frame = JSONObject().put("protocolVersion", 1).put("kind", "send")
            .put("body", JSONObject().put("clientMsgId", "uniapp_probe_sent").put("conversationId", room)
                .put("version", 1).put("type", "text").put("payload", JSONObject().put("text", "uniapp fixture")))
        call(firstId, "send", JSONObject().put("frame", frame.toString()))
        await(firstId, "send_queued", "send_ack")
        val ack = await(firstId, "send_ack").body
        check(ack.getString("clientMsgId") == "uniapp_probe_sent" && ack.get("conversationSeq") is String) {
            "durable ACK and decimal sequence"
        }
        sendPeer(origin, setup.getString("peer"), frame)
        val query = JSONObject().put("conversationId", room).put("limit", 20)
        var peerVisible = false
        repeat(3) {
            if (!peerVisible) {
                await(firstId, "messages_changed")
                call(firstId, "listMessages", query)
                val page = await(firstId, "messages").body.getJSONArray("items")
                peerVisible = (0 until page.length()).any { page.getJSONObject(it).getString("clientMsgId") == "uniapp_probe_peer" }
            }
        }
        check(peerVisible) { "subscribed account did not receive the peer message" }

        val secondId = switch(origin, second)
        val waiting = request(secondId, second)
        check(!closeSession(firstId) && command(firstId, "refreshDirectory", "{}") == "closed") { "stale session" }
        check(!provideCredential(firstId, waiting, first.getString("bearer"), first.getString("expiry"))) {
            "cross-session credential"
        }
        check(closeSession(secondId)) { "close while waiting for credentials" }
        check(!provideCredential(secondId, waiting, second.getString("bearer"), second.getString("expiry"))) {
            "closed credential request"
        }

        val switched = switch(origin, second)
        authorize(switched, request(switched, second), second)
        await(switched, "ready")
        val isolated = friendPage(switched, "isolated", "friends")
        check(isolated.isNull("revision") && isolated.getJSONArray("items").length() == 0) { "friend account isolation" }
        call(switched, "listConversations", JSONObject().put("limit", 20))
        val list = await(switched, "conversations").body.getJSONArray("items")
        check(list.length() == 1 && list.getJSONObject(0).getString("conversationId") == second.getString("room")) {
            "account directory isolation"
        }
        check(closeSession(switched))

        val reopened = switch(origin, first)
        try {
            authorize(reopened, request(reopened, first), first)
            await(reopened, "ready")
            val cached = friendPage(reopened, "reopened", "friends")
            check(cached.get("revision") == friend.second &&
                cached.getJSONArray("items").getJSONObject(0).getString("remark") == "安卓好友备注") { "friend reopen" }
            val removed = friendRequest(reopened, "remove", JSONObject().put("operation", "remove").put("peerId", friend.first))
            check(removed.getBoolean("removed") && syncFriends(reopened) != friend.second &&
                friendPage(reopened, "removed", "friends").getJSONArray("items").length() == 0) { "friend deletion replay" }
            call(reopened, "selectConversation", JSONObject().put("conversationId", room))
            call(reopened, "listMessages", JSONObject().put("conversationId", room).put("limit", 20))
            val saved = await(reopened, "messages").body.getJSONArray("items")
            check((0 until saved.length()).any { saved.getJSONObject(it).getString("clientMsgId") == "uniapp_probe_sent" }) {
                "message restored after reopening"
            }
            val pagingRoom = setup.getString("pagingRoom")
            val options = JSONObject().put("limit", 1)
            check(command(reopened, "listConversations", options.put("pinnedFirst", 1).toString()) == "invalid_input")
            check(command(reopened, "listConversations", options.put("pinnedFirst", JSONObject.NULL).toString()) ==
                "invalid_input")
            options.remove("pinnedFirst")
            call(reopened, "listConversations", options)
            val legacy = await(reopened, "conversations").body
            check(legacy.getJSONArray("items").getJSONObject(0).getString("conversationId") == pagingRoom)
            check(legacy.getString("next") == pagingRoom)
            options.put("after", legacy.getString("next")).put("pinnedFirst", true)
            check(command(reopened, "listConversations", options.toString()) == "invalid_input")
            call(reopened, "listConversations", options.put("pinnedFirst", false))
            val legacyEnd = await(reopened, "conversations").body
            check(legacyEnd.getJSONArray("items").getJSONObject(0).getString("conversationId") == room &&
                legacyEnd.isNull("next")) { "legacy conversation cursor" }

            options.remove("after")
            call(reopened, "listConversations", options.put("pinnedFirst", true))
            val pinnedPage = await(reopened, "conversations").body
            val pinned = pinnedPage.getJSONArray("items").getJSONObject(0)
            check(pinned.getString("conversationId") == room) { "pinned conversation missing from first page" }
            val restored = pinned.getJSONObject("settings")
            check(restored.getString("version") == "1" && restored.getString("draft") == "安卓草稿") {
                "draft restored from committed directory after reopening"
            }
            check(restored.getBoolean("pinned"))
            call(reopened, "listConversations", options.put("after", pinnedPage.getString("next")))
            val ordinary = await(reopened, "conversations").body
            check(ordinary.getJSONArray("items").getJSONObject(0).getString("conversationId") == pagingRoom &&
                ordinary.isNull("next")) { "pinned conversation cursor" }
            call(reopened, "logout", JSONObject())
            val resumed = command(reopened, "resume", "{}")
            check(resumed == "closed") { "resume after logout returned '$resumed'" }
            check(command(reopened, "listMessages", query.toString()) == "closed") { "read after logout" }
            check(command(reopened, "listCachedFriends", "{}") == "closed") { "friend read after logout" }
        } finally {
            closeSession(reopened)
        }
    }

    private fun acceptFriend(id: String): Pair<String, String> {
        check(command(id, "friendRequest", "{\"requestId\":\"invalid\",\"request\":[]}") == "invalid_input")
        check(command(id, "syncFriends", "{\"requestId\":\"invalid\",\"limit\":1,\"refresh\":null}") == "invalid_input")
        val revision = syncFriends(id)
        val first = friendPage(id, "first_application", "incoming")
        val application = first.getJSONArray("items").getJSONObject(0)
        check(first.get("revision") == revision && application.getString("requestId") == "harmony_incoming")
        val next = friendPage(id, "next_application", "incoming", first.getJSONObject("next"))
        check(next.get("revision") == revision && next.getJSONArray("items").getJSONObject(0)
            .getString("requestId") == "uniapp_other_application")
        val peer = application.getString("applicantId")
        val accepted = friendRequest(id, "accept", JSONObject().put("operation", "respond")
            .put("applicantId", peer).put("requestId", application.getString("requestId")).put("decision", "accept"))
        check(accepted.getJSONObject("application").getString("state") == "accepted")
        friendRequest(id, "remark", JSONObject().put("operation", "remark").put("peerId", peer).put("remark", "安卓好友备注"))
        return peer to syncFriends(id)
    }

    private fun friendRequest(id: String, requestId: String, request: JSONObject): JSONObject {
        call(id, "friendRequest", JSONObject().put("requestId", requestId).put("request", request))
        val result = await(id, "friend_result", "friend_failed").body
        check(result.getString("requestId") == requestId && result.getString("operation") == request.getString("operation"))
        return result.getJSONObject("result")
    }

    private fun syncFriends(id: String): String {
        repeat(24) {
            call(id, "syncFriends", JSONObject().put("requestId", "friend_sync").put("limit", 1))
            val status = await(id, "friends_synced", "friend_failed").body
            check(status.getString("requestId") == "friend_sync")
            if (!status.getBoolean("hasMore")) return status.get("revision") as String
        }
        error("friend sync did not finish")
    }

    private fun friendPage(id: String, requestId: String, collection: String, after: JSONObject? = null): JSONObject {
        val query = JSONObject().put("requestId", requestId).put("collection", collection).put("limit", 1)
        if (after != null) query.put("afterId", after.getString("id")).put("afterRequestId", after.getString("requestId"))
        call(id, "listCachedFriends", query)
        val page = await(id, "cached_friends").body
        check(page.getString("requestId") == requestId && page.getString("collection") == collection)
        return page
    }

    private fun checkRetiredHandle(origin: String, account: JSONObject) {
        val retired = open(origin, account)
        try {
            val pending = request(retired, account)
            call(retired, "logout", JSONObject())
            check(!provideCredential(retired, pending, account.getString("bearer"), account.getString("expiry")))
            check(!rejectCredential(retired, pending))
            val longMethod = command(retired, "x".repeat(33), "{}")
            check(longMethod == "closed") { "oversized method after logout returned '$longMethod'" }
            val largeBody = command(retired, "listMessages", " ".repeat(256 * 1024 + 1))
            check(largeBody == "closed") { "oversized body after logout returned '$largeBody'" }
        } finally {
            check(closeSession(retired)) { "retired handle could not be released" }
        }
    }

    private fun sendPeer(origin: String, token: String, frame: JSONObject) {
        frame.getJSONObject("body").put("clientMsgId", "uniapp_probe_peer")
        val request = Request.Builder().url(origin + "/api/v1/messages")
            .header("Authorization", "Bearer " + token)
            .post(frame.toString().toRequestBody("application/json".toMediaType())).build()
        OkHttpClient().newCall(request).execute().use { response ->
            check(response.isSuccessful) { "peer send failed" }
        }
    }

    private fun switch(origin: String, account: JSONObject): String {
        var id = ""
        runOnMainSync {
            id = open(origin, account)
            events.clear()
        }
        return id
    }

    private fun open(origin: String, account: JSONObject): String =
        openSession(origin, account.getString("account")) { handle, type, json ->
            if (Looper.myLooper() == Looper.getMainLooper()) {
                events.offer(Event(handle, type, JSONObject(json)))
            }
        }

    private fun request(id: String, account: JSONObject): String {
        val body = await(id, "credential_required").body
        check(body.getString("account") == account.getString("account") && body.getString("cause").isNotBlank()) {
            "credential account or cause"
        }
        return body.getString("request")
    }

    private fun authorize(id: String, request: String, setup: JSONObject) {
        check(provideCredential(id, request, setup.getString("bearer"), setup.getString("expiry"))) {
            "current credential request"
        }
    }

    private fun command(id: String, method: String, json: String): String {
        val result = ArrayBlockingQueue<String>(1)
        invokeSession(id, method, json) { result.offer(it) }
        return checkNotNull(result.poll(18, TimeUnit.SECONDS)) { "command callback did not arrive" }
    }

    private fun call(id: String, method: String, args: JSONObject) {
        check(command(id, method, args.toString()).isEmpty()) { "command rejected: " + method }
    }

    private fun await(id: String, expected: String, rejectBefore: String? = null): Event {
        val deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(18)
        while (System.nanoTime() < deadline) {
            val next = events.poll(200, TimeUnit.MILLISECONDS) ?: continue
            check(next.session == id) { "callback from retired session" }
            check(next.type != "adapter_error" && next.type != rejectBefore) { "unexpected event before " + expected }
            if (next.type == expected) return next
        }
        error("missing event " + expected)
    }
}
