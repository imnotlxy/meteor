package cc.lxy.meteor.media

import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodChannel

/**
 * Registers the `cc.lxy.meteor/video_metadata`, `cc.lxy.meteor/image_saver`
 * and `cc.lxy.meteor/qr_camera` channels. The camera for photos is
 * image_picker's on Android, so there is no `cc.lxy.meteor/camera`.
 */
class MeteorMediaPlugin : FlutterPlugin, ActivityAware {
    private var videoMetadataChannel: MethodChannel? = null
    private var videoMetadataReader: VideoMetadataReader? = null
    private var imageSaverChannel: MethodChannel? = null
    private var qrCameraChannel: QrCameraChannel? = null

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        val reader = VideoMetadataReader()
        videoMetadataReader = reader
        videoMetadataChannel = MethodChannel(binding.binaryMessenger, "cc.lxy.meteor/video_metadata").also {
            it.setMethodCallHandler(reader)
        }
        imageSaverChannel = MethodChannel(binding.binaryMessenger, "cc.lxy.meteor/image_saver").also {
            it.setMethodCallHandler(ImageSaver(binding.applicationContext.contentResolver))
        }
        qrCameraChannel = QrCameraChannel(
            binding.applicationContext,
            binding.binaryMessenger,
            binding.textureRegistry,
        )
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        videoMetadataChannel?.setMethodCallHandler(null)
        videoMetadataChannel = null
        videoMetadataReader?.close()
        videoMetadataReader = null
        imageSaverChannel?.setMethodCallHandler(null)
        imageSaverChannel = null
        qrCameraChannel?.dispose()
        qrCameraChannel = null
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        qrCameraChannel?.attach(binding)
    }

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) {
        qrCameraChannel?.attach(binding)
    }

    override fun onDetachedFromActivityForConfigChanges() {
        qrCameraChannel?.detach()
    }

    override fun onDetachedFromActivity() {
        qrCameraChannel?.detach()
    }
}
