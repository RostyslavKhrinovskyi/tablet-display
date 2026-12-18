package dev.tabletdisplay

import android.graphics.SurfaceTexture
import android.opengl.EGL14
import android.opengl.EGLContext
import android.opengl.EGLDisplay
import android.opengl.EGLExt
import android.opengl.EGLSurface
import android.opengl.GLES11Ext
import android.opengl.GLES20
import android.os.Handler
import android.os.HandlerThread
import android.view.Surface
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.CountDownLatch

private const val VERTEX_SHADER = """#version 300 es
in vec2 aPos;
out vec2 vUv;
void main() {
    vUv = aPos * 0.5 + 0.5;
    gl_Position = vec4(aPos, 0.0, 1.0);
}
"""

// Samples the decoder's YCbCr directly and converts it as BT.709 video range, which is what the Mac
// sends; the driver's own conversion of an external texture does not follow the stream's matrix.
private const val YUV_SAMPLER = """#version 300 es
#extension GL_EXT_YUV_target : require
precision highp float;
uniform __samplerExternal2DY2YEXT uTex;
vec3 toRgb(vec3 c) {
    float y = (c.x - 16.0 / 255.0) * (255.0 / 219.0);
    vec2 uv = (c.yz - 128.0 / 255.0) * (255.0 / 224.0);
    return vec3(y + 1.5748 * uv.y, y - 0.1873 * uv.x - 0.4681 * uv.y, y + 1.8556 * uv.x);
}
"""

private const val RGB_SAMPLER = """#version 300 es
#extension GL_OES_EGL_image_external_essl3 : require
precision highp float;
uniform samplerExternalOES uTex;
vec3 toRgb(vec3 c) { return c; }
"""

// Bicubic (Catmull-Rom) upscale in 9 bilinear taps: the two inner taps of each axis share one fetch.
private const val FRAGMENT_BODY = """
uniform vec2 uSize;
uniform vec2 uScale;
uniform vec2 uOffset;
in vec2 vUv;
out vec4 outColor;
vec3 tap(float x, float y) {
    vec2 p = clamp(vec2(x, y), vec2(0.5), uSize - 0.5);
    return texture(uTex, p / uSize * uScale + uOffset).rgb;
}
void main() {
    vec2 p = vUv * uSize;
    vec2 c = floor(p - 0.5) + 0.5;
    vec2 f = p - c;
    vec2 w0 = f * (-0.5 + f * (1.0 - 0.5 * f));
    vec2 w1 = 1.0 + f * f * (-2.5 + 1.5 * f);
    vec2 w2 = f * (0.5 + f * (2.0 - 1.5 * f));
    vec2 w3 = f * f * (-0.5 + 0.5 * f);
    vec2 w12 = w1 + w2;
    vec2 p0 = c - 1.0;
    vec2 p3 = c + 2.0;
    vec2 p12 = c + w2 / w12;
    vec3 color =
        tap(p0.x, p0.y) * w0.x * w0.y + tap(p12.x, p0.y) * w12.x * w0.y + tap(p3.x, p0.y) * w3.x * w0.y +
        tap(p0.x, p12.y) * w0.x * w12.y + tap(p12.x, p12.y) * w12.x * w12.y + tap(p3.x, p12.y) * w3.x * w12.y +
        tap(p0.x, p3.y) * w0.x * w3.y + tap(p12.x, p3.y) * w12.x * w3.y + tap(p3.x, p3.y) * w3.x * w3.y;
    outColor = vec4(toRgb(color), 1.0);
}
"""

