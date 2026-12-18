package dev.tabletdisplay

import android.app.Activity
import android.graphics.Bitmap
import android.graphics.Color
import android.media.MediaCodec
import android.media.MediaFormat
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.provider.Settings
import android.util.Log
import android.view.Gravity
import android.view.MotionEvent
import android.view.Surface
import android.view.SurfaceHolder
import android.view.SurfaceView
import android.view.View
import android.view.ViewConfiguration
import android.view.WindowInsets
import android.view.WindowInsetsController
import android.view.WindowManager
import android.widget.FrameLayout
import android.widget.ImageView
import android.widget.TextView
import java.io.BufferedInputStream
import java.io.DataInputStream
import java.io.IOException
import java.io.OutputStream
import java.net.InetSocketAddress
import java.net.Socket
import java.nio.ByteBuffer
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong
import kotlin.math.hypot

private const val TAG = "TabletDisplay"
private const val PORT = 27183
private const val ACK: Int = 1
private const val KEYFRAME_REQUEST: Int = 2
private const val TYPE_KEYFRAME = 1
private const val TYPE_CURSOR_POSITION = 2
private const val TYPE_CURSOR_IMAGE = 3
private const val TYPE_STREAM_SIZE = 4
private const val INPUT_TOUCH = 3
private const val INPUT_SCROLL = 4
private const val TOUCH_DOWN = 0
private const val TOUCH_MOVE = 1
private const val TOUCH_UP = 2
private const val TOUCH_HOVER = 3
private const val PRESS_DELAY_MS = 80L

private enum class Gesture { NONE, PENDING, DRAGGING, SCROLLING }

private class CursorState(val visible: Boolean, val x: Float, val y: Float)

