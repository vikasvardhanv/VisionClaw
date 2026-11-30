//
// EDITHVoiceHUDView.swift
// VisionClaw - E.D.I.T.H. Coworker Avatar & Arc Reactor Voice Interface
//
// Dual-mode conversational UI:
// 1. COWORKER MEETING TILE: Live animated avatar face, real-time presence,
//    speech-to-speech lip-sync, and autonomous task execution board.
// 2. ARC REACTOR HUD: Futuristic biometric audio-reactive core.
//

import SwiftUI

public struct EDITHVoiceHUDView: View {
  @ObservedObject var edith = EDITHVoiceAssistant.shared
  @State private var isSpinning: Bool = false

  public enum HUDMode: String, CaseIterable {
    case coworker = "COWORKER MEETING"
    case arcReactor = "ARC REACTOR"
  }

  @State private var activeMode: HUDMode = .coworker

  public init() {}

  private var stateColor: Color {
    guard edith.isVoiceActive else {
      return Color.gray.opacity(0.7)
    }

    switch edith.state {
    case .idle:
      return Color(red: 0.0, green: 0.88, blue: 1.0) // EDITH Cyan
    case .listening:
      return Color(red: 0.2, green: 0.95, blue: 0.5) // Attentive Green
    case .thinking:
      return Color(red: 1.0, green: 0.72, blue: 0.1) // Amber Gold
    case .speaking:
      return Color(red: 0.0, green: 0.75, blue: 1.0) // Electric Blue
    }
  }

