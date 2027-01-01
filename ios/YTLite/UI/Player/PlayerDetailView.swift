import SwiftUI
import AVKit
import UIKit

private enum PlayerTab: String, CaseIterable {
    case upNext
    // Lyrics tab temporarily hidden.
    case related

    var title: String {
        switch self {
        case .upNext: return L("player.up_next")
        case .related: return L("player.related")
        }
    }
}

private enum PlayerListSort: String, CaseIterable {
    case original
    case titleAsc
    case titleDesc
    case artistAsc

    var title: String {
        switch self {
        case .original: return "Original order"
        case .titleAsc: return L("library.sort.title_asc")
        case .titleDesc: return L("library.sort.title_desc")
        case .artistAsc: return "Artist A–Z"
        }
    }
}

struct AirPlayRoutePicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.prioritizesVideoDevices = true
        picker.tintColor = .white
        picker.activeTintColor = .systemOrange
        return picker
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {
        uiView.tintColor = .white
        uiView.activeTintColor = .systemOrange
    }
}

/// Audio-mode canvas: a spinning record and a tonearm. It only reads play state.
struct AudioVinylStage: View {
    let coverURL: URL?
    let isPlaying: Bool
    var showsTonearm = true
    /// Player detail passes the track id so a song change can swap the record.
    var trackID: String? = nil
    var animatesTrackChange = false

    @State private var shownTrackID: String?
    @State private var shownCover: URL?
    @State private var armLifted = false
    @State private var swapTask: Task<Void, Never>?
    /// Cover for the track that is about to land. The URL can arrive after the id.
    @State private var incomingTrackID: String?
    @State private var incomingCover: URL?
    /// Bumped when the prepared disc should slide in. The slide itself runs on the layer.
    @State private var swapID = 0

    var body: some View {
        GeometryReader { geo in
            let widthFactor: CGFloat = showsTonearm ? 0.62 : 0.92
            let side = min(geo.size.width * widthFactor, geo.size.height * 0.86)
            let discPlaying = isPlaying && !armLifted
            ZStack {
                if animatesTrackChange {
                    AudioVinylSwapHostView(
                        coverURL: shownTrackID == nil ? coverURL : shownCover,
                        preparedCoverURL: incomingCover,
                        preparing: incomingTrackID != nil,
                        isPlaying: discPlaying,
                        swapID: swapID,
                        discSide: side
                    )
                } else {
                    AudioVinylDisc(
                        coverURL: shownTrackID == nil ? coverURL : shownCover,
                        isPlaying: discPlaying
                    )
                    .frame(width: side, height: side)
                }
                if showsTonearm {
                    AudioVinylTonearm(isPlaying: discPlaying, discSide: side)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .onAppear {
                shownTrackID = trackID
                shownCover = coverURL
                incomingTrackID = nil
                incomingCover = nil
                armLifted = false
                prefetchCover(coverURL)
            }
            .onChange(of: trackID) { _, newID in
                handleTrackChange(newID)
            }
            .onChange(of: coverURL) { _, url in
                // The new cover can arrive after the track id. Same song, no second swap.
                if !animatesTrackChange || shownTrackID == nil || trackID == shownTrackID {
                    shownCover = url
                }
                if trackID == incomingTrackID {
                    incomingCover = url
                    prefetchCover(url)
                }
            }
            .onDisappear {
                swapTask?.cancel()
                swapTask = nil
                armLifted = false
            }
        }
    }

    private func handleTrackChange(_ newID: String?) {
        guard animatesTrackChange else {
            shownTrackID = newID
            shownCover = coverURL
            return
        }
        guard let newID, newID != shownTrackID else { return }
        guard shownTrackID != nil else {
            shownTrackID = newID
            shownCover = coverURL
            prefetchCover(coverURL)
            return
        }
        incomingTrackID = newID
        incomingCover = coverURL
        prefetchCover(coverURL)
        beginSwap(to: newID)
    }

    private func prefetchCover(_ url: URL?) {
        guard let url else { return }
        Task {
            _ = await ImageStore.shared.image(for: url, maxPixelSize: 640)
        }
    }

    private func beginSwap(to newID: String) {
        swapTask?.cancel()
        swapTask = Task { @MainActor in
            armLifted = true
            // The spare disc is drawn while the arm lifts, so the slide does not start on a blank frame.
            try? await Task.sleep(nanoseconds: 340_000_000)
            guard !Task.isCancelled else { return }
            // Use the cover that arrived during the lift, not the URL captured at skip time.
            shownCover = incomingCover ?? coverURL
            shownTrackID = newID
            swapID += 1
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled else { return }
            incomingTrackID = nil
            armLifted = false
        }
    }
}

/// Two records stay mounted. The next cover is drawn during the arm lift, then Core Animation slides them.
private struct AudioVinylSwapHostView: UIViewRepresentable {
    let coverURL: URL?
    let preparedCoverURL: URL?
    let preparing: Bool
    let isPlaying: Bool
    let swapID: Int
    let discSide: CGFloat

    func makeUIView(context: Context) -> AudioVinylSwapHost {
        let host = AudioVinylSwapHost()
        host.discSide = discSide
        host.sync(
            cover: coverURL,
            prepared: preparedCoverURL,
            preparing: preparing,
            isPlaying: isPlaying,
            swapID: swapID
        )
        return host
    }

    func updateUIView(_ uiView: AudioVinylSwapHost, context: Context) {
        uiView.discSide = discSide
        uiView.sync(
            cover: coverURL,
            prepared: preparedCoverURL,
            preparing: preparing,
            isPlaying: isPlaying,
            swapID: swapID
        )
    }
}

private final class AudioVinylSwapHost: UIView {
    var discSide: CGFloat = 0 {
        didSet {
            guard discSide != oldValue else { return }
            setNeedsLayout()
        }
    }

    private let slotA = VinylDiscSlot()
    private let slotB = VinylDiscSlot()
    private var frontIsA = true
    private var animating = false
    private var preparing = false
    private var primed = false
    private var lastSwapID = 0
    private var slideGeneration = 0
    private var frontCover: URL?
    private var parkedCover: URL?
    private var playing = false

    private var front: VinylDiscSlot { frontIsA ? slotA : slotB }
    private var parked: VinylDiscSlot { frontIsA ? slotB : slotA }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        clipsToBounds = false
        isUserInteractionEnabled = false
        addSubview(slotA)
        addSubview(slotB)
        parked.alpha = 0
    }

    required init?(coder: NSCoder) { nil }

    func sync(cover: URL?, prepared: URL?, preparing: Bool, isPlaying: Bool, swapID: Int) {
        self.preparing = preparing
        playing = isPlaying
        if !primed {
            primed = true
            lastSwapID = swapID
            frontCover = cover
            front.setCover(cover)
        } else if swapID != lastSwapID {
            lastSwapID = swapID
            if animating { finishSlide() }
            let next = prepared ?? cover
            parkedCover = next
            parked.setCover(next)
            parked.setPlaying(false)
            startSlide()
            return
        }
        if animating {
            // A late cover belongs on the disc that is sliding in.
            if parkedCover != cover {
                parkedCover = cover
                parked.setCover(cover)
            }
            front.setPlaying(false)
            return
        }
        if frontCover != cover {
            frontCover = cover
            front.setCover(cover)
        }
        front.setPlaying(isPlaying)
        if preparing {
            if parkedCover != prepared {
                parkedCover = prepared
                parked.setCover(prepared)
            }
            parked.setPlaying(false)
            parked.alpha = 0
        } else {
            parked.alpha = 0
        }
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard !animating else { return }
        let side = discSide > 1 ? discSide : min(bounds.width, bounds.height)
        let frame = CGRect(
            x: (bounds.width - side) / 2,
            y: (bounds.height - side) / 2,
            width: side,
            height: side
        )
        front.bounds = CGRect(origin: .zero, size: frame.size)
        front.center = CGPoint(x: frame.midX, y: frame.midY)
        front.transform = .identity
        front.alpha = 1
        parked.bounds = front.bounds
        parked.center = front.center
        parked.transform = CGAffineTransform(translationX: side * 1.15, y: 0)
        parked.alpha = 0
    }

    private func startSlide() {
        layoutIfNeeded()
        slideGeneration += 1
        let generation = slideGeneration
        animating = true
        front.setPlaying(false)
        let travel = (discSide > 1 ? discSide : front.bounds.width) * 1.15
        parked.transform = CGAffineTransform(translationX: travel, y: 0)
        parked.alpha = 0
        front.transform = .identity
        front.alpha = 1

        let duration: CFTimeInterval = 0.48
        let timing = CAMediaTimingFunction(name: .easeInEaseOut)
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            guard let self, self.slideGeneration == generation else { return }
            self.finishSlide()
        }
        animate(front, translation: -travel, opacity: 0, duration: duration, timing: timing)
        animate(parked, translation: 0, opacity: 1, duration: duration, timing: timing)
        CATransaction.commit()

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        front.transform = CGAffineTransform(translationX: -travel, y: 0)
        front.alpha = 0
        parked.transform = .identity
        parked.alpha = 1
        CATransaction.commit()
    }

    private func animate(
        _ slot: VinylDiscSlot,
        translation: CGFloat,
        opacity: Float,
        duration: CFTimeInterval,
        timing: CAMediaTimingFunction
    ) {
        let move = CABasicAnimation(keyPath: "transform.translation.x")
        move.fromValue = slot.layer.presentation()?.value(forKeyPath: "transform.translation.x") ?? slot.transform.tx
        move.toValue = translation
        move.duration = duration
        move.timingFunction = timing

        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = slot.layer.presentation()?.opacity ?? Float(slot.alpha)
        fade.toValue = opacity
        fade.duration = duration
        fade.timingFunction = timing

        slot.layer.add(move, forKey: "swapMove")
        slot.layer.add(fade, forKey: "swapFade")
    }

    private func finishSlide() {
        guard animating else { return }
        front.layer.removeAnimation(forKey: "swapMove")
        front.layer.removeAnimation(forKey: "swapFade")
        parked.layer.removeAnimation(forKey: "swapMove")
        parked.layer.removeAnimation(forKey: "swapFade")
        frontIsA.toggle()
        frontCover = parkedCover
        animating = false
        front.setPlaying(playing)
        setNeedsLayout()
        layoutIfNeeded()
    }
}

/// One record: the face spins, the gloss stays still, and the shadow is a layer path.
private final class VinylDiscSlot: UIView {
    private let spin = AudioVinylSpinHost()
    private let gloss = CALayer()
    private var cover: URL?
    private var coverSet = false
    private var glossSide: CGFloat = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isUserInteractionEnabled = false
        clipsToBounds = false
        addSubview(spin)
        // Screen blend has to sit above the spinning face, not inside its own hosting view.
        gloss.compositingFilter = "screenBlendMode"
        layer.addSublayer(gloss)
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.45
        layer.shadowRadius = 18
        layer.shadowOffset = CGSize(width: 0, height: 8)
    }

    required init?(coder: NSCoder) { nil }

    func setCover(_ url: URL?) {
        guard !coverSet || cover != url else { return }
        coverSet = true
        cover = url
        spin.setCover(url)
    }

    func setPlaying(_ playing: Bool) {
        spin.setPlaying(playing)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        spin.frame = bounds
        gloss.frame = bounds
        layer.shadowPath = UIBezierPath(ovalIn: bounds).cgPath
        let side = min(bounds.width, bounds.height)
        guard side > 1, abs(side - glossSide) > 0.5 else { return }
        glossSide = side
        gloss.contents = Self.glossImage(side: side, scale: traitCollection.displayScale)?.cgImage
    }

    private static func glossImage(side: CGFloat, scale: CGFloat) -> UIImage? {
        let renderer = ImageRenderer(
            content: Circle()
                .fill(
                    AngularGradient(
                        colors: [
                            Color.white.opacity(0.16),
                            Color.white.opacity(0.02),
                            Color.clear,
                            Color.white.opacity(0.08),
                            Color.clear,
                        ],
                        center: .center
                    )
                )
                .frame(width: side, height: side)
        )
        renderer.scale = scale
        return renderer.uiImage
    }
}

private struct AudioVinylGloss: View {
    var body: some View {
        Circle()
            .fill(
                AngularGradient(
                    colors: [
                        Color.white.opacity(0.16),
                        Color.white.opacity(0.02),
                        Color.clear,
                        Color.white.opacity(0.08),
                        Color.clear,
                    ],
                    center: .center
                )
            )
            .blendMode(.screen)
            .allowsHitTesting(false)
    }
}

private struct AudioVinylDisc: View {
    let coverURL: URL?
    let isPlaying: Bool

    var body: some View {
        AudioVinylSpinHostView(coverURL: coverURL, isPlaying: isPlaying)
        .overlay { AudioVinylGloss() }
        .shadow(color: Color.black.opacity(0.45), radius: 18, y: 8)
    }
}

/// Spins the disc with a layer animation so SwiftUI is not redrawn every frame.
private struct AudioVinylSpinHostView: UIViewRepresentable {
    let coverURL: URL?
    let isPlaying: Bool

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> AudioVinylSpinHost {
        let host = AudioVinylSpinHost()
        context.coordinator.coverURL = coverURL
        host.setCover(coverURL)
        host.setPlaying(isPlaying)
        return host
    }

    func updateUIView(_ uiView: AudioVinylSpinHost, context: Context) {
        if context.coordinator.coverURL != coverURL {
            context.coordinator.coverURL = coverURL
            uiView.setCover(coverURL)
        }
        uiView.setPlaying(isPlaying)
    }

    final class Coordinator {
        var coverURL: URL?
    }
}

