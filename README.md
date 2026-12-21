# scanIT

**Turn a real object into a part you can 3D print, with an iPhone, a Mac and the AI of your choice.**

scanIT is two native Swift apps and a command line tool:

- **CaptureApp** (iPhone) guides you around the object and takes the photos on its own.
- **ReconStudio** (Mac) receives them live, reconstructs the object, works out its real size in millimeters, isolates it from the
  table and leaves an STL or 3MF ready for the slicer.
- **An MCP server** built into ReconStudio lets any AI that speaks [MCP](https://modelcontextprotocol.io) (Claude, Codex, Gemini…)
  look at the part, measure it in the photos, repair it or rebuild it with exact shapes, while you watch in the app.

No 3D scanner, no turntable, no cloud service and no API keys inside the app. The aim is not metrology: it is a model as close to the
real object as a phone allows, that a person can finish with a few quick corrections.

<p align="center">
  <img src="docs/images/blower-turn.gif" width="720" alt="A handheld blower turning, twice: on the left the dented reconstruction from the photos, on the right the same part rebuilt with flat faces and sharp edges">
</p>

| Photo | Segmentation | Point cloud | Reconstruction | Polished over MCP |
|:---:|:---:|:---:|:---:|:---:|
| <img src="docs/images/blower-1-photo.jpg" width="160" alt="Photo of a black handheld blower on the calibration sheet"> | <img src="docs/images/blower-2-segmentation.jpg" width="160" alt="The blower outlined in blue, with the rest dimmed"> | <img src="docs/images/blower-3-cloud.jpg" width="160" alt="Sparse point cloud, mostly on the printed codes"> | <img src="docs/images/blower-4-reconstructed-clay.jpg" width="160" alt="Reconstructed blower with soft edges and dents"> | <img src="docs/images/blower-5-polished-clay.jpg" width="160" alt="Rebuilt blower with flat faces, sharp edges and engraved lines"> |
| <img src="docs/images/can-1-photo.jpg" width="160" alt="Photo of an aerosol can on the calibration sheet"> | <img src="docs/images/can-2-segmentation.jpg" width="160" alt="The can outlined in blue"> | <img src="docs/images/can-3-cloud.jpg" width="160" alt="Point cloud of the can's label"> | <img src="docs/images/can-4-reconstructed-clay.jpg" width="160" alt="Reconstructed can with a dented surface and a lumpy cap"> | <img src="docs/images/can-5-polished-clay.jpg" width="160" alt="Rebuilt can, smooth and round, with a clean nozzle"> |
| <img src="docs/images/lever-1-photo.jpg" width="160" alt="Photo of a black brake lever on the calibration sheet"> | <img src="docs/images/lever-2-segmentation.jpg" width="160" alt="The lever outlined in blue"> | <img src="docs/images/lever-3-cloud.jpg" width="160" alt="Point cloud with hardly any point on the lever"> | <img src="docs/images/lever-4-reconstructed-clay.jpg" width="160" alt="Reconstructed lever still joined to the sheet"> | <img src="docs/images/lever-5-polished-clay.jpg" width="160" alt="Rebuilt lever, clean and separate from the sheet"> |

*Three real scans made with an iPhone 15 Plus (no LiDAR). Every image in a row is drawn from the position of the same photo.*
[How each one evolved ↓](#from-photo-to-part-three-real-examples)

---

## Contents

1. [What to expect](#what-to-expect)
2. [From photo to part: three real examples](#from-photo-to-part-three-real-examples)
3. [Quick start](#quick-start)
4. [Architecture](#architecture)
5. [Capture on the iPhone](#capture-on-the-iphone)
6. [Live link](#live-link)
7. [Processing on the Mac](#processing-on-the-mac)
8. [Real size: where the millimeters come from](#real-size-where-the-millimeters-come-from)
9. [Preparing the part for printing](#preparing-the-part-for-printing)
10. [Diagnosis](#diagnosis)
11. [The MCP server](#the-mcp-server)
12. [ReconStudio, the Mac app](#reconstudio-the-mac-app)
13. [Command line](#command-line)
14. [Building and testing](#building-and-testing)
15. [Validation](#validation)
16. [Limits and open issues](#limits-and-open-issues)
17. [Privacy and security](#privacy-and-security)
18. [Map of the code](#map-of-the-code)

More documents: the step-by-step [user guide](docs/GUIDE.md) (the same text the apps show), the
[engineering log](docs/ENGINEERING_LOG.md) with every problem found and how it was solved, and the calibration sheet to print
([A4](docs/calibration-sheet-A4.pdf), [Letter](docs/calibration-sheet-letter.pdf)).

---

## What to expect

- **Any recent iPhone works.** LiDAR (Pro models) and TrueDepth (the Face ID camera) help when they are there; neither is required.
- **A scan takes about 3–5 minutes** to capture and a few more to process on an Apple silicon Mac.
- **The size** comes from a printed calibration sheet (around ±0.2–0.5% when you measure your print), from depth sensors (±0.5%) or
  from ARKit's own tracking (±1.5%, with nothing to print).
- **The shape** photogrammetry gives is good on textured objects and poor on shiny, smooth or black ones: dents, soft edges, bits of
  table stuck to the base. That is what the MCP server is for: an AI can rebuild a manufactured object with flat faces, true cylinders and
  named dimensions, fitted to the outline of the object in your photos.
- **You keep control.** The reconstruction is never modified; everything done on top can be seen on a timeline and undone.

---

## From photo to part: three real examples

All three parts were photographed at home with an iPhone 15 Plus on the calibration sheet, reconstructed by ReconStudio and then
finished by Claude Code connected to scanIT over MCP. They are hard cases on purpose: two glossy black objects and a printed
aluminum can.

**1. Photo.** The iPhone locks focus, exposure and white balance, and takes the photos by itself as you move around.

**2. Segmentation.** Each photo is separated into *part* and *everything else*. Vision tends to take the sheet and the part on top of it
as a single object, so scanIT uses the codes printed on the sheet and, once there is a model, its projection in each photo, to keep
only the part.

**3. Point cloud.** RealityKit finds points that repeat across photos and works out where each camera was. Look at the blower and the
lever: nearly all the points are on the printed codes. A glossy black surface offers nothing to match, and that is exactly why their
raw surface comes out dented.

**4. Reconstruction.** The mesh, isolated from the table and in millimeters. The colors look right; the shape underneath does not.

**5. Polished over MCP.** The AI looks at the photos and the mesh, measures, rebuilds the part and checks it against the real outline in
the photos.

### Before and after, turning

The same turn on both sides, recorded with ReconStudio's demo video. Only the shape is shown: color hides the dents.

<p align="center">
  <img src="docs/images/can-turn.gif" width="640" alt="An aerosol can turning, twice: the reconstruction, with ridges and a lumpy cap, and the rebuilt can, smooth and with a clean cap"><br>
  <img src="docs/images/lever-turn.gif" width="840" alt="A brake lever turning, twice: the reconstruction, dented and with a strip of paper stuck to it, and the rebuilt lever with smooth curves and a round tip">
</p>

Full videos to download (20 s, also from above; the blower and the can, in color too): [blower](docs/videos/blower.mp4) ·
[aerosol can](docs/videos/can.mp4) · [brake lever](docs/videos/lever.mp4). The blower is at the top of this page.

### Side by side

| | Reconstruction, with texture | Same mesh, shape only | Polished, with color |
|---|:---:|:---:|:---:|
| **Blower** | <img src="docs/images/blower-4-reconstructed-texture.jpg" width="220" alt="Textured reconstruction of the blower"> | <img src="docs/images/blower-4-reconstructed-clay.jpg" width="220" alt="Shape of the reconstructed blower"> | <img src="docs/images/blower-5-polished-texture.jpg" width="220" alt="Rebuilt blower with color"> |
| **Aerosol can** | <img src="docs/images/can-4-reconstructed-texture.jpg" width="220" alt="Textured reconstruction of the can"> | <img src="docs/images/can-4-reconstructed-clay.jpg" width="220" alt="Shape of the reconstructed can"> | <img src="docs/images/can-5-polished-texture.jpg" width="220" alt="Rebuilt can with its label"> |
| **Brake lever** | <img src="docs/images/lever-4-reconstructed-texture.jpg" width="220" alt="Textured reconstruction of the lever"> | <img src="docs/images/lever-4-reconstructed-clay.jpg" width="220" alt="Shape of the reconstructed lever"> | <img src="docs/images/lever-5-polished-texture.jpg" width="220" alt="Rebuilt lever in black"> |

| | Photos used | Points in the cloud | Depth sensor | What was hard |
|---|---:|---:|---|---|
| Blower | 100 | 3,377 | TrueDepth | Matte black plastic, thin engraved lines, a grille |
| Aerosol can | 99 of 121 | 8,100 | none | Curved shiny metal, a cap with almost no texture |
| Brake lever | 103 of 115 | 5,700 | TrueDepth in 43 photos | Thin, glossy black, lying flat on the sheet |

**How the polishing was done, precisely.** Claude Code used scanIT's tools to see each part from any angle, crop and enlarge the photos,
inspect the topology and measure how far the mesh was from the outline in the photos. For these three parts it then wrote its own
geometry code to build the new mesh, which was put in the scan in place of the reconstructed one. That work is what led to the
exact-shape tools the server has now (`build_model`, `fit_model`, `face_photo`…), so that the next AI does not have to write code
to get there. A person still reviews the result: details an AI could not see are listed under *What to check*.

---

## Quick start

You need a Mac with Apple silicon on macOS 26 or later, an iPhone on iOS 26 or later, and Xcode 27 to build.

```bash
git clone https://github.com/buttercubz/scanIT.git
open scanIT/scanIT.xcodeproj
```

1. In Xcode choose **your own team** under *Signing & Capabilities* for both targets (a free personal team works) and, if Xcode asks for
   it, change the bundle identifiers. Turn on Developer Mode on the iPhone.
2. Run the **ReconStudio** scheme on the Mac, in *Release*, and the **CaptureApp** scheme on the iPhone.
3. In ReconStudio, *File › Calibration sheet…* prints the sheet and records what your printer really did.
4. On the iPhone tap the Mac capsule, type the 6-digit code ReconStudio shows and choose your Mac.
5. Put the object on the sheet, aim, tap **Start** and move around it. Tap **Finish**: the Mac does the rest and tells you when the STL is
   ready.
6. Optional: connect an AI (*Inspector › AI › Connect an AI…*) and ask it to improve the part.

---

## Architecture

### The big picture

```mermaid
flowchart LR
  subgraph iPhone["iPhone · CaptureApp"]
    cam["Camera, ARKit,<br/>LiDAR / TrueDepth"] --> guide["Guided capture<br/>dome, shutter, voice"]
    guide --> s1[("Session folder")]
  end
  s1 <-->|"Live link<br/>TLS-PSK over Wi‑Fi"| s2
  subgraph Mac["Mac · ReconStudio"]
    s2[("Session folder")] --> auto["Automatic process<br/>RealityKit + scale + crop"]
    auto --> s2
    s2 --> ui["Viewer, inspector,<br/>timeline"]
    s2 --> out["STL / 3MF"]
    mcp["MCP server<br/>(separate process)"] <--> s2
  end
  ai["Claude, Codex, Gemini…"] <-->|stdio| mcp
```

Four ideas hold it together:

1. **The session folder is the contract.** Everything the apps, the command line and the MCP server know about a scan is in one
   portable folder with a `session.json`. They never talk to each other through shared memory: they read and write that folder. You can
   copy it, send it by AirDrop or process it on another Mac.
2. **The reconstruction is immutable.** Repairs, touch-ups, exact models and scale are recorded next to it and applied when the STL is
   made. Any of them can be undone, and processing again does not lose them.
3. **What can be measured is measured by code.** Deterministic code computes sizes, holes, coverage and error against the photos. The AI
   interprets, decides and describes; it does not invent numbers.
4. **The app has no AI of its own.** It exposes tools. You bring the AI, with your account, and can change it whenever you like.

### Packages

```mermaid
flowchart TD
  CaptureApp --> ScanCore
  ReconStudio --> ReconStudioUI
  ReconStudioUI --> ReconEngine
  scanit["scanit (CLI)"] --> ReconEngine
  ReconEngine --> ScanCore
```

| Module | Platform | What it holds |
|---|---|---|
| **ScanCore** | iOS + macOS | Session contract, capture dome and shutter logic, calibration sheet and marker scale, geometry (meshes, distance fields, feature detection, exact shapes), photo quality on the GPU, part segmentation, link protocol and encryption, texts of the guide |
| **ReconEngine** | macOS | RealityKit reconstruction, automatic process, live preview, part masks, crop, diagnosis, comparison with photos and depth, exact-model fitting, print preparation, 3MF, MCP server |
| **ReconStudioUI** | macOS | The Mac app: library, viewer, inspector, live view, AI panel, timeline, demo video |
| **scanit** | macOS | The same engine without an interface |
| **CaptureApp** | iOS | Camera, ARKit, guided and manual capture, requested photos |

There are no third-party dependencies. The heavy lifting is done by Apple frameworks: RealityKit (`PhotogrammetrySession`), ARKit,
Vision, Metal Performance Shaders, Network, SceneKit and SwiftUI.

### The session folder

```
session.json                 manifest: photos, camera, scales, known dimensions, print settings
frames/0001.heic|dng         original photos, never recompressed
masks/0001_part.tif          silhouette of the part (8 bits)
depth/0001_depth.tif         depth in meters (float32), if there was a sensor
meta/0001.json               quality of each photo
exports/
  obj/                       reconstructed mesh and textures
  poses.json                 where each photo was taken from
  sparse_cloud.ply           point cloud
  crop.json                  volume of the part
  part_masks.json            silhouettes redone with the model
  auto.json                  report of the automatic process
  diagnostics.json           report of the diagnosis, plus rendered views
  exact/                     exact models: draft.json, M1.json, M2.json…
  ai_history/                shape of the part after each change (timeline)
  assistant_edits.json       every change, with its reason and its way back
  ai_activity.json           what the connected AI is doing right now
  live/                      preview made while capturing
  part_scaled_mm.stl         the part, in millimeters
```

Writes are atomic, and changes to `session.json` go through a read–modify–write lock, because the app, the link and the MCP server may
all want to change it at once.

### Coordinates and scale

A single convention across the whole project:

> **real millimeters = model coordinate (meters) × 1000 × factor**

The printed part has its own frame: millimeters, Z up, centered in XY and resting on Z = 0. The STL, the diagnosis, the viewer and every
MCP tool use it, so a coordinate read in one place is valid in the others.

---

## Capture on the iPhone

### Guided mode

1. **Aim.** Vision finds the object and draws its outline live. If there are several, tap yours.
2. **Start.** ARKit places the part in space using the points that fall inside the outline and the plane of the table: center, radius
   and height. Focus follows the part; exposure and white balance are locked so that all the photos match.
3. **Move around it.** A dome of 60 points appears around the part: 24 at 18° above the table, 24 at 38° and 12 at 62°. A photo is taken
   when the camera is over a pending point, the part is centered, the distance is right and the *image* is still. The limit on movement
   is computed from the exposure and the focal length (at most about 4 pixels of blur), not from a fixed speed. The phone vibrates and
   the point turns green. Next to the map of the dome, the part appears in colored points, on any iPhone.
4. **No room to walk around?** Choose *Half turn* or *Front only*: you photograph what is in front of you, turn the part in place and carry on.
   The sheet turning with the part tells the app how much it moved.
5. **Flip**: a second, smaller dome with the part upside down. Without it no photo shows the base and the Mac leaves it flat, so the app says
   so before finishing.
6. **Finish.** The app reviews the scan and tells you what is worth repeating before you put the object away.

<p align="center">
  <img src="docs/images/lever-points-while-scanning.jpg" width="840" alt="A brake lever in points, five times: a rough strip with one photo, clearer and clearer until it is whole">
  <br><em>The real brake lever as it takes shape with 1, 3, 6, 12 and 60 photos.</em>
</p>

The points come from what the scan already has of each photo, its position (ARKit) and the silhouette of the part (Vision): whatever falls outside a
silhouette is not part, and the rest takes its color from the photos that see it. They need no LiDAR, but show no hollows, and are only for looking at.

Photos are ARKit's high-resolution frames with their pose and intrinsics. The pose gives a scale on any iPhone and the volume of the
part, which the Mac uses later to remove the table.

### Manual mode

For small or difficult objects: photo by photo with the physical wide camera at 48 MP HEIF or 12 MP Bayer RAW, with everything locked,
a ring guide and an automatic shutter that fires when the phone is still.

### Depth sensors

| Source | Where | Used for |
|---|---|---|
| LiDAR | iPhone Pro | Scale, and a second opinion on the shape |
| TrueDepth | Front camera, any Face ID iPhone | The same at close range. The screen faces the part, so the guidance is **spoken** |
| Dual camera (stereo) | Manual mode | Relative check only |

A TrueDepth pass can be part of the same scan, or two scans of the same part can be merged on the Mac.

### Photo quality while there is still time

- A Metal graph (`Lanczos → Laplacian → variance + histogram`) scores each photo in a few milliseconds and asks to repeat blurry ones.
- Apple's lens detector warns if the lens is dirty: a fingerprint puts haze over every photo and is easy to miss.
- Low light, wrong distance and a sheet that moved are detected and explained.

### Segmentation

The iPhone saves the silhouette of the part next to each photo; the photo itself is never altered. When the part is on the sheet,
`PartSegmenter` reads the sheet's codes to know which pixels are paper. On the Mac, the silhouettes are computed again once there is a
model: it is projected into each photo to know exactly where to look, and with macOS 27 Apple's iterative segmenter is told which
object it is with a box, on the Neural Engine.

---

## Live link

The Mac announces itself with Bonjour. After pairing once, the iPhone reconnects on its own whenever both are on the same network.

```mermaid
sequenceDiagram
  participant P as iPhone
  participant M as Mac
  P->>M: hello (session, features)
  M-->>P: welcome (features, own key the first time)
  par Live channel
    P->>M: camera preview, capture state
    M-->>P: photos received, coverage, what is missing
    M-->>P: photo request (one image per view)
    P->>M: ping
    M-->>P: pong
  and File channel, for each photo
    P->>M: offer (path, size, SHA‑256)
    M-->>P: offerReply (resume from byte N)
    P->>M: chunks, complete
    M-->>P: fileResult (verified)
  end
  P->>M: finish
  M-->>P: finished (missing files, if any)
```

- **Each photo travels as soon as it is taken**, verified by SHA‑256. If the Wi‑Fi drops, uploading resumes where it stopped. The queue
  survives closing the app: a finished scan keeps uploading even if you start another one.
- **Preview while you capture.** From 12 photos on, the Mac builds a quick model every few shots (3–10 s), works out which areas fewer
  than 3 cameras have seen and turns that into advice on the phone: *"Zone poorly seen: −X side"*.
- **Heartbeat.** Both sides signal every 2 s, so a lost connection is noticed in about 8 s instead of the 25 that TCP needs.
- **Missing photos.** From the diagnosis, or from an AI with `request_photos`, the Mac can ask for photos of a scan already made. They
  arrive on the phone with a picture of how each one should look, are taken as a short scan and are added to the original.
- **Versions can differ.** New features are negotiated in the greeting; an older app keeps working without them.

### How the link is protected

Everything travels encrypted with TLS 1.2 and a pre-shared key (`TLS_ECDHE_PSK_WITH_CHACHA20_POLY1305_SHA256`).

- **First time:** both sides derive the key from the 6-digit code (HKDF‑SHA256). The code never travels. After 5 wrong codes in a minute the
  Mac refuses every connection for 30 s.
- **From then on:** the Mac has given that iPhone a random 32-byte key of its own, over the already encrypted connection. Both keep it in
  the Keychain and the code is no longer used.
- Only devices on the local network are accepted, and generating a new code in ReconStudio forgets every paired iPhone at once.

**The real limit:** six digits are a million combinations. Someone who only listens to your Wi‑Fi cannot try them, but someone on your
network pretending to be your Mac *at the very moment you pair* could guess the code from that attempt. Pair on a network you trust.

---

## Processing on the Mac

When you tap *Finish*, ReconStudio runs this without asking anything (`AutoPipeline`). *Process* repeats it, and `scanit auto` does it from
the terminal.

```mermaid
flowchart LR
  A["Review photos"] --> B["Reconstruct"] --> C["Compute scale"] --> D["Isolate the part"] --> E["Diagnose"] --> F["Export STL"]
```

1. **Review the photos.** Sharpness and exposure on the GPU. Bad photos are left out, but carefully: if more than 30% would go, all are
   used and you are told. Photos you excluded by hand stay excluded.
2. **Reconstruct** with RealityKit's `PhotogrammetrySession`, with settings chosen for the memory of the Mac. With guided captures,
   RealityKit's automatic cropping is turned off: tests with a known shape showed that it swells the surface by 0.4–0.8 mm. The
   reconstruction is bounded to the volume of the part instead.
3. **Compute the scale** from every source available and compare them ([next section](#real-size-where-the-millimeters-come-from)).
4. **Isolate the part.** The volume measured by ARKit on the iPhone is carried over to the model. The table is cut by its plane, loose bits
   are dropped, the base is closed and the silhouettes are used to remove scraps of paper: anything that falls *outside* the part's
   silhouette in most photos is not the part.
5. **Diagnose**: holes, coverage, flat faces and cylinders, known dimensions ([Diagnosis](#diagnosis)).
6. **Export** the STL in millimeters, standing as the object stood.

If the part had already been improved, by you or by an AI, it is **kept**: the previous part becomes a version, is placed on the new
reconstruction and is still the one that gets printed. Using the new scan instead is one click, and has a way back.

---

## Real size: where the millimeters come from

Photogrammetry alone does not know whether it is looking at a can or a water tank. scanIT obtains the scale from up to five sources and
uses the best one:

| Priority | Source | Typical accuracy | Needs |
|:---:|---|---|---|
| 1 | Calibration sheet | ±0.2% measured with calipers · ±0.5% with a ruler · ±1.2% unmeasured | A printer |
| 2 | LiDAR or TrueDepth | ±0.5% | The sensor |
| 3 | Calipers between two points of the model | ±0.5 mm over what you measured | Calipers |
| 4 | ARKit trajectory | ±1.5% | Nothing |
| – | A real measurement given to the AI (`set_scale`) | As good as the measurement | Any ruler |

The app shows the expected error on the part itself (*"±0.2% · ±0.2 mm over 109 mm"*) and warns when two sources differ by more than
their uncertainties explain.

### The calibration sheet

Eight QR codes at known positions around a free rectangle, plus two pairs of crosses, A–B and C–D, exactly 140 mm apart on paper.

- The codes are found with Vision in every photo and refined to sub-pixel corners.
- They are triangulated with the camera poses and solved together with the focal length (Levenberg–Marquardt), treating the sheet as a
  rigid body. The result is the scale, the residual in millimeters, the difference between axes and the plane of the paper.
- Some pairs of codes are kept out of the calculation to check it: that is the figure shown as *Checked*.
- **Printers lie.** They are usually off by 0.5–1.5%, and "fit to page" shrinks everything by several percent. Measure A–B and C–D once and
  type the values: the scale follows them, so a sheet that came out small does not have to be printed again.
- **A wrong size gives itself away.** Depth sensors and ARKit measure in real meters, so scanIT knows how long A–B should be and says it in
  millimeters: *"A–B and C–D on the sheet measure about 129 mm, and it was assumed to be printed at 100%"*. If nobody measured the sheet,
  that calculated size is used (±1.5%) and marked as calculated; if somebody did, their measurement stands and the app only warns.

---

## Preparing the part for printing

`PrintPrepare` turns the isolated mesh into the one that is printed. Each step can be turned off and none touches the reconstruction:

- **Repair**: closes holes, removes loose pieces and non-manifold edges, and checks that the result is watertight.
- **Fit to the silhouettes**: the real part never sticks out of its silhouette in any photo. What sticks out is pushed in, and false dents in
  shiny areas are filled up to the outline (a visual hull).
- **Straighten**: detected flat faces become planes and holes and bosses become cylinders.
- **Part of revolution**: for bottles and knobs, finds the axis and makes the sections round.
- **Known dimensions**: with a few measurements it separates scale error from surface swelling and corrects both.
- **Exact model or imported mesh**: replaces the mesh completely.

Then come the adjustments for the printer: shrinkage per material, XY compensation and a minimum wall warning, with an estimate of
weight, time and filament. The result is an STL or a 3MF in millimeters that opens directly in Bambu Studio, OrcaSlicer, PrusaSlicer or
Cura.

---

## Diagnosis

Rules, not AI. It lists what is wrong and what to do about it: holes and loose pieces of the mesh, areas that few cameras saw, how well the
scale sources agree, detected flat faces (`P1`, `P2`…) and cylinders (`C1`…, holes and bosses with their diameter), and your **known
dimensions** against the model. If an area was poorly seen, a button asks the iPhone for the missing photos.

The **reference part** is a way to check the whole chain without calipers: print it, scan it, and the app compares the scan with the design
(70 × 45 × 12 mm plate, Ø10 hole, Ø16 boss).

---

## The MCP server

ReconStudio is also an MCP server: the same executable, started with the argument `mcp`, speaks JSON-RPC over standard input and output.
The AI program starts it, so nothing runs in the background and no port is opened.

```bash
claude mcp add --scope user scanit -- "/Applications/ReconStudio.app/Contents/MacOS/ReconStudio" mcp
```

```bash
codex mcp add scanit -- "/Applications/ReconStudio.app/Contents/MacOS/ReconStudio" mcp
```

```bash
gemini mcp add --scope user scanit "/Applications/ReconStudio.app/Contents/MacOS/ReconStudio" mcp
```

Then ask in plain words: *"Rebuild the blower with exact shapes and tell me what you assumed."*

### Two ways to improve a part

**A · Rebuild it with exact shapes.** For anything manufactured: flat faces, cylinders, cones, parts of revolution.

```mermaid
flowchart LR
  look["Look<br/>get_part_photos<br/>view_part"] --> measure["Measure<br/>section_part<br/>face_photo"]
  measure --> build["build_model<br/>(draft)"] --> fit["fit_model"]
  fit --> check{"compare_with_photos<br/>face_photo with edges"}
  check -->|"something missing"| edit["edit_model"] --> fit
  check -->|"it matches"| apply["apply_model"] --> report["report_findings"]
```

The AI describes the part in a small JSON language: boxes, cylinders, prisms with any outline, solids of revolution, hulls, engravings
and text, joined, cut or repeated, with **named dimensions** and expressions:

```json
{"name": "Bracket",
 "params": {"length": {"value": 60, "sigma": 3}, "width": {"value": 30, "sigma": 3},
            "bore": {"value": 8, "fit": false, "note": "measured with calipers"}},
 "parts": [
  {"id": "base", "shape": "prism", "plane": "xy", "range": [0, 12], "profile": {"rect": [0, 0, "length", "width"], "round": 4}},
  {"id": "hole", "op": "cut", "shape": "cylinder", "from": [0, 0, -1], "to": [0, 0, 20], "r": "bore/2"}]}
```

Outlines can be curved: `"smooth"` says which points are passed smoothly. Corner, smooth, corner is the arc through the three points; several
smooth points in a row make a free curve, and each corner can have its own radius (`[u, v, r]`). `section_part` measures the scan and returns
the few points of the curve ready to copy, so the shape of a lever is a dozen points instead of hundreds.

`fit_model` then moves all the dimensions at once, and each camera slightly, until the outline of the model falls on the real edge of the part
in every photo. That edge is located to sub-pixel precision in the full-resolution photo, not in the mask. Every dimension comes back with
its uncertainty, or with a warning that the photos do not determine it. Afterwards you can change any of them in ReconStudio by typing a
number.

**B · Touch up the mesh.** For organic shapes: find bumps, dents and holes with their position and size, and fix them one at a time.

### The tools

| Purpose | Tools |
|---|---|
| **Find your way** | `list_sessions` · `get_session_context` · `get_diagnostics` · `list_photos` · `modeling_guide` |
| **Look** | `get_part_photos` (background dimmed, or outlined) · `get_photos` · `view_part` (any angle; thickness, fidelity or feature map) · `render_view` · `render_region` |
| **Measure** | `section_part` (cut, with its outline in mm) · `face_photo` (a face seen head-on, with a ruler) · `zoom_photo` · `locate_points` (3D points from two photos) · `measure_features` |
| **Check** | `compare_with_photos` (mm against the real outline) · `compare_with_depth` (second opinion from the sensor) · `inspect_topology` · `inspect_print_mesh` · `find_defects` · `check_known_dimensions` |
| **Rebuild** | `build_model` · `edit_model` · `fit_model` · `get_model` · `apply_model` · `use_model` · `import_model` (a mesh made in OpenSCAD, Blender…, with its textures or colors if it is an OBJ) |
| **Touch up** | `clean_remnants` · `edit_mesh` (flatten, smooth, round, fill holes) · `perfect_shape` · `apply_print_fix` · `set_crop` |
| **Size** | `set_scale` · `add_known_dimension` · `ask_measurement` (asks you) |
| **Work with you** | `request_photos` (to your iPhone) · `request_processing` · `processing_status` · `list_edits` · `undo_edit` · `report_findings` · `export_part` |

### How it behaves

- **It is a separate process**, and ReconStudio follows it by watching the scan's folder. You see each step live, with the draft in the viewer.
- **Every change needs a title and a reason**, and goes on the timeline with before and after.
- **Long jobs do not block.** With the MCP *tasks* extension the AI's program waits by itself and gives the result to the AI when it is ready; in programs without
  it, `processing_status` can wait.
- **Requests run concurrently**: a cancellation does not wait for the tool that is running.
- **It updates itself.** If ReconStudio is updated in the middle of a conversation, the server swaps itself for the new one.
- **It says what it does not know.** Parts that no photo shows are marked as assumed and end up under *What to check*.

---

## ReconStudio, the Mac app

- **Library** with the status of each scan, and *Live*, with the iPhone's camera, the dome and the photos as they arrive.
- **3D viewer with layers**: texture, shape, coverage, isolated part, cameras, ARKit path, crop volume, dome, print bed, thin walls and depth
  points. All of them show the same part: the one that will be printed.
- **Photos**, with sharpness, masks and the reason why any was left out.
- **Inspector**: processing settings, scale, AI and export.
- **Timeline**: walk through the evolution of the part, from the raw scan to the last change, compare two moments and go back to any.
- **Demo video**: the part turning, or evolving, in 10, 20 or 30 seconds.

---

## Command line

```bash
cd Packages/ReconKit
swift build -c release
```

```bash
.build/release/scanit import ~/Photos/part ~/Sessions/part     # loose photos → session
.build/release/scanit auto ~/Sessions/part                     # the whole process, up to the STL
.build/release/scanit sheet sheet.pdf --paper a4               # calibration sheet
.build/release/scanit markers ~/Sessions/part --sheet-h 139.6 --sheet-v 140.2
.build/release/scanit risers --height 12 --out risers.stl       # three posts to lift the part off the sheet
.build/release/scanit diagnose ~/Sessions/part
.build/release/scanit mcp ~/Sessions                           # MCP server without the app
```

`scanit` with no arguments lists everything. Use `-c release` for real work: without optimization, analyzing a large mesh is about 20 times
slower.

**Without an iPhone** you can still try the whole chain: the iOS simulator uses a synthetic part on a sheet, with a virtual user that
follows the guide; `scanit synth` makes sessions with a known shape; and `scanit serve` and `scanit live-send` play the Mac and the
iPhone over the real link.

---

## Building and testing

| | |
|---|---|
| Xcode | 27 or later (it uses macOS 27 APIs where available) |
| Runs on | macOS 26 and iOS 26 or later; some features need macOS 27 |
| Dependencies | None |

```bash
./scripts/test.sh
```

It runs the packages and the iPhone app (in the first available simulator) at the same time, in about a minute once built. Around 430 tests:

- **Shared package and engine**, most of them against shapes whose dimensions are known: scale recovery with a badly printed sheet, hole
  diameters, mesh repair, crop, exact-model fitting, link encryption through a relay that records the traffic, and the MCP protocol.
- **ReconStudio**: the library, the Trash, imports, the scale and its STL, the queue, and every screen drawn off screen.
- **CaptureApp**, inside the simulator with a fake camera and a fast clock (`Apps/CaptureAppTests`): whole guided captures, turns, flipped
  parts, interruptions, blurry photos, manual mode, and every screen with normal and with the largest text.

In ReconStudio's scheme use the *Release* configuration to process real scans.

Each app says exactly what it was built from, for example `0.3 (85 · 3ead590)`: version, number of commits and last commit, with a `+` if there were
uncommitted changes. It is in *ReconStudio › About ReconStudio* and in the iPhone's *Settings*. When they connect, each app warns if the other one is
from another build.

The texts of the guide live in `ScanCore/Guide/Guide.swift`; after changing them, `scanit guide --out docs/GUIDE.md` writes the copy.

---

## Validation

With synthetic scenes, where the truth is known (M4 Pro, 24 GB):

| Test | Result |
|---|---|
| Surface against the real shape (guided capture, rock and bracket) | median **−0.02 mm** (P10 −0.08 · P90 +0.03) |
| Ø10 hole and Ø16 boss | 9.98 and 16.01 mm |
| Sheet printed at 98.5% × 99.2%, measured | residual 0.13 mm RMS; scale −0.28% with estimated focal length, +0.12% with the known one |
| Same sheet, not measured | the printer's error goes to the scale; the difference between axes is detected (−0.71%, real −0.71%) |
| Scale from ARKit with a simulated 1.5% error | recovers the trajectory's scale to ~0.1%, so the total error is that of the sensor |
| Encrypted link | handshake ~1 ms; ~400 MB/s on the same machine |

With **real** objects the surface is worse, above all on shiny or black ones, and there is no ground truth to give an honest single figure.
Averaged over a whole scan, TrueDepth itself is off by 0.5–0.7 mm, which is why it is used as a second opinion and not to refine.

---

## Limits and open issues

What is left to do or to check is in [docs/PENDING.md](docs/PENDING.md). The main limits:

- **A badly printed sheet is the easiest way to get a wrong size.** The three examples above were scanned on an A4 sheet printed on Letter
  paper, where 140 mm came out as about 129. The apps notice when there is a depth sensor or a guided capture to compare with; in manual mode
  with neither, only a ruler can tell.
- **The base** is only seen if you flip the part, and on smooth or dark parts those photos rarely fit with the rest: then it is assumed flat and
  the AI looks at them. Paper tends to stick to it in the model: lifting the part on three risers (`scanit risers`, or *File › Save risers to
  print…*) avoids it. So far this has only been tried on synthetic scenes.
- **The iPhone gets hot** in long guided scans. The app now does less for show, and even less once hot, but how much that helps has not been measured
  on a real phone yet.
- **Exact models** have curved outlines, but not surfaces curved in every direction: those are better imported or touched up.
- What only a real iPhone does (ARKit, the cameras, LiDAR and TrueDepth, heat) has no automatic tests: it is checked by hand.
- Connecting an AI has been tried with Claude Code. Codex and Gemini should work the same way, but have not been tried on real parts.
- CaptureApp is for iPhone only.

---

## Privacy and security

- Photos and models stay on your devices. The apps make no request to any server.
- When you connect an AI, **what that program asks for is sent to its provider**: crops of photos, views of the model, measurements. It goes
  through your account and under its terms.
- The app stores no AI keys. The link's keys are in the Keychain of each device.
- The MCP server only reads and writes inside the scans' folder and uses no network.

---

## Map of the code

```
Apps/
  CaptureApp/                iPhone app
    Guided/                  ARKit capture, dome, voice; and its simulated version
    CameraController.swift   manual mode: locked camera, 48 MP, RAW, depth
    CaptureModel.swift       state of the app, link and upload queue
  ReconStudio/               entry point of the Mac app (and of `ReconStudio mcp`)
Packages/
  ScanCore/Sources/ScanCore/
    Session/                 session.json and its folder
    Capture/                 dome, automatic shutter, guidance, synthetic scenes
    Calibration/             sheet, code detection, scale estimation
    Geometry/                meshes, distances, features, repair, exact shapes
    Quality/                 sharpness, lens, depth, segmentation
    Transfer/                protocol, encryption, keys, queue, photo requests
    Guide/                   texts of the user guide
  ReconKit/Sources/
    ReconEngine/
      Guided/                automatic process, part masks, crop, silhouettes
      Diagnostics/           report, coverage, comparison with photos and depth
      Exact/                 fitting exact models to the photos
      Print/                 preparation, estimate, 3MF, slicers
      Assistant/             MCP server, its tools, timeline
    ReconStudioUI/           windows and panels of the Mac app
    scanit/                  command line
docs/                        guide, pending items, engineering log, sheet to print, images
CLAUDE.md                    instructions for AI coding assistants
scripts/test.sh              all the tests
```

Good places to start reading: `SessionManifest.swift` (what a scan is), `AutoPipeline.swift` (what happens to it) and `MCPServer.swift` (what
an AI can do with it).
