import UIKit

/// Cheap "is this frame blank?" check: shrinks the frame to 16x16 grayscale and measures brightness / spread.
enum FramePixels {
  static func stats(of jpeg: Data) -> PixelStats? {
    guard let cg = UIImage(data: jpeg)?.cgImage else { return nil }
    let w = 16, h = 16
    var pixels = [UInt8](repeating: 0, count: w * h)
    let ok = pixels.withUnsafeMutableBytes { buf -> Bool in
      guard let ctx = CGContext(
        data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
        space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
      ctx.interpolationQuality = .low
      ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
      return true
    }
    guard ok else { return nil }
    let values = pixels.map(Double.init)
    let mean = values.reduce(0, +) / Double(values.count)
    let variance = values.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(values.count)
    return PixelStats(mean: mean, stdDev: variance.squareRoot())
  }
}
