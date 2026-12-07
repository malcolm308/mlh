package com.taxirapid.taxi_driver

import android.content.Context
import android.content.Intent
import android.graphics.Color
import android.graphics.PixelFormat
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.media.AudioAttributes
import android.media.MediaPlayer
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.view.Gravity
import android.view.MotionEvent
import android.view.View
import android.view.WindowManager
import android.widget.LinearLayout
import android.widget.TextView
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CopyOnWriteArrayList

/**
 * Overlay real sobre otras apps para ofertas de viaje.
 *
 * Usa TYPE_APPLICATION_OVERLAY (API 26+) con permiso SYSTEM_ALERT_WINDOW.
 * El chofer puede estar en Waze/Maps; este overlay aparece encima.
 */
object OfferOverlay {
    private val main = Handler(Looper.getMainLooper())
    private val views = ConcurrentHashMap<String, View>()
    private val timers = ConcurrentHashMap<String, Runnable>()
    private var wm: WindowManager? = null

    // Sonido propio del overlay: la notificacion del sistema ya no se usa para
    // las ofertas, asi que el timbre lo reproduce este objeto. Vive en el
    // proceso (servicio en primer plano), no depende de ningun isolate Dart.
    private var player: MediaPlayer? = null
    private var soundContext: Context? = null
    private var soundTick: Runnable? = null

    // Motores Flutter (pantalla y servicio) que quieren enterarse del rechazo.
    private val rejectListeners = CopyOnWriteArrayList<(String) -> Unit>()

    fun addRejectListener(listener: (String) -> Unit) {
        if (!rejectListeners.contains(listener)) rejectListeners.add(listener)
    }

    fun removeRejectListener(listener: (String) -> Unit) {
        rejectListeners.remove(listener)
    }

