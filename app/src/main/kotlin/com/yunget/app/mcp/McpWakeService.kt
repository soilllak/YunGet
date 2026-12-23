package com.yunget.app.mcp

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import com.yunget.app.data.db.AppDatabase
import com.yunget.app.data.db.DownloadTaskEntity
import com.yunget.app.data.download.DownloadEngineRegistry
import com.yunget.app.data.download.DownloadManager
import com.yunget.app.data.network.*
import com.yunget.app.data.network.model.ShareFile
import com.yunget.app.data.prefs.SettingsRepository
import com.yunget.app.data.repository.*
import com.yunget.app.ui.viewmodel.ResolveUiState
import com.yunget.app.ui.viewmodel.ResolveViewModel
import kotlinx.coroutines.*
import org.json.JSONArray
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.io.InputStream
import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket
import java.security.SecureRandom
import java.util.UUID
import java.util.concurrent.atomic.AtomicLong

object McpConfig {
    const val PORT = 8765
    const val URL = "http://127.0.0.1:8765/mcp"
    private const val PREFS = "yunget_mcp"
    @Synchronized fun token(context: Context): String {
        val p = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        p.getString("token", null)?.takeIf { it.isNotBlank() }?.let { return it }
        val bytes = ByteArray(24).also { SecureRandom().nextBytes(it) }
        val t = bytes.joinToString("") { "%02x".format(it) }
        p.edit().putString("token", t).apply(); return t
    }
    @Synchronized fun resetToken(context: Context): String {
        context.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit().remove("token").apply()
        return token(context)
    }
}

/** Exported only to be woken by Eta X; tools require Bearer token, loopback only. */
class McpWakeService : Service() {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    @Volatile private var server: ServerSocket? = null
    @Volatile private var lastUse = System.currentTimeMillis()
    private val sessions = mutableSetOf<String>()
    private var manager: DownloadManager? = null
    private var vm: ResolveViewModel? = null
    @Volatile private var lastFiles: List<ShareFile> = emptyList()

