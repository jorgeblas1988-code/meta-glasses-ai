import Foundation

/// What is plugged into or paired with the phone. Used for labels, the preferred-device setting,
/// and meeting source switches. Port type strings match AVAudioSession raw values.
public enum AudioDeviceKind: String, Codable, Equatable, Sendable {
  case metaGlasses
  case airPods
  case bluetoothHeadset
  case wiredHeadphones
  case builtInMic
  case builtInSpeaker
  case unknown

  public var displayName: String {
    switch self {
    case .metaGlasses: return "Meta glasses"
    case .airPods: return "AirPods"
    case .bluetoothHeadset: return "Bluetooth headset"
    case .wiredHeadphones: return "Wired earphones"
    case .builtInMic: return "iPhone microphone"
    case .builtInSpeaker: return "iPhone speaker"
    case .unknown: return "Audio device"
    }
  }
}

public enum PreferredAudioDevice: String, Codable, Equatable, Sendable, CaseIterable {
  case automatic
  case metaGlasses
  case airPods
  case bluetoothHeadset
  case wiredHeadphones
  case builtInMic

  public var displayName: String {
    switch self {
    case .automatic: return "Automatic"
    case .metaGlasses: return "Meta glasses"
    case .airPods: return "AirPods"
    case .bluetoothHeadset: return "Bluetooth headset"
    case .wiredHeadphones: return "Wired earphones"
    case .builtInMic: return "iPhone microphone"
    }
  }

  public var kind: AudioDeviceKind? {
    switch self {
    case .automatic: return nil
    case .metaGlasses: return .metaGlasses
    case .airPods: return .airPods
    case .bluetoothHeadset: return .bluetoothHeadset
    case .wiredHeadphones: return .wiredHeadphones
    case .builtInMic: return .builtInMic
    }
  }
}

public struct AudioDeviceLabel: Equatable, Sendable {
  public var kind: AudioDeviceKind
  public var name: String

  public init(kind: AudioDeviceKind, name: String) {
    self.kind = kind
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    self.name = trimmed.isEmpty ? kind.displayName : trimmed
  }

  /// "AirPods Pro (AirPods)" or just the kind when the port name is generic.
  public var badge: String {
    if name.caseInsensitiveCompare(kind.displayName) == .orderedSame { return kind.displayName }
    return "\(name) (\(kind.displayName))"
  }
}

public enum AudioDeviceClassifier {
  public static func classify(portName: String, portType: String) -> AudioDeviceLabel {
    let name = portName.trimmingCharacters(in: .whitespacesAndNewlines)
    let type = portType.replacingOccurrences(of: "-", with: "").replacingOccurrences(of: " ", with: "").lowercased()
    let folded = name.lowercased()
    let kind = kind(name: folded, type: type)
    let title = name.isEmpty ? kind.displayName : name
    return AudioDeviceLabel(kind: kind, name: title)
  }

  public static func matches(_ portName: String, _ portType: String, preferred: PreferredAudioDevice) -> Bool {
    guard let want = preferred.kind else { return true }
    return classify(portName: portName, portType: portType).kind == want
  }

  /// Warning when the live input is the phone, or it is not the device the user preferred.
  /// Nil when the route is fine.
  public static func banner(active: AudioDeviceLabel?, preferred: PreferredAudioDevice, allowPhoneFallback: Bool) -> String? {
    guard let active else {
      return allowPhoneFallback ? nil : "No microphone is active. Connect glasses, AirPods, or earphones, or turn on phone mic fallback in Settings."
    }
    if let want = preferred.kind, active.kind != want {
      return "Using \(active.badge). Preferred device is \(want.displayName)."
    }
    if active.kind == .builtInMic && !allowPhoneFallback && preferred == .automatic {
      return "Using \(active.name). Connect glasses, AirPods, or earphones, or turn on phone mic fallback in Settings."
    }
    if active.kind == .builtInSpeaker {
      return "Audio is on the \(active.name). Connect a headset to use its microphone."
    }
    return nil
  }

  private static func kind(name: String, type: String) -> AudioDeviceKind {
    if name.contains("airpod") { return .airPods }
    if name.contains("earpod") || name.contains("ear pod") { return .wiredHeadphones }
    if name.contains("glass") || name.contains("ray-ban") || name.contains("rayban") || name.contains("meta") {
      return .metaGlasses
    }
    if type.contains("headphones") || type.contains("headsetmic") || type.contains("lineout") {
      return .wiredHeadphones
    }
    if type.contains("builtinmic") || (type.contains("builtin") && type.contains("mic")) || type == "microphone" {
      return .builtInMic
    }
    if type.contains("builtinspeaker") || type == "speaker" || type.contains("builtinreceiver") || type == "receiver" {
      return .builtInSpeaker
    }
    if type.contains("bluetooth") { return .bluetoothHeadset }
    if name.isEmpty { return .unknown }
    return .unknown
  }
}
