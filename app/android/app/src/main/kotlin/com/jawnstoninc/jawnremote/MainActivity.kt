package com.jawnstoninc.jawnremote

import android.app.Activity
import android.content.Intent
import android.hardware.input.InputManager
import android.net.Uri
import android.os.Handler
import android.provider.OpenableColumns
import android.view.KeyEvent
import android.view.MotionEvent
import android.view.WindowManager
import android.webkit.MimeTypeMap
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import org.flame_engine.gamepads_android.GamepadsCompatibleActivity
import java.io.File

/**
 * Two platform channels:
 *
 *  - "jawnremote/volume" captures the hardware volume rocker while the remote is
 *    connected and forwards it to Flutter (which sends the volume keys to the PC).
 *    It also toggles keep-screen-on and physical-controller capture.
 *
 *  - "jawnremote/files" exposes the Storage Access Framework for file transfer:
 *    pickFile (ACTION_OPEN_DOCUMENT) and saveFile (ACTION_CREATE_DOCUMENT). SAF
 *    needs no storage permission, so the app stays INTERNET-only. We do this in
 *    the app's own Activity rather than pulling a file-picker plugin (that keeps
 *    the dependency set tiny and dodges plugin/Gradle-toolchain breakage).
 *
 * It also implements GamepadsCompatibleActivity: the gamepads plugin casts the
 * Activity to it on attach and registers its handlers here. We feed it input
 * only while the Gamepad screen asks for it (padCapture), so a controller's
 * keys reach the app normally everywhere else.
 */
class MainActivity : FlutterActivity(), GamepadsCompatibleActivity {
    private val channelName = "jawnremote/volume"
    private var channel: MethodChannel? = null
    private var intercept = false

    private var padCapture = false
    private var padKeyHandler: ((KeyEvent) -> Boolean)? = null
    private var padMotionHandler: ((MotionEvent) -> Boolean)? = null
    private var padDeviceListener: InputManager.InputDeviceListener? = null

