import Foundation
import CoreBluetooth
import UIKit
import Combine

public struct DiscoveredGlasses: Identifiable {
  public var id: String { uuid.uuidString }
  public let uuid: UUID
  public let name: String
  public let rssi: Int
  public let peripheral: CBPeripheral
  public var isConnected: Bool
  public var isRecommended: Bool
}

public enum GlassesConnectionState: String {
  case disconnected = "Disconnected"
  case scanning = "Scanning for glasses..."
  case connecting = "Connecting to glasses..."
  case connected = "Connected"
  case error = "Error"
}

@MainActor
public class CustomGlassesManager: NSObject, ObservableObject {
  public static let shared = CustomGlassesManager()

  @Published public var state: GlassesConnectionState = .disconnected
  @Published public var discoveredDevices: [DiscoveredGlasses] = []
  @Published public var connectedDeviceName: String = ""
  @Published public var connectingUUID: UUID? = nil
  @Published public var batteryLevel: Int = -1
  @Published public var isCharging: Bool = false
  @Published public var latestCapturedImage: UIImage?
  @Published public var latestThorSummary: String = ""
  @Published public var statusMessage: String = "Ready to connect custom smart glasses"
  @Published public var isRecordingVideo: Bool = false
  public var isUserInitiatedCapture: Bool = false
  @Published public var autoContinuousCaptureEnabled: Bool = false {
    didSet {
      if autoContinuousCaptureEnabled {
        startContinuousCapture()
      } else {
        stopContinuousCapture()
      }
    }
  }

  public var activePeripheralUUID: UUID? { activePeripheral?.identifier }

  private var centralManager: CBCentralManager!
  private var activePeripheral: CBPeripheral?
  private var scanTimer: Timer?
  private var connectTimeoutTimer: Timer?
  private var batteryTimer: Timer?
  private var continuousCaptureTimer: Timer?
  private var isRegisteringWithSDK: Bool = false

  // QiChen / HeyCyan smart glasses GATT Service UUIDs + standard BLE services
  private let targetServiceUUIDs = [
    CBUUID(string: "7905FFF0-B5CE-4E99-A40F-4B1E122D00D0"), // QiChen / HeyCyan main GATT
    CBUUID(string: "FEE7"),                                   // Tencent / QiChen sports
    CBUUID(string: "FEE1"),                                   // QiChen standard
    CBUUID(string: "180A"),                                   // Device Information Service
    CBUUID(string: "180F")                                    // Battery Service
  ]

  // Apple & standard non-glasses peripheral names to filter out
  private let nonGlassesNames = [
    "apple watch", "airpods", "iphone", "ipad", "macbook", "apple tv",
    "pencil", "beats", "homepod", "magic keyboard", "magic mouse", "magic trackpad", "airtag"
  ]

  private func isNonGlassesDevice(name: String) -> Bool {
    let lower = name.lowercased()
    return nonGlassesNames.contains { lower.contains($0) }
  }

  private func isLikelyGlassesName(name: String) -> Bool {
    let lower = name.lowercased()
    return lower.contains("lens") || lower.contains("cyan") || lower.contains("qc") ||
           lower.contains("glass") || lower.contains("smart") || lower.contains("audio") ||
           lower.contains("hey") || lower.contains("g1") || lower.contains("g2") ||
           lower.contains("vision")
  }

  override private init() {
    super.init()
    let options: [String: Any] = [
      CBCentralManagerOptionShowPowerAlertKey: true
    ]
    self.centralManager = CBCentralManager(delegate: self, queue: .main, options: options)
    setupNotifications()
  }

  private func setupNotifications() {
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(handleAIImageNotification(_:)),
      name: NSNotification.Name("GlassesSDKDidReceiveAIImageNotification"),
      object: nil
    )

