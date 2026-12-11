package com.example.piano_app

import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.hardware.usb.*
import android.os.Build
import android.os.Handler
import android.os.Looper
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import kotlin.concurrent.thread

// Lee un teclado MIDI por USB Host, pidiendo permiso al usuario
class MainActivity : FlutterActivity() {
    private val main = Handler(Looper.getMainLooper())
    private var sink: EventChannel.EventSink? = null
    private var reader: Thread? = null
    @Volatile private var running = false

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val messenger = flutterEngine.dartExecutor.binaryMessenger
        MethodChannel(messenger, "piano/usb").setMethodCallHandler { call, result ->
            if (call.method == "connect") {
                result.success(try { connect() } catch (e: Exception) { "Error: $e" })
            } else result.notImplemented()
        }
        EventChannel(messenger, "piano/usb_events").setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(args: Any?, events: EventChannel.EventSink?) { sink = events }
            override fun onCancel(args: Any?) { sink = null }
        })
    }

    private fun connect(): String {
        val manager = getSystemService(Context.USB_SERVICE) as UsbManager
        val devices = manager.deviceList.values.toList()
        if (devices.isEmpty()) return "No hay ningún dispositivo USB. Revisa el cable."

        // Primero busca una interfaz MIDI estándar; si no, cualquiera con entrada
        val all = devices.flatMap { d -> (0 until d.interfaceCount).map { d to d.getInterface(it) } }
        fun input(i: UsbInterface) = (0 until i.endpointCount).map { i.getEndpoint(it) }.firstOrNull {
            it.direction == UsbConstants.USB_DIR_IN &&
                (it.type == UsbConstants.USB_ENDPOINT_XFER_BULK || it.type == UsbConstants.USB_ENDPOINT_XFER_INT)
        }
        val found = all.firstOrNull { it.second.interfaceClass == 1 && it.second.interfaceSubclass == 3 && input(it.second) != null }
            ?: all.firstOrNull { input(it.second) != null }
            ?: return "Hay un dispositivo USB, pero sin entrada de datos."
        val (device, iface) = found
        val name = device.productName ?: device.deviceName

        if (!manager.hasPermission(device)) {
            val flags = if (Build.VERSION.SDK_INT >= 31) PendingIntent.FLAG_MUTABLE else 0
            val intent = Intent("piano.USB_PERMISSION").setPackage(packageName)
            manager.requestPermission(device, PendingIntent.getBroadcast(this, 0, intent, flags))
            return "Acepta el permiso para $name y vuelve a tocar el icono USB."
        }

        stopReading()
        val connection = manager.openDevice(device) ?: return "No se pudo abrir $name."
        if (!connection.claimInterface(iface, true)) {
            connection.close()
            return "$name está ocupado. Cierra otras apps de piano."
        }
        val endpoint = input(iface)!!
        running = true
        reader = thread {
            val buffer = ByteArray(endpoint.maxPacketSize)
            while (running) {
                val count = connection.bulkTransfer(endpoint, buffer, buffer.size, 100)
                // Paquetes USB-MIDI de 4 bytes
                var i = 0
                while (i + 3 < count) {
                    val code = buffer[i].toInt() and 0x0F
                    val note = buffer[i + 2].toInt() and 0x7F
                    val velocity = if (code == 9) buffer[i + 3].toInt() and 0x7F else 0
                    if (code == 8 || code == 9) main.post { sink?.success(listOf(note, velocity)) }
                    // Pedal de sostenido (control 64): se envía como nota -1
                    if (code == 11 && note == 64) {
                        val value = buffer[i + 3].toInt() and 0x7F
                        main.post { sink?.success(listOf(-1, value)) }
                    }
                    i += 4
                }
                if (count < 0) Thread.sleep(5)
            }
            connection.releaseInterface(iface)
            connection.close()
        }
        return "Conectado: $name (clase ${iface.interfaceClass}/${iface.interfaceSubclass}). Toca una tecla."
    }

    private fun stopReading() {
        running = false
        reader?.join(500)
        reader = null
    }

    override fun onDestroy() {
        stopReading()
        super.onDestroy()
    }
}