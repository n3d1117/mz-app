import ImageIO
import Metal
import MZCore
#if os(macOS)
import AppKit
import ZeroKitMac
#else
import PhotosUI
import UIKit
import ZeroKitIOS
#endif
import UniformTypeIdentifiers
import ZeroKitCore

/// A decoded picture, over white like the site's canvas.
nonisolated struct Bitmap: Sendable {
    let image: CGImage
    var size: CGSize { CGSize(width: image.width, height: image.height) }

    init(_ image: CGImage) { self.image = image }

    init?(_ data: Data, limit: Int) {
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: max(1, limit)]
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let flat = Self.flat(image) else { return nil }
        self.image = flat
    }

    static func flat(_ image: CGImage, short: Int = .max) -> CGImage? {
        let scale = min(1, CGFloat(short) / CGFloat(min(image.width, image.height)))
        let rect = CGRect(x: 0, y: 0, width: max(1, (CGFloat(image.width) * scale).rounded()), height: max(1, (CGFloat(image.height) * scale).rounded()))
        guard let c = CGContext(data: nil, width: Int(rect.width), height: Int(rect.height), bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        c.setFillColor(gray: 1, alpha: 1)
        c.fill(rect)
        c.interpolationQuality = .high
        c.draw(image, in: rect)
        return c.makeImage()
    }

    func texture(_ device: any MTLDevice) -> (any MTLTexture)? {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: image.width, height: image.height, mipmapped: false)
        guard let bytes = image.dataProvider?.data, let texture = device.makeTexture(descriptor: descriptor) else { return nil }
        texture.replace(region: MTLRegionMake2D(0, 0, image.width, image.height), mipmapLevel: 0, withBytes: CFDataGetBytePtr(bytes), bytesPerRow: image.bytesPerRow)
        return texture
    }

    static func type(_ data: Data) -> UTType? {
        CGImageSourceCreateWithData(data as CFData, nil).flatMap(CGImageSourceGetType).flatMap { UTType($0 as String) }
    }

    @concurrent static func read(_ data: Data, limit: Int) async -> Bitmap? { Bitmap(data, limit: limit) }
}

