// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import AVFoundation
import CallKit
import CryptoKit
import Flutter
import ImageIO
import Photos
import PushKit
import Security
import UIKit
import UserNotifications
import WebRTC

/// Encrypted OS-callback projection, never a second source of domain policy.
/// The independent AES key is ThisDeviceOnly; only ciphertext enters defaults.
struct NativeBlockedPeerProjection {
  private let defaults: UserDefaults
  private let keyProvider: (Bool) throws -> Data
  private let synchronize: () -> Bool
  private let legacy = "peerlink.blocked_peers.native.v1"
  private let sealed = "peerlink.blocked_peers.native.sealed.v1"
  private let aad = Data("peerlink.native.blocked-peers.v1".utf8)

  init(defaults: UserDefaults = .standard, keyProvider: ((Bool) throws -> Data)? = nil,
    synchronize: (() -> Bool)? = nil) {
    self.defaults = defaults
    self.keyProvider = keyProvider ?? Self.platformKey
    self.synchronize = synchronize ?? { defaults.synchronize() }
  }

  private static func unavailable() -> NSError {
    NSError(domain: "PeerLinkNativeStorage", code: 1)
  }

  private static func platformKey(create: Bool) throws -> Data {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: "org.simplegear.peerlink.native-projection",
      kSecAttrAccount as String: "blocked-peers-v1",
    ]
    var read = query
    read[kSecReturnData as String] = true
    read[kSecMatchLimit as String] = kSecMatchLimitOne
    var result: CFTypeRef?
    let status = SecItemCopyMatching(read as CFDictionary, &result)
    if status == errSecSuccess, let bytes = result as? Data, bytes.count == 32 { return bytes }
    guard status == errSecItemNotFound, create else { throw unavailable() }
    var bytes = Data(count: 32)
    let generated = bytes.withUnsafeMutableBytes {
      SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!)
    }
    guard generated == errSecSuccess else { throw unavailable() }
    var insert = query
    insert[kSecValueData as String] = bytes
    insert[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    let inserted = SecItemAdd(insert as CFDictionary, nil)
    if inserted == errSecDuplicateItem { return try platformKey(create: false) }
    guard inserted == errSecSuccess else { throw unavailable() }
    return bytes
  }

  func read() throws -> [String] {
    // Retry a failed defaults flush before trusting its process-local view.
    // An unavailable policy must never become an empty allow-list on read-back.
    guard synchronize() else { throw Self.unavailable() }
    if let data = defaults.data(forKey: sealed) {
      guard data.count <= 1024 * 1024 + 28 else { throw Self.unavailable() }
      let key = try keyProvider(false)
      guard key.count == 32 else { throw Self.unavailable() }
      let plain = try AES.GCM.open(AES.GCM.SealedBox(combined: data),
        using: SymmetricKey(data: key), authenticating: aad)
      let peers = try JSONDecoder().decode([String].self, from: plain)
      guard peers.count <= 10000 else { throw Self.unavailable() }
      // A previous interrupted migration may have left the legacy entry alive.
      if defaults.object(forKey: legacy) != nil {
        guard let old = defaults.stringArray(forKey: legacy), Set(old) == Set(peers) else {
          throw Self.unavailable()
        }
        defaults.removeObject(forKey: legacy)
        guard synchronize() else { throw Self.unavailable() }
      }
      return peers
    }
    guard defaults.object(forKey: sealed) == nil else { throw Self.unavailable() }
    guard defaults.object(forKey: legacy) != nil else { return [] }
    guard let peers = defaults.stringArray(forKey: legacy) else { throw Self.unavailable() }
    try persist(peers, create: true)
    return peers
  }

  func write(_ peers: [String]) throws {
    _ = try read() // Authenticate an existing projection before replacement.
    try persist(peers, create: defaults.object(forKey: sealed) == nil)
  }

  private func persist(_ peers: [String], create: Bool) throws {
    guard peers.count <= 10000 else { throw Self.unavailable() }
    let plain = try JSONEncoder().encode(peers)
    guard plain.count <= 1024 * 1024 else { throw Self.unavailable() }
    let bytes = try keyProvider(create)
    guard bytes.count == 32 else { throw Self.unavailable() }
    let key = SymmetricKey(data: bytes)
    let box = try AES.GCM.seal(plain, using: key, authenticating: aad)
    guard let data = box.combined,
      try AES.GCM.open(box, using: key, authenticating: aad) == plain else { throw Self.unavailable() }
    defaults.set(data, forKey: sealed)
    guard synchronize(), defaults.data(forKey: sealed) == data else { throw Self.unavailable() }
    defaults.removeObject(forKey: legacy)
    guard synchronize() else { throw Self.unavailable() }
  }
}

final class AccessControlChannel {
  static let shared = AccessControlChannel()

  private let methodChannelName = "peerlink/access_control/methods"
  private let projection = NativeBlockedPeerProjection()
  private var methodChannel: FlutterMethodChannel?
  private weak var controller: FlutterViewController?

  private init() {}

