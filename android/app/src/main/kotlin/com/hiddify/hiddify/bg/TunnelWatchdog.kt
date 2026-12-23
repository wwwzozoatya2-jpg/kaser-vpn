package com.hiddify.hiddify.bg

import android.net.ConnectivityManager
import android.net.Network
import android.util.Log
import com.hiddify.core.api.v2.hcommon.Empty
import com.hiddify.core.api.v2.hcore.CoreClient
import com.hiddify.core.api.v2.hcore.OutboundGroupList
import com.hiddify.core.api.v2.hcore.SelectOutboundRequest
import com.hiddify.core.api.v2.hcore.UrlTestRequest
import com.hiddify.hiddify.Application
import com.hiddify.hiddify.utils.GrpcClientProvider
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.channels.ReceiveChannel
import kotlinx.coroutines.channels.SendChannel
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull

/**
 * Kaser: notices a tunnel that died while the phone sat in a pocket, and brings it back.
 *
 * The core reports "started" for as long as its TUN exists, and the app shows that as Connected.
 * Nothing in the chain measures whether a packet actually gets through, so a tunnel whose socket
 * died (an expired carrier mapping, a server that stopped answering, a network change the tunnel
 * did not follow) stays up in name only: the notification is there, the app says Connected, and
 * there is no internet until the user disconnects and connects again.
 *
 * This runs inside the running service, next to the core, and is the only thing that keeps a test
 * going while the app is closed: hiddify-core's own monitor stops testing after ten minutes with
 * no activity, which is exactly the state a phone in a pocket is in.
 *
 * What it does, cheapest first, and it never stops the service because a check failed:
 * 1. every few minutes, test the server in use through the core (the core's own test, because the
 *    app excludes itself from the VPN: a request from the app would test the phone, not the tunnel);
 * 2. a failure is retested once, so a passing radio blip never moves him;
 * 3. still failing: switch the selector to another member and back, which makes the core drop the
 *    dead connections and dial fresh ones;
 * 4. still failing: test every server in the group and move him to the fastest that answers;
 * 5. nothing answers: the network is gone rather than the server, so wait longer each time and
 *    keep trying, up to five minutes apart.
 */
