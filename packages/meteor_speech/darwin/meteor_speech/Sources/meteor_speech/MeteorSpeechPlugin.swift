#if os(iOS)
import Flutter
#elseif os(macOS)
import FlutterMacOS
#endif
import AVFoundation
import Foundation
import Speech

/// Transcribes voice messages with the system speech recognizer, for the
/// `meteor/audio_transcription` channel.
public final class MeteorSpeechPlugin: NSObject, FlutterPlugin {
  /// Apple documents about this much audio per server recognition request.
  private static let serverRecognitionLimit: TimeInterval = 60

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
      let allowServer = arguments["allowServer"] as? Bool ?? false
      transcribeAudio(
        typedData.data,
        mimeType: mimeType,
        localeIdentifier: localeIdentifier,
        allowServer: allowServer,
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
    allowServer: Bool,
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

      let supportedLocales = SFSpeechRecognizer.supportedLocales().map(\.identifier)
      guard
        let recognitionLocale = SpeechRecognitionLocale.resolve(
          localeIdentifier ?? Locale.current.identifier,
          among: supportedLocales
        )
      else {
        DispatchQueue.main.async {
          result(FlutterError(
            code: "language_unsupported",
            message: "Speech recognition does not support this language",
            details: nil
          ))
        }
        return
      }

      let recognizer = SFSpeechRecognizer(locale: Locale(identifier: recognitionLocale))

      // Apple only honors requiresOnDeviceRecognition when the recognizer
      // supports it, so without this check the audio could reach its servers.
      if let recognizer, !allowServer, !recognizer.supportsOnDeviceRecognition {
        DispatchQueue.main.async {
          result(self.onDeviceUnsupportedError())
        }
        return
      }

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

      // Whether a request went to the server cannot be observed, so with the
      // server allowed any recording past its limit may have been cut short.
      let mayExceedServerLimit = allowServer
        && (self.duration(of: fileURL) ?? 0) > Self.serverRecognitionLimit

      let request = SFSpeechURLRecognitionRequest(url: fileURL)
      request.shouldReportPartialResults = false
      request.requiresOnDeviceRecognition = !allowServer
      var transcript = SpeechTranscriptAssembler(locale: recognizer.locale)
      var hasReturned = false
      var recognitionTask: SFSpeechRecognitionTask?
      func finish(_ value: Any?) {
        hasReturned = true
        recognitionTask?.cancel()
        try? FileManager.default.removeItem(at: fileURL)
        DispatchQueue.main.async {
          result(value)
        }
      }
      recognitionTask = recognizer.recognitionTask(with: request) { transcriptionResult, error in
        if hasReturned {
          return
        }

        if let transcriptionResult {
          let transcription = transcriptionResult.bestTranscription
          transcript.add(
            transcription.formattedString,
            from: transcription.segments.first?.timestamp ?? 0,
            to: transcription.segments.last.map { $0.timestamp + $0.duration } ?? 0
          )
          if transcriptionResult.isFinal {
            finish(self.transcriptPayload(transcript.text, mayBeIncomplete: mayExceedServerLimit))
            return
          }
        }

        if let error {
          if !transcript.text.isEmpty {
            finish(self.transcriptPayload(transcript.text, mayBeIncomplete: true))
          } else {
            finish(self.outcome(of: error as NSError))
          }
        }
      }
    }
  }

  private func transcriptPayload(_ text: String, mayBeIncomplete: Bool) -> [String: Any] {
    ["text": text, "mayBeIncomplete": mayBeIncomplete]
  }

  private func onDeviceUnsupportedError() -> FlutterError {
    FlutterError(
      code: "on_device_unsupported",
      message: "This language cannot be recognized on this device",
      details: nil
    )
  }

  /// These domains and codes are not public API; each was read off a failing
  /// request. Anything unknown stays a generic failure.
  private func outcome(of error: NSError) -> Any {
    switch (error.domain, error.code) {
    case ("kAFAssistantErrorDomain", 1110):
      return transcriptPayload("", mayBeIncomplete: false)
    case ("kLSRErrorDomain", 102):
      return onDeviceUnsupportedError()
    case ("kLSRErrorDomain", 201):
      return FlutterError(
        code: "dictation_disabled",
        message: "On-device recognition needs Dictation to be turned on",
        details: nil
      )
    default:
      return FlutterError(
        code: "transcription_failed",
        message: error.localizedDescription,
        details: nil
      )
    }
  }

  private func duration(of url: URL) -> TimeInterval? {
    guard let file = try? AVAudioFile(forReading: url) else {
      return nil
    }
    return Double(file.length) / file.processingFormat.sampleRate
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
