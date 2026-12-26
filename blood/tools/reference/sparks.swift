import AppKit
// sparkref <out dir> <light|dark>: words form one after another, one moves, then all fly. The same script is in snapshot.blood.
MainActor.assumeIsolated {
    let out = CommandLine.arguments[1]
    try? FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)
    app.appearance = NSAppearance(named: CommandLine.arguments[2] == "dark" ? .darkAqua : .aqua)
    let overlay = ParticleTextOverlay.shared
    Dice.state = 42
    let words = [("Could", 14.0), ("you", 60.0), ("move", 91.0), ("everyone,", 136.0)]
    for k in 0..<130 {
        let t = Double(k) / 60
        Clock.now = t
        Target.path = ""
        for (i, w) in words.enumerated() where k == 2 + i * 2 {
            overlay.form(id: i, word: w.0, frame: CGRect(x: w.1, y: 12, width: 40, height: 17), card: CGRect(x: 0, y: 0, width: 364, height: 44), onDark: false)
        }
        if k == 20 { overlay.move(id: 2, to: CGPoint(x: 91, y: 34)) }
        if k == 60 {
            overlay.fly(words: words.map { ($0.0, CGRect(x: $0.1, y: 12, width: 40, height: 17)) },
                        to: CGRect(x: 300, y: 330, width: 260, height: 18), onDark: false)
        }
        Target.path = String(format: "%@/%04d.png", out, k)
        overlay.tick()
    }
}
