import Foundation

enum Build {
  /// Set per target in project.yml via SWIFT_ACTIVE_COMPILATION_CONDITIONS.
  static var flavorDescription: String {
    #if STREAM_CLASSIC
    return "Bluetooth Classic stream (free Apple ID OK)"
    #else
    return "Wi-Fi stream (needs paid Apple team)"
    #endif
  }

  /// Value of MWDAT > MetaAppID from Info.plist ("0"/empty = Developer Mode, no attestation).
  static var metaAppID: String {
    let mwdat = Bundle.main.object(forInfoDictionaryKey: "MWDAT") as? [String: Any]
    return (mwdat?["MetaAppID"] as? String) ?? ""
  }
}
