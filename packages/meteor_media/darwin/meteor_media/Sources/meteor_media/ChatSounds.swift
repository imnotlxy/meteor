#if os(iOS)
import Flutter
#elseif os(macOS)
import FlutterMacOS
#endif
import AudioToolbox
import Foundation

/// The chat's sounds for the `cc.lxy.meteor/chat_sounds` channel, played as
/// system sounds: they keep the silent switch and the alert volume, mix with
/// what other apps play and leave alone the audio session that calls and
/// voice messages set up. System sounds play only files, so the sounds Dart
/// hands over are written to the caches first; on macOS the Flutter assets
/// live in the share extension, where the plugin's asset lookup does not
/// find them.
final class ChatSounds {
  private var sounds: [String: SystemSoundID] = [:]

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "prepare":
      prepare(call.arguments as? [String: FlutterStandardTypedData] ?? [:])
      result(nil)
    case "play":
      if let name = call.arguments as? String, let sound = sounds[name] {
        AudioServicesPlaySystemSound(sound)
      }
      result(nil)
    case "release":
      release()
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func prepare(_ soundsByName: [String: FlutterStandardTypedData]) {
    guard
      let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
    else { return }
    let directory = caches.appendingPathComponent("chat_sounds", isDirectory: true)
    for (name, bytes) in soundsByName where sounds[name] == nil {
      let file = directory.appendingPathComponent("\(name).wav")
      do {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try bytes.data.write(to: file, options: .atomic)
      } catch {
        continue
      }
      var sound: SystemSoundID = 0
      if AudioServicesCreateSystemSoundID(file as CFURL, &sound) == kAudioServicesNoError {
        sounds[name] = sound
      }
    }
  }

  private func release() {
    for sound in sounds.values {
      AudioServicesDisposeSystemSoundID(sound)
    }
    sounds = [:]
  }

  deinit {
    release()
  }
}
