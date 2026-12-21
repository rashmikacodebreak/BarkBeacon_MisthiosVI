package com.example.bark_beacon

import android.Manifest.permission
import android.annotation.SuppressLint
import android.bluetooth.BluetoothManager
import android.os.Vibrator
import android.os.VibrationEffect
import android.view.Surface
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
import kotlin.math.abs
import kotlin.math.sqrt

@SuppressLint("MissingPermission")
class MainActivity : FlutterActivity(), SensorEventListener {
    private lateinit var channel: MethodChannel
    private val sensors by lazy { getSystemService(SensorManager::class.java) }
    private val rotation = FloatArray(9)
    private val orientation = FloatArray(3)
    private var navigation: PhoneNavigation? = null
    private val vibrator by lazy { getSystemService(Vibrator::class.java) }
    private var radioSession = 0
    private var compassOpen = false
    private var lastMotion = 0L
    private val calibration by lazy { getSharedPreferences("finder", MODE_PRIVATE) }
    private var resumed = false
    private var scanStop: (() -> Unit)? = null
    private var advertiseStop: (() -> Unit)? = null
    private data class Pending(val mode: String, val code: String, val outdoor: Boolean, val result: MethodChannel.Result)
    private var pending: Pending? = null

    override fun configureFlutterEngine(engine: FlutterEngine) {
        super.configureFlutterEngine(engine)
        channel = MethodChannel(engine.dartExecutor.binaryMessenger, "bark_beacon/nearby")
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "readCalibration" -> {
                    result.success(if (calibration.contains("near")) listOf(
                        calibration.getFloat("near", 0f).toDouble(),
                        calibration.getFloat("far", 0f).toDouble()
                    ) else null)
                }
                "saveCalibration" -> {
                    val near = call.argument<Double>("near")
                    val far = call.argument<Double>("far")
                    if (near == null || far == null) {
                        result.error("calibration", "Try again.", null)
                    } else {
                        calibration.edit().putFloat("near", near.toFloat())
                            .putFloat("far", far.toFloat()).apply()
                        result.success(null)
                    }
                }
                "buzz" -> {
                    if (resumed && scanStop != null && vibrator?.hasVibrator() == true) {
                        val pattern = longArrayOf(0, 350, 180, 350)
                        runCatching {
                            if (Build.VERSION.SDK_INT >= 26) {
                                vibrator?.vibrate(VibrationEffect.createWaveform(pattern, -1))
                            } else {
                                vibrator?.vibrate(pattern, -1)
                            }
                        }
                    }
                    result.success(null)
                }
                "quiet" -> {
                    runCatching { vibrator?.cancel() }
                    result.success(null)
                }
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
                        val request = Pending(call.method, code, call.argument<Boolean>("outdoor") == true, result)
                        val required = requiredPermissions(request.mode)
                        val missing = required.filterNot(::hasPermission)
                        if (missing.isEmpty()) startRadio(request)
                        else {
                            pending = request
                            // Android requires both location permissions in an upgrade request.
                            val permissions = if (permission.ACCESS_FINE_LOCATION in missing) {
                                (missing + permission.ACCESS_COARSE_LOCATION).distinct()
                            } else missing
                            requestPermissions(permissions.toTypedArray(), 8103)
                        }
                    }
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun hasPermission(name: String) =
        checkSelfPermission(name) == PackageManager.PERMISSION_GRANTED

    private fun requiredPermissions(mode: String): List<String> = buildList {
        if (Build.VERSION.SDK_INT >= 31) {
            add(permission.BLUETOOTH_CONNECT)
            add(if (mode == "find") permission.BLUETOOTH_SCAN else permission.BLUETOOTH_ADVERTISE)
        }
        add(permission.ACCESS_COARSE_LOCATION)
        add(permission.ACCESS_FINE_LOCATION)
    }

