import MacWisprCore
import SwiftUI

/// The speech models as rows: what each is good at, and one clear state.
struct ModelPickerRows: View {
    @Environment(AppState.self) var appState

    var body: some View {
        ForEach(ASRModelSize.dashboardChoices) { size in
            row(size)
        }
        if let problem = appState.modelProblem {
            HStack(alignment: .top, spacing: DS.Space.m) {
                Image(systemName: problem.symbol)
                    .foregroundStyle(DS.ember)
                    .frame(width: 20)
                VStack(alignment: .leading, spacing: 2) {
                    Text(problem.title)
                        .font(.system(size: 13, weight: .medium))
                    Text(problem.message)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: DS.Space.s)
                Button("Try Again") { Task { await appState.loadModel() } }
                if problem.details != nil {
                    Button("Copy Details") { appState.perform(.copyDetails, for: problem) }
                }
            }
            .padding(.vertical, 2)
        }
    }

    private func row(_ size: ASRModelSize) -> some View {
        let isActive = appState.asrModelSize == size
        let loading = isActive && appState.isModelLoading
        let download = size == .cohereNano ? appState.backgroundModelDownload : nil
        return VStack(alignment: .leading, spacing: DS.Space.s) {
            HStack(alignment: .center, spacing: DS.Space.m) {
                Image(systemName: isActive ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 17))
                    .foregroundStyle(isActive ? Color.accentColor : Color.secondary.opacity(0.5))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(size.displayName)
                            .font(.system(size: 13, weight: .semibold))
                        if size.isRecommendedForThisMac {
                            Text("Recommended")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(Color.primary.opacity(0.07)))
                        }
                    }
                    Text(size.subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: DS.Space.s)
                trailing(size, isActive: isActive, loading: loading, downloading: download != nil)
            }
            if let progress = download ?? (loading ? appState.modelLoadProgress : nil) {
                ProgressView(value: progress)
                    .tint(DS.ember)
                Text(download != nil
                    ? "Downloading \(Int(progress * 100))%. You can keep dictating."
                    : appState.modelLoadStatus)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
        .padding(.vertical, 3)
    }

    @ViewBuilder
    private func trailing(_ size: ASRModelSize, isActive: Bool, loading: Bool, downloading: Bool) -> some View {
        if downloading {
            Button("Cancel") { appState.cancelBackgroundModelDownload() }
        } else if loading {
            EmptyView()
        } else if isActive {
            if appState.isReadyToDictate {
                StatusDot(tone: .ready, text: "In use")
            } else if appState.modelProblem == nil {
                Button("Set Up") { Task { await appState.loadModel() } }
            }
        } else {
            Button(size.isDownloaded ? "Use" : "Download") { appState.chooseModel(size) }
                .help(size.isDownloaded ? "" : "Download size: \(size.downloadSizeLabel)")
                .disabled(!appState.canChangeReduxRuntime || appState.backgroundModelDownload != nil)
        }
    }
}

/// Home card that offers Cohere Nano to people still on Redux.
struct ModelSuggestionCard: View {
    @Environment(AppState.self) var appState

    var body: some View {
        HStack(alignment: .center, spacing: DS.Space.m) {
            GlyphTile(systemImage: "bolt.fill", size: 36)
            VStack(alignment: .leading, spacing: 2) {
                Text("New: Cohere Nano")
                    .font(.system(size: 13, weight: .semibold))
                Group {
                    if let progress = appState.backgroundModelDownload {
                        Text("Downloading \(Int(progress * 100))%. You can keep dictating.")
                            .monospacedDigit()
                    } else {
                        Text("Fewer mistakes and faster results, still entirely on this Mac. \(ASRModelSize.cohereNano.downloadSizeLabel) download.")
                    }
                }
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                if let progress = appState.backgroundModelDownload {
                    ProgressView(value: progress).tint(DS.ember)
                }
            }
            Spacer(minLength: DS.Space.s)
            if appState.backgroundModelDownload != nil {
                textButton("Cancel", prominent: false) { appState.cancelBackgroundModelDownload() }
            } else {
                textButton("Not Now", prominent: false) { appState.dismissModelSuggestion() }
                textButton("Switch", prominent: true) { appState.chooseModel(.cohereNano) }
            }
        }
        .card()
    }

    private func textButton(_ title: String, prominent: Bool, action: @escaping () -> Void) -> some View {
        Text(title)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(prominent ? Color(nsColor: .windowBackgroundColor) : Color.primary)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Capsule().fill(Color.primary.opacity(prominent ? 0.88 : 0.07)))
            .appKitTap(title, action: action)
            .fixedSize()
    }
}
