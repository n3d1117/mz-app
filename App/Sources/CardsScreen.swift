import MZCore
#if os(macOS)
import AppKit
#else
import UIKit
#endif
import ZeroKitCore

nonisolated extension Ink {
    enum Swatch { case yellow, red, clear }

    /// The little card before a warning or a ban.
    static func card(_ kind: Swatch, x: CGFloat, middle: CGFloat, zoom: Zoom) -> [Box] {
        let rect = CGRect(x: x, y: (middle - zoom.icon(8.5)).rounded(), width: zoom.icon(12).rounded(), height: zoom.icon(17).rounded()), inside = rect.insetBy(dx: 1, dy: 1)
        if kind == .clear { return [Box(rect: rect, fill: .border), Box(rect: inside, fill: .paper)] }
        return [Box(rect: rect.offsetBy(dx: 1, dy: 1), fill: .ink), Box(rect: rect, fill: .ink), Box(rect: inside, fill: kind == .yellow ? .yellow : .red)]
    }
}

/// The member's own warnings and bans, each with its appeal.
final class CardsScreen: CanvasPage {
    var act: (String) -> Void = { _ in }
    var go: (URL) -> Void = { _ in }
    var loadNext: (String) -> Void = { _ in }
    var zoom: Zoom { didSet { needsLayout = true } }
    var hasFailed = false
    var page: CardsPage? { didSet { needsLayout = true } }
    var isBusy = false {
        didSet {
            note.isEditable = !isBusy
            needsLayout = true
        }
    }
    /// The card being appealed.
    private(set) var open: Card.Appeal? { didSet { needsLayout = true } }
    private var drafts: [Card.Appeal: String] = [:]
    let note = TextArea()
    private let scrollView: UIScrollView
    private var form: FormLayout?
    private var disclosures: [(id: String, isOpen: Bool, rect: CGRect)] = []
    private var end: CGFloat = 0
    private var origin: CGFloat = 0
    private var width: CGFloat = 0
    private var needsLayout = true

    init(zoom: Zoom, scrollView: UIScrollView) {
        (self.zoom, self.scrollView) = (zoom, scrollView)
        note.limit = 600
        note.identify("cards.note")
        note.isHidden = true
    }

    func setNeedsLayout() { needsLayout = true }
    /// Where the appeal ends, with its button, in the scroll view's coordinates.
    var bottom: CGFloat { origin + end }

    func toggle(_ n: Int) {
        guard !isBusy, let appeal = page?.cards[n].appeal else { return }
        scrollView.endEditing(true)
        if let open { drafts[open] = note.content }
        open = open == appeal ? nil : appeal
        note.content = open.flatMap { drafts[$0] } ?? ""
    }

    func sent() {
        if let open { drafts[open] = nil }
        open = nil
        note.content = ""
    }

    private var top: CGFloat { Pen.toolbarHeight(zoom, community: false, tabs: false) }
    private var button: CGFloat { (zoom(14) * 1.35 + 20).rounded() }

    private func build(_ page: CardsPage, _ width: CGFloat) -> FormLayout {
        var form = FormLayout(zoom, x: zoom.gutter, width: zoom.column(width))
        disclosures = []
        form.flow.y = 17
        form.text(page.title, size: 22, leading: 28.6, font: .bold, role: .heading)
        form.flow.y += 15
        form.text(page.rules, size: 13, leading: 19.5, tone: .muted)
        form.flow.y += 15
        if page.notice != nil {
            let control = Control(id: "cards.ack", title: t("Mark notices as read"), isSecondary: true, isEnabled: !isBusy)
            form.control(control, x: form.x, width: min(control.width(zoom), form.width - 2), height: button)
            form.flow.y += button + 17
        }
        if page.cards.isEmpty { form.text(t("No moderation notices.")) }
        for (n, card) in page.cards.enumerated() { row(card, n, &form) }
        form.flow.y += 46
        return form
    }

