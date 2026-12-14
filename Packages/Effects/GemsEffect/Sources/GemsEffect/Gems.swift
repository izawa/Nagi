import CoreGraphics
import Foundation
import Metal
import NagiKit

/// A string from this package's catalog (Resources/Localizable.xcstrings).
func localized(_ key: String.LocalizationValue) -> LocalizedStringResource {
    LocalizedStringResource(key, bundle: .atURL(Bundle.module.bundleURL))
}

/// Gems on the windows left still (M5-PLAN): small clusters of clear crystals, mostly quartz with
/// some pale aquamarine and topaz, grow on the top edge of a window that keeps its place. Each
/// crystal is a hexagonal prism seen side-on; each face shifts the screen behind it by its own
/// amount, so lines and letters break at the ridges, and one face may catch the sun.
/// One instanced quad per crystal; what windows in front cover is left out.
public final class Gems: Effect {
    public static let descriptor = EffectDescriptor(
        id: "gems",
        displayName: localized("宝石"),
        summary: localized("動かしていないウィンドウの縁に育つ水晶"),
        layer: .surface,
        capabilities: [.windows, .backdrop],
        parameters: [
            ParameterSpec(key: "amount", label: localized("生える量"), kind: .slider(range: Placement.amounts, defaultValue: 1),
                          user: .slider(Placement.amounts)),
            ParameterSpec(key: "speed", label: localized("育つ速さ"), kind: .slider(range: 0.25...4, defaultValue: 1),
                          user: .steps([.init(label: localized("ゆっくり"), value: 0.5), .init(label: localized("ふつう"), value: 1),
                                        .init(label: localized("速い"), value: 2)])),
            // Tuned in the gallery (W1); not translated (DECISIONS D24).
            ParameterSpec(key: "height", label: "高さ", kind: .slider(range: 0.5...1.6, defaultValue: 1)),
            ParameterSpec(key: "refraction", label: "屈折の強さ", kind: .slider(range: 0...1, defaultValue: 0.35)),
            ParameterSpec(key: "ridge", label: "線の濃さ", kind: .slider(range: 0...1, defaultValue: 0.7)),
            ParameterSpec(key: "highlight", label: "照りの強さ", kind: .slider(range: 0...2, defaultValue: 1)),
            ParameterSpec(key: "dispersion", label: "分散", kind: .slider(range: 0...1, defaultValue: 0)),
            ParameterSpec(key: "glow", label: "グロー", kind: .slider(range: 0...2, defaultValue: 1)),
            // The deep light's strongest mix at the centre of its images, and how much the body
            // around it darkens on a light screen: both full, the author's choice at W3 (0.6 was
            // too faint; without the darkening quartz on white shows no light).
            ParameterSpec(key: "deepLight", label: "奥の光", kind: .slider(range: 0...1, defaultValue: 1)),
            ParameterSpec(key: "behindBlur", label: "奥の宝石のぼかし", kind: .slider(range: 0...12, defaultValue: 2)),
            ParameterSpec(key: "deepen", label: "光のまわりを濃く", kind: .slider(range: 0...1, defaultValue: 1)),
        ])

    /// Points around a crystal's quad for its glow, soft contact shadow and smooth edges.
    static let margin = Placement.halo
    /// Windows in front a crystal is tested against (a cluster meeting more is left out).
    static let frontCapacity = Placement.maxFronts

    /// One crystal for the shader, in the display's pixels.
    struct Instance {
        /// Root (x, y), axis pointing to the tip (x, y), all in pixels.
        var axis: SIMD4<Float>
        /// Length, width, spin (0 … 1), the number of front rectangles that follow.
        var shape: SIMD4<Float>
        /// The stone's body colour (linear), and how far the crystal has grown (0 … 1).
        var tint: SIMD4<Float>
        /// The cluster's deep light (x, y), how far behind the screen it is, all in pixels.
        var light: SIMD4<Float>
        var fronts: (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>,
                     SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>,
                     SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>,
                     SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>)
    }

