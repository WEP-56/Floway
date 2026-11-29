package io.flvpcore.app

import android.Manifest
import android.app.Activity
import android.content.Intent
import android.content.pm.PackageManager
import android.net.VpnService
import android.os.Build
import org.json.JSONObject
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private data class PendingStart(val text: String, val directory: String?, val result: MethodChannel.Result)
    private var pendingPermission: PendingStart? = null
    private var permissionDialog = 0

    private fun dispatch(pending: PendingStart) {
        CoreRuntime.dispatch(this, pending.text, pending.directory) { response, error ->
            if (error != null) pending.result.error("HOST_UNAVAILABLE", error, null)
            else pending.result.success(response)
        }
    }
    private fun reject(pending: PendingStart, code: String, message: String) {
        CoreRuntime.reject(this, pending.text, pending.directory, code, message) { response, error ->
            if (error != null) pending.result.error("HOST_UNAVAILABLE", error, null)
            else pending.result.success(response)
        }
    }
    private fun cancelPermission() {
        pendingPermission?.let { reject(it, "START_CANCELLED", "连接请求已取消") }
        pendingPermission = null
    }

    private fun authorize(pending: PendingStart) {
        try {
            val prefs = getSharedPreferences("native", MODE_PRIVATE)
            if (Build.VERSION.SDK_INT >= 33 &&
                checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED &&
                !prefs.getBoolean("notificationPrompted", false)) {
                prefs.edit().putBoolean("notificationPrompted", true).apply()
                pendingPermission = pending
                permissionDialog = 100
                requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 100)
                return
            }
            val vpn = VpnService.prepare(this)
            if (vpn != null) {
                pendingPermission = pending
                permissionDialog = 101
                startActivityForResult(vpn, 101)
            } else dispatch(pending)
        } catch (error: Exception) {
            pendingPermission = null
            permissionDialog = 0
            reject(pending, "VPN_PERMISSION_FAILED", "无法申请 VPN 授权：${error.message}")
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "io.flvpcore/core")
            .setMethodCallHandler { call, result ->
                if (call.method == "cancelPendingStart") {
                    cancelPermission()
                    CoreRuntime.cancelPendingStart(applicationContext)
                    result.success(null)
                } else if (call.method != "request") {
                    result.notImplemented()
                } else {
                    val arguments = call.arguments as? Map<*, *>
                    val text = arguments?.get("request") as? String
                    val directory = arguments?.get("supportDirectory") as? String
                    if (text == null || text.toByteArray(Charsets.UTF_8).size > 1024 * 1024) {
                        result.error("INVALID_REQUEST", "Invalid native request", null)
                    } else {
                        val operation = try { JSONObject(text).optString("operation") } catch (_: Exception) { "" }
                        val pending = PendingStart(text, directory, result)
                        if (operation == "stop" || operation == "quit") cancelPermission()
                        if (operation == "start") {
                            if (permissionDialog != 0) reject(pending, "VPN_PERMISSION_BUSY", "请先关闭当前授权对话框，再重新连接")
                            else authorize(pending)
                        } else dispatch(pending)
                    }
                }
            }
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == 100) {
            val pending = pendingPermission
            pendingPermission = null
            permissionDialog = 0
            // Notification denial does not deny VPN permission or stop controls.
            if (pending != null) authorize(pending)
        }
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == 101) {
            val pending = pendingPermission
            pendingPermission = null
            permissionDialog = 0
            if (pending != null) {
                if (resultCode == Activity.RESULT_OK && VpnService.prepare(this) == null) dispatch(pending)
                else reject(pending, "VPN_PERMISSION_DENIED", "未获得 VPN 授权，连接未启动；可重新连接授权")
            }
        }
    }

    override fun onDestroy() {
        cancelPermission()
        super.onDestroy()
    }
}
