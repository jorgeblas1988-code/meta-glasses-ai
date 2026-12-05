import Foundation
import MWDATCamera
import MWDATCore
import SwiftUI
import UIKit

/// Wraps Meta's Wearables Device Access Toolkit (DAT) 1.1:
///   Wearables.configure() -> startRegistration() -> createSession(AutoDeviceSelector) -> session.start()
///   -> requestPermission(.camera) -> session.addCamera(config) -> camera.stream.start() -> frames
/// API shapes verified against the 1.1.0 .swiftinterface files and Meta's CameraAccess sample.
@MainActor
final class GlassesManager: ObservableObject {
  // MARK: Published UI state
  @Published private(set) var registrationState: RegistrationState
  @Published private(set) var deviceSummaries: [String] = []
  @Published private(set) var hasActiveDevice = false
  @Published private(set) var sessionState: DeviceSessionState = .idle
  @Published private(set) var streamState: StreamState = .stopped
  @Published private(set) var cameraPermissionGranted: Bool?
  @Published private(set) var lastError: String?
  @Published private(set) var needsFirmwareUpdate = false
  @Published private(set) var needsGlassesAppUpdate = false

  // MARK: Private
  private let wearables: WearablesInterface
  private let selector: AutoDeviceSelector
  private var deviceSession: DeviceSession?
  private var camera: Camera?
  private let sessionTokens = ListenerTokenBag()
  private let streamTokens = ListenerTokenBag()
  private var tasks: [Task<Void, Never>] = []
  private let frames = FrameStore()
  private var streamFailed = false
  private var captureStartedAt = Date()

  /// One-line camera diagnostics for the Activity log (start / state / first frame / errors).
  var onDiagnostic: ((String) -> Void)?
  private func diag(_ text: String) { onDiagnostic?(text) }

  init() {
    wearables = Wearables.shared
    selector = AutoDeviceSelector(wearables: wearables)
    registrationState = wearables.registrationState
    refreshDevices(wearables.devices)

    tasks.append(Task { [weak self] in
      guard let stream = self?.wearables.registrationStateStream() else { return }
      for await state in stream { self?.registrationState = state }
    })
    tasks.append(Task { [weak self] in
      guard let stream = self?.wearables.devicesStream() else { return }
      for await ids in stream { self?.refreshDevices(ids) }
    })
    tasks.append(Task { [weak self] in
      guard let stream = self?.selector.activeDeviceStream() else { return }
      for await id in stream { self?.hasActiveDevice = (id != nil) }
    })
  }

  var isRegistered: Bool { registrationState == .registered }
  var sessionIsLive: Bool { sessionState == .started }

  // MARK: - Registration & URL callback

  func connect() {
    guard registrationState != .registering else { return }
    Task {
      do { try await wearables.startRegistration() }
      catch let e as RegistrationError { lastError = e.description }
      catch { lastError = error.localizedDescription }
    }
  }

  func disconnect() {
    Task {
      do { try await wearables.startUnregistration() }
      catch { lastError = error.localizedDescription }
    }
  }

  /// Call from `.onOpenURL`. Meta AI calls back with `metaWearablesAction` after registration/permission flows.
  func handle(url: URL) {
    guard
      let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
      comps.queryItems?.contains(where: { $0.name == "metaWearablesAction" }) == true
    else { return }
    Task {
      do { _ = try await wearables.handleUrl(url) }
      catch let e as WearablesHandleURLError { lastError = e.description }
      catch { lastError = error.localizedDescription }
    }
  }

  func openFirmwareUpdate() { Task { try? await wearables.openFirmwareUpdate() } }
  func openGlassesAppUpdate() { Task { try? await wearables.openDATGlassesAppUpdate() } }

  // MARK: - Permissions

  /// Opens the Meta AI app to grant this app camera access (one-time).
  @discardableResult
  func ensureCameraPermission() async -> Bool {
    do {
      if try await wearables.checkPermissionStatus(.camera) == .granted {
        cameraPermissionGranted = true
        return true
      }
      let status = try await wearables.requestPermission(.camera)
      cameraPermissionGranted = (status == .granted)
      if status != .granted { lastError = "Camera permission was denied in Meta AI." }
      return status == .granted
    } catch {
      lastError = error.localizedDescription
      cameraPermissionGranted = false
      return false
    }
  }

  // MARK: - Session

  /// Creates and starts a DeviceSession if none is live. Returns true when `.started`.
  @discardableResult
  func ensureSession(timeout: TimeInterval = 20) async -> Bool {
    if let s = deviceSession, s.state == .started || s.state == .starting || s.state == .paused {
      return await waitForSessionStarted(timeout: timeout)
    }
    guard isRegistered else { lastError = "Glasses aren't connected yet. Tap Connect glasses first."; return false }
    do throws(DeviceSessionError) {
      let session = try wearables.createSession(deviceSelector: selector)
      deviceSession = session
      observe(session)
      sessionState = .starting
      try session.start()
    } catch {
      handle(sessionError: error)
      sessionState = .idle
      cleanupSession()
      return false
    }
    return await waitForSessionStarted(timeout: timeout)
  }