    struct Uniforms {
        /// Output size in pixels, pixels per point, 1 for the dark appearance.
        var target: SIMD4<Float>
        /// Toward the sun on the screen (x right, y down, z out of the screen), and its strength.
        var light: SIMD4<Float>
        /// Refraction, ridge, highlight, dispersion.
        var look: SIMD4<Float>
        /// The glow's strength, the quad's margin in pixels (the glow is gone before it), and the
        /// presence the glint follows (the core fades the whole output by it as well).
        var glow: SIMD4<Float>
        /// The glint's colour (white in the sun, silver-blue in the moon).
        var glintColour: SIMD4<Float>
        /// The deep light's strength now, how much the body around it darkens on a light screen,
        /// and how far (points) the stones seen through this one are blurred.
        var deep: SIMD4<Float>
    }

    /// A full moon high in a dark sky glints this much of the sun (M5-PLAN 3; komorebi's 0.15, D27).
    static let moonGlint = 0.15
    static let moonColour = SIMD3<Float>(0.80, 0.87, 1.0)

    /// The body colours (linear): clear quartz, pale green-blue aquamarine, pale clear blue topaz,
    /// pale pink morganite, pale green prasiolite.
    static func tint(_ stone: Stone) -> SIMD3<Float> {
        switch stone {
        case .quartz: SIMD3(0.97, 0.98, 1.0)
        case .aquamarine: SIMD3(0.78, 0.93, 0.94)
        case .topaz: SIMD3(0.80, 0.89, 1.0)
        case .morganite: SIMD3(0.98, 0.84, 0.88)
        case .prasiolite: SIMD3(0.86, 0.96, 0.84)
        }
    }

    /// Toward the light in screen terms (screen up is north, as for komorebi), and how strongly it
    /// glints: the sun from 10° (none below 5°), else the moon (SkyLight); a cloud takes away the
    /// direct light it hides (DECISIONS D20: the stone itself stays as it is).
    static func light(_ environment: SharedEnvironment) -> SIMD4<Float> {
        guard let light = SkyLight(environment, moonlight: true) else { return SIMD4(0, 0, 1, 0) }
        let altitude = light.position.altitude, azimuth = light.position.azimuth
        let strength = light.weight * (light.isMoon ? moonGlint : 1) * (1 - min(max(environment.sunOcclusion, 0), 1))
        let flat = cos(altitude)
        return SIMD4(Float(sin(azimuth) * flat), Float(-cos(azimuth) * flat), Float(sin(altitude)), Float(strength))
    }

    /// The deep light comes in over 30 … 90 seconds of nagi and then holds (M5-PLAN 5).
    static func deepening(depth: Double) -> Double {
        let t = depth.isFinite ? min(max((depth - 30) / 60, 0), 1) : 0
        return t * t * (3 - 2 * t)
    }

    static func bounded(_ value: Double, _ range: ClosedRange<Double>, default fallback: Double) -> Double {
        value.isFinite ? min(max(value, range.lowerBound), range.upperBound) : fallback
    }

    private let pipeline: any MTLRenderPipelineState
    /// Copies the layers drawn so far, box by box, into the next layer texture or onto the output.
    private let copyPipeline: any MTLRenderPipelineState
    private let device: any MTLDevice
    private let pixelFormat: MTLPixelFormat
    /// No crystals: what the first layer reads as the crystals behind it.
    private let nothing: any MTLTexture
    /// Up to two textures per display that take turns holding the crystals drawn so far.
    private var layerTextures: [UInt32: [any MTLTexture]] = [:]
    /// At most this many layers; a crystal that would need more shares the last one.
    static let maxLayers = 8

