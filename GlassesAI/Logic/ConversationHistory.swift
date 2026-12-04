import Foundation

/// Short, text-only conversation memory (images are never kept) that expires after a pause.
public struct ConversationHistory: Sendable {
  public private(set) var turns: [ChatTurn] = []
  public var maxTurns: Int
  public var expiry: TimeInterval
  private var lastActivity: Date?

  public init(maxTurns: Int = 8, expiry: TimeInterval = 300) {
    self.maxTurns = maxTurns
    self.expiry = expiry
  }

  public mutating func recent(now: Date = Date()) -> [ChatTurn] {
    if let last = lastActivity, now.timeIntervalSince(last) > expiry { turns.removeAll() }
    return turns
  }

  /// Stands in for an answer that described a photo. The description itself is never replayed: the model
  /// would parrot an old scene as if it were the current view.
  public static let photoAnswerPlaceholder = "(I answered that from a photo that is gone now.)"

  public mutating func add(question: String, answer: String, hadPhoto: Bool = false, now: Date = Date()) {
    _ = recent(now: now)
    turns.append(ChatTurn(role: "user", text: question))
    turns.append(ChatTurn(role: "assistant", text: hadPhoto ? Self.photoAnswerPlaceholder : answer))
    if turns.count > maxTurns { turns.removeFirst(turns.count - maxTurns) }
    lastActivity = now
  }

  public mutating func clear() { turns.removeAll(); lastActivity = nil }
}
