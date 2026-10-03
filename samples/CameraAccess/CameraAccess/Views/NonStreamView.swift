/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 * All rights reserved.
 *
 * This source code is licensed under the license found in the
 * LICENSE file in the root directory of this source tree.
 */

//
// NonStreamView.swift
//
// Default screen to show getting started tips after app connection
// Initiates streaming
//

import MWDATCamera
import MWDATCore
import SwiftUI

struct NonStreamView: View {
  @ObservedObject var viewModel: StreamSessionViewModel
  @ObservedObject var wearablesVM: WearablesViewModel
  @ObservedObject private var customGlasses = CustomGlassesManager.shared
  @ObservedObject private var thor = ThorVisionClient.shared
  @ObservedObject private var edith = EDITHVoiceAssistant.shared
  private let settings = SettingsManager.shared
  @State private var sheetHeight: CGFloat = 300
  @State private var showSettings = false
  @State private var showGlassesScan = false

  private var connectionStatusText: String {
    if customGlasses.state == .connected {
      return "Connected: \(customGlasses.connectedDeviceName)"
    } else if customGlasses.state == .scanning {
      return "Scanning for smart glasses..."
    } else if customGlasses.state == .connecting {
      return customGlasses.statusMessage
    } else {
      return "Smart glasses not connected"
    }
  }

