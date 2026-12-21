import Darwin
import Foundation

/// macOS keeps large blocks that have already been freed in case they are requested again, and does not release them: after
/// loading a part, about 500 MB were left counting as the app's (1.2 GB in an isolated test). `malloc_zone_pressure_relief`
/// does not return them (verified on macOS 27.3); `MallocLargeCache=0` does, without using more CPU, but it has to be set
/// before launch.
///
/// The app carries it in its Info.plist (`LSEnvironment`). Those launched by another program (the MCP server, `scanit`) do
/// not go through there: they relaunch themselves with the setting, in the same process.
public enum MemoryRelief {
    static let setting = "MallocLargeCache"

    /// First thing at startup, before creating threads or opening anything.
    public static func relaunchIfNeeded() {
        guard getenv(setting) == nil, let path = Bundle.main.executablePath else { return }
        setenv(setting, "0", 1)
        // If it fails, carry on as before: it just takes up more memory.
        execv(path, CommandLine.unsafeArgv)
    }
}
