import AVFoundation
import SwiftUI
import UIKit

/// Phone-camera QR scanner used only to import the Send-to-JB config payload.
struct QRScannerView: UIViewControllerRepresentable {
  var onCode: (String) -> Void
  var onError: (String) -> Void

  func makeCoordinator() -> Coordinator { Coordinator(onCode: onCode, onError: onError) }

  func makeUIViewController(context: Context) -> ScannerController {
    let vc = ScannerController()
    vc.coordinator = context.coordinator
    return vc
  }

  func updateUIViewController(_ uiViewController: ScannerController, context: Context) {}

  final class Coordinator {
    let onCode: (String) -> Void
    let onError: (String) -> Void
    var delivered = false
    init(onCode: @escaping (String) -> Void, onError: @escaping (String) -> Void) {
      self.onCode = onCode
      self.onError = onError
    }
  }

  final class ScannerController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    var coordinator: Coordinator?
    private let session = AVCaptureSession()
    private var started = false

    override func viewDidLoad() {
      super.viewDidLoad()
      view.backgroundColor = .black
      switch AVCaptureDevice.authorizationStatus(for: .video) {
      case .authorized: setup()
      case .notDetermined:
        AVCaptureDevice.requestAccess(for: .video) { [weak self] ok in
          DispatchQueue.main.async { ok ? self?.setup() : self?.fail("Camera access is off. Enable it in iOS Settings > Glasses AI.") }
        }
      default:
        fail("Camera access is off. Enable it in iOS Settings > Glasses AI.")
      }
    }

    override func viewDidLayoutSubviews() {
      super.viewDidLayoutSubviews()
      view.layer.sublayers?.first { $0 is AVCaptureVideoPreviewLayer }?.frame = view.bounds
    }

    private func setup() {
      guard !started else { return }
      started = true
      guard let device = AVCaptureDevice.default(for: .video),
            let input = try? AVCaptureDeviceInput(device: device) else {
        fail("Couldn't start the camera.")
        return
      }
      session.beginConfiguration()
      if session.canAddInput(input) { session.addInput(input) }
      let output = AVCaptureMetadataOutput()
      if session.canAddOutput(output) {
        session.addOutput(output)
        output.setMetadataObjectsDelegate(self, queue: .main)
        if output.availableMetadataObjectTypes.contains(.qr) {
          output.metadataObjectTypes = [.qr]
        }
      }
      session.commitConfiguration()
      let preview = AVCaptureVideoPreviewLayer(session: session)
      preview.videoGravity = .resizeAspectFill
      preview.frame = view.bounds
      view.layer.insertSublayer(preview, at: 0)
      DispatchQueue.global(qos: .userInitiated).async { self.session.startRunning() }
    }

    private func fail(_ message: String) { coordinator?.onError(message) }

    func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput metadataObjects: [AVMetadataObject], from connection: AVCaptureConnection) {
      guard coordinator?.delivered != true else { return }
      guard let obj = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
            obj.type == .qr,
            let value = obj.stringValue, !value.isEmpty else { return }
      coordinator?.delivered = true
      session.stopRunning()
      coordinator?.onCode(value)
    }

    deinit { if session.isRunning { session.stopRunning() } }
  }
}
