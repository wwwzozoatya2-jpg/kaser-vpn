package com.hiddify.hiddify.bg

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.util.Log
import io.flutter.plugin.common.EventChannel
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.net.Inet4Address
import java.net.InetSocketAddress
import java.net.NetworkInterface
import java.net.ServerSocket
import java.net.Socket
import java.util.Locale
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.ScheduledExecutorService
import java.util.concurrent.ScheduledFuture
import java.util.concurrent.SynchronousQueue
import java.util.concurrent.ThreadFactory
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong

/**
 * Every Proxy-style unauthenticated LAN TCP relay running inside the VPNService/BoxService
 * lifecycle on Android.
 *
 * Listens on `0.0.0.0:<port>` (default 8888) and forwards raw TCP streams (HTTP, HTTPS CONNECT,
 * SOCKS5) to the local mixed inbound at `127.0.0.1:<mixedPort>`.
 *
 * - No authentication required (`authRequired = false`).
 * - Instant ON/OFF toggle and live port change without disconnecting the VPN.
 * - Never logs client payloads, URLs, credentials, or server secrets.
 */
object KaserLanProxy {

    private const val TAG = "A/KaserLanProxy"
    private const val PREFS_NAME = "FlutterSharedPreferences"
    const val KEY_PORT = "flutter.kaser_lan_proxy_port"
    const val KEY_ENABLED = "flutter.kaser_lan_proxy_enabled"
    private const val KEY_MIXED_PORT = "flutter.mixed-port"

    const val DEFAULT_PORT = 8888
    const val DEFAULT_MIXED_PORT = 12334
    private const val MIN_PORT = 1024
    private const val MAX_PORT = 65535
    private const val MAX_ACTIVE_CONNECTIONS = 128
    private const val MAX_WORKER_THREADS = 264
    private const val CONNECT_TIMEOUT_MS = 5_000
    private const val BUFFER_SIZE = 16_384
    private const val TICK_INTERVAL_MS = 1_000L

    private val lock = Any()
    private val mainHandler = Handler(Looper.getMainLooper())

    @Volatile
    private var eventSink: EventChannel.EventSink? = null

    @Volatile
    private var running: Boolean = false

    @Volatile
    private var currentPort: Int = DEFAULT_PORT

    @Volatile
    private var currentMixedPort: Int = DEFAULT_MIXED_PORT

    @Volatile
    private var lastError: String? = null

    private var serverSocket: ServerSocket? = null
    private var workerPool: ThreadPoolExecutor? = null
    private var scheduler: ScheduledExecutorService? = null
    private var tickFuture: ScheduledFuture<*>? = null

    private val activeSockets = ConcurrentHashMap.newKeySet<Socket>()
    private val activeConnections = AtomicInteger(0)
    private val totalConnections = AtomicLong(0L)
    private val totalSentBytes = AtomicLong(0L)
    private val totalRecvBytes = AtomicLong(0L)

    @Volatile
    private var sentBps: Long = 0L

    @Volatile
    private var recvBps: Long = 0L

    @Volatile
    private var maxSentBps: Long = 0L

    @Volatile
    private var maxRecvBps: Long = 0L

    @Volatile
    private var prevSampleSent: Long = 0L

    @Volatile
    private var prevSampleRecv: Long = 0L

    @Volatile
    private var prevSampleTimeMs: Long = 0L

    private class DeviceStats(
        val ip: String,
        val firstSeenMs: Long,
    ) {
        val activeCount = AtomicInteger(0)
        val bytesSent = AtomicLong(0L)
        val bytesRecv = AtomicLong(0L)

        @Volatile
        var lastSeenMs: Long = firstSeenMs
    }

    private val devices = ConcurrentHashMap<String, DeviceStats>()
    private val knownDeviceIps = ConcurrentHashMap.newKeySet<String>()

    fun setEventSink(sink: EventChannel.EventSink?) {
        eventSink = sink
        if (sink != null) {
            emitSnapshot(buildSnapshot(newDeviceIp = null))
        }
    }

    fun readPersistedPort(context: Context): Int {
        val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        val value = readIntCompat(prefs, KEY_PORT, DEFAULT_PORT)
        return if (isValidPort(value)) value else DEFAULT_PORT
    }

