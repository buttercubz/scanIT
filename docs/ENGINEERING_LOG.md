# scanIT engineering log

Log of the looping review of the two apps: one round per area (rotating), with what was found, what was changed and what
remains. Each round ends with `./scripts/test.sh` and the Xcode builds with no warnings, and a commit.

Areas, in rotation order:

1. iPhone guided capture (ARKit, dome, shutter, silhouette)
2. iPhone manual mode
3. iPhone ↔ Mac link and transfer
4. Automatic processing on the Mac (pruning, reconstruction, ARKit/sheet scale, crop, STL)
5. Mac 3D viewer and layers
6. Inspector, scale and export
7. Diagnosis and assistant
8. Guides and interface texts

---

## Round 1 · iPhone guided capture (18 Dec 2026)

**Found and fixed**

- **Blurry photos in low light.** The automatic shutter allowed 22°/s of rotation and 0.15 m/s of movement, whatever the
  exposure; at 30 cm, 0.15 m/s is already ~28°/s of image motion. It now measures the *speed of the image* (rotation +
  movement as seen from the part) and the limit comes from the locked exposure and the focal length of the photo: ≤ 4 px of
  shake, between 6 and 22°/s (`GuidedShutter.Configuration.limitMotionBlur`).
- **ARKit pose jitter could prevent the shot** (frame-to-frame speed). It now compares against the frames from 0.1–0.3 s
  earlier and takes the median: a real movement shows up in every pair, jitter does not; and a sudden step is still detected
  (test with "move and stop").
- **Interruptions** (a call, another app): ARKit may start a new world, and mixing poses from two worlds in one pass ruined
  the Mac's scale and crop. The pass is now closed, the world is restarted and the user is asked to aim again ("Continue");
  the photos already taken stay in their pass. In the simulator, sending the app to the background does the same (tested:
  pass 1 with 15 photos, pass 2 with 7).
- **Flipping the part unlocked the optics**: the second pass could come out with a different exposure and color. It now stays
  locked until the end.
- **Tapping to pick the part** assumed a 3:4 image; ARKit's high-resolution format can be 16:9. It now uses the real aspect
  ratio.
- **Low light**: on-screen warning based on ARKit's light estimate.
- **VoiceOver**: each photo is announced ("Photo 12 of 60") and so is the end of the dome.
- **Heat**: with a hot iPhone (serious or critical thermal state) the live outline refreshes 3 times less often.
- Interface: the Mac capsule says "Wrong code" when the Mac rejected the code (before, "No connection"); the hint says "Tap
  “Continue”" when a scan is resumed; the guide closes with the ✕ button like the other sheets.

**Verified**: 94 + 41 tests (2 new: limit according to exposure and tolerance to jitter), builds of CaptureApp (simulator and
generic iOS) and ReconStudio with no warnings; in the simulator, a full dome (60 photos in 59 s) with the stricter shutter,
an interruption and continuation in a new pass.

**Still open**

- Everything that depends on real ARKit (photo resolution, light estimate, locked exposure, interruptions) can only be
  confirmed on the iPhone.
- A new pass after an interruption starts the dome from scratch (the heading of a new world cannot be matched with the
  previous one); it could be recovered with ARKit relocalization (`sessionShouldAttemptRelocalization`).

---

## Round 2 · iPhone manual mode (18 Dec 2026)

**Found and fixed**

- **The selected ring was not the one being photographed.** In the user's real scan (41 photos), the "Low" ring had photos
  with the camera between −55° and +1°: the app suggested "→ looks like 45°" but did not change, and changing it by hand on
  every turn is awkward. The ring now follows the tilt (low, 45°, top) with 5° of hysteresis and 0.8 s sustained, with a
  haptic tap; flipped and detail are still chosen by hand. It can be turned off in Settings › Camera (`RingFollower`, with a
  test).
- **Automatic shutter ignoring the exposure**: a fixed 0.10 rad/s is ~10 px of shake at 48 MP and 1/60 s. The limit now comes
  from the locked exposure and the focal length (8 px at 48 MP, between 0.04 and 0.10 rad/s;
  `AutoShutter.Configuration.limitMotionBlur`, with a test). The equivalent focal length is computed from the format's field
  of view and is stored in `session.json` (`camera.focalLength35mmEquivalent`).
- **The preview froze without explanation** if another app took the camera or the system paused it because of heat. The
  reason is now shown ("Another app is using the camera", "The iPhone is too hot…"), no photos are taken meanwhile and the
  user is told when it comes back; under serious thermal pressure there is a warning before it stops.
- **Battery**: the 60 Hz gyroscope stayed on in guided mode (where ARKit provides the pose); it now runs only in manual mode.
- **VoiceOver**: the coverage card is read in full ("Low ring: 12 photos, 8 of 24 directions covered") and each photo is
  announced.

**Verified**: 96 + 41 tests (2 new), CaptureApp (simulator and generic iOS) and ReconStudio with no warnings.

**Still open**

- Visual review of manual mode in the simulator (the user was using it at that moment) and a test on the iPhone of the
  automatic ring with the phone in hand.
- The 48 MP photo with quality priority takes ~1–2 s: a "fast" profile (balanced quality) could be offered for long runs.

## Calibration flow with the sheet

Before, using the sheet required knowing that there was a PDF in a Mac menu, printing it properly and typing A–B and C–D in
the inspector; nothing confirmed that the sheet was visible or what accuracy was achieved.

- **Assistant on the iPhone** (`SheetWizardView`): print (A4/Letter, `UIPrintInteractionController` or share the PDF),
  measure (drawing of the sheet with A, B, C and D marked; fields with the device's decimal separator, "Next field" / "OK"
  bar above the keyboard and on-the-fly checking) and save. It opens from Settings › Calibration sheet or by tapping the
  notice while aiming. The measurements are saved once and travel in the `session.json` (`calibrationSheet`) of every scan.
- **Confirmation before starting**: while aiming, the iPhone looks for the sheet's codes once per second (`detectSheet`,
  Vision on the ARKit frame). Green notice "Calibration sheet detected · scale ±0.2%", orange "Sheet detected, not measured ·
  Measure now" or, with the part flipped, "Remove the sheet". In the simulator Vision cannot create the code reader, so the
  synthetic scene computes which codes would be visible (`SyntheticScene.visibleSheetMarkers`, with a test against the real
  detector on macOS).
- **Assistant on the Mac** (`SheetWizardSheet`, File › Calibration sheet… ⇧⌘K and a button in Scale): print at actual size
  with PDFKit (`pageScaleNone`), measure with the same check and save; "Cancel" restores what was there before. The Mac
  adopts the measurements arriving from the iPhone if it does not have its own yet.
- **Achieved accuracy** (`ScalePrecision`): "Estimated accuracy" card in Scale with ±% and ±mm over the longest side of the
  STL, and also in the log, the notification and the status the iPhone receives ("STL ready on the Mac · … · ±0.27 mm"). It
  is based on the sheet the calculation used (not the current one) and, if the sheet was measured later, offers "Recompute
  the scale with the measured sheet" (±1.2% → ±0.2% in the synthetic session). The warning about sources that disagree only
  fires above a combined 2σ: ARKit 1.2% off the sheet is normal; 4% off is not.

Found while testing it in the simulator and in the Mac test copy:

- With the keyboard open the fields ended up underneath and typing went into the wrong one → fields above the drawing and a
  bar over the keyboard; the step bar is hidden while typing (it covered "OK").
- The page dot covered the footer text and "Share PDF" broke into two lines.
- Percentages used a point ("0.9%") in some texts and a comma in others.
- The sheet prediction in the simulator marked codes cut off by the edge or too oblique, which Vision does not read.

**Verified**: 100 + 41 tests (4 new), CaptureApp (simulator and generic iOS) and ReconStudio with no warnings; full
walkthrough of the assistant in the simulator (orange notice → measure → green notice) and in the Mac test copy (assistant,
accuracy card, recompute).

**Still open**

- Test sheet detection under normal light on a real iPhone, and printing from the iOS dialog (that it does not scale the
  PDF).
- The detected sheet is only confirmed while aiming; during capture there is no check that it is still visible.

## Round 3 — iPhone↔Mac link and transfer

Reviewed: `LiveLink`, `TransferNetwork` (TLS-PSK, server, sending), `TransferReceiver` (resume, SHA-256, full disk, paths)
and the link part of `CaptureModel` (discovery, reconnection, upload, manual send). The Mac receiver is fine; the problems
were in how the iPhone requested uploads.

- **Every new photo cut off the upload in progress.** `requestSync()` cancelled the previous task, and cancellation closed
  the file connection in the middle of a file. It resumed from the `.part`, but with 48 MP photos on a real iPhone this meant
  constant reconnections (each with its handshake). There is now a queue (`SyncQueue`, in ScanCore, with tests): requesting
  an upload only records the session; a single task uploads one at a time and picks up what was recorded when it finishes.
- **"Finish" → "New scan" could leave the scan half done on the Mac**, and then it was never processed: the retry gave up as
  soon as the open session changed, and the first photo of the new scan cancelled whatever was left of the previous one. A
  scan now stays in the queue until the Mac confirms it in full, even if another one is started.
- **If the app closed before the upload finished, nothing resumed it.** The queue is saved (by folder name, which survives
  app updates) and is gone through in full on reconnecting.
- **A failing session no longer blocks the others**: it moves to the end of the queue, with a growing wait of up to 30 s.
- **One Mac's "Wrong code" permanently blocked reconnection to another.** The rejected code was stored without the Mac and
  was not cleared on a successful connection: after trying the code against another Mac on the network, the iPhone no longer
  connected to its own automatically, and the pill said "Wrong code" with the right code. It is now stored per Mac and
  cleared on connecting.
- **Texts**: when finishing with no Mac in sight it no longer says "Send them from Sessions", but that they will upload by
  themselves to "Mac" as soon as it is in sight. A manual send of a session the link is already uploading is rejected for any
  session in the queue, not only the open one (two sends at once would write the same `.part`).
- **Testing**: `-serviceName` as a launch argument of ReconStudio, so that the test copy advertises itself under another name
  and the simulator does not call the real ReconStudio.

**Verified**: 105 + 41 tests (5 new), CaptureApp (simulator and generic iOS) and ReconStudio with no warnings. End to end
with the simulator and the test copy: guided capture with the Mac up to date ("45 on the Mac" with 45 photos); Mac closed
halfway (it had 52 of 60), "Finish" without the Mac, simulator shut down and booted again with the new app, Mac back → the 8
photos and the manifest arrived on their own in ~2 s, the Mac made the STL without anything being touched (110.1 × 95.3 ×
83.2 mm, scale from the sheet with the measurements typed on the iPhone) and the queue ended up empty.

**Still open**

- After restarting the app, the iPhone does not show the Mac's status ("Processing…", "STL ready") for the scan that finished
  before it was closed: `lastFinished` lives only in memory.
- Live states are sent from loose tasks (`pushState`); their order of arrival is not guaranteed (harmless: the Mac draws the
  last one, but could draw an earlier one for an instant).

## Round 4 — automatic processing on the Mac

Reviewed: `AutoPipeline` (quality and pruning, reconstruction, scales, crop, diagnosis, STL), its queue in `StudioModel` and
what happens to the STL afterwards.

- **The STL did not follow the scale.** If the scale changed after processing (recomputing with the measured sheet, calipers,
  preferring another source), `exports/part_scaled_mm.stl` and the size in the bottom bar kept the old scale while the
  inspector already showed the new one: "Show the STL" gave a file with the wrong scale and only ⌘E fixed it. This is now
  detected (`AutoPipeline.stlScaleIsStale`, comparing with the scale recorded in `auto.json`) and the STL is remade by itself
  in a second, without reconstructing (`AutoPipeline.refreshSTL`); it is noted in the log and, if the iPhone is watching that
  scan, it gets the correct size. If it fails, it is not retried with the same scale. With a test.
- **Scale source warning with a fixed 2% threshold**: it warned about ARKit 2.5% off the sheet (normal: ARKit is ±1.5%) and
  stayed quiet about LiDAR 1.5% off (abnormal: ±0.5%). It now uses the same criterion as the inspector (combined 2σ).
- **"ARKit ±0.5%" in the scale step** was the spread of the trajectory, not its accuracy (±1.5% at least), and written with a
  decimal point: now "ARKit ±1.5%".
- **Performance**: the diagnosis seemed to take 12 s out of 29 s, but that was the debug build; optimized it takes 0.2 s. No
  changes.

**Verified**: 105 + 42 tests (1 new), CaptureApp (simulator and generic iOS) and ReconStudio with no warnings; `scanit auto`
on a synthetic session with ARKit 2.5% off: 32 s, STL 110.0 × 95.3 × 80.1 mm from the sheet, no false warnings.

**Still open**

- See the STL being remade in the Mac app when "Prefer" is changed (the user was using the mouse; covered by the engine
  test).

## Deleting scans

"I can't delete scans in the apps":

- **iPhone**: it was only possible by swiping a row left in the inbox, with no hint and no confirmation. Now also: "Select"
  to delete several, long press, and "Delete scan" inside each scan; always with a confirmation that says what is lost (the
  photos on the iPhone, for good; the Mac copy is not touched) and warns if it has not finished uploading to the Mac.
  Deleting the open scan closes it like "New scan"; if it was being sent by hand, the send is cancelled.
- **Mac**: there was no way to delete a scan. Now "Move to Trash" on right click in the sidebar, in Session (⌘⌫) and with the
  ⌫ key in the list, with "Undo" in the notice; the next one in the list is selected. It is not allowed while processing (it
  offers "Cancel processing") or while it is arriving from the iPhone.
- Guides updated in both apps.

**Verified**: tests and all three builds with no warnings; in the simulator, deleting two with "Select" (confirmation and
list up to date) and the swipe; in the Mac test copy, Session › Move to Trash and "Undo" with two test scans.

**Still open**: if a scan that the iPhone still has in its upload queue is deleted on the Mac, the iPhone uploads it again on
reconnecting.

## Small window on the Mac

"It breaks when the window is made small, especially in Assistant". With the window at its minimum (1100 px) and the sidebar
and inspector open, the center was left with ~470–550 px:

- **Assistant**: two columns with minimums of 380 + 420 px pushed the sidebar and inspector out of the window (cut off). Now,
  with room, two columns (minimums 320 + 320); if they do not fit, a "Review · Conversation" selector at the top and one
  column (like Mail or Notes in a narrow window).
