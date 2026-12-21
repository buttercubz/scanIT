import CoreGraphics
import CoreVideo
import Foundation
import simd
import Testing
@testable import ScanCore

@Suite("Silhouette of the part (not of the sheet)")
struct PartSegmenterTests {
    /// 100 × 100 mask from a condition on normalized (x, y).
    func mask(_ inside: (Double, Double) -> Bool) -> LiveObjectMask {
        var v = [UInt8](repeating: 0, count: 100 * 100)
        for y in 0..<100 { for x in 0..<100 where inside((Double(x) + 0.5) / 100, (Double(y) + 0.5) / 100) { v[y * 100 + x] = 255 } }
        return LiveObjectMask(width: 100, height: 100, values: v)
    }

    func box(_ x0: Double, _ y0: Double, _ x1: Double, _ y1: Double) -> LiveObjectMask {
        mask { x, y in x >= x0 && x <= x1 && y >= y0 && y <= y1 }
    }

    @Test func cropOrder() {
        let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
        // With a region: loose, tight and, failing that, the whole photo.
        let region = CGRect(x: 0.4, y: 0.3, width: 0.1, height: 0.2)
        let c = PartSegmenter.candidates(for: .init(region: region))
        #expect(c.map(\.method) == [.region, .region, .whole])
        #expect(c[0].crop.contains(region) && c[1].crop.contains(region))
        #expect(c[0].crop.width > c[1].crop.width)
        #expect(c[2].crop == unit)
        // With a focus point: the whole photo first (without a sheet it is best) and then two squares around it.
        let f = PartSegmenter.candidates(for: .init(focus: CGPoint(x: 0.5, y: 0.5)))
        #expect(f.map(\.method) == [.whole, .focus, .focus])
        #expect(f[1].crop.contains(CGPoint(x: 0.5, y: 0.5)) && f[1].crop.width > f[2].crop.width)
        #expect(PartSegmenter.candidates(for: .init()).map(\.method) == [.whole])
        // Next to the edge, the crop shifts inward without shrinking or going out.
        let edge = PartSegmenter.expand(CGRect(x: 0.95, y: 0.0, width: 0.04, height: 0.1), factor: 1.6, minSide: 0.3)
        #expect(abs(edge.width - 0.3) < 1e-9 && abs(edge.maxX - 1) < 1e-9 && edge.minY == 0)
    }

    @Test func sheetInACropIsBackground() {
        // Inside a crop, the sheet runs off all four sides; the part is a blob in the center.
        let sheet = PartSegmenter.InstanceStats(mask: mask { x, y in !(x > 0.4 && x < 0.6 && y > 0.3 && y < 0.7) },
                                                instance: 1, hint: .init())
        let part = PartSegmenter.InstanceStats(mask: box(0.42, 0.32, 0.58, 0.68), instance: 2, hint: .init())
        #expect(sheet.isSupport(cropped: true))
        #expect(!part.isSupport(cropped: true))
        #expect(PartSegmenter.select([sheet, part], cropped: true, hint: .init()) == [1])
        // Only the sheet: there is no part (the next crop is tried).
        #expect(PartSegmenter.select([sheet], cropped: true, hint: .init()) == nil)
    }

    @Test func sheetCodesRejectTheWholeImageSilhouette() {
        // Whole photo: sheet and part are a single instance; it contains the sheet codes, so it is the sheet.
        let codes = [CGPoint(x: 0.2, y: 0.6), CGPoint(x: 0.8, y: 0.6), CGPoint(x: 0.5, y: 0.9)]
        let hint = PartSegmenter.Hint(focus: CGPoint(x: 0.5, y: 0.5), background: codes)
        let sheetAndPart = PartSegmenter.InstanceStats(mask: box(0.1, 0.4, 0.9, 0.95), instance: 1, hint: hint)
        #expect(sheetAndPart.backgroundHits == 3)
        #expect(PartSegmenter.select([sheetAndPart], cropped: false, hint: hint) == nil)
        // With no codes in view (and in the whole photo) it is accepted: it is what there was before.
        let plain = PartSegmenter.InstanceStats(mask: box(0.1, 0.4, 0.9, 0.95), instance: 1, hint: .init(focus: hint.focus))
        #expect(PartSegmenter.select([plain], cropped: false, hint: .init(focus: hint.focus)) == [0])
    }

    @Test func regionKeepsWhatFallsMostlyInside() {
        let region = CGRect(x: 0.3, y: 0.3, width: 0.4, height: 0.4)
        let hint = PartSegmenter.Hint(region: region)
        let body = PartSegmenter.InstanceStats(mask: box(0.35, 0.35, 0.6, 0.65), instance: 1, hint: hint)
        // A cable leaving the region still belongs to the part if a good portion stays inside.
        let cable = PartSegmenter.InstanceStats(mask: box(0.55, 0.2, 0.75, 0.4), instance: 2, hint: hint)
        let other = PartSegmenter.InstanceStats(mask: box(0.02, 0.02, 0.15, 0.15), instance: 3, hint: hint)
        #expect(body.insideRegion == 1)
        #expect(cable.insideRegion > 0.25 && cable.insideRegion < 1)
        #expect(other.insideRegion == 0)
        #expect(PartSegmenter.select([body, cable, other], cropped: true, hint: hint) == [0, 1])
    }

