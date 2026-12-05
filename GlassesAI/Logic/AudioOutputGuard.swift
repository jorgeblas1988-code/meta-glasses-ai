import Foundation

/// Pure classification of iOS audio port types so we can unit-test "is this the phone speaker?".
public enum AudioOutputGuard {
  public static func isBuiltInSpeaker(portType: String) -> Bool {
    let t = portType.replacingOccurrences(of: "-", with: "").replacingOccurrences(of: " ", with: "").lowercased()
    return t == "speaker" || t.contains("builtinspeaker") || t == "receiver" || t.contains("builtinreceiver")
  }

  public static func isGlassesPort(portName: String, portType: String) -> Bool {
    let t = portType.lowercased()
    let n = portName.lowercased()
    if t.contains("bluetooth") { return n.contains("glass") || n.contains("meta") || n.contains("ray-ban") || n.contains("rayban") || !isBuiltInSpeaker(portType: portType) && t.contains("bluetooth") }
    return n.contains("glass") || n.contains("meta")
  }

  /// True when the glasses are connected but iOS is playing through the phone's built-in speaker — we must fix the route before TTS or a chime.
  public static func needsReroute(outputPortType: String, glassesConnected: Bool) -> Bool {
    glassesConnected && isBuiltInSpeaker(portType: outputPortType)
  }
}
