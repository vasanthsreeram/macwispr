import AppKit
import SwiftUI
import Combine
import QuartzCore

/// Floating banner under the menu bar while dictating.
///
/// Live monochrome transcript with fade-in words. Card **grows with text**
/// up to ~4 lines, then stops expanding and auto-scrolls.
@MainActor
final class ListeningHUDController {
    static let shared = ListeningHUDController()

    /// ~30% narrower than the old 520pt strip.
    private static let minWidth: CGFloat = 180
    /// Live transcript card width (shared with SwiftUI so wrap never uses chrome width).
    static let liveWidth: CGFloat = 364
    private static let compactHeight: CGFloat = 40
    /// Vertical padding inside the live card (matches SwiftUI `.padding(.vertical, 12)` × 2).
    static let liveVerticalPadding: CGFloat = 24
    /// Approx one line of 14pt rounded body (+ layout line spacing).
    static let liveLineHeight: CGFloat = 20
    static let liveMaxLines: CGFloat = 4
    /// Minimum live card when only a word or two is on screen.
    static var liveMinHeight: CGFloat { liveLineHeight + liveVerticalPadding }
    /// Cap: ~4 lines of body + padding (no further growth; scroll instead).
    static var liveMaxHeight: CGFloat {
        liveLineHeight * liveMaxLines + 5 * (liveMaxLines - 1) + liveVerticalPadding
    }

    private var panel: NSPanel?
    private var host: NSHostingView<ListeningBannerView>?
    private let box = ListeningBannerBox()
    private var sizeCancellable: AnyCancellable?

    private init() {}

    func sync(with state: AppState) {
        // None = fully off. Also honor legacy listeningHUDEnabled.
        guard state.recordingWindowStyle != .none, state.listeningHUDEnabled else {
            hide()
            return
        }

        switch state.dictationPhase {
        case .listening, .transcribing, .success:
            break
        case .setup, .ready, .failed: // Problems have their own notice.
            hide()
            return
        }

        let island = state.recordingWindowStyle == .island
        // Mini: compact timer / status only — never expand into live text card.
        let allowLiveText = state.recordingWindowStyle != .mini

        let live = state.currentTranscription
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let hasLive = allowLiveText
            && !live.isEmpty
            && (state.dictationPhase == .listening || state.dictationPhase == .transcribing)

        let timer: String?
        switch state.dictationPhase {
        case .listening where !hasLive:
            timer = state.recordingElapsedFixedLabel
        default:
            timer = nil
        }

        let statusLine: String?
        switch state.dictationPhase {
        case .success, .failed:
            statusLine = state.phaseDetail.isEmpty ? nil : state.phaseDetail
        case .transcribing where !hasLive:
            statusLine = state.phaseDetail.isEmpty ? "Finalizing…" : state.phaseDetail
        case .listening where !hasLive:
            statusLine = nil
        default:
            statusLine = nil
        }

        // Show chrome (Listening / timer) only before any transcript exists.
        let showChrome = !hasLive
        let wasLive = box.model.liveTranscript.map { !$0.isEmpty } ?? false

        ensurePanel()
        islandClose?.cancel()
        configure(island: island)

        if host == nil, let panel {
            let view = NSHostingView(rootView: ListeningBannerView(box: box))
            view.frame = panel.contentView?.bounds ?? .zero
            view.autoresizingMask = [.width, .height]
            // The island covers the notch; its safe area would push the words down.
            view.safeAreaRegions = []
            panel.contentView = view
            host = view
        }

        // Leaving live mode resets measured height so the next session starts compact.
        if !hasLive {
            box.liveContentHeight = 0
        }

        // First partial: open at live width + one-line height *before* SwiftUI lays out
        // the transcript. Avoids the 180→364 width reflow that glitches line 1.
        if hasLive && !wasLive {
            box.liveContentHeight = Self.liveLineHeight
            applyPanelSize(hasLive: true, animated: false)
        }

        box.usesParticles = state.particleTextEnabled && ParticleTextOverlay.shared.isAvailable

        // Waveform polls this ~24 Hz; not @Published (avoids full banner re-renders).
        box.audioLevelProvider = { [weak state] in
            state?.audioRecorder.currentAudioLevel() ?? 0
        }

        box.model = ListeningBannerModel(
            phase: state.dictationPhase,
            timerLabel: showChrome ? timer : nil,
            liveTranscript: hasLive ? live : nil,
            statusLine: statusLine,
            showChrome: showChrome,
            glassStyle: state.liquidGlassStyle,
            island: island ? islandMetrics : nil
        )

        if island {
            placeIsland()
            if state.dictationPhase == .success { closeIsland(after: 1.1) }
            return
        }

        // Chrome / leave-live: snap. Ongoing live height growth: animate.
        if !hasLive {
            applyPanelSize(hasLive: false, animated: false)
        } else if wasLive {
            applyPanelSize(hasLive: true, animated: true)
        }
        // else: already sized for first live word above

        if state.dictationPhase != .success { panel?.alphaValue = 1 }
        panel?.orderFrontRegardless()
    }

