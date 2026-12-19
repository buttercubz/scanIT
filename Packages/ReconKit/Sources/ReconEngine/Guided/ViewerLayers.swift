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
                // Pasada con la pieza girada: solo sus puntos, en el rumbo que tenían en su mundo (el de la pieza más el
                // giro); su alineación ya lleva la pieza a su sitio en el modelo.
                let full = CaptureDome.standard(flipped: pass.flipped)
                let targets = pass.rotationDegrees.map { degrees in
                    full.rotated(keeping: pass.targetIDs ?? full.targets.map(\.id), byDegrees: degrees).targets
                } ?? full.targets
                for t in targets {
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

    /// La pieza TAL COMO SE IMPRIME (recortada y preparada: reparada, con las abolladuras de revolución corregidas,
    /// enderezada, ajustada a las cotas… y con los cambios del asistente), devuelta al sistema del modelo para verla en el
    /// visor sobre lo demás. Antes la capa enseñaba la malla recortada sin preparar: las correcciones solo se veían en
    /// el STL. `nil` si no hay recorte activo.
    public static func printedMesh(folder: SessionFolder) -> TriangleMesh? {
        // En el sistema del STL (donde se señalan los retoques locales) y de vuelta al modelo: se deshace el apoyo final
        // en la cama y el `PartFrame`.
        guard let prepared = try? PrintPart.prepare(folder: folder), prepared.part.cropReport != nil else {
            return croppedMesh(folder: folder)
        }
        let frame = prepared.part.frame, shift = prepared.bedShift
        var mesh = prepared.part.mesh
        mesh.positions = mesh.positions.map { SIMD3<Float>(frame.inverse(SIMD3<Double>($0) + SIMD3(0, 0, shift))) }
        return mesh
    }

    /// El modelo con textura recortado como la pieza (sin mesa ni restos) y con la misma corrección de abolladuras que la
    /// malla que se imprime, para verla con sus colores reales. La tapa de la base y los huecos que cierra la reparación
    /// no tienen textura, así que no están; la forma para imprimir es `printedMesh`. `nil` sin recorte activo.
    public static func printedTexturedOBJ(folder: SessionFolder) -> OBJModel? {
        guard let manifest = try? folder.readManifest(),
              let loaded = try? PartGeometry.load(folder: folder, includeTexturing: true), loaded.cropReport != nil,
              var obj = loaded.textured else { return nil }
        let prep = manifest.printPrep ?? PrintPrep()
        // Mismo sistema (mm, Z arriba) y mismo ajuste que en `PrintPart.prepare`, sobre la malla recortada.
        let frame = PartFrame.make(manifest: manifest, mesh: loaded.mesh, tableUp: loaded.tableUp)
        var mm = frame.transform(obj.mesh)
        if prep.revolution != .off {
            let force = prep.revolution == .on
            if let fit = RevolutionFit.detect(frame.transform(loaded.mesh)), RevolutionFit.qualifies(fit, force: force) {
                mm = RevolutionFit.apply(mm, fit: fit, force: force).mesh
            }
        }
        // Los retoques locales, en el sistema del STL (apoyado en la cama): hace falta saber cuánto se bajó al final.
        let local = prep.meshEdits.filter { $0.operation != .fillHoles }
        if !local.isEmpty, let shift = (try? PrintPart.prepare(folder: folder))?.bedShift {
            mm.positions = mm.positions.map { $0 - SIMD3<Float>(0, 0, Float(shift)) }
            for edit in local { mm = edit.apply(to: mm).mesh }
            mm.positions = mm.positions.map { $0 + SIMD3<Float>(0, 0, Float(shift)) }
        }
        obj.mesh.positions = mm.positions.map { SIMD3<Float>(frame.inverse(SIMD3<Double>($0))) }
        return obj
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

// MARK: - Cama de impresión y caja con medidas

/// Guías del visor en el sistema del modelo: la rejilla de la cama (cada 10 mm, como la de un laminador) bajo la pieza
/// tal como sale en el STL, y la caja que la envuelve. Así se ve a ojo el tamaño real y cómo se apoya.
public struct BedGuides: Sendable {
    /// Líneas de la rejilla (cintas finas) y aristas de la caja (prismas finos), en coordenadas del modelo.
    public var grid: TriangleMesh
    public var box: TriangleMesh
    /// Tamaño de la pieza en mm (X, Y, Z del STL).
    public var sizeMillimeters: SIMD3<Double>
}

extension ViewerLayers {
    public static func bedGuides(folder: SessionFolder) -> BedGuides? {
        guard let manifest = try? folder.readManifest(), let part = try? PartGeometry.load(folder: folder),
              !part.mesh.positions.isEmpty else { return nil }
        let frame = PartFrame.make(manifest: manifest, mesh: part.mesh, tableUp: part.tableUp)
        return bedGuides(frame: frame, mesh: part.mesh)
    }

    /// Con el marco de la pieza (modelo → mm de la cama) y su malla.
    public static func bedGuides(frame: PartFrame, mesh: TriangleMesh) -> BedGuides {
        var lo = SIMD3<Double>(repeating: .infinity), hi = -lo
        for v in mesh.positions {
            let q = frame.apply(v)
            lo = simd_min(lo, q)
            hi = simd_max(hi, q)
        }
        let size = hi - lo
        func toModel(_ q: SIMD3<Double>) -> SIMD3<Float> {
            SIMD3<Float>(frame.rotation.inverse.act(q - frame.translation) / frame.scale)
        }
        let width = max(0.15, max(size.x, size.y) / 500)
        var grid = TriangleMesh(positions: [], indices: [])
        let step = 10.0, margin = 20.0
        let x0 = (floor((lo.x - margin) / step)) * step, x1 = (ceil((hi.x + margin) / step)) * step
        let y0 = (floor((lo.y - margin) / step)) * step, y1 = (ceil((hi.y + margin) / step)) * step
        func ribbon(_ a: SIMD3<Double>, _ b: SIMD3<Double>, across: SIMD3<Double>, into mesh: inout TriangleMesh) {
            let base = UInt32(mesh.positions.count)
            let h = across * width / 2
            mesh.positions += [toModel(a - h), toModel(b - h), toModel(b + h), toModel(a + h)]
            mesh.indices += [base, base + 1, base + 2, base, base + 2, base + 3, base, base + 2, base + 1, base, base + 3, base + 2]
        }
        var x = x0
        while x <= x1 + 1e-9 { ribbon([x, y0, 0], [x, y1, 0], across: [1, 0, 0], into: &grid); x += step }
        var y = y0
        while y <= y1 + 1e-9 { ribbon([x0, y, 0], [x1, y, 0], across: [0, 1, 0], into: &grid); y += step }

        var box = TriangleMesh(positions: [], indices: [])
        let c = [SIMD3(lo.x, lo.y, lo.z), SIMD3(hi.x, lo.y, lo.z), SIMD3(hi.x, hi.y, lo.z), SIMD3(lo.x, hi.y, lo.z),
                 SIMD3(lo.x, lo.y, hi.z), SIMD3(hi.x, lo.y, hi.z), SIMD3(hi.x, hi.y, hi.z), SIMD3(lo.x, hi.y, hi.z)]
        let edges = [(0, 1), (1, 2), (2, 3), (3, 0), (4, 5), (5, 6), (6, 7), (7, 4), (0, 4), (1, 5), (2, 6), (3, 7)]
        for (i, j) in edges {
            let d = simd_normalize(c[j] - c[i])
            let side = abs(d.z) > 0.9 ? SIMD3<Double>(1, 0, 0) : SIMD3<Double>(0, 0, 1)
            ribbon(c[i], c[j], across: simd_normalize(simd_cross(d, side)), into: &box)
            ribbon(c[i], c[j], across: simd_normalize(simd_cross(d, simd_cross(d, side))), into: &box)
        }
        return BedGuides(grid: grid, box: box, sizeMillimeters: size)
    }
}

