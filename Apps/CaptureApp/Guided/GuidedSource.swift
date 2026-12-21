import ARKit
import CoreGraphics
import Foundation
import ScanCore
import simd

/// Lo que la captura guiada necesita saber de cada fotograma (~30 por segundo).
struct GuidedFrame {
    var time: TimeInterval
    /// Centro óptico y eje óptico en el mundo de ARKit de la pasada (m).
    var position: SIMD3<Double>
    var forward: SIMD3<Double>
    /// Cámara → mundo.
    var transform: simd_float4x4
    var trackingNormal: Bool
    /// Por qué el seguimiento es limitado, en castellano.
    var trackingProblem: String?
    /// Poca luz: ARKit la estima baja o el sensor va a ISO alto (las fotos saldrían con ruido o movidas).
    var lowLight = false
    /// ISO del sensor ahora mismo (si se conoce).
    var iso: Float?
    /// Proyecta un punto del mundo a la vista (vertical, imagen a pantalla completa recortada como la cámara).
    /// `nil` si queda detrás de la cámara.
    var project: (SIMD3<Double>, CGSize) -> CGPoint?
}

/// Foto de la captura guiada con su pose.
struct GuidedShot {
    var photo: CapturedPhoto
    var position: SIMD3<Double>
    var forward: SIMD3<Double>
    var transform: simd_float4x4
    var tracking: String
}

/// Origen de la captura guiada: ARKit en el iPhone o la escena sintética en el simulador.
@MainActor
protocol GuidedSource: AnyObject {
    /// Sesión de ARKit para la vista de cámara; `nil` si la vista previa llega como imágenes (simulador).
    var arSession: ARSession? { get }
    /// Último fotograma pequeño (simulador: es la vista previa; iPhone: va al enlace en vivo con el Mac).
    var onPreview: ((CGImage) -> Void)? { get set }
    var onFrame: ((GuidedFrame) -> Void)? { get set }
    /// La cámara se interrumpió (llamada, otra app): al volver, ARKit puede empezar un mundo nuevo.
    var onInterruption: (() -> Void)? { get set }
    /// La cámara se paró con un error y no vuelve sola.
    var onFailure: ((String) -> Void)? { get set }
    /// Resolución de las fotos (vertical), conocida tras la primera.
    var photoSize: PixelSize? { get }
    /// Focal de las fotos en píxeles (aprox. antes de la primera), para calcular cuánto se pueden mover.
    var photoFocalPixels: Double? { get }

    func start() throws
    func stop()
    /// Nueva pasada (pieza volteada): ARKit empieza un mundo nuevo.
    func resetWorld()
    /// Silueta de la pieza en el fotograma actual; `focus` normalizado en la imagen vertical. `expected` (la pieza ya
    /// fijada) o `previous` (la caja de la última silueta) dicen dónde mirar, para no tomar la hoja por la pieza.
    func detectObject(focus: CGPoint, expected: ObjectLocator.Estimate?, previous: CGRect?) async -> LiveObjectMask?
    /// Marcadores de la hoja de calibración a la vista (ids), para confirmar la hoja antes de empezar.
    func detectSheet() async -> Set<Int>
    /// Centro y tamaño de la pieza en el mundo de ARKit a partir de su silueta.
    func locateObject(mask: LiveObjectMask) async -> ObjectLocator.Estimate?
    /// La hoja de calibración en el mundo de ARKit (centro y altura de la mesa) a partir de los marcadores a la vista.
    func locateSheet() async -> SheetPlacement?
    /// Dónde están los códigos a la vista en el mundo de ARKit (m), para comprobar a qué tamaño se imprimió la hoja.
    func sheetMarkersInWorld() async -> [Int: SIMD3<Double>]
    /// Textura y luz de la pieza en la última silueta buscada.
    var appearance: PartAppearance? { get }
    /// Suciedad de la lente (0…1) en el fotograma actual; `nil` si el teléfono se está moviendo o no se puede saber.
    func lensSmudge() async -> Float?
    /// Bloquea exposición y balance de blancos. La primera vez mide la exposición sobre `meteringAt` (la pieza), no
    /// sobre toda la escena: una pieza blanca sobre una mesa oscura (o al revés) salía quemada o empastada. Si ya estaba
    /// bloqueada (pasadas siguientes) no se vuelve a medir: mismas luces y color en todas las fotos.
    func lockOptics(meteringAt point: SIMD3<Double>?) async -> LockedCameraParameters?
    /// Lo más cerca que enfoca la cámara (m), si se sabe.
    var minimumFocusDistance: Double? { get }
    func unlockOptics()
    /// Enfoca en un punto del mundo (la pieza). `wait`: espera a que termine el enfoque (antes de una foto).
    func focus(on point: SIMD3<Double>, wait: Bool) async
    func capture() async throws -> GuidedShot
    /// Simulador: la pista actual, para que el «usuario virtual» la siga.
    func follow(_ hint: GuidedShutter.Hint?)
}

extension GuidedSource {
    var minimumFocusDistance: Double? { nil }
    var appearance: PartAppearance? { nil }
    func lensSmudge() async -> Float? { nil }
    func sheetMarkersInWorld() async -> [Int: SIMD3<Double>] { [:] }
    func follow(_ hint: GuidedShutter.Hint?) {}
    func focus(on point: SIMD3<Double>, wait: Bool) async {}
}

extension simd_float4x4 {
    var position: SIMD3<Double> { SIMD3(Double(columns.3.x), Double(columns.3.y), Double(columns.3.z)) }
    /// Eje óptico: −Z de la cámara (ARKit y OpenGL).
    var forward: SIMD3<Double> { simd_normalize(-SIMD3(Double(columns.2.x), Double(columns.2.y), Double(columns.2.z))) }
    var array: [Double] { (0..<4).flatMap { c in (0..<4).map { r in Double(self[c][r]) } } }
}

extension SIMD3 where Scalar == Double {
    var vector3: Vector3 { Vector3(x: x, y: y, z: z) }
}
