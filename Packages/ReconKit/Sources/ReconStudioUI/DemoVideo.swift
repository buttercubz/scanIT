import AppKit
import AVFoundation
import CoreVideo
import Metal
import MetalPerformanceShaders
import RealityKit
import ReconEngine
import ScanCore

/// Vídeo de demostración: la pieza girando como en un plato, dibujada fuera de pantalla fotograma a fotograma. No graba la
/// ventana: sale igual de fluido y nítido aunque el Mac vaya justo o el visor sea pequeño.
struct DemoVideoOptions: Equatable, Sendable {
    enum Length: Int, CaseIterable, Sendable { case ten = 10, twenty = 20, thirty = 30 }
    enum Content: String, CaseIterable, Sendable { case turn, evolution }
    enum Backdrop: String, CaseIterable, Sendable { case dark, light }
    enum Shape: String, CaseIterable, Sendable {
        case landscape, portrait, square
        var title: String { switch self { case .landscape: "Horizontal"; case .portrait: "Vertical"; case .square: "Cuadrado" } }
        var size: (width: Int, height: Int) { switch self { case .landscape: (1920, 1080); case .portrait: (1080, 1920); case .square: (1080, 1080) } }
    }

    var length = Length.ten
    var content = Content.turn
    var shape = Shape.landscape
    /// Claro de partida: muchas piezas son oscuras y sobre negro se pierden.
    var backdrop = Backdrop.light
    var textured = true
    var caption = true
    var title = ""

    static let framesPerSecond = 60
    var frames: Int { length.rawValue * Self.framesPerSecond }
}

/// Cómo se mueve la pieza. Acaba justo donde empieza: el vídeo se puede poner en bucle sin que se note el corte.
struct DemoMotion: Sendable {
    let seconds: Double

    struct Pose: Equatable, Sendable { var yaw: Double, pitch: Double, zoom: Double }

    /// Una vuelta cada 10 s. Con más tiempo, además, la cámara sube a enseñar la parte de arriba, y en el de 30 s se acerca.
    func pose(at t: Double) -> Pose {
        let u = t / seconds
        func swell(_ center: Double, _ half: Double) -> Double { abs(u - center) < half ? pow(cos(.pi * (u - center) / (2 * half)), 2) : 0 }
        var p = Pose(yaw: 2 * .pi * t / 10, pitch: 0.24, zoom: 1)
        if seconds <= 10 { p.pitch += 0.08 * sin(2 * .pi * u) }
        else if seconds <= 20 { p.pitch += 0.62 * swell(0.5, 0.5) }
        else { p.pitch += 0.72 * swell(1.0 / 3, 1.0 / 3); p.zoom += 0.7 * swell(0.72, 0.24) }
        return p
    }

    var steepest: Double { seconds <= 10 ? 0.32 : seconds <= 20 ? 0.86 : 0.96 }

    /// Distancia (en radios) para que un cilindro de radio `r` y media altura `h` quepa entero en cualquier postura sin acercar.
    static func distance(r: Double, h: Double, pitches: ClosedRange<Double>, tanX: Double, tanY: Double) -> Double {
        var out = 0.0
        for k in 0...8 {
            let pitch = pitches.lowerBound + (pitches.upperBound - pitches.lowerBound) * Double(k) / 8, c = cos(pitch), s = sin(pitch)
            for i in 0..<36 { for y in [-h, h] {
                let a = Double(i) / 36 * 2 * .pi, x = r * cos(a), z = r * sin(a)
                let up = y * c - z * s, depth = y * s + z * c // hacia la cámara
                out = max(out, depth + abs(x) / tanX, depth + abs(up) / tanY)
            } }
        }
        return out
    }

