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
        /// Cúpula completa: repetir lo movido, seguir con TrueDepth, voltear la pieza o terminar.
        case passComplete
        /// Pasada TrueDepth: explica que hay que girar el teléfono mientras se abre la cámara frontal.
        case turnPhone
        /// Pasada TrueDepth en marcha (guiada por voz: la pantalla mira a la pieza).
        case front
        /// Antes de recoger la pieza: qué salió mal y qué se puede repetir.
        case review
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
    // MARK: Captura única
    let voice = VoiceGuide()
    var voiceEnabled = VoiceGuide.isEnabled {
        didSet { voice.enabled = voiceEnabled }
    }
    private(set) var frontGuide = FrontPassGuide()
    /// Se hizo (o se empezó) la pasada TrueDepth en este escaneo.
    private(set) var frontStarted = false
    private(set) var frontReady = false
    /// Por qué no se pudo hacer la pasada TrueDepth (se enseña en la revisión).
    private(set) var frontError: String?
    @ObservationIgnored private var frontNudge: Task<Void, Never>?
    @ObservationIgnored private var lastFrontShot = Date()
    /// Puntos de la pasada cuya foto salió poco nítida.
    private(set) var blurryTargets: Set<Int> = []
    /// Cuánto se movió la hoja (con la pieza encima) entre el principio y el final de la cúpula.
    private(set) var sheetShift: (meters: Double, degrees: Double)?
    /// Tamaño real de la hoja impresa frente a sus medidas (solo si se aparta claramente).
    private(set) var sheetSize: Double?
    @ObservationIgnored private var sheetCheck = SheetSizeCheck()
    /// Consejo sobre la pieza antes de empezar (lisa, oscura) y si TrueDepth ayudaría.
    private(set) var partAdvice: String?
    @ObservationIgnored private var appearances: [PartAppearance] = []
    @ObservationIgnored private var sheetSeen = false

    private var appearance: PartAppearance? {
        guard appearances.count >= 4 else { return nil }
        return PartAppearance(features: appearances.map(\.features).sorted()[appearances.count / 2],
                              brightness: appearances.map(\.brightness).sorted()[appearances.count / 2])
    }
    var canUseFront: Bool { model?.hasTrueDepth == true }
    var frontReason: String? { canUseFront ? PartAppearance.frontPassReason(appearance, hasSheet: sheetSeen) : nil }
    /// Lo que conviene repetir de la cúpula, con la pieza aún en su sitio.
    var domeReview: CaptureReview { CaptureReview(blurry: Array(blurryTargets), shift: sheetShift) }
    var finalReview: CaptureReview {
        CaptureReview(shift: sheetShift, exposureLost: model?.exposureLostShots ?? 0, front: frontStarted ? frontGuide : nil)
    }

    /// La hoja de calibración está a la vista (≥ 2 marcadores) mientras se apunta.
    private(set) var sheetVisible = false
    private var sheetTask: Task<Void, Never>?
    private var lensTask: Task<Void, Never>?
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

    // MARK: Captura sin rodear la pieza

    /// Hasta dónde se puede rodear la pieza donde está. Sin vuelta entera, se fotografía el arco alcanzable y se gira la
    /// pieza sobre la mesa (con la hoja debajo, si la hay) entre pasadas, sin moverse del sitio.
    var reach: CaptureDome.Reach = CaptureDome.Reach(rawValue: UserDefaults.standard.string(forKey: "captureReach") ?? "") ?? .full {
        didSet { UserDefaults.standard.set(reach.rawValue, forKey: "captureReach") }
    }
    /// Se puede elegir el alcance antes de la primera foto.
    var canChooseReach: Bool { phase == .aiming && pass == 1 && (model?.shotCount ?? 0) == 0 }
    /// Giro actual (0 = la pieza como estaba) y cuánto se ha girado en total respecto a la primera pasada (grados).
    private(set) var turn = 0
    @ObservationIgnored private var partRotation = 0.0
    /// Rumbo (mundo de ARKit) desde el que se fotografía: el centro del arco alcanzable.
    @ObservationIgnored private var userAzimuth: Double?
    /// Puntos de la cúpula entera (de la pieza) ya fotografiados en cualquier giro.
    private(set) var doneInPart: Set<Int> = []
    /// La hoja al empezar (y el giro que tenía la pieza entonces): medir con ella cuánto se giró de verdad.
    @ObservationIgnored private var sheetReference: (placement: SheetPlacement, partRotation: Double)?
    /// La pieza (y la hoja con ella) se giró o volteó a propósito: que la hoja no esté donde estaba no es un fallo.
    @ObservationIgnored private var partWasMoved = false
    /// ARKit empezó un mundo nuevo a mitad de los giros: hay que volver a situar el arco.
    @ObservationIgnored private var needsReanchor = false
    /// La siguiente pasada sigue con la pieza como estaba (no se ha pedido otro giro).
    @ObservationIgnored private var repeatTurn = false
    /// Distancia de la primera foto de la sesión (m): todas las pasadas la piden.
    @ObservationIgnored private var sessionDistance: Double?

    var isTurning: Bool { reach != .full && !flipped }
    /// Lo que falta de la pieza entera (sin contar el lado de abajo).
    var remainingInPart: Int { CaptureDome.standard().targets.count - doneInPart.count }
    /// Con todos los giros hechos no se piden más: lo que falta son puntos que se saltaron.
    var canTurnPart: Bool { isTurning && remainingInPart > 0 && turn + 1 < turnsTotal }
    var turnsTotal: Int { Int((360 / reach.stepDegrees).rounded()) }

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
        measureSheetShift()
        voice.say(canTurnPart ? "Giro listo. Mira la pantalla" : "Listo. Mira la pantalla", now: true)
        if canTurnPart {
            let done = "Giro \(turn + 1) listo"
            model?.say("\(done): faltan \(remainingInPart) puntos. \(turnInstruction)")
            announce(done)
            return
        }
        let done = flipped ? "Base completa" : skipped.isEmpty || isTurning ? "Cúpula completa" : "Lado accesible completo"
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

    /// Gira la pieza media vuelta y fotografía lo que faltó desde el mismo lado. Con la hoja debajo, mejor girar la hoja
    /// con la pieza encima: el giro se mide con ella y la hoja sigue valiendo para la escala.
    func rotatePart() {
        guard phase == .passComplete, canRotateForSkipped, let shutter else { return }
        pendingRotation = (shutter.dome, Array(skipped).sorted())
        partWasMoved = true
        pass += 1
        self.shutter = nil
        phase = .aiming
        model?.say("Gira la pieza media vuelta sin moverla de sitio (si está sobre la hoja, gira la hoja con ella), apunta y toca «Seguir»")
    }

    /// Siguiente giro: la pieza se gira en el sitio lo que diga el alcance y se fotografía el arco alcanzable otra vez.
    func turnPart() {
        guard phase == .passComplete, canTurnPart else { return }
        partWasMoved = true
        turn += 1
        pass += 1
        shutter = nil
        phase = .aiming
        model?.say(turnInstruction)
    }

    var turnInstruction: String {
        let amount = reach == .half ? "media vuelta" : "un tercio de vuelta (120°)"
        return "Gira la pieza \(amount) hacia tu derecha sin moverla de sitio"
            + (sheetReference != nil ? " (gira la hoja con ella)" : "") + ", apunta y toca «Seguir»"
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
        source.onFailure = { [weak self] in self?.failed($0) }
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
        startLensLoop()
    }

    func deactivate() {
        active = false
        maskTask?.cancel()
        maskTask = nil
        sheetTask?.cancel()
        sheetTask = nil
        lensTask?.cancel()
        lensTask = nil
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
                // Solo cuando se ve: con el escaneo terminado seguía buscando la pieza tres veces por segundo.
                let looking = self.phase == .aiming || self.phase == .scanning || self.phase == .paused || self.phase == .locating
                if looking, self.layers.outline || self.phase == .aiming {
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
                    if self.phase == .aiming, mask != nil, let a = source.appearance {
                        self.appearances.append(a)
                        if self.appearances.count > 12 { self.appearances.removeFirst() }
                        let advice = self.appearance?.advice
                        if advice != self.partAdvice { self.partAdvice = advice }
                    }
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
                    if visible, !self.flipped {
                        self.sheetSeen = true
                        let info = self.model?.sheetProfile
                        self.sheetCheck.add(world: await source.sheetMarkersInWorld(), nominal: CalibrationSheet.centers(
                            measuredHorizontal: info?.measuredHorizontalMillimeters, measuredVertical: info?.measuredVerticalMillimeters))
                        let size: Double? = if case .wrongSize(let s) = self.sheetCheck.verdict { (s * 100).rounded() / 100 } else { nil }
                        if size != self.sheetSize { self.sheetSize = size }
                    }
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// Mira si la lente está sucia mientras se apunta: cada segundo hasta que se demuestra limpia y luego cada seis. Ya
    /// escaneando lo dicen las propias fotos (`MaskWorker`).
    private func startLensLoop() {
        lensTask?.cancel()
        lensTask = Task { [weak self] in
            var count = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, let source = self.source, let model = self.model else { return }
                guard self.phase == .aiming, ProcessInfo.processInfo.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue else { continue }
                count += 1
                guard model.rearLens.isDue(count), let dirt = await source.lensSmudge(), !Task.isCancelled else { continue }
                model.lensRead(dirt, front: false)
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
        // La hoja (si está a la vista): mesa, y en los giros, cuánto se giró de verdad.
        let sheetNow = sheetVisible || !flipped ? await source.locateSheet() : nil
        // La hoja de calibración dice dónde está la mesa (y, si no se vio la pieza, dónde está: en su recuadro).
        // Sin mesa, el Mac no sabe por dónde cortar la base y la hoja acaba dentro del STL.
        if estimate?.tableHeight == nil, let sheet = sheetNow {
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
        let params = await source.lockOptics(meteringAt: estimate.center)
        await source.focus(on: estimate.center, wait: true)
        lastFocusDistance = overlay.frame.map { simd_distance($0.position, estimate.center) }
        if let params {
            model.setCameraParameters(params)
            if params.iso > 1600 {
                notes.append(String(format: "Muy poca luz (ISO %.0f): textura con ruido; mejor junto a una ventana o con una lámpara, sin flash", params.iso))
            }
        }
        // A qué distancia: que la pieza llene buena parte de la foto sin acercarse más de lo que enfoca el iPhone.
        let focal = source.photoFocalPixels ?? 2800
        let short = Double(source.photoSize.map { min($0.width, $0.height) } ?? 3024)
        let fieldOfView = 2 * atan(short / 2 / focal)
        let minimumFocus = source.minimumFocusDistance
        let preferred = CaptureFraming.preferredDistance(radius: estimate.radius, height: estimate.height, fieldOfView: fieldOfView,
                                                         minimumFocus: minimumFocus)
        let size = CaptureFraming.size(radius: estimate.radius, height: estimate.height)
        let fill = CaptureFraming.fill(radius: estimate.radius, height: estimate.height, distance: preferred, fieldOfView: fieldOfView)
        // Pieza pequeña (o que no se distingue bien): a 12 MP (lo máximo de ARKit), ocupando poco de la foto, se pierde
        // detalle.
        if (size == .small && fill < 0.45) || notes.contains(where: { $0.hasPrefix("Pieza situada por la hoja") }) {
            notes.append("Pieza pequeña: a \(Int((preferred * 100).rounded())) cm (lo más cerca que enfoca el iPhone) ocupa poco de la foto; el modo manual a 48 MP (Ajustes) saca más detalle")
        }
        objectRadius = estimate.radius
        objectHeight = estimate.height
        tableHeight = estimate.tableHeight

        // Qué puntos de la cúpula tocan en esta pasada.
        var dome = CaptureDome.standard(flipped: flipped)
        var rotationDegrees: Double?
        var rotationMeasured: Bool?
        var sheetTurned: Bool?
        let cameraAzimuth = overlay.frame.map { CaptureDome.direction(camera: $0.position, center: estimate.center).azimuthDegrees }
        /// Giro real medido con la hoja (si giró con la pieza), o `nil`.
        func measuredTurn(nominal: Double) -> Double? {
            guard let reference = sheetReference, let sheetNow else { return nil }
            let turned = sheetNow.turnDegrees(since: reference.placement)
            // La hoja no se movió: la pieza giró sobre ella (la hoja ya no sirve para la escala en esta pasada).
            guard abs(turned) > 15 else { sheetTurned = false; return nil }
            sheetTurned = true
            rotationMeasured = true
            // Lo medido, en la vuelta más parecida a lo que se pidió.
            return nominal + CaptureDome.signedAzimuthDelta(from: nominal - reference.partRotation, to: turned)
        }
        if let rotation = pendingRotation {
            // Tras «No puedo rodear este lado»: solo lo que faltó, girado media vuelta (o lo que diga la hoja).
            pendingRotation = nil
            let angle = measuredTurn(nominal: 180) ?? 180
            rotationDegrees = angle
            dome = rotation.dome.rotated(keeping: rotation.missing, byDegrees: angle)
        } else if isTurning {
            if userAzimuth == nil {
                // Primera pasada: el arco alcanzable se centra donde está quien fotografía.
                userAzimuth = cameraAzimuth ?? 0
                partRotation = 0
                doneInPart = []
                sheetReference = sheetNow.map { ($0, 0) }
            } else {
                if needsReanchor, let now = cameraAzimuth, let before = userAzimuth {
                    // Mundo nuevo tras una interrupción: el arco sigue delante de quien fotografía y la pieza no giró.
                    partRotation += CaptureDome.signedAzimuthDelta(from: before, to: now)
                    userAzimuth = now
                    if repeatTurn { sheetReference = sheetNow.map { ($0, partRotation) } } else { sheetReference = nil }
                }
                if !repeatTurn {
                    let nominal = partRotation + reach.stepDegrees
                    partRotation = measuredTurn(nominal: nominal) ?? nominal
                    if needsReanchor { sheetReference = sheetNow.map { ($0, partRotation) } }
                }
                rotationDegrees = partRotation
            }
            needsReanchor = false
            repeatTurn = false
            dome = CaptureDome.standard().reachable(userAzimuth: userAzimuth ?? 0, partRotation: partRotation,
                                                    arcDegrees: reach.arcDegrees, excluding: doneInPart)
            if dome.targets.isEmpty {
                phase = .passComplete
                model.say("Ya está toda la vuelta fotografiada")
                return
            }
        } else if turn == 0, !flipped {
            sheetReference = sheetNow.map { ($0, 0) }
        }

        // Cuanto más larga la exposición bloqueada, más quieto hay que estar para que la foto no salga movida.
        var configuration = GuidedShutter.Configuration()
        if let params, let focal = source.photoFocalPixels {
            configuration.limitMotionBlur(exposureSeconds: params.exposureDurationSeconds, focalPixels: focal)
        }
        configuration.preferredDistance = preferred
        configuration.minimumDistance = minimumFocus.map { $0 * 1.05 }
        // La distancia de la primera foto de la sesión manda en todas las pasadas (girar, voltear, seguir tras una
        // interrupción): misma distancia, mismo enfoque y la misma focal en todas las fotos.
        shutter = GuidedShutter(dome: dome, center: estimate.center, configuration: configuration, referenceDistance: sessionDistance)
        var info = GuidedCaptureInfo.Pass(
            id: pass, flipped: flipped, center: estimate.center.vector3, radius: estimate.radius, height: estimate.height,
            tableHeight: estimate.tableHeight, targetsTotal: dome.targets.count, rotationDegrees: rotationDegrees)
        if isTurning {
            info.reach = reach.rawValue
            info.turn = turn
            info.userAzimuth = userAzimuth
        }
        if rotationDegrees != nil { info.targetIDs = dome.targets.map(\.id) }
        info.rotationMeasured = rotationMeasured
        info.sheetTurned = sheetTurned
        model.beginGuidedPass(info)
        impact.prepare()
        phase = .scanning
        let distance = "fotografíala a unos \(Int((preferred * 100).rounded())) cm"
        let fixed = String(format: "Pieza %@: unos %.0f × %.0f cm; ", size.displayName, estimate.radius * 200, estimate.height * 100) + distance
            + (isTurning ? " · giro \(turn + 1): rodéala solo por delante" : ". Rodéala despacio")
        if sheetTurned == false { notes.append("La hoja no giró con la pieza: estas fotos no cuentan para la escala de la hoja") }
        model.say(notes.isEmpty ? fixed : notes.joined(separator: ". ") + ". " + fixed, warning: !notes.isEmpty)
    }

    func pause() { if phase == .scanning { phase = .paused; source?.follow(nil) } }
    func resume() { if phase == .paused { phase = .scanning } }

    /// Segunda pasada con la pieza volteada (para la base). ARKit empieza un mundo nuevo y hay que volver a fijarla.
    func flipPart() {
        guard phase == .passComplete || phase == .review else { return }
        // Tras la pasada TrueDepth, ARKit está parado.
        if !active { activate() }
        blurryTargets = []
        sheetShift = nil
        partWasMoved = true
        pass += 1
        flipped = true
        shutter = nil
        // La óptica sigue bloqueada: misma exposición y color en las dos pasadas.
        source?.resetWorld()
        phase = .aiming
        model?.say("Voltea la pieza, apunta a ella y toca «Seguir»")
    }

    // MARK: Pasada TrueDepth y revisión

    /// Vuelve a pedir los puntos cuya foto salió movida (la pieza sigue en su sitio y ARKit en el mismo mundo).
    func repeatBlurry() {
        guard phase == .passComplete, active, shutter != nil, !blurryTargets.isEmpty else { return }
        let targets = blurryTargets
        blurryTargets = []
        model?.discardGuidedShots(pass: pass, targets: targets)
        doneInPart.subtract(targets)
        shutter?.reopen(targets)
        phase = .scanning
        model?.say("Repite \(targets.count == 1 ? "1 foto" : "\(targets.count) fotos"): sigue la cúpula")
    }

    /// Cuánto se movió la hoja desde que se empezó (solo si sigue a la vista y no se giró nada a propósito).
    private func measureSheetShift() {
        guard let reference = sheetReference, !partWasMoved, !flipped, let source else { return }
        Task {
            guard let now = await source.locateSheet() else { return }
            let d = now.center - reference.placement.center
            sheetShift = (hypot(d.x, d.z), abs(now.turnDegrees(since: reference.placement)))
        }
    }

    /// Para ARKit y abre la cámara frontal en el mismo escaneo; mientras, la pantalla explica qué hacer.
    func prepareFrontPass() {
        guard phase == .passComplete || phase == .review, canUseFront, let model else { return }
        if !frontStarted { frontGuide = FrontPassGuide(reach: reach, objectHeight: tableHeight == nil ? nil : objectHeight) }
        frontReady = false
        frontError = nil
        model.clearMessage()
        phase = .turnPhone
        deactivate()
        maskImage = nil
        voice.say("Ahora con la cámara frontal. Toca empezar y gira el teléfono: la pantalla, hacia la pieza", now: true)
        Task {
            // ARKit suelta la cámara al pausarse, pero no al instante.
            try? await Task.sleep(for: .milliseconds(400))
            // «Saltar» en ese momento: no hay que abrirla.
            guard phase == .turnPhone else { return }
            do {
                try await model.enterFrontPass()
                frontReady = true
            } catch is CancellationError {
                return
            } catch {
                frontError = "No se pudo abrir la cámara frontal: \(error.localizedDescription)"
                phase = .review
                voice.say("No se pudo abrir la cámara frontal. Mira la pantalla", now: true)
            }
        }
    }

    func startFrontPass() {
        guard phase == .turnPhone, frontReady, let model else { return }
        frontStarted = true
        lastFrontShot = Date()
        phase = .front
        model.armFrontPass()
        if let band = frontGuide.currentBand { model.camera.setRing(band.ring(flipped: false)) }
        voice.say("Gira la pantalla hacia la pieza, a un palmo de distancia. Rodéala despacio y párate un momento en cada vista", now: true)
        frontNudge?.cancel()
        frontNudge = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, self.phase == .front else { return }
                // Sin fotos nuevas un rato: se dice qué falta con la inclinación de ahora.
                let quiet = Date().timeIntervalSince(self.lastFrontShot)
                if quiet > 22, self.frontGuide.giveUpLow() {
                    self.lastFrontShot = Date()
                    if let band = self.frontGuide.currentBand { self.model?.camera.setRing(band.ring(flipped: false)) }
                    self.voice.say("Dejamos las fotos bajas. Sube un poco y mira la pieza desde arriba, en diagonal", now: true)
                } else if quiet > 7 {
                    self.voice.say(self.frontAdvice.spoken, every: 9)
                }
            }
        }
    }

    var frontAdvice: FrontPassGuide.Advice { frontGuide.advice(elevationDegrees: model?.live?.elevationDegrees ?? -20) }

    /// Una foto de la frontal quedó guardada en el escaneo.
    func frontShotStored(elevationDegrees: Double, distance: Double?) {
        guard phase == .front else { return }
        lastFrontShot = Date()
        let before = frontGuide.currentBand
        frontGuide.record(elevationDegrees: elevationDegrees, distance: distance)
        guard let band = frontGuide.currentBand else {
            notify.notificationOccurred(.success)
            voice.say(FrontPassGuide.Advice.complete.spoken, now: true)
            endFrontPass()
            return
        }
        if band != before {
            notify.notificationOccurred(.success)
            model?.camera.setRing(band.ring(flipped: false))
        }
        let advice = frontGuide.advice(elevationDegrees: elevationDegrees)
        // La distancia y el cambio de altura se dicen al momento; el «sigue rodeando», de vez en cuando.
        if case .keepGoing(_, let n) = advice {
            if n % 4 == 0 { voice.say(advice.spoken) }
        } else {
            voice.say(advice.spoken, every: 4, now: band != before)
        }
    }

    /// Cierra la cámara frontal (completa o a medias) y pasa a la revisión.
    func endFrontPass() {
        frontNudge?.cancel()
        frontNudge = nil
        model?.exitFrontPass()
        model?.clearMessage()
        phase = .review
    }

    /// Un aviso durante la pasada frontal, en voz alta.
    func speak(_ text: String) { voice.say(text, every: 5, now: true) }

    private func leaveFrontPass() {
        frontNudge?.cancel()
        frontNudge = nil
        voice.stop()
        model?.exitFrontPass()
    }

    func finish() {
        leaveFrontPass()
        source?.follow(nil)
        model?.finishScan()
        phase = .finished
        // ARKit y la cámara no hacen falta para nada más: calentaban el iPhone y gastaban batería hasta «Nuevo escaneo».
        deactivate()
        maskImage = nil
    }

    /// Descarta el escaneo en curso (fotos incluidas).
    func cancel() {
        model?.cancelScan()
        reset()
    }

    /// Lista para una pieza nueva.
    func reset() {
        // Parado un rato y quizá en otro sitio: mejor un mundo nuevo que esperar a que ARKit reconozca el de antes.
        let newWorld = pass > 1 || !active
        leaveFrontPass()
        frontGuide = FrontPassGuide()
        frontStarted = false
        blurryTargets = []
        sheetShift = nil
        sheetCheck = SheetSizeCheck()
        sheetSize = nil
        sheetSeen = false
        appearances = []
        partAdvice = nil
        shutter = nil
        pass = 1
        pendingRotation = nil
        flipped = false
        turn = 0
        partRotation = 0
        userAzimuth = nil
        doneInPart = []
        sheetReference = nil
        partWasMoved = false
        frontError = nil
        needsReanchor = false
        repeatTurn = false
        sessionDistance = nil
        hint = nil
        lastCapturedTarget = nil
        source?.unlockOptics()
        source?.follow(nil)
        // Tras la pasada TrueDepth ARKit está parado: vuelve para la pieza siguiente.
        if !active, model?.captureStyle == .guided { activate() }
        if newWorld { source?.resetWorld() }
        phase = .aiming
    }

    /// Llamada, notificación a pantalla completa, cambio de app…: al volver, ARKit puede haber empezado un mundo
    /// nuevo y mezclar poses de dos mundos en una pasada estropearía la escala y el recorte. Se cierra la pasada y se
    /// pide volver a apuntar; las fotos hechas se conservan.
    private func interrupted() {
        if phase == .passComplete || phase == .aiming {
            // Otro mundo: ni la hoja está donde estaba ni se pueden repetir fotos de la pasada anterior.
            blurryTargets = []
            sheetShift = nil
            sheetReference = nil
            guard isTurning, userAzimuth != nil else { return }
            needsReanchor = true
            source?.resetWorld()
            return
        }
        guard phase == .scanning || phase == .paused || phase == .locating else { return }
        if !captured.isEmpty { pass += 1 }
        // Girando la pieza: el arco se vuelve a situar en el mundo nuevo (la pieza no se ha girado).
        if isTurning, userAzimuth != nil {
            needsReanchor = true
            repeatTurn = true
        }
        shutter = nil
        hint = nil
        nextTarget = nil
        source?.follow(nil)
        source?.resetWorld()
        phase = .aiming
        model?.say("La cámara se interrumpió: vuelve a apuntar a la pieza y toca «Seguir». Las fotos hechas se conservan", warning: true)
    }

    /// ARKit se paró con un error (la cámara ocupada, un fallo del sistema): sin esto la pantalla se quedaba congelada.
    private func failed(_ reason: String) {
        guard active else { return }
        if phase == .scanning || phase == .paused || phase == .locating { interrupted() }
        deactivate()
        errorText = "La cámara se paró: \(reason)"
    }

    func retry() {
        errorText = nil
        deactivate()
        activate()
        source?.resetWorld()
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
            switch model.sharpnessVerdict(shot.photo) {
            case .retry(let message):
                shutter?.shotRejected()
                model.say(message, warning: true)
                return
            // Se guarda, pero al acabar la cúpula se ofrece repetirla.
            case .soft: blurryTargets.insert(target.id)
            case .ok: blurryTargets.remove(target.id)
            }
            let band = target.band
            let view = CaptureDome.direction(camera: shot.position, center: shutter?.center ?? shot.position + shot.forward * 0.3)
            try await model.storeGuidedShot(shot, target: target.id, view: view, ring: band.ring(flipped: flipped), pass: pass,
                                            photoSize: source.photoSize)
            shutter?.markCaptured(target.id, distance: distance)
            if sessionDistance == nil { sessionDistance = shutter?.referenceDistance }
            if isTurning { doneInPart.insert(target.id) }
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
            if isTurning, turn > 0 { return "Gira la pieza hacia tu derecha y toca «Seguir»" }
            if pass > 1 || (model?.shotCount ?? 0) > 0 { return "Toca «Seguir» para continuar" }
            return "Toca «Empezar»: la app hará las fotos sola"
        case .locating: return "Midiendo la pieza…"
        case .paused: return "En pausa"
        case .passComplete:
            if canTurnPart { return "Giro \(turn + 1) de \(turnsTotal) listo" }
            return flipped ? "Base completa" : skipped.isEmpty || isTurning ? "Cúpula completa" : "Lado accesible completo"
        case .turnPhone: return "Gira el teléfono"
        case .front: return frontAdvice.spoken
        case .review: return finalReview.isClean && frontError == nil ? "Escaneo completo" : "Antes de recoger la pieza"
        case .finished: return "Escaneo terminado"
        case .scanning: break
        }
        switch hint {
        case .trackingLimited?: return "Seguimiento limitado"
        case .aimAtObject?: return "Apunta a la pieza"
        case .moveCloser?: return "Acércate un poco"
        case .moveFarther?: return "Aléjate un poco"
        case .tooCloseToFocus?: return "Aléjate: tan cerca no enfoca"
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
        case .turnPhone: return "arrow.trianglehead.2.clockwise.rotate.90.camera"
        case .front: return "faceid"
        case .review: return "checklist"
        case .passComplete, .finished: return "checkmark.circle"
        case .scanning: break
        }
        switch hint {
        case .aimAtObject?: return "scope"
        case .moveCloser?: return "plus.magnifyingglass"
        case .moveFarther?, .tooCloseToFocus?: return "minus.magnifyingglass"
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
