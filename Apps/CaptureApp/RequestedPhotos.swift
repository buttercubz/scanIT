import ScanCore
import SwiftUI
import UIKit

// Fotos que faltan de una pieza ya escaneada: las pide el Mac (la IA, o el usuario desde el diagnóstico) con una imagen de cómo se
// tiene que ver cada una. Se hacen con la cámara normal, como un escaneo corto que el Mac suma al suyo.

/// Por dónde va.
struct RequestCapture {
    var request: PhotoRequest
    var images: [UIImage?]
    var view = 0
    /// Fotos hechas de la vista en curso.
    var shots = 0

    var current: PhotoRequest.View? { request.views.indices.contains(view) ? request.views[view] : nil }
    var image: UIImage? { images.indices.contains(view) ? images[view] : nil }

    /// Una foto más: pasa a la vista siguiente cuando esta ya tiene las suyas. `true` si ha cambiado de vista.
    mutating func advance() -> Bool {
        shots += 1
        guard shots >= PhotoRequest.shotsPerView else { return false }
        (view, shots) = (view + 1, 0)
        return true
    }
}

struct PhotoOffer: Equatable {
    var request: PhotoRequest
    var images: [Data]
}

extension CaptureModel {
    /// Hay fotos pedidas y nada a medias: se pueden enseñar.
    var canTakeRequestedPhotos: Bool { photoOffer != nil && requestCapture == nil && (folder == nil || scanFinished) }

    /// Llega una petición (el Mac la repite en cada conexión hasta que se atiende).
    func received(_ request: PhotoRequest, images: [Data]) {
        guard !answeredRequests.contains(request.id), requestCapture?.request.id != request.id else {
            pushState(force: true) // para que el Mac sepa que ya está hecha o rechazada
            return
        }
        photoOffer = PhotoOffer(request: request, images: images)
    }

    func startRequestedPhotos() {
        guard let offer = photoOffer, canTakeRequestedPhotos else { return }
        if folder != nil { closeSession() }
        requestCapture = RequestCapture(request: offer.request, images: offer.images.map { UIImage(data: $0) })
        photoOffer = nil
        unlockOptics()
        Task { await applyStyle() }
        pushState(force: true)
    }

    func declineRequestedPhotos() {
        guard let id = photoOffer?.request.id else { return }
        photoOffer = nil
        remember(answered: id)
        declinedRequest = id
        pushState(force: true)
    }

    /// Una foto guardada. Al cambiar de vista la distancia es otra: se vuelve a enfocar y a medir la luz.
    func requestedPhotoStored() {
        guard var c = requestCapture else { return }
        let next = c.advance()
        requestCapture = c
        pushState(force: true)
        if c.current == nil { finishRequestedPhotos() } else if next { unlockOptics() }
    }

    func skipRequestedView() {
        guard var c = requestCapture else { return }
        (c.view, c.shots) = (c.view + 1, 0)
        requestCapture = c
        unlockOptics()
        if c.current == nil { finishRequestedPhotos() }
    }

    /// Manda lo hecho. Sin ninguna foto, es lo mismo que dejarlo para luego.
    func finishRequestedPhotos() {
        guard let c = requestCapture else { return }
        guard shotCount > 0 else { leaveRequestedPhotos(); return }
        finishScan()
        // Lo que diga el Mac a partir de ahora es de la pieza entera.
        lastFinished = (c.request.sessionID, c.request.sessionName)
        remember(answered: c.request.id)
        closeSession()
        requestCapture = nil
        Task { await applyStyle() }
        if case .connected = linkStatus {
            say("Fotos enviadas: el Mac las suma a «\(c.request.sessionName)» y la vuelve a procesar")
        } else {
            say("Fotos guardadas: se enviarán al Mac en cuanto esté a la vista")
        }
    }

