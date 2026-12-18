import CoreGraphics
import Foundation
import Observation
import ScanCore
import UIKit
import simd

/// Lo que cambia ~30 veces por segundo (pose para dibujar la cúpula). Aparte del controlador para que solo se
/// redibuje la capa que lo usa, no toda la pantalla.
@MainActor
@Observable
final class GuidedOverlay {
    var frame: GuidedFrame?
    var holdProgress = 0.0
}

/// Captura guiada: encuentra la pieza, dibuja la cúpula de puntos a su alrededor y dispara sola en cada punto.
@MainActor
@Observable
final class GuidedController {
    enum Phase: Equatable {
        /// Buscando la pieza (silueta en vivo); «Empezar» la fija.
        case aiming
        case locating
        case scanning
        case paused
        /// Cúpula completa: voltear la pieza o terminar.
        case passComplete
        /// Terminado: se está sincronizando o ya está en el Mac.
        case finished
    }

    struct Layers: Equatable {
        var outline = true
        var dome = true
        var radar = true
    }

    weak var model: CaptureModel?
    let overlay = GuidedOverlay()
    private(set) var source: (any GuidedSource)?

    var phase: Phase = .aiming
    var layers = Layers()
    /// Silueta de la pieza en vivo (para el contorno) y su imagen ya coloreada.
    private(set) var mask: LiveObjectMask?
    private(set) var maskImage: CGImage?
    /// Punto de la imagen donde está la pieza a escanear (centro de la pantalla o donde se toque).
    var focus = CGPoint(x: 0.5, y: 0.5)
    /// Pista que se muestra: cambia como mucho cada ~0,35 s para que el texto no parpadee entre «quieto» y «rodea».
    private(set) var hint: GuidedShutter.Hint?
    private var hintChangedAt: TimeInterval = 0
    /// Punto de la cúpula al que guiar ahora (se resalta en la cúpula y en el mapa).
    private(set) var nextTarget: DomeTarget?
    private(set) var trackingProblem: String?
    private(set) var lowLight = false
    /// ISO del sensor (redondeado a 100), para decir cuánta poca luz hay.
    private(set) var iso: Int?
    /// Cuándo se avisó de que no se encuentra la pieza: un segundo «Empezar» poco después sigue igualmente.
    private var blindStartAskedAt: Date?
    /// La hoja de calibración está a la vista (≥ 2 marcadores) mientras se apunta.
    private(set) var sheetVisible = false
    private var sheetTask: Task<Void, Never>?
    /// Estado interno del disparador: cambia en cada fotograma (30 por segundo), así que no se observa. Lo que ven las
    /// vistas (`dome`, `captured`) se copia aparte solo cuando cambia; antes, el mapa y la cúpula se redibujaban 30 veces
    /// por segundo aunque no cambiara nada.
    @ObservationIgnored private(set) var shutter: GuidedShutter? {
        didSet { syncShutterState() }
    }
    private(set) var pass = 1
    private(set) var flipped = false {
        didSet { syncShutterState() }
    }
    /// Tamaño de la pieza (radio y altura, m): dibuja la cúpula y va al Mac para el recorte. Se ajusta pellizcando o con
    /// − / + si la estimación salió grande o pequeña.
    private(set) var objectRadius = 0.05
    private(set) var objectHeight = 0.1
    /// Altura de la mesa de la pasada (para situar la base de la pieza al buscar su silueta).
    @ObservationIgnored private var tableHeight: Double?
    @ObservationIgnored private var sizeAtGestureStart: (radius: Double, height: Double)?

    /// Durante el pellizco: escala respecto al tamaño al empezar el gesto.
    func previewDomeScale(_ factor: Double) {
        guard shutter != nil else { return }
        let base = sizeAtGestureStart ?? (objectRadius, objectHeight)
        sizeAtGestureStart = base
        let f = min(max(factor, 0.2), 5)
        objectRadius = min(0.5, max(0.008, base.radius * f))
        objectHeight = min(1.0, max(0.01, base.height * f))
    }

