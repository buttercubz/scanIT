import Foundation
import simd
import Testing
@testable import ReconEngine
@testable import ScanCore

// MARK: - Mallas de prueba

/// Cubo de lado `size` centrado en XY y apoyado en Z = 0, con las normales hacia fuera.
/// - Parameter soup: cada triángulo con sus propios vértices (como las costuras de UV de un OBJ).
private func cube(_ size: Float = 20, soup: Bool = false, lift: Float = 0) -> TriangleMesh {
    let positions = (0..<8).map { i in
        SIMD3<Float>(Float(i & 1) - 0.5, Float((i >> 1) & 1) - 0.5, Float((i >> 2) & 1)) * size + SIMD3(0, 0, lift)
    }
    let indices: [UInt32] = [0, 2, 3, 0, 3, 1, // -Z
                             4, 5, 7, 4, 7, 6, // +Z
                             0, 1, 5, 0, 5, 4, // -Y
                             2, 6, 7, 2, 7, 3, // +Y
                             0, 4, 6, 0, 6, 2, // -X
                             1, 3, 7, 1, 7, 5] // +X
    guard soup else { return TriangleMesh(positions: positions, indices: indices) }
    return TriangleMesh(positions: indices.map { positions[Int($0)] }, indices: (0..<UInt32(indices.count)).map { $0 })
}

/// Prisma cuadrado con un agujero cuadrado pasante (lado exterior `outer`, interior `inner`), bien orientado.
private func squareTube(outer: Float = 20, inner: Float = 10, height: Float = 10) -> (mesh: TriangleMesh, innerVertices: [Int]) {
    let square: [SIMD2<Float>] = [[-0.5, -0.5], [0.5, -0.5], [0.5, 0.5], [-0.5, 0.5]] // CCW visto desde arriba
    var p: [SIMD3<Float>] = []
    func add(_ q: SIMD2<Float>, _ s: Float, _ z: Float) -> UInt32 { p.append(SIMD3(q.x * s, q.y * s, z)); return UInt32(p.count - 1) }
    let ob = square.map { add($0, outer, 0) }, ot = square.map { add($0, outer, height) }
    let ib = square.map { add($0, inner, 0) }, it = square.map { add($0, inner, height) }
    var idx: [UInt32] = []
    for k in 0..<4 {
        let n = (k + 1) % 4
        idx += [ot[k], ot[n], it[n], ot[k], it[n], it[k]] // techo (+Z)
        idx += [ob[k], ib[n], ob[n], ob[k], ib[k], ib[n]] // suelo (−Z)
        idx += [ob[k], ob[n], ot[n], ob[k], ot[n], ot[k]] // pared exterior (hacia fuera)
        idx += [ib[k], it[n], ib[n], ib[k], it[k], it[n]] // pared del agujero (hacia el hueco)
    }
    return (TriangleMesh(positions: p, indices: idx), (ib + it).map(Int.init))
}

private func signedVolume(_ m: TriangleMesh) -> Double {
    (0..<m.triangleCount).reduce(0.0) { acc, t in
        let (a, b, c) = m.triangle(t)
        return acc + Double(simd_dot(a, simd_cross(b, c))) / 6
    }
}

private func size(_ m: TriangleMesh) -> SIMD3<Float> { m.bounds.max - m.bounds.min }