- **Live**: camera + preview (340 + 400 px) did the same. They now fit together from 660 px and, otherwise, a "Camera · 3D
  preview" selector. The inspector, which in live view only said "No selection", is hidden and the capture gains the space
  (its button is disabled); on returning to the scan it reappears if it was open.
- **Photos**: "Analyze and prune", "Analyze only" and "Include all" came out cut off ("Analy…"): with titles if they fit and
  icons only (with help and a VoiceOver name) if not; the counter becomes "60/60".
- **Diagnosis**: "Mesh" and "Coverage" stack when they do not fit side by side.
- **Toolbar**: below 1120 px the view selector shows icons only; before, "Process" and the inspector button hid behind the overflow chevron.
  (A macOS segment only respects the system label styles.)
- **Model**: the measurements capsule does not break into two lines: if it does not fit, the scale source is removed (it is
  in the inspector).
- With all this the window can be smaller: minimum 980 × 640 (before 1100 × 700).

**Verified**: tests and ReconStudio with no warnings; in the test copy, at 980 px wide, Model, Photos, Diagnosis, Assistant
(Review and Conversation) and Live with nothing cut off and no sidebar/inspector pushed out, and at 1512 px both columns and
the selector with titles.

## Round 5 — Mac 3D viewer and layers

Reviewed: `ModelViewer` (`OrbitARView`, entity construction) and `ModelStage` (layers, loading, points).

- **With "Isolated part" (the default layer) points were picked on the whole mesh**, table included: a click in the gap where
  the table had been marked a point on the invisible table and the A–B measurement came out wrong. They are now picked on the
  mesh that is visible (`pickRays`, the isolated part, in the same coordinates).
- **The markers were rebuilt on every redraw** (`setMarkers` in every `updateNSView`, which during processing arrives many
  times per second): now only if they change.
- **Panning the view**: ⌥ + drag, or right button; before, it was only possible to rotate around the center. "Frame" goes
  back to the center.
- **Keyboard and VoiceOver**: arrows to rotate (⌥ + arrows pans), + and − to zoom in; the viewer is announced as "3D model of
  …" with how to operate it.
- **Light/dark mode**: the background was fixed on opening; it now follows the appearance change.

**Verified**: tests and all three builds with no warnings; in the test copy, a point on the isolated part lands on its
surface and the arrows rotate the model with the marker on it.

**Still open**: the + and − keys could not be tested with the app in the background (a limitation of the tool).

## Round 6 — inspector: scale and export (Mac)

Reviewed: `ScalePane`, `SheetSection`, `ExportPane` and `exportSTL`.

- **The other scale sources were colored with fixed thresholds (0.5% / 2%)**: ARKit 2.5% off the sheet showed in red, and
  that is normal for ARKit. The color now comes from what is expected between the two sources
  (`ScalePrecision.expectedDifference`, 2σ: green inside, orange up to 3σ, red beyond), with the percentage using a comma and
  a help text saying up to how much is normal. With a test.
- **Changing "Isolate the part" or "Rest it as it stood on the sheet" did not remake the saved STL**: round 4 only covered
  the scale. Both switches now remake the STL in a second (`rebuildSTL`, shared with the scale) and record it in `auto.json`.
- **"Export STL" did not ask where to save**: it wrote `part_scaled_mm.stl` inside Application Support and showed it in the
  Finder. It now opens the save panel with the scan's name (`Pieza 2026-12-18 10.36.stl`), says whether it has metric scale
  and offers "Show" when done. The processing copy stays in `exports/`.
- Mac guide updated.

**Verified**: tests and all three builds with no warnings; in the test copy, ARKit 2.5% off the sheet in green, "Isolate the
part" off → "STL updated with the whole mesh" and `auto.json` with `cropped: false`, and the export panel with the scan's
name (cancelled, nothing saved).

## The assistant erased its results

"I tried the AI, it was showing results and all of a sudden everything disappeared". In the library: the review started at
11:39:46 (`diagnostics.json`), `session.json` was rewritten at 11:45:27 with `preferredScaleSource` = the same source already
in charge, and `assistant_report.json` was never saved: the review was cut off halfway.

- **Cause**: `AssistantModel.invalidate` (called by almost any change in the inspector: preferred scale, calipers,
  dimensions, crop, orientation, scale from sheet or LiDAR, end of processing) cancelled the review in progress and emptied
  the conversation, findings and report. And the "Prefer" selector saved even if the source already in charge was chosen.
  Switching sessions did the same.
- **Now**: the assistant's state is per session (`FolderState`). A change in the data erases nothing: it marks what is shown
  as "from before" (orange notice and "Review again"; in Diagnosis, "Run diagnosis") and the next review recalculates.
  Switching sessions parks the conversation (a review in progress keeps going and saves its report) and coming back restores
  it. The conversation is saved in `exports/assistant_chat.json` (without images), so it also survives closing the app.
  Setting the same value again in the inspector no longer counts as a change (`mutateSelected`), and "Prefer" ignores the
  source already in charge.
- New test target `ReconStudioUITests` (2 tests: a change does not erase the conversation; going to another session and back
  restores it).

**Verified**: 105 + 42 + 2 tests and all three builds with no warnings; in the test copy, with a saved conversation, turning
off "Isolate the part" leaves it in view with the notice "This review was made with the earlier data".

## The user's two captures, the flash and improving the Mac app

**Why the second capture came out worse** (library, read only): the spray can was done in manual mode at 48 MP, ISO 160, with
a label full of text and a white background. The second one (a plain gray aluminum hub, with its cable, in the shadow of the
monitor) was done in guided mode at 12 MP with ISO 3024. In addition, the iPhone failed to locate the part when "Start" was
pressed (few points and the table not detected): it assumed it was "at 30 cm", with no table height, and the Mac had nowhere
to cut the base: the whole sheet of paper ended up in the STL (190 × 178 × 96 mm). The scale from the sheet was good (0.41 mm
residual); ARKit, in that light, was off by 9.7%. The flash would not help: it moves with the phone and every photo comes out
lit differently.

**Capture**
- Mac: with no table from the iPhone, cut by the plane of the sheet (known from the QRs) and cylinder from it; the saved crop
  is redone if what defines it changes (`CropVolume.make(…sheet:)`, test with the two old symptoms).
- iPhone: the sheet locates the table and, if the part is not visible, the part (`CalibrationSheet.place`, test); it does not
  start blind (a second "Start" goes ahead anyway); low light from the sensor's real ISO; ISO/exposure/aperture in the EXIF
  of guided photos; suggestion of 48 MP manual mode for small or smooth parts. Guide updated.

**Assistant**
- Visible reasoning (Claude `display: summarized`, OpenAI `reasoning` summary with fallback if the model does not support it,
  Gemini `includeThoughts`), live steps with icon and status, formatted answers and a new composer.
- Full session context in the first message and in `get_session_context` (capture, ISO, exclusions, scale with uncertainties,
  processing, crop), and "What the assistant receives" to see it.
- `propose_action`: changes applied with a button (scale, crop, resting pose, excluding photos, reprocessing).

**Mac**
- Viewer: bed grid every 10 mm and bounding box of the part in the STL's frame; Front/Side/Top/Iso views.
- Library: search, sorting and a thumbnail with the render of the part.
- Export: STL or 3MF, material, shrinkage and XY clearance, weight and time estimate, "Open in …" and STL to drag. New
  `ReconEngine/Print` engine (3MF with its own ZIP, settings, estimate, slicers) with tests.

**Repair for printing** (new `MeshRepair` engine in ScanCore, 29 tests): weld, remove broken and duplicate triangles, remove
loose pieces, orient faces, cover holes of up to 30 mm (marking what was made up) and measure thin walls. On the Mac: "Repair
for printing" when exporting (without touching the session's model), "Print check" (ready or what blocks it), "Thin walls"
layer in the viewer; automatic processing saves `print_check.json` and the assistant receives it.

**Still open**: test sheet-as-table detection on the iPhone; the slicer identifiers could not be checked (none is installed
on this Mac).

## Processing: mesh accuracy

**Validation against ground truth** (`scanit compare`: reconstructed surface − truth in the sheet's frame, with and without
position; a translation changes no dimension):

| Synthetic scene | With RealityKit's crop | Without it, mesh bounded to the part |
|---|---|---|
| Stone (rounded, 107 × 93 × 83 mm) | +0.65 mm (sides +0.91) | **−0.02 mm** (P10 −0.08 · P90 +0.03) |
| Bracket (70 × 45 × 12 + Ø10 + Ø16) | −0.02 mm · Ø10.03 | **−0.02 mm · Ø9.98 · Ø16.01 · axes 35.97** |

The "swelling" that was visible came from RealityKit's automatic crop (`isObjectMaskingEnabled`): on rounded, tall parts it
widens the sides by 0.4–0.9 mm; removing it never makes things worse. In the user's capture (USB‑C hub, a copy in the
scratchpad) the reconstructed sheet went from +1.06 mm to +0.26 mm above the real paper.

**Changes**
- Guided captures: without RealityKit's crop and with the mesh **bounded to the part** in a second phase of the same session
  (poses → alignment with ARKit → box of the crop cylinder, in the model's frame; the `transform` of `Geometry` moves the
  output model, so it is not used). Unbounded, the polygons went to the surroundings (5,150 triangles for the hub versus
  25,990 bounded). Manual: RealityKit's crop is kept (there is no other way to remove the surroundings).
- Measured reconstructed sheet (`SurfaceBias`, `scanit bias`): the base cut goes above that layer (median + 3σ + 0.4 mm) and
  the base is brought down to it; the sheet flaps stuck to the foot are removed. Hub: from 177 × 177 × 105 mm (with the disc
  of sheet) to 35.9 × 123.4 × 105 mm; bracket: from 77.6 × 51.1 to 72.7 × 46.9 (plate 70.1 × 45.2).
- Part with little texture: if RealityKit aligns less than 75% of the photos, it is repeated with high `featureSensitivity`.
- **Part accuracy** (per scan, in `session.json`, Inspector › Export): repair, compensate the surface (with dimensions, no,
  or by hand), fit scale and surface to the caliper dimensions (`DimensionFit`, Bayesian: separates scale from swelling with
  one outer dimension and one hole) and straighten flat faces and holes (`FeatureSnap`; a hole with a dimension ends up
  exactly at that size). It is applied by the processing STL, the 3MF, the export and the estimate; the summary goes to
  `exports/print_prep.json` and to the assistant, which can propose these settings.
- New engines in ScanCore (parallel agents, merged): `SurfaceOffset` (mitered offset), `FeatureSnap`, `DimensionFit` (30
  tests) and the synthetic bracket `scanit synth --part bracket` (5 tests).

**Follow-up**
- The user's hub processed again in their library: 182 s, without RealityKit's crop and bounded; STL 36.2 × 122.7 × 104.2 mm,
  25,490 triangles, without the disc of sheet.
- "Base 0.2 mm low": it was not the processing but the synthetic scene, where the paper was 0.2 mm below the part (so that it
  does not flicker with the stone). The bracket now rests on the paper: plate thickness 11.99 mm (nominal 12).
- Base cap rewritten: polygons with holes (a loop inside another is a through hole and is not covered; before, it was closed
  at the bottom), loops touching at a vertex separated, and the triangles lying flat in the cut plane removed. The hub went
  from 4 uncovered holes and 8 edges shared by more than two faces (all at the base) to a closed mesh.
- Finding: in the bracket, RealityKit closes the Ø10 hole at 4.6 mm from the base (from above the bottom of a 12 mm hole is
  not visible). A complete through hole needs the pass with the part flipped.

**Reference part (the user has no calipers)**: File › "Save reference part for printing…" writes the validation bracket (70 ×
45 × 12 mm, Ø10 through, Ø16 × 14 boss) as STL; once printed (with marker dots to give it texture) and scanned, Diagnosis ›
Reference part › "Compare with the design" measures length, width, thickness, height, Ø of the hole, Ø of the boss and
distance between axes with the detected features (`ReferencePart`, `exports/reference_check.json`, also in the assistant's
context; `scanit reference`). With the synthetic bracket: 69.87 · 44.94 · 11.99 · 25.94 · Ø9.99 · Ø16.03 · 35.89 → mean error
0.06 mm. The real result includes the printer's error (≈ 0.1–0.2 mm).

**Keeping the sheet out of sight**: the viewer always opens with the isolated part (the switch is no longer remembered).
Reconstructing only the part plus a strip of sheet was tried (box measured in the sparse cloud over the paper): the bracket
came out just as well, but the user's hub came out cut off (26.5 × 65 × 91.8 mm instead of 35.6 × 122.8 × 105: the cloud has
almost no points on the cable), so the box is still the guided capture's cylinder. What remains from that test: the base goes
down to the plane of the codes when the paper cannot be measured (before, it stayed 0.6 mm high; bracket: thickness 12.07)
and the paper is measured away from the frayed edge of the mesh.

**Still open**: scan the printed reference part (real validation); warn in the diagnosis about holes that do not reach the
base (possible through hole not photographed); manual mode still uses RealityKit's crop (possible swelling: compensate with
dimensions).

## Mac performance ("there is lag when switching tabs")

Measured with `sample` (1 ms) on a Release build, the library copied from the user and the iPhone simulator sending the live
view:

| | Before | Now |
|---|---|---|
| Idle CPU with Model open | 45–63% | 0.2–0.4% |
| Idle main thread | 91–99% busy | 0% |
| Returning to Model | rereads and rebuilds everything ("Loading mesh…") | instant |
| Work per tab change | blocked by the continuous redraw | ~70 ms |

Causes and fixes:
- **Live view**: every frame from the iPhone (8/s) was decoded on the main thread and rewrote `model.live`, which is read by
  the root, the sidebar and every row: the whole window was recalculated 8 times per second. The frame now goes in its own
  property, is decoded off the main thread and only if the camera is being watched; the root and the rows read summaries
  (`liveActive`, `liveCaptureRoot`) that change only when there is something new.
- **3D viewer**: RealityKit draws at 120 Hz on the main thread while the view is in the window (`ARView`'s frame rate
  preference does nothing on macOS; hiding it is not enough either). With the part still for 1.2 s, the viewer shows a
  picture and takes the view out of the window; any interaction or change puts it back (without flicker).
