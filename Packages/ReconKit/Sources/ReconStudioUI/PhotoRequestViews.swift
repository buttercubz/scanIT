import AppKit
import ReconEngine
import ScanCore
import SwiftUI

// Fotos que faltan: se piden al iPhone (la IA, o el usuario desde el diagnóstico), y al llegar se suman al escaneo.

extension StudioModel {
    /// Pide al iPhone lo que el diagnóstico echa en falta.
    func requestPhotos(_ item: SessionItem, zones: [PhotoRequests.Spot]) {
        guard !zones.isEmpty, !preparingPhotoRequest else { return }
        preparingPhotoRequest = true
        let folder = item.folder
        Task {
            do {
                let request = try await Task.detached(priority: .userInitiated) {
                    let context = try Diagnostics.run(folder: folder, renderImages: false)
                    let views = PhotoRequests.views(for: zones)
                    let marks = Dictionary(uniqueKeysWithValues: zip(views, zones).map { ($0.id, $1.center) })
                    return try PhotoRequests.create(context: context, views: views, marks: marks, author: "", reason: "En las fotos que hay no se ve bien")
                }.value
                photoRequestChanged(request, for: item)
            } catch {
                say("No se pudieron pedir las fotos: \(error.localizedDescription)")
            }
            preparingPhotoRequest = false
        }
    }

    func cancelPhotoRequest(_ item: SessionItem) {
        guard let r = photoRequests[item.id] else { return }
        PhotoRequest.update(item.folder, id: r.id) { $0.status = .cancelled }
        photoRequests[item.id] = PhotoRequest.load(item.folder)
    }

    /// Hay una petición nueva (o cambió) en la carpeta de un escaneo.
    func photoRequestChanged(_ request: PhotoRequest, for item: SessionItem) {
        let isNew = photoRequests[item.id]?.id != request.id
        photoRequests[item.id] = request
        guard isNew, request.status == .waiting else { return }
        let who = request.author.isEmpty ? "Faltan" : "\(request.author) pide", n = request.views.count
        let phone = live?.isConnected == true
        say("\(who) \(n) \(n == 1 ? "vista" : "vistas") de «\(item.manifest.name)»" + (phone ? ": ya están en el iPhone" : ": abre scanIT en el iPhone"),
            actionTitle: item.id == selectedID ? nil : "Abrir", action: item.id == selectedID ? nil : .openSession(item.id))
        deliverPhotoRequests()
    }

    /// Manda al iPhone conectado lo que siga pendiente. Se repite en cada conexión: el iPhone reconoce las que ya tiene.
    func deliverPhotoRequests() {
        guard let server, live?.isConnected == true else { return }
        for item in sessions {
            guard let r = photoRequests[item.id], r.status == .waiting, !deliveredPhotoRequests.contains(r.id) else { continue }
            deliveredPhotoRequests.insert(r.id)
            let images = r.images(item.folder), folder = item.folder
            Task {
                guard await server.send(r, images: images) > 0 else {
                    deliveredPhotoRequests.remove(r.id)
                    return
                }
                if let sent = PhotoRequest.update(folder, id: r.id, { $0.sentAt = Date() }) { photoRequests[item.id] = sent }
            }
        }
    }

    /// Lo que cuenta el iPhone de las fotos pedidas.
    func photoRequestProgress(_ state: LiveCaptureState) {
        for (id, r) in photoRequests where r.status == .waiting {
            guard let item = sessions.first(where: { $0.id == id }) else { continue }
            if state.photoRequestDeclined == r.id {
                photoRequests[id] = PhotoRequest.update(item.folder, id: r.id) { $0.status = .declined } ?? PhotoRequest.load(item.folder)
                say("En el iPhone se ha dicho que ahora no a las fotos de «\(item.manifest.name)»")
            } else if state.photoRequest == r.id, let n = state.photoRequestShots, n != r.shotsDone {
                photoRequests[id] = PhotoRequest.update(item.folder, id: r.id) { $0.shotsDone = n } ?? PhotoRequest.load(item.folder)
            }
        }
    }

