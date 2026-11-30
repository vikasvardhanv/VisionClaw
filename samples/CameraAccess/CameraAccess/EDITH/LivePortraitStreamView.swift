//
// LivePortraitStreamView.swift
// VisionClaw - Real-Time Animated Avatar from Thor LivePortrait GPU
//
// Receives animated JPEG frames from Thor's LivePortrait server
// and renders them at 25 FPS for true lip-synced avatar animation.
// Falls back to the static EDITHAvatarFaceView when LivePortrait is offline.
//

import SwiftUI
import UIKit

/// Manages the LivePortrait frame buffer and playback from Thor GPU.
@MainActor
public class LivePortraitFramePlayer: ObservableObject {
  public static let shared = LivePortraitFramePlayer()

  @Published public var currentFrame: UIImage?
  @Published public var isPlaying: Bool = false
  @Published public var isConnected: Bool = false
  @Published public var frameCount: Int = 0

  private var frameBuffer: [UIImage] = []
  private var playbackIndex: Int = 0
  private var playbackTimer: Timer?
  private let targetFPS: Double = 25.0

  /// Queue a set of base64-encoded JPEG frames for synchronized playback.
  public func queueFrames(_ base64Frames: [String], fps: Int = 25) {
    var decoded: [UIImage] = []
    for b64 in base64Frames {
      if let data = Data(base64Encoded: b64),
         let img = UIImage(data: data) {
        decoded.append(img)
      }
    }
    guard !decoded.isEmpty else { return }

    frameBuffer = decoded
    frameCount = decoded.count
    playbackIndex = 0
    isConnected = true

    startPlayback(fps: Double(fps))
  }

  /// Start frame-by-frame playback at the target FPS.
  private func startPlayback(fps: Double) {
    stopPlayback()
    isPlaying = true
    let interval = 1.0 / fps

    playbackTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
      Task { @MainActor in
        guard let self = self else { return }
        guard !self.frameBuffer.isEmpty else {
          self.stopPlayback()
          return
        }

        self.currentFrame = self.frameBuffer[self.playbackIndex]
        self.playbackIndex += 1

        if self.playbackIndex >= self.frameBuffer.count {
          self.stopPlayback()
        }
      }
    }
    // Ensure timer fires during scroll/tracking events
    if let timer = playbackTimer {
      RunLoop.main.add(timer, forMode: .common)
    }
  }

  /// Stop playback and clear state.
  public func stopPlayback() {
    playbackTimer?.invalidate()
    playbackTimer = nil
    isPlaying = false
  }

  /// Show a single static frame (for idle state).
  public func showStaticFrame(_ image: UIImage) {
    stopPlayback()
    currentFrame = image
    isConnected = true
  }
}

/// SwiftUI view that displays the live-animated portrait from Thor LivePortrait.
/// When LivePortrait frames are available, renders them at 25 FPS.
/// Falls back to the static neutral portrait when no stream is active.
public struct LivePortraitStreamView: View {
  @ObservedObject var player = LivePortraitFramePlayer.shared
  @ObservedObject var edith = EDITHVoiceAssistant.shared

  public var size: CGFloat = 220

  // Idle breathing animation
  @State private var breathingOffset: CGFloat = 0.0

  public init(size: CGFloat = 220) {
    self.size = size
  }

  // Fallback neutral image
  private var neutralImage: UIImage? {
    if let img = UIImage(named: "edithCoworkerNeutral") { return img }
    if let path = Bundle.main.path(forResource: "edith_neutral", ofType: "jpg"),
       let img = UIImage(contentsOfFile: path) { return img }
    return nil
  }

  public var body: some View {
    ZStack {
      // Animated or Fallback Portrait
      if let frame = player.currentFrame, player.isConnected {
        // LivePortrait animated frame
        Image(uiImage: frame)
          .resizable()
          .aspectRatio(contentMode: .fill)
          .transition(.opacity)
      } else if let neutral = neutralImage {
        // Fallback static portrait
        Image(uiImage: neutral)
          .resizable()
          .aspectRatio(contentMode: .fill)
      } else {
        Rectangle()
          .fill(Color(red: 0.1, green: 0.12, blue: 0.16))
      }

      // Vignette overlay
      LinearGradient(
        gradient: Gradient(colors: [
          Color.black.opacity(0.3),
          Color.clear,
          Color.black.opacity(0.6),
        ]),
        startPoint: .top,
        endPoint: .bottom
      )

      // Status overlay
      VStack {
        HStack {
          // LivePortrait connection badge
          HStack(spacing: 4) {
            Circle()
              .fill(player.isPlaying ? Color.green : (player.isConnected ? Color.cyan : Color.gray))
              .frame(width: 6, height: 6)
            Text(statusText)
              .font(.system(size: 8, weight: .bold, design: .monospaced))
              .foregroundColor(.white)
          }
          .padding(.horizontal, 6)
          .padding(.vertical, 3)
          .background(Color.black.opacity(0.6))
          .cornerRadius(6)

          Spacer()

          if player.isPlaying {
            HStack(spacing: 3) {
              Image(systemName: "waveform")
                .font(.system(size: 8))
              Text("LIVE \(player.frameCount)f")
                .font(.system(size: 8, weight: .bold, design: .monospaced))
            }
            .foregroundColor(.green.opacity(0.9))
            .padding(.horizontal, 5)
            .padding(.vertical, 2.5)
            .background(Color.black.opacity(0.55))
            .cornerRadius(4)
          }
        }
        .padding(.horizontal, 10)
        .padding(.top, 8)

        Spacer()
      }
    }
    .offset(y: breathingOffset)
    .cornerRadius(14)
    .onAppear {
      withAnimation(Animation.easeInOut(duration: 3.2).repeatForever(autoreverses: true)) {
        breathingOffset = -2.0
      }
    }
  }

  private var statusText: String {
    if player.isPlaying { return "LIVEPORTRAIT" }
    if player.isConnected { return "CONNECTED" }
    return "STATIC"
  }
}