/// A picture ready to send, within what the room takes.
nonisolated struct ChatAttachment: Sendable {
    struct Problem: Error { let message: String }
    static var unreadable: Problem { Problem(message: t("Could not read this image. Try a JPEG, PNG or WebP file.")) }

    let jpeg: Data
    let bitmap: Bitmap

    @concurrent static func make(_ data: Data?) async throws(Problem) -> ChatAttachment {
        guard let data else { throw unreadable }
        guard data.count <= 20 * 1024 * 1024 else { throw Problem(message: t("Choose an image up to 20 MB.")) }
        guard let bitmap = Bitmap(data, limit: 1024) else { throw unreadable }
        for quality in [0.94, 0.82, 0.65, 0.45] {
            let jpeg = NSMutableData()
            guard let file = CGImageDestinationCreateWithData(jpeg, UTType.jpeg.identifier as CFString, 1, nil) else { break }
            CGImageDestinationAddImage(file, bitmap.image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
            if CGImageDestinationFinalize(file), jpeg.length <= 480 * 1024 { return ChatAttachment(jpeg: jpeg as Data, bitmap: bitmap) }
        }
        throw unreadable
    }
}

/// The small pictures of the messages in view, read as they come up.
final class ChatPhotos {
    private enum State {
        case loading
        case failed(ContinuousClock.Instant)
        case ready(any MTLTexture)
    }

    var changed: () -> Void = {}
    private var made: [String: (state: State, used: Int)] = [:]
    private var turn = 0
    private let device: any MTLDevice

    init(_ device: any MTLDevice) { self.device = device }

    func texture(_ id: String, limit: Int) -> (any MTLTexture)? {
        turn += 1
        switch made[id]?.state {
        case .ready(let texture):
            made[id]?.used = turn
            return texture
        case .loading: return nil
        case .failed(let time) where time.duration(to: .now) < .seconds(10): return nil
        default: break
        }
        made[id] = (.loading, turn)
        Task { [weak self] in
            var bitmap: Bitmap?
            if let data = try? await MZClient().chatImage(id) { bitmap = await Bitmap.read(data, limit: limit) }
            guard let self else { return }
            made[id]?.state = bitmap?.texture(device).map(State.ready) ?? .failed(.now)
            if made.count > 60, let oldest = made.min(by: { $0.value.used < $1.value.used }) { made[oldest.key] = nil }
            changed()
        }
        return nil
    }

    func clear() { made = [:] }
}

/// A message's picture at full size, over the dimmed room.
final class PhotoViewer: NSObject, ZeroKitIOSPageController {
    private final class Scrim: ModalView {
        var owner: PhotoViewer?
        override func accessibilityPerformEscape() -> Bool {
            owner?.close()
            return true
        }
        override func layoutSubviews() {
            super.layoutSubviews()
            owner?.layout()
        }
        #if os(macOS)
        override func confirm() { owner?.close() }
        override func mouseUp(with event: NSEvent) { owner?.close() }
        #else
        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
            if touches.first?.view === self { owner?.close() } else { super.touchesEnded(touches, with: event) }
        }
        #endif
    }

    let row: ChatLog.Row
    var failed: () -> Void = {}
    var actions: [(title: String, symbol: String, run: () -> Void)] = []
    private var news: String?
    private var telling: Task<Void, Never>?
    private let photo: ChatPhoto
    private let scrim = Scrim()
    private let canvas = try! ZeroKitIOSCanvasView { name, size, _, scale in
        MainActor.assumeIsolated { Sprites.rasterize(name, size, scale) }
    }
    private var texture: (any MTLTexture)?
    private var loading: Task<Void, Never>?
    private var picture = CGRect.zero
    private var head: CGFloat = 44

    init?(_ row: ChatLog.Row, thumb: (any MTLTexture)?, in view: UIView) {
        guard let photo = row.photo else { return nil }
        (self.row, self.photo, texture) = (row, photo, thumb)
        super.init()
        canvas.controller = self
        canvas.rendersOnChangeOnly = true
        view.endEditing(true)
        scrim.owner = self
        scrim.frame = view.bounds
        scrim.autoresizingMask = .fills
        scrim.backgroundColor = UIColor(red: 13 / 255, green: 9 / 255, blue: 35 / 255, alpha: 0.81)
        #if os(iOS)
        scrim.accessibilityViewIsModal = true
        #endif
        #if os(iOS)
        canvas.addInteraction(UIContextMenuInteraction(delegate: self))
        canvas.accessibilityActions = { [weak self] id in
            guard let self, id == "photo" else { return [] }
            return actions.map { action in UIAccessibilityCustomAction(name: action.title) { _ in action.run(); return true } }
        }
        #else
        canvas.menuItems = { [weak self] id in
            guard let self, id == "photo" else { return [] }
            return actions.map { ActionItem($0.title, symbol: $0.symbol, run: $0.run) }
        }
        canvas.accessibilityActions = { [weak self] id in
            guard let self, id == "photo" else { return [] }
            return actions.map { action in NSAccessibilityCustomAction(name: action.title) { action.run(); return true } }
        }
        #endif
        scrim.addSubview(canvas)
        scrim.alpha = 0
        view.addSubview(scrim)
        layout()
        UIView.animate(withDuration: 0.15) { self.scrim.alpha = 1 }
        UIAccessibility.post(notification: .screenChanged, argument: canvas)
        #if os(macOS)
        scrim.focus()
        #endif
        loading = Task { [weak self] in
            var bitmap: Bitmap?
            if let data = try? await MZClient().chatImage(row.id, full: true) { bitmap = await Bitmap.read(data, limit: 1024) }
            guard let self, !Task.isCancelled else { return }
            guard let full = bitmap?.texture(canvas.renderContext.atlas.device) else {
                close()
                return failed()
            }
            texture = full
            canvas.requestRender()
        }
    }

    /// Says how an action went in place of the author.
    func tell(_ text: String) {
        news = text
        canvas.requestRender()
        telling?.cancel()
        telling = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard let self, !Task.isCancelled else { return }
            news = nil
            canvas.requestRender()
        }
    }

    func close() {
        guard scrim.owner != nil else { return }
        loading?.cancel()
        telling?.cancel()
        scrim.owner = nil
        UIView.animate(withDuration: 0.15, animations: { self.scrim.alpha = 0 }, completion: { _ in self.scrim.removeFromSuperview() })
        UIAccessibility.post(notification: .screenChanged, argument: nil)
    }

    private func layout() {
        let area = scrim.bounds.inset(by: scrim.topmost.safeAreaInsets).intersection(scrim.unfolded).insetBy(dx: 10, dy: 10)
        guard area.width > 0, area.height > head else { return }
        head = max(44, Zoom(scrim.traitCollection).bar(14) * 1.5)
        let scale = min(1, (area.width - 2) / CGFloat(photo.width), (area.height - head - 2) / CGFloat(photo.height))
        let size = CGSize(width: max(1, (CGFloat(photo.width) * scale).rounded()), height: max(1, (CGFloat(photo.height) * scale).rounded())), width = max(size.width, min(area.width - 2, 260))
        picture = CGRect(x: 1 + (width - size.width) / 2, y: 1 + head, width: size.width, height: size.height)
        canvas.resize(CGSize(width: width + 6, height: head + size.height + 6))
        canvas.center = CGPoint(x: area.midX + 2, y: area.midY + 2)
        canvas.requestRender()
    }

    func step(dt: Float, viewportPt: CGSize, safeArea: UIEdgeInsets, now: CFTimeInterval) -> Bool { false }

    func buildScene(ctx: RenderContext, viewportPt: CGSize, safeArea: UIEdgeInsets, scale: Float, isLightMode: Bool, activeTouchPt: CGPoint?, pressedID: String?) {
        let pen = Pen(ctx: ctx, theme: .dark, pressed: pressedID), panel = CGRect(x: 0, y: 0, width: viewportPt.width - 4, height: viewportPt.height - 4)
        let zoom = Zoom(scrim.traitCollection), size = zoom.bar(14), small = zoom.bar(12), middle = 1 + head / 2, name = "@" + row.name, room = "\(photo.width) × \(photo.height)"
        ctx.clearColor = Color(0x0d0923)
        pen.fill(panel.offsetBy(dx: 4, dy: 4), Color(0x0e0c21))
        pen.fill(panel, Color(0x676183))
        pen.fill(panel.insetBy(dx: 1, dy: 1), Color(0x211e3b))
        if let news { pen.text(Fonts.fit(news, .regular, size, in: panel.width - 60), x: 12, middle: middle, .regular, size, Color(0xfffefa)) }
        let shown = news != nil ? "" : Fonts.fit(name, .monoBold, size, in: panel.width - 60), after = 12 + Fonts.width(shown, .monoBold, size) + 10
        pen.text(shown, x: 12, middle: middle, .monoBold, size, Color(0x8ce4bb))
        if news == nil, after + Fonts.width(room, .mono, small) < panel.width - 46 { pen.text(room, x: after, middle: middle, .mono, small, Color(0xc6c5d6)) }
        pen.hit("author", CGRect(x: 0, y: 0, width: panel.width - 46, height: head), role: .heading, label: name + ", " + room, isInteractive: false)
        pen.text("×", x: panel.width - 23 - Fonts.width("×", .regular, 24) / 2, middle: middle, .regular, 24, Color(0xfffefa))
        pen.hit("close", CGRect(x: panel.width - 45, y: 1, width: 44, height: head), label: t("Close image"), z: 1, radius: 0, tint: Color(0xffdc76))
        if let texture { ctx.addIconSprite(picture, texture: texture, layer: pen.layer) }
        pen.hit("photo", picture, role: .image, label: row.text.isEmpty ? t("Image from @\(row.name)") : row.text, isInteractive: false)
    }

    func handleTap(id: String, pointPt: CGPoint) { if id == "close" { close() } }
}

