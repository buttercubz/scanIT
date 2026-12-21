import CoreGraphics
import Foundation
import ScanCore
import simd

/// Pedir al iPhone las fotos que faltan de una pieza, y sumarlas cuando llegan.
public enum PhotoRequests {
    /// Desde dónde se ve de frente una superficie con esa normal (grados, sistema de la pieza, Z arriba).
    static func angles(facing n: SIMD3<Double>) -> (azimuth: Double, elevation: Double) {
        let u = simd_normalize(n)
        let az = abs(u.x) < 1e-6 && abs(u.y) < 1e-6 ? 0 : atan2(u.x, -u.y) * 180 / .pi
        return ((az + 360).truncatingRemainder(dividingBy: 360), asin(max(-1, min(1, u.z))) * 180 / .pi)
    }

    /// Por debajo de esto no se llega con la pieza apoyada: hay que tumbarla.
    static let lowestElevation = -10.0

    static func howTo(_ given: String?, elevation: Double) -> String? {
        let tip = elevation < lowestElevation ? "Tumba la pieza para que esa cara quede a la vista" : nil
        let text = [given.flatMap { $0.isEmpty ? nil : $0 }, tip].compactMap(\.self)
        return text.isEmpty ? nil : text.joined(separator: ". ")
    }

    /// Un sitio de la pieza que conviene fotografiar, y desde dónde se ve de frente.
    public struct Spot: Sendable, Equatable {
        public var title: String
        public var center: SIMD3<Double>
        public var normal: SIMD3<Double>
    }

    /// Huecos de menos perímetro los cierra la app sola sin que se note.
    static let holePerimeter = 40.0

    /// Lo que el diagnóstico echa en falta: zonas poco vistas (Z*) y huecos grandes de la malla (H*).
    public static func spots(_ report: DiagnosticsReport) -> [Spot] {
        var out = (report.coverage?.regions ?? []).map { spot($0) }
        let middle = (report.mesh.boundsMin.simd + report.mesh.boundsMax.simd) / 2, half = simd_max((report.mesh.boundsMax.simd - report.mesh.boundsMin.simd) / 2, SIMD3(repeating: 1e-6))
        for h in report.mesh.holes where h.perimeter >= holePerimeter {
            // Mira hacia fuera por el lado de la caja en el que está: el de abajo es la base, aunque la pieza sea alta.
            let d = (h.centroid.simd - middle) / half
            let axis = [abs(d.x), abs(d.y), abs(d.z)], k = axis.firstIndex(of: axis.max()!)!
            var n = SIMD3<Double>(); n[k] = d[k] < 0 ? -1 : 1
            // La misma cara ya está pedida como zona poco vista.
            guard !out.contains(where: { simd_dot(simd_normalize($0.normal), n) > 0.8 }) else { continue }
            out.append(.init(title: "Hueco " + (k == 2 ? (n.z < 0 ? "de la base" : "de arriba") : "de un lado"), center: h.centroid.simd, normal: n))
        }
        return Array(out.prefix(PhotoRequest.maximumViews))
    }

    static func spot(_ z: CoverageReport.Region) -> Spot { Spot(title: "Zona \(z.direction)", center: z.centroid.simd, normal: z.normal.simd) }

    public static func views(for spots: [Spot]) -> [PhotoRequest.View] {
        spots.prefix(PhotoRequest.maximumViews).enumerated().map { i, z in
            let a = angles(facing: z.normal)
            // Una pared justo de frente al suelo no se ve desde el suelo: un poco por encima.
            let elevation = a.elevation < lowestElevation ? a.elevation : max(a.elevation, 15)
            return .init(id: i + 1, title: z.title, how: howTo(nil, elevation: a.elevation), azimuthDegrees: a.azimuth.rounded(), elevationDegrees: elevation.rounded())
        }
    }

