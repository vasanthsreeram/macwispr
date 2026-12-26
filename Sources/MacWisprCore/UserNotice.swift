import Foundation

/// What the user can do about a problem. The app maps each to a button.
public enum NoticeAction: String, Equatable, Sendable {
    case tryAgain
    case openAccessibility
    case openMicrophone
    case openSpeechSettings
    case openStorage
    case pasteAgain
    case copyDetails
}

/// A message for people: what happened, what to do, and one or two buttons.
/// The raw error lives in `details` (Copy Details), never in the message.
public struct UserNotice: Equatable, Sendable {
    public enum Tone: Equatable, Sendable {
        /// Something did not work.
        case problem
        /// Nothing was lost; the user may have a step left (e.g. press ⌘V).
        case info
    }

    public var tone: Tone
    public var symbol: String
    public var title: String
    public var message: String
    public var actions: [NoticeAction]
    public var details: String?

    public init(
        tone: Tone = .problem, symbol: String, title: String, message: String,
        actions: [NoticeAction] = [], details: String? = nil
    ) {
        self.tone = tone
        self.symbol = symbol
        self.title = title
        self.message = message
        self.actions = actions
        self.details = details
    }

    /// A problem with a fix stays until dismissed; everything else fades.
    public var autoHideSeconds: Double? {
        if actions.isEmpty { return 5 }
        let hasFix = actions.contains { $0 != .copyDetails }
        return tone == .problem && hasFix ? nil : 8
    }
}

public extension UserNotice {
    /// Where an error happened; decides the fallback wording.
    enum Context: Sendable {
        case setup
        case transcription
        case meeting
    }

    // MARK: Fixed notices

    static let nothingHeard = UserNotice(
        tone: .info, symbol: "waveform.slash", title: "Didn’t catch that",
        message: "No speech was heard. Hold the shortcut a little longer and speak after the chime."
    )

    static let noAudio = UserNotice(
        symbol: "mic.slash.fill", title: "No sound from the microphone",
        message: "Check that the right microphone is selected and that MacWispr may use it.",
        actions: [.openMicrophone]
    )

    static let needsAccessibility = UserNotice(
        tone: .info, symbol: "doc.on.clipboard.fill", title: "Copied. Press ⌘V to paste",
        message: "Turn on Accessibility and MacWispr will paste for you next time.",
        actions: [.openAccessibility]
    )

    static let secureInput = UserNotice(
        tone: .info, symbol: "lock.fill", title: "Copied. Press ⌘V to paste",
        message: "A password field is active, so macOS blocks automatic pasting."
    )

    static let outOfMemory = UserNotice(
        symbol: "memorychip.fill", title: "Not enough free memory",
        message: "Quit an app or two that you aren’t using, then try again.",
        actions: [.tryAgain]
    )

    static func gettingReady(status: String) -> UserNotice {
        UserNotice(
            tone: .info, symbol: "arrow.down.circle.fill", title: "Almost ready",
            message: status.isEmpty
                ? "The speech model is still getting ready. Try again in a moment."
                : "\(status). You can dictate as soon as this finishes."
        )
    }

    static let modelNotSetUp = UserNotice(
        symbol: "waveform.badge.exclamationmark", title: "Speech model isn’t set up",
        message: "MacWispr needs its speech model before you can dictate. Setting it up now.",
        actions: [.openSpeechSettings]
    )

    // MARK: Classification

    /// Plain-language notice for any error. `raw` is kept in `details`.
    static func from(_ raw: String, context: Context) -> UserNotice {
        let text = raw.lowercased()
        func has(_ needles: [String]) -> Bool { needles.contains { text.contains($0) } }

        var notice: UserNotice
        if MemoryPressurePolicy.looksLikeOOM(raw) {
            notice = .outOfMemory
        } else if has(["no space left", "disk full", "disk is full", "enough disk space", "errno 28"]) {
            notice = UserNotice(
                symbol: "internaldrive.fill", title: "Your disk is full",
                message: "Free up some space, then try again.", actions: [.openStorage, .tryAgain]
            )
        } else if has([
            "offline", "not connected", "connection", "network", "timed out", "timeout",
            "resolve", "dns", "nsurlerrordomain", "host", "ssl", "http 5",
        ]) {
            notice = UserNotice(
                symbol: "wifi.exclamationmark", title: "Download interrupted",
                message: "Check your internet connection and try again. It picks up where it stopped.",
                actions: [.tryAgain]
            )
        } else if has(["checksum", "corrupt", "truncated", "invalid header", "unexpected end"]) {
            notice = UserNotice(
                symbol: "arrow.clockwise.circle.fill", title: "The speech model is damaged",
                message: "A file didn’t download correctly. Try again to fetch a fresh copy.",
                actions: [.tryAgain]
            )
        } else {
            switch context {
            case .setup:
                notice = UserNotice(
                    symbol: "waveform.badge.exclamationmark", title: "Speech model couldn’t start",
                    message: "Try again. If it keeps happening, switch models in Configuration.",
                    actions: [.tryAgain, .openSpeechSettings]
                )
            case .transcription:
                notice = UserNotice(
                    symbol: "exclamationmark.bubble.fill", title: "Couldn’t write that down",
                    message: "The speech model stopped unexpectedly. Please dictate it again."
                )
            case .meeting:
                notice = UserNotice(
                    symbol: "person.2.slash.fill", title: "Couldn’t transcribe this meeting",
                    message: "The recording is safe. Choose Transcribe Recording to retry."
                )
            }
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            notice.details = trimmed
            // At most two buttons: the fix, then the raw error for a bug report.
            if notice.actions.count < 2 { notice.actions.append(.copyDetails) }
        }
        return notice
    }

}