    fun readPersistedEnabled(context: Context): Boolean {
        val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        return runCatching { prefs.getBoolean(KEY_ENABLED, false) }.getOrDefault(false)
    }

    fun readMixedPort(context: Context): Int {
        val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        val value = readIntCompat(prefs, KEY_MIXED_PORT, DEFAULT_MIXED_PORT)
        return if (isValidPort(value)) value else DEFAULT_MIXED_PORT
    }

    private fun readIntCompat(
        prefs: android.content.SharedPreferences,
        key: String,
        defaultValue: Int,
    ): Int {
        return try {
            val raw = prefs.all[key] ?: return defaultValue
            when (raw) {
                is Long -> raw.toInt()
                is Int -> raw
                is Number -> raw.toInt()
                is String -> raw.toIntOrNull() ?: defaultValue
                else -> defaultValue
            }
        } catch (_: Exception) {
            defaultValue
        }
    }

    private fun savePort(context: Context, port: Int) {
        val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        // Flutter shared_preferences stores Dart int values as Long on Android.
        prefs.edit().putLong(KEY_PORT, port.toLong()).apply()
    }

    private fun saveEnabled(context: Context, enabled: Boolean) {
        val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        prefs.edit().putBoolean(KEY_ENABLED, enabled).apply()
    }

    fun isValidPort(port: Int): Boolean = port in MIN_PORT..MAX_PORT

    fun isRunning(): Boolean = running

    fun start(
        context: Context,
        requestedPort: Int? = null,
        requestedMixedPort: Int? = null,
    ): Map<String, Any?> {
        synchronized(lock) {
            val port = requestedPort?.takeIf { isValidPort(it) } ?: readPersistedPort(context)
            val mixedPort = requestedMixedPort?.takeIf { isValidPort(it) } ?: readMixedPort(context)
            savePort(context, port)
            currentMixedPort = mixedPort

            if (running && currentPort == port && serverSocket?.isClosed == false) {
                lastError = null
                saveEnabled(context, true)
                val snap = buildSnapshot(newDeviceIp = null)
                emitSnapshot(snap)
                return snap
            }

            stopLocked(persistDisabled = false)

            val socket = try {
                ServerSocket().apply {
                    reuseAddress = true
                    bind(InetSocketAddress("0.0.0.0", port), 64)
                }
            } catch (e: IOException) {
                lastError = e.message?.take(120) ?: e.javaClass.simpleName
                currentPort = port
                running = false
                saveEnabled(context, false)
                Log.w(TAG, "failed to bind port $port: ${e.javaClass.simpleName}")
                val snap = buildSnapshot(newDeviceIp = null)
                emitSnapshot(snap)
                return snap
            }

            val threadIndex = AtomicInteger(0)
            val factory = ThreadFactory { runnable ->
                Thread(runnable, "KaserLanProxy-${threadIndex.incrementAndGet()}").apply {
                    isDaemon = true
                }
            }
            val pool = ThreadPoolExecutor(
                0,
                MAX_WORKER_THREADS,
                30L,
                TimeUnit.SECONDS,
                SynchronousQueue(),
                factory,
            )
            val sched = Executors.newSingleThreadScheduledExecutor { runnable ->
                Thread(runnable, "KaserLanProxy-Tick").apply { isDaemon = true }
            }

            currentPort = port
            serverSocket = socket
            workerPool = pool
            scheduler = sched
            running = true
            lastError = null
            prevSampleSent = totalSentBytes.get()
            prevSampleRecv = totalRecvBytes.get()
            prevSampleTimeMs = System.currentTimeMillis()
            sentBps = 0L
            recvBps = 0L
            saveEnabled(context, true)

            pool.execute { acceptLoop(socket, pool) }
            tickFuture = sched.scheduleAtFixedRate(
                { onTick() },
                TICK_INTERVAL_MS,
                TICK_INTERVAL_MS,
                TimeUnit.MILLISECONDS,
            )

            Log.i(TAG, "started on 0.0.0.0:$port -> 127.0.0.1:$mixedPort")
            val snap = buildSnapshot(newDeviceIp = null)
            emitSnapshot(snap)
            return snap
        }
    }