private final class AudioVinylSpinHost: UIView {
    /// 16.5 revolutions per minute.
    private static let period: CFTimeInterval = 60 / 16.5
    private let hosting = UIHostingController(rootView: AnyView(EmptyView()))
    private var playing = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        hosting.view.backgroundColor = .clear
        hosting.view.translatesAutoresizingMaskIntoConstraints = false
        addSubview(hosting.view)
        NSLayoutConstraint.activate([
            hosting.view.leadingAnchor.constraint(equalTo: leadingAnchor),
            hosting.view.trailingAnchor.constraint(equalTo: trailingAnchor),
            hosting.view.topAnchor.constraint(equalTo: topAnchor),
            hosting.view.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    required init?(coder: NSCoder) { nil }

    func setCover(_ url: URL?) {
        hosting.rootView = AnyView(AudioVinylFace(coverURL: url))
    }

    func setPlaying(_ playing: Bool) {
        guard playing != self.playing else { return }
        self.playing = playing
        if playing {
            resumeSpin()
        } else {
            pauseSpin()
        }
    }

    private func resumeSpin() {
        if layer.animation(forKey: "spin") == nil {
            let current = layer.presentation()?.value(forKeyPath: "transform.rotation.z") as? CGFloat ?? 0
            let anim = CABasicAnimation(keyPath: "transform.rotation.z")
            anim.fromValue = current
            anim.toValue = current + .pi * 2
            anim.duration = Self.period
            anim.repeatCount = .infinity
            anim.isRemovedOnCompletion = false
            layer.add(anim, forKey: "spin")
        }
        let paused = layer.timeOffset
        layer.speed = 1
        layer.timeOffset = 0
        layer.beginTime = 0
        layer.beginTime = layer.convertTime(CACurrentMediaTime(), from: nil) - paused
    }

    private func pauseSpin() {
        let paused = layer.convertTime(CACurrentMediaTime(), from: nil)
        layer.speed = 0
        layer.timeOffset = paused
    }
}

/// Grooves, cover, and disc body rasterized once. Rotation is applied by the parent.
private struct AudioVinylFace: View {
    let coverURL: URL?

    var body: some View {
        ZStack {
            // Grooves stay rasterized. The cover is loaded after the first frame,
            // so it stays outside the raster or a saved photo never replaces the blank label.
            ZStack {
                Circle()
                    .fill(Color.black)
                AudioVinylGrooves()
            }
            .drawingGroup(opaque: false)
            coverLabel
            Circle()
                .fill(Color.black)
                .frame(width: 8, height: 8)
            Circle()
                .strokeBorder(Color.white.opacity(0.22), lineWidth: 1)
        }
    }

    private var coverLabel: some View {
        GeometryReader { geo in
            let side = min(geo.size.width, geo.size.height)
            // Slightly past the inner groove so the round photo covers the whole label.
            VinylCenterCover(url: coverURL, diameter: AudioVinylLabel.diameter(discSide: side))
                .position(x: geo.size.width / 2, y: geo.size.height / 2)
        }
    }
}

/// Center cover. The bitmap is cropped to a circle so the label stays round while the disc spins.
private struct VinylCenterCover: View {
    let url: URL?
    let diameter: CGFloat

    @Environment(\.displayScale) private var displayScale
    @State private var circle: UIImage?
    @State private var circleKey = ""

    var body: some View {
        Group {
            if let image = labelImage {
                Image(uiImage: image)
                    .resizable()
                    .interpolation(.high)
            } else {
                YTLiteColor.surfaceVariant
            }
        }
        .frame(width: diameter, height: diameter)
        .clipShape(Circle())
        .overlay {
            Circle().strokeBorder(Color.white.opacity(0.35), lineWidth: 1)
        }
        .task(id: taskId) {
            guard diameter > 1 else { return }
            await load()
        }
    }

    /// Paint a cover that is already in memory on the first frame, instead of a gray label.
    private var labelImage: UIImage? {
        if circleKey == taskId, let circle { return circle }
        return Self.savedCircle(url: url, pixels: pixelBudget)
    }

    private var pixelBudget: Int {
        max(1, Int(diameter * displayScale))
    }

    private var taskId: String {
        "\(url?.absoluteString ?? "")|\(pixelBudget)"
    }

    private func load() async {
        guard let url else {
            circle = nil
            circleKey = taskId
            return
        }
        let pixels = pixelBudget
        if let ready = Self.savedCircle(url: url, pixels: pixels) {
            circle = ready
            circleKey = taskId
        }
        // 640 matches Now Playing and the prefetch, so a weak network downloads the cover once.
        let fetchPixels = 640
        if ImageStore.shared.memoryHit(url, maxPixelSize: fetchPixels) != nil,
           let ready = Self.savedCircle(url: url, pixels: pixels) {
            circle = ready
            circleKey = taskId
            return
        }
        for attempt in 0..<5 {
            let loaded = await ImageStore.shared.image(for: url, maxPixelSize: fetchPixels)
            guard !Task.isCancelled else { return }
            if let loaded {
                let cropped = Self.centerCircle(loaded)
                Self.storeCircle(cropped, url: url, pixels: pixels)
                circle = cropped
                circleKey = taskId
                return
            }
            if attempt < 4 {
                try? await Task.sleep(nanoseconds: UInt64(800_000_000 * (attempt + 1)))
            }
        }
    }

    private static let circleSave: NSCache<NSString, UIImage> = {
        let save = NSCache<NSString, UIImage>()
        save.countLimit = 48
        return save
    }()

    private static func circleSaveKey(url: URL, pixels: Int) -> NSString {
        "\(url.absoluteString)|\(pixels)" as NSString
    }

    private static func savedCircle(url: URL?, pixels: Int) -> UIImage? {
        guard let url, pixels > 1 else { return nil }
        let key = circleSaveKey(url: url, pixels: pixels)
        if let hit = circleSave.object(forKey: key) { return hit }
        // Local cover files are already on disk. Decode them now so the label is not blank.
        let raw = ImageStore.shared.memoryImage(for: url, maxPixelSize: pixels)
            ?? (url.isFileURL ? ImageStore.shared.syncImage(for: url, maxPixelSize: pixels) : nil)
        guard let raw else { return nil }
        let cropped = centerCircle(raw)
        circleSave.setObject(cropped, forKey: key)
        return cropped
    }

    private static func storeCircle(_ image: UIImage, url: URL, pixels: Int) {
        circleSave.setObject(image, forKey: circleSaveKey(url: url, pixels: pixels))
    }

    /// Center-crop to a square, then clear everything outside the circle.
    private static func centerCircle(_ image: UIImage) -> UIImage {
        let edge = min(image.size.width, image.size.height)
        let format = UIGraphicsImageRendererFormat()
        format.scale = image.scale
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: edge, height: edge), format: format)
        return renderer.image { rendererContext in
            let rect = CGRect(x: 0, y: 0, width: edge, height: edge)
            rendererContext.cgContext.addEllipse(in: rect)
            rendererContext.cgContext.clip()
            let origin = CGPoint(
                x: (edge - image.size.width) / 2,
                y: (edge - image.size.height) / 2
            )
            image.draw(in: CGRect(origin: origin, size: image.size))
        }
    }
}

private enum AudioVinylLabel {
    /// Inner groove radius ÷ disc radius. The photo has to cover this whole circle.
    static let radiusFactor: CGFloat = 0.40

    static func diameter(discSide: CGFloat) -> CGFloat {
        discSide * radiusFactor + 2
    }
}

private struct AudioVinylGrooves: View {
    var body: some View {
        Canvas { context, size in
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            let outer = min(size.width, size.height) / 2
            let inner = outer * AudioVinylLabel.radiusFactor
            var radius = outer * 0.97
            while radius > inner {
                let rect = CGRect(
                    x: center.x - radius,
                    y: center.y - radius,
                    width: radius * 2,
                    height: radius * 2
                )
                let band = Int((outer - radius) / 3)
                let alpha = band.isMultiple(of: 2) ? 0.07 : 0.025
                context.stroke(
                    Path(ellipseIn: rect),
                    with: .color(Color.white.opacity(alpha)),
                    lineWidth: 0.7
                )
                radius -= 2.4
            }
        }
        .allowsHitTesting(false)
    }
}

private struct AudioVinylTonearm: View {
    let isPlaying: Bool
    let discSide: CGFloat

    var body: some View {
        GeometryReader { geo in
            let center = CGPoint(x: geo.size.width / 2, y: geo.size.height / 2)
            let radius = discSide / 2
            let pivot = CGPoint(x: center.x + radius * 1.05, y: center.y - radius * 0.78)
            // Playing stylus sits in the lower-right grooves, not on the midline.
            let dx = radius * (0.52 - 1.05)
            let dy = radius * (0.56 - (-0.78))
            let length = hypot(dx, dy)
            // Clockwise from straight down lands on the disc. Paused swings off the right edge.
            let playDegrees = atan2(-dx, dy) * 180 / .pi
            let armDegrees = isPlaying ? playDegrees : -20.0
            let metrics = TonearmMetrics(radius: radius, length: length)
            armBody(metrics: metrics)
                .rotationEffect(
                    .degrees(armDegrees),
                    anchor: UnitPoint(x: 0.5, y: metrics.overhang / metrics.totalHeight)
                )
                .position(
                    x: pivot.x,
                    y: pivot.y + metrics.totalHeight / 2 - metrics.overhang
                )
                .animation(.spring(response: 0.62, dampingFraction: 0.78), value: isPlaying)
        }
        .allowsHitTesting(false)
    }

    private func armBody(metrics: TonearmMetrics) -> some View {
        Canvas { context, size in
            let mid = size.width / 2
            let pivotY = metrics.overhang
            let tipY = size.height - metrics.tipClearance
            let base = metrics.base
            let headH = metrics.headHeight
            let headW = metrics.headWidth
            let stroke = metrics.armWidth
            let edge = max(0.9, metrics.radius * 0.007)

            // Elbow bows outward, then the headshell follows that angle back to the stylus.
            let bend = CGFloat(36) * .pi / 180
            let armStart = pivotY + base * 0.46
            let along = headH * 0.78
            let armEnd = CGPoint(
                x: mid + sin(bend) * along,
                y: tipY - cos(bend) * along
            )
            let span = armEnd.y - armStart
            let handle = span * 0.40
            var arm = Path()
            arm.move(to: CGPoint(x: mid, y: armStart))
            arm.addCurve(
                to: armEnd,
                control1: CGPoint(x: mid + metrics.radius * 0.05, y: armStart + span * 0.30),
                control2: CGPoint(
                    x: armEnd.x + sin(bend) * handle,
                    y: armEnd.y - cos(bend) * handle
                )
            )
            context.stroke(
                arm,
                with: .color(Color(white: 0.58)),
                style: StrokeStyle(lineWidth: stroke + edge, lineCap: .round)
            )
            context.stroke(
                arm,
                with: .color(Color(white: 0.10)),
                style: StrokeStyle(lineWidth: stroke, lineCap: .round)
            )

            context.drawLayer { layer in
                layer.translateBy(x: mid, y: tipY)
                layer.rotate(by: .radians(bend))
                let body = CGRect(x: -headW / 2, y: -headH, width: headW, height: headH * 0.90)
                let bodyRadius = headH * 0.16
                layer.fill(
                    Path(roundedRect: body, cornerRadius: bodyRadius),
                    with: .color(Color(white: 0.10))
                )
                let lip = CGRect(
                    x: -headW / 2 + headW * 0.10,
                    y: -headH + headH * 0.12,
                    width: max(1.2, headW * 0.16),
                    height: headH * 0.52
                )
                layer.fill(
                    Path(roundedRect: lip, cornerRadius: lip.width / 2),
                    with: .color(Color(white: 0.30))
                )
                let shade = CGRect(
                    x: headW / 2 - headW * 0.22,
                    y: -headH + headH * 0.16,
                    width: max(1, headW * 0.09),
                    height: headH * 0.46
                )
                layer.fill(
                    Path(roundedRect: shade, cornerRadius: shade.width / 2),
                    with: .color(Color(white: 0.03))
                )
                layer.stroke(
                    Path(roundedRect: body, cornerRadius: bodyRadius),
                    with: .color(Color(white: 0.50)),
                    lineWidth: max(1, edge * 0.85)
                )
                let seam = CGRect(
                    x: -headW * 0.36,
                    y: -headH * 0.74,
                    width: headW * 0.72,
                    height: max(1, headH * 0.04)
                )
                layer.fill(
                    Path(roundedRect: seam, cornerRadius: seam.height / 2),
                    with: .color(Color(white: 0.42))
                )
                let stripeW = headW * 0.72
                let stripeH = max(1.5, headH * 0.05)
                for index in 0..<2 {
                    let stripe = CGRect(
                        x: -stripeW / 2,
                        y: -headH * 0.28 - CGFloat(index) * stripeH * 2.6,
                        width: stripeW,
                        height: stripeH
                    )
                    layer.fill(
                        Path(roundedRect: stripe, cornerRadius: stripeH / 2),
                        with: .color(Color(white: index == 0 ? 0.92 : 0.70))
                    )
                }
                var needle = Path()
                needle.move(to: CGPoint(x: 0, y: 0))
                needle.addLine(to: CGPoint(x: -headW * 0.16, y: -headH * 0.11))
                needle.addLine(to: CGPoint(x: headW * 0.16, y: -headH * 0.11))
                needle.closeSubpath()
                layer.fill(needle, with: .color(Color(white: 0.82)))
            }

            let baseRect = CGRect(x: mid - base / 2, y: pivotY - base / 2, width: base, height: base)
            context.fill(Path(ellipseIn: baseRect), with: .color(Color(white: 0.16)))

            let weight = CGRect(
                x: mid - metrics.weightWidth / 2,
                y: pivotY - base * 0.86,
                width: metrics.weightWidth,
                height: metrics.weightHeight
            )
            context.fill(
                Path(roundedRect: weight, cornerRadius: metrics.weightWidth * 0.22),
                with: .color(Color(white: 0.68))
            )

            let ringInset = base * 0.18
            let ring = baseRect.insetBy(dx: ringInset, dy: ringInset)
            context.stroke(
                Path(ellipseIn: ring),
                with: .color(Color(white: 0.82)),
                lineWidth: max(1.6, metrics.radius * 0.014)
            )
            let hubInset = base * 0.33
            context.fill(
                Path(ellipseIn: baseRect.insetBy(dx: hubInset, dy: hubInset)),
                with: .color(Color(white: 0.38))
            )
            let screw = base * 0.08
            context.fill(
                Path(ellipseIn: CGRect(
                    x: mid + base * 0.22,
                    y: pivotY + base * 0.10,
                    width: screw,
                    height: screw
                )),
                with: .color(Color(white: 0.62))
            )

            let collarW = stroke * 1.45
            let collarH = stroke * 1.65
            let collar = CGRect(
                x: mid - collarW / 2,
                y: pivotY + base * 0.40,
                width: collarW,
                height: collarH
            )
            context.fill(
                Path(roundedRect: collar, cornerRadius: collarW * 0.28),
                with: .color(Color(red: 0.93, green: 0.86, blue: 0.74))
            )
        }
        .frame(width: metrics.width, height: metrics.totalHeight)
    }
}