private func tempDir(_ name: String = #function) throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appending(path: "reconkit-print-tests/\(name.filter(\.isLetter))-\(UUID().uuidString.prefix(6))", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

// MARK: - Lector ZIP mínimo e independiente (solo para comprobar)

private struct ZipEntry {
    var method: UInt16
    var crc: UInt32
    var contents: Data
}

/// CRC-32 bit a bit: independiente de la versión con tablas del escritor.
private func referenceCRC32(_ data: Data) -> UInt32 {
    var crc: UInt32 = 0xFFFF_FFFF
    for byte in data {
        crc ^= UInt32(byte)
        for _ in 0..<8 { crc = crc & 1 != 0 ? (crc >> 1) ^ 0xEDB8_8320 : crc >> 1 }
    }
    return ~crc
}

private func readZip(_ data: Data) throws -> [String: ZipEntry] {
    let bytes = [UInt8](data)
    func u16(_ o: Int) -> Int { Int(bytes[o]) | Int(bytes[o + 1]) << 8 }
    func u32(_ o: Int) -> UInt32 { UInt32(bytes[o]) | UInt32(bytes[o + 1]) << 8 | UInt32(bytes[o + 2]) << 16 | UInt32(bytes[o + 3]) << 24 }
    struct Malformed: Error {}
    guard let eocd = stride(from: bytes.count - 22, through: 0, by: -1).first(where: { u32($0) == 0x0605_4B50 }) else { throw Malformed() }
    let count = u16(eocd + 10)
    var o = Int(u32(eocd + 16))
    #expect(o + Int(u32(eocd + 12)) == eocd, "el directorio central termina justo en el registro final")
    var out: [String: ZipEntry] = [:]
    for _ in 0..<count {
        guard u32(o) == 0x0201_4B50 else { throw Malformed() }
        let method = UInt16(u16(o + 10)), crc = u32(o + 16)
        let compressed = Int(u32(o + 20)), uncompressed = Int(u32(o + 24))
        let nameLength = u16(o + 28), extra = u16(o + 30), comment = u16(o + 32)
        let local = Int(u32(o + 42))
        let name = String(decoding: bytes[(o + 46)..<(o + 46 + nameLength)], as: UTF8.self)
        guard u32(local) == 0x0403_4B50, u32(local + 14) == crc, u16(local + 8) == Int(method) else { throw Malformed() }
        let start = local + 30 + u16(local + 26) + u16(local + 28)
        var payload = Data(bytes[start..<(start + compressed)])
        if method == 8 { payload = try (payload as NSData).decompressed(using: .zlib) as Data }
        #expect(payload.count == uncompressed)
        out[name] = ZipEntry(method: method, crc: crc, contents: payload)
        o += 46 + nameLength + extra + comment
    }
    return out
}

/// `unzip -t` del sistema, si existe: una segunda opinión sobre el ZIP (cabeceras, DEFLATE y CRC).
private func systemUnzipTest(_ url: URL) throws -> Bool? {
    let tool = URL(filePath: "/usr/bin/unzip")
    guard FileManager.default.isExecutableFile(atPath: tool.path) else { return nil }
    let process = Process()
    process.executableURL = tool
    process.arguments = ["-tq", url.path]
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    return process.terminationStatus == 0
}

/// Recoge lo que interesa del XML del modelo.
private final class ModelXMLProbe: NSObject, XMLParserDelegate {
    var unit: String?
    var objectName: String?
    var title = ""
    var vertices: [SIMD3<Double>] = []
    var triangles: [[Int]] = []
    private var inTitle = false

    func parser(_ parser: XMLParser, didStartElement element: String, namespaceURI: String?, qualifiedName: String?,
                attributes: [String: String] = [:]) {
        switch element {
        case "model": unit = attributes["unit"]
        case "object": objectName = attributes["name"]
        case "metadata": inTitle = attributes["name"] == "Title"
        case "vertex":
            vertices.append(SIMD3(Double(attributes["x"] ?? "") ?? .nan, Double(attributes["y"] ?? "") ?? .nan,
                                  Double(attributes["z"] ?? "") ?? .nan))
        case "triangle": triangles.append(["v1", "v2", "v3"].map { Int(attributes[$0] ?? "") ?? -1 })
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { if inTitle { title += string } }

    func parser(_ parser: XMLParser, didEndElement element: String, namespaceURI: String?, qualifiedName: String?) {
        if element == "metadata" { inTitle = false }
    }
}

private func parseModel(_ data: Data) -> ModelXMLProbe? {
    let probe = ModelXMLProbe()
    let parser = XMLParser(data: data)
    parser.delegate = probe
    return parser.parse() ? probe : nil
}

// MARK: - 3MF

@Suite("3MF")
struct ThreeMFTests {
    @Test func crcMatchesTheStandardCheckValue() {
        #expect(CRC32.checksum(Data("123456789".utf8)) == 0xCBF4_3926)
        var g = SystemRandomNumberGenerator()
        let random = Data((0..<1037).map { _ in UInt8.random(in: 0...255, using: &g) })
        #expect(CRC32.checksum(random) == referenceCRC32(random))
        #expect(CRC32.checksum(Data()) == 0)
    }

    @Test func cubeRoundTripsThroughTheZip() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "cubo.3mf")
        let name = "Tapa & <soporte> \"v2\""
        let mesh = cube(20)
        let summary = try ThreeMFWriter.write(mesh: mesh, name: name, to: url)
        #expect(summary.triangleCount == 12 && summary.vertexCount == 8 && summary.skippedDegenerateTriangles == 0)

        let data = try Data(contentsOf: url)
        #expect(summary.byteCount == data.count)
        let entries = try readZip(data)
        #expect(Set(entries.keys) == ["[Content_Types].xml", "_rels/.rels", "3D/3dmodel.model"])
        for (path, entry) in entries {
            #expect(entry.crc == referenceCRC32(entry.contents), "CRC de \(path)")
            #expect(XMLParser(data: entry.contents).parse(), "XML bien formado: \(path)")
        }
        #expect(String(decoding: entries["_rels/.rels"]!.contents, as: UTF8.self).contains("Target=\"/3D/3dmodel.model\""))

        let model = try #require(parseModel(entries["3D/3dmodel.model"]!.contents))
        #expect(model.unit == "millimeter")
        #expect(model.objectName == name)
        #expect(model.title == name)
        #expect(model.vertices.count == 8)
        #expect(model.triangles.count == 12)
        for (v, p) in zip(model.vertices, mesh.positions) { #expect(simd_distance(v, SIMD3<Double>(p)) < 1e-5) }
        #expect(model.triangles.flatMap { $0 } == mesh.indices.map(Int.init))

        if let ok = try systemUnzipTest(url) { #expect(ok, "unzip -t acepta el 3MF") }
    }

    @Test func degenerateTrianglesAreDroppedAndBadMeshesRejected() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        var mesh = cube(10)
        mesh.indices += [0, 0, 1]
        let summary = try ThreeMFWriter.write(mesh: mesh, name: "", to: dir.appending(path: "a.3mf"))
        #expect(summary.triangleCount == 12 && summary.skippedDegenerateTriangles == 1)
        let model = try #require(parseModel(try readZip(Data(contentsOf: summary.url))["3D/3dmodel.model"]!.contents))
        #expect(model.objectName == "scanIT", "sin nombre se usa uno por defecto")

        #expect(throws: PrintExportError.emptyMesh) {
            try ThreeMFWriter.write(mesh: TriangleMesh(positions: [.zero, .one], indices: [0, 0, 1]), name: "x",
                                    to: dir.appending(path: "b.3mf"))
        }
        #expect(throws: PrintExportError.coordinateOutOfRange) {
            try ThreeMFWriter.write(mesh: cube(1).scaled(by: 1e7), name: "x", to: dir.appending(path: "c.3mf"))
        }
        #expect(throws: (any Error).self) {
            try ThreeMFWriter.write(mesh: TriangleMesh(positions: [.zero], indices: [0, 1, 2]), name: "x", to: dir.appending(path: "d.3mf"))
        }
    }

    @Test func numbersAreWrittenCompactlyAndExactly() throws {
        let mesh = TriangleMesh(positions: [SIMD3(0, -3.5, 20), SIMD3(0.00125, 1e-7, -0.25), SIMD3(123.45678, -0.000004, 7)],
                                indices: [0, 1, 2])
        let xml = String(decoding: try ThreeMFWriter.modelXML(mesh: mesh, name: "n").xml, as: UTF8.self)
        #expect(xml.contains("<vertex x=\"0\" y=\"-3.5\" z=\"20\"/>"))
        #expect(xml.contains("<vertex x=\"0.00125\" y=\"0\" z=\"-0.25\"/>"))
        #expect(xml.contains("<vertex x=\"123.45678\" y=\"0\" z=\"7\"/>"))
        #expect(ThreeMFWriter.xmlEscaped("a&b<c>\"d'\u{1}\ne") == "a&amp;b&lt;c&gt;&quot;d&apos; e")
        #expect(xml.contains("<item objectid=\"1\"/>"))
        let placed = String(decoding: try ThreeMFWriter.modelXML(mesh: mesh, name: "n", bedCenter: SIMD2(128, 104.5)).xml, as: UTF8.self)
        #expect(placed.contains("<item objectid=\"1\" transform=\"1 0 0 0 1 0 0 0 1 128.0000 104.5000 0\"/>"))
        #expect(XMLParser(data: Data(placed.utf8)).parse())
    }

    /// ~300 000 triángulos: rápido (lineal) y válido. El límite es holgado porque los tests compilan sin optimizar.
    @Test func largeMeshWritesQuickly() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let n = 388
        var positions: [SIMD3<Float>] = []
        positions.reserveCapacity((n + 1) * (n + 1))
        for j in 0...n {
            for i in 0...n {
                let x = Float(i) * 0.25, y = Float(j) * 0.25
                positions.append(SIMD3(x, y, 5 + sin(x * 0.3) * cos(y * 0.2) * 4))
            }
        }
        var indices: [UInt32] = []
        indices.reserveCapacity(n * n * 6)
        for j in 0..<n {
            for i in 0..<n {
                let a = UInt32(j * (n + 1) + i), b = a + 1, c = a + UInt32(n + 1), d = c + 1
                indices += [a, b, d, a, d, c]
            }
        }
        let mesh = TriangleMesh(positions: positions, indices: indices)
        let url = dir.appending(path: "grande.3mf")
        let clock = ContinuousClock()
        let start = clock.now
        let summary = try ThreeMFWriter.write(mesh: mesh, name: "grande", to: url)
        let elapsed = clock.now - start
        print("3MF de \(summary.triangleCount) triángulos: \(summary.byteCount / 1024) KiB en \(elapsed)")
        #expect(summary.triangleCount == n * n * 2)
        #expect(elapsed < .seconds(20))
        let entries = try readZip(Data(contentsOf: url))
        let model = entries["3D/3dmodel.model"]!
        #expect(model.method == 8, "el XML de la malla se comprime")
        #expect(model.crc == CRC32.checksum(model.contents))
        if let ok = try systemUnzipTest(url) { #expect(ok) }
    }

    @Test func zipRejectsAbsoluteOrNonASCIIPaths() {
        var zip = ZipArchive()
        #expect(throws: PrintExportError.invalidArchivePath("/a")) { try zip.add(path: "/a", contents: Data()) }
        #expect(throws: PrintExportError.invalidArchivePath("ñ")) { try zip.add(path: "ñ", contents: Data()) }
    }
}

