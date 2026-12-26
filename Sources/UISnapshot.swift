import SwiftUI
import AppKit
import MacWisprCore

/// `MacWispr --render-ui <dir>` — render the real app views offscreen to PNGs
/// (no window is shown). Used for release screenshots and UI review.
enum UISnapshot {
    static let flag = "--render-ui"

    static var outputDirectory: URL? {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
        return URL(fileURLWithPath: args[i + 1], isDirectory: true)
    }

    @MainActor
    static func run(to dir: URL, state: AppState) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // Reflect real permission / hotkey state, as the running app does.
        state.hotkeyManager.register()
        state.refreshHotkeyHealth()
        let size = CGSize(width: 720, height: 640)
        for pane in MainPane.allCases {
            render(MainWindowView(initialPane: pane), state: state, size: size, to: dir.appendingPathComponent("ui-\(pane.rawValue).png"))
        }
        render(OnboardingView(), state: state, size: CGSize(width: 440, height: 460), to: dir.appendingPathComponent("ui-onboarding.png"))
        render(MenuBarView().fixedSize(), state: state, size: CGSize(width: 300, height: 420), to: dir.appendingPathComponent("ui-menubar.png"))
        let notices: [(String, UserNotice)] = [
            ("heard", .nothingHeard), ("mic", .noAudio), ("paste", .needsAccessibility),
            ("memory", .outOfMemory), ("almost", .gettingReady(status: "Downloading Cohere Nano (475 MB)… 42%")),
            ("offline", .from("The Internet connection appears to be offline.", context: .setup)),
            ("start", .from("speech runtime exited during load", context: .setup)),
        ]
        render(
            VStack(spacing: 0) {
                ForEach(notices, id: \.0) { NoticeView(notice: $0.1, onAction: { _ in }, onDismiss: {}) }
            },
            state: state, size: CGSize(width: 400, height: 960), to: dir.appendingPathComponent("ui-notices.png"))
        let problem = state.modelProblem
        state.modelProblem = notices.last?.1
        render(MainWindowView(initialPane: .configuration), state: state, size: size, to: dir.appendingPathComponent("ui-configuration-problem.png"))
        state.modelProblem = problem
        state.backgroundModelDownload = 0.42
        render(MainWindowView(initialPane: .configuration), state: state, size: size, to: dir.appendingPathComponent("ui-configuration-download.png"))
        state.backgroundModelDownload = nil
        let hud = ListeningBannerBox()
        hud.model = ListeningBannerModel(
            phase: .listening, timerLabel: "0:07", liveTranscript: nil,
            statusLine: nil, showChrome: true, glassStyle: .clear
        )
        hud.audioLevelProvider = { Float.random(in: 0.01...0.12) }
        render(ListeningBannerView(box: hud).frame(width: 180, height: 40).padding(20), state: state, size: CGSize(width: 220, height: 80), to: dir.appendingPathComponent("ui-hud.png"))
        print("rendered UI to \(dir.path)")
        exit(0)
    }

    @MainActor
    private static func render<V: View>(_ view: V, state: AppState, size: CGSize, to url: URL) {
        let root = view
            .environment(state)
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .background(Color(nsColor: .windowBackgroundColor))
        // NSHostingView renders AppKit-backed controls (Form, Picker) faithfully.
        let host = NSHostingView(rootView: root)
        host.frame = CGRect(origin: .zero, size: size)
        let dark = ProcessInfo.processInfo.environment["MACWISPR_RENDER_DARK"] == "1"
        host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let window = NSWindow(
            contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.contentView = host
        window.setFrameOrigin(NSPoint(x: -10_000, y: -10_000))
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        host.layoutSubtreeIfNeeded()
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
        window.close()
    }
}

/// `MacWispr --render-ui <dir> --hud-demo` plays the recording window with scripted text over a
/// plain backdrop, then quits. For looking at the blood text without dictating.
@MainActor
enum HUDDemo {
    static let flag = "--hud-demo"

    static func run(state: AppState) {
        NSApp.setActivationPolicy(.accessory)
        guard let screen = NSScreen.main else { exit(1) }
        let size = CGSize(width: 760, height: 460)
        let visible = screen.visibleFrame
        let backdrop = NSPanel(
            contentRect: NSRect(x: visible.midX - size.width / 2, y: visible.maxY - size.height,
                                width: size.width, height: size.height),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false
        )
        let dark = ProcessInfo.processInfo.environment["MACWISPR_RENDER_DARK"] == "1"
        NSApp.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        backdrop.backgroundColor = .windowBackgroundColor
        backdrop.isReleasedWhenClosed = false
        let field = NSTextField(frame: NSRect(x: 60, y: 60, width: 640, height: 28))
        field.font = .systemFont(ofSize: 14)
        field.placeholderString = "Message the team"
        backdrop.contentView?.addSubview(field)
        backdrop.level = .floating
        backdrop.orderFrontRegardless()
        let origin = ScreenSpace.fromAppKit(backdrop.frame).origin
        print("region \(Int(origin.x)),\(Int(origin.y)),\(Int(size.width)),\(Int(size.height))")
        fflush(stdout)

        let drafts = [
            "Could you move", "Could you move the meeting to Thursday",
            "Could you move the meeting to Thursday afternoon, and tell everyone",
            "Could you move the meeting to Thursday afternoon, and tell everyone the new room is upstairs",
        ]
        Task { @MainActor in
            let pause = { (seconds: Double) in try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }
            await pause(1.0)
            let target = ScreenSpace.fromAppKit(backdrop.convertToScreen(field.frame)).insetBy(dx: 6, dy: 4)
            let atCursor = CommandLine.arguments.contains("--at-cursor")
            state.recordingWindowStyle = atCursor ? .cursor : .classic
            ListeningHUDController.shared.placeAtCursor(atCursor ? target : nil)
            state.listeningHUDEnabled = true
            state.bloodTextEnabled = true
            state.dictationPhase = .listening
            if atCursor {
                ListeningHUDController.shared.sync(with: state)
                await pause(0.5)
            }
            for draft in drafts {
                state.currentTranscription = draft
                ListeningHUDController.shared.sync(with: state)
                await pause(0.45)
            }
            await pause(0.7)
            field.stringValue = drafts[3]
            ListeningHUDController.shared.pourText(
                drafts[3], into: target)
            state.dictationPhase = .success
            state.phaseDetail = "17 words · 91 ms"
            ListeningHUDController.shared.sync(with: state)
            await pause(1.6)
            exit(0)
        }
    }
}

/// `MacWispr --render-ui <dir> --locate-cursor` prints where the front app says its
/// text cursor is, once a second, for checking an app the effect misses.
@MainActor
enum CursorProbe {
    static let flag = "--locate-cursor"

    static func run() {
        Task { @MainActor in
            _ = CursorReporting.shared.prepareFrontApp()
            for second in 0..<6 {
                let app = NSWorkspace.shared.frontmostApplication?.localizedName ?? "-"
                let rect = await Task.detached { CaretLocator.locate() }.value
                print(second, app, rect.map { "\($0)" } ?? "no cursor")
                fflush(stdout)
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
            CursorReporting.shared.undo()
            exit(0)
        }
    }
}
