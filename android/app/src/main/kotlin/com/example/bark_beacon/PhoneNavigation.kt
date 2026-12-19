package com.example.bark_beacon

import android.annotation.SuppressLint
import android.app.Activity
import android.app.AlertDialog
import android.bluetooth.*
import android.hardware.GeomagneticField
import android.location.Location
import android.location.LocationListener
import android.location.LocationManager
import android.os.Bundle
import android.os.SystemClock
import java.io.DataInputStream
import java.io.DataOutputStream
import java.util.UUID
import kotlinx.coroutines.*

// BLE advertisements provide proximity. An independently selected, bonded phone
// carries consent, GPS fixes and UWB session setup over secure Bluetooth Classic.
@SuppressLint("MissingPermission")
internal class PhoneNavigation(
    private val activity: Activity,
    private val code: Int,
    private val finder: Boolean,
    private val emit: (String, Any?) -> Unit
) : LocationListener {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private val locations = activity.getSystemService(LocationManager::class.java)
    private val adapter = activity.getSystemService(BluetoothManager::class.java)?.adapter
    private val service = UUID.nameUUIDFromBytes("barkbeacon-link-v2:$code".toByteArray())
    @Volatile private var server: BluetoothServerSocket? = null
    @Volatile private var link: BluetoothSocket? = null
    private var dialog: AlertDialog? = null
    private var ranger: PrecisionRanger? = null
    private var fix: Location? = null
    private var lastSeen = 0L
    private var selected = false
    private var lastHint: String? = null
    private var consent = WAIT
    private var sharing = false
    private var lastPrecision = 0L

    private fun hint(text: String) {
        if (scope.isActive && lastHint != text) {
            lastHint = text
            emit("guide", text)
        }
    }

    fun startLocation() {
        runCatching {
            locations?.requestLocationUpdates(LocationManager.GPS_PROVIDER, 1000L, 0f, this)
        }.onFailure { hint("GPS unavailable. Bluetooth distance is still active.") }
    }

    override fun onLocationChanged(location: Location) {
        if (location.hasAccuracy() && location.accuracy > 0) fix = Location(location)
    }

    override fun onProviderDisabled(provider: String) { fix = null }
    override fun onProviderEnabled(provider: String) = Unit
    override fun onStatusChanged(provider: String?, status: Int, extras: Bundle?) = Unit

    private fun freshFix(): Location? = fix?.takeIf {
        SystemClock.elapsedRealtimeNanos() - it.elapsedRealtimeNanos in 0L..5_000_000_000L
    }

    private fun preparePrecision() {
        if (ranger == null && android.os.Build.VERSION.SDK_INT >= 31 &&
            activity.packageManager.hasSystemFeature("android.hardware.uwb") &&
            activity.checkSelfPermission("android.permission.UWB_RANGING") ==
                android.content.pm.PackageManager.PERMISSION_GRANTED) {
            ranger = PrecisionRanger(activity, finder) { if (scope.isActive) {
                    if (it != null) lastPrecision = SystemClock.elapsedRealtime()
                    emit("precision", it)
                } }
        }
    }

    fun openServer() {
        scope.launch {
            try {
                val listener = withContext(Dispatchers.IO) {
                    val opened = checkNotNull(adapter).listenUsingRfcommWithServiceRecord("BarkBeacon", service)
                    server = opened
                    if (!scope.isActive) opened.close()
                    opened
                }
                while (isActive) {
                    val peer = withContext(Dispatchers.IO) {
                        val accepted = listener.accept()
                        link = accepted
                        if (!scope.isActive) accepted.close()
                        accepted
                    }
                    exchange(peer, false)
                }
            } catch (e: Exception) {
                if (isActive) hint("Direction service unavailable. Restart broadcasting to retry.")
            }
        }
    }

    fun found(device: BluetoothDevice, rssi: Int) {
        if (!scope.isActive) return
        lastSeen = SystemClock.elapsedRealtime()
        emit("rssi", rssi)
        if (selected || activity.isFinishing) return
        selected = true
        val phones = runCatching { adapter?.bondedDevices.orEmpty()
            .filter { it.type != BluetoothDevice.DEVICE_TYPE_LE }
            .sortedBy { it != device } }.getOrDefault(emptyList())
        if (phones.isEmpty()) {
            hint("Pair both phones in Bluetooth settings and restart for direction.")
            return
        }
        // A rotating BLE address may differ from the paired Classic address.
        val names = phones.map { it.name ?: "Paired device …${it.address.takeLast(5)}" }
        dialog = AlertDialog.Builder(activity)
            .setTitle("Which phone is broadcasting?")
            .setItems(names.toTypedArray()) { _, index ->
                if (scope.isActive) connect(phones[index])
            }
            .setNegativeButton("Distance only") { _, _ -> hint("Restart to choose a paired phone.") }
            .setCancelable(false).show()
    }

    private fun connect(device: BluetoothDevice) {
        scope.launch {
            while (isActive) {
                if (SystemClock.elapsedRealtime() - lastSeen < 6000L) {
                    hint("Connecting to the paired phone…")
                    try {
                        exchange(device.createRfcommSocketToServiceRecord(service), true)
                    } catch (e: Exception) {
                        if (!isActive) return@launch
                    }
                    if (consent == DENIED) return@launch
                    hint("Reconnecting… Check both phones have this update. Stop to choose another phone.")
                }
                delay(3500)
            }
        }
    }

    // Blocking socket I/O runs off the UI thread. Closing the socket interrupts
    // connect/read if Android leaves a broken link open without a callback.
    private suspend fun <T> io(socket: BluetoothSocket, action: () -> T): T {
        val timeout = scope.launch { delay(14000); runCatching { socket.close() } }
        return try { withContext(Dispatchers.IO) { action() } }
        finally { timeout.cancel() }
    }

    private suspend fun exchange(socket: BluetoothSocket, outgoing: Boolean) {
        link = socket
        consent = WAIT
        sharing = false
        lastPrecision = 0L
        try {
            if (outgoing) io(socket) { socket.connect() }
            check(socket.remoteDevice.bondState == BluetoothDevice.BOND_BONDED)
            val input = DataInputStream(socket.inputStream)
            val output = DataOutputStream(socket.outputStream)
            if (outgoing) findLoop(socket, input, output)
            else shareLoop(socket, input, output)
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            if (!finder && consent != DENIED) hint("Waiting for the finder to reconnect.")
            android.util.Log.d("BarkBeacon", "Direction link ended (${e.javaClass.simpleName})")
        } finally {
            runCatching { socket.close() }
            link = null
            dialog?.dismiss()
            dialog = null
            ranger?.close()
            ranger = null
            if (finder && scope.isActive) {
                emit("bearing", null)
                emit("precision", null)
                emit("capability", null)
            }
        }
    }

    private fun ask(socket: BluetoothSocket) {
        val name = socket.remoteDevice.name ?: "this paired phone"
        dialog = AlertDialog.Builder(activity)
            .setTitle("Share direction with $name?")
            .setMessage("Share live location and allow precision finding until you stop or disconnect.")
            .setPositiveButton("Share") { _, _ ->
                if (scope.isActive && link === socket) {
                    consent = YES
                    preparePrecision()
                    hint("Sharing with $name. Keep this screen open.")
                }
            }
            .setNegativeButton("Distance only") { _, _ ->
                if (link === socket) {
                    consent = DENIED
                    hint("Distance only. Restart to allow direction.")
                }
            }.setCancelable(false).show()
    }

    private suspend fun shareLoop(socket: BluetoothSocket, input: DataInputStream, output: DataOutputStream) {
        var prompted = false
        while (scope.isActive) {
            val request = io(socket) {
                check(input.readInt() == code)
                if (input.readBoolean()) ByteArray(12).also { input.readFully(it) } else null
            }
            if (!prompted) { prompted = true; ask(socket) }
            val state = consent
            val here = if (state == YES) freshFix() else null
            val radio = if (state == YES) ranger else null
            val offer = radio?.offer() ?: byteArrayOf(0)
            val accepted = request != null && radio != null &&
                runCatching { radio.start(request, offer, code) }.getOrDefault(false)
            io(socket) {
                output.writeByte(state)
                if (state == YES) {
                    output.writeBoolean(here != null)
                    if (here != null) {
                        output.writeDouble(here.latitude)
                        output.writeDouble(here.longitude)
                        output.writeFloat(here.accuracy)
                    }
                    output.writeBoolean(accepted)
                    output.writeByte(offer.size)
                    output.write(offer)
                }
                output.flush()
            }
            if (state == DENIED) return
        }
    }

    private data class Reply(val state: Int, val location: Location? = null,
        val accepted: Boolean = false, val offer: ByteArray = byteArrayOf(0))

    private fun readReply(input: DataInputStream): Reply {
        val state = input.readUnsignedByte()
        if (state != YES) return Reply(state)
        val location = if (input.readBoolean()) Location("peer").apply {
            latitude = input.readDouble()
            longitude = input.readDouble()
            accuracy = input.readFloat()
            require(latitude in -90.0..90.0 && longitude in -180.0..180.0)
        } else null
        val accepted = input.readBoolean()
        val size = input.readUnsignedByte()
        require(size == 1 || size == 18)
        return Reply(state, location, accepted, ByteArray(size).also { input.readFully(it) })
    }

    private suspend fun findLoop(socket: BluetoothSocket, input: DataInputStream, output: DataOutputStream) {
        var request: ByteArray? = null
        var offer = byteArrayOf()
        var attempted = false
        var status = ""
        var deadline = Long.MAX_VALUE
        while (scope.isActive) {
            val sent = request
            val start = SystemClock.elapsedRealtime()
            val reply = io(socket) {
                output.writeInt(code)
                output.writeBoolean(sent != null)
                if (sent != null) output.write(sent)
                output.flush()
                readReply(input)
            }
            consent = reply.state
            when (reply.state) {
                WAIT -> hint("Tap Share on the broadcasting phone.")
                DENIED -> { hint("Distance only. Sharing was declined."); return }
                YES -> {
                    if (!sharing) {
                        sharing = true
                        deadline = SystemClock.elapsedRealtime() + 12000
                        preparePrecision()
                    }
                    bearing(reply.location?.takeIf { SystemClock.elapsedRealtime() - start < 2000 })
                    val radio = ranger
                    val before = status
                    if (sent != null) {
                        val ok = reply.accepted && radio != null &&
                            runCatching { radio.start(sent, offer, code) }.getOrDefault(false)
                        status = if (!ok) "failed" else if (radio?.hasAngle == true) "ranging" else "rangeOnly"
                        deadline = SystemClock.elapsedRealtime() + 12000
                        request = null
                        offer.fill(0)
                    } else if (!attempted) {
                        status = when {
                            radio == null -> "local"
                            SystemClock.elapsedRealtime() > deadline -> "failed"
                            radio.preparing || reply.offer.contentEquals(byteArrayOf(1)) -> "preparing"
                            !radio.ready -> "local"
                            reply.offer.size != 18 -> "peer"
                            else -> {
                                offer = reply.offer
                                request = radio.makeRequest(offer, code)
                                attempted = true
                                if (request == null) "failed" else "preparing"
                            }
                        }
                    }
                    if (attempted && request == null && radio != null) {
                        val now = SystemClock.elapsedRealtime()
                        if (lastPrecision > 0 && now - lastPrecision < 3000) {
                            status = if (radio.hasAngle) "ranging" else "rangeOnly"
                        } else if (now > deadline) status = "failed"
                    }
                    if (status != before) emit("capability", status)
                }
                else -> error("Unexpected reply")
            }
            delay(if (request != null) 50L else 900L)
        }
    }

    private fun bearing(there: Location?) {
        val here = freshFix()
        if (here == null || there == null) {
            emit("bearing", null)
            hint("For GPS direction, take both phones outdoors with Location on.")
            return
        }
        val uncertainty = here.accuracy + there.accuracy
        val separation = here.distanceTo(there)
        if (!uncertainty.isFinite() || there.accuracy <= 0 || !separation.isFinite() ||
            separation <= maxOf(5f, uncertainty * 1.5f)) {
            emit("bearing", null)
            hint("Too close for reliable GPS direction.")
            return
        }
        val field = GeomagneticField(here.latitude.toFloat(), here.longitude.toFloat(),
            here.altitude.toFloat(), System.currentTimeMillis())
        val magnetic = (here.bearingTo(there) - field.declination + 360.0) % 360.0
        lastHint = null
        emit("bearing", listOf(magnetic, uncertainty.toDouble()))
    }

    fun close() {
        scope.cancel()
        dialog?.dismiss()
        ranger?.close()
        runCatching { link?.close() }
        runCatching { server?.close() }
        runCatching { locations?.removeUpdates(this) }
        fix = null
    }

    private companion object {
        const val WAIT = 0
        const val YES = 1
        const val DENIED = 2
    }
}