    /// Qué momentos caben en `seconds` y cuándo entra cada uno: siempre el primero y el último, antes los cambios que los
    /// borradores, y el último se queda más rato.
    static func schedule(_ steps: [EvolutionStep], seconds: Double, each: Double = 1.2) -> [(step: EvolutionStep, start: Double)] {
        guard let last = steps.indices.last else { return [] }
        let room = max(2, Int(seconds / each) - 2)
        func sample(_ v: [Int], _ n: Int) -> [Int] { v.count <= n ? v : n <= 1 ? Array(v.suffix(n)) : (0..<n).map { v[$0 * (v.count - 1) / (n - 1)] } }
        var chosen = Set([0, last]), changes = steps.indices.filter { !steps[$0].isDraft && !chosen.contains($0) }
        changes = sample(changes, room - chosen.count)
        chosen.formUnion(changes)
        chosen.formUnion(sample(steps.indices.filter { !chosen.contains($0) }, room - chosen.count))
        let order = chosen.sorted(), weights = order.map { $0 == last ? 2.5 : $0 == 0 ? 1.5 : 1.0 }, total = weights.reduce(0, +)
        var t = 0.0
        return zip(order, weights).map { i, w in defer { t += w / total * seconds }; return (steps[i], t) }
    }
}

/// Lo que se graba: una o varias mallas (con su momento de entrada y su texto) y dónde está el eje.
@MainActor
struct DemoScene {
    struct Part {
        var entity: Entity
        var start: Double
        var title: String
        var subtitle: String
    }
    var parts: [Part]
    /// Centro de la pieza en su sistema, vertical, y radio y media altura alrededor de ella.
    var center: SIMD3<Float>
    var up: SIMD3<Float>
    var radius: Float
    var halfHeight: Float
    /// Giro con el que empieza: el lado largo casi de frente. El primer fotograma es la miniatura del vídeo.
    var heading: Float = 0

    init(parts: [Part], points: [SIMD3<Float>], up: SIMD3<Float>) {
        self.parts = parts
        self.up = simd_normalize(up)
        // Alrededor del centro de la caja, no de la base: con una pieza con voladizo, el giro queda centrado en la imagen.
        let q = simd_quatf(from: self.up, to: [0, 1, 0])
        var lo = SIMD3<Float>(repeating: .infinity), hi = -lo
        for p in points { let r = q.act(p); lo = simd_min(lo, r); hi = simd_max(hi, r) }
        let c = points.isEmpty ? .zero : (lo + hi) / 2
        center = q.inverse.act(c)
        halfHeight = max(1e-5, (hi.y - lo.y) / 2)
        var xx: Float = 0, xz: Float = 0, zz: Float = 0
        for p in points { let r = q.act(p) - c; xx += r.x * r.x; xz += r.x * r.z; zz += r.z * r.z }
        let spread = ((xx - zz) * (xx - zz) + 4 * xz * xz).squareRoot()
        if spread > 0.1 * (xx + zz) { heading = atan2(2 * xz, xx - zz) / 2 - 0.55 }
        radius = max(1e-5, points.reduce(0) { m, p in let r = q.act(p) - c; return max(m, simd_length(SIMD2(r.x, r.z))) })
    }
}

@MainActor
final class DemoRecorder {
    enum Failure: LocalizedError {
        case noGPU, encoder(String)
        var errorDescription: String? { switch self { case .noGPU: "este Mac no puede dibujar el vídeo"; case .encoder(let m): "no se pudo crear el vídeo: \(m)" } }
    }

    private let scene: DemoScene, options: DemoVideoOptions, motion: DemoMotion
    private let width: Int, height: Int
    private let renderer: RealityRenderer
    private let camera = PerspectiveCamera()
    private let table = Entity()
    private let distance: Double
    private let queue: any MTLCommandQueue
    private let large: any MTLTexture
    private let scaler: MPSImageBilinearScale
    private var captions: [CGImage?] = []
    private var shown = -1