class MainActivity : Activity(), SurfaceHolder.Callback {
    private lateinit var status: TextView
    private lateinit var root: FrameLayout
    private lateinit var cursor: ImageView
    private var worker: StreamWorker? = null
    private var refreshRate = 0f
    private var hotX = 0
    private var hotY = 0
    @Volatile private var cursorState = CursorState(false, 0f, 0f)
    private val cursorPosted = AtomicBoolean()
    private val handler = Handler(Looper.getMainLooper())
    private val pressLater = Runnable { press() }
    private var gesture = Gesture.NONE
    private var touchSlop = 0
    private var downX = 0f
    private var downY = 0f
    private var lastX = 0f
    private var lastY = 0f

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        touchSlop = ViewConfiguration.get(this).scaledTouchSlop
        if (Build.VERSION.SDK_INT >= 28) {
            window.attributes.layoutInDisplayCutoutMode =
                WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES
        }
        @Suppress("DEPRECATION")
        val display = if (Build.VERSION.SDK_INT >= 30) display else windowManager.defaultDisplay
        display?.let { d ->
            val current = d.mode
            val limit = try { Settings.System.getFloat(contentResolver, "peak_refresh_rate") } catch (_: Exception) { 0f }
            val fastest = d.supportedModes
                .filter { it.physicalWidth == current.physicalWidth && it.physicalHeight == current.physicalHeight }
                .filter { limit <= 0f || it.refreshRate <= limit + 1f }
                .maxByOrNull { it.refreshRate }
            if (fastest != null) {
                refreshRate = fastest.refreshRate
                window.attributes = window.attributes.apply { preferredDisplayModeId = fastest.modeId }
            }
        }
        val surfaceView = SurfaceView(this)
        surfaceView.holder.addCallback(this)
        status = TextView(this).apply {
            text = "Waiting for Mac…"
            setTextColor(Color.GRAY)
            textSize = 18f
        }
        cursor = ImageView(this).apply { visibility = View.GONE }
        if (Build.VERSION.SDK_INT >= 35 && refreshRate > 0) {
            try {
                View::class.java.getMethod("setRequestedFrameRate", Float::class.javaPrimitiveType).invoke(cursor, refreshRate)
            } catch (_: ReflectiveOperationException) {}
        }
        root = FrameLayout(this).apply {
            setBackgroundColor(Color.BLACK)
            addView(surfaceView, FrameLayout.LayoutParams(-1, -1))
            addView(status, FrameLayout.LayoutParams(-2, -2, Gravity.CENTER))
            // A drawing view over the whole SurfaceView keeps the window composited above the video;
            // otherwise the moved cursor falls into the SurfaceView's transparent region and is not shown.
            addView(FrameLayout(context).apply {
                setWillNotDraw(false)
                addView(cursor, FrameLayout.LayoutParams(-2, -2, Gravity.TOP or Gravity.LEFT))
            }, FrameLayout.LayoutParams(-1, -1))
        }
        setContentView(root)
        hideSystemBars()
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus) hideSystemBars()
    }

    @Suppress("DEPRECATION")
    private fun hideSystemBars() {
        if (Build.VERSION.SDK_INT >= 30) {
            window.setDecorFitsSystemWindows(false)
            window.insetsController?.apply {
                hide(WindowInsets.Type.systemBars())
                systemBarsBehavior = WindowInsetsController.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
            }
        } else {
            window.decorView.systemUiVisibility = (View.SYSTEM_UI_FLAG_IMMERSIVE_STICKY
                or View.SYSTEM_UI_FLAG_FULLSCREEN or View.SYSTEM_UI_FLAG_HIDE_NAVIGATION
                or View.SYSTEM_UI_FLAG_LAYOUT_STABLE or View.SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN
                or View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION)
        }
    }

    override fun surfaceCreated(holder: SurfaceHolder) {
        val frame = holder.surfaceFrame
        if (Build.VERSION.SDK_INT >= 30 && refreshRate > 0) {
            holder.surface.setFrameRate(refreshRate, Surface.FRAME_RATE_COMPATIBILITY_DEFAULT)
        }
        worker = StreamWorker(holder.surface, frame.width(), frame.height(), ::moveCursor, ::setCursorImage) { waiting ->
            if (waiting) moveCursor(CursorState(false, 0f, 0f))
            runOnUiThread { status.visibility = if (waiting) View.VISIBLE else View.GONE }
        }.also { it.start() }
    }

    private fun moveCursor(state: CursorState) {
        cursorState = state
        if (cursorPosted.compareAndSet(false, true)) runOnUiThread {
            cursorPosted.set(false)
            placeCursor()
        }
    }

    private fun setCursorImage(image: Bitmap, hotspotX: Int, hotspotY: Int) {
        runOnUiThread {
            hotX = hotspotX
            hotY = hotspotY
            cursor.setImageBitmap(image)
            placeCursor()
        }
    }

    private fun placeCursor() {
        val state = cursorState
        cursor.translationX = state.x * root.width - hotX
        cursor.translationY = state.y * root.height - hotY
        cursor.visibility = if (state.visible && cursor.drawable != null) View.VISIBLE else View.GONE
    }

    override fun dispatchTouchEvent(e: MotionEvent): Boolean {
        when (e.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                gesture = Gesture.PENDING
                downX = e.x
                downY = e.y
                handler.postDelayed(pressLater, PRESS_DELAY_MS)
            }
            MotionEvent.ACTION_POINTER_DOWN -> {
                handler.removeCallbacks(pressLater)
                if (gesture == Gesture.DRAGGING) sendTouch(TOUCH_UP, lastX, lastY)
                gesture = Gesture.SCROLLING
                setCentroid(e, -1)
                sendTouch(TOUCH_HOVER, lastX, lastY)
            }
            MotionEvent.ACTION_MOVE -> when (gesture) {
                Gesture.PENDING -> if (hypot(e.x - downX, e.y - downY) > touchSlop) {
                    press()
                    drag(e.x, e.y)
                }
                Gesture.DRAGGING -> drag(e.x, e.y)
                Gesture.SCROLLING -> {
                    val fromX = lastX
                    val fromY = lastY
                    setCentroid(e, -1)
                    val dx = ((lastX - fromX) / root.width * 65535).toInt().coerceIn(-32768, 32767)
                    val dy = ((lastY - fromY) / root.height * 65535).toInt().coerceIn(-32768, 32767)
                    lastX = fromX + dx * root.width / 65535f
                    lastY = fromY + dy * root.height / 65535f
                    if (dx != 0 || dy != 0) worker?.send(byteArrayOf(INPUT_SCROLL.toByte(),
                        (dx shr 8).toByte(), dx.toByte(), (dy shr 8).toByte(), dy.toByte()))
                }
                Gesture.NONE -> {}
            }
            MotionEvent.ACTION_POINTER_UP -> if (gesture == Gesture.SCROLLING) setCentroid(e, e.actionIndex)
            MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                handler.removeCallbacks(pressLater)
                if (gesture == Gesture.PENDING && e.actionMasked == MotionEvent.ACTION_UP) {
                    sendTouch(TOUCH_DOWN, downX, downY)
                    sendTouch(TOUCH_UP, downX, downY)
                } else if (gesture == Gesture.DRAGGING) {
                    sendTouch(TOUCH_UP, lastX, lastY)
                }
                gesture = Gesture.NONE
            }
        }
        return true
    }

    private fun press() {
        if (gesture != Gesture.PENDING) return
        handler.removeCallbacks(pressLater)
        gesture = Gesture.DRAGGING
        lastX = downX
        lastY = downY
        sendTouch(TOUCH_DOWN, downX, downY)
    }

    private fun drag(x: Float, y: Float) {
        lastX = x
        lastY = y
        sendTouch(TOUCH_MOVE, x, y)
    }

    private fun setCentroid(e: MotionEvent, skip: Int) {
        var x = 0f
        var y = 0f
        var n = 0
        for (i in 0 until e.pointerCount) if (i != skip) {
            x += e.getX(i)
            y += e.getY(i)
            n++
        }
        if (n > 0) {
            lastX = x / n
            lastY = y / n
        }
    }

    private fun sendTouch(phase: Int, x: Float, y: Float) {
        if (root.width == 0 || root.height == 0) return
        val ux = (x / root.width * 65535).toInt().coerceIn(0, 65535)
        val uy = (y / root.height * 65535).toInt().coerceIn(0, 65535)
        worker?.send(byteArrayOf(INPUT_TOUCH.toByte(), phase.toByte(),
            (ux shr 8).toByte(), ux.toByte(), (uy shr 8).toByte(), uy.toByte()))
    }

    override fun surfaceChanged(holder: SurfaceHolder, format: Int, width: Int, height: Int) {}

    override fun surfaceDestroyed(holder: SurfaceHolder) {
        worker?.shutdown()
        worker = null
    }
}

