import AVFoundation
import SwiftUI
import UIKit

/// Phone-camera QR scanner used only to import the Send-to-JB config payload.
/// Permission must already have been granted by the caller before this appears.
struct QRScannerView: UIViewControllerRepresentable {
  var onCode: (String) -> Void
  var onError: (String) -> Void

  func makeCoordinator() -> Coordinator { Coordinator(onCode: onCode, onError: onError) }

  func makeUIViewController(context: Context) -> ScannerController {
    let vc = ScannerController()
    vc.coordinator = context.coordinator
    return vc
  }

  func updateUIViewController(_ uiViewController: ScannerController, context: Context) {
    uiViewController.coordinator = context.coordinator
  }

  final class Coordinator {
    let onCode: (String) -> Void
    let onError: (String) -> Void
    var delivered = false
    init(onCode: @escaping (String) -> Void, onError: @escaping (String) -> Void) {
      self.onCode = onCode
      self.onError = onError
    }

    func deliverCode(_ value: String) {
      guard !delivered else { return }
      delivered = true
      DispatchQueue.main.async { self.onCode(value) }
    }

    func deliverError(_ message: String) {
      guard !delivered else { return }
      delivered = true
      DispatchQueue.main.async { self.onError(message) }
    }
  }

  final class ScannerController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    var coordinator: Coordinator?
    private let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "com.jorgeblas.glassesai.qr.session")
    private var preview: AVCaptureVideoPreviewLayer?
    private var configured = false

    override func viewDidLoad() {
      super.viewDidLoad()
      view.backgroundColor = .black
      view.clipsToBounds = true
    }

    override func viewDidAppear(_ animated: Bool) {
      super.viewDidAppear(animated)
      // Permission is requested by Settings *before* this cover is presented.
      // Do not call requestAccess here — doing camera work in viewDidLoad inside a
      // Form-hosted sheet was crashing on present.
      guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
        fail("Camera access is off. Enable it in iOS Settings > Glasses AI, or use Import from Photos.")
        return
      }
      configureIfNeeded()
      startSession()
    }

    override func viewWillDisappear(_ animated: Bool) {
      super.viewWillDisappear(animated)
      stopSession()
    }

    override func viewDidLayoutSubviews() {
      super.viewDidLayoutSubviews()
      preview?.frame = view.bounds
    }

    private func configureIfNeeded() {
      guard !configured else { return }

      guard let device = AVCaptureDevice.default(for: .video) else {
        fail("Couldn't find a camera on this iPhone.")
        return
      }
      let input: AVCaptureDeviceInput
      do {
        input = try AVCaptureDeviceInput(device: device)
      } catch {
        fail("Couldn't start the camera.")
        return
      }
      guard session.canAddInput(input) else {
        fail("Couldn't attach the camera input.")
        return
      }

      session.beginConfiguration()
      session.sessionPreset = .high
      session.addInput(input)

      let output = AVCaptureMetadataOutput()
      guard session.canAddOutput(output) else {
        session.commitConfiguration()
        fail("Couldn't attach the QR reader.")
        return
      }
      session.addOutput(output)
      output.setMetadataObjectsDelegate(self, queue: .main)
      if output.availableMetadataObjectTypes.contains(.qr) {
        output.metadataObjectTypes = [.qr]
      } else {
        session.commitConfiguration()
        fail("QR scanning isn't available on this device.")
        return
      }
      session.commitConfiguration()

      let layer = AVCaptureVideoPreviewLayer(session: session)
      layer.videoGravity = .resizeAspectFill
      layer.frame = view.bounds
      view.layer.insertSublayer(layer, at: 0)
      preview = layer
      configured = true
    }

    private func startSession() {
      sessionQueue.async { [weak self] in
        guard let self, !self.session.isRunning else { return }
        self.session.startRunning()
      }
    }

    private func stopSession() {
      sessionQueue.async { [weak self] in
        guard let self, self.session.isRunning else { return }
        self.session.stopRunning()
      }
    }

    private func fail(_ message: String) {
      coordinator?.deliverError(message)
    }

    func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput metadataObjects: [AVMetadataObject], from connection: AVCaptureConnection) {
      guard let obj = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
            obj.type == .qr,
            let value = obj.stringValue, !value.isEmpty else { return }
      stopSession()
      coordinator?.deliverCode(value)
    }
  }
}

enum QRCodeImageDetector {
  static func string(in image: UIImage) -> String? {
    guard let ci = CIImage(image: image) else { return nil }
    let detector = CIDetector(
      ofType: CIDetectorTypeQRCode,
      context: nil,
      options: [CIDetectorAccuracy: CIDetectorAccuracyHigh]
    )
    let features = detector?.features(in: ci) ?? []
    for feature in features {
      if let qr = feature as? CIQRCodeFeature, let text = qr.messageString, !text.isEmpty {
        return text
      }
    }
    return nil
  }
}