class TunnelWatchdog(
    private val mutualTls: Boolean,
    private val onRecovering: () -> Unit,
    private val onRecovered: (String) -> Unit,
) {
    companion object {
        private const val TAG = "A/TunnelWatchdog"

        /** The selector every server of the profile hangs under, in the core's own config. */
        private const val selectTag = "select"

        /** How often a check runs. The screen being off means the phone is idle: check rarely. */
        private const val screenOnInterval = 120_000L
        private const val screenOffInterval = 300_000L

        /** The first check waits for the tunnel to settle, so a connect is not read as a failure. */
        private const val firstCheckDelay = 45_000L
        private const val bootRecoveryCheckDelay = 5_000L

        /** The core tests a proxy with a five second timeout, so a dead one has answered by then. */
        private const val settleTime = 6_000L
        private const val resultWait = 12_000L
        private const val retestGap = 5_000L

        /** After a recovery that did not work, wait longer before the next try. */
        private const val firstBackoff = 60_000L
        private const val maxBackoff = 300_000L

        /** What the core writes when a test timed out, instead of a delay in milliseconds. */
        private const val timeoutDelay = 65535
    }

    private val scope = CoroutineScope(Dispatchers.IO + SupervisorJob())
    private val wake = Channel<Unit>(Channel.CONFLATED)

    private var job: Job? = null
    private var client: CoreClient? = null
    @Volatile
    private var backoff = 0L
    private var networkCallback: ConnectivityManager.NetworkCallback? = null

    /** The groups as the core last sent them: who is selected, and every server's last delay. */
    @Volatile
    private var groups: OutboundGroupList? = null

    /** Epoch ms until which automated probes/switches yield to an active manual switch. */
    @Volatile
    private var pauseUntilMs = 0L

    fun pauseFor(durationMs: Long) {
        if (durationMs <= 0L) return
        val until = System.currentTimeMillis() + durationMs
        if (until > pauseUntilMs) pauseUntilMs = until
    }

    private fun isPaused(): Boolean = System.currentTimeMillis() < pauseUntilMs

    fun start(fastInitialCheck: Boolean = false) {
        if (job != null) return
        backoff = 0
        registerNetworkChanges()
        job = scope.launch {
            launch { readGroups() }
            delay(if (fastInitialCheck) bootRecoveryCheckDelay else firstCheckDelay)
            while (isActive) {
                // a network change wakes the loop early: that is when a tunnel most often dies
                withTimeoutOrNull(if (backoff > 0) backoff else interval()) { wake.receive() }
                if (!isActive) break
                try {
                    check()
                } catch (e: CancellationException) {
                    throw e
                } catch (e: Exception) {
                    Log.w(TAG, "check failed: ${e.message}")
                }
            }
        }
    }

    fun stop() {
        job?.cancel()
        job = null
        client = null
        groups = null
        unregisterNetworkChanges()
    }

    private fun interval() = if (Application.powerManager.isInteractive) screenOnInterval else screenOffInterval

    /** Keeps the newest group snapshot, so a check reads what the core already measured. */
    private suspend fun readGroups() {
        while (true) {
            var responses: ReceiveChannel<OutboundGroupList>? = null
            var requests: SendChannel<Empty>? = null
            try {
                val call = coreClient() ?: throw IllegalStateException("no core client")
                val (out, incoming) = call.OutboundsInfo().execute()
                requests = out
                responses = incoming
                out.send(Empty())
                while (true) {
                    // the core sends on every test result; a quiet half minute reopens the stream
                    val list = withTimeoutOrNull(30_000) { incoming.receive() } ?: break
                    groups = list
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                if (channelLost(e)) {
                    Log.d(TAG, "group stream lost the channel: ${e.message}")
                    client = null
                    groups = null
                } else {
                    Log.d(TAG, "group stream: ${e.message}")
                }
                delay(5_000)
            } finally {
                runCatching { requests?.close() }
                runCatching { responses?.cancel() }
            }
        }
    }

    private fun coreClient(): CoreClient? {
        client?.let { return it }
        return try {
            GrpcClientProvider.grpcClient(mutualTls).create(CoreClient::class).also { client = it }
        } catch (e: Exception) {
            Log.d(TAG, "the core is not answering yet: ${e.message}")
            null
        }
    }

    private suspend fun check() {
        // Yield to a manual outbound switch so automated probes/round-trips do not collide with it.
        if (isPaused()) return
        // No network at all: there is nothing to test and nothing to fix until it comes back.
        if (Application.connectivity.activeNetwork == null) {
            slowDown()
            return
        }
        val core = coreClient() ?: return
        val active = activeTag(core) ?: return
        val first = healthy(core, active) ?: return lostChannel()
        if (first) {
            recovered(active)
            return
        }
        delay(retestGap)
        if (isPaused()) return
        val second = healthy(core, active) ?: return lostChannel()
        if (second) {
            recovered(active)
            return
        }
        if (isPaused()) return

        // Dead. From here on it is a recovery, and the notification says so.
        onRecovering()
        Log.i(TAG, "the tunnel stopped carrying traffic; bringing it back")

        // 1. another member and back: the selection changes, so the core drops the dead connections
        if (roundTrip(core, active) && healthy(core, active) == true) {
            recovered(active)
            return
        }
        if (isPaused()) return

        // 2. the fastest server that still answers
        val fastest = fastestAnswering(core)
        if (fastest != null && fastest != active) {
            select(core, fastest)
            delay(4_000)
            if (healthy(core, fastest) == true) {
                Log.i(TAG, "moved the connection to $fastest")
                backoff = 0
                onRecovered(fastest)
                return
            }
        }

        // 3. nothing answers: the network is gone rather than the server. Keep the tunnel up.
        slowDown()
    }

    private fun recovered(tag: String) {
        if (backoff > 0) Log.i(TAG, "the tunnel is answering again")
        backoff = 0
        onRecovered(tag)
    }

    private suspend fun activeTag(core: CoreClient): String? {
        val info = runCatching { core.GetSystemInfo().executeBlocking(Empty()) }.getOrNull() ?: return null
        return info.current_outbound.ifBlank { null }
    }

    /**
     * Tests [tag] through the core and reads the answer.
     *
     * The delay the core last knew is read first: a test that has not finished leaves the old
     * number in place, so a value that never changed is not proof of anything, and the check waits
     * past the core's own five second timeout before trusting a number that was already there.
     */
    private suspend fun healthy(core: CoreClient, tag: String): Boolean? {
        val before = delayOf(tag)
        var lost = false
        runCatching { core.UrlTest().executeBlocking(UrlTestRequest(tag = tag)) }
            .onFailure {
                // a call that never reached the core says nothing about the tunnel
                if (channelLost(it)) lost = true else Log.d(TAG, "asking for a test of $tag: ${it.message}")
            }
        if (lost) return null
        var waited = 0L
        while (waited < resultWait) {
            delay(500)
            waited += 500
            val now = delayOf(tag) ?: continue
            if (now == timeoutDelay) return false
            if (now in 1 until timeoutDelay && (now != before || waited >= settleTime)) return true
        }
        return false
    }

    /**
     * Whether [e] says only that the channel to the core went away, not that the tunnel is dead.
     *
     * A weak network closes the HTTP/2 transport under the gRPC client ("transport is closing",
     * "Connection is being forcefully terminated", UNAVAILABLE), and every call on it then fails
     * until a new client is made. A check that reads that as "nothing answers" would move him off a
     * server that was fine, so it is treated as no answer at all.
     */
    private fun channelLost(e: Throwable): Boolean {
        var current: Throwable? = e
        var depth = 0
        while (current != null && depth < 5) {
            val text = "${current.message ?: ""} ${current::class.java.simpleName}"
            if (text.contains("transport is closing", true)) return true
            if (text.contains("forcefully terminated", true)) return true
            if (text.contains("Connection error", true)) return true
            if (text.contains("UNAVAILABLE", true)) return true
            if (text.contains("unavailable", true) && text.contains("GrpcException", true)) return true
            current = current.cause
            depth++
        }
        return false
    }

    /**
     * The channel died, which is not evidence about the tunnel: drop what came down it (a stale
     * delay would otherwise be read as a live number) and let the group stream re-arm on a fresh
     * client. Nothing is switched and no recovery is announced.
     */
    private fun lostChannel() {
        Log.w(TAG, "the channel to the core went away; not judging the tunnel on it")
        client = null
        groups = null
    }

    private fun delayOf(tag: String): Int? {
        val list = groups ?: return null
        for (group in list.items) {
            for (item in group.items) {
                if (item.tag == tag) return item.url_test_delay
            }
        }
        return null
    }

    /** Switches the selection away from [active] and back, so the core dials fresh connections. */
    private suspend fun roundTrip(core: CoreClient, active: String): Boolean {
        val other = groups?.items?.flatMap { it.items }?.firstOrNull { it.tag != active && !it.is_group }?.tag
            ?: groups?.items?.flatMap { it.items }?.firstOrNull { it.tag != active }?.tag
            ?: return false
        select(core, other)
        delay(2_000)
        select(core, active)
        delay(3_000)
        // a failed second select must not leave him on a server he did not pick
        if (activeTag(core) != active) select(core, active)
        return true
    }

    /** Tests every server of the group and answers the fastest one that came back. */
    private suspend fun fastestAnswering(core: CoreClient): String? {
        val members = groups?.items
            ?.flatMap { it.items }
            ?.filter { !it.is_group }
            ?.map { it.tag }
            ?.distinct()
            ?: return null
        if (members.isEmpty()) return null
        // one call each: the core's request carries a single tag here, and these are a few
        for (member in members) {
            runCatching { core.UrlTest().executeBlocking(UrlTestRequest(tag = member)) }
                .onFailure { Log.d(TAG, "testing $member: ${it.message}") }
        }
        // they are tested a few at a time; a big profile needs longer than one server
        delay(resultWait)
        return groups?.items
            ?.flatMap { it.items }
            ?.filter { !it.is_group && it.url_test_delay in 1 until timeoutDelay }
            ?.minByOrNull { it.url_test_delay }
            ?.tag
    }

    private suspend fun select(core: CoreClient, tag: String) {
        if (isPaused()) return
        runCatching {
            core.SelectOutbound().executeBlocking(SelectOutboundRequest(group_tag = selectTag, outbound_tag = tag))
        }.onFailure { Log.w(TAG, "selecting $tag: ${it.message}") }
    }

    private fun slowDown() {
        backoff = if (backoff == 0L) firstBackoff else minOf(backoff * 2, maxBackoff)
        Log.i(TAG, "no server answered; trying again in ${backoff / 1000}s")
    }

    /** A new network is the moment a tunnel most often stops working: look at it right away. */
    private fun registerNetworkChanges() {
        if (networkCallback != null) return
        val callback = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) {
                backoff = 0L
                wake.trySend(Unit)
            }

            override fun onLost(network: Network) {
                wake.trySend(Unit)
            }
        }
        runCatching { Application.connectivity.registerDefaultNetworkCallback(callback) }
            .onSuccess { networkCallback = callback }
            .onFailure { Log.d(TAG, "cannot watch the network: ${it.message}") }
    }

    private fun unregisterNetworkChanges() {
        val callback = networkCallback ?: return
        networkCallback = null
        runCatching { Application.connectivity.unregisterNetworkCallback(callback) }
    }
}