    private func row(_ card: Card, _ n: Int, _ form: inout FormLayout) {
        form.box(CGRect(x: form.x, y: form.flow.y, width: form.width, height: 1), .line)
        form.flow.y += 17
        let top = form.flow.y, size = zoom(14), line = zoom(21), indent = zoom.icon(12) + 8, end = form.x + form.width
        var x = form.x
        form.flow.ink.boxes += Ink.card(card.isYellow ? .yellow : .red, x: x, middle: top + line / 2, zoom: zoom)
        for (n, piece) in [(card.label, FontRole.bold, size), (card.reason, .regular, size), (card.stamp, .regular, zoom(12))].enumerated() {
            let wide = Fonts.width(piece.0, piece.1, piece.2)
            if n == 0 { x += indent } else if x + wide > end {
                x = form.x
                form.flow.y += line + 4
            }
            form.piece(Fonts.fit(piece.0, piece.1, piece.2, in: end - x), x: x, middle: form.flow.y + line / 2, piece.1, piece.2, .ink)
            x += wide + 16
        }
        form.describe([card.label, card.reason, card.stamp].joined(separator: ", "), CGRect(x: form.x, y: top, width: form.width, height: form.flow.y + line - top))
        form.flow.y += line + 8
        var spans = [Markdown.Span(text: card.status)]
        if let link = card.link { spans += [Markdown.Span(text: " · "), Markdown.Span(text: link.title, link: URL(string: link.path, relativeTo: MZClient.site)?.absoluteURL)] }
        form.text(spans, size: 14, leading: 21)
        form.flow.y += 8
        for note in card.notes {
            if let title = note.title { form.text(title, size: 14, leading: 21, font: .bold) }
            form.text(note.text, size: 14, leading: 21)
            form.flow.y += 8
        }
        if let appeal = card.appeal {
            let isOpen = open == appeal, title = t("Appeal"), start = form.flow.y
            form.piece(title, x: form.x + zoom.icon(10) + 5, middle: start + line / 2, .medium, size, .active)
            disclosures.append(("card.\(n)", isOpen, CGRect(x: form.x, y: start - 8, width: zoom.icon(10) + 13 + Fonts.width(title, .medium, size), height: line + 16)))
            form.flow.y += line + 8
            if isOpen {
                form.flow.y += 4
                form.text(t("What should another moderator review?"), size: 14, leading: 21, font: .semibold)
                form.flow.y += 5
                note.name(t("What should another moderator review?"))
                note.style(zoom)
                form.field(note, height: max(zoom(16) * 1.45 * 3 + 20, note.fitted(form.width)))
                form.flow.y += 14
                let control = Control(id: "cards.appeal", title: t("Submit appeal"), isEnabled: !isBusy)
                form.control(control, x: form.x, width: min(control.width(zoom), form.width - 2), height: button)
                form.flow.y += button + 10
                self.end = form.flow.y
            }
        }
        form.flow.y += 8
    }

    func step(dt: Float, viewportPt: CGSize, safeArea: UIEdgeInsets, now: CFTimeInterval) -> Bool {
        if width != viewportPt.width || needsLayout, form == nil || !scrollView.isDragging && !scrollView.isDecelerating {
            needsLayout = false
            width = viewportPt.width
            form = page.map { build($0, width) }
            note.isHidden = form?.fields.isEmpty ?? true
        }
        origin = safeArea.top + top
        form?.place(y: origin)
        let size = CGSize(width: width, height: origin + (form?.flow.y ?? 0) + (hasFailed ? 160 : 0) + safeArea.bottom)
        if scrollView.contentSize != size { scrollView.contentSize = size }
        if let next = page?.next, !hasFailed, size.height - viewportPt.height - scrollView.contentOffset.y < viewportPt.height * 2 { loadNext(next) }
        return scrollView.isTracking || scrollView.isDecelerating
    }

    func buildScene(ctx: RenderContext, viewportPt: CGSize, safeArea: UIEdgeInsets, scale: Float, isLightMode: Bool, activeTouchPt: CGPoint?, pressedID: String?) {
        draw(ctx, viewportPt, top: safeArea.top - scrollView.contentOffset.y, isLightMode: isLightMode, pressedID: pressedID)
        let offset = scrollView.contentOffset.y, past = Float(min(1, max(0, (offset - top) / 30)))
        Masthead.edge(ctx, safeArea: safeArea, offset: offset, tint: Theme.night + (ctx.clearColor - Theme.night) * past)
    }

    func draw(_ ctx: RenderContext, _ viewportPt: CGSize, top: CGFloat, isLightMode: Bool, pressedID: String?) {
        let pen = Pen(ctx: ctx, theme: isLightMode ? .light : .dark, pressed: pressedID), width = viewportPt.width, y = top + self.top
        ctx.clearColor = pen.theme.paper
        if top > 0 { pen.fill(CGRect(x: 0, y: 0, width: width, height: top), Theme.night) }
        if y > -pen.margin { pen.toolbar(width: width, y: top, zoom: zoom, toolbar) }
        if hasFailed { pen.retry(width: width, y: y + (form?.flow.y ?? 0), zoom: zoom) }
        guard let form else { return }
        form.draw(pen, y: y, isEnabled: !isBusy)
        for item in disclosures {
            let side = zoom.icon(10), rect = item.rect.offsetBy(dx: 0, dy: y)
            pen.icon(item.isOpen ? .opened : .closed, side, at: CGPoint(x: rect.minX + side / 2, y: rect.midY), pen.theme.active)
            pen.hit(item.id, rect, label: t("Appeal"), value: item.isOpen ? "expanded" : "collapsed", z: 1, radius: 4)
        }
        for link in form.flow.ink.links { pen.hit("link.\(link.id)", link.rect.offsetBy(dx: 0, dy: y).insetBy(dx: -4, dy: -6), role: .link, label: link.label, z: 1, radius: 4) }
    }

