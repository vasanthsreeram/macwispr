import SwiftUI
enum DictationPhase: Equatable { case setup, ready, listening, transcribing, success, failed }
enum LiquidGlassStyle { case clear, tinted }
enum RecordingWindowStyle { case classic, mini, none, island }
final class FakeRecorder { func currentAudioLevel() -> Float { 0 } }
@MainActor final class AppState {
    var dictationPhase = DictationPhase.ready, liquidGlassStyle = LiquidGlassStyle.clear, recordingWindowStyle = RecordingWindowStyle.island
    var listeningHUDEnabled = true, particleTextEnabled = false, livePartialsEnabled = true
    var currentTranscription = "", phaseDetail = "", recordingElapsedFixedLabel = "0:07"
    let audioRecorder = FakeRecorder()
}