  private func waitForSessionStarted(timeout: TimeInterval) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
      if sessionState == .started { return true }
      if sessionState == .stopped || sessionState == .idle { return false }
      try? await Task.sleep(nanoseconds: 150_000_000)
    }
    return sessionState == .started
  }

  func stopSession() {
    stopCamera()
    deviceSession?.stop()
  }

  private func observe(_ session: DeviceSession) {
    session.statePublisher.listen { [weak self] state in
      Task { @MainActor in
        guard let self else { return }
        self.sessionState = state
        if state == .stopped { self.stopCamera(); self.cleanupSession() }
      }
    }.store(in: sessionTokens)
    session.errorPublisher.listen { [weak self] error in
      Task { @MainActor in self?.handle(sessionError: error) }
    }.store(in: sessionTokens)
  }

  private func cleanupSession() {
    sessionTokens.clear()
    deviceSession = nil
  }

  private func handle(sessionError error: DeviceSessionError) {
    if error == .datAppOnTheGlassesUpdateRequired {
      needsGlassesAppUpdate = true
      lastError = error.localizedDescription     // the user has to act on this one
    } else {
      // Everything else is logged, not shown as a modal alert — the app carries on (without a photo).
      diag("Glasses session error: \(error.localizedDescription)")
    }
  }

  // MARK: - Camera capture (on demand)

  /// Starts a short-lived camera stream. Call ONLY while the microphone / speech recognition is stopped
  /// (the Bluetooth Classic stream and the HFP mic share the link and starve each other).
  func beginCapture(sessionTimeout: TimeInterval = 6) async {
    frames.begin()
    streamFailed = false
    captureStartedAt = Date()
    diag("Camera: starting stream")
    guard await ensureSession(timeout: sessionTimeout) else {
      diag("Camera: glasses session not ready after \(Int(sessionTimeout)) s — continuing without a photo")
      return
    }
    guard camera == nil, let session = deviceSession, session.state == .started else {
      diag("Camera: a camera is already attached or the session isn't started — continuing without a photo")
      return
    }
    if cameraPermissionGranted != true {
      guard await ensureCameraPermission() else { diag("Camera: permission not granted"); return }
    }
    // .raw frames decode straight to UIImage. .medium = 504x896. 7 fps is plenty for a still look
    // and keeps the (Bluetooth/Wi-Fi) link light. Valid frame rates: 2, 7, 15, 24, 30.
    let config = StreamConfiguration(videoCodec: .raw, resolution: .medium, frameRate: 7)
    do {
      guard let cam = try session.addCamera(config: config) else {
        diag("Camera: couldn't create the glasses camera")
        return
      }
      camera = cam
      listen(to: cam.stream)
      streamState = .starting
      cam.stream.start()
    } catch {
      camera = nil
      diag("Camera: couldn't start — \(error.localizedDescription)")
    }
  }

  /// Start stream → first frame → stop stream, all within `totalTimeout` seconds (a failure never delays the
  /// answer by much more than that). Mic / speech recognition must be stopped by the caller.
  func capturePhoto(totalTimeout: TimeInterval = 5.0) async -> CapturedFrame? {
    if let frame = await captureOnce(totalTimeout: totalTimeout) { return frame }
    diag("Camera: first attempt had no usable frame — retrying the stream once")
    try? await Task.sleep(nanoseconds: 350_000_000)
    return await captureOnce(totalTimeout: totalTimeout)
  }

  private func captureOnce(totalTimeout: TimeInterval) async -> CapturedFrame? {
    let started = Date()
    await beginCapture(sessionTimeout: min(3.0, totalTimeout))
    let remaining = max(0.8, totalTimeout - Date().timeIntervalSince(started))
    return await endCapture(waitForFirstFrame: remaining)
  }

  /// Stops the stream and returns the newest frame captured during THIS capture (nil if none arrived).
  /// The frame store is wiped, so the frame can never be returned twice.
  /// If the stream was started moments ago, waits briefly for the first frame.
  func endCapture(waitForFirstFrame: TimeInterval = 4.0) async -> CapturedFrame? {
    if camera != nil, !frames.hasFrame() {
      let deadline = Date().addingTimeInterval(waitForFirstFrame)
      while !frames.hasFrame(), Date() < deadline, camera != nil, !streamFailed {
        try? await Task.sleep(nanoseconds: 100_000_000)
      }
    }
    let frame = frames.finish()
    let took = String(format: "%.1f", Date().timeIntervalSince(captureStartedAt))
    if let frame {
      diag("Camera: frame received (\(frame.jpeg.count / 1024) KB) \(took) s after start; stopping stream")
    } else {
      diag("Camera: no frame after \(took) s\(streamFailed ? " (stream error)" : ""); stopping stream")
    }
    stopCamera()
    return frame
  }

  func stopCamera() {
    if camera != nil { diag("Camera: stream stopped") }
    camera?.stop()   // cascades to the stream and detaches the camera so addCamera() can run again
    camera = nil
    streamTokens.clear()
    streamState = .stopped
  }

  private func listen(to stream: MWDATCamera.Stream) {
    let frames = self.frames
    stream.statePublisher.listen { [weak self] state in
      Task { @MainActor in
        self?.streamState = state
        self?.diag("Camera: stream state → \(state)")
      }
    }.store(in: streamTokens)

    // Runs off the main thread; convert to JPEG at most ~3x/second.
    stream.videoFramePublisher.listen { frame in
      guard frames.shouldConvertNow() else { return }
      guard let image = frame.makeUIImage() else { return }
      if let data = image.jpegData(compressionQuality: 0.75) {
        // Skip true black / flat frames and keep waiting for a real one (first frames after the stream starts are often black).
        if data.count < FrameCheck.minBytes || !FrameCheck.looksLikeJPEG(data) { return }
        if let stats = FramePixels.stats(of: data), FrameCheck.isUnusable(stats) { return }
        frames.store(data, preview: image)
      }
    }.store(in: streamTokens)

    stream.errorPublisher.listen { [weak self] error in
      Task { @MainActor in self?.handle(streamError: error) }
    }.store(in: streamTokens)
  }

  /// "Critical error, the stream should end" and friends: log it, stop the stream, carry on without a photo.
  /// (No modal alert — the app keeps listening.)
  private func handle(streamError error: Error) {
    streamFailed = true
    diag("Camera stream error: \(error.localizedDescription) — stopping the stream, continuing without a photo")
    stopCamera()
  }

  var latestPreview: UIImage? { frames.latestPreview() }

  // MARK: - Devices

  private func refreshDevices(_ ids: [DeviceIdentifier]) {
    deviceSummaries = ids.map { id in
      guard let d = wearables.deviceForIdentifier(id) else { return id }
      // deviceType() is how the SDK classifies the model: e.g. .metaGlasses for the Adventurer.
      return "\(d.nameOrId()) — type: \(d.deviceType().rawValue), \(d.compatibility().displayString)"
    }
    needsFirmwareUpdate = ids.contains { wearables.deviceForIdentifier($0)?.compatibility() == .deviceUpdateRequired }
  }
}

