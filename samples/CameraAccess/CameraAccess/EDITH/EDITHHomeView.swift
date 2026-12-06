//
// EDITHHomeView.swift
//
// Launch screen for EDITH: her face and voice loop (Apple speech in, Thor
// voice out). "iPhone Camera" turns on the iPhone camera with Thor's live
// object detection drawn on it. "Pair Glasses" opens the QC glasses scan
// sheet; once paired, EDITHVoiceAssistant takes photos through the glasses
// when asked what it sees. The LiveKit call screen sits one tap away; only
// one of the two holds the microphone at a time, because this view is
// unmounted while the call screen is up.
//

import SwiftUI
import UIKit

@MainActor
final class EDITHCameraFeed: ObservableObject {
  @Published var frame: UIImage?
  private let camera = IPhoneCameraManager()

  func start() async {
    guard await IPhoneCameraManager.requestPermission() else { return }
    camera.onFrameCaptured = { [weak self] image in
      Task { @MainActor in
        self?.frame = image
        ThorVisionClient.shared.processLiveFrame(image: image)
      }
    }
    camera.start()
  }

  func stop() { camera.stop() }
}

struct EDITHHomeView: View {
  let onOpenCall: () -> Void

  @StateObject private var feed = EDITHCameraFeed()
  @ObservedObject private var thor = ThorVisionClient.shared
  @ObservedObject private var edith = EDITHVoiceAssistant.shared
  @ObservedObject private var glasses = CustomGlassesManager.shared
  @State private var isMeetingExpanded = false
  @State private var showSettings = false
  @State private var showGlassesScan = false
  @State private var cameraOn = false

  private let cyan = Color(red: 0.0, green: 0.88, blue: 1.0)

  var body: some View {
    ZStack {
      Color.black.edgesIgnoringSafeArea(.all)
      if cameraOn { cameraLayer } else { faceLayer }
      VStack(spacing: 0) {
        topBar
        if cameraOn { visionHUD }
        Spacer()
        sourceButtons
        autonomousStatus
        voiceDock
      }
      if isMeetingExpanded { meetingPanel }
    }
    .sheet(isPresented: $showSettings) { SettingsView() }
    .sheet(isPresented: $showGlassesScan) { GlassesScanSheetView() }
    .task {
      edith.getVisualFrame = { [weak feed] in feed?.frame }
      glasses.syncExistingConnection()
      await edith.startEDITH()
    }
    .onChange(of: cameraOn) { _, on in
      thor.isLiveDetectionActive = on
      if on { Task { await feed.start() } } else { feed.stop() }
    }
    .onDisappear {
      edith.stopEDITH()
      thor.isLiveDetectionActive = false
      feed.stop()
    }
  }

  // MARK: - Face (default view)

  private var faceLayer: some View {
    VStack(spacing: 14) {
      Spacer()
      EDITHAvatarFaceView(size: 220, showAura: true)
        .frame(width: 220, height: 220)
      Text(edith.coworkerStatus)
        .font(.system(size: 13, weight: .medium))
        .foregroundColor(.white.opacity(0.75))
      Spacer()
      Spacer()
    }
    .frame(maxWidth: .infinity)
  }

  // MARK: - Camera and glasses

  private var sourceButtons: some View {
    HStack(spacing: 10) {
      Button { cameraOn.toggle() } label: {
        Label(cameraOn ? "Close Camera" : "iPhone Camera",
              systemImage: cameraOn ? "xmark" : "iphone.rear.camera")
          .frame(maxWidth: .infinity)
      }
      .accessibilityHint("Turns the iPhone camera and Thor object detection on or off.")
      Button { showGlassesScan = true } label: {
        Label(glasses.state == .connected ? glasses.connectedDeviceName : "Pair Glasses",
              systemImage: "eyeglasses")
          .lineLimit(1)
          .frame(maxWidth: .infinity)
      }
      Button {
        if edith.isAutonomousMode {
          edith.disableAutonomousMode()
        } else {
          edith.enableAutonomousMode()
        }
      } label: {
        Label(edith.isAutonomousMode ? "Autonomous On" : "Autonomous Off",
              systemImage: edith.isAutonomousMode ? "brain.head.profile" : "brain")
          .frame(maxWidth: .infinity)
      }
      .accessibilityHint("Toggles EDITH autonomous mode with wake word detection")
      .foregroundColor(edith.isAutonomousMode ? .green : .white)
    }
    .font(.system(size: 14, weight: .semibold))
    .foregroundColor(.white)
    .buttonStyle(.plain)
    .padding(.vertical, 12)
    .padding(.horizontal, 12)
    .background(Color.black.opacity(0.75))
    .cornerRadius(14)
    .padding(.horizontal, 16)
    .padding(.bottom, 10)
  }