    // MARK: Island

    private var islandMetrics = IslandMetrics(notchWidth: 0, notchHeight: 32)
    private var islandClose: Task<Void, Never>?
    private var isIsland = false

    /// The window is as big as the island can get and never resizes; the black
    /// shape animates inside it. That keeps the spring smooth.
    private func configure(island: Bool) {
        isIsland = island
        guard let panel, let screen = NSScreen.main else { return }
        panel.level = island
            ? NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 2) : .floating
        panel.hasShadow = !island
        if island { islandMetrics = IslandMetrics(screen: screen) }
        box.textTop = island ? islandMetrics.notchHeight : 0
    }

    private func placeIsland() {
        guard let panel, let screen = NSScreen.main else { return }
        let size = CGSize(width: IslandMetrics.openWidth + 40,
                          height: islandMetrics.notchHeight + Self.liveMaxHeight + 30)
        let frame = NSRect(x: (screen.frame.midX - size.width / 2).rounded(),
                           y: screen.frame.maxY - size.height, width: size.width, height: size.height)
        if panel.frame != frame { panel.setFrame(frame, display: true) }
        panel.orderFrontRegardless()
        if !box.islandOpen {
            // One frame at notch size first, so it grows out of the notch.
            DispatchQueue.main.async { [box] in box.islandOpen = true }
        }
    }

    private func closeIsland(after delay: TimeInterval) {
        islandClose?.cancel()
        islandClose = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.box.islandOpen = false
            try? await Task.sleep(nanoseconds: 380_000_000) // the shrink animation
            guard !Task.isCancelled else { return }
            self.panel?.orderOut(nil)
            self.box.model = .empty
        }
    }

    func hide() {
        if box.model.island != nil {
            ParticleTextOverlay.shared.stopForming()
            if box.islandOpen { closeIsland(after: 0) }
            return
        }
        ParticleTextOverlay.shared.stopForming()
        panel?.orderOut(nil)
        panel?.alphaValue = 1
        box.liveContentHeight = 0
    }

    /// The words on the card break up and fly to where the text was typed.
    /// Call right after the insert, before the card changes to "Done".
    func sendText(_ text: String, into destination: CGRect) {
        guard box.usesParticles, let panel, panel.isVisible else { return }
        let card = ScreenSpace.fromAppKit(panel.frame)
        let visible = box.textArea(card)
        var words = box.shownWords.compactMap { word -> (text: String, frame: CGRect)? in
            guard let local = box.wordFrames[word.id] else { return nil }
            let frame = local.offsetBy(dx: card.minX, dy: card.minY)
            // Long dictations scroll; only what is on the card can pour out of it.
            return visible.contains(CGPoint(x: frame.midX, y: frame.midY)) ? (word.text, frame) : nil
        }
        if box.model.liveTranscript == nil || words.isEmpty {
            // Mini window or a very short dictation: the text comes out of the card.
            let line = String(text.prefix(40))
            let width = line.size(withAttributes: [.font: ParticleTextOverlay.font]).width
            let y = box.model.island == nil ? card.midY - 9 : visible.minY + 4
            words = [(line, CGRect(x: card.midX - width / 2, y: y, width: width, height: 18))]
        }
        ParticleTextOverlay.shared.fly(words: words, to: destination, onDark: box.model.island != nil)
        guard box.model.island == nil else { return }
        // Let the melting text leave before "Done" shows in the same place.
        panel.alphaValue = 0
        Task { @MainActor [weak panel] in
            try? await Task.sleep(nanoseconds: 220_000_000)
            guard let panel, panel.alphaValue == 0 else { return }
            await NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.18
                panel.animator().alphaValue = 1
            }
        }
    }

    private func ensurePanel() {
        if panel != nil {
            observeContentHeightIfNeeded()
            return
        }
        let p = UnconstrainedPanel(
            contentRect: NSRect(x: 0, y: 0, width: Self.minWidth, height: Self.compactHeight),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isFloatingPanel = true
        p.level = .floating
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.hidesOnDeactivate = false
        p.becomesKeyOnlyIfNeeded = true
        p.isReleasedWhenClosed = false
        p.ignoresMouseEvents = true
        panel = p
        box.cardFrame = { [weak p] in p.map { ScreenSpace.fromAppKit($0.frame) } }
        observeContentHeightIfNeeded()
    }

    private func observeContentHeightIfNeeded() {
        guard sizeCancellable == nil else { return }
        sizeCancellable = box.$liveContentHeight
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] height in
                guard let self else { return }
                // Only react to real multi-line growth after first seed (one-line).
                let hasLive = self.box.model.liveTranscript.map { !$0.isEmpty } ?? false
                guard hasLive, height > Self.liveLineHeight + 0.5 else { return }
                self.applyPanelSize(hasLive: true, animated: true)
            }
    }

    /// Grow with measured transcript body up to 4 lines, then hold max height.
    private static func livePanelHeight(contentBody: CGFloat) -> CGFloat {
        let body = contentBody > 1 ? contentBody : liveLineHeight
        let total = body + liveVerticalPadding
        return min(liveMaxHeight, max(liveMinHeight, total))
    }

    private func applyPanelSize(hasLive: Bool, animated: Bool) {
        // The island's window is sized once in `placeIsland`.
        guard !isIsland, let panel, let screen = NSScreen.main else { return }
        let width = hasLive ? Self.liveWidth : Self.minWidth
        let height = hasLive
            ? Self.livePanelHeight(contentBody: box.liveContentHeight)
            : Self.compactHeight

        let visible = screen.visibleFrame
        let x = visible.midX - width / 2
        let y = visible.maxY - height - 10
        let frame = NSRect(x: x, y: y, width: width, height: height)

        // Never animate a width change (chrome ↔ live) — only smooth height growth.
        let widthJump = abs(panel.frame.width - width) > 1
        let heightDelta = abs(panel.frame.height - height)
        let shouldAnimate = animated && panel.isVisible && !widthJump && heightDelta > 0.5

        if shouldAnimate {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.16
                ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                ctx.allowsImplicitAnimation = true
                panel.animator().setFrame(frame, display: true)
            }
        } else {
            panel.setFrame(frame, display: true)
        }
    }
}

