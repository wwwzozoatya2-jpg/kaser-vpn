package com.hiddify.hiddify.bg

import android.os.Build
import android.util.Base64
import android.util.Log
import org.json.JSONArray
import org.json.JSONObject
import java.io.BufferedInputStream
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.InputStream
import java.io.OutputStream
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.Socket
import java.security.SecureRandom
import java.security.cert.X509Certificate
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.regex.Pattern
import javax.net.ssl.SNIHostName
import javax.net.ssl.SSLContext
import javax.net.ssl.SSLSocket
import javax.net.ssl.SSLSocketFactory
import javax.net.ssl.TrustManager
import javax.net.ssl.X509TrustManager

/**
 * Android local TCP injector running inside VPNService / BoxService.
 *
 * Calls [protectSocket] on every outbound TCP socket before connect() so traffic never loops back
 * into tun0, and never logs host, proxy, user, password, SNI, or payload content.
 */
class KaserSshInjector(private val protectSocket: (Socket) -> Unit) {

    data class PayloadChunk(val data: String, val delayBeforeMs: Long)

    data class Entry(
        val host: String,
        val port: Int,
        val mode: String,
        val sni: String,
        val alpn: List<String>,
        val allowInsecure: Boolean,
        val proxyHost: String,
        val proxyPort: Int,
        val proxyUser: String,
        val proxyPass: String,
        val payload: String,
        val localPort: Int,
        val sslPort: Int = 0,
    )

    private val servers = CopyOnWriteArrayList<ServerSocket>()
    private val activeSockets = CopyOnWriteArrayList<Socket>()

    @Volatile
    private var running = false

    @Volatile
    private var executor: ExecutorService? = null

    @Synchronized
    fun startFromFile(file: File) {
        if (!file.exists()) {
            Log.i(TAG, "ssh injector config not found (${file.name}); stopping any listeners")
            stop()
            return
        }
        val entries = runCatching { parseFile(file) }.getOrElse {
            Log.w(TAG, "could not parse ssh injector config: ${it.javaClass.simpleName}")
            stop()
            return
        }
        if (entries.isEmpty()) {
            Log.w(TAG, "ssh injector config is empty (${file.name}); stopping any listeners")
            stop()
            return
        }
        Log.i(TAG, "loading ssh injector config (${entries.size} entries)")
        start(entries)
    }

    @Synchronized
    fun start(entries: List<Entry>) {
        stop()
        if (entries.isEmpty()) return

        running = true
        val pool = Executors.newCachedThreadPool()
        executor = pool
        val loopback = InetAddress.getByName("127.0.0.1")

        for (entry in entries) {
            runCatching {
                val server = ServerSocket(entry.localPort, 32, loopback)
                servers.add(server)
                pool.execute { acceptLoop(server, entry, pool) }
                Log.i(TAG, "listener started (mode=${entry.mode}, localPort=${entry.localPort})")
            }.onFailure {
                Log.w(TAG, "failed to bind local port ${entry.localPort}: ${it.javaClass.simpleName}")
            }
        }
    }

    @Synchronized
    fun stop() {
        running = false
        for (server in servers) {
            runCatching { server.close() }
        }
        servers.clear()
        for (socket in activeSockets) {
            runCatching { socket.close() }
        }
        activeSockets.clear()
        executor?.shutdownNow()
        executor = null
    }

    private fun acceptLoop(server: ServerSocket, entry: Entry, pool: ExecutorService) {
        while (running && !server.isClosed) {
            val client = try {
                server.accept()
            } catch (_: Exception) {
                break
            }
            activeSockets.add(client)
            pool.execute { handleClient(client, entry, pool) }
        }
    }

    private fun handleClient(client: Socket, entry: Entry, pool: ExecutorService) {
        var upstream: Socket? = null
        try {
            client.tcpNoDelay = true
            upstream = connectUpstream(entry)
            activeSockets.add(upstream)
            val target = upstream
            val t1 = pool.submit { pipe(client.getInputStream(), target.getOutputStream()) }
            val t2 = pool.submit { pipe(target.getInputStream(), client.getOutputStream()) }
            runCatching { t1.get() }
            runCatching { t2.get() }
        } catch (e: Exception) {
            val safeDetail = sanitizeErrorMessage(e)
            val suffix = if (safeDetail.isNotEmpty()) ": $safeDetail" else ""
            Log.w(TAG, "ssh tunnel failed (mode=${entry.mode}, localPort=${entry.localPort}): ${e.javaClass.simpleName}$suffix")
        } finally {
            activeSockets.remove(client)
            upstream?.let {
                activeSockets.remove(it)
                runCatching { it.close() }
            }
            runCatching { client.close() }
        }
    }

