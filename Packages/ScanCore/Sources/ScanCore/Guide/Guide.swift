import Foundation

/// One step of the usage guides. The text accepts inline Markdown (`**bold**`).
public struct GuideStep: Sendable, Identifiable, Equatable {
    public var id: String
    /// SF symbol.
    public var symbol: String
    public var title: String
    public var text: String
    public var points: [String]
    /// Highlighted notice at the foot of the step.
    public var note: String?

    public init(id: String, symbol: String, title: String, text: String, points: [String] = [], note: String? = nil) {
        self.id = id
        self.symbol = symbol
        self.title = title
        self.text = text
        self.points = points
        self.note = note
    }
}

/// Usage guides for the iPhone (scanIT) and the Mac (ReconStudio). They live here, and not in each app, so that both say
/// the same thing (the code, the link, the sheet) and to generate the Markdown copy (`scanit guide`).
public enum Guide {
    /// Version of the guides: if it changes a lot, the apps can show them once again.
    public static let version = 3

    // MARK: - iPhone

    /// - Parameter hasLiDAR: `nil` if unknown (the guide seen from the Mac or in Markdown): explains both cases.
    public static func iPhone(hasLiDAR: Bool?) -> [GuideStep] {
        let scale = switch hasLiDAR {
        case true?: "The scale comes out on its own: ARKit, with your iPhone's **LiDAR**, measures how far you move. With the **calibration sheet** under the part it is even more accurate."
        case false?: "The scale comes out on its own: ARKit measures how far you move (approx. ±1–2%, your iPhone has no LiDAR). For exact measurements, put the part on the **calibration sheet** (±0.2%)."
        case nil: "The scale comes out on its own: ARKit measures how far you move (approx. ±1–2%; better with LiDAR). For exact measurements, put the part on the **calibration sheet** (±0.2%)."
        }
        return [
            GuideStep(
                id: "start", symbol: "cube.transparent", title: "What you're going to do",
                text: "You aim at the part, move slowly around it and the app takes the photos on its own. ReconStudio, on the Mac, turns it into a 3D model in millimeters and leaves you the STL ready to print.",
                points: [
                    "Have the Mac with ReconStudio open and on the same Wi‑Fi as the iPhone.",
                    scale,
                    "About 3–5 minutes per part.",
                ]),
            GuideStep(
                id: "prepare", symbol: "lightbulb", title: "Prepare the part and the light",
                text: "Photogrammetry needs even light and a textured surface.",
                points: [
                    "Diffuse light: next to a window without direct sun, or two lamps at the sides. No flash: it moves with the phone and every photo comes out lit differently (glints that move around).",
                    "If the app warns “Low light (ISO …)”, find more light: at high ISO the texture comes out noisy and it is hard to separate the part from the background (don't scan it in the shadow of the monitor).",
                    "If it warns that the lens is dirty, wipe it with a soft cloth: a fingerprint puts a haze over every photo and is barely noticeable on screen. The warning goes away on its own.",
                    "Shiny, smooth black or transparent parts: a thin coat of matte spray (or talc). Disconnect any cables.",
                    "Put the part on a table you can walk around, with free space and a clear background.",
                    "Small or smooth parts: manual mode at 48 MP (Settings) gets more detail than guided capture (12 MP).",
                    "For maximum accuracy (±0.2%), rest it on the calibration sheet: Settings › Calibration sheet guides you to print it and measure A–B and C–D with calipers, or with a ruler (only once).",
                    "If the printer fitted the sheet to the page and it came out smaller, there is no need to reprint it: what matters is typing what A–B and C–D really measure. The app warns if its own calculation does not match.",
                    "If the base matters, lift the part off the paper on three equal risers and turn on “The part goes on risers” (Settings, or the end of the sheet assistant): the Mac cuts at their height and no paper sticks to the part. Print them from the Mac (File › **Save risers to print…**), in white so they blend into the paper, or use three equal bricks (a standard one is 9.6 mm).",
                ]),
            GuideStep(
                id: "link", symbol: "desktopcomputer", title: "Pair with the Mac",
                text: "With the link, the Mac receives each photo right away, tells you what's missing and processes the part on its own when you finish.",
                points: [
                    "Tap the Mac capsule (top left).",
                    "Type the 6-digit code that ReconStudio shows under “Wi‑Fi receiver”.",
                    "Pick your Mac from the list. It is remembered: next time it pairs on its own, with no code (the iPhone and the Mac keep a key of their own).",
                    "If the capsule says “Type the code”, a new one was generated on the Mac: enter it again.",
                    "The first time, iOS asks for permission for the camera and the local network: allow them.",
                ],
                note: "Everything travels encrypted and only over your local network. Without a Mac you can also scan and send the part later."),
            GuideStep(
                id: "aim", symbol: "viewfinder", title: "Aim and start",
                text: "Center the part in the sight: the app recognizes it and outlines it in blue, ignoring the table, the calibration sheet and whatever is around.",
                points: [
                    "If there are several objects, tap the one you want to scan. If the outline wraps the whole sheet, get a little closer: as soon as the app reads the codes on the sheet, it separates it from the part.",
                    "With the part on the sheet you will see “Calibration sheet detected”; if you haven't measured it yet, tap it to measure it.",
                    "Tap **Start**: the app measures the part and locks focus and exposure for all the photos.",
                ]),
            GuideStep(
                id: "around", symbol: "circle.dotted.and.circle", title: "Move around the part",
                text: "A dome of points appears around the part. Walk slowly around it with the phone pointing at it: when the sight passes over a point and you hold still for a moment, the photo is taken on its own (it vibrates and the point turns green).",
                points: [
                    "Follow the prompt at the top: “Move around to the right”, “Move up and look at the part”, “Slower”…",
                    "First the low ring, then the middle one and finally the high one. The yellow point is the next one.",
                    "The map at the bottom left is the dome seen from above: you are the blue point; green is what's done.",
                    "Next to it, the part appears in colored points with each photo. Where there are none, no photo has seen it yet. Tap it to see it large and turn it with your finger. It is only a sketch: hollows do not show, and the Mac makes the real model.",
                    "If the dome comes out too big or too small, **pinch it** over the camera (or use − / + next to “Dome”) until it surrounds the part with a bit of margin: that size is also the one the Mac uses to isolate the part.",
                    "Focus follows the part: it adjusts as you move closer or farther and right before each photo (exposure and color stay locked so that all the photos match).",
                    "At a desk or a table against the wall? Before **Start** choose **Half turn** or **Front only**: you photograph only what is in front of you and, at the end of each turn, you turn the part in place to your right (half a turn or a third) and tap **I've turned it**. If it is on the calibration sheet, turn the sheet with it: that way the app measures how much you turned and the sheet still counts for the scale.",
                    "The app tells you how far to shoot from according to the size of the part (so it fills a good portion of the photo) and never closer than the iPhone can focus; it meters the light on the part, not on the table, and focuses on it before each photo.",
                    "If halfway through a turn you can't reach one side, **Can't reach** › “I can't get around this side” stops asking for it; when you finish, **Turn the part and complete** photographs it by turning the part half a turn from the same spot.",
                    "**Layers** (top) shows or hides the outline, the dome, the map and the part in points. ❚❚ pauses the scan.",
                ]),
            GuideStep(
                id: "flip", symbol: "arrow.trianglehead.2.clockwise.rotate.90", title: "The base",
                text: "The face the part rests on isn't in any photo of the dome: without more photos, the Mac leaves it flat. If it isn't flat, photograph it.",
                points: [
                    "Tap **Flip**, turn the part over (remove the calibration sheet first), aim and tap **Continue**.",
                    "It is a smaller dome, just the low and middle rings.",
                    "Smooth or dark parts: there is little to join those photos to the rest with, so they rarely give shape. Three or four are enough: the Mac still assumes a flat base, but your AI can look at them.",
                    "In manual mode, choose **Flipped**. If you finish without any, the app asks.",
                ]),
            GuideStep(
                id: "alerts", symbol: "eye", title: "Watch what the Mac says",
                text: "With the link active, the card at the bottom right shows how many photos the Mac has, how much of the part has been seen well and what's missing.",
                points: [
                    "From 12 photos on, the Mac makes a 3D preview of the part, with its texture, and repeats it every few photos.",
                    "Tap it to see it large. In “What's missing”, green is a well-seen area; red, almost no photos.",
                ]),
            GuideStep(
                id: "finish", symbol: "checkmark.circle", title: "Finish (or discard)",
                text: "**Finish** closes the scan: the Mac checks the photos, reconstructs the part, scales it, crops the surroundings and notifies you with the STL ready.",
                points: [
                    "**✕** discards the scan: it deletes the photos from the iPhone (and sends the Mac's ones to the Trash).",
                    "Without a link: tray (top) › choose the scan › choose your Mac, or “Share folder (AirDrop)”.",
                    "To delete scans from the iPhone: tray › swipe one to the left, or “Select” for several. The Mac's copy is not touched.",
                    "Difficult parts: in Settings there is **manual mode**, photo by photo at 48 MP or RAW.",
                ],
                note: "You can come back to this guide with the “?” button at the top."),
        ]
    }