    /// - Parameter scale: tamaño de la imagen respecto al del vídeo (la muestra de la ventana va más pequeña).
    init(scene: DemoScene, options: DemoVideoOptions, scale: Double = 1) async throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { throw Failure.noGPU }
        (self.scene, self.options, self.queue) = (scene, options, queue)
        width = Int(Double(options.shape.size.width) * scale / 2) * 2
        height = Int(Double(options.shape.size.height) * scale / 2) * 2
        motion = DemoMotion(seconds: Double(options.length.rawValue))
        renderer = try RealityRenderer()
        // El doble de tamaño y luego se reduce: aristas limpias, sin dientes que tiemblen al girar.
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb, width: 2 * width, height: 2 * height, mipmapped: false)
        d.usage = [.renderTarget, .shaderRead]
        d.storageMode = .private
        guard let large = device.makeTexture(descriptor: d) else { throw Failure.noGPU }
        self.large = large
        scaler = MPSImageBilinearScale(device: device)

        // Todo a escala 1 = lo mayor de la pieza: las luces y la cámara no dependen de su tamaño.
        let unit = max(scene.radius, scene.halfHeight), aspect = Double(width) / Double(height)
        let fov = 30.0, tanLong = tan(fov / 2 * .pi / 180), tanY = aspect >= 1 ? tanLong : tanLong * 1.35, tanX = tanY * aspect
        camera.camera.fieldOfViewInDegrees = Float(2 * atan(tanY) * 180 / .pi)
        camera.camera.near = 0.02
        camera.camera.far = 100
        distance = DemoMotion.distance(r: Double(scene.radius / unit), h: Double(scene.halfHeight / unit), pitches: 0.16...motion.steepest,
                                       tanX: tanX * 0.88, tanY: tanY * (options.caption ? 0.74 : 0.86))
        let root = Entity(), align = Entity()
        align.orientation = simd_quatf(from: scene.up, to: [0, 1, 0])
        align.scale = SIMD3(repeating: 1 / unit)
        for p in scene.parts {
            let holder = Entity(), copy = p.entity.clone(recursive: true)
            copy.position = -scene.center
            holder.addChild(copy)
            holder.isEnabled = false
            align.addChild(holder)
        }
        table.addChild(align)
        root.addChild(table)
        if let shadow = try? await Self.shadow(options.backdrop) {
            let r = scene.radius / unit
            shadow.scale = [r * 2.7, 1, r * 2.7]
            shadow.position = [0, -scene.halfHeight / unit - 0.004, 0]
            root.addChild(shadow)
        }
        for (intensity, from) in [(Float(2600), SIMD3<Float>(-1.4, 2.2, 2.4)), (1100, [2.4, 0.6, 1.6]), (1500, [0.4, 1.8, -2.4])] {
            let light = DirectionalLight()
            light.light.intensity = intensity
            light.look(at: .zero, from: from, relativeTo: nil)
            root.addChild(light)
        }
        root.addChild(camera)
        renderer.entities.append(root)
        renderer.activeCamera = camera
        renderer.cameraSettings.colorBackground = .color(options.backdrop == .dark ? CGColor(srgbRed: 0.09, green: 0.095, blue: 0.11, alpha: 1) : CGColor(srgbRed: 0.955, green: 0.955, blue: 0.965, alpha: 1))
        captions = options.caption ? scene.parts.map { Self.caption($0.title, $0.subtitle, width: width, height: height, dark: options.backdrop == .dark) } : scene.parts.map { _ in nil }
    }

    // MARK: Dibujar

    private func index(at t: Double) -> Int { max(0, (scene.parts.lastIndex { $0.start <= t + 1e-6 }) ?? 0) }

    /// Al acercarse, la pieza ocupa toda la imagen: el texto se aparta.
    private func captionOpacity(at t: Double) -> Double { max(0, 1 - (motion.pose(at: t).zoom - 1) / 0.15) }

    private func pose(at t: Double) {
        let p = motion.pose(at: t), i = index(at: t)
        if i != shown {
            for (k, holder) in (table.children.first?.children ?? Entity().children).enumerated() { holder.isEnabled = k == i }
            shown = i
        }
        table.orientation = simd_quatf(angle: scene.heading + Float(p.yaw), axis: [0, 1, 0])
        let r = distance / p.zoom, eye = SIMD3<Float>(0, Float(r * sin(p.pitch)), Float(r * cos(p.pitch)))
        // Con texto debajo, la pieza un poco más arriba.
        let drop: Float = options.caption ? -0.075 * Float(r) * tan(camera.camera.fieldOfViewInDegrees * .pi / 360) * 2 * Float(captionOpacity(at: t)) : 0
        let screenUp = SIMD3<Float>(0, Float(cos(p.pitch)), -Float(sin(p.pitch)))
        camera.look(at: screenUp * drop, from: eye + screenUp * drop, upVector: [0, 1, 0], relativeTo: nil)
    }

    private func render(at t: Double, delta: Double, to small: any MTLTexture) async throws {
        pose(at: t)
        let output = try RealityRenderer.CameraOutput(.singleProjection(colorTexture: large))
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, any Error>) in
            do { try renderer.updateAndRender(deltaTime: delta, cameraOutput: output, onComplete: { _ in done.resume() }) } catch { done.resume(throwing: error) }
        }
        guard let commands = queue.makeCommandBuffer() else { throw Failure.noGPU }
        scaler.encode(commandBuffer: commands, sourceTexture: large, destinationTexture: small)
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            commands.addCompletedHandler { _ in done.resume() }
            commands.commit()
        }
    }

    private func texture(_ buffer: CVPixelBuffer) throws -> any MTLTexture {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb, width: width, height: height, mipmapped: false)
        d.usage = [.shaderRead, .shaderWrite, .renderTarget]
        d.storageMode = .shared
        guard let surface = CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue(), let t = queue.device.makeTexture(descriptor: d, iosurface: surface, plane: 0) else { throw Failure.noGPU }
        return t
    }

    private func writeCaption(at t: Double, on buffer: CVPixelBuffer) {
        let opacity = captionOpacity(at: t)
        guard let image = captions[index(at: t)], opacity > 0 else { return }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height, bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return }
        context.setAlpha(opacity)
        context.draw(image, in: CGRect(x: (width - image.width) / 2, y: height * 5 / 100, width: image.width, height: image.height))
    }

    private static func buffer(_ width: Int, _ height: Int) throws -> CVPixelBuffer {
        var out: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, Self.attributes(width, height) as CFDictionary, &out)
        guard let out else { throw Failure.noGPU }
        return out
    }
    private static func attributes(_ width: Int, _ height: Int) -> [String: Any] {
        [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
         kCVPixelBufferMetalCompatibilityKey as String: true, kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()]
    }

    /// Un fotograma suelto.
    func still(at t: Double) async throws -> CGImage {
        let b = try Self.buffer(width, height), target = try texture(b)
        // Las texturas llegan a la GPU un par de fotogramas después de crear la escena.
        for _ in 0..<3 { try await render(at: t, delta: 0, to: target) }
        writeCaption(at: t, on: b)
        CVPixelBufferLockBaseAddress(b, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(b, .readOnly) }
        guard let context = CGContext(data: CVPixelBufferGetBaseAddress(b), width: width, height: height, bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(b),
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
              let image = context.makeImage() else { throw Failure.noGPU }
        return image
    }

    /// Graba el vídeo entero en `url` (MP4, H.264: se abre en cualquier sitio). Si se cancela, no deja nada.
    func record(to url: URL, progress: (Double) -> Void) async throws {
        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2, AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2, AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2],
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 4 * width * height, AVVideoExpectedSourceFrameRateKey: DemoVideoOptions.framesPerSecond, AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel],
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: Self.attributes(width, height))
        guard writer.canAdd(input) else { throw Failure.encoder("formato no admitido") }
        writer.add(input)
        guard writer.startWriting() else { throw Failure.encoder(writer.error?.localizedDescription ?? "?") }
        writer.startSession(atSourceTime: .zero)
        do {
            let fps = DemoVideoOptions.framesPerSecond, warm = try Self.buffer(width, height)
            for _ in 0..<3 { try await render(at: 0, delta: 0, to: texture(warm)) }
            for f in 0..<options.frames {
                try Task.checkCancellation()
                while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(2)) }
                var next: CVPixelBuffer?
                if let pool = adaptor.pixelBufferPool { CVPixelBufferPoolCreatePixelBuffer(nil, pool, &next) }
                guard let next else { throw Failure.encoder(writer.error?.localizedDescription ?? "sin memoria") }
                let t = Double(f) / Double(fps)
                try await render(at: t, delta: 1 / Double(fps), to: texture(next))
                writeCaption(at: t, on: next)
                guard adaptor.append(next, withPresentationTime: CMTime(value: CMTimeValue(f), timescale: CMTimeScale(fps))) else { throw Failure.encoder(writer.error?.localizedDescription ?? "?") }
                if f % 6 == 0 { progress(Double(f) / Double(options.frames)) }
            }
            input.markAsFinished()
            writer.endSession(atSourceTime: CMTime(value: CMTimeValue(options.frames), timescale: CMTimeScale(fps)))
            await writer.finishWriting()
            guard writer.status == .completed else { throw Failure.encoder(writer.error?.localizedDescription ?? "?") }
            progress(1)
        } catch {
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    // MARK: Adornos

    /// Sombra suave en el suelo: sin ella la pieza flota.
    private static func shadow(_ backdrop: DemoVideoOptions.Backdrop) async throws -> ModelEntity {
        let n = 256, dark: CGFloat = backdrop == .dark ? 0.55 : 0.32
        guard let context = CGContext(data: nil, width: n, height: n, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB)!, colors: [0, 0.35, 0.7, 1].map { u in CGColor(srgbRed: 0, green: 0, blue: 0, alpha: dark * pow(1 - u, 1.7)) } as CFArray,
                                        locations: [0, 0.35, 0.7, 1]) else { throw Failure.noGPU }
        let c = CGPoint(x: n / 2, y: n / 2)
        context.drawRadialGradient(gradient, startCenter: c, startRadius: 0, endCenter: c, endRadius: CGFloat(n / 2), options: [])
        guard let image = context.makeImage() else { throw Failure.noGPU }
        var m = UnlitMaterial()
        m.color = .init(tint: .white, texture: .init(try await TextureResource(image: image, options: .init(semantic: .color))))
        m.blending = .transparent(opacity: .init(floatLiteral: 1))
        return ModelEntity(mesh: .generatePlane(width: 1, depth: 1), materials: [m])
    }

    /// Texto al pie, dibujado una vez.
    static func caption(_ title: String, _ subtitle: String, width: Int, height: Int, dark: Bool) -> CGImage? {
        guard !title.isEmpty || !subtitle.isEmpty else { return nil }
        let base = CGFloat(min(width, height)), center = NSMutableParagraphStyle()
        center.alignment = .center
        center.lineBreakMode = .byTruncatingTail
        let ink: NSColor = dark ? .white : .black
        let lines = [(title, NSFont.systemFont(ofSize: base * 0.038, weight: .semibold), ink.withAlphaComponent(0.95)), (subtitle, NSFont.monospacedDigitSystemFont(ofSize: base * 0.026, weight: .regular), ink.withAlphaComponent(0.6))]
            .filter { !$0.0.isEmpty }.map { NSAttributedString(string: $0.0, attributes: [.font: $0.1, .foregroundColor: $0.2, .paragraphStyle: center]) }
        let heights = lines.map { ceil($0.size().height) }, gap = base * 0.008
        let w = Int(CGFloat(width) * 0.88), h = Int(heights.reduce(0, +) + gap * CGFloat(lines.count - 1))
        guard let context = CGContext(data: nil, width: w, height: max(1, h), bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        var y = CGFloat(h)
        for (line, lh) in zip(lines, heights) { y -= lh; line.draw(with: NSRect(x: 0, y: y, width: CGFloat(w), height: lh), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine]); y -= gap }
        NSGraphicsContext.restoreGraphicsState()
        return context.makeImage()
    }
}

