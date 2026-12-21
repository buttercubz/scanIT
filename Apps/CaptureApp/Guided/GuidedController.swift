import CoreGraphics
import Foundation
import Observation
import ScanCore
import UIKit
import simd

/// What changes ~30 times per second (the pose for drawing the dome). Kept apart from the controller so that only the layer
/// that uses it is redrawn, not the whole screen.
@MainActor
@Observable
final class GuidedOverlay {
    var frame: GuidedFrame?
    /// Where the camera is, for the small map: it needs far fewer drawings than the dome.
    var mapPosition: SIMD3<Double>?
    var holdProgress = 0.0
}

/// Guided capture: finds the part, draws the dome of points around it and shoots on its own at each point.
@MainActor
@Observable
final class GuidedController {
    enum Phase: Equatable {
        /// Looking for the part (live silhouette); "Start" fixes it.
        case aiming
        case locating
        case scanning
        case paused
        /// Dome complete: retake what was blurry, continue with TrueDepth, flip the part or finish.
        case passComplete
        /// TrueDepth pass: explains that the phone has to be turned around while the front camera opens.
        case turnPhone
        /// TrueDepth pass running (voice-guided: the screen faces the part).
        case front
        /// Before picking up the part: what went wrong and what can be retaken.
        case review
        /// Finished: it is syncing or already on the Mac.
        case finished
    }

    struct Layers: Equatable {
        var outline = true
        var dome = true
        var radar = true
        var points = true
    }

    weak var model: CaptureModel?
    let overlay = GuidedOverlay()
    /// ARKit or, in the simulator, the synthetic scene; the tests put theirs before `activate()`.
    var source: (any GuidedSource)?

    var phase: Phase = .aiming
    var layers = Layers()
    /// Live silhouette of the part (for the outline) and its already colored image.
    private(set) var mask: LiveObjectMask?
    private(set) var maskImage: CGImage?
    /// Image point where the part to scan is (center of the screen or wherever you tap).
    var focus = CGPoint(x: 0.5, y: 0.5)
    /// The part in colored points, as the photos so far show it; `nil` before the first one.
    private(set) var cloud: PartCloud.Points?
    @ObservationIgnored private var cloudBuilder = PartCloudBuilder()
    /// Photos waiting while the previous points are computed: they all go in together, so it never falls behind.
    @ObservationIgnored private var cloudPhotos: [PartCloudBuilder.Photo] = []
    @ObservationIgnored private var cloudBusy = false
    /// Axes of the part in each pass that shares the points.
    @ObservationIgnored private var cloudFrames: [Int: PartCloud.Frame] = [:]
    /// The part and the sheet in the first of those passes.
    @ObservationIgnored private var cloudStart: (part: SIMD3<Double>, sheet: SIMD3<Double>?)?
    /// Hint being shown: it changes at most every ~0.35 s so the text does not flicker between "still" and "move around".
    private(set) var hint: GuidedShutter.Hint?
    private var hintChangedAt: TimeInterval = 0
    /// Dome point to guide to now (highlighted on the dome and on the map).
    private(set) var nextTarget: DomeTarget?
    private(set) var trackingProblem: String?
    private(set) var lowLight = false
    /// Sensor ISO (rounded to 100), to say how little light there is.
    private(set) var iso: Int?
    /// When the user was warned that the part cannot be found: a second "Start" shortly after goes ahead anyway.
    private var blindStartAskedAt: Date?
    // MARK: Single capture
    let voice = VoiceGuide()
    var voiceEnabled = VoiceGuide.isEnabled {
        didSet { voice.enabled = voiceEnabled }
    }
    private(set) var frontGuide = FrontPassGuide()
    /// The TrueDepth pass was done (or started) in this scan.
    private(set) var frontStarted = false
    private(set) var frontReady = false
    /// Why the TrueDepth pass could not be done (shown in the review).
    private(set) var frontError: String?
    @ObservationIgnored private var frontNudge: Task<Void, Never>?
    @ObservationIgnored private var lastFrontShot = Date()
    /// Points of the pass whose photo came out not very sharp.
    private(set) var blurryTargets: Set<Int> = []
    /// How much the sheet (with the part on it) moved between the start and the end of the dome.
    private(set) var sheetShift: (meters: Double, degrees: Double)?
    /// Actual size of the printed sheet compared with its measurements (only if it clearly deviates).
    private(set) var sheetSize: Double?
    @ObservationIgnored private var sheetCheck = SheetSizeCheck()
    /// Measurements `sheetCheck` compares with: if they change (the user measured the sheet), it starts over.
    @ObservationIgnored private var sheetChecked: CalibrationSheetInfo?
    /// Advice about the part before starting (plain, dark) and whether TrueDepth would help.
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
    var undersideAdvice: String { PartAppearance.undersideAdvice(appearance) }
    /// Flipping is the next step: the bottom is missing and nothing has to be done first with the part in place.
    var flipIsNext: Bool {
        !flipped && blurryTargets.isEmpty && !canRotateForSkipped && (frontReason == nil || frontGuide.isComplete)
    }
    /// What is worth retaking from the dome, with the part still in place.
    var domeReview: CaptureReview { CaptureReview(blurry: Array(blurryTargets), shift: sheetShift) }
    var finalReview: CaptureReview {
        CaptureReview(shift: sheetShift, exposureLost: model?.exposureLostShots ?? 0, front: frontStarted ? frontGuide : nil)
    }