  var body: some View {
    ZStack {
      Color.black.edgesIgnoringSafeArea(.all)

      ScrollView(showsIndicators: false) {
        VStack(spacing: 16) {
        // Top Header
        HStack {
          // Glasses Status Badge
          HStack(spacing: 6) {
            Circle()
              .fill(customGlasses.state == .connected ? Color.green : Color.orange)
              .frame(width: 8, height: 8)
            Text(customGlasses.state == .connected ? customGlasses.connectedDeviceName : "No Glasses")
              .font(.system(size: 13, weight: .medium))
              .foregroundColor(.white)
            if customGlasses.batteryLevel >= 0 {
              Text("• \(customGlasses.batteryLevel)%")
                .font(.system(size: 12, design: .monospaced))
                .foregroundColor(.white.opacity(0.7))
            }
          }
          .padding(.horizontal, 10)
          .padding(.vertical, 5)
          .background(Color.white.opacity(0.12))
          .cornerRadius(20)

          Spacer()

          Button {
            showGlassesScan = true
          } label: {
            Image(systemName: "antenna.radiowaves.left.and.right")
              .foregroundColor(.white)
              .padding(8)
              .background(Color.blue.opacity(0.4))
              .clipShape(Circle())
          }

          Menu {
            Button("Mission Control Audit") {
              let host = ThorVisionClient.shared.baseURL
              if let url = URL(string: "\(host)/audit") {
                UIApplication.shared.open(url)
              }
            }
            Button("Scan for Glasses") {
              showGlassesScan = true
            }
            Button("Settings") {
              showSettings = true
            }
            if customGlasses.state == .connected {
              Button("Disconnect Glasses", role: .destructive) {
                customGlasses.disconnect()
              }
            }
          } label: {
            Image(systemName: "gearshape")
              .resizable()
              .aspectRatio(contentMode: .fit)
              .foregroundColor(.white)
              .frame(width: 22, height: 22)
          }
        }

        // E.D.I.T.H. Arc Reactor Voice Assistant HUD
        EDITHVoiceHUDView()

        // Smart Glasses Live Photo & Thor Vision Result Card
        if let photo = customGlasses.latestCapturedImage {
          VStack(alignment: .leading, spacing: 8) {
            HStack {
              Image(systemName: "camera.fill")
                .foregroundColor(.green)
              Text("Glasses Photo (512x384)")
                .font(.system(size: 13, weight: .bold))
                .foregroundColor(.white)
              Spacer()
              if thor.isAnalyzing {
                HStack(spacing: 4) {
                  ProgressView()
                    .progressViewStyle(CircularProgressViewStyle(tint: .yellow))
                    .scaleEffect(0.7)
                  Text("Analyzing...")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.yellow)
                }
              } else if thor.lastLatencyMs > 0 {
                Text("\(Int(thor.lastLatencyMs))ms")
                  .font(.system(size: 11, weight: .bold, design: .monospaced))
                  .foregroundColor(.black)
                  .padding(.horizontal, 6)
                  .padding(.vertical, 2)
                  .background(Color.green)
                  .cornerRadius(4)
              }
            }

            // Photo Preview with bounding box annotations
            ZStack {
              Image(uiImage: photo)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(maxWidth: .infinity, maxHeight: 180)
                .cornerRadius(12)
                .overlay(
                  RoundedRectangle(cornerRadius: 12)
                    .stroke(Color.white.opacity(0.2), lineWidth: 1)
                )

              if thor.isAnalyzing {
                ZStack {
                  Color.black.opacity(0.35)
                    .cornerRadius(12)
                  ProgressView()
                    .scaleEffect(1.2)
                    .progressViewStyle(CircularProgressViewStyle(tint: .white))
                }
              }
            }

            // Detections & AI Summary
            if !customGlasses.latestThorSummary.isEmpty {
              HStack(alignment: .top, spacing: 6) {
                Image(systemName: "sparkles")
                  .foregroundColor(.yellow)
                  .font(.system(size: 12))
                  .padding(.top, 2)
                Text(customGlasses.latestThorSummary)
                  .font(.system(size: 13, design: .monospaced))
                  .foregroundColor(customGlasses.latestThorSummary.contains("error") ? .orange : .green)
              }
            } else if let err = thor.lastError {
              VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .top, spacing: 6) {
                  Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundColor(.orange)
                  Text(err)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundColor(.white.opacity(0.85))
                }
                if err.contains("Settings") {
                  Button {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                      UIApplication.shared.open(url)
                    }
                  } label: {
                    Text("Open iPhone Settings")
                      .font(.system(size: 12, weight: .bold))
                      .foregroundColor(.blue)
                      .padding(.vertical, 4)
                  }
                }
              }
            }
          }
          .padding(14)
          .background(Color.white.opacity(0.08))
          .cornerRadius(16)
          .padding(.horizontal, 8)
        } else if let result = thor.lastResult {
          VStack(alignment: .leading, spacing: 6) {
            HStack {
              Image(systemName: "sparkles")
                .foregroundColor(.yellow)
              Text("EDITH Vision (NVIDIA Locate Anything)")
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(.white.opacity(0.9))
              Spacer()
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

            if let annotated = result.annotatedImage {
              Image(uiImage: annotated)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(maxHeight: 140)
                .cornerRadius(8)
            }

            Text(result.summaryText)
              .font(.system(size: 13, design: .monospaced))
              .foregroundColor(.green)
          }
          .padding(12)
          .background(Color.white.opacity(0.1))
          .cornerRadius(12)
          .padding(.horizontal, 8)
        } else if let err = thor.lastError {
          VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
              Image(systemName: "exclamationmark.triangle.fill")
                .foregroundColor(.orange)
              Text(err)
                .font(.system(size: 12, design: .monospaced))
                .foregroundColor(.white.opacity(0.85))
            }
            if err.contains("Settings") {
              Button {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                  UIApplication.shared.open(url)
                }
              } label: {
                Text("Open iPhone Settings")
                  .font(.system(size: 12, weight: .bold))
                  .foregroundColor(.blue)
                  .padding(.vertical, 2)
              }
            }
          }
          .padding(10)
          .background(Color.red.opacity(0.2))
          .cornerRadius(8)
          .padding(.horizontal, 8)
        } else if customGlasses.state == .connected {
          VStack(spacing: 6) {
            Image(systemName: "photo.on.rectangle.angled")
              .font(.system(size: 28))
              .foregroundColor(.white.opacity(0.3))
            Text("Ready for Glasses AI Vision")
              .font(.system(size: 13, weight: .medium))
              .foregroundColor(.white.opacity(0.6))
            Text("Tap 'Capture & Analyze' or toggle Continuous AI Vision below")
              .font(.system(size: 11))
              .foregroundColor(.white.opacity(0.4))
          }
          .frame(maxWidth: .infinity)
          .padding(.vertical, 16)
          .background(Color.white.opacity(0.04))
          .cornerRadius(12)
          .padding(.horizontal, 8)
        }

        Spacer()

        // Status Indicator
        HStack(spacing: 8) {
          Image(systemName: customGlasses.state == .connected ? "checkmark.circle.fill" : "antenna.radiowaves.left.and.right")
            .foregroundColor(customGlasses.state == .connected ? .green : .orange)
          Text(connectionStatusText)
            .font(.system(size: 14))
            .foregroundColor(.white.opacity(0.85))
        }
        .padding(.bottom, 4)

        // Action Buttons
        VStack(spacing: 12) {
          if customGlasses.state == .connected {
            Toggle(isOn: $customGlasses.autoContinuousCaptureEnabled) {
              HStack(spacing: 8) {
                Image(systemName: "repeat.circle.fill")
                  .foregroundColor(customGlasses.autoContinuousCaptureEnabled ? .green : .gray)
                VStack(alignment: .leading, spacing: 2) {
                  Text("Continuous Glasses AI Vision")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(.white)
                  Text("Auto-requests photo every 3.5s")
                    .font(.system(size: 11))
                    .foregroundColor(.white.opacity(0.6))
                }
              }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(Color.white.opacity(0.12))
            .cornerRadius(10)

            CustomButton(
              title: "Capture & Analyze with Thor",
              style: .primary,
              isDisabled: thor.isAnalyzing
            ) {
              customGlasses.triggerAIPhotoCapture()
            }
          } else {
            CustomButton(
              title: "Pair Custom Glasses (Bluetooth)",
              style: .primary,
              isDisabled: false
            ) {
              showGlassesScan = true
            }
          }

          CustomButton(
            title: "Start on iPhone (Camera)",
            style: .secondary,
            isDisabled: false
          ) {
            Task {
              await viewModel.handleStartIPhone()
            }
          }
        }
      }
      .padding(.all, 20)
      }
    }
    .sheet(isPresented: $showGlassesScan) {
      GlassesScanSheetView()
    }
    .sheet(isPresented: $showSettings) {
      SettingsView()
    }
    .sheet(isPresented: $wearablesVM.showGettingStartedSheet) {
      if #available(iOS 16.0, *) {
        GettingStartedSheetView(height: $sheetHeight)
          .presentationDetents([.height(sheetHeight)])
          .presentationDragIndicator(.visible)
      } else {
        GettingStartedSheetView(height: $sheetHeight)
      }
    }
    .onAppear {
      customGlasses.syncExistingConnection()
      edith.getVisualFrame = { customGlasses.latestCapturedImage }
      if settings.edithWakeWordEnabled {
        Task {
          await edith.startEDITH()
        }
      }
    }
    .onDisappear {
      edith.stopEDITH()
    }
  }
}

