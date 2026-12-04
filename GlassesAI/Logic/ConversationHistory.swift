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

  public mutating func add(question: String, answer: String, now: Date = Date()) {
    _ = recent(now: now)
    turns.append(ChatTurn(role: "user", text: question))
    turns.append(ChatTurn(role: "assistant", text: answer))
    if turns.count > maxTurns { turns.removeFirst(turns.count - maxTurns) }
    lastActivity = now
  }

  public mutating func clear() { turns.removeAll(); lastActivity = nil }
}