    /// Guarda la petición con una imagen de cómo se tiene que ver cada vista.
    @discardableResult
    public static func create(context: Diagnostics.Context, views: [PhotoRequest.View], marks: [Int: SIMD3<Double>] = [:], author: String, reason: String) throws -> PhotoRequest {
        let folder = context.folder, manifest = try folder.readManifest()
        guard !views.isEmpty else { throw ShapeError("di qué vistas hacen falta") }
        let request = PhotoRequest(sessionID: manifest.sessionID, sessionName: manifest.name, author: author, reason: reason, views: Array(views.prefix(PhotoRequest.maximumViews)))
        let images = PhotoRequest.imagesDirectory(folder)
        try? FileManager.default.removeItem(at: images)
        try FileManager.default.createDirectory(at: images, withIntermediateDirectories: true)
        // Con sus colores de verdad se reconoce mejor lo que se tiene en la mano.
        var scene = context.scene
        let b = scene.mesh.bounds, lo = SIMD3<Double>(b.min), hi = SIMD3<Double>(b.max)
        for v in request.views {
            scene.markers = marks[v.id].map { [.init(label: "aquí", position: $0)] } ?? []
            let az = v.azimuthDegrees * .pi / 180, el = max(-89.9, min(89.9, v.elevationDegrees)) * .pi / 180
            let focus = ViewRenderer.Focus(center: (lo + hi) / 2, radius: max(simd_length(hi - lo) / 2, 1), direction: SIMD3(sin(az) * cos(el), -cos(az) * cos(el), sin(el)))
            let image = try ViewRenderer.render(scene, view: .iso, mode: .texture, size: CGSize(width: 1280, height: 1280), focus: focus)
            try AssistantToolbox.jpeg(framed(image, side: 640)).write(to: images.appending(path: "\(v.id).jpg"), options: .atomic)
        }
        try request.save(folder)
        return request
    }

    /// La pieza llenando el cuadro: en el iPhone la imagen se ve pequeña, y con el fondo alrededor no se distinguía nada.
    static func framed(_ image: CGImage, side: Int) -> CGImage {
        let w = image.width, h = image.height
        var px = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return image }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        var x0 = w, x1 = -1, y0 = h, y1 = -1
        for y in 0..<h { for x in 0..<w {
            let i = (y * w + x) * 4
            // El fondo es liso: lo que se aparta del color de la esquina es la pieza.
            guard abs(Int(px[i]) - Int(px[0])) + abs(Int(px[i + 1]) - Int(px[1])) + abs(Int(px[i + 2]) - Int(px[2])) > 24 else { continue }
            (x0, x1, y0, y1) = (min(x0, x), max(x1, x), min(y0, y), max(y1, y))
        } }
        guard x1 > x0, y1 > y0 else { return image }
        let half = Double(max(x1 - x0, y1 - y0)) * 0.56, cx = Double(x0 + x1) / 2, cy = Double(y0 + y1) / 2
        guard let out = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return image }
        out.setFillColor(red: Double(px[0]) / 255, green: Double(px[1]) / 255, blue: Double(px[2]) / 255, alpha: 1)
        out.fill(CGRect(x: 0, y: 0, width: side, height: side))
        out.interpolationQuality = .high
        let k = Double(side) / (half * 2)
        // Las filas se cuentan desde arriba; el lienzo, desde abajo.
        out.draw(image, in: CGRect(x: (half - cx) * k, y: (half - (Double(h) - cy)) * k, width: Double(w) * k, height: Double(h) * k))
        return out.makeImage() ?? image
    }

    public struct Received: Sendable, Equatable {
        public var destination: SessionFolder
        public var added: Int
    }

    /// Han llegado las fotos pedidas: se suman a su escaneo. `nil` si ese escaneo ya no está o ya se habían sumado.
    public static func receive(_ source: SessionFolder, root: URL) throws -> Received? {
        let m = try source.readManifest()
        guard let target = m.complements, m.captureFinishedAt != nil else { return nil }
        let destination = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).lazy
            .map { SessionFolder(root: $0) }.first { (try? $0.readManifest())?.sessionID == target }
        guard let destination else { return nil }
        do {
            let report = try SessionMerge.merge(into: destination, from: source)
            if var r = PhotoRequest.load(destination), r.id == m.photoRequest {
                (r.status, r.receivedAt, r.added) = (.received, Date(), report.added)
                try r.save(destination)
            }
            return Received(destination: destination, added: report.added)
        } catch SessionMerge.MergeError.alreadyMerged {
            return nil
        }
    }

    /// Ese escaneo son fotos de otro que ya se han sumado: no hay que enseñarlo aparte (si el otro se borra, vuelve a verse).
    public static func isAbsorbed(_ m: SessionManifest, among all: [SessionManifest]) -> Bool {
        guard let target = m.complements else { return false }
        return all.contains { $0.sessionID == target && ($0.notes ?? "").contains(m.sessionID.uuidString) }
    }

    /// Cuántas de las fotos añadidas ha sabido colocar RealityKit.
    static func alignedAdditions(_ folder: SessionFolder) -> (aligned: Int, added: Int)? {
        guard let m = try? folder.readManifest() else { return nil }
        let added = Set(m.activeShots.filter { $0.requested == true }.map(\.index))
        guard !added.isEmpty, let data = try? Data(contentsOf: folder.posesURL), let poses = try? ScanJSON.decoder().decode(PoseFile.self, from: data) else { return nil }
        return (poses.entries.filter { added.contains($0.id) }.count, added.count)
    }
}