    public init(context: EffectContext) throws {
        device = context.device
        let library = try context.device.makeDefaultLibrary(bundle: Bundle.module)
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "gemVertex")
        descriptor.fragmentFunction = library.makeFunction(name: "gemFragment")
        descriptor.colorAttachments[0].pixelFormat = context.pixelFormat
        descriptor.colorAttachments[0].usePremultipliedSourceOver()
        pipeline = try context.device.makeRenderPipelineState(descriptor: descriptor)
        pixelFormat = context.pixelFormat
        let copy = MTLRenderPipelineDescriptor()
        copy.vertexFunction = library.makeFunction(name: "boxVertex")
        copy.fragmentFunction = library.makeFunction(name: "copyFragment")
        copy.colorAttachments[0].pixelFormat = context.pixelFormat
        copyPipeline = try context.device.makeRenderPipelineState(descriptor: copy)
        let empty = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: context.pixelFormat, width: 1, height: 1, mipmapped: false)
        empty.usage = .shaderRead
        guard let nothing = context.device.makeTexture(descriptor: empty) else { throw GemsError("no empty texture") }
        // Zero is transparent black in every colour format (16 bytes cover the widest pixel).
        var clear = [UInt8](repeating: 0, count: 16)
        nothing.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &clear, bytesPerRow: 16)
        self.nothing = nothing
    }

    /// Each crystal's layer, in drawing order: one above the highest earlier crystal whose
    /// drawing (`drawn`: the stone with its glow and shadow) it reads from (`reads`: where it bends
    /// and blurs what is behind it) or draws over, so it can bend every crystal behind it and the
    /// drawing order of overlapping glows stays. Boxes are (min x, min y, max x, max y). Past
    /// `maxLayers` crystals share the last layer and do not bend one another there.
    static func layers(drawn: [SIMD4<Float>], reads: [SIMD4<Float>]) -> [Int] {
        func overlap(_ a: SIMD4<Float>, _ b: SIMD4<Float>) -> Bool { a.x < b.z && b.x < a.z && a.y < b.w && b.y < a.w }
        var layers: [Int] = []
        for i in drawn.indices {
            var layer = 0
            for j in 0..<i {
                if overlap(reads[i], drawn[j]) || overlap(drawn[i], drawn[j]) {
                    layer = max(layer, layers[j] + 1)
                } else if overlap(reads[j], drawn[i]) {
                    // The one behind reads where this one draws: not in a layer below it.
                    layer = max(layer, layers[j])
                }
            }
            layers.append(min(layer, maxLayers - 1))
        }
        return layers
    }

    /// One of a display's two layer textures, made when first needed (two layers need only one).
    private func layerTexture(display: UInt32, index: Int, size: SIMD2<Int>) -> (any MTLTexture)? {
        // Drop textures of another size first, so they do not stand in the way of the new ones.
        var textures = (layerTextures[display] ?? []).filter { $0.width == size.x && $0.height == size.y }
        layerTextures[display] = textures
        while textures.count <= index {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: pixelFormat, width: size.x, height: size.y,
                                                                      mipmapped: false)
            descriptor.usage = [.renderTarget, .shaderRead]
            descriptor.storageMode = .private
            guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
            textures.append(texture)
        }
        layerTextures[display] = textures
        return textures[index]
    }

    /// The clusters for the last window snapshot, speed and height: placement is redone only when
    /// those change (the window list comes about five times a second), not per display and frame.
    private var placed: (snapshot: WindowSnapshot, speed: Double, height: Double, amount: Double, clusters: [Cluster])?

    func clusters(_ snapshot: WindowSnapshot, speed: Double, height: Double, amount: Double) -> [Cluster] {
        if let placed, placed.snapshot == snapshot, placed.speed == speed, placed.height == height, placed.amount == amount {
            return placed.clusters
        }
        let clusters = Placement.clusters(snapshot, speed: speed, heightScale: height, amount: amount)
        placed = (snapshot, speed, height, amount, clusters)
        return clusters
    }

    public func update(_ frame: FrameState) {}

    public func render(_ frame: FrameState, view: DisplayView, encoder: any EffectEncoder) throws {
        // Without the screen behind (no capture yet, or no permission) there is nothing to bend.
        guard let backdrop = view.backdrop, let snapshot = frame.windows else { return }
        let origin = view.frameInDesktop.origin, scale = view.scale
        func pixels(_ p: CGPoint) -> SIMD2<Float> {
            SIMD2(Float((p.x - origin.x) * scale), Float((p.y - origin.y) * scale))
        }
        func pixels(_ rect: CGRect) -> SIMD4<Float> {
            SIMD4(Float(rect.minX - origin.x), Float(rect.minY - origin.y),
                  Float(rect.maxX - origin.x), Float(rect.maxY - origin.y)) * Float(scale)
        }
        let speed = Self.bounded(frame.number("speed", default: 1), 0.25...4, default: 1)
        let height = Self.bounded(frame.number("height", default: 1), 0.5...1.6, default: 1)
        let amount = Self.bounded(frame.number("amount", default: 1), Placement.amounts, default: 1)
        // Back to front: the windows behind first.
        let clusters = clusters(snapshot, speed: speed, height: height, amount: amount).reversed()
            .filter { $0.bounds.insetBy(dx: -Self.margin, dy: -Self.margin).intersects(view.frameInDesktop) }
        var instances: [Instance] = []
        for cluster in clusters {
            var fronts = [SIMD4<Float>](repeating: .zero, count: Self.frontCapacity)
            for (slot, rect) in cluster.fronts.prefix(Self.frontCapacity).enumerated() { fronts[slot] = pixels(rect) }
            // The larger crystals behind, the small ones at the base in front.
            for crystal in cluster.crystals.sorted(by: { $0.fullLength > $1.fullLength }) {
                let axis = SIMD2(Float(sin(crystal.angle)), Float(-cos(crystal.angle)))
                instances.append(Instance(
                    axis: SIMD4(lowHalf: pixels(crystal.root), highHalf: axis),
                    shape: SIMD4(Float(crystal.length * scale), Float(crystal.width * scale * crystal.length / crystal.fullLength),
                                 Float(crystal.spin), Float(min(cluster.fronts.count, Self.frontCapacity))),
                    tint: SIMD4(Self.tint(crystal.stone), Float(crystal.length / crystal.fullLength)),
                    light: SIMD4(lowHalf: pixels(cluster.light), highHalf: SIMD2(Float(cluster.lightDepth * scale), 0)),
                    fronts: (fronts[0], fronts[1], fronts[2], fronts[3], fronts[4], fronts[5], fronts[6], fronts[7],
                             fronts[8], fronts[9], fronts[10], fronts[11], fronts[12], fronts[13], fronts[14], fronts[15])))
            }
        }
        guard !instances.isEmpty else { return }
        let refraction = Self.bounded(frame.number("refraction", default: 0.35), 0...1, default: 0.35)
        let dispersion = Self.bounded(frame.number("dispersion", default: 0), 0...1, default: 0)
        let blur = Self.bounded(frame.number("behindBlur", default: 2), 0...12, default: 2)
        var margin = Float(Self.margin * scale)
        // What each crystal draws (the stone, its glow and shadow) and where it reads what is
        // behind it (bent by up to its refraction, and blurred), in pixels.
        let drawn = instances.map { Self.box($0, grow: margin) }
        let reads = instances.map {
            Self.box($0, grow: Float(refraction * (1 + 0.06 * dispersion)) * $0.shape.y + Float(blur * scale) + 1)
        }
        let layerOf = Self.layers(drawn: drawn, reads: reads)
        let order = instances.indices.sorted { (layerOf[$0], $0) < (layerOf[$1], $1) }
        instances = order.map { instances[$0] }
        var counts = [Int](repeating: 0, count: (layerOf.max() ?? 0) + 1)
        for layer in layerOf { counts[layer] += 1 }
        guard let buffer = device.makeBuffer(bytes: &instances, length: MemoryLayout<Instance>.stride * instances.count,
                                             options: .storageModeShared) else { return }
        let isMoon = SkyLight(frame.environment, moonlight: true)?.isMoon ?? false
        // Increase Contrast or Reduce Transparency: the glint, deep light and glow weaker; the
        // stone stays whole (half a refracting stone would show the text twice). Reduce Motion:
        // the glint swings less as the sun goes in and out.
        let weaker = frame.accessibility.reduceStrength ? 0.6 : 1
        let presence = min(max(frame.presence, 0), 1)
        var light = Self.light(frame.environment)
        light.w *= Float(weaker * (frame.accessibility.reduceMotion ? 0.25 : 1)
                         * Self.bounded(frame.number("highlight", default: 1), 0...2, default: 1))
        var uniforms = Uniforms(
            target: SIMD4(Float(encoder.outputSize.x), Float(encoder.outputSize.y), Float(scale),
                          frame.appearance == .dark ? 1 : 0),
            light: light,
            look: SIMD4(Float(refraction), Float(Self.bounded(frame.number("ridge", default: 0.7), 0...1, default: 0.7)),
                        1, Float(dispersion)),
            glow: SIMD4(Float(Self.bounded(frame.number("glow", default: 1), 0...2, default: 1) * weaker),
                        Float(Self.margin * scale), Float(presence), 0),
            glintColour: SIMD4(isMoon ? Self.moonColour : SIMD3(1, 1, 1), 0),
            deep: SIMD4(Float(Self.bounded(frame.number("deepLight", default: 1), 0...1, default: 1)
                              * Self.deepening(depth: frame.depth) * presence * weaker),
                        Float(Self.bounded(frame.number("deepen", default: 1), 0...1, default: 1)), Float(blur), 0))

        /// Draws one layer over `below`, the layers before it (none for the first).
        func draw(layer: Int, below: (any MTLTexture)?, in pass: any MTLRenderCommandEncoder) {
            let first = counts.prefix(layer).reduce(0, +)
            var hasBelow: Float = below == nil ? 0 : 1
            pass.setRenderPipelineState(pipeline)
            pass.setVertexBuffer(buffer, offset: 0, index: 0)
            pass.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
            pass.setVertexBytes(&margin, length: MemoryLayout<Float>.size, index: 2)
            pass.setFragmentBuffer(buffer, offset: 0, index: 0)
            pass.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
            pass.setFragmentTexture(backdrop, index: 0)
            pass.setFragmentTexture(below ?? nothing, index: 1)
            pass.setFragmentBytes(&hasBelow, length: MemoryLayout<Float>.size, index: 2)
            pass.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4,
                                instanceCount: counts[layer], baseInstance: first)
        }
        // One layer (no crystal over another): straight onto the output, as before.
        guard counts.count > 1 else {
            encoder.renderToOutput { draw(layer: 0, below: nil, in: $0) }
            return
        }
        // More: each layer but the last into a layer texture that holds every layer so far; the
        // last onto the output over them. Between layer textures, only the boxes the crystals
        // drawn so far draw in are copied (overlapping boxes copy the same values again).
        let size = encoder.outputSize
        var boxes = order.map { drawn[$0] }
        guard let boxBuffer = device.makeBuffer(bytes: &boxes, length: MemoryLayout<SIMD4<Float>>.stride * boxes.count,
                                                options: .storageModeShared) else { return }
        var target = SIMD2<Float>(Float(size.x), Float(size.y))
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        pass.colorAttachments[0].storeAction = .store
        guard let firstTexture = layerTexture(display: view.id, index: 0, size: size) else { return }
        pass.colorAttachments[0].texture = firstTexture
        encoder.render(to: pass) { draw(layer: 0, below: nil, in: $0) }
        var source = firstTexture
        for layer in 1..<(counts.count - 1) {
            guard let next = layerTexture(display: view.id, index: layer % 2, size: size) else { return }
            pass.colorAttachments[0].texture = next
            let copied = counts.prefix(layer).reduce(0, +)
            encoder.render(to: pass) { [source] in
                $0.setRenderPipelineState(copyPipeline)
                $0.setVertexBuffer(boxBuffer, offset: 0, index: 0)
                $0.setVertexBytes(&target, length: MemoryLayout<SIMD2<Float>>.stride, index: 1)
                $0.setFragmentTexture(source, index: 0)
                $0.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: copied)
                draw(layer: layer, below: source, in: $0)
            }
            source = next
        }
        // Onto the output, still clear here, box by box as between the layer textures; the last
        // layer over them.
        let last = counts.count - 1, copied = counts.prefix(last).reduce(0, +)
        encoder.renderToOutput { [source] in
            $0.setRenderPipelineState(copyPipeline)
            $0.setVertexBuffer(boxBuffer, offset: 0, index: 0)
            $0.setVertexBytes(&target, length: MemoryLayout<SIMD2<Float>>.stride, index: 1)
            $0.setFragmentTexture(source, index: 0)
            $0.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: copied)
            draw(layer: last, below: source, in: $0)
        }
    }

    /// A crystal's bounding box (min x, min y, max x, max y) in pixels, grown on every side.
    static func box(_ c: Instance, grow: Float) -> SIMD4<Float> {
        let root = SIMD2(c.axis.x, c.axis.y), axis = SIMD2(c.axis.z, c.axis.w)
        let across = SIMD2(-axis.y, axis.x) * c.shape.y * 0.5, tip = root + axis * c.shape.x
        let lo = pointwiseMin(pointwiseMin(root + across, root - across), pointwiseMin(tip + across, tip - across))
        let hi = pointwiseMax(pointwiseMax(root + across, root - across), pointwiseMax(tip + across, tip - across))
        return SIMD4(lowHalf: lo - grow, highHalf: hi + grow)
    }

    public func releaseResources() {
        placed = nil
        layerTextures.removeAll()
    }
}

struct GemsError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}
