import AppKit
import Metal
// The original overlay with a set clock, repeatable random numbers and pictures instead of a window.
enum Clock { nonisolated(unsafe) static var now = 0.0 }
enum Dice {
    nonisolated(unsafe) static var state: UInt64 = 1
    static func roll() -> Double {
        state = state &+ 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        z = z ^ (z >> 31)
        return Double(z >> 40) / 16777216
    }
    static func f(_ a: Float, _ b: Float) -> Float { a + (b - a) * Float(roll()) }
    static func f(_ a: Double, _ b: Double) -> Double { a + (b - a) * roll() }
    static func pick(_ p: [CGPoint], _ n: Int) -> [CGPoint] {
        var a = p
        for i in 0..<n { a.swapAt(i, i + Int(roll() * Double(a.count - i))) }
        return Array(a.prefix(n))
    }
}
final class Target {
    nonisolated(unsafe) static var area = CGRect(x: -60, y: -60, width: 700, height: 500), path = ""
    let texture: MTLTexture
    init(_ t: MTLTexture) { texture = t }
    static func next(_ device: MTLDevice) -> Target? {
        guard !path.isEmpty else { return nil }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: Int(area.width * 2), height: Int(area.height * 2), mipmapped: false)
        d.usage = .renderTarget; d.storageMode = .shared
        return device.makeTexture(descriptor: d).map(Target.init)
    }
    func save() {
        let w = texture.width, h = texture.height
        var data = [UInt8](repeating: 0, count: w * h * 4)
        texture.getBytes(&data, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        let c = CGContext(data: &data, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                          bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
        try! NSBitmapImageRep(cgImage: c.makeImage()!).representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: Target.path))
    }
}
