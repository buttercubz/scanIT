import ScanCore
import SwiftUI
import UIKit

// Missing photos of an already scanned part: the Mac asks for them (the AI, or the user from the diagnosis) with an image
// of how each one should look. They are taken with the normal camera, like a short scan that the Mac adds to its own.

/// How far along it is.
struct RequestCapture {
    var request: PhotoRequest
    var images: [UIImage?]
    var view = 0
    /// Photos taken of the current view.
    var shots = 0

    var current: PhotoRequest.View? { request.views.indices.contains(view) ? request.views[view] : nil }
    var image: UIImage? { images.indices.contains(view) ? images[view] : nil }

    /// One more photo: moves to the next view once this one has its own. `true` if the view changed.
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
    /// There are requested photos and nothing half done: they can be shown.
    var canTakeRequestedPhotos: Bool { photoOffer != nil && requestCapture == nil && (folder == nil || scanFinished) }

    /// A request arrives (the Mac repeats it on every connection until it is dealt with).
    func received(_ request: PhotoRequest, images: [Data]) {
        guard !answeredRequests.contains(request.id), requestCapture?.request.id != request.id else {
            pushState(force: true) // so the Mac knows it has already been done or declined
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

    /// A saved photo. When the view changes the distance is different: focus and light are measured again.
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

    /// Sends what has been done. With no photos, it is the same as leaving it for later.
    func finishRequestedPhotos() {
        guard let c = requestCapture else { return }
        guard shotCount > 0 else { leaveRequestedPhotos(); return }
        finishScan()
        // Whatever the Mac says from now on is about the whole part.
        lastFinished = (c.request.sessionID, c.request.sessionName)
        remember(answered: c.request.id)
        closeSession()
        requestCapture = nil
        Task { await applyStyle() }
        if case .connected = linkStatus {
            say("Photos sent: the Mac adds them to “\(c.request.sessionName)” and processes it again")
        } else {
            say("Photos saved: they will be sent to the Mac as soon as it is in sight")
        }
    }

    /// Leaves them for later: what was done is discarded and the notice comes back.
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

/// Small notice, to open the request whenever you like.
struct PhotoRequestPill: View {
    @Environment(CaptureModel.self) private var model
    @Binding var sheet: AppSheet?

    var body: some View {
        if model.canTakeRequestedPhotos, let n = model.photoOffer?.request.views.count {
            Button { sheet = .photoRequest } label: {
                Label(n == 1 ? "1 view of a part is missing" : "\(n) views of a part are missing", systemImage: "camera.badge.ellipsis").font(.footnote.weight(.semibold))
            }
            .buttonStyle(.glassProminent)
            .accessibilityHint("The Mac asks for them to complete a scan")
        }
    }
}

/// What is being asked for and why.
struct PhotoRequestSheet: View {
    @Environment(CaptureModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            if let offer = model.photoOffer {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        Text((offer.request.author.isEmpty ? "The Mac" : offer.request.author) + " needs a better look at “\(offer.request.sessionName)”.")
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
                        Label("Put the part on the table, in good light. It doesn't need to be the way it was the first day.", systemImage: "lightbulb").font(.footnote).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
                }
                .safeAreaInset(edge: .bottom) {
                    VStack(spacing: 10) {
                        Button { dismiss(); model.startRequestedPhotos() } label: {
                            Label("Take the \(offer.request.shotsWanted) photos", systemImage: "camera").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.glassProminent).controlSize(.large)
                        Button("Don't take them", role: .destructive) { model.declineRequestedPhotos(); dismiss() }.buttonStyle(.glass)
                    }
                    .padding()
                    .background(.bar)
                }
                .navigationTitle("Missing photos")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Later") { dismiss() } } }
            } else {
                ContentUnavailableView("No longer needed", systemImage: "checkmark.circle")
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

/// The camera with the reference image: match it and shoot. Three photos per view, moving a little.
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
        .confirmationDialog("Leave it for later?", isPresented: $confirmLeave, titleVisibility: .visible) {
            if model.shotCount > 0 { Button("Send the \(model.shotCount) taken") { model.finishRequestedPhotos() } }
            Button(model.shotCount > 0 ? "Discard them and quit" : "Leave it for later", role: .destructive) { model.leaveRequestedPhotos() }
        }
        .onCameraCaptureEvent(isEnabled: model.cameraConfig != nil, defaultSoundDisabled: true) { event in
            if event.phase == .ended { Task { await model.captureFromHardwareButton() } }
        }
    }

    private func card(_ c: RequestCapture, _ view: PhotoRequest.View) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Button { withAnimation(.snappy) { large.toggle() } } label: { ReferenceImage(image: c.image, side: large ? 220 : 104) }
                .buttonStyle(.plain)
                .accessibilityLabel("How it should look")
                .accessibilityHint("Tap to see it larger")
            VStack(alignment: .leading, spacing: 4) {
                Text("View \(c.view + 1) of \(c.request.views.count)").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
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
        case 0: "Make it look like the image"
        case 1: "One step to the left and another"
        default: "Now to the right for the last one"
        }
    }

    private func controls(_ c: RequestCapture) -> some View {
        HStack {
            Button { if model.shotCount > 0 { confirmLeave = true } else { model.leaveRequestedPhotos() } } label: { Image(systemName: "xmark") }
                .buttonStyle(.glass).buttonBorderShape(.circle).controlSize(.large)
                .accessibilityLabel("Leave it for later")
            Spacer()
            Button { Task { await model.capture() } } label: {
                ZStack {
                    Circle().fill(.white).frame(width: 72, height: 72)
                    Circle().stroke(.black.opacity(0.35), lineWidth: 2).frame(width: 62, height: 62)
                    // One segment for each photo of this view.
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
            .accessibilityLabel("Shoot, photo \(c.shots + 1) of \(PhotoRequest.shotsPerView)")
            .accessibilityHint("The volume buttons also shoot")
            Spacer()
            Button("Skip") { model.skipRequestedView() }
                .buttonStyle(.glass).controlSize(.large)
                .disabled(model.isCapturing)
                .accessibilityHint("Moves to the next view")
        }
    }
}
