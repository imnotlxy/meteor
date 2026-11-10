package cc.lxy.meteor.media

import android.hardware.display.DisplayManager
import android.util.Size
import androidx.camera.core.CameraInfo
import androidx.camera.core.CameraSelector
import androidx.camera.core.CameraState
import androidx.camera.core.ImageAnalysis
import androidx.camera.core.Preview
import androidx.camera.core.SurfaceRequest
import androidx.camera.core.resolutionselector.ResolutionSelector
import androidx.camera.core.resolutionselector.ResolutionStrategy
import androidx.camera.lifecycle.ProcessCameraProvider
import androidx.lifecycle.LifecycleOwner
import androidx.lifecycle.Observer
import io.flutter.view.TextureRegistry
import java.util.concurrent.Executor
import java.util.concurrent.Executors

/**
 * One open camera: CameraX draws its preview into a Flutter texture and
 * hands each frame's luma plane to the hub's decoder on a thread of its own.
 * CameraX keeps only the newest frame for that thread, and the decoder takes
 * one only when it is free, so nothing queues up behind a slow read.
 *
 * The camera is bound to the activity, so it is let go of whenever the
 * activity stops, even before Dart closes the session. Everything but the
 * analyzer runs on the main thread.
 */
internal class QrCameraSession(
    private val provider: ProcessCameraProvider,
    private val texture: TextureRegistry.SurfaceProducer,
    decoder: Long,
    private val displays: DisplayManager,
    private val displayRotation: () -> Int,
    private val main: Executor,
    emit: (ScanEvent) -> Unit,
) : DisplayManager.DisplayListener, TextureRegistry.SurfaceProducer.Callback {
    private val progress = ScanProgress(emit)
    private val analysisThread = Executors.newSingleThreadExecutor()
    private val holdings = ScanHoldings(
        decoder = decoder,
        frames = QrFrames,
        analysisThread = analysisThread,
        main = main,
        onFirstFrame = progress::frameArrived,
        releaseTexture = {
            texture.setCallback(null)
            texture.release()
        },
    )

    private val preview = Preview.Builder().setTargetRotation(displayRotation()).build()
    private val analysis = ImageAnalysis.Builder()
        .setBackpressureStrategy(ImageAnalysis.STRATEGY_KEEP_ONLY_LATEST)
        .setResolutionSelector(
            ResolutionSelector.Builder()
                .setResolutionStrategy(
                    ResolutionStrategy(
                        ANALYSIS_SIZE,
                        ResolutionStrategy.FALLBACK_RULE_CLOSEST_HIGHER_THEN_LOWER,
                    ),
                )
                .build(),
        )
        .build()

    private var cameraState: Pair<CameraInfo, Observer<CameraState>>? = null
    private var surfaceRequest: SurfaceRequest? = null
    private var isClosed = false

    val textureId: Long get() = texture.id()

    fun start(owner: LifecycleOwner, camera: CameraInfo) {
        val facesUser = camera.lensFacing == CameraSelector.LENS_FACING_FRONT
        texture.setCallback(this)
        preview.setSurfaceProvider(main) { request -> provideSurface(request, facesUser) }
        analysis.setAnalyzer(analysisThread) { image ->
            image.use {
                val plane = it.planes[0]
                val crop = it.cropRect
                holdings.frame(
                    plane.buffer,
                    LumaWindow.of(
                        capacity = plane.buffer.capacity(),
                        rowStride = plane.rowStride,
                        pixelStride = plane.pixelStride,
                        cropLeft = crop.left,
                        cropTop = crop.top,
                        cropWidth = crop.width(),
                        cropHeight = crop.height(),
                    ),
                )
            }
        }
        displays.registerDisplayListener(this, null)
        val bound = try {
            provider.bindToLifecycle(owner, camera.cameraSelector, preview, analysis)
        } catch (_: IllegalArgumentException) {
            // The camera left since it was listed, or cannot run both streams.
            progress.fail(QrCameraProblem.FAILED)
            return
        }
        val observer = Observer<CameraState> { state -> progress.cameraState(state.type, state.error?.code) }
        bound.cameraInfo.cameraState.observeForever(observer)
        cameraState = bound.cameraInfo to observer
    }

    private fun provideSurface(request: SurfaceRequest, facesUser: Boolean) {
        if (isClosed) {
            request.willNotProvideSurface()
            return
        }
        surfaceRequest = request
        val size = request.resolution
        texture.setSize(size.width, size.height)
        request.setTransformationInfoListener(main) { transformation ->
            progress.oriented(
                PreviewOrientation.of(
                    bufferWidth = size.width,
                    bufferHeight = size.height,
                    rotationDegrees = transformation.rotationDegrees,
                    displayQuarterTurns = transformation.targetRotation,
                    facesUser = facesUser,
                    // Flutter's texture applies it only on its SurfaceTexture
                    // path, which older or defective devices get, and CameraX
                    // has none to apply once it drew the buffer itself.
                    textureAppliesCameraTransform =
                        texture.handlesCropAndRotation() && transformation.hasCameraTransform(),
                ),
            )
        }
        holdings.surfaceLent()
        request.provideSurface(texture.surface, main) { holdings.surfaceReturned() }
    }

    override fun onDisplayChanged(displayId: Int) {
        preview.targetRotation = displayRotation()
    }

    override fun onDisplayAdded(displayId: Int) = Unit

    override fun onDisplayRemoved(displayId: Int) = Unit

    override fun onSurfaceAvailable() = Unit

    override fun onSurfaceCleanup() {
        // Flutter took the surface back; CameraX asks for the next one.
        surfaceRequest?.invalidate()
    }

    fun close() {
        if (isClosed) {
            return
        }
        isClosed = true
        progress.close()
        displays.unregisterDisplayListener(this)
        cameraState?.let { (camera, observer) -> camera.cameraState.removeObserver(observer) }
        cameraState = null
        analysis.clearAnalyzer()
        provider.unbind(preview, analysis)
        holdings.close()
    }

    private companion object {
        /** Enough pixels for a dense code held at arm's length. */
        val ANALYSIS_SIZE = Size(1280, 960)
    }
}