extension MCPServer {
    /// La herramienta ya guardó la petición: lo que queda es esperar a que alguien haga las fotos.
    func photosTask(_ id: MCPTask.ID, _ folder: SessionFolder) -> MCPTask {
        func now(_ s: MCPTask.Status) -> MCPTask { MCPTask(id: id, status: s, updatedAt: Date()) }
        guard let r = PhotoRequest.load(folder), id.matches(r.date) else { return now(.cancelled("Se pidieron otras fotos después")) }
        switch r.status {
        case .cancelled: return now(.cancelled("Canceladas"))
        case .declined: return now(.finished(text: statusText(folder), isError: true))
        case .waiting:
            guard Self.reconStudioRunning || Date().timeIntervalSince(r.date) < 30 else {
                return now(.finished(text: "ReconStudio está cerrado y es quien pide las fotos al iPhone: la petición queda guardada. Pídele al usuario que lo abra.", isError: true))
            }
            return now(.working(Self.waitingText(r)))
        case .received:
            let report = AutoPipeline.loadReport(folder), since = r.receivedAt ?? r.date
            if let finished = report?.finishedAt, finished > since { return now(.finished(text: statusText(folder), isError: report?.succeeded != true)) }
            guard Self.reconStudioRunning || Date().timeIntervalSince(since) < 30 else {
                return now(.finished(text: "Las fotos llegaron, pero ReconStudio se cerró antes de procesarlas: seguirá al abrirlo.", isError: true))
            }
            return now(.working("Fotos recibidas. " + Self.stage(report, since: since)))
        }
    }

    static func waitingText(_ r: PhotoRequest) -> String {
        if let n = r.shotsDone, n > 0 { return "Haciendo las fotos: \(n) de \(r.shotsWanted)" }
        return r.sentAt == nil ? "Esperando a que se abra scanIT en el iPhone" : "Pedidas al iPhone: esperando a que el usuario las haga"
    }

    func cancelPhotos(_ id: MCPTask.ID, _ folder: SessionFolder) throws {
        guard let r = PhotoRequest.load(folder), id.matches(r.date) else { return }
        PhotoRequest.update(folder, id: r.id) { $0.status = .cancelled }
    }

    func photoText(_ r: PhotoRequest, _ folder: SessionFolder) -> String {
        let head = "Fotos pedidas a las \(Self.time.string(from: r.date)) (\(r.views.map(\.title).joined(separator: ", "))): "
        switch r.status {
        case .waiting: return head + Self.waitingText(r) + "."
        case .declined: return head + "el usuario ha dicho que ahora no. Sigue con lo que hay y apunta lo que no se ve en report_findings."
        case .cancelled: return head + "canceladas."
        case .received:
            let placed = PhotoRequests.alignedAdditions(folder)
            let done = AutoPipeline.loadReport(folder)?.finishedAt.map { $0 > (r.receivedAt ?? r.date) } ?? false
            guard done else { return head + "han llegado \(r.added ?? 0) y se están procesando." }
            return head + "\(r.added ?? 0) añadidas y procesadas" + (placed.map { ", \($0.aligned) de \($0.added) colocadas" } ?? "") + "."
                + (placed.map { $0.aligned * 2 < $0.added } == true ? " Muchas no han encajado con las de antes: no te fíes de esas zonas." : "")
        }
    }
}
