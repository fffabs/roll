import AppKit
import Metal
import MetalPerformanceShaders
import RollKit
import simd

struct Vertex { var posU: SIMD4<Float>; var nrmS: SIMD4<Float> }

struct SceneUniforms { var view: SIMD4<Float>; var shadow: SIMD4<Float> }

struct Part {
    var xform: SIMD4<Float>
    var look = SIMD4<Float>(0, 1, 0, 1)
    var cut = SIMD4<Float>(-1e6, 0, 1e6, 0)
    var text = SIMD4<Float>(0, 1, 0, 0)
    var roll = SIMD4<Float>(0, 0, 0, 0)
}

enum Material: Float { case paper = 0, nickel, wound, card, bore, slot }

struct Draw {
    var start: Int
    var count: Int
    var part: Part
    var texture: MTLTexture?
    var shadow = true
}

/// Triangles for one frame, written straight into a GPU buffer.
final class Mesh {
    let base: UnsafeMutablePointer<Vertex>
    let capacity: Int
    private(set) var count = 0
    init(_ buffer: MTLBuffer) {
        capacity = buffer.length / MemoryLayout<Vertex>.stride
        base = buffer.contents().bindMemory(to: Vertex.self, capacity: capacity)
    }

    /// A grid of quads. Returns the range it occupies.
    func grid(rows: Int, cols: Int, _ at: (Int, Int) -> Vertex) -> (Int, Int) {
        let start = count
        let need = (rows - 1) * (cols - 1) * 6
        guard rows > 1, cols > 1, count + need <= capacity else { return (start, 0) }
        var below = (0..<cols).map { at(0, $0) }
        for r in 1..<rows {
            let above = (0..<cols).map { at(r, $0) }
            for c in 0..<(cols - 1) {
                let p = base + count
                p[0] = below[c]; p[1] = below[c + 1]; p[2] = above[c]
                p[3] = above[c]; p[4] = below[c + 1]; p[5] = above[c + 1]
                count += 6
            }
            below = above
        }
        return (start, need)
    }
}

/// What the stage hands over to be drawn: groups from back to front, each with its own shadow.
struct Picture { var groups: [[Draw]] = [] }

final class Renderer {
    let device: MTLDevice
    let queue: MTLCommandQueue
    static let format = MTLPixelFormat.bgra8Unorm

    private let main, shadow, composite: MTLRenderPipelineState
    private let depthOn, depthOff: MTLDepthStencilState
    private let tightBlur, wideBlur: MPSImageGaussianBlur
    private var ring: [MTLBuffer] = []
    private var ringIndex = 0
    private let inflight = DispatchSemaphore(value: 3)
    private let blank: MTLTexture

    private var colorMS: MTLTexture?, depthMS: MTLTexture?
    private var shadowTex: [(raw: MTLTexture, tight: MTLTexture, wide: MTLTexture)] = []

