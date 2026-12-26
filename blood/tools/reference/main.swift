import AppKit
import SwiftUI
// hudref <out dir> <island|classic> <light|dark>: the 1.4.0 recording window, offscreen, one PNG per tick with its time.
/// The panel's size, as ListeningHUDController sets it: 180x40, or 364 wide and as tall as the words.
struct Stage: View {
    @ObservedObject var box: ListeningBannerBox
    let size: CGSize, island: Bool
    var body: some View {
        let live = box.model.liveTranscript != nil
        let body = box.liveContentHeight > 1 ? box.liveContentHeight : 20
        let height = live ? min(ListeningHUDController.liveMaxHeight, max(ListeningHUDController.liveMinHeight, body + 24)) : 40
        if island { ListeningBannerView(box: box).frame(width: size.width, height: size.height) } else {
            ListeningBannerView(box: box).frame(width: live ? 364 : 180, height: height)
                .animation(live ? .easeInOut(duration: 0.16) : nil, value: height)
                .padding(.top, 10).frame(width: size.width, height: size.height, alignment: .top)
        }
    }
}
@MainActor func run() {
let args = CommandLine.arguments
let out = URL(fileURLWithPath: args[1]), style = args[2], dark = args[3] == "dark"
try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
app.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
let island = style == "island" ? IslandMetrics(notchWidth: 180, notchHeight: 32) : nil
let box = ListeningBannerBox()
let size = CGSize(width: IslandMetrics.openWidth + 40, height: 32 + ListeningHUDController.liveMaxHeight + 30)
let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
window.isOpaque = false; window.backgroundColor = .clear
let host = NSHostingView(rootView: Stage(box: box, size: size, island: style == "island"))
host.frame = CGRect(origin: .zero, size: size); host.safeAreaRegions = []
window.contentView = host
window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
window.orderFrontRegardless()
func model(_ phase: DictationPhase, _ text: String?, _ status: String? = nil) -> ListeningBannerModel {
    ListeningBannerModel(phase: phase, timerLabel: phase == .listening && text == nil ? "0:07" : nil, liveTranscript: text,
                         statusLine: status, showChrome: text == nil, glassStyle: .clear, island: island)
}
box.audioLevelProvider = { 0 }
box.textTop = island == nil ? 0 : 32
let drafts = ["Could you move", "Could you move the meeting to Thursday",
              "Could you move the meeting to Thursday afternoon, and tell everyone",
              "Could you move the meeting to Thursday afternoon, and tell everyone the new room is upstairs"]
var events: [(Double, () -> Void)] = [(0, { box.model = model(.listening, nil) }), (0.05, { box.islandOpen = true })]
for (i, d) in drafts.enumerated() { events.append((0.8 + Double(i) * 0.45, { box.model = model(.listening, d) })) }
events.append((2.9, { box.model = model(.success, island == nil ? nil : drafts[3], "17 words · 91 ms") }))
events.append((3.6, { box.islandOpen = false }))
var fired = 0, frames: [String] = [], start = CACurrentMediaTime(), index = 0
var reps: [NSBitmapImageRep] = []
let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { _ in MainActor.assumeIsolated {
    let t = CACurrentMediaTime() - start
    while fired < events.count, events[fired].0 <= t { events[fired].1(); frames.append("event \(fired) \(CACurrentMediaTime() - start)"); fired += 1 }
    host.layoutSubtreeIfNeeded()
    guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
    let at = CACurrentMediaTime() - start
    host.cacheDisplay(in: host.bounds, to: rep)
    frames.append("frame \(index) \(at)")
    reps.append(rep); index += 1
    if t > 4.3 {
        for (i, r) in reps.enumerated() { try? r.representation(using: .png, properties: [:])?.write(to: out.appendingPathComponent(String(format: "%04d.png", i))) }
        try? frames.joined(separator: "\n").write(to: out.appendingPathComponent("times.txt"), atomically: true, encoding: .utf8)
        print("\(reps.count) frames"); exit(0)
    }
} }
RunLoop.main.add(timer, forMode: .common)
app.run()
}
MainActor.assumeIsolated { run() }
