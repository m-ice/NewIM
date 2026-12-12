package uts.sdk.modules.newimSession

import io.newim.android.NewIMSession
import java.util.UUID
import java.util.concurrent.CompletableFuture
import java.util.concurrent.Executor
import java.util.concurrent.TimeUnit

internal class CredentialRequests(
    private val callbackExecutor: Executor,
    private val request: (requestId: String, account: String, cause: String) -> Unit,
    private val timeoutMs: Long = 8_000,
) {
    private class Pending(val id: String, val deadline: Long) {
        val value = CompletableFuture<NewIMSession.Credential>()
        fun active(): Boolean = !value.isDone && System.nanoTime() - deadline < 0
    }

    private var closed = false
    private var pending: Pending? = null

    fun acquire(account: String, cause: String): NewIMSession.Credential {
        val waiting = synchronized(this) {
            check(!closed && pending == null)
            Pending(UUID.randomUUID().toString(), System.nanoTime() + TimeUnit.MILLISECONDS.toNanos(timeoutMs))
                .also { pending = it }
        }
        try {
            callbackExecutor.execute {
                if (isCurrent(waiting)) {
                    try {
                        request(waiting.id, account, cause)
                    } catch (failure: Exception) {
                        waiting.value.completeExceptionally(failure)
                    }
                }
            }
            return waiting.value.get(waiting.deadline - System.nanoTime(), TimeUnit.NANOSECONDS)
        } finally {
            synchronized(this) {
                if (pending === waiting) pending = null
            }
        }
    }

    @Synchronized
    fun provide(id: String, bearer: String, expiry: String): Boolean {
        val waiting = pending?.takeIf { it.id == id && it.active() } ?: return false
        val until = expiry.toLongOrNull() ?: return false
        if (until.toString() != expiry || until <= System.currentTimeMillis()) return false
        val credential = try {
            NewIMSession.Credential(bearer, until)
        } catch (_: IllegalArgumentException) {
            return false
        }
        return waiting.value.complete(credential)
    }

    @Synchronized
    fun reject(id: String): Boolean {
        val waiting = pending?.takeIf { it.id == id && it.active() } ?: return false
        return waiting.value.completeExceptionally(IllegalStateException("credentials_unavailable"))
    }

    @Synchronized
    fun close() {
        closed = true
        pending?.value?.cancel(false)
        pending = null
    }

    @Synchronized
    private fun isCurrent(waiting: Pending): Boolean =
        !closed && pending === waiting && waiting.active()
}