    NotificationCenter.default.addObserver(
      self,
      selector: #selector(handleBatteryNotification(_:)),
      name: NSNotification.Name("GlassesSDKDidUpdateBatteryNotification"),
      object: nil
    )
  }

  // MARK: - Sync Existing / Paired Connection

  /// Synchronize with glasses already paired or connected at the iOS system level
  public func syncExistingConnection() {
    guard centralManager.state == .poweredOn else { return }

    NSLog("[CustomGlasses] Syncing with iPhone system-connected Bluetooth devices...")

    var candidates: [CBPeripheral] = []

    // 1. Query iOS for peripherals already connected with QiChen target services
    let connected = centralManager.retrieveConnectedPeripherals(withServices: targetServiceUUIDs)
    for p in connected {
      let name = p.name ?? ""
      if !isNonGlassesDevice(name: name) && !candidates.contains(where: { $0.identifier == p.identifier }) {
        candidates.append(p)
      }
    }

    // 2. Check previously verified UUID stored in UserDefaults
    if let savedUUIDStr = UserDefaults.standard.string(forKey: "LastConnectedGlassesUUID"),
       let savedUUID = UUID(uuidString: savedUUIDStr) {
      let known = centralManager.retrievePeripherals(withIdentifiers: [savedUUID])
      for p in known {
        let name = p.name ?? ""
        if !isNonGlassesDevice(name: name) && !candidates.contains(where: { $0.identifier == p.identifier }) {
          candidates.append(p)
        }
      }
    }

    // Add found devices to discoveredDevices list with clear "(Paired in iOS)" note
    for p in candidates {
      let rawName = p.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      let dispName = rawName.isEmpty ? "Smart Glasses" : rawName
      if !discoveredDevices.contains(where: { $0.uuid == p.identifier }) {
        discoveredDevices.append(
          DiscoveredGlasses(
            uuid: p.identifier,
            name: "\(dispName) (Paired in iOS)",
            rssi: -45,
            peripheral: p,
            isConnected: p.state == .connected,
            isRecommended: isLikelyGlassesName(name: dispName)
          )
        )
      }
    }

    // Only auto-connect if we have a saved UUID matching a currently connected peripheral
    if state != .connected,
       let savedUUIDStr = UserDefaults.standard.string(forKey: "LastConnectedGlassesUUID"),
       let target = candidates.first(where: { $0.identifier.uuidString == savedUUIDStr && $0.state == .connected }) {
      NSLog("[CustomGlasses] Reconnecting to previously verified glasses: %@", target.name ?? "Glasses")
      bindAndConnect(peripheral: target)
    } else if state == .connecting && (activePeripheral == nil || activePeripheral?.state != .connecting) {
      state = .disconnected
      statusMessage = "Select your glasses below to connect"
    }
  }

  // MARK: - Scan

  public func startScan(timeout: TimeInterval = 20) {
    guard centralManager.state == .poweredOn else {
      statusMessage = "Bluetooth is not powered on"
      state = .error
      return
    }

    discoveredDevices.removeAll()
    state = .scanning
    statusMessage = "Scanning for nearby smart glasses..."

    // Check system-connected / already-paired glasses first
    syncExistingConnection()

    centralManager.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])

    scanTimer?.invalidate()
    scanTimer = Timer.scheduledTimer(withTimeInterval: timeout, repeats: false) { [weak self] _ in
      Task { @MainActor [weak self] in
        self?.stopScan()
      }
    }
  }

  public func stopScan() {
    scanTimer?.invalidate()
    scanTimer = nil
    if centralManager.isScanning {
      centralManager.stopScan()
    }
    if state == .scanning {
      state = activePeripheral != nil && activePeripheral?.state == .connected ? .connected : .disconnected
      statusMessage = discoveredDevices.isEmpty ? "No smart glasses found nearby" : "Found \(discoveredDevices.count) device(s)"
    }
  }

  // MARK: - Connect

  public func connect(to device: DiscoveredGlasses) {
    bindAndConnect(peripheral: device.peripheral)
  }

  public func bindAndConnect(peripheral: CBPeripheral) {
    stopScan()
    connectTimeoutTimer?.invalidate()

    state = .connecting
    connectingUUID = peripheral.identifier
    let rawName = peripheral.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let name = rawName.isEmpty ? "Smart Glasses" : rawName
    statusMessage = "Connecting to \(name)..."
    activePeripheral = peripheral
    activePeripheral?.delegate = self

    // 8-second safety timeout
    connectTimeoutTimer = Timer.scheduledTimer(withTimeInterval: 8.0, repeats: false) { [weak self, peripheral] _ in
      Task { @MainActor [weak self] in
        guard let self else { return }
        if self.state == .connecting {
          NSLog("[CustomGlasses] Connection to %@ timed out after 8s", peripheral.name ?? "Glasses")
          self.centralManager.cancelPeripheralConnection(peripheral)
          self.state = .disconnected
          self.connectingUUID = nil
          self.activePeripheral = nil
          self.statusMessage = "Connection timed out. Ensure glasses are turned on and nearby."
        }
      }
    }

    // Connect via CoreBluetooth
    var opts: [String: Any] = [CBConnectPeripheralOptionNotifyOnDisconnectionKey: true]
    if #available(iOS 13.0, *) {
      opts[CBConnectPeripheralOptionEnableTransportBridgingKey] = true
      opts[CBConnectPeripheralOptionRequiresANCS] = true
    }
    centralManager.connect(peripheral, options: opts)

    // If peripheral is already connected at OS level, register with QCSDK immediately
    if peripheral.state == .connected {
      connectedDeviceName = name
      if !isRegisteringWithSDK {
        registerPeripheralWithSDK(peripheral: peripheral)
      }
    }
  }

  public func isConnected(device: DiscoveredGlasses) -> Bool {
    if state == .connected {
      if let active = activePeripheral, active.identifier == device.uuid {
        return true
      }
      if device.peripheral.state == .connected {
        return true
      }
    }
    return false
  }

  private func registerPeripheralWithSDK(peripheral: CBPeripheral) {
    guard !isRegisteringWithSDK else {
      NSLog("[CustomGlasses] Already registering with SDK, ignoring duplicate call")
      return
    }
    isRegisteringWithSDK = true
    statusMessage = "Pairing with glasses driver..."

    // Only unregister if changing away from a different active peripheral
    if let current = activePeripheral, current.identifier != peripheral.identifier {
      GlassesSDKWrapper.shared().unregisterPeripheral(current)
    }

    GlassesSDKWrapper.shared().registerPeripheral(peripheral) { [weak self] success in
      Task { @MainActor [weak self] in
        guard let self else { return }
        self.isRegisteringWithSDK = false
        self.connectTimeoutTimer?.invalidate()
        self.connectTimeoutTimer = nil
        self.connectingUUID = nil

        if success {
          self.state = .connected
          let rawName = peripheral.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
          self.connectedDeviceName = rawName.isEmpty ? "Smart Glasses" : rawName
          self.statusMessage = "Connected to \(self.connectedDeviceName)"

          // Save confirmed UUID
          UserDefaults.standard.set(peripheral.identifier.uuidString, forKey: "LastConnectedGlassesUUID")

          // Allow GATT discovery (OdmNotifyRetrieveFinish) to settle before querying battery
          DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self, peripheral] in
            GlassesSDKWrapper.shared().setupDateTime { _ in }
            GlassesSDKWrapper.shared().getDeviceBattery { level, charging in
              Task { @MainActor [weak self] in
                self?.batteryLevel = level
                self?.isCharging = charging
              }
            }
          }
        } else {
          NSLog("[CustomGlasses] QCSDK rejected peripheral: %@", peripheral.name ?? "")
          self.centralManager.cancelPeripheralConnection(peripheral)
          self.activePeripheral = nil
          self.state = .disconnected
          self.statusMessage = "\(peripheral.name ?? "Device") is not a recognized smart glasses peripheral"
        }
      }
    }
  }

  public func disconnect() {
    stopContinuousCapture()
    connectTimeoutTimer?.invalidate()
    connectTimeoutTimer = nil
    connectingUUID = nil
    batteryTimer?.invalidate()
    batteryTimer = nil
    isRegisteringWithSDK = false
    if let p = activePeripheral {
      GlassesSDKWrapper.shared().unregisterPeripheral(p)
      centralManager.cancelPeripheralConnection(p)
    }
    activePeripheral = nil
    state = .disconnected
    connectedDeviceName = ""
    batteryLevel = -1
    statusMessage = "Glasses disconnected"
  }

  public func forgetSavedGlasses() {
    disconnect()
    UserDefaults.standard.removeObject(forKey: "LastConnectedGlassesUUID")
    statusMessage = "Saved glasses reset"
  }

  // MARK: - Photo Capture

  public func triggerAIPhotoCapture() {
    guard state == .connected else {
      statusMessage = "Glasses not connected"
      return
    }

    statusMessage = "Capturing photo from glasses..."
    // Mode 6 = QCOperatorDeviceModeAIPhoto in QCSDK
    GlassesSDKWrapper.shared().setDeviceMode(6) { [weak self] success, code in
      Task { @MainActor [weak self] in
        if success {
          self?.statusMessage = "Photo requested from glasses camera..."
        } else {
          self?.statusMessage = "Glasses busy (code: \(code))"
        }
      }
    }
  }

  public func startContinuousCapture() {
    stopContinuousCapture()
    guard state == .connected else { return }
    statusMessage = "Auto AI Glasses Vision Active"
    continuousCaptureTimer = Timer.scheduledTimer(withTimeInterval: 3.5, repeats: true) { [weak self] _ in
      Task { @MainActor [weak self] in
        guard let self, self.state == .connected, self.autoContinuousCaptureEnabled else {
          self?.stopContinuousCapture()
          return
        }
        self.triggerAIPhotoCapture()
      }
    }
    // Fire initial capture
    triggerAIPhotoCapture()
  }

  public func stopContinuousCapture() {
    continuousCaptureTimer?.invalidate()
    continuousCaptureTimer = nil
  }

  // MARK: - Video Recording Controls

  public func startVideoRecording(completion: ((Bool) -> Void)? = nil) {
    guard state == .connected else {
      statusMessage = "Glasses not connected"
      completion?(false)
      return
    }

    statusMessage = "Starting video recording on glasses..."
    // Mode 2 = QCOperatorDeviceModeVideo
    GlassesSDKWrapper.shared().setDeviceMode(2) { [weak self] success, code in
      Task { @MainActor [weak self] in
        guard let self = self else { return }
        if success {
          self.isRecordingVideo = true
          self.statusMessage = "Glasses recording video"
          NSLog("[CustomGlasses] Video recording started successfully")
        } else {
          self.statusMessage = "Glasses busy recording (code: \(code))"
          NSLog("[CustomGlasses] Video recording start failed with code: %ld", code)
        }
        completion?(success)
      }
    }
  }

  public func stopVideoRecording(completion: ((Bool) -> Void)? = nil) {
    guard state == .connected else {
      isRecordingVideo = false
      completion?(false)
      return
    }

    statusMessage = "Stopping video recording..."
    // Mode 3 = QCOperatorDeviceModeVideoStop
    GlassesSDKWrapper.shared().setDeviceMode(3) { [weak self] success, code in
      Task { @MainActor [weak self] in
        guard let self = self else { return }
        self.isRecordingVideo = false
        if success {
          self.statusMessage = "Video recording stopped and saved to glasses"
          NSLog("[CustomGlasses] Video recording stopped successfully")
        } else {
          self.statusMessage = "Failed to stop video (code: \(code))"
          NSLog("[CustomGlasses] Video recording stop returned code: %ld", code)
        }
        completion?(success)
      }
    }
  }

  // MARK: - Notification Handlers

  @objc private func handleAIImageNotification(_ notif: Notification) {
    Task { @MainActor [weak self] in
      guard let self else { return }
      guard let userInfo = notif.userInfo,
            let data = userInfo[GlassesSDKImageDataKey] as? Data ?? userInfo["imageData"] as? Data,
            let image = UIImage(data: data) else {
        NSLog("[CustomGlasses] Received invalid AI image payload")
        return
      }

      NSLog("[CustomGlasses] Received AI photo from glasses (%ld bytes, %dx%d)",
            data.count, Int(image.size.width), Int(image.size.height))
      self.latestCapturedImage = image

      // Only save to Camera Roll when explicitly requested by user (e.g. 'take a photo' command or shutter button)
      if self.isUserInitiatedCapture {
        self.isUserInitiatedCapture = false
        UIImageWriteToSavedPhotosAlbum(image, nil, nil, nil)
        NSLog("[CustomGlasses] Saved explicit user photo to iOS Camera Roll")
      }
      NotificationCenter.default.post(name: NSNotification.Name("GlassesDidCapturePhoto"), object: image)

      self.statusMessage = "Analyzing photo (\(Int(image.size.width))x\(Int(image.size.height))) with Thor..."

      // Forward directly into Thor Vision
      do {
        let result = try await ThorVisionClient.shared.analyze(image: image, returnAnnotated: true)
        if let annotated = result.annotatedImage {
          self.latestCapturedImage = annotated
        }
        self.latestThorSummary = result.summaryText
        self.statusMessage = result.summaryText
        NSLog("[ThorVision] Analysis completed: %@", result.summaryText)
      } catch {
        NSLog("[ThorVision] Analysis error: %@", error.localizedDescription)
        self.latestThorSummary = "Thor error: \(error.localizedDescription)"
        self.statusMessage = "Thor error: \(error.localizedDescription)"
      }
    }
  }

  @objc private func handleBatteryNotification(_ notif: Notification) {
    Task { @MainActor [weak self] in
      guard let self, let userInfo = notif.userInfo else { return }
      if let level = userInfo[GlassesSDKBatteryLevelKey] as? Int ?? userInfo["batteryLevel"] as? Int {
        self.batteryLevel = level
      }
      if let chg = userInfo[GlassesSDKChargingKey] as? Bool ?? userInfo["charging"] as? Bool {
        self.isCharging = chg
      }
    }
  }
}

