//
// EDITHAvatarFaceView.swift
// VisionClaw - E.D.I.T.H. Real Lifelike Human Coworker Video Call Avatar
//
// Photorealistic human coworker joining your 1:1 meeting:
// - High-definition real human webcam video feed (Zoom / Google Meet participant)
// - Real-time audio-reactive lip-sync & speech animation synced to speech amplitude
// - Natural breathing, micro-nodding, and active speaker border highlight
// - Professional meeting video telemetry (1080p HD, active audio waveform, participant badge)
//

import SwiftUI
import UIKit

public struct EDITHAvatarFaceView: View {
  @ObservedObject var edith = EDITHVoiceAssistant.shared
  public var size: CGFloat = 140
  public var showAura: Bool = true
  public var isFullScreenTile: Bool = false

  // Lifelike Micro-Breathing, Blinks & Head Tilt (Tavus Griffin Human Presence)
  @State private var breathingOffset: CGFloat = 0.0
  @State private var headTilt: Double = 0.0
  @State private var isBlinking: Bool = false

  public init(size: CGFloat = 140, showAura: Bool = true, isFullScreenTile: Bool = false) {
    self.size = size
    self.showAura = showAura
    self.isFullScreenTile = isFullScreenTile
  }

  private var stateColor: Color {
    guard edith.isVoiceActive else {
      return Color.gray.opacity(0.6)
    }

    switch edith.state {
    case .idle:
      return Color(red: 0.0, green: 0.88, blue: 1.0) // E.D.I.T.H. Cyan
    case .listening:
      return Color(red: 0.2, green: 0.95, blue: 0.5) // Attentive Green
    case .thinking:
      return Color(red: 1.0, green: 0.72, blue: 0.1) // Amber Gold
    case .speaking:
      return Color(red: 0.2, green: 0.7, blue: 1.0) // Electric Blue
    }
  }

  // Load high-resolution realistic human coworker frames with multi-tier fallback
  private var neutralImage: UIImage? {
    loadImage(named: "edithCoworkerNeutral", file: "edith_neutral.jpg")
  }

  private var speakingImage: UIImage? {
    loadImage(named: "edithCoworkerSpeaking", file: "edith_speaking.jpg")
  }

  private func loadImage(named: String, file: String) -> UIImage? {
    if let img = UIImage(named: named) {
      return img
    }
    if let bundlePath = Bundle.main.path(forResource: file.replacingOccurrences(of: ".jpg", with: ""), ofType: "jpg"),
       let img = UIImage(contentsOfFile: bundlePath) {
      return img
    }
    let devPath = "/Users/vikashvardhan/Downloads/VisionClaw-main/samples/CameraAccess/CameraAccess/\(file)"
    if FileManager.default.fileExists(atPath: devPath),
       let img = UIImage(contentsOfFile: devPath) {
      return img
    }
    return nil
  }

