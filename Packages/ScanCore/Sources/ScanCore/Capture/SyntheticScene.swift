#if canImport(SceneKit)
import CoreGraphics
import Foundation
import Metal
import SceneKit
import simd
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// Synthetic scene with ground truth: a textured part of known size (the "rock" or a mechanical bracket), optionally
/// resting on the calibration sheet. Used by `scanit synth` (test sessions on the Mac) and by CaptureApp's simulated camera
/// in the iOS simulator, where there is no real camera (always with the rock).
public final class SyntheticScene: @unchecked Sendable {
    /// Part of the scene.
    public enum Part: String, Codable, Sendable, CaseIterable {
        /// Textured river pebble: organic surface (the usual one).
        case rock
        /// Mechanical bracket (`SyntheticBracket`): flat faces, a through hole and a cylindrical boss.
        case bracket
    }

    public struct Options: Sendable {
        public var part: Part = .rock
        /// Nominal radius of the rock in meters (`.rock` only).
        public var radius: Float = 0.06
        /// Bracket measurements (`.bracket` only).
        public var bracket = SyntheticBracket()
        /// Part resting on the A4 calibration sheet (plane y = 0).
        public var withSheet = false
        /// Real printer scale (horizontal, vertical) to simulate a badly printed sheet.
        public var printScale: SIMD2<Double> = [1, 1]
        public var verticalFOVDegrees: Float = 45
        /// With the sheet: part lifted on three risers of this height (mm).
        public var raisedMillimeters = 0.0

        public init() {}
    }

    public let options: Options
    /// Height of the sheet paper (m): slightly below y = 0 so it does not flicker against the base of the rock.
    public static let sheetY: Float = -0.0002

    /// Real mesh of the part in meters (Y up), in the same frame as the poses.
    public let mesh: TriangleMesh
    /// Point the orbiting cameras look at.
    public let target: SIMD3<Float>
    /// Default orbit distance.
    public let orbitDistance: Float

    private let renderer: SCNRenderer
    private let cameraNode = SCNNode()
    private let lock = NSLock()
    private let rays: RayMesh