  // MARK: - Autonomous status
  private var autonomousStatus: some View {
    VStack(spacing: 4) {
      if edith.isAutonomousMode {
        HStack(spacing: 6) {
          Circle()
            .fill(edith.autonomousTaskStatus.contains("Error") || edith.autonomousTaskStatus.contains("failed") ? Color.red : Color.green)
            .frame(width: 7, height: 7)
          Text(edith.autonomousTaskStatus)
            .font(.system(size: 11, weight: .medium, design: .monospaced))
            .foregroundColor(.white.opacity(0.8))
            .lineLimit(1)
        }
        if !edith.autonomousLastResult.isEmpty {
          Text(edith.autonomousLastResult)
            .font(.system(size: 10, weight: .medium))
            .foregroundColor(.cyan)
            .lineLimit(2)
        }
      }
    }
    .padding(.horizontal, 16)
    .padding(.top, 4)
  }

  // MARK: - Camera with Thor boxes

  private var cameraLayer: some View {
    GeometryReader { geo in
      if let image = (thor.isLiveDetectionActive ? thor.liveAnnotatedImage : nil) ?? feed.frame {
        Image(uiImage: image)
          .resizable()
          .aspectRatio(contentMode: .fill)
          .frame(width: geo.size.width, height: geo.size.height)
          .clipped()
      } else {
        ProgressView().tint(.white)
          .frame(width: geo.size.width, height: geo.size.height)
      }
    }
    .edgesIgnoringSafeArea(.all)
  }

  // MARK: - Top bar

  private var topBar: some View {
    HStack(spacing: 12) {
      Text("E.D.I.T.H.")
        .font(.system(size: 15, weight: .black, design: .monospaced))
        .foregroundColor(cyan)
      Spacer()
      Button(action: onOpenCall) {
        Label("Call", systemImage: "phone.fill")
          .font(.system(size: 13, weight: .semibold))
          .padding(.horizontal, 12)
          .padding(.vertical, 7)
          .background(Color.black.opacity(0.7))
          .foregroundColor(.white)
          .clipShape(Capsule())
      }
      .accessibilityHint("Switches to the LiveKit voice call. EDITH stops listening.")
      Button { showSettings = true } label: {
        Image(systemName: "gearshape.fill")
          .font(.system(size: 17))
          .foregroundColor(.white)
          .frame(width: 44, height: 44)
      }
      .accessibilityLabel("Settings")
    }
    .padding(.horizontal, 16)
    .padding(.top, 8)
  }

  // MARK: - Thor detection HUD

  private var visionHUD: some View {
    HStack(spacing: 8) {
      Circle()
        .fill(thor.lastError != nil ? Color.red : (thor.isAnalyzing ? Color.yellow : Color.green))
        .frame(width: 8, height: 8)
      Image(systemName: "viewfinder")
        .foregroundColor(thor.lastError != nil ? .red : .green)
        .font(.system(size: 13, weight: .bold))
      Text(thor.lastError.map { "Thor: \($0)" }
        ?? (thor.liveSummary.isEmpty ? "EDITH Vision: scanning scene" : thor.liveSummary))
        .font(.system(size: 13, weight: .semibold, design: .monospaced))
        .foregroundColor(.white)
        .lineLimit(1)
      Spacer()
      if thor.lastLatencyMs > 0 {
        Text("\(Int(thor.lastLatencyMs)) ms")
          .font(.system(size: 11, weight: .bold, design: .monospaced))
          .foregroundColor(.black)
          .padding(.horizontal, 6)
          .padding(.vertical, 2)
          .background(Color.green)
          .cornerRadius(4)
      }
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 8)
    .background(Color.black.opacity(0.75))
    .cornerRadius(20)
    .padding(.horizontal, 16)
    .padding(.top, 6)
  }

