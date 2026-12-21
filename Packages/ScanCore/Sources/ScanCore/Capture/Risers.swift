import Foundation
import simd

/// Three small posts that lift the part off the sheet or the table while it is scanned. Resting on the paper, the last
/// millimeters of the part are where the model comes out worst: the paper sticks to it and its lower edge is lost in the
/// contact shadow. Lifted by a known height, the photos see that edge and everything below it can be cut away.
public enum Risers {
    /// Height the app suggests and prints (mm).
    public static let suggestedHeight = 12.0
    public static let allowedHeights = 4.0...60.0

    /// One post (mm, Z up, resting on z = 0): wide at the bottom so it does not tip over, narrow at the top so it hides
    /// little of the part.
    public static func post(height: Double, center: SIMD2<Double> = .zero, segments: Int = 48) -> TriangleMesh {
        let bottom = max(7, height * 0.5), top = 2.0
        var positions: [SIMD3<Float>] = [], indices: [UInt32] = []
        for (r, z) in [(bottom, 0), (top, height)] {
            for i in 0..<segments {
                let a = 2 * Double.pi * Double(i) / Double(segments)
                positions.append(SIMD3(Float(center.x + r * cos(a)), Float(center.y + r * sin(a)), Float(z)))
            }
        }
        positions += [SIMD3(Float(center.x), Float(center.y), 0), SIMD3(Float(center.x), Float(center.y), Float(height))]
        let n = UInt32(segments)
        for i in 0..<n {
            let j = (i + 1) % n
            indices += [i, j, n + j, i, n + j, n + i, 2 * n, j, i, 2 * n + 1, n + i, n + j]
        }
        return TriangleMesh(positions: positions, indices: indices)
    }

    /// The three to print, side by side. Three always rest without wobbling.
    public static func printable(height: Double = suggestedHeight) -> TriangleMesh {
        let step = max(7, height * 0.5) * 2 + 4
        return (0..<3).reduce(into: TriangleMesh(positions: [], indices: [])) { all, i in
            let p = post(height: height, center: [Double(i - 1) * step, 0]), base = UInt32(all.positions.count)
            all = TriangleMesh(positions: all.positions + p.positions, indices: all.indices + p.indices.map { $0 + base })
        }
    }

    @discardableResult
    public static func writeSTL(to url: URL, height: Double = suggestedHeight) throws -> STLWriter.Summary {
        try STLWriter.writeBinary(mesh: printable(height: height), to: url,
                                  options: .init(scale: 1, convertYUpToZUp: false, placeOnBed: false, header: "scanIT risers \(height) mm"))
    }
}