    public init(options o: Options = Options()) throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw ScanCoreError.metalUnavailable }
        options = o
        var rng = LCG(seed: 42)
        let mesh: TriangleMesh
        let geometry: SCNGeometry
        let texture: CGImage
        let raised = o.withSheet ? Float(o.raisedMillimeters / 1000) : 0
        switch o.part {
        case .rock:
            var rock = Self.rock(radius: o.withSheet ? 0.045 : o.radius)
            if o.withSheet {
                let minY = rock.bounds.min.y
                rock.positions = rock.positions.map { $0 - SIMD3(0, minY - raised, 0) }
            }
            mesh = rock
            orbitDistance = o.withSheet ? 0.33 : o.radius * 4.2
            geometry = Self.scnGeometry(rock)
            texture = Self.makeTexture(size: 2048, rng: &rng)
        case .bracket:
            // With the sheet, resting ON the paper (which is at y = −0.2 mm so it does not flicker against the base of the
            // rock) and centered like the rock; without the sheet, centered at the origin. It used to float 0.2 mm above
            // the paper and the base of the STL, placed on the reconstructed paper, came out 0.2 mm "low" relative to the
            // truth.
            let surface = o.bracket.surface(bottomY: o.withSheet ? Double(Self.sheetY + raised) * 1000 : -o.bracket.totalHeight / 2)
            mesh = surface.closedMesh
            // With the sheet, the same orbit as the rock (the one that sees the markers); without the sheet, closer: it is
            // smaller.
            orbitDistance = o.withSheet ? 0.33 : 0.16
            geometry = Self.scnGeometry(surface)
            texture = Self.makeDenseTexture(size: surface.atlasSide, rng: &rng)
        }
        self.mesh = mesh
        // The risers are seen in the photos, in the depth and, as a segmenter would do, in the masks.
        let posts = raised > 0 ? Self.posts(under: mesh, height: o.raisedMillimeters) : []
        rays = RayMesh(mesh: posts.reduce(mesh) { all, p in
            TriangleMesh(positions: all.positions + p.positions, indices: all.indices + p.indices.map { $0 + UInt32(all.positions.count) })
        })
        target = o.withSheet ? SIMD3<Float>(0, mesh.bounds.max.y * 0.35, 0) : .zero

        // Unlit material: identical color from every view.
        let scene = SCNScene()
        scene.background.contents = CGColor(gray: 0.5, alpha: 1)
        let material = SCNMaterial()
        material.diffuse.contents = texture
        material.lightingModel = .constant
        if o.part == .bracket {
            // Atlas at ~12 px/mm seen at ~4 px/mm: with mipmaps the texture does not flicker between views.
            material.diffuse.mipFilter = .linear
            // Diffuse shading with lights fixed in the world: still identical from every view (Lambert does not depend on
            // the viewpoint), but the flat faces can be told apart and the boss and the hole read as in a real photo. The
            // sheet stays unlit.
            material.lightingModel = .lambert
            material.locksAmbientWithDiffuse = true
            let sun = SCNLight()
            sun.type = .directional
            sun.intensity = 750
            let sunNode = SCNNode()
            sunNode.light = sun
            sunNode.simdPosition = [0.4, 1, 0.6]
            sunNode.simdLook(at: .zero)
            scene.rootNode.addChildNode(sunNode)
            let ambient = SCNLight()
            ambient.type = .ambient
            ambient.intensity = 350
            let ambientNode = SCNNode()
            ambientNode.light = ambient
            scene.rootNode.addChildNode(ambientNode)
        }
        material.isDoubleSided = true
        geometry.materials = [material]
        scene.rootNode.addChildNode(SCNNode(geometry: geometry))
        for post in posts {
            let g = SCNGeometry(sources: [SCNGeometrySource(vertices: post.positions.map { SCNVector3($0.x, $0.y, $0.z) })],
                                elements: [SCNGeometryElement(indices: post.indices, primitiveType: .triangles)])
            let white = SCNMaterial()
            white.diffuse.contents = CGColor(gray: 0.86, alpha: 1)
            white.lightingModel = .constant
            white.isDoubleSided = true
            g.materials = [white]
            scene.rootNode.addChildNode(SCNNode(geometry: g))
        }
        if o.withSheet {
            let paper = CalibrationSheet.Paper.a4.sizeMillimeters
            let plane = SCNPlane(width: paper.width * o.printScale.x / 1000, height: paper.height * o.printScale.y / 1000)
            let sheetMaterial = SCNMaterial()
            sheetMaterial.diffuse.contents = CalibrationSheet.renderImage(paper: .a4, pixelsPerMM: 10)
            sheetMaterial.lightingModel = .constant
            sheetMaterial.isDoubleSided = true
            plane.materials = [sheetMaterial]
            let sheetNode = SCNNode(geometry: plane)
            sheetNode.eulerAngles.x = -.pi / 2 // sheet: x → x, y (top of the page) → −z, normal → +y
            sheetNode.simdPosition = [0, Self.sheetY, 0]
            scene.rootNode.addChildNode(sheetNode)
        }
        let camera = SCNCamera()
        camera.fieldOfView = CGFloat(o.verticalFOVDegrees)
        camera.projectionDirection = .vertical
        camera.zNear = 0.01
        camera.zFar = 10
        cameraNode.camera = camera
        scene.rootNode.addChildNode(cameraNode)

        renderer = SCNRenderer(device: device, options: nil)
        renderer.scene = scene
        renderer.pointOfView = cameraNode
    }

    /// Three risers inside the footprint of the part (m, Y up).
    private static func posts(under mesh: TriangleMesh, height: Double) -> [TriangleMesh] {
        let b = mesh.bounds, c = (b.min + b.max) / 2, half = (b.max - b.min) / 2
        return [SIMD2<Float>(-0.6, -0.5), [0.6, -0.5], [0, 0.6]].map { at in
            var p = Risers.post(height: height)
            p.positions = p.positions.map { SIMD3(c.x + at.x * half.x + $0.x / 1000, sheetY + $0.z / 1000, c.z + at.y * half.z - $0.y / 1000) }
            return p
        }
    }

    // MARK: - Camera

    /// Pose (camera → world, OpenGL convention) of an orbiting camera looking at the target. `azimuth` in radians;
    /// elevation in degrees above the horizontal plane.
    public func pose(azimuth: Float, elevationDegrees: Float, distance: Float? = nil) -> CameraPose {
        lock.lock()
        defer { lock.unlock() }
        place(azimuth: azimuth, elevationDegrees: elevationDegrees, distance: distance)
        return CameraPose(translation: cameraNode.simdWorldPosition, rotation: cameraNode.simdWorldOrientation)
    }

    public func render(azimuth: Float, elevationDegrees: Float, distance: Float? = nil, width: Int, height: Int,
                       antialiased: Bool = true) throws -> CGImage {
        lock.lock()
        defer { lock.unlock() }
        place(azimuth: azimuth, elevationDegrees: elevationDegrees, distance: distance)
        let image = renderer.snapshot(atTime: 0, with: CGSize(width: width, height: height),
                                      antialiasingMode: antialiased ? .multisampling4X : .none)
        #if canImport(UIKit)
        let cg = image.cgImage
        #else
        let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        #endif
        guard let cg else { throw ScanCoreError.imageDecodingFailed("synthetic render") }
        return cg
    }

    private func place(azimuth: Float, elevationDegrees: Float, distance: Float?) {
        let el = elevationDegrees * .pi / 180
        // Near the zenith it is tilted a little: `simdLook` does not define the orientation when looking exactly
        // vertically.
        let clamped = max(-89 * Float.pi / 180, min(89 * Float.pi / 180, el))
        let eye = SIMD3<Float>(cos(clamped) * sin(azimuth), sin(clamped), cos(clamped) * cos(azimuth)) * (distance ?? orbitDistance)
        cameraNode.simdPosition = eye + target
        cameraNode.simdLook(at: target, up: [0, 1, 0], localFront: [0, 0, -1])
    }

    public func intrinsics(width: Int, height: Int) -> CameraIntrinsics {
        let fy = Double(height) / 2 / tan(Double(options.verticalFOVDegrees) * .pi / 360)
        return CameraIntrinsics(fx: fy, fy: fy, cx: Double(width) / 2, cy: Double(height) / 2,
                                referenceSize: .init(width: width, height: height))
    }

    public func focalLength35mm(width: Int, height: Int) -> Int {
        let fy = intrinsics(width: width, height: height).fy
        return Int((fy * 43.27 / Double(width * width + height * height).squareRoot()).rounded())
    }

    /// Sheet markers that would be seen whole from `pose`: inside the frame, facing the camera and without the part in
    /// front. Replaces Vision's code reader where there is no neural network (simulator).
    public func visibleSheetMarkers(pose: CameraPose, width: Int, height: Int) -> Set<Int> {
        guard options.withSheet else { return [] }
        let k = intrinsics(width: width, height: height)
        let inverse = pose.quaternion.inverse
        var visible = Set<Int>()
        for marker in CalibrationSheet.markers {
            // Sheet in the plane y = 0: x → x, top of the page → −z.
            let world = SIMD3<Float>(Float(marker.center.x / 1000), 0, Float(-marker.center.y / 1000))
            let local = inverse.act(world - pose.translation)
            guard local.z < -0.02 else { continue }
            let u = k.cx + k.fx * Double(local.x / -local.z), v = k.cy - k.fy * Double(local.y / -local.z)
            // Like the real reader: the whole code with margin and at least ~120 px per side (from farther away or very
            // oblique it does not read it).
            let half = k.fx * 0.011 / Double(-local.z), margin = half * 1.5
            guard half > 60, u - margin > 0, u + margin < Double(width), v - margin > 0, v + margin < Double(height) else { continue }
            let toMarker = world - pose.translation, distance = simd_length(toMarker)
            if let hit = rays.intersect(origin: pose.translation, direction: toMarker / distance), hit.distance < distance - 0.002 { continue }
            visible.insert(marker.id)
        }
        return visible
    }

    /// Exact LiDAR-style depth (meters along the ray… Euclidean distance to the hit; 0 = no hit).
    public func depth(pose: CameraPose, width: Int, height: Int) -> [Float] {
        let k = intrinsics(width: width, height: height)
        var depth = [Float](repeating: 0, count: width * height)
        let q = pose.quaternion
        for v in 0..<height {
            for u in 0..<width {
                let dir = SIMD3<Float>(Float((Double(u) + 0.5 - k.cx) / k.fx), -Float((Double(v) + 0.5 - k.cy) / k.fy), -1)
                if let hit = rays.intersect(origin: pose.translation, direction: q.act(dir)) {
                    depth[v * width + u] = hit.distance
                }
            }
        }
        return depth
    }

    /// Exact part mask (255 = part) in the frame of `pose`; with `includeSheet`, the sheet too (what a generic foreground
    /// segmenter delivers today when the part is on the sheet).
    public func objectMask(pose: CameraPose, width: Int, height: Int, includeSheet: Bool = false) -> [UInt8] {
        let k = intrinsics(width: width, height: height)
        var mask = [UInt8](repeating: 0, count: width * height)
        let q = pose.quaternion
        let paper = CalibrationSheet.Paper.a4.sizeMillimeters
        let halfW = Float(paper.width * options.printScale.x / 2000), halfH = Float(paper.height * options.printScale.y / 2000)
        for v in 0..<height {
            for u in 0..<width {
                let dir = q.act(SIMD3<Float>(Float((Double(u) + 0.5 - k.cx) / k.fx), -Float((Double(v) + 0.5 - k.cy) / k.fy), -1))
                if rays.intersect(origin: pose.translation, direction: dir) != nil {
                    mask[v * width + u] = 255
                } else if includeSheet, options.withSheet, abs(dir.y) > 1e-6 {
                    let t = (Self.sheetY - pose.translation.y) / dir.y
                    let p = pose.translation + dir * t
                    if t > 0, abs(p.x) <= halfW, abs(p.z) <= halfH { mask[v * width + u] = 255 }
                }
            }
        }
        return mask
    }

    // MARK: - Object

    /// Deformed sphere (river-pebble type) with spherical UVs; nominal radius `radius`.
    public static func rock(radius: Float, segments: Int = 160, rings: Int = 80) -> TriangleMesh {
        var positions: [SIMD3<Float>] = []
        var indices: [UInt32] = []
        for r in 0...rings {
            let phi = Float.pi * Float(r) / Float(rings)
            for s in 0...segments {
                let theta = 2 * Float.pi * Float(s) / Float(segments)
                let n = SIMD3(sin(phi) * cos(theta), cos(phi), sin(phi) * sin(theta))
                let bump = 1 + 0.18 * sin(3 * theta) * sin(2 * phi) + 0.07 * sin(5 * phi + 1) + 0.05 * cos(4 * theta + 2 * phi)
                positions.append(n * radius * SIMD3(1.15, 0.8, 1) * bump)
            }
        }
        let stride = UInt32(segments + 1)
        for r in 0..<UInt32(rings) {
            for s in 0..<UInt32(segments) {
                let a = r * stride + s, b = a + stride
                indices += [a, a + 1, b, a + 1, b + 1, b]
            }
        }
        return TriangleMesh(positions: positions, indices: indices)
    }

    static func scnGeometry(_ mesh: TriangleMesh, segments: Int = 160, rings: Int = 80) -> SCNGeometry {
        var uvs: [CGPoint] = []
        for r in 0...rings {
            for s in 0...segments { uvs.append(CGPoint(x: Double(s) / Double(segments), y: Double(r) / Double(rings))) }
        }
        let vertices = SCNGeometrySource(vertices: mesh.positions.map { SCNVector3($0.x, $0.y, $0.z) })
        let texcoords = SCNGeometrySource(textureCoordinates: uvs)
        let element = SCNGeometryElement(indices: mesh.indices, primitiveType: .triangles)
        return SCNGeometry(sources: [vertices, texcoords], elements: [element])
    }

    /// Bracket: triangles with own vertices per face and UVs in the atlas (see `SyntheticBracket.Surface`).
    static func scnGeometry(_ surface: SyntheticBracket.Surface) -> SCNGeometry {
        let vertices = SCNGeometrySource(vertices: surface.positions.map { SCNVector3($0.x, $0.y, $0.z) })
        let texcoords = SCNGeometrySource(textureCoordinates: surface.uvs.map { CGPoint(x: Double($0.x), y: Double($0.y)) })
        let normals = SCNGeometrySource(normals: surface.normals.map { SCNVector3($0.x, $0.y, $0.z) })
        let element = SCNGeometryElement(indices: surface.indices, primitiveType: .triangles)
        return SCNGeometry(sources: [vertices, normals, texcoords], elements: [element])
    }

    /// Texture with many distinct features (colored circles over noise): what photogrammetry needs.
    static func makeTexture(size: Int, rng: inout LCG) -> CGImage {
        let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.setFillColor(CGColor(red: 0.55, green: 0.5, blue: 0.42, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: size, height: size))
        for _ in 0..<6000 {
            let r = CGFloat(rng.next(in: 3...28))
            ctx.setFillColor(CGColor(red: CGFloat(rng.unit()), green: CGFloat(rng.unit()), blue: CGFloat(rng.unit()), alpha: 0.9))
            ctx.fillEllipse(in: CGRect(x: CGFloat(rng.next(in: 0...Double(size))), y: CGFloat(rng.next(in: 0...Double(size))),
                                       width: r, height: r * CGFloat(rng.next(in: 0.5...1.5))))
        }
        for _ in 0..<1500 {
            ctx.setStrokeColor(CGColor(gray: CGFloat(rng.unit()), alpha: 0.8))
            ctx.setLineWidth(CGFloat(rng.next(in: 1...4)))
            let x = CGFloat(rng.next(in: 0...Double(size))), y = CGFloat(rng.next(in: 0...Double(size)))
            ctx.strokeLineSegments(between: [CGPoint(x: x, y: y),
                                             CGPoint(x: x + CGFloat(rng.next(in: -40...40)), y: y + CGFloat(rng.next(in: -40...40)))])
        }
        return ctx.makeImage()!
    }

    /// Dense variant for the bracket: large background blotches (no smooth area on the flat faces) and many more features
    /// of 0.4–3 mm at 12 px/mm. A flat face does not have the curvature of the rock: what gets matched between photos comes
    /// from the texture.
    static func makeDenseTexture(size: Int, rng: inout LCG) -> CGImage {
        let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        let s = Double(size)
        ctx.setFillColor(CGColor(red: 0.5, green: 0.47, blue: 0.42, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: size, height: size))
        func color(alpha: Double) -> CGColor {
            CGColor(red: CGFloat(rng.unit()), green: CGFloat(rng.unit()), blue: CGFloat(rng.unit()), alpha: CGFloat(alpha))
        }
        let area = s * s / (2048 * 2048)
        for _ in 0..<Int(1200 * area) {
            let r = rng.next(in: 30...160)
            ctx.setFillColor(color(alpha: 0.35))
            ctx.fillEllipse(in: CGRect(x: rng.next(in: -r...s), y: rng.next(in: -r...s), width: r, height: r * rng.next(in: 0.5...1.5)))
        }
        for _ in 0..<Int(16000 * area) {
            let r = rng.next(in: 5...36)
            ctx.setFillColor(color(alpha: 0.9))
            ctx.fillEllipse(in: CGRect(x: rng.next(in: -r...s), y: rng.next(in: -r...s), width: r, height: r * rng.next(in: 0.5...1.5)))
        }
        for _ in 0..<Int(5000 * area) {
            ctx.setStrokeColor(CGColor(gray: CGFloat(rng.unit()), alpha: 0.85))
            ctx.setLineWidth(CGFloat(rng.next(in: 1.5...5)))
            let x = rng.next(in: 0...s), y = rng.next(in: 0...s)
            ctx.strokeLineSegments(between: [CGPoint(x: x, y: y), CGPoint(x: x + rng.next(in: -50...50), y: y + rng.next(in: -50...50))])
        }
        return ctx.makeImage()!
    }
}

/// Reproducible congruential generator (same scene on every run).
struct LCG {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func unit() -> Double {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return Double(state >> 11) / Double(1 << 53)
    }
    mutating func next(in range: ClosedRange<Double>) -> Double { range.lowerBound + unit() * (range.upperBound - range.lowerBound) }
}
#endif