    init() throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            throw NSError(domain: "Roll", code: 1, userInfo: [NSLocalizedDescriptionKey: "Roll needs a Mac with Metal graphics."])
        }
        self.device = device; self.queue = queue
        let lib: MTLLibrary
        if let url = Bundle.main.url(forResource: "Roll", withExtension: "metallib") {
            lib = try device.makeLibrary(URL: url)
        } else {
            // Running outside the app bundle, from the project folder: compile the source.
            let src = URL(fileURLWithPath: "Sources/Roll/Shaders.metal")
            lib = try device.makeLibrary(source: String(contentsOf: src, encoding: .utf8), options: nil)
        }
        func pipeline(_ v: String, _ f: String, _ setup: (MTLRenderPipelineDescriptor) -> Void) throws -> MTLRenderPipelineState {
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = lib.makeFunction(name: v); d.fragmentFunction = lib.makeFunction(name: f)
            setup(d)
            return try device.makeRenderPipelineState(descriptor: d)
        }
        func over(_ d: MTLRenderPipelineDescriptor) {
            d.rasterSampleCount = 4
            d.depthAttachmentPixelFormat = .depth32Float
            let c = d.colorAttachments[0]!
            c.pixelFormat = Renderer.format
            c.isBlendingEnabled = true
            c.sourceRGBBlendFactor = .one; c.sourceAlphaBlendFactor = .one
            c.destinationRGBBlendFactor = .oneMinusSourceAlpha; c.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        }
        main = try pipeline("sceneVertex", "sceneFragment", over)
        composite = try pipeline("quadVertex", "shadowComposite", over)
        shadow = try pipeline("shadowVertex", "shadowFragment") { d in
            let c = d.colorAttachments[0]!
            c.pixelFormat = .r8Unorm
            c.isBlendingEnabled = true
            c.rgbBlendOperation = .max; c.alphaBlendOperation = .max
        }
        func depth(_ on: Bool) -> MTLDepthStencilState {
            let d = MTLDepthStencilDescriptor()
            d.depthCompareFunction = on ? .lessEqual : .always; d.isDepthWriteEnabled = on
            return device.makeDepthStencilState(descriptor: d)!
        }
        depthOn = depth(true); depthOff = depth(false)
        tightBlur = MPSImageGaussianBlur(device: device, sigma: 2.2)
        wideBlur = MPSImageGaussianBlur(device: device, sigma: 9)
        for _ in 0..<3 { ring.append(device.makeBuffer(length: 6 << 20, options: .storageModeShared)!) }
        let bd = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: Renderer.format, width: 1, height: 1, mipmapped: false)
        blank = device.makeTexture(descriptor: bd)!
        blank.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: [UInt32(0)], bytesPerRow: 4)
    }

    private func targets(_ w: Int, _ h: Int, _ points: CGSize) {
        guard colorMS?.width != w || colorMS?.height != h else { return }
        func ms(_ f: MTLPixelFormat) -> MTLTexture {
            let d = MTLTextureDescriptor()
            d.textureType = .type2DMultisample; d.pixelFormat = f
            d.width = w; d.height = h; d.sampleCount = 4
            d.usage = .renderTarget
            d.storageMode = device.supportsFamily(.apple1) ? .memoryless : .private
            return device.makeTexture(descriptor: d)!
        }
        colorMS = ms(Renderer.format); depthMS = ms(.depth32Float)
        shadowTex = (0..<2).map { _ in
            func t() -> MTLTexture {
                let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: max(8, Int(points.width / 2)), height: max(8, Int(points.height / 2)), mipmapped: false)
                d.usage = [.renderTarget, .shaderRead, .shaderWrite]; d.storageMode = .private
                return device.makeTexture(descriptor: d)!
            }
            return (t(), t(), t())
        }
    }

    /// Draws one frame. `rect` is the part of the stage shown, in points, y up.
    func render(rect: CGRect, to target: MTLTexture, shadowSide: Float, castShadows: Bool = true,
                present: (MTLCommandBuffer) -> Void = { _ in }, wait: Bool = false,
                _ build: (Mesh) -> Picture) {
        inflight.wait()
        ringIndex = (ringIndex + 1) % ring.count
        let buffer = ring[ringIndex]
        let picture = build(Mesh(buffer))
        targets(target.width, target.height, rect.size)
        guard let cmd = queue.makeCommandBuffer() else { inflight.signal(); return }
        let sem = inflight
        cmd.addCompletedHandler { _ in sem.signal() }

        var sc = SceneUniforms(view: [Float(rect.width), Float(rect.height), Float(rect.minX), Float(rect.minY)],
                               shadow: [0.10 * shadowSide, -0.17, 62, 0])
        func issue(_ enc: MTLRenderCommandEncoder, _ d: Draw) {
            guard d.count > 0 else { return }
            var part = d.part
            enc.setVertexBytes(&part, length: MemoryLayout<Part>.stride, index: 2)
            enc.setFragmentBytes(&part, length: MemoryLayout<Part>.stride, index: 2)
            enc.setFragmentTexture(d.texture ?? blank, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: d.start, vertexCount: d.count)
        }

        if castShadows {
            for (g, draws) in picture.groups.prefix(2).enumerated() where !draws.isEmpty {
                let rp = MTLRenderPassDescriptor()
                rp.colorAttachments[0].texture = shadowTex[g].raw
                rp.colorAttachments[0].loadAction = .clear; rp.colorAttachments[0].storeAction = .store
                let enc = cmd.makeRenderCommandEncoder(descriptor: rp)!
                enc.setRenderPipelineState(shadow)
                enc.setVertexBuffer(buffer, offset: 0, index: 0)
                enc.setVertexBytes(&sc, length: MemoryLayout<SceneUniforms>.stride, index: 1)
                for d in draws where d.shadow { issue(enc, d) }
                enc.endEncoding()
                tightBlur.encode(commandBuffer: cmd, sourceTexture: shadowTex[g].raw, destinationTexture: shadowTex[g].tight)
                wideBlur.encode(commandBuffer: cmd, sourceTexture: shadowTex[g].raw, destinationTexture: shadowTex[g].wide)
            }
        }

        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = colorMS; rp.colorAttachments[0].resolveTexture = target
        rp.colorAttachments[0].loadAction = .clear; rp.colorAttachments[0].storeAction = .multisampleResolve
        rp.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        rp.depthAttachment.texture = depthMS
        rp.depthAttachment.loadAction = .clear; rp.depthAttachment.storeAction = .dontCare
        rp.depthAttachment.clearDepth = 1
        let enc = cmd.makeRenderCommandEncoder(descriptor: rp)!
        enc.setVertexBuffer(buffer, offset: 0, index: 0)
        enc.setVertexBytes(&sc, length: MemoryLayout<SceneUniforms>.stride, index: 1)
        enc.setFragmentBytes(&sc, length: MemoryLayout<SceneUniforms>.stride, index: 1)
        for (g, draws) in picture.groups.enumerated() where !draws.isEmpty {
            if castShadows, g < 2 {
                enc.setRenderPipelineState(composite); enc.setDepthStencilState(depthOff)
                enc.setFragmentTexture(shadowTex[g].tight, index: 0)
                enc.setFragmentTexture(shadowTex[g].wide, index: 1)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            }
            enc.setRenderPipelineState(main); enc.setDepthStencilState(depthOn)
            for d in draws { issue(enc, d) }
        }
        enc.endEncoding()
        present(cmd)
        cmd.commit()
        if wait { cmd.waitUntilCompleted() }
    }

    // MARK: Pictures

    /// Renders to an image without a window. Used for saving sheets, the icon, and checks.
    func image(rect: CGRect, scale: CGFloat, shadowSide: Float, castShadows: Bool, background: CGImage? = nil,
               _ build: (Mesh) -> Picture) -> CGImage? {
        let w = Int(rect.width * scale), h = Int(rect.height * scale)
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: Renderer.format, width: w, height: h, mipmapped: false)
        d.usage = [.renderTarget]; d.storageMode = .shared
        guard let t = device.makeTexture(descriptor: d) else { return nil }
        render(rect: rect, to: t, shadowSide: shadowSide, castShadows: castShadows, wait: true, build)
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        t.getBytes(&bytes, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let info = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let provider = CGDataProvider(data: Data(bytes) as CFData),
              let img = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4, space: cs,
                                bitmapInfo: CGBitmapInfo(rawValue: info), provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        else { return nil }
        guard let background else { return img }
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: cs, bitmapInfo: info)!
        let r = CGRect(x: 0, y: 0, width: w, height: h)
        ctx.draw(background, in: r); ctx.draw(img, in: r)
        return ctx.makeImage()
    }
}
