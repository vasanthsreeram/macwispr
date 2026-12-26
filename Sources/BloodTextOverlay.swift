import AppKit
import Metal
import QuartzCore

/// Blood-drip text for the recording window.
///
/// - `drip`: drops fall from the menu bar and pool into the shape of a new word.
/// - `fly`: the finished text melts and streams into the text field being typed in.
///
/// One click-through panel with a small Metal layer. Motion is a closed-form
/// function of time in the vertex shader, so the CPU only uploads a word once.
/// The panel, layer and display link exist only while something is moving.
@MainActor
final class BloodTextOverlay: NSObject {
    static let shared = BloodTextOverlay()

    /// Drop start to readable word. The real text is revealed at this point.
    static let dripDuration: TimeInterval = 0.42
    private static let dripFade: TimeInterval = 0.24
    private static let flightDuration: TimeInterval = 0.78
    private static let maxFlightParticles = 7_000

    static let font: NSFont = {
        let base = NSFont.systemFont(ofSize: 14, weight: .medium)
        guard let rounded = base.fontDescriptor.withDesign(.rounded) else { return base }
        return NSFont(descriptor: rounded, size: 14) ?? base
    }()

    /// Matches `Particle` in the shader.
    private struct Particle {
        var start: SIMD2<Float>
        var target: SIMD2<Float>
        var seed: SIMD2<Float>
        var delay: Float
        var size: Float
    }

    /// Matches `Group` in the shader.
    private struct GroupUniforms {
        var textColor: SIMD4<Float>
        var viewport: SIMD2<Float>
        var origin: SIMD2<Float>
        var time: Float
        var duration: Float
        var fade: Float
        var isFlight: Float
    }

    private struct Group {
        var buffer: MTLBuffer
        var count: Int
        var startedAt: CFTimeInterval
        var duration: TimeInterval
        var fade: TimeInterval
        var isFlight: Bool
        /// Top-left of the word, screen points with y down. Follows the layout.
        var origin: CGPoint
    }

    private struct Renderer {
        let device: MTLDevice
        let queue: MTLCommandQueue
        let pipeline: MTLRenderPipelineState
    }

    private lazy var renderer: Renderer? = Self.makeRenderer()
    private var groups: [Int: Group] = [:]
    private var flightKey = -1
    private var panel: NSPanel?
    private var metalLayer: CAMetalLayer?
    private var link: CADisplayLink?
    /// Panel area, screen points with y down.
    private var area: CGRect = .zero

    var isAvailable: Bool {
        !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion && renderer != nil
    }

    // MARK: Effects

    /// Drops that pool into `word`. `frame` and `card` are screen points, y down.
    func drip(id: Int, word: String, frame: CGRect, card: CGRect) {
        guard let renderer, groups[id] == nil else { return }
        let points = Self.glyphPoints(word, limit: 260)
        guard !points.isEmpty else { return }
        let top = Float(card.minY - 9 - frame.minY)
        // A few uneven threads per word, each running at its own pace.
        var threads: [(x: Float, delay: Float)] = []
        var x = Float.random(in: 0...5)
        let width = Float(points.map(\.x).max() ?? 0)
        repeat {
            threads.append((x, .random(in: 0...0.10)))
            x += .random(in: 6...17)
        } while x < width
        let particles = points.map { p -> Particle in
            let x = Float(p.x), y = Float(p.y)
            let thread = threads.min { abs($0.x - x) < abs($1.x - x) }!
            // Most of a thread falls as one drop; the rest trails behind it.
            let trail = pow(Float.random(in: 0...1), 2.5) * 0.09
            return Particle(
                start: [thread.x + .random(in: -0.8...0.8), top + .random(in: -1.5...1.5)],
                target: [x, y],
                seed: [.random(in: 0...1), .random(in: 0...1)],
                delay: thread.delay + trail,
                size: 1.25
            )
        }
        guard let buffer = Self.buffer(particles, renderer.device) else { return }
        groups[id] = Group(
            buffer: buffer, count: particles.count, startedAt: CACurrentMediaTime(),
            duration: Self.dripDuration, fade: Self.dripFade, isFlight: false, origin: frame.origin
        )
        show(covering: card.insetBy(dx: -12, dy: -14))
    }

    /// Keep falling drops aimed at a word that the layout moved.
    func move(id: Int, to origin: CGPoint) {
        groups[id]?.origin = origin
    }

    func cancel(ids: some Sequence<Int>) {
        for id in ids { groups[id] = nil }
    }