#if os(iOS)
extension PhotoViewer: UIContextMenuInteractionDelegate {
    func contextMenuInteraction(_ interaction: UIContextMenuInteraction, configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
        guard picture.contains(location), !actions.isEmpty else { return nil }
        let actions = actions
        return UIContextMenuConfiguration(actionProvider: { _ in
            UIMenu(children: actions.map { action in UIAction(title: action.title, image: UIImage(systemName: action.symbol)) { _ in action.run() } })
        })
    }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction, configuration: UIContextMenuConfiguration,
                                highlightPreviewForItemWithIdentifier identifier: any NSCopying) -> UITargetedPreview? {
        let scale = canvas.traitCollection.displayScale, crop = CGRect(x: picture.minX * scale, y: picture.minY * scale, width: picture.width * scale, height: picture.height * scale)
        let size = canvas.bounds.size, ctx = RenderContext(atlas: canvas.renderContext.atlas)
        ctx.beginFrame(viewportPt: size, scale: Float(scale), isLightMode: false)
        buildScene(ctx: ctx, viewportPt: size, safeArea: .zero, scale: Float(scale), isLightMode: false, activeTouchPt: nil, pressedID: nil)
        guard let image = try? canvas.compositor.encodeOffscreen(scene: ctx.finishScene()).image.cropping(to: crop),
              let image = image.copy(colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!) else { return nil }
        let still = UIImageView(image: UIImage(cgImage: image, scale: scale, orientation: .up)), parameters = UIPreviewParameters()
        still.frame.size = picture.size
        parameters.visiblePath = UIBezierPath(rect: still.bounds)
        return UITargetedPreview(view: still, parameters: parameters, target: UIPreviewTarget(container: scrim, center: canvas.convert(CGPoint(x: picture.midX, y: picture.midY), to: scrim)))
    }
}
#endif