private struct TonearmMetrics {
    let radius: CGFloat
    let length: CGFloat
    let base: CGFloat
    let overhang: CGFloat
    let width: CGFloat
    let armWidth: CGFloat
    let headWidth: CGFloat
    let headHeight: CGFloat
    let weightWidth: CGFloat
    let weightHeight: CGFloat

    var tipClearance: CGFloat { max(8, headWidth * 0.75) }
    var totalHeight: CGFloat { length + overhang + tipClearance }

    init(radius: CGFloat, length: CGFloat) {
        self.radius = radius
        self.length = length
        base = radius * 0.38
        overhang = base * 1.02
        armWidth = max(3.6, radius * 0.044)
        headWidth = max(armWidth * 2.25, radius * 0.09)
        headHeight = max(armWidth * 4.6, radius * 0.17)
        weightWidth = base * 0.40
        weightHeight = base * 0.50
        width = max(base, headWidth) + radius * 0.78
    }
}

private struct PlayerCanvasFrame: ViewModifier {
    var fillsWindow: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if fillsWindow {
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            content
                .frame(maxWidth: .infinity)
                .aspectRatio(16 / 9, contentMode: .fit)
        }
    }
}

struct PlayerDetailView: View {
    @EnvironmentObject private var playback: PlaybackController
    @EnvironmentObject private var trackActions: TrackActionPresenter
    @EnvironmentObject private var appModel: AppModel
    @EnvironmentObject private var playerPresentation: PlayerPresentation
    @ObservedObject private var shortcutsUI = ShortcutsUIBridge.shared
    @State private var shortcutEditTitle: String?
    @Environment(\.libraryStore) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled
    #if !targetEnvironment(macCatalyst)
    @ObservedObject private var macLink = MacSaveLinkCenter.shared
    @Environment(\.selectAppTab) private var selectAppTab
    #endif
    @ObservedObject private var musicModeQuota = MusicModeQuota.shared
    @State private var showMusicModeVip = false

    @State private var showSpeedSheet = false
    @State private var showEqualizerSheet = false
    @State private var showHLSQualitySheet = false
    @State private var showSleepTimerSheet = false
    @State private var showShareSheet = false
    @State private var shareURL: URL?
    @State private var showAddPlaylist = false
    @State private var showSaveList = false
    @State private var showSwitchPlaylist = false
    @State private var overlayVisible = true
    @State private var hideTask: Task<Void, Never>?
    @State private var tab: PlayerTab = .upNext
    @State private var pipRequestID = 0
    @State private var fullscreenRequestID = 0
    #if targetEnvironment(macCatalyst)
    @ObservedObject private var macChrome = MacWindowChrome.shared
    #endif
    @State private var related: [VideoItem] = []
    @State private var relatedOriginal: [VideoItem] = []
    /// Video id that `related` / `relatedOriginal` were fetched for (nil while stale / loading).
    @State private var relatedSourceVideoId: String?
    @State private var relatedLoading = false
    @State private var relatedError: String?
    @State private var relatedVersion: Int = 0
    /// In-player toast (root `TrackActionHost` toast sits behind this sheet).
    @State private var playerToast: String?

    @State private var showSortMenu = false
    @State private var listSort: PlayerListSort = .original
    @State private var isSelectionMode = false
    @State private var selectedIds: Set<String> = []
    @State private var showBatchAdd = false
    /// Local rich-menu presentation — must be on this sheet, not Root's TrackActionHost.
    @State private var playerTrackMenu: TrackActionContext?
    /// Channel uploads browser opened from the channel row.
    @State private var channelSheetItem: ChannelItem?
    /// Interactive dismiss offset for regular-width fullScreenCover (follows the finger).
    @State private var dismissDragOffset: CGFloat = 0
    /// Latest player canvas height from GeometryReader (avoids `UIScreen.main` on Duo).
    @State private var canvasHeight: CGFloat = 0

    private let overlayAutoHideSeconds: UInt64 = 5_000_000_000
    private let dismissDistanceThreshold: CGFloat = 96
    private let dismissVelocityThreshold: CGFloat = 650

    private var isPresentingAdBlockingSheet: Bool {
        showSpeedSheet
            || showEqualizerSheet
            || showHLSQualitySheet
            || showSleepTimerSheet
            || showShareSheet
            || showAddPlaylist
            || showSaveList
            || showBatchAdd
            || showSortMenu
            || playerTrackMenu != nil
            || channelSheetItem != nil
            || showMusicModeVip
            || isShowingMacTransferPage
    }

    private var isShowingMacTransferPage: Bool {
        #if targetEnvironment(macCatalyst)
        false
        #else
        macLink.showsTransferPage
        #endif
    }

    var body: some View {
        playerDetailRoot
            .background(PlayerDetailOrientationLockRepresentable())
            .onAppear {
                playback.libraryStore = store ?? playback.libraryStore
                playback.refreshFavoriteState()
                if voiceOverEnabled {
                    overlayVisible = true
                } else if !playback.isBuffering {
                    bumpOverlayAutoHide()
                }
            }
            .onChange(of: voiceOverEnabled) { _, enabled in
                if enabled {
                    hideTask?.cancel()
                    overlayVisible = true
                } else if overlayVisible {
                    bumpOverlayAutoHide()
                }
            }
            .onChange(of: isPresentingAdBlockingSheet) { _, blocked in
                AdSceneLifecycle.setUIBlocked("player_detail_sheet", blocked: blocked)
                if !blocked {
                    YTLiteAccessibility.restoreFocus()
                }
            }
            .onDisappear {
                // leave_player is owned by the presenting host onDismiss —
                // do not fire it here (nested sheets / host rebuilds can disappear briefly).
                AdSceneLifecycle.setUIBlocked("player_detail_sheet", blocked: false)
            }
            .onChange(of: playerPresentation.isPresented) { _, presented in
                #if targetEnvironment(macCatalyst)
                if !presented {
                    MacAppLifetime.exitVideoFullscreen()
                }
                #endif
            }
    }

