package com.motobridge.android.net

import android.content.Context
import android.net.ConnectivityManager
import android.net.Network

/**
 * Avisa cuando cambia la red por defecto (WiFi ↔ datos) para que el transporte
 * por internet abra otro socket y se registre de nuevo. Requiere ACCESS_NETWORK_STATE.
 */
class InternetNetworkWatcher(
    context: Context,
    private val onAvailable: (String) -> Unit,
    private val onLost: () -> Unit
) {
    private val cm = context.applicationContext.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
    private var callback: ConnectivityManager.NetworkCallback? = null
    @Volatile private var current: Network? = null

    fun start() {
        val manager = cm ?: return
        val cb = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) {
                current = network
                onAvailable(network.toString())
            }

            override fun onLost(network: Network) {
                // Solo si se pierde la red actual; si ya hay otra, onAvailable la trajo.
                if (current == network) {
                    current = null
                    onLost()
                }
            }
        }
        try {
            manager.registerDefaultNetworkCallback(cb)
            callback = cb
        } catch (_: Exception) {}
    }

    fun stop() {
        val cb = callback ?: return
        callback = null
        try { cm?.unregisterNetworkCallback(cb) } catch (_: Exception) {}
    }
}
