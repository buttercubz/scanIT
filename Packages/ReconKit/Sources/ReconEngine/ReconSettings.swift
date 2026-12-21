import Foundation
import RealityKit

/// Reconstruction parameters exposed in the UI and in `scanit recon`. Saved per session in `exports/recon_settings.json` so
/// that every benchmark is reproducible.
public struct ReconSettings: Codable, Sendable, Equatable {
    public enum Detail: String, Codable, Sendable, CaseIterable {
        case preview, reduced, medium, full, raw, custom

        public var displayName: String {
            switch self {
            case .preview: "Preview (<25k tri)"
            case .reduced: "Reduced (<50k tri)"
            case .medium: "Medium (<100k tri)"
            case .full: "Full (<250k tri, 8K ×5 maps)"
            case .raw: "Raw (up to 30M tri, diffuse only)"
            case .custom: "Custom"
            }
        }
    }

    public enum Sensitivity: String, Codable, Sendable, CaseIterable { case normal, high }
    public enum Ordering: String, Codable, Sendable, CaseIterable { case unordered, sequential }
    public enum Primitive: String, Codable, Sendable, CaseIterable { case triangle, quad }
    public enum TextureDimension: Int, Codable, Sendable, CaseIterable {
        case oneK = 1024, twoK = 2048, fourK = 4096, eightK = 8192, sixteenK = 16384
    }
    public enum TextureFormat: String, Codable, Sendable, CaseIterable { case png, jpeg }
    public enum TextureMap: String, Codable, Sendable, CaseIterable {
        case diffuse, normal, roughness, displacement, ambientOcclusion
    }

    public struct Outputs: Codable, Sendable, Equatable {
        public var usdz = true
        public var obj = true
        public var pointCloud = true
        public var poses = true

        public init() {}
    }

    public var detail: Detail = .full
    public var customMaxPolygons: UInt = 500_000
    public var customTextureDimension: TextureDimension = .fourK
    public var customTextureMaps: [TextureMap] = [.diffuse, .normal, .ambientOcclusion]
    public var customTextureFormat: TextureFormat = .png
    public var customJPEGQuality: Float = 0.9

    public var featureSensitivity: Sensitivity = .normal
    public var sampleOrdering: Ordering = .unordered
    /// RealityKit's `isObjectMaskingEnabled` (its own automatic crop).
    public var objectMasking = true
    /// Pass each photo's masks (`masks/NNNN_part.tif`, or `_mask.tif` in old captures) as `objectMask`. Separate switch:
    /// bad masks break the alignment.
    public var useCaptureMasks = false
    public var useGravity = true
    /// LiDAR fusion: pass `depth/` as `depthDataMap` (only sessions with depth).
    public var useLiDARDepth = true
    public var ignoreBoundingBox = false
    public var meshPrimitive: Primitive = .triangle
    /// Controlled GPU downscaling (MPS Lanczos) before reconstructing. `nil` = original resolution.
    public var maxInputLongSide: Int?
    public var useCheckpoint = true
    public var outputs = Outputs()

    public init() {}

    // MARK: - Default values according to memory

    public struct MemoryTier: Sendable, Equatable {
        public var physicalMemoryGB: Double
        public var label: String
    }

    public static func memoryTier(physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory) -> MemoryTier {
        let gb = Double(physicalMemory) / 1_073_741_824
        let label = gb < 30 ? "≤ 24 GB: bounded custom + downscaling to 6048 px"
            : gb < 60 ? "32–48 GB: full at full resolution"
            : "≥ 64 GB: full at full resolution (raw available)"
        return MemoryTier(physicalMemoryGB: gb, label: label)
    }

    /// Initial thresholds; tuned with `scanit bench` (M6).
    /// - Up to ~24 GB (development M4 Pro): `.custom` 500k tri / 4K and downscaling to 6048 px (≈27 MP) so as not to
    ///   trigger `.automaticDownsampling` with 48 MP.
    /// - 32 GB or more (M1 Max): `.full` at full resolution.
    public static func defaults(physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory) -> ReconSettings {
        var s = ReconSettings()
        let gb = Double(physicalMemory) / 1_073_741_824
        if gb < 30 {
            s.detail = .custom
            s.customMaxPolygons = 500_000
            s.customTextureDimension = .fourK
            s.maxInputLongSide = 6048
        } else {
            s.detail = .full
            s.maxInputLongSide = nil
        }
        return s
    }

    // MARK: - Translation to RealityKit

    public var requestDetail: PhotogrammetrySession.Request.Detail {
        switch detail {
        case .preview: .preview
        case .reduced: .reduced
        case .medium: .medium
        case .full: .full
        case .raw: .raw
        case .custom: .custom
        }
    }

    public func configuration(checkpointDirectory: URL?) -> PhotogrammetrySession.Configuration {
        var c = checkpointDirectory.map { PhotogrammetrySession.Configuration(checkpointDirectory: $0) }
            ?? PhotogrammetrySession.Configuration()
        c.featureSensitivity = featureSensitivity == .high ? .high : .normal
        c.sampleOrdering = sampleOrdering == .sequential ? .sequential : .unordered
        c.isObjectMaskingEnabled = objectMasking
        c.ignoreBoundingBox = ignoreBoundingBox
        c.meshPrimitive = meshPrimitive == .quad ? .quad : .triangle
        if detail == .custom {
            var spec = PhotogrammetrySession.Configuration.CustomDetailSpecification()
            spec.maximumPolygonCount = customMaxPolygons
            spec.maximumTextureDimension = switch customTextureDimension {
            case .oneK: .oneK
            case .twoK: .twoK
            case .fourK: .fourK
            case .eightK: .eightK
            case .sixteenK: .sixteenK
            }
            var maps: PhotogrammetrySession.Configuration.CustomDetailSpecification.TextureMapOutputs = []
            for m in customTextureMaps {
                switch m {
                case .diffuse: maps.insert(.diffuseColor)
                case .normal: maps.insert(.normal)
                case .roughness: maps.insert(.roughness)
                case .displacement: maps.insert(.displacement)
                case .ambientOcclusion: maps.insert(.ambientOcclusion)
                }
            }
            spec.outputTextureMaps = maps
            spec.textureFormat = customTextureFormat == .png ? .png : .jpeg(compressionQuality: customJPEGQuality)
            c.customDetailSpecification = spec
        }
        return c
    }

    // MARK: - Persistence

    public static func load(from url: URL) -> ReconSettings? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(ReconSettings.self, from: data)
    }

    public func save(to url: URL) throws {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        try e.encode(self).write(to: url, options: .atomic)
    }

    /// Short summary for logs and benchmarks.
    public var summary: String {
        var parts = [detail.rawValue]
        if detail == .custom { parts.append("\(customMaxPolygons / 1000)k/\(customTextureDimension.rawValue)") }
        parts.append(maxInputLongSide.map { "≤\($0)px" } ?? "original resolution")
        if featureSensitivity == .high { parts.append("high sensitivity") }
        if sampleOrdering == .sequential { parts.append("sequential") }
        parts.append(objectMasking ? "RK masking" : "no RK masking")
        if useCaptureMasks { parts.append("part masks") }
        if useLiDARDepth { parts.append("LiDAR") }
        if meshPrimitive == .quad { parts.append("quads") }
        return parts.joined(separator: " · ")
    }
}