  public var body: some View {
    VStack(spacing: 8) {
      // Mode Switcher Header
      HStack {
        ForEach(HUDMode.allCases, id: \.self) { mode in
          Button {
            withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
              activeMode = mode
            }
          } label: {
            HStack(spacing: 4) {
              Image(systemName: mode == .coworker ? "person.crop.rectangle.fill" : "circle.hexagongrid.fill")
                .font(.system(size: 9))
              Text(mode.rawValue)
                .font(.system(size: 9, weight: .bold, design: .monospaced))
            }
            .foregroundColor(activeMode == mode ? .black : .white.opacity(0.65))
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(activeMode == mode ? stateColor : Color.white.opacity(0.08))
            .cornerRadius(8)
          }
        }

        Spacer()

        if activeMode == .coworker {
          HStack(spacing: 4) {
            Circle()
              .fill(stateColor)
              .frame(width: 6, height: 6)
            Text(edith.state.rawValue.uppercased())
              .font(.system(size: 9, weight: .bold, design: .monospaced))
              .foregroundColor(stateColor)
          }
        }
      }
      .padding(.horizontal, 6)

      // Active Experience
      if activeMode == .coworker {
        EDITHCoworkerMeetingView()
      } else {
        arcReactorHUDView
      }
    }
  }

  // MARK: - Arc Reactor HUD View
  private var arcReactorHUDView: some View {
    VStack(spacing: 12) {
      // Header: Arc Reactor Orb & Status
      HStack(spacing: 14) {
        // Glowing Arc Reactor Core
        ZStack {
          // Outer audio-reactive glow
          Circle()
            .fill(stateColor.opacity(edith.isVoiceActive ? (0.15 + Double(edith.audioLevel) * 0.4) : 0.05))
            .frame(
              width: edith.isVoiceActive ? (54 + CGFloat(edith.audioLevel) * 16) : 50,
              height: edith.isVoiceActive ? (54 + CGFloat(edith.audioLevel) * 16) : 50
            )
            .animation(.easeOut(duration: 0.1), value: edith.audioLevel)

          // Spinning technological outer ring
          Circle()
            .stroke(
              stateColor.opacity(edith.isVoiceActive ? 0.6 : 0.2),
              style: StrokeStyle(lineWidth: 1.5, dash: [4, 4])
            )
            .frame(width: 44, height: 44)
            .rotationEffect(.degrees(isSpinning ? 360 : 0))
            .animation(
              Animation.linear(duration: edith.state == .thinking ? 2.0 : 8.0).repeatForever(autoreverses: false),
              value: isSpinning
            )

          // Inner glow core
          Circle()
            .fill(
              RadialGradient(
                gradient: Gradient(colors: [stateColor, stateColor.opacity(0.3)]),
                center: .center,
                startRadius: 2,
                endRadius: 18
              )
            )
            .frame(width: 28, height: 28)

          // Center Icon
          Image(systemName: edith.isVoiceActive ? (edith.state == .speaking ? "speaker.wave.3.fill" : (edith.state == .thinking ? "sparkles" : "mic.fill")) : "mic.slash.fill")
            .font(.system(size: 13, weight: .bold))
            .foregroundColor(edith.isVoiceActive ? .black : .white.opacity(0.7))
        }
        .frame(width: 56, height: 56)
        .onAppear {
          isSpinning = true
        }

        // Title, Status & Prompt Hint
        VStack(alignment: .leading, spacing: 3) {
          HStack(spacing: 6) {
            Circle()
              .fill(stateColor)
              .frame(width: 7, height: 7)

            Text(edith.isVoiceActive ? "E.D.I.T.H. (ALWAYS AWAKE)" : "E.D.I.T.H. (PAUSED)")
              .font(.system(size: 11, weight: .black, design: .monospaced))
              .foregroundColor(stateColor)

            Spacer()

            // Pause / Resume Toggle Button
            Button {
              edith.togglePause()
            } label: {
              HStack(spacing: 4) {
                Image(systemName: edith.isVoiceActive ? "pause.fill" : "play.fill")
                  .font(.system(size: 10))
                Text(edith.isVoiceActive ? "PAUSE" : "RESUME")
                  .font(.system(size: 10, weight: .bold, design: .monospaced))
              }
              .foregroundColor(.white)
              .padding(.horizontal, 9)
              .padding(.vertical, 4)
              .background(edith.isVoiceActive ? Color.red.opacity(0.75) : Color.green.opacity(0.85))
              .cornerRadius(12)
            }
          }

          Text(statusDescription)
            .font(.system(size: 13, weight: .medium))
            .foregroundColor(.white)
            .lineLimit(1)

          Text(edith.isVoiceActive ? "Speak anytime — I'm listening." : "EDITH is paused. Tap RESUME to talk.")
            .font(.system(size: 11))
            .foregroundColor(.white.opacity(0.65))
        }
      }

      // Live Transcription & Response Bubbles
      if edith.isVoiceActive && (!edith.userTranscript.isEmpty || !edith.edithResponse.isEmpty) {
        VStack(alignment: .leading, spacing: 6) {
          if !edith.userTranscript.isEmpty {
            HStack(alignment: .top, spacing: 6) {
              Image(systemName: "person.wave.2.fill")
                .foregroundColor(.white.opacity(0.7))
                .font(.system(size: 11))
                .padding(.top, 2)
              Text(edith.userTranscript)
                .font(.system(size: 12, design: .rounded))
                .foregroundColor(.white.opacity(0.95))
                .italic()
            }
          }

          if !edith.edithResponse.isEmpty {
            HStack(alignment: .top, spacing: 6) {
              Image(systemName: "sparkles")
                .foregroundColor(stateColor)
                .font(.system(size: 11))
                .padding(.top, 2)
              Text(edith.edithResponse)
                .font(.system(size: 12, weight: .medium, design: .rounded))
                .foregroundColor(.white)
            }
          }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.black.opacity(0.45))
        .cornerRadius(10)
        .overlay(
          RoundedRectangle(cornerRadius: 10)
            .stroke(stateColor.opacity(0.35), lineWidth: 0.8)
        )
      }

      // Quick One-Tap Action Chips
      if edith.isVoiceActive {
        ScrollView(.horizontal, showsIndicators: false) {
          HStack(spacing: 8) {
            QuickPromptButton(title: "Identify Object", icon: "viewfinder") {
              Task {
                await edith.askEDITHDirectly(question: "Can you identify what object this is, sir?")
              }
            }

            QuickPromptButton(title: "Describe View", icon: "eye.fill") {
              Task {
                await edith.askEDITHDirectly(question: "Please describe what is currently in front of me.")
              }
            }

            QuickPromptButton(title: "Read Text", icon: "doc.text.magnifyingglass") {
              Task {
                await edith.askEDITHDirectly(question: "Can you read any text or signs you see?")
              }
            }

            QuickPromptButton(title: "Task Audit", icon: "list.clipboard.fill") {
              Task {
                await edith.askEDITHDirectly(question: "What tasks were initiated, and what is our audit status?")
              }
            }
          }
        }
      }
    }
    .padding(14)
    .background(
      RoundedRectangle(cornerRadius: 16)
        .fill(Color(red: 0.05, green: 0.08, blue: 0.12).opacity(0.92))
    )
    .overlay(
      RoundedRectangle(cornerRadius: 16)
        .stroke(stateColor.opacity(0.4), lineWidth: 1)
    )
    .padding(.horizontal, 4)
  }

  private var statusDescription: String {
    guard edith.isVoiceActive else {
      return "Paused. Microphone is off."
    }

    switch edith.state {
    case .idle:
      return "Online & Ready."
    case .listening:
      return "Listening to you..."
    case .thinking:
      return "Thinking..."
    case .speaking:
      return "EDITH speaking through glasses..."
    }
  }
}

private struct QuickPromptButton: View {
  let title: String
  let icon: String
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      HStack(spacing: 4) {
        Image(systemName: icon)
          .font(.system(size: 10))
        Text(title)
          .font(.system(size: 11, weight: .medium))
      }
      .foregroundColor(.white.opacity(0.85))
      .padding(.horizontal, 8)
      .padding(.vertical, 6)
      .background(Color.white.opacity(0.08))
      .cornerRadius(8)
    }
  }
}