    /// The calibration sheet is in sight (≥ 2 markers) while aiming.
    private(set) var sheetVisible = false
    private var sheetTask: Task<Void, Never>?
    private var lensTask: Task<Void, Never>?
    /// Internal state of the shutter: it changes on every frame (30 per second), so it is not observed. What the views see
    /// (`dome`, `captured`) is copied separately only when it changes; before, the map and the dome were redrawn 30 times
    /// per second even if nothing changed.
    @ObservationIgnored private(set) var shutter: GuidedShutter? {
        didSet { syncShutterState() }
    }
    private(set) var pass = 1
    private(set) var flipped = false {
        didSet { syncShutterState() }
    }
    /// Part size (radius and height, m): it draws the dome and goes to the Mac for cropping. Adjusted by pinching or with −
    /// / + if the estimate came out large or small.
    private(set) var objectRadius = 0.05
    private(set) var objectHeight = 0.1
    /// Table height of the pass (to place the base of the part when looking for its silhouette).
    @ObservationIgnored private var tableHeight: Double?
    @ObservationIgnored private var sizeAtGestureStart: (radius: Double, height: Double)?

    /// During the pinch: scale relative to the size at the start of the gesture.
    func previewDomeScale(_ factor: Double) {
        guard shutter != nil else { return }
        let base = sizeAtGestureStart ?? (objectRadius, objectHeight)
        sizeAtGestureStart = base
        let f = min(max(factor, 0.2), 5)
        objectRadius = min(0.5, max(0.008, base.radius * f))
        objectHeight = min(1.0, max(0.01, base.height * f))
    }

    /// On release (or with − / +): it is saved in the session, which is what the Mac uses to isolate the part.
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
    /// Simulator preview (on the iPhone ARKit draws the camera).
    private(set) var simulatedPreview: CGImage?

    private var active = false
    private var maskTask: Task<Void, Never>?
    private let impact = UIImpactFeedbackGenerator(style: .rigid)
    private let notify = UINotificationFeedbackGenerator()

    private(set) var dome: CaptureDome = .standard(flipped: false)
    private(set) var captured: Set<Int> = []
    private(set) var skipped: Set<Int> = []
    /// What is left of the pass without turning (ids of its dome): after "Turn the part" it is photographed from the same
    /// side.
    @ObservationIgnored private var pendingRotation: (dome: CaptureDome, missing: [Int])?

    // MARK: Capture without moving around the part

    /// How far you can move around the part where it is. Without a full turn, the reachable arc is photographed and the
    /// part is turned on the table (with the sheet underneath, if there is one) between passes, without moving from your
    /// spot.
    var reach: CaptureDome.Reach = CaptureDome.Reach(rawValue: UserDefaults.standard.string(forKey: "captureReach") ?? "") ?? .full {
        didSet { UserDefaults.standard.set(reach.rawValue, forKey: "captureReach") }
    }
    /// The reach can be chosen before the first photo.
    var canChooseReach: Bool { phase == .aiming && pass == 1 && (model?.shotCount ?? 0) == 0 }
    /// Current turn (0 = the part as it was) and how much it has been turned in total relative to the first pass (degrees).
    private(set) var turn = 0
    @ObservationIgnored private var partRotation = 0.0
    /// Heading (ARKit world) from which the photos are taken: the center of the reachable arc.
    @ObservationIgnored private var userAzimuth: Double?
    /// Points of the whole dome (of the part) already photographed in any turn.
    private(set) var doneInPart: Set<Int> = []
    /// The sheet at the start (and the turn the part had then): use it to measure how much it was really turned.
    @ObservationIgnored private var sheetReference: (placement: SheetPlacement, partRotation: Double)?
    /// The part (and the sheet with it) was turned or flipped on purpose: the sheet not being where it was is not a fault.
    @ObservationIgnored private var partWasMoved = false
    /// ARKit started a new world in the middle of the turns: the arc has to be placed again.
    @ObservationIgnored private var needsReanchor = false
    /// The next pass goes on with the part as it was (no other turn has been requested).
    @ObservationIgnored private var repeatTurn = false
    /// Distance of the session's first photo (m): all passes ask for it.
    @ObservationIgnored private var sessionDistance: Double?