// MARK: - CBCentralManagerDelegate

extension CustomGlassesManager: @preconcurrency CBCentralManagerDelegate {
  public func centralManagerDidUpdateState(_ central: CBCentralManager) {
    switch central.state {
    case .poweredOn:
      statusMessage = "Bluetooth Ready"
      syncExistingConnection()
    case .poweredOff:
      statusMessage = "Bluetooth Powered Off"
      state = .error
    case .unauthorized:
      statusMessage = "Bluetooth Permission Denied"
      state = .error
    default:
      statusMessage = "Bluetooth Unavailable"
      state = .error
    }
  }

  public func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String: Any], rssi RSSI: NSNumber) {
    let rawName = peripheral.name ?? (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? ""
    let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)

    // Skip unnamed or Apple accessories
    if name.isEmpty || isNonGlassesDevice(name: name) {
      return
    }

    let serviceUUIDs = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []
    let hasTargetUUID = serviceUUIDs.contains { uuid in targetServiceUUIDs.contains(uuid) }
    let isRecommended = hasTargetUUID || isLikelyGlassesName(name: name)

    if !discoveredDevices.contains(where: { $0.uuid == peripheral.identifier }) {
      let item = DiscoveredGlasses(
        uuid: peripheral.identifier,
        name: name,
        rssi: RSSI.intValue,
        peripheral: peripheral,
        isConnected: peripheral.state == .connected,
        isRecommended: isRecommended
      )
      // Insert recommended devices at top
      if isRecommended {
        discoveredDevices.insert(item, at: 0)
      } else {
        discoveredDevices.append(item)
      }
      statusMessage = "Found \(name)"
    }
  }

  public func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
    NSLog("[CustomGlasses] BLE Connected to %@", peripheral.name ?? "Glasses")
    activePeripheral = peripheral
    let rawName = peripheral.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    connectedDeviceName = rawName.isEmpty ? "Smart Glasses" : rawName

    // Only register with QCSDK if not already in progress
    if !isRegisteringWithSDK {
      registerPeripheralWithSDK(peripheral: peripheral)
    }
  }

  public func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
    connectTimeoutTimer?.invalidate()
    connectTimeoutTimer = nil
    connectingUUID = nil
    activePeripheral = nil
    state = .error
    statusMessage = "Connection failed: \(error?.localizedDescription ?? "Unknown error")"
  }

  public func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
    disconnect()
  }
}

// MARK: - CBPeripheralDelegate

extension CustomGlassesManager: @preconcurrency CBPeripheralDelegate {
  public func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
    // Services handled by QCSDK
  }
}
