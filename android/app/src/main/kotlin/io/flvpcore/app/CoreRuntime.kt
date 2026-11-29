package io.flvpcore.app

import android.content.Context
import android.content.Intent
import android.net.Network
import android.os.Handler
import android.os.Looper
import org.json.JSONObject
import java.util.UUID
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicLong
import java.io.File

object CoreRuntime {
    private val worker = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())
    private val callbacks = mutableMapOf<String, (String?, String?) -> Unit>()
    @Volatile var serviceEpoch = 0L
        private set
    private val desiredVersion = AtomicLong()
    @Volatile private var supportDirectory: File? = null
    @Volatile private var pendingStartVersion: Long? = null
    @Volatile private var stopReason: String? = null
    private var healthPending = false
    private val recovery = NetworkRecovery()
    @Volatile private var recoveryTask: Runnable? = null

    fun tunnelEstablished(service: ProxyService, revision: Long, handle: Long) {
        recovery.start(service.epoch, revision, handle)
        main.post {
            val latest = service.networkSnapshot()
            networkChanged(service, latest.network, latest.revision)
        }
    }

    fun networkLabel(): String = when (recovery.phase) {
        "waiting" -> "网络已断开 · 等待网络恢复"
        "recovering", "failed" -> "网络已变化 · 正在恢复连接"
        else -> "VPN 已连接 · 点击停止可断开"
    }

    fun networkChanged(service: ProxyService, network: Network?, revision: Long) {
        if (ProxyService.current !== service || !service.isTunnelActive() ||
            !recovery.change(service.epoch, revision, network?.networkHandle ?: 0L)) return
        recoveryTask?.let(main::removeCallbacks)
        recoveryTask = null
        try {
            if (!service.updateNetwork(network, revision)) return
        } catch (_: Exception) {
            stopOwned(service, service.epoch, "无法更新 VPN 底层网络，请重新连接")
            return
        }
        service.showRunning()
        // Offline keeps the interface and its configured routes. No new
        // physical sockets are allowed until a usable network is selected.
        if (network != null) scheduleRecovery(service, revision, 180)
    }

    private fun scheduleRecovery(service: ProxyService, revision: Long, delay: Long) {
        val task = Runnable {
            if (ProxyService.current !== service || !service.isTunnelActive() ||
                !recovery.begin(service.epoch, revision)) return@Runnable
            worker.execute {
                if (!recovery.owns(service.epoch, revision) || !service.isTunnelActive()) return@execute
                val response = runCatching {
                    initialize(service)
                    val before = status().getLong("generation")
                    val reply = JSONObject(CoreNative.request(JSONObject().put("requestId", UUID.randomUUID().toString())
                        .put("operation", "recoverNetwork").put("arguments", JSONObject()
                            .put("networkRevision", revision)).toString()))
                    val state = if (reply.optBoolean("ok")) reply.optJSONObject("result") else reply.optJSONObject("status")
                    if (state != null) recovery.recordGeneration(service.epoch, before,
                        state.getLong("generation"), state.getLong("appliedRevision"))
                    reply
                }.getOrNull()
                val success = response?.optBoolean("ok") == true
                main.post {
                    if (!recovery.complete(service.epoch, revision, success) || ProxyService.current !== service) return@post
                    if (success) service.showRunning()
                    else if (recovery.attempts < 3) scheduleRecovery(service, revision, 500L * recovery.attempts)
                    else stopOwned(service, service.epoch, "网络恢复失败，请重新连接")
                }
            }
        }
        recoveryTask = task
        main.postDelayed(task, delay)
    }

    private fun cancelRecovery() {
        recovery.stop()
        recoveryTask?.let(main::removeCallbacks)
        recoveryTask = null
    }

    fun serviceCreated(): Long { serviceEpoch += 1; return serviceEpoch }
    fun isCurrent(version: Long) = version == desiredVersion.get()

    fun cancelPendingStart(context: Context) { stopOwned(context) }

    private fun configure(context: Context, directory: String? = null) {
        val files = context.filesDir.canonicalFile
        val requested = File(directory ?: supportDirectory?.path ?: File(files, "vp_core").path).canonicalFile
        require(requested.path.startsWith(files.path + File.separator)) { "宿主数据目录必须在应用私有目录内" }
        require(supportDirectory == null || supportDirectory == requested) { "宿主数据目录已固定，请重启应用后切换" }
        supportDirectory = requested
    }

    fun dispatch(context: Context, text: String, directory: String?, callback: (String?, String?) -> Unit) {
        try {
            configure(context, directory)
            val op = JSONObject(text).getString("operation")
            if (op in listOf("start", "stop", "quit")) stopReason = null
            val version = if (op in listOf("start", "apply", "select", "stop", "quit")) desiredVersion.incrementAndGet() else desiredVersion.get()
            if (op == "apply" || op == "select") {
                val service = ProxyService.current
                if (service == null || !service.isTunnelActive()) {
                    reject(context, text, directory, "NOT_RUNNING", "VPN 已停止，请重新连接", callback)
                } else {
                    if (op == "apply") pendingStartVersion = version
                    execute(context.applicationContext, text, version, service, callback)
                }
            } else if (op == "start") {
                pendingStartVersion = version
                val token = UUID.randomUUID().toString()
                callbacks[token] = callback
                try {
                    context.startForegroundService(Intent(context, ProxyService::class.java)
                        .putExtra("request", text).putExtra("token", token).putExtra("version", version))
                } catch (error: Exception) {
                    if (pendingStartVersion == version) pendingStartVersion = null
                    callbacks.remove(token)
                    reject(context, text, directory, "VPN_SERVICE_FAILED", "无法启动 VPN 服务：${error.message}", callback)
                }
            } else {
                if (op == "stop" || op == "quit") {
                    cancelRecovery()
                    ProxyService.current?.cancelTunnel()
                }
                execute(context.applicationContext, text, version, null, callback)
            }
        } catch (error: Exception) { callback(null, error.message ?: "Invalid request") }
    }

    fun reject(context: Context, text: String, directory: String?, code: String, message: String,
               callback: (String?, String?) -> Unit) {
        try { configure(context, directory) } catch (error: Exception) {
            callback(null, error.message); return
        }
        worker.execute {
            try {
                initialize(context)
                val response = failure(text, code, message)
                main.post { callback(response, null) }
            } catch (error: Throwable) { main.post { callback(null, error.message) } }
        }
    }

    fun fromService(service: ProxyService, text: String, token: String, version: Long) {
        execute(service.applicationContext, text, version, service) { response, error ->
            callbacks.remove(token)?.invoke(response, error)
        }
    }

    private fun initialize(context: Context) {
        check(CoreNative.configureSupportDirectory((supportDirectory ?: File(context.filesDir, "vp_core")).path)) {
            "无法初始化宿主数据目录"
        }
    }
    private fun describeStatus(state: JSONObject): JSONObject {
        if (recovery.active && state.optString("state") in listOf("running", "recovering")) {
            state.put("networkRecovery", recovery.phase)
                .put("networkRevision", recovery.revision)
                .put("networkHandle", recovery.handle)
        }
        if (state.optString("state") != "running" && stopReason != null) {
            state.put("state", "failed").put("runtimeError", stopReason)
        }
        return state
    }
    private fun status(): JSONObject = describeStatus(JSONObject(CoreNative.request(JSONObject()
        .put("requestId", UUID.randomUUID().toString()).put("operation", "status").toString())).getJSONObject("result"))

    private fun failure(text: String, code: String, message: String): String = JSONObject()
        .put("requestId", JSONObject(text).getString("requestId")).put("ok", false).put("status", status())
        .put("error", JSONObject().put("code", code).put("message", message)).toString()

    private fun stopNative(text: String? = null): String {
        val state = status()
        val request = if (text == null) JSONObject().put("requestId", UUID.randomUUID().toString()).put("operation", "stop")
            else JSONObject(text)
        return CoreNative.request(request.put("expectedGeneration", state.getLong("generation"))
            .put("expectedAppliedRevision", state.getLong("appliedRevision")).toString())
    }

    private fun execute(context: Context, text: String, version: Long, service: ProxyService?, callback: (String?, String?) -> Unit) {
        worker.execute {
            val operation = JSONObject(text).optString("operation")
            val starting = operation == "start" || operation == "apply"
            try {
                initialize(context)
                if ((starting || operation == "select") && !isCurrent(version)) {
                    if (pendingStartVersion == version) pendingStartVersion = null
                    val response = failure(text, "START_CANCELLED", "连接请求已取消")
                    main.post { callback(response, null) }; return@execute
                }
                if (operation == "start") requireNotNull(service).establishTunnel(version)
                else if (operation in listOf("apply", "select")) {
                    check(service?.isTunnelActive() == true) { "VPN 已停止，请重新连接" }
                }
                // Automatic recovery may advance generation while Dart is
                // preparing a snapshot. Rebase only that known, serial native
                // transition; normal revision conflicts remain rejected.
                var request = text
                if (operation in listOf("apply", "select")) {
                    val expected = JSONObject(text)
                    val current = status()
                    val applied = expected.optLong("expectedAppliedRevision", -1)
                    val generation = current.getLong("generation")
                    if (applied == current.optLong("appliedRevision") && recovery.canRebase(
                            expected.optLong("expectedGeneration", -1), applied, generation)) {
                        request = expected.put("expectedGeneration", generation).toString()
                    }
                }
                var response = if (operation == "stop" || operation == "quit") stopNative(text) else CoreNative.request(request)
                var json = JSONObject(response)
                var state = (if (json.optBoolean("ok")) json.optJSONObject("result") else json.optJSONObject("status"))
                if (operation == "probe") state = state?.optJSONObject("status")
                if (state?.has("state") == true) {
                    describeStatus(state)
                    response = json.toString()
                }
                if (starting && !isCurrent(version)) {
                    stopNative()
                    service?.releaseTunnel()
                    response = failure(text, "START_CANCELLED", "连接请求已取消")
                    json = JSONObject(response); state = json.optJSONObject("status")
                } else if (starting && state?.optString("state") == "running" && !state.optBoolean("tunEnabled")) {
                    stopNative(); service?.releaseTunnel()
                    response = failure(text, "VPN_NOT_READY", "VPN 数据面未就绪，已停止连接")
                    json = JSONObject(response); state = json.optJSONObject("status")
                }
                val runtimeState = state?.optString("state")
                val canCleanUp = starting || pendingStartVersion == null
                if (canCleanUp && (runtimeState == "stopped" || runtimeState == "failed")) {
                    cancelRecovery()
                    (service ?: ProxyService.current)?.releaseTunnel()
                }
                val completed = response
                main.post {
                    if (isCurrent(version)) {
                        if (canCleanUp && (runtimeState == "stopped" || runtimeState == "failed")) context.stopService(Intent(context, ProxyService::class.java))
                        else if (runtimeState == "running") ProxyService.current?.showRunning()
                    }
                    callback(completed, null)
                }
            } catch (error: Throwable) {
                // JNI/start/Builder failures must release both halves of the FD.
                if (starting || operation in listOf("stop", "quit")) {
                    runCatching { stopNative() }
                    runCatching { (service ?: ProxyService.current)?.releaseTunnel() }
                }
                val response = runCatching { failure(text, if (isCurrent(version)) "VPN_START_FAILED" else "START_CANCELLED",
                    if (isCurrent(version)) "VPN 连接失败：${error.message ?: error.javaClass.simpleName}" else "连接请求已取消") }.getOrNull()
                main.post {
                    if (isCurrent(version) && starting) context.stopService(Intent(context, ProxyService::class.java))
                    callback(response, if (response == null) "Native host unavailable: ${error.javaClass.simpleName}" else null)
                }
            } finally {
                if (starting && pendingStartVersion == version) pendingStartVersion = null
            }
        }
    }

    fun stopOwned(context: Context, epoch: Long? = null, reason: String? = null): Long {
        if (epoch != null && epoch != serviceEpoch) return desiredVersion.get()
        cancelRecovery()
        stopReason = reason
        val version = desiredVersion.incrementAndGet()
        val service = ProxyService.current
        service?.cancelTunnel()
        worker.execute {
            // A newer start owns the same service. It must run after this queued
            // cleanup; do not let an old stop dismiss its foreground notification.
            if (epoch != null && epoch != serviceEpoch) return@execute
            runCatching { initialize(context); stopNative() }
            service?.releaseTunnel()
            main.post { if (isCurrent(version)) context.stopService(Intent(context, ProxyService::class.java)) }
        }
        return version
    }

    fun serviceDestroyed(context: Context, service: ProxyService) {
        if (service.epoch == serviceEpoch) cancelRecovery()
        worker.execute {
            if (service.epoch == serviceEpoch) runCatching { initialize(context); stopNative() }
            service.releaseTunnel()
        }
    }

    fun checkHealth(service: ProxyService) {
        if (healthPending || pendingStartVersion != null || recovery.phase in listOf("recovering", "failed")) return
        healthPending = true
        val version = desiredVersion.get()
        worker.execute {
            val stopped = runCatching { status().optString("state") !in listOf("running", "recovering") }.getOrDefault(true)
            main.post {
                healthPending = false
                if (stopped && isCurrent(version) && ProxyService.current === service) {
                    stopOwned(service, service.epoch, stopReason ?: "VPN 数据面已停止，请重新连接")
                }
            }
        }
    }
}
