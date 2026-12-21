import Darwin
import Foundation

/// Lo que gastó el iPhone durante el escaneo, apuntado cada pocos segundos: memoria, CPU, temperatura y batería. Va en `session.json`
/// (unas decenas de números) para poder mirar después por qué un escaneo se calentó, fue lento o se cortó.
public struct CaptureUsage: Codable, Sendable, Equatable {
    public struct Sample: Codable, Sendable, Equatable {
        /// Segundos desde el principio del escaneo.
        public var time: Double
        public var megabytes: Int
        /// Parte de un núcleo (1 = uno entero) desde la muestra anterior.
        public var cpu: Double
        /// `ProcessInfo.ThermalState`: 0 normal, 1 templado, 2 caliente, 3 crítico.
        public var thermal: Int
        /// 0…1; `nil` si no se sabe (simulador).
        public var battery: Double?
        public var shots: Int

        public init(time: Double, megabytes: Int, cpu: Double, thermal: Int, battery: Double?, shots: Int) {
            (self.time, self.megabytes, self.cpu, self.thermal, self.battery, self.shots) = (time, megabytes, cpu, thermal, battery, shots)
        }
    }

    public var samples: [Sample] = []
    public init() {}

    static let limit = 240

    /// Con demasiadas se queda una de cada dos: cubre el escaneo entero, no solo el final.
    public mutating func add(_ s: Sample) {
        samples.append(s)
        guard samples.count > Self.limit else { return }
        samples = samples.enumerated().filter { $0.offset % 2 == 0 }.map(\.element)
    }

    public var peakMegabytes: Int { samples.map(\.megabytes).max() ?? 0 }
}

/// Mide este proceso.
public struct UsageMeter: Sendable {
    private var lastCPU: Double, lastTime: Double
    public init() { (lastCPU, lastTime) = (Self.cpuSeconds(), ProcessInfo.processInfo.systemUptime) }

    /// Memoria (MB, la que cuenta iOS para cerrar una app) y CPU desde la última vez.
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
