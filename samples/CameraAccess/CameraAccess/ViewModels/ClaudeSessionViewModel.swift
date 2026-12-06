import Foundation
import SwiftUI
import AVFoundation

/// Session view model for Claude mode. Coordinates camera frames, speech
/// transcription, and Claude gateway requests. Unlike Gemini/OpenAI which use
/// native audio streaming over LiveKit, Claude mode uses local STT + HTTP text
/// chat + local TTS.
@MainActor
final class ClaudeSessionViewModel: ObservableObject {
  enum State: Equatable {
    case idle
    case listening
    case processing
    case speaking
    case error(String)
  }

  static let shared = ClaudeSessionViewModel()

  @Published private(set) var state: State = .idle
  @Published private(set) var transcript: String = ""
  @Published private(set) var claudeResponse: String = ""

  private let bridge = ClaudeBridge.shared
  private let speech = SpeechManager.shared
  private var conversationId: String?

  /// Call with the latest base64-encoded JPEG camera frame when available.
  func setCameraFrame(_ base64JPEG: String) {
    latestFrame = base64JPEG
  }

  private var latestFrame: String = ""

  /// Start a Claude session: request permissions, begin transcribing.
  func start() {
    state = .listening
    transcript = ""
    claudeResponse = ""
    conversationId = nil

    Task { [weak self] in
      do {
        try await speech.startTranscribing()
        speech.onFinalTranscript = { [weak self] text in
          guard let self else { return }
          Task { @MainActor [weak self] in
            guard let self else { return }
            self.transcript = text
            await self.sendToClaude(text: text)
          }
        }
      } catch {
        state = .error(error.localizedDescription)
      }
    }
  }

  /// Stop the session.
  func stop() {
    speech.stopTranscribing()
    speech.stopSpeaking()
    state = .idle
  }

  /// Send a transcribed utterance to Claude, then speak the response.
  private func sendToClaude(text: String) async {
    state = .processing

    let images: [String]
    if !latestFrame.isEmpty {
      images = [latestFrame]
    } else {
      images = []
    }

    let response = await bridge.send(text: text, images: images, conversationId: conversationId)

    if response.hasPrefix("Claude") || response.hasPrefix("Failed") || response.hasPrefix("Invalid") || response.hasPrefix("Could") {
      state = .error(response)
      return
    }

    claudeResponse = response
    state = .speaking
    speech.speak(response)

    // After speaking, return to listening.
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
      guard let self else { return }
      self.state = .listening
    }
  }
}
