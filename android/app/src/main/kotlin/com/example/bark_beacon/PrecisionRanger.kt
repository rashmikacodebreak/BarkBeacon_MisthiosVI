package com.example.bark_beacon

import android.app.Activity
import android.os.SystemClock
import android.view.Surface
import androidx.core.uwb.*
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.collect
import java.nio.ByteBuffer
import java.security.SecureRandom

/** Negotiated over the existing bonded, encrypted Bluetooth link after Share is approved. */
internal class PrecisionRanger(private val activity: Activity, private val finder: Boolean,
                               private val report: (Any?) -> Unit) {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private val random = SecureRandom()
    private var manager: UwbManager? = null
    private var session: UwbClientSessionScope? = null
    private val key = ByteArray(16).also(random::nextBytes)
    var preparing = true
        private set
    private val profile = RangingParameters.CONFIG_PROVISIONED_UNICAST_DS_TWR
    private var started = false

    init {
        scope.launch {
            try {
                val api = UwbManager.createInstance(activity.applicationContext)
                manager = api
                if (api.isAvailable()) {
                    val candidate = if (finder) api.controllerSessionScope() else api.controleeSessionScope()
                    if (profile in candidate.rangingCapabilities.supportedConfigIds &&
                        candidate.localAddress.address.size == 2) session = candidate
                }
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (_: Exception) {
                // BLE and GPS continue if the device service is disabled or unavailable.
            } finally { preparing = false }
        }
    }

    val hasAngle get() = session?.rangingCapabilities?.isAzimuthalAngleSupported == true
    val ready get() = session != null && !started

    // Only the approved finder can read the session key.
    fun offer(): ByteArray = session?.takeIf { !started }?.let { it.localAddress.address + key }
        ?: byteArrayOf(if (preparing) 1 else 0)

    fun makeRequest(offer: ByteArray, code: Int): ByteArray? {
        val controller = session as? UwbControllerSessionScope ?: return null
        if (!ready || offer.size != 18) return null
        val channel = controller.uwbComplexChannel
        val id = random.nextInt(Int.MAX_VALUE - 1) + 1
        return ByteBuffer.allocate(12).putInt(code).putInt(id)
            .put(channel.channel.toByte()).put(channel.preambleIndex.toByte())
            .put(controller.localAddress.address).array()
    }

    fun start(request: ByteArray, offer: ByteArray, code: Int): Boolean {
        val local = session ?: return false
        if (started || request.size != 12 || offer.size != 18) return false
        val bytes = ByteBuffer.wrap(request)
        if (bytes.int != code) return false
        val id = bytes.int
        if (id <= 0) return false
        val channel = UwbComplexChannel(bytes.get().toInt() and 255, bytes.get().toInt() and 255)
        val peer = if (finder) offer.copyOfRange(0, 2) else request.copyOfRange(10, 12)
        val params = RangingParameters(profile, id, 0, offer.copyOfRange(2, 18), null,
            channel, listOf(UwbDevice.createForAddress(peer)), RangingParameters.RANGING_UPDATE_RATE_AUTOMATIC)
        started = true
        scope.launch {
            try {
                local.prepareSession(params).collect { result ->
                    if (finder && result is RangingResult.RangingResultPosition) {
                        val p = result.position
                        if (SystemClock.elapsedRealtimeNanos() - p.elapsedRealtimeNanos in 0L..2_000_000_000L) {
                            val range = p.distance?.value?.takeIf { it.isFinite() && it >= 0 }
                            // Raw azimuth is relative to the rear antenna in natural orientation.
                            val angle = p.azimuth?.value?.takeIf {
                                it.isFinite() && it in -90f..90f && local.rangingCapabilities.isAzimuthalAngleSupported &&
                                    activity.windowManager.defaultDisplay.rotation == Surface.ROTATION_0
                            }
                            report(listOf(range?.toDouble(), angle?.toDouble()))
                        }
                    } else if (finder && result is RangingResult.RangingResultPeerDisconnected) {
                        report(null)
                    }
                }
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (_: Exception) {
                // A failed radio session falls back to the existing measurements.
            } finally {
                if (finder && scope.isActive) report(null)
            }
        }
        return true
    }

    fun close() {
        scope.cancel()
        manager = null
        key.fill(0)
        session = null
    }
}
