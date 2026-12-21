import CoreGraphics
import CoreVideo
import Foundation
import os
import ScanCore
import Vision

/// Silueta de lo que hay dentro de un recuadro, con el segmentador de Apple al que se le dice qué objeto es
/// (`GenerateIterativeSegmentationRequest`, macOS 27; corre en el Neural Engine).
///
/// El segmentador de primer plano (`PartSegmenter`) separa «lo que destaca»: con una pieza negra delante de algo negro
/// se llevaba también lo de detrás. En un soplador real, 19 de 99 siluetas salían mal (solape con la pieza < 0,85) y con
/// este, 1; en un aerosol, ninguna con los dos; en un hub con cable, este coge el conector entero y el otro lo cortaba.
///
/// Solo vale con un recuadro AJUSTADO: con un 15 % de holgura fallaban 12 de 99 y con un 30 %, 80. Por eso se usa con la
/// caja de la malla ya reconstruida y no con el cilindro aproximado que mide el iPhone. Tampoco se le dan puntos de fondo
/// (los códigos de la hoja): con ellos fallaban 68.
///
/// El modelo es del sistema (unos 50 MB): Vision lo descarga una vez para todo el Mac.
enum BoxSegmenter {
    /// Holgura del recuadro, en fracción de su tamaño por cada lado.
    static let margin = 0.03

    /// El modelo está descargado, compilado y responde. La primera vez puede tardar unos segundos (o lo que tarde la
    /// descarga, hasta `patience`); si no se puede, `false` y se sigue con `PartSegmenter`.
    static func isReady(patience: TimeInterval = 60) async -> Bool {
        guard #available(macOS 27.0, *) else { return false }
        return await Readiness.shared.check(patience: patience)
    }

    /// Silueta en el encuadre de `image`. `box` normalizado, origen arriba a la izquierda. `nil` si lo que devuelve no
    /// llena el recuadro: es otra cosa o solo un trozo de la pieza.
    static func mask(_ image: CGImage, box: CGRect) async throws -> LiveObjectMask? {
        guard #available(macOS 27.0, *) else { return nil }
        let loose = box.insetBy(dx: -box.width * margin, dy: -box.height * margin).intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        guard !loose.isNull, loose.width > 0.01, loose.height > 0.01 else { return nil }
        let mask = try await segment(image, box: loose)
        guard let mask, let found = mask.boundingBox, fills(found, box) else { return nil }
        return mask
    }

    /// Lo encontrado ocupa al menos el 70 % del ancho y del alto esperados.
    static func fills(_ found: CGRect, _ box: CGRect) -> Bool {
        let common = found.intersection(box)
        return !common.isNull && common.width >= 0.7 * box.width && common.height >= 0.7 * box.height
    }

    @available(macOS 27.0, *)
    private static func segment(_ image: CGImage, box: CGRect) async throws -> LiveObjectMask? {
        // Vision cuenta la Y desde abajo.
        let request = GenerateIterativeSegmentationRequest(seedBox: NormalizedRect(x: box.minX, y: 1 - box.maxY, width: box.width, height: box.height))
        request.qualityLevel = .balanced
        guard let observation = try await request.perform(on: image, orientation: nil) else { return nil }
        let out = try observation.cgImage
        let w = image.width, h = image.height
        var values = [UInt8](repeating: 0, count: w * h)
        let drawn = values.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            ctx.interpolationQuality = .high
            ctx.draw(out, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { throw ScanCoreError.imageDecodingFailed("silueta") }
        for i in values.indices { values[i] = values[i] > 127 ? 255 : 0 }
        return LiveObjectMask(width: w, height: h, values: values)
    }

    /// Prepara el modelo una vez por proceso.
    @available(macOS 27.0, *)
    private actor Readiness {
        static let shared = Readiness()
        private var running: Task<Bool, Never>?
        private var failedAt: Date?

        func check(patience: TimeInterval) async -> Bool {
            // Sin red o con el modelo roto no se insiste en cada escaneo: se vuelve a probar a los diez minutos.
            if let failedAt, Date().timeIntervalSince(failedAt) < 600 { return false }
            let task = running ?? Task { await Self.prepare(patience: patience) }
            running = task
            let ok = await task.value
            if !ok { running = nil; failedAt = Date() }
            return ok
        }

        private static func prepare(patience: TimeInterval) async -> Bool {
            let request = GenerateIterativeSegmentationRequest(seedPoint: NormalizedPoint(x: 0.5, y: 0.5))
            if await request.assetStatus != .ready {
                // La descarga sigue por su cuenta aunque aquí se deje de esperar: servirá para el próximo escaneo.
                let failed = OSAllocatedUnfairLock(initialState: false)
                Task { do { try await request.downloadAssets() } catch { failed.withLock { $0 = true } } }
                let limit = Date().addingTimeInterval(patience)
                while await request.assetStatus != .ready {
                    guard Date() < limit, !failed.withLock({ $0 }) else { return false } // sin red
                    try? await Task.sleep(for: .milliseconds(300))
                }
            }
            return await FirstUse.alone { await warmUp() }
        }

        /// La primera vez cada programa compila el modelo para el Neural Engine. Si dos lo hacen a la vez (la app y el
        /// servidor MCP de la IA), fallan los dos y siguen fallando hasta cerrarse: por eso va por turnos.
        private static func warmUp() async -> Bool {
            guard let ctx = CGContext(data: nil, width: 256, height: 256, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            ctx.setFillColor(gray: 1, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: 256, height: 256))
            ctx.setFillColor(gray: 0.2, alpha: 1)
            ctx.fill(CGRect(x: 80, y: 80, width: 96, height: 96))
            guard let image = ctx.makeImage() else { return false }
            for attempt in 0..<3 {
                if attempt > 0 { try? await Task.sleep(for: .seconds(1)) }
                if (try? await segment(image, box: CGRect(x: 0.3, y: 0.3, width: 0.4, height: 0.4))) != nil { return true }
            }
            return false
        }
    }
}

/// Turno entre programas para el primer uso de un modelo (cerrojo de archivo; el sistema lo suelta si el programa muere).
enum FirstUse {
    static var lockURL: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appending(path: "dev.scanit.segmenter.lock")
    }

    static func alone<T: Sendable>(lock: URL = lockURL, patience: TimeInterval = 30, _ body: @Sendable () async -> T) async -> T {
        let fd = open(lock.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
        guard fd >= 0 else { return await body() }
        defer { close(fd) }
        let limit = Date().addingTimeInterval(patience)
        while flock(fd, LOCK_EX | LOCK_NB) != 0, Date() < limit { try? await Task.sleep(for: .milliseconds(50)) }
        defer { flock(fd, LOCK_UN) }
        return await body()
    }
}