- **Infinite animations**: the pulse of the "Live" icon (and the "Processing" one) forced, with Liquid Glass, a repaint and a
  wait for the window server on every frame (~30% of the main thread). Static icons.
- **Model tab**: cache of mesh, entities, layers, isolated part and bed for the last two scans (before, the OBJ was read
  three times and the texture built on the main thread every time).
- **Export**: repair, features and estimate are not repeated if nothing changed.
- Fixed along the way: the bed and the box were not drawn if the layers arrived before the mesh.

## iPhone performance

- Guided capture: `shutter` changed on every frame (30/s) and `dome`/`captured` were computed from it, so the dome and the
  map were redrawn 30 times per second without anything changing; `trackingProblem` was also assigned on every frame. The
  shutter is now not observed, and what the views see is copied only when it changes. Measured in the simulator while
  scanning: SwiftUI work on the main thread drops by half (5.2% → 2.6%).
- Scan list: the `session.json` files (hundreds of KB with photos) are read off the main thread, with an indicator until they
  arrive (without the momentary "No scans yet").
- Reviewed and already fine: the status to the Mac goes at most 3 times per second and only if it changes; previews are
  encoded off the main thread; the Vision outline 2–3 times per second (less with a hot iPhone).

## iPhone: focus that follows the part and an adjustable dome

- **Focus**: on pressing "Start" it was locked together with exposure and white balance, so when moving closer or farther the
  part came out of focus. Now only exposure and balance are locked (constant color) and the app drives the focus: point of
  interest at the center of the part (projected with ARKit), focus at the start, when the distance changes by 10% and right
  before each photo (it waits for it to finish, at most 0.7 s). Not tested on a real iPhone (the simulator has no optics).
- **Dome**: its size comes from the estimate of the part's size (1.7 × its radius); if the estimate came out large (low
  light, background inside the silhouette, "Start" without finding it) the dome was huge. It is adjusted by pinching on the
  camera or with − / + ("Dome · N cm"), and is saved in the pass: the Mac isolates the part with that size. Tested in the
  simulator (10 → 6 cm with −, 6 → 26 cm pinching; `session.json` updated).

## iPhone: more comfortable capture without losing quality

"Very sensitive to movement and sometimes it demands awkward angles if I can't get around the part":
- Low ring at 18° (before 10°: the phone almost level with the table); middle one at 38°.
- Radius of each point 11° (before 8.5°; the points are 15° apart) and 0.15 s of stillness (before 0.25 s). The motion limit
  still comes from the exposure (no more blurry photos) and every photo goes through the sharpness check: a blurry one is
  retaken.
- **Can't reach**: skip the point being asked for or a whole side (±60°, all heights). What was skipped is not asked for (if
  passed over, it is photographed anyway) and is saved in the pass.
- **Turn the part and complete**: with skipped points, at the end the part is given a half turn on the sheet and the new pass
  asks only for what was missing, rotated 180°, from the same spot (`rotationDegrees` in the pass).
- Mac: if the part moved between passes (flipped or turned), RealityKit's crop comes back (needed to join the passes; since
  the previous change it was off in every guided capture, also when flipping).
- Tested in the simulator: 18 points skipped on one side, accessible side completed with 42 photos, turned pass with those 18
  points. Not tested on a real iPhone or processed on the Mac with an actually turned part.


## Part outline and segmentation

"Can we improve outline detection and segmentation?"
- **Diagnosis**: with the part on the calibration sheet, Vision (generic foreground) returned sheet and part as a single
  instance: the iPhone's live outline and the masks of every photo cut out **the whole sheet** (all the hub photos). Without
  a sheet (the spray can) they already worked well.
- **`PartSegmenter`** (ScanCore): Vision on a crop around where the part is; the sheet goes outside the crop and stays as
  background. It discards what behaves like a support (contains ≥ 2 of the sheet's codes or, in a crop, occupies three sides
  or almost everything), keeps what falls in the expected region (or under the focus point and whatever touches it) and, if
  the part goes past an inner side (a cable), enlarges the crop once. `ShotCamera` projects the part's cylinder with the
  ARKit pose of each photo (convention checked with the hub's codes: 5–41 px of reprojection error in 4032 px photos, versus
  hundreds with the other one).
- **iPhone**: the live outline looks around the cylinder of the already fixed part or of the last silhouette; while aiming,
  the sheet codes read < 1.5 s ago mark the background. The masks of each photo use the pass's cylinder and the codes read in
  the photo, and are saved as `masks/NNNN_part.tif`.
- **Mac**: `PartMasks` (and `scanit masks`) recomputes the part masks: around the reconstructed part if there is one,
  otherwise from the iPhone's cylinder. Automatic processing does it by itself before reconstructing in guided captures or
  captures on the sheet that have no `_part` masks (the old ones are not deleted). Photos › "Isolate the part" does it by
  hand. When passed to RealityKit they are enlarged by 0.5% of the side (so that it does not eat a cable).
- **Measured**: the user's hub (copy): 43/43 photos with part and cable isolated in 3 s (with the mesh; 39/43 with only the
  iPhone's cylinder). Reconstructed with them: 43/43 aligned, 35.6 × 123.2 × 104.5 mm (before 35.6 × 123.8 × 104.5),
  watertight, somewhat cleaner base and **134 s versus 168 s**. Synthetic bracket with exact masks: same accuracy (±0.02 mm)
  and STL of 70.4 × 45.4 mm (nominal 70 × 45). Fixed the processing deciding whether to use masks before recomputing them.
- **Still open**: sometimes a loose bit of sheet stays stuck to the base (it also happens without masks: 81.8 mm of plate
  length in a synthetic bracket); it can be removed with the masks and poses (what projects outside the part in most photos).
  The live Vision outline cannot be tested in the simulator (it uses the scene): not tested on a real iPhone.

## Sheet remnants stuck to the base

- **What happened**: sometimes RealityKit leaves a piece of sheet raised next to the foot of the part, higher than a flap
  (flap cleanup only removes what is ≤ 1.5 mm from the cut), and it ends up in the STL: a 70 × 45 mm synthetic bracket
  measured 81.8 × 56.3, with or without masks.
- **`SilhouetteCarve`**: with the part masks (`_part.tif`, 640 px, 0.4% margin) and RealityKit's poses it counts, per vertex,
  in how many photos it is seen and in how many it falls outside the silhouette; outside in ≥ 60% (and seen in ≥ 4 photos) is
  a remnant. It is saved in `exports/silhouette.json` (tied to the mesh by number of vertices and triangles) and is applied
  by `MeshCrop.removeSkirt`: remnants do not count for the part's footprint, are removed if they fall outside it and only up
  to 8 mm above the cut, and their edge goes down to the plane so that the cap closes the base.
- **Why those limits** (measured):
  - Removing at any height, in the hub it ate the cable (552 vertices at 78–88 mm: Vision does not always pick up the whole
    cable and it falls outside in half of the photos). With the 8 mm band, in the hub it touches only 2 vertices: same mesh,
    closed, 123 mm with the cable.
  - Also removing what is inside the footprint left the base open and the part lost 1.8 mm of height.
  - With a silhouette margin of 1.2%, remnants survived ~4 mm from the part.
- **Result** (synthetic bracket, nominal 70 × 45 mm, Ø and thickness unchanged, always closed): without masks 81.8 × 56.3 →
  70.8 × 45.8; Vision masks 82.3 × 59.6 → 72.3 × 47.6; full automatic processing 77.0 × 51.2 → 72.9 × 47.3; with exact masks
  or masks from the sheet, no changes (70.4 × 45.4 and 70.6 × 45.4). In the synthetic truth, none of the removed vertices
  belonged to the part.
- It is computed in the "Isolating the part" step of automatic processing and on pressing "Isolate the part" (which also
  remakes the STL right away). Only with the calibration sheet (its plane and the mm per unit are needed).
- **Still open**: sometimes a thin fin remains on the cap (+1…3 mm at a corner); without a sheet (ARKit table only) it is not
  applied.

## Review of the two spray can captures

The 11:31 (previous version) and 11:42 (already with the new segmentation) captures of the same spray can, without a sheet.
- **11:42 came out cut off (127.8 mm, open base)**: the iPhone did not locate the part when "Start" was pressed (default
  radius 5 cm and height 10 cm, no table: "assumed at 30 cm") and the Mac bounded RealityKit to that cylinder: the mesh
  itself was only 139 mm. The part masks of the 60 photos were fine.
  - With part masks in ≥ 80% of the photos, or with no measured table, the reconstruction is no longer bounded to the
    iPhone's cylinder (`AutoPipeline.shouldBoundReconstruction`): the masks already isolate the part.
  - The crop is enlarged to as far as the part reaches according to the photos (vertices inside the silhouette in ≥ 75% of
    the views, `SilhouetteCarve.partBounds`), and with no table or sheet the base is cut at its lowest point and covered.
  - Result: 55.2 × 54.1 × 193.9 mm, closed.
- **11:31 lost 11 mm of foot**: the ARKit table ended up ~11 mm high and the cut ate the base. If the photos see part below
  the ARKit table (≥ 2% of the vertices, and ≤ 25 mm below: any lower could be a reflection), the cut goes down to its lowest
  point. With the sheet nothing changes (its plane is precise). Result: 190.7 mm; the two captures now agree within the ARKit
  scale difference between them (1.6%, the same as in the diameter).
- **Scale without a sheet**: ARKit gives Ø 53.1 and 53.9 mm in the two (standard 53 mm can): ±1.5% is what to expect; for
  precise dimensions, the sheet or a caliper dimension.

## Dents in parts of revolution

`RevolutionFit` (ScanCore) and `PrintPrep.revolution` (auto / yes / no, in "Part accuracy"):
- Axis among X, Y, Z and the principal one; 1 mm slices; radius of each slice with a radius–height line (shoulders and cones
  do not count as out-of-roundness). A slice is circular if ≥ 50% of its points are on the circle (± 3.5% or 0.35 mm) and ≤
  12% stick out: dents sink in; the corners of a hexagon, a square or an oval stick out and are not touched.
- Correction of up to 8 mm (30% of the radius) inward and 1.5 mm outward (3 mm when forced): a real protrusion is not
  flattened. What exceeds the limit in a circular zone follows its neighbors (no craters); so does an isolated spike. The 1
  mm fin that the base cap leaves in the bottom 2 mm goes to the profile radius.
- In automatic, only if ≥ 60% of the height is circular. Spray cans: 73–86% circular, mean correction 0.2–0.4 mm, median Ø
  53.1/53.9 mm; the hub and the bracket are not touched (0–4%). Tests: dented can round again (< 0.15 mm), cone with a step
  preserved, hexagon and box intact.
- `scanit revolve <session> [--force]`.
- Still open: if more than half of a section is sunken (the shoulder of the 11:31 capture) it is not corrected (the true
  radius is ambiguous), and a 2 mm bump in the 11:42 one is respected as a possible protrusion.

## Assistant: it repairs on its own

New tools (`AssistantEdits.swift`), with the permission "Allow it to repair the part" (yes by default):
- `inspect_print_mesh` (the part as it would be printed, with an optional shaded image), `apply_print_fix` (repair, surface,
  dimensions, straighten, revolution), `clean_remnants` (part masks + sheet remnants + crop to the part), `set_crop`,
  `undo_edit`, `list_edits`.
- They only change the print preparation, the crop and the remnant cleanup, never the reconstruction. Each change is recorded
  in `exports/assistant_edits.json` with before/after; the Assistant tab shows it with "Undo", and the app remakes the STL
  and the viewer at the end of each turn. Processing again, excluding photos or changing the scale are still proposals with a
  button. Up to 20 tool calls per turn (before 12).
- The prompt asks it for the method: look → one justified change → check → undo if it gets worse.
- Test with a mock provider: apply, undo, and without permission nothing changes. Not tested with a real model (no paid
  calls).

## Dome and photo warning

- The dome was drawn with the horizontal radius of the part: on a tall part (24 cm spray can) it was smaller than the part
  and floated on its upper half. It now wraps the whole part (the sphere that contains it).
- The diagnosis warned "few photos (57); 150–200 are recommended" after a complete 60-photo dome: with the dome complete it
  only warns if fewer than 40 remain after discarding the blurry ones.
- The 60-point dome worked well in both captures (57–58 aligned out of 58–60; 92–100% coverage not counting the base). What
  failed was locating the part at the start; the Mac no longer depends on that.

## "I see no differences in the first one" (after processing again)

- Both processed fine (11:31: 54.6 × 54.3 × 190.7 mm; 11:42: 55.1 × 54.6 × 193.9 mm; revolution applied over 71 and 87% of
  the height), but in "Isolated part" the viewer showed the cropped mesh WITHOUT preparation: repair, dents, straightening,
  dimensions and the assistant's changes were only visible in the STL. The layer now shows the part as it is printed
  (`ViewerLayers.printedMesh`: `PrintPart.prepare` without resting it on the bed and returned to the model's frame) and is
  remade when the preparation changes. Checked on a copy: 11:42 comes out as a clean cylinder; in 11:31 the dent in the
  shoulder remains (more than half a turn sunken, see above).
- The 11:42 STL had "4 holes, 5 edges with three faces, walls of 0.01 mm": it was caused by squashing against the wall the 1
  mm fin left by the base cap (it joined its faces). Disabled (`clampBaseFin`, `scanit revolve --fin`): now "Ready to print";
  the fin remains as a thin wall warning.

## Processing with or without AI

- "Improve with AI when done" (Inspector › Processing, off by default): when automatic processing ends, the assistant is
  given the task of leaving the part as good as possible for printing (`AssistantSession.Goal.improve`): it looks at the part
  as it would be printed, applies one by one the fixes that the data justify, checks each one and undoes what makes it worse;
  what needs processing or photographing again stays as a proposal or in the plan. It implicitly carries permission to change
  the part. When it finishes, the app remakes the STL and the viewer.
- "Improve now" does the same with an already processed part. It uses the Assistant's provider, model and key; each part is a
  paid call. Without AI, processing is the same deterministic one as always.
- Test with a mock provider (improvement task in the first message, change applied and saved). Not tested with a real model.

## Texture as corrected as the isolated part

"The isolated part is much smoother than the textured view": they are two meshes. The isolated one is the one that gets
printed (prepared: repaired, dents corrected…) and has no texture (the printer does not need it); the textured one was the
reconstruction as it was.
- With "Isolated part" + "Texture", the viewer now shows the textured OBJ cropped like the part and with the SAME revolution
  correction (`RevolutionFit.apply(_:fit:)` with the fit of the cropped mesh, `ViewerLayers.printedTexturedOBJ`). With
  "Shape", the mesh that is printed. Turned off, the reconstruction as it came out of the photos (to judge the capture).
- The textured crop (`MeshCrop.applyTextured`) also removes the flaps and the sheet or table remnants at the foot, like the
  printed mesh (without moving vertices: the texture is not distorted). Fixed along the way the matching of triangles after
  filtering.
- Checked on copies of the two spray can captures: the can comes out straight, with its label, without dents and with almost
  no fringes at the foot.

## Claude Code repairs the parts

- `scanit mcp [sessions-folder]`: MCP server over stdio (JSON-RPC 2.0, one message per line; by default the ReconStudio
  library) with the assistant's tools: `list_sessions`, diagnosis (`get_diagnostics`, `get_session_context`, `render_view`,
  `list_photos`, `get_photos`, `measure_features`, `check_known_dimensions`) and repair (`inspect_print_mesh`,
  `apply_print_fix`, `clean_remnants`, `set_crop`, `undo_edit`, `list_edits`). Each one takes `session` (id, its beginning,
  name or "latest"). After every change it remakes the STL and the print check. The server instructions summarize the method
  (look → one change → check → undo if it gets worse).
