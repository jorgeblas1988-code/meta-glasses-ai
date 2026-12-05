import Foundation

/// A camera frame together with the moment it was captured on the phone.
public struct CapturedFrame: Equatable, Sendable {
  public var jpeg: Data
  public var capturedAt: Date
  public var width: Int
  public var height: Int
  public init(jpeg: Data, capturedAt: Date, width: Int = 0, height: Int = 0) {
    self.jpeg = jpeg; self.capturedAt = capturedAt; self.width = width; self.height = height
  }
}

/// Average brightness (0-255) and spread of a small grayscale thumbnail of the frame.
public struct PixelStats: Equatable, Sendable {
  public var mean: Double
  public var stdDev: Double
  public init(mean: Double, stdDev: Double) { self.mean = mean; self.stdDev = stdDev }
}

public enum FrameVerdict: Equatable, Sendable {
  case ok
  case noFrame
  case notJPEG
  case tooSmall(bytes: Int)
  /// Captured before the question ended (or too long ago) — never sent.
  case stale(reason: String)
  case blank(reason: String)

  public var isOK: Bool { if case .ok = self { return true }; return false }

  public var logText: String {
    switch self {
    case .ok: return "ok"
    case .noFrame: return "no frame arrived"
    case .notJPEG: return "bytes are not a JPEG"
    case .tooSmall(let b): return "frame too small (\(b) bytes)"
    case .stale(let r): return "stale frame (\(r))"
    case .blank(let r): return "blank frame (\(r))"
    }
  }
}

/// Decides whether a camera frame may be sent to the AI. A frame must be a real, non-blank JPEG that was
/// captured AFTER the question ended, for this request only.
public enum FrameCheck {
  public static let minBytes = 3_000
  /// Frame older than this when it is about to be sent counts as stale.
  public static let maxAge: TimeInterval = 8
  /// Brightness below this with almost no variation = black frame; above `maxMeanFlat` = flat white.
  public static let blackMean = 6.0
  public static let flatStdDev = 2.0

  public static func looksLikeJPEG(_ data: Data) -> Bool {
    guard data.count >= 4 else { return false }
    let b = [UInt8](data.prefix(3)), e = [UInt8](data.suffix(2))
    return b == [0xFF, 0xD8, 0xFF] && e == [0xFF, 0xD9]
  }

  public static func evaluate(
    frame: CapturedFrame?,
    questionEndedAt: Date,
    now: Date = Date(),
    stats: PixelStats? = nil
  ) -> FrameVerdict {
    guard let frame else { return .noFrame }
    guard looksLikeJPEG(frame.jpeg) else { return .notJPEG }
    guard frame.jpeg.count >= minBytes else { return .tooSmall(bytes: frame.jpeg.count) }
    if frame.capturedAt < questionEndedAt {
      let early = questionEndedAt.timeIntervalSince(frame.capturedAt)
      return .stale(reason: String(format: "captured %.1f s before the question ended", early))
    }
    let age = now.timeIntervalSince(frame.capturedAt)
    if age > maxAge { return .stale(reason: String(format: "%.1f s old", age)) }
    if let stats, isUnusable(stats) {
      return .blank(reason: String(format: "brightness %.0f, variation %.1f", stats.mean, stats.stdDev))
    }
    return .ok
  }

  /// Only a truly flat black or flat white frame is rejected. A dark but textured room is a real photo.
  public static func isUnusable(_ stats: PixelStats) -> Bool {
    if stats.stdDev < 1.0 { return true }   // no texture at all (true black/white/gray frame)
    return stats.stdDev < flatStdDev && (stats.mean < 18 || stats.mean > 240)
  }

  /// "0.4 s old, 38 KB, 504x896" for the activity log.
  public static func describe(_ frame: CapturedFrame, now: Date = Date()) -> String {
    let age = max(0, now.timeIntervalSince(frame.capturedAt))
    let size = frame.width > 0 ? ", \(frame.width)x\(frame.height)" : ""
    return String(format: "%.1f s old, %d KB%@", age, max(1, frame.jpeg.count / 1024), size)
  }
}

public enum ImageGuard {
  public static let noImageDirective =
    "No image is attached to this message, so you cannot see anything right now. "
    + "Never describe a scene, people, objects, food or surroundings, and never claim to see anything. "
    + "If asked what you see or to look at something, say you couldn't get a picture. "
    + "Ignore any scene described earlier in this conversation: it was from a past photo that is gone."

  public static let withImageDirective =
    "The attached image is a fresh photo from the user's glasses, taken just now. "
    + "Describe only what is actually visible in it, and don't reuse anything said about earlier photos."

  public static func adding(to prompt: String, hasImage: Bool) -> String {
    let d = hasImage ? withImageDirective : noImageDirective
    let t = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
    return t.isEmpty ? d : t + "\n" + d
  }

  /// Spoken when a question needs a picture and no fresh, valid frame arrived. The AI is not called.
  public static func noPictureLine(language: String?) -> String {
    ListeningLanguage.languageCode(of: language ?? "en") == "es"
      ? "No pude obtener una imagen de los lentes, inténtalo de nuevo."
      : "I couldn't get a picture from the glasses, try again."
  }
}