    override fun onRequestPermissionsResult(code: Int, permissions: Array<out String>, grants: IntArray) {
        super.onRequestPermissionsResult(code, permissions, grants)
        if (code != 8103) return
        val request = pending ?: return
        pending = null
        if (!compassOpen) {
            request.result.error("cancelled", "Finder closed.", null)
            return
        }
        val missing = requiredPermissions(request.mode).filterNot(::hasPermission).filter {
            request.mode == "find" || it.startsWith("android.permission.BLUETOOTH_")
        }
        if (missing.isNotEmpty()) {
            val location = missing.any {
                it == permission.ACCESS_FINE_LOCATION || it == permission.ACCESS_COARSE_LOCATION
            }
            val nearby = missing.any { it.startsWith("android.permission.BLUETOOTH_") }
            val needed = when {
                location && nearby -> "Nearby devices and precise location"
                location -> "precise location"
                else -> "Nearby devices"
            }
            request.result.error(
                "permission",
                "Enable $needed in BarkBeacon’s App info → Permissions, then try again.",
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
            check(adapter != null) { "This phone can’t use Nearby Finder." }
            check(adapter.isEnabled) { "Turn on Bluetooth and try again." }
            val nav = PhoneNavigation(this, request.code.toInt(), request.mode == "find") { event, value ->
                if (session == radioSession) channel.invokeMethod(event, value)
            }
            navigation = nav
            val canLocate = hasPermission(permission.ACCESS_FINE_LOCATION)
            if (request.mode == "find" && request.outdoor && canLocate) nav.startLocation()
            if (request.mode == "find") {
                val scanner = checkNotNull(adapter.bluetoothLeScanner) { "Bluetooth search is unavailable." }
                val callback = object : ScanCallback() {
                    override fun onScanResult(callbackType: Int, result: ScanResult) {
                        if (session == radioSession && result.scanRecord?.serviceUuids?.contains(uuid) == true) {
                            if (request.outdoor) nav.found(result.device, result.rssi)
                            else channel.invokeMethod("rssi", result.rssi)
                        }
                    }

                    override fun onScanFailed(errorCode: Int) {
                        if (session == radioSession) fail("Couldn’t search. Wait a moment and try again.")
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
                    "Use this phone to search instead."
                }
                val callback = object : AdvertiseCallback() {
                    override fun onStartFailure(errorCode: Int) {
                        if (session == radioSession) fail("Couldn’t share the signal. Try again.")
                    }
                }
                nav.openServer()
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
        navigation?.close()
        navigation = null
        runCatching { vibrator?.cancel() }
        val stopScanning = scanStop
        val stopAdvertising = advertiseStop
        scanStop = null
        advertiseStop = null
        runCatching { stopScanning?.invoke() }
        runCatching { stopAdvertising?.invoke() }
    }

    private fun startCompass(): Boolean {
        lastMotion = 0L
        sensors.getDefaultSensor(Sensor.TYPE_ACCELEROMETER)?.let {
            sensors.registerListener(this, it, SensorManager.SENSOR_DELAY_UI)
        }
        val sensor = sensors.getDefaultSensor(Sensor.TYPE_ROTATION_VECTOR)
            ?: sensors.getDefaultSensor(Sensor.TYPE_GEOMAGNETIC_ROTATION_VECTOR)
            ?: return false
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
        if (event.sensor.type == Sensor.TYPE_ACCELEROMETER) {
            // A motion gate, not a distance or step count. Ignore small hand tremors.
            val (x, y, z) = event.values
            val acceleration = abs(sqrt(x*x + y*y + z*z) - SensorManager.GRAVITY_EARTH)
            if (scanStop != null && acceleration > 1.1f && event.timestamp - lastMotion > 250_000_000L) {
                lastMotion = event.timestamp
                channel.invokeMethod("motion", null)
            }
            return
        }
        SensorManager.getRotationMatrixFromVector(rotation, event.values)
        val axes = when (windowManager.defaultDisplay.rotation) {
            Surface.ROTATION_90 -> SensorManager.AXIS_Y to SensorManager.AXIS_MINUS_X
            Surface.ROTATION_180 -> SensorManager.AXIS_MINUS_X to SensorManager.AXIS_MINUS_Y
            Surface.ROTATION_270 -> SensorManager.AXIS_MINUS_Y to SensorManager.AXIS_X
            else -> SensorManager.AXIS_X to SensorManager.AXIS_Y
        }
        SensorManager.remapCoordinateSystem(rotation, axes.first, axes.second, rotation)
        SensorManager.getOrientation(rotation, orientation)
        val degrees = (orientation[0] * 180 / PI + 360) % 360
        channel.invokeMethod("heading", listOf(degrees, rotation[8].toDouble(), rotation[7].toDouble(), event.accuracy != SensorManager.SENSOR_STATUS_UNRELIABLE))
    }

    override fun onAccuracyChanged(sensor: Sensor?, accuracy: Int) = Unit
}
