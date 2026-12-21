import Darwin
import Foundation

/// What the iPhone used during the scan, noted every few seconds: memory, CPU, temperature and battery. It goes in
/// `session.json` (a few dozen numbers) so one can later see why a scan ran hot, was slow or got cut off.
public struct CaptureUsage: Codable, Sendable, Equatable {
    public struct Sample: Codable, Sendable, Equatable {
        /// Seconds since the start of the scan.
        public var time: Double
        public var megabytes: Int
        /// Share of one core (1 = a whole one) since the previous sample.
        public var cpu: Double
        /// `ProcessInfo.ThermalState`: 0 nominal, 1 fair, 2 serious, 3 critical.
        public var thermal: Int
        /// 0…1; `nil` if unknown (simulator).
        public var battery: Double?
        public var shots: Int

        public init(time: Double, megabytes: Int, cpu: Double, thermal: Int, battery: Double?, shots: Int) {
            (self.time, self.megabytes, self.cpu, self.thermal, self.battery, self.shots) = (time, megabytes, cpu, thermal, battery, shots)
        }
    }

    public var samples: [Sample] = []
    /// Video ARKit works with ("1920×1440 at 60"): tracking and drawing run once per frame.
    public var video: String?
    public init() {}

    static let limit = 240

    /// With too many, one of every two is kept: it covers the whole scan, not just the end.
    public mutating func add(_ s: Sample) {
        samples.append(s)
        guard samples.count > Self.limit else { return }
        samples = samples.enumerated().filter { $0.offset % 2 == 0 }.map(\.element)
    }

    public var peakMegabytes: Int { samples.map(\.megabytes).max() ?? 0 }
}

/// Measures this process.
public struct UsageMeter: Sendable {
    private var lastCPU: Double, lastTime: Double
    public init() { (lastCPU, lastTime) = (Self.cpuSeconds(), ProcessInfo.processInfo.systemUptime) }

    /// Memory (MB, the figure iOS counts when deciding to close an app) and CPU since last time.
    public mutating func read() -> (megabytes: Int, cpu: Double) {
        let cpu = Self.cpuSeconds(), now = ProcessInfo.processInfo.systemUptime
        defer { (lastCPU, lastTime) = (cpu, now) }
        return (Self.footprintMegabytes(), now > lastTime ? max(0, (cpu - lastCPU) / (now - lastTime)) : 0)
    }

    static func cpuSeconds() -> Double {
        var u = rusage()
        getrusage(RUSAGE_SELF, &u)
        return Double(u.ru_utime.tv_sec + u.ru_stime.tv_sec) + Double(u.ru_utime.tv_usec + u.ru_stime.tv_usec) / 1e6
    }

    static func footprintMegabytes() -> Int {
        var info = task_vm_info_data_t(), count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let ok = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return ok == KERN_SUCCESS ? Int(info.phys_footprint >> 20) : 0
    }
}
