import SwiftUI

/// First-run checklist: mic, Accessibility, hotkey, model, sound.
struct OnboardingView: View {
    @Environment(AppState.self) var appState

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                Group {
                    if let logo = NSImage.appLogo {
                        Image(nsImage: logo).resizable().aspectRatio(contentMode: .fit)
                    } else {
                        GlyphTile(systemImage: "mic.fill", size: 44)
                    }
                }
                .frame(width: 44, height: 44)
                .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Welcome to MacWispr")
                        .font(.title2.weight(.semibold))
                    Text("A few checks, then \(appState.dictationHotkey.displayString) works anywhere.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 10) {
                checklistRow(
                    done: appState.microphoneAuthorized,
                    title: "Microphone",
                    detail: appState.microphoneAuthorized
                        ? "Granted"
                        : "Allow when prompted so dictation can hear you"
                )
                checklistRow(
                    done: appState.accessibilityTrusted,
                    title: "Accessibility",
                    detail: appState.accessibilityTrusted
                        ? "On — MacWispr can type into other apps"
                        : "Needed for the shortcut and to type your words. Switch MacWispr on in the list that opens."
                ) {
                    if !appState.accessibilityTrusted {
                        Button("Turn On…") { appState.repairHotkey() }
                            .controlSize(.small)
                    }
                }
                checklistRow(
                    done: appState.hotkeyArmed,
                    title: "Shortcut: \(appState.dictationHotkey.displayString)",
                    detail: appState.hotkeyArmed
                        ? "On. " + (appState.dictationMode == .hold ? "Hold it, speak, let go." : "Press to start, press again to stop.")
                        : "Turns on with Accessibility. If it doesn’t, click Fix."
                ) {
                    if !appState.hotkeyArmed {
                        Button("Fix") { appState.repairHotkey() }
                            .controlSize(.small)
                    }
                }
                checklistRow(
                    done: appState.isReadyToDictate,
                    title: "Speech model",
                    detail: appState.isModelLoading
                        ? appState.modelLoadStatus
                        : (appState.modelProblem.map { "\($0.title). \($0.message)" } ?? appState.readinessLabel)
                ) {
                    if appState.modelProblem != nil {
                        Button("Try Again") { Task { await appState.loadModel() } }
                            .controlSize(.small)
                    }
                }
                if appState.isModelLoading, !appState.isReadyToDictate {
                    ProgressView(value: appState.modelLoadProgress)
                        .tint(DS.ember)
                        .padding(.leading, 28)
                }
                checklistRow(
                    done: appState.soundFeedbackEnabled && !appState.outputMuted,
                    title: "Sound feedback",
                    detail: !appState.soundFeedbackEnabled
                        ? "Off in Settings"
                        : (appState.outputMuted
                           ? "Mac output is muted — unmute to hear chimes"
                           : "A soft chime when recording starts and stops")
                ) {
                    if appState.soundFeedbackEnabled {
                        Button("Preview") {
                            appState.refreshOutputMuteState()
                            FeedbackSounds.playListeningStarted()
                        }
                        .controlSize(.small)
                    }
                }
            }

            Toggle("Show listening banner under the menu bar", isOn: Binding(
                get: { appState.recordingWindowStyle != .none },
                set: { appState.setRecordingWindowStyle($0 ? .classic : .none) }
            ))
            .toggleStyle(.checkbox)
            Text("Also: menu bar mic turns red with a timer while you speak.")
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack {
                Spacer()
                Button(appState.needsSetup ? "Finish Later" : "Done") {
                    appState.completeOnboarding()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 440)
        .onAppear { appState.refreshOutputMuteState() }
    }

    @ViewBuilder
    private func checklistRow(
        done: Bool,
        title: String,
        detail: String,
        @ViewBuilder trailing: () -> some View = { EmptyView() }
    ) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: done ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(done ? .green : .secondary)
                .font(.body)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.callout.weight(.semibold))
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            trailing()
        }
    }
}