  public var body: some View {
    ZStack {
      // 1. Photorealistic Video Call Container (Griffin-Style Living Coworker Stream)
      ZStack {
        // Base Neutral Listening Pose (Eyes and Background stay rock-solid sharp)
        if let neutral = neutralImage {
          Image(uiImage: neutral)
            .resizable()
            .aspectRatio(contentMode: .fill)
        } else {
          Rectangle()
            .fill(Color(red: 0.1, green: 0.12, blue: 0.16))
        }

        // Speaking Lip & Jaw Articulation Layer (Masked to mouth region to prevent double-exposure ghosting)
        if let speaking = speakingImage {
          Image(uiImage: speaking)
            .resizable()
            .aspectRatio(contentMode: .fill)
            .mask(
              GeometryReader { geo in
                RadialGradient(
                  gradient: Gradient(colors: [Color.black, Color.black.opacity(0.85), Color.clear]),
                  center: UnitPoint(x: 0.5, y: 0.67),
                  startRadius: geo.size.width * 0.08,
                  endRadius: geo.size.width * 0.32
                )
              }
            )
            .opacity(speechOpacity)
            .offset(y: edith.state == .speaking ? CGFloat(edith.audioLevel * 3.0) : 0)
            .animation(.interactiveSpring(response: 0.10, dampingFraction: 0.70), value: edith.audioLevel)
        }

        // Natural Human Eye Blink Layer
        if isBlinking {
          GeometryReader { geo in
            Capsule()
              .fill(Color(red: 0.16, green: 0.12, blue: 0.10).opacity(0.75))
              .frame(width: geo.size.width * 0.38, height: 3.5)
              .position(x: geo.size.width * 0.5, y: geo.size.height * 0.38)
          }
          .transition(.opacity)
        }

        // Subtle gradient vignette to blend into video call card
        LinearGradient(
          gradient: Gradient(colors: [
            Color.black.opacity(0.35),
            Color.clear,
            Color.black.opacity(0.7)
          ]),
          startPoint: .top,
          endPoint: .bottom
        )

        // 2. Active Meeting Telemetry Overlays
        VStack {
          // Top Bar inside Coworker Video Call
          HStack {
            HStack(spacing: 4) {
              Circle()
                .fill(edith.state == .speaking ? Color.green : (edith.state == .thinking ? Color.orange : Color.white.opacity(0.8)))
                .frame(width: 6, height: 6)
              Text(videoBadgeText)
                .font(.system(size: 9, weight: .bold, design: .monospaced))
                .foregroundColor(.white)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(Color.black.opacity(0.6))
            .cornerRadius(6)

            Spacer()

            // HD 60fps Call Quality Tag
            HStack(spacing: 3) {
              Image(systemName: "video.fill")
                .font(.system(size: 8))
              Text("1080p HD")
                .font(.system(size: 8, weight: .bold, design: .monospaced))
            }
            .foregroundColor(.white.opacity(0.85))
            .padding(.horizontal, 5)
            .padding(.vertical, 2.5)
            .background(Color.black.opacity(0.55))
            .cornerRadius(4)
          }
          .padding(.horizontal, 10)
          .padding(.top, 8)

          Spacer()

          // Bottom Bar inside Coworker Video Call
          HStack(alignment: .bottom) {
            // Coworker Name & Role
            VStack(alignment: .leading, spacing: 2) {
              HStack(spacing: 5) {
                Text("Edith L.")
                  .font(.system(size: 12, weight: .bold))
                  .foregroundColor(.white)

                Text("STAFF COWORKER")
                  .font(.system(size: 8, weight: .black, design: .monospaced))
                  .foregroundColor(stateColor)
                  .padding(.horizontal, 4)
                  .padding(.vertical, 1.5)
                  .background(Color.black.opacity(0.6))
                  .cornerRadius(3)
              }

              Text(edith.coworkerStatus)
                .font(.system(size: 9, weight: .medium))
                .foregroundColor(.white.opacity(0.8))
                .lineLimit(1)
            }

            Spacer()

            // Real-Time Audio Soundwave Equalizer (Dancing to her voice)
            if edith.state == .speaking {
              HStack(spacing: 2) {
                ForEach(0..<4) { idx in
                  Capsule()
                    .fill(Color(red: 0.2, green: 0.95, blue: 0.5))
                    .frame(
                      width: 2.5,
                      height: max(3.0, CGFloat.random(in: 4.0...14.0) * CGFloat(edith.audioLevel * 1.6))
                    )
                    .animation(.easeInOut(duration: 0.08), value: edith.audioLevel)
                }
              }
              .padding(.horizontal, 6)
              .padding(.vertical, 4)
              .background(Color.black.opacity(0.65))
              .cornerRadius(6)
            }
          }
          .padding(.horizontal, 10)
          .padding(.bottom, 8)
        }
      }
      .scaleEffect(edith.state == .speaking ? (1.0 + CGFloat(edith.audioLevel) * 0.02) : 1.0)
      .offset(y: breathingOffset)
      .rotationEffect(.degrees(headTilt))
      .overlay(
        // Google Meet / Zoom active speaker border highlight
        RoundedRectangle(cornerRadius: 14)
          .stroke(
            edith.state == .speaking ? Color(red: 0.2, green: 0.95, blue: 0.5) : stateColor.opacity(0.4),
            lineWidth: edith.state == .speaking ? 2.5 : 1.0
          )
      )
      .cornerRadius(14)
      .shadow(color: stateColor.opacity(edith.isVoiceActive ? 0.35 : 0.05), radius: 10)
    }
    .onAppear {
      startBreathingCycle()
    }
  }

  // Speaking frame articulation: dynamically driven by audio level & speech dynamics
  private var speechOpacity: Double {
    if edith.state == .speaking {
      let amp = Double(edith.audioLevel)
      let normalized = (amp - 0.10) / 0.50
      return min(1.0, max(0.0, normalized))
    } else if edith.state == .thinking {
      return 0.12 // Subtly parted lips during reasoning
    }
    return 0.0
  }

  private var videoBadgeText: String {
    switch edith.state {
    case .idle:
      return "MIC MUTED"
    case .listening:
      return "LISTENING TO YOU"
    case .thinking:
      return "WORKING..."
    case .speaking:
      return "SPEAKING"
    }
  }

  // Realistic gentle breathing, presence sways & natural eye blinks (Griffin Human Model)
  private func startBreathingCycle() {
    withAnimation(Animation.easeInOut(duration: 3.2).repeatForever(autoreverses: true)) {
      breathingOffset = -2.5
    }

    // Natural human eye blinking every ~3.6 seconds (like Tavus Griffin)
    Timer.scheduledTimer(withTimeInterval: 3.6, repeats: true) { _ in
      Task { @MainActor in
        withAnimation(.easeIn(duration: 0.09)) {
          isBlinking = true
        }
        try? await Task.sleep(nanoseconds: 120_000_000)
        withAnimation(.easeOut(duration: 0.12)) {
          isBlinking = false
        }
      }
    }

    // Occasional natural head tilts & conversational presence nods
    Timer.scheduledTimer(withTimeInterval: 4.2, repeats: true) { _ in
      Task { @MainActor in
        if edith.state == .speaking {
          withAnimation(.easeInOut(duration: 0.6)) {
            headTilt = Double.random(in: -1.5...1.5)
          }
        } else if edith.state == .thinking {
          withAnimation(.easeInOut(duration: 0.9)) {
            headTilt = 2.0 // Thoughtful coworker tilt
          }
        } else {
          withAnimation(.easeInOut(duration: 1.2)) {
            headTilt = 0.0
          }
        }
      }
    }
  }
}