/// Prepara las mallas de un escaneo para el vídeo (tarda unos segundos; se guardan para probar opciones sin esperar).
@MainActor
final class DemoLoader {
    let item: StudioModel.SessionItem
    let steps: [EvolutionStep]
    private var shape: ModelEntity?, textured: ModelEntity?
    private var points: [SIMD3<Float>] = []
    private var up: SIMD3<Float> = [0, 1, 0]
    private var moments: [String: (entity: ModelEntity, points: [SIMD3<Float>])] = [:]

    init(item: StudioModel.SessionItem, steps: [EvolutionStep]) { (self.item, self.steps) = (item, steps) }

    /// El texto de debajo si el usuario no pone otro.
    var defaultTitle: String {
        if let id = item.manifest.printPrep?.exactModel, let name = ExactModel.load(item.folder, id: id)?.model?.name, !name.isEmpty { return name }
        return item.manifest.name
    }
    var measures: String {
        item.autoReport?.stl.map { String(format: "%.1f × %.1f × %.1f mm", $0.sizeMillimeters[0], $0.sizeMillimeters[1], $0.sizeMillimeters[2]) } ?? ""
    }

    private func loadPiece() async throws {
        guard shape == nil else { return }
        let folder = item.folder
        if let views = await Task.detached(priority: .userInitiated, operation: { ViewerLayers.printedViews(folder: folder) }).value {
            let isolated = try await MeshEntityBuilder.isolated(views.mesh)
            if let obj = views.textured {
                let b = views.mesh.bounds
                let model = LoadedModel(obj: obj, rays: RayMesh(mesh: TriangleMesh(positions: [], indices: [])), center: (b.min + b.max) / 2, radius: simd_length(b.max - b.min) / 2)
                let built = try await MeshEntityBuilder.entities(for: model).textured
                built.addChild(try await MeshEntityBuilder.isolated(views.underlay))
                textured = built
            }
            (shape, points, up) = (isolated, views.mesh.positions, views.guides.orbit.up)
        } else {
            // Sin recorte: la reconstrucción tal como salió.
            guard let url = ReconOutputs.objURL(for: folder) else { throw ReconError.missingModel }
            let model = try await MeshEntityBuilder.load(url), built = try await MeshEntityBuilder.entities(for: model)
            (shape, textured, points) = (try await MeshEntityBuilder.shaded(built.render), built.textured, model.obj.mesh.positions)
            up = OrbitFrame(manifest: item.manifest, mesh: model.obj.mesh).up
        }
    }

