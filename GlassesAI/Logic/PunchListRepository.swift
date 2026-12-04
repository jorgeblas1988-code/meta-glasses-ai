import Foundation

/// On-device store for punch lists and their photos. Everything lives under `root`
/// (Documents/PunchLists in the app; a temp folder in tests).
public final class PunchListRepository: @unchecked Sendable {
  public let root: URL
  private let fm: FileManager
  private let iso: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime]
    return f
  }()

  public init(root: URL, fileManager: FileManager = .default) {
    self.root = root
    self.fm = fileManager
    try? fm.createDirectory(at: root, withIntermediateDirectories: true)
  }

  public convenience init() {
    let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
      ?? URL(fileURLWithPath: NSTemporaryDirectory())
    self.init(root: docs.appendingPathComponent("PunchLists", isDirectory: true))
  }

  // MARK: - Load / save

  public func loadAll() throws -> [PunchList] {
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    let dirs = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])) ?? []
    var lists: [PunchList] = []
    for dir in dirs {
      let file = dir.appendingPathComponent("list.json")
      guard fm.fileExists(atPath: file.path),
            let data = try? Data(contentsOf: file),
            let list = try? decoder.decode(PunchList.self, from: data) else { continue }
      lists.append(list)
    }
    return lists.sorted { $0.startedAt > $1.startedAt }
  }

  @discardableResult
  public func save(_ list: PunchList) throws -> PunchList {
    let dir = listDir(list.id)
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    let data = try encoder.encode(list)
    try data.write(to: dir.appendingPathComponent("list.json"), options: .atomic)
    return list
  }

  public func delete(_ id: UUID) throws {
    let dir = listDir(id)
    if fm.fileExists(atPath: dir.path) { try fm.removeItem(at: dir) }
  }

  public func photoURL(listID: UUID, fileName: String) -> URL {
    listDir(listID).appendingPathComponent(fileName)
  }

  public func photoData(listID: UUID, fileName: String) -> Data? {
    try? Data(contentsOf: photoURL(listID: listID, fileName: fileName))
  }

  /// Appends an item and writes any JPEGs next to the list. `photos` are raw JPEG bytes, stored as item-NN.jpg
  /// (and item-NN-2.jpg … if more than one).
  @discardableResult
  public func addItem(_ draft: PunchItem, photos: [Data], to list: inout PunchList) throws -> PunchItem {
    var item = draft
    item.number = list.nextNumber
    var names: [String] = []
    let dir = listDir(list.id)
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    for (i, jpeg) in photos.enumerated() where !jpeg.isEmpty {
      let name = i == 0
        ? item.exportPhotoName
        : "item-\(String(format: "%02d", item.number))-\(i + 1).jpg"
      try jpeg.write(to: dir.appendingPathComponent(name), options: .atomic)
      names.append(name)
    }
    item.photoFileNames = names
    list.items.append(item)
    if let c = item.controller { list.currentController = c }
    try save(list)
    return item
  }

  @discardableResult
  public func removeLastItem(from list: inout PunchList) throws -> PunchItem? {
    guard let item = list.items.popLast() else { return nil }
    for name in item.photoFileNames {
      let url = photoURL(listID: list.id, fileName: name)
      try? fm.removeItem(at: url)
    }
    try save(list)
    return item
  }

  @discardableResult
  public func updateItem(_ item: PunchItem, in list: inout PunchList) throws -> PunchItem {
    guard let idx = list.items.firstIndex(where: { $0.id == item.id }) else { return item }
    list.items[idx] = item
    if let c = item.controller { list.currentController = c }
    try save(list)
    return item
  }

  public func end(_ list: inout PunchList, at date: Date = Date()) throws {
    list.endedAt = date
    try save(list)
  }

  // MARK: - Export

  public func csv(for list: PunchList, timeZone: TimeZone = TimeZone(secondsFromGMT: 0)!) -> String {
    let header = "number,controller,station,description,transcript,createdAt,status,photos"
    let rows = list.items.map { item -> String in
      let cols = [
        String(item.number),
        item.controller ?? "",
        item.station ?? "",
        item.description,
        item.rawTranscript,
        iso.string(from: item.createdAt),
        item.status.rawValue,
        item.photoFileNames.joined(separator: ";"),
      ]
      return cols.map(Self.csvEscape).joined(separator: ",")
    }
    return ([header] + rows).joined(separator: "\n") + "\n"
  }

  public func jsonData(for list: PunchList) throws -> Data {
    try encoder.encode(list)
  }

  /// Writes a zip: items.csv, items.json, and photos/item-NN.jpg. Returns the zip URL.
  @discardableResult
  public func exportZip(_ list: PunchList, to directory: URL, fileName: String? = nil) throws -> URL {
    try fm.createDirectory(at: directory, withIntermediateDirectories: true)
    var files: [ZipStore.File] = [
      .init(path: "items.csv", data: Data(csv(for: list).utf8)),
      .init(path: "items.json", data: try jsonData(for: list)),
    ]
    for item in list.items {
      for name in item.photoFileNames {
        if let data = photoData(listID: list.id, fileName: name) {
          files.append(.init(path: "photos/\(name)", data: data))
        }
      }
    }
    let stamp = Self.fileStamp(list.startedAt)
    let name = fileName ?? "punch-list-\(stamp).zip"
    let url = directory.appendingPathComponent(name)
    if fm.fileExists(atPath: url.path) { try fm.removeItem(at: url) }
    try ZipStore.write(files, to: url)
    return url
  }

  public static func csvEscape(_ value: String) -> String {
    if value.contains(",") || value.contains("\"") || value.contains("\n") || value.contains("\r") {
      return "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
    return value
  }

  public static func fileStamp(_ date: Date, timeZone: TimeZone = TimeZone(secondsFromGMT: 0)!) -> String {
    let f = DateFormatter()
    f.timeZone = timeZone
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "yyyy-MM-dd-HHmm"
    return f.string(from: date)
  }

  // MARK: - Private

  private func listDir(_ id: UUID) -> URL { root.appendingPathComponent(id.uuidString, isDirectory: true) }

  private var encoder: JSONEncoder {
    let e = JSONEncoder()
    e.outputFormatting = [.prettyPrinted, .sortedKeys]
    e.dateEncodingStrategy = .iso8601
    return e
  }

  private var decoder: JSONDecoder {
    let d = JSONDecoder()
    d.dateDecodingStrategy = .iso8601
    return d
  }
}