- This way Claude Code works with the user's subscription, without an API key. It is connected with `claude mcp add scanit
  --scope user -- <repo>/Packages/ReconKit/.build/release/scanit mcp`.
- Tested with a test MCP client on a copy of the library: initialize, tools/list (14), list_sessions, inspect_print_mesh with
  image, apply_print_fix with the STL remade, list_edits, undo_edit and errors.
- Still open: without the flattened base fin (see above), the 11:31 STL measures 57.4 mm wide instead of 54.3 (the 1 mm fin
  counts in the bounding box); the foot of parts of revolution has to be rebuilt instead of squashed.

## Having the AI leave the part perfect by measuring, not just looking

- **`SurfaceDefects.find`** (ScanCore): bumps, dents and holes with center, size and height/depth in mm, and whether they are
  on a flat face. Reference: at each vertex, a robustly fitted quadric (Tukey) on the RING of neighbors between 0.45 and 1
  radius with a similar normal, extrapolated to the center; it only counts if the ring surrounds the vertex (9 of 12 sectors)
  and the deviation is credible (≤ radius/3). Tried before: Taubin smoothing (it does not see defects of a few mm: it is a
  low pass that preserves them) and the quadric over the whole disc (it bends toward the dent). The base cap does not count.
  Test sheet: 0.9 mm dent measured as 0.75; 0.7 bump measured as 0.66.
- **`ShapeConformance`**: each flat face P* and hole/boss C* with its deviation from the ideal shape (RMS, how much it sticks
  out and sinks, where) and, in parts of revolution, the least round sections.
- **`MeshEdit`** in `PrintPrep.meshEdits` (STL frame, in order; applied at the end of `prepare`, and the viewer undoes the
  bed placement with `Prepared.bedShift`): `smooth` (projects the zone onto the surface of its neighbors), `flatten` (against
  the surrounding face or an exact plane, only what is on that face: it does not flatten another parallel face), `cylinder`
  (exact radius), `round` (large dent in a part of revolution → healthy radius of each section + smoothing) and `fill_holes`.
  They are also visible in the textured isolated part.
- **Assistant tools (and `scanit mcp` tools)**: `find_defects` (with `scale_mm` and a color map of the deviation),
  `render_region` (close-up of a zone, shape or deviation), `edit_mesh` and `perfect_shape` (make a detected shape exact,
  with the diameter from a dimension if known), with before/after in mm. `undo_edit` of an intermediate change first undoes
  the later ones (before, it erased them without marking them). Up to 40 tools per turn.
- **Tested** with an MCP client on copies: synthetic bracket with no local defects and its shapes at 0.07–0.14 mm RMS; hole
  C2 to exact Ø10 (RMS 0.13 → 0) and Ø 10.00 on measuring again; face P2 0.105 → 0.050 mm RMS without touching the top of the
  boss (the first version flattened it: fixed with a test); spray can: bump/dent pair 0.72 → 0.18 mm, dented shoulder of the
  11:31 one filled with `round`. Hub: defects of 0.3–1.2 mm.
- **Still open**: on the top and shoulder of the spray can (strong curvature, push button) 1–2 mm bumps appear that are real
  shape: they have to be looked at before being touched (the AI has this in its instructions).

## Claude live, touch-ups that survive reprocessing and fidelity to the photos
- **Touch-ups that refit themselves**: `perfect_shape` stores the intent ("this face is flat", "this hole is Ø8") with
  `MeshEdit.refit` (and `fixedRadius` if the diameter is a known dimension); when applied it measures the plane again (median
  of the distance of the nearby vertices that face the same way) or the cylinder axis (least-squares circle) on the mesh of
  that moment. Processing again (a mesh half a millimeter different) no longer imposes the old position. Each touch-up stores
  the reconstruction it was made on, and preparation warns if it is a different one. Test with the part moved 0.6 mm.
- **Live in ReconStudio**: every 1.5 s the app looks at the session on screen (and every 6 s at the others) — manifest,
  assistant's change list and STL — and, if another program changed it, updates the viewer, the print check and the list,
  with a notice "Claude applied E2 "…" · size". What the app itself does does not count (it is noted as it is done).
  `scanit mcp` rebuilds the STL like the automatic process (it keeps `auto.json` up to date) and redoes its diagnosis if the
  reconstruction changed. Tested with the test copy: the notice and the viewer change on their own.
- **Fidelity to the real part** (`PartFidelity`): the part that gets printed, projected into each photo with its pose,
  against the part mask: overlap (IoU), excess and missing band (mean along the contour and 95th percentile, in mm at the
  distance of the part), mesh zones F* that stick out of the real silhouette in many photos, and outlier photos flagged as
  "bad mask?". In parallel per photo (~5 s with 58 photos). First attempt: the silhouette came out full of holes (front and
  back faces canceled each other when filling): all triangles wound the same way, with a test. Spray can from 11:42: IoU
  0.965, 0.28 mm excess and 0.44 mm missing in the typical photo (1 px ≈ 0.38 mm); photo 15 comes out as a bad mask (it
  swallowed a cable). In the 11:31 one, what is missing concentrates on the shoulder (z 145–167 mm): the dent the user saw.
- **New tools** (assistant and MCP): `get_part_photos` (cutout: the part cropped at higher resolution; outline;
  compare: real contour and mesh silhouette), `compare_with_photos`, `view_part` (the part that gets printed or the
  reconstruction, any angle, new thickness and fidelity modes, markers for holes, thin walls, defects and F* zones),
  `inspect_topology` (boundary and non-manifold edges, holes, components, through holes, volume, T* thin walls with a
  per-vertex thickness map) and `add_known_dimension` (rejects a feature that measures >15% different: with "Fit to my
  dimensions" it would rescale the whole part; undone with `undo_edit`).
- **Processing again from Claude Code**: `request_processing` leaves `exports/processing_request.json`; ReconStudio handles
  it (excludes the photos, sets the detail level and puts it in its queue) if "Allow it to repair the part" is on, and if
  not it shows a notice with a "Process" button. `processing_status` says whether it was accepted, whether it is still
  running and whether there is a new reconstruction. Tested end to end with the test copy.
- **Pending**: the base of parts of revolution still has a thin fin (T1–T5 of 0.13–0.57 mm on the spray can):
  rebuild the foot instead of leaving it like that.

## Real dimensions of the spray can and scale accuracy

- The user gave the spray can's measurements from the internet: Ø 53 mm (standard can size) and ~201 mm tall with the cap.
- Measured body (cylinder C1): 53.25 mm (11:31) and 53.92 mm (11:42): +0.5% and +1.7%, within the ±1.5% of the ARKit
  scale (iPhone 15 Plus without LiDAR or sheet). Height: 190.8 and 193.9 mm. Both captures give the same height/diameter
  ratio (3.60), which scale does not change: either the internet height is for another version of the can or both lose
  ~10 mm; the comparison with the photos only sees ~2 mm missing at the base. Pending: measure it with a ruler.
- **Change**: `PrintPart.prepare` fitted the dimensions assuming a scale of ±0.3% (sheet/LiDAR); now it uses the real
  accuracy of the session's scale (`ScalePrecision`, ±1.5% with ARKit). With the Ø 53 dimension on C1, the two captures
  go to 190.1 and 191.2 mm tall (before 190.8 and 193.9: difference 3.1 → 1.1 mm) and the body to 52.96 and 53.17.
- Dimension Ø 53 ± 0.5 saved in both real sessions with `add_known_dimension` (E30 and E1, undone in "Assistant
  changes"). The height was not saved: it contradicts both captures.

## Capture without going around the part, distance by size and light metered on the part

The user: the dome is better than manual mode, but on a desk or a table against the wall you cannot go all the way around;
it should adapt to large, medium and small parts, and focus should adjust to the part.

- **Reach before starting** (iPhone, "Can you get all around the part?"): full turn, half turn or front only. With half
  turn / front only, each pass asks only for the dome points that fall in the arc in front of you (the turn + 30° of
  overlap, centered on where the person taking the photos is at the start), and at the end the card "Turn 1 of 3 done ·
  I've turned it" asks you to turn the part in place to the right (180° or 120°). `CaptureDome.reachable` uses the ids of
  the whole dome (the part's), so it knows what is missing of the part and nothing is repeated; in the simulator, three
  front-only turns = 25 + 20 + 15 = 60 distinct points.
- **Turn measured with the sheet**: if the part is on the sheet and you turn the sheet with it, the iPhone measures the
  real turn with the markers (`SheetPlacement.turnDegrees`, test with the sign of the heading) instead of assuming the
  nominal one, and the sheet remains valid for scale. If the part turned on the still sheet, the pass records it
  (`sheetTurned = false`) and `MarkerFusion.eligibleShots` no longer puts those photos into the sheet scale (before they
  did: in the model the sheet appeared in two places). The same for "Turn the part and complete" for skipped points, which
  now keeps the dome ids (before they were renumbered and the viewers drew each photo at another point).
- **Interruptions** halfway through the turns: the arc is placed again in ARKit's new world without counting a turn that
  was not made.
- **Distance by part size** (`CaptureFraming`): small / medium / large by the sphere that encloses it; distance so that it
  fills ~60% of the short side of the photo and never closer than the iPhone's minimum focus distance
  (`minimumFocusDistance` × 1.1). The first photo is requested at that distance (0.75–1.4×) and afterwards, as before,
  similar to the first one; closer than it can focus → "Move back: it can't focus this close". The message when pinning the
  part states size and distance ("Medium part: about 10 × 8 cm; photograph it from about 25 cm"). A small part that takes
  up little at the minimum focus distance → it recommends manual mode at 48 MP.
- **Exposure on the part**: the first time the optics are locked, exposure is metered at the center of the part
  (`exposurePointOfInterest`) and it waits for it to settle; in later turns it is not metered again (same color in all
  photos). Focus already went to the part before each photo.
- **Mac**: ARKit scale and per-pass alignment already allowed the part to move between passes; new test with three turns
  from the front only (factor with error < 0.5%, three alignments with residual < 6 mm). The viewer draws each turned pass
  with its points and its turn.
- **Not tested on a real iPhone**: the turn measured with the sheet (the simulator does not turn the part), exposure on the
  part and the real minimum focus distance; the reconstruction of a real capture made by turning the part.

## All viewer views show the same part ("review it in depth")

Discrepancies found in the Mac viewer (the same as before, plus some that were visible):
1. "Isolated part" with **Texture** was not the part that gets printed: it only had the revolution correction and the local
   touch-ups; it lacked the fit to the dimensions (−1.7% scale on the 11:42 spray can), the straightened faces, the surface
   compensation and the repair. Shape and texture of different size and shape.
2. **Coverage** ignored "Isolated part" and showed the whole mesh, table included.
3. **Box and measurements** and the **bed** came from the cropped mesh without preparation: the box did not measure the same
   as the STL (up to 2.6 mm on the spray can) and the bed sat on the table plane, not where the part rests.
4. The **thin wall** markers were offset in height by however much the part was lowered to rest it.
5. The isolated part came out bluish and the reconstruction gray; with "Shape", the texture seams appeared as shadow lines
   (normals split per render vertex).

Changes:
- `ViewerLayers.printedViews`: ONE preparation for everything (shape, texture, gray backing, bed and box). The texture is
  the cropped OBJ with each vertex moved to the nearest point of the mesh that gets printed (`ClosestPointGrid`, new, tested
  against brute force), after undoing the scale change of the dimensions around the center of the base so that it does not
  slide; the triangles the preparation removed (at > 3 mm or 2% of the size) are removed, and underneath goes the part that
  gets printed in gray, 0.12 mm inward, which fills in what appears in no photo (base cap, closed holes).
- Coverage of the isolated part (`printedCoverage`) with the cameras in the same frame as the preparation.
- Bed at the base of the part; box of the part that gets printed; thin walls with the resting offset undone; same gray in
  all untextured views; normals per mesh vertex (no lines at the seams).
- Without "Isolated part", a notice "Unprepared reconstruction" (what gets printed is what the isolated part shows).
- `scanit views <session>` compares the views. Spray can 11:31: shape = box = STL 56.96 × 55.16 × 190.09 mm, texture
  56.85 × 54.98 × 190.09 (4.2% of the part with no photo, in gray); 11:42: shape = box = STL 59.96 × 56.61 × 191.22, texture
  59.30 × 56.25 × 191.22 (0.5% in gray). Before, the box measured 57.31 × 55.36 × 190.77 and 60.79 × 57.63 × 193.87.
  Checked in the test app: Shape, Texture and Coverage with the same silhouette and the same box.

## Improvements for iPhones without LiDAR: visual hull and stereo depth

### Visual hull (`SilhouetteFit`, "Fit to the silhouettes", on by default)
- With the part mask in each photo and its pose: for each vertex, how far it can move along its normal before leaving the
  silhouette in each photo that sees it edge-on (signed distance to the mask border ÷ pixels per mm along the normal). It
  pulls in what sticks out of the silhouette in most of those photos (up to 2 mm) and fills smooth depressions surrounded by
  surface that does touch the silhouette (up to 4 mm, depth/width ≤ 0.25, without sharp edges using smoothed normals, not on
  the base or on faces that look at the table). It runs before the revolution correction.
- What had to be fixed by measuring (spray can 11:31 and 11:42, real "hub" and synthetic bracket, `scanit hull`):
  1. Dents rejected for "sharp edges" that were mesh noise → edges with smoothed normals and only if they are a whole rim
     (> 8% of the zone).
  2. Photos that see the surface almost head-on inflated the distances → only photos that see it almost edge-on (> 72°);
     with 60°, the top of the synthetic (perfect) bracket rose 1.3 mm (the back edge covers a horizontal face).
  3. Normals with flipped orientation: filling sank → the direction is decided with the silhouettes (how the distance to the
     border changes when moving forward), not with that of the triangles.
  4. Pulling in with the 3rd strictest photo ate into the part where one mask crops too much → median of the edge-on photos.
  5. Steps when pulling in 2–4 mm on the "hub" → displacement smoothed in 6 passes.
- Result (with revolution, as in the app): missing relative to the photos 11:31 0.455 → 0.309 mm, IoU 0.967 → 0.970, worst
  small defect 2.03 → 1.69 mm; 11:42 1.006 → 0.979 mm, 2.26 → 1.93; hub 0.719 → 0.662 mm; synthetic bracket unchanged.
  Test with a synthetic cylinder: smooth dent filled, narrow notch and cap untouched.
- In the inspector ("Part accuracy"), in the preparation summary, in the notes the assistant reads and in
  `apply_print_fix silhouette`.

### Stereo depth (dual camera, manual mode)
- iPhone without LiDAR: "Stereo" button in manual mode: `builtInDualWideCamera` with depth delivery (same size probing and
  alternation as with LiDAR), switching to the main camera (1×). Each photo records whether the camera gave depth as
  `absolute` or `relative`; the session, `depthSource = stereo`.
- Mac: it does not enter the scale or RealityKit (`hasDepth` is LiDAR only). In the scale step `stereoScale` is computed
  with the metric shots and how much it differs from the current scale is noted (processing log and assistant context). If
  the camera gives relative depth, it says it is no use for scale.
- **Not tested on a real iPhone**: whether the dual camera gives depth at 1× on your iPhone 15 Plus, whether it gives it as
  absolute and how accurate it is at 20–40 cm. Proposed test: a manual capture with "Stereo" and the sheet underneath.

### AI depth from a single photo ("Virtual LiDAR"): tested and NOT integrated
- Model: Apple's Depth Anything V2 Small F16 (Core ML, Apache 2.0, 49.8 MB, downloaded from ml-assets.apple.com with the
  user's permission; input 518 × 392, relative depth output). Depth Pro 2 (metric) was ruled out for its research-only
  license and its published error (AbsRel ≈ 0.13 on tabletop objects).
- `AIDepth` + `scanit aidepth <session> --model <mlmodelc>`: in each photo with a mask, the cropped part goes through the AI;
  its output is fitted as inverse depth to the mesh (a·(1/d) + b, least squares with outlier rejection) and per vertex it
  computes how much farther the mesh is than what the AI sees (median of the photos that see it head-on). It is compared with
  what the revolution correction fixes, which on a can is the real dent.
- Result: the AI follows the shape (per-photo correlation 0.93 on the 11:31 ones and 0.98 on the 11:42 ones) and points out
  the dents with the right sign, but exaggerates them (3.3 and 3.0 mm where revolution corrects 1.7 and 1.3) and in healthy
  zones it has ±2 mm noise (p10–p90); per vertex, correlation 0.32 and 0.22 with revolution. Correcting the mesh with it
  would add more noise than it removes: it does not go into the preparation. The command stays so the test can be repeated
  with other models.

## Check points for the sheet scale (from the user's photogrammetry research)

- The research asks for traceability: measure the scale error with points that were not used to compute it (not with the
  reprojection error). `MarkerScaleEstimator` already fits the sheet as a rigid body together with the focal length; now,
  in addition, for each pair of opposite markers ((0,4), (2,6), (1,5), (3,7): 210–262 mm) it recomputes scale, plane and
  focal length WITHOUT them and measures the distance between the two against the real one (`MarkerScaleEstimate.checks`:
  error per pair, RMS, maximum, and how far from their place on the sheet they end up).
- `ScalePrecision` uses the checked error if it is worse than the assumed one (±0.2% with the measured sheet); it shows in
  Scale ("Checked"), in the processing log, in the assistant context and in `scanit markers`.
- Synthetic: good sheet ≤ 0.004% and 0.02 mm; corner lifted 4 mm → the displaced marker comes out 4.0 mm from its place;
  unmeasured sheet printed at 98.5 × 99.2% → pairs at +0.36% and −0.56% (the assumption was ±0.24%).
- Real ("hub", with the sheet): sheet scale ±0.11%, checked +0.087 / −0.004 / +0.068 / −0.104% (RMS ≈ 0.08%), markers
  displaced by 0.48 mm RMS. In that capture the ARKit scale differed by 9.6%. The two spray can captures do not have the
  sheet in any photo (they were made without it): their scale is ARKit's.
- Next, from the same research: QR corners in addition to the center (four times as many points to pin down focal length and
  scale), a narrower distance margin during capture (focal length changes with focus) and a reference part to validate
  against a physical measurement.

## QR corners in the sheet scale (from the user's photogrammetry research)

- The detector already stored the four corners of each QR, but the sheet fit only used the center. Checked with the sheet
  rendered and rotated 0°, 90°, 180° and 37°: Vision names the corners by the patterns of the code itself (not by how they
  appear in the photo), so each one always corresponds to the same point of the sheet; no bias (±0.02 mm on average) and
  with 0.2–0.4 mm of noise (the center, where the diagonals cross, is finer).
- `CalibrationSheetInfo.corners` (with the correction of the measured sheet) and `MarkerObservation.corners`; the joint fit
  of the sheet (pose, scale and focal length) adds the four corners of each sighting with weight 0.5
  (`Options.cornerWeight`). Also in the check points. `scanit markers --corner-weight W` to compare.
- Synthetic with unknown focal length (iPhone without LiDAR) and corners with Vision's noise, 8 repetitions: scale error
  0.073% → 0.034% RMS, focal 0.082% → 0.040%. Real "hub" (known focal length, with LiDAR): almost the same, as expected
  (checked ≈ 0.077 → 0.072% RMS, markers displaced by 0.48 → 0.45 mm).

## Narrower capture distance because of focus breathing (from the user's photogrammetry research)

- Measured in the two spray can captures (ARKit focal length of each photo against its distance to the part): 11:31, photos
  at 199–443 mm, focal 0.7654–0.7873 of the long side (2.9%), correlation −0.96, −1.2% every 10 cm; 11:42, 242–426 mm, 3.1%,
  −0.9% every 10 cm. When refocusing at different distances the lens changes focal length: fifteen times the accuracy of the
  sheet. Scale from the sheet already uses the focal length of each guided photo, but RealityKit does not receive it.
- `GuidedShutter.Configuration.distanceRange` goes from 0.6–1.7 to 0.8–1.25 times the first photo (max/min 2.2× → 1.56×;
  focal ~1.2–1.6%), and the distance of the session's first photo rules in all passes (turning, flipping, continuing after
  an interruption): before, each pass started from zero. New test; the simulator completes the dome the same.
- The assistant context says how much the focal length varied between photos.
- Not tested on the iPhone: whether the new margin becomes awkward handheld (more "move closer / move back").

## TrueDepth (Face ID front camera) and combining two scans

- **Depth per photo**: `ShotRecord.depthSource` (LiDAR, TrueDepth, stereo) and `SessionManifest.hasMetricDepth`: only LiDAR
  and TrueDepth, and not relative, count as meters (`DepthFusion` scale and RealityKit's `depthDataMap` through
  `SampleFactory.Options.depthShots`); stereo remains only a check. Old sessions (source on the session) read the same.
- **iPhone**: "TrueDepth" button in manual mode (any iPhone with Face ID): front `builtInTrueDepthCamera` with depth in each
  photo (same size probing as LiDAR), photos and preview NOT mirrored (a mirrored photo is a different part and would not
  join with those from the back camera). The preview goes to the Mac ("Live"): with the screen facing the part, you follow
  it from the Mac. Not tested on a real iPhone.
- **Mac**: `SessionMerge` (right click › "Add the photos of another scan", `scanit merge <destination> <source>`): copies
  photos, masks and depth with new numbers, each shot with its source, without the ARKit pose or the dome point of the other
  scan (another world); the destination is left pending processing. The depth scale is called "TrueDepth" when it comes from
  there.
- **Synthetic test** (`scanit synth` with `--width/--height/--fov/--depth-source`): guided scan of 60 photos with 2% error in
  ARKit + "TrueDepth" scan of 24 photos with another camera (1200 × 1600, 60°). Combined: 84 of 84 photos aligned, scale
  from depth, error in the measurements −0.6 / +1.2 / +1.0% (guided only: +1.1 / +3.0 / +2.7%). A first attempt failed
  (RealityKit discarded the 24 photos with depth) because the synthetic generator wrote landscape depth with vertical
  photos; on the iPhone depth is already rotated to the orientation of the photo.

## TrueDepth: angle, free shooting and depth in meters (the user's real test)

- **Angle with the front camera**: `DeviceHeading.compute(frontCamera:)`. Manual mode computed the tilt with the back camera
  axis; with the screen facing the part it came out reversed (in the real 17:34 scan, photos looking down saved at +5…+15°),
  so the ring never moved to 45° or to top. Test with the front camera posture.
- **Free shooting** (`FreeViews`, manual mode with TrueDepth + AUTO): no rings or sectors; it shoots when the phone stops at
  a view ≥ 20° from all the photos of its group (normal, flipped or detail are compared only among themselves). The first
  photo waits 3 s (when AUTO is turned on the front camera is looking at you), it vibrates on each photo (the screen cannot
  be seen) and the ring follows the tilt only to label. Covering the half sphere gives 40–90 photos (test).
- **TrueDepth depth in meters**: the iPhone saved **disparity (1/m)** in the depth format (can at 17 cm → 5.9; wall at 70 cm
  → 1.4; checked with the size of the can in the photo). `DepthEncodingCheck` decides from the image itself (the part,
  according to its mask or the center, is closer than its surroundings) and scale and RealityKit read meters. In the real
  scan: from 22 to 638 matching rays (MAD 0.7%).
- **All TrueDepth photos with depth**: the front camera only gave it alternately (1 in 3); now every photo asks for it, at
  the largest size that allows it, and enabling delivery is retried after confirming the format.
- **Test with the real scans (copies)**: dome 17:23 + TrueDepth 17:34 combined → 84 of 84 photos aligned, 1709 depth rays.
  But the scales do not agree with the Ø 53 mm from the internet: sheet Ø 56.5 (+6.5%), TrueDepth Ø 50.3 (−5.1%), ARKit
  ≈ 53.9. Pending: measure the printed sheet (A–B, C–D appear as exactly 140.00) and the can with a ruler, to know which
  source deviates.
- **Faster free shooting** (real test: one photo every 13–60 s turning 20–35° between them). The cause was stillness: at
  1/24 s the normal limit required < 0.07 rad/s for 0.35 s, hard with the phone upside down. Now the front camera is locked
  at 1/100 s at most (ISO goes up for the same light; infrared depth does not change) and free mode uses
  `AutoShutter.Configuration.free`: the rotation that leaves ≤ 8 px of shake (up to 0.25 rad/s), 0.2 s of steadiness,
  0.10 g and 0.8 s between photos. A soft tap on entering a view without a photo (the moment to stop) and a vibration as
  soon as the photo is taken, before saving it. `-forceFreeCapture YES` forces free mode in the simulator (without
  TrueDepth): it shoots at the pace of its orbit. Not yet measured on the iPhone.

## Mac viewer: keys and depth points

- **Any key crashed ReconStudio** while viewing the model: a key the viewer does not use went up from `OrbitARView` to
  RealityKit, which passed it to the container, and the container handed it back to the viewer; an endless loop until the
  stack was exhausted (two crash reports from the user). Now they follow the normal AppKit chain; tested in the test app
  with the viewer active and at rest (letters, space, return and arrows).
- **"Depth points" layer** (`DepthPoints`, `scanit depthpoints`): each depth pixel (1 in every 6 per axis) of the
  TrueDepth/LiDAR photos, placed on the model with the pose of the photo and at the scale of the depth itself, colored by
  distance to the mesh (green ≤ 1 mm, yellow 1–3, orange 3–8, gray what is not the part). In the real TrueDepth scan:
  11,089 points from 8 photos, 67% at ≤ 3 mm, median 1.08 mm on the part.
- **Shooting with the volume buttons** (manual mode): SwiftUI's `onCameraCaptureEvent` (volume up, down or the Camera
  Control). The photo is taken when the button is released and once the phone is still again (the AUTO limits, at most
  0.8 s), without the event's own sound (the photo's sound already plays). The simulator does not receive it (iOS only
  passes it to a real camera session); not yet tested on the iPhone.

## The 18:36 TrueDepth scan that would not reconstruct

- **Cause**: it was not the depth. With the part masks RealityKit failed in 13–15 s ("processError") at any detail level,
  even without depth; without them it reconstructs (99 of 100 photos). The part is dark and smooth: with the mask RealityKit
  saw only the part, without the sheet or the table it gets the points from to orient the photos. The masks were correct
  (overlaid on the photos they match the part).
- **Fix** (`AutoPipeline`): if RealityKit fails with the iPhone masks, it is repeated once without them. Without masks it
  reconstructed the whole scene (457 × 574 × 305 mm), so that retry is bounded to the box of the part according to the
  masks (`maskVolume`: points of the sparse cloud inside the silhouette in ≥ 85% of the photos where they are seen,
  percentiles 1–99% and 5% margin; `SilhouetteCarve.votes` now accepts other poses). Result on a copy:
  103.7 × 117.0 × 163.6 mm, 95% coverage; a flat piece of the sheet remains under the base (pending: crop by the sheet
  plane in manual mode).
- **Camera settings**: if the optics were locked before the first photo (still without a session), they were not saved in
  the scan (`camera` empty). Now the new session picks them up.
- The TrueDepth depth of that scan (99 photos, 4493 rays, MAD 1.0%) is still at −9% from the sheet.
- **Crop by the sheet plane in manual mode**: `CropVolume.make(sheet:mesh:paper:multiPass:)` — a cylinder perpendicular to
  the sheet that encloses what is on top, and the same base cut as guided mode (`sheetBase`, with the paper measurement and
  cap; no cap if there are "Flipped" photos). `PartGeometry.currentCrop`, the "Isolating the part" step, the viewer
  ("Isolated part") and the inspector use it. On the copy of the 18:36 scan: 103.7 × 117.0 × 163.6 → 83.8 × 117.0 × 162.0 mm,
  with 1149 sheet vertices removed by the silhouettes.
- **Base footprint for removing flaps**: only the part's section from 3 to 15 mm (with its interior filled), not the shadow
  of the whole part: under an overhanging portion (the blower's head) the sheet is no longer protected. Test
  `paperUnderAnOverhangIsRemoved`. Pending: under that head a film of sheet remains more than 1.5 mm from the cut (it is not
  removed: a real thin base with holes could be mistaken for it).

## Review of the 18:36 scan, viewer rotation and processing time

- **Model lying down with TrueDepth**: RealityKit was being given gravity in the phone's axes, which only match those of the
  back camera. `ShotRecord.cameraGravity` rotates it for the front one. Tilt between the sheet's vertical and the model's in
  the real scan: 90.2° → 3.6° (with the back camera, 2–10°).
- **Viewer rotation** (`OrbitFrame`): around the bed's vertical through the center of the base (section from 4 to 12% of the
  height), looking at mid height. Before it rotated about the model's Y through the center of its box: sideways on lying-down
  scans and off-center with overhangs. A mesh touch-up no longer moves the camera.
- **USDZ**: RealityKit computes each requested model in full; the USDZ and the OBJ cost 76 s each out of 188 s. Nothing in
  the app uses the USDZ: the automatic process no longer requests it (in "Reconstruct" it is still optional).
- **Manual mode masks**: this corrects what was said in the previous section ("the masks were correct" came from looking at
  a single photo). Measured against the mesh, 23 of 91 picked up the sheet, the laptop or a chair (IoU < 0.5). They were not
  the cause of the RealityKit failure (with only the good-mask photos it also fails: it needs to see the sheet), but they did
  spoil the silhouette fits. They are now redone with the mesh before being used (`PartMasks.madeWithoutRegion`).
- **Sheet scale**: the sheet is printed at ~92%. Rectifying the photos onto the plane of the codes, the paper of the can
  scan measures 235 × 301.5 mm "in sheet units" (ratio 1.28: Letter, 215.9 × 279.4 mm; an A4 would give 1.41). Everything
  scaled with it comes out ~8% large; corrected, the can is Ø 52.1 × 191.8 mm (ARKit: 190–194) and TrueDepth depth is within
  2–3%. In the app A–B and C–D appear as 140.00: they still need to be measured with a ruler (they should give ~129 mm).
- **Measured time** on a clean run of that scan (100 photos, first time): 218 s → 151 s (−31%), counting the 8 s of redoing
  the masks; of 91–97 photos with a mask, the bad ones (IoU < 0.5) drop from 23 to 6. Current breakdown: orienting the
  photos ~33 s, mesh and textures ~74 s, attempt with masks that fails ~14 s, photos and masks 11 s + 8 s.

## Sheet stuck to the base and how much TrueDepth contributes

- **Sheet stuck under an overhang**: the silhouette votes counted all photos, and where the part covered the piece of sheet
  it fell "inside". Near the base (8 mm) only the photos in which the vertex is visible now vote
  (`SilhouetteCarve.visibleVotes`, camera–vertex ray against the mesh; 0.7 s). Blower: the film disappears and the base is
  capped. Guided can: 68.4 × 69.9 → 64.3 × 65.6 mm. Hub: same measurements.
- **TrueDepth accuracy**, measured against something known, after calibrating and averaging all the photos: repeatable error
  of 0.5–0.7 mm on the sheet (flat). On the can (round) the mesh alone deviates 0.24 mm; corrected with depth, 0.31. On the
  blower's faces they differ by 0.6–0.8 mm (the sensor error), and where they disagree most (4 mm, the corner between handle
  and head) it is the depth that rounds the corner. **It is not fused with the mesh: it would make it worse.**
- **The depth RealityKit receives**: calibrated or with its bias, it gives the same mesh. Without it, the can (22 photos)
  worsens from 0.31 to 1.0 mm out of round; the blower (100 photos) stays the same. It helps when there are few photos.
- **TrueDepth scale**: value = 1/distance + 0.205 (`DepthEncoding.trueDepthOffset`), fitted against the plane of the sheet
  in three scans. Relative to the sheet: 0.911 / 0.912 / 0.898 → 0.952 / 0.946 / 0.938. With it the can measures Ø 52.7 mm
  (53 nominal). It points to a sheet printed at ~94%, which is what an A4 fitted to Letter gives (A–B ≈ 132 mm); the
  measurement from the paper edges gave ~92%, with an even excess of ~2.5 mm per side. The ruler measurement is still missing.

## Single capture: check, dome, TrueDepth and review in one scan

- **One scan, two cameras**: ARKit and the front camera cannot use the camera at the same time. On completing the dome,
  "Continue with TrueDepth" stops ARKit, opens the front camera and saves its photos in the same session
  (`CaptureModel.enterFrontPass`), with their depth and without an ARKit pose. The scan's camera settings remain those of the
  back one.
- **Front pass guide** (`FrontPassGuide`): 12 photos low, 12 at mid height and 6 from above (fewer with "Half turn" or "Front
  only"), 15° apart; good distance 14–26 cm, taken from the depth of each photo. It is spoken (`VoiceGuide`, turned off in
  Settings), with vibration, and the volume buttons also shoot.
- **Before starting**: `SheetSizeCheck` compares where ARKit sees the codes with the sheet's measurements (it warns if it
  deviates by more than 4%) and `PartAppearance` looks at how many points ARKit finds on the part and at its brightness. The
  thresholds (12 points, brightness 0.18) are a first estimate: they still need to be tuned with the iPhone.
- **Review**: when the dome is finished, with the part in place, it offers to retake the blurry photos
  (`GuidedShutter.reopen`) and warns if the sheet moved (> 15 mm or 5°); at the end, it summarizes what is missing.
- **Front camera exposure**: in the 18:36 scan the lock was lost (100 photos at 1/24 s, ISO 200–640). It is now metered on
  the part, checked before each photo and reapplied if it was lost (also when connecting the Mac's live view, which changes
  the camera outputs), and if a photo comes out with a different exposure it warns. The exact cause is not confirmed: it has
  to be seen on the iPhone.
- While at it: dome photos can no longer end up marked as TrueDepth because that mode was selected in manual.
- Simulator: `-simSheetScale 0.94`, `-simPlainPart YES`; the simulated camera also acts as the front one.


## The AI consults depth: `compare_with_depth`

- A read-only tool in `AssistantToolbox`, so both the ReconStudio assistant and Claude over MCP have it at once.
  `DepthFidelity` projects the part that gets printed into each photo with depth in meters (TrueDepth, LiDAR), compares it
  with the map (matching each photo's scale and bias), averages over 6 mm cells and flags R* zones of 2 mm or more only if two
  independent halves of the photos agree. With an image: red sticks out, blue is missing, gray ≤ 1 mm.
- Corners and the 8 mm next to the sheet are reported separately, as doubtful. The report and the instructions tell the AI
  that the sensor is off by 0.5–0.7 mm: it serves to confirm or rule out errors of several mm, not to move the surface.
- On real scans (1–4 s): can, 92% at ≤ 1 mm and 100% at ≤ 2 mm; blower, 76% and 94%, one reliable zone (R1, 2.4 mm under
  the head) and the rim of sheet at the foot among the doubtful ones. Without depth, it says so and refers to
  `compare_with_photos`.


## Rebuilding the part with exact shapes over MCP

Starting point: on the 18:36 scan, Claude did not fix the mesh; it modeled the blower from scratch and fitted it to the photos
with code written by hand for that part. Here that method belongs to the engine and works for any part.

- **Shape model** (`ShapeModel`, `ShapeSolid`, `ShapeMesher` in ScanCore): prisms, cylinders and cones, spheres, revolution,
  envelopes, engravings, embossing and text, with union, cut, fillets, mirrors and repetitions. All measurements can be named
  parameters or expressions ("width/2 - chamfer"). It is evaluated as a signed distance and meshed with sharp edges, always
  closed (vertex sharing is decided per cell face; before, a text embossing left 12 open edges).
- **Fit to the photos** (`PhotoFit`): the contour is searched for in the full-resolution photo, to a fraction of a pixel
  (`PhotoContour`; the mask only says where), and measurements, cameras, optics and sheet are moved at the same time. On the
  blower, from eyeballed numbers (±3–5 mm in 18 measurements) to 0.18 mm typical error in 3 s; the scanned mesh stays at
  0.27.
  - Independent check: without using the sheet, its corners go from 1.56 to 0.69 mm; with TrueDepth, which does not take
    part, 97% of the measured surface matches to ≤ 1 mm (original mesh, 83%; Claude's version, 95%).
  - **Repositioning the cameras is only valid with the exact model.** Against the scanned mesh they inherit its dents (the
    agreement with TrueDepth dropped from 82 to 66%): the automatic process and everything that works with the scan keep
    RealityKit's poses. They are stored separately (`exports/camera_refine.json`).
  - The iPhone gives the exact center of the photo as the optical center of the front camera (a filler value): it is fitted,
    one per camera.
  - The hundreds of points of a contour are not independent: they count as 12 per photo. Counting them all, the common errors
    of the masks stretched the part (the width changed by 3% just with more iterations).
- **Measuring in the photos** (`PhotoTools`): a face placed head-on with a ruler in mm, a relief map that combines several
  photos (it brings out the lines and letters of a black part), full-resolution zoom, points located across photos and
  sections with polygons and circles in mm.
- **It prints without touching the scan** (`ExactModel`, `PrintPrep.exactModel`): it lives in `exports/exact/` by versions,
  can be undone, and stays in place if the scale changes or it is processed again (by the camera centers).
- New MCP tools: `modeling_guide`, `face_photo`, `zoom_photo`, `locate_points`, `section_part`, `build_model`, `edit_model`,
  `get_model`, `fit_model`, `apply_model`, `use_model`, `import_model`, `set_scale` and `export_part`.
- While at it: `compare_with_photos` drops from 34 to 0.5 s with large meshes and no longer counts half a pixel extra; and an
  already clean base no longer grows 1 mm in height when the scale changes.


## The AI, over MCP only, and its panel in the app

- **The internal AI is gone**: the providers (Claude, OpenAI, Gemini), the keys, the chat, the prices and "Improve with AI
  when done" are removed. The app stores no keys and talks to no service.
- **The app is the MCP server**: `ReconStudio mcp` launches the same executable without windows
  (`ReconStudioMain.serveMCPIfAsked`), so connecting an AI means pointing at the app, and the server updates along with it.
  `MCPServer` moves to ReconEngine (`scanit mcp` shares it). The instructions do not name any LLM. It sends progress notices
  if the client asks for them.
- **AI panel** (inspector, next to the viewer):
  - Live: the server writes `exports/ai_activity.json` (what it is doing, why, with what image) and the app reads it every
    half second. The model draft is visible in the viewer while it is drawn and while it is fitted (every 3 iterations).
  - What to check: `report_findings` (the LLM calls it when done) and what the model marks as assumed; "View" points it out
    in the viewer.
  - Measurements: they are corrected by typing a number (`ModelWorkshop.setMeasures`): a new version comes out and the
    measurement stays fixed for the AI.
  - Timeline: each change stores how the part ended up (`exports/ai_history/`), who made it and why; any point can be viewed
    and returned to.
  - Permissions (`ai_settings.json` next to the scans): changing the part and viewing the photos. The server reads them on
    every call.
- Found when looking at the result: the exact meshes came out with the faces pointing inward (in the viewer you saw the
  inside). The tests measured the unsigned volume; now they measure it signed.
- The viewer splits the normals at sharp edges: a part with flat faces no longer comes out with rubbery shading.
- Not seen on screen: the panel and the viewer meshes were checked by drawing them off screen with real data
  (`PanelSnapshot`, `StageSnapshot`), not by operating the app.


## Blind test of the MCP and what came out of it

An LLM with no knowledge of the project, with only the MCP and a copy of the 18:36 scan, rebuilt the blower on its own
(0.17 mm against the photos, 97% agreement with TrueDepth, 68 calls) and noted what got in its way. It has been fixed:

- **The fit changed the size every time it was repeated** (the head went from 40.2 to 39.5 mm with the same error). Focal
  length, size and distance compensate each other and nothing held the scale. Now the focal length and the sheet stretch have
  almost no slack, each fit starts with the sheet where it ended up (`CameraRefinement.sheet`) and a state worse than the
  starting one is never accepted. Four fits in a row: 40.17 → 40.21 mm. The can radius comes out 28.31 mm with 22 photos and
  28.27 mm with the other scan, of 60.
- **The height of the base could not be known** (the shadow distorts the contour near the table). `fit_model` rests the
  lowest point on the sheet, with limited strength in case the model is missing some feet, and barely counts the contour
  less than 4 mm from it.
- **Check before applying**: `inspect_topology`, `compare_with_depth`, `compare_with_photos` and `find_defects` accept
  `mesh: "draft"`; `build_model`, `edit_model` and `fit_model` say whether the draft comes out closed and which parts have
  been left loose.
- **Mesh always clean**: slivers between cuts (less than 1 mm³) are removed and walls thinner than a cell are welded. One case
  produced 1.9 million triangles and 26 badly joined edges; now, in the three models of that test, about 200,000 and between
  0 and 2.
- **Much faster**: the threads got in each other's way reading the same model. With one copy per thread
  (`DistanceField.parallel`), on a part of 27 pieces: meshing and simplifying, 5.6 → 2.2 s; fitting, 91 → 7 s (the first
  measurement, with another test running); applying, 82 → 10 s.
- **`face_photo` projects onto the model surface**, not onto a plane: the center of the grid, when recessed, came out shifted
  by about 3 mm. It accepts inclined faces (`frame`), the whole face without `rect`, and says how much the angle of the photo
  misleads. `locate_points` accepts points read in `face_photo`. `list_photos` says where each photo looks from with the same
  angles as `view_part`.
- `repeat` in engravings and embossing; a warning when a measurement hits its minimum or maximum; photos with a bad mask no
  longer have a say on what the part is missing; a touch-up that changes nothing is not saved; contradictory messages fixed.
- The server instructions begin by choosing a path: manufactured part, exact shapes; organic part, touch up the mesh.

Pending: the blind test has not been repeated with these changes, nor has it been tried with Codex or Gemini. A live link test
(`previewStateIncrementalSyncAndFeedback`) failed once with the Mac compiling and could not be reproduced in 14 repetitions.


## Seeing how the part evolves

- The timeline was a list. Now, in addition, **you can step through it in the viewer**: an "Evolution" button next to the
  framing one, or "See how it evolved" in the AI panel. A bar with play, forward and back, the moments on a line you can drag,
  who made it, the error against the photos (before → now) and the size.
- **Drafts too** (`Evolution`): before, a part rebuilt in twenty steps showed up as a single change. Each `build_model`,
  `edit_model` and `fit_model` stores its shape in `exports/ai_history/` (0.5–2 MB; the last 40) with a title made from what
  changed ("Adds cube and top slot"). In the panel they are folded under the change they led to.
- **What changed**: the part painted in orange (added) and blue (removed) relative to the previous step or to the start, with
  the fraction of the surface that moved more than 0.15 mm.
- Before each change, how the part was is saved, even if it came from changes prior to this feature. For the old changes there
  is only text: it says so.
- Found when seeing it on screen: with "Texture", an exact model came out black with white edges (the scan mesh stuck on top
  does not follow the sharp edges). Now the model itself is painted with the scan colors (`ViewerLayers.painted`).
- "Apply the change" appeared in Measurements without anything having been touched, because of the field's rounding. While a
  model is being applied you keep
  seeing the draft, not the previous scan.
- Checked on screen with the app and copies of two scans (blower and can): live mode, playback, differences and texture.


## Demo video

- "Record demo video…" (viewer camera button, Session menu ⇧⌘D, or Export): the part turning for 10, 20 or 30 s, or how it
  has been evolving, with the moments that fit spread over the time. Landscape, portrait or square; light or dark background;
  with the photo texture or just the shape; with or without text. It plays in a loop before you save or share it.
- It does not record the screen: `DemoRecorder` draws each frame off screen (RealityKit, at double size and downscaled) and
  encodes it to H.264, 1080p at 60 fps. Ten seconds of video are recorded in about 3 s and take between 2 and 8 MB.
- One revolution every 10 s, so it ends where it starts and can be looped. With 20 s the camera rises; with 30 s, it also
  moves closer and the text moves out of the way. The distance is computed so that the part fits whole in any pose.
- While at it, the texture of an exact model reaches up to 6 mm from the scan (before 3): white patches were left where it was
  dented.


## Stability and performance of the two apps

Full review before the first real test of the unified capture (dome and TrueDepth) on an iPhone 15 Plus.

### iPhone

- **"Complete TrueDepth" never fired**: it compared the new views with those of the first pass and considered them done. Now
  it only counts those of that batch. Nor does it fire on its own with the phone tilted too far (more than 12°, the ceiling
  shows) or if there is nothing closer than 50 cm.
- **Low parts**: the low ring might never be reached. After 22 s without photos it is deemed impossible and its views move to
  the middle one.
- **Failures that went unseen**: if ARKit fails or a full-resolution photo does not arrive within 6 s, it says so and there is
  "Retry". A call in the middle of the scan no longer leaves the camera frozen. The notices of the pass with the screen facing
  the part are also spoken aloud.
- False "the sheet moved" notice when turning the part on purpose; a photo that arrived late counted for the next pass.
- **Half-done scans**: "Mark the scan as finished" in the tray, for those that were left unclosed and the Mac did not process.
- **Battery and heat**: on finishing, the camera and ARKit are turned off (in the simulator, 0.4% CPU) and the screen can
  turn off. Sending to the Mac continues if you switch apps.

### Mac preview on the iPhone

It arrived at 512 px, without texture and with half a table inside. Now it is just the part, at 1280 px and with its texture,
and separately the map of what is missing. It is cropped with the table plane and the point the cameras look at: the cylinder
the iPhone sent cut the can in half. It is still a quick reconstruction: the final model comes out with all photos at full
size.

### Mac

- **The app created several data models at once** (`@State var model = StudioModel()` makes one every time SwiftUI rebuilds
  the scene): the spare ones kept watching the library and resuming processes. In one test two reconstructions of the same
  scan were launched 2 s apart, and "Stop" only stopped one. Now there is one (`StudioModel.main`) and, in addition, a lock
  per scan.
- **Canceling or failing no longer spoils the previous result**: its report comes back. An interrupted process is resumed on
  opening, three times at most.
- **Two programs writing at once** (the app and an AI over MCP): changes to `session.json` and to the timeline go with a lock.
- "New scan" or resending from the iPhone keeps the preparation, the masks redone on the Mac and the photos added from another
  scan.
- **Memory**: the viewer releases the part while it is reconstructing; silhouettes are freed after 45 s; textures are shared.
  (`malloc_zone_pressure_relief` was also called here, which turned out to be of no use at all: see the next section.)
- No data races with Thread Sanitizer in the two test suites (run before the last changes of this batch).

### Processing again keeps what the AI did

- The new reconstruction replaced the mesh, and with it went the meshes made outside, and the cleanup and touch-ups were
  applied again blindly where they were. Now (`KeptPiece.swift`), right before replacing it, **the part as it stands becomes
  one more version** (`ExactModel.kept`) that is repositioned using the cameras in common and is the one that keeps being
  printed. It applies to any way of reconstructing (automatic, manual, over MCP or with `scanit`), because it is done in
  `ReconRunner`.
- **The new scan, one click away**: "Use the new scan" in the notice or in the timeline. It is one more change; "Return
  here…" recovers the part, and going back to a point from before the reprocessing gives the shape of that time, not the
  adjustments of that time on another mesh.
- A mesh changed outside the app is recognized by the date of the reconstruction (`bench.json`; `auto.json` is rewritten for
  other reasons and with it the 18:36 blower would have been lost) and it is also copied as is into `exports/replaced/`.
- The real measurement (calipers or `set_scale`) and the points of the dimensions are no longer deleted: they are carried
  over, including those the timeline keeps for undo. `processing_status` tells the AI that the part was kept and how to
  switch to the new scan.
- The tests caught that the kept part was being compensated and fitted to the dimensions again, which it already had built in.
- **The colors too**: the clean version of the can had its whole label and, on reprocessing, the viewer painted it with the
  photo cutouts of the new scan. The kept version remembers where it came from (`ExactModel.colors`) and is painted with its
  texture.
- Checked with copies of the two real scans and a full reconstruction: can 56.92 × 56.92 × 207.04 → 56.91 × 56.91 × 207.04 mm;
  blower 77.45 × 117.10 × 160.11 → 77.36 × 117.10 × 160.15 mm (the sheet scale is measured again). In the app: using the new
  scan and returning to the part, with the STL up to date in both directions.

Not verified: none of this on a real iPhone yet (it has been in the simulator), nor the consumption in a long session with the
real camera.


## Resource usage: CPU, GPU, memory, leaks and hangs

Measured with the real app (Instruments, `sample`, `footprint`, `leaks`, Thread Sanitizer), not by eye.

| | Before | Now |
|---|---|---|
| Mac, opening a scan: CPU | 40.5 s | 6.4–8 s |
| Mac, memory with a scan open | 979–1137 MB | 430–510 MB |
| Mac, 24 switches in a row between two scans: CPU | 85 s | 18 s |
| Mac, switching between Model, Photos and Diagnosis: main thread busy | 65–69 ms | 12–16 ms |
| Mac, switching panel (Processing, Scale, AI, Export) | 63–106 ms | 25–52 ms |
| `find_defects` over MCP | 4.3 s | 1.8 s |

**Bugs found**

- **A right click on the viewer crashed the app** (in the installed version too): the event went from the container to the
  viewer and back, endlessly, until the stack was exhausted. It is the same thing that happened with keys; now no event can go
  around more than once, and there is a test with all of them.
- **iPhone**: if the camera service did not answer a shot (a call, a restart), the scan waited forever. 15 s cap and a notice
  to retake the photo.
- **Mac**: if another program held a scan's lock (an AI suspended halfway), the app would have hung. It waits 4 s and carries
  on.

**Where the cost came from**

- macOS keeps the large blocks already freed and does not release them (1.2 GB in an isolated test).
  `malloc_zone_pressure_relief` does not return them; `MallocLargeCache=0` does, without using more CPU. It goes in the
  Info.plist, and the MCP server and `scanit` relaunch themselves with it.
- Painting an exact part searched for the closest point millions of times, with a new `Set` in each one and once per repeated
  corner: a grid laid out contiguously in memory and shared corners, 23 → 1 s of CPU, same result (test against exhaustive
  search).
- Moving quickly through several scans prepared them all to the end only to throw away the result: now it is canceled.
- The TrueDepth encoding was deduced again by reading all the maps on every load. Textures compressed on the GPU (ASTC) and
  shared vertices. Photo thumbnails with a 64 MB cap (they could reach about 300).
- **Stutter when switching tabs**: one view was destroyed and the other built just as the glass began to move. Now they stay
  mounted (`KeptTabs`), Photos and Diagnosis prepare themselves, and `ViewThatFits` was removed (half of the time). It is
  measured with `TABBENCH=<folder> swift test --filter TabBench`.

**What is fine**

- No data races: the 343 tests with Thread Sanitizer, 0 warnings.
- No leaks: 192 bytes on the Mac, 0 in the MCP server (172 MB after 18 queries; it closes when the AI leaves), 1.6 KB on the
  simulated iPhone.
- After receiving 100 photos live, with previews and full processing, the Mac returns to 135 MB and 0% CPU. At rest, 0.2%.
- Full processing reaches 6.1 GB, almost all of it RealityKit; average CPU, 3 cores.
- Real iPhone 15 Plus, aiming: 62% of one core (ours, 9%; the rest, ARKit and RealityKit), 396 MB without growing, normal
  temperature. A half-second stutter on opening is RealityKit starting up. In the simulator, two scans in a row: 92 and 92 MB.

**For the real test**: every 10 s the iPhone records memory, CPU, temperature and battery, and saves it in the scan (`usage`
in `session.json`). Not yet measured: a whole scan on the iPhone.

## Neural Engine: silhouettes with a bounding box and dirty lens warning

**What already uses the ANE** (measured with Instruments › Neural Engine and with the iPhone 15 Plus profile): the live
silhouette, the photo masks on the Mac, part of the reading of the sheet codes and a network inside `PhotogrammetrySession`
itself (Apple decides that). Repairing, measuring and exporting are not networks: they run on CPU and GPU. Of the 151 s of
processing for the blower, 147 are Apple's reconstruction, so the ANE does not speed up processing; where it helps is in the
quality of the silhouettes.

**Silhouettes** (`BoxSegmenter`, macOS 27). `GenerateForegroundInstanceMaskRequest` separates "what stands out": with the
black blower in front of a black fan it took both. `GenerateIterativeSegmentationRequest` receives a box and returns that
object. Photos with overlap < 0.85 with the reconstructed part:

| | Blower (99) | Spray can (96) |
|---|---|---|
| iPhone masks (blind) | 38 | 0 |
| Previous method, with the mesh | 19 | 0 |
| Box from the mesh | **0** (mean overlap 0.889 → 0.939) | 0 (0.949 → 0.951) |

On the hub with a cable it takes the whole USB connector, which the previous one cut off. It takes 7–8 s per 100 photos
(before 11): they run 4 at a time.
- The box has to be tight: with 15% slack 12 fail and with 30%, 80. That is why it is not used with the iPhone's cylinder or
  before reconstructing, and before computing it the remains of sheet stuck to the mesh are removed (with them 12 failed).
- Each silhouette is checked against the mesh: it has to fill the box and contain 75% of the part. If not, or if anything
  fails, that photo comes out with the previous method.
- If the earlier masks go outside the box in more than 60% of the photos, the mesh is missing a chunk: the previous method is
  used, because the box would hide it.
- The model (~50 MB) is downloaded by Vision once for the whole Mac. Without network or with macOS 26, previous method.
- Two programs compiling the model at once (app and MCP server) both fail and keep failing until closed: the first use takes
  turns (`FirstUse`, file lock).
- Already processed scans redo their silhouettes when processed again, once. What the AI did is kept just the same.
- The `compare_with_photos` cache did not notice that the masks had changed: now it does.

Tried and rejected: background points at the sheet codes (68 bad), a single point instead of a box (44), a box derived from
TrueDepth depth (83: black plastic returns very little signal), blending the edge of the two methods (same, and twice as
slow). With good silhouettes RealityKit still cannot reconstruct the blower with masks: it was not their fault, but that
without the background the black part yields no points.

**While at it, a bug in the second attempt.** When RealityKit cannot cope with the masks, it is repeated without them, bounded
to a box derived from the sparse points. A 207 mm spray can came out as 166: the cap, shiny, had no points. The box now also
includes the visual hull of the silhouettes (`AutoPipeline.maskHull`): 87 × 87 × 246 mm with margin on the spray can and
113 × 136 × 205 on the blower.

**Dirty lens** (`LensCheck`, iPhone). `DetectLensSmudgeRequest` comes with the system. On 29 clean real photos it gives
0.00–0.03 and with a simulated haze, 0.98–1.00; but it also fires on a blurry or very out-of-focus image. So:
- while aiming, it looks at one frame per second and only with the phone still; while scanning, at the photos themselves (also
  with the front camera and in manual mode);
- it warns after 4 high readings in a row and clears with a single clean one; once shown to be clean, it checks 1 in 6;
- with the screen facing the part, the voice says it.

**Not tested**: the warning with a really dirty lens and its cost on the iPhone (in the simulator, `-simDirtyLens YES`).

## MCP and iPhone–Mac link: bugs, new protocol and missing photos

**Measured before touching anything.** With the two real scans, the photos reach the Mac in 0.6 s (9 MB/s) and 3.1 s
(3.5 MB/s, with one of 125 s); the protocol gives 44 MB/s locally. The speed is set by the Wi‑Fi: what was missing was
withstanding drops and talking in both directions. The MCP: 41 tools (~9,300 tokens), served one at a time.

**MCP bugs**
- **"latest" could be another part.** If a scan arrived from the iPhone halfway through the work, "the latest" became that
  one. Now it stays on the one in use: for looking it carries on and warns; for changing something, it asks for the id. A name
  that matches several also says so.
- **It could not be canceled.** Lines were read one at a time: a signal waited for the tool to finish (2.9 s measured) and
  `notifications/cancelled` was not even seen. Now they are dispatched as they arrive; tools take turns among themselves and
  what was canceled is not answered. A change halfway through is not cut off: one that does get made stays in the timeline.
- **Empty responses.** A bad request (`get_part_photos` without saying which) returned nothing. Now it says what is missing
  and what is extra.
- **Old version after updating.** The server checks whether its program changed on disk (complete and properly signed) and,
  with nothing in progress, turns into the new one in the same process (`Relay`, `execv`), keeping who it was talking to and
  on which part. Tested: 7.8 s.
- `initialize` said yes to any protocol version, and the server counted itself as "ReconStudio is open".

**Protocol 2026-07-28** (it still speaks the earlier ones): `server/discover`, version and capabilities in each request,
`resultType`, `subscriptions/listen`. And what it brings:
- **Tasks**: `request_processing` and `request_photos` return one; the AI finds out on its own when it finishes. Nothing is
  stored: the identifier says the scan and the request, and the state is read from disk. For programs without tasks,
  `processing_status` with `wait_minutes`.
- **`ask_measurement`**: a box to type a measurement, if the program knows how; if not, the AI should ask for it.
- Each tool says whether it only looks (`readOnlyHint`).

**Missing photos** (`PhotoRequest`). The AI asks for them (`request_photos`) or the Diagnosis button does (poorly seen zones
and large holes). The iPhone gets each view with an image of how it should look; three photos of each. They come back as a
short scan (`complements`) that does not appear in the list: it is added to the original and processed. Since the part is no
longer where it was, those photos go with the background removed, without gravity, and do not count toward the sheet scale.
The result says how many fit.

**Link**
- A signal every 2 s and the system notice when the network stops being usable: the drop is noticed in ~8 s (before ~25) and
  it reconnects after 0.4 s, 0.8 s, 1.6 s…; when the app or the network comes back, immediately. A Mac that stops hearing from
  an iPhone considers it gone after 20 s.
- A key of its own per iPhone: the 6-digit code is only used the first time (see README, "Link security"). The Mac always has
  spare keys already accepted, so pairing does not restart the receiver. Only with the app signed by a team: with the ad hoc
  signature of a development build, macOS asks for permission to read the Keychain and the app stalls.
- `features` in the handshake: each device only uses what the other understands. The two apps do not need to be updated at the
  same time.

**A bug that was already there**: `ShotRecord.mergedFrom` was not written to `session.json`. When combining two scans and
syncing the iPhone again, the added photos were lost. A test now compares all fields with what gets written.

**Tested**: end to end with the Mac test app, the simulator and an MCP client written for this (request → iPhone → three
photos → merge → processing → the task finishes on its own with "0 of 3 placed", because the simulator's part is a different
one). The iPhone is back in 1.5 s with the Mac restarted, another code and the app recompiled.

And with real photos, whether RealityKit fits in those from another day: 6 photos at 48 MP of the spray can from 16:20 added to
its 17:23 guided scan (60 photos at 12 MP, the part in another place). All those used were placed (62 of 62), and the result
goes from 66.1 × 68.1 × 207.9 mm with 28,000 triangles to 61.2 × 60.9 × 212.0 with 90,000 (the real diameter is around 57).
Another fix came out of that: pruning threw out 2 of the 6 for comparing their sharpness with that of the other camera; now
each batch is compared with itself.

**Not tested**: the real iPhone and Claude Code with the new protocol.

## The badly printed sheet explains itself

Problem: the user's three scans were made on an A4 sheet printed on Letter paper. Unmeasured, the parts came out 8% large, and all the app
said was "the scale sources differ by 7.9%": it did not say what to do, nor whether the 129 mm in the app came from a ruler or a calculation.

- `SheetSizeEvidence` (ScanCore): with the scale of the sheet and the others (depth, ARKit, calipers), it works out how long A–B really
  is, weighting each source by its uncertainty. It only speaks if the difference is more than 2σ of both, counting the error that the
  sheet's own held-out markers give.
- `MarkerFusion.estimateCheckingSize`: unmeasured sheet → the calculated size is used and marked `estimated` (±1.5%); measured sheet → the
  measurement stands, with a warning in millimeters. What was calculated in one scan is worked out again in the next.
- `SheetMeasureMethod` (calipers ±0.2%, ruler ±0.5%, calculated ±1.5%) is asked in both assistants and in `set_scale` (`how`). Old measurements
  count as a ruler, so their accuracy now shows as ±0.5% instead of ±0.2%.
- iPhone: the notice before starting says millimeters instead of a percentage, and the assistant offers the size the camera calculates.

On copies of the real scans: brake lever, depth and ARKit agree with 129 mm (0.1% and 0.9%); blower (front camera only), depth says 132 mm
(2.4% more), and the sheet itself checks worse there (±0.55%); can, nothing to compare with. **Only a ruler settles it.** Reading the
paper size from its edges in the photos was considered and left out: it only recognizes one specific mistake.

## Curved outlines and imported meshes with their colors

- **One rule for arcs, circles and free curves** (`ShapeCurve`): at a smooth point the tangent is that of the circle through it and its two
  neighbors, and a stretch between a corner and a smooth point is an arc. Eight points of a circle give back the circle (within 0.02 mm at
  r = 20) and corner–smooth–corner is the arc through the three. A plain Catmull-Rom would have flattened it by 0.17 mm. It is
  written with `smooth` in `polygon`, `path` and the outline of `revolve`; the points can be parameters and `fit_model` moves them.
- `ShapeCurve.fit` goes the other way: from a measured section to the fewest points, with the corners kept sharp. `section_part` prints it.
- `import_model` keeps the textures, the plain colors of the materials (`Kd`) or the vertex colors of an OBJ. They are saved in the
  reconstruction's coordinate system with a copy of the poses, like the colors of a kept part, so they follow the part to another
  scale or another reconstruction. A lone gray is what programs write when nobody chose a color: then the photos' colors are used.
- `view_part` can show the printed part in color; before, only the scan.

## Tests with repeatable noise

Two tests failed about once in fifteen runs because their noise was different every time. Now `TestNoise` gives always the same one, and
`SCANIT_TEST_SEED=n` tries another: with 24 seeds (ScanCore) and 16 (ReconKit) no geometry test fails.

## The base of the part: risers, and photos that do not fit

- **A tag is not evidence** (`Underside`). In manual mode, photos tagged "Flipped" were enough to consider the base photographed: it was cut 1 mm
  below the sheet and left open, even if none of them had been located, and the paper stayed on the part. Now at least three have to be in
  `poses.json`, seen from below. Otherwise the base is assumed flat, and Export, the report and the AI say so.
- Without masks, the photos in which the part had moved do not go into the retry: they contradict the table and the sheet.
- **Risers** (`Risers`, `raisedMillimeters`): three posts of the same height; the cut is made there instead of on the paper. In a synthetic scene
  where the part stands 25.8 mm above its support, it comes out at 25.6–25.8 mm on 12 mm risers and at 26.8–26.9 mm on the sheet
  (three runs each): that millimeter was paper and the swelling next to it.
- **Forgetting the switch** would slice 12 mm off the next part. `RiserCheck` looks at the first mesh: on risers the surface goes in under the
  part (64% of the outline in the synthetic scene; 0% when resting on the sheet, and in the real blower and can). Below 30% the risers are
  ignored, with a warning. An arched part cannot be told apart, so there the user is believed. It is only done the first time: after that,
  what is set in Export stands, and sending the scan again from the iPhone does not change it.

Not tried yet with a real part on risers.

## A cooler iPhone in the guided scan

The only real scan with measurements (iPhone 15 Plus, 9 minutes): the guided part took 0.75–1.2 cores and the phone was hot ("serious") after
40 s; the front camera pass that followed, 0.15. So it is the guided part that has to do less:

- **ARKit stops looking for tables** once the part is fixed; a new world (flipped part) looks again.
- **The camera view is drawn at 2×**, not 3×, and without the effects of a 3D scene: the video is 1920 pixels tall and the screen 2796.
- **The live view for the Mac** is only rendered if a Mac is connected; before, always, 7 times per second.
- The small map is drawn 8 times per second instead of 30, holding still no longer redraws the whole screen, and the texture and brightness of
  the part are only worked out while aiming, when the advice is given.
- `CapturePace`: when hot, the dome, the map, the outline and the live view slow down further; when very hot, the outline goes away and the
  app asks for a pause. The photos, the pose and the decision to shoot are never touched.

**Not measured on an iPhone yet.** In the simulator it makes no difference (0.26 → 0.27 cores), because there is no ARKit there and what costs is
drawing the synthetic scene. The next real scan will tell, by comparing `usage` in its `session.json` with the figures above. It now also says at what rate
ARKit's video runs: if it is 60, moving to 30 is the next thing to try, minding that in low light the exposure could get longer.

## Tests for the two apps

Until now the tests covered the engine; the iPhone app had none and the Mac interface 7% of its lines.

- **CaptureApp** (`Apps/CaptureAppTests`, 55%): the tests run inside the app in the simulator with `FakeSource`, a user who does what the app says in a
  clock that runs about 15 times faster. A whole 60-photo dome takes five seconds. They cover turns, the flipped part, a call halfway, blurry
  and failed photos, skipping a side, cancelling, manual mode, scans left halfway, and every screen with normal and with the largest text.
- **ReconStudio** (47%): library, Trash and Undo, imports, half-received scans, the STL that follows the scale, a queue with scans that fail,
  what an AI changes from outside, requested photos, the live view, and every screen drawn off screen.
- `scripts/test.sh` runs everything at the same time.

Found while writing them:

- A "Start" that did not find the part left an empty scan behind. The scan is now created once the part is located.
- The Mac greets the iPhone an instant before it can send it anything, and what was sent in between was lost. ReconStudio covered it by waiting
  0.6 s; now the receiver says when the iPhone is ready (`liveReady`).

## Which build each app is

Both apps had always said "0.2 (1)", so there was no way to know whether the latest one was installed, or whether only one of the two had been updated.

- `scripts/stamp-version.sh`, a build phase of both, writes the number of commits and the last commit into the app. `ENABLE_USER_SCRIPT_SANDBOXING` is off
  because the script reads the git history.
- `AppVersion` travels in the link's greeting, in both directions, as an optional field. Whoever does not send it is from before.
- Pending items, until now scattered through this document, are in [PENDING.md](PENDING.md).

## What other projects do: ObjectScanner

[ObjectScanner](https://github.com/burakSahinkaya/ObjectScanner) (Apache 2.0) is an iPhone app with four ways of scanning. No code was taken from it.

- Its main mode is Apple's `ObjectCaptureSession`: the colored points and the ring that fill in while going around are Apple's view, and it needs LiDAR. The
  model is made on the phone at the reduced detail (about 25,000 triangles according to its README).
- It passes the photos to RealityKit as a sequence. Tried on a copy of the blower (100 photos, reduced detail): 99 aligned and 119 s in order, 99 and 120 s
  without. It stays unordered, which also suits flipped passes and retaken photos.
- What is worth bringing here is in [PENDING.md](PENDING.md), under Ideas.

## The part appears while it is being scanned

`PartCloud` (ScanCore) draws the part in colored points next to the map of the dome, on any iPhone. Tapping it shows it large, to turn it with a finger.

- **How.** Each photo already has its position and its silhouette. A volume is carved with all the silhouettes, first coarse to find where the part is and then
  only its box (about 180,000 cells), and the skin takes its color from the photos that see it from the front. What nobody has seen is not drawn.
- **Neither the table nor the first location are trusted.** In the real scan of the lever, ARKit had placed the table 6 cm *above* the middle of the part. The place
  and the size come from where the axes of the silhouettes cross.
- **Accuracy**, with a 60 × 40 × 100 mm box known exactly: median error 1.5 mm. Up to 6 mm are left on top, because no photo from 15° up shows that it is
  flat. It is for looking at: nothing goes to the Mac.
- **Photos that do not match are left out.** What has been carved covers a good silhouette whole: in the lever, 95–100%, against 10–27% for the ones that had taken the
  sheet for the part. The first version looked at the opposite (how much of the carved part falls in the silhouette) and discarded 42 of 60 good photos. If three
  photos in a row place the part elsewhere, it starts over.
- **Turning the part** on the table goes on with the same points; flipping it, or an interruption of ARKit, starts new ones.
- **Cost** on the Mac (M4 Pro): 5 ms with the first photo and 55–90 ms with 60, once per photo and off the main thread; 0.5 ms for each drawing. In the simulator the
  whole scan uses the same as before (0.25 cores). It stops if the iPhone gets critically hot. Not measured on a real iPhone yet.
- The simulated camera gave its position upright; ARKit gives it in the axes of the sensor, lying on its side. It now imitates ARKit.

## The dome slid with the phone

First scan with version 0.3 (88), on a glossy black table: the dome followed the phone and the guided scan could not be done.

- **Cause.** ARKit did not recognize the table, and the app then took the highest horizontal surface below the camera that it knew: another one, 44 cm lower. It placed
  the part at 68 cm, when it was at 17. A dome fixed behind the part slides over it when moving. The fault was there from before; it needed a table that
  ARKit does not see *and* another surface seen earlier.
- **The sheet gives the height of the table** (`CalibrationSheet.place(from:directions:points:)`): ARKit knows which way is down, so the size at which two or more codes
  are seen is enough. In the three photos of the failed scan it gives the same height to the millimeter, and in the ones of the lever it agrees with ARKit within
  2 mm. ARKit's surface is still used when they agree within 15%, in case the sheet is printed at another size.
- **The part is placed from its silhouette** over that height: where it touches the table, how wide it is and how high its top reaches. With the photos of the failed
  scan: at 17 cm, 7 mm from the middle of the sheet, 39 mm wide and 52 tall. The nine first photos of the lever, within 2 cm.
- Without a sheet, only the surface right under the part counts; if there is none and ARKit has no points on the part, the app says so instead of guessing.
- After six photos, if they all look at one point, the dome moves there even if it is far from where it started, and never under the table.