// MARK: - Ajustes de impresión

@Suite("Ajustes de impresión")
struct PrintAdjustTests {
    @Test func shrinkageScalesAboutTheCentreAndStaysOnTheBed() {
        let mesh = cube(20, lift: 5)
        let out = PrintAdjust.apply(mesh, options: .init(scale: SIMD3(1.01, 1.02, 0.5)))
        let s = size(out)
        #expect(abs(s.x - 20.2) < 1e-4 && abs(s.y - 20.4) < 1e-4 && abs(s.z - 10) < 1e-4)
        #expect(out.bounds.min.z == 0)
        #expect(abs(out.bounds.min.x + out.bounds.max.x) < 1e-4 && abs(out.bounds.min.y + out.bounds.max.y) < 1e-4)
        #expect(out.indices == mesh.indices)

        let o = PrintAdjust.Options.compensatingShrinkage(xyPercent: 0.5)
        #expect(abs(o.scale.x - 1 / 0.995) < 1e-12 && o.scale.z == 1)
        #expect(PrintAdjust.Options.none.isIdentity && !o.isIdentity)
    }

    @Test func xyOffsetGrowsWallsButNotHeight() {
        for soup in [false, true] {
            let out = PrintAdjust.apply(cube(20, soup: soup), options: .init(xyOffset: 0.2))
            let s = size(out)
            #expect(abs(s.x - 20.4) < 1e-4 && abs(s.y - 20.4) < 1e-4, "soup: \(soup)")
            #expect(abs(s.z - 20) < 1e-5 && out.bounds.min.z == 0)
            if soup {
                // Las copias de un mismo vértice se mueven juntas: no se abre ninguna grieta.
                let welded = MeshAnalyzer.analyze(out)
                #expect(welded.isWatertight && welded.weldedVertexCount == 8)
            }
        }
        let shrunk = PrintAdjust.apply(cube(20), options: .init(xyOffset: -0.2))
        #expect(abs(size(shrunk).x - 19.6) < 1e-4 && abs(size(shrunk).y - 19.6) < 1e-4)
    }

