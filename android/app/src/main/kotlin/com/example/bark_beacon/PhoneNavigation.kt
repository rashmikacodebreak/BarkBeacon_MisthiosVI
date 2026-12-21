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
// carries consent and GPS fixes over secure Bluetooth Classic.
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
    private var fix: Location? = null
    private var lastSeen = 0L
    private var selected = false
    private var lastHint: String? = null
    private var consent = WAIT

    private fun hint(text: String) {
        if (scope.isActive && lastHint != text) {
            lastHint = text
            emit("guide", text)
        }
    }

    fun startLocation() {
        runCatching {
            locations?.requestLocationUpdates(LocationManager.GPS_PROVIDER, 1000L, 0f, this)
        }.onFailure { hint("Location unavailable. Bluetooth is still on.") }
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
                if (isActive) hint("Restart to share your location.")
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
            hint("Pair both phones in Bluetooth settings for outdoor directions.")
            return
        }
        // A rotating BLE address may differ from the paired Classic address.
        val names = phones.map { it.name ?: "Paired device …${it.address.takeLast(5)}" }
        dialog = AlertDialog.Builder(activity)
            .setTitle("Choose a phone for outdoor directions")
            .setItems(names.toTypedArray()) { _, index ->
                if (scope.isActive) connect(phones[index])
            }
            .setNegativeButton("Skip location") { _, _ -> hint("Location sharing is off.") }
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
                    hint("Reconnecting…")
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
            if (!finder) {
                runCatching { locations?.removeUpdates(this) }
                fix = null
            }
            if (finder && scope.isActive) {
                emit("bearing", null)
            }
        }
    }

    private fun ask(socket: BluetoothSocket) {
        val name = socket.remoteDevice.name ?: "this paired phone"
        dialog = AlertDialog.Builder(activity)
            .setTitle("Share direction with $name?")
            .setMessage("Share your live location until you stop or disconnect.")
            .setPositiveButton("Share") { _, _ ->
                if (scope.isActive && link === socket) {
                    consent = YES
                    hint("Sharing location with $name.")
                    startLocation()
                }
            }
            .setNegativeButton("Skip location") { _, _ ->
                if (link === socket) {
                    consent = DENIED
                    hint("Location sharing is off.")
                }
            }.setCancelable(false).show()
    }

    private suspend fun shareLoop(socket: BluetoothSocket, input: DataInputStream, output: DataOutputStream) {
        var prompted = false
        while (scope.isActive) {
            io(socket) {
                check(input.readInt() == code)
                if (input.readBoolean()) input.readFully(ByteArray(12))
            }
            if (!prompted) { prompted = true; ask(socket) }
            val state = consent
            val here = if (state == YES) freshFix() else null
            io(socket) {
                output.writeByte(state)
                if (state == YES) {
                    output.writeBoolean(here != null)
                    if (here != null) {
                        output.writeDouble(here.latitude)
                        output.writeDouble(here.longitude)
                        output.writeFloat(here.accuracy)
                    }
                    // Keep the v2 location link compatible with earlier phones.
                    output.writeBoolean(false)
                    output.writeByte(1)
                    output.writeByte(0)
                }
                output.flush()
            }
            if (state == DENIED) return
        }
    }

    private data class Reply(val state: Int, val location: Location? = null)

    private fun readReply(input: DataInputStream): Reply {
        val state = input.readUnsignedByte()
        if (state != YES) return Reply(state)
        val location = if (input.readBoolean()) Location("peer").apply {
            latitude = input.readDouble()
            longitude = input.readDouble()
            accuracy = input.readFloat()
            require(latitude in -90.0..90.0 && longitude in -180.0..180.0)
        } else null
        input.readBoolean()
        val size = input.readUnsignedByte()
        require(size == 1 || size == 18)
        input.readFully(ByteArray(size))
        return Reply(state, location)
    }

    private suspend fun findLoop(socket: BluetoothSocket, input: DataInputStream, output: DataOutputStream) {
        while (scope.isActive) {
            val start = SystemClock.elapsedRealtime()
            val reply = io(socket) {
                output.writeInt(code)
                output.writeBoolean(false)
                output.flush()
                readReply(input)
            }
            consent = reply.state
            when (reply.state) {
                WAIT -> hint("Tap Share on the other phone.")
                DENIED -> { hint("Location sharing is off."); return }
                YES -> {
                    bearing(reply.location?.takeIf { SystemClock.elapsedRealtime() - start < 2000 })
                }
                else -> error("Unexpected reply")
            }
            delay(900L)
        }
    }

    private fun bearing(there: Location?) {
        val here = freshFix()
        if (here == null || there == null) {
            emit("bearing", null)
            hint("For outdoor directions, turn on Location on both phones.")
            return
        }
        val uncertainty = here.accuracy + there.accuracy
        val separation = here.distanceTo(there)
        if (!uncertainty.isFinite() || there.accuracy <= 0 || !separation.isFinite() ||
            separation <= maxOf(5f, uncertainty * 1.5f)) {
            emit("bearing", null)
            hint("Location is too uncertain.")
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