    /// Suma las fotos que han llegado a su escaneo y lo vuelve a procesar. Con ese escaneo procesándose se espera: cambiarle las
    /// fotos a mitad mezclaría unas y otras.
    func mergeRequestedPhotos() {
        for source in arrivedPhotos {
            guard let target = (try? source.readManifest())?.complements, let item = sessions.first(where: { $0.manifest.sessionID == target }) else {
                arrivedPhotos.remove(source)
                continue
            }
            guard !isQueuedOrProcessing(item.id), runningSessionID != item.id else { continue }
            arrivedPhotos.remove(source)
            let root = sessionsRoot
            Task {
                do {
                    guard let got = try await Task.detached(priority: .userInitiated, operation: { try PhotoRequests.receive(source, root: root) }).value else { return }
                    photoRequests[item.id] = PhotoRequest.load(item.folder)
                    refresh(item.id)
                    ai.invalidate(folder: item.folder)
                    say("\(got.added) fotos más para «\(item.manifest.name)»: se vuelve a procesar", actionTitle: item.id == selectedID ? nil : "Abrir",
                        action: item.id == selectedID ? nil : .openSession(item.id))
                    process(item.id)
                } catch {
                    say("No se pudieron sumar las fotos nuevas a «\(item.manifest.name)»: \(error.localizedDescription)")
                }
            }
        }
    }
}

/// En el panel de la IA: qué se ha pedido y cómo va.
struct PhotoRequestSection: View {
    @Environment(StudioModel.self) private var model
    let item: StudioModel.SessionItem
    let request: PhotoRequest

    var body: some View {
        Section {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: icon).font(.title3).foregroundStyle(request.status == .waiting ? Color.accentColor : .secondary)
                    .symbolEffect(.pulse, isActive: request.status == .waiting).frame(width: 22)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.callout.weight(.medium))
                    if !request.reason.isEmpty { Text(request.reason).font(.caption).foregroundStyle(.secondary) }
                    if request.status == .waiting, let n = request.shotsDone, n > 0 {
                        ProgressView(value: Double(min(n, request.shotsWanted)), total: Double(request.shotsWanted)).accessibilityLabel("Fotos hechas")
                    }
                }
                Spacer(minLength: 4)
                if request.status == .waiting {
                    Button("Cancelar") { model.cancelPhotoRequest(item) }.controlSize(.small)
                }
            }
            if request.status == .waiting {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: 8) {
                        ForEach(request.views) { v in
                            VStack(spacing: 3) {
                                DiskImage(url: PhotoRequest.imagesDirectory(item.folder).appending(path: "\(v.id).jpg")).frame(width: 84, height: 84).clipShape(.rect(cornerRadius: 8))
                                Text(v.title).font(.caption2).lineLimit(2).multilineTextAlignment(.center).frame(width: 84)
                            }
                            .help(v.how ?? v.title)
                        }
                    }
                }
            }
        } header: { Text("Fotos que faltan") } footer: {
            if request.status == .waiting { Text("En el iPhone, con scanIT abierto y enlazado, sale un aviso con cada vista. Al hacerlas se suman a este escaneo y se vuelve a procesar.") }
        }
    }

    private var icon: String {
        switch request.status {
        case .waiting: "iphone.gen3.radiowaves.left.and.right"
        case .received: "checkmark.circle"
        case .declined, .cancelled: "xmark.circle"
        }
    }

    private var title: String {
        switch request.status {
        case .waiting:
            if let n = request.shotsDone, n > 0 { "Haciendo las fotos: \(n) de \(request.shotsWanted)" }
            else if request.sentAt != nil, model.live?.isConnected == true { "En el iPhone, esperando a que las hagas" }
            else { "Abre scanIT en el iPhone" }
        case .received: "Añadidas \(request.added ?? 0) fotos"
        case .declined: "En el iPhone se dijo que ahora no"
        case .cancelled: "Canceladas"
        }
    }
}
