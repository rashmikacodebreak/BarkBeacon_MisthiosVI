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
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import java.nio.ByteBuffer
import java.util.UUID

// Keep location sharing inside the foreground session and the approved encrypted link.
@SuppressLint("MissingPermission")
internal class PhoneNavigation(
    private val activity: Activity,
    private val code: Int,
    private val emit: (String, Any?) -> Unit
) : LocationListener {
    private val handler = Handler(Looper.getMainLooper())
    private val locations = activity.getSystemService(LocationManager::class.java)
    private val serviceId = UUID.fromString("442ba620-b989-44af-8c83-9ee0dec74721")
    private val positionId = UUID.fromString("442ba621-b989-44af-8c83-9ee0dec74721")
    private var stopped = false
    private var fix: Location? = null
    private var server: BluetoothGattServer? = null
    private var approved: BluetoothDevice? = null
    private var prompt: AlertDialog? = null
    private var declined = false
    private var client: BluetoothGatt? = null
    private var position: BluetoothGattCharacteristic? = null
    private var retryAfter = 0L
    private var lastResponse = 0L
    private var reading = false
    private var lastHint: String? = null

    private fun hint(text: String) {
        if (lastHint != text) {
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
        SystemClock.elapsedRealtimeNanos() - it.elapsedRealtimeNanos in 0L..6_000_000_000L
    }

    fun openServer(): Boolean {
        return runCatching {
            val manager = activity.getSystemService(BluetoothManager::class.java) ?: return false
            val gatt = manager.openGattServer(activity, serverEvents) ?: return false
            server = gatt
            val service = BluetoothGattService(serviceId, BluetoothGattService.SERVICE_TYPE_PRIMARY)
            service.addCharacteristic(BluetoothGattCharacteristic(
                positionId, BluetoothGattCharacteristic.PROPERTY_READ,
                BluetoothGattCharacteristic.PERMISSION_READ_ENCRYPTED
            ))
            gatt.addService(service)
        }.getOrDefault(false).also {
            if (!it) hint("Only Bluetooth distance is available on this phone.")
        }
    }

    private fun askToShare(device: BluetoothDevice) {
        if (prompt != null || declined || approved != null || activity.isFinishing) return
        val name = runCatching { device.name }.getOrNull() ?: "this paired phone"
        prompt = AlertDialog.Builder(activity)
            .setTitle("Share live location with $name?")
            .setMessage("Approve only your finder phone. Sharing ends when you leave this screen or tap Stop.")
            .setPositiveButton("Share") { _, _ ->
                if (!stopped) {
                    approved = device
                    hint("Sharing location with $name while this screen is open.")
                }
            }
            .setNegativeButton("Distance only") { _, _ ->
                declined = true
                hint("Distance only. Restart to allow direction.")
            }
            .setCancelable(false)
            .create()
        prompt?.show()
    }

    private val serverEvents = object : BluetoothGattServerCallback() {
        override fun onServiceAdded(status: Int, service: BluetoothGattService) {
            if (status != BluetoothGatt.GATT_SUCCESS) handler.post {
                if (!stopped) hint("Location sharing unavailable. Bluetooth distance is active.")
            }
        }

        override fun onCharacteristicReadRequest(
            device: BluetoothDevice, id: Int, offset: Int, characteristic: BluetoothGattCharacteristic
        ) {
            handler.post {
                val gatt = server ?: return@post
                if (stopped) return@post
                runCatching {
                    if (offset != 0 || characteristic.uuid != positionId ||
                        device.bondState != BluetoothDevice.BOND_BONDED) {
                        gatt.sendResponse(device, id, BluetoothGatt.GATT_FAILURE, offset, null)
                        return@runCatching
                    }
                    askToShare(device)
                    val here = freshFix()
                    val packet = when {
                        approved != device -> if (declined) byteArrayOf(2) else byteArrayOf(0)
                        here == null -> byteArrayOf(1)
                        else -> ByteBuffer.allocate(16).putInt(code)
                            .putInt((here.latitude * 1e7).toInt())
                            .putInt((here.longitude * 1e7).toInt())
                            .putFloat(here.accuracy).array()
                    }
                    gatt.sendResponse(device, id, BluetoothGatt.GATT_SUCCESS, 0, packet)
                }
            }
        }
    }

    fun found(device: BluetoothDevice, rssi: Int) {
        if (stopped) return
        if (position == null) emit("rssi", rssi)
        if (client != null || SystemClock.elapsedRealtime() < retryAfter) return
        runCatching {
            if (device.bondState != BluetoothDevice.BOND_BONDED) {
                hint("For direction, pair the phones in Bluetooth settings, then restart both sessions.")
                return
            }
            hint("Connecting for direction…")
            client = device.connectGatt(activity, false, clientEvents, BluetoothDevice.TRANSPORT_LE)
            if (client == null) disconnect() else {
                lastResponse = SystemClock.elapsedRealtime()
                handler.postDelayed(poll, 1000)
            }
        }.onFailure { disconnect() }
    }

    private fun disconnect() {
        handler.removeCallbacks(poll)
        val old = client
        client = null
        position = null
        reading = false
        runCatching { old?.disconnect() }
        runCatching { old?.close() }
        retryAfter = SystemClock.elapsedRealtime() + 5000
        if (!stopped) {
            emit("bearing", null)
            hint("Direction link lost. Keep both phones paired and nearby.")
        }
    }

    private val poll = object : Runnable {
        override fun run() {
            val gatt = client ?: return
            if (SystemClock.elapsedRealtime() - lastResponse > 10000) {
                disconnect()
                return
            }
            if (position != null && !reading) {
                reading = runCatching { gatt.readRemoteRssi() }.getOrDefault(false)
            }
            handler.postDelayed(this, 1000)
        }
    }

    private fun dispatch(gatt: BluetoothGatt, action: () -> Unit) {
        handler.post {
            if (!stopped && client === gatt) runCatching(action).onFailure { disconnect() }
        }
    }

    private val clientEvents = object : BluetoothGattCallback() {
        override fun onConnectionStateChange(gatt: BluetoothGatt, status: Int, state: Int) {
            dispatch(gatt) {
                if (status != BluetoothGatt.GATT_SUCCESS || state == BluetoothProfile.STATE_DISCONNECTED) {
                    disconnect()
                } else if (state == BluetoothProfile.STATE_CONNECTED && !gatt.discoverServices()) {
                    disconnect()
                }
            }
        }

        override fun onServicesDiscovered(gatt: BluetoothGatt, status: Int) {
            dispatch(gatt) {
                position = gatt.getService(serviceId)?.getCharacteristic(positionId)
                if (status != BluetoothGatt.GATT_SUCCESS || position == null) disconnect()
            }
        }

        override fun onReadRemoteRssi(gatt: BluetoothGatt, rssi: Int, status: Int) {
            dispatch(gatt) {
                if (status == BluetoothGatt.GATT_SUCCESS) {
                    lastResponse = SystemClock.elapsedRealtime()
                    emit("rssi", rssi)
                }
                reading = position?.let { gatt.readCharacteristic(it) } == true
            }
        }

        @Deprecated("Older Android callback")
        override fun onCharacteristicRead(
            gatt: BluetoothGatt, characteristic: BluetoothGattCharacteristic, status: Int
        ) {
            val bytes = characteristic.value?.clone() ?: byteArrayOf()
            dispatch(gatt) { received(bytes, status) }
        }

        override fun onCharacteristicRead(
            gatt: BluetoothGatt, characteristic: BluetoothGattCharacteristic, value: ByteArray, status: Int
        ) {
            dispatch(gatt) { received(value, status) }
        }
    }

    private fun received(value: ByteArray, status: Int) {
        reading = false
        if (status != BluetoothGatt.GATT_SUCCESS || value.size != 16) {
            emit("bearing", null)
            hint(when (value.firstOrNull()?.toInt()) {
                0 -> "Tap Share on the broadcasting phone for direction."
                1 -> "Waiting for the other phone’s GPS. Try open sky."
                2 -> "Distance only. Location sharing was declined."
                else -> "Direction unavailable. Check Bluetooth pairing."
            })
            return
        }
        val data = ByteBuffer.wrap(value)
        val here = freshFix()
        if (data.int != code || here == null) {
            emit("bearing", null)
            hint("Waiting for a fresh GPS fix. Try open sky.")
            return
        }
        val there = Location("peer").apply {
            latitude = data.int / 1e7
            longitude = data.int / 1e7
            accuracy = data.float
        }
        val uncertainty = here.accuracy + there.accuracy
        val separation = here.distanceTo(there)
        if (!uncertainty.isFinite() || there.accuracy <= 0 || separation <= uncertainty) {
            emit("bearing", null)
            hint("GPS can’t separate the phones. Follow the distance and color.")
            return
        }
        val field = GeomagneticField(here.latitude.toFloat(), here.longitude.toFloat(),
            here.altitude.toFloat(), System.currentTimeMillis())
        val magneticBearing = (here.bearingTo(there) - field.declination + 360.0) % 360.0
        lastHint = null
        emit("bearing", listOf(magneticBearing, uncertainty.toDouble()))
    }

    fun close() {
        stopped = true
        handler.removeCallbacksAndMessages(null)
        prompt?.dismiss()
        approved = null
        fix = null
        runCatching { locations?.removeUpdates(this) }
        disconnect()
        runCatching { server?.close() }
        server = null
    }
}

