package cc.lxy.meteor.media

import android.content.Context
import android.media.AudioAttributes
import android.media.SoundPool
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.IOException

/**
 * The chat's sounds for the `cc.lxy.meteor/chat_sounds` channel, in a
 * [SoundPool] with a notification's attributes: the ringer's silent and
 * vibrate modes, do not disturb and the notification volume apply to them,
 * and since nothing asks for the audio focus, other apps play on. The pool
 * loads only files, so the sounds Dart hands over are written to the cache
 * first.
 */
internal class ChatSounds(private val context: Context) : MethodChannel.MethodCallHandler {
    private var pool: SoundPool? = null
    private val sounds = mutableMapOf<String, Int>()
    private val loaded = mutableSetOf<Int>()

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "prepare" -> {
                val arguments = call.arguments as? Map<*, *> ?: emptyMap<Any, Any>()
                prepare(
                    arguments.entries
                        .mapNotNull { (name, bytes) -> if (name is String && bytes is ByteArray) name to bytes else null }
                        .toMap(),
                )
                result.success(null)
            }
            "play" -> {
                play(call.arguments as? String)
                result.success(null)
            }
            "release" -> {
                release()
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    private fun prepare(soundsByName: Map<String, ByteArray>) {
        val pool = pool ?: SoundPool.Builder()
            .setMaxStreams(2)
            .setAudioAttributes(
                AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_NOTIFICATION)
                    .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
                    .build(),
            )
            .build()
            .also { created ->
                created.setOnLoadCompleteListener { _, sound, status ->
                    if (status == 0) loaded.add(sound)
                }
                pool = created
            }
        val directory = File(context.cacheDir, "chat_sounds")
        for ((name, bytes) in soundsByName) {
            if (name in sounds) continue
            try {
                directory.mkdirs()
                val file = File(directory, "$name.wav").apply { writeBytes(bytes) }
                sounds[name] = pool.load(file.path, 1)
            } catch (_: IOException) {
                // Without the file the chat is only quiet.
            }
        }
    }

    private fun play(name: String?) {
        val sound = sounds[name] ?: return
        if (sound in loaded) {
            pool?.play(sound, 1f, 1f, 1, 0, 1f)
        }
    }

    fun release() {
        pool?.release()
        pool = null
        sounds.clear()
        loaded.clear()
    }
}
