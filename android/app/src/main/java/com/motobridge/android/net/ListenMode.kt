package com.motobridge.android.net

/**
 * Modo de escucha del ahorro de datos (mismos parámetros que ListenMode.swift). La app sigue conectada siempre.
 * Pasa a "escucha profunda" tras DEEP_AFTER_MS (5 min) sin voz de nadie (propia enviada o recibida): la presencia
 * por internet va cada 8 s en vez de 2 s y el selector sube la caducidad de miembros. Sale al instante con voz.
 */
class ListenMode(private val clock: () -> Long = System::currentTimeMillis) {
    companion object {
        const val DEEP_AFTER_MS = 300_000L
        const val NORMAL_INTERNET_PRESENCE_MS = 2_000L
        const val DEEP_INTERNET_PRESENCE_MS = 8_000L
    }
    @Volatile private var lastVoice = clock()
    fun noteVoice() { lastVoice = clock() }
    val isDeep: Boolean get() = clock() - lastVoice >= DEEP_AFTER_MS
    val internetPresenceIntervalMs: Long get() = if (isDeep) DEEP_INTERNET_PRESENCE_MS else NORMAL_INTERNET_PRESENCE_MS
}