    /// Al soltar (o con − / +): se guarda en la sesión, que es lo que usa el Mac para aislar la pieza.
    func commitDomeScale() {
        sizeAtGestureStart = nil
        model?.updateGuidedSize(pass: pass, radius: objectRadius, height: objectHeight)
    }

    func stepDomeScale(_ factor: Double) {
        previewDomeScale(factor)
        commitDomeScale()
    }
    private(set) var lastCapturedTarget: Int?
    private(set) var isCapturing = false
    private(set) var errorText: String?
    /// Vista previa del simulador (en el iPhone la cámara la dibuja ARKit).
    private(set) var simulatedPreview: CGImage?

    private var active = false
    private var maskTask: Task<Void, Never>?
    private let impact = UIImpactFeedbackGenerator(style: .rigid)
    private let notify = UINotificationFeedbackGenerator()

    private(set) var dome: CaptureDome = .standard(flipped: false)
    private(set) var captured: Set<Int> = []
    private(set) var skipped: Set<Int> = []
    /// Lo que falta de la pasada sin girar (ids de su cúpula): tras «Girar la pieza» se fotografía desde el mismo lado.
    @ObservationIgnored private var pendingRotation: (dome: CaptureDome, missing: [Int])?

    private func syncShutterState() {
        let d = shutter?.dome ?? .standard(flipped: flipped)
        if d != dome { dome = d }
        let c = shutter?.captured ?? []
        if c != captured { captured = c }
        let k = shutter?.skipped ?? []
        if k != skipped { skipped = k }
    }

    private func completePass() {
        notify.notificationOccurred(.success)
        phase = .passComplete
        source?.follow(nil)
        let done = flipped ? "Base completa" : skipped.isEmpty ? "Cúpula completa" : "Lado accesible completo"
        model?.say(flipped ? done : skipped.isEmpty ? "\(done): \(captured.count) fotos"
                   : "\(done): \(captured.count) fotos, \(skipped.count) saltados")
        announce(done)
    }

    /// «No llego a este punto»: el siguiente deja de pedirse.
    func skipNext() {
        guard let id = nextTarget?.id, shutter != nil else { return }
        applySkip([id])
    }

    /// «No puedo rodear este lado»: todos los puntos pendientes de ese lado (±60°, todas las alturas).
    func skipSide() {
        guard let target = nextTarget, let side = shutter?.side(around: target.azimuthDegrees) else { return }
        applySkip(side)
    }

    private func applySkip(_ ids: Set<Int>) {
        shutter?.skip(ids)
        nextTarget = nil
        model?.updateGuidedSkipped(pass: pass, skipped: Array(skipped).sorted())
        if shutter?.isComplete == true { completePass() }
        else { model?.say("Saltados \(skipped.count): al terminar podrás girar la pieza para fotografiar ese lado desde aquí") }
    }

    /// Puntos saltados de una pasada normal: se puede girar la pieza media vuelta y completarlos desde el mismo sitio.
    var canRotateForSkipped: Bool { !flipped && !skipped.isEmpty }

    /// Gira la pieza media vuelta sobre la hoja (la hoja no se mueve) y fotografía lo que faltó desde el mismo lado.
    func rotatePart() {
        guard phase == .passComplete, canRotateForSkipped, let shutter else { return }
        pendingRotation = (shutter.dome, Array(skipped).sorted())
        pass += 1
        self.shutter = nil
        phase = .aiming
        model?.say("Gira la pieza media vuelta sobre la hoja (la hoja quieta), apunta a ella y toca «Seguir»")
    }
    var isSimulated: Bool { source?.arSession == nil }

    // MARK: Ciclo de vida

    func activate() {
        guard !active else { return }
        active = true
        if source == nil {
            #if targetEnvironment(simulator)
            source = SimulatedGuidedSource()
            #else
            source = ARGuidedSource()
            #endif
        }
        guard let source else { return }
        source.onFrame = { [weak self] frame in self?.handle(frame) }
        source.onInterruption = { [weak self] in self?.interrupted() }
        source.onPreview = { [weak self] image in
            guard let self else { return }
            self.model?.relayPreview(image)
            if self.isSimulated { self.simulatedPreview = image }
        }
        do {
            try source.start()
            errorText = nil
        } catch {
            errorText = error.localizedDescription
        }
        startMaskLoop()
        startSheetLoop()
    }

