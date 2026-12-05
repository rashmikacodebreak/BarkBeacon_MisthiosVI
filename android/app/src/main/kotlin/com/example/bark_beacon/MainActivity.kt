package com.example.bark_beacon

import android.Manifest.permission
import android.annotation.SuppressLint
import android.bluetooth.BluetoothManager
import android.bluetooth.le.*
import android.content.pm.PackageManager
import android.hardware.Sensor
import android.hardware.SensorEvent
import android.hardware.SensorEventListener
import android.hardware.SensorManager
import android.os.Build
import android.os.ParcelUuid
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.util.UUID
import kotlin.math.PI

@SuppressLint("MissingPermission")
class MainActivity : FlutterActivity(), SensorEventListener {
    private lateinit var channel: MethodChannel
    private val sensors by lazy { getSystemService(SensorManager::class.java) }
    private val rotation = FloatArray(9)
    private val orientation = FloatArray(3)
    private var radioSession = 0
    private var compassOpen = false
    private var resumed = false
    private var scanStop: (() -> Unit)? = null
    private var advertiseStop: (() -> Unit)? = null
    private data class Pending(val mode: String, val code: String, val result: MethodChannel.Result)
    private var pending: Pending? = null

    override fun configureFlutterEngine(engine: FlutterEngine) {
        super.configureFlutterEngine(engine)
        channel = MethodChannel(engine.dartExecutor.binaryMessenger, "bark_beacon/nearby")
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "compass" -> {
                    compassOpen = true
                    result.success(startCompass())
                }
                "close" -> {
                    compassOpen = false
                    sensors.unregisterListener(this)
                    pending?.result?.error("cancelled", "Finder closed.", null)
                    pending = null
                    stopRadio()
                    result.success(null)
                }
                "stop" -> {
                    stopRadio()
                    result.success(null)
                }
                "find", "broadcast" -> {
                    val code = call.argument<String>("code")
                    if (code == null || !code.matches(Regex("[0-9]{6}"))) {
                        result.error("code", "Enter a six-digit code.", null)
                    } else if (pending != null) {
                        result.error("busy", "Finish the permission prompt first.", null)
                    } else {
                        val request = Pending(call.method, code, result)
                        val missing = requiredPermissions(request.mode).filter {
                            checkSelfPermission(it) != PackageManager.PERMISSION_GRANTED
                        }
                        if (missing.isEmpty()) startRadio(request)
                        else {
                            pending = request
                            requestPermissions(missing.toTypedArray(), 8103)
                        }
                    }
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun requiredPermissions(mode: String): List<String> = buildList {
        if (Build.VERSION.SDK_INT >= 31) {
            add(permission.BLUETOOTH_CONNECT)
            add(if (mode == "find") permission.BLUETOOTH_SCAN else permission.BLUETOOTH_ADVERTISE)
        }
        if (mode == "find") {
            add(permission.ACCESS_COARSE_LOCATION)
            add(permission.ACCESS_FINE_LOCATION)
        }
    }

    override fun onRequestPermissionsResult(code: Int, permissions: Array<out String>, grants: IntArray) {
        super.onRequestPermissionsResult(code, permissions, grants)
        if (code != 8103) return
        val request = pending ?: return
        pending = null
        if (!compassOpen || grants.isEmpty() || requiredPermissions(request.mode).any {
                checkSelfPermission(it) != PackageManager.PERMISSION_GRANTED
            }) {
            request.result.error(
                "permission",
                "Allow Nearby devices and precise location for scanning in Android settings.",
                null
            )
            return
        }
        startRadio(request)
    }

    private fun startRadio(request: Pending) {
        stopRadio()
        val session = radioSession
        val uuid = ParcelUuid(UUID.nameUUIDFromBytes("barkbeacon-nearby:${request.code}".toByteArray()))
        val adapter = getSystemService(BluetoothManager::class.java)?.adapter
        try {
            check(adapter != null) { "Bluetooth LE is unavailable on this phone." }
            check(adapter.isEnabled) { "Turn on Bluetooth and try again." }
            if (request.mode == "find") {
                val scanner = checkNotNull(adapter.bluetoothLeScanner) { "BLE scanning is unavailable." }
                val callback = object : ScanCallback() {
                    override fun onScanResult(callbackType: Int, result: ScanResult) {
                        if (session == radioSession && result.scanRecord?.serviceUuids?.contains(uuid) == true) {
                            channel.invokeMethod("rssi", result.rssi)
                        }
                    }

                    override fun onScanFailed(errorCode: Int) {
                        if (session == radioSession) fail("BLE scan failed ($errorCode). Wait a moment and retry.")
                    }
                }
                scanner.startScan(
                    listOf(ScanFilter.Builder().setServiceUuid(uuid).build()),
                    ScanSettings.Builder().setScanMode(ScanSettings.SCAN_MODE_LOW_LATENCY).build(),
                    callback
                )
                scanStop = { scanner.stopScan(callback) }
            } else {
                val advertiser = checkNotNull(adapter.bluetoothLeAdvertiser) {
                    "This phone cannot broadcast over BLE. Try it as the finder."
                }
                val callback = object : AdvertiseCallback() {
                    override fun onStartFailure(errorCode: Int) {
                        if (session == radioSession) fail("BLE broadcast failed ($errorCode).")
                    }
                }
                advertiser.startAdvertising(
                    AdvertiseSettings.Builder()
                        .setAdvertiseMode(AdvertiseSettings.ADVERTISE_MODE_LOW_LATENCY)
                        .setTxPowerLevel(AdvertiseSettings.ADVERTISE_TX_POWER_HIGH)
                        .setConnectable(false)
                        .build(),
                    AdvertiseData.Builder().addServiceUuid(uuid).build(),
                    callback
                )
                advertiseStop = { advertiser.stopAdvertising(callback) }
            }
            request.result.success(null)
        } catch (error: RuntimeException) {
            stopRadio()
            request.result.error("bluetooth", error.message ?: "Bluetooth is unavailable.", null)
        }
    }

    private fun fail(message: String) {
        stopRadio()
        channel.invokeMethod("radioStopped", message)
    }

    private fun stopRadio() {
        radioSession++
        val stopScanning = scanStop
        val stopAdvertising = advertiseStop
        scanStop = null
        advertiseStop = null
        runCatching { stopScanning?.invoke() }
        runCatching { stopAdvertising?.invoke() }
    }

    private fun startCompass(): Boolean {
        val sensor = sensors.getDefaultSensor(Sensor.TYPE_ROTATION_VECTOR) ?: return false
        return sensors.registerListener(this, sensor, SensorManager.SENSOR_DELAY_UI)
    }

    override fun onResume() {
        super.onResume()
        resumed = true
        if (compassOpen) startCompass()
    }

    override fun onPause() {
        resumed = false
        sensors.unregisterListener(this)
        if (scanStop != null || advertiseStop != null) {
            fail("Session paused. Start again to resume.")
        }
        super.onPause()
    }

    override fun onSensorChanged(event: SensorEvent) {
        if (!compassOpen || !resumed) return
        SensorManager.getRotationMatrixFromVector(rotation, event.values)
        SensorManager.getOrientation(rotation, orientation)
        val degrees = (orientation[0] * 180 / PI + 360) % 360
        channel.invokeMethod("heading", degrees)
    }

    override fun onAccuracyChanged(sensor: Sensor?, accuracy: Int) = Unit
}

