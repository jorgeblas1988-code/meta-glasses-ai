import Foundation

/// Decisions about what happens AFTER the wake phrase was heard. Pure so it can be unit-tested.
///
/// v1.1.4: the wake phrase must never lead to an instant "drop". Nothing may finish or cancel inside
/// the grace window, a recognizer that ends/errors that isn't the transcript source is ignored,
/// and when every recognizer dies early the listener restarts them (engine + tap stay up) instead of cancelling.
public enum AwakePolicy {
  /// Nothing finishes or cancels in the first moments after the wake phrase.
  public static let grace: TimeInterval = 1.5
  /// Longest a question can run.
  public static let maxQuestionAge: TimeInterval = 25
  /// How many times the recognizers are restarted in the awake state before giving up.
  /// Generous: the clock (`startWindow`) decides when to give up, not the restart count. On-device tasks often
  /// end after 1-3 s of silence, so a person who pauses after "Hey JB" burns through several tasks.
  public static let maxAwakeRestarts = 30
  /// Seconds the user has to START speaking after the wake phrase.
  public static let startWindow: TimeInterval = 8
  /// The end-of-question silence is kept inside this range whatever the slider says.
  public static let silenceRange: ClosedRange<TimeInterval> = 1.5...3.0

  public static func effectiveSilence(_ requested: TimeInterval) -> TimeInterval {
    min(max(requested, silenceRange.lowerBound), silenceRange.upperBound)
  }

  /// How long to wait for any words after the wake phrase before cancelling: at least `startWindow` (8 s),
  /// and never less than grace + silence timeout + 1 s.
  public static func emptyCancelAfter(silenceTimeout: TimeInterval) -> TimeInterval {
    max(startWindow, grace + effectiveSilence(silenceTimeout) + 1)
  }

  public enum Tick: Equatable, Sendable {
    case wait
    case finish(String)
    case cancel(String)
  }

  /// Called ~every 150 ms while awake.
  public static func tick(
    age: TimeInterval, quiet: TimeInterval, questionEmpty: Bool,
    silenceTimeout: TimeInterval, nearTaskLimit: Bool
  ) -> Tick {
    if questionEmpty {
      let limit = emptyCancelAfter(silenceTimeout: silenceTimeout)
      return age >= limit ? .cancel(String(format: "no words after the wake phrase for %.0f s", age)) : .wait
    }
    if age < grace { return .wait }
    if quiet >= effectiveSilence(silenceTimeout) { return .finish(String(format: "%.1f s of silence", quiet)) }
    if age >= maxQuestionAge { return .finish("question reached \(Int(maxQuestionAge)) s") }
    if nearTaskLimit && quiet >= 0.4 { return .finish("recognizer near its 1-minute limit") }
    return .wait
  }

  public enum SlotEnd: Equatable, Sendable {
    /// The recognizer that ended is not where the transcript comes from — ignore it.
    case ignoreNonSource
    /// The source ended before any question words: carry on with another running recognizer.
    case switchSource(to: String)
    /// The source ended and we have words: use them.
    case useQuestion
    /// Nothing is running any more.
    case noneLeft
  }

  /// A recognizer (final result or error) ended while awake.
  public static func slotEnded(ended: String, source: String?, running: [String], questionEmpty: Bool) -> SlotEnd {
    let others = running.filter { $0 != ended }
    if let source, source != ended {
      return others.contains(source) ? .ignoreNonSource : (others.isEmpty ? .noneLeft : .ignoreNonSource)
    }
    if !questionEmpty { return .useQuestion }
    if let next = others.first { return .switchSource(to: next) }
    return .noneLeft
  }

  public enum AllEnded: Equatable, Sendable {
    case useQuestion
    /// Restart the recognizers but stay awake (engine and tap untouched).
    case restartRecognizers
    case cancel(String)
  }

  /// Every recognizer has ended while awake.
  public static func allEnded(age: TimeInterval, questionEmpty: Bool, restartsUsed: Int, silenceTimeout: TimeInterval) -> AllEnded {
    if !questionEmpty { return .useQuestion }
    if age >= emptyCancelAfter(silenceTimeout: silenceTimeout) { return .cancel(String(format: "no words for %.0f s and recognizers ended", age)) }
    if restartsUsed >= maxAwakeRestarts { return .cancel("recognizers kept ending (\(restartsUsed) restarts)") }
    return .restartRecognizers
  }
}

/// What to do with a recognizer error.
public enum RecognizerErrorPolicy {
  /// Errors that just mean "nothing was said" or "a task was cancelled" — never a reason to drop a language.
  public static func isBenign(domain: String?, code: Int?) -> Bool {
    guard let code else { return false }
    switch code {
    case 1110, 216, 203, 301: return true      // no speech detected, canceled / retry
    default: return false
    }
  }

  /// "kAFAssistantErrorDomain#1110" — for the activity log.
  public static func describe(domain: String?, code: Int?) -> String {
    guard let code else { return "no error" }
    return "\(domain ?? "?")#\(code)"
  }

  /// In dual-language mode a recognizer with this many hard (non-benign) errors inside the window is dropped.
  public static let hardErrorLimit = 2
  public static let window: TimeInterval = 10

  public static func shouldDrop(hardErrorsInWindow: Int, activeRecognizers: Int) -> Bool {
    activeRecognizers > 1 && hardErrorsInWindow >= hardErrorLimit
  }
}
