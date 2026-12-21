# scanIT

3D scans without a scanner: an iPhone app takes the photos, a Mac app turns them into a part ready to print, and an AI connected over MCP leaves
it as close to the real object as it can. The goal is that the user has few corrections left, and quick ones. It is not an ultra-precision tool.

## Where things are

- `Packages/ScanCore`: what both apps share (session format, calibration, geometry, transfer). No UI.
- `Packages/ReconKit`: `ReconEngine` (reconstruction, printing, MCP server), `ReconStudioUI` (Mac app) and `scanit` (command line).
- `Apps/CaptureApp`: iPhone app. `Apps/ReconStudio`: only the entry point of the Mac app.
- `docs/PENDING.md`: the only list of pending items. `docs/ENGINEERING_LOG.md`: decisions and measurements, newest at the end.
- `README.md` explains the whole architecture. `docs/GUIDE.md` is generated (see below): do not edit it by hand.

## Commands

```bash
./scripts/test.sh                       # everything: packages and iPhone app, under a minute once built
./scripts/test.sh --filter Risers       # only some tests of the packages
xcodebuild -project scanIT.xcodeproj -scheme ReconStudio -configuration Release -destination 'platform=macOS' build
xcodebuild -project scanIT.xcodeproj -scheme CaptureApp -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build
swift run --package-path Packages/ReconKit -c release scanit guide --out docs/GUIDE.md   # after changing Guide.swift
```

The iPhone app works in the simulator with a virtual camera and part. What needs a real iPhone is listed in `docs/PENDING.md`.

## Rules

- Code, comments, interface, documents and commits in English. No third-party dependencies.
- **What an AI or the user did to a part is never lost** by processing again: it is kept, or offered next to the new one.
- **The reconstruction is never modified**: touch-ups are saved apart and can be undone.
- **Measure before claiming.** Figures in the README and the log come from a run; if something could not be measured, it says so.
- The two apps are updated separately: new fields in `session.json` and in the link's messages are optional, and new enum cases are not sent to
  whoever does not announce the matching `LinkFeature`. `SessionManifest` and `ShotRecord` list their fields by hand: add new ones there too.
- Keys go in the Keychain; never in `session.json`, files or logs.
- Do not experiment on the user's library (`~/Library/Application Support/ReconStudio/Sessions`): copy the scan and use
  `-sessionsRoot <folder>` with the app, or pass the folder to `scanit`.
- The version is `MARKETING_VERSION`; `scripts/stamp-version.sh` adds the build number and the commit when building.