    fun stop(context: Context? = null, persistDisabled: Boolean = true): Map<String, Any?> {
        synchronized(lock) {
            if (context != null) {
                currentPort = readPersistedPort(context)
                currentMixedPort = readMixedPort(context)
                if (persistDisabled) saveEnabled(context, false)
            }
            stopLocked(persistDisabled = persistDisabled && context == null)
            val snap = buildSnapshot(newDeviceIp = null)
            emitSnapshot(snap)
            return snap
        }
    }

    private fun stopLocked(persistDisabled: Boolean) {
        val wasRunning = running
        running = false
        tickFuture?.cancel(true)
        tickFuture = null
        scheduler?.shutdownNow()
        scheduler = null

        val srv = serverSocket
        serverSocket = null
        runCatching { srv?.close() }

        for (sock in activeSockets) {
            runCatching { sock.close() }
        }
        activeSockets.clear()
        activeConnections.set(0)

        for (stats in devices.values) {
            stats.activeCount.set(0)
        }
        knownDeviceIps.clear()

        sentBps = 0L
        recvBps = 0L

        workerPool?.shutdownNow()
        workerPool = null

        if (wasRunning) {
            Log.i(TAG, "stopped")
        }
        if (persistDisabled) {
            // Caller had no context; handled by caller when available.
        }
    }

    fun setPort(context: Context, port: Int, mixedPort: Int? = null): Map<String, Any?> {
        if (!isValidPort(port)) {
            lastError = "invalid_port"
            val snap = buildSnapshot(newDeviceIp = null)
            emitSnapshot(snap)
            return snap
        }
        synchronized(lock) {
            if (mixedPort != null && isValidPort(mixedPort)) {
                currentMixedPort = mixedPort
            }
            val wasRunning = running
            val previousPort = currentPort
            if (!wasRunning) {
                currentPort = port
                lastError = null
                savePort(context, port)
                val snap = buildSnapshot(newDeviceIp = null)
                emitSnapshot(snap)
                return snap
            }
            if (previousPort == port && serverSocket?.isClosed == false) {
                lastError = null
                savePort(context, port)
                val snap = buildSnapshot(newDeviceIp = null)
                emitSnapshot(snap)
                return snap
            }
            val started = start(context, requestedPort = port, requestedMixedPort = currentMixedPort)
            return started
        }
    }

    fun setMixedPort(mixedPort: Int) {
        if (isValidPort(mixedPort)) {
            currentMixedPort = mixedPort
        }
    }

    fun resetStats(context: Context? = null): Map<String, Any?> {
        synchronized(lock) {
            if (context != null && !running) {
                currentPort = readPersistedPort(context)
                currentMixedPort = readMixedPort(context)
            }
            totalConnections.set(0L)
            totalSentBytes.set(0L)
            totalRecvBytes.set(0L)
            sentBps = 0L
            recvBps = 0L
            maxSentBps = 0L
            maxRecvBps = 0L
            prevSampleSent = 0L
            prevSampleRecv = 0L
            prevSampleTimeMs = System.currentTimeMillis()
            // Keep currently active device entries with zeroed byte counters so active counts stay accurate.
            devices.entries.removeIf { it.value.activeCount.get() <= 0 }
            for (stats in devices.values) {
                stats.bytesSent.set(0L)
                stats.bytesRecv.set(0L)
            }
            knownDeviceIps.clear()
            knownDeviceIps.addAll(devices.keys)
            val snap = buildSnapshot(newDeviceIp = null)
            emitSnapshot(snap)
            return snap
        }
    }

    fun getStatus(context: Context): Map<String, Any?> {
        synchronized(lock) {
            if (!running) {
                currentPort = readPersistedPort(context)
                currentMixedPort = readMixedPort(context)
            }
            return buildSnapshot(newDeviceIp = null)
        }
    }

    private fun acceptLoop(server: ServerSocket, pool: ThreadPoolExecutor) {
        while (running && !server.isClosed) {
            val client = try {
                server.accept()
            } catch (_: Exception) {
                break
            }
            if (!running) {
                runCatching { client.close() }
                break
            }
            if (activeConnections.get() >= MAX_ACTIVE_CONNECTIONS) {
                runCatching { client.close() }
                continue
            }
            try {
                pool.execute { handleClient(client, pool) }
            } catch (_: RejectedExecutionException) {
                runCatching { client.close() }
            }
        }
    }

