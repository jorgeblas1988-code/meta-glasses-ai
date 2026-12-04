import SwiftUI
import UIKit

/// UIKit share sheet so a punch-list zip (or any file) can be sent to Files, Mail, Dropbox, etc.
struct ActivityShareView: UIViewControllerRepresentable {
  var items: [Any]
  func makeUIViewController(context: Context) -> UIActivityViewController {
    UIActivityViewController(activityItems: items, applicationActivities: nil)
  }
  func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