    @Test func positiveOffsetClosesHoles() {
        let (tube, inner) = squareTube()
        #expect(signedVolume(tube) > 0 && MeshAnalyzer.analyze(tube).isWatertight)
        func holeWidth(_ m: TriangleMesh) -> Float {
            let xs = inner.map { m.positions[$0].x }
            return xs.max()! - xs.min()!
        }
        let grown = PrintAdjust.apply(tube, options: .init(xyOffset: 0.2))
        #expect(abs(size(grown).x - 20.4) < 1e-4)
        #expect(abs(holeWidth(grown) - 9.6) < 1e-4)
        let opened = PrintAdjust.apply(tube, options: .init(xyOffset: -0.2))
        #expect(abs(size(opened).x - 19.6) < 1e-4)
        #expect(abs(holeWidth(opened) - 10.4) < 1e-4)
    }

    @Test func nearlyFlatSurfacesBarelyMove() {
        // Lámina abierta casi horizontal (2°): su borde no es una pared y no debe ir hacia ningún lado.
        let tilt: Float = tan(2 * .pi / 180)
        let sheet = TriangleMesh(positions: [SIMD3(0, 0, 0), SIMD3(10, 0, 10 * tilt), SIMD3(10, 10, 10 * tilt), SIMD3(0, 10, 0)],
                                 indices: [0, 1, 2, 0, 2, 3])
        let out = PrintAdjust.apply(sheet, options: .init(xyOffset: 0.2))
        for (q, p) in zip(out.positions, sheet.positions) { #expect(simd_distance(SIMD2(q.x, q.y), SIMD2(p.x, p.y)) < 1e-6) }
        // Un chaflán de 45° sí es pared: se desplaza entero.
        let chamfer = TriangleMesh(positions: [SIMD3(0, 0, 0), SIMD3(0, 10, 0), SIMD3(-10, 10, 10), SIMD3(-10, 0, 10)],
                                   indices: [0, 1, 2, 0, 2, 3])
        let moved = PrintAdjust.apply(chamfer, options: .init(xyOffset: 0.2))
        #expect(abs(moved.positions[0].x - 0.2) < 1e-5 || abs(moved.positions[0].x + 0.2) < 1e-5)
    }

    @Test func insideOutMeshStillGrowsOutwards() {
        var mesh = cube(20)
        for t in 0..<mesh.triangleCount { mesh.indices.swapAt(3 * t + 1, 3 * t + 2) }
        #expect(signedVolume(mesh) < 0)
        #expect(abs(size(PrintAdjust.apply(mesh, options: .init(xyOffset: 0.2))).x - 20.4) < 1e-4)
    }

    @Test func roundPartsGrowByTheOffset() {
        // Cilindro de 64 lados, r = 10: el radio crece 0,3 (± lo que da el polígono).
        let sides = 64, r: Float = 10, h: Float = 8
        var p: [SIMD3<Float>] = [SIMD3(0, 0, 0), SIMD3(0, 0, h)]
        for k in 0..<sides {
            let a = Float(k) / Float(sides) * 2 * .pi
            p += [SIMD3(cos(a) * r, sin(a) * r, 0), SIMD3(cos(a) * r, sin(a) * r, h)]
        }
        var idx: [UInt32] = []
        for k in 0..<sides {
            let b0 = UInt32(2 + 2 * k), t0 = b0 + 1, b1 = UInt32(2 + 2 * ((k + 1) % sides)), t1 = b1 + 1
            idx += [0, b1, b0, 1, t0, t1, b0, b1, t1, b0, t1, t0]
        }
        let cylinder = TriangleMesh(positions: p, indices: idx)
        #expect(signedVolume(cylinder) > 0)
        let out = PrintAdjust.apply(cylinder, options: .init(xyOffset: 0.3))
        for k in 0..<sides {
            let v = out.positions[2 + 2 * k]
            #expect(abs(simd_length(SIMD2(v.x, v.y)) - 10.3) < 0.01)
        }
        #expect(out.positions[0] == p[0] && out.positions[1] == p[1], "el centro de las tapas no se mueve")
    }
}

// MARK: - Estimación

@Suite("Estimación de impresión")
struct PrintEstimateTests {
    let mesh = cube(20)
    var volume: Double? { MeshAnalyzer.analyze(mesh).volume }

