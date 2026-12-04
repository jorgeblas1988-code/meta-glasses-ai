import UIKit

enum JPEGPrep {
  /// Shrinks a JPEG so its long edge is at most `maxEdge`, encoded at `quality`.
  static func prepared(_ data: Data, maxEdge: CGFloat = 1600, quality: CGFloat = 0.7) -> Data {
    guard let image = UIImage(data: data) else { return data }
    let size = image.size
    let longest = max(size.width, size.height)
    let output: UIImage
    if longest > maxEdge, longest > 0 {
      let scale = maxEdge / longest
      let newSize = CGSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
      let format = UIGraphicsImageRendererFormat.default()
      format.scale = 1
      format.opaque = true
      output = UIGraphicsImageRenderer(size: newSize, format: format).image { _ in
        image.draw(in: CGRect(origin: .zero, size: newSize))
      }
    } else {
      output = image
    }
    return output.jpegData(compressionQuality: quality) ?? data
  }
}