  // MARK: - Face, transcript, pause

  private var voiceDock: some View {
    VStack(spacing: 10) {
      if !edith.userTranscript.isEmpty || !edith.edithResponse.isEmpty {
        VStack(alignment: .leading, spacing: 4) {
          if !edith.userTranscript.isEmpty {
            Label(edith.userTranscript, systemImage: "person.wave.2.fill")
              .font(.system(size: 13))
              .foregroundColor(.white.opacity(0.9))
          }
          if !edith.edithResponse.isEmpty {
            Label(edith.edithResponse, systemImage: "sparkles")
              .font(.system(size: 13, weight: .medium))
              .foregroundColor(.white)
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(Color.black.opacity(0.7))
        .cornerRadius(12)
      }

      if let error = edith.errorMessage {
        Text(error)
          .font(.footnote)
          .foregroundColor(.red)
          .multilineTextAlignment(.center)
      }

      HStack(spacing: 12) {
        Button {
          withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) { isMeetingExpanded = true }
        } label: {
          HStack(spacing: 10) {
            EDITHAvatarFaceView(size: 56, showAura: false)
              .frame(width: 56, height: 56)
              .clipShape(Circle())
              .overlay(Circle().stroke(cyan.opacity(0.6), lineWidth: 1.5))
            VStack(alignment: .leading, spacing: 2) {
              HStack(spacing: 5) {
                Circle()
                  .fill(edith.state == .speaking ? cyan : (edith.state == .thinking ? Color.orange : Color.green))
                  .frame(width: 7, height: 7)
                Text("EDITH")
                  .font(.system(size: 12, weight: .black, design: .monospaced))
                  .foregroundColor(.white)
                Text(edith.state.rawValue.uppercased())
                  .font(.system(size: 10, weight: .bold, design: .monospaced))
                  .foregroundColor(cyan)
              }
              Text(edith.coworkerStatus)
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(.white.opacity(0.8))
                .lineLimit(1)
            }
            Spacer(minLength: 0)
          }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("EDITH, \(edith.state.rawValue). Opens the meeting panel.")

        Button { edith.togglePause() } label: {
          Image(systemName: edith.isVoiceActive ? "pause.fill" : "mic.fill")
            .font(.system(size: 18, weight: .semibold))
            .foregroundColor(.black)
            .frame(width: 48, height: 48)
            .background(cyan)
            .clipShape(Circle())
        }
        .accessibilityLabel(edith.isVoiceActive ? "Pause EDITH" : "Resume EDITH")
      }
      .padding(.horizontal, 12)
      .padding(.vertical, 8)
      .background(Color.black.opacity(0.85))
      .cornerRadius(18)
      .overlay(RoundedRectangle(cornerRadius: 18).stroke(cyan.opacity(0.35), lineWidth: 1))
    }
    .padding(.horizontal, 16)
    .padding(.bottom, 24)
  }

  // MARK: - Meeting panel (old 1:1 view)

  private var meetingPanel: some View {
    ZStack(alignment: .bottom) {
      Color.black.opacity(0.65)
        .edgesIgnoringSafeArea(.all)
        .onTapGesture { withAnimation { isMeetingExpanded = false } }
      VStack(spacing: 6) {
        HStack {
          Text("EDITH 1:1 MEETING")
            .font(.system(size: 11, weight: .black, design: .monospaced))
            .foregroundColor(cyan)
          Spacer()
          Button { withAnimation { isMeetingExpanded = false } } label: {
            Image(systemName: "xmark.circle.fill")
              .font(.system(size: 22))
              .foregroundColor(.white.opacity(0.7))
              .frame(width: 44, height: 44)
          }
          .accessibilityLabel("Close meeting panel")
        }
        .padding(.horizontal, 14)
        .padding(.top, 4)
        EDITHCoworkerMeetingView()
          .frame(maxHeight: 520)
      }
      .background(Color(red: 0.08, green: 0.1, blue: 0.14))
      .cornerRadius(20)
      .padding(.horizontal, 12)
      .padding(.bottom, 24)
      .transition(.move(edge: .bottom).combined(with: .opacity))
    }
  }
}
