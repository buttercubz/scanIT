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
        let model = ReconOutputs.objURL(for: folder).flatMap({ try? OBJReader.read(url: $0).mesh })
        if let model, !data.cameras.isEmpty {
            let b = model.bounds
            let c = (b.min + b.max) / 2
            let d = data.cameras.map { simd_distance($0.center, c) }.sorted()
            data.cameraDistance = d[d.count / 2]
        }
        // Modo manual con la hoja: el recorte va por su plano (no hay ARKit).
        if manifest.guided == nil, manifest.markerScale != nil, let model {
            data.crop = PartGeometry.currentCrop(folder: folder, manifest: manifest, alignment: nil, rawMesh: model)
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
    /// enderezada, ajustada a las cotas… y con los cambios de la IA), devuelta al sistema del modelo para verla en el
    /// visor sobre lo demás. `nil` si no hay recorte activo.
    public static func printedMesh(folder: SessionFolder) -> TriangleMesh? {
        guard let views = printedViews(folder: folder, texture: false) else { return croppedMesh(folder: folder) }
        return views.mesh
    }

    /// La pieza con textura sobre la misma superficie que se imprime (ver `printedViews`).
    public static func printedTexturedOBJ(folder: SessionFolder) -> OBJModel? {
        printedViews(folder: folder)?.textured
    }

    /// Todo lo que el visor enseña de la pieza que se imprime, salido de UNA preparación, para que «Forma», «Textura»,
    /// «Cobertura», la caja con medidas y la cama enseñen exactamente la misma pieza (antes la textura llevaba solo la
    /// corrección de revolución y la caja salía de la malla sin preparar: tamaños y formas distintos según la vista).
    public struct PrintedViews: Sendable {
        /// La malla que se imprime, en el sistema del modelo.
        public var mesh: TriangleMesh
        /// La misma, 0,12 mm hacia dentro: va debajo de la textura y rellena en gris lo que no sale en ninguna foto
        /// (la tapa de la base, los huecos que cierra la reparación) sin asomar por encima.
        public var underlay: TriangleMesh
        /// El modelo con textura llevado a esa misma superficie (cada vértice al punto más cercano de la pieza que se
        /// imprime, tras deshacer el cambio de escala de las cotas). Sin los trozos que la preparación quitó.
        public var textured: OBJModel?
        /// Cama y caja con medidas de la pieza que se imprime (las del STL).
        public var guides: BedGuides
        /// Marco del modelo a los mm de la pieza y lo que se bajó al apoyarla (para pasar de un sistema a otro).
        public var frame: PartFrame
        public var bedShift: Double
    }

    /// Una versión guardada (el borrador de la IA, o la pieza en otro momento) en el sistema del modelo, para el visor.
    public static func previewMesh(folder: SessionFolder, id: String, shelf: ExactModel.Shelf) -> TriangleMesh? {
        guard let exact = ExactModel.load(folder, id: id, in: shelf), let frame = try? PrintPart.load(folder: folder).frame,
              var mesh = try? exact.placed(folder, in: frame, from: shelf) else { return nil }
        mesh.positions = mesh.positions.map { SIMD3<Float>(frame.inverse(SIMD3<Double>($0))) }
        return mesh
    }

    public static func printedViews(folder: SessionFolder, texture: Bool = true) -> PrintedViews? {
        guard let prepared = try? PrintPart.prepare(folder: folder), prepared.part.cropReport != nil, !Task.isCancelled else { return nil }
        let frame = prepared.part.frame, shift = SIMD3<Double>(0, 0, prepared.bedShift)
        // En mm, donde estaba antes de apoyarla en la cama (el mismo sitio que la reconstrucción).
        let printed = prepared.part.mesh.positions.map { SIMD3<Double>($0) + shift }
        let indices = prepared.part.mesh.indices
        var mesh = prepared.part.mesh
        mesh.positions = printed.map { SIMD3<Float>(frame.inverse($0)) }
        var underlay = mesh
        let normals = vertexNormals(printed, indices)
        underlay.positions = zip(printed, normals).map { SIMD3<Float>(frame.inverse($0 - $1 * 0.12)) }
        let guides = bedGuides(frame: frame, mesh: mesh)
        var views = PrintedViews(mesh: mesh, underlay: underlay, textured: nil, guides: guides, frame: frame, bedShift: prepared.bedShift)
        guard texture, let loaded = try? PartGeometry.load(folder: folder, includeTexturing: true), var obj = loaded.textured,
              !printed.isEmpty, !Task.isCancelled else { return views }

        var source = obj.mesh.positions.map { frame.apply($0) }
        // El ajuste a las cotas escala la pieza alrededor del centro de su base: se hace lo mismo antes de buscar el
        // punto más cercano (si no, en una pieza alta la textura resbalaría milímetros hacia arriba).
        let k = prepared.report.scaleCorrection
        let lo = printed.reduce(SIMD3<Double>(repeating: .infinity)) { simd_min($0, $1) }
        let hi = printed.reduce(SIMD3<Double>(repeating: -.infinity)) { simd_max($0, $1) }
        if k.isFinite, k > 0, abs(k - 1) > 1e-6 {
            let pivot = SIMD3((lo.x + hi.x) / 2, (lo.y + hi.y) / 2, lo.z)
            source = source.map { pivot + ($0 - pivot) * k }
        }
        if prepared.report.exactModel != nil {
            // Un modelo exacto tiene aristas y detalles que la malla del escaneo no sigue: pegada encima, asomaba lo de
            // debajo por todas las aristas. Aquí se pinta el modelo con los colores del escaneo.
            if let own = AssistantEditLog.colors(of: prepared.report.exactModel, folder: folder),
               let done = painted(printed, indices, with: own, at: own.mesh.positions.map { frame.apply($0) }, frame: frame) {
                views.textured = done
            } else {
                views.textured = painted(printed, indices, with: obj, at: source, frame: frame)
            }
            return views
        }
        let grid = ClosestPointGrid(positions: printed, indices: indices)
        // Lo que la preparación movió más que esto ya no es la misma superficie (restos quitados, aleta aplanada): fuera.
        let maxDistance = max(3.0, 0.02 * simd_length(hi - lo))
        let n = source.count
        let results = UnsafeMutableBufferPointer<SIMD3<Double>?>.allocate(capacity: n)
        _ = results.initialize(from: repeatElement(nil, count: n))
        defer { results.deallocate() }
        nonisolated(unsafe) let out = results
        let frozen = source
        let chunks = max(1, min(64, n / 2000))
        DispatchQueue.concurrentPerform(iterations: chunks) { c in
            for i in stride(from: c, to: n, by: chunks) { out[i] = grid.closest(to: frozen[i], maxDistance: maxDistance)?.point }
        }
        let moved = Array(results)
        var keptIndices: [UInt32] = [], keptCorners: [UInt32] = [], keptMaterials: [UInt16] = []
        let hasCorners = obj.cornerUVIndices.count == obj.mesh.indices.count
        let hasMaterials = obj.triangleMaterials.count == obj.mesh.indices.count / 3
        for t in 0..<(obj.mesh.indices.count / 3) {
            let tri = (0..<3).map { Int(obj.mesh.indices[3 * t + $0]) }
            guard tri.allSatisfy({ moved[$0] != nil }) else { continue }
            keptIndices += tri.map(UInt32.init)
            if hasCorners { keptCorners += (0..<3).map { obj.cornerUVIndices[3 * t + $0] } }
            if hasMaterials { keptMaterials.append(obj.triangleMaterials[t]) }
        }
        obj.mesh.positions = moved.enumerated().map { i, p in SIMD3<Float>(frame.inverse(p ?? source[i])) }
        obj.mesh.indices = keptIndices
        if hasCorners { obj.cornerUVIndices = keptCorners }
        if hasMaterials { obj.triangleMaterials = keptMaterials }
        views.textured = obj
        return views
    }

    /// Una malla en mm pintada con la textura de otra casi igual: cada punto toma el color del punto más cercano.
    static func painted(_ positions: [SIMD3<Double>], _ indices: [UInt32], with obj: OBJModel, at source: [SIMD3<Double>], frame: PartFrame,
                        step: Double = 1.2, maxDistance: Double = 6) -> OBJModel? {
        let n = obj.mesh.indices.count / 3
        guard n > 0, obj.cornerUVIndices.count == 3 * n, obj.triangleMaterials.count == n, !obj.uvs.isEmpty else { return nil }
        // Las caras planas son triángulos enormes: se parten hasta que cada uno cae en un trozo de foto.
        // Cada esquina la comparten unos seis triángulos: se busca una vez.
        let cut = TriangleMesh(positions: positions.map { SIMD3<Float>($0) }, indices: indices).subdivided(longestEdge: step).sharingVertices()
        let points = cut.positions.map { SIMD3<Double>($0) }, corners = cut.indices, count = corners.count / 3
        guard !Task.isCancelled else { return nil }
        let grid = ClosestPointGrid(positions: source, indices: obj.mesh.indices)
        /// Coordenadas de textura de `p` en el triángulo `t` del escaneo (fuera de él, siguiendo su plano).
        @Sendable func uv(_ p: SIMD3<Double>, _ t: Int) -> SIMD2<Double>? {
            let i = (0..<3).map { Int(obj.mesh.indices[3 * t + $0]) }, k = (0..<3).map { obj.cornerUVIndices[3 * t + $0] }
            guard k.allSatisfy({ Int($0) < obj.uvs.count }) else { return nil }
            let a = source[i[0]], e = source[i[1]] - a, f = source[i[2]] - a, q = p - a
            let ee = simd_dot(e, e), ef = simd_dot(e, f), ff = simd_dot(f, f), qe = simd_dot(q, e), qf = simd_dot(q, f), d = ee * ff - ef * ef
            guard d > 1e-14 else { return nil }
            let v = min(3, max(-2, (ff * qe - ef * qf) / d)), w = min(3, max(-2, (ee * qf - ef * qe) / d))
            let u0 = SIMD2<Double>(obj.uvs[Int(k[0])]), u1 = SIMD2<Double>(obj.uvs[Int(k[1])]), u2 = SIMD2<Double>(obj.uvs[Int(k[2])])
            return u0 + (u1 - u0) * v + (u2 - u0) * w
        }
        let uvs = UnsafeMutableBufferPointer<SIMD2<Float>>.allocate(capacity: 3 * count), materials = UnsafeMutableBufferPointer<UInt16>.allocate(capacity: count)
        uvs.initialize(repeating: .zero)
        materials.initialize(repeating: .max) // sin color cerca
        defer { uvs.deallocate(); materials.deallocate() }
        nonisolated(unsafe) let outUV = uvs, outMaterial = materials
        let near = UnsafeMutableBufferPointer<ClosestPointGrid.Hit?>.allocate(capacity: points.count)
        near.initialize(repeating: nil)
        defer { near.deallocate() }
        nonisolated(unsafe) let owns = near
        let chunk = 512
        /// Por tandas, para poder dejarlo si ya se está mirando otro escaneo.
        func inParallel(_ n: Int, _ body: @Sendable (Int) -> Void) -> Bool {
            let chunks = (n + chunk - 1) / chunk
            for from in stride(from: 0, to: chunks, by: 128) {
                if Task.isCancelled { return false }
                DispatchQueue.concurrentPerform(iterations: min(128, chunks - from)) { c in
                    for i in ((from + c) * chunk)..<min(n, (from + c + 1) * chunk) { body(i) }
                }
            }
            return true
        }
        guard inParallel(points.count, { owns[$0] = grid.closest(to: points[$0], maxDistance: maxDistance) }) else { return nil }
        guard inParallel(count, { t in
                let at = (0..<3).map { Int(corners[3 * t + $0]) }
                guard let hit = grid.closest(to: (points[at[0]] + points[at[1]] + points[at[2]]) / 3, maxDistance: maxDistance) else { return }
                var ok = true
                for k in 0..<3 {
                    let p = points[at[k]]
                    guard let shared = uv(p, hit.triangle) else { ok = false; break }
                    var best = shared
                    // El punto más cercano a la propia esquina casa mejor con el triángulo de al lado, salvo si cae en otro
                    // recorte de la textura: entonces el triángulo cruzaría la imagen entera.
                    if let own = owns[at[k]], obj.triangleMaterials[own.triangle] == obj.triangleMaterials[hit.triangle],
                       let u = uv(own.point, own.triangle), simd_distance(u, shared) < 0.006 { best = u }
                    outUV[3 * t + k] = SIMD2<Float>(best)
                }
                if ok { outMaterial[t] = obj.triangleMaterials[hit.triangle] }
        }) else { return nil }
        var out = OBJModel(mesh: TriangleMesh(positions: [], indices: []), uvs: [], cornerUVIndices: [], triangleMaterials: [], materials: obj.materials)
        // Las esquinas que comparten color comparten vértice: si no, cada uno iba unas seis veces a la GPU.
        var shared = [UInt32](repeating: .max, count: points.count)
        for t in 0..<count where materials[t] != .max {
            for k in 0..<3 {
                let corner = Int(corners[3 * t + k]), uv = uvs[3 * t + k]
                if shared[corner] != .max, out.uvs[Int(shared[corner])] == uv {
                    out.mesh.indices.append(shared[corner])
                    out.cornerUVIndices.append(shared[corner])
                    continue
                }
                let i = UInt32(out.mesh.positions.count)
                shared[corner] = i
                out.mesh.positions.append(SIMD3<Float>(frame.inverse(points[corner])))
                out.uvs.append(uv)
                out.mesh.indices.append(i)
                out.cornerUVIndices.append(i)
            }
            out.triangleMaterials.append(materials[t])
        }
        return out.mesh.indices.isEmpty ? nil : out
    }

    static func vertexNormals(_ p: [SIMD3<Double>], _ indices: [UInt32]) -> [SIMD3<Double>] {
        var n = [SIMD3<Double>](repeating: .zero, count: p.count)
        for t in stride(from: 0, to: indices.count - 2, by: 3) {
            let a = Int(indices[t]), b = Int(indices[t + 1]), c = Int(indices[t + 2])
            let f = simd_cross(p[b] - p[a], p[c] - p[a])
            n[a] += f; n[b] += f; n[c] += f
        }
        return n.map { simd_length($0) > 0 ? simd_normalize($0) : .zero }
    }

    /// Cobertura (cámaras que ven cada triángulo) de la pieza que se imprime, para enseñarla aislada como las demás vistas.
    public static func printedCoverage(folder: SessionFolder) throws -> (mesh: TriangleMesh, views: [UInt8])? {
        guard let views = printedViews(folder: folder, texture: false) else { return nil }
        let manifest = try folder.readManifest()
        guard let raw = try? Data(contentsOf: folder.posesURL) else { throw ReconError.missingPoses }
        let poses = try ScanJSON.decoder().decode(PoseFile.self, from: raw)
        let (cameras, focal) = Diagnostics.cameras(folder: folder, manifest: manifest, poses: poses, frame: views.frame)
        var mm = views.mesh
        mm.positions = views.mesh.positions.map { SIMD3<Float>(views.frame.apply($0)) }
        return (views.mesh, CoverageAnalyzer.analyze(partMesh: mm, cameras: cameras, focalSource: focal).triangleViews)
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
    /// Alrededor de qué gira la cámara del visor.
    public var orbit: OrbitFrame
}

/// Giro del visor como en un plato: el eje es la vertical de la cama por el centro de la base de la pieza, y la cámara
/// mira a media altura para que la pieza no se salga del encuadre al acercarse. Con la vertical del modelo (Y) y el
/// centro de su caja, un escaneo que RealityKit dejó tumbado giraba de lado, y una pieza con voladizo, descentrada.
public struct OrbitFrame: Sendable, Equatable {
    /// Punto del eje a media altura, vertical (unitaria) y radio que envuelve la pieza, en coordenadas del modelo.
    public var center: SIMD3<Float>
    public var up: SIMD3<Float>
    public var radius: Float

    public init(center: SIMD3<Float>, up: SIMD3<Float> = [0, 1, 0], radius: Float) {
        self.center = center
        self.up = up
        self.radius = radius
    }

    public init(frame: PartFrame, mesh: TriangleMesh) {
        let points = mesh.positions.map { frame.apply($0) }
        let zs = points.map(\.z)
        let bottom = zs.min() ?? 0, height = (zs.max() ?? 0) - bottom
        // Centro de la sección junto a la base (del 4 al 12 % de la altura: por encima de restos de hoja); la caja de
        // esos puntos sin su 2 % extremo.
        var foot = points.filter { $0.z >= bottom + 0.04 * height && $0.z <= bottom + 0.12 * height }
        if foot.count < 12 { foot = points }
        func middle(_ v: [Double]) -> Double {
            guard !v.isEmpty else { return 0 }
            let s = v.sorted()
            return (s[s.count / 50] + s[s.count - 1 - s.count / 50]) / 2
        }
        let pivot = SIMD3(middle(foot.map(\.x)), middle(foot.map(\.y)), bottom + height / 2)
        let reach = points.map { simd_distance($0, pivot) }.max() ?? 1
        self.init(center: SIMD3<Float>(frame.rotation.inverse.act(pivot - frame.translation) / frame.scale),
                  up: SIMD3<Float>(simd_normalize(frame.rotation.inverse.act(SIMD3(0, 0, 1)))),
                  radius: Float(max(1e-4, reach / frame.scale)))
    }

    /// Con la orientación que ya guarda el escaneo (la hoja), sin esperar a preparar la pieza para imprimir.
    public init(manifest: SessionManifest, mesh: TriangleMesh) {
        self.init(frame: PartFrame.make(manifest: manifest, mesh: mesh), mesh: mesh)
    }

    /// Casi el mismo encuadre (un retoque de la malla): no hay que mover la cámara.
    public func isClose(to other: OrbitFrame) -> Bool {
        simd_distance(center, other.center) < 0.05 * radius && abs(radius - other.radius) < 0.05 * radius && simd_dot(up, other.up) > 0.9998
    }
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
        // La cama, donde se apoya la pieza en el STL (su punto más bajo), no en el plano de la mesa.
        let bed = lo.z
        while x <= x1 + 1e-9 { ribbon([x, y0, bed], [x, y1, bed], across: [1, 0, 0], into: &grid); x += step }
        var y = y0
        while y <= y1 + 1e-9 { ribbon([x0, y, bed], [x1, y, bed], across: [0, 1, 0], into: &grid); y += step }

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
        return BedGuides(grid: grid, box: box, sizeMillimeters: size, orbit: OrbitFrame(frame: frame, mesh: mesh))
    }
}