    /// Title, controls, and queue/related — shared by portrait stack and landscape split.
    private var playerSecondaryColumn: some View {
        VStack(spacing: 0) {
            PlaybackLoginBanner()
            LibrarySavePromptBanner()
            pinnedTitleRow
                .padding(.horizontal, YTLiteLayout.screenPadding)
                .padding(.top, YTLiteLayout.stackLoose)
                .padding(.bottom, YTLiteLayout.stackDefault)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(YTLiteColor.surface)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: YTLiteLayout.screenPadding) {
                        Color.clear
                            .frame(height: 0)
                            .id("playerSecondaryTop")
                        channelRow
                        if let error = playback.lastError,
                           !playback.isPlaying,
                           !playback.needsLoginForPlayback
                        {
                            Text(error)
                                .font(YTLiteType.meta)
                                .foregroundStyle(YTLiteColor.danger)
                        }
                        actionBar
                        transportControls
                        tabHeader
                        if isSelectionMode {
                            selectionToolbar
                        } else {
                            listToolbar
                        }
                        // Isolate queue/related rows from buffering-only playback publishes.
                        // Row-level Equatable keeps isCurrent updates from rebuilding every cell.
                        // Taps pass video id. Equality also includes the row offset so shuffle
                        // or a mid-queue insert refreshes the tap closure instead of keeping
                        // the offset captured before the reorder.
                        PlayerQueueTabPane(
                            token: playerQueueTabToken,
                            tab: tab,
                            queue: playback.queue,
                            queueIndex: playback.queueIndex,
                            related: related,
                            relatedLoading: relatedLoading,
                            relatedError: relatedError,
                            isSelectionMode: isSelectionMode,
                            selectedIds: selectedIds,
                            onSelectQueueVideoId: { playback.playQueueVideoId($0) },
                            onToggleSelection: { toggleSelection($0) },
                            onPlayRelatedVideoId: { playRelated(videoId: $0) },
                            onRetryRelated: { Task { await loadRelated() } },
                            onOpenTrackMenu: { openTrackMenu($0) }
                        )
                        .equatable()
                    }
                    .padding(.horizontal, YTLiteLayout.screenPadding)
                    .padding(.top, YTLiteLayout.stackDefault)
                    .padding(.bottom, 32)
                }
                // Related taps shrink the list while keeping scroll offset → blank black area.
                // Up Next stays put so the queue doesn't jump when skipping within it.
                .onChange(of: playback.nowPlaying?.videoId) { _, _ in
                    guard tab == .related else { return }
                    proxy.scrollTo("playerSecondaryTop", anchor: .top)
                }
            }
        }
    }

    private var playerQueueTabToken: Int {
        var hasher = Hasher()
        hasher.combine(tab)
        hasher.combine(playback.queuePresentationToken)
        hasher.combine(playback.queueIndex)
        hasher.combine(relatedVersion)
        hasher.combine(relatedLoading)
        hasher.combine(relatedError)
        hasher.combine(isSelectionMode)
        hasher.combine(selectedIds)
        return hasher.finalize()
    }

    private var playerDetailRoot: some View {
        GeometryReader { geo in
            let split = YTLiteAdaptive.playerUsesSplitLayout(
                size: geo.size,
                sizeClass: horizontalSizeClass
            )
            Group {
                if isMacVideoFullscreen {
                    playerCanvas
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if split {
                    HStack(spacing: 0) {
                        playerCanvas
                            .frame(maxWidth: geo.size.width * 0.58)
                            .frame(maxHeight: .infinity)
                        playerSecondaryColumn
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                } else {
                    VStack(spacing: 0) {
                        playerCanvas
                            .ytLiteContentWidth(
                                min(geo.size.width, 900),
                                enabled: YTLiteAdaptive.isRegularWidth(horizontalSizeClass)
                            )
                        playerSecondaryColumn
                    }
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .overlay(alignment: .topLeading) {
                macDismissControl
            }
            .offset(y: max(0, dismissDragOffset))
            .scaleEffect(dismissScale, anchor: .top)
            .opacity(dismissOpacity)
            .clipShape(
                RoundedRectangle(
                    cornerRadius: dismissCornerRadius,
                    style: .continuous
                )
            )
            .animation(
                dismissDragOffset == 0 ? .spring(response: 0.35, dampingFraction: 0.86) : nil,
                value: dismissDragOffset
            )
            .onChange(of: geo.size.height) { _, height in
                canvasHeight = height
            }
            .onAppear { canvasHeight = geo.size.height }
        }
        .background(
            YTLiteColor.surface
                .opacity(dismissBackgroundOpacity)
                .ignoresSafeArea()
        )
        .navigationBarHidden(true)
        .sheet(isPresented: $showSpeedSheet) {
            SpeedPickerSheet(selected: $playback.playbackSpeed)
                .presentationDetents([.medium])
                .presentationBackground(YTLiteColor.surfaceElevated)
        }
        .sheet(isPresented: $showEqualizerSheet) {
            EqualizerSheet()
                .environmentObject(playback)
                .environmentObject(playback.equalizerStore)
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
                .presentationBackground(YTLiteColor.surfaceElevated)
        }
        .sheet(isPresented: $showHLSQualitySheet) {
            HLSQualityPickerSheet()
                .environmentObject(playback)
                .presentationDetents([.medium])
                .presentationBackground(YTLiteColor.surfaceElevated)
        }
        .sheet(isPresented: $showSleepTimerSheet) {
            SleepTimerSheet()
                .environmentObject(playback)
                .presentationDetents([.medium])
                .presentationBackground(YTLiteColor.surfaceElevated)
        }
        .sheet(isPresented: $showShareSheet, onDismiss: { shareURL = nil }) {
            if let shareURL {
                SystemShareSheet(items: [shareURL])
                    .ignoresSafeArea()
            }
        }
        .sheet(isPresented: $showAddPlaylist) {
            AddToPlaylistSheet(items: currentTrackItems)
                .environmentObject(trackActions)
                .environmentObject(playback)
        }
        .sheet(isPresented: $showSwitchPlaylist) {
            PlayerSwitchPlaylistSheet(
                currentPlaylistId: playback.sourcePlaylistId,
                onSelect: { playlistId in
                    playLibraryPlaylist(id: playlistId)
                    showSwitchPlaylist = false
                }
            )
            .environment(\.libraryStore, store)
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.hidden)
            .presentationBackground(YTLiteColor.surfaceElevated)
        }
        .sheet(isPresented: $showSaveList) {
            AddToPlaylistSheet(items: playlistSaveItems)
                .environmentObject(trackActions)
                .environmentObject(playback)
        }
        .sheet(isPresented: $showBatchAdd) {
            AddToPlaylistSheet(
                items: selectedPlaylistSaveItems,
                offersCurrentQueue: true
            ) {
                exitSelectionMode()
            }
            .environmentObject(trackActions)
            .environmentObject(playback)
        }
        .sheet(isPresented: $showSortMenu) {
            PlayerListSortSheet(selected: listSort) { option in
                applySort(option)
            }
            .presentationDetents([.height(300)])
            .presentationDragIndicator(.hidden)
            .presentationBackground(YTLiteColor.surfaceElevated)
        }
        .sheet(isPresented: Binding(
            get: { shortcutEditTitle != nil },
            set: { if !$0 { shortcutEditTitle = nil } }
        )) {
            if let item = playback.nowPlaying {
                EditTrackMetadataSheet(
                    context: TrackActionContext(
                        item: VideoItem(
                            videoId: item.videoId,
                            title: item.title,
                            channelName: item.channelName,
                            thumbnailURL: item.thumbnailURL,
                            durationText: item.durationText
                        )
                    ),
                    draftTitle: shortcutEditTitle
                )
                .environmentObject(trackActions)
                .environmentObject(playback)
                .environmentObject(appModel)
                .environment(\.libraryStore, store)
                .presentationDetents([.large])
                .presentationDragIndicator(.hidden)
                .presentationBackground(YTLiteColor.surfaceElevated)
            }
        }
        .onChange(of: shortcutsUI.editTitleToken) { _, token in
            guard token > 0 else { return }
            shortcutEditTitle = shortcutsUI.consumeEditTitle()
        }
        .onAppear {
            if shortcutsUI.editTitleToken > 0, shortcutEditTitle == nil {
                shortcutEditTitle = shortcutsUI.consumeEditTitle()
            }
        }
        .sheet(item: $playerTrackMenu, onDismiss: {
            trackActions.dismissAllOverlays()
            #if !targetEnvironment(macCatalyst)
            MacSaveLinkCenter.shared.openTransferPageIfArmed()
            #endif
        }) { context in
            TrackActionSheet(context: context)
                .environmentObject(trackActions)
                .environmentObject(playback)
                .environment(\.libraryStore, store)
                .presentationDetents([.fraction(0.72), .large])
                .presentationDragIndicator(.hidden)
                .presentationContentInteraction(.scrolls)
                .presentationBackground(YTLiteColor.surfaceElevated)
        }
        #if !targetEnvironment(macCatalyst)
        .fullScreenCover(isPresented: $macLink.showsTransferPage) {
            MacSaveReceiveSheet {
                trackActions.notifyListsChanged()
            }
            .environmentObject(appModel)
            .environmentObject(trackActions)
            .environment(\.libraryStore, store)
            .environment(\.selectAppTab, selectAppTab)
        }
        #endif
        .fullScreenCover(isPresented: $showMusicModeVip, onDismiss: {
            playback.applyPreferredMusicModeIfAllowed()
        }) {
            VipView()
                .environmentObject(appModel)
        }
        .onChange(of: musicModeQuota.vipPromptToken) { _, token in
            guard token > 0 else { return }
            showMusicModeVip = true
        }
        .sheet(item: $channelSheetItem) { channel in
            NavigationStack {
                ChannelVideosView(channel: channel, usesAppWallpaper: false)
                    .environmentObject(playback)
                    .environmentObject(trackActions)
                    .environmentObject(playerPresentation)
                    .environment(\.libraryStore, store)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button(L("common.close")) { channelSheetItem = nil }
                        }
                    }
            }
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
            .presentationBackground(YTLiteColor.surfaceElevated)
        }
        .onChange(of: playback.isPlaying) { _, playing in
            if playing { bumpOverlayAutoHide() }
        }
        .background {
            PlayerBufferingWatcher { buffering in
                if buffering {
                    hideTask?.cancel()
                    if voiceOverEnabled {
                        overlayVisible = true
                    } else {
                        withAnimation(.easeInOut(duration: 0.15)) {
                            overlayVisible = false
                        }
                    }
                } else if overlayVisible {
                    bumpOverlayAutoHide()
                }
                if !buffering {
                    scheduleRelatedLoadIfNeeded()
                }
            }
        }
        .onChange(of: playback.nowPlaying?.videoId) { _, _ in
            listSort = .original
            exitSelectionMode()
            // Do not clear Related yet — wait until isBuffering == false.
            scheduleRelatedLoadIfNeeded()
        }
        .onChange(of: tab) { _, newValue in
            exitSelectionMode()
            listSort = .original
            if newValue == .related {
                scheduleRelatedLoadIfNeeded()
            }
        }
        .onChange(of: trackActions.menuCloseToken) { _, _ in
            playerTrackMenu = nil
        }
        .onChange(of: playback.playbackNotice) { _, message in
            if let message, !message.isEmpty {
                showPlayerToast(message)
            }
        }
        .onChange(of: trackActions.toastMessage) { _, message in
            // Mirror host toasts (save-to-playlist, track menu) onto this sheet.
            if let message, !message.isEmpty {
                showPlayerToast(message)
            }
        }
        .onChange(of: appModel.contentLocaleRevision) { _, _ in
            // Related / radio queue is region-sensitive via InnerTube `gl`.
            related = []
            relatedOriginal = []
            relatedVersion &+= 1
            relatedError = nil
            relatedSourceVideoId = nil
            if tab == .related {
                Task { await loadRelated() }
            }
        }
        .ytLiteToast($playerToast, bottomPadding: 40)
    }

    private func showPlayerToast(_ message: String) {
        withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) {
            playerToast = message
        }
    }

    // MARK: - 16:9 canvas + overlay

    private var playerCanvas: some View {
        ZStack {
            Color.black

            if playback.playsAudioOnly {
                AudioVinylStage(
                    coverURL: playback.nowPlaying?.thumbnailURL,
                    isPlaying: playback.isPlaying,
                    trackID: playback.nowPlaying?.videoId,
                    animatesTrackChange: true
                )
                .accessibilityHidden(true)
            } else if let player = playback.player {
                PipPlayerView(
                    player: player,
                    playback: playback,
                    pipRequestID: pipRequestID,
                    fullscreenRequestID: fullscreenRequestID,
                    isPlaying: playback.isPlaying,
                    playbackSpeed: playback.playbackSpeed,
                    pictureInPictureEnabled: appModel.pictureInPictureEnabled
                )
                .allowsHitTesting(false)
            } else if let url = playback.nowPlaying?.thumbnailURL {
                RemoteImage(url: url, contentMode: .fit)
            }

            PlayerBufferingOverlay()

            // Always keep a dismiss control — buffering / auto-hide hide the full overlay.
            // Mac: dismiss sits at the window top-leading corner (see macDismissControl).
            #if !targetEnvironment(macCatalyst)
            VStack {
                HStack {
                    overlayIconButton(systemName: "chevron.down") {
                        dismiss()
                    }
                    .accessibilityLabel(L("common.close"))
                    Spacer()
                }
                .padding(.horizontal, YTLiteLayout.stackLoose)
                .padding(.top, YTLiteLayout.stackLoose)
                Spacer()
            }
            .zIndex(3)
            .allowsHitTesting(true)
            #endif

            // Tap catcher under overlay so control buttons keep priority.
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture { toggleOverlay() }

            // Hide controls while the loading spinner is up; reveal after buffering ends.
            if overlayVisible && !playback.isBuffering {
                canvasOverlay
                    .transition(.opacity)
            }
        }
        .modifier(PlayerCanvasFrame(fillsWindow: isMacVideoFullscreen))
        .clipped()
        // fullScreenCover (regular width) has no system pull-down — canvas swipe dismisses.
        // Compact sheets use system interactive dismiss (grabber stays hidden).
        .modifier(OptionalHighPriorityDrag(enabled: supportsInteractiveDismiss, gesture: interactiveDismissGesture))
    }

    private var supportsInteractiveDismiss: Bool {
        YTLiteAdaptive.isRegularWidth(horizontalSizeClass)
            && !isPresentingAdBlockingSheet
            && !isMacVideoFullscreen
    }

    private var isMacVideoFullscreen: Bool {
        #if targetEnvironment(macCatalyst)
        macChrome.isVideoFullscreen
        #else
        false
        #endif
    }

    private var macFullscreenSymbol: String {
        #if targetEnvironment(macCatalyst)
        macChrome.isVideoFullscreen
            ? "arrow.down.right.and.arrow.up.left"
            : "arrow.up.left.and.arrow.down.right"
        #else
        "arrow.up.left.and.arrow.down.right"
        #endif
    }

    private var dismissScale: CGFloat {
        1 - min(max(0, dismissDragOffset), 420) / 2800
    }

    private var dismissOpacity: CGFloat {
        1 - min(max(0, dismissDragOffset), 520) / 1100
    }

    private var dismissBackgroundOpacity: CGFloat {
        1 - min(max(0, dismissDragOffset), 420) / 520
    }

    private var dismissCornerRadius: CGFloat {
        min(28, max(0, dismissDragOffset) / 10)
    }

    /// Swipe down on the video canvas — page follows the finger, then dismisses or springs back.
    private var interactiveDismissGesture: some Gesture {
        DragGesture(minimumDistance: 8, coordinateSpace: .local)
            .onChanged { value in
                guard supportsInteractiveDismiss else { return }
                let dy = value.translation.height
                let dx = abs(value.translation.width)
                // Prefer downward pulls; allow a wider angle so dismiss is easier to start.
                guard dy > 0, dy > dx * 0.4 else {
                    if dismissDragOffset != 0 { dismissDragOffset = 0 }
                    return
                }
                // Rubber-band a bit past the midpoint for a natural feel.
                let resistance = dy > 280 ? 0.55 : 1
                dismissDragOffset = dy * resistance
                if overlayVisible, !voiceOverEnabled {
                    hideTask?.cancel()
                    withAnimation(.easeInOut(duration: 0.12)) { overlayVisible = false }
                }
            }
            .onEnded { value in
                guard supportsInteractiveDismiss else { return }
                let dy = max(0, value.translation.height)
                let predicted = value.predictedEndTranslation.height
                let velocityY = value.velocity.height
                let shouldDismiss = dy > dismissDistanceThreshold
                    || predicted > dismissDistanceThreshold * 1.35
                    || velocityY > dismissVelocityThreshold
                if shouldDismiss {
                    withAnimation(.easeOut(duration: 0.2)) {
                        dismissDragOffset = max(canvasHeight, dy + 240)
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                        dismiss()
                    }
                } else {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.86)) {
                        dismissDragOffset = 0
                    }
                }
            }
    }

    private func toggleOverlay() {
        if voiceOverEnabled {
            hideTask?.cancel()
            overlayVisible = true
            return
        }
        guard !playback.isBuffering else { return }
        withAnimation(.easeInOut(duration: 0.15)) {
            overlayVisible.toggle()
        }
        if overlayVisible {
            bumpOverlayAutoHide()
        } else {
            hideTask?.cancel()
        }
    }

    private var canvasOverlay: some View {
        ZStack {
            LinearGradient(
                colors: [Color.black.opacity(0.78), .clear],
                startPoint: .top,
                endPoint: .center
            )
            .allowsHitTesting(false)

            LinearGradient(
                colors: [.clear, Color.black.opacity(0.78)],
                startPoint: .center,
                endPoint: .bottom
            )
            .allowsHitTesting(false)

            VStack(spacing: 0) {
                overlayTopBar
                    .padding(.horizontal, YTLiteLayout.stackDefault)
                    .padding(.top, YTLiteLayout.stackDefault)

                Spacer()

                overlayTransport
                    .padding(.horizontal, playback.canToggleAudioVideo ? 72 : 0)
                    .padding(.bottom, YTLiteLayout.stackDefault)

                Spacer()

                if playback.isPlayingHLS {
                    // Live: no seekable progress; quality picker sits bottom-left instead.
                    overlayQualityButton
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, YTLiteLayout.stackLoose)
                        .padding(.bottom, 10)
                } else {
                    overlayProgress
                        .padding(.horizontal, YTLiteLayout.stackLoose)
                        .padding(.bottom, 10)
                }
            }
        }
        .overlay(alignment: .trailing) {
            if playback.canToggleAudioVideo {
                let audioMode = playback.playsAudioOnly
                Button {
                    playback.toggleAudioVideo()
                    bumpOverlayAutoHide()
                } label: {
                    Text(audioMode ? L("player.mode.video") : L("player.mode.audio"))
                        .font(YTLiteType.badge)
                        .foregroundStyle(YTLiteColor.onMedia)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(Color.black.opacity(0.5), in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(
                    audioMode ? L("player.switch_to_video") : L("player.switch_to_audio")
                )
                .padding(.trailing, YTLiteLayout.stackLoose)
            }
        }
    }

    private var overlayTopBar: some View {
        HStack(spacing: YTLiteLayout.stackDefault) {
            // Dismiss lives outside canvasOverlay so it stays available during login / auto-hide.
            Spacer(minLength: 44)
            HStack(spacing: 0) {
                Button {
                    showSleepTimerSheet = true
                    bumpOverlayAutoHide()
                } label: {
                    Group {
                        if let endsAt = playback.sleepTimerEndsAt {
                            PlayerSleepTimerCountdown(endsAt: endsAt)
                        } else {
                            Image(systemName: "moon.zzz")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(YTLiteColor.onMedia)
                                .frame(width: 36, height: 36)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L("player.sleep_timer"))

                Button {
                    showSpeedSheet = true
                    bumpOverlayAutoHide()
                } label: {
                    Text(PlaybackSpeeds.formatLabel(playback.playbackSpeed))
                        .font(YTLiteType.badge)
                        .foregroundStyle(YTLiteColor.onMedia)
                        .frame(minWidth: 36)
                        .padding(.horizontal, 10)
                        .padding(.vertical, YTLiteLayout.rowVertical)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L("player.playback_speed"))

                Button {
                    showEqualizerSheet = true
                    bumpOverlayAutoHide()
                } label: {
                    Image(systemName: "slider.vertical.3")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(
                            playback.equalizerStore.isEnabled ? YTLiteColor.accent : YTLiteColor.onMedia
                        )
                        .frame(width: 36, height: 36)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L("equalizer.title"))

                AirPlayRoutePicker()
                    .frame(width: 36, height: 36)
                    .accessibilityLabel(L("player.airplay"))

                #if !targetEnvironment(macCatalyst)
                if appModel.pictureInPictureEnabled, !playback.playsAudioOnly {
                    overlayPlainIcon("pip.enter", label: L("a11y.pip")) {
                        pipRequestID += 1
                        bumpOverlayAutoHide()
                    }
                }
                #endif
                if !playback.playsAudioOnly {
                    overlayPlainIcon(macFullscreenSymbol, label: L("a11y.fullscreen")) {
                        #if targetEnvironment(macCatalyst)
                        MacAppLifetime.toggleVideoFullscreen()
                        #else
                        fullscreenRequestID += 1
                        #endif
                        bumpOverlayAutoHide()
                    }
                }
            }
            .background(Color.black.opacity(0.5), in: RoundedRectangle(cornerRadius: 20))
        }
    }

    private var overlayTransport: some View {
        HStack(spacing: YTLiteLayout.stackTight) {
            if !playback.isPlayingHLS {
                overlayPlainIcon("gobackward.15", size: 20, label: L("a11y.skip_back")) {
                    playback.seekRelative(by: -15)
                    bumpOverlayAutoHide()
                }
            }
            overlayPlainIcon("backward.fill", size: 20, label: L("common.previous")) {
                playback.playPrevious()
                bumpOverlayAutoHide()
            }
            overlayPlainIcon(
                playback.isPlaying ? "pause.fill" : "play.fill",
                size: 26,
                label: playback.isPlaying ? L("common.pause") : L("common.play")
            ) {
                playback.togglePlayPause()
                bumpOverlayAutoHide()
            }
            overlayPlainIcon("forward.fill", size: 20, label: L("common.next")) {
                playback.playNext()
                bumpOverlayAutoHide()
            }
            if !playback.isPlayingHLS {
                overlayPlainIcon("goforward.30", size: 20, label: L("a11y.skip_forward")) {
                    playback.seekRelative(by: 30)
                    bumpOverlayAutoHide()
                }
            }
        }
        .padding(.horizontal, YTLiteLayout.stackDefault)
        .padding(.vertical, YTLiteLayout.stackTight)
        .background(Color.black.opacity(0.5), in: RoundedRectangle(cornerRadius: 20))
    }

    /// Live HLS quality entry, shown bottom-left in place of the progress bar.
    private var overlayQualityButton: some View {
        Button {
            showHLSQualitySheet = true
            bumpOverlayAutoHide()
        } label: {
            HStack(spacing: 6) {
                if playback.isLoadingHLSVariants && playback.hlsVariants.isEmpty {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(YTLiteColor.onMedia)
                } else {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(YTLiteColor.onMedia)
                    Text(playback.selectedHLSQualityLabel)
                        .font(YTLiteType.badge)
                        .foregroundStyle(YTLiteColor.onMedia)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, YTLiteLayout.rowVertical)
            .background(Color.black.opacity(0.5), in: RoundedRectangle(cornerRadius: 20))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(L("player.quality"))
    }

    private var overlayProgress: some View {
        PlayerOverlayProgress { seconds in
            playback.seek(to: seconds)
            bumpOverlayAutoHide()
        }
    }

    /// Mac only: pin dismiss to the window top-leading corner (below traffic lights).
    @ViewBuilder
    private var macDismissControl: some View {
        #if targetEnvironment(macCatalyst)
        overlayIconButton(systemName: "chevron.down") {
            dismiss()
        }
        .padding(.leading, YTLiteLayout.stackLoose)
        .padding(.top, YTLiteLayout.stackTight)
        .accessibilityLabel(L("common.close"))
        #else
        EmptyView()
        #endif
    }

    private func overlayIconButton(systemName: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.body.weight(.semibold))
                .foregroundStyle(YTLiteColor.onMedia)
                .frame(width: 40, height: 40)
                .background(Color.black.opacity(0.5), in: Circle())
        }
        .buttonStyle(.plain)
    }

    private func overlayPlainIcon(
        _ systemName: String,
        size: CGFloat = 18,
        label: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(YTLiteColor.onMedia)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private func bumpOverlayAutoHide() {
        hideTask?.cancel()
        if voiceOverEnabled {
            overlayVisible = true
            return
        }
        guard playback.isPlaying, !playback.isBuffering else { return }
        hideTask = Task {
            try? await Task.sleep(nanoseconds: overlayAutoHideSeconds)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard !playback.isBuffering, !voiceOverEnabled else { return }
                withAnimation(.easeInOut(duration: 0.2)) {
                    overlayVisible = false
                }
            }
        }
    }

    // MARK: - Metadata

    private var pinnedTitleRow: some View {
        HStack(spacing: YTLiteLayout.stackDefault) {
            Text(playback.nowPlaying?.title ?? "")
                .font(YTLiteType.rowTitle)
                .foregroundStyle(YTLiteColor.onSurface)
                .lineLimit(1)
            Spacer(minLength: YTLiteLayout.stackDefault)
            Button {
                if let item = playback.nowPlaying {
                    openTrackMenu(from: item)
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(YTLiteColor.onSurfaceVariant)
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L("common.more"))
        }
    }

    private var channelRow: some View {
        HStack(spacing: 10) {
            let canOpenChannel = playback.nowPlaying?.canSubscribeChannel == true
            Button {
                openChannelVideosIfPossible()
            } label: {
                HStack(spacing: 10) {
                    channelAvatar
                        .frame(width: 28, height: 28)
                        .clipShape(Circle())

                    Text(playback.nowPlaying?.channelName ?? "")
                        .font(YTLiteType.body)
                        .foregroundStyle(YTLiteColor.onSurfaceVariant)
                        .lineLimit(1)
                }
            }
            .buttonStyle(.plain)
            .disabled(!canOpenChannel)
            .opacity(canOpenChannel ? 1 : 0.55)

            Spacer(minLength: 8)

            let canSubscribe = canOpenChannel
            let subscribed = playback.isChannelSubscribed
            Button {
                guard canSubscribe else { return }
                let nowSubscribed = playback.toggleChannelSubscribe()
                showPlayerToast(nowSubscribed ? L("player.subscribed") : L("player.unsubscribed"))
            } label: {
                Text(subscribed ? L("player.subscribed") : L("player.subscribe"))
                    .font(YTLiteType.badge)
                    .foregroundStyle(subscribed ? YTLiteColor.onSurface : YTLiteColor.onMedia)
                    .padding(.horizontal, YTLiteLayout.stackLoose)
                    .padding(.vertical, 6)
                    .background(
                        subscribed ? YTLiteColor.surfaceVariant : YTLiteColor.accent,
                        in: Capsule()
                    )
                    .opacity(canSubscribe ? 1 : 0.4)
            }
            .buttonStyle(.plain)
            .disabled(!canSubscribe)
        }
        .task(id: playback.nowPlaying?.channelId) {
            await resolveChannelAvatarIfNeeded()
        }
    }

    private func openChannelVideosIfPossible() {
        guard let item = playback.nowPlaying,
              item.canSubscribeChannel,
              let channelId = item.channelId
        else { return }
        channelSheetItem = ChannelItem(
            channelId: channelId,
            title: item.channelName.isEmpty ? L("common.channel") : item.channelName,
            subtitle: L("common.channel"),
            thumbnailURL: item.channelAvatarURL ?? item.thumbnailURL
        )
    }

    @ViewBuilder
    private var channelAvatar: some View {
        if let url = playback.nowPlaying?.channelAvatarURL {
            RemoteImage(url: url)
        } else {
            ZStack {
                YTLiteColor.surfaceVariant
                Image(systemName: "person.fill")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(YTLiteColor.onSurfaceVariant)
            }
        }
    }

    private func resolveChannelAvatarIfNeeded() async {
        guard let channelId = playback.nowPlaying?.channelId,
              ChannelID.isBrowsable(channelId),
              playback.nowPlaying?.channelAvatarURL == nil
        else { return }
        if let stored = store?.subscribedChannel(id: channelId)?.avatarUrl.flatMap(URL.init(string:)) {
            playback.updateChannelAvatar(stored)
            return
        }
        let apiKey = appModel.config.catalogDataAPIKey
        if let url = await ChannelAvatarFetcher.fetch(channelId: channelId, apiKey: apiKey) {
            playback.updateChannelAvatar(url)
            if let channel = store?.subscribedChannel(id: channelId) {
                channel.avatarUrl = url.absoluteString
                store?.save()
            }
        }
    }

    #if targetEnvironment(macCatalyst)
    private var nowPlayingIsLive: Bool {
        guard let videoId = playback.nowPlaying?.videoId,
              playback.queue.indices.contains(playback.queueIndex) else { return false }
        let item = playback.queue[playback.queueIndex]
        return item.videoId == videoId && item.isLive
    }
    #endif

    private var actionBar: some View {
        HStack(spacing: 0) {
            actionItem(
                title: L("player.like"),
                icon: playback.isFavorite ? "hand.thumbsup.fill" : "hand.thumbsup",
                tint: playback.isFavorite ? YTLiteColor.accent : YTLiteColor.onSurface
            ) {
                playback.toggleFavorite()
                showPlayerToast(playback.isFavorite ? L("toast.liked") : L("toast.unliked"))
                trackActions.notifyListsChanged()
            }
            actionItem(
                title: L("player.dislike"),
                icon: playback.isDisliked ? "hand.thumbsdown.fill" : "hand.thumbsdown",
                tint: playback.isDisliked ? YTLiteColor.accent : YTLiteColor.onSurface
            ) {
                playback.toggleDislike()
                showPlayerToast(
                    playback.isDisliked ? L("toast.not_interested") : L("toast.remove_not_interested")
                )
                trackActions.notifyListsChanged()
            }
            actionItem(title: L("common.share"), icon: "arrowshape.turn.up.right") {
                if let item = playback.nowPlaying {
                    shareURL = item.watchShareURL
                    showShareSheet = true
                    showPlayerToast(L("toast.share_ready"))
                }
            }
            actionItem(title: L("common.save"), icon: "plus.circle") {
                showAddPlaylist = true
            }
            #if targetEnvironment(macCatalyst)
            MacSongSaveButton(
                videoId: playback.nowPlaying?.videoId ?? "",
                thumbnailURL: playback.nowPlaying?.thumbnailURL,
                isLive: nowPlayingIsLive,
                labeled: true
            )
            #endif
        }
        .padding(.vertical, YTLiteLayout.stackLoose)
        .background(
            YTLiteColor.surfaceVariant.opacity(0.55),
            in: RoundedRectangle(cornerRadius: 28)
        )
    }

    private func actionItem(
        title: String,
        icon: String,
        tint: Color = YTLiteColor.onSurface,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: icon)
                Text(title).font(YTLiteType.iconCaption)
            }
            .foregroundStyle(tint)
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.plain)
    }

    private var transportControls: some View {
        HStack {
            Button {
                let enabled = playback.toggleShuffle()
                showPlayerToast(enabled ? L("toast.shuffle_on") : L("toast.shuffle_off"))
            } label: {
                Image(systemName: "shuffle")
                    .font(.title3)
                    .foregroundStyle(playback.shuffleEnabled ? YTLiteColor.accent : YTLiteColor.onSurface)
            }
            .accessibilityLabel(playback.shuffleEnabled ? L("toast.shuffle_on") : L("toast.shuffle_off"))
            Spacer()
            Button { playback.playPrevious() } label: {
                Image(systemName: "backward.fill")
                    .font(.title2)
                    .foregroundStyle(YTLiteColor.onSurface)
            }
            .accessibilityLabel(L("common.previous"))
            Spacer()
            Button { playback.togglePlayPause() } label: {
                ZStack {
                    Circle()
                        .fill(YTLiteColor.onSurface)
                        .frame(width: 64, height: 64)
                    Image(systemName: playback.isPlaying ? "pause.fill" : "play.fill")
                        .font(.title2.weight(.bold))
                        .foregroundStyle(YTLiteColor.background)
                        .offset(x: playback.isPlaying ? 0 : 2)
                }
            }
            .accessibilityLabel(playback.isPlaying ? L("common.pause") : L("common.play"))
            Spacer()
            Button { playback.playNext() } label: {
                Image(systemName: "forward.fill")
                    .font(.title2)
                    .foregroundStyle(
                        playback.hasNextInQueue
                            ? YTLiteColor.onSurface
                            : YTLiteColor.onSurfaceVariant.opacity(0.45)
                    )
            }
            .disabled(!playback.hasNextInQueue)
            .accessibilityLabel(L("common.next"))
            Spacer()
            Button {
                let mode = playback.cycleRepeatMode()
                showPlayerToast(repeatModeToast(mode))
            } label: {
                Image(systemName: playback.repeatMode.systemImage)
                    .font(.title3)
                    .foregroundStyle(playback.repeatMode.isActive ? YTLiteColor.accent : YTLiteColor.onSurface)
            }
            .accessibilityLabel(repeatAccessibilityLabel)
        }
        .buttonStyle(.plain)
        .padding(.vertical, YTLiteLayout.stackTight)
    }

    private func repeatModeToast(_ mode: QueueRepeatMode) -> String {
        switch mode {
        case .off: return L("toast.repeat_off")
        case .all: return L("toast.repeat_all")
        case .one: return L("toast.repeat_one")
        }
    }

    private var repeatAccessibilityLabel: String {
        switch playback.repeatMode {
        case .off: return L("toast.repeat_off")
        case .all: return L("toast.repeat_all")
        case .one: return L("toast.repeat_one")
        }
    }

    // MARK: - Tabs

    private var tabHeader: some View {
        HStack(spacing: YTLiteLayout.stackDefault) {
            ForEach(PlayerTab.allCases, id: \.self) { item in
                YTLiteChip(title: item.title, selected: tab == item) {
                    tab = item
                }
            }
            YTLiteChip(title: L("player.switch_playlist"), selected: false) {
                showSwitchPlaylist = true
            }
            Spacer(minLength: 0)
        }
    }

    private var listToolbar: some View {
        HStack(spacing: 10) {
            Text(toolbarTitle)
                .font(YTLiteType.body)
                .foregroundStyle(YTLiteColor.onSurfaceVariant)
            Spacer()
            toolbarCircleButton(
                systemName: "arrow.up.arrow.down",
                filledAccent: false,
                enabled: !currentListItems.isEmpty
            ) {
                showSortMenu = true
            }
            toolbarCircleButton(
                systemName: "checkmark.circle",
                filledAccent: false,
                enabled: !currentListItems.isEmpty
            ) {
                enterSelectionMode()
            }
            toolbarCircleButton(
                systemName: "plus.square.on.square",
                filledAccent: false,
                enabled: canSaveList
            ) {
                showSaveList = true
            }
        }
    }

    private func toolbarCircleButton(
        systemName: String,
        filledAccent: Bool,
        enabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(
                    filledAccent
                        ? (enabled ? YTLiteColor.onSurface : YTLiteColor.onSurface.opacity(0.35))
                        : (enabled ? YTLiteColor.onSurface : YTLiteColor.onSurface.opacity(0.35))
                )
                .frame(width: 36, height: 36)
                .background(
                    filledAccent
                        ? (enabled ? YTLiteColor.accent : YTLiteColor.surfaceVariant)
                        : YTLiteColor.surfaceVariant,
                    in: Circle()
                )
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled || filledAccent ? 1 : 0.55)
    }

    private var selectionToolbar: some View {
        HStack(spacing: 8) {
            Button {
                exitSelectionMode()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(YTLiteColor.onSurface)
                    .frame(width: 36, height: 36)
                    .background(YTLiteColor.surfaceVariant, in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)

            Text(Lf("common.n_selected", selectedIds.count))
                .font(YTLiteType.body)
                .foregroundStyle(YTLiteColor.onSurface)
                .lineLimit(1)
                .minimumScaleFactor(0.85)

            Spacer(minLength: 8)

            // Match Android Library selection TopAppBar: icon-only actions.
            Button {
                selectedIds = Set(currentListItems.map(\.videoId))
            } label: {
                Image(systemName: "checklist")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(allSelected ? YTLiteColor.onSurface.opacity(0.35) : YTLiteColor.onSurface)
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(allSelected)
            .accessibilityLabel(L("common.select_all"))

            Button {
                selectedIds.removeAll()
            } label: {
                Image(systemName: "checklist.unchecked")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(selectedIds.isEmpty ? YTLiteColor.onSurface.opacity(0.35) : YTLiteColor.onSurface)
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(selectedIds.isEmpty)
            .accessibilityLabel(L("common.deselect_all"))

            Button {
                showBatchAdd = true
            } label: {
                Image(systemName: "text.badge.plus")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(selectedIds.isEmpty ? YTLiteColor.onSurface.opacity(0.35) : YTLiteColor.onSurface)
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(selectedIds.isEmpty)
            .accessibilityLabel(L("player.add_to_playlist"))

            #if targetEnvironment(macCatalyst)
            Button {
                let items = currentListItems.filter { selectedIds.contains($0.videoId) }
                MacSongSaveDownloads.start(items: items, libraryStore: store, playback: playback)
            } label: {
                Image(systemName: "arrow.down.circle")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(selectedIds.isEmpty ? YTLiteColor.onSurface.opacity(0.35) : YTLiteColor.onSurface)
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(selectedIds.isEmpty)
            .accessibilityLabel(L("mac.save.download"))
            #endif

            if tab == .upNext {
                Button {
                    playback.removeFromQueue(videoIds: selectedIds)
                    exitSelectionMode()
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(selectedIds.isEmpty ? YTLiteColor.onSurface.opacity(0.35) : YTLiteColor.onSurface)
                        .frame(width: 36, height: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(selectedIds.isEmpty)
                .accessibilityLabel(L("player.remove_from_queue"))
            }
        }
    }

    private var allSelected: Bool {
        let ids = currentListItems.map(\.videoId)
        return !ids.isEmpty && ids.allSatisfy { selectedIds.contains($0) }
    }

    private var toolbarTitle: String {
        switch tab {
        case .upNext: return "\(playback.queue.count) Songs"
        case .related: return relatedLoading ? "Loading…" : "\(related.count) videos"
        }
    }

    private var canSaveList: Bool { !playlistSaveItems.isEmpty }

    private var currentListItems: [VideoItem] {
        switch tab {
        case .upNext: return playback.queue
        case .related: return related
        }
    }

    /// Items written when saving the whole list — Related includes the current track (excluded from UI list).
    private var playlistSaveItems: [VideoItem] {
        var items = currentListItems
        if tab == .related, let current = currentTrackItems.first,
           !items.contains(where: { $0.videoId == current.videoId }) {
            items.insert(current, at: 0)
        }
        return items
    }

    private var currentTrackItems: [VideoItem] {
        guard let item = playback.nowPlaying else { return [] }
        return [
            VideoItem(
                videoId: item.videoId,
                title: item.title,
                channelName: item.channelName,
                thumbnailURL: item.thumbnailURL,
                durationText: item.durationText
            ),
        ]
    }

    private var selectedListItems: [VideoItem] {
        currentListItems.filter { selectedIds.contains($0.videoId) }
    }

    private var selectedPlaylistSaveItems: [VideoItem] {
        var items = selectedListItems
        if tab == .related, let current = currentTrackItems.first,
           !items.contains(where: { $0.videoId == current.videoId }) {
            items.insert(current, at: 0)
        }
        return items
    }

    private func openTrackMenu(from item: NowPlayingItem) {
        openTrackMenu(
            VideoItem(
                videoId: item.videoId,
                title: item.title,
                channelName: item.channelName,
                thumbnailURL: item.thumbnailURL,
                durationText: item.durationText
            ),
            canRemoveFromQueue: false
        )
    }

    private func openTrackMenu(_ item: VideoItem, canRemoveFromQueue: Bool? = nil) {
        let ctx = TrackActionContext(
            item: item,
            canRemoveFromQueue: canRemoveFromQueue ?? (tab == .upNext)
        )
        trackActions.context = ctx
        playerTrackMenu = ctx
    }

    private func loadRelated() async {
        guard let videoId = playback.nowPlaying?.videoId, !videoId.isEmpty else { return }
        relatedLoading = true
        relatedError = nil
        defer { relatedLoading = false }
        do {
            let results = try await InnerTubeClient.fetchMusicRelatedVideos(videoId: videoId)
            // Drop stale results if the user already switched tracks.
            guard playback.nowPlaying?.videoId == videoId else { return }
            let items = store?.filterNotInterested(results) ?? results
            relatedOriginal = items
            related = sortedItems(items, by: listSort)
            relatedVersion &+= 1
            relatedSourceVideoId = videoId
        } catch {
            guard playback.nowPlaying?.videoId == videoId else { return }
            relatedError = error.localizedDescription
            relatedSourceVideoId = nil
        }
    }

    /// After resolve/open (`!isBuffering`), clear the previous Related list and fetch for the new track.
    private func scheduleRelatedLoadIfNeeded() {
        guard tab == .related else { return }
        guard let videoId = playback.nowPlaying?.videoId, !videoId.isEmpty else { return }
        guard !playback.isBuffering else { return }
        guard !relatedLoading else { return }
        guard relatedSourceVideoId != videoId else { return }

        related = []
        relatedOriginal = []
        relatedVersion &+= 1
        relatedError = nil
        relatedSourceVideoId = nil
        Task { await loadRelated() }
    }

    private func enterSelectionMode() {
        guard !currentListItems.isEmpty else { return }
        isSelectionMode = true
        selectedIds = []
    }

    private func exitSelectionMode() {
        isSelectionMode = false
        selectedIds = []
    }

    private func toggleSelection(_ id: String) {
        if selectedIds.contains(id) {
            selectedIds.remove(id)
        } else {
            selectedIds.insert(id)
        }
    }

    /// Related rows are reused by video id. Resolve the tapped id against the
    /// current list so a sort cannot start the track that used to sit at that offset.
    private func playRelated(videoId: String) {
        guard let index = related.firstIndex(where: { $0.videoId == videoId }) else { return }
        playback.play(items: related, startAt: index, analyticsSource: "related")
        AppAnalytics.relatedTap()
    }

    private func playLibraryPlaylist(id playlistId: String) {
        guard let store, let playlist = store.playlist(id: playlistId) else { return }
        let items = switchPlaylistItems(playlist, store: store)
        guard !items.isEmpty else { return }
        playback.playPlaylist(
            items: items,
            sourcePlaylistId: playlist.playlistId,
            analyticsSource: "player_playlist"
        )
    }

    private func switchPlaylistItems(_ playlist: LibraryPlaylist, store: LibraryStore) -> [VideoItem] {
        let metaById = Dictionary(uniqueKeysWithValues: store.allMetadata().map { ($0.trackId, $0) })
        if playlist.systemType == SystemPlaylistType.imported {
            return store.offlinePlaylistTracks().map {
                store.displayItem(for: $0.asVideoItem, metaById: metaById)
            }
        }
        let live = store.liveTracksByIdentifier()
        return playlist.entries
            .sorted { $0.position < $1.position }
            .compactMap { entry -> VideoItem? in
                guard let track = store.storedTrack(for: entry, live: live) else { return nil }
                return store.displayItem(for: track.asVideoItem, metaById: metaById)
            }
    }

    private func applySort(_ sort: PlayerListSort) {
        listSort = sort
        switch tab {
        case .upNext:
            if sort == .original {
                // Keep current queue order for Up next "original" (no pre-shuffle snapshot).
                return
            }
            playback.reorderQueue { a, b in compare(a, b, sort: sort) }
        case .related:
            related = sortedItems(relatedOriginal, by: sort)
            relatedVersion &+= 1
        }
    }

    private func sortedItems(_ items: [VideoItem], by sort: PlayerListSort) -> [VideoItem] {
        guard sort != .original else { return items }
        return items.sorted { compare($0, $1, sort: sort) }
    }

    private func compare(_ a: VideoItem, _ b: VideoItem, sort: PlayerListSort) -> Bool {
        switch sort {
        case .original:
            return true
        case .titleAsc:
            return a.title.localizedCaseInsensitiveCompare(b.title) == .orderedAscending
        case .titleDesc:
            return a.title.localizedCaseInsensitiveCompare(b.title) == .orderedDescending
        case .artistAsc:
            return a.channelName.localizedCaseInsensitiveCompare(b.channelName) == .orderedAscending
        }
    }

}

// MARK: - Subviews

/// Progress labels and bar. Owns the playback clock so ticks do not refresh the detail page.
struct PlayerOverlayProgress: View {
    @EnvironmentObject private var progressClock: PlaybackProgressModel
    var onSeek: (Double) -> Void

    var body: some View {
        HStack(spacing: 10) {
            Text(Self.formatTime(progressClock.positionSeconds))
                .font(YTLiteType.tabLabel.monospacedDigit())
                .foregroundStyle(YTLiteColor.onMedia)
                .frame(minWidth: 36, alignment: .leading)

            OrangeProgressBar(
                value: progressClock.positionSeconds,
                total: max(progressClock.durationSeconds, 1),
                trackColor: YTLiteColor.onMedia.opacity(0.35),
                onSeek: onSeek
            )
            .accessibilityElement()
            .accessibilityLabel(L("a11y.progress"))
            .accessibilityValue(
                Lf(
                    "a11y.progress_value",
                    YTLiteAccessibility.formatClock(progressClock.positionSeconds),
                    YTLiteAccessibility.formatClock(progressClock.durationSeconds)
                )
            )
            .accessibilityAdjustableAction { direction in
                let duration = max(progressClock.durationSeconds, 0)
                let step: Double = 15
                switch direction {
                case .increment:
                    onSeek(min(duration, progressClock.positionSeconds + step))
                case .decrement:
                    onSeek(max(0, progressClock.positionSeconds - step))
                @unknown default:
                    break
                }
            }

            Text(Self.formatTime(progressClock.durationSeconds))
                .font(YTLiteType.tabLabel.monospacedDigit())
                .foregroundStyle(YTLiteColor.onMedia)
                .frame(minWidth: 36, alignment: .trailing)
        }
    }

    private static func formatTime(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let total = Int(seconds.rounded(.down))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%d:%02d", m, s)
    }
}

/// Sleep-timer countdown. Subscribes to the clock only while a timer is running.
struct PlayerSleepTimerCountdown: View {
    @EnvironmentObject private var progressClock: PlaybackProgressModel
    let endsAt: Date

    var body: some View {
        let _ = progressClock.sleepTimerTick
        Text(SleepTimerOptions.formatRemaining(max(0, endsAt.timeIntervalSinceNow)))
            .font(YTLiteType.badge)
            .foregroundStyle(YTLiteColor.accent)
            .frame(minWidth: 36)
            .padding(.horizontal, 10)
            .padding(.vertical, YTLiteLayout.rowVertical)
    }
}

private struct OrangeProgressBar: View {
    let value: Double
    let total: Double
    var trackColor: Color = YTLiteColor.onSurface.opacity(0.35)
    var onSeek: (Double) -> Void

    @State private var dragFraction: CGFloat?

    private var fraction: CGFloat {
        if let dragFraction { return dragFraction }
        guard total > 0 else { return 0 }
        return CGFloat(value / total).clamped(to: 0...1)
    }

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let thumb: CGFloat = 10
            let trackH: CGFloat = 3
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(trackColor)
                    .frame(height: trackH)
                Capsule()
                    .fill(YTLiteColor.accent)
                    .frame(width: max(0, width * fraction), height: trackH)
                Circle()
                    .fill(YTLiteColor.accent)
                    .frame(width: thumb, height: thumb)
                    .offset(x: (width * fraction - thumb / 2).clamped(to: 0...(width - thumb)))
            }
            .frame(maxHeight: .infinity, alignment: .center)
            .contentShape(Rectangle())
            // Beat parent canvas dismiss drag so scrubbing always receives the gesture.
            .highPriorityGesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { drag in
                        // Preview only while dragging — seeking on every move floods
                        // AVPlayer and leaves currentTime stuck behind the scrub target.
                        let f = CGFloat(drag.location.x / max(width, 1)).clamped(to: 0...1)
                        dragFraction = f
                    }
                    .onEnded { drag in
                        let f = Double(drag.location.x / max(width, 1)).clamped(to: 0...1)
                        // Seek first so `value` already reflects the target when preview clears.
                        onSeek(f * total)
                        dragFraction = nil
                    }
            )
        }
        .frame(height: 28)
    }
}

/// Applies `highPriorityGesture` only when `enabled` — avoids stealing child drags.
private struct OptionalHighPriorityDrag<G: Gesture>: ViewModifier {
    let enabled: Bool
    let gesture: G

    func body(content: Content) -> some View {
        if enabled {
            content.highPriorityGesture(gesture)
        } else {
            content
        }
    }
}

/// Spinner only. Buffering flips stay in this view.
private struct PlayerBufferingOverlay: View {
    @EnvironmentObject private var playback: PlaybackController

    var body: some View {
        if playback.isBuffering, playback.lastError == nil {
            ProgressView()
                .progressViewStyle(.circular)
                .controlSize(.large)
                .tint(.white)
                .padding(20)
                .background(.black.opacity(0.45), in: Circle())
        }
    }
}

/// Forwards buffering edges without making the queue hash depend on them.
private struct PlayerBufferingWatcher: View {
    @EnvironmentObject private var playback: PlaybackController
    let onChange: (Bool) -> Void

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .onChange(of: playback.isBuffering, initial: false) { _, buffering in
                onChange(buffering)
            }
    }
}

private struct PlayerQueueTabPane: View, Equatable {
    let token: Int
    let tab: PlayerTab
    let queue: [VideoItem]
    let queueIndex: Int
    let related: [VideoItem]
    let relatedLoading: Bool
    let relatedError: String?
    let isSelectionMode: Bool
    let selectedIds: Set<String>
    let onSelectQueueVideoId: (String) -> Void
    let onToggleSelection: (String) -> Void
    let onPlayRelatedVideoId: (String) -> Void
    let onRetryRelated: () -> Void
    let onOpenTrackMenu: (VideoItem) -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.token == rhs.token
    }

    var body: some View {
        switch tab {
        case .upNext:
            // LazyVStack parent already virtualizes; Equatable rows skip non-current rebuilds.
            ForEach(Array(queue.enumerated()), id: \.element.videoId) { index, item in
                PlayerQueueRowView(
                    item: item,
                    index: index,
                    isCurrent: index == queueIndex,
                    isSelectionMode: isSelectionMode,
                    isSelected: selectedIds.contains(item.videoId),
                    onSelect: {
                        if isSelectionMode {
                            onToggleSelection(item.videoId)
                        } else {
                            onSelectQueueVideoId(item.videoId)
                        }
                    },
                    onMore: { onOpenTrackMenu(item) }
                )
                    .equatable()
            }
            if !queue.isEmpty {
                queueEndCaption(L("player.list_end"))
            }
        case .related:
            if relatedLoading && related.isEmpty {
                ProgressView()
                    .tint(YTLiteColor.accent)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, YTLiteLayout.sectionGap)
            } else if let relatedError, related.isEmpty {
                VStack(spacing: YTLiteLayout.stackLoose) {
                    Text(relatedError)
                        .font(YTLiteType.body)
                        .foregroundStyle(YTLiteColor.onSurfaceVariant)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity)
                    Button(action: onRetryRelated) {
                        Text(L("common.retry"))
                            .font(YTLiteType.body.weight(.semibold))
                            .foregroundStyle(YTLiteColor.accent)
                            .padding(.horizontal, YTLiteLayout.stackLoose)
                            .padding(.vertical, YTLiteLayout.rowVertical)
                            .background(YTLiteColor.surfaceVariant, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
                .padding(.vertical, YTLiteLayout.screenPadding)
                .padding(.horizontal, YTLiteLayout.screenPadding)
            } else if related.isEmpty {
                Text(L("player.no_related"))
                    .font(YTLiteType.body)
                    .foregroundStyle(YTLiteColor.onSurfaceVariant)
                    .padding(.vertical, YTLiteLayout.screenPadding)
            } else {
                ForEach(Array(related.enumerated()), id: \.element.videoId) { index, item in
                    PlayerQueueRowView(
                        item: item,
                        index: index,
                        isCurrent: false,
                        isSelectionMode: isSelectionMode,
                        isSelected: selectedIds.contains(item.videoId),
                        onSelect: {
                            if isSelectionMode {
                                onToggleSelection(item.videoId)
                            } else {
                                onPlayRelatedVideoId(item.videoId)
                            }
                        },
                        onMore: { onOpenTrackMenu(item) }
                    )
                    .equatable()
                }
                queueEndCaption(L("player.list_end"))
            }
        }
    }

    private func queueEndCaption(_ text: String) -> some View {
        HStack(spacing: 12) {
            Rectangle()
                .fill(YTLiteColor.onSurfaceVariant.opacity(0.35))
                .frame(height: 1)
            Text(text)
                .font(YTLiteType.meta)
                .foregroundStyle(YTLiteColor.onSurfaceVariant)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
            Rectangle()
                .fill(YTLiteColor.onSurfaceVariant.opacity(0.35))
                .frame(height: 1)
        }
        .padding(.top, YTLiteLayout.stackLoose)
        .padding(.bottom, YTLiteLayout.sectionGap)
    }
}

/// Equatable Up Next / Related row — only the current + previous current rows rebuild on skip.
/// `index` is part of equality so a shuffle/append that moves the row refreshes its tap
/// closure. The closure itself plays `item.videoId`, not the captured offset.
private struct PlayerQueueRowView: View, Equatable {
    let item: VideoItem
    let index: Int
    let isCurrent: Bool
    let isSelectionMode: Bool
    let isSelected: Bool
    let onSelect: () -> Void
    let onMore: () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.index == rhs.index
            && lhs.item.videoId == rhs.item.videoId
            && lhs.item.title == rhs.item.title
            && lhs.item.channelName == rhs.item.channelName
            && lhs.item.durationText == rhs.item.durationText
            && lhs.item.thumbnailURL == rhs.item.thumbnailURL
            && lhs.isCurrent == rhs.isCurrent
            && lhs.isSelectionMode == rhs.isSelectionMode
            && lhs.isSelected == rhs.isSelected
    }

    var body: some View {
        HStack(spacing: YTLiteLayout.stackLoose) {
            if isSelectionMode {
                Button(action: onSelect) {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 20))
                        .foregroundStyle(isSelected ? YTLiteColor.accent : YTLiteColor.onSurfaceVariant)
                        .frame(width: 28, height: 56)
                }
                .buttonStyle(.plain)
            }
            Button(action: onSelect) {
                HStack(spacing: YTLiteLayout.stackLoose) {
                    VideoThumbnail(
                        url: PlaybackSavedCover.resolvedThumbnail(
                            videoId: item.videoId,
                            remote: item.thumbnailURL
                        ),
                        durationText: item.durationText,
                        width: 56,
                        height: 56,
                        cornerRadius: 6,
                        badgePadding: 2
                    )

                    VStack(alignment: .leading, spacing: YTLiteLayout.stackTight) {
                        Text(item.title)
                            .font(YTLiteType.rowTitle)
                            .foregroundStyle(isCurrent ? YTLiteColor.accent : YTLiteColor.onSurface)
                            .lineLimit(1)
                        SongSubtitleLine(
                            videoId: item.videoId,
                            text: item.channelName,
                            font: YTLiteType.meta,
                            color: YTLiteColor.onSurfaceVariant
                        )
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .playableSongAccessibility(
                title: item.title,
                artist: item.channelName,
                duration: item.durationText,
                isLive: item.isLive
            )
            #if targetEnvironment(macCatalyst)
            if isSelectionMode {
                MacSongSaveButton(
                    videoId: item.videoId,
                    thumbnailURL: item.thumbnailURL,
                    isLive: item.isLive
                )
                .frame(width: 36, height: 56)
            } else {
                queueRowMenu
            }
            #else
            if !isSelectionMode {
                queueRowMenu
            }
            #endif
        }
        .padding(.horizontal, YTLiteLayout.stackDefault)
        .padding(.vertical, YTLiteLayout.rowVertical)
        .background(
            isCurrent
                ? YTLiteColor.accent.opacity(0.14)
                : Color.clear,
            in: RoundedRectangle(cornerRadius: YTLiteLayout.thumbRadius)
        )
    }

    private var queueRowMenu: some View {
        MacSongSaveSlot(videoId: item.videoId, thumbnailURL: item.thumbnailURL, isLive: item.isLive) {
            Button(action: onMore) {
                Image(systemName: "ellipsis")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(YTLiteColor.onSurfaceVariant)
                    .frame(width: 36, height: 56)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(L("common.more"))
        }
    }
}

private extension Comparable {
    func clamped(to range: ClosedRange<Self>) -> Self {
        min(max(self, range.lowerBound), range.upperBound)
    }
}

private extension NowPlayingItem {
    var watchShareURL: URL {
        URL(string: CatalogURL.watchURL(videoId: videoId))!
    }
}

/// System share sheet (`UIActivityViewController`) — reliable inside presented sheets
/// where SwiftUI `ShareLink` often fails to present.
struct SystemShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: items, applicationActivities: nil)
        // iPad requires a popover source; anchor to the key window center.
        if let popover = controller.popoverPresentationController {
            let anchor = UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .flatMap(\.windows)
                .first(where: \.isKeyWindow)
            popover.sourceView = anchor
            popover.sourceRect = anchor.map {
                CGRect(x: $0.bounds.midX, y: $0.bounds.midY, width: 1, height: 1)
            } ?? .zero
            popover.permittedArrowDirections = []
        }
        return controller
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

struct SpeedPickerSheet: View {
    @Binding var selected: Float
    @Environment(\.dismiss) private var dismiss
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    private var isCompactHeight: Bool { verticalSizeClass == .compact }

    var body: some View {
        NavigationStack {
            if isCompactHeight {
                landscapeSpeedChoices
            } else {
                speedList
            }
        }
    }

    private var speedList: some View {
        List(PlaybackSpeeds.options, id: \.self) { speed in
                Button {
                    selected = speed
                    dismiss()
                } label: {
                    HStack {
                        Text(
                            speed == 1
                                ? Lf("player.normal_speed", PlaybackSpeeds.formatLabel(speed))
                                : PlaybackSpeeds.formatLabel(speed)
                        )
                        .foregroundStyle(YTLiteColor.onSurface)
                        Spacer()
                        if abs(speed - selected) < 0.001 {
                            Image(systemName: "checkmark")
                                .foregroundStyle(YTLiteColor.accent)
                        }
                    }
                }
                .listRowBackground(YTLiteColor.surfaceElevated)
            }
            .scrollContentBackground(.hidden)
            .background(YTLiteColor.surfaceElevated)
            .navigationTitle(L("player.playback_speed"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L("common.close")) { dismiss() }
                }
            }
    }

    /// Landscape fullscreen is short, so the speeds sit in a wrapping grid instead of a tall list.
    private var landscapeSpeedChoices: some View {
        ScrollView {
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 96), spacing: 8)],
                spacing: 8
            ) {
                ForEach(PlaybackSpeeds.options, id: \.self) { speed in
                    let isSelected = abs(speed - selected) < 0.001
                    Button {
                        selected = speed
                        dismiss()
                    } label: {
                        Text(
                            speed == 1
                                ? Lf("player.normal_speed", PlaybackSpeeds.formatLabel(speed))
                                : PlaybackSpeeds.formatLabel(speed)
                        )
                        .font(isSelected ? YTLiteType.labelEmphasized : YTLiteType.label)
                        .foregroundStyle(isSelected ? YTLiteColor.onAccent : YTLiteColor.onSurface)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(
                            Capsule().fill(isSelected ? YTLiteColor.accent : YTLiteColor.surfaceChip)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(YTLiteLayout.screenPadding)
        }
        .background(YTLiteColor.surfaceElevated)
        .navigationTitle(L("player.playback_speed"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                YTLiteCompactCloseButton { dismiss() }
            }
            .ytLiteHidesSharedBackground()
        }
        .toolbarBackground(YTLiteColor.surfaceElevated, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
    }
}

struct HLSQualityPickerSheet: View {
    @EnvironmentObject private var playback: PlaybackController
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if playback.hlsVariantsLoadFailed {
                    Text(L("player.quality.load_failed"))
                        .font(YTLiteType.meta)
                        .foregroundStyle(YTLiteColor.danger)
                        .listRowBackground(YTLiteColor.surfaceElevated)
                }
                qualityRow(id: nil, title: L("player.quality.auto"))
                ForEach(playback.hlsVariants) { variant in
                    qualityRow(id: variant.id, title: variant.displayLabel)
                }
            }
            .scrollContentBackground(.hidden)
            .background(YTLiteColor.surfaceElevated)
            .navigationTitle(L("player.quality"))
            .navigationBarTitleDisplayMode(.inline)
            .overlay {
                if playback.isLoadingHLSVariants && playback.hlsVariants.isEmpty {
                    ProgressView()
                        .tint(YTLiteColor.accent)
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L("common.close")) { dismiss() }
                }
            }
        }
    }

    private func qualityRow(id: String?, title: String) -> some View {
        Button {
            playback.selectHLSVariant(id)
            dismiss()
        } label: {
            HStack {
                Text(title)
                    .foregroundStyle(YTLiteColor.onSurface)
                Spacer()
                if playback.selectedHLSVariantID == id {
                    Image(systemName: "checkmark")
                        .foregroundStyle(YTLiteColor.accent)
                }
            }
        }
        .listRowBackground(YTLiteColor.surfaceElevated)
    }
}