    private val fileChannelName = "jawnremote/files"
    private var fileChannel: MethodChannel? = null
    private val reqPick = 9101
    private val reqSave = 9102
    private var pendingResult: MethodChannel.Result? = null
    private var pendingSavePath: String? = null
    private val maxSendBytes = 2L * 1024 * 1024 * 1024 // the PC's 2 GB cap

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, channelName)
        channel?.setMethodCallHandler { call, result ->
            when (call.method) {
                "setIntercept" -> {
                    intercept = call.arguments as? Boolean ?: false
                    result.success(null)
                }
                "setKeepScreenOn" -> {
                    val on = call.arguments as? Boolean ?: false
                    if (on) {
                        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                    } else {
                        window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                    }
                    result.success(null)
                }
                "setPadCapture" -> {
                    padCapture = call.arguments as? Boolean ?: false
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }

        fileChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, fileChannelName)
        fileChannel?.setMethodCallHandler { call, result ->
            when (call.method) {
                "cacheDir" -> result.success(cacheDir.absolutePath)
                "pickFile" -> {
                    if (pendingResult != null) {
                        result.success(null)
                        return@setMethodCallHandler
                    }
                    pendingResult = result
                    val i = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                        addCategory(Intent.CATEGORY_OPENABLE)
                        type = "*/*"
                    }
                    try {
                        startActivityForResult(i, reqPick)
                    } catch (e: Exception) {
                        pendingResult = null
                        result.success(null)
                    }
                }
                "saveFile" -> {
                    val src = call.argument<String>("src")
                    val name = call.argument<String>("name") ?: "file"
                    if (src == null) {
                        result.success(false)
                        return@setMethodCallHandler
                    }
                    if (pendingResult != null) {
                        result.success(false)
                        return@setMethodCallHandler
                    }
                    pendingResult = result
                    pendingSavePath = src
                    val i = Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
                        addCategory(Intent.CATEGORY_OPENABLE)
                        type = "application/octet-stream"
                        putExtra(Intent.EXTRA_TITLE, name)
                    }
                    try {
                        startActivityForResult(i, reqSave)
                    } catch (e: Exception) {
                        pendingResult = null
                        pendingSavePath = null
                        result.success(false)
                    }
                }
                "openFile" -> {
                    val path = call.argument<String>("path")
                    result.success(if (path != null) openFile(path) else false)
                }
                else -> result.notImplemented()
            }
        }
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode != reqPick && requestCode != reqSave) return
        val result = pendingResult
        pendingResult = null
        val savePath = pendingSavePath
        pendingSavePath = null
        if (result == null) return
        val uri: Uri? = if (resultCode == Activity.RESULT_OK) data?.data else null

        if (requestCode == reqPick) {
            if (uri == null) {
                result.success(null)
                return
            }
            // Copy the picked content into our cache on a worker thread (avoids
            // an ANR on large files), then hand Flutter a plain file path. A
            // failure comes back as {error, name} (null means canceled).
            Thread {
                val (name, size) = queryMeta(uri)
                val reply: Any? = if (size != null && size > maxSendBytes) {
                    // The PC refuses it anyway: don't spend minutes (and as
                    // much storage again) copying it first.
                    mapOf("error" to "too_big", "name" to name)
                } else {
                    val dest = File(cacheDir, "pick_${System.currentTimeMillis()}_${sanitize(name)}")
                    try {
                        contentResolver.openInputStream(uri)!!.use { input ->
                            dest.outputStream().use { out -> input.copyTo(out) }
                        }
                        mapOf("path" to dest.absolutePath, "name" to name, "size" to dest.length())
                    } catch (e: Exception) {
                        dest.delete() // no half-copied file left in the cache
                        mapOf("error" to "read", "name" to name)
                    }
                }
                runOnUiThread { result.success(reply) }
            }.start()
        } else { // reqSave
            if (uri == null || savePath == null) {
                result.success(false)
                return
            }
            // true = saved, false = canceled, null = the copy failed.
            Thread {
                val ok: Boolean? = try {
                    File(savePath).inputStream().use { input ->
                        contentResolver.openOutputStream(uri)!!.use { out -> input.copyTo(out) }
                    }
                    true
                } catch (e: Exception) {
                    null
                }
                runOnUiThread { result.success(ok) }
            }.start()
        }
    }

    /** Display name and size (null when the provider doesn't say). */
    private fun queryMeta(uri: Uri): Pair<String, Long?> {
        var name = "file"
        var size: Long? = null
        try {
            contentResolver.query(uri, null, null, null, null)?.use { c ->
                if (c.moveToFirst()) {
                    val ni = c.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                    if (ni >= 0 && !c.isNull(ni)) name = c.getString(ni) ?: "file"
                    val si = c.getColumnIndex(OpenableColumns.SIZE)
                    if (si >= 0 && !c.isNull(si)) size = c.getLong(si)
                }
            }
        } catch (e: Exception) {
        }
        return Pair(name, size)
    }

    private fun sanitize(n: String): String = n.replace(Regex("[\\\\/:*?\"<>|]"), "_")

    /** Hand a received file to another app via a FileProvider content:// URI. */
    private fun openFile(path: String): Boolean {
        return try {
            val f = File(path)
            val uri = FileProvider.getUriForFile(this, "$packageName.fileprovider", f)
            val ext = f.extension.lowercase()
            val mime = MimeTypeMap.getSingleton().getMimeTypeFromExtension(ext) ?: "*/*"
            val view = Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(uri, mime)
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            startActivity(view)
            true
        } catch (e: Exception) {
            false
        }
    }

    override fun onKeyDown(keyCode: Int, event: KeyEvent?): Boolean {
        if (intercept) {
            when (keyCode) {
                KeyEvent.KEYCODE_VOLUME_UP -> {
                    channel?.invokeMethod("volumeUp", null)
                    return true // consume — don't change the phone's own volume
                }
                KeyEvent.KEYCODE_VOLUME_DOWN -> {
                    channel?.invokeMethod("volumeDown", null)
                    return true
                }
            }
        }
        return super.onKeyDown(keyCode, event)
    }

    override fun onKeyUp(keyCode: Int, event: KeyEvent?): Boolean {
        if (intercept &&
            (keyCode == KeyEvent.KEYCODE_VOLUME_UP || keyCode == KeyEvent.KEYCODE_VOLUME_DOWN)) {
            return true // swallow the matching up-event (suppresses the volume HUD)
        }
        return super.onKeyUp(keyCode, event)
    }

    // ---- GamepadsCompatibleActivity (physical controller -> gamepads plugin) ----

    override fun registerInputDeviceListener(
        listener: InputManager.InputDeviceListener, handler: Handler?) {
        val im = getSystemService(INPUT_SERVICE) as InputManager
        padDeviceListener?.let { im.unregisterInputDeviceListener(it) }
        padDeviceListener = listener
        im.registerInputDeviceListener(listener, handler)
    }

    override fun registerKeyEventHandler(handler: (KeyEvent) -> Boolean) {
        padKeyHandler = handler
    }

    override fun registerMotionEventHandler(handler: (MotionEvent) -> Boolean) {
        padMotionHandler = handler
    }

    // While the remote is up (the rocker is captured just then too), touches
    // reach Flutter as the panel reports them instead of batched once a frame.
    // Batching resamples each frame's position, guessing ahead of the last
    // sample: when a finger stops, the guess runs a little past the stop and
    // the next real sample pulls it back, a small cursor bounce on every stop.
    override fun dispatchTouchEvent(ev: MotionEvent): Boolean {
        if (intercept) {
            val a = ev.actionMasked
            if (a == MotionEvent.ACTION_DOWN || a == MotionEvent.ACTION_MOVE) {
                window.decorView.requestUnbufferedDispatch(ev)
            }
        }
        return super.dispatchTouchEvent(ev)
    }

    // The plugin's handlers return true (consume) only for controller input, so
    // everything else, including the volume rocker (onKeyDown), falls through to
    // super as usual.
    override fun dispatchKeyEvent(event: KeyEvent): Boolean {
        if (padCapture && padKeyHandler?.invoke(event) == true) return true
        return super.dispatchKeyEvent(event)
    }

    override fun dispatchGenericMotionEvent(ev: MotionEvent): Boolean {
        if (padCapture && padMotionHandler?.invoke(ev) == true) return true
        return super.dispatchGenericMotionEvent(ev)
    }

    override fun onDestroy() {
        padDeviceListener?.let {
            (getSystemService(INPUT_SERVICE) as InputManager).unregisterInputDeviceListener(it)
        }
        padDeviceListener = null
        super.onDestroy()
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        channel?.setMethodCallHandler(null)
        channel = null
        fileChannel?.setMethodCallHandler(null)
        fileChannel = null
        super.cleanUpFlutterEngine(flutterEngine)
    }
}
