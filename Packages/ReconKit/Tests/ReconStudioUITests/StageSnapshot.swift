import AppKit
import Metal
import RealityKit
import ReconEngine
import ScanCore
import Testing
@testable import ReconStudioUI

/// Las mallas que enseña el visor, dibujadas con RealityKit fuera de pantalla (`SNAPSHOT_SESSIONS`, `SNAPSHOT_OUT`).
@MainActor
@Suite("Visor de la IA")
struct StageSnapshot {
    @Test("Aristas vivas separadas y curvas suaves")
    func creasedNormals() throws {
        let box = try ShapeModel.parse(Data(#"{"parts":[{"shape":"box","center":[0,0,5],"size":[20,10,10]}]}"#.utf8)).printMesh(finest: 1)
        let flat = MeshEntityBuilder.creased(box)
        // En una caja, cada cara con su normal exacta: ninguna sombra que doble las esquinas.
        #expect(flat.normals.allSatisfy { n in [abs(n.x), abs(n.y), abs(n.z)].max()! > 0.999 })
        #expect(flat.indices.count == box.indices.count && flat.positions.count > box.positions.count)
        let round = try ShapeModel.parse(Data(#"{"parts":[{"shape":"sphere","center":[0,0,0],"r":10}]}"#.utf8)).printMesh(finest: 1)
        let smooth = MeshEntityBuilder.creased(round)
        #expect(zip(smooth.positions, smooth.normals).allSatisfy { simd_dot(simd_normalize($0), $1) > 0.97 })
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["SNAPSHOT_SESSIONS"] != nil), .timeLimit(.minutes(1)))
    func render() async throws {
        let env = ProcessInfo.processInfo.environment, out = try #require(env["SNAPSHOT_OUT"])
        let model = StudioModel(sessionsRoot: URL(fileURLWithPath: try #require(env["SNAPSHOT_SESSIONS"])))
        let item = try #require(model.sessions.first), device = try #require(MTLCreateSystemDefaultDevice()), side = 900
        for (id, shelf) in [("E0", ExactModel.Shelf.history), ("E3", .history)] {
            let start = Date(), mesh = try #require(ViewerLayers.previewMesh(folder: item.folder, id: id, shelf: shelf))
            let built = Date(), entity = try await MeshEntityBuilder.isolated(mesh)
            print("SNAP", id, mesh.triangleCount, String(format: "malla %.2f s, entidad %.2f s", built.timeIntervalSince(start), Date().timeIntervalSince(built)))
            let renderer = try RealityRenderer(), b = mesh.bounds, c = (b.min + b.max) / 2, r = simd_length(b.max - b.min) / 2
            let root = Entity(), up: SIMD3<Float> = OrbitFrame(manifest: item.manifest, mesh: mesh).up
            entity.position = -c
            root.addChild(entity)
            let helper: SIMD3<Float> = abs(up.x) < 0.9 ? [1, 0, 0] : [0, 1, 0]
            let camera = PerspectiveCamera(), side1: SIMD3<Float> = simd_normalize(simd_cross(up, helper)), side2: SIMD3<Float> = simd_cross(up, side1)
            var eye: SIMD3<Float> = side1 * 1.6 + side2 * 1.7
            eye += up * 0.8
            camera.look(at: .zero, from: eye * r, upVector: up, relativeTo: nil)
            root.addChild(camera)
            let key: SIMD3<Float> = (side1 + up) * 2, soft: SIMD3<Float> = side2 * 2 - side1
            for (intensity, from) in zip([Float(3000), Float(1500)], [key, soft]) {
                let light = DirectionalLight()
                light.light.intensity = intensity
                light.look(at: .zero, from: from, relativeTo: nil)
                root.addChild(light)
            }
            renderer.entities.append(root)
            renderer.activeCamera = camera
            renderer.cameraSettings.colorBackground = .color(.init(gray: 0.93, alpha: 1))
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb, width: side, height: side, mipmapped: false)
            d.usage = [.renderTarget, .shaderRead]
            d.storageMode = .shared
            let texture = try #require(device.makeTexture(descriptor: d))
            let output = try RealityRenderer.CameraOutput(.singleProjection(colorTexture: texture))
            for _ in 0..<3 {
                await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                    do { try renderer.updateAndRender(deltaTime: 0.1, cameraOutput: output, onComplete: { _ in done.resume() }) } catch { print("SNAP", error); done.resume() }
                }
            }
            var bytes = [UInt8](repeating: 0, count: side * side * 4)
            texture.getBytes(&bytes, bytesPerRow: side * 4, from: MTLRegionMake2D(0, 0, side, side), mipmapLevel: 0)
            let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
            let image = try #require(CGImage(width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: side * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                             bitmapInfo: info, provider: CGDataProvider(data: Data(bytes) as CFData)!, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
            try #require(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: out).appending(path: "visor-\(id).png"))
        }
    }
}