  func configure(rootViewController: UIViewController?) {
    guard let controller = rootViewController as? FlutterViewController,
      self.controller !== controller
    else {
      return
    }

    methodChannel?.setMethodCallHandler(nil)
    self.controller = controller
    methodChannel = FlutterMethodChannel(
      name: methodChannelName,
      binaryMessenger: controller.binaryMessenger
    )
    do {
      _ = try projection.read()
    } catch {
      NSLog("[AccessControl] native access policy unavailable")
    }
    methodChannel?.setMethodCallHandler { [weak self] call, result in
      guard let self else {
        result(nil)
        return
      }
      switch call.method {
      case "syncBlockedPeers":
        let peers = (call.arguments as? [String])?
          .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
          .filter { !$0.isEmpty } ?? []
        do {
          try self.projection.write(peers)
          result(nil)
        } catch {
          result(FlutterError(code: "native_storage_unavailable",
            message: "Native access policy unavailable", details: nil))
        }
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  func isBlocked(peerId: String) -> Bool {
    let normalized = peerId.trimmingCharacters(in: .whitespacesAndNewlines)
    if normalized.isEmpty {
      return false
    }
    do {
      return try projection.read().contains(normalized)
    } catch {
      NSLog("[AccessControl] native access policy unavailable")
      return true
    }
  }
}

final class DeepLinkChannel: NSObject, FlutterStreamHandler {
  static let shared = DeepLinkChannel()

  private let methodChannelName = "peerlink/deep_links/methods"
  private let eventChannelName = "peerlink/deep_links/events"
  private var methodChannel: FlutterMethodChannel?
  private var eventChannel: FlutterEventChannel?
  private var eventSink: FlutterEventSink?
  private var initialLink: String?
  private var pendingLink: String?

  private override init() {
    super.init()
  }

  func configure(rootViewController: UIViewController?) {
    guard methodChannel == nil,
      let controller = rootViewController as? FlutterViewController
    else {
      return
    }

    methodChannel = FlutterMethodChannel(
      name: methodChannelName,
      binaryMessenger: controller.binaryMessenger
    )
    methodChannel?.setMethodCallHandler { [weak self] call, result in
      guard call.method == "getInitialLink" else {
        result(FlutterMethodNotImplemented)
        return
      }
      result(self?.initialLink)
    }

    eventChannel = FlutterEventChannel(
      name: eventChannelName,
      binaryMessenger: controller.binaryMessenger
    )
    eventChannel?.setStreamHandler(self)
  }

  @discardableResult
  func handle(url: URL) -> Bool {
    guard isSupportedDeepLink(url) else {
      return false
    }
    let link = url.absoluteString
    if initialLink == nil {
      initialLink = link
    }
    if let eventSink = eventSink {
      eventSink(link)
    } else {
      pendingLink = link
    }
    return true
  }

  private func isSupportedDeepLink(_ url: URL) -> Bool {
    if url.scheme == "peerlink",
      (url.host == "invite" || url.host == "pair" || url.host == "config" || url.host == "call")
    {
      return true
    }
    if url.scheme == "https",
      (url.host == "simplegear.org" || url.host == "simplegear-org.github.io"),
      (url.pathComponents.contains("invite")
        || url.pathComponents.contains("i")
        || url.pathComponents.contains("pair")
        || url.pathComponents.contains("config"))
    {
      return true
    }
    return false
  }

  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink)
    -> FlutterError?
  {
    eventSink = events
    if let pendingLink = pendingLink {
      events(pendingLink)
      self.pendingLink = nil
    }
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    eventSink = nil
    return nil
  }
}

/// Process audio-session seam. Calls own proximity routing only for their
/// bounded lifetime; media restores playback without overriding headphones.
final class MediaAudioChannel: NSObject, FlutterStreamHandler {
  static let shared = MediaAudioChannel()
  private var channel: FlutterMethodChannel?
  private var observations: [NSObjectProtocol] = []
  private var callAudioActive = false
  private var speakerRequested = false
  private var proximityRequested = false
  private var proximitySessionId: String?
  private var proximityEvents: FlutterEventChannel?
  private var proximitySink: FlutterEventSink?
  private let callObserver = CXCallObserver()

  private override init() { super.init() }

  func configure(rootViewController: UIViewController?) {
    guard channel == nil, let controller = rootViewController as? FlutterViewController else { return }
    let channel = FlutterMethodChannel(name: "peerlink/media_audio/methods", binaryMessenger: controller.binaryMessenger)
    self.channel = channel
    let events = FlutterEventChannel(name: "peerlink/call_proximity/events", binaryMessenger: controller.binaryMessenger)
    proximityEvents = events
    events.setStreamHandler(self)
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self else { result(FlutterError(code: "audio_unavailable", message: "Audio unavailable", details: nil)); return }
      do {
        switch call.method {
        case "preparePlayback":
          guard !self.callAudioActive, !self.callObserver.calls.contains(where: { !$0.hasEnded }) else {
            result(FlutterError(code: "audio_busy", message: "Call audio is active", details: nil)); return
          }
          try self.preparePlayback()
        case "setCallSpeaker":
          guard let args = call.arguments as? [String: Any], let enabled = args["enabled"] as? Bool else {
            result(FlutterError(code: "invalid_args", message: "Speaker preference required", details: nil)); return
          }
          self.callAudioActive = true
          self.speakerRequested = enabled
          self.observeCallRoute()
          try self.applyCallRoute()
        case "setCallProximityMonitoring":
          let args = call.arguments as? [String: Any] ?? [:]
          let enabled = args["enabled"] as? Bool ?? false
          if enabled {
            guard let sessionId = args["sessionId"] as? String, !sessionId.isEmpty else {
              result(FlutterError(code: "invalid_args", message: "Call session required", details: nil)); return
            }
            self.proximitySessionId = sessionId
          } else { self.proximitySessionId = nil }
          self.proximityRequested = enabled
          if self.callAudioActive { self.observeCallRoute() }
          self.emitProximity()
        case "endCallAudio":
          self.callAudioActive = false
          self.proximityRequested = false
          self.proximitySessionId = nil
          self.stopObserving()
          // CallKit owns deactivation; the next media play explicitly requests
          // playback. Do not race its didDeactivate callback during teardown.
        default: result(FlutterMethodNotImplemented); return
        }
        result(nil)
      } catch {
        result(FlutterError(code: "audio_unavailable", message: "Audio routing unavailable", details: nil))
      }
    }
  }

  private func preparePlayback() throws {
    let rtc = RTCAudioSession.sharedInstance()
    rtc.lockForConfiguration()
    defer { rtc.unlockForConfiguration() }
    let session = AVAudioSession.sharedInstance()
    // Playback's built-in route is the loudspeaker. System external routes
    // (Bluetooth, wired headphones, AirPlay) remain selected by iOS.
    try session.setCategory(.playback, mode: .default, options: [])
    try session.setActive(true)
  }

  private func observeCallRoute() {
    UIDevice.current.isProximityMonitoringEnabled = proximityRequested || !speakerRequested
    guard observations.isEmpty else { return }
    for name in [UIDevice.proximityStateDidChangeNotification, AVAudioSession.routeChangeNotification] {
      observations.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        guard let self, self.callAudioActive else { return }
        do { try self.applyCallRoute() } catch { NSLog("[audio] call route unavailable") }
        self.emitProximity()
      })
    }
  }

  private func emitProximity() {
    guard proximityRequested, let sessionId = proximitySessionId else { return }
    proximitySink?(["sessionId": sessionId, "near": UIDevice.current.proximityState])
  }

  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    proximitySink = events
    emitProximity()
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    proximitySink = nil
    proximityRequested = false
    proximitySessionId = nil
    if callAudioActive { observeCallRoute() }
    return nil
  }

  private func applyCallRoute() throws {
    let rtc = RTCAudioSession.sharedInstance()
    rtc.lockForConfiguration()
    defer { rtc.unlockForConfiguration() }
    let session = AVAudioSession.sharedInstance()
    guard session.category == .playAndRecord else { return }
    let external = session.currentRoute.outputs.contains { $0.portType != .builtInSpeaker && $0.portType != .builtInReceiver }
    if external { return }
    let speaker = speakerRequested
    var options = session.categoryOptions
    if speaker { options.insert(.defaultToSpeaker) } else { options.remove(.defaultToSpeaker) }
    if options != session.categoryOptions {
      try session.setCategory(.playAndRecord, mode: session.mode, options: options)
    }
    let alreadyRouted = session.currentRoute.outputs.contains { $0.portType == (speaker ? .builtInSpeaker : .builtInReceiver) }
    if !alreadyRouted { try session.overrideOutputAudioPort(speaker ? .speaker : .none) }
  }

  private func stopObserving() {
    for observation in observations { NotificationCenter.default.removeObserver(observation) }
    observations.removeAll()
    UIDevice.current.isProximityMonitoringEnabled = false
  }

  deinit { stopObserving() }
}

final class MediaThumbnailChannel {
  static let shared = MediaThumbnailChannel()

  private let methodChannelName = "peerlink/media_thumbnail/methods"
  private var methodChannel: FlutterMethodChannel?

  private init() {}

  func configure(rootViewController: UIViewController?) {
    guard methodChannel == nil,
      let controller = rootViewController as? FlutterViewController
    else {
      return
    }
    methodChannel = FlutterMethodChannel(
      name: methodChannelName,
      binaryMessenger: controller.binaryMessenger
    )
    methodChannel?.setMethodCallHandler { [weak self] call, result in
      guard call.method == "generateImageThumbnail" ||
            call.method == "generateVideoThumbnail" else {
        result(FlutterMethodNotImplemented)
        return
      }
      DispatchQueue.global(qos: .utility).async {
        let generated = call.method == "generateVideoThumbnail"
          ? (self?.generateVideoThumbnail(arguments: call.arguments) ?? false)
          : (self?.generateImageThumbnail(arguments: call.arguments) ?? false)
        DispatchQueue.main.async {
          result(generated)
        }
      }
    }
  }

  private func generateVideoThumbnail(arguments: Any?) -> Bool {
    guard let payload = arguments as? [String: Any],
          let sourcePath = payload["sourcePath"] as? String,
          let destinationPath = payload["destinationPath"] as? String else {
      return false
    }
    let asset = AVURLAsset(url: URL(fileURLWithPath: sourcePath))
    let duration = asset.duration.seconds
    let generator = AVAssetImageGenerator(asset: asset)
    generator.appliesPreferredTrackTransform = true
    generator.maximumSize = CGSize(
      width: (payload["maxWidth"] as? NSNumber)?.doubleValue ?? 640,
      height: (payload["maxHeight"] as? NSNumber)?.doubleValue ?? 440
    )
    generator.requestedTimeToleranceBefore = CMTime(seconds: 0.25, preferredTimescale: 600)
    generator.requestedTimeToleranceAfter = CMTime(seconds: 0.25, preferredTimescale: 600)
    var fallback: CGImage?
    for seconds in [0.2, 0.7, 1.5, 3.0] {
      if duration.isFinite && duration > 0 && seconds >= duration { continue }
      guard let image = try? generator.copyCGImage(
        at: CMTime(seconds: seconds, preferredTimescale: 600),
        actualTime: nil
      ) else { continue }
      fallback = image
      if isVisibleFrame(image) { break }
    }
    guard let frame = fallback,
          let data = UIImage(cgImage: frame).jpegData(compressionQuality: 0.76) else {
      return false
    }
    do {
      let destination = URL(fileURLWithPath: destinationPath)
      try FileManager.default.createDirectory(
        at: destination.deletingLastPathComponent(),
        withIntermediateDirectories: true
      )
      try data.write(to: destination, options: .atomic)
      return true
    } catch {
      return false
    }
  }

