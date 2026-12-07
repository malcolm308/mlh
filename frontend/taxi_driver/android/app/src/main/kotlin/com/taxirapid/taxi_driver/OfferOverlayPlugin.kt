package com.taxirapid.taxi_driver

import android.content.Context
import android.os.Build
import android.provider.Settings
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/** Canal para mostrar/ocultar overlay real de ofertas sobre otras apps. */
class OfferOverlayPlugin : FlutterPlugin, MethodChannel.MethodCallHandler {
    private lateinit var channel: MethodChannel
    private lateinit var context: Context

    /// Native -> Flutter: el chofer cerro la oferta. Lo recibe el isolate que
    /// este vivo (pantalla o servicio) para rechazar la carrera en el backend.
    private val rejectListener: (String) -> Unit = { tripId ->
        try {
            channel.invokeMethod("offerRejected", tripId)
        } catch (_: Throwable) {}
    }

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        channel = MethodChannel(binding.binaryMessenger, "taxirapid/overlay")
        channel.setMethodCallHandler(this)
        OfferOverlay.addRejectListener(rejectListener)
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        OfferOverlay.removeRejectListener(rejectListener)
        channel.setMethodCallHandler(null)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "canDrawOverlays" -> {
                val ok = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                    Settings.canDrawOverlays(context)
                } else true
                result.success(ok)
            }
            "showOffer" -> {
                val tripId = call.argument<String>("tripId") ?: ""
                if (tripId.isBlank()) {
                    result.success(false)
                    return
                }
                OfferOverlay.show(
                    context = context,
                    tripId = tripId,
                    pickup = call.argument<String>("pickup") ?: "Dirección pendiente de confirmar",
                    dropoff = call.argument<String>("dropoff"),
                    fare = call.argument<String>("fare"),
                    currency = call.argument<String>("currency"),
                    expiresInSecs = call.argument<Int>("expiresInSecs") ?: 360,
                )
                result.success(true)
            }
            "hideOffer" -> {
                val tripId = call.argument<String>("tripId") ?: ""
                if (tripId.isNotBlank()) OfferOverlay.hide(tripId)
                result.success(true)
            }
            "hideAll" -> {
                OfferOverlay.hideAll()
                result.success(true)
            }
            else -> result.notImplemented()
        }
    }
}