    /// Las deja para luego: lo hecho se descarta y el aviso vuelve.
    func leaveRequestedPhotos() {
        guard let c = requestCapture else { return }
        if folder != nil { cancelScan() }
        requestCapture = nil
        photoOffer = PhotoOffer(request: c.request, images: c.images.map { $0?.jpegData(compressionQuality: 0.85) ?? Data() })
        Task { await applyStyle() }
        pushState(force: true)
    }

    private func remember(answered id: UUID) {
        answeredRequests = Array((answeredRequests + [id]).suffix(20))
    }
}

/// Aviso pequeño, para abrir la petición cuando se quiera.
struct PhotoRequestPill: View {
    @Environment(CaptureModel.self) private var model
    @Binding var sheet: AppSheet?

    var body: some View {
        if model.canTakeRequestedPhotos, let n = model.photoOffer?.request.views.count {
            Button { sheet = .photoRequest } label: {
                Label(n == 1 ? "Falta 1 vista de una pieza" : "Faltan \(n) vistas de una pieza", systemImage: "camera.badge.ellipsis").font(.footnote.weight(.semibold))
            }
            .buttonStyle(.glassProminent)
            .accessibilityHint("Las pide el Mac para completar un escaneo")
        }
    }
}

/// Qué se pide y para qué.
struct PhotoRequestSheet: View {
    @Environment(CaptureModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            if let offer = model.photoOffer {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        Text((offer.request.author.isEmpty ? "El Mac" : offer.request.author) + " necesita ver mejor «\(offer.request.sessionName)».")
                        if !offer.request.reason.isEmpty { Text(offer.request.reason).foregroundStyle(.secondary) }
                        ForEach(Array(offer.request.views.enumerated()), id: \.element.id) { i, v in
                            HStack(alignment: .top, spacing: 12) {
                                ReferenceImage(image: offer.images.indices.contains(i) ? UIImage(data: offer.images[i]) : nil, side: 84)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(v.title).font(.headline)
                                    if let how = v.how { Text(how).font(.subheadline).foregroundStyle(.secondary) }
                                }
                            }
                        }
                        Label("Pon la pieza sobre la mesa, con buena luz. No hace falta que esté como el primer día.", systemImage: "lightbulb").font(.footnote).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
                }
                .safeAreaInset(edge: .bottom) {
                    VStack(spacing: 10) {
                        Button { dismiss(); model.startRequestedPhotos() } label: {
                            Label("Hacer las \(offer.request.shotsWanted) fotos", systemImage: "camera").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.glassProminent).controlSize(.large)
                        Button("No hacerlas", role: .destructive) { model.declineRequestedPhotos(); dismiss() }.buttonStyle(.glass)
                    }
                    .padding()
                    .background(.bar)
                }
                .navigationTitle("Faltan fotos")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Luego") { dismiss() } } }
            } else {
                ContentUnavailableView("Ya no hacen falta", systemImage: "checkmark.circle")
                    .toolbar { CloseButton() }
            }
        }
    }
}

struct ReferenceImage: View {
    var image: UIImage?
    var side: CGFloat

    var body: some View {
        Group {
            if let image { Image(uiImage: image).resizable().scaledToFill() } else { Image(systemName: "cube").font(.title).foregroundStyle(.secondary) }
        }
        .frame(width: side, height: side)
        .background(.thinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: side * 0.16))
        .accessibilityHidden(true)
    }
}

