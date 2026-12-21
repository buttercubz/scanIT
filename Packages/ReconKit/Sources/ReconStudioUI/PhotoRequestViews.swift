import AppKit
import ReconEngine
import ScanCore
import SwiftUI

// Missing photos: they are requested from the iPhone (by the AI, or by the user from the diagnosis), and when they arrive
// they are added to the scan.

extension StudioModel {
    /// Asks the iPhone for what the diagnosis finds missing, or for the face the part rested on (`nil`).
    func requestPhotos(_ item: SessionItem, zones: [PhotoRequests.Spot]?) {
        guard zones?.isEmpty != true, !preparingPhotoRequest else { return }
        preparingPhotoRequest = true
        let folder = item.folder
        Task {
            do {
                let request = try await Task.detached(priority: .userInitiated) {
                    let context = try Diagnostics.run(folder: folder, renderImages: false)
                    let zones = zones ?? [PhotoRequests.underside(context.report)]
                    let views = PhotoRequests.views(for: zones)
                    let marks = Dictionary(uniqueKeysWithValues: zip(views, zones).map { ($0.id, $1.center) })
                    return try PhotoRequests.create(context: context, views: views, marks: marks, author: "", reason: "Not clearly visible in the existing photos")
                }.value
                photoRequestChanged(request, for: item)
            } catch {
                say("Could not request the photos: \(error.localizedDescription)")
            }
            preparingPhotoRequest = false
        }
    }

    func cancelPhotoRequest(_ item: SessionItem) {
        guard let r = photoRequests[item.id] else { return }
        PhotoRequest.update(item.folder, id: r.id) { $0.status = .cancelled }
        photoRequests[item.id] = PhotoRequest.load(item.folder)
    }

    /// There is a new (or changed) request in a scan's folder.
    func photoRequestChanged(_ request: PhotoRequest, for item: SessionItem) {
        let isNew = photoRequests[item.id]?.id != request.id
        photoRequests[item.id] = request
        guard isNew, request.status == .waiting else { return }
        let who = request.author.isEmpty ? "Missing" : "\(request.author) requests", n = request.views.count
        let phone = live?.isConnected == true
        say("\(who) \(n) \(n == 1 ? "view" : "views") of “\(item.manifest.name)”" + (phone ? ": they are already on the iPhone" : ": open scanIT on the iPhone"),
            actionTitle: item.id == selectedID ? nil : "Open", action: item.id == selectedID ? nil : .openSession(item.id))
        deliverPhotoRequests()
    }

    /// Sends whatever is still pending to the connected iPhone. Repeated on every connection: the iPhone recognizes the
    /// ones it already has.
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

    /// What the iPhone reports about the requested photos.
    func photoRequestProgress(_ state: LiveCaptureState) {
        for (id, r) in photoRequests where r.status == .waiting {
            guard let item = sessions.first(where: { $0.id == id }) else { continue }
            if state.photoRequestDeclined == r.id {
                photoRequests[id] = PhotoRequest.update(item.folder, id: r.id) { $0.status = .declined } ?? PhotoRequest.load(item.folder)
                say("The iPhone answered not now to the photos of “\(item.manifest.name)”")
            } else if state.photoRequest == r.id, let n = state.photoRequestShots, n != r.shotsDone {
                photoRequests[id] = PhotoRequest.update(item.folder, id: r.id) { $0.shotsDone = n } ?? PhotoRequest.load(item.folder)
            }
        }
    }

    /// Adds the photos that have arrived to their scan and processes it again. While that scan is processing, it waits:
    /// changing its photos midway would mix old and new.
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
                    say("\(got.added) more photos for “\(item.manifest.name)”: processing again", actionTitle: item.id == selectedID ? nil : "Open",
                        action: item.id == selectedID ? nil : .openSession(item.id))
                    process(item.id)
                } catch {
                    say("Could not add the new photos to “\(item.manifest.name)”: \(error.localizedDescription)")
                }
            }
        }
    }
}

/// In the AI panel: what has been requested and how it is going.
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
                        ProgressView(value: Double(min(n, request.shotsWanted)), total: Double(request.shotsWanted)).accessibilityLabel("Photos taken")
                    }
                }
                Spacer(minLength: 4)
                if request.status == .waiting {
                    Button("Cancel") { model.cancelPhotoRequest(item) }.controlSize(.small)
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
        } header: { Text("Missing photos") } footer: {
            if request.status == .waiting { Text("On the iPhone, with scanIT open and paired, a prompt appears for each view. As you take them, they are added to this scan and it is processed again.") }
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
            if let n = request.shotsDone, n > 0 { "Taking the photos: \(n) of \(request.shotsWanted)" }
            else if request.sentAt != nil, model.live?.isConnected == true { "On the iPhone, waiting for you to take them" }
            else { "Open scanIT on the iPhone" }
        case .received: "Added \(request.added ?? 0) photos"
        case .declined: "The iPhone answered not now"
        case .cancelled: "Cancelled"
        }
    }
}
