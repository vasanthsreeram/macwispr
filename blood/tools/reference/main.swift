import AppKit
import SwiftUI
// hudref <out dir> <island|classic|mini> <light|dark> [particles] [tinted] [live]
// Runs 1.4's own ListeningHUDController through one dictation and saves every frame with its time.
// live: no frames; the window is shown, and `watch.m` times what reaches the screen.
@MainActor func run() {
    let args = CommandLine.arguments, live = args.contains("live"), dark = args[3] == "dark"
    let out = URL(fileURLWithPath: args[1])
    try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    app.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    let state = AppState(), hud = ListeningHUDController.shared
    state.recordingWindowStyle = args[2] == "island" ? .island : args[2] == "mini" ? .mini : .classic
    state.particleTextEnabled = args.contains("particles")
    if args.contains("tinted") { state.liquidGlassStyle = .tinted }
    let metrics = IslandMetrics(screen: NSScreen.main!)
    let canvas = CGSize(width: IslandMetrics.openWidth + 40, height: metrics.notchHeight + ListeningHUDController.liveMaxHeight + 30)
    let drafts = ["Could you move", "Could you move the meeting to Thursday",
                  "Could you move the meeting to Thursday afternoon, and tell everyone",
                  "Could you move the meeting to Thursday afternoon, and tell everyone the new room is upstairs"]
    var events: [(Double, () -> Void)] = [(0.3, { state.dictationPhase = .listening })]
    for (i, d) in drafts.enumerated() { events.append((1.3 + Double(i) * (live ? 1.0 : 0.45), { state.currentTranscription = d })) }
    events.append((live ? 5.4 : 3.2, { state.dictationPhase = .transcribing }))
    events.append((live ? 6.0 : 3.3, { state.dictationPhase = .success; state.phaseDetail = "17w · 91 ms" }))
    events.append((live ? 7.5 : 5.4, { state.dictationPhase = .ready }))
    var fired = 0, index = 0, shots: [(NSBitmapImageRep, CGRect)] = []
    Log.start = CACurrentMediaTime()
    Log.still = live // only events change the picture
    Log.lines.append("metrics \(metrics.notchWidth) \(metrics.notchHeight)")
    let timer = Timer(timeInterval: 1.0 / (live ? 240 : 60), repeats: true) { _ in MainActor.assumeIsolated {
        let t = CACurrentMediaTime() - Log.start
        while fired < events.count, events[fired].0 <= t {
            Log.add("event \(fired)")
            if live { print("event \(fired) \(CACurrentMediaTime())"); fflush(stdout) }
            events[fired].1(); hud.sync(with: state); fired += 1
        }
        let panel = NSApp.windows.first { $0 is NSPanel && $0.isVisible && $0.level.rawValue < 27 }
        if !live, let panel, let view = panel.contentView {
            panel.alphaValue = 0 // drawn all the same, but not in anybody's way
            view.layoutSubtreeIfNeeded()
            if let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                Log.add("frame \(index)")
                view.cacheDisplay(in: view.bounds, to: rep)
                let f = panel.frame, top = args[2] == "island" ? 0.0 : 10.0
                shots.append((rep, CGRect(x: (canvas.width - f.width) / 2, y: canvas.height - top - f.height, width: f.width, height: f.height)))
                index += 1
            }
        }
        if t > (live ? 7.9 : 5.8) {
            Log.quiet = true
            for (i, (rep, at)) in shots.enumerated() {
                let big = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(canvas.width * 2), pixelsHigh: Int(canvas.height * 2), bitsPerSample: 8,
                    samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!.retagging(with: rep.colorSpace)!
                big.size = canvas
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: big)
                NSGraphicsContext.current!.imageInterpolation = .none
                rep.draw(in: at)
                NSGraphicsContext.restoreGraphicsState()
                try? big.converting(to: .sRGB, renderingIntent: .default)?.representation(using: .png, properties: [:])?.write(to: out.appendingPathComponent(String(format: "%04d.png", i)))
            }
            try? Log.lines.joined(separator: "\n").write(to: out.appendingPathComponent("times.txt"), atomically: true, encoding: .utf8)
            print("\(shots.count) frames"); exit(0)
        }
    } }
    RunLoop.main.add(timer, forMode: .common)
    app.run()
}
MainActor.assumeIsolated { run() }