    private fun handleClient(client: Socket, pool: ThreadPoolExecutor) {
        val now = System.currentTimeMillis()
        val rawIp = client.inetAddress?.hostAddress ?: "unknown"
        val clientIp = rawIp.removePrefix("::ffff:")

        activeSockets.add(client)
        activeConnections.incrementAndGet()
        totalConnections.incrementAndGet()

        val stats = devices.compute(clientIp) { ip, existing ->
            val target = existing ?: DeviceStats(ip, now)
            target.lastSeenMs = now
            target.activeCount.incrementAndGet()
            target
        }!!

        if (knownDeviceIps.add(clientIp)) {
            emitSnapshot(buildSnapshot(newDeviceIp = clientIp))
        }

        var upstream: Socket? = null
        try {
            client.tcpNoDelay = true
            val targetPort = currentMixedPort
            val up = Socket()
            up.tcpNoDelay = true
            up.connect(InetSocketAddress("127.0.0.1", targetPort), CONNECT_TIMEOUT_MS)
            upstream = up
            activeSockets.add(up)

            val reverseFuture = try {
                pool.submit {
                    pipe(
                        input = up.getInputStream(),
                        output = client.getOutputStream(),
                        stats = stats,
                        isUpload = false,
                        outSocket = client,
                    )
                }
            } catch (_: RejectedExecutionException) {
                null
            }

            if (reverseFuture == null) {
                return
            }

            pipe(
                input = client.getInputStream(),
                output = up.getOutputStream(),
                stats = stats,
                isUpload = true,
                outSocket = up,
            )

            runCatching { reverseFuture.get() }
        } catch (_: Exception) {
            // Connection reset/timeout/refused — normal during LAN browsing; do not log payload/IP.
        } finally {
            stats.activeCount.updateAndGet { if (it > 0) it - 1 else 0 }
            stats.lastSeenMs = System.currentTimeMillis()
            activeConnections.updateAndGet { if (it > 0) it - 1 else 0 }
            activeSockets.remove(client)
            upstream?.let {
                activeSockets.remove(it)
                runCatching { it.close() }
            }
            runCatching { client.close() }
        }
    }

    private fun pipe(
        input: InputStream,
        output: OutputStream,
        stats: DeviceStats,
        isUpload: Boolean,
        outSocket: Socket,
    ) {
        val buf = ByteArray(BUFFER_SIZE)
        try {
            while (running) {
                val read = input.read(buf)
                if (read <= 0) break
                output.write(buf, 0, read)
                output.flush()
                val delta = read.toLong()
                if (isUpload) {
                    totalSentBytes.addAndGet(delta)
                    stats.bytesSent.addAndGet(delta)
                } else {
                    totalRecvBytes.addAndGet(delta)
                    stats.bytesRecv.addAndGet(delta)
                }
                stats.lastSeenMs = System.currentTimeMillis()
            }
            runCatching { outSocket.shutdownOutput() }
        } catch (_: Exception) {
            runCatching { outSocket.close() }
        }
    }

    private fun onTick() {
        if (!running) return
        val now = System.currentTimeMillis()
        val elapsed = (now - prevSampleTimeMs).coerceAtLeast(1L)
        val curSent = totalSentBytes.get()
        val curRecv = totalRecvBytes.get()
        val sBps = (((curSent - prevSampleSent).coerceAtLeast(0L)) * 1000L) / elapsed
        val rBps = (((curRecv - prevSampleRecv).coerceAtLeast(0L)) * 1000L) / elapsed
        prevSampleSent = curSent
        prevSampleRecv = curRecv
        prevSampleTimeMs = now
        sentBps = sBps
        recvBps = rBps
        if (sBps > maxSentBps) maxSentBps = sBps
        if (rBps > maxRecvBps) maxRecvBps = rBps

        emitSnapshot(buildSnapshot(newDeviceIp = null))
    }