// MARK: - Model

struct ListeningBannerModel: Equatable {
    var phase: DictationPhase
    var timerLabel: String?
    var liveTranscript: String?
    var statusLine: String?
    /// When false, hide Listening / red chrome — only the transcript card.
    var showChrome: Bool
    /// Liquid Glass Clear / Tinted (macOS 26+).
    var glassStyle: LiquidGlassStyle
    /// Set when drawn as an island at the notch.
    var island: IslandMetrics?

    static let empty = ListeningBannerModel(
        phase: .ready,
        timerLabel: nil,
        liveTranscript: nil,
        statusLine: nil,
        showChrome: true,
        glassStyle: .clear
    )
}

@MainActor
final class ListeningBannerBox: ObservableObject {
    @Published var model: ListeningBannerModel = .empty
    /// Measured height of the live transcript body (incl. inner vertical padding).
    /// Drives panel growth; clamped to 1…4 lines in the controller.
    @Published var liveContentHeight: CGFloat = 0
    /// Polled by the listening waveform only — deliberately not @Published.
    var audioLevelProvider: (() -> Float)?
    @Published var islandOpen = false
    /// Words scrolled above this (card points) are hidden behind the notch.
    var textTop: CGFloat = 0
    func textArea(_ card: CGRect) -> CGRect {
        CGRect(x: card.minX, y: card.minY + textTop, width: card.width, height: card.height - textTop)
    }
    /// Words form from particles instead of fading in.
    var usesParticles = false
    /// Words on the card and where they are (card points, y down). Read when the
    /// text pours out, so not @Published.
    var shownWords: [(id: Int, text: String)] = []
    var wordFrames: [Int: CGRect] = [:]
    /// The card in screen points, y down.
    var cardFrame: (() -> CGRect?)?

    func wordMoved(_ id: Int, to frame: CGRect) {
        wordFrames[id] = frame
        guard usesParticles, let card = cardFrame?() else { return }
        ParticleTextOverlay.shared.move(id: id, to: CGPoint(x: card.minX + frame.minX, y: card.minY + frame.minY))
    }

    func formWord(_ id: Int, _ text: String) {
        guard let card = cardFrame?(), let frame = wordFrames[id] else { return }
        let onScreen = frame.offsetBy(dx: card.minX, dy: card.minY)
        guard textArea(card).contains(CGPoint(x: onScreen.midX, y: onScreen.midY)) else { return }
        ParticleTextOverlay.shared.form(id: id, word: text, frame: onScreen, card: card, onDark: model.island != nil)
    }
}