    /// Melt `words` and pour them into `destination` (screen points, y down).
    func fly(words: [(text: String, frame: CGRect)], to destination: CGRect) {
        guard let renderer, !words.isEmpty else { return }
        let sources = words.flatMap { word in
            Self.glyphPoints(word.text, limit: 260).map {
                CGPoint(x: word.frame.minX + $0.x, y: word.frame.minY + $0.y)
            }
        }
        guard !sources.isEmpty else { return }
        let keep = min(1, Double(Self.maxFlightParticles) / Double(sources.count))
        let bounds = words.map(\.frame).reduce(words[0].frame) { $0.union($1) }
        let particles = sources.compactMap { p -> Particle? in
            guard keep >= 1 || Double.random(in: 0...1) < keep else { return nil }
            let across = Float((p.x - bounds.minX) / max(1, bounds.width))
            return Particle(
                start: [Float(p.x), Float(p.y)],
                // Left of the text lands at the caret, the rest runs along the line.
                target: [
                    Float(destination.minX) + across * Float(destination.width) + .random(in: -2...2),
                    Float(destination.midY) + .random(in: -0.5...0.5) * Float(min(18, destination.height)),
                ],
                seed: [.random(in: 0...1), .random(in: 0...1)],
                delay: across * 0.16 + pow(.random(in: 0...1), 2) * 0.16,
                size: 1.35
            )
        }
        guard let buffer = Self.buffer(particles, renderer.device) else { return }
        groups.removeAll()
        flightKey -= 1
        groups[flightKey] = Group(
            buffer: buffer, count: particles.count, startedAt: CACurrentMediaTime(),
            duration: Self.flightDuration, fade: 0, isFlight: true, origin: .zero
        )
        show(covering: bounds.union(destination).insetBy(dx: -60, dy: -60))
    }

    func stopDrips() {
        groups = groups.filter { $0.value.isFlight }
        if groups.isEmpty { tearDown() }
    }

    // MARK: Panel

    private func show(covering rect: CGRect) {
        guard let renderer else { return }
        let hasFlight = groups.values.contains(where: \.isFlight)
        let wanted = panel == nil || !hasFlight && groups.count == 1 ? rect : area.union(rect)
        if let panel, area.contains(rect) {
            panel.orderFrontRegardless()
            startLink()
            return
        }
        area = wanted.integral

        let panel = self.panel ?? Self.makePanel()
        let layer = metalLayer ?? CAMetalLayer()
        if metalLayer == nil {
            layer.device = renderer.device
            layer.pixelFormat = .bgra8Unorm
            layer.isOpaque = false
            layer.framebufferOnly = true
            layer.maximumDrawableCount = 2
            let view = NSView()
            view.layer = layer
            view.wantsLayer = true
            panel.contentView = view
            metalLayer = layer
        }
        panel.setFrame(ScreenSpace.toAppKit(area), display: false)
        // A flight can cross the whole screen; 1x keeps its buffers small.
        let big = area.width * area.height > 700 * 500
        let scale = big ? 1 : (panel.screen ?? NSScreen.main)?.backingScaleFactor ?? 2
        layer.contentsScale = scale
        layer.drawableSize = CGSize(width: area.width * scale, height: area.height * scale)
        self.panel = panel
        panel.orderFrontRegardless()
        startLink()
    }

