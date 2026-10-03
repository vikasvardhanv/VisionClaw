/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 * All rights reserved.
 *
 * This source code is licensed under the license found in the
 * LICENSE file in the root directory of this source tree.
 */

//
// StreamView.swift
//
// Main UI for video streaming from smart glasses or iPhone camera.
// Features real-time video display, Thor Vision GPU object detection & supervision,
// Gemini Live multimodal voice assistant, and WebRTC streaming.
//

import MWDATCore
import SwiftUI

struct StreamView: View {
  @ObservedObject var viewModel: StreamSessionViewModel
  @ObservedObject var wearablesVM: WearablesViewModel
  @ObservedObject var geminiVM: GeminiSessionViewModel
  @ObservedObject var webrtcVM: WebRTCSessionViewModel
  @ObservedObject private var thor = ThorVisionClient.shared
  @ObservedObject private var edith = EDITHVoiceAssistant.shared
  private let settings = SettingsManager.shared

  var body: some View {
    ZStack {
      // Black background for letterboxing/pillarboxing
      Color.black
        .edgesIgnoringSafeArea(.all)

      // Video backdrop: PiP when WebRTC connected, or smooth camera feed with Thor supervision overlay
      if webrtcVM.isActive && webrtcVM.connectionState == .connected {
        PiPVideoView(
          localFrame: viewModel.currentVideoFrame,
          remoteVideoTrack: webrtcVM.remoteVideoTrack,
          hasRemoteVideo: webrtcVM.hasRemoteVideo
        )
      } else if let videoFrame = viewModel.currentVideoFrame, viewModel.hasReceivedFirstFrame {
        GeometryReader { geometry in
          let displayImage = (thor.isLiveDetectionActive ? thor.liveAnnotatedImage : nil) ?? videoFrame
          Image(uiImage: displayImage)
            .resizable()
            .aspectRatio(contentMode: .fill)
            .frame(width: geometry.size.width, height: geometry.size.height)
            .clipped()
        }
        .edgesIgnoringSafeArea(.all)
      } else if thor.isLiveDetectionActive, let annotated = thor.liveAnnotatedImage {
        GeometryReader { geometry in
          Image(uiImage: annotated)
            .resizable()
            .aspectRatio(contentMode: .fill)
            .frame(width: geometry.size.width, height: geometry.size.height)
            .clipped()
        }
        .edgesIgnoringSafeArea(.all)
      } else {
        ProgressView()
          .scaleEffect(1.5)
          .foregroundColor(.white)
      }

      // Thor Vision Real-Time Object Detection HUD (top)
      if thor.isLiveDetectionActive {
        VStack {
          HStack(spacing: 8) {
            Circle()
              .fill(thor.lastError != nil ? Color.red : (thor.isAnalyzing ? Color.yellow : Color.green))
              .frame(width: 8, height: 8)
            Image(systemName: "viewfinder")
              .foregroundColor(thor.lastError != nil ? .red : .green)
              .font(.system(size: 13, weight: .bold))
            let scanText: String = {
              if let err = thor.lastError { return "Thor: \(err)" }
              if !thor.liveSummary.isEmpty { return thor.liveSummary }
              return "EDITH Vision: Scanning scene..."
            }()
            Text(scanText)
              .font(.system(size: 13, weight: .semibold, design: .monospaced))
              .foregroundColor(.white)
              .lineLimit(1)
            Spacer()

            // Active Model Badge
            Text(thor.targetPrompt.isEmpty ? "YOLOv11 Ambient" : "Locate: \(thor.targetPrompt)")
              .font(.system(size: 10, weight: .bold, design: .monospaced))
              .foregroundColor(Color(red: 0.0, green: 0.88, blue: 1.0))
              .padding(.horizontal, 6)
              .padding(.vertical, 2)
              .background(Color.white.opacity(0.12))
              .cornerRadius(4)

            if thor.lastLatencyMs > 0 {
              Text("\(Int(thor.lastLatencyMs))ms")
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
          .padding(.top, 48)

          TextField("Locate Target (e.g. 'mug', 'person', 'keys') — NVIDIA Locate Anything", text: $thor.targetPrompt)
            .font(.system(size: 13))
            .padding(8)
            .background(Color.black.opacity(0.75))
            .foregroundColor(.white)
            .cornerRadius(8)
            .padding(.horizontal, 16)
            .padding(.top, 4)

          Spacer()
        }
      }

      // Gemini status overlay (top) + speaking indicator
      if geminiVM.isGeminiActive {
        VStack {
          GeminiStatusBar(geminiVM: geminiVM)
            .padding(.top, thor.isLiveDetectionActive ? 40 : 0)
          Spacer()

          VStack(spacing: 8) {
            if !geminiVM.userTranscript.isEmpty || !geminiVM.aiTranscript.isEmpty {
              TranscriptView(
                userText: geminiVM.userTranscript,
                aiText: geminiVM.aiTranscript
              )
            }

            ToolCallStatusView(status: geminiVM.toolCallStatus)

            if geminiVM.isModelSpeaking {
              HStack(spacing: 8) {
                Image(systemName: "speaker.wave.2.fill")
                  .foregroundColor(.white)
                  .font(.system(size: 14))
                SpeakingIndicator()
              }
              .padding(.horizontal, 16)
              .padding(.vertical, 8)
              .background(Color.black.opacity(0.5))
              .cornerRadius(20)
            }
          }
          .padding(.bottom, 80)
        }
        .padding(.all, 24)
      }

      // WebRTC status overlay (top)
      if webrtcVM.isActive {
        VStack {
          WebRTCStatusBar(webrtcVM: webrtcVM)
          Spacer()
        }
        .padding(.all, 24)
      }

      // EDITH voice assistant overlay
      if edith.isVoiceActive {
        VStack {
          Spacer()
          VStack(spacing: 8) {
            if !edith.userTranscript.isEmpty || !edith.edithResponse.isEmpty {
              VStack(alignment: .leading, spacing: 4) {
                if !edith.userTranscript.isEmpty {
                  HStack(alignment: .top, spacing: 4) {
                    Image(systemName: "person.wave.2.fill")
                      .foregroundColor(.white.opacity(0.7))
                      .font(.system(size: 11))
                    Text(edith.userTranscript)
                      .font(.system(size: 12))
                      .foregroundColor(.white.opacity(0.9))
                      .italic()
                  }
                }
                if !edith.edithResponse.isEmpty {
                  HStack(alignment: .top, spacing: 4) {
                    Image(systemName: "sparkles")
                      .foregroundColor(Color(red: 0.0, green: 0.88, blue: 1.0))
                      .font(.system(size: 11))
                    Text(edith.edithResponse)
                      .font(.system(size: 12, weight: .medium))
                      .foregroundColor(.white)
                  }
                }
              }
              .padding(10)
              .background(Color.black.opacity(0.7))
              .cornerRadius(12)
            }

            if edith.isVoiceActive && edith.state == .listening {
              HStack(spacing: 6) {
                Circle()
                  .fill(Color.green)
                  .frame(width: 8, height: 8)
                Text("EDITH Listening...")
                  .font(.system(size: 12, weight: .semibold, design: .monospaced))
                  .foregroundColor(.white)
              }
              .padding(.horizontal, 14)
              .padding(.vertical, 6)
              .background(Color.black.opacity(0.75))
              .cornerRadius(16)
            }

            if edith.state == .speaking {
              HStack(spacing: 8) {
                Image(systemName: "speaker.wave.3.fill")
                  .foregroundColor(Color(red: 0.0, green: 0.88, blue: 1.0))
                  .font(.system(size: 13))
                Text("EDITH Speaking...")
                  .font(.system(size: 12, weight: .semibold, design: .monospaced))
                  .foregroundColor(.white)
              }
              .padding(.horizontal, 14)
              .padding(.vertical, 6)
              .background(Color.black.opacity(0.75))
              .cornerRadius(16)
            }
          }
          .padding(.bottom, 90)
          .padding(.horizontal, 20)
        }
      }

      // Bottom controls layer
      VStack {
        Spacer()
        ControlsView(viewModel: viewModel, geminiVM: geminiVM, webrtcVM: webrtcVM)
      }
      .padding(.all, 24)
    }
    .onAppear {
      edith.getVisualFrame = { viewModel.currentVideoFrame }
      if settings.edithWakeWordEnabled {
        Task {
          await edith.startEDITH()
        }
      }
    }
    .onDisappear {
      Task {
        edith.stopEDITH()
        thor.isLiveDetectionActive = false
        if viewModel.streamingStatus != .stopped {
          await viewModel.stopSession()
        }
        if geminiVM.isGeminiActive {
          geminiVM.stopSession()
        }
        if webrtcVM.isActive {
          webrtcVM.stopSession()
        }
      }
    }
    // Show captured photos from DAT SDK in a preview sheet
    .sheet(isPresented: $viewModel.showPhotoPreview) {
      if let photo = viewModel.capturedPhoto {
        PhotoPreviewView(
          photo: photo,
          onDismiss: {
            viewModel.dismissPhotoPreview()
          }
        )
      }
    }
    // Gemini error alert
    .alert("AI Assistant", isPresented: Binding(
      get: { geminiVM.errorMessage != nil },
      set: { if !$0 { geminiVM.errorMessage = nil } }
    )) {
      Button("OK") { geminiVM.errorMessage = nil }
    } message: {
      Text(geminiVM.errorMessage ?? "")
    }
    // WebRTC error alert
    .alert("Live Stream", isPresented: Binding(
      get: { webrtcVM.errorMessage != nil },
      set: { if !$0 { webrtcVM.errorMessage = nil } }
    )) {
      Button("OK") { webrtcVM.errorMessage = nil }
    } message: {
      Text(webrtcVM.errorMessage ?? "")
    }
  }
}

// Extracted controls for clarity
struct ControlsView: View {
  @ObservedObject var viewModel: StreamSessionViewModel
  @ObservedObject var geminiVM: GeminiSessionViewModel
  @ObservedObject var webrtcVM: WebRTCSessionViewModel
  @ObservedObject private var thor = ThorVisionClient.shared

  var body: some View {
    // Controls row
    HStack(spacing: 10) {
      CustomButton(
        title: "Stop streaming",
        style: .destructive,
        isDisabled: false
      ) {
        Task {
          thor.isLiveDetectionActive = false
          await viewModel.stopSession()
        }
      }

      // Photo button (glasses mode only -- DAT SDK capture)
      if viewModel.streamingMode == .glasses {
        CircleButton(icon: "camera.fill", text: nil) {
          viewModel.capturePhoto()
        }
      }

      // Live Thor Object Detection ("Live" button)
      CircleButton(
        icon: thor.isLiveDetectionActive ? "viewfinder.circle.fill" : "viewfinder.circle",
        text: "Live"
      ) {
        thor.isLiveDetectionActive.toggle()
        if thor.isLiveDetectionActive, let current = viewModel.currentVideoFrame {
          thor.processLiveFrame(image: current)
        }
      }
      .foregroundColor(thor.isLiveDetectionActive ? .green : .white)

      // Gemini AI Voice Assistant ("AI" button)
      CircleButton(
        icon: geminiVM.isGeminiActive ? "waveform.circle.fill" : "waveform.circle",
        text: "AI"
      ) {
        Task {
          if geminiVM.isGeminiActive {
            geminiVM.stopSession()
          } else {
            await geminiVM.startSession()
          }
        }
      }

      // E.D.I.T.H. Hands-Free Voice Assistant ("EDITH" button)
      CircleButton(
        icon: EDITHVoiceAssistant.shared.isVoiceActive ? "sparkles.tv.fill" : "sparkles.tv",
        text: "EDITH"
      ) {
        Task {
          if EDITHVoiceAssistant.shared.isVoiceActive {
            EDITHVoiceAssistant.shared.stopEDITH()
          } else {
            await EDITHVoiceAssistant.shared.startEDITH()
          }
        }
      }
      .foregroundColor(EDITHVoiceAssistant.shared.isVoiceActive ? Color(red: 0.0, green: 0.88, blue: 1.0) : .white)
    }
  }
}