private class StreamWorker(
    private val surface: Surface,
    private val width: Int,
    private val height: Int,
    private val onCursor: (CursorState) -> Unit,
    private val onCursorImage: (Bitmap, Int, Int) -> Unit,
    private val onWaiting: (Boolean) -> Unit,
) : Thread("stream") {
    @Volatile private var running = true
    @Volatile private var socket: Socket? = null
    private val received = AtomicInteger()
    private val rendered = AtomicInteger()
    private val dropped = AtomicInteger()
    private val resets = AtomicInteger()
    private val decodeUsSum = AtomicLong()
    private val inputs = LinkedBlockingQueue<ByteArray>()
    @Volatile private var output: OutputStream? = null

    fun send(message: ByteArray) {
        if (output != null) inputs.offer(message)
    }

    fun shutdown() {
        running = false
        try { socket?.close() } catch (_: IOException) {}
        interrupt()
        join(2000)
    }

    override fun run() {
        var lastStats = SystemClock.elapsedRealtime()
        val stats = Thread {
            try {
                while (running) {
                    sleep(5000)
                    val now = SystemClock.elapsedRealtime()
                    val secs = (now - lastStats) / 1000.0
                    lastStats = now
                    val frames = rendered.getAndSet(0)
                    val decodeMs = if (frames > 0) decodeUsSum.getAndSet(0) / 1000.0 / frames else 0.0
                    Log.i(TAG, "recv %.1f fps | rendered %.1f fps | dropped %d | decoder resets %d | decode %.1f ms".format(
                        received.getAndSet(0) / secs, frames / secs,
                        dropped.getAndSet(0), resets.getAndSet(0), decodeMs))
                }
            } catch (_: InterruptedException) {}
        }.apply { isDaemon = true; start() }
        val sender = Thread {
            try {
                while (running) {
                    val message = inputs.take()
                    val out = output ?: continue
                    try { synchronized(out) { out.write(message) } } catch (_: IOException) {}
                }
            } catch (_: InterruptedException) {}
        }.apply { isDaemon = true; start() }

        while (running) {
            onWaiting(true)
            try {
                Socket().use { s ->
                    socket = s
                    s.tcpNoDelay = true
                    s.connect(InetSocketAddress("127.0.0.1", PORT), 1000)
                    session(s)
                }
            } catch (_: IOException) {
            } catch (e: Exception) {
                Log.w(TAG, "session ended: $e")
            }
            if (running) try { sleep(250) } catch (_: InterruptedException) {}
        }
        stats.interrupt()
        sender.interrupt()
    }

    private fun session(s: Socket) {
        val input = DataInputStream(BufferedInputStream(s.getInputStream(), 1 shl 16))
        val out = s.getOutputStream()
        var buf = ByteArray(1 shl 20)
        var decoder: Decoder? = null
        var waitKey = true
        var frames = 0L
        var streamWidth = 0
        var streamHeight = 0
        fun u16(at: Int) = (buf[at].toInt() and 255 shl 8) or (buf[at + 1].toInt() and 255)
        out.write(KEYFRAME_REQUEST)
        inputs.clear()
        output = out
        try {
            while (running) {
                val len = input.readInt()
                val type = input.readUnsignedByte()
                if (len <= 0 || len > 32 shl 20) throw IOException("bad frame length $len")
                if (len > buf.size) buf = ByteArray(len)
                input.readFully(buf, 0, len)
                when (type) {
                    TYPE_CURSOR_POSITION -> {
                        if (len >= 5) onCursor(CursorState(buf[0].toInt() != 0, u16(1) / 65535f, u16(3) / 65535f))
                        continue
                    }
                    TYPE_CURSOR_IMAGE -> {
                        if (len >= 8) {
                            val w = u16(0)
                            val h = u16(2)
                            if (w > 0 && h > 0 && len == 8 + w * h * 4) {
                                val image = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888)
                                image.copyPixelsFromBuffer(ByteBuffer.wrap(buf, 8, w * h * 4))
                                onCursorImage(image, u16(4), u16(6))
                            }
                        }
                        continue
                    }
                    TYPE_STREAM_SIZE -> {
                        if (len >= 4 && (u16(0) != streamWidth || u16(2) != streamHeight)) {
                            streamWidth = u16(0)
                            streamHeight = u16(2)
                            decoder?.release()
                            decoder = null
                            waitKey = true
                            Log.i(TAG, "stream ${streamWidth}x$streamHeight on a ${width}x$height screen")
                        }
                        continue
                    }
                }
                val key = type == TYPE_KEYFRAME
                received.incrementAndGet()
                if (frames++ == 0L) Log.i(TAG, "connected")
                if (streamWidth == 0 || (waitKey && !key)) {
                    dropped.incrementAndGet()
                    ack(out, false)
                    continue
                }
                waitKey = false
                val scaler = if (decoder != null || (streamWidth == width && streamHeight == height)) null
                             else GlScaler(surface, streamWidth, streamHeight, width, height)
                val d = decoder ?: Decoder(scaler?.input ?: surface, streamWidth, streamHeight, scaler) { decodeUs ->
                    rendered.incrementAndGet()
                    decodeUsSum.addAndGet(decodeUs)
                    onWaiting(false)
                }.also { decoder = it }
                if (!d.feed(buf, len)) {
                    Log.w(TAG, "decoder failed, resetting")
                    d.release()
                    decoder = null
                    waitKey = true
                    resets.incrementAndGet()
                    ack(out, true)
                } else {
                    ack(out, false)
                }
            }
        } finally {
            output = null
            decoder?.release()
            if (frames > 0) Log.i(TAG, "disconnected")
        }
    }

    private fun ack(out: OutputStream, requestKeyframe: Boolean) {
        synchronized(out) {
            if (requestKeyframe) out.write(byteArrayOf(ACK.toByte(), KEYFRAME_REQUEST.toByte())) else out.write(ACK)
        }
    }
}