    private fun buildSnapshot(newDeviceIp: String?): Map<String, Any?> {
        val deviceList = devices.values
            .sortedWith(
                compareByDescending<DeviceStats> { it.activeCount.get() }
                    .thenByDescending { it.lastSeenMs },
            )
            .map { d ->
                mapOf(
                    "ip" to d.ip,
                    "activeCount" to d.activeCount.get(),
                    "bytesSent" to d.bytesSent.get(),
                    "bytesRecv" to d.bytesRecv.get(),
                    "firstSeenMs" to d.firstSeenMs,
                    "lastSeenMs" to d.lastSeenMs,
                )
            }

        return mapOf(
            "running" to running,
            "port" to currentPort,
            "mixedPort" to currentMixedPort,
            "authRequired" to false,
            "addresses" to enumerateLocalIpv4Addresses(),
            "activeConnections" to activeConnections.get(),
            "totalConnections" to totalConnections.get(),
            "sentBps" to sentBps,
            "recvBps" to recvBps,
            "maxSentBps" to maxSentBps,
            "maxRecvBps" to maxRecvBps,
            "totalSentBytes" to totalSentBytes.get(),
            "totalRecvBytes" to totalRecvBytes.get(),
            "connectedDevices" to deviceList,
            "newDeviceIp" to newDeviceIp,
            "error" to lastError,
        )
    }

    private fun emitSnapshot(snapshot: Map<String, Any?>) {
        val sink = eventSink ?: return
        mainHandler.post {
            runCatching { sink.success(snapshot) }
        }
    }

    private fun enumerateLocalIpv4Addresses(): List<Map<String, String>> {
        val results = mutableListOf<Pair<Int, Map<String, String>>>()
        try {
            val interfaces = NetworkInterface.getNetworkInterfaces() ?: return emptyList()
            while (interfaces.hasMoreElements()) {
                val iface = interfaces.nextElement() ?: continue
                if (!iface.isUp || iface.isLoopback || iface.isVirtual) continue
                val name = iface.name.orEmpty().lowercase(Locale.ROOT)
                if (isExcludedInterface(name)) continue
                val addrs = iface.inetAddresses
                while (addrs.hasMoreElements()) {
                    val addr = addrs.nextElement()
                    if (addr !is Inet4Address) continue
                    if (addr.isLoopbackAddress || addr.isAnyLocalAddress || addr.isMulticastAddress || addr.isLinkLocalAddress) {
                        continue
                    }
                    val ip = addr.hostAddress ?: continue
                    val (kind, label, priority) = classifyInterface(name, ip)
                    results.add(
                        priority to mapOf(
                            "ip" to ip,
                            "interface" to iface.name.orEmpty(),
                            "kind" to kind,
                            "label" to label,
                        ),
                    )
                }
            }
        } catch (_: Exception) {
            return emptyList()
        }
        return results
            .sortedWith(compareBy<Pair<Int, Map<String, String>>> { it.first }.thenBy { it.second["ip"] })
            .map { it.second }
    }

    private fun isExcludedInterface(name: String): Boolean {
        return name == "lo" ||
            name.startsWith("tun") ||
            name.startsWith("tap") ||
            name.startsWith("ppp") ||
            name.startsWith("utun") ||
            name.startsWith("wg") ||
            name.startsWith("ipsec") ||
            name.startsWith("tailscale") ||
            name.startsWith("veth") ||
            name.startsWith("docker")
    }

    private fun classifyInterface(name: String, ip: String): Triple<String, String, Int> {
        val isHotspotSubnet = ip.startsWith("192.168.43.") ||
            ip.startsWith("192.168.137.") ||
            ip.startsWith("172.20.10.") ||
            ip.startsWith("192.168.49.")
        return when {
            name.startsWith("ap") ||
                name.startsWith("swlan") ||
                name.startsWith("softap") ||
                name.startsWith("hotspot") ||
                name.startsWith("tether") ||
                name.startsWith("p2p") ||
                (name.startsWith("wlan") && name != "wlan0" && isHotspotSubnet) ->
                Triple("hotspot", "Hotspot", 0)
            name.startsWith("wlan") || name.startsWith("wl") || name.startsWith("wifi") || name == "en0" ->
                if (isHotspotSubnet && name != "wlan0") {
                    Triple("hotspot", "Hotspot", 0)
                } else {
                    Triple("wifi", "Wi-Fi", 1)
                }
            name.startsWith("rndis") || name.startsWith("usb") || name.startsWith("ncm") || name.startsWith("enx") ->
                Triple("usb", "USB", 2)
            name.startsWith("eth") || name.startsWith("enp") || name.startsWith("ens") || name.startsWith("eno") ->
                Triple("ethernet", "Ethernet", 3)
            else ->
                if (isHotspotSubnet) Triple("hotspot", "Hotspot", 0) else Triple("other", "LAN", 4)
        }
    }
}