    fun show(
        context: Context,
        tripId: String,
        pickup: String,
        dropoff: String?,
        fare: String?,
        currency: String?,
        expiresInSecs: Int,
    ) {
        main.post {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M && !Settings.canDrawOverlays(context)) {
                return@post
            }
            // La UI y el servicio pueden pedir la MISMA oferta. Si ya esta en
            // pantalla no se vuelve a montar: montarla de nuevo reiniciaria el
            // timbre y se oiria el corte al principio.
            if (views.containsKey(tripId)) return@post
            // Una sola oferta visible a la vez para evitar colisiones visuales.
            val ids = views.keys().toList()
            for (id in ids) hideInternal(id)
            val windowManager = wm ?: (context.getSystemService(Context.WINDOW_SERVICE) as WindowManager).also { wm = it }
            val view = buildView(context, tripId, pickup, dropoff, fare, currency)
            val type = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY
            } else {
                @Suppress("DEPRECATION")
                WindowManager.LayoutParams.TYPE_PHONE
            }
            val params = WindowManager.LayoutParams(
                WindowManager.LayoutParams.MATCH_PARENT,
                WindowManager.LayoutParams.WRAP_CONTENT,
                type,
                WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
                    WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN or
                    WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON,
                PixelFormat.TRANSLUCENT
            ).apply {
                gravity = Gravity.TOP or Gravity.CENTER_HORIZONTAL
                y = dp(context, 24)
                x = 0
            }
            try {
                windowManager.addView(view, params)
                views[tripId] = view
                val ttl = if (expiresInSecs > 0) expiresInSecs else 360
                val r = Runnable { hide(tripId) }
                timers[tripId] = r
                main.postDelayed(r, ttl * 1000L)
                startSound(context)
            } catch (_: Throwable) {
                // Sin permiso o ventana no disponible: no tumbar el servicio.
            }
        }
    }

    fun hide(tripId: String) {
        main.post { hideInternal(tripId) }
    }

    fun hideAll() {
        main.post {
            val ids = views.keys().toList()
            for (id in ids) hideInternal(id)
        }
    }

    private fun hideInternal(tripId: String) {
        timers.remove(tripId)?.let { main.removeCallbacks(it) }
        val view = views.remove(tripId) ?: return
        try {
            (wm ?: return).removeView(view)
        } catch (_: Throwable) {}
        if (views.isEmpty()) stopSound()
    }

    // ----------------------------- SONIDO -----------------------------

    /// Arranca el timbre y lo repite cada 10 s mientras haya overlay visible.
    private fun startSound(context: Context) {
        stopSound()
        soundContext = context.applicationContext
        val tick = object : Runnable {
            override fun run() {
                playSpacebell()
                main.postDelayed(this, 10_000L)
            }
        }
        soundTick = tick
        main.post(tick)
    }

    private fun playSpacebell() {
        val ctx = soundContext ?: return
        try {
            player?.release()
        } catch (_: Throwable) {}
        try {
            val p = MediaPlayer.create(ctx, R.raw.spacebell) ?: return
            p.setAudioAttributes(
                AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_ALARM)
                    .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
                    .build()
            )
            p.setVolume(1f, 1f)
            p.setOnCompletionListener { mp ->
                try {
                    mp.release()
                } catch (_: Throwable) {}
            }
            p.start()
            player = p
        } catch (_: Throwable) {}
    }

    private fun stopSound() {
        soundTick?.let { main.removeCallbacks(it) }
        soundTick = null
        try {
            player?.stop()
        } catch (_: Throwable) {}
        try {
            player?.release()
        } catch (_: Throwable) {}
        player = null
        soundContext = null
    }

    /// Avisa a Flutter de que el chofer cerro la oferta: se rechaza la carrera.
    private fun notifyReject(tripId: String) {
        for (listener in rejectListeners) {
            try {
                listener(tripId)
            } catch (_: Throwable) {}
        }
    }

    private fun buildView(
        context: Context,
        tripId: String,
        pickup: String,
        dropoff: String?,
        fare: String?,
        currency: String?,
    ): View {
        val density = context.resources.displayMetrics.density
        fun d(v: Int) = (v * density).toInt()

        val card = LinearLayout(context).apply {
            orientation = LinearLayout.VERTICAL
            val pad = d(14)
            setPadding(pad, pad, pad, pad)
            background = GradientDrawable().apply {
                cornerRadius = d(16).toFloat()
                setColor(Color.parseColor("#F2111820"))
                setStroke(d(1), Color.parseColor("#55FFC107"))
            }
            elevation = d(8).toFloat()
        }

        val title = TextView(context).apply {
            text = "¡Nuevo Viaje!"
            setTextColor(Color.parseColor("#FFC107"))
            textSize = 18f
            typeface = Typeface.DEFAULT_BOLD
        }
        card.addView(title)

        val pickupView = TextView(context).apply {
            text = "Recogida: $pickup"
            setTextColor(Color.WHITE)
            textSize = 14f
            setPadding(0, d(8), 0, 0)
        }
        card.addView(pickupView)

        if (!dropoff.isNullOrBlank()) {
            val dropView = TextView(context).apply {
                text = "Destino: $dropoff"
                setTextColor(Color.parseColor("#DDFFFFFF"))
                textSize = 13f
                setPadding(0, d(4), 0, 0)
            }
            card.addView(dropView)
        }

        if (!fare.isNullOrBlank()) {
            val fareText = if (!currency.isNullOrBlank()) "$fare $currency" else fare
            val fareView = TextView(context).apply {
                text = "Tarifa: $fareText"
                setTextColor(Color.parseColor("#FF8BC34A"))
                textSize = 14f
                typeface = Typeface.DEFAULT_BOLD
                setPadding(0, d(4), 0, 0)
            }
            card.addView(fareView)
        }

        val actions = LinearLayout(context).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.END
            setPadding(0, d(12), 0, 0)
        }

        val closeBtn = makeButton(context, "Cerrar", "#44FFFFFF", "#FFFFFFFF") {
            hide(tripId)
            notifyReject(tripId)
        }
        val openBtn = makeButton(context, "Ver oferta", "#FFFFC107", "#FF111111") {
            hide(tripId)
            openApp(context, tripId)
        }
        actions.addView(closeBtn)
        val spacer = View(context)
        actions.addView(spacer, LinearLayout.LayoutParams(d(10), 1))
        actions.addView(openBtn)
        card.addView(actions)

        val container = LinearLayout(context).apply {
            orientation = LinearLayout.VERTICAL
            val hPad = d(12)
            setPadding(hPad, 0, hPad, 0)
            addView(card, LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT
            ))
        }
        return container
    }

    private fun makeButton(
        context: Context,
        label: String,
        bg: String,
        fg: String,
        onClick: () -> Unit,
    ): TextView {
        val density = context.resources.displayMetrics.density
        fun d(v: Int) = (v * density).toInt()
        return TextView(context).apply {
            text = label
            setTextColor(Color.parseColor(fg))
            textSize = 14f
            typeface = Typeface.DEFAULT_BOLD
            setPadding(d(14), d(10), d(14), d(10))
            background = GradientDrawable().apply {
                cornerRadius = d(10).toFloat()
                setColor(Color.parseColor(bg))
            }
            isClickable = true
            isFocusable = true
            setOnClickListener { onClick() }
        }
    }

    private fun openApp(context: Context, tripId: String) {
        try {
            val intent = context.packageManager.getLaunchIntentForPackage(context.packageName)
                ?: Intent(context, MainActivity::class.java)
            intent.addFlags(
                Intent.FLAG_ACTIVITY_NEW_TASK or
                    Intent.FLAG_ACTIVITY_SINGLE_TOP or
                    Intent.FLAG_ACTIVITY_CLEAR_TOP
            )
            intent.putExtra("overlay_trip_id", tripId)
            context.startActivity(intent)
        } catch (_: Throwable) {}
    }

    private fun dp(context: Context, v: Int): Int =
        (v * context.resources.displayMetrics.density).toInt()
}