    var isTurning: Bool { reach != .full && !flipped }
    /// What is left of the whole part (not counting the bottom side).
    var remainingInPart: Int { CaptureDome.standard().targets.count - doneInPart.count }
    /// With all turns done no more are asked for: what is left are points that were skipped.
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
        voice.say(canTurnPart ? "Turn done. Look at the screen" : "Done. Look at the screen", now: true)
        if canTurnPart {
            let done = "Turn \(turn + 1) done"
            model?.say("\(done): \(remainingInPart) points left. \(turnInstruction)")
            announce(done)
            return
        }
        let done = flipped ? "Bottom complete" : skipped.isEmpty || isTurning ? "Dome complete" : "Reachable side complete"
        model?.say(flipped ? done : skipped.isEmpty ? "\(done): \(captured.count) photos"
                   : "\(done): \(captured.count) photos, \(skipped.count) skipped")
        announce(done)
    }

    /// "I can't reach this point": the next one stops being asked for.
    func skipNext() {
        guard let id = nextTarget?.id, shutter != nil else { return }
        applySkip([id])
    }

    /// "I can't get around this side": all pending points on that side (±60°, all heights).
    func skipSide() {
        guard let target = nextTarget, let side = shutter?.side(around: target.azimuthDegrees) else { return }
        applySkip(side)
    }

    private func applySkip(_ ids: Set<Int>) {
        shutter?.skip(ids)
        nextTarget = nil
        model?.updateGuidedSkipped(pass: pass, skipped: Array(skipped).sorted())
        if shutter?.isComplete == true { completePass() }
        else { model?.say("Skipped \(skipped.count): when you finish you can turn the part to photograph that side from here") }
    }

    /// Points skipped in a normal pass: the part can be turned half a turn and they can be completed from the same spot.
    var canRotateForSkipped: Bool { !flipped && !skipped.isEmpty }

    /// Turn the part half a turn and photograph what was missing from the same side. With the sheet underneath, it is
    /// better to turn the sheet with the part on it: the turn is measured with it and the sheet remains valid for the
    /// scale.
    func rotatePart() {
        guard phase == .passComplete, canRotateForSkipped, let shutter else { return }
        pendingRotation = (shutter.dome, Array(skipped).sorted())
        partWasMoved = true
        pass += 1
        self.shutter = nil
        phase = .aiming
        model?.say("Turn the part half a turn without moving it from its spot (if it's on the sheet, turn the sheet with it), aim and tap “Continue”")
    }

    /// Next turn: the part is turned in place by whatever the reach says and the reachable arc is photographed again.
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
        let amount = reach == .half ? "half a turn" : "a third of a turn (120°)"
        return "Turn the part \(amount) to your right without moving it from its spot"
            + (sheetReference != nil ? " (turn the sheet with it)" : "") + ", aim and tap “Continue”"
    }
    var isSimulated: Bool { source?.arSession == nil }

    // MARK: Life cycle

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
            model?.guidedVideo = source.video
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

    /// Part silhouette about 3 times per second (Vision on the Neural Engine; in the simulator, the scene).
    private func startMaskLoop() {
        maskTask?.cancel()
        maskTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, let source = self.source else { return }
                // With a hot iPhone, the outline is refreshed less often (Vision competes with ARKit and the photo).
                self.updatePace()
                let interval = self.pace.outline
                // Only when it is visible: with the scan finished it kept looking for the part three times per second.
                let looking = self.phase == .aiming || self.phase == .scanning || self.phase == .paused || self.phase == .locating
                if interval == nil, self.maskImage != nil { self.maskImage = nil }
                if looking, interval != nil, self.layers.outline || self.phase == .aiming {
                    // With the part fixed, look around its cylinder; while aiming, around the last silhouette if it is
                    // still under the focus point (if not, search the whole image again).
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
                try? await Task.sleep(for: .seconds(interval ?? 1))
            }
        }
    }

    /// What is only for looking at goes at the pace the temperature allows, and the live view only if a Mac is listening.
    private func updatePace() {
        let thermal = ProcessInfo.processInfo.thermalState
        let next = CapturePace(thermal: thermal, aiming: phase != .scanning)
        if next != pace { pace = next }
        source?.previewInterval = isSimulated ? 0.12 : model?.wantsPreview == true ? pace.preview : nil
        if thermal == .critical, phase == .scanning, !warnedHot {
            warnedHot = true
            model?.say("The iPhone is very hot: tap pause and let it cool down for a minute, away from the sun", warning: true)
        } else if thermal.rawValue <= ProcessInfo.ThermalState.fair.rawValue {
            warnedHot = false
        }
    }
    @ObservationIgnored private var pace = CapturePace(thermal: .nominal, aiming: true)
    @ObservationIgnored private var warnedHot = false
    @ObservationIgnored private var lastDomeTime = 0.0
    @ObservationIgnored private var lastMapTime = 0.0

    /// Looks for the calibration sheet once per second while aiming (before starting or continuing).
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
                        if info != self.sheetChecked { (self.sheetChecked, self.sheetCheck) = (info, SheetSizeCheck()) }
                        self.sheetCheck.add(world: await source.sheetMarkersInWorld(), nominal: CalibrationSheet.centers(
                            measuredHorizontal: info?.measuredHorizontalMillimeters, measuredVertical: info?.measuredVerticalMillimeters))
                        let size: Double? = if case .wrongSize(let s) = self.sheetCheck.verdict { (s * 100).rounded() / 100 } else { nil }
                        if size != self.sheetSize {
                            self.sheetSize = size
                            let calculated = size.map { (info ?? CalibrationSheetInfo()).resized(by: $0) }
                            self.model?.calculatedSheet = calculated.flatMap { (try? $0.validate()) == nil ? nil : $0 }
                        }
                    }
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// Checks whether the lens is dirty while aiming: every second until it proves clean and then every six. Once scanning,
    /// the photos themselves tell (`MaskWorker`).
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

    // MARK: Steps

    /// Fixes the part and starts photographing.
    func begin() async {
        guard let model, let source, phase == .aiming else { return }
        phase = .locating
        var estimate: ObjectLocator.Estimate?
        var notes: [String] = []
        // The sheet (if it is in sight) says better than anything where the table is, and on turns, how much it was really turned.
        let sheetNow = sheetVisible || !flipped ? await source.locateSheet(size: model.sheetProfile ?? CalibrationSheetInfo()) : nil
        if let mask { estimate = await source.locateObject(mask: mask, sheet: sheetNow) }
        // The calibration sheet says where the table is (and, if the part was not seen, where it is: in its box). Without a
        // table, the Mac does not know where to cut the base and the sheet ends up inside the STL.
        if estimate?.tableHeight == nil, let sheet = sheetNow {
            if let e = estimate {
                let height = max(0.01, e.center.y + e.height / 2 - sheet.tableHeight)
                estimate = ObjectLocator.Estimate(center: SIMD3(e.center.x, sheet.tableHeight + height / 2, e.center.z),
                                                  radius: e.radius, height: height, tableHeight: sheet.tableHeight)
            } else {
                estimate = ObjectLocator.Estimate(center: SIMD3(sheet.center.x, sheet.tableHeight + 0.05, sheet.center.z),
                                                  radius: 0.06, height: 0.1, tableHeight: sheet.tableHeight)
                notes.append("Part located by the sheet (in its box)")
            }
        }
        if estimate == nil {
            // Do not start blind: before, the part was assumed to be "at 30 cm" and, without a table, the Mac's crop
            // failed.
            if let asked = blindStartAskedAt, Date().timeIntervalSince(asked) < 30, let frame = overlay.frame {
                estimate = ObjectLocator.Estimate(center: frame.position + frame.forward * 0.3, radius: 0.05, height: 0.1, tableHeight: nil)
                notes.append("Part assumed at 30 cm: the Mac's crop may fail")
            } else {
                blindStartAskedAt = Date()
                phase = .aiming
                model.say("I can't find the part: tap it on the screen, move closer or give it more light (or put it on the sheet). To start anyway, press “Start” again",
                          warning: true)
                return
            }
        }
        guard let estimate else {
            phase = .aiming
            return
        }
        // Only once the part has been found: before, a "Start" that did not find it left an empty scan behind.
        do {
            if model.folder == nil { try model.newSession(guided: true) }
        } catch {
            errorText = error.localizedDescription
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
                notes.append(String(format: "Very little light (ISO %.0f): noisy texture; better next to a window or with a lamp, no flash", params.iso))
            }
        }
        // How far: the part should fill a good portion of the photo without getting closer than the iPhone can focus.
        let focal = source.photoFocalPixels ?? 2800
        let short = Double(source.photoSize.map { min($0.width, $0.height) } ?? 3024)
        let fieldOfView = 2 * atan(short / 2 / focal)
        let minimumFocus = source.minimumFocusDistance
        let preferred = CaptureFraming.preferredDistance(radius: estimate.radius, height: estimate.height, fieldOfView: fieldOfView,
                                                         minimumFocus: minimumFocus)
        let size = CaptureFraming.size(radius: estimate.radius, height: estimate.height)
        let fill = CaptureFraming.fill(radius: estimate.radius, height: estimate.height, distance: preferred, fieldOfView: fieldOfView)
        // Small part (or one that is hard to make out): at 12 MP (ARKit's maximum), taking up little of the photo, detail
        // is lost.
        if (size == .small && fill < 0.45) || notes.contains(where: { $0.hasPrefix("Part located by the sheet") }) {
            notes.append("Small part: at \(Int((preferred * 100).rounded())) cm (the closest the iPhone focuses) it takes up little of the photo; manual mode at 48 MP (Settings) captures more detail")
        }
        objectRadius = estimate.radius
        objectHeight = estimate.height
        tableHeight = estimate.tableHeight

        // Which dome points are due in this pass.
        var dome = CaptureDome.standard(flipped: flipped)
        var rotationDegrees: Double?
        var rotationMeasured: Bool?
        var sheetTurned: Bool?
        let cameraAzimuth = overlay.frame.map { CaptureDome.direction(camera: $0.position, center: estimate.center).azimuthDegrees }
        /// Actual turn measured with the sheet (if it turned with the part), or `nil`.
        func measuredTurn(nominal: Double) -> Double? {
            guard let reference = sheetReference, let sheetNow else { return nil }
            let turned = sheetNow.turnDegrees(since: reference.placement)
            // The sheet did not move: the part was turned on it (the sheet is no longer valid for the scale in this pass).
            guard abs(turned) > 15 else { sheetTurned = false; return nil }
            sheetTurned = true
            rotationMeasured = true
            // The measured value, in the turn closest to what was asked.
            return nominal + CaptureDome.signedAzimuthDelta(from: nominal - reference.partRotation, to: turned)
        }
        if let rotation = pendingRotation {
            // After "I can't get around this side": only what was missing, turned half a turn (or whatever the sheet says).
            pendingRotation = nil
            let angle = measuredTurn(nominal: 180) ?? 180
            rotationDegrees = angle
            dome = rotation.dome.rotated(keeping: rotation.missing, byDegrees: angle)
        } else if isTurning {
            if userAzimuth == nil {
                // First pass: the reachable arc is centered where the photographer is.
                userAzimuth = cameraAzimuth ?? 0
                partRotation = 0
                doneInPart = []
                sheetReference = sheetNow.map { ($0, 0) }
            } else {
                if needsReanchor, let now = cameraAzimuth, let before = userAzimuth {
                    // New world after an interruption: the arc stays in front of the photographer and the part did not
                    // turn.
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
                model.say("The full turn is already photographed")
                return
            }
        } else if turn == 0, !flipped {
            sheetReference = sheetNow.map { ($0, 0) }
        }

        // The longer the locked exposure, the stiller you have to be so the photo does not come out blurry.
        var configuration = GuidedShutter.Configuration()
        if let params, let focal = source.photoFocalPixels {
            configuration.limitMotionBlur(exposureSeconds: params.exposureDurationSeconds, focalPixels: focal)
        }
        configuration.preferredDistance = preferred
        configuration.minimumDistance = minimumFocus.map { $0 * 1.05 }
        // The distance of the session's first photo rules all passes (turn, flip, continue after an interruption): same
        // distance, same focus and the same focal length in all photos.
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
        beginCloud(center: estimate.center, turned: rotationDegrees ?? 0, sheet: sheetNow?.center, sheetTurned: sheetTurned)
        impact.prepare()
        phase = .scanning
        let distance = "photograph it from about \(Int((preferred * 100).rounded())) cm"
        let fixed = String(format: "The part is %@: about %.0f × %.0f cm; ", size.displayName, estimate.radius * 200, estimate.height * 100) + distance
            + (isTurning ? " · turn \(turn + 1): move around it from the front only" : ". Move around it slowly")
        if sheetTurned == false { notes.append("The sheet didn't turn with the part: these photos don't count toward the sheet's scale") }
        model.say(notes.isEmpty ? fixed : notes.joined(separator: ". ") + ". " + fixed, warning: !notes.isEmpty)
    }

    func pause() { if phase == .scanning { phase = .paused; source?.follow(nil) } }
    func resume() { if phase == .paused { phase = .scanning } }

    /// Second pass with the part flipped (for the bottom). ARKit starts a new world and it has to be fixed again.
    func flipPart() {
        guard phase == .passComplete || phase == .review else { return }
        // After the TrueDepth pass, ARKit is stopped.
        if !active { activate() }
        blurryTargets = []
        sheetShift = nil
        partWasMoved = true
        pass += 1
        flipped = true
        shutter = nil
        // The optics stay locked: same exposure and color in both passes.
        source?.resetWorld()
        phase = .aiming
        model?.say("Flip the part, point at it and tap “Continue”")
    }

    // MARK: TrueDepth pass and review

    /// Asks again for the points whose photo came out blurry (the part is still in place and ARKit in the same world).
    func repeatBlurry() {
        guard phase == .passComplete, active, shutter != nil, !blurryTargets.isEmpty else { return }
        let targets = blurryTargets
        blurryTargets = []
        model?.discardGuidedShots(pass: pass, targets: targets)
        doneInPart.subtract(targets)
        shutter?.reopen(targets)
        phase = .scanning
        model?.say("Retake \(targets.count == 1 ? "1 photo" : "\(targets.count) photos"): follow the dome")
    }

    /// How much the sheet has moved since the start (only if it is still in sight and nothing was turned on purpose).
    private func measureSheetShift() {
        guard let reference = sheetReference, !partWasMoved, !flipped, let source else { return }
        Task {
            guard let now = await source.locateSheet(size: model?.sheetProfile ?? CalibrationSheetInfo()) else { return }
            let d = now.center - reference.placement.center
            sheetShift = (hypot(d.x, d.z), abs(now.turnDegrees(since: reference.placement)))
        }
    }

    /// Stops ARKit and opens the front camera in the same scan; meanwhile, the screen explains what to do.
    func prepareFrontPass() {
        guard phase == .passComplete || phase == .review, canUseFront, let model else { return }
        if !frontStarted { frontGuide = FrontPassGuide(reach: reach, objectHeight: tableHeight == nil ? nil : objectHeight) }
        frontReady = false
        frontError = nil
        model.clearMessage()
        phase = .turnPhone
        deactivate()
        maskImage = nil
        voice.say("Now with the front camera. Tap start and turn the phone around: screen toward the part", now: true)
        Task {
            // ARKit releases the camera when paused, but not instantly.
            try? await Task.sleep(for: .milliseconds(400))
            // "Skip" at that moment: it must not be opened.
            guard phase == .turnPhone else { return }
            do {
                try await model.enterFrontPass()
                frontReady = true
            } catch is CancellationError {
                return
            } catch {
                frontError = "Couldn't open the front camera: \(error.localizedDescription)"
                phase = .review
                voice.say("Couldn't open the front camera. Look at the screen", now: true)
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
        voice.say("Turn the screen toward the part, a hand's width away. Move around it slowly and pause at each view", now: true)
        frontNudge?.cancel()
        frontNudge = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, self.phase == .front else { return }
                // No new photos for a while: say what is missing at the current tilt.
                let quiet = Date().timeIntervalSince(self.lastFrontShot)
                if quiet > 22, self.frontGuide.giveUpLow() {
                    self.lastFrontShot = Date()
                    if let band = self.frontGuide.currentBand { self.model?.camera.setRing(band.ring(flipped: false)) }
                    self.voice.say("The low photos are still missing. Move up a bit and look at the part from above, diagonally", now: true)
                } else if quiet > 7 {
                    self.voice.say(self.frontAdvice.spoken, every: 9)
                }
            }
        }
    }

    var frontAdvice: FrontPassGuide.Advice { frontGuide.advice(elevationDegrees: model?.live?.elevationDegrees ?? -20) }

    /// A front-camera photo was saved in the scan.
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
        // Distance and height changes are said immediately; "keep going around", once in a while.
        if case .keepGoing(_, let n) = advice {
            if n % 4 == 0 { voice.say(advice.spoken) }
        } else {
            voice.say(advice.spoken, every: 4, now: band != before)
        }
    }

    /// Closes the front camera (complete or half done) and moves on to the review.
    func endFrontPass() {
        frontNudge?.cancel()
        frontNudge = nil
        model?.exitFrontPass()
        model?.clearMessage()
        phase = .review
    }

    /// A notice during the front pass, spoken aloud.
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
        // ARKit and the camera are not needed for anything else: they heated the iPhone and drained the battery until "New
        // scan".
        deactivate()
        maskImage = nil
    }

    /// Discards the current scan (photos included).
    func cancel() {
        model?.cancelScan()
        reset()
    }

    /// Ready for a new part.
    func reset() {
        // Stopped for a while and maybe somewhere else: a new world is better than waiting for ARKit to recognize the
        // previous one.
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
        resetCloud()
        sessionDistance = nil
        hint = nil
        lastCapturedTarget = nil
        source?.unlockOptics()
        source?.follow(nil)
        // After the TrueDepth pass ARKit is stopped: it comes back for the next part.
        if !active, model?.captureStyle == .guided { activate() }
        if newWorld { source?.resetWorld() }
        phase = .aiming
    }

    /// A call, a full-screen notification, switching apps…: on return, ARKit may have started a new world, and mixing poses
    /// from two worlds in one pass would ruin the scale and the crop. The pass is closed and the user is asked to aim
    /// again; the photos already taken are kept.
    private func interrupted() {
        if phase == .passComplete || phase == .aiming {
            // Another world: neither is the sheet where it was nor can photos from the previous pass be retaken.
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
        // Turning the part: the arc is placed again in the new world (the part has not been turned).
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
        model?.say("The camera was interrupted: point at the part again and tap “Continue”. The photos already taken are kept", warning: true)
    }

    /// ARKit stopped with an error (camera busy, a system failure): without this the screen stayed frozen.
    private func failed(_ reason: String) {
        guard active else { return }
        if phase == .scanning || phase == .paused || phase == .locating { interrupted() }
        deactivate()
        errorText = "The camera stopped: \(reason)"
    }

    func retry() {
        errorText = nil
        deactivate()
        activate()
        source?.resetWorld()
    }

    /// Aspect ratio (width / height) of the camera's portrait image.
    var frameAspect: Double { mask.map { Double($0.width) / Double($0.height) } ?? 0.75 }

    // MARK: Frames and shutter

    private func handle(_ frame: GuidedFrame) {
        if frame.time - lastDomeTime >= pace.dome * 0.9 || frame.time < lastDomeTime {
            lastDomeTime = frame.time
            overlay.frame = frame
        }
        if frame.time - lastMapTime >= pace.map || frame.time < lastMapTime {
            lastMapTime = frame.time
            overlay.mapPosition = frame.position
        }
        // Only if it changes: every assignment (even of the same value) redraws whatever reads it.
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

    /// Distance to the part at which it was last focused: moving 10% closer or farther refocuses (the view looks sharp
    /// while moving around the part, not only in the photo).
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
            // Focus right before each photo, at the center of the part.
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
            // It is saved, but when the dome is finished, retaking it is offered.
            case .soft: blurryTargets.insert(target.id)
            case .ok: blurryTargets.remove(target.id)
            }
            let band = target.band
            let view = CaptureDome.direction(camera: shot.position, center: shutter?.center ?? shot.position + shot.forward * 0.3)
            try await model.storeGuidedShot(shot, target: target.id, view: view, ring: band.ring(flipped: flipped), pass: pass,
                                            photoSize: source.photoSize)
            if let mask = shot.mask, let image = shot.photo.previewImage, let k = shot.photo.intrinsics {
                let camera = ShotCamera(cameraToWorld: shot.transform.double, intrinsics: k, size: shot.photo.uprightSize)
                addToCloud(target: target.id, pass: pass, camera: camera, image: image, mask: mask)
            }
            shutter?.markCaptured(target.id, distance: distance)
            if sessionDistance == nil { sessionDistance = shutter?.referenceDistance }
            if isTurning { doneInPart.insert(target.id) }
            lastCapturedTarget = target.id
            impact.impactOccurred()
            announce("Photo \(captured.count) of \(dome.targets.count)")
            refineCenter()
            let progress = dome.progress(of: band, captured: captured)
            if shutter?.isComplete == true {
                completePass()
            } else if progress.done == progress.total {
                notify.notificationOccurred(.success)
                model.say("\(band.displayName.lowercased()) ring complete · now higher")
            } else {
                model.say("\(captured.count) of \(dome.targets.count)")
            }
        } catch {
            shutter?.shotRejected()
            model.say(error.localizedDescription, warning: true)
        }
    }

    // MARK: The part in points

    /// Each world of ARKit starts its own points; turning the part goes on with the same ones.
    private func beginCloud(center: SIMD3<Double>, turned: Double, sheet: SIMD3<Double>?, sheetTurned: Bool?) {
        guard turned != 0, let start = cloudStart else {
            resetCloud()
            cloudStart = (center, sheet)
            cloudFrames[pass] = PartCloud.Frame(anchor: center)
            return
        }
        // The sheet is placed much better than the part, if it was turned with it.
        if sheetTurned == true, let sheet, let before = start.sheet {
            cloudFrames[pass] = PartCloud.Frame(anchor: sheet, place: before - start.part, turned: turned)
        } else {
            cloudFrames[pass] = PartCloud.Frame(anchor: center, turned: turned)
        }
    }

    private func resetCloud() {
        cloud = nil
        cloudBuilder = PartCloudBuilder()
        cloudPhotos = []
        cloudBusy = false
        cloudFrames = [:]
        cloudStart = nil
    }

    /// A photo with its silhouette. It costs a few hundredths of a second per photo, off the main thread.
    func addToCloud(target: Int, pass: Int, camera: ShotCamera, image: CGImage, mask: LiveObjectMask) {
        guard layers.points, pace.points, let frame = cloudFrames[pass] else { return }
        cloudPhotos.append(.init(id: target, camera: frame.camera(camera), image: image, mask: mask))
        guard !cloudBusy else { return }
        cloudBusy = true
        let builder = cloudBuilder, center = SIMD3<Float>(frame.point(shutter?.center ?? frame.anchor)), radius = Float(objectRadius)
        Task(priority: .utility) { [weak self] in
            while let self, self.cloudBuilder === builder, !self.cloudPhotos.isEmpty {
                let photos = self.cloudPhotos
                self.cloudPhotos = []
                let points = await builder.add(photos, guess: (center, radius))
                // Another part, or another world, in the meantime.
                guard self.cloudBuilder === builder else { return }
                if !points.isEmpty { self.cloud = points }
            }
            if let self, self.cloudBuilder === builder { self.cloudBusy = false }
        }
    }

    /// Where the camera is seen from, in the axes of the part, to draw the points as the part looks right now.
    var cloudDirection: SIMD3<Float> {
        guard let position = overlay.mapPosition, let center = shutter?.center else { return SIMD3(0, 0.4, 1) }
        return SIMD3<Float>((cloudFrames[pass] ?? .init(anchor: center)).direction(position - center))
    }

    /// VoiceOver: the photo is taken automatically, so it is announced.
    private func announce(_ text: String) {
        guard UIAccessibility.isVoiceOverRunning else { return }
        AccessibilityNotification.Announcement(text).post()
    }

    /// With the photos already taken, the intersection of the optical axes refines where the part really is.
    private func refineCenter() {
        guard let shutter, let model else { return }
        let rays = model.guidedRays(pass: pass)
        if let center = ObjectLocator.refinedCenter(initial: shutter.center, rays: rays, tableHeight: tableHeight),
           simd_length(center - shutter.center) > 0.003 {
            self.shutter?.center = center
            model.updateGuidedCenter(pass: pass, center: center)
        }
    }

    /// Hints shown immediately (they do not wait for the text refresh rate).
    private static func urgent(_ hint: GuidedShutter.Hint) -> Bool {
        switch hint {
        case .trackingLimited, .aimAtObject, .complete: true
        default: false
        }
    }

    // MARK: Texts

    var hintText: String {
        if let trackingProblem, phase == .scanning || phase == .aiming { return trackingProblem }
        switch phase {
        case .aiming:
            if mask == nil { return flipped ? "Point at the flipped part" : "Point at the part" }
            if flipped { return "Tap “Continue” to photograph the bottom" }
            if isTurning, turn > 0 { return "Turn the part to your right and tap “Continue”" }
            if pass > 1 || (model?.shotCount ?? 0) > 0 { return "Tap “Continue” to go on" }
            return "Tap “Start”: the app will take the photos on its own"
        case .locating: return "Measuring the part…"
        case .paused: return "Paused"
        case .passComplete:
            if canTurnPart { return "Turn \(turn + 1) of \(turnsTotal) done" }
            return flipped ? "Bottom complete" : skipped.isEmpty || isTurning ? "Dome complete" : "Reachable side complete"
        case .turnPhone: return "Turn the phone around"
        case .front: return frontAdvice.spoken
        case .review: return finalReview.isClean && frontError == nil ? "Scan complete" : "Before you pick up the part"
        case .finished: return "Scan finished"
        case .scanning: break
        }
        switch hint {
        case .trackingLimited?: return "Limited tracking"
        case .aimAtObject?: return "Point at the part"
        case .moveCloser?: return "Move a bit closer"
        case .moveFarther?: return "Move a bit farther"
        case .tooCloseToFocus?: return "Move back: it can't focus this close"
        case .slowDown?: return "Slower"
        case .holdSteady?: return "Hold still…"
        case .move(let h, let v)?:
            if v > 12 { return "Move up and look at the part" }
            if v < -12 { return "Move down a bit" }
            return h >= 0 ? "Move around to the right" : "Move around to the left"
        case .complete?: return "Dome complete"
        case nil: return "Move around the part slowly"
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