    var toolbar: Toolbar { Toolbar(showsTabs: false) }
    var chromeHeight: CGFloat { top }

    private func url(_ id: String) -> URL? { form?.flow.ink.links.first { "link.\($0.id)" == id }?.url }

    func handleTap(id: String, pointPt: CGPoint) {
        if let url = url(id) { go(url) } else { act(id) }
    }

    func menu(for id: String) -> Menu? { url(id).map { Menu(items: [.opener(id, $0), .copyLink($0), .share($0)]) } }
}

final class CardsViewController: CanvasViewController {
    private lazy var screen = CardsScreen(zoom: fit, scrollView: scrollView)
    private var loading: Task<Void, Never>?
    private let epoch = Session.shared.epoch

    override var address: String? { "/account/cards" }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = t("My moderation notices")
        page = screen
        host(screen.note)
        screen.go = { [weak self] in self?.open($0) }
        screen.loadNext = { [weak self] in self?.load($0) }
        screen.act = { [weak self] in self?.act($0) }
        screen.note.edited = { [weak self] in
            self?.screen.setNeedsLayout()
            self?.canvas.requestRender()
        }
    }

    override func resized() { screen.zoom = fit }

    isolated deinit { loading?.cancel() }

    override func viewIsAppearing(_ animated: Bool) {
        super.viewIsAppearing(animated)
        if screen.page == nil { load() }
    }

    override func viewerChanged() {
        guard epoch == Session.shared.epoch else {
            navigationController?.leave(self)
            return
        }
        load()
    }

    override var typing: (field: any FormField, bottom: CGFloat)? {
        guard screen.note.hasFocus else { return nil }
        let room = view.bounds.height - max(covered, view.safeAreaInsets.bottom) - view.safeAreaInsets.top - 16, frame = screen.note.frame
        return (screen.note, max(frame.maxY + 8, min(screen.bottom, frame.minY + room)))
    }

    private func act(_ id: String) {
        switch id {
        case "account": showAccount()
        case "login": logIn()
        case "retry": load(screen.page?.next)
        case "cards.ack":
            guard let notice = screen.page?.notice else { return }
            send { try await $0.acknowledge(notice, csrf: $1) }
        case "cards.appeal": appeal()
        default:
            guard id.hasPrefix("card."), let n = Int(id.dropFirst(5)) else {
                view.endEditing(true)
                return
            }
            screen.toggle(n)
        }
    }

    private func appeal() {
        guard let card = screen.open else { return }
        guard !screen.note.isBlank else {
            Haptics.fail(view)
            _ = screen.note.focus()
            return
        }
        let note = screen.note.content
        send(done: { [weak self] in self?.screen.sent() }) { try await $0.appeal(card, note, csrf: $1) }
    }

    private func send(done: @escaping () -> Void = {}, _ work: @escaping (MZClient, String) async throws -> Void) {
        guard !screen.isBusy, let page = screen.page else { return }
        view.endEditing(true)
        screen.isBusy = true
        Task { [weak self] in
            do {
                try await work(MZClient(), page.csrf)
                guard let self, epoch == Session.shared.epoch else { return }
                done()
                Haptics.confirm(view)
                _ = await refresh()
                await Session.shared.refresh()
            } catch {
                guard let self, epoch == Session.shared.epoch else { return }
                fail(error, unsure: t("Connection interrupted. Reload to check before trying again."))
            }
            self?.screen.isBusy = false
            self?.canvas.requestRender()
        }
    }

    private func load(_ path: String? = nil) {
        guard loading == nil else { return }
        screen.hasFailed = false
        loading = Task { [weak self] in
            do {
                let page = try await MZClient().cards(path ?? "/account/cards")
                guard let self, !Task.isCancelled else { return }
                show(page, after: path == nil ? nil : screen.page)
            } catch {
                guard let self, !Task.isCancelled else { return }
                screen.hasFailed = true
                askRules(error)
            }
            guard !Task.isCancelled else { return }
            self?.loading = nil
            self?.canvas.requestRender()
        }
    }

    private func show(_ page: CardsPage, after old: CardsPage? = nil) {
        var page = page
        if let old {
            page.cards = old.cards + page.cards
            page.notice = old.notice
        }
        title = page.title
        screen.page = page
    }

    override func refresh() async -> Bool {
        loading?.cancel()
        var isDone = false
        let task = Task {
            do {
                let page = try await MZClient().cards()
                guard !Task.isCancelled else { return }
                screen.hasFailed = false
                show(page)
                isDone = true
            } catch {
                if !Task.isCancelled { askRules(error) }
            }
        }
        // Keeps the next page from being asked for meanwhile.
        loading = task
        await task.value
        if loading == task { loading = nil }
        return isDone
    }
}