    @Test func plaCubeIsPlausible() throws {
        #expect(abs((volume ?? 0) - 8000) < 1e-6)
        let r = try #require(PrintEstimate.estimate(mesh: mesh, analysis: MeshAnalyzer.analyze(mesh), material: .pla))
        #expect(r.grams > 2 && r.grams < 8, "\(r.grams) g")
        #expect(r.seconds > 3 * 60 && r.seconds < 60 * 60, "\(r.seconds) s")
        #expect(r.layerCount == 100)
        #expect(abs(r.heightMM - 20) < 1e-6)
        #expect(abs(r.wallVolumeMM3 - 1600 * 2 * 0.45) < 1e-6)
        #expect(abs(r.topBottomVolumeMM3 - 400 * 8 * 0.2) < 1e-6)
        #expect(r.filamentMeters.map { $0 > 0.5 && $0 < 3 } == true)
        #expect(!r.assumptions.isEmpty)
        print("Cubo de 20 mm en PLA: \(r.grams) g, \(r.filamentMeters ?? 0) m, \(r.seconds / 60) min")
    }

    @Test func densityAndSettingsMoveTheEstimate() throws {
        let pla = try #require(PrintEstimate.estimate(mesh: mesh, volumeMM3: volume, material: .pla))
        let petg = try #require(PrintEstimate.estimate(mesh: mesh, volumeMM3: volume, material: .petg))
        let abs_ = try #require(PrintEstimate.estimate(mesh: mesh, volumeMM3: volume, material: .abs))
        #expect(petg.grams > pla.grams && abs_.grams < pla.grams)
        #expect(petg.seconds == pla.seconds)

        var solid = PrintEstimate.Settings()
        solid.infill = 1
        let full = try #require(PrintEstimate.estimate(mesh: mesh, volumeMM3: volume, material: .pla, settings: solid))
        #expect(abs(full.printedVolumeMM3 - 8000) < 1e-6)
        #expect(abs(full.grams - 9.92) < 1e-6)

        let tpu = try #require(PrintEstimate.estimate(mesh: mesh, volumeMM3: volume, material: .tpu))
        #expect(tpu.seconds > pla.seconds, "el TPU se imprime más despacio")

        let resin = try #require(PrintEstimate.estimate(mesh: mesh, volumeMM3: volume, material: .resin))
        #expect(abs(resin.grams - 8.8) < 1e-6 && resin.filamentMeters == nil && resin.layerCount == 400)
    }

