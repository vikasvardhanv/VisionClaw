import AVFoundation
import UIKit

class IPhoneCameraManager: NSObject {
  private let captureSession = AVCaptureSession()
  private let videoOutput = AVCaptureVideoDataOutput()
  private let sessionQueue = DispatchQueue(label: "iphone-camera-session")
  private let context = CIContext(options: [.useSoftwareRenderer: false])
  private var isRunning = false
  private var isConfigured = false
  private var frameCount = 0

  var onFrameCaptured: ((UIImage) -> Void)?

  func start() {
    guard !isRunning else { return }
    sessionQueue.async { [weak self] in
      guard let self else { return }
      if !self.isConfigured {
        self.configureSession()
        self.isConfigured = true
      }
      self.captureSession.startRunning()
      self.isRunning = self.captureSession.isRunning
      NSLog("[iPhoneCamera] captureSession.startRunning() called, isRunning: %d", self.isRunning)
    }
  }

  func stop() {
    guard isRunning else { return }
    sessionQueue.async { [weak self] in
      self?.captureSession.stopRunning()
      self?.isRunning = false
      NSLog("[iPhoneCamera] captureSession stopped")
    }
  }

  private func configureSession() {
    captureSession.beginConfiguration()
    captureSession.sessionPreset = .medium

    // Add back camera input
    guard let camera = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
          let input = try? AVCaptureDeviceInput(device: camera) else {
      NSLog("[iPhoneCamera] Failed to access back camera")
      captureSession.commitConfiguration()
      return
    }

    if captureSession.canAddInput(input) {
      captureSession.addInput(input)
    }

    // Add video output
    videoOutput.videoSettings = [
      kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
    ]
    videoOutput.setSampleBufferDelegate(self, queue: sessionQueue)
    videoOutput.alwaysDiscardsLateVideoFrames = true

    if captureSession.canAddOutput(videoOutput) {
      captureSession.addOutput(videoOutput)
    }

    // Ensure portrait orientation
    if let connection = videoOutput.connection(with: .video) {
      if #available(iOS 17.0, *), connection.isVideoRotationAngleSupported(90) {
        connection.videoRotationAngle = 90
      } else if connection.isVideoOrientationSupported {
        connection.videoOrientation = .portrait
      }
    }

    captureSession.commitConfiguration()
    NSLog("[iPhoneCamera] Session configured successfully")
  }

  static func requestPermission() async -> Bool {
    let status = AVCaptureDevice.authorizationStatus(for: .video)
    switch status {
    case .authorized:
      return true
    case .notDetermined:
      return await AVCaptureDevice.requestAccess(for: .video)
    default:
      return false
    }
  }
}

// MARK: - AVCaptureVideoDataOutputSampleBufferDelegate

extension IPhoneCameraManager: AVCaptureVideoDataOutputSampleBufferDelegate {
  func captureOutput(
    _ output: AVCaptureOutput,
    didOutput sampleBuffer: CMSampleBuffer,
    from connection: AVCaptureConnection
  ) {
    guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

    let width = CVPixelBufferGetWidth(pixelBuffer)
    let height = CVPixelBufferGetHeight(pixelBuffer)
    let ciImage = CIImage(cvPixelBuffer: pixelBuffer)

    let finalCI: CIImage
    let renderRect: CGRect
    if width > height {
      // Camera sensor natively delivers landscape; rotate to upright portrait so YOLO sees objects right-side up
      finalCI = ciImage.oriented(.right)
      renderRect = CGRect(x: 0, y: 0, width: height, height: width)
    } else {
      finalCI = ciImage
      renderRect = CGRect(x: 0, y: 0, width: width, height: height)
    }

    guard let cgImage = context.createCGImage(finalCI, from: renderRect) else { return }
    let image = UIImage(cgImage: cgImage)

    frameCount += 1
    if frameCount == 1 || frameCount % 90 == 0 {
      NSLog("[iPhoneCamera] Delivered upright frame #%d (%dx%d)", frameCount, Int(image.size.width), Int(image.size.height))
    }

    onFrameCaptured?(image)
  }
}
