import Foundation

/// Which build of the app this is: the version, how many commits it has behind it and the last one of them. The two apps tell
/// each other when they connect, because updating only one of them is easy to miss.
public struct AppVersion: Codable, Sendable, Equatable {
    public var version: String
    public var build: Int
    /// Short commit, with "+" if the code had uncommitted changes; `nil` when built outside a git checkout.
    public var commit: String?

    public init(version: String, build: Int, commit: String? = nil) {
        (self.version, self.build, self.commit) = (version, build, commit)
    }

    /// `scripts/stamp-version.sh` writes the last two when building.
    public init?(info: [String: Any]) {
        guard let version = info["CFBundleShortVersionString"] as? String, let build = (info["CFBundleVersion"] as? String).flatMap(Int.init) else { return nil }
        self.init(version: version, build: build, commit: (info["ScanITCommit"] as? String).flatMap { $0.isEmpty ? nil : $0 })
    }

    /// `nil` in command line tools and tests, which carry no version.
    public static let current = Bundle.main.bundleIdentifier?.hasPrefix("dev.scanit") == true ? AppVersion(info: Bundle.main.infoDictionary ?? [:]) : nil

    /// "0.3 (98 · 3ead590)"
    public var text: String { "\(version) (\(buildText))" }
    public var buildText: String { commit.map { "\(build) · \($0)" } ?? "\(build)" }

    public enum Difference: Sendable, Equatable { case older, newer }

    /// How the other device compares with this one; `nil` if they match or there is no way to know. Without a version, it is
    /// from before they told each other.
    public static func difference(of other: AppVersion?, from mine: AppVersion? = .current) -> Difference? {
        guard let mine else { return nil }
        guard let other else { return .older }
        return other.build == mine.build ? nil : other.build < mine.build ? .older : .newer
    }
}
