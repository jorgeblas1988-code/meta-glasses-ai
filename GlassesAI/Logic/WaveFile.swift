import Foundation

/// 16-bit PCM WAV (little-endian). Used to send question audio to Grok Speech-to-Text.
public enum WaveFile {
  public static func pcm16(samples: [Int16], sampleRate: Int, channels: Int = 1) -> Data {
    let ch = max(1, channels)
    let rate = max(1, sampleRate)
    func le32(_ v: UInt32) -> [UInt8] { (0..<4).map { UInt8((v >> (8 * UInt32($0))) & 0xFF) } }
    func le16(_ v: UInt16) -> [UInt8] { [UInt8(v & 0xFF), UInt8(v >> 8)] }
    let dataSize = UInt32(samples.count * 2)
    var d = Data()
    d.append(contentsOf: Array("RIFF".utf8)); d.append(contentsOf: le32(36 + dataSize))
    d.append(contentsOf: Array("WAVEfmt ".utf8)); d.append(contentsOf: le32(16))
    d.append(contentsOf: le16(1)); d.append(contentsOf: le16(UInt16(ch)))
    d.append(contentsOf: le32(UInt32(rate)))
    d.append(contentsOf: le32(UInt32(rate) * UInt32(ch) * 2))
    d.append(contentsOf: le16(UInt16(ch * 2))); d.append(contentsOf: le16(16))
    d.append(contentsOf: Array("data".utf8)); d.append(contentsOf: le32(dataSize))
    for s in samples { d.append(contentsOf: le16(UInt16(bitPattern: s))) }
    return d
  }

  public static func duration(sampleCount: Int, sampleRate: Int, channels: Int = 1) -> Double {
    let denom = Double(max(1, sampleRate) * max(1, channels))
    return Double(sampleCount) / denom
  }
}