struct SleepTimerSheet: View {
    @EnvironmentObject private var playback: PlaybackController
    @Environment(\.dismiss) private var dismiss
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    private var options: [Int?] { [nil] + SleepTimerOptions.minutesOptions.map { Optional($0) } }
    private var isCompactHeight: Bool { verticalSizeClass == .compact }

    var body: some View {
        NavigationStack {
            if isCompactHeight {
                landscapeSleepChoices
            } else {
                sleepList
            }
        }
    }

    private var sleepList: some View {
        List(options, id: \.self) { minutes in
                Button {
                    playback.setSleepTimer(minutes: minutes)
                    dismiss()
                } label: {
                    HStack {
                        Text(SleepTimerOptions.formatLabel(minutes: minutes))
                            .foregroundStyle(YTLiteColor.onSurface)
                        Spacer()
                        if minutes == playback.sleepTimerMinutes {
                            Image(systemName: "checkmark")
                                .foregroundStyle(YTLiteColor.accent)
                        }
                    }
                }
                .listRowBackground(YTLiteColor.surfaceElevated)
            }
            .scrollContentBackground(.hidden)
            .background(YTLiteColor.surfaceElevated)
            .navigationTitle(L("player.sleep_timer"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L("common.close")) { dismiss() }
                }
            }
    }

    /// Landscape fullscreen keeps the five choices on one line.
    private var landscapeSleepChoices: some View {
        ScrollView {
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 108), spacing: 8)],
                spacing: 8
            ) {
                ForEach(options, id: \.self) { minutes in
                    let isSelected = minutes == playback.sleepTimerMinutes
                    Button {
                        playback.setSleepTimer(minutes: minutes)
                        dismiss()
                    } label: {
                        Text(SleepTimerOptions.formatLabel(minutes: minutes))
                            .font(isSelected ? YTLiteType.labelEmphasized : YTLiteType.label)
                            .foregroundStyle(isSelected ? YTLiteColor.onAccent : YTLiteColor.onSurface)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                            .background(
                                Capsule().fill(isSelected ? YTLiteColor.accent : YTLiteColor.surfaceChip)
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(YTLiteLayout.screenPadding)
        }
        .background(YTLiteColor.surfaceElevated)
        .navigationTitle(L("player.sleep_timer"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                YTLiteCompactCloseButton { dismiss() }
            }
            .ytLiteHidesSharedBackground()
        }
        .toolbarBackground(YTLiteColor.surfaceElevated, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
    }
}

private struct PlayerListSortSheet: View {
    let selected: PlayerListSort
    var onSelect: (PlayerListSort) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            YTLiteSheetGrabHandle()
            YTLiteSheetTitle(title: L("library.sort_by"))
            Divider().overlay(YTLiteColor.surfaceVariant)

            ForEach(PlayerListSort.allCases, id: \.self) { option in
                YTLiteSheetActionRow(
                    systemImage: "arrow.up.arrow.down",
                    title: option.title,
                    isSelected: option == selected
                ) {
                    onSelect(option)
                    dismiss()
                }
            }
            Spacer(minLength: 12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(YTLiteColor.surfaceElevated)
    }
}

struct AddToPlaylistSheet: View {
    var items: [VideoItem]
    /// Batch selection from player — first row adds to Up next only (no Library mutation).
    var offersCurrentQueue: Bool = false
    var onDone: (() -> Void)? = nil

    @Environment(\.libraryStore) private var store
    @EnvironmentObject private var trackActions: TrackActionPresenter
    @EnvironmentObject private var playback: PlaybackController
    @Environment(\.dismiss) private var dismiss
    /// Inline create form (avoid nested sheet + keyboard dismissing the player stack on device).
    @State private var showCreate = false
    @State private var newName = ""
    @State private var selectedIds: Set<String> = []

    private var title: String {
        items.count > 1 ? Lf("player.save_all_songs_to", items.count) : L("library.save_to")
    }

    private var playlists: [LibraryPlaylist] {
        store?.playlistsInLibraryOrder() ?? []
    }

    var body: some View {
        Group {
            if showCreate {
                createPlaylistContent
            } else {
                playlistPickerContent
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(YTLiteColor.surfaceElevated)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.hidden)
        .presentationBackground(YTLiteColor.surfaceElevated)
        .interactiveDismissDisabled(showCreate)
    }

    private var playlistPickerContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            YTLiteSheetGrabHandle()
            YTLiteSheetTitleBar(
                title: title,
                trailingTitle: L("player.new_playlist"),
                trailingAction: {
                    newName = ""
                    showCreate = true
                }
            )
            Divider().overlay(YTLiteColor.surfaceVariant)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if offersCurrentQueue {
                        YTLiteSheetActionRow(
                            systemImage: "text.append",
                            title: L("player.add_to_current_queue")
                        ) {
                            addToCurrentQueue()
                        }
                    }
                    ForEach(playlists, id: \.playlistId) { playlist in
                        YTLiteSheetActionRow(
                            systemImage: playlistRowIcon(for: playlist),
                            title: displayName(playlist),
                            isSelected: selectedIds.contains(playlist.playlistId)
                        ) {
                            toggle(playlist.playlistId)
                        }
                    }
                }
                .padding(.bottom, 12)
            }

            YTLiteSheetCancelSaveBar(
                saveEnabled: !selectedIds.isEmpty,
                onCancel: { dismiss() },
                onSave: saveSelected
            )
            .padding(.top, 8)
            .padding(.bottom, 28)
        }
    }

    private var createPlaylistContent: some View {
        VStack(spacing: 0) {
            YTLiteSheetGrabHandle()
            YTLiteSheetTitle(title: L("player.new_playlist"))

            Text(L("common.name"))
                .font(YTLiteType.meta)
                .foregroundStyle(YTLiteColor.onSurfaceVariant)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, YTLiteLayout.screenPadding)
                .padding(.bottom, 6)

            YTLiteSheetField(placeholder: L("common.name"), text: $newName)

            Spacer(minLength: 20)

            VStack(spacing: 10) {
                YTLiteSheetPrimaryButton(
                    title: L("common.create"),
                    enabled: !newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ) {
                    let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !name.isEmpty, let store else { return }
                    let playlist = store.createPlaylist(name: name)
                    trackActions.notifyListsChanged()
                    newName = ""
                    showCreate = false
                    selectedIds.insert(playlist.playlistId)
                }
                YTLiteSheetSecondaryButton(title: L("common.cancel")) {
                    newName = ""
                    showCreate = false
                }
            }
            .padding(.bottom, 28)
        }
    }

    private func addToCurrentQueue() {
        // Up next only — never writes Library playlists / SwiftData.
        playback.appendToQueue(items)
        trackActions.showToast(L("toast.added_to_queue"))
        onDone?()
        dismiss()
    }

    private func toggle(_ playlistId: String) {
        if selectedIds.contains(playlistId) {
            selectedIds.remove(playlistId)
        } else {
            selectedIds.insert(playlistId)
        }
    }

    private func saveSelected() {
        let chosen = playlists.filter { selectedIds.contains($0.playlistId) }
        guard !chosen.isEmpty else { return }
        save(to: chosen)
    }

    private func save(to playlists: [LibraryPlaylist]) {
        guard let store else { return }
        let saving = items
        for playlist in playlists {
            for item in saving {
                store.add(item: item, to: playlist)
            }
        }
        trackActions.notifyListsChanged()
        let toast: String
        if playlists.count == 1, let playlist = playlists.first {
            toast = Lf("toast.saved_to", displayName(playlist))
        } else {
            toast = Lf("toast.saved_to_n_playlists", playlists.count)
        }
        trackActions.completePlaylistSave(toast: toast)
        let coverJobs = saving.map { (videoId: $0.videoId, thumbnailURL: $0.thumbnailURL) }
        Task {
            await PlaybackMediaStore.shared.allowCovers(videoIds: coverJobs.map(\.videoId))
            var index = 0
            while index < coverJobs.count {
                let end = min(index + 3, coverJobs.count)
                let slice = Array(coverJobs[index..<end])
                index = end
                var savedIds: [String] = []
                await withTaskGroup(of: String?.self) { group in
                    for job in slice {
                        group.addTask {
                            let file = await PlaybackMediaStore.shared.ensureCover(
                                videoId: job.videoId,
                                thumbnailURL: job.thumbnailURL
                            )
                            return file == nil ? nil : job.videoId
                        }
                    }
                    for await id in group {
                        if let id { savedIds.append(id) }
                    }
                }
                guard !savedIds.isEmpty else { continue }
                await MainActor.run {
                    store.applySavedCovers(videoIds: savedIds)
                    trackActions.notifyListsChanged()
                }
            }
        }
        onDone?()
        dismiss()
    }

    private func displayName(_ playlist: LibraryPlaylist) -> String {
        switch playlist.systemType {
        case SystemPlaylistType.favorites: return L("library.liked")
        case SystemPlaylistType.watchLater: return L("library.watch_later")
        default: return playlist.name
        }
    }

    private func playlistRowIcon(for playlist: LibraryPlaylist) -> String {
        switch playlist.systemType {
        case SystemPlaylistType.favorites: return "hand.thumbsup"
        case SystemPlaylistType.watchLater: return "clock"
        default: return "music.note.list"
        }
    }
}

