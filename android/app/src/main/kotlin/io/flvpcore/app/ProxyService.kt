package io.flvpcore.app

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Intent
import android.content.pm.ServiceInfo
import android.net.ConnectivityManager
import android.net.Network
import android.net.VpnService
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.ParcelFileDescriptor

// The service owns the authorization and Java descriptor. Rust owns independent
// duplicates; cancellation aborts its data plane before completing native stop.
class ProxyService : VpnService() {
    companion object {
        @Volatile var current: ProxyService? = null
            private set
        private const val CHANNEL = "vpn"
        private const val ID = 1001
    }
    var epoch = 0L
        private set
    private val tunnelLock = Any()
    private var tunnel: ParcelFileDescriptor? = null
    @Volatile private var acceptingSockets = false
    private val main = Handler(Looper.getMainLooper())
    private lateinit var networks: NetworkMonitor
    private var monitorFailure: Exception? = null
    val networkRevision: Long get() = networks.revision
    val networkHandle: Long get() = networks.current?.networkHandle ?: 0L
    fun networkSnapshot() = networks.snapshot
    private val healthCheck = object : Runnable {
        override fun run() {
            if (current !== this@ProxyService) return
            CoreRuntime.checkHealth(this@ProxyService)
            main.postDelayed(this, 2000)
        }
    }

    override fun onCreate() {
        super.onCreate()
        current = this
        epoch = CoreRuntime.serviceCreated()
        networks = NetworkMonitor(getSystemService(ConnectivityManager::class.java), main) { network, revision ->
            if (acceptingSockets) CoreRuntime.networkChanged(this, network, revision)
        }
        try { networks.start() } catch (error: Exception) { monitorFailure = error }
        getSystemService(NotificationManager::class.java).createNotificationChannel(
            NotificationChannel(CHANNEL, "VPN 连接", NotificationManager.IMPORTANCE_LOW))
        val notification = notification("正在建立 VPN…")
        if (Build.VERSION.SDK_INT >= 34) {
            startForeground(ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE)
        } else startForeground(ID, notification)
        main.postDelayed(healthCheck, 2000)
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == "STOP") {
            CoreRuntime.stopOwned(applicationContext, epoch)
        } else {
            val text = intent?.getStringExtra("request")
            val token = intent?.getStringExtra("token")
            val version = intent?.getLongExtra("version", 0L) ?: 0L
            if (text != null && token != null) CoreRuntime.fromService(this, text, token, version)
            else CoreRuntime.stopOwned(applicationContext, epoch)
        }
        // Reconnection after process death and always-on require a separate,
        // persisted intent policy. This first implementation is explicit start.
        return START_NOT_STICKY
    }

    fun establishTunnel(version: Long) = synchronized(tunnelLock) {
        check(CoreRuntime.isCurrent(version)) { "连接请求已取消" }
        if (tunnel != null && acceptingSockets) return@synchronized
        check(monitorFailure == null) { "无法监听网络变化，请重新连接" }
        check(prepare(this) == null) { "VPN 授权已失效，请重新连接" }
        val snapshot = networks.snapshot
        val network = snapshot.network ?: error("没有可用的网络，请联网后重试")
        val descriptor = Builder().setSession("Floway").setMtu(1500)
            .addAddress("172.19.0.1", 30).addRoute("0.0.0.0", 0)
            .addDnsServer("172.19.0.2").setBlocking(false)
            .setConfigureIntent(openIntent()).setUnderlyingNetworks(arrayOf(network))
            .apply { if (Build.VERSION.SDK_INT >= 29) setMetered(false) }
            .establish() ?: error("系统未允许建立 VPN，请重新授权")
        tunnel = descriptor
        try {
            check(CoreRuntime.isCurrent(version)) { "连接请求已取消" }
            acceptingSockets = true
            check(CoreNative.beginVpn(this, descriptor.fd, network.networkHandle, epoch, snapshot.revision)) {
                "内核未能接收 VPN 描述符"
            }
            CoreRuntime.tunnelEstablished(this, snapshot.revision, network.networkHandle)
        } catch (error: Throwable) {
            acceptingSockets = false
            descriptor.close()
            tunnel = null
            CoreNative.cancelVpn(epoch)
            throw error
        }
    }

    // Called synchronously from native IO threads, with no worker/main hop.
    @Suppress("unused")
    fun protectSocket(fd: Int): Boolean = acceptingSockets && protect(fd)

    fun isTunnelActive(): Boolean = acceptingSockets

    fun updateNetwork(network: Network?, revision: Long): Boolean = synchronized(tunnelLock) {
        if (!acceptingSockets || current !== this) return@synchronized false
        if (!CoreNative.updateNetwork(epoch, network?.networkHandle ?: 0L, revision)) return@synchronized false
        check(setUnderlyingNetworks(if (network == null) emptyArray() else arrayOf(network))) { "无法更新 VPN 底层网络" }
        true
    }

    fun cancelTunnel() = synchronized(tunnelLock) {
        acceptingSockets = false
        CoreNative.cancelVpn(epoch)
        tunnel?.close()
        tunnel = null
    }

    fun releaseTunnel() = synchronized(tunnelLock) {
        cancelTunnel()
        CoreNative.endVpn(epoch)
    }

    fun showRunning() {
        if (acceptingSockets) getSystemService(NotificationManager::class.java).notify(ID,
            notification(CoreRuntime.networkLabel()))
    }

    private fun openIntent() = PendingIntent.getActivity(this, 0, Intent(this, MainActivity::class.java),
        PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)

    private fun notification(text: String): Notification {
        val stop = PendingIntent.getService(this, 1,
            Intent(this, ProxyService::class.java).setAction("STOP"),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
        return Notification.Builder(this, CHANNEL).setContentTitle("Floway · VPN")
            .setContentText(text).setSmallIcon(android.R.drawable.stat_sys_upload_done)
            .setContentIntent(openIntent()).setOngoing(true)
            .addAction(Notification.Action.Builder(null, "停止", stop).build()).build()
    }

    override fun onRevoke() {
        // onRevoke may run off the main thread; close the tunnel immediately,
        // then serialize intent/callback bookkeeping on the main thread.
        cancelTunnel()
        main.post { CoreRuntime.stopOwned(applicationContext, epoch, "VPN 授权已被系统撤销，请重新连接授权") }
    }

    override fun onDestroy() {
        main.removeCallbacks(healthCheck)
        networks.stop()
        cancelTunnel()
        if (current === this) current = null
        CoreRuntime.serviceDestroyed(applicationContext, this)
        stopForeground(STOP_FOREGROUND_REMOVE)
        super.onDestroy()
    }
}