struct GettingStartedSheetView: View {
  @Environment(\.dismiss) var dismiss
  @Binding var height: CGFloat

  var body: some View {
    VStack(spacing: 24) {
      Text("Getting started")
        .font(.system(size: 18, weight: .semibold))
        .foregroundColor(.primary)

      VStack(spacing: 12) {
        TipItemView(
          resource: .videoIcon,
          text: "First, Camera Access needs permission to use your glasses camera."
        )
        TipItemView(
          resource: .tapIcon,
          text: "Capture photos by tapping the camera button."
        )
        TipItemView(
          resource: .smartGlassesIcon,
          text: "The capture LED lets others know when you're capturing content or going live."
        )
      }
      .padding(.bottom, 16)

      CustomButton(
        title: "Continue",
        style: .primary,
        isDisabled: false
      ) {
        dismiss()
      }
    }
    .padding(.all, 24)
    .background(
      GeometryReader { geo -> Color in
        DispatchQueue.main.async {
          height = geo.size.height
        }
        return Color.clear
      }
    )
  }
}

struct TipItemView: View {
  let resource: ImageResource
  let text: String

  var body: some View {
    HStack(alignment: .top, spacing: 12) {
      Image(resource)
        .resizable()
        .renderingMode(.template)
        .foregroundColor(.primary)
        .aspectRatio(contentMode: .fit)
        .frame(width: 24)
        .padding(.leading, 4)
        .padding(.top, 4)

      Text(text)
        .font(.system(size: 15))
        .foregroundColor(.primary)
        .fixedSize(horizontal: false, vertical: true)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }
}
