import SwiftUI
// Just enough of the app for the original recording window. Everything it does is logged with its time.
enum DictationPhase: Equatable { case setup, ready, listening, transcribing, success, failed }
enum LiquidGlassStyle: String { case clear, tinted }
enum RecordingWindowStyle { case classic, mini, none, island }
enum Log {
    nonisolated(unsafe) static var lines: [String] = [], start = CACurrentMediaTime(), quiet = false, still = false
    static func add(_ what: String) { if !quiet { lines.append("\(what) \(CACurrentMediaTime() - start)") } }
}
final class FakeRecorder {
    var calls = 0
    /// Speech-like: syllables with pauses between words.
    func currentAudioLevel() -> Float {
        if Log.still { return 0 }
        calls += 1
        let level = Float(max(0, sin(Double(calls) * 0.9)) * 0.10 * (calls % 11 < 8 ? 1 : 0.1)) + 0.002
        Log.add("level \(level)")
        return level
    }
}
@MainActor final class AppState {
    var dictationPhase = DictationPhase.ready, liquidGlassStyle = LiquidGlassStyle.clear, recordingWindowStyle = RecordingWindowStyle.island
    var listeningHUDEnabled = true, particleTextEnabled = false, livePartialsEnabled = true
    var currentTranscription = "", phaseDetail = "", recordingElapsedFixedLabel = "0:07"
    let audioRecorder = FakeRecorder()
}
