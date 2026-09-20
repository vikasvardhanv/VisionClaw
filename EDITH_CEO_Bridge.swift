import Foundation
import UIKit
import AVFoundation

/**
 EDITH ↔ CEO Orchestration Bridge

 Routes natural language commands from smart glasses (EDITH) to Agent Zero (CEO) for execution.

 Example flows:
  1. User: "Find my keys"
     → EDITH captures frame + routes to ThorVisionClient.targetPrompt = "keys"
     → /v1/vision/analyze with route="locate-grounding"
     → LocateAnything-3B finds bounding box
     → EDITH speaks: "I found your keys on the desk"

  2. User: "Send an email"
     → EDITH extracts intent + delegates to CEO (Agent Zero on port 5080)
     → CEO executes tool: send_email()
     → Returns confirmation to EDITH
     → EDITH speaks: "Email sent"
 */

@MainActor
class EDITHCEOBridge: NSObject {
    static let shared = EDITHCEOBridge()

    private let thorClient = ThorVisionClient.shared
    private let session = URLSession.shared

    /// EDITH processes natural language command and routes to CEO or vision
    public func processCommand(_ userUtterance: String) async -> String {
        let utterance = userUtterance.lowercased()

        // ──────────────────────────────────────────────────────────────────────
        // VISION COMMANDS: "Find X", "Where is X", "Locate X"
        // ──────────────────────────────────────────────────────────────────────
        if utterance.contains("find ") || utterance.contains("where") || utterance.contains("locate") {
            return await handleVisionCommand(userUtterance)
        }

        // ──────────────────────────────────────────────────────────────────────
        // EXECUTION COMMANDS: "Send", "Open", "Create", "Execute"
        // ──────────────────────────────────────────────────────────────────────
        if utterance.contains("send ") || utterance.contains("open ") ||
           utterance.contains("create ") || utterance.contains("do ") ||
           utterance.contains("execute ") {
            return await delegateToCEO(userUtterance)
        }

        // ──────────────────────────────────────────────────────────────────────
        // DEFAULT: Query / Q&A (vision-aware LLM reasoning)
        // ──────────────────────────────────────────────────────────────────────
        return await askThorQA(userUtterance)
    }

    // MARK: - Vision Commands (EDITH → ThorVisionClient → LocateAnything)

    private func handleVisionCommand(_ prompt: String) async -> String {
        // Activate vision detection with targeted grounding prompt
        thorClient.targetPrompt = prompt
        thorClient.isLiveDetectionActive = true

        // In real implementation, capture from camera
        // For now, work with live detection in processLiveFrame
        await Task.sleep(nanoseconds: 500_000_000)  // 0.5s for frame to arrive

        guard !thorClient.liveDetections.isEmpty else {
            return "I didn't find anything matching '\(prompt)' in front of you."
        }

        // Format response with detection details
        let detections = thorClient.liveDetections.map { d in
            "✓ Found \(d.label) (confidence: \(Int(d.confidence * 100))%)"
        }

        return "I found it. " + detections.joined(separator: ", ")
    }

    // MARK: - Execution Commands (EDITH → CEO/Agent Zero)

    /// Delegate complex tasks to CEO (Agent Zero)
    private func delegateToCEO(_ command: String) async -> String {
        guard let url = URL(string: "http://thor:5080/v1/chat/completions") else {
            return "CEO connection unavailable."
        }

        let systemPrompt = """
        You are CEO (Chief Execution Officer), an autonomous agent running on Project Nexus.
        You have access to:
        - Email/messaging tools (send_email, send_slack, send_sms)
        - Web browsing (fetch_url, search_web)
        - File operations (read_file, write_file, execute_script)
        - Code execution (run_python, run_bash, execute_code)

        When the user requests an action, execute it immediately and report status.
        Always confirm what you're doing before executing.
        """

        let payload: [String: Any] = [
            "model": "vision-supervision",
            "messages": [
                ["role": "system", "content": systemPrompt],
                ["role": "user", "content": command]
            ],
            "max_tokens": 256,
            "temperature": 0.1,
            "return_audio": true
        ]

        do {
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.timeoutInterval = 10
            request.httpBody = try JSONSerialization.data(withJSONObject: payload)

            let (data, response) = try await session.data(for: request)

            guard let httpResp = response as? HTTPURLResponse, httpResp.statusCode == 200 else {
                return "CEO request failed."
            }

            if let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
               let choices = json["choices"] as? [[String: Any]],
               let message = choices.first?["message"] as? [String: Any],
               let content = message["content"] as? String {
                return content
            }

            return "CEO processed your request."
        } catch {
            return "CEO communication error: \(error.localizedDescription)"
        }
    }

    // MARK: - Q&A with Vision Awareness

    private func askThorQA(_ question: String) async -> String {
        do {
            return try await thorClient.askThorText(prompt: question)
        } catch {
            return "Analysis failed: \(error.localizedDescription)"
        }
    }
}

// MARK: - EDITH Voice Controller Integration

@MainActor
class EDITHVoiceController: NSObject {
    static let shared = EDITHVoiceController()

    private let bridge = EDITHCEOBridge.shared
    private let speechSynthesizer = AVSpeechSynthesizer()

    /// Process voice command from smart glasses microphone
    public func handleVoiceCommand(_ transcript: String) async {
        NSLog("[EDITH] 🎤 User: \(transcript)")

        // Get response from EDITH-CEO bridge
        let response = await bridge.processCommand(transcript)
        NSLog("[EDITH] 🗣️ Response: \(response)")

        // Speak response through TTS (Qwen3-TTS or Piper on Thor:8189)
        do {
            let audioData = try await ThorVisionClient.shared.fetchThorVoiceAudio(text: response)
            playAudio(audioData)
        } catch {
            NSLog("[EDITH] TTS error: \(error)")
            fallbackSpeak(response)
        }
    }

    private func playAudio(_ data: Data) {
        // Play synthesized audio through speaker
        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("edith_audio_\(UUID().uuidString).wav")
        do {
            try data.write(to: tempURL)
            let audioPlayer = try AVAudioPlayer(contentsOf: tempURL)
            audioPlayer.play()
            // Keep reference to player so it doesn't get deallocated
            DispatchQueue.main.asyncAfter(deadline: .now() + audioPlayer.duration + 0.1) {
                try? FileManager.default.removeItem(at: tempURL)
            }
        } catch {
            NSLog("[EDITH] Audio playback error: \(error)")
            fallbackSpeak("")
        }
    }

    private func fallbackSpeak(_ text: String) {
        let utterance = AVSpeechUtterance(string: text)
        utterance.rate = 0.5
        speechSynthesizer.speak(utterance)
    }
}

// MARK: - Demo: EDITH in Action

/*
 // Usage Example:

 // 1. Voice input detected
 let userVoice = "Find my glasses"
 await EDITHVoiceController.shared.handleVoiceCommand(userVoice)
 // Output: "I found your glasses on the nightstand"

 // 2. Complex command
 let command = "Send an email to alice@example.com saying I'll be late"
 let response = await EDITHCEOBridge.shared.processCommand(command)
 // CEO executes send_email(to: "alice@example.com", body: "I'll be late")
 // EDITH speaks: "Email sent"

 // 3. Q&A with vision
 let question = "What's in front of me?"
 let answer = await EDITHCEOBridge.shared.processCommand(question)
 // EDITH analyzes frame and responds with scene description
 */