  private func isVisibleFrame(_ image: CGImage) -> Bool {
    let size = 16
    var pixels = [UInt8](repeating: 0, count: size * size * 4)
    let visible = pixels.withUnsafeMutableBytes { buffer -> Bool in
      guard let context = CGContext(
        data: buffer.baseAddress,
        width: size, height: size, bitsPerComponent: 8,
        bytesPerRow: size * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
      ) else { return false }
      context.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))
      var bright = 0
      let bytes = buffer.bindMemory(to: UInt8.self)
      for index in stride(from: 0, to: size * size * 4, by: 4) {
        if Int(bytes[index]) + Int(bytes[index + 1]) + Int(bytes[index + 2]) > 75 {
          bright += 1
        }
      }
      return bright > 8
    }
    return visible
  }

  private func generateImageThumbnail(arguments: Any?) -> Bool {
    guard
      let payload = arguments as? [String: Any],
      let sourcePath = payload["sourcePath"] as? String,
      let destinationPath = payload["destinationPath"] as? String
    else {
      return false
    }
    let maxWidth = CGFloat((payload["maxWidth"] as? NSNumber)?.doubleValue ?? 640)
    let maxHeight = CGFloat((payload["maxHeight"] as? NSNumber)?.doubleValue ?? 440)
    let maxPixelSize = max(maxWidth, maxHeight)
    guard
      let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: sourcePath) as CFURL, nil),
      let cgImage = CGImageSourceCreateThumbnailAtIndex(
        source,
        0,
        [
          kCGImageSourceCreateThumbnailFromImageAlways: true,
          kCGImageSourceCreateThumbnailWithTransform: true,
          kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ] as CFDictionary
      )
    else {
      return false
    }
    let thumbnail = UIImage(cgImage: cgImage)
    guard let data = thumbnail.jpegData(compressionQuality: 0.76) else {
      return false
    }
    do {
      let destination = URL(fileURLWithPath: destinationPath)
      try FileManager.default.createDirectory(
        at: destination.deletingLastPathComponent(),
        withIntermediateDirectories: true
      )
      try data.write(to: destination, options: .atomic)
      return true
    } catch {
      return false
    }
  }

  private func fittedSize(source: CGSize, maxWidth: CGFloat, maxHeight: CGFloat) -> CGSize {
    guard source.width > 0, source.height > 0 else {
      return CGSize(width: max(1, maxWidth), height: max(1, maxHeight))
    }
    let scale = min(maxWidth / source.width, maxHeight / source.height, 1)
    return CGSize(
      width: max(1, source.width * scale),
      height: max(1, source.height * scale)
    )
  }

  private func renderThumbnail(image: UIImage, targetSize: CGSize) -> UIImage {
    let renderer = UIGraphicsImageRenderer(size: targetSize)
    return renderer.image { _ in
      image.draw(in: CGRect(origin: .zero, size: targetSize))
    }
  }

}

final class VoipCallBridge: NSObject, FlutterStreamHandler, PKPushRegistryDelegate, CXProviderDelegate {
  static let shared = VoipCallBridge()

  private let methodChannelName = "peerlink/callkit/methods"
  private let eventChannelName = "peerlink/callkit/events"
  private var methodChannel: FlutterMethodChannel?
  private var eventChannel: FlutterEventChannel?
  private var eventSink: FlutterEventSink?
  private var pendingEvents: [[String: Any]] = []

  private var voipRegistry: PKPushRegistry?
  private let diagnosticRun = NativeDiagnosticRun()
  private var voipToken: String?
  private var activeCallByUuid: [UUID: [String: String]] = [:]
  private var callUuidByCallId: [String: UUID] = [:]
  private var suppressedEndActionUuids: Set<UUID> = []
  private let callController = CXCallController()
  private lazy var provider: CXProvider = {
    let config = CXProviderConfiguration(localizedName: "PeerLink X")
    config.supportsVideo = true
    config.includesCallsInRecents = true
    config.supportedHandleTypes = [.generic]
    config.maximumCallsPerCallGroup = 1
    config.maximumCallGroups = 1
    let provider = CXProvider(configuration: config)
    provider.setDelegate(self, queue: nil)
    return provider
  }()

  private override init() {
    super.init()
  }

