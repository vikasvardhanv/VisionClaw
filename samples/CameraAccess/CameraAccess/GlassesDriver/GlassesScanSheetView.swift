import SwiftUI
import CoreBluetooth

public struct GlassesScanSheetView: View {
  @Environment(\.dismiss) private var dismiss
  @ObservedObject private var glasses = CustomGlassesManager.shared
  @ObservedObject private var thor = ThorVisionClient.shared

  public init() {}

  public var body: some View {
    NavigationView {
      ZStack {
        Color(UIColor.systemBackground).edgesIgnoringSafeArea(.all)

        VStack(spacing: 16) {
          // Status Card
          VStack(spacing: 8) {
            HStack {
              Circle()
                .fill(glasses.state == .connected ? Color.green : (glasses.state == .scanning ? Color.orange : (glasses.state == .connecting ? Color.blue : Color.gray)))
                .frame(width: 10, height: 10)
              Text(glasses.state.rawValue)
                .font(.system(size: 15, weight: .semibold))
              Spacer()
              if glasses.batteryLevel >= 0 {
                HStack(spacing: 4) {
                  Image(systemName: glasses.isCharging ? "battery.100.bolt" : "battery.75")
                    .foregroundColor(glasses.batteryLevel < 20 ? .red : .green)
                  Text("\(glasses.batteryLevel)%")
                    .font(.system(size: 13, weight: .medium, design: .monospaced))
                }
              }
            }

            Text(glasses.statusMessage)
              .font(.system(size: 13))
              .foregroundColor(.secondary)
              .frame(maxWidth: .infinity, alignment: .leading)
          }
          .padding()
          .background(Color(UIColor.secondarySystemBackground))
          .cornerRadius(12)
          .padding(.horizontal)

          // Actions
          HStack(spacing: 12) {
            Button {
              if glasses.state == .scanning {
                glasses.stopScan()
              } else {
                glasses.startScan()
              }
            } label: {
              HStack {
                Image(systemName: glasses.state == .scanning ? "stop.fill" : "antenna.radiowaves.left.and.right")
                Text(glasses.state == .scanning ? "Stop Scan" : "Scan BLE")
              }
              .frame(maxWidth: .infinity)
              .padding(.vertical, 12)
              .background(Color.blue)
              .foregroundColor(.white)
              .cornerRadius(10)
            }

            Button {
              glasses.syncExistingConnection()
            } label: {
              HStack {
                Image(systemName: "arrow.triangle.2.circlepath")
                Text("Sync Paired")
              }
              .frame(maxWidth: .infinity)
              .padding(.vertical, 12)
              .background(Color.purple)
              .foregroundColor(.white)
              .cornerRadius(10)
            }

            if glasses.state == .connected {
              Button {
                glasses.triggerAIPhotoCapture()
              } label: {
                HStack {
                  Image(systemName: "camera.fill")
                  Text("Photo")
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .background(Color.green)
                .foregroundColor(.white)
                .cornerRadius(10)
              }
            }
          }
          .padding(.horizontal)

          // Discovered Devices List
          List {
            Section(header: Text("Available Bluetooth Peripherals")) {
              if glasses.discoveredDevices.isEmpty {
                Text(glasses.state == .scanning ? "Searching for glasses nearby..." : "No devices found. Tap 'Scan BLE'.")
                  .foregroundColor(.secondary)
                  .font(.system(size: 14))
              } else {
                ForEach(glasses.discoveredDevices) { device in
                  HStack {
                    VStack(alignment: .leading, spacing: 4) {
                      HStack(spacing: 6) {
                        Text(device.name)
                          .font(.system(size: 15, weight: .medium))
                        if device.isRecommended {
                          Text("SMART GLASSES")
                            .font(.system(size: 9, weight: .bold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(Color.green.opacity(0.15))
                            .foregroundColor(.green)
                            .cornerRadius(4)
                        }
                      }

                      HStack(spacing: 8) {
                        Text("RSSI: \(device.rssi) dBm")
                          .font(.system(size: 12, design: .monospaced))
                          .foregroundColor(.secondary)
                        Text("ID: \(device.uuid.uuidString.prefix(6))")
                          .font(.system(size: 11, design: .monospaced))
                          .foregroundColor(.secondary.opacity(0.8))
                      }
                    }

                    Spacer()

                    if glasses.isConnected(device: device) {
                      HStack(spacing: 6) {
                        Image(systemName: "checkmark.circle.fill")
                          .foregroundColor(.green)
                          .font(.system(size: 14))
                        Text("Paired")
                          .font(.system(size: 13, weight: .semibold))
                          .foregroundColor(.green)
                        Button("Disconnect") {
                          glasses.disconnect()
                        }
                        .buttonStyle(.bordered)
                        .tint(.red)
                        .controlSize(.small)
                      }
                    } else if glasses.state == .connecting && glasses.connectingUUID == device.uuid {
                      HStack(spacing: 6) {
                        ProgressView()
                          .scaleEffect(0.8)
                        Text("Pairing...")
                          .font(.system(size: 13))
                          .foregroundColor(.secondary)
                      }
                      .padding(.horizontal, 8)
                    } else {
                      Button("Connect") {
                        glasses.connect(to: device)
                      }
                      .buttonStyle(.borderedProminent)
                      .disabled(glasses.state == .connecting)
                    }
                  }
                  .padding(.vertical, 4)
                }
              }
            }

            if glasses.state == .connected {
              Section(header: Text("Hands-Free AI Vision Settings")) {
                Toggle(isOn: $glasses.autoContinuousCaptureEnabled) {
                  VStack(alignment: .leading, spacing: 2) {
                    Text("Auto Continuous AI Vision")
                      .font(.system(size: 15, weight: .medium))
                    Text("Automatically requests photos from glasses every 3.5s for live Thor detection")
                      .font(.system(size: 12))
                      .foregroundColor(.secondary)
                  }
                }
              }
            }

            // Latest Thor Analysis Section
            if let result = thor.lastResult {
              Section(header: Text("Thor Vision & Supervision Analysis")) {
                if let annotated = result.annotatedImage {
                  Image(uiImage: annotated)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .cornerRadius(8)
                    .frame(maxHeight: 220)
                }

                Text(result.summaryText)
                  .font(.system(size: 13, weight: .medium, design: .monospaced))
                  .foregroundColor(.primary)

                ForEach(result.detections) { det in
                  HStack {
                    Text(det.label.capitalized)
                      .font(.system(size: 13, weight: .semibold))
                    Spacer()
                    Text("\(Int(det.confidence * 100))% conf")
                      .font(.system(size: 12, design: .monospaced))
                      .foregroundColor(.secondary)
                  }
                }
              }
            }
          }
          .listStyle(.insetGrouped)

          if glasses.state == .connected {
            Button {
              dismiss()
            } label: {
              HStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill")
                Text("Glasses Connected — Enter Vision Mode")
              }
              .frame(maxWidth: .infinity)
              .padding(.vertical, 14)
              .background(Color.green)
              .foregroundColor(.white)
              .cornerRadius(12)
              .font(.system(size: 15, weight: .bold))
            }
            .padding(.horizontal)
            .padding(.bottom, 6)
          }
        }
      }
      .navigationTitle("Custom Smart Glasses")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .navigationBarLeading) {
          Menu {
            Button(role: .destructive) {
              glasses.forgetSavedGlasses()
            } label: {
              Label("Forget Saved Glasses", systemImage: "trash")
            }
          } label: {
            Image(systemName: "ellipsis.circle")
          }
        }

        ToolbarItem(placement: .navigationBarTrailing) {
          Button("Done") {
            dismiss()
          }
        }
      }
    }
    .onAppear {
      glasses.syncExistingConnection()
      if glasses.state == .disconnected {
        glasses.startScan()
      }
    }
  }
}