/// Reports laid-out transcript size so the panel can grow with content.
private struct LiveTranscriptHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

// MARK: - Word token for fade-in

private struct TranscriptWord: Identifiable, Equatable {
    let id: Int
    let text: String
    /// True while the word is still fading/sliding in.
    var isNew: Bool
}

// MARK: - View

struct ListeningBannerView: View {
    @ObservedObject var box: ListeningBannerBox
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Stable on-screen word list (never flash empty on rewrite).
    @State private var words: [TranscriptWord] = []
    @State private var nextWordID: Int = 0
    /// Words currently animating in (ids).
    @State private var fadingIDs: Set<Int> = []
    @State private var morphTask: Task<Void, Never>?
    @State private var scrollToken: Int = 0

    private var model: ListeningBannerModel { box.model }

    /// Visible body cap for ~4 lines of 14pt body (+ inter-line spacing).
    private static let transcriptLineHeight: CGFloat = ListeningHUDController.liveLineHeight
    private static let visibleLines: CGFloat = ListeningHUDController.liveMaxLines
    private static let verticalPadding: CGFloat = ListeningHUDController.liveVerticalPadding
    private static var maxBodyHeight: CGFloat {
        // 4 lines of text + 3 gaps of ~5pt (WordWrapLayout lineSpacing).
        transcriptLineHeight * visibleLines + 5 * (visibleLines - 1)
    }
    private static var maxCardHeight: CGFloat { ListeningHUDController.liveMaxHeight }
    private static var minCardHeight: CGFloat { ListeningHUDController.liveMinHeight }

    /// Intrinsic content height from layout (includes vertical padding).
    @State private var measuredContentHeight: CGFloat = 0

    /// Card height: grows with content, stops at 4 lines.
    private var liveCardHeight: CGFloat {
        let measured = measuredContentHeight > 1
            ? measuredContentHeight
            : Self.transcriptLineHeight + Self.verticalPadding
        return min(Self.maxCardHeight, max(Self.minCardHeight, measured))
    }

    var body: some View {
        Group {
            if let island = model.island {
                islandCard(island)
            } else if let live = model.liveTranscript, !live.isEmpty {
                liveTranscriptCard
            } else {
                chromeCard
            }
        }
        .onChange(of: model.liveTranscript) { _, newValue in
            morph(to: newValue ?? "")
        }
        .onAppear {
            // Seed one-line size so the first frame isn't empty/zero-height.
            if measuredContentHeight < 1 {
                measuredContentHeight = Self.transcriptLineHeight + Self.verticalPadding
            }
            if let live = model.liveTranscript {
                morph(to: live)
            }
        }
        .onDisappear {
            morphTask?.cancel()
            measuredContentHeight = 0
            box.liveContentHeight = 0
            box.shownWords = []
            box.wordFrames = [:]
        }
    }

    // MARK: Island