    private fun connectUpstream(entry: Entry): Socket {
        val mode = normalizeMode(entry.mode)
        val isTls = mode == "tls_sni" || mode == "tls_payload" || mode == "proxy_tls_payload"
        val useProxy = entry.proxyHost.isNotEmpty() &&
            entry.proxyPort > 0 &&
            (mode == "proxy_payload" || mode == "proxy_tls_payload" || mode == "tls_sni" || mode == "tls_payload")
        val dialHost = if (useProxy) entry.proxyHost else entry.host
        val dialPort = if (useProxy) {
            entry.proxyPort
        } else if (isTls && entry.sslPort > 0) {
            entry.sslPort
        } else {
            entry.port
        }

        val tcp = Socket()
        tcp.tcpNoDelay = true
        tcp.soTimeout = READ_TIMEOUT_MS
        protectSocket(tcp)
        tcp.connect(InetSocketAddress(dialHost, dialPort), CONNECT_TIMEOUT_MS)

        return when (mode) {
            "direct" -> {
                tcp.soTimeout = 0
                tcp
            }
            "direct_payload", "proxy_payload" -> {
                val expectedResponses = sendPayload(tcp.getOutputStream(), entry)
                val input = readHttpResponse(tcp.getInputStream(), expectedResponses)
                tcp.soTimeout = 0
                BufferedSocket(tcp, input)
            }
            "tls_sni", "tls_payload", "proxy_tls_payload" -> {
                val sniHost = entry.sni.trim().ifEmpty { entry.host }
                val factory = buildSslSocketFactory(entry.allowInsecure)
                val ssl = factory.createSocket(tcp, sniHost, dialPort, true) as SSLSocket
                ssl.soTimeout = READ_TIMEOUT_MS
                val params = ssl.sslParameters
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N &&
                    sniHost.isNotEmpty() &&
                    !IP_LITERAL_REGEX.matcher(sniHost).matches()
                ) {
                    runCatching { params.serverNames = listOf(SNIHostName(sniHost)) }
                }
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q && entry.alpn.isNotEmpty()) {
                    params.applicationProtocols = entry.alpn.toTypedArray()
                }
                ssl.sslParameters = params
                ssl.startHandshake()
                if (mode == "tls_payload" || mode == "proxy_tls_payload") {
                    val expectedResponses = sendPayload(ssl.getOutputStream(), entry)
                    val input = readHttpResponse(ssl.getInputStream(), expectedResponses)
                    ssl.soTimeout = 0
                    BufferedSocket(ssl, input)
                } else {
                    ssl.soTimeout = 0
                    ssl
                }
            }
            else -> {
                tcp.soTimeout = 0
                tcp
            }
        }
    }

    private fun buildSslSocketFactory(allowInsecure: Boolean): SSLSocketFactory {
        if (!allowInsecure) {
            return SSLSocketFactory.getDefault() as SSLSocketFactory
        }
        val trustAll = arrayOf<TrustManager>(object : X509TrustManager {
            override fun getAcceptedIssuers(): Array<X509Certificate> = emptyArray()
            override fun checkClientTrusted(chain: Array<X509Certificate>?, authType: String?) {}
            override fun checkServerTrusted(chain: Array<X509Certificate>?, authType: String?) {}
        })
        val ctx = SSLContext.getInstance("TLS")
        ctx.init(null, trustAll, SecureRandom())
        return ctx.socketFactory
    }

    private fun sendPayload(out: OutputStream, entry: Entry): Int {
        val mode = normalizeMode(entry.mode)
        val usesProxyAuth = mode == "proxy_payload" || mode == "proxy_tls_payload"
        val chunks = renderPayload(
            rawTemplate = entry.payload,
            host = entry.host,
            port = entry.port,
            proxyUser = if (usesProxyAuth) entry.proxyUser else "",
            proxyPass = if (usesProxyAuth) entry.proxyPass else "",
        )
        val joined = StringBuilder()
        for (chunk in chunks) {
            joined.append(chunk.data)
            if (chunk.delayBeforeMs > 0) {
                Thread.sleep(chunk.delayBeforeMs)
            }
            out.write(chunk.data.toByteArray(Charsets.UTF_8))
            out.flush()
        }
        return countHttpRequests(joined.toString())
    }

    /**
     * Reads one or more HTTP responses (supporting single and double payloads, `100 Continue`,
     * and intermediate `3xx`/`2xx` responses with `Transfer-Encoding: chunked` or `Content-Length`
     * bodies) without discarding trailing SSH banner bytes delivered in the same TCP packet.
     */
    private fun readHttpResponse(rawIn: InputStream, expectedResponses: Int = 1): BufferedInputStream {
        val input = BufferedInputStream(rawIn, 8192)
        val maxHeaders = (expectedResponses.coerceAtLeast(1) + 3).coerceAtMost(8)
        var nonContinueRead = 0

        while (nonContinueRead < maxHeaders) {
            if (nonContinueRead > 0) {
                // If the server already switched straight to SSH after an intermediate 200 OK
                // without a second HTTP header, hand the stream straight to sing-box.
                input.mark(8)
                val peek = ByteArray(4)
                val got = input.read(peek)
                input.reset()
                if (got == 4 &&
                    peek[0] == 'S'.code.toByte() &&
                    peek[1] == 'S'.code.toByte() &&
                    peek[2] == 'H'.code.toByte() &&
                    peek[3] == '-'.code.toByte()
                ) {
                    return input
                }
            }
            val headerText = readHttpHeaderBlock(input)
            val lines = headerText.split("\r\n")
            val firstLine = lines.firstOrNull().orEmpty().trim()
            val codeMatch = HTTP_CODE_REGEX.matcher(firstLine)
            if (!codeMatch.find()) {
                throw java.io.IOException("Invalid HTTP status line")
            }
            val statusCode = codeMatch.group(1)?.toIntOrNull() ?: 0

            // 101 Switching Protocols immediately upgrades the stream to raw SSH.
            if (statusCode == 101) {
                return input
            }
            // 100 Continue (or other 1xx informational) precedes the real response.
            if (statusCode in 100..199) {
                continue
            }

            nonContinueRead++
            val hasMoreExpected = nonContinueRead < expectedResponses
            if (!hasMoreExpected) {
                if (statusCode in 200..299) {
                    return input
                }
                throw java.io.IOException("Proxy rejected payload (HTTP $statusCode)")
            }

            // Intermediate response in a double/multi payload: drain its body so the reader
            // lands on the exact first byte of the next HTTP response header.
            drainHttpBody(input, lines)
        }
        throw java.io.IOException("Too many HTTP responses before tunnel upgrade")
    }

    private fun readHttpHeaderBlock(input: BufferedInputStream): String {
        val headerBytes = ByteArrayOutputStream()
        var state = 0
        while (headerBytes.size() < 16384) {
            val b = input.read()
            if (b == -1) throw java.io.IOException("Upstream closed before HTTP response")
            headerBytes.write(b)
            state = when {
                state == 0 && b == 0x0D -> 1
                state == 1 && b == 0x0A -> 2
                state == 2 && b == 0x0D -> 3
                state == 3 && b == 0x0A -> 4
                b == 0x0D -> 1
                else -> 0
            }
            if (state == 4) break
        }
        if (state != 4) throw java.io.IOException("Invalid HTTP response header")
        return headerBytes.toString(Charsets.ISO_8859_1.name())
    }

    private fun drainHttpBody(input: BufferedInputStream, headerLines: List<String>) {
        var isChunked = false
        var contentLength = -1L
        for (i in 1 until headerLines.size) {
            val line = headerLines[i]
            val colon = line.indexOf(':')
            if (colon <= 0) continue
            val key = line.substring(0, colon).trim().lowercase()
            val value = line.substring(colon + 1).trim()
            if (key == "transfer-encoding" && value.lowercase().contains("chunked")) {
                isChunked = true
            } else if (key == "content-length") {
                contentLength = value.toLongOrNull() ?: -1L
            }
        }
        if (isChunked) {
            drainChunkedBody(input)
        } else if (contentLength > 0) {
            var remaining = contentLength
            val buf = ByteArray(4096)
            while (remaining > 0) {
                val want = if (remaining > buf.size) buf.size else remaining.toInt()
                val n = input.read(buf, 0, want)
                if (n <= 0) throw java.io.IOException("Upstream closed mid-body")
                remaining -= n
            }
        }
    }

    private fun drainChunkedBody(input: BufferedInputStream) {
        var totalDrained = 0L
        while (totalDrained < MAX_DRAIN_BYTES) {
            val sizeLine = readAsciiLine(input).trim()
            val semi = sizeLine.indexOf(';')
            val hex = (if (semi >= 0) sizeLine.substring(0, semi) else sizeLine).trim()
            val chunkSize = hex.toLongOrNull(16)
                ?: throw java.io.IOException("Invalid chunked body size")
            if (chunkSize == 0L) {
                // Consume trailing headers/blank line ending in CRLF.
                while (true) {
                    val trailer = readAsciiLine(input)
                    if (trailer.isEmpty()) break
                }
                return
            }
            var remaining = chunkSize
            val buf = ByteArray(4096)
            while (remaining > 0) {
                val want = if (remaining > buf.size) buf.size else remaining.toInt()
                val n = input.read(buf, 0, want)
                if (n <= 0) throw java.io.IOException("Upstream closed mid-chunk")
                remaining -= n
                totalDrained += n
            }
            // Consume chunk-terminating CRLF.
            readAsciiLine(input)
        }
        throw java.io.IOException("Intermediate HTTP body too large")
    }

    private fun readAsciiLine(input: BufferedInputStream): String {
        val out = ByteArrayOutputStream()
        while (out.size() < 4096) {
            val b = input.read()
            if (b == -1) throw java.io.IOException("Upstream closed reading HTTP line")
            if (b == 0x0A) {
                val bytes = out.toByteArray()
                val len = if (bytes.isNotEmpty() && bytes[bytes.size - 1] == 0x0D.toByte()) bytes.size - 1 else bytes.size
                return String(bytes, 0, len, Charsets.ISO_8859_1)
            }
            out.write(b)
        }
        throw java.io.IOException("HTTP line too long")
    }

    private fun pipe(input: InputStream, output: OutputStream) {
        val buf = ByteArray(16384)
        try {
            while (true) {
                val n = input.read(buf)
                if (n <= 0) break
                output.write(buf, 0, n)
                output.flush()
            }
        } catch (_: Exception) {
        }
    }

    private class BufferedSocket(
        private val delegate: Socket,
        private val bufferedIn: BufferedInputStream,
    ) : Socket() {
        override fun getInputStream(): InputStream = bufferedIn
        override fun getOutputStream(): OutputStream = delegate.getOutputStream()
        override fun close() = delegate.close()
        override fun isClosed(): Boolean = delegate.isClosed
    }

    companion object {
        private const val TAG = "A/KaserSshInj"
        private const val CONNECT_TIMEOUT_MS = 15_000
        private const val READ_TIMEOUT_MS = 15_000
        private const val DELAY_SPLIT_MS = 200L
        private const val MAX_DRAIN_BYTES = 1_048_576L
        private const val DEFAULT_UA =
            "Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Mobile Safari/537.36"
        private val HTTP_CODE_REGEX = Pattern.compile("^HTTP/\\d\\.\\d\\s+(\\d{3})\\b")
        private val HTTP_REQ_REGEX = Pattern.compile(
            "(?:^|\\r?\\n\\r?\\n|\\n\\n)\\s*(?:GET|POST|HEAD|PUT|DELETE|OPTIONS|PATCH|CONNECT|TRACE)\\s+\\S+\\s+HTTP/\\d\\.\\d",
            Pattern.CASE_INSENSITIVE,
        )
        private val WS_UPGRADE_REGEX = Pattern.compile(
            "(?:^|\\r?\\n)upgrade\\s*:\\s*websocket\\b",
            Pattern.CASE_INSENSITIVE,
        )
        private val CONNECTION_HEADER_REGEX = Pattern.compile(
            "(^|\\r?\\n)(connection[ \\t]*:[ \\t]*)([^\\r\\n]*)",
            Pattern.CASE_INSENSITIVE,
        )
        private val UPGRADE_TOKEN_REGEX = Pattern.compile("\\bupgrade\\b", Pattern.CASE_INSENSITIVE)
        private val SAFE_ERROR_MESSAGE_REGEX = Pattern.compile(
            "^(?:Proxy rejected payload \\(HTTP \\d{3}\\)|Upstream closed before HTTP response|Upstream closed mid-body|Upstream closed mid-chunk|Upstream closed reading HTTP line|Invalid HTTP status line|Invalid HTTP response header|Too many HTTP responses before tunnel upgrade|Invalid chunked body size|Intermediate HTTP body too large|HTTP line too long)$",
        )
        private val HEADER_SEP_REGEX = Pattern.compile("\\r\\n\\r\\n|\\n\\n")
        private val SPLIT_REGEX = Pattern.compile("\\[(delay_split|split)]", Pattern.CASE_INSENSITIVE)
        private val IP_LITERAL_REGEX = Pattern.compile("^(?:(?:\\d{1,3}\\.){3}\\d{1,3}|[0-9a-fA-F:]+)$")
        private val SEC_RANDOM = SecureRandom()

        internal fun normalizeMode(raw: String?): String {
            val norm = raw.orEmpty().trim().lowercase().replace('-', '_')
            return when (norm) {
                "ssl" -> "tls_sni"
                "ssl_payload" -> "tls_payload"
                "proxy_tls_payload", "proxy_ssl_payload" -> "proxy_tls_payload"
                else -> norm.ifEmpty { "direct" }
            }
        }

        private fun sanitizeErrorMessage(e: Throwable): String {
            if (e.javaClass != java.io.IOException::class.java) return ""
            val msg = e.message ?: return ""
            return if (SAFE_ERROR_MESSAGE_REGEX.matcher(msg).matches()) msg else ""
        }

        private fun generateWsKey(): String {
            val bytes = ByteArray(16)
            SEC_RANDOM.nextBytes(bytes)
            return Base64.encodeToString(bytes, Base64.NO_WRAP)
        }

        /**
         * Ensures every HTTP request block containing `Upgrade: websocket` includes
         * `Connection: Upgrade` (appending `, Upgrade` to an existing `Connection:` header if it
         * lacks the `upgrade` token) and RFC 6455 `Sec-WebSocket-Key` / `Sec-WebSocket-Version: 13`
         * (required by Cloudflare and matches NetMod).
         */
        fun ensureWebSocketHeaders(payload: String, wsKeyGen: () -> String = ::generateWsKey): String {
            val out = StringBuilder()
            val matcher = HEADER_SEP_REGEX.matcher(payload)
            var cursor = 0

            fun patchBlock(block: String): String {
                if (!WS_UPGRADE_REGEX.matcher(block).find()) return block
                val eol = if (block.contains("\r\n")) "\r\n" else "\n"
                var patched = block
                val connMatcher = CONNECTION_HEADER_REGEX.matcher(patched)
                if (!connMatcher.find()) {
                    patched += "${eol}Connection: Upgrade"
                } else {
                    val currentVal = connMatcher.group(3).orEmpty().trimEnd()
                    if (!UPGRADE_TOKEN_REGEX.matcher(currentVal).find()) {
                        val newVal = if (currentVal.isEmpty()) "Upgrade" else "$currentVal, Upgrade"
                        patched = patched.substring(0, connMatcher.start()) +
                            connMatcher.group(1).orEmpty() +
                            connMatcher.group(2).orEmpty() +
                            newVal +
                            patched.substring(connMatcher.end())
                    }
                }
                val lower = patched.lowercase()
                val sb = StringBuilder(patched)
                if (!lower.contains("sec-websocket-key:")) {
                    sb.append(eol).append("Sec-WebSocket-Key: ").append(wsKeyGen())
                }
                if (!lower.contains("sec-websocket-version:")) {
                    sb.append(eol).append("Sec-WebSocket-Version: 13")
                }
                return sb.toString()
            }

            while (matcher.find()) {
                out.append(patchBlock(payload.substring(cursor, matcher.start())))
                out.append(matcher.group())
                cursor = matcher.end()
            }
            val tail = payload.substring(cursor)
            if (tail.isNotEmpty()) {
                out.append(patchBlock(tail))
            }
            return out.toString()
        }

        fun countHttpRequests(renderedPayload: String): Int {
            val cleaned = SPLIT_REGEX.matcher(renderedPayload).replaceAll("")
            val matcher = HTTP_REQ_REGEX.matcher(cleaned)
            var count = 0
            while (matcher.find()) count++
            return if (count > 0) count else 1
        }

        fun renderPayload(
            rawTemplate: String,
            host: String,
            port: Int,
            proxyUser: String,
            proxyPass: String,
            userAgent: String = DEFAULT_UA,
        ): List<PayloadChunk> {
            var tpl = rawTemplate.ifEmpty {
                "CONNECT [host_port] [protocol][crlf]Host: [host_port][crlf][crlf]"
            }
            val hostPort = "$host:$port"
            fun rep(tok: String, v: String) {
                tpl = tpl.replace(tok, v, ignoreCase = true)
            }
            rep("[host_port]", hostPort)
            rep("[host]", host)
            rep("[port]", port.toString())
            rep("[protocol]", "HTTP/1.1")
            rep("[ua]", userAgent)
            rep("[crlf]", "\r\n")
            rep("[lf]", "\n")
            rep("[cr]", "\r")

            if (!tpl.contains("[split]", ignoreCase = true) &&
                !tpl.contains("[delay_split]", ignoreCase = true) &&
                !tpl.endsWith("\r\n\r\n") &&
                !tpl.endsWith("\n\n")
            ) {
                tpl += if (tpl.endsWith("\r\n")) "\r\n" else "\r\n\r\n"
            }

            if (proxyUser.isNotEmpty() && !tpl.lowercase().contains("proxy-authorization:")) {
                val basic = Base64.encodeToString("$proxyUser:$proxyPass".toByteArray(Charsets.UTF_8), Base64.NO_WRAP)
                val authLine = "Proxy-Authorization: Basic $basic\r\n"
                val endIdx = tpl.indexOf("\r\n\r\n")
                tpl = if (endIdx >= 0) {
                    tpl.substring(0, endIdx) + "\r\n" + authLine + "\r\n" + tpl.substring(endIdx + 4)
                } else {
                    val lf = tpl.indexOf("\r\n")
                    if (lf >= 0) tpl.substring(0, lf + 2) + authLine + tpl.substring(lf + 2) else tpl
                }
            }

            tpl = ensureWebSocketHeaders(tpl)

            val chunks = mutableListOf<PayloadChunk>()
            val matcher = SPLIT_REGEX.matcher(tpl)
            var cursor = 0
            var nextDelay = 0L
            while (matcher.find()) {
                val part = tpl.substring(cursor, matcher.start())
                if (part.isNotEmpty()) chunks.add(PayloadChunk(part, nextDelay))
                val marker = matcher.group(1)?.lowercase() ?: "split"
                nextDelay = if (marker == "delay_split") DELAY_SPLIT_MS else 0L
                cursor = matcher.end()
            }
            val tail = tpl.substring(cursor)
            if (tail.isNotEmpty()) chunks.add(PayloadChunk(tail, nextDelay))
            if (chunks.isEmpty()) chunks.add(PayloadChunk(tpl, 0L))
            return chunks
        }

        fun parseFile(file: File): List<Entry> {
            val arr = JSONArray(file.readText(Charsets.UTF_8))
            val out = mutableListOf<Entry>()
            for (i in 0 until arr.length()) {
                val o = arr.optJSONObject(i) ?: continue
                val host = o.optString("host").trim()
                val port = o.optInt("port", 22)
                val localPort = o.optInt("local_port", 18401 + i)
                if (host.isEmpty() || port <= 0 || localPort <= 0) continue
                val alpnArr = o.optJSONArray("alpn") ?: JSONArray()
                val alpn = (0 until alpnArr.length()).mapNotNull { idx ->
                    alpnArr.optString(idx).trim().takeIf { it.isNotEmpty() }
                }
                val rawSslPort = o.optInt("ssl_port", 0)
                val sslPort = if (rawSslPort in 1..65535) rawSslPort else 0
                out.add(
                    Entry(
                        host = host,
                        port = port,
                        mode = normalizeMode(o.optString("mode", "direct")),
                        sni = o.optString("sni").trim(),
                        alpn = alpn,
                        allowInsecure = o.optBoolean("allow_insecure", false),
                        proxyHost = o.optString("proxy_host").trim(),
                        proxyPort = o.optInt("proxy_port", 0),
                        proxyUser = o.optString("proxy_user"),
                        proxyPass = o.optString("proxy_pass"),
                        payload = o.optString("payload"),
                        localPort = localPort,
                        sslPort = sslPort,
                    )
                )
            }
            return out
        }
    }
}