    override fun onBind(intent: Intent?): IBinder? = null
    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        startForegroundCompat()
        if (server == null) scope.launch { serve() }
        scope.launch {
            while (isActive) { delay(30_000)
                val active = runCatching { AppDatabase.get(this@McpWakeService).downloadTaskDao().getAllOnce()
                    .any { it.status == DownloadTaskEntity.STATUS_DOWNLOADING || it.status == DownloadTaskEntity.STATUS_PENDING } }.getOrDefault(false)
                if (!active && System.currentTimeMillis() - lastUse > 10 * 60_000) { stopSelf(); break }
            }
        }
        return START_NOT_STICKY
    }
    override fun onDestroy() { runCatching { server?.close() }; scope.cancel(); super.onDestroy() }

    private fun startForegroundCompat() {
        val nm = getSystemService(NotificationManager::class.java)
        nm.createNotificationChannel(NotificationChannel("mcp", "YunGet MCP", NotificationManager.IMPORTANCE_LOW))
        val n = Notification.Builder(this, "mcp").setContentTitle("云取 MCP")
            .setContentText("Eta X 调用中，空闲自动停止").setSmallIcon(android.R.drawable.stat_sys_download).build()
        if (Build.VERSION.SDK_INT >= 34) startForeground(8765, n, ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)
        else startForeground(8765, n)
    }

    private suspend fun serve() {
        try {
            val ss = ServerSocket(McpConfig.PORT, 16, InetAddress.getByName("127.0.0.1"))
            server = ss
            while (!ss.isClosed) {
                val socket = try { ss.accept() } catch (_: Exception) { break }
                scope.launch { runCatching { handle(socket) }.onFailure { socket.close() } }
            }
        } catch (_: Exception) {
            stopSelf()
        } finally {
            server = null
        }
    }

    private fun readHeaders(input: InputStream): List<String> {
        val bytes = ByteArrayOutputStream()
        var tail = 0
        while (bytes.size() < 16_384) {
            val next = input.read()
            if (next < 0) throw IllegalArgumentException("incomplete HTTP headers")
            bytes.write(next)
            tail = (tail shl 8) or next
            if (tail == 0x0d0a0d0a) {
                return String(bytes.toByteArray(), Charsets.ISO_8859_1).dropLast(4).split("\r\n")
            }
        }
        throw IllegalArgumentException("HTTP headers too large")
    }

    private suspend fun handle(socket: Socket) = withContext(Dispatchers.IO) {
        socket.use { s ->
            s.soTimeout = 15_000
            val input = s.getInputStream()
            val headers = readHeaders(input)
            val parts = headers.first().split(" "); val method = parts.getOrNull(0).orEmpty(); val path = parts.getOrNull(1).orEmpty()
            var len = -1; var auth = ""; var session = ""
            headers.drop(1).forEach { line ->
                val i = line.indexOf(':'); if (i > 0) { val k = line.substring(0, i).trim().lowercase(); val v = line.substring(i + 1).trim()
                    when (k) { "content-length" -> len = v.toIntOrNull() ?: -1; "authorization" -> auth = v; "mcp-session-id" -> session = v } } }
            fun reply(code: Int, body: String, extra: String = "") {
                val b = body.toByteArray(Charsets.UTF_8)
                s.getOutputStream().write("HTTP/1.1 $code OK\r\nContent-Type: application/json\r\nContent-Length: ${b.size}\r\nConnection: close\r\n$extra\r\n".toByteArray())
                s.getOutputStream().write(b); s.getOutputStream().flush()
            }
            if (path != "/mcp") { reply(404, "{}"); return@use }
            if (auth != "Bearer ${McpConfig.token(this@McpWakeService)}") { reply(401, """{"error":"unauthorized"}"""); return@use }
            lastUse = System.currentTimeMillis()
            if (method == "DELETE") { synchronized(sessions) { sessions.remove(session) }; reply(200, "{}"); return@use }
            if (method != "POST") { reply(405, "{}"); return@use }
            if (len !in 1..1_048_576) { reply(413, "{}"); return@use }
            val buf = ByteArray(len); var read = 0
            while (read < len) {
                val n = input.read(buf, read, len - read)
                if (n < 0) { reply(400, "{}"); return@use }
                read += n
            }
            s.soTimeout = 180_000
            val req = runCatching { JSONObject(String(buf, Charsets.UTF_8)) }.getOrElse { reply(400, "{}"); return@use }
            val id = req.opt("id"); val m = req.optString("method"); val params = req.optJSONObject("params") ?: JSONObject()
            if (id == null || id == JSONObject.NULL) { reply(202, ""); return@use }
            try {
                when (m) {
                    "initialize" -> { val sid = UUID.randomUUID().toString(); synchronized(sessions) { sessions += sid }
                        reply(200, result(id, JSONObject().put("protocolVersion", "2025-03-26")
                            .put("capabilities", JSONObject().put("tools", JSONObject()))
                            .put("serverInfo", JSONObject().put("name", "YunGet").put("version", "1.0"))),
                            "Mcp-Session-Id: $sid\r\n") }
                    "ping" -> reply(200, result(id, JSONObject()))
                    "tools/list" -> reply(200, result(id, JSONObject().put("tools", toolsJson())))
                    "tools/call" -> {
                        val name = params.optString("name"); val args = params.optJSONObject("arguments") ?: JSONObject()
                        val text = callTool(name, args)
                        reply(200, result(id, JSONObject().put("content", JSONArray().put(
                            JSONObject().put("type", "text").put("text", text))).put("isError", false)))
                    }
                    else -> reply(200, error(id, -32601, "method not found: $m"))
                }
            } catch (e: Exception) {
                val text = JSONObject().put("error", e.message ?: e.toString()).toString()
                reply(200, result(id, JSONObject().put("content", JSONArray().put(
                    JSONObject().put("type", "text").put("text", text))).put("isError", true)))
            }
        }
    }
    private fun result(id: Any, r: JSONObject) = JSONObject().put("jsonrpc", "2.0").put("id", id).put("result", r).toString()
    private fun error(id: Any, code: Int, msg: String) = JSONObject().put("jsonrpc", "2.0").put("id", id)
        .put("error", JSONObject().put("code", code).put("message", msg)).toString()

    private fun tool(name: String, desc: String, props: JSONObject, required: JSONArray = JSONArray()) =
        JSONObject().put("name", name).put("description", desc).put("inputSchema",
            JSONObject().put("type", "object").put("properties", props).put("required", required))
    private fun prop(type: String, desc: String) = JSONObject().put("type", type).put("description", desc)
    private fun toolsJson() = JSONArray()
        .put(tool("yunget_resolve", "解析网盘分享链接，列出文件（夸克/UC/迅雷/百度/123/139/115/光鸭/蓝奏等）。返回 fileId 供下载。",
            JSONObject().put("url", prop("string", "分享链接或口令")).put("password", prop("string", "提取码，可选")),
            JSONArray().put("url")))
        .put(tool("yunget_download", "下载分享文件：先解析链接，再按 fileIds（缺省全部文件）取直链入队下载。文件夹会展开下载。",
            JSONObject().put("url", prop("string", "分享链接或口令")).put("password", prop("string", "提取码，可选"))
                .put("fileIds", JSONObject().put("type", "array").put("items", JSONObject().put("type", "string"))
                    .put("description", "yunget_resolve 返回的 fileId 列表，缺省全部")),
            JSONArray().put("url")))
        .put(tool("yunget_tasks", "列出下载任务与进度", JSONObject()))
        .put(tool("yunget_task_control", "暂停/恢复/取消下载任务",
            JSONObject().put("id", prop("integer", "任务 id")).put("action", prop("string", "pause|resume|cancel")),
            JSONArray().put("id").put("action")))

    private fun ensureVm(): ResolveViewModel {
        vm?.let { return it }
        val ctx = applicationContext; val db = AppDatabase.get(ctx); val settings = SettingsRepository(ctx)
        val mgr = DownloadEngineRegistry.create(ctx, settings.downloadEngineId); manager = mgr
        val api = QuarkApi(); val ucApi = UCApi(); val xunleiApi = XunleiApi(); val baiduApi = BaiduApi()
        val c139Api = C139Api(); val pan123Api = Pan123Api(); val pan115Api = Pan115Api()
        val guangyaApi = GuangYaApi(); val ilanzouApi = ILanzouApi(); val lanzouApi = LanzouApi()
        val quarkRepo = QuarkAccountRepository(db.quarkAccountDao(), api)
        val ucRepo = UCAccountRepository(db.ucAccountDao(), ucApi)
        val xunleiRepo = XunleiAccountRepository(db.xunleiAccountDao(), xunleiApi)
        val baiduRepo = BaiduAccountRepository(db.baiduAccountDao(), baiduApi)
        val c139Repo = C139AccountRepository(db.c139AccountDao())
        val pan123Repo = Pan123AccountRepository(db.pan123AccountDao(), pan123Api)
        val pan115Repo = Pan115AccountRepository(db.pan115AccountDao(), pan115Api)
        val guangyaRepo = GuangYaAccountRepository(db.guangYaAccountDao(), guangyaApi)
        guangyaApi.deviceIdProvider = { guangyaRepo.cachedDeviceId() }
        val ilanzouRepo = ILanzouAccountRepository(db.iLanzouAccountDao(), ilanzouApi)
        val lanzouRepo = LanzouAccountRepository(db.lanzouAccountDao(), lanzouApi)
        val created = ResolveViewModel(ctx, quarkRepo, QuarkResolveRepository(api), ucRepo, UCResolveRepository(ucApi),
            xunleiRepo, XunleiResolveRepository(xunleiApi, { xunleiRepo.getAccount()?.accessToken },
                { xunleiRepo.getAccount()?.deviceId }, { xunleiRepo.getAccount()?.captchaToken },
                { token -> xunleiRepo.refreshSession(token) }),
            baiduRepo, BaiduResolveRepository(baiduApi), c139Repo, C139ResolveRepository(c139Api),
            pan123Repo, Pan123ResolveRepository(pan123Api) { pan123Repo.getAccount()?.accessToken },
            pan115Repo, Pan115ResolveRepository(pan115Api), guangyaRepo,
            GuangYaResolveRepository(guangyaApi) { guangyaRepo.ensureAccessToken() },
            ilanzouRepo, ILanzouResolveRepository(ilanzouApi) { ilanzouRepo.getAccount()?.let {
                ILanzouCredentials(it.appToken, it.uuid, it.userId) } },
            lanzouRepo, LanzouResolveRepository(lanzouApi), mgr, db.bookmarkDao())
        vm = created; return created
    }

    private suspend fun resolve(url: String, password: String?): List<ShareFile> = withContext(Dispatchers.Main) {
        val v = ensureVm(); v.startResolve(url, password?.takeIf { it.isNotBlank() })
        val deadline = System.currentTimeMillis() + 120_000
        while (System.currentTimeMillis() < deadline) {
            when (val st = v.uiState) {
                is ResolveUiState.Detail -> { lastFiles = st.files; return@withContext st.files }
                is ResolveUiState.Error -> throw IllegalStateException(st.message)
                is ResolveUiState.Video -> throw IllegalStateException("视频链接请在云取内下载，MCP 暂只支持网盘分享")
                else -> delay(300)
            }
        }
        throw IllegalStateException("解析超时")
    }

    private suspend fun callTool(name: String, args: JSONObject): String {
        return when (name) {
            "yunget_resolve" -> {
                val files = resolve(args.getString("url"), args.optString("password"))
                JSONObject().put("platform", withContext(Dispatchers.Main) { ensureVm().sharePlatform.name })
                    .put("guest", withContext(Dispatchers.Main) { ensureVm().isGuest })
                    .put("files", JSONArray().also { arr -> files.forEach { f -> arr.put(JSONObject()
                        .put("fileId", f.fid).put("name", f.fname).put("size", f.fsize).put("isDir", f.isdir)) } })
                    .toString()
            }
            "yunget_download" -> {
                val files = resolve(args.getString("url"), args.optString("password"))
                val ids = args.optJSONArray("fileIds")?.let { a -> (0 until a.length()).map { a.optString(it) }.toSet() }
                val targets = if (ids.isNullOrEmpty()) files else files.filter { it.fid in ids }
                if (targets.isEmpty()) throw IllegalStateException("没有匹配的文件，先 yunget_resolve 看 fileId")
                withContext(Dispatchers.Main) {
                    val v = ensureVm()
                    if (targets.size == 1 && !targets[0].isdir) {
                        v.fetchDownloadLink(targets[0])
                        val deadline = System.currentTimeMillis() + 120_000
                        while (System.currentTimeMillis() < deadline) {
                            v.downloadError?.let { throw IllegalStateException(it) }
                            v.downloadLink?.let { v.startDownload(it); return@withContext }
                            delay(300)
                        }
                        throw IllegalStateException("取直链超时")
                    } else {
                        targets.forEach { v.toggleSelect(it) }; v.batchDownload()
                    }
                }
                delay(1500)
                JSONObject().put("started", JSONArray(targets.map { it.fname }))
                    .put("note", "已入队，用 yunget_tasks 查进度").toString()
            }
            "yunget_tasks" -> {
                val tasks = AppDatabase.get(this).downloadTaskDao().getAllOnce().take(50)
                JSONObject().put("tasks", JSONArray().also { arr -> tasks.forEach { t -> arr.put(JSONObject()
                    .put("id", t.id).put("name", t.fileName).put("status", DownloadTaskEntity.statusText(t.status))
                    .put("downloaded", t.downloadedSize).put("total", t.totalSize)
                    .put("percent", if (t.totalSize > 0) t.downloadedSize * 100 / t.totalSize else 0)
                    .put("savePath", t.savePath).put("error", t.errorMsg)) } }).toString()
            }
            "yunget_task_control" -> {
                withContext(Dispatchers.Main) { ensureVm() }
                val id = args.getLong("id"); val mgr = manager!!
                when (args.getString("action")) {
                    "pause" -> mgr.pause(id); "resume" -> mgr.start(id); "cancel" -> mgr.remove(id)
                    else -> throw IllegalArgumentException("action 只能 pause|resume|cancel")
                }
                JSONObject().put("ok", true).put("id", id).toString()
            }
            else -> throw IllegalArgumentException("unknown tool $name")
        }
    }
}
