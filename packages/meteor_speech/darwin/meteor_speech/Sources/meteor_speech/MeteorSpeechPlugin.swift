#if os(iOS)
import Flutter
#elseif os(macOS)
import FlutterMacOS
#endif
import Foundation
import Speech

/// Transcribes voice messages with the system speech recognizer, for the
/// `meteor/audio_transcription` channel.
public final class MeteorSpeechPlugin: NSObject, FlutterPlugin {
  public static func register(with registrar: FlutterPluginRegistrar) {
    #if os(iOS)
    let messenger = registrar.messenger()
    #elseif os(macOS)
    let messenger = registrar.messenger
    #endif
    let channel = FlutterMethodChannel(
      name: "meteor/audio_transcription",
      binaryMessenger: messenger
    )
    registrar.addMethodCallDelegate(MeteorSpeechPlugin(), channel: channel)
  }

  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "transcribeAudio":
      guard
        let arguments = call.arguments as? [String: Any],
        let typedData = arguments["audioBytes"] as? FlutterStandardTypedData
      else {
        result(FlutterError(
          code: "invalid_audio",
          message: "Expected audio bytes",
          details: nil
        ))
        return
      }
      let mimeType = arguments["mimeType"] as? String
      let localeIdentifier = arguments["localeIdentifier"] as? String
      transcribeAudio(
        typedData.data,
        mimeType: mimeType,
        localeIdentifier: localeIdentifier,
        result: result
      )
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func transcribeAudio(
    _ data: Data,
    mimeType: String?,
    localeIdentifier: String?,
    result: @escaping FlutterResult
  ) {
    #if os(iOS)
    guard #available(iOS 10.0, *) else {
      result(FlutterError(
        code: "unsupported_platform",
        message: "Speech recognition requires iOS 10 or later",
        details: nil
      ))
      return
    }
    #elseif os(macOS)
    guard #available(macOS 10.15, *) else {
      result(FlutterError(
        code: "unsupported_platform",
        message: "Speech recognition requires macOS 10.15 or later",
        details: nil
      ))
      return
    }
    #endif

    SFSpeechRecognizer.requestAuthorization { status in
      guard status == .authorized else {
        DispatchQueue.main.async {
          result(FlutterError(
            code: "permission_denied",
            message: "Speech recognition permission was denied",
            details: nil
          ))
        }
        return
      }

      let recognitionLocale = Locale(identifier: localeIdentifier ?? "zh-CN")
      let recognizer = SFSpeechRecognizer(locale: recognitionLocale)
      guard let recognizer, recognizer.isAvailable else {
        DispatchQueue.main.async {
          result(FlutterError(
            code: "speech_unavailable",
            message: "Speech recognition is not available right now",
            details: nil
          ))
        }
        return
      }

      let fileURL = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString)
        .appendingPathExtension(self.audioFileExtension(for: mimeType))

      do {
        try data.write(to: fileURL, options: .atomic)
      } catch {
        DispatchQueue.main.async {
          result(FlutterError(
            code: "write_failed",
            message: "Could not prepare audio for transcription",
            details: error.localizedDescription
          ))
        }
        return
      }

      let request = SFSpeechURLRecognitionRequest(url: fileURL)
      request.shouldReportPartialResults = false
      var hasReturned = false
      var recognitionTask: SFSpeechRecognitionTask?
      recognitionTask = recognizer.recognitionTask(with: request) { transcriptionResult, error in
        if hasReturned {
          return
        }

        if let transcriptionResult, transcriptionResult.isFinal {
          hasReturned = true
          recognitionTask?.cancel()
          try? FileManager.default.removeItem(at: fileURL)
          DispatchQueue.main.async {
            result(transcriptionResult.bestTranscription.formattedString)
          }
          return
        }

        if let error {
          hasReturned = true
          recognitionTask?.cancel()
          try? FileManager.default.removeItem(at: fileURL)
          DispatchQueue.main.async {
            result(FlutterError(
              code: "transcription_failed",
              message: error.localizedDescription,
              details: nil
            ))
          }
        }
      }
    }
  }

  private func audioFileExtension(for mimeType: String?) -> String {
    switch mimeType?.lowercased() {
    case "audio/mp4", "audio/x-m4a", "audio/aac":
      return "m4a"
    case "audio/wav", "audio/x-wav":
      return "wav"
    case "audio/aiff", "audio/x-aiff":
      return "aiff"
    case "audio/mpeg", "audio/mp3":
      return "mp3"
    case "audio/ogg", "audio/opus":
      return "ogg"
    default:
      return "m4a"
    }
  }
}