    func scene(_ o: DemoVideoOptions) async throws -> DemoScene {
        try await loadPiece()
        let title = o.title.isEmpty ? defaultTitle : o.title
        if o.content == .evolution, steps.count > 1 {
            let plan = DemoMotion.schedule(steps, seconds: Double(o.length.rawValue)), folder = item.folder
            var parts: [DemoScene.Part] = [], all: [SIMD3<Float>] = []
            for (step, start) in plan {
                try Task.checkCancellation()
                if moments[step.id] == nil {
                    guard let mesh = await Task.detached(priority: .userInitiated, operation: { ViewerLayers.previewMesh(folder: folder, id: step.id, shelf: .history) }).value else { continue }
                    moments[step.id] = (try await MeshEntityBuilder.isolated(mesh), mesh.positions)
                }
                guard let m = moments[step.id] else { continue }
                parts.append(.init(entity: m.entity, start: start, title: step.title, subtitle: EvolutionBar.demoDetail(steps, step)))
                all += m.points
            }
            if parts.count > 1 { return DemoScene(parts: parts, points: all, up: up) }
        }
        guard let entity = (o.textured ? textured : nil) ?? shape else { throw ReconError.missingModel }
        return DemoScene(parts: [.init(entity: entity, start: 0, title: title, subtitle: measures)], points: points, up: up)
    }
}
