# Pending

The only list of what is left to do or to check. The [engineering log](ENGINEERING_LOG.md) tells how each thing got to where it is; when something is
closed, it is removed from here and written there.

## To check with a real iPhone and a real part

The code is done and tested with synthetic scenes or in the simulator, but nobody has done it for real yet.

- [ ] A scan with the part on **risers**: does the paper stop sticking to the base? Does the cut land where it should?
- [ ] **Heat**: a 60-photo guided scan before and after `e997055`. `session.json` keeps the consumption in `usage`. The reference is
      0.75–1.2 cores, with "serious" heat after 40 s. If it is still hot, the next thing to try is running ARKit's video at 30 fps.
- [ ] **Photos requested** by the AI: that they arrive, fit with the rest and improve the part.
- [ ] A guided scan on a **glossy black table**, with the sheet: that the dome stays on the part. Checked with the photos of the scan that failed.
- [ ] The **part in points** while scanning: that it follows the part and does not add heat. Tried with the photos of a real guided scan, on the Mac.
- [ ] The **dirty lens** warning: that it appears with a fingerprint on the lens, and not on a smooth part.
- [ ] Measure the printed **sheet** with a ruler (A–B and C–D). ARKit and one part's depth say 129 mm instead of 140; another part's says 132.

## To check with other AIs

- [ ] **Codex and Gemini** on a real part. Only Claude Code has been tried.
- [ ] Repeat the **blind test** (an AI that does not know the part) with the current tools.

## Known defects

- [ ] **Silhouettes on the iPhone** of a thin part on the sheet: in the real scan of a lever (72 photos), at least 12 had taken the whole sheet for the part and 14
      found nothing. The Mac makes them again, so the model does not suffer. The part in points already knows where it is and could tell them apart.
- [ ] Parts of revolution keep a **thin fin at the foot** (0.13–0.57 mm on the spray can). The foot should be rebuilt.
- [ ] Under an **overhang** close to the table, a film of paper can remain more than 1.5 mm from the cut.
- [ ] Without a sheet (ARKit's table only) the paper around the base is not removed.
- [ ] Photos of the **bottom of smooth or dark parts** rarely fit with the rest; the base is then assumed flat.

## Ideas

- [ ] TrueDepth with a known position: ARKit's face tracking can follow the room with the rear camera while the front sensor measures, which would give
      points in millimeters without waiting for the reconstruction.
- [ ] Exact shapes with surfaces curved in every direction (today they are imported or touched up).
- [ ] An installer: today both apps are built with Xcode.