/// La cámara con la imagen de referencia: se iguala y se dispara. Tres fotos por vista, moviéndose un poco.
struct RequestScreen: View {
    @Environment(CaptureModel.self) private var model
    @State private var confirmLeave = false
    @State private var large = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let session = model.camera.captureSession {
                CameraPreview(session: session) { point in if !model.isLocked { model.camera.focus(at: point) } }.ignoresSafeArea()
            } else if let image = model.simulatedPreview {
                Image(decorative: image, scale: 1).resizable().scaledToFit().ignoresSafeArea()
            }
            if let c = model.requestCapture, let view = c.current {
                VStack(spacing: 12) {
                    card(c, view)
                    LensWarning()
                    if model.messageIsWarning, let message = model.message {
                        Text(message).font(.footnote.weight(.medium)).foregroundStyle(.yellow).multilineTextAlignment(.center)
                            .padding(.horizontal, 14).padding(.vertical, 8).glassEffect(in: .capsule)
                    }
                    Spacer()
                    Text(hint(c)).font(.headline).multilineTextAlignment(.center)
                        .padding(.horizontal, 18).padding(.vertical, 10).glassEffect(in: .capsule)
                        .contentTransition(.opacity).animation(.default, value: c.shots)
                    controls(c)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
            }
        }
        .confirmationDialog("¿Dejarlo para luego?", isPresented: $confirmLeave, titleVisibility: .visible) {
            if model.shotCount > 0 { Button("Enviar las \(model.shotCount) que hay") { model.finishRequestedPhotos() } }
            Button(model.shotCount > 0 ? "Descartarlas y dejarlo" : "Dejarlo para luego", role: .destructive) { model.leaveRequestedPhotos() }
        }
        .onCameraCaptureEvent(isEnabled: model.cameraConfig != nil, defaultSoundDisabled: true) { event in
            if event.phase == .ended { Task { await model.captureFromHardwareButton() } }
        }
    }

    private func card(_ c: RequestCapture, _ view: PhotoRequest.View) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Button { withAnimation(.snappy) { large.toggle() } } label: { ReferenceImage(image: c.image, side: large ? 220 : 104) }
                .buttonStyle(.plain)
                .accessibilityLabel("Cómo se tiene que ver")
                .accessibilityHint("Toca para verla más grande")
            VStack(alignment: .leading, spacing: 4) {
                Text("Vista \(c.view + 1) de \(c.request.views.count)").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                Text(view.title).font(.headline)
                if let how = view.how { Text(how).font(.subheadline) }
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .glassEffect(in: RoundedRectangle(cornerRadius: 26))
    }

    private func hint(_ c: RequestCapture) -> String {
        switch c.shots {
        case 0: "Que se vea como en la imagen"
        case 1: "Un paso a la izquierda y otra"
        default: "Ahora hacia la derecha y la última"
        }
    }

    private func controls(_ c: RequestCapture) -> some View {
        HStack {
            Button { if model.shotCount > 0 { confirmLeave = true } else { model.leaveRequestedPhotos() } } label: { Image(systemName: "xmark") }
                .buttonStyle(.glass).buttonBorderShape(.circle).controlSize(.large)
                .accessibilityLabel("Dejarlo para luego")
            Spacer()
            Button { Task { await model.capture() } } label: {
                ZStack {
                    Circle().fill(.white).frame(width: 72, height: 72)
                    Circle().stroke(.black.opacity(0.35), lineWidth: 2).frame(width: 62, height: 62)
                    // Un tramo por cada foto de esta vista.
                    ForEach(0..<PhotoRequest.shotsPerView, id: \.self) { i in
                        let part = 1 / CGFloat(PhotoRequest.shotsPerView)
                        Circle().trim(from: CGFloat(i) * part + 0.015, to: CGFloat(i + 1) * part - 0.015)
                            .stroke(i < c.shots ? Color.green : .white.opacity(0.4), style: StrokeStyle(lineWidth: 5, lineCap: .round))
                            .rotationEffect(.degrees(-90)).frame(width: 86, height: 86)
                    }
                    if model.isCapturing { ProgressView().tint(.black) }
                }
            }
            .buttonStyle(.plain)
            .disabled(model.isCapturing || model.cameraConfig == nil)
            .accessibilityLabel("Disparar, foto \(c.shots + 1) de \(PhotoRequest.shotsPerView)")
            .accessibilityHint("También disparan los botones de volumen")
            Spacer()
            Button("Saltar") { model.skipRequestedView() }
                .buttonStyle(.glass).controlSize(.large)
                .disabled(model.isCapturing)
                .accessibilityHint("Pasa a la vista siguiente")
        }
    }
}