// MARK: Choosing

#if os(macOS)
enum PhotoPicker {
    /// Asks for a picture, then hands over how to read it.
    static func show(over page: CanvasViewController, _ picked: @escaping (@escaping @Sendable () async -> Data?) -> Void) {
        guard let window = page.view.window else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.beginSheetModal(for: window) { answer in
            guard answer == .OK, let url = panel.url else { return }
            picked { await contents(url) }
        }
    }

    @concurrent private nonisolated static func contents(_ url: URL) async -> Data? { try? Data(contentsOf: url) }

    static func copy(_ data: Data, _ type: UTType) {
        guard let image = NSImage(data: data) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([image])
    }

    /// The pictures on a pasteboard, copied or dragged from another app.
    static func photos(on board: NSPasteboard) -> [@Sendable () async -> Data?] {
        let files = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true, .urlReadingContentsConformToTypes: [UTType.image.identifier]]) as? [URL] ?? []
        if !files.isEmpty { return files.map { url in { await contents(url) } } }
        guard board.string(forType: .string) == nil, let data = board.data(forType: .png) ?? board.data(forType: .tiff) else { return [] }
        return [{ data }]
    }
}
#else
final class PhotoPicker: NSObject, PHPickerViewControllerDelegate {
    private static var open: PhotoPicker?
    private let picked: (@escaping @Sendable () async -> Data?) -> Void

    private init(_ picked: @escaping (@escaping @Sendable () async -> Data?) -> Void) { self.picked = picked }

    /// Asks for a picture, then hands over how to read it.
    static func show(over page: CanvasViewController, _ picked: @escaping (@escaping @Sendable () async -> Data?) -> Void) {
        var configuration = PHPickerConfiguration()
        configuration.filter = .images
        // Turns HEIC into JPEG, as Safari does for the site.
        configuration.preferredAssetRepresentationMode = .compatible
        let picker = PHPickerViewController(configuration: configuration), delegate = PhotoPicker(picked)
        open = delegate
        picker.delegate = delegate
        page.present(picker, animated: true)
    }

    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        picker.dismiss(animated: true)
        Self.open = nil
        if let provider = results.first?.itemProvider { picked(Self.reader(provider)) }
    }

    static func copy(_ data: Data, _ type: UTType) { UIPasteboard.general.setData(data, forPasteboardType: type.identifier) }

    /// Adds a picture to the library, which asks the member the first time. False without their permission.
    @concurrent nonisolated static func save(_ data: Data) async throws -> Bool {
        guard await PHPhotoLibrary.requestAuthorization(for: .addOnly) == .authorized else { return false }
        try await PHPhotoLibrary.shared().performChanges { PHAssetCreationRequest.forAsset().addResource(with: .photo, data: data, options: nil) }
        return true
    }

    /// The pictures copied or dragged from another app.
    static func photos(in providers: [NSItemProvider]) -> [@Sendable () async -> Data?] {
        providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.image.identifier) }.map(reader)
    }

    private static func reader(_ provider: NSItemProvider) -> @Sendable () async -> Data? {
        let types = provider.registeredTypeIdentifiers.compactMap { UTType($0) }, type = types.first { $0.conforms(to: .jpeg) || $0.conforms(to: .png) } ?? .image
        nonisolated(unsafe) let provider = provider
        return {
            await withCheckedContinuation { done in _ = provider.loadDataRepresentation(for: type) { data, _ in done.resume(returning: data) } }
        }
    }
}
#endif