    // MARK: - Mac

    public static let mac: [GuideStep] = [
        GuideStep(
            id: "start", symbol: "macbook.and.iphone", title: "How it all fits together",
            text: "The iPhone captures. When you tap “Finish” on the iPhone, ReconStudio does everything on its own: it checks the photos, reconstructs the part, scales it, isolates it from the surroundings and leaves the STL ready. It lets you know with a notification.",
            points: [
                "Before the first part, File › Calibration sheet… (⇧⌘K) guides you to print it at actual size and measure it.",
                "Any scan (also one imported with ⌘I) is processed with the main button in the toolbar: **Process** (⇧⌘P).",
                "The sidebar lists the scans with their status (processing, STL ready…). To remove one: ⌘⌫ or right click › Move to Trash (with “Undo”).",
            ],
            note: "Come back to this guide whenever you like: the “?” button in the toolbar or Help › ReconStudio Guide (⌘?)."),
        GuideStep(
            id: "receive", symbol: "wifi", title: "Receive the photos from the iPhone",
            text: "At the bottom of the sidebar, “Wi‑Fi receiver” has to be on: it shows the 6-digit code.",
            points: [
                "On the iPhone: Mac capsule › type the code › choose this Mac.",
                "The ↻ button next to the code generates a new one; iPhones already paired will have to type it in.",
                "The first time, macOS asks for local network permission for ReconStudio: allow it.",
                "Without a shared Wi‑Fi: send the folder by AirDrop and import it (⌘I). A folder of loose photos also works.",
            ],
            note: "The link is encrypted and the code never travels over the network. If a scan is discarded on the iPhone, here it goes to the Trash."),
        GuideStep(
            id: "live", symbol: "dot.radiowaves.left.and.right", title: "Follow the capture live",
            text: "When an iPhone pairs it appears under “Live”: you see its camera, the dome of points and each photo as it arrives.",
            points: [
                "With 12 photos a quick 3D preview is made, and it is repeated every few new photos.",
                "Poorly seen areas turn into alerts that reach the iPhone.",
            ]),
        GuideStep(
            id: "process", symbol: "wand.and.sparkles", title: "The automatic process",
            text: "Inspector › **Processing** shows each step with its time: check photos, reconstruct, scale, isolate the part, diagnosis and STL.",
            points: [
                "“Process automatically when the capture ends” turns it on or off.",
                "The process is automatic and uses no AI or connection. With the part already processed, you can ask your AI to improve it (see “Connect your AI”).",
                "Below are the reconstruction settings (detail, masks…); “Process again” redoes it with them.",
                "**Processing again does not erase what the AI did** (nor what you corrected): the part is kept, repositioned over the new reconstruction, and it is the one that gets printed. If you prefer the new reconstruction, press “Use the new scan” in the notice or in the timeline of the AI panel; “Return here…” recovers the previous one.",
                "The part masks and its volume leave out the sheet, the table, the floor and whatever is around.",
                "With macOS 27, when it finishes reconstructing it redoes the silhouettes now knowing where the part is: it doesn't take along whatever is behind it in the same color. The first time, the Mac downloads an Apple model (about 50 MB); without it, it uses the previous method.",
                "For captures on the sheet made with an earlier version of the iPhone app, the process first recalculates the part masks (the old ones wrapped the whole sheet).",
                "With those masks, isolating the part also removes the bits of sheet that stay stuck to the base: whatever, in most photos, falls outside the part's silhouette.",
            ]),
        GuideStep(
            id: "photos", symbol: "photo.on.rectangle", title: "Check the photos",
            text: "**Photos** segment in the toolbar.",
            points: [
                "“Analyze and prune” discards blurry, blown-out or repeated photos.",
                "“Masks” overlays the part cutout on each photo.",
                "“Isolate the part” recalculates those masks so they cut out only the part (no sheet or table), looking around the already reconstructed part, and immediately removes from the mesh the bits of sheet stuck to the base. When processing again they are also used to reconstruct: just as accurate and faster.",
                "Click a photo to exclude it or include it again: what you decide by hand is respected.",
                "**Missing photos**: if something isn't seen well, press “Ask the iPhone for the missing photos” in Diagnosis (or ask your AI). On the iPhone each view appears with an image of how it should look: take three photos of each, moving a little. They are added to this scan and it is processed again. It doesn't matter if the part is no longer where it was; for the base, lay it down.",
            ]),
        GuideStep(
            id: "layers", symbol: "square.3.layers.3d", title: "Look at the layers",
            text: "In **Model**, the floating controls switch between texture, shape and coverage, and show or hide layers.",
            points: [
                "**Isolated part**: the model already cropped, without table or remnants.",
                "**Cameras** and **ARKit path**: where each photo was taken from.",
                "**Volume**: the region that is kept; **Dome**: the points that were photographed.",
                "**Coverage**: green for what was seen well; red, what needs more photos.",
            ]),
        GuideStep(
            id: "scale", symbol: "ruler", title: "The scale",
            text: "Inspector › **Scale**. All available sources are used and compared with each other.",
            points: [
                "**ARKit**: comes out on its own with guided capture, on any iPhone (approx. ±1–2%).",
                "**Calibration sheet**: enter the measured A–B and C–D and press “Detect sheet and compute scale” (±0.2% with calipers, ±0.5% with a ruler). “Checked” is the real error: the scale is recalculated setting aside two opposite markers and they are measured with it; if it comes out worse than assumed, the app shows the checked one, and a marker far from its place gives away a sheet that wasn't flat.",
                "**Sheet printed at another size**: if depth or ARKit say that A–B does not measure what was entered, the app tells you how many millimeters it should be. If nobody measured the sheet, it uses that calculated size (±1.5%) and marks it as calculated until you measure it.",
                "**LiDAR** (iPhone Pro) and **Calipers**: two points on the model and their real distance.",
                "Without LiDAR, in the iPhone's manual mode the **Stereo** button saves the depth from the two rear cameras: the Mac uses it to check the scale (it appears in the processing log), not to scale, until we know how accurate it is on your iPhone; with the sheet underneath you can see the difference.",
                "In manual mode, **volume up or down** also takes the photo (on releasing the button and with the phone already still): useful with TrueDepth, when the screen faces the part.",
                "**TrueDepth** (the Face ID front camera, any iPhone): infrared depth, like a close-range LiDAR. When you complete the dome, tap **Continue with TrueDepth** without moving the part: turn the screen toward it, a hand's width away (15–25 cm), and follow the voice (“move closer”, “move up”, “keep going around”). It's about 30 photos in the same scan; there is nothing to merge on the Mac. It's worth it for dark or smooth parts, or without the sheet; on a patterned part with the full dome it barely makes a difference.",
                "Before **Start**, the app warns if the sheet seems to be printed at a different size (measure it with a ruler: the whole scan depends on it) and if the part is smooth or dark. When you finish, it says which photos should be retaken **before moving the part**.",
                "If the sources differ by less than 0.5% they appear in green: the scale is reliable.",
                "At the top you'll see the **estimated accuracy** in mm on your part (also in the “STL ready” notice and on the iPhone).",
            ]),
        GuideStep(
            id: "stl", symbol: "printer", title: "Export for printing",
            text: "With the part processed, **Export for printing** is the main button in the toolbar (⌘E): STL or 3MF, with the scan's name, in millimeters.",
            points: [
                "**Record demo video** (the viewer's camera, or ⇧⌘D): the part turning, or how it has evolved, in 10, 20 or 30 seconds. You watch it looping before saving or sharing it.",
                "Inspector › Export: “Isolate the part” and “Rest it as it stood on the sheet” (flat on the printer bed). When you change them, the STL is remade on its own.",
                "There it also says whether the bottom is assumed flat, with a button to ask the iPhone for it, and whether the part **was on risers**, with their height.",
                "“Part accuracy”: repair the mesh, compensate the surface, fit to your caliper dimensions, straighten flat faces and holes, “Fit to the silhouettes” (compares the part with its silhouette in each photo: fills the smooth dents in shiny areas and pulls in whatever sticks out of the real part; on by default) and “Part of revolution” (cans, bottles, bushings: removes the dents photogrammetry leaves in smooth areas; on automatic only if the part is one). It is saved in the scan and goes into the STL, the 3MF and the estimate.",
                "The automatic process also leaves a copy in the session's exports folder (“Show the STL”).",
            ]),
        GuideStep(
            id: "diagnosis", symbol: "stethoscope", title: "Diagnosis and dimensions",
            text: "**Diagnosis** segment: holes, loose pieces, areas seen by few cameras and detected planes or cylinders.",
            points: [
                "If you know measurements of the part, add them under “Known dimensions”: you'll see how far off the scan is and, with “Fit to my dimensions”, the STL is corrected with them (one outer dimension and one hole are enough to separate scale and swelling).",
            ]),
        GuideStep(
            id: "reference", symbol: "checkmark.seal", title: "Check the accuracy without calipers",
            text: "File › **Save reference part to print…**: a 70 × 45 × 12 mm plate with a Ø10 hole and a Ø16 boss. Print it, scan it and compare it with its design.",
            points: [
                "Paint dots and stripes on all its faces with a marker: smooth single-color plastic has almost no texture and photogrammetry needs details.",
                "Scan it with guided capture, resting on the calibration sheet.",
                "Diagnosis › Reference part › **Compare with the design**: length, width, thickness, height, Ø of the hole, Ø of the boss and distance between axes, with their difference.",
                "The result includes your printer's error (≈ 0.1–0.2 mm). To see the whole hole, also do the pass with the part flipped.",
            ]),
        GuideStep(
            id: "ai", symbol: "sparkles", title: "Connect your AI (optional)",
            text: "Inspector › **AI** › **Connect an AI…**: copy one line into the program you already use (Claude, Codex, Gemini or another that supports MCP servers). ReconStudio is the server: there is nothing else to install and no keys to hand over.",
            points: [
                "Ask it, for example: “with scanit, look at my latest scan and rebuild the part with exact shapes; when you're done, tell me what I need to check”.",
                "The best for parts made of flat faces, cylinders and cones: the AI **draws the part with exact shapes** and named dimensions, and the app fits those dimensions to the part's outline in all the photos, to tenths of a millimeter. It measures engraved details in the photos, set face-on and with a ruler. On organic parts, it touches up the mesh (remnants, bumps, holes).",
                "**Live**: with the app open you see what it is doing, which photo it is looking at and the draft of the part changing in the viewer.",
                "**What to check**: what the AI took for granted, what isn't visible in the photos and what should be checked on the real part. “Show” points it out in the viewer.",
                "**Part measurements**: to correct it, type the right number and press “Apply”. The AI won't move again the measurements you set.",
                "**Timeline**: every change, who made it, why and how it turned out. “See how it evolved” (or the viewer's Evolution button) goes through it step by step, from the scan to the current one, with the model drafts; “What changed” paints what was added in orange and what was removed in blue. “Return here…” undoes what came after. The scanned mesh is never touched.",
                "**It can ask you for photos and measurements**: if something important isn't visible, the request reaches your iPhone; when you take them, the AI finds out on its own and carries on.",
                "The size depends on the scale: if you can, measure the sheet's A–B and C–D, or any measurement of the part, and tell the AI.",
            ],
            note: "Under “Permissions” you decide whether it can change the part and see the photos. What it looks at is sent to the service of the AI you use, with your account."),
    ]

    // MARK: - Markdown

    /// The two guides in Markdown (for the repository or to print).
    public static func markdown() -> String {
        var out = "# How to use scanIT\n\n"
        out += "Guide generated with `scanit guide` from the same texts the apps show.\n\n"
        out += section("On the iPhone (scanIT)", iPhone(hasLiDAR: nil))
        out += section("On the Mac (ReconStudio)", mac)
        return out
    }

    private static func section(_ title: String, _ steps: [GuideStep]) -> String {
        var out = "## \(title)\n\n"
        for (i, s) in steps.enumerated() {
            out += "### \(i + 1). \(s.title)\n\n\(s.text)\n\n"
            for p in s.points { out += "- \(p)\n" }
            if !s.points.isEmpty { out += "\n" }
            if let note = s.note { out += "> \(note)\n\n" }
        }
        return out
    }
}
