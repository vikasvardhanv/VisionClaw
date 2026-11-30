//
// EDITHCoworkerMeetingView.swift
// VisionClaw - E.D.I.T.H. Live Coworker Meeting Tile & Autonomous Task Board
//
// Continuous 1:1 meeting coworker experience:
// - Meeting tile with animated avatar face, real-time presence, and duration
// - Live speech & transcription bubbles
// - Real-time task board showing tasks EDITH is actively running (Coolify, Thor GPU, Vision, Git)
// - Quick-action prompt chips to trigger real background coworker tasks
//

import SwiftUI

public struct EDITHCoworkerMeetingView: View {
  @ObservedObject var edith = EDITHVoiceAssistant.shared
  @State private var isTaskBoardExpanded: Bool = true
  @State private var isCompactMode: Bool = false

  public init() {}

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
      return Color(red: 0.0, green: 0.75, blue: 1.0) // Electric Blue
    }
  }

  public var body: some View {
    VStack(spacing: 10) {
      // 1. Meeting Top Bar Header
      meetingHeaderView

      if !isCompactMode {
        // 2. Coworker Meeting Video Tile
        coworkerVideoTile

        // 3. Live Speech & Reply Transcript
        liveTranscriptSection

        // 4. Live Coworker Task Board & Scratchpad
        coworkerTaskBoardSection

        // 5. Quick Task Dispatch Chips
        quickTaskChipsSection
      } else {
        // Compact Picture-in-Picture Mini HUD
        compactHUDView
      }
    }
    .padding(12)
    .background(
      RoundedRectangle(cornerRadius: 18)
        .fill(Color(red: 0.05, green: 0.07, blue: 0.11).opacity(0.95))
    )
    .overlay(
      RoundedRectangle(cornerRadius: 18)
        .stroke(stateColor.opacity(0.35), lineWidth: 1.2)
    )
    .shadow(color: Color.black.opacity(0.4), radius: 10, y: 4)
    .padding(.horizontal, 4)
  }

  // MARK: - 1. Meeting Header View
  private var meetingHeaderView: some View {
    HStack(spacing: 8) {
      // Live Meeting Recording Indicator
      Circle()
        .fill(edith.isVoiceActive ? Color.red : Color.gray)
        .frame(width: 8, height: 8)
        .overlay(
          Circle()
            .stroke(Color.red.opacity(edith.isVoiceActive ? 0.6 : 0.0), lineWidth: 2)
            .scaleEffect(edith.isVoiceActive ? 1.8 : 1.0)
            .opacity(edith.isVoiceActive ? 0.0 : 1.0)
            .animation(
              edith.isVoiceActive
                ? Animation.easeOut(duration: 1.2).repeatForever(autoreverses: false)
                : .default,
              value: edith.isVoiceActive
            )
        )

      Text("1:1 SYNC WITH E.D.I.T.H.")
        .font(.system(size: 11, weight: .black, design: .monospaced))
        .foregroundColor(.white)

      Spacer()

      // Live Meeting Duration Timer
      HStack(spacing: 4) {
        Image(systemName: "clock")
          .font(.system(size: 10))
        Text(edith.meetingDurationFormatted)
          .font(.system(size: 11, weight: .bold, design: .monospaced))
      }
      .foregroundColor(.white.opacity(0.85))
      .padding(.horizontal, 7)
      .padding(.vertical, 3)
      .background(Color.white.opacity(0.08))
      .cornerRadius(6)

      // Compact / Expanded Mode Toggle
      Button {
        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
          isCompactMode.toggle()
        }
      } label: {
        Image(systemName: isCompactMode ? "arrow.up.left.and.arrow.down.right" : "arrow.down.right.and.arrow.up.left")
          .font(.system(size: 11, weight: .bold))
          .foregroundColor(.white.opacity(0.8))
          .padding(5)
          .background(Color.white.opacity(0.08))
          .clipShape(Circle())
      }
    }
  }

  // MARK: - 2. Coworker Meeting Video Tile
  private var coworkerVideoTile: some View {
    ZStack(alignment: .bottomTrailing) {
      // LivePortrait animated stream (falls back to static internally)
      LivePortraitStreamView(size: 220)
        .frame(height: 230)
        .frame(maxWidth: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: 14))

      // In-Video Call Quick Mute / Unmute Button
      Button {
        edith.togglePause()
      } label: {
        HStack(spacing: 4) {
          Image(systemName: edith.isVoiceActive ? "mic.fill" : "mic.slash.fill")
            .font(.system(size: 10))
          Text(edith.isVoiceActive ? "MUTE" : "UNMUTE")
            .font(.system(size: 10, weight: .bold, design: .monospaced))
        }
        .foregroundColor(.white)
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(edith.isVoiceActive ? Color.red.opacity(0.85) : Color.green.opacity(0.85))
        .cornerRadius(12)
        .shadow(color: Color.black.opacity(0.5), radius: 3)
      }
      .padding(10)
    }
  }

  // MARK: - 3. Live Speech & Reply Transcript
  @ViewBuilder
  private var liveTranscriptSection: some View {
    if edith.isVoiceActive && (!edith.userTranscript.isEmpty || !edith.edithResponse.isEmpty) {
      VStack(alignment: .leading, spacing: 6) {
        if !edith.userTranscript.isEmpty {
          HStack(alignment: .top, spacing: 6) {
            Image(systemName: "person.circle.fill")
              .foregroundColor(.white.opacity(0.7))
              .font(.system(size: 12))
              .padding(.top, 1)

            VStack(alignment: .leading, spacing: 1) {
              Text("Vikash (You)")
                .font(.system(size: 9, weight: .bold, design: .monospaced))
                .foregroundColor(.white.opacity(0.6))
              Text(edith.userTranscript)
                .font(.system(size: 11, design: .rounded))
                .foregroundColor(.white.opacity(0.95))
            }
          }
        }

        if !edith.edithResponse.isEmpty {
          HStack(alignment: .top, spacing: 6) {
            Image(systemName: "sparkles")
              .foregroundColor(stateColor)
              .font(.system(size: 12))
              .padding(.top, 1)

            VStack(alignment: .leading, spacing: 1) {
              Text("E.D.I.T.H.")
                .font(.system(size: 9, weight: .bold, design: .monospaced))
                .foregroundColor(stateColor)
              Text(edith.edithResponse)
                .font(.system(size: 11, weight: .medium, design: .rounded))
                .foregroundColor(.white)
            }
          }
        }
      }
      .padding(8)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(Color.black.opacity(0.35))
      .cornerRadius(10)
      .overlay(
        RoundedRectangle(cornerRadius: 10)
          .stroke(stateColor.opacity(0.3), lineWidth: 0.8)
      )
    }
  }

  // MARK: - 4. Live Coworker Task Board & Scratchpad
  private var coworkerTaskBoardSection: some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack {
        Image(systemName: "checklist")
          .font(.system(size: 11))
          .foregroundColor(Color(red: 0.0, green: 0.88, blue: 1.0))

        Text("COWORKER ACTION & TASK BOARD")
          .font(.system(size: 10, weight: .black, design: .monospaced))
          .foregroundColor(.white.opacity(0.9))

        Spacer()

        Button {
          withAnimation(.easeInOut(duration: 0.2)) {
            isTaskBoardExpanded.toggle()
          }
        } label: {
          HStack(spacing: 3) {
            Text("\(edith.activeTasks.count) tasks")
              .font(.system(size: 9, weight: .bold, design: .monospaced))
            Image(systemName: isTaskBoardExpanded ? "chevron.up" : "chevron.down")
              .font(.system(size: 8))
          }
          .foregroundColor(.white.opacity(0.7))
        }
      }

      if isTaskBoardExpanded {
        VStack(spacing: 5) {
          ForEach(edith.activeTasks.prefix(3)) { task in
            HStack(spacing: 8) {
              // Status Tag Icon
              statusIcon(for: task.status)

              VStack(alignment: .leading, spacing: 1) {
                Text(task.title)
                  .font(.system(size: 10, weight: .bold))
                  .foregroundColor(.white)

                Text(task.detail)
                  .font(.system(size: 9))
                  .foregroundColor(.white.opacity(0.7))
                  .lineLimit(1)
              }

              Spacer()

              // Latency or Running tag
              if task.status == .running {
                Text("RUNNING")
                  .font(.system(size: 8, weight: .heavy, design: .monospaced))
                  .foregroundColor(.orange)
                  .padding(.horizontal, 4)
                  .padding(.vertical, 2)
                  .background(Color.orange.opacity(0.18))
                  .cornerRadius(4)
              } else if let ms = task.latencyMs {
                Text("\(Int(ms))ms")
                  .font(.system(size: 8, weight: .bold, design: .monospaced))
                  .foregroundColor(.green)
                  .padding(.horizontal, 4)
                  .padding(.vertical, 2)
                  .background(Color.green.opacity(0.18))
                  .cornerRadius(4)
              }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(Color.white.opacity(0.04))
            .cornerRadius(6)
          }
        }
      }
    }
    .padding(8)
    .background(Color.black.opacity(0.25))
    .cornerRadius(10)
    .overlay(
      RoundedRectangle(cornerRadius: 10)
        .stroke(Color.white.opacity(0.1), lineWidth: 0.8)
    )
  }

  @ViewBuilder
  private func statusIcon(for status: CoworkerTask.TaskStatus) -> some View {
    switch status {
    case .running:
      ProgressView()
        .progressViewStyle(CircularProgressViewStyle(tint: .orange))
        .scaleEffect(0.6)
        .frame(width: 14, height: 14)
    case .completed:
      Image(systemName: "checkmark.circle.fill")
        .foregroundColor(.green)
        .font(.system(size: 11))
    case .failed:
      Image(systemName: "exclamationmark.triangle.fill")
        .foregroundColor(.red)
        .font(.system(size: 11))
    case .queued:
      Image(systemName: "clock.arrow.circlepath")
        .foregroundColor(.yellow)
        .font(.system(size: 11))
    }
  }

  // MARK: - 5. Quick Task Dispatch Chips
  private var quickTaskChipsSection: some View {
    ScrollView(.horizontal, showsIndicators: false) {
      HStack(spacing: 6) {
        QuickMeetingTaskButton(title: "Ping VPS", icon: "network") {
          Task {
            await edith.askEDITHDirectly(question: "Ping our VPS and check system latency and status.")
          }
        }

        QuickMeetingTaskButton(title: "Coolify Deploy", icon: "server.rack") {
          Task {
            await edith.askEDITHDirectly(question: "Check Coolify deployment health and running containers.")
          }
        }

        QuickMeetingTaskButton(title: "Scan Scene", icon: "viewfinder") {
          Task {
            await edith.askEDITHDirectly(question: "Scan what I'm looking at through my glasses and report.")
          }
        }

        QuickMeetingTaskButton(title: "DevOps Audit", icon: "shield.checkerboard") {
          Task {
            await edith.askEDITHDirectly(question: "Run a DevOps audit check on Thor GPU and active services.")
          }
        }

        QuickMeetingTaskButton(title: "Meeting Summary", icon: "doc.text") {
          Task {
            await edith.askEDITHDirectly(question: "Summarize our meeting takeaways and next action items.")
          }
        }
      }
    }
  }

  // MARK: - Compact Mode (Picture-in-Picture Mini HUD)
  private var compactHUDView: some View {
    HStack(spacing: 12) {
      // Mini Real Coworker Portrait Thumbnail
      EDITHAvatarFaceView(size: 52, showAura: false)
        .frame(width: 52, height: 52)
        .clipShape(Circle())
        .overlay(Circle().stroke(stateColor.opacity(0.6), lineWidth: 1.5))

      VStack(alignment: .leading, spacing: 2) {
        HStack(spacing: 4) {
          Text("E.D.I.T.H.")
            .font(.system(size: 11, weight: .black, design: .monospaced))
            .foregroundColor(stateColor)

          Text("ONLINE")
            .font(.system(size: 8, weight: .bold, design: .monospaced))
            .foregroundColor(.green)
        }

        Text(edith.coworkerStatus)
          .font(.system(size: 11, weight: .medium))
          .foregroundColor(.white)
          .lineLimit(1)
      }

      Spacer()

      Button {
        edith.togglePause()
      } label: {
        Image(systemName: edith.isVoiceActive ? "pause.fill" : "play.fill")
          .font(.system(size: 11))
          .foregroundColor(.white)
          .padding(8)
          .background(edith.isVoiceActive ? Color.red.opacity(0.8) : Color.green.opacity(0.8))
          .clipShape(Circle())
      }
    }
    .padding(6)
  }
}

private struct QuickMeetingTaskButton: View {
  let title: String
  let icon: String
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      HStack(spacing: 4) {
        Image(systemName: icon)
          .font(.system(size: 9))
        Text(title)
          .font(.system(size: 10, weight: .bold))
      }
      .foregroundColor(.white.opacity(0.9))
      .padding(.horizontal, 8)
      .padding(.vertical, 5)
      .background(Color.white.opacity(0.08))
      .cornerRadius(8)
      .overlay(
        RoundedRectangle(cornerRadius: 8)
          .stroke(Color.white.opacity(0.12), lineWidth: 0.8)
      )
    }
  }
}
