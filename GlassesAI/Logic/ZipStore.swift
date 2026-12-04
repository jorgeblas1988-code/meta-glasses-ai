import Foundation

/// Minimal ZIP writer (STORE / no compression) so an export can be packed without extra libraries.
/// Tested on Linux and used on iOS for the punch-list share file.
public enum ZipStore {
  public struct File: Sendable {
    public var path: String
    public var data: Data
    public init(path: String, data: Data) { self.path = path; self.data = data }
  }

  public static func pack(_ files: [File]) -> Data {
    var locals = Data()
    var central = Data()
    var offset: UInt32 = 0
    for file in files {
      let name = Data(file.path.replacingOccurrences(of: "\\", with: "/").utf8)
      let crc = CRC32.hash(file.data)
      let size = UInt32(file.data.count)
      var local = Data()
      local.append(contentsOf: [0x50, 0x4b, 0x03, 0x04]) // local header
      local.append(contentsOf: u16(20))                  // version needed
      local.append(contentsOf: u16(0))                   // flags
      local.append(contentsOf: u16(0))                   // STORE
      local.append(contentsOf: u16(0))                   // time
      local.append(contentsOf: u16(0))                   // date
      local.append(contentsOf: u32(crc))
      local.append(contentsOf: u32(size))
      local.append(contentsOf: u32(size))
      local.append(contentsOf: u16(UInt16(name.count)))
      local.append(contentsOf: u16(0))                   // extra len
      local.append(name)
      local.append(file.data)
      locals.append(local)

      var dir = Data()
      dir.append(contentsOf: [0x50, 0x4b, 0x01, 0x02])   // central header
      dir.append(contentsOf: u16(20))                    // version made by
      dir.append(contentsOf: u16(20))                    // version needed
      dir.append(contentsOf: u16(0))
      dir.append(contentsOf: u16(0))
      dir.append(contentsOf: u16(0))
      dir.append(contentsOf: u16(0))
      dir.append(contentsOf: u32(crc))
      dir.append(contentsOf: u32(size))
      dir.append(contentsOf: u32(size))
      dir.append(contentsOf: u16(UInt16(name.count)))
      dir.append(contentsOf: u16(0))                     // extra
      dir.append(contentsOf: u16(0))                     // comment
      dir.append(contentsOf: u16(0))                     // disk
      dir.append(contentsOf: u16(0))                     // int attrs
      dir.append(contentsOf: u32(0))                     // ext attrs
      dir.append(contentsOf: u32(offset))
      dir.append(name)
      central.append(dir)
      offset += UInt32(local.count)
    }
    var end = Data()
    end.append(contentsOf: [0x50, 0x4b, 0x05, 0x06])
    end.append(contentsOf: u16(0))
    end.append(contentsOf: u16(0))
    end.append(contentsOf: u16(UInt16(files.count)))
    end.append(contentsOf: u16(UInt16(files.count)))
    end.append(contentsOf: u32(UInt32(central.count)))
    end.append(contentsOf: u32(UInt32(locals.count)))
    end.append(contentsOf: u16(0))
    var out = Data()
    out.append(locals)
    out.append(central)
    out.append(end)
    return out
  }

  public static func write(_ files: [File], to url: URL) throws {
    try pack(files).write(to: url, options: .atomic)
  }

  private static func u16(_ v: UInt16) -> [UInt8] {
    [UInt8(v & 0xff), UInt8((v >> 8) & 0xff)]
  }
  private static func u32(_ v: UInt32) -> [UInt8] {
    [UInt8(v & 0xff), UInt8((v >> 8) & 0xff), UInt8((v >> 16) & 0xff), UInt8((v >> 24) & 0xff)]
  }
}

enum CRC32 {
  private static let table: [UInt32] = {
    (0..<256).map { i -> UInt32 in
      var c = UInt32(i)
      for _ in 0..<8 { c = (c & 1) != 0 ? (0xedb88320 ^ (c >> 1)) : (c >> 1) }
      return c
    }
  }()

  static func hash(_ data: Data) -> UInt32 {
    var c: UInt32 = 0xffffffff
    for b in data { c = table[Int((c ^ UInt32(b)) & 0xff)] ^ (c >> 8) }
    return c ^ 0xffffffff
  }
}
