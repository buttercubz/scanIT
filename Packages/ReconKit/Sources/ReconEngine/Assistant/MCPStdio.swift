import Foundation
import os
import Security

/// Entrada y salida estándar del servidor MCP. Las peticiones se atienden a la vez (una señal o una cancelación no esperan a la
/// herramienta en marcha), y si ReconStudio se actualiza con la conversación abierta, el servidor se cambia solo por el nuevo.
enum MCPStdio {
    private static let output = NSLock()
    static func send(_ line: String) { output.withLock { FileHandle.standardOutput.write(Data((line + "\n").utf8)) } }

    /// Peticiones en marcha, por su `id`.
    final class InFlight: @unchecked Sendable {
        private let lock = NSLock()
        private var tasks: [String: Task<Void, Never>] = [:]
        private var waiting = 0

        /// Una línea leída que aún no se ha repartido.
        func received() { lock.withLock { waiting += 1 } }
        func dispatched() { lock.withLock { waiting -= 1 } }

        func start(_ id: String, _ body: @escaping @Sendable () async -> Void) {
            lock.withLock {
                tasks[id] = Task {
                    await body()
                    self.finished(id)
                }
            }
        }
        private func finished(_ id: String) { lock.withLock { tasks[id] = nil } }
        func cancel(_ id: String) { lock.withLock { tasks[id] }?.cancel() }
        var isIdle: Bool { lock.withLock { waiting == 0 && tasks.isEmpty } }
        var all: [Task<Void, Never>] { lock.withLock { Array(tasks.values) } }
    }

    /// Reparte una línea. Vuelve enseguida: la respuesta sale por `send` cuando esté.
    static func dispatch(_ line: String, to server: MCPServer, _ inFlight: InFlight, send: @escaping @Sendable (String) -> Void) async {
        guard let message = try? JSONValue.parse(Data(line.utf8)) else {
            if let answer = await server.handle(line: line) { send(answer) }
            return
        }
        if message["method"]?.string == "notifications/cancelled", let id = message["params"]?["requestId"] {
            inFlight.cancel(MCPServer.encode(id))
            await server.stopListening(id)
            return
        }
        guard let id = message["id"], id != .null else { return }
        inFlight.start(MCPServer.encode(id)) {
            // A lo cancelado no se contesta.
            if let answer = await server.answer(message), !Task.isCancelled { send(answer) }
        }
    }

    static func serve(root: URL) async {
        FileHandle.standardError.write(Data("scanIT mcp · biblioteca: \(root.path)\n".utf8))
        // Lo primero: con qué programa se arrancó. Mirarlo más tarde sería compararse con el que ya lo sustituyó.
        _ = Relay.shared
        let server = MCPServer(root: root, notify: send), inFlight = InFlight()
        if let handover = Relay.received() { await server.resume(handover) }

        let (lines, feed) = AsyncStream<String>.makeStream()
        let reader = Thread {
            read(into: { inFlight.received(); feed.yield($0) }) {
                guard inFlight.isIdle else { return }
                Relay.shared.passOnIfUpdated(server)
            }
            feed.finish()
        }
        reader.stackSize = 1 << 20
        reader.start()
        for await line in lines {
            await dispatch(line, to: server, inFlight, send: send)
            inFlight.dispatched()
        }
        // Se cerró la entrada: se acaba lo que esté casi hecho, sin alargarlo.
        let pending = inFlight.all
        guard !pending.isEmpty else { return }
        await withTaskGroup(of: Void.self) { group in
            group.addTask { for t in pending { await t.value } }
            group.addTask { try? await Task.sleep(for: .seconds(20)) }
            await group.next()
            pending.forEach { $0.cancel() }
            group.cancelAll()
        }
    }

    /// Lee líneas hasta que se cierra la entrada. `idle` se llama cuando lleva unos segundos sin llegar nada y no queda nada a medias.
    static func read(from fd: Int32 = STDIN_FILENO, every seconds: Double = 4, into line: (String) -> Void, idle: () -> Void) {
        var buffer = Data(), chunk = [UInt8](repeating: 0, count: 1 << 16)
        while true {
            var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&p, 1, Int32(seconds * 1000))
            if ready == 0 {
                if buffer.isEmpty { idle() }
                continue
            }
            if ready < 0 { if errno == EINTR { continue } else { return } }
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n < 0, errno == EINTR || errno == EAGAIN { continue }
            if n <= 0 {
                emit(buffer, line)
                return
            }
            buffer.append(contentsOf: chunk[0..<n])
            while let end = buffer.firstIndex(of: 10) {
                emit(buffer[buffer.startIndex..<end], line)
                buffer.removeSubrange(buffer.startIndex...end)
            }
        }
    }

    private static func emit(_ data: Data, _ line: (String) -> Void) {
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty { line(text) }
    }
}

/// El relevo: cuando el programa de este servidor cambia en el disco (se instaló otra versión), el proceso se convierte en el
/// nuevo sin soltar la conversación. Antes había que cerrar la conversación con la IA y abrir otra para tener las novedades.
struct Relay {
    struct Stamp: Equatable {
        var inode: UInt64
        var size: Int64
        var modified: Double

        init?(_ path: String) {
            var s = stat()
            guard stat(path, &s) == 0 else { return nil }
            (inode, size, modified) = (s.st_ino, s.st_size, Double(s.st_mtimespec.tv_sec) + Double(s.st_mtimespec.tv_nsec) / 1e9)
        }
    }

    static let variable = "SCANIT_MCP_HANDOVER"
    nonisolated(unsafe) static var shared = Relay(path: Bundle.main.executablePath ?? CommandLine.arguments[0])

    let path: String
    private let original: Stamp?
    /// Lo visto la última vez: mientras se copia la app, el archivo sigue cambiando.
    private var candidate: Stamp?

    init(path: String) {
        self.path = path
        original = Stamp(path)
    }

    /// Hay otra versión, entera (igual dos veces seguidas) y con la firma en regla.
    mutating func isUpdated(valid: (String) -> Bool = Self.isSigned) -> Bool {
        guard let original, let now = Stamp(path), now != original else { candidate = nil; return false }
        guard now == candidate else { candidate = now; return false }
        return valid(path)
    }

    static func isSigned(_ path: String) -> Bool {
        // La app entera si está dentro de una; si no, el ejecutable suelto.
        let app = path.range(of: ".app/Contents/MacOS/").map { String(path[..<$0.lowerBound]) + ".app" }
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: app ?? path) as CFURL, [], &code) == errSecSuccess, let code else { return false }
        return SecStaticCodeCheckValidity(code, [], nil) == errSecSuccess
    }

    mutating func passOnIfUpdated(_ server: MCPServer) {
        guard isUpdated() else { return }
        // Desde el hilo que lee: nadie más está leyendo la entrada, así que no se pierde nada.
        let done = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var handover: MCPServer.Handover?
        Task.detached { handover = await server.handover; done.signal() }
        done.wait()
        guard let handover, let data = try? JSONEncoder().encode(handover) else { return }
        setenv(Self.variable, String(decoding: data, as: UTF8.self), 1)
        execv(path, CommandLine.unsafeArgv)
        // No se pudo: sigue este, que funciona igual que antes.
        unsetenv(Self.variable)
        candidate = nil
    }

    static func received() -> MCPServer.Handover? {
        guard let text = getenv(variable).map({ String(cString: $0) }) else { return nil }
        unsetenv(variable)
        return try? JSONDecoder().decode(MCPServer.Handover.self, from: Data(text.utf8))
    }
}