class GlScaler(
    private val output: Surface,
    private val srcWidth: Int,
    private val srcHeight: Int,
    private val dstWidth: Int,
    private val dstHeight: Int,
) {
    lateinit var input: Surface
        private set

    private val thread = HandlerThread("scaler").apply { start() }
    private val handler = Handler(thread.looper)
    private var display: EGLDisplay = EGL14.EGL_NO_DISPLAY
    private var context: EGLContext = EGL14.EGL_NO_CONTEXT
    private var eglSurface: EGLSurface = EGL14.EGL_NO_SURFACE
    private var texture: SurfaceTexture? = null
    private var uScale = 0
    private var uOffset = 0
    private val matrix = FloatArray(16)

    init {
        val ready = CountDownLatch(1)
        var error: Exception? = null
        handler.post {
            try { setUp() } catch (e: Exception) { error = e }
            ready.countDown()
        }
        ready.await()
        error?.let { release(); throw it }
    }

    private fun setUp() {
        display = EGL14.eglGetDisplay(EGL14.EGL_DEFAULT_DISPLAY)
        val version = IntArray(2)
        check(EGL14.eglInitialize(display, version, 0, version, 1)) { "eglInitialize failed" }
        val attributes = intArrayOf(
            EGL14.EGL_RED_SIZE, 8, EGL14.EGL_GREEN_SIZE, 8, EGL14.EGL_BLUE_SIZE, 8,
            EGL14.EGL_RENDERABLE_TYPE, EGLExt.EGL_OPENGL_ES3_BIT_KHR,
            EGL14.EGL_SURFACE_TYPE, EGL14.EGL_WINDOW_BIT, EGL14.EGL_NONE)
        val configs = arrayOfNulls<android.opengl.EGLConfig>(1)
        val count = IntArray(1)
        check(EGL14.eglChooseConfig(display, attributes, 0, configs, 0, 1, count, 0) && count[0] > 0) { "no EGL config" }
        context = EGL14.eglCreateContext(display, configs[0], EGL14.EGL_NO_CONTEXT,
            intArrayOf(EGL14.EGL_CONTEXT_CLIENT_VERSION, 3, EGL14.EGL_NONE), 0)
        check(context != EGL14.EGL_NO_CONTEXT) { "eglCreateContext failed" }
        eglSurface = EGL14.eglCreateWindowSurface(display, configs[0], output, intArrayOf(EGL14.EGL_NONE), 0)
        check(eglSurface != EGL14.EGL_NO_SURFACE) { "eglCreateWindowSurface failed" }
        check(EGL14.eglMakeCurrent(display, eglSurface, eglSurface, context)) { "eglMakeCurrent failed" }
        EGL14.eglSwapInterval(display, 0)

        val program = GLES20.glCreateProgram()
        GLES20.glAttachShader(program, compile(GLES20.GL_VERTEX_SHADER, VERTEX_SHADER))
        val extensions = GLES20.glGetString(GLES20.GL_EXTENSIONS) ?: ""
        val sampler = if (extensions.contains("GL_EXT_YUV_target")) YUV_SAMPLER else RGB_SAMPLER
        GLES20.glAttachShader(program, compile(GLES20.GL_FRAGMENT_SHADER, sampler + FRAGMENT_BODY))
        GLES20.glLinkProgram(program)
        val linked = IntArray(1)
        GLES20.glGetProgramiv(program, GLES20.GL_LINK_STATUS, linked, 0)
        check(linked[0] != 0) { "shader link failed: " + GLES20.glGetProgramInfoLog(program) }
        GLES20.glUseProgram(program)
        GLES20.glUniform2f(GLES20.glGetUniformLocation(program, "uSize"), srcWidth.toFloat(), srcHeight.toFloat())
        uScale = GLES20.glGetUniformLocation(program, "uScale")
        uOffset = GLES20.glGetUniformLocation(program, "uOffset")
        val quad = ByteBuffer.allocateDirect(32).order(ByteOrder.nativeOrder()).asFloatBuffer()
            .put(floatArrayOf(-1f, -1f, 1f, -1f, -1f, 1f, 1f, 1f))
        quad.position(0)
        val aPos = GLES20.glGetAttribLocation(program, "aPos")
        GLES20.glEnableVertexAttribArray(aPos)
        GLES20.glVertexAttribPointer(aPos, 2, GLES20.GL_FLOAT, false, 0, quad)
        GLES20.glViewport(0, 0, dstWidth, dstHeight)

        val ids = IntArray(1)
        GLES20.glGenTextures(1, ids, 0)
        GLES20.glBindTexture(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, ids[0])
        GLES20.glTexParameteri(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, GLES20.GL_TEXTURE_MIN_FILTER, GLES20.GL_LINEAR)
        GLES20.glTexParameteri(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, GLES20.GL_TEXTURE_MAG_FILTER, GLES20.GL_LINEAR)
        GLES20.glTexParameteri(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, GLES20.GL_TEXTURE_WRAP_S, GLES20.GL_CLAMP_TO_EDGE)
        GLES20.glTexParameteri(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, GLES20.GL_TEXTURE_WRAP_T, GLES20.GL_CLAMP_TO_EDGE)
        val t = SurfaceTexture(ids[0])
        t.setDefaultBufferSize(srcWidth, srcHeight)
        t.setOnFrameAvailableListener({ draw() }, handler)
        texture = t
        input = Surface(t)
    }

    private fun compile(type: Int, source: String): Int {
        val shader = GLES20.glCreateShader(type)
        GLES20.glShaderSource(shader, source)
        GLES20.glCompileShader(shader)
        val ok = IntArray(1)
        GLES20.glGetShaderiv(shader, GLES20.GL_COMPILE_STATUS, ok, 0)
        check(ok[0] != 0) { "shader compile failed: " + GLES20.glGetShaderInfoLog(shader) }
        return shader
    }

    private fun draw() {
        val t = texture ?: return
        t.updateTexImage()
        t.getTransformMatrix(matrix)
        GLES20.glUniform2f(uScale, matrix[0], matrix[5])
        GLES20.glUniform2f(uOffset, matrix[12], matrix[13])
        GLES20.glDrawArrays(GLES20.GL_TRIANGLE_STRIP, 0, 4)
        EGL14.eglSwapBuffers(display, eglSurface)
    }

    fun release() {
        handler.post {
            texture?.setOnFrameAvailableListener(null)
            if (display != EGL14.EGL_NO_DISPLAY) {
                EGL14.eglMakeCurrent(display, EGL14.EGL_NO_SURFACE, EGL14.EGL_NO_SURFACE, EGL14.EGL_NO_CONTEXT)
                if (eglSurface != EGL14.EGL_NO_SURFACE) EGL14.eglDestroySurface(display, eglSurface)
                if (context != EGL14.EGL_NO_CONTEXT) EGL14.eglDestroyContext(display, context)
                EGL14.eglReleaseThread()
            }
            texture?.release()
            texture = null
            if (::input.isInitialized) input.release()
        }
        thread.quitSafely()
        thread.join(1000)
    }
}
