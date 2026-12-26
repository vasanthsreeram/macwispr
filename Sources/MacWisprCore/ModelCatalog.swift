import Foundation

/// The speech models MacWispr offers. Both run on this Mac.
///
/// - Cohere Nano: Cohere Transcribe 2 Nano on nanoattention's Metal kernels,
///   inside the app (no Python). The default where macOS supports it.
/// - Parakeet Redux: Moondream's 1.58-bit Parakeet on Photon. Smallest weights
///   and more European languages; the only choice on macOS 14.
public enum ModelCatalog {
    /// `ASRModelSize` raw values.
    public static let cohereNanoID = "Cohere-Nano"
    public static let reduxID = "Parakeet-Redux"
    public static let reduxRepoID = "moondream/parakeet-redux"

    /// Cohere's kernels need Metal 3.2, which arrived with macOS 15.
    public static func supportsCohere(macOSMajor: Int) -> Bool { macOSMajor >= 15 }

    public static func available(macOSMajor: Int) -> [String] {
        supportsCohere(macOSMajor: macOSMajor) ? [cohereNanoID, reduxID] : [reduxID]
    }

    /// Model for new installs.
    public static func defaultModelID(macOSMajor: Int) -> String {
        supportsCohere(macOSMajor: macOSMajor) ? cohereNanoID : reduxID
    }

    /// A saved choice that is still offered is kept, so updating never starts a
    /// surprise download. Retired models and first launches get the default.
    public static func migrate(savedModelID: String?, macOSMajor: Int) -> String {
        guard let saved = savedModelID, available(macOSMajor: macOSMajor).contains(saved) else {
            return defaultModelID(macOSMajor: macOSMajor)
        }
        return saved
    }
}

/// The Cohere Nano download: exact files, sizes and hashes. Any host may serve
/// it, because a file is used only if its SHA-256 matches.
public enum CohereNanoPack {
    public struct File: Equatable, Sendable {
        public let name: String
        public let bytes: Int64
        public let sha256: String
    }

    public static let folderName = "cohere-transcribe-2.0-nano-q8"

    public static let files: [File] = [
        File(name: "config.json", bytes: 154_797,
             sha256: "f81b6980ce488b6c4be9ffa61f0bb815e4a4bf57cc218a83d9a5b4a822bcda45"),
        File(name: "LICENSE", bytes: 11_358,
             sha256: "cfc7749b96f63bd31c3c42b5c471bf756814053e847c10f3eb003417bc523d30"),
        File(name: "NOTICE", bytes: 698,
             sha256: "cea9330f0bb9d8b550c26f4824740c8a18f7064d3cd7ffb558781ad4cdeff269"),
        File(name: "model.safetensors", bytes: 472_493_568,
             sha256: "32f9d8a6f586f5972cc31357ef2125c3f9e48d97b935bd5c834154883da48c62"),
    ]

    /// Tried in order.
    public static let mirrors: [URL] = [
        URL(string: "https://github.com/vasanthsreeram/macwispr/releases/download/model-cohere-nano-q8-1/")!,
        URL(string: "https://codegraff.com/cohere-transcribe/files/weights/")!,
    ]

    public static var totalBytes: Int64 { files.reduce(0) { $0 + $1.bytes } }

    /// Languages the model knows (ISO 639-1); anything else is auto-detected.
    public static let languages: Set<String> = [
        "ar", "de", "el", "en", "es", "fr", "it", "ja", "ko", "nl", "pl", "pt", "vi", "zh",
    ]

    public static func languageOption(_ code: String?) -> String {
        guard let code = code?.lowercased().prefix(2), languages.contains(String(code)) else { return "auto" }
        return String(code)
    }

    /// All files present with the right size. Hashes are checked once, on download.
    public static func isComplete(at dir: URL, fileManager: FileManager = .default) -> Bool {
        files.allSatisfy { f in
            let path = dir.appendingPathComponent(f.name).path
            let size = (try? fileManager.attributesOfItem(atPath: path)[.size] as? NSNumber)?.int64Value
            return size == f.bytes
        }
    }
}

/// The model invents a word ("Yeah.") for clips too short to hold one.
public enum SpeechGate {
    public static let minSamples = 4_000 // 0.25 s @ 16 kHz
    /// Below this peak (about -66 dBFS) there is only converter noise.
    public static let minPeak: Float = 0.0005

    public static func mayContainSpeech(_ samples: [Float]) -> Bool {
        guard samples.count >= minSamples else { return false }
        return samples.contains { abs($0) >= minPeak }
    }
}

/// Destinations in the main window sidebar, grouped as they appear.
public enum MainPane: String, CaseIterable, Sendable {
    case home
    case appearance
    case configuration
    case sound
    case history
    case meetings
    case about

    public var title: String {
        switch self {
        case .home: return "Home"
        case .appearance: return "Appearance"
        case .configuration: return "Configuration"
        case .sound: return "Sound"
        case .history: return "History"
        case .meetings: return "Meetings"
        case .about: return "About"
        }
    }

    public var systemImage: String {
        switch self {
        case .home: return "house.fill"
        case .appearance: return "paintbrush.fill"
        case .configuration: return "gearshape.fill"
        case .sound: return "speaker.wave.2.fill"
        case .history: return "clock.fill"
        case .meetings: return "person.2.wave.2.fill"
        case .about: return "info.circle.fill"
        }
    }

    /// Sidebar sections: Home alone, then app settings, then history and about.
    public static let sidebarSections: [[MainPane]] = [
        [.home],
        [.appearance, .configuration, .sound],
        [.history, .meetings, .about],
    ]

    /// Where "Settings…" (menu bar, ⌘,) lands.
    public static let settings: MainPane = .configuration
}