    @Test func focusPicksTheInstanceUnderItAndWhatTouchesIt() {
        let hint = PartSegmenter.Hint(focus: CGPoint(x: 0.5, y: 0.5))
        let body = PartSegmenter.InstanceStats(mask: box(0.4, 0.4, 0.6, 0.6), instance: 1, hint: hint)
        let cable = PartSegmenter.InstanceStats(mask: box(0.6, 0.3, 0.7, 0.45), instance: 2, hint: hint)
        let cup = PartSegmenter.InstanceStats(mask: box(0.05, 0.05, 0.15, 0.15), instance: 3, hint: hint)
        #expect(body.containsFocus && !cup.containsFocus)
        #expect(PartSegmenter.select([cup, body, cable], cropped: false, hint: hint) == [1, 2])
    }

    @Test func aPartLeavingTheCropIsCut() {
        // Touches the left edge with a thread (a cable): counts as cut off, not as a support.
        let thin = PartSegmenter.InstanceStats(mask: mask { x, y in (x > 0.4 && x < 0.6 && y > 0.4 && y < 0.6) || (y > 0.49 && y < 0.51 && x < 0.5) },
                                               instance: 1, hint: .init())
        #expect(thin.touched == [.left])
        #expect(thin.wideTouched.isEmpty)
        #expect(!thin.isSupport(cropped: true))
        let inner = CGRect(x: 0.2, y: 0.2, width: 0.5, height: 0.5)
        #expect(!PartSegmenter.Side.left.isImageBorder(of: inner))
        #expect(PartSegmenter.Side.left.isImageBorder(of: CGRect(x: 0, y: 0.2, width: 0.5, height: 0.5)))
    }

    @Test func hintsMoveIntoTheCrop() {
        let crop = CGRect(x: 0.5, y: 0.5, width: 0.5, height: 0.5)
        let local = PartSegmenter.Hint(region: CGRect(x: 0.6, y: 0.6, width: 0.1, height: 0.1), focus: CGPoint(x: 0.75, y: 0.75),
                                       background: [CGPoint(x: 0.9, y: 0.9), CGPoint(x: 0.1, y: 0.1)]).local(to: crop)
        #expect(local.focus == CGPoint(x: 0.5, y: 0.5))
        #expect(local.background.count == 1)
        let r = local.region!
        #expect(abs(r.minX - 0.2) < 1e-9 && abs(r.width - 0.2) < 1e-9)
        #expect(PartSegmenter.contains(CGRect(x: 0.4, y: 0.4, width: 0.2, height: 0.2), focus: CGPoint(x: 0.5, y: 0.5)))
        #expect(!PartSegmenter.contains(CGRect(x: 0.0, y: 0.0, width: 0.1, height: 0.1), focus: CGPoint(x: 0.8, y: 0.8)))
    }

    @Test func pasteMapsTheCropBack() throws {
        var pb: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, 10, 10, kCVPixelFormatType_OneComponent8, nil, &pb)
        let buffer = try #require(pb)
        CVPixelBufferLockBaseAddress(buffer, [])
        let base = CVPixelBufferGetBaseAddress(buffer)!, row = CVPixelBufferGetBytesPerRow(buffer)
        for y in 0..<10 { memset(base.advanced(by: y * row), 255, 10) }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        let out = try PartSegmenter.paste(buffer, crop: CGRect(x: 0.5, y: 0.5, width: 0.5, height: 0.5), width: 20, height: 20)
        #expect(out.contains(x: 15, y: 15) && out.contains(x: 10, y: 10))
        #expect(!out.contains(x: 9, y: 15) && !out.contains(x: 15, y: 9) && !out.contains(x: 2, y: 2))
        #expect(abs(out.area - 0.25) < 1e-9)
    }

    @Test func shotCameraMatchesTheUprightPhoto() throws {
        // Camera at the origin looking at −Z (ARKit axes of the sensor). 300 × 400 portrait photo rotated to the right.
        let k = CameraIntrinsics(fx: 300, fy: 300, cx: 150, cy: 200, referenceSize: PixelSize(width: 300, height: 400))
        let portrait = ShotCamera(cameraToWorld: matrix_identity_double4x4, intrinsics: k, size: PixelSize(width: 300, height: 400))
        let ahead = try #require(portrait.project([0, 0, -1]))
        #expect(abs(ahead.x - 150) < 1e-9 && abs(ahead.y - 200) < 1e-9)
        // Sensor +Y (up in landscape) is +u (right) in the portrait photo; sensor +X is +v (down).
        let up = try #require(portrait.project([0, 0.1, -1]))
        #expect(up.x > 150 && abs(up.y - 200) < 1e-9)
        let right = try #require(portrait.project([0.1, 0, -1]))
        #expect(right.y > 200 && abs(right.x - 150) < 1e-9)
        #expect(portrait.project([0, 0, 1]) == nil)
        // Landscape photo (not rotated): the usual convention.
        let kl = CameraIntrinsics(fx: 300, fy: 300, cx: 200, cy: 150, referenceSize: PixelSize(width: 400, height: 300))
        let landscape = ShotCamera(cameraToWorld: matrix_identity_double4x4, intrinsics: kl, size: PixelSize(width: 400, height: 300))
        let l = try #require(landscape.project([0.1, 0.1, -1]))
        #expect(l.x > 200 && l.y < 150)
        // The part cylinder in front of the camera: its box contains the center of the photo and does not go outside it.
        let region = try #require(portrait.region(center: [0, 0, -0.5], radius: 0.03, bottom: -0.05, top: 0.05))
        #expect(region.contains(CGPoint(x: 0.5, y: 0.5)))
        #expect(region.width < 0.5 && region.height < 0.5)
        // Behind the camera: there is no region.
        #expect(portrait.region(center: [0, 0, 0.5], radius: 0.03, bottom: -0.05, top: 0.05) == nil)
    }
}