  func configure(rootViewController: UIViewController?) {
    guard methodChannel == nil,
      let controller = rootViewController as? FlutterViewController
    else {
      return
    }
    methodChannel = FlutterMethodChannel(
      name: methodChannelName,
      binaryMessenger: controller.binaryMessenger
    )
    methodChannel?.setMethodCallHandler { [weak self] call, result in
      guard let self else {
        result(nil)
        return
      }
      switch call.method {
      case "getVoipToken":
        result(self.voipToken)
      case "refreshVoipRegistration":
        self.refreshVoipRegistration()
        result(nil)
      case "endSystemCall":
        if let args = call.arguments as? [String: Any], let callId = args["callId"] as? String,
           !callId.isEmpty {
          self.endSystemCall(callId: callId)
        } else {
          self.endSystemCall()
        }
        result(nil)
      case "ownsIncomingPresentation":
        guard let args = call.arguments as? [String: Any],
              let callId = args["callId"] as? String,
              let peerId = args["peerId"] as? String else {
          result(FlutterError(code: "invalid_args", message: "Incoming call identity required", details: nil))
          return
        }
        result(self.ownsIncomingPresentation(callId: callId, peerId: peerId))
      case "syncAcceptedIncomingCall":
        guard let args = call.arguments as? [String: Any],
              let callId = args["callId"] as? String,
              let peerId = args["peerId"] as? String else {
          result(FlutterError(code: "invalid_args", message: "Incoming call identity required", details: nil))
          return
        }
        self.syncAcceptedIncomingCall(callId: callId, peerId: peerId)
        result(nil)
      case "showIncomingCall":
        guard let args = call.arguments as? [String: Any] else {
          result(FlutterError(code: "invalid_args", message: "Incoming call required", details: nil))
          return
        }
        self.reportIncomingCall(payload: args)
        result(nil)
      case "startOutgoingCall":
        guard
          let args = call.arguments as? [String: Any],
          let callId = (args["callId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
          let peerId = (args["peerId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
          !callId.isEmpty,
          !peerId.isEmpty
        else {
          result(FlutterError(code: "invalid_args", message: "callId/peerId required", details: nil))
          return
        }
        let mediaType = ((args["mediaType"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()).flatMap {
          $0.isEmpty ? nil : $0
        } ?? "audio"
        let displayName = ((args["displayName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap {
          $0.isEmpty ? nil : $0
        }
        self.startOutgoingCall(callId: callId, peerId: peerId, mediaType: mediaType, displayName: displayName)
        result(nil)
      case "updateOutgoingCall":
        guard
          let args = call.arguments as? [String: Any],
          let callId = (args["callId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
          !callId.isEmpty
        else {
          result(FlutterError(code: "invalid_args", message: "callId required", details: nil))
          return
        }
        let connected = args["connected"] as? Bool ?? false
        let displayName = ((args["displayName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap {
          $0.isEmpty ? nil : $0
        }
        self.updateOutgoingCall(callId: callId, connected: connected, displayName: displayName)
        result(nil)
      case "updateIncomingCallerName":
        guard
          let args = call.arguments as? [String: Any],
          let callId = (args["callId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
          let displayName = (args["displayName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
          !callId.isEmpty,
          !displayName.isEmpty
        else {
          result(FlutterError(code: "invalid_args", message: "callId/displayName required", details: nil))
          return
        }
        self.updateIncomingCallerName(callId: callId, displayName: displayName)
        result(nil)
      case "callUiPresented":
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
    eventChannel = FlutterEventChannel(
      name: eventChannelName,
      binaryMessenger: controller.binaryMessenger
    )
    eventChannel?.setStreamHandler(self)
    configurePushRegistryIfNeeded()
  }

  private func configurePushRegistryIfNeeded() {
    guard voipRegistry == nil else {
      return
    }
    let registry = PKPushRegistry(queue: DispatchQueue.main)
    registry.delegate = self
    registry.desiredPushTypes = [.voIP]
    voipRegistry = registry
  }

  private func refreshVoipRegistration() {
    voipRegistry?.delegate = nil
    voipRegistry = nil
    configurePushRegistryIfNeeded()
    if let voipToken {
      emit([
        "type": "voip_token",
        "token": voipToken,
      ])
    }
  }

  private func emit(_ payload: [String: Any]) {
    guard let eventSink else {
      NSLog(
        "[CallKit] emit queued type=%@ keys=%@",
        String(describing: payload["type"] ?? ""),
        String(describing: Array(payload.keys))
      )
      pendingEvents.append(payload)
      return
    }
    NSLog(
      "[CallKit] emit immediate type=%@ keys=%@",
      String(describing: payload["type"] ?? ""),
      String(describing: Array(payload.keys))
    )
    eventSink(payload)
  }

  private func uuid(for callId: String) -> UUID {
    if let existing = callUuidByCallId[callId] {
      return existing
    }
    let created = UUID()
    callUuidByCallId[callId] = created
    return created
  }

  private typealias ReportCompletion = (NativeDiagnosticBuffer.Reason, Error?) -> Void

  private func ownsIncomingPresentation(callId: String, peerId: String) -> Bool {
    guard let uuid = callUuidByCallId[callId], let metadata = activeCallByUuid[uuid] else {
      return false
    }
    return metadata["direction"] == "incoming" && metadata["fromPeerId"] == peerId
  }

  private func emitIncomingPresentationChanged() {
    emit(["type": "incoming_presentation_changed"])
  }

  // A legacy provider can still deliver a service event through PushKit.
  // Satisfy mandatory reporting without creating a Dart call or exposing a peer.
  private func finishFilteredPush(_ reason: NativeDiagnosticBuffer.Reason, mustReport: Bool,
                                  existing: UUID? = nil, finish: ReportCompletion?) {
    guard let finish else { return }
    guard mustReport else { finish(reason, nil); return }
    let id = existing ?? UUID()
    let update = CXCallUpdate()
    update.localizedCallerName = "PeerLink X"
    provider.reportNewIncomingCall(with: id, update: update) { error in
      DispatchQueue.main.async {
        if existing == nil && error == nil {
          self.provider.reportCall(with: id, endedAt: Date(), reason: .failed)
        }
        let nsError = error as NSError?
        let alreadyKnown = existing != nil && nsError?.domain == CXErrorDomainIncomingCall &&
          nsError?.code == CXErrorCodeIncomingCallError.Code.callUUIDAlreadyExists.rawValue
        finish(reason, alreadyKnown ? nil : error)
      }
    }
  }

  private func reportIncomingCall(payload: [AnyHashable: Any], mustReport: Bool = false,
                                  finish: ReportCompletion? = nil) {
    let callId =
      extractString(from: payload, keys: ["callId", "call_id"])?
      .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let callAction =
      extractString(from: payload, keys: ["callAction", "call_action"])?
      .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
    let callerUserId =
      extractString(from: payload, keys: ["callerUserId", "senderUserId", "fromPeerId", "peerId"])?
      .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let mediaType =
      extractString(from: payload, keys: ["mediaType", "media_type"])?
      .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "audio"
    let serversJson = extractJsonString(from: payload, keys: ["servers"])
    let priorityServersJson = extractJsonString(from: payload, keys: ["priority_servers"])
    NSLog(
      "[CallKit] voip payload parsed serversLength=%ld priorityServersLength=%ld",
      serversJson?.count ?? 0,
      priorityServersJson?.count ?? 0
    )
    let type = extractString(from: payload, keys: ["type"])
    if callAction == "end" || mediaType == "end" || type == "call_end" {
      NSLog("[CallKit] voip payload resolved as end")
      if !callId.isEmpty && !callerUserId.isEmpty {
        endSystemCall(callId: callId)
        if finish != nil { handoffVoipPayload(payload) }
      }
      finishFilteredPush(.remoteCancelled, mustReport: mustReport, finish: finish)
      return
    }
    if callId.isEmpty || callerUserId.isEmpty || (finish != nil && type != nil && type != "call_invite") {
      NSLog("[CallKit] voip payload missing required fields")
      finishFilteredPush(.invalidEnvelope, mustReport: mustReport, finish: finish)
      return
    }
    if AccessControlChannel.shared.isBlocked(peerId: callerUserId) {
      NSLog("[CallKit] blocked incoming call")
      finishFilteredPush(.blockedCaller, mustReport: mustReport, finish: finish)
      return
    }
    if let callUuid = callUuidByCallId[callId], var existing = activeCallByUuid[callUuid] {
      guard existing["direction"] == "incoming", existing["fromPeerId"] == callerUserId else {
        finishFilteredPush(.invalidEnvelope, mustReport: mustReport, finish: finish)
        return
      }
      existing["mediaType"] = mediaType
      if let serversJson, !serversJson.isEmpty { existing["servers"] = serversJson }
      if let priorityServersJson, !priorityServersJson.isEmpty { existing["priority_servers"] = priorityServersJson }
      activeCallByUuid[callUuid] = existing
      NSLog("[CallKit] duplicate incoming push ignored")
      finishFilteredPush(.duplicateCall, mustReport: mustReport, existing: callUuid, finish: finish)
      return
    }
    let incomingEvent: [String: Any] = [
      "type": "call_incoming",
      "callId": callId,
      "fromPeerId": callerUserId,
      "callerUserId": callerUserId,
      "mediaType": mediaType,
      "servers": serversJson ?? "",
      "priority_servers": priorityServersJson ?? "",
    ]

    // Legacy PushKit always requires reporting, even in foreground.
    // Optional reports must not create a second ringing surface.
    if !mustReport && UIApplication.shared.applicationState == .active {
      if finish != nil {
        handoffVoipPayload(payload)
        emit(incomingEvent)
      }
      finish?(.inAppPresentation, nil)
      return
    }

    let callUuid = uuid(for: callId)
    activeCallByUuid[callUuid] = [
      "callId": callId,
      "fromPeerId": callerUserId,
      "mediaType": mediaType,
      "direction": "incoming",
      "state": "incoming",
      "reportPending": "true",
      "servers": serversJson ?? "",
      "priority_servers": priorityServersJson ?? "",
    ]
    let update = CXCallUpdate()
    update.remoteHandle = CXHandle(type: .generic, value: callerUserId)
    update.localizedCallerName = callerUserId
    update.hasVideo = mediaType == "video"
    NSLog(
      "[CallKit] reportNewIncomingCall start hasVideo=%@",
      update.hasVideo.description
    )
    provider.reportNewIncomingCall(with: callUuid, update: update) { [weak self] error in
      DispatchQueue.main.async {
        defer { finish?(.none, error) }
        guard let self else { return }
        guard self.callUuidByCallId[callId] == callUuid else {
          if error == nil {
            self.provider.reportCall(with: callUuid, endedAt: Date(), reason: .failed)
          }
          return
        }
        if error != nil {
          NSLog("[CallKit] report incoming failed")
          self.activeCallByUuid.removeValue(forKey: callUuid)
          self.callUuidByCallId.removeValue(forKey: callId)
          self.emitIncomingPresentationChanged()
          return
        }
        self.activeCallByUuid[callUuid]?.removeValue(forKey: "reportPending")
        NSLog("[CallKit] report incoming ok")
        if finish != nil { self.handoffVoipPayload(payload) }
        self.emit(incomingEvent)
        self.answerSystemCallIfNeeded(callUuid)
      }
    }
    emitIncomingPresentationChanged()
  }

  private func extractString(from payload: [AnyHashable: Any], keys: [String]) -> String? {
    for key in keys {
      if let value = payload[key] as? String, !value.isEmpty {
        return value
      }
    }
    for nested in nestedPayloadContainers(from: payload) {
      for key in keys {
        if let value = nested[key] as? String, !value.isEmpty {
          return value
        }
      }
    }
    return nil
  }

  private func extractJsonString(from payload: [AnyHashable: Any], keys: [String]) -> String? {
    for key in keys {
      if let value = payload[key] as? String, !value.isEmpty {
        return value
      }
      if let value = payload[key] {
        if JSONSerialization.isValidJSONObject(value),
          let data = try? JSONSerialization.data(withJSONObject: value),
          let json = String(data: data, encoding: .utf8),
          !json.isEmpty
        {
          return json
        }
      }
    }
    for nested in nestedPayloadContainers(from: payload) {
      for key in keys {
        if let value = nested[key] as? String, !value.isEmpty {
          return value
        }
        if let value = nested[key] {
          if JSONSerialization.isValidJSONObject(value),
            let data = try? JSONSerialization.data(withJSONObject: value),
            let json = String(data: data, encoding: .utf8),
            !json.isEmpty
          {
            return json
          }
        }
      }
    }
    return nil
  }

  private func nestedPayloadContainers(from payload: [AnyHashable: Any]) -> [[AnyHashable: Any]] {
    var containers: [[AnyHashable: Any]] = []
    for containerKey in ["data", "payload", "aps"] {
      if let nested = payload[containerKey] as? [AnyHashable: Any] {
        containers.append(nested)
        continue
      }
      guard let raw = payload[containerKey] as? String, !raw.isEmpty else {
        continue
      }
      guard let data = raw.data(using: .utf8) else {
        continue
      }
      if let decoded = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
        containers.append(Dictionary(uniqueKeysWithValues: decoded.map { ($0.key as AnyHashable, $0.value) }))
      }
    }
    return containers
  }

  private func syncAcceptedIncomingCall(callId: String, peerId: String) {
    guard ownsIncomingPresentation(callId: callId, peerId: peerId),
          let uuid = callUuidByCallId[callId], activeCallByUuid[uuid]?["state"] == "incoming" else {
      return
    }
    activeCallByUuid[uuid]?["appAccepted"] = "true"
    answerSystemCallIfNeeded(uuid)
  }

  private func answerSystemCallIfNeeded(_ uuid: UUID) {
    guard var metadata = activeCallByUuid[uuid],
          metadata["state"] == "incoming", metadata["appAccepted"] == "true",
          metadata["reportPending"] != "true", metadata["answerRequested"] != "true" else {
      return
    }
    metadata["answerRequested"] = "true"
    activeCallByUuid[uuid] = metadata
    let diagnostics = NativeDiagnosticBuffer(run: diagnosticRun, isRunner: true)
    diagnostics.event(.callkitReport, .operation, .start)
    let transaction = CXTransaction(action: CXAnswerCallAction(call: uuid))
    callController.request(transaction) { [weak self] error in
      DispatchQueue.main.async {
        guard let self else { return }
        if error != nil {
          self.activeCallByUuid[uuid]?.removeValue(forKey: "answerRequested")
        }
        diagnostics.event(.callkitReport, .completion,
                          error == nil ? .success : .failed,
                          error == nil ? .none : .workload)
        if self.eventSink != nil || self.pendingEvents.count < 64 {
          self.emit(["type": "callkit_diagnostic", "batch": diagnostics.drain()])
        }
      }
    }
  }

  private func endSystemCall() {
    guard let metadata = activeCallByUuid.first else {
      return
    }
    endSystemCall(callId: metadata.value["callId"])
  }

  private func endSystemCall(callId: String?) {
    let trimmedCallId = callId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let metadata: (UUID, [String: String])?
    if trimmedCallId.isEmpty {
      metadata = activeCallByUuid.first
    } else if let uuid = callUuidByCallId[trimmedCallId], let item = activeCallByUuid[uuid] {
      metadata = (uuid, item)
    } else {
      metadata = activeCallByUuid.first(where: { $0.value["callId"] == trimmedCallId })
    }
    guard let entry = metadata else {
      return
    }
    let uuid = entry.0
    let resolvedCallId = entry.1["callId"] ?? trimmedCallId
    suppressedEndActionUuids.insert(uuid)
    let action = CXEndCallAction(call: uuid)
    let transaction = CXTransaction(action: action)
    callController.request(transaction) { error in
      if error != nil {
        NSLog("[CallKit] endSystemCall transaction failed")
        self.suppressedEndActionUuids.remove(uuid)
      }
    }
    if !resolvedCallId.isEmpty {
      callUuidByCallId.removeValue(forKey: resolvedCallId)
    }
    activeCallByUuid.removeValue(forKey: uuid)
  }

  private func startOutgoingCall(callId: String, peerId: String, mediaType: String, displayName: String?) {
    let callUuid = uuid(for: callId)
    if activeCallByUuid[callUuid] != nil {
      updateOutgoingCall(callId: callId, connected: false, displayName: displayName)
      return
    }
    let handleValue = displayName ?? peerId
    activeCallByUuid[callUuid] = [
      "callId": callId,
      "fromPeerId": peerId,
      "mediaType": mediaType,
      "state": "outgoing",
      "callerDisplayName": handleValue,
    ]
    let handle = CXHandle(type: .generic, value: handleValue)
    let action = CXStartCallAction(call: callUuid, handle: handle)
    action.isVideo = mediaType == "video"
    let transaction = CXTransaction(action: action)
    callController.request(transaction) { error in
      if error != nil {
        NSLog("[CallKit] startOutgoingCall transaction failed")
        self.callUuidByCallId.removeValue(forKey: callId)
        self.activeCallByUuid.removeValue(forKey: callUuid)
        return
      }
      let update = CXCallUpdate()
      update.remoteHandle = handle
      update.localizedCallerName = handleValue
      update.hasVideo = mediaType == "video"
      self.provider.reportCall(with: callUuid, updated: update)
      self.provider.reportOutgoingCall(with: callUuid, startedConnectingAt: Date())
      NSLog(
        "[CallKit] startOutgoingCall ok hasVideo=%@",
        update.hasVideo.description
      )
    }
  }

  private func updateOutgoingCall(callId: String, connected: Bool, displayName: String?) {
    guard let callUuid = callUuidByCallId[callId] else {
      return
    }
    if let displayName, !displayName.isEmpty {
      let handle = CXHandle(type: .generic, value: displayName)
      let update = CXCallUpdate()
      update.remoteHandle = handle
      update.localizedCallerName = displayName
      update.hasVideo = (activeCallByUuid[callUuid]?["mediaType"] ?? "audio") == "video"
      provider.reportCall(with: callUuid, updated: update)
      activeCallByUuid[callUuid]?["callerDisplayName"] = displayName
    }
    if connected {
      let currentState = activeCallByUuid[callUuid]?["state"] ?? ""
      if currentState != "active" {
        provider.reportOutgoingCall(with: callUuid, connectedAt: Date())
        activeCallByUuid[callUuid]?["state"] = "active"
        NSLog("[CallKit] updateOutgoingCall connected")
      }
    }
  }

  private func updateIncomingCallerName(callId: String, displayName: String) {
    guard let uuid = callUuidByCallId[callId] else {
      return
    }
    let normalizedDisplayName = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !normalizedDisplayName.isEmpty else {
      return
    }
    let update = CXCallUpdate()
    update.localizedCallerName = normalizedDisplayName
    update.remoteHandle = CXHandle(type: .generic, value: normalizedDisplayName)
    provider.reportCall(with: uuid, updated: update)
    activeCallByUuid[uuid]?["callerDisplayName"] = normalizedDisplayName
  }

  func pushRegistry(_ registry: PKPushRegistry, didUpdate pushCredentials: PKPushCredentials, for type: PKPushType) {
    guard type == .voIP else {
      return
    }
    let token = pushCredentials.token.map { String(format: "%02x", $0) }.joined()
    voipToken = token
    emit([
      "type": "voip_token",
      "token": token,
    ])
  }

  func pushRegistry(_ registry: PKPushRegistry, didInvalidatePushTokenFor type: PKPushType) {
    guard type == .voIP else {
      return
    }
    voipToken = nil
  }

  func pushRegistry(
    _ registry: PKPushRegistry,
    didReceiveIncomingPushWith payload: PKPushPayload,
    for type: PKPushType,
    completion: @escaping () -> Void
  ) {
    guard type == .voIP else {
      completion()
      return
    }
    receiveVoipPush(payload, mustReport: true, completion: completion)
  }

  #if compiler(>=6.3)
  @available(iOS 26.4, *)
  @objc(pushRegistry:didReceiveIncomingVoIPPushWithPayload:metadata:withCompletionHandler:)
  func pushRegistry(_ registry: PKPushRegistry, didReceiveIncomingVoIPPushWith payload: PKPushPayload,
                    metadata: PKVoIPPushMetadata, withCompletionHandler completion: @escaping () -> Void) {
    receiveVoipPush(payload, mustReport: metadata.mustReport, completion: completion)
  }
  #endif

  private func receiveVoipPush(_ payload: PKPushPayload, mustReport: Bool, completion: @escaping () -> Void) {
    let diagnostics = NativeDiagnosticBuffer(run: diagnosticRun, isRunner: true)
    diagnostics.event(.callkitReport, .admission, .start)
    let finish: ReportCompletion = { reason, error in
      if let error = error as NSError? {
        var failure = NativeDiagnosticBuffer.Reason.workload
        if error.domain == CXErrorDomainIncomingCall {
          switch CXErrorCodeIncomingCallError.Code(rawValue: error.code) {
          case .unentitled: failure = .permission
          case .filteredByDoNotDisturb: failure = .focusFilter
          case .filteredByBlockList: failure = .blockedCaller
          case .callUUIDAlreadyExists: failure = .duplicateCall
          default: break
          }
        }
        diagnostics.event(.callkitReport, .completion, .failed, failure)
      } else {
        diagnostics.event(.callkitReport, .completion, reason == .none ? .success : .deferred, reason)
      }
      completion()
      if self.eventSink != nil || self.pendingEvents.count < 64 {
        self.emit(["type": "callkit_diagnostic", "batch": diagnostics.drain()])
      }
    }
    guard StorageMigrationReadiness.isReady else {
      // PushKit still requires a CallKit report. End this system-only session
      // immediately; never parse, queue, decrypt or hand it to a Dart owner.
      finishFilteredPush(.readiness, mustReport: mustReport, finish: finish)
      return
    }
    NSLog(
      "[CallKit] received voip push"
    )
    reportIncomingCall(payload: payload.dictionaryPayload, mustReport: mustReport, finish: finish)
  }

  private func handoffVoipPayload(_ payload: [AnyHashable: Any]) {
    if JSONSerialization.isValidJSONObject(payload),
      let data = try? JSONSerialization.data(withJSONObject: payload, options: []),
      let json = String(data: data, encoding: .utf8)
    {
      NSLog("[CallKit] voip push stored in PushPayloadBridge length=%ld", json.count)
      PushPayloadBridge.shared.pushPayload(json: json)
    }
  }

  func providerDidReset(_ provider: CXProvider) {
    activeCallByUuid.removeAll()
    callUuidByCallId.removeAll()
    emitIncomingPresentationChanged()
  }

  func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
    guard let metadata = activeCallByUuid[action.callUUID] else { action.fail(); return }
    activeCallByUuid[action.callUUID]?["state"] = "active"
    if metadata["appAccepted"] == "true" {
      action.fulfill()
      return
    }
    let callId = metadata["callId"] ?? ""
    emit([
      "type": "call_action",
      "action": "accept",
      "callId": callId,
      "fromPeerId": metadata["fromPeerId"] ?? "",
      "mediaType": metadata["mediaType"] ?? "audio",
      "servers": metadata["servers"] ?? "",
      "priority_servers": metadata["priority_servers"] ?? "",
    ])
    emit([
      "type": "open_call_screen",
      "callId": callId,
      "fromPeerId": metadata["fromPeerId"] ?? "",
      "mediaType": metadata["mediaType"] ?? "audio",
    ])
    action.fulfill()
  }

  func provider(_ provider: CXProvider, perform action: CXStartCallAction) {
    if var metadata = activeCallByUuid[action.callUUID] {
      metadata["state"] = "outgoing"
      activeCallByUuid[action.callUUID] = metadata
    }
    action.fulfill()
  }

  func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
    if suppressedEndActionUuids.contains(action.callUUID) {
      suppressedEndActionUuids.remove(action.callUUID)
      let metadata = activeCallByUuid[action.callUUID]
      if let callId = metadata?["callId"] {
        callUuidByCallId.removeValue(forKey: callId)
      }
      activeCallByUuid.removeValue(forKey: action.callUUID)
      action.fulfill()
      return
    }
    guard let metadata = activeCallByUuid[action.callUUID] else { action.fulfill(); return }
    let state = metadata["state"] ?? "incoming"
    let actionType = state == "incoming" ? "reject" : "end"
    emit([
      "type": "call_action",
      "action": actionType,
      "callId": metadata["callId"] ?? "",
      "fromPeerId": metadata["fromPeerId"] ?? "",
      "mediaType": metadata["mediaType"] ?? "audio",
    ])
    if let callId = metadata["callId"] {
      callUuidByCallId.removeValue(forKey: callId)
    }
    activeCallByUuid.removeValue(forKey: action.callUUID)
    action.fulfill()
  }

  func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
    let routeOutputs = audioSession.currentRoute.outputs.map { $0.portType.rawValue }.joined(separator: ",")
    NSLog(
      "[CallKit] audio session activated category=%@ mode=%@ route=%@",
      audioSession.category.rawValue,
      audioSession.mode.rawValue,
      routeOutputs
    )
    RTCAudioSession.sharedInstance().audioSessionDidActivate(audioSession)
    emit([
      "type": "audio_session_activated",
    ])
  }

  func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
    NSLog("[CallKit] audio session deactivated")
    RTCAudioSession.sharedInstance().audioSessionDidDeactivate(audioSession)
    emit([
      "type": "audio_session_deactivated",
    ])
  }

  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink)
    -> FlutterError?
  {
    NSLog(
      "[CallKit] event stream listen pendingEvents=%ld hasVoipToken=%@",
      pendingEvents.count,
      (voipToken != nil).description
    )
    eventSink = events
    if !pendingEvents.isEmpty {
      for event in pendingEvents {
        NSLog(
          "[CallKit] replay pending event type=%@ keys=%@",
          String(describing: event["type"] ?? ""),
          String(describing: Array(event.keys))
        )
        events(event)
      }
      pendingEvents.removeAll(keepingCapacity: false)
    }
    if let voipToken {
      NSLog("[CallKit] emit current voip token to listener")
      events([
        "type": "voip_token",
        "token": voipToken,
      ])
    }
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    eventSink = nil
    return nil
  }

}

final class PushPayloadBridge: NSObject {
  static let shared = PushPayloadBridge()

  private let methodChannelName = "peerlink/push_payload/methods"
  private var methodChannel: FlutterMethodChannel?
  private var latestPayloadJson: String?

  private override init() {
    super.init()
  }

  func configure(registrar: FlutterPluginRegistrar) {
    guard methodChannel == nil else {
      return
    }
    methodChannel = FlutterMethodChannel(
      name: methodChannelName,
      binaryMessenger: registrar.messenger()
    )
    methodChannel?.setMethodCallHandler { [weak self] call, result in
      guard let self else {
        result(nil)
        return
      }
      switch call.method {
      case "consumeLatestPushPayload":
        let payload = self.latestPayloadJson
        self.latestPayloadJson = nil
        result(payload)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  @discardableResult
  func pushPayload(
    json: String,
    notifyFlutter: Bool = false,
    flutterMethod: String = "pushPayloadAvailable",
    wake: (token: String, deadlineMs: Int64)? = nil,
    completion: FlutterResult? = nil
  ) -> Bool {
    guard StorageMigrationReadiness.isReady else { return false }
    NSLog("[PushPayloadBridge] store payload length=%ld", json.count)
    if flutterMethod != "backgroundPushPayloadAvailable" {
      latestPayloadJson = json
    }
    guard notifyFlutter, let methodChannel else {
      return false
    }
    let arguments: Any?
    if let wake {
      arguments = ["payload": json, "token": wake.token, "deadlineMs": wake.deadlineMs]
    } else {
      arguments = flutterMethod == "backgroundPushPayloadAvailable" ? json : nil
    }
    DispatchQueue.main.async {
      methodChannel.invokeMethod(
        flutterMethod,
        arguments: arguments,
        result: completion
      )
    }
    return true
  }

  func expireBackgroundWake(_ token: String) {
    methodChannel?.invokeMethod("backgroundPushExpired", arguments: token)
  }
}

final class MediaGalleryChannel: NSObject {
  static let shared = MediaGalleryChannel()

  private let methodChannelName = "peerlink/media_gallery/methods"
  private let workQueue = DispatchQueue(
    label: "org.simplegear.peerlink.media_gallery",
    qos: .utility
  )
  private var methodChannel: FlutterMethodChannel?

  private override init() {
    super.init()
  }

  func configure(rootViewController: UIViewController?) {
    guard methodChannel == nil,
      let controller = rootViewController as? FlutterViewController
    else {
      return
    }

    methodChannel = FlutterMethodChannel(
      name: methodChannelName,
      binaryMessenger: controller.binaryMessenger
    )
    methodChannel?.setMethodCallHandler { [weak self] call, result in
      guard let self else {
        result(nil)
        return
      }
      guard call.method == "saveMedia" else {
        result(FlutterMethodNotImplemented)
        return
      }
      guard
        let args = call.arguments as? [String: Any],
        let filePath = args["filePath"] as? String,
        let fileName = args["fileName"] as? String
      else {
        result(
          FlutterError(
            code: "invalid_args",
            message: "filePath and fileName are required",
            details: nil
          )
        )
        return
      }
      self.saveMedia(filePath: filePath, fileName: fileName, result: result)
    }
  }

  private func saveMedia(
    filePath: String,
    fileName: String,
    result: @escaping FlutterResult
  ) {
    let normalizedName = fileName.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !normalizedName.isEmpty else {
      result(
        FlutterError(code: "invalid_args", message: "fileName is empty", details: nil)
      )
      return
    }

    requestAccessIfNeeded { [weak self] granted in
      guard let self else {
        result(nil)
        return
      }
      guard granted else {
        result(
          FlutterError(
            code: "permission_denied",
            message: "Photo library access denied",
            details: nil
          )
        )
        return
      }

      self.workQueue.async {
        self.saveAsset(filePath: filePath, fileName: normalizedName, result: result)
      }
    }
  }

  private func requestAccessIfNeeded(completion: @escaping (Bool) -> Void) {
    if #available(iOS 14, *) {
      let status = PHPhotoLibrary.authorizationStatus(for: .addOnly)
      switch status {
      case .authorized, .limited:
        completion(true)
      case .notDetermined:
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { newStatus in
          DispatchQueue.main.async {
            completion(newStatus == .authorized || newStatus == .limited)
          }
        }
      default:
        completion(false)
      }
      return
    }

    let status = PHPhotoLibrary.authorizationStatus()
    switch status {
    case .authorized:
      completion(true)
    case .notDetermined:
      PHPhotoLibrary.requestAuthorization { newStatus in
        DispatchQueue.main.async {
          completion(newStatus == .authorized)
        }
      }
    default:
      completion(false)
    }
  }

  private func saveAsset(
    filePath: String,
    fileName: String,
    result: @escaping FlutterResult
  ) {
    let fileUrl = URL(fileURLWithPath: filePath)
    let lowercasedName = fileName.lowercased()
    let isImage = [
      ".jpg", ".jpeg", ".png", ".gif", ".webp", ".heic", ".heif", ".bmp",
    ].contains { lowercasedName.hasSuffix($0) }
    let isVideo = UIVideoAtPathIsCompatibleWithSavedPhotosAlbum(filePath)

    guard isImage || isVideo else {
      DispatchQueue.main.async {
        result(
          FlutterError(
            code: "unsupported_type",
            message: "Unsupported media type",
            details: nil
          )
        )
      }
      return
    }

    PHPhotoLibrary.shared().performChanges({
      let request = PHAssetCreationRequest.forAsset()
      let options = PHAssetResourceCreationOptions()
      options.originalFilename = fileName
      if isImage {
        request.addResource(with: .photo, fileURL: fileUrl, options: options)
      } else if isVideo {
        request.addResource(with: .video, fileURL: fileUrl, options: options)
      }
    }) { success, error in
      DispatchQueue.main.async {
        if success {
          result(nil)
        } else {
          result(
            FlutterError(
              code: "save_failed",
              message: error?.localizedDescription ?? "Failed to save media",
              details: nil
            )
          )
        }
      }
    }
  }
}

/// Bounded UIKit execution assertion for an active SQLite writer. The Dart
/// mutation owner still commits or rolls back the transaction; this bridge
/// never touches persistence, keys or the application storage root.
private final class MutationBackgroundTaskBridge {
  private let channel: FlutterMethodChannel
  private var tasks: [String: UIBackgroundTaskIdentifier] = [:]

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(
      name: "peerlink/mutation_background_task", binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, result in
      DispatchQueue.main.async {
        guard let self else { result(FlutterMethodNotImplemented); return }
        switch call.method {
        case "begin":
          guard let token = (call.arguments as? [String: Any])?["token"] as? String,
                self.tasks.count < 16, self.tasks[token] == nil else {
            result(false)
            return
          }
          let task = UIApplication.shared.beginBackgroundTask(withName: "PeerLinkSQLiteMutation") {
            [weak self] in
            DispatchQueue.main.async {
              guard let self, let running = self.tasks.removeValue(forKey: token) else { return }
              UIApplication.shared.endBackgroundTask(running)
              self.channel.invokeMethod("expired", arguments: token)
            }
          }
          guard task != .invalid else {
            result(false)
            return
          }
          self.tasks[token] = task
          result(true)
        case "validate":
          let token = (call.arguments as? [String: Any])?["token"] as? String
          result(token.flatMap { self.tasks[$0] } != nil)
        case "end":
          if let token = (call.arguments as? [String: Any])?["token"] as? String,
             let task = self.tasks.removeValue(forKey: token) {
            UIApplication.shared.endBackgroundTask(task)
          }
          result(nil)
        default:
          result(FlutterMethodNotImplemented)
        }
      }
    }
  }
}

@main
@objc class AppDelegate: FlutterAppDelegate {
  private var mutationBackgroundTaskBridge: MutationBackgroundTaskBridge?
  #if PEERLINK_PRODUCTION_SHARED_STORAGE
  private var productionSharedStorageChannel: SharedStorageChannel?
  #endif
  private func removeNseOperatorTokenFile() {
    NseOperatorTokenArtifact().remove(log: logPushDiagnostic)
  }

  #if PEERLINK_NSE_ACCEPTANCE_TOKEN_EXPORT
    override func application(
      _ application: UIApplication,
      didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {
      // Preserve FlutterFire's normal registration ownership and callback.
      super.application(application, didRegisterForRemoteNotificationsWithDeviceToken: deviceToken)
      guard !deviceToken.isEmpty else { return }
      do {
        try NseOperatorTokenArtifact().write(deviceToken, log: logPushDiagnostic)
        logPushDiagnostic("nse_acceptance_token_export_ready")
      } catch {
        removeNseOperatorTokenFile()
        logPushDiagnostic("nse_acceptance_token_export_fail")
      }
    }
  #endif

  // Dart AppFileLogger owns canonical file logging. Native OS callbacks must
  // not resurrect/mutate a legacy log while storage validates its cleanup.
  private func logPushDiagnostic(_ line: String) {
    NSLog("[AppDelegate] %@", line)
  }

  @discardableResult
  private func logRemoteNotificationPayload(
    _ userInfo: [AnyHashable: Any],
    source: String,
    notifyFlutter: Bool = false,
    isSilentBackgroundWake: Bool = false,
    wake: (token: String, deadlineMs: Int64)? = nil,
    flutterCompletion: FlutterResult? = nil
  ) -> Bool {
    if JSONSerialization.isValidJSONObject(userInfo) {
      do {
        let data = try JSONSerialization.data(withJSONObject: userInfo, options: [])
        if let json = String(data: data, encoding: .utf8) {
          NSLog("[AppDelegate][push][%@] payload bytes=%ld", source, data.count)
          logPushDiagnostic("[push][\(source)] payload bytes=\(data.count)")
          return PushPayloadBridge.shared.pushPayload(
            json: json,
            notifyFlutter: notifyFlutter || isSilentBackgroundWake,
            flutterMethod: isSilentBackgroundWake
              ? "backgroundPushPayloadAvailable"
              : "pushPayloadAvailable",
            wake: wake,
            completion: flutterCompletion
          )
        }
      } catch {
        NSLog("[AppDelegate][push][%@] failed to encode json", source)
        logPushDiagnostic("[push][\(source)] failed to encode json")
      }
    }
    NSLog("[AppDelegate][push][%@] payload encoding unavailable", source)
    logPushDiagnostic("[push][\(source)] payload encoding unavailable")
    return false
  }

  private func forwardRemoteNotificationToFlutterFire(
    _ application: UIApplication,
    userInfo: [AnyHashable: Any],
    completionHandler: @escaping (UIBackgroundFetchResult) -> Void
  ) {
    super.application(
      application,
      didReceiveRemoteNotification: userInfo,
      fetchCompletionHandler: completionHandler
    )
  }

  private func isModerationPolicyPayload(_ userInfo: [AnyHashable: Any]) -> Bool {
    if (userInfo["type"] as? String) == "moderation_policy" {
      return true
    }
    if let data = userInfo["data"] as? [String: Any],
      (data["type"] as? String) == "moderation_policy"
    {
      return true
    }
    if let dataString = userInfo["data"] as? String,
      let data = dataString.data(using: .utf8),
      let decoded = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      (decoded["type"] as? String) == "moderation_policy"
    {
      return true
    }
    return false
  }

  private func isSilentBackgroundPush(_ userInfo: [AnyHashable: Any]) -> Bool {
    guard let aps = userInfo["aps"] as? [String: Any] else {
      return false
    }
    if let contentAvailable = aps["content-available"] as? NSNumber {
      return contentAvailable.intValue == 1
    }
    return (aps["content-available"] as? String) == "1"
  }

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    removeNseOperatorTokenFile()
    GeneratedPluginRegistrant.register(with: self)
    if let registrar = self.registrar(forPlugin: "MutationBackgroundTaskBridge") {
      mutationBackgroundTaskBridge = MutationBackgroundTaskBridge(messenger: registrar.messenger())
    }
    #if PEERLINK_PRODUCTION_SHARED_STORAGE
      if let registrar = self.registrar(forPlugin: "ProductionSharedStorage") {
        productionSharedStorageChannel = SharedStorageChannel(messenger: registrar.messenger())
      }
    #endif
    #if PEERLINK_SHARED_STORAGE_FOUNDATION
      // Dedicated fixture Dart root only; no production push/call/key owners.
      return super.application(application, didFinishLaunchingWithOptions: launchOptions)
    #else
    UNUserNotificationCenter.current().delegate = self

    UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound]) {
      granted, error in
      if error != nil {
        NSLog("[AppDelegate] Notification permission request failed")
        return
      }
      NSLog("[AppDelegate] Notification permission granted: %d", granted)
    }

    if let flutterController = window?.rootViewController {
      AccessControlChannel.shared.configure(rootViewController: flutterController)
      DeepLinkChannel.shared.configure(rootViewController: flutterController)
      VoipCallBridge.shared.configure(rootViewController: flutterController)
      MediaGalleryChannel.shared.configure(rootViewController: flutterController)
      MediaThumbnailChannel.shared.configure(rootViewController: flutterController)
      MediaAudioChannel.shared.configure(rootViewController: flutterController)
    }
    if let registrar = self.registrar(forPlugin: "PushPayloadBridge") {
      PushPayloadBridge.shared.configure(registrar: registrar)
    } else {
      logPushDiagnostic("[push][bridge] registrar missing")
    }

    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
    #endif
  }

  override func application(
    _ app: UIApplication,
    open url: URL,
    options: [UIApplication.OpenURLOptionsKey: Any] = [:]
  ) -> Bool {
    if DeepLinkChannel.shared.handle(url: url) {
      return true
    }
    return super.application(app, open: url, options: options)
  }

  override func application(
    _ application: UIApplication,
    continue userActivity: NSUserActivity,
    restorationHandler: @escaping ([UIUserActivityRestoring]?) -> Void
  ) -> Bool {
    if userActivity.activityType == NSUserActivityTypeBrowsingWeb,
      let url = userActivity.webpageURL,
      DeepLinkChannel.shared.handle(url: url)
    {
      return true
    }
    return super.application(
      application,
      continue: userActivity,
      restorationHandler: restorationHandler
    )
  }

  override func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    willPresent notification: UNNotification,
    withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
  ) {
    logRemoteNotificationPayload(
      notification.request.content.userInfo,
      source: "willPresent",
      notifyFlutter: true
    )
    completionHandler([])
  }

  override func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    didReceive response: UNNotificationResponse,
    withCompletionHandler completionHandler: @escaping () -> Void
  ) {
    logRemoteNotificationPayload(response.notification.request.content.userInfo, source: "didReceiveResponse")
    super.userNotificationCenter(
      center,
      didReceive: response,
      withCompletionHandler: completionHandler
    )
  }

  override func application(
    _ application: UIApplication,
    didReceiveRemoteNotification userInfo: [AnyHashable: Any],
    fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void
  ) {
    guard StorageMigrationReadiness.isReady else {
      completionHandler(.noData)
      return
    }
    // Runner reuses the existing exactly-once native completion primitive.
    // Its deadline never starts another runtime alongside unfinished Dart work.
    let delivery = NotificationDeliverySession(content: true) { _, reason in
      let value: UIBackgroundFetchResult = reason == "durable" ? .newData
        : (reason == "noData" ? .noData : .failed)
      completionHandler(value)
    }
    let wake = (
      token: UUID().uuidString,
      deadlineMs: Int64(Date().addingTimeInterval(20).timeIntervalSince1970 * 1000)
    )
    let deadline = DispatchWorkItem {
      PushPayloadBridge.shared.expireBackgroundWake(wake.token)
      delivery.finish(reason: "deadline")
    }
    delivery.retainWork(deadline)
    DispatchQueue.main.asyncAfter(deadline: .now() + 25, execute: deadline)
    let silent = isSilentBackgroundPush(userInfo)
    let fallback = {
      guard !delivery.isFinished else { return }
      var forwarded = userInfo
      if silent {
        guard Int64(Date().timeIntervalSince1970 * 1000) < wake.deadlineMs else {
          delivery.finish(reason: "deferred")
          return
        }
        forwarded["peerlink_runner_deadline_ms"] = wake.deadlineMs
        forwarded["peerlink_runner_wake_token"] = wake.token
      }
      self.forwardRemoteNotificationToFlutterFire(application, userInfo: forwarded) { value in
        if silent { PushPayloadBridge.shared.expireBackgroundWake(wake.token) }
        delivery.finish(reason: value == .newData ? "durable"
          : (value == .noData ? "noData" : "fallback"))
      }
    }
    if silent {
      let handedOff = logRemoteNotificationPayload(
        userInfo,
        source: "didReceiveRemoteNotification",
        notifyFlutter: isModerationPolicyPayload(userInfo),
        isSilentBackgroundWake: true,
        wake: wake,
        flutterCompletion: { result in
          guard !delivery.isFinished else { return }
          if result == nil {
            delivery.finish(reason: "durable")
          } else if Int64(Date().timeIntervalSince1970 * 1000) >= wake.deadlineMs
              || (result is FlutterError) {
            delivery.finish(reason: "deferred")
          } else {
            // FlutterFire reuses Runner's Dart owner, without a headless graph.
            fallback()
          }
        }
      )
      if handedOff { return }
    } else {
      logRemoteNotificationPayload(
        userInfo,
        source: "didReceiveRemoteNotification",
        notifyFlutter: isModerationPolicyPayload(userInfo)
      )
    }
    fallback()
  }
}