    private func islandCard(_ metrics: IslandMetrics) -> some View {
        let hasText = !(model.liveTranscript ?? "").isEmpty
        let open = box.islandOpen
        let width = !open ? metrics.closedWidth : hasText ? IslandMetrics.openWidth : metrics.compactWidth
        let height = metrics.notchHeight + (open && hasText ? liveCardHeight : 0)
        let shape = IslandShape(bottomRadius: open && hasText ? 22 : 11)
        return ZStack(alignment: .top) {
            shape.fill(.black)
            VStack(spacing: 0) {
                // Left and right of the camera: am I heard, and for how long.
                HStack {
                    Group {
                        if model.phase == .success {
                            Image(systemName: "checkmark").font(.system(size: 12, weight: .bold))
                        } else {
                            ListeningWaveformView(barCount: 9, levelProvider: { [weak box] in
                                box?.audioLevelProvider?() ?? 0
                            })
                        }
                    }
                    .frame(width: 36, height: 14)
                    Spacer(minLength: metrics.notchWidth)
                    Text(model.timerLabel ?? "")
                        .font(.system(size: 11, weight: .medium, design: .rounded).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 36)
                }
                .padding(.horizontal, 12)
                .frame(height: metrics.notchHeight)
                .opacity(open ? 1 : 0)
                if hasText {
                    liveTranscript.opacity(open ? 1 : 0)
                }
            }
            .frame(width: width)
        }
        .frame(width: width, height: height, alignment: .top)
        .clipShape(shape)
        .environment(\.colorScheme, .dark)
        .animation(reduceMotion ? .easeOut(duration: 0.15) : .spring(response: 0.34, dampingFraction: 0.78), value: width)
        .animation(reduceMotion ? .easeOut(duration: 0.15) : .spring(response: 0.34, dampingFraction: 0.82), value: height)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    // MARK: Live transcript (B&W, no Listening chrome)

    private var liveTranscriptCard: some View {
        liveTranscript
            .modifier(LiquidGlassSurface(
                style: model.glassStyle,
                shape: RoundedRectangle(cornerRadius: 16, style: .continuous)
            ))
    }

    private var liveTranscript: some View {
        // Fixed live width so wrap/measure never use the compact chrome width (180).
        let cardWidth = ListeningHUDController.liveWidth

        return ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: false) {
                // Flow layout: words wrap left→right, top→bottom.
                TranscriptFlowView(words: words, fadingIDs: fadingIDs, box: box)
                    .frame(width: cardWidth - 28, alignment: .topLeading)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .background(
                        GeometryReader { geo in
                            Color.clear.preference(
                                key: LiveTranscriptHeightKey.self,
                                value: geo.size.height
                            )
                        }
                    )
                    .id("transcript-top")

                Color.clear
                    .frame(height: 1)
                    .id("transcript-bottom")
            }
            // Viewport matches content until the 4-line cap, then scrolls.
            .frame(width: cardWidth, height: liveCardHeight, alignment: .top)
            .onPreferenceChange(LiveTranscriptHeightKey.self) { height in
                guard height > 1 else { return }
                // Avoid layout thrash on sub-point differences.
                if abs(height - measuredContentHeight) > 1 {
                    measuredContentHeight = height
                }
                // Body height without vertical padding — controller adds padding clamp.
                let body = max(Self.transcriptLineHeight, height - Self.verticalPadding)
                // Ignore noisy first layout if it's below one line (partial measure).
                guard body >= Self.transcriptLineHeight - 1 else { return }
                if abs(body - box.liveContentHeight) > 1 {
                    box.liveContentHeight = body
                }
            }
            .onChange(of: scrollToken) { _, _ in
                // Only auto-scroll once content has hit the 4-line cap.
                guard measuredContentHeight >= Self.maxCardHeight - 1 else { return }
                withAnimation(.easeOut(duration: 0.28)) {
                    proxy.scrollTo("transcript-bottom", anchor: .bottom)
                }
            }
            .onChange(of: words.count) { _, _ in
                scrollToken &+= 1
            }
        }
        .frame(width: cardWidth, height: liveCardHeight, alignment: .topLeading)
        // Height growth only after first line is stable (no springy first-frame).
        .animation(
            measuredContentHeight > Self.minCardHeight + 2
                ? .easeInOut(duration: 0.16)
                : nil,
            value: liveCardHeight
        )
        .accessibilityLabel(words.map(\.text).joined())
    }

    // MARK: Pre-text chrome (timer only, monochrome)

    private var chromeCard: some View {
        HStack(spacing: 8) {
            if model.phase == .listening {
                // Live waveform — moves when the mic hears sound ("am I being heard?").
                // Metering only; no capture rebind (that path broke dictation in 1.2.8).
                ListeningWaveformView(levelProvider: { [weak box] in
                    box?.audioLevelProvider?() ?? 0
                })
                .frame(width: 92, height: 18)
                .accessibilityLabel("Listening")
            } else {
                Text(chromeTitle)
                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                    .foregroundStyle(.primary)
            }

            if let timer = model.timerLabel {
                Text(timer)
                    .font(.system(size: 12, weight: .medium, design: .rounded).monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            if let status = model.statusLine, !status.isEmpty {
                Text(status)
                    .font(.system(size: 12, weight: .medium, design: .rounded))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .modifier(LiquidGlassSurface(
            style: model.glassStyle,
            shape: Capsule(style: .continuous)
        ))
    }

    private var chromeTitle: String {
        switch model.phase {
        case .listening: return "Listening"
        case .transcribing: return "Finalizing"
        case .success: return "Done"
        case .failed: return "Failed"
        default: return "MacWispr"
        }
    }

    // MARK: Smooth morph (no full clear)

    /// Update on-screen tokens from a new ASR hypothesis without blanking.
    ///
    /// Strategy:
    /// - Tokenize Latin by words **and CJK by character** so Chinese can wrap.
    /// - Keep the common **prefix** with the same identity (no flash).
    /// - Fade new tail tokens in, staggered.
    private func morph(to newText: String) {
        let cleaned = newText
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\n", with: " ")
        // Critical for Chinese: no spaces between hanzi → must split CJK to wrap.
        let incoming = Self.tokenizeForWrap(cleaned)

        let current = words.map(\.text)
        if incoming == current { return }

        let shared = Self.commonWordPrefixCount(current, incoming)

        morphTask?.cancel()
        morphTask = Task { @MainActor in
            var rebuilt: [TranscriptWord] = Array(words.prefix(shared))
            var brandNewIDs: [Int] = []

            for token in incoming.dropFirst(shared) {
                let idx = rebuilt.count
                if idx < words.count,
                   words[idx].text.lowercased() == token.lowercased()
                {
                    rebuilt.append(TranscriptWord(id: words[idx].id, text: token, isNew: false))
                } else {
                    let id = nextWordID
                    nextWordID &+= 1
                    rebuilt.append(TranscriptWord(id: id, text: token, isNew: true))
                    brandNewIDs.append(id)
                }
            }

            // Words still arriving when this update came in: their reveal was in the
            // cancelled task, so finish it here or they would stay faded.
            let kept = Set(rebuilt.map(\.id))
            let unfinished = fadingIDs.intersection(kept)
            let dropped = Set(words.map(\.id)).subtracting(kept)
            ParticleTextOverlay.shared.cancel(ids: dropped)
            for id in dropped { box.wordFrames[id] = nil }
            fadingIDs.formIntersection(kept)
            fadingIDs.formUnion(brandNewIDs)
            box.shownWords = rebuilt.map { ($0.id, $0.text) }
            withAnimation(.easeInOut(duration: 0.16)) {
                words = rebuilt
            }
            scrollToken &+= 1
            if box.usesParticles {
                await form(rebuilt.filter { unfinished.contains($0.id) || brandNewIDs.contains($0.id) })
                return
            }
            if !unfinished.isEmpty {
                withAnimation(.easeOut(duration: 0.30)) { fadingIDs.subtract(unfinished) }
            }

            // CJK produces many more tokens — speed up so long Chinese tails stay snappy.
            let cjkHeavy = brandNewIDs.count > 12
                && brandNewIDs.count > 0
                && rebuilt.suffix(brandNewIDs.count).allSatisfy { Self.isCJKToken($0.text) }
            let stepNs: UInt64 = cjkHeavy ? 14_000_000 : 42_000_000
            let batch = cjkHeavy ? 3 : 1

            var i = 0
            while i < brandNewIDs.count {
                if Task.isCancelled { return }
                try? await Task.sleep(nanoseconds: 12_000_000)
                let end = min(i + batch, brandNewIDs.count)
                withAnimation(.easeOut(duration: 0.30)) {
                    for j in i..<end {
                        fadingIDs.remove(brandNewIDs[j])
                    }
                }
                i = end
                try? await Task.sleep(nanoseconds: stepNs)
            }
        }
    }

    /// Form new words left to right, and show each one as its particles settle.
    private func form(_ arriving: [TranscriptWord]) async {
        // One layout pass, so the words have a place to land.
        try? await Task.sleep(nanoseconds: 24_000_000)
        // The whole update lands within about a third of a second, however long it is.
        let step = min(0.035, 0.32 / Double(max(1, arriving.count)))
        for (index, word) in arriving.enumerated() {
            let delay = Double(index) * step
            // Not tied to the morph task: a newer draft must not strand a word unseen.
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                guard fadingIDs.contains(word.id) else { return }
                box.formWord(word.id, word.text)
                try? await Task.sleep(nanoseconds: UInt64(ParticleTextOverlay.formDuration * 1_000_000_000))
                withAnimation(.easeOut(duration: 0.12)) { _ = fadingIDs.remove(word.id) }
            }
        }
    }

    /// Latin: space-separated words. CJK / Hangul / kana: one character per token
    /// so the flow layout can wrap across multiple lines.
    static func tokenizeForWrap(_ text: String) -> [String] {
        var tokens: [String] = []
        var latin = ""

        func flushLatin() {
            let t = latin.trimmingCharacters(in: .whitespaces)
            if !t.isEmpty { tokens.append(t) }
            latin = ""
        }

        for ch in text {
            if ch.isWhitespace || ch.isNewline {
                flushLatin()
                continue
            }
            if isCJKScalar(ch) {
                flushLatin()
                tokens.append(String(ch))
            } else {
                latin.append(ch)
            }
        }
        flushLatin()
        return tokens
    }

    private static func isCJKToken(_ s: String) -> Bool {
        s.count == 1 && s.first.map(isCJKScalar) == true
    }

    /// Han, kana, hangul, CJK punctuation, fullwidth forms — anything that
    /// typically wraps without spaces.
    private static func isCJKScalar(_ ch: Character) -> Bool {
        for s in ch.unicodeScalars {
            let v = s.value
            switch v {
            case 0x3000...0x303F, // CJK symbols & punctuation
                 0x3040...0x309F, // Hiragana
                 0x30A0...0x30FF, // Katakana
                 0x31F0...0x31FF, // Katakana phonetic extensions
                 0x3400...0x4DBF, // CJK Ext A
                 0x4E00...0x9FFF, // CJK Unified
                 0xAC00...0xD7AF, // Hangul syllables
                 0xF900...0xFAFF, // CJK compatibility ideographs
                 0xFF00...0xFFEF, // Halfwidth/fullwidth forms
                 0x20000...0x2A6DF: // CJK Ext B (if present)
                return true
            default:
                break
            }
        }
        return false
    }

    private static func commonWordPrefixCount(_ a: [String], _ b: [String]) -> Int {
        let n = min(a.count, b.count)
        var i = 0
        while i < n {
            if a[i].lowercased() != b[i].lowercased() { break }
            i += 1
        }
        return i
    }
}

// MARK: - Island

struct IslandMetrics: Equatable {
    static let openWidth: CGFloat = ListeningHUDController.liveWidth + 16

    /// Zero on screens without a notch.
    var notchWidth: CGFloat
    var notchHeight: CGFloat

    var closedWidth: CGFloat { max(notchWidth, 60) }
    var compactWidth: CGFloat { notchWidth + 120 }

    init(notchWidth: CGFloat, notchHeight: CGFloat) {
        self.notchWidth = notchWidth
        self.notchHeight = notchHeight
    }

    @MainActor init(screen: NSScreen) {
        if screen.safeAreaInsets.top > 0, let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea {
            self.init(notchWidth: right.minX - left.maxX, notchHeight: screen.safeAreaInsets.top)
        } else {
            self.init(notchWidth: 0, notchHeight: max(24, screen.frame.maxY - screen.visibleFrame.maxY))
        }
    }
}

/// Flush with the top of the screen, round at the bottom, like the notch.
private struct IslandShape: Shape {
    var bottomRadius: CGFloat
    var animatableData: CGFloat {
        get { bottomRadius }
        set { bottomRadius = newValue }
    }

    func path(in rect: CGRect) -> Path {
        UnevenRoundedRectangle(
            bottomLeadingRadius: bottomRadius, bottomTrailingRadius: bottomRadius, style: .continuous
        ).path(in: rect)
    }
}

// MARK: - Listening waveform

/// Scrolling bar waveform driven by live mic RMS. Low floor in silence, rises
/// with speech — doubles as an “am I being heard?” meter. Read-only metering.
///
/// Drawn with one `Canvas` per frame: no per-bar views, no state writes,
/// and the timeline pauses when the view leaves the screen.
private struct ListeningWaveformView: View {
    let barCount: Int
    let levelProvider: () -> Float

    private static let barWidth: CGFloat = 2.5
    private static let barSpacing: CGFloat = 1.5
    private static let sampleInterval: TimeInterval = 1.0 / 24.0

    @State private var history: LevelHistory

    init(barCount: Int = 26, levelProvider: @escaping () -> Float) {
        self.barCount = barCount
        self.levelProvider = levelProvider
        _history = State(initialValue: LevelHistory(count: barCount))
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { timeline in
            Canvas { context, size in
                history.advance(to: timeline.date, every: Self.sampleInterval) {
                    // Typical speech RMS ~0.01–0.3; curve lifts quiet speech without pegging loud.
                    let raw = max(0, Double(levelProvider()))
                    return CGFloat(min(1.0, pow(raw * 9.0, 0.65)))
                }
                let total = CGFloat(barCount) * (Self.barWidth + Self.barSpacing) - Self.barSpacing
                var x = (size.width - total) / 2
                let shading = GraphicsContext.Shading.color(.primary.opacity(0.85))
                for level in history.displayed {
                    let h = max(2, level * size.height)
                    let rect = CGRect(x: x, y: (size.height - h) / 2, width: Self.barWidth, height: h)
                    context.fill(Capsule().path(in: rect), with: shading)
                    x += Self.barWidth + Self.barSpacing
                }
            }
        }
    }
}

/// Mic level ring for the waveform. A class so drawing can update it without
/// invalidating SwiftUI state.
private final class LevelHistory {
    private var targets: [CGFloat]
    private(set) var displayed: [CGFloat]
    private var lastSample: Date = .distantPast

    init(count: Int) {
        targets = Array(repeating: 0, count: count)
        displayed = targets
    }

    func advance(to date: Date, every interval: TimeInterval, sample: () -> CGFloat) {
        if date.timeIntervalSince(lastSample) >= interval {
            lastSample = date
            targets.removeFirst()
            targets.append(sample())
            displayed.removeFirst()
            displayed.append(displayed.last ?? 0)
        }
        // Ease each bar toward its target for smooth motion between samples.
        for i in displayed.indices {
            displayed[i] += (targets[i] - displayed[i]) * 0.45
        }
    }
}

// MARK: - Wrapping flow of tokens

/// Flow layout: tokens wrap left→right, top→bottom (works for CJK chars + Latin words).
private struct TranscriptFlowView: View {
    let words: [TranscriptWord]
    let fadingIDs: Set<Int>
    let box: ListeningBannerBox

    /// Tight gap between hanzi; wider between Latin words.
    private var horizontalSpacing: CGFloat {
        let cjk = words.filter { $0.text.count == 1 }.count
        return cjk * 2 >= words.count ? 1.5 : 5
    }

    var body: some View {
        WordWrapLayout(spacing: horizontalSpacing, lineSpacing: 5) {
            ForEach(words) { word in
                let isFading = fadingIDs.contains(word.id)
                Text(word.text)
                    .font(.system(size: 14, weight: .medium, design: .rounded))
                    .foregroundStyle(Color.primary)
                    .opacity(isFading ? (box.usesParticles ? 0 : 0.18) : 1.0)
                    .offset(y: isFading && !box.usesParticles ? 4 : 0)
                    .blur(radius: isFading && !box.usesParticles ? 0.5 : 0)
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                        box.wordMoved(word.id, to: frame)
                    }
                    .animation(.easeOut(duration: 0.30), value: isFading)
            }
        }
        // Ensure layout gets a real width for wrap decisions.
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }
}

/// Left-to-right, top-to-bottom wrap. Subviews wider than the line start a new row.
private struct WordWrapLayout: Layout {
    var spacing: CGFloat = 5
    var lineSpacing: CGFloat = 4

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        guard maxWidth.isFinite, maxWidth > 0 else {
            // Unbounded: single row estimate.
            let w = subviews.reduce(CGFloat(0)) { $0 + $1.sizeThatFits(.unspecified).width }
                + CGFloat(max(0, subviews.count - 1)) * spacing
            let h = subviews.map { $0.sizeThatFits(.unspecified).height }.max() ?? 0
            return CGSize(width: w, height: h)
        }

        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0

        for sub in subviews {
            let size = sub.sizeThatFits(.unspecified)
            if x > 0, x + size.width > maxWidth {
                x = 0
                y += rowHeight + lineSpacing
                rowHeight = 0
            }
            rowHeight = max(rowHeight, size.height)
            x += size.width + spacing
        }
        return CGSize(width: maxWidth, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0
        let maxX = bounds.maxX

        for sub in subviews {
            let size = sub.sizeThatFits(.unspecified)
            if x > bounds.minX, x + size.width > maxX {
                x = bounds.minX
                y += rowHeight + lineSpacing
                rowHeight = 0
            }
            sub.place(
                at: CGPoint(x: x, y: y),
                proposal: ProposedViewSize(width: size.width, height: size.height)
            )
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

// MARK: - Liquid Glass (macOS 26+)

/// System Liquid Glass for the floating HUD. Falls back to materials on older OS.
/// Public API: `glassEffect(.clear)` / `glassEffect(.regular.tint(...))` — not the private
/// System Settings Assets.car tiles (AppearanceAuto / GlassClear / …).
struct LiquidGlassSurface<S: InsettableShape>: ViewModifier {
    let style: LiquidGlassStyle
    let shape: S

    func body(content: Content) -> some View {
        // NOTE: SwiftUI `Glass` / `.glassEffect` need the **macOS 26 SDK**.
        // `#available(macOS 26, *)` is not enough — GHA macos-15 / Xcode 16 only
        // ships the macOS 15 SDK, so those symbols fail typecheck at build time.
        // Material fallback keeps CI green; re-enable real Liquid Glass when CI
        // uses an Xcode that includes the 26 SDK.
        content
            .background {
                shape.fill(.regularMaterial)
                if style == .tinted {
                    shape.fill(Color.accentColor.opacity(0.18))
                }
            }
            .overlay(shape.strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5))
            .shadow(color: .black.opacity(0.18), radius: 8, y: 2)
    }
}