/// Player chip sheet: pick a library playlist and start playing it.
private struct PlayerSwitchPlaylistSheet: View {
    let currentPlaylistId: String?
    var onSelect: (String) -> Void
    @Environment(\.libraryStore) private var store
    @State private var playlists: [SwitchPlaylistRow] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            YTLiteSheetGrabHandle()
            YTLiteSheetTitle(title: L("player.switch_playlist"))
            Divider().overlay(YTLiteColor.surfaceVariant)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(playlists) { row in
                        let playlist = row.playlist
                        let isCurrent = playlist.playlistId == currentPlaylistId
                        Button {
                            onSelect(playlist.playlistId)
                        } label: {
                            HStack(spacing: YTLiteLayout.stackLoose) {
                                Image(systemName: playlistRowIcon(for: playlist))
                                    .font(.system(size: YTLiteSheetChrome.iconSize, weight: .regular))
                                    .foregroundStyle(YTLiteColor.onSurface)
                                    .frame(width: YTLiteSheetChrome.iconColumn, alignment: .center)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(displayName(playlist))
                                        .font(isCurrent ? YTLiteType.labelEmphasized : YTLiteType.body)
                                        .foregroundStyle(isCurrent ? YTLiteColor.accent : YTLiteColor.onSurface)
                                    Text(Lf("common.n_songs", row.songCount))
                                        .font(YTLiteType.meta)
                                        .foregroundStyle(YTLiteColor.onSurfaceVariant)
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, YTLiteLayout.screenPadding)
                            .padding(.vertical, YTLiteSheetChrome.rowVertical)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.bottom, 12)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(YTLiteColor.surfaceElevated)
        .onAppear { reloadPlaylists() }
    }

