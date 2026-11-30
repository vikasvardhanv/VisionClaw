//
// CustomGlassesManager.swift
//
// ponytail: stand-in for the old custom-glasses driver, which needed the
// vendor Obj-C GlassesSDKWrapper that this app does not ship. It always
// reports `.disconnected`, so EDITHVoiceAssistant takes its iPhone-camera
// path. To bring custom glasses back, add the vendor SDK + bridging header
// and restore the full driver from branch `edith-legacy`.
//

import UIKit

public enum GlassesConnectionState: String {
  case disconnected = "Disconnected"
  case scanning = "Scanning for glasses..."
  case connecting = "Connecting to glasses..."
  case connected = "Connected"
  case error = "Error"
}

@MainActor
public final class CustomGlassesManager: ObservableObject {
  public static let shared = CustomGlassesManager()

  @Published public private(set) var state: GlassesConnectionState = .disconnected
  @Published public var latestCapturedImage: UIImage?
  public var isUserInitiatedCapture = false

  public func triggerAIPhotoCapture() {}
  public func startVideoRecording() {}
  public func stopVideoRecording() {}
}
