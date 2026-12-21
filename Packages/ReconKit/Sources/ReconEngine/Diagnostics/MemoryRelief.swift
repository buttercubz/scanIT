import Darwin
import Foundation

/// macOS se guarda los bloques grandes ya liberados por si se vuelven a pedir, y no los suelta: tras cargar una pieza quedaban
/// unos 500 MB que contaban como de la app (1,2 GB en una prueba aislada). `malloc_zone_pressure_relief` no los devuelve
/// (comprobado en macOS 27.3); `MallocLargeCache=0` sí, sin gastar más CPU, pero hay que ponerlo antes de arrancar.
///
/// La app lo lleva en su Info.plist (`LSEnvironment`). Los que arranca otro programa (el servidor MCP, `scanit`) no pasan por ahí:
/// se vuelven a lanzar a sí mismos con el ajuste, en el mismo proceso.
public enum MemoryRelief {
    static let setting = "MallocLargeCache"

    /// Lo primero al arrancar, antes de crear hilos o abrir nada.
    public static func relaunchIfNeeded() {
        guard getenv(setting) == nil, let path = Bundle.main.executablePath else { return }
        setenv(setting, "0", 1)
        // Si falla, sigue como estaba: solo ocupa más.
        execv(path, CommandLine.unsafeArgv)
    }
}