    func deactivate() {
        active = false
        maskTask?.cancel()
        maskTask = nil
        sheetTask?.cancel()
        sheetTask = nil
        source?.stop()
    }

    /// Silueta de la pieza unas 3 veces por segundo (Vision en el Neural Engine; en el simulador, la escena).
    private func startMaskLoop() {
        maskTask?.cancel()
        maskTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, let source = self.source else { return }
                // Con el iPhone caliente, el contorno se refresca menos (Vision compite con ARKit y la foto).
                let hot = ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
                let interval = (self.phase == .scanning ? 500 : 300) * (hot ? 3 : 1)
                if self.layers.outline || self.phase == .aiming {
                    // Con la pieza fijada se mira alrededor de su cilindro; mientras se apunta, alrededor de la última
                    // silueta si sigue bajo el punto de enfoque (si no, se busca de nuevo en toda la imagen).
                    let expected = self.shutter.map {
                        ObjectLocator.Estimate(center: $0.center, radius: self.objectRadius, height: self.objectHeight, tableHeight: self.tableHeight)
                    }
                    let previous = self.mask?.boundingBox.flatMap { box in
                        PartSegmenter.contains(box, focus: self.focus) ? box : nil
                    }
                    let mask = await source.detectObject(focus: self.focus, expected: self.phase == .aiming ? nil : expected,
                                                         previous: previous)
                    self.mask = mask
                    self.maskImage = mask?.overlayImage(red: 0.25, green: 0.7, blue: 1)
                }
                try? await Task.sleep(for: .milliseconds(interval))
            }
        }
    }

    /// Busca la hoja de calibración una vez por segundo mientras se apunta (antes de empezar o de seguir).
    private func startSheetLoop() {
        sheetTask?.cancel()
        sheetTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, let source = self.source else { return }
                if self.phase == .aiming {
                    let visible = CalibrationSheet.isDetected(markerIDs: await source.detectSheet())
                    if visible != self.sheetVisible { self.sheetVisible = visible }
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    // MARK: Pasos

    /// Fija la pieza y empieza a fotografiar.
    func begin() async {
        guard let model, let source, phase == .aiming else { return }
        phase = .locating
        do {
            if model.folder == nil { try model.newSession(guided: true) }
        } catch {
            errorText = error.localizedDescription
            phase = .aiming
            return
        }
        var estimate: ObjectLocator.Estimate?
        var notes: [String] = []
        if let mask { estimate = await source.locateObject(mask: mask) }
        // La hoja de calibración dice dónde está la mesa (y, si no se vio la pieza, dónde está: en su recuadro).
        // Sin mesa, el Mac no sabe por dónde cortar la base y la hoja acaba dentro del STL.
        if estimate?.tableHeight == nil, let sheet = await source.locateSheet() {
            if let e = estimate {
                let height = max(0.01, e.center.y + e.height / 2 - sheet.tableHeight)
                estimate = ObjectLocator.Estimate(center: SIMD3(e.center.x, sheet.tableHeight + height / 2, e.center.z),
                                                  radius: e.radius, height: height, tableHeight: sheet.tableHeight)
            } else {
                estimate = ObjectLocator.Estimate(center: SIMD3(sheet.center.x, sheet.tableHeight + 0.05, sheet.center.z),
                                                  radius: 0.06, height: 0.1, tableHeight: sheet.tableHeight)
                notes.append("Pieza situada por la hoja (en su recuadro)")
            }
        }
        if estimate == nil {
            // No se empieza a ciegas: antes se suponía la pieza «a 30 cm» y, sin mesa, el recorte del Mac fallaba.
            if let asked = blindStartAskedAt, Date().timeIntervalSince(asked) < 30, let frame = overlay.frame {
                estimate = ObjectLocator.Estimate(center: frame.position + frame.forward * 0.3, radius: 0.05, height: 0.1, tableHeight: nil)
                notes.append("Pieza supuesta a 30 cm: el recorte del Mac puede fallar")
            } else {
                blindStartAskedAt = Date()
                phase = .aiming
                model.say("No encuentro la pieza: tócala en la pantalla, acércate o ponle más luz (o ponla sobre la hoja). Para empezar igualmente, pulsa «Empezar» otra vez",
                          warning: true)
                return
            }
        }
        guard let estimate else {
            phase = .aiming
            return
        }
        blindStartAskedAt = nil
        let params = await source.lockOptics()
        await source.focus(on: estimate.center, wait: true)
        lastFocusDistance = overlay.frame.map { simd_distance($0.position, estimate.center) }
        if let params {
            model.setCameraParameters(params)
            if params.iso > 1600 {
                notes.append(String(format: "Muy poca luz (ISO %.0f): textura con ruido; mejor junto a una ventana o con una lámpara, sin flash", params.iso))
            }
        }
        // Pieza pequeña o que no se distingue bien: a 12 MP (lo máximo de ARKit) se pierde detalle.
        if estimate.radius < 0.03 || notes.contains(where: { $0.hasPrefix("Pieza situada por la hoja") }) {
            notes.append("Para piezas pequeñas o lisas, el modo manual a 48 MP (Ajustes) saca más detalle")
        }
        objectRadius = estimate.radius
        objectHeight = estimate.height
        tableHeight = estimate.tableHeight
        // Tras girar la pieza: solo lo que faltó, girado media vuelta (se fotografía desde el mismo lado).
        let rotation = pendingRotation
        pendingRotation = nil
        let dome = rotation.map { $0.dome.rotated(keeping: $0.missing, byDegrees: 180) } ?? CaptureDome.standard(flipped: flipped)
        // Cuanto más larga la exposición bloqueada, más quieto hay que estar para que la foto no salga movida.
        var configuration = GuidedShutter.Configuration()
        if let params, let focal = source.photoFocalPixels {
            configuration.limitMotionBlur(exposureSeconds: params.exposureDurationSeconds, focalPixels: focal)
        }
        shutter = GuidedShutter(dome: dome, center: estimate.center, configuration: configuration)
        model.beginGuidedPass(GuidedCaptureInfo.Pass(
            id: pass, flipped: flipped, center: estimate.center.vector3, radius: estimate.radius, height: estimate.height,
            tableHeight: estimate.tableHeight, targetsTotal: dome.targets.count, rotationDegrees: rotation == nil ? nil : 180))
        impact.prepare()
        phase = .scanning
        let fixed = String(format: "Pieza fijada: unos %.0f × %.0f cm. Rodéala despacio", estimate.radius * 200, estimate.height * 100)
        model.say(notes.isEmpty ? fixed : notes.joined(separator: ". ") + ". " + fixed, warning: !notes.isEmpty)
    }

    func pause() { if phase == .scanning { phase = .paused; source?.follow(nil) } }
    func resume() { if phase == .paused { phase = .scanning } }

    /// Segunda pasada con la pieza volteada (para la base). ARKit empieza un mundo nuevo y hay que volver a fijarla.
    func flipPart() {
        guard phase == .passComplete else { return }
        pass += 1
        flipped = true
        shutter = nil
        // La óptica sigue bloqueada: misma exposición y color en las dos pasadas.
        source?.resetWorld()
        phase = .aiming
        model?.say("Voltea la pieza, apunta a ella y toca «Seguir»")
    }

    func finish() {
        source?.follow(nil)
        model?.finishScan()
        phase = .finished
    }

    /// Descarta el escaneo en curso (fotos incluidas).
    func cancel() {
        model?.cancelScan()
        reset()
    }

    /// Lista para una pieza nueva.
    func reset() {
        let newWorld = pass > 1
        shutter = nil
        pass = 1
        pendingRotation = nil
        flipped = false
        hint = nil
        lastCapturedTarget = nil
        source?.unlockOptics()
        source?.follow(nil)
        if newWorld { source?.resetWorld() }
        phase = .aiming
    }

    /// Llamada, notificación a pantalla completa, cambio de app…: al volver, ARKit puede haber empezado un mundo
    /// nuevo y mezclar poses de dos mundos en una pasada estropearía la escala y el recorte. Se cierra la pasada y se
    /// pide volver a apuntar; las fotos hechas se conservan.
    private func interrupted() {
        guard phase == .scanning || phase == .paused || phase == .locating else { return }
        if !captured.isEmpty { pass += 1 }
        shutter = nil
        hint = nil
        nextTarget = nil
        source?.follow(nil)
        source?.resetWorld()
        phase = .aiming
        model?.say("La cámara se interrumpió: vuelve a apuntar a la pieza y toca «Seguir». Las fotos hechas se conservan", warning: true)
    }

    /// Relación de aspecto (ancho / alto) de la imagen vertical de la cámara.
    var frameAspect: Double { mask.map { Double($0.width) / Double($0.height) } ?? 0.75 }

    // MARK: Fotogramas y disparo

    private func handle(_ frame: GuidedFrame) {
        overlay.frame = frame
        // Solo si cambia: cada asignación (aunque sea el mismo valor) redibuja lo que lo lee.
        if frame.trackingProblem != trackingProblem { trackingProblem = frame.trackingProblem }
        if frame.lowLight != lowLight { lowLight = frame.lowLight }
        let roundedISO = frame.iso.map { Int(($0 / 100).rounded()) * 100 }
        if roundedISO != iso { iso = roundedISO }
        guard phase == .scanning, var shutter else {
            if overlay.holdProgress != 0 { overlay.holdProgress = 0 }
            if phase != .scanning, hint != nil { hint = nil; nextTarget = nil }
            return
        }
        followFocus(frame, center: shutter.center)
        let decision = shutter.update(GuidedShutter.Frame(time: frame.time, cameraPosition: frame.position, cameraForward: frame.forward,
                                                          trackingNormal: frame.trackingNormal, busy: isCapturing))
        self.shutter = shutter
        if decision.hint != hint, frame.time - hintChangedAt >= 0.35 || Self.urgent(decision.hint) {
            hint = decision.hint
            hintChangedAt = frame.time
        }
        if decision.next?.id != nextTarget?.id { nextTarget = decision.next }
        source?.follow(decision.hint)
        if case .holdSteady(let p) = decision.hint { overlay.holdProgress = p } else if overlay.holdProgress != 0 { overlay.holdProgress = 0 }
        if let target = decision.fire { Task { await capture(target, distance: decision.view.distance) } }
    }

    /// Distancia a la pieza con la que se enfocó por última vez: al acercarse o alejarse un 10 % se vuelve a enfocar
    /// (la vista se ve nítida mientras se rodea la pieza, no solo en la foto).
    @ObservationIgnored private var lastFocusDistance: Double?
    @ObservationIgnored private var lastFocusTime = Date.distantPast

    private func followFocus(_ frame: GuidedFrame, center: SIMD3<Double>) {
        let d = simd_distance(frame.position, center)
        guard !isCapturing, d > 0.02, Date().timeIntervalSince(lastFocusTime) > 0.6 else { return }
        if let last = lastFocusDistance, abs(d / last - 1) < 0.1 { return }
        lastFocusDistance = d
        lastFocusTime = Date()
        Task { await source?.focus(on: center, wait: false) }
    }

    private func capture(_ target: DomeTarget, distance: Double) async {
        guard let source, let model, !isCapturing else { return }
        isCapturing = true
        defer { isCapturing = false }
        do {
            // Enfoque justo antes de cada foto, en el centro de la pieza.
            if let center = shutter?.center {
                await source.focus(on: center, wait: true)
                lastFocusTime = Date()
            }
            let shot = try await source.capture()
            if case .retry(let message) = model.sharpnessVerdict(shot.photo) {
                shutter?.shotRejected()
                model.say(message, warning: true)
                return
            }
            let band = target.band
            let view = CaptureDome.direction(camera: shot.position, center: shutter?.center ?? shot.position + shot.forward * 0.3)
            try await model.storeGuidedShot(shot, target: target.id, view: view, ring: band.ring(flipped: flipped), pass: pass,
                                            photoSize: source.photoSize)
            shutter?.markCaptured(target.id, distance: distance)
            lastCapturedTarget = target.id
            impact.impactOccurred()
            announce("Foto \(captured.count) de \(dome.targets.count)")
            refineCenter()
            let progress = dome.progress(of: band, captured: captured)
            if shutter?.isComplete == true {
                completePass()
            } else if progress.done == progress.total {
                notify.notificationOccurred(.success)
                model.say("Anillo \(band.displayName.lowercased()) completo · ahora más alto")
            } else {
                model.say("\(captured.count) de \(dome.targets.count)")
            }
        } catch {
            shutter?.shotRejected()
            model.say(error.localizedDescription, warning: true)
        }
    }

    /// VoiceOver: la foto se hace sola, así que se anuncia.
    private func announce(_ text: String) {
        guard UIAccessibility.isVoiceOverRunning else { return }
        AccessibilityNotification.Announcement(text).post()
    }

    /// Con las fotos ya hechas, el cruce de los ejes ópticos afina dónde está de verdad la pieza.
    private func refineCenter() {
        guard let shutter, let model else { return }
        let rays = model.guidedRays(pass: pass)
        if let center = ObjectLocator.refinedCenter(initial: shutter.center, rays: rays),
           simd_length(center - shutter.center) > 0.003 {
            self.shutter?.center = center
            model.updateGuidedCenter(pass: pass, center: center)
        }
    }

    /// Pistas que se muestran al momento (no esperan al ritmo de refresco del texto).
    private static func urgent(_ hint: GuidedShutter.Hint) -> Bool {
        switch hint {
        case .trackingLimited, .aimAtObject, .complete: true
        default: false
        }
    }

    // MARK: Textos

    var hintText: String {
        if let trackingProblem, phase == .scanning || phase == .aiming { return trackingProblem }
        switch phase {
        case .aiming:
            if mask == nil { return flipped ? "Apunta a la pieza volteada" : "Apunta a la pieza" }
            if flipped { return "Toca «Seguir» para fotografiar la base" }
            if pass > 1 || (model?.shotCount ?? 0) > 0 { return "Toca «Seguir» para continuar" }
            return "Toca «Empezar»: la app hará las fotos sola"
        case .locating: return "Midiendo la pieza…"
        case .paused: return "En pausa"
        case .passComplete: return flipped ? "Base completa" : skipped.isEmpty ? "Cúpula completa" : "Lado accesible completo"
        case .finished: return "Escaneo terminado"
        case .scanning: break
        }
        switch hint {
        case .trackingLimited?: return "Seguimiento limitado"
        case .aimAtObject?: return "Apunta a la pieza"
        case .moveCloser?: return "Acércate un poco"
        case .moveFarther?: return "Aléjate un poco"
        case .slowDown?: return "Más despacio"
        case .holdSteady?: return "Quieto…"
        case .move(let h, let v)?:
            if v > 12 { return "Sube y mira hacia la pieza" }
            if v < -12 { return "Baja un poco" }
            return h >= 0 ? "Rodea hacia la derecha" : "Rodea hacia la izquierda"
        case .complete?: return "Cúpula completa"
        case nil: return "Rodea la pieza despacio"
        }
    }

    var hintSymbol: String {
        if trackingProblem != nil { return "exclamationmark.triangle" }
        switch phase {
        case .aiming: return "viewfinder"
        case .locating: return "ruler"
        case .paused: return "pause"
        case .passComplete, .finished: return "checkmark.circle"
        case .scanning: break
        }
        switch hint {
        case .aimAtObject?: return "scope"
        case .moveCloser?: return "plus.magnifyingglass"
        case .moveFarther?: return "minus.magnifyingglass"
        case .slowDown?: return "tortoise"
        case .holdSteady?: return "hand.raised"
        case .move(let h, let v)?:
            if v > 12 { return "arrow.up" }
            if v < -12 { return "arrow.down" }
            return h >= 0 ? "arrow.right" : "arrow.left"
        case .complete?: return "checkmark.circle"
        default: return "arrow.triangle.2.circlepath.camera"
        }
    }
}