/// Thread-safe holder for the newest JPEG frame of the CURRENT capture (written from the SDK's callback thread).
/// Frames are only accepted between `begin()` and `finish()`; every frame carries its capture time, and nothing
/// survives `finish()` — a later request can never pick up an earlier request's frame.
final class FrameStore: @unchecked Sendable {
  private let lock = NSLock()
  private var jpeg: Data?
  private var preview: UIImage?
  private var capturedAt: Date?
  private var size = CGSize.zero
  private var accepting = false
  private var lastConvert = Date.distantPast

  /// Wipes any old frame and starts accepting new ones.
  func begin() {
    lock.lock(); defer { lock.unlock() }
    jpeg = nil; preview = nil; capturedAt = nil; size = .zero; lastConvert = .distantPast; accepting = true
  }

  /// Returns the newest frame of this capture and wipes the store.
  func finish() -> CapturedFrame? {
    lock.lock(); defer { lock.unlock() }
    accepting = false
    defer { jpeg = nil; preview = nil; capturedAt = nil; size = .zero }
    guard let jpeg, let capturedAt else { return nil }
    return CapturedFrame(jpeg: jpeg, capturedAt: capturedAt, width: Int(size.width), height: Int(size.height))
  }

  func clear() {
    lock.lock(); defer { lock.unlock() }
    jpeg = nil; preview = nil; capturedAt = nil; size = .zero; accepting = false; lastConvert = .distantPast
  }

  func shouldConvertNow() -> Bool {
    lock.lock(); defer { lock.unlock() }
    guard accepting else { return false }
    let now = Date()
    if now.timeIntervalSince(lastConvert) < 0.3 { return false }
    lastConvert = now
    return true
  }

  func store(_ data: Data, preview image: UIImage) {
    lock.lock(); defer { lock.unlock() }
    guard accepting else { return }
    jpeg = data; preview = image; capturedAt = Date(); size = image.size
  }
  func hasFrame() -> Bool { lock.lock(); defer { lock.unlock() }; return jpeg != nil }
  func latestPreview() -> UIImage? { lock.lock(); defer { lock.unlock() }; return preview }
}

extension GlassesManager {
  func clearError() { lastError = nil }
}
