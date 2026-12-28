package com.guoapp.tdlib

import android.content.Context
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import java.io.File
import java.io.OutputStream
import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket
import java.security.SecureRandom
import java.util.concurrent.ConcurrentHashMap
import kotlin.concurrent.thread

class TDLibBridge(
    private val ctx: Context,
    messenger: BinaryMessenger,
) : MethodChannel.MethodCallHandler, EventChannel.StreamHandler {
    private val methods = MethodChannel(messenger, "guoapp/tdlib")
    private val events = EventChannel(messenger, "guoapp/tdlib_events")
    private val sp = ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
    private val main = Handler(Looper.getMainLooper())
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val startMutex = Mutex()
    private val resolved = ConcurrentHashMap<String, TDChannelInfo>()
    private val postCache = ConcurrentHashMap<String, TGPost>()

    @Volatile private var engine: TDEngine? = null
    @Volatile private var auth: TDAuthState = initialState()
    @Volatile private var explicitLogout = false
    @Volatile private var restarts = 0
    @Volatile private var sink: EventChannel.EventSink? = null
    @Volatile private var streamPort = 0
    @Volatile private var proxyPort = 0
    @Volatile private var connection = ""
    private var server: ServerSocket? = null

    val baseDir: File = File(ctx.filesDir, "tdlib")

    init {
        shared = this
        methods.setMethodCallHandler(this)
        events.setStreamHandler(this)
        android.util.Log.i("GuoTD", "bridge ready, client not started")
    }

    fun streamSource(): TDFileStreamSource? {
        val e = engine
        if (e == null || !auth.isReady) return null
        return e
    }

    fun playbackRef(raw: String): TDFileRef? {
        val parsed = if (raw.startsWith("tdfile://", ignoreCase = true)) {
            TDFileRef.parse(raw)
        } else {
            val path = runCatching { java.net.URI(raw).path }.getOrNull().orEmpty()
            val query = runCatching { java.net.URI(raw).query }.getOrNull().orEmpty()
            val id = path.substringAfter("/tdfile/").substringBefore('?').toIntOrNull() ?: return null
            TDFileRef.parse("tdfile://$id?$query")
        } ?: return null
        val id = runBlocking {
            freshFileId(parsed, null, null, 0, preferVideo = true)
        }
        val st = runBlocking { fileStateOrNull(id) }
        return TDFileRef(
            id,
            parsed.mime,
            parsed.streaming,
            parsed.size,
            parsed.remote.ifBlank { st?.remote.orEmpty() },
        )
    }

    fun dispose() {
        if (shared === this) shared = null
        methods.setMethodCallHandler(null)
        events.setStreamHandler(null)
        sink = null
        runCatching { server?.close() }
        server = null
    }

    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
        sink = events
        emitAuth()
    }

    override fun onCancel(arguments: Any?) {
        sink = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        android.util.Log.i("GuoTD", "method ${call.method}")
        scope.launch {
            try {
                val value = handle(call)
                main.post { result.success(value) }
            } catch (t: Throwable) {
                android.util.Log.e("GuoTD", "method ${call.method} failed", t)
                main.post { result.error("tdlib", t.message ?: t.javaClass.simpleName, null) }
            }
        }
    }

    private suspend fun handle(call: MethodCall): Any? = when (call.method) {
        "status" -> statusMap()
        "saveCredentials" -> {
            val creds = TDCredentials(call.argument<String>("apiId").orEmpty(), call.argument<String>("apiHash").orEmpty())
            if (!creds.isValid) throw IllegalArgumentException("api_id 应为数字，api_hash 应为 32 位十六进制")
            sp.edit().putString(KEY_API_ID, creds.apiId.trim()).putString(KEY_API_HASH, creds.apiHash.trim().lowercase()).apply()
            if (engine != null && (auth is TDAuthState.Starting || auth is TDAuthState.NeedsCredentials)) {
                engine = null
            }
            start()
            statusMap()
        }
        "clearCredentials" -> {
            sp.edit().remove(KEY_API_ID).remove(KEY_API_HASH).apply()
            if (!auth.isReady) setAuth(TDAuthState.NeedsCredentials)
            statusMap()
        }
        "start" -> {
            start()
            statusMap()
        }
        "submitPhone" -> {
            runAction { it.sendPhone(call.argument<String>("phone").orEmpty().trim()) }
            statusMap()
        }
        "submitCode" -> {
            runAction { it.sendCode(call.argument<String>("code").orEmpty().trim()) }
            statusMap()
        }
        "submitPassword" -> {
            runAction { it.sendPassword(call.argument<String>("password").orEmpty()) }
            statusMap()
        }
        "logOut" -> {
            logOut()
            statusMap()
        }
        "resetLocalSession" -> {
            resetLocalSession()
            statusMap()
        }
        "chats" -> {
            loadChats()
        }
        "setSensitive" -> {
            val enabled = call.argument<Boolean>("enabled") == true
            val e = requireReady()
            withContext(Dispatchers.IO) { e.setSensitiveContent(enabled) }
            statusMap()
        }
        "channelPage" -> channelPage(
            call.argument<String>("username").orEmpty(),
            call.argument<Int>("before"),
            call.argument<String>("query"),
        )
        "history" -> history(
            (call.argument<Number>("chatId") ?: 0).toLong(),
            call.argument<String>("channel").orEmpty(),
            call.argument<Int>("before") ?: 0,
            call.argument<String>("query"),
        )
        "resolvePost" -> resolvePost(
            call.argument<String>("channel").orEmpty(),
            call.argument<Int>("msgId") ?: 0,
            (call.argument<Number>("chatId") as? Number)?.toLong(),
        )
        "startBot" -> startBot(
            call.argument<String>("bot").orEmpty(),
            call.argument<String>("payload").orEmpty(),
        )
        "checkInvite" -> {
            if (auth.isStarting) waitUntilSettled()
            val info = withContext(Dispatchers.IO) { requireReady().checkInvite(call.argument<String>("link").orEmpty()) }
            mapOf(
                "chatId" to info.chatId,
                "title" to info.title,
                "memberCount" to info.memberCount,
                "isChannel" to info.isChannel,
            )
        }
        "joinInvite" -> {
            if (auth.isStarting) waitUntilSettled()
            val chat = withContext(Dispatchers.IO) { requireReady().joinInvite(call.argument<String>("link").orEmpty()) }
            mapOf("id" to chat.id, "title" to chat.title, "isChannel" to chat.isChannel, "unread" to chat.unread)
        }
        "downloadFile" -> {
            val ref = TDFileRef.parse(call.argument<String>("ref")) ?: throw IllegalArgumentException("无效的 TDLib 文件地址")
            if (auth.isStarting) waitUntilSettled()
            val id = freshFileId(ref, call.argument<String>("channel"), call.argument<Int>("msgId"), call.argument<Int>("index") ?: 0, preferVideo = false)
            withContext(Dispatchers.IO) { requireReady().download(id) }.absolutePath
        }
        "preparePlayback" -> preparePlayback(
            call.argument<String>("ref").orEmpty(),
            call.argument<String>("channel"),
            call.argument<Int>("msgId"),
            call.argument<Int>("index") ?: 0,
            call.argument<Boolean>("loopback") ?: true,
        )
        "releasePlayback" -> {
            val id = call.argument<Int>("id") ?: 0
            sessions.remove(id)
            streamingIds.remove(id)
            val e = engine
            if (e != null && id > 0) {
                scope.launch { runCatching { e.cancelDownload(id) } }
            }
            null
        }
        "localFile" -> localFile(call.argument<String>("ref").orEmpty())
        "cancelDownload" -> {
            val ref = TDFileRef.parse(call.argument<String>("ref"))
            val e = engine
            if (ref != null && e != null && ref.id > 0 && !sessions.containsKey(ref.id) && !streamingIds.contains(ref.id)) {
                scope.launch { runCatching { e.cancelDownload(ref.id) } }
            }
            null
        }
        "pauseDownloads" -> {
            pauseDownloads()
            null
        }
        "setProxy" -> {
            proxyPort = call.argument<Int>("port") ?: 0
            engine?.setHttpProxy(proxyPort)
            null
        }
        else -> throw IllegalArgumentException("未知方法 ${call.method}")
    }

    private fun initialState(): TDAuthState = when {
        !TDEngineFactory.available -> TDAuthState.Unavailable("本构建未内置 TDLib 引擎")
        credentials() == null -> TDAuthState.NeedsCredentials
        hasLocalSession && credentials()?.isValid == true -> TDAuthState.Starting
        else -> TDAuthState.Idle
    }

    fun credentials(): TDCredentials? {
        val id = sp.getString(KEY_API_ID, null)?.trim().orEmpty()
        val hash = sp.getString(KEY_API_HASH, null)?.trim().orEmpty()
        return if (id.isNotEmpty() && hash.isNotEmpty()) TDCredentials(id, hash) else null
    }

    private fun databaseKey(): String {
        sp.getString(KEY_DB_KEY, null)?.takeIf { it.isNotEmpty() }?.let { return it }
        val bytes = ByteArray(32)
        SecureRandom().nextBytes(bytes)
        val hex = bytes.joinToString("") { "%02x".format(it) }
        sp.edit().putString(KEY_DB_KEY, hex).apply()
        return hex
    }

    val hasLocalSession: Boolean
        get() = File(baseDir, "db/td.binlog").isFile ||
            File(baseDir, "db/td_test.binlog").isFile ||
            sp.getBoolean(KEY_LOGGED_IN, false)

    private suspend fun start() = startMutex.withLock {
        val creds = credentials()?.takeIf { it.isValid }
        if (creds == null) {
            setAuth(TDAuthState.NeedsCredentials)
            return@withLock
        }
        if (engine != null) return@withLock
        val created = TDEngineFactory.make()
        baseDir.mkdirs()
        File(baseDir, "db").mkdirs()
        File(baseDir, "files").mkdirs()
        explicitLogout = false
        created.onState = { st -> applyState(st) }
        created.onConnection = { label ->
            connection = label
            emitAuth()
        }
        engine = created
        setAuth(TDAuthState.Starting)
        try {
            withContext(Dispatchers.IO) {
                created.start(creds, baseDir, databaseKey())
                created.setHttpProxy(proxyPort)
            }
        } catch (t: Throwable) {
            engine = null
            setAuth(TDAuthState.Failed(t.message ?: t.javaClass.simpleName))
        }
    }

    private fun applyState(s: TDAuthState) {
        when (s) {
            is TDAuthState.Ready -> {
                sp.edit().putBoolean(KEY_LOGGED_IN, true).apply()
                restarts = 0
                setAuth(s)
                scope.launch { refreshSensitive() }
            }
            TDAuthState.Closed -> {
                engine = null
                resolved.clear()
                if (explicitLogout || restarts >= 2) {
                    setAuth(if (credentials() == null) TDAuthState.NeedsCredentials else TDAuthState.Idle)
                } else {
                    restarts += 1
                    scope.launch { start() }
                }
            }
            TDAuthState.WaitPhone -> {
                sp.edit().putBoolean(KEY_LOGGED_IN, false).apply()
                setAuth(s)
            }
            else -> setAuth(s)
        }
    }

    private suspend fun waitUntilSettled(timeoutMs: Long = 12_000L): Boolean {
        val deadline = System.currentTimeMillis() + timeoutMs
        while (auth.isStarting && System.currentTimeMillis() < deadline) delay(200)
        return auth.isReady
    }

    private suspend fun runAction(block: suspend (TDEngine) -> Unit) {
        val e = engine ?: throw IllegalStateException("TDLib 未启动")
        withContext(Dispatchers.IO) { block(e) }
    }

    private suspend fun logOut() {
        explicitLogout = true
        setAuth(TDAuthState.LoggingOut)
        val e = engine
        if (e != null) runCatching { withContext(Dispatchers.IO) { e.logOut() } }
        engine = null
        resolved.clear()
        postCache.clear()
        wipeLocal()
    }

    private fun resetLocalSession() {
        explicitLogout = true
        engine = null
        resolved.clear()
        postCache.clear()
        wipeLocal()
    }

    private fun wipeLocal() {
        runCatching { baseDir.deleteRecursively() }
        sp.edit().remove(KEY_DB_KEY).putBoolean(KEY_LOGGED_IN, false).apply()
        setAuth(if (credentials() == null) TDAuthState.NeedsCredentials else TDAuthState.Idle)
    }

    private fun requireReady(): TDEngine {
        val e = engine
        if (e == null || !auth.isReady) throw TDException.NotLoggedIn()
        return e
    }

    private suspend fun loadChats(): List<Map<String, Any?>> {
        val e = engine ?: return emptyList()
        if (!auth.isReady) return emptyList()
        val list = runCatching { withContext(Dispatchers.IO) { e.chats(200) } }.getOrNull() ?: return emptyList()
        return list.map { mapOf("id" to it.id, "title" to it.title, "isChannel" to it.isChannel, "unread" to it.unread) }
    }

    private var sensitiveCanChange = false
    private var sensitiveEnabled = false

    private suspend fun refreshSensitive() {
        val e = engine ?: return
        if (!auth.isReady) return
        val (canChange, enabled) = runCatching { withContext(Dispatchers.IO) { e.sensitiveContent() } }.getOrDefault(false to false)
        sensitiveCanChange = canChange
        sensitiveEnabled = enabled
        emitAuth()
    }

    private suspend fun channel(username: String): TDChannelInfo {
        val key = username.lowercase()
        resolved[key]?.let { return it }
        val info = withContext(Dispatchers.IO) { requireReady().resolve(username) }
        resolved[key] = info
        return info
    }

    private suspend fun channelPage(username: String, before: Int?, query: String?): Map<String, Any?> = withTimeout(45_000) {
        if (auth.isStarting) waitUntilSettled()
        val info = channel(username)
        val e = requireReady()
        val fromId = before?.let { TDMsgId.td(it) } ?: 0L
        val list = withContext(Dispatchers.IO) {
            if (!query.isNullOrBlank()) e.search(info.chatId, username, query, fromId, 30)
            else e.history(info.chatId, username, fromId, 30)
        }
        cachePosts(list, info.chatId)
        if (list.isEmpty() && before == null && info.restriction.isNotEmpty()) {
            throw TDException.Restricted(username, info.restriction)
        }
        mapOf(
            "info" to mapOf(
                "chatId" to info.chatId,
                "title" to info.title,
                "memberCount" to info.memberCount,
                "restriction" to info.restriction,
                "hasSensitiveContent" to info.hasSensitiveContent,
            ),
            "posts" to list.map(::postMap),
            "before" to list.minOfOrNull { it.msgId },
        )
    }

    private suspend fun history(chatId: Long, channel: String, before: Int, query: String?): Map<String, Any?> = withTimeout(45_000) {
        if (auth.isStarting) waitUntilSettled()
        val e = requireReady()
        val fromId = if (before == 0) 0L else TDMsgId.td(before)
        val list = withContext(Dispatchers.IO) {
            if (!query.isNullOrBlank()) e.search(chatId, channel, query, fromId, 30)
            else e.history(chatId, channel, fromId, 30)
        }
        cachePosts(list, chatId)
        mapOf("posts" to list.map(::postMap), "before" to list.minOfOrNull { it.msgId })
    }

    private suspend fun resolvePost(channel: String, msgId: Int, chatId: Long?): Map<String, Any?>? {
        if (auth.isStarting) waitUntilSettled()
        val e = requireReady()
        val info = if (channel.startsWith("td")) null else runCatching { channel(channel) }.getOrNull()
        val id = chatId ?: info?.chatId ?: 0L
        val tag = if (channel.isNotEmpty()) channel else "td$id"
        val direct = withContext(Dispatchers.IO) { runCatching { e.getPost(id, tag, msgId) }.getOrNull() }
        if (direct != null) {
            cachePosts(listOf(direct), id)
            return postMap(direct)
        }
        return null
    }

    private suspend fun startBot(bot: String, payload: String): List<Map<String, Any?>> {
        if (auth.isStarting) waitUntilSettled()
        val list = withContext(Dispatchers.IO) { requireReady().startBot(bot, payload, 20_000L) }
        cachePosts(list)
        return list.map(::postMap)
    }

    private val streamingIds = java.util.concurrent.ConcurrentHashMap.newKeySet<Int>()
    private val sessions = java.util.concurrent.ConcurrentHashMap<Int, TDStreamSession>()

    private fun pauseDownloads() {
        if (sessions.isNotEmpty()) return
        val e = engine ?: return
        for (id in streamingIds) {
            scope.launch { runCatching { e.cancelDownload(id) } }
        }
    }

    private suspend fun fileStateOrNull(id: Int): TDFileState? {
        if (id <= 0) return null
        return runCatching { withContext(Dispatchers.IO) { requireReady().fileState(id) } }.getOrNull()
    }

    private suspend fun idFromPost(channel: String?, msgId: Int?, index: Int, preferVideo: Boolean): Int? {
        if (channel.isNullOrBlank() || msgId == null || msgId <= 0) return null
        val engine = requireReady()
        val post = withTimeout(8_000) { withContext(Dispatchers.IO) { engine.getPost(0L, channel, msgId) } }
        val media = post?.media?.getOrNull(index) ?: post?.media?.firstOrNull()
        val fresh = TDFileRef.parse(mediaDownloadRef(media, preferVideo)) ?: return null
        if (fileStateOrNull(fresh.id) != null) return fresh.id
        if (fresh.remote.isNotBlank() && engine is TDLibJniEngine) {
            val remoteId = runCatching { withContext(Dispatchers.IO) { engine.remoteFileId(fresh.remote) } }.getOrNull()
            if (remoteId != null && fileStateOrNull(remoteId) != null) return remoteId
        }
        return null
    }

    private suspend fun freshFileId(
        ref: TDFileRef,
        channel: String?,
        msgId: Int?,
        index: Int,
        preferVideo: Boolean,
    ): Int {
        val engine = requireReady()
        if (ref.remote.isNotBlank() && engine is TDLibJniEngine) {
            val remoteId = runCatching { withContext(Dispatchers.IO) { engine.remoteFileId(ref.remote) } }.getOrNull()
            if (remoteId != null && fileStateOrNull(remoteId) != null) return remoteId
        }
        idFromPost(channel, msgId, index, preferVideo)?.let { return it }
        val known = fileStateOrNull(ref.id)
        if (known != null && localFileIdReusable(ref.remote, known.remote)) {
            return ref.id
        }
        throw IllegalStateException("404 Not Found")
    }

    private fun streamUrl(
        id: Int,
        mime: String,
        remote: String,
        channel: String?,
        msgId: Int?,
        index: Int,
    ): String {
        val q = StringBuilder("mime=${java.net.URLEncoder.encode(mime, "UTF-8")}")
        if (remote.isNotBlank()) q.append("&r=${java.net.URLEncoder.encode(remote, "UTF-8")}")
        if (!channel.isNullOrBlank()) q.append("&c=${java.net.URLEncoder.encode(channel, "UTF-8")}")
        if (msgId != null && msgId > 0) q.append("&m=$msgId")
        q.append("&i=$index")
        return "http://127.0.0.1:$streamPort/tdfile/$id?$q"
    }

    private data class StreamTarget(
        val id: Int,
        val mime: String,
        val remote: String,
        val channel: String?,
        val msgId: Int?,
        val index: Int,
    )

    private fun parseStreamTarget(path: String): StreamTarget? {
        val id = path.substringAfter("/tdfile/").substringBefore('?').toIntOrNull() ?: return null
        var mime = "video/mp4"
        var remote = ""
        var channel: String? = null
        var msgId: Int? = null
        var index = 0
        val q = path.substringAfter('?', "")
        if (q.isNotEmpty()) {
            for (pair in q.split('&')) {
                val cut = pair.indexOf('=')
                if (cut <= 0) continue
                val key = pair.substring(0, cut)
                val value = runCatching { java.net.URLDecoder.decode(pair.substring(cut + 1), "UTF-8") }.getOrElse { pair.substring(cut + 1) }
                when (key) {
                    "mime" -> if (value.isNotBlank()) mime = value
                    "r" -> remote = value
                    "c" -> channel = value
                    "m" -> msgId = value.toIntOrNull()
                    "i" -> index = value.toIntOrNull() ?: 0
                }
            }
        }
        return StreamTarget(id, mime, remote, channel, msgId, index)
    }

    private suspend fun localFile(ref: String): String? {
        val parsed = TDFileRef.parse(ref) ?: return null
        if (!auth.isReady) return null
        val id = runCatching { freshFileId(parsed, null, null, 0, preferVideo = false) }.getOrNull() ?: return null
        val st = fileStateOrNull(id) ?: return null
        return st.path.takeIf { st.completed && it.isNotEmpty() }
    }

    private suspend fun preparePlayback(raw: String, channel: String?, msgId: Int?, index: Int, loopback: Boolean): String {
        if (raw.startsWith("http://") || raw.startsWith("https://") || raw.startsWith("file://")) return raw
        val parsed = TDFileRef.parse(raw) ?: throw IllegalArgumentException("无效的播放地址")
        if (auth.isStarting) waitUntilSettled()
        val e = requireReady()
        var id = freshFileId(parsed, channel, msgId, index, preferVideo = true)
        var st = fileStateOrNull(id)
        if (st == null) {
            id = freshFileId(parsed, channel, msgId, index, preferVideo = true)
            st = fileStateOrNull(id) ?: throw IllegalStateException("404 Not Found")
        }
        val size = when {
            st.size > 0L -> st.size
            st.expectedSize > 0L -> st.expectedSize
            else -> parsed.size
        }
        val ref = TDFileRef(id, parsed.mime, parsed.streaming, size, parsed.remote.ifBlank { st.remote })
        if (!loopback) return ref.toUriString()
        if (st.completed && st.path.isNotEmpty()) return "file://${st.path}"
        sessions[ref.id] = TDStreamSession(ref, e)
        withContext(Dispatchers.IO) { e.requestDownload(ref.id, 0L, 0L, 32) }
        ensureStreamServer()
        return streamUrl(ref.id, ref.mime, ref.remote.ifBlank { st.remote }, channel, msgId, index)
    }

    private fun ensureStreamServer() {
        if (server != null) return
        val sock = ServerSocket(0, 8, InetAddress.getByName("127.0.0.1"))
        server = sock
        streamPort = sock.localPort
        thread(name = "tdlib-stream", isDaemon = true) {
            while (!sock.isClosed) {
                val client = try {
                    sock.accept()
                } catch (_: Throwable) {
                    if (sock.isClosed) break
                    continue
                }
                thread(isDaemon = true) { serve(client) }
            }
        }
    }

    private fun serve(socket: Socket) {
        socket.use { client ->
            val input = client.getInputStream().bufferedReader()
            val request = input.readLine() ?: return
            val headers = HashMap<String, String>()
            while (true) {
                val line = input.readLine() ?: break
                if (line.isEmpty()) break
                val i = line.indexOf(':')
                if (i > 0) headers[line.substring(0, i).trim().lowercase()] = line.substring(i + 1).trim()
            }
            val path = request.split(' ').getOrNull(1).orEmpty()
            val target = parseStreamTarget(path)
            val out = client.getOutputStream()
            if (target == null) {
                writeStatus(out, 404, "Not Found")
                return
            }
            try {
                val engine = engine ?: throw TDException.NotLoggedIn()
                var id = target.id
                var local = runBlocking { fileStateOrNull(id) }
                if (local == null || (target.remote.isNotBlank() && local.remote.isNotBlank() && local.remote != target.remote)) {
                    id = runBlocking {
                        freshFileId(
                            TDFileRef(target.id, target.mime, true, 0L, target.remote),
                            target.channel,
                            target.msgId,
                            target.index,
                            preferVideo = true,
                        )
                    }
                    local = runBlocking { fileStateOrNull(id) }
                }
                if (local == null) {
                    writeStatus(out, 404, "Not Found")
                    return
                }
                streamingIds.add(id)
                if (local.completed && local.path.isNotEmpty()) {
                    serveLocal(out, java.io.File(local.path), headers["range"])
                    return
                }
                var session = sessions.getOrPut(id) { TDStreamSession(TDFileRef(id, target.mime, true, 0L, target.remote), engine) }
                val total = try {
                    runBlocking { session.totalLength() }
                } catch (first: Throwable) {
                    sessions.remove(id)
                    id = runBlocking {
                        freshFileId(
                            TDFileRef(target.id, target.mime, true, 0L, target.remote),
                            target.channel,
                            target.msgId,
                            target.index,
                            preferVideo = true,
                        )
                    }
                    streamingIds.add(id)
                    session = sessions.getOrPut(id) { TDStreamSession(TDFileRef(id, target.mime, true, 0L, target.remote), engine) }
                    runBlocking { session.totalLength() }
                }
                val range = headers["range"]
                var start = 0L
                var end = total - 1
                if (range != null && range.startsWith("bytes=")) {
                    val spec = range.removePrefix("bytes=")
                    val parts = spec.split('-')
                    start = parts.getOrNull(0)?.toLongOrNull() ?: 0L
                    end = parts.getOrNull(1)?.toLongOrNull() ?: (total - 1)
                }
                start = start.coerceIn(0, (total - 1).coerceAtLeast(0))
                end = end.coerceIn(start, (total - 1).coerceAtLeast(0))
                val length = end - start + 1
                val status = if (range != null) "206 Partial Content" else "200 OK"
                val mime = session.mime
                val header = buildString {
                    append("HTTP/1.1 $status\r\n")
                    append("Content-Type: $mime\r\n")
                    append("Accept-Ranges: bytes\r\n")
                    append("Content-Length: $length\r\n")
                    if (range != null) append("Content-Range: bytes $start-$end/$total\r\n")
                    append("Connection: close\r\n\r\n")
                }
                out.write(header.toByteArray())
                var offset = start
                var remaining = length
                while (remaining > 0) {
                    val n = minOf(1024 * 1024L, remaining).toInt()
                    val bytes = runBlocking { session.read(offset, n) }
                    if (bytes.isEmpty()) break
                    out.write(bytes)
                    offset += bytes.size
                    remaining -= bytes.size
                }
                out.flush()
            } catch (t: Throwable) {
                runCatching { writeStatus(out, 500, t.message ?: "error") }
            }
        }
    }

    private fun serveLocal(out: OutputStream, file: java.io.File, range: String?) {
        val total = file.length()
        var start = 0L
        var end = total - 1
        if (range != null && range.startsWith("bytes=")) {
            val spec = range.removePrefix("bytes=")
            val parts = spec.split('-')
            start = parts.getOrNull(0)?.toLongOrNull() ?: 0L
            end = parts.getOrNull(1)?.toLongOrNull() ?: (total - 1)
        }
        start = start.coerceIn(0, (total - 1).coerceAtLeast(0))
        end = end.coerceIn(start, (total - 1).coerceAtLeast(0))
        val length = end - start + 1
        val status = if (range != null) "206 Partial Content" else "200 OK"
        val header = "HTTP/1.1 $status\r\nContent-Type: video/mp4\r\nAccept-Ranges: bytes\r\nContent-Length: $length\r\n" +
            (if (range != null) "Content-Range: bytes $start-$end/$total\r\n" else "") +
            "Connection: close\r\n\r\n"
        out.write(header.toByteArray())
        java.io.RandomAccessFile(file, "r").use { raf ->
            raf.seek(start)
            var remaining = length
            val buf = ByteArray(1024 * 1024)
            while (remaining > 0) {
                val n = raf.read(buf, 0, minOf(buf.size.toLong(), remaining).toInt())
                if (n <= 0) break
                out.write(buf, 0, n)
                remaining -= n
            }
        }
        out.flush()
    }

    private fun writeStatus(out: OutputStream, code: Int, message: String) {
        val body = message.toByteArray()
        out.write("HTTP/1.1 $code $message\r\nContent-Length: ${body.size}\r\nConnection: close\r\n\r\n".toByteArray())
        out.write(body)
        out.flush()
    }

    private fun cachePosts(posts: List<TGPost>, chatId: Long? = null) {
        if (postCache.size > 1200) postCache.clear()
        for (p in posts) {
            postCache["tg:${p.channel.lowercase()}:${p.msgId}"] = p
            if (chatId != null) postCache["td:$chatId:${p.msgId}"] = p
        }
    }

    private fun setAuth(next: TDAuthState) {
        auth = next
        android.util.Log.i("GuoTD", "auth ${authKey(next)} ${next.label}")
        emitAuth()
    }

    private fun emitAuth() {
        val payload = statusMap()
        main.post { sink?.success(payload) }
    }

    private fun statusMap(): Map<String, Any?> {
        val creds = credentials()
        return mapOf(
            "available" to TDEngineFactory.available,
            "state" to authKey(auth),
            "label" to auth.label,
            "ready" to auth.isReady,
            "starting" to auth.isStarting,
            "apiId" to (creds?.apiId ?: ""),
            "hasCredentials" to (creds?.isValid == true),
            "hasLocalSession" to hasLocalSession,
            "sensitiveCanChange" to sensitiveCanChange,
            "sensitiveEnabled" to sensitiveEnabled,
            "codeHint" to ((auth as? TDAuthState.WaitCode)?.hint ?: ""),
            "passwordHint" to ((auth as? TDAuthState.WaitPassword)?.hint ?: ""),
            "user" to ((auth as? TDAuthState.Ready)?.user ?: ""),
            "error" to ((auth as? TDAuthState.Failed)?.message ?: (auth as? TDAuthState.Unavailable)?.reason ?: ""),
            "connection" to connection,
        )
    }

    private fun authKey(state: TDAuthState) = when (state) {
        is TDAuthState.Unavailable -> "unavailable"
        TDAuthState.NeedsCredentials -> "needsCredentials"
        TDAuthState.Idle -> "idle"
        TDAuthState.Starting -> "starting"
        TDAuthState.WaitPhone -> "waitPhone"
        is TDAuthState.WaitCode -> "waitCode"
        is TDAuthState.WaitPassword -> "waitPassword"
        is TDAuthState.Ready -> "ready"
        TDAuthState.LoggingOut -> "loggingOut"
        TDAuthState.Closed -> "closed"
        is TDAuthState.Failed -> "failed"
    }

    private fun postMap(p: TGPost): Map<String, Any?> = mapOf(
        "channel" to p.channel,
        "msgId" to p.msgId,
        "date" to p.date,
        "author" to p.author,
        "text" to p.text,
        "media" to p.media.map {
            mapOf(
                "kind" to it.kind.name,
                "thumb" to it.thumb,
                "video" to it.video,
                "duration" to it.duration,
                "link" to it.link,
                "spoiler" to it.spoiler,
            )
        },
        "links" to p.links,
        "buttons" to p.buttons.map { mapOf("text" to it.text, "url" to it.url) },
        "preview" to p.preview?.let {
            mapOf("site" to it.site, "title" to it.title, "desc" to it.desc, "image" to it.image, "url" to it.url)
        },
        "views" to p.views,
        "forwardedFrom" to p.forwardedFrom,
        "isService" to p.isService,
        "textLinks" to p.textLinks.map { mapOf("offset" to it.offset, "length" to it.length, "url" to it.url) },
    )

    companion object {
        @Volatile var shared: TDLibBridge? = null
        private const val PREFS = "guoapp_tdlib"
        private const val KEY_API_ID = "api_id"
        private const val KEY_API_HASH = "api_hash"
        private const val KEY_DB_KEY = "db_key"
        private const val KEY_LOGGED_IN = "logged_in"
    }
}
