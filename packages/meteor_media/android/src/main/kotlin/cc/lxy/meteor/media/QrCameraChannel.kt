package cc.lxy.meteor.media

import android.Manifest
import android.app.Activity
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.hardware.display.DisplayManager
import android.net.Uri
import android.provider.Settings
import android.view.Surface
import androidx.camera.lifecycle.ProcessCameraProvider
import androidx.core.content.ContextCompat
import androidx.lifecycle.LifecycleOwner
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.PluginRegistry
import io.flutter.view.TextureRegistry
import java.util.concurrent.ExecutionException

/**
 * `cc.lxy.meteor/qr_camera`: the cameras of the QR scanner. Dart lists them,
 * which asks for the camera permission, opens one with a handle to the hub's
 * decoder, which the session owns from then on, and hears on the same
 * channel when the preview started or the camera failed.
 */
internal class QrCameraChannel(
    private val context: Context,
    messenger: BinaryMessenger,
    private val textures: TextureRegistry,
) : MethodChannel.MethodCallHandler, PluginRegistry.RequestPermissionsResultListener, CameraAccess.Host {
    private val channel = MethodChannel(messenger, CHANNEL).also { it.setMethodCallHandler(this) }
    private val main = ContextCompat.getMainExecutor(context)
    private val access = CameraAccess(this)
    private val sessions = mutableMapOf<Int, QrCameraSession>()

    /** Sessions waiting for CameraX to start, with the decoder each owns. */
    private val opening = mutableMapOf<Int, Long>()
    private var binding: ActivityPluginBinding? = null
    private val activity: Activity? get() = binding?.activity

    fun attach(binding: ActivityPluginBinding) {
        this.binding = binding
        binding.addRequestPermissionsResultListener(this)
    }

    fun detach() {
        binding?.removeRequestPermissionsResultListener(this)
        binding = null
        closeAll()
        access.activityGone()
    }

    fun dispose() {
        detach()
        channel.setMethodCallHandler(null)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            // A restarted Dart isolate knows nothing of the cameras its
            // predecessor left open.
            "reset" -> {
                closeAll()
                result.success(null)
            }
            "list" -> list(result)
            "hasCamera" -> result.success(hasCamera())
            "open" -> {
                val session = call.argument<Int>("session")
                val camera = call.argument<Int>("camera")
                val decoder = call.argument<Number>("decoder")?.toLong()
                if (session == null || camera == null || decoder == null) {
                    result.error("invalid_arguments", null, null)
                    return
                }
                open(session, camera, decoder, result)
            }
            "close" -> {
                val session = call.arguments as? Int
                sessions.remove(session)?.close()
                opening.remove(session)?.let(QrFrames::release)
                result.success(null)
            }
            "openSettings" -> {
                activity?.startActivity(
                    Intent(
                        Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                        Uri.fromParts("package", context.packageName, null),
                    ),
                )
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    private fun list(result: MethodChannel.Result) {
        access.ask { outcome ->
            when (outcome) {
                is CameraAccess.Outcome.Refused -> result.success(
                    mapOf("problem" to outcome.problem.wireName, "askInSettings" to outcome.askInSettings),
                )
                CameraAccess.Outcome.Granted -> withProvider { provider ->
                    if (provider == null) {
                        result.success(mapOf("problem" to QrCameraProblem.FAILED.wireName))
                        return@withProvider
                    }
                    val choices = QrCameraChoice.among(provider.availableCameraInfos.map { it.lensFacing })
                    result.success(
                        mapOf("cameras" to choices.map { mapOf("id" to it.index, "name" to it.name) }),
                    )
                }
            }
        }
    }

    private fun open(id: Int, cameraIndex: Int, decoder: Long, result: MethodChannel.Result) {
        opening[id] = decoder
        withProvider { provider ->
            if (opening.remove(id) == null) {
                result.success(null)
                return@withProvider
            }
            val owner = activity as? LifecycleOwner
            val camera = provider?.availableCameraInfos?.getOrNull(cameraIndex)
            if (provider == null || owner == null || camera == null) {
                QrFrames.release(decoder)
                result.success(null)
                failed(id, if (provider != null && owner != null) QrCameraProblem.NO_CAMERA else QrCameraProblem.FAILED)
                return@withProvider
            }
            val session = QrCameraSession(
                provider = provider,
                texture = textures.createSurfaceProducer(),
                decoder = decoder,
                displays = context.getSystemService(DisplayManager::class.java),
                displayRotation = ::displayRotation,
                main = main,
            ) { event ->
                when (event) {
                    is ScanEvent.Started -> channel.invokeMethod(
                        "started",
                        mapOf(
                            "session" to id,
                            "width" to event.orientation.width,
                            "height" to event.orientation.height,
                            "quarterTurns" to event.orientation.quarterTurns,
                            "mirrored" to event.orientation.mirrored,
                        ),
                    )
                    is ScanEvent.Failed -> failed(id, event.problem)
                }
            }
            sessions[id] = session
            result.success(session.textureId)
            session.start(owner, camera)
        }
    }

    private fun failed(session: Int, problem: QrCameraProblem) {
        channel.invokeMethod("failed", mapOf("session" to session, "problem" to problem.wireName))
    }

    /** Calls back on the main thread, with null when CameraX cannot start. */
    private fun withProvider(use: (ProcessCameraProvider?) -> Unit) {
        val starting = ProcessCameraProvider.getInstance(context)
        starting.addListener(
            {
                val provider = try {
                    starting.get()
                } catch (_: ExecutionException) {
                    null
                }
                use(provider)
            },
            main,
        )
    }

    private fun closeAll() {
        sessions.values.forEach(QrCameraSession::close)
        sessions.clear()
        opening.values.forEach(QrFrames::release)
        opening.clear()
    }

    private fun displayRotation(): Int =
        activity?.let { ContextCompat.getDisplayOrDefault(it).rotation } ?: Surface.ROTATION_0

    override fun hasCamera(): Boolean =
        context.packageManager.hasSystemFeature(PackageManager.FEATURE_CAMERA_ANY)

    override fun isGranted(): Boolean =
        ContextCompat.checkSelfPermission(context, Manifest.permission.CAMERA) ==
            PackageManager.PERMISSION_GRANTED

    override fun request(): Boolean {
        val activity = activity ?: return false
        activity.requestPermissions(arrayOf(Manifest.permission.CAMERA), PERMISSION_REQUEST)
        return true
    }

    override fun wouldAskAgain(): Boolean =
        activity?.shouldShowRequestPermissionRationale(Manifest.permission.CAMERA) ?: false

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ): Boolean {
        if (requestCode != PERMISSION_REQUEST) {
            return false
        }
        access.answered()
        return true
    }

    private companion object {
        const val CHANNEL = "cc.lxy.meteor/qr_camera"
        const val PERMISSION_REQUEST = 0x5152
    }
}