private class Decoder(
    surface: Surface,
    width: Int,
    height: Int,
    private val scaler: GlScaler?,
    private val onRendered: (Long) -> Unit,
) {
    private val codec = MediaCodec.createDecoderByType(MediaFormat.MIMETYPE_VIDEO_AVC)
    @Volatile private var alive = true
    @Volatile private var failed = false
    private val output: Thread

    init {
        val format = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, width, height).apply {
            if (Build.VERSION.SDK_INT >= 30) setInteger(MediaFormat.KEY_LOW_LATENCY, 1)
            setInteger(MediaFormat.KEY_PRIORITY, 0)
            setInteger(MediaFormat.KEY_OPERATING_RATE, Short.MAX_VALUE.toInt())
            setInteger("vendor.qti-ext-dec-low-latency.enable", 1)
            setInteger("vendor.qti-ext-dec-picture-order.enable", 1)
            setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, width * height)
            setInteger(MediaFormat.KEY_COLOR_STANDARD, MediaFormat.COLOR_STANDARD_BT709)
            setInteger(MediaFormat.KEY_COLOR_RANGE, MediaFormat.COLOR_RANGE_LIMITED)
            setInteger(MediaFormat.KEY_COLOR_TRANSFER, MediaFormat.COLOR_TRANSFER_SDR_VIDEO)
        }
        codec.configure(format, surface, null, 0)
        codec.start()
        output = Thread({ drain() }, "decoder-output").apply { start() }
    }

    private fun drain() {
        val info = MediaCodec.BufferInfo()
        try {
            while (alive) {
                val index = codec.dequeueOutputBuffer(info, 20_000)
                if (index >= 0) {
                    val decodeUs = System.nanoTime() / 1000 - info.presentationTimeUs
                    codec.releaseOutputBuffer(index, true)
                    onRendered(decodeUs)
                }
            }
        } catch (e: IllegalStateException) {
            if (alive) { Log.w(TAG, "decoder output error: $e"); failed = true }
        }
    }

    fun feed(data: ByteArray, len: Int): Boolean {
        val deadline = SystemClock.elapsedRealtime() + 1000
        try {
            while (!failed) {
                val index = codec.dequeueInputBuffer(50_000)
                if (index >= 0) {
                    val buffer = codec.getInputBuffer(index) ?: return false
                    buffer.clear()
                    if (buffer.capacity() < len) return false
                    buffer.put(data, 0, len)
                    codec.queueInputBuffer(index, 0, len, System.nanoTime() / 1000, 0)
                    return true
                }
                if (SystemClock.elapsedRealtime() > deadline) return false
            }
        } catch (e: IllegalStateException) {
            Log.w(TAG, "decoder input error: $e")
        }
        return false
    }

    fun release() {
        alive = false
        output.join(500)
        try { codec.stop() } catch (_: Exception) {}
        try { codec.release() } catch (_: Exception) {}
        scaler?.release()
    }
}