    @Test func thinPartsAreSolidAndOpenMeshesHaveNoEstimate() throws {
        // Placa de 20 × 20 × 0,6: paredes + techo + suelo llenan todo el volumen, nunca más.
        let plate = TriangleMesh(positions: cube(20).positions.map { SIMD3($0.x, $0.y, $0.z * 0.03) }, indices: cube(20).indices)
        let r = try #require(PrintEstimate.estimate(mesh: plate, volumeMM3: 240, material: .pla))
        #expect(abs(r.printedVolumeMM3 - 240) < 1e-6 && r.infillVolumeMM3 == 0)

        var open = cube(20)
        open.indices.removeLast(6) // sin la cara +X
        let analysis = MeshAnalyzer.analyze(open)
        #expect(analysis.volume == nil)
        #expect(PrintEstimate.estimate(mesh: open, analysis: analysis, material: .pla) == nil)
        #expect(PrintEstimate.estimate(mesh: TriangleMesh(positions: [], indices: []), volumeMM3: 10, material: .pla) == nil)
    }

    @Test func materialCatalogue() {
        #expect(PrintMaterial.allCases.count == 6)
        #expect(PrintMaterial.pla.density == 1.24 && PrintMaterial.resin.isResin && !PrintMaterial.petg.isResin)
    }
}

// MARK: - Slicers

@Suite("Slicers")
struct SlicerAppsTests {
    @Test func catalogueIsUsable() {
        #expect(SlicerApps.all.count >= 4)
        #expect(Set(SlicerApps.all.map(\.id)).count == SlicerApps.all.count)
        #expect(SlicerApps.all.allSatisfy { !$0.bundleIdentifiers.isEmpty && !$0.appNames.isEmpty })
        // Sin afirmar qué hay instalado: solo que buscar no falla y lo encontrado existe.
        for found in SlicerApps.installed() { #expect(FileManager.default.fileExists(atPath: found.url.path)) }
        let fake = SlicerApp(id: "x", name: "X", bundleIdentifiers: ["invalid.scanit.no-such-app"], appNames: ["NoSuchSlicer-scanIT.app"])
        #expect(SlicerApps.location(of: fake) == nil)
    }
}

// MARK: - Sesión → 3MF

@Suite("Pieza para imprimir")
struct PrintPartTests {
    @Test func threeMFMatchesTheSTLOfTheSession() throws {
        let root = try tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = SessionFolder(root: root)
        try folder.ensureDirectories()
        var m = SessionManifest(name: "Soporte & <tapa>", captureMode: .heif48)
        m.calibration = ScaleCalibration(pointA: .init(x: 0, y: 0, z: 0), pointB: .init(x: 0.1, y: 0, z: 0),
                                         measuredMillimeters: 100, factor: 1)
        try folder.writeManifest(m)
        try FileManager.default.createDirectory(at: folder.modelOBJDirectory, withIntermediateDirectories: true)
        var obj = ""
        for z in [0.0, 0.03] { for y in [0.0, 0.04] { for x in [0.0, 0.05] { obj += "v \(x) \(y) \(z)\n" } } }
        obj += "f 1 2 4 3\nf 5 7 8 6\nf 1 5 6 2\nf 3 4 8 7\nf 1 3 7 5\nf 2 6 8 4\n"
        try obj.write(to: folder.modelOBJDirectory.appending(path: "baked_mesh.obj"), atomically: true, encoding: .utf8)

        let stl = try STLExport.export(folder: folder)
        let part = try PrintPart.load(folder: folder)
        #expect(part.name == "Soporte & <tapa>")
        #expect(part.mesh.bounds.min == stl.summary.boundsMin && part.mesh.bounds.max == stl.summary.boundsMax)

        let summary = try PrintPart.export3MF(folder: folder, adjust: .init(xyOffset: 0.1))
        #expect(summary.url == PrintPart.threeMFURL(for: folder) && summary.url.lastPathComponent == "part_scaled_mm.3mf")
        let model = try #require(parseModel(try readZip(Data(contentsOf: summary.url))["3D/3dmodel.model"]!.contents))
        #expect(model.objectName == "Soporte & <tapa>")
        let xs = model.vertices.map(\.x), zs = model.vertices.map(\.z)
        let stlWidth = Double(stl.summary.size.x)
        #expect(abs((xs.max()! - xs.min()!) - (stlWidth + 0.2)) < 1e-3, "el offset XY se aplica al 3MF")
        #expect(abs(zs.min()!) < 1e-6 && abs((zs.max()! - zs.min()!) - Double(stl.summary.size.z)) < 1e-3)
    }
}