    private func reloadPlaylists() {
        var items = store?.playlistsInLibraryOrder() ?? []
        if let imported = store?.importedPlaylist() {
            if let likedIndex = items.firstIndex(where: { $0.systemType == SystemPlaylistType.favorites }) {
                items.insert(imported, at: likedIndex + 1)
            } else {
                items.insert(imported, at: 0)
            }
        }
        let importedCount = store?.offlinePlaylistTracks().count ?? 0
        playlists = items.compactMap { playlist in
            guard let store else { return nil }
            let count = playlist.systemType == SystemPlaylistType.imported
                ? importedCount
                : store.resolvedTrackCount(for: playlist)
            guard count > 0 else { return nil }
            return SwitchPlaylistRow(playlist: playlist, songCount: count)
        }
    }

    private func displayName(_ playlist: LibraryPlaylist) -> String {
        switch playlist.systemType {
        case SystemPlaylistType.favorites: return L("library.liked")
        case SystemPlaylistType.watchLater: return L("library.watch_later")
        case SystemPlaylistType.imported: return L("import.list.title")
        default: return playlist.name
        }
    }

    private func playlistRowIcon(for playlist: LibraryPlaylist) -> String {
        switch playlist.systemType {
        case SystemPlaylistType.favorites: return "hand.thumbsup"
        case SystemPlaylistType.imported: return "square.and.arrow.down"
        default: return "music.note.list"
        }
    }
}

private struct SwitchPlaylistRow: Identifiable {
    var id: String { playlist.playlistId }
    let playlist: LibraryPlaylist
    let songCount: Int
}
