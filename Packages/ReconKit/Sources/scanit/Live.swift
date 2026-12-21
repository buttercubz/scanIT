import CoreGraphics
import Foundation
import ImageIO
import Network
import ReconEngine
import ScanCore
import UniformTypeIdentifiers

/// `scanit serve` and `scanit live-send`: the live link without an interface, for testing it end to end in the terminal.
enum Live {
    // MARK: - Receiver

    static func serve(root: URL, code: String?, port: UInt16?, preview: Bool) async throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let pairing = code ?? TransferServer.makePairingCode()
        let name = "scanit serve · \(Host.current().localizedName ?? "Mac")"
        let server = TransferServer(sessionsRoot: root, serviceName: name, pairingCode: pairing)
        let coordinator = LiveCoordinator { update in
            let f = update.feedback
            var line = "  ↑ iPhone: \(f.receivedShots) photos"
            if let s = f.status { line += " · \(s)" }
            if let c = f.coverageWellSeen { line += String(format: " · coverage %.0f%%", c * 100) }
            if let s = f.sizeMillimeters, s.count == 3 { line += String(format: " · %.0f×%.0f×%.0f mm", s[0], s[1], s[2]) }
            // Progress is repeated many times: only state changes are printed.
            if f.previewProgress == nil || f.previewProgress == 0 { say(line) }
            if update.result != nil { for h in f.hints { say("      → \(h)") } }
            server.sendFeedback(f, image: update.image)
        }
        let previews = PreviewCounter()
        try server.start(port: port.flatMap(NWEndpoint.Port.init(rawValue:)) ?? .any) { event in
            switch event {
            case .listening(let p):
                say("Listening as “\(name)”\(p.map { " on port \($0)" } ?? "") · code \(pairing) · sessions in \(root.path)")
            case .stopped(let error):
                say("Receiver stopped\(error.map { ": \($0)" } ?? "")")
            case .connectionError(let m):
                warn("✗ \(m)")
            case .receiver(let e, let peer):
                switch e.kind {
                case .accepted(let h): say(h.isLive ? "● Live link with \(h.deviceName) (\(peer))" : "↓ \(h.deviceName): files from “\(h.sessionName)”")
                case .rejected(let reason): warn("✗ Rejected \(peer): \(reason)")
                case .fileFailed(let path, let reason): warn("✗ \(path): \(reason)")
                case .sessionCompleted(let folder):
                    if preview { Task { await coordinator.sessionSynced(folder) } } else { say("✓ Session synced: \(folder.root.lastPathComponent)") }
                case .liveState(let s):
                    if let m = s.message, previews.changed(message: m) { say("  iPhone: \(s.shotCount) photos · \(s.ring.displayName) · \(m)") }
                case .livePreview(let jpeg, let w, let h):
                    if previews.count() % 40 == 1 { say("  camera preview: \(w)×\(h), \(jpeg.count / 1024) kB per frame") }
                case .disconnected(let h):
                    if h?.isLive == true { say("○ Live link closed") }
                case .fileStored, .chunk, .liveReady: break
                }
            }
        }
        // Until Ctrl-C.
        signal(SIGINT, SIG_IGN)
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let source = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
            source.setEventHandler {
                source.cancel()
                cont.resume()
            }
            source.resume()
        }
        server.stop()
        await coordinator.cancel()
    }

    private final class PreviewCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var frames = 0
        private var lastMessage = ""
        func count() -> Int { lock.withLock { frames += 1; return frames } }
        func changed(message: String) -> Bool {
            lock.withLock {
                guard message != lastMessage else { return false }
                lastMessage = message
                return true
            }
        }
    }

    // MARK: - iPhone virtual

    /// Resends an existing session as if it were being captured now: every `interval` seconds it "shoots" the next photo
    /// (copies it into a new session), sends a preview frame and syncs.
    static func send(folder source: SessionFolder, code: String, host: String, port: UInt16?, mac: String?, interval: Double) async throws {
        let endpoint: NWEndpoint
        if let mac {
            endpoint = .service(name: mac, type: TransferProtocol.serviceType, domain: "local.", interface: nil)
        } else if let port, let p = NWEndpoint.Port(rawValue: port) {
            endpoint = .hostPort(host: NWEndpoint.Host(host), port: p)
        } else {
            throw CLIError.invalid("specify --port N (and --host) or --mac “Bonjour name”")
        }
        let original = try source.readManifest()
        var manifest = original
        manifest.sessionID = UUID()
        manifest.name = "\(original.name) (live)"
        manifest.createdAt = Date()
        manifest.shots = []
        manifest.calibration = nil
        manifest.depthScale = nil
        manifest.markerScale = nil
        manifest.source = "scanit live-send"
        let root = FileManager.default.temporaryDirectory.appending(path: "scanit-live-\(manifest.sessionID.uuidString)", directoryHint: .isDirectory)
        let phone = try SessionFolder.create(at: root, manifest: manifest)
        defer { try? FileManager.default.removeItem(at: root) }

        let link = LiveLink(endpoint: endpoint, pairingCode: code, deviceName: "iPhone virtual (scanit)")
        say("Connecting…")
        let server = try await link.connect()
        say("Linked with “\(server)”. Sending \(original.shots.count) photos, one every \(interval) s")
        let listener = Task {
            for await f in link.feedback {
                var line = "  ← Mac: \(f.info.receivedShots) photos"
                if let s = f.info.status { line += " · \(s)" }
                if let c = f.info.coverageWellSeen { line += String(format: " · coverage %.0f%%", c * 100) }
                if f.info.previewProgress == nil || f.info.previewProgress == 0 { say(line) }
                if let image = f.image {
                    say("     coverage map received (\(image.count / 1024) kB)")
                    for h in f.info.hints { say("     → \(h)") }
                }
            }
        }
        defer { listener.cancel() }

        var sectors: [String: Set<Int>] = [:], counts: [String: Int] = [:]
        let fm = FileManager.default
        for shot in original.shots {
            for path in [shot.frameFile, shot.depthFile, shot.maskFile].compactMap({ $0 }) {
                try fm.copyItem(at: try source.resolve(path), to: try phone.resolve(path))
            }
            var copy = shot
            copy.metaFile = nil
            copy.excluded = false
            copy.exclusionReason = nil
            copy.capturedAt = Date()
            manifest.shots.append(copy)
            try phone.writeManifest(manifest)

            counts[shot.ring.rawValue, default: 0] += 1
            let sector = shot.yawDegrees.map { DeviceHeading.sector(of: $0, count: 24) }
            if let sector { sectors[shot.ring.rawValue, default: []].insert(sector) }
            try await link.send(state: LiveCaptureState(
                sessionID: manifest.sessionID, sessionName: manifest.name, shotCount: manifest.shots.count, ring: shot.ring,
                ringCounts: counts, coveredSectors: sectors.mapValues { $0.sorted() }, currentSector: sector,
                elevationDegrees: shot.pitchDegrees, opticsLocked: true, captureMode: manifest.captureMode,
                depthStrategy: manifest.depthStrategy, message: "#\(shot.index) \(shot.ring.displayName)"))
            if let frame = previewJPEG(try source.resolve(shot.frameFile)) {
                await link.sendPreview(jpeg: frame.data, width: frame.width, height: frame.height)
            }
            _ = try await link.sync(folder: phone)
            try await Task.sleep(for: .seconds(interval))
        }
        say("Capture finished: \(manifest.shots.count) photos synced. Waiting for the Mac's last preview (Ctrl-C to quit)…")
        try? await Task.sleep(for: .seconds(45))
        await link.close()
    }

    static func previewJPEG(_ url: URL, longSide: Int = 640) -> (data: Data, width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: longSide,
              ] as CFDictionary) else { return nil }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.5] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return (data as Data, image.width, image.height)
    }
}