    private func startLink() {
        guard link == nil, let view = panel?.contentView else { return }
        let link = view.displayLink(target: self, selector: #selector(tick))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    private func tearDown() {
        link?.invalidate()
        link = nil
        panel?.orderOut(nil)
        panel?.contentView = nil
        panel = nil
        metalLayer = nil
        area = .zero
    }

    private static func makePanel() -> NSPanel {
        let p = UnconstrainedPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        p.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        p.ignoresMouseEvents = true
        return p
    }

    // MARK: Drawing

    @objc private func tick() {
        let now = CACurrentMediaTime()
        groups = groups.filter { now - $0.value.startedAt < $0.value.duration + $0.value.fade }
        guard !groups.isEmpty else {
            tearDown()
            return
        }
        guard let renderer, let layer = metalLayer, let drawable = layer.nextDrawable(),
              let commands = renderer.queue.makeCommandBuffer()
        else { return }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else { return }
        encoder.setRenderPipelineState(renderer.pipeline)

        let dark = NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let text: SIMD4<Float> = dark ? [1, 1, 1, 0.88] : [0, 0, 0, 0.86]
        for group in groups.values {
            var uniforms = GroupUniforms(
                textColor: text,
                viewport: [Float(area.width), Float(area.height)],
                origin: [Float(group.origin.x - area.minX), Float(group.origin.y - area.minY)],
                time: Float(now - group.startedAt),
                duration: Float(group.duration),
                fade: Float(group.fade),
                isFlight: group.isFlight ? 1 : 0
            )
            encoder.setVertexBuffer(group.buffer, offset: 0, index: 0)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<GroupUniforms>.stride, index: 1)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4,
                                   instanceCount: group.count)
        }
        encoder.endEncoding()
        commands.present(drawable)
        commands.commit()
    }

    private static func buffer(_ particles: [Particle], _ device: MTLDevice) -> MTLBuffer? {
        particles.withUnsafeBytes { raw in
            raw.baseAddress.flatMap {
                device.makeBuffer(bytes: $0, length: raw.count, options: .storageModeShared)
            }
        }
    }

    /// Ink positions of `text` on a 1 pt grid, from the top left of its line.
    static func glyphPoints(_ text: String, limit: Int) -> [CGPoint] {
        let string = NSAttributedString(string: text, attributes: [
            .font: font, .foregroundColor: NSColor.white,
        ])
        let size = string.size()
        let width = Int(size.width.rounded(.up)), height = Int(size.height.rounded(.up))
        guard width > 0, height > 0, width < 2_000,
              let context = CGContext(
                  data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
              )
        else { return [] }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        string.draw(at: .zero)
        NSGraphicsContext.restoreGraphicsState()
        guard let data = context.data?.assumingMemoryBound(to: UInt8.self) else { return [] }

        var points: [CGPoint] = []
        for y in 0..<height {
            for x in 0..<width where data[y * width + x] > 90 {
                points.append(CGPoint(x: CGFloat(x) + 0.5, y: CGFloat(y) + 0.5))
            }
        }
        return points.count > limit ? Array(points.shuffled().prefix(limit)) : points
    }

    private static func makeRenderer() -> Renderer? {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { return nil }
        do {
            let library = try device.makeLibrary(source: shader, options: nil)
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = library.makeFunction(name: "bloodVertex")
            descriptor.fragmentFunction = library.makeFunction(name: "bloodFragment")
            let color = descriptor.colorAttachments[0]!
            color.pixelFormat = .bgra8Unorm
            color.isBlendingEnabled = true // premultiplied alpha
            color.sourceRGBBlendFactor = .one
            color.sourceAlphaBlendFactor = .one
            color.destinationRGBBlendFactor = .oneMinusSourceAlpha
            color.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            return Renderer(device: device, queue: queue,
                            pipeline: try device.makeRenderPipelineState(descriptor: descriptor))
        } catch {
            NSLog("MacWispr: blood text unavailable: %@", error.localizedDescription)
            return nil
        }
    }

    private static let shader = """
    #include <metal_stdlib>
    using namespace metal;

    struct Particle { float2 start; float2 target; float2 seed; float delay; float size; };
    struct Group {
        float4 textColor; float2 viewport; float2 origin;
        float time; float duration; float fade; float isFlight;
    };
    struct Out { float4 position [[position]]; float2 uv; float4 color; float shine; };

    // Fall with gravity, hit the glyph, then settle with a small wobble.
    static float2 dripAt(Particle p, float t) {
        float fall = clamp(t / 0.72, 0.0, 1.0);
        float settle = clamp((t - 0.55) / 0.45, 0.0, 1.0);
        float2 at;
        at.y = mix(p.start.y, p.target.y, fall * fall);
        at.x = mix(p.start.x, p.target.x, smoothstep(0.0, 1.0, settle));
        at.y += sin(settle * 3.14159) * (p.seed.x - 0.3) * 3.0;
        return at;
    }

    // Sag, then stream along a curve into the text field.
    static float2 flyAt(Particle p, float t) {
        float e = t * t * (3.0 - 2.0 * t);
        // Already at the cursor: a small splash, not a dive.
        float reach = clamp(length(p.target - p.start) / 160.0, 0.3, 1.0);
        float2 sag = p.start + reach * float2((p.seed.x - 0.5) * 14.0, 16.0 + p.seed.y * 22.0);
        float2 d = p.target - p.start;
        // Gather into a few strands instead of one wide sheet.
        float strand = (floor(p.seed.x * 5.0) + 0.5) / 5.0 - 0.5 + (p.seed.y - 0.5) * 0.05;
        float2 middle = float2(mix(p.start.x, p.target.x, 0.55), mix(p.start.y, p.target.y, 0.55));
        float2 side = normalize(float2(-d.y, d.x) + 1e-4) * strand * min(length(d) * 0.30, 110.0);
        float2 bend = middle + side + float2(0.0, 18.0) * reach;
        float u = 1.0 - e;
        return u*u*u * p.start + 3.0*u*u*e * sag + 3.0*u*e*e * bend + e*e*e * p.target;
    }

    vertex Out bloodVertex(uint v [[vertex_id]], uint i [[instance_id]],
                           const device Particle *particles [[buffer(0)]],
                           constant Group &g [[buffer(1)]]) {
        Particle p = particles[i];
        bool flight = g.isFlight > 0.5;
        float span = max(g.duration - (flight ? 0.32 : 0.19), 0.01);
        float t = clamp((g.time - p.delay) / span, 0.0, 1.0);
        float before = max(t - 0.05, 0.0);
        float2 at = flight ? flyAt(p, t) : dripAt(p, t);
        float2 velocity = at - (flight ? flyAt(p, before) : dripAt(p, before));

        float3 fresh = float3(0.93, 0.05, 0.08), deep = float3(0.52, 0.0, 0.04);
        float3 blood = mix(deep, fresh, p.seed.y);
        float ink, alpha, size;
        if (flight) {
            ink = 1.0 - smoothstep(0.0, 0.22, t);
            alpha = 1.0 - smoothstep(0.86, 1.0, t);
            // Mostly fine spray with a few heavy drops.
            float heavy = pow(fract(p.seed.y * 7.31 + p.seed.x * 3.7), 7.0);
            size = p.size * (1.0 + sin(t * 3.14159) * (0.25 + 2.6 * heavy));
        } else {
            ink = smoothstep(0.78, 1.0, t);
            alpha = smoothstep(0.0, 0.08, t) * (1.0 - smoothstep(0.4, 1.0, (g.time - g.duration) / max(g.fade, 0.001)));
            size = p.size * mix(1.9 + p.seed.x * 0.7, 1.0, smoothstep(0.55, 0.9, t));
        }
        alpha *= mix(1.0, g.textColor.a, ink);

        // Stretch along the motion so fast drops look like drops.
        float speed = length(velocity);
        float2 along = speed > 0.01 ? velocity / speed : float2(0.0, 1.0);
        float2 across = float2(-along.y, along.x);
        float2 corner = float2(v & 1 ? 1.0 : -1.0, v & 2 ? 1.0 : -1.0);
        float stretch = 1.0 + min(speed * 0.16, 2.6);
        float2 pixel = g.origin + at + (across * corner.x + along * corner.y * stretch) * size * 0.72;

        Out out;
        out.position = float4(pixel.x / g.viewport.x * 2.0 - 1.0, 1.0 - pixel.y / g.viewport.y * 2.0, 0.0, 1.0);
        out.uv = corner;
        out.shine = (1.0 - ink) * smoothstep(1.8, 3.2, size);
        out.color = float4(mix(blood, g.textColor.rgb, ink), alpha);
        return out;
    }

    fragment float4 bloodFragment(Out in [[stage_in]]) {
        float a = in.color.a * (1.0 - smoothstep(0.55, 1.0, length(in.uv)));
        // A wet highlight on drops big enough to show one.
        float spot = 1.0 - smoothstep(0.0, 0.38, length(in.uv - float2(-0.28, -0.30)));
        float3 rgb = mix(in.color.rgb, float3(1.0, 0.72, 0.70), spot * in.shine * 0.6);
        return float4(rgb * a, a);
    }
    """
}

/// AppKit moves windows out from under the menu bar, which would shift every drop.
private final class UnconstrainedPanel: NSPanel {
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

/// AppKit puts the origin at the bottom left of the primary screen. Accessibility
/// and SwiftUI count down from its top left; the overlay uses that everywhere.
enum ScreenSpace {
    @MainActor private static var primaryHeight: CGFloat { NSScreen.screens.first?.frame.maxY ?? 0 }

    @MainActor static func toAppKit(_ rect: CGRect) -> CGRect {
        CGRect(x: rect.minX, y: primaryHeight - rect.maxY, width: rect.width, height: rect.height)
    }

    @MainActor static func fromAppKit(_ rect: CGRect) -> CGRect { toAppKit(rect) }
}
