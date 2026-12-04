import SwiftUI

/// Claude mode UI: camera preview with live transcript and Claude's spoken
/// response. No LiveKit — local STT → Claude gateway → local TTS.
struct ClaudeModeView: View {
  @ObservedObject var session: ClaudeSessionViewModel

  var body: some View {
    ZStack {
      Color.black.edgesIgnoringSafeArea(.all)

      // Transcript at top
      VStack {
        HStack {
          Spacer()
          Text(session.transcript.isEmpty ? "Listening…" : session.transcript)
            .font(.system(size: 16))
            .foregroundStyle(.white.opacity(0.9))
            .multilineTextAlignment(.trailing)
            .padding(.horizontal, 24)
            .padding(.top, 60)
        }
        Spacer()
      }

      // Claude's response centered
      VStack {
        Spacer()
        Text(session.claudeResponse.isEmpty ? "Say something" : session.claudeResponse)
          .font(.system(size: 22, weight: .medium))
          .foregroundStyle(.white)
          .multilineTextAlignment(.center)
          .padding(.horizontal, 32)
          .padding(.bottom, 120)
      }

      // Status pill
      VStack {
        HStack {
          statusLabel
          Spacer()
        }
        .padding(.top, 60)
        .padding(.horizontal, 24)
        Spacer()
      }

      // Controls at bottom
      VStack {
        Spacer()
        HStack(spacing: 20) {
          ClaudeModeButton(
            title: session.state == .listening ? "Listening" : "Stopped",
            icon: session.state == .listening ? "mic.fill" : "mic.slash.fill",
            color: session.state == .listening ? .green : .red
          ) {
            switch session.state {
            case .listening:
              session.stop()
            default:
              session.start()
            }
          }
        }
        .padding(.bottom, 60)
      }
    }
  }

  private var statusLabel: some View {
    HStack(spacing: 6) {
      Circle()
        .fill(statusColor)
        .frame(width: 8, height: 8)
      Text(statusText)
        .font(.system(.footnote, design: .rounded).weight(.semibold))
        .foregroundStyle(.white)
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 7)
    .background(.black.opacity(0.45), in: Capsule())
  }

  private var statusColor: Color {
    switch session.state {
    case .listening: return .green
    case .processing: return .yellow
    case .speaking: return .blue
    case .error: return .red
    case .idle: return .gray
    }
  }

  private var statusText: String {
    switch session.state {
    case .listening: return "Listening"
    case .processing: return "Thinking"
    case .speaking: return "Speaking"
    case .error(let msg): return "Error: \(msg)"
    case .idle: return "Idle"
    }
  }
}

struct ClaudeModeButton: View {
  let title: String
  let icon: String
  let color: Color
  let action: () -> Void

  var body: some View {
    Button {
      action()
    } label: {
      ZStack {
        Circle()
          .fill(color.opacity(0.9))
          .frame(width: 64, height: 64)
        Image(systemName: icon)
          .font(.system(size: 24, weight: .semibold))
          .foregroundStyle(.white)
      }
    }
    .accessibilityLabel(title)
  }
}
