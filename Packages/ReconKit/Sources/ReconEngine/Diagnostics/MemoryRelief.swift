import Darwin
import Foundation

/// Devuelve al sistema la memoria ya liberada que el asignador se guarda por si acaso: tras leer una malla y prepararla quedaban
/// 150–200 MB así, que cuentan como de la app.
public enum MemoryRelief {
    public static func now() { malloc_zone_pressure_relief(nil, 0) }
    /// Cuando acabe lo que está en marcha.
    public static func soon() { DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) { now() } }
}
