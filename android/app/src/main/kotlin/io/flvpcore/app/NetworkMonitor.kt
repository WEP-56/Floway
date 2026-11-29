package io.flvpcore.app

import android.net.ConnectivityManager
import android.net.LinkProperties
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.os.Handler

/** Physical networks only. Callback data is retained instead of querying CM
 * from callbacks; late properties for a lost network never re-add it. */
class NetworkMonitor(
    private val connectivity: ConnectivityManager,
    private val handler: Handler,
    private val changed: (Network?, Long) -> Unit,
) {
    private data class Entry(var caps: NetworkCapabilities? = null, var link: LinkProperties? = null)
    private val networks = linkedMapOf<Network, Entry>()
    data class Snapshot(val network: Network?, val revision: Long)
    @Volatile var snapshot = Snapshot(null, 0)
        private set
    val current: Network? get() = snapshot.network
    val revision: Long get() = snapshot.revision
    private var fingerprint = ""
    private var active = false
    private val publish = Runnable(::update)
    private val callback = object : ConnectivityManager.NetworkCallback() {
        override fun onAvailable(network: Network) {
            if (!active) return
            networks.putIfAbsent(network, Entry())
        }
        override fun onCapabilitiesChanged(network: Network, caps: NetworkCapabilities) {
            if (!active) return
            networks[network]?.caps = caps
            schedule()
        }
        override fun onLinkPropertiesChanged(network: Network, link: LinkProperties) {
            if (!active) return
            networks[network]?.link = link
            schedule()
        }
        override fun onLost(network: Network) {
            if (!active) return
            networks.remove(network)
            handler.removeCallbacks(publish)
            update()
        }
    }

    fun start() {
        check(!active)
        active = true
        val request = NetworkRequest.Builder()
            .addCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
            .addCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN).build()
        try {
            connectivity.registerNetworkCallback(request, callback, handler)
            for (network in connectivity.allNetworks) {
                networks[network] = Entry(connectivity.getNetworkCapabilities(network), connectivity.getLinkProperties(network))
            }
            update()
        } catch (error: Exception) {
            stop()
            throw error
        }
    }

    fun stop() {
        active = false
        handler.removeCallbacks(publish)
        runCatching { connectivity.unregisterNetworkCallback(callback) }
        networks.clear()
        snapshot = Snapshot(null, revision)
    }

    private fun schedule() {
        handler.removeCallbacks(publish)
        handler.postDelayed(publish, 150)
    }

    private fun update() {
        if (!active) return
        val chosen = networks.entries.filter { (_, entry) ->
            entry.link != null && entry.caps?.let {
                it.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET) &&
                    it.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN) &&
                    !it.hasTransport(NetworkCapabilities.TRANSPORT_VPN)
            } == true
        }.minWithOrNull(compareBy<Map.Entry<Network, Entry>> { (_, entry) ->
            val caps = entry.caps!!
            (if (caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED)) 0 else 100) + when {
                caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) -> 0
                caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) -> 1
                caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) -> 4
                else -> 20
            }
        }.thenBy { if (it.key == current) 0 else 1 }.thenBy { it.key.networkHandle })
        val network = chosen?.key
        val link = chosen?.value?.link
        // Ignore signal strength, bandwidth and validation chatter. Address,
        // route or DNS changes on the same Network still invalidate old IO.
        val next = if (network == null) "offline" else listOf(
            network.networkHandle, link?.interfaceName,
            link?.linkAddresses?.map { it.toString() }?.sorted(),
            link?.routes?.map { it.toString() }?.sorted(),
            link?.dnsServers?.map { it.hostAddress }?.sorted(),
        ).joinToString("|")
        if (fingerprint == next) return
        fingerprint = next
        snapshot = Snapshot(network, revision + 1)
        changed(network, revision)
    }
}
