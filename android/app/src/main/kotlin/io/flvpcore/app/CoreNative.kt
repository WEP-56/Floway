package io.flvpcore.app

object CoreNative {
    @JvmStatic external fun beginVpn(service: ProxyService, fd: Int, network: Long, epoch: Long, networkRevision: Long): Boolean
    @JvmStatic external fun updateNetwork(epoch: Long, network: Long, revision: Long): Boolean
    @JvmStatic external fun cancelVpn(epoch: Long)
    @JvmStatic external fun endVpn(epoch: Long)
    init { System.loadLibrary("flvp_host") }
    @JvmStatic external fun configureSupportDirectory(path: String): Boolean
    @JvmStatic external fun request(text: String): String
}
