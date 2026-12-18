import Foundation
import ScanCore
import simd

/// Lo que el visor 3D de ReconStudio puede superponer al modelo, todo en coordenadas del modelo (las del OBJ).
public struct ViewerLayerData: @unchecked Sendable {
    public struct Camera: Sendable {
        public var index: Int
        public var center: SIMD3<Float>
        public var forward: SIMD3<Float>
        public var up: SIMD3<Float>
        /// Campo de visión vertical (rad) y proporción ancho/alto de la foto.
        public var fovY: Float
        public var aspect: Float
        public var excluded: Bool
    }

    public struct DomePoint: Sendable {
        public var position: SIMD3<Float>
        public var captured: Bool
        public var band: DomeBand
        public var pass: Int
    }

    public var cameras: [Camera] = []
    /// Posiciones de cámara medidas por ARKit, llevadas al modelo con la alineación (si hay captura guiada).
    public var arkitTrajectory: [SIMD3<Float>] = []
    public var crop: CropVolume?
    /// Malla tal como sale en el STL (recortada y con la base tapada), si hay recorte.
    public var croppedMesh: TriangleMesh?
    public var dome: [DomePoint] = []
    /// Distancia mediana cámara–pieza (para dimensionar los marcadores).
    public var cameraDistance: Float = 0
}

public enum ViewerLayers {
    /// Capas baratas (sin cobertura): poses, ARKit, recorte y cúpula.
    public static func load(folder: SessionFolder) -> ViewerLayerData {
        var data = ViewerLayerData()
        guard let manifest = try? folder.readManifest() else { return data }
        let shots = Dictionary(manifest.shots.map { ($0.index, $0) }, uniquingKeysWith: { a, _ in a })
        let convention = manifest.markerScale?.convention ?? .openGL
        if let raw = try? Data(contentsOf: folder.posesURL), let poses = try? ScanJSON.decoder().decode(PoseFile.self, from: raw) {
            for entry in poses.entries {
                let q = entry.pose.quaternion
                let forward = q.act(convention == .openGL ? SIMD3(0, 0, -1) : SIMD3(0, 0, 1))
                let up = q.act(convention == .openGL ? SIMD3(0, 1, 0) : SIMD3(0, -1, 0))
                let shot = shots[entry.id]
                let size = shot?.imageSize ?? PixelSize(width: 3024, height: 4032)
                var fovY: Float = 0.9
                if let k = shot?.intrinsics?.scaled(to: size), k.fy > 0 {
                    fovY = Float(2 * atan(Double(size.height) / 2 / k.fy))
                }
                data.cameras.append(.init(index: entry.id, center: entry.pose.translation, forward: forward, up: up, fovY: fovY,
                                          aspect: Float(size.width) / Float(max(1, size.height)), excluded: shot?.excluded ?? false))
            }
        }
        if let model = ReconOutputs.objURL(for: folder).flatMap({ try? OBJReader.read(url: $0).mesh }), !data.cameras.isEmpty {
            let b = model.bounds
            let c = (b.min + b.max) / 2
            let d = data.cameras.map { simd_distance($0.center, c) }.sorted()
            data.cameraDistance = d[d.count / 2]
        }

        guard let alignment = ARKitAlignmentFile.load(folder) else { return data }
        for shot in manifest.shots {
            guard let a = shot.arkit, let pass = alignment.alignment(pass: a.pass) else { continue }
            data.arkitTrajectory.append(SIMD3<Float>(pass.toModel(a.position.simd)))
        }
        if let guided = manifest.guided {
            data.crop = PartGeometry.currentCrop(folder: folder, manifest: manifest, alignment: alignment)
            for pass in guided.passes {
                guard let a = alignment.alignment(pass: pass.id) else { continue }
                let center = pass.center.simd
                let distances = manifest.shots.compactMap { s -> Double? in
                    guard let p = s.arkit, p.pass == pass.id else { return nil }
                    return simd_distance(p.position.simd, center)
                }.sorted()
                let radius = distances.isEmpty ? 0.3 : distances[distances.count / 2]
                let captured = Set(pass.capturedTargets)
                for t in CaptureDome.standard(flipped: pass.flipped).targets {
                    let az = t.azimuthDegrees * .pi / 180, el = t.elevationDegrees * .pi / 180
                    let dir = SIMD3(cos(el) * sin(az), sin(el), cos(el) * cos(az))
                    data.dome.append(.init(position: SIMD3<Float>(a.toModel(center + dir * radius)), captured: captured.contains(t.id),
                                           band: t.band, pass: pass.id))
                }
            }
        }
        return data
    }

    /// La malla del STL (recortada) para la capa «Pieza aislada»; `nil` si no hay recorte activo.
    public static func croppedMesh(folder: SessionFolder) -> TriangleMesh? {
        guard let loaded = try? PartGeometry.load(folder: folder), loaded.cropReport != nil else { return nil }
        return loaded.mesh
    }

    /// Cámaras que ven cada triángulo del OBJ (mismo orden), para la capa de cobertura.
    public static func coverage(folder: SessionFolder) throws -> [UInt8] {
        let manifest = try folder.readManifest()
        guard let objURL = ReconOutputs.objURL(for: folder) else { throw ReconError.missingModel }
        guard let raw = try? Data(contentsOf: folder.posesURL) else { throw ReconError.missingPoses }
        let poses = try ScanJSON.decoder().decode(PoseFile.self, from: raw)
        let mesh = try OBJReader.read(url: objURL).mesh
        let tableUp = manifest.guided?.passes.first.flatMap { ARKitAlignmentFile.load(folder)?.alignment(pass: $0.id)?.upInModel }
        let frame = PartFrame.make(manifest: manifest, mesh: mesh, tableUp: tableUp)
        let (cameras, focal) = Diagnostics.cameras(folder: folder, manifest: manifest, poses: poses, frame: frame)
        return CoverageAnalyzer.analyze(partMesh: frame.transform(mesh), cameras: cameras, focalSource: focal).triangleViews
    }
}
