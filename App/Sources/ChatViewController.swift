import MZCore
#if os(macOS)
import AppKit
#else
import UIKit
#endif
import ZeroKitCore

final class ChatViewController: CanvasViewController {
    private lazy var screen = ChatScreen(zoom: fit, scrollView: scrollView, device: canvas.renderContext.atlas.device)
    private var bar: ChatBar { screen.bar }
    private let room = ChatRoom()
    private let chime = Chime()
    private let epoch = Session.shared.epoch
    private var made: [String: ChatRow] = [:]
    private var opened: Set<String> = []
    private var fresh: Set<String> = []
    private var isLaying = false, needsLayout = false
    private var ticking: Task<Void, Never>?
    private var saving: Task<Void, Never>?
    private var isAsking = false
    /// A mention whose message has yet to be loaded.
    private var pending: (row: String, source: String)?
    private weak var dialog: Dialog?
    private weak var panel: ChatPanel?
    private weak var viewer: PhotoViewer?
    private var attaching = 0
    /// The message about to be removed, and whose it is in a profile.
    private var removing: (dialog: Dialog, id: String)?
    private var viewing: String?
    private var toasting: Task<Void, Never>?
    /// The marked message the reader was last brought to.
    private var met: String?
    /// What the member could do when they were last here, to show at once.
    private static var known: (epoch: Int, until: Int, terms: ChatTerms?) = (-1, 0, nil)
    /// The question about a ban, and the vote it is about unless it starts one.
    private var asked: (dialog: Dialog, vote: String?)?
    /// The last message sent, whose arrival brings the reader back to the end.
    private var isFollowing = false
    private var hasShown = false
    /// Moves with the keyboard, for the drawing to follow.
    private let follower = UIView()

    override var address: String? { "/chat" }
    override var refreshes: Bool { false }
    override var insetsKeyboard: Bool { false }
    override var readable: CGRect { screen.log }
    override func moved() { screen.moved() }
    override func scrolls(_ rect: CGRect) -> Bool { canvas.lastScene?.hitRegions.contains { $0.rectPt == rect && $0.clipRectPt == nil } != true }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = t("Home chat")
        page = screen
        screen.showsNews = UserDefaults.standard.object(forKey: "chat-news") as? Bool ?? true
        screen.hasSound = UserDefaults.standard.object(forKey: "chat-sound") as? Bool ?? true
        screen.now = { [weak self] in self?.room.now ?? 0 }
        #if os(iOS)
        screen.rise = { [weak self] in
            guard let self else { return (0, 0, false) }
            // A finger can drag the keyboard away, which only its guide tells.
            if covered > 0, scrollView.isTracking { follower.center.y = min(covered, max(0, view.bounds.height - view.keyboardLayoutGuide.layoutFrame.minY)) }
            let layer = follower.layer
            return (max(0, layer.presentation()?.position.y ?? layer.position.y), covered, layer.animationKeys()?.isEmpty == false)
        }
        #endif
        screen.needsHistory = { [weak self] in self?.room.hurry() }
        screen.go = { [weak self] in self?.open($0) }
        screen.act = { [weak self] in self?.act($0) }
        screen.choose = { [weak self] in self?.choose($0, $1) }
        bar.find = { [weak self] name in self.map { $0.room.log.speakers(name, except: $0.screen.me, at: $0.room.now) } ?? [] }
        bar.changed = { [weak self] in
            guard let self else { return }
            if bar.completing != nil, bar.speakers.count < 5, needsOlder { room.schedule(0) }
            canvas.requestRender()
        }
        bar.field.submitted = { [weak self] in self?.submit() }
        bar.field.pasted = { [weak self] in self?.attach($0) }
        screen.photos.changed = { [weak self] in self?.canvas.requestRender() }
        #if os(iOS)
        view.addInteraction(UIDropInteraction(delegate: self))
        #endif
        room.changed = { [weak self] in self?.received($0, $1) }
        room.finished = { [weak self] in self?.finished($0, $1) }
        room.closed = { [weak self] in self?.closed($0) }
        room.left = { [weak self] in self?.viewerChanged() }
        room.reopened = { [weak self] in
            self?.screen.isClosed = false
            self?.bar.error = nil
            self?.screen.status = nil
            self?.canvas.requestRender()
        }
        room.isAway = { [weak self] in self?.isWatching != true }
        room.wantsOlder = { [weak self] in self?.screen.isNearTop == true }
        room.needsOlder = { [weak self] in self?.needsOlder == true }
        follower.isHidden = true
        view.addSubview(follower)
        view.addSubview(bar.field)
        canvas.accessibleViews = [bar.field]
        #if os(iOS)
        scrollView.keyboardDismissMode = .interactive
        #endif
        if case .member(let account) = Session.shared.state { greet(account) }
        if Self.known.epoch == epoch {
            if let terms = Self.known.terms { bar.terms = terms }
            admit(until: Self.known.until)
        }
        NotificationCenter.default.addObserver(self, selector: #selector(resigned), name: UIApplication.willResignActiveNotification, object: nil)
        for name in [UIApplication.didEnterBackgroundNotification, UIApplication.willEnterForegroundNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(switched), name: name, object: nil)
        }
    }

    override func resized() {
        screen.zoom = fit
        layout()
    }

    isolated deinit {
        ticking?.cancel()
        saving?.cancel()
        toasting?.cancel()
    }

    private func greet(_ account: Account) {
        screen.me = account.name
        room.greet(account.name)
        if let avatar = account.avatar { screen.avatar = keep(avatar, of: account.name) }
    }

    @discardableResult private func keep(_ avatar: Avatar, of name: String) -> String {
        let key = "avatar\(avatar.hashValue)"
        if Sprites.avatars[key] == nil { Sprites.avatars[key] = avatar }
        ChatScreen.avatars[name] = key
        return key
    }

    // MARK: Coming and going

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        run()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        rest()
    }

    @objc private func resigned() { room.lookAway() }

    /// Whether the end of the room is in front of the member.
    private var isWatching: Bool { UIApplication.shared.applicationState == .active && view.window != nil && screen.isPinned }

    @objc private func switched(_ note: Notification) {
        if note.name == UIApplication.didEnterBackgroundNotification { rest() } else if view.window != nil, navigationController?.topViewController === self { run() }
    }

    private func run() {
        guard epoch == Session.shared.epoch else { return }
        room.expire()
        room.start()
        guard ticking == nil else { return }
        ticking = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, !Task.isCancelled else { return }
                room.expire()
                if bar.access == .joined { admit() }
                if bar.completing != nil { bar.suggest() }
                if screen.vote != nil {
                    show(room.log.vote)
                    canvas.requestRender()
                }
            }
        }
    }

    private func rest() {
        room.lookAway()
        room.pause()
        ticking?.cancel()
        ticking = nil
    }

    override func viewerChanged() {
        guard epoch == Session.shared.epoch else {
            dialog?.dismiss()
            panel?.close()
            viewer?.close()
            bar.clear()
            rest()
            navigationController?.leave(self)
            return
        }
        if case .member(let account) = Session.shared.state { greet(account) }
        room.reopen()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        layout()
        canvas.requestRender()
    }

    #if os(iOS)
    override func keyboardChanged(_ duration: TimeInterval, _ options: UIView.AnimationOptions) {
        UIView.animate(withDuration: duration, delay: 0, options: options) { self.follower.center.y = self.covered } completion: { [weak self] _ in self?.canvas.requestRender() }
        canvas.requestRender()
    }
    #endif

    override func scrollViewDidScroll(_ scrollView: UIScrollView) {
        super.scrollViewDidScroll(scrollView)
        screen.scrolled()
    }

    /// A question that no longer applies goes away.
    private func show(_ vote: ChatPage.Vote?) {
        screen.vote = vote
        guard let asked, asked.vote.map({ id in vote.map { $0.id != id || $0.passed || $0.voted || $0.late } ?? true }) ?? (vote != nil) else { return }
        asked.dialog.dismiss()
        self.asked = nil
    }

    /// Reading never buys a pass, and nothing but what depends on one changes when it starts or ends.
    private func admit() { admit(until: room.passUntil ?? (Self.known.epoch == epoch ? Self.known.until : 0)) }

    private func admit(until: Int) {
        guard !room.isClosed else { return }
        Self.known = (epoch, until, Self.known.epoch == epoch ? Self.known.terms : nil)
        let left = until - room.now, minutes = (max(0, left) + 59999) / 60000
        let label = minutes < 60 ? t("\(minutes)m left") : minutes % 60 == 0 ? t("\(minutes / 60)h left") : t("\(minutes / 60)h \(minutes % 60)m left")
        if left > 0, bar.pass.left != label {
            bar.pass = (label, ChatRow.clock(until, zone: .current, seconds: true))
            canvas.requestRender()
        }
        let access: ChatBar.Access = left > 0 ? .joined : .reading
        guard bar.access != access else { return }
        bar.access = access
        screen.closePopups()
        if asked != nil || isPaying { dialog?.dismiss() }
        (asked, isPaying) = (nil, false)
        canvas.requestRender()
    }

    // MARK: Messages

    private var needsOlder: Bool {
        let older = room.log.older
        guard !older.isEmpty else { return false }
        return pending != nil || screen.isShort || hasShown && screen.rows.isEmpty || bar.completing != nil && bar.speakers.count < 5 && ChatLog.position(older).time > room.now - ChatLog.recent
    }

    private func received(_ change: ChatLog.Change, _ action: ChatAction) {
        if screen.me.isEmpty, case .member(let account) = Session.shared.state { greet(account) }
        for (name, avatar) in room.log.avatars where Sprites.avatars["avatar\(avatar.hashValue)"] == nil || ChatScreen.avatars[name] != "avatar\(avatar.hashValue)" { keep(avatar, of: name) }
        fresh.formUnion(change.fresh)
        if !change.removed.isEmpty { bar.forget(change.removed) }
        admit()
        silence()
        if let removing, room.log[removing.id]?.isRemoved != false {
            removing.dialog.dismiss()
            self.removing = nil
        }
        if let viewing, room.log[viewing].map({ $0.isRemoved || room.log.muted.contains($0.name) }) ?? true { closeProfile() }
        if let viewer, room.log[viewer.row.id].map({ $0.isRemoved || room.log.muted.contains($0.name) }) ?? true { viewer.close() }
        screen.hasOlder = !room.log.older.isEmpty
        screen.hasMessages = !room.log.rows.isEmpty
        if let active = room.log.active { screen.status = t("\(active) active") }
        show(room.log.vote)
        if !screen.canSave, saving == nil { screen.canSave = true }
        if case .send(let message) = action {
            bar.sent(message)
            isFollowing = true
        }
        askTerms()
        if !change.isEmpty || isFollowing || !hasShown { layout() } else { arrive(); if isWatching { room.catchUp() } }
        if bar.completing != nil { bar.suggest() }
        canvas.requestRender()
    }

    private func silence() {
        let muted = room.log.muted
        guard screen.silenced != muted else { return }
        screen.silenced = muted
        bar.forgetNames()
        pending = nil
        screen.returned()
        if let panel, case .silenced = panel.content { panel.show(.silenced(muted.sorted())) }
    }

    private func closeProfile() {
        viewing = nil
        if panel?.name != nil { panel?.close() }
    }

    /// Lays out what has changed, off the main thread, and shows it with the rest.
    private func layout() {
        needsLayout = true
        guard !isLaying else { return }
        isLaying = true
        Task { [weak self] in
            while let self, needsLayout {
                needsLayout = false
                guard view.bounds.width > 0 else { break }
                let style = ChatRow.Style(width: view.bounds.width, text: screen.zoom.text, me: screen.me, zone: .current)
                let keys = room.log.visible.map { ChatRow.Key(row: $0, style: style, isOpen: opened.contains($0.id)) }, missing = keys.filter { made[$0.row.id]?.key != $0 }
                if !missing.isEmpty { for row in await ChatRow.make(missing) { made[row.id] = row } }
                if needsLayout, !screen.rows.isEmpty { continue }
                show()
            }
            self?.isLaying = false
        }
    }

    private func show() {
        hasShown = true
        let log = room.log, floor = log.floor
        var rows: [ChatRow] = log.visible.compactMap { $0.isNews && (!screen.showsNews || $0.time < floor) ? nil : made[$0.id] }
        if made.count > log.rows.count {
            let known = Set(log.rows.map(\.id))
            made = made.filter { known.contains($0.key) }
            opened.formIntersection(known)
        }
        let hadMark = met, isPinned = screen.isPinned && !screen.rows.isEmpty
        met = log.mark
        if let mark = log.mark, let n = rows.firstIndex(where: { $0.id == mark }) { rows.insert(.mark(rows[n].key.style), at: n) }
        screen.show(rows, holding: held)
        held = nil
        if let met, met != hadMark, isPinned, !isFollowing { screen.meet() }
        if isFollowing {
            isFollowing = false
            screen.follow()
        }
        let new = rows.filter { fresh.contains($0.id) }
        fresh = []
        if screen.hasSound, new.contains(where: \.isAddressed), UIApplication.shared.applicationState == .active { chime.ring() }
        if UIAccessibility.isVoiceOverRunning {
            #if os(iOS)
            for row in new where row.row.name != screen.me { UIAccessibility.post(notification: .announcement, argument: NSAttributedString(string: row.label, attributes: [.accessibilitySpeechQueueAnnouncement: true])) }
            #else
            for row in new where row.row.name != screen.me { UIAccessibility.post(notification: .announcement, argument: row.label) }
            #endif
        }
        arrive()
        if isWatching { room.catchUp() }
        canvas.requestRender()
    }

    /// The message a toggle was tapped in, which stays where it is.
    private var held: String?

    private func finished(_ action: ChatAction, _ problem: String?) {
        if case .send = action { bar.isSending = false }
        switch action {
        case .requestBan, .supportBan: screen.isVoting = false
        case .join:
            bar.isJoining = false
            if problem == nil, bar.access == .joined, panel?.isOpen != true { bar.field.focus() }
        case .mute(let name): if problem == nil, room.log.muted.contains(name) { toast(t("@\(name) silenced"), undo: name) }
        case .unmute: if problem == nil { hideToast() } else { panel?.close() }
        default: break
        }
        admit()
        if case .send(let message) = action, message.nonce != nil, problem == ChatRoom.unconfirmed(message) { bar.unconfirmed = message }
        // Paying or posting twice is worth a warning for as long as the draft stands.
        let shown = bar.isWarned && (problem == nil || problem == ChatRoom.interrupted) ? bar.unconfirmed.map(ChatRoom.unconfirmed) : problem
        if shown != bar.error {
            bar.error = shown
            if let shown { UIAccessibility.post(notification: .announcement, argument: shown) }
        }
        if case .join = action, problem != nil { askTerms(again: true) }
        if problem != nil, action != .read, action != .older { Haptics.fail(view) }
        canvas.requestRender()
    }

    private func closed(_ error: ChatError) {
        dialog?.dismiss()
        panel?.close()
        viewer?.close()
        screen.photos.clear()
        hideToast()
        (made, opened, fresh, pending, hasShown, met, viewing, removing) = ([:], [], [], nil, false, nil, nil, nil)
        screen.clear()
        bar.forget(Set(bar.speakers.map(\.id)))
        bar.closeNames()
        (bar.isSending, bar.isJoining, bar.access, screen.isClosed) = (false, false, .unknown, true)
        (screen.canSave, screen.isVoting, screen.status, screen.hasOlder) = (false, false, t("Disconnected"), false)
        guard error.wait == nil else { return }
        if error.status == 403 { askTerms(again: true) }
        let old = csrf
        Task { [weak self] in
            await Session.shared.refresh()
            // The site renews the token of a session now and then.
            if let self, let csrf, csrf != old { room.reopen() }
        }
    }

    private var csrf: String? { if case .member(let account) = Session.shared.state { account.csrf } else { nil } }

    /// The room's page says who can remove messages and what a pass costs, or which rules to accept first.
    private func askTerms(again: Bool = false) {
        if Self.known.epoch == epoch, let terms = Self.known.terms, !again {
            bar.terms = terms
            screen.isModerator = terms.moderates
            return
        }
        guard !isAsking else { return }
        isAsking = true
        Task { [weak self] in
            do {
                let terms = try await MZClient().chatTerms()
                guard let self, epoch == Session.shared.epoch else { return }
                if Self.known.epoch != epoch { Self.known = (epoch, room.log.passUntil, nil) }
                Self.known.terms = terms
                bar.terms = terms
                screen.isModerator = terms.moderates
                canvas.requestRender()
            } catch {
                self?.askRules(error)
                try? await Task.sleep(for: .seconds(30))
            }
            self?.isAsking = false
        }
    }

    private func toast(_ text: String, undo: String? = nil) {
        screen.toast = (text, undo)
        viewer?.tell(text)
        canvas.requestRender()
        UIAccessibility.post(notification: .announcement, argument: text)
        toasting?.cancel()
        toasting = Task { [weak self] in
            try? await Task.sleep(for: .seconds(7))
            if !Task.isCancelled { self?.hideToast() }
        }
    }

    private func hideToast() {
        toasting?.cancel()
        screen.toast = nil
        canvas.requestRender()
    }

    // MARK: Actions

    private func submit() {
        if let first = bar.speakers.first {
            answer(first.id)
            return
        }
        guard bar.access == .joined, !bar.isSending, !bar.isPreparing, !bar.field.isBlank || bar.attachment != nil else { return }
        bar.field.unmarkText()
        guard bar.isPaid else { return send() }
        isPaying = true
        let text = bar.draft.text, wasEditing = bar.field.hasFocus
        dialog = Dialog.show(in: view.topmost, title: t("Send this message for 3 streetcred?"), paragraphs: [[Markdown.Span(text: t("Messages up to \(bar.terms.included) characters and 3 nonempty lines are included."))]], actions: [
            Dialog.Action(title: t("Keep editing")) { [weak self] in
                self?.isPaying = false
                if wasEditing { self?.bar.field.focus() }
            },
            Dialog.Action(title: t("Send for"), price: 3) { [weak self] in
                self?.isPaying = false
                guard let self, bar.draft.text == text else { return }
                send()
                if wasEditing { bar.field.focus() }
            },
        ], isChat: true)
    }

    // MARK: Pictures

    var takesPhotos: Bool { bar.canAttach }

    private func pickPhoto() {
        guard bar.canAttach else { return }
        PhotoPicker.show(over: self) { [weak self] load in self?.attach([load]) }
    }

    func attach(_ photos: [@Sendable () async -> Data?]) {
        guard bar.canAttach, let load = photos.first else { return }
        guard photos.count == 1 else { return refuse(t("Attach one image at a time.")) }
        bar.prepare()
        attaching += 1
        let turn = attaching
        canvas.requestRender()
        Task { [weak self] in
            let photo: Result<ChatAttachment, ChatAttachment.Problem>
            do throws(ChatAttachment.Problem) { photo = .success(try await ChatAttachment.make(await load())) } catch { photo = .failure(error) }
            guard let self, turn == attaching, bar.isPreparing else { return }
            switch photo {
            case .success(let photo):
                if let texture = photo.bitmap.texture(canvas.renderContext.atlas.device) { bar.attach(photo, texture) } else { refuse(ChatAttachment.unreadable.message) }
            case .failure(let problem): refuse(problem.message)
            }
            canvas.requestRender()
        }
    }

    private func refuse(_ problem: String) {
        if bar.isPreparing { bar.detach() }
        bar.error = problem
        viewer?.tell(problem)
        Haptics.fail(view)
        UIAccessibility.post(notification: .announcement, argument: problem)
        canvas.requestRender()
    }

    /// Copies, saves or shares the full picture of a message.
    private func take(_ id: String, _ how: String) {
        Task { [weak self] in
            guard let data = try? await MZClient().chatImage(id, full: true), let type = Bitmap.type(data) else {
                self?.refuse(t("This image is unavailable."))
                return
            }
            guard let self, view.window != nil else { return }
            if how == "copyphoto" {
                PhotoPicker.copy(data, type)
                Haptics.tap(view)
                return toast(t("Copied"))
            }
            let file = URL.temporaryDirectory.appending(path: "macchinazero-\(id).\(type.preferredFilenameExtension ?? "jpg")")
            #if os(iOS)
            if how == "savephoto" {
                do {
                    guard try await PhotoPicker.save(data) else { return refuse(t("Allow photo access in Settings to save images.")) }
                    Haptics.confirm(view)
                    toast(t("Image saved"))
                } catch { refuse(t("Could not save the image. Try again.")) }
                return
            }
            #endif
            guard (try? data.write(to: file, options: .guarded)) != nil else { return refuse(t("This image is unavailable.")) }
            how == "savephoto" ? export(file) : share(file, from: "photo." + id)
        }
    }

    private func enlarge(_ row: ChatRow) {
        guard let frame = row.photo else { return }
        let thumb = screen.photos.texture(row.id, limit: Int(max(frame.width, frame.height) * traitCollection.displayScale))
        #if os(iOS)
        // Menus need a view controller above them.
        let host = view.window?.rootViewController?.view ?? view.topmost
        #else
        let host = view.topmost
        #endif
        let viewer = PhotoViewer(row.row, thumb: thumb, in: host)
        viewer?.failed = { [weak self] in self?.refuse(t("This image is unavailable.")) }
        viewer?.actions = ChatScreen.photoItems(row.id).map { item in
            let (title, symbol) = title(item)
            return (title, symbol, { [weak self] in self?.run(item, from: "photo." + row.id) })
        }
        self.viewer = viewer
    }

    /// A price is on the table, for a message or for a pass.
    private var isPaying = false

    private func join() {
        guard bar.access == .reading, !bar.isJoining else { return }
        isPaying = true
        let cost = bar.terms.cost
        dialog = Dialog.show(in: view.topmost, title: t("Join Home chat for 8 hours?"), paragraphs: [
            [Markdown.Span(text: t("Pay ")), Markdown.Span(text: t("\(cost) streetcred"), style: .bold), Markdown.Span(text: t(" to send messages, react and vote. After 8 hours you’ll return to read-only mode. There’s no automatic renewal."))],
            [Markdown.Span(text: t("Long messages cost 3 extra streetcred and each ban vote costs 1. Anyone in the room can save a copy of the chat."))],
        ], actions: [Dialog.Action(title: t("Keep reading")) { [weak self] in self?.isPaying = false }, Dialog.Action(title: t("Join for"), price: cost) { [weak self] in
            guard let self else { return }
            isPaying = false
            bar.isJoining = room.send(.join(cost: cost))
            canvas.requestRender()
        }], isChat: true)
    }

    private func openSilenced() {
        guard panel?.isOpen != true else { return }
        let panel = ChatPanel(.silenced(room.log.muted.sorted()), in: view.topmost)
        panel.choose = { [weak self] in _ = self?.room.send(.unmute($0)) }
        self.panel = panel
    }

    private func openProfile(_ row: ChatLog.Row) {
        guard panel?.isOpen != true, !row.name.isEmpty else { return }
        let name = row.name, panel = ChatPanel(.profile(name: name, since: t("Loading profile…"), bio: ""), in: view.topmost)
        panel.choose = { [weak self] in self?.open(MZClient.site.appending(path: "u/" + $0)) }
        (self.panel, viewing) = (panel, row.id)
        Task { [weak self, weak panel] in
            let profile = try? await self?.room.profile(name)
            guard let panel, panel.isOpen else { return }
            panel.show(.profile(name: name, since: profile.map { t("Joined ") + $0.joined } ?? t("Profile unavailable"), bio: profile?.bio ?? ""))
        }
    }

    private func silence(_ id: String) {
        guard let row = room.log[id], !row.name.isEmpty, row.name != screen.me, room.send(.mute(row.name)) else { return Haptics.fail(view) }
        Haptics.pick(view)
    }

    private func send() {
        guard room.send(bar.action()) else { return }
        bar.isSending = true
        Haptics.tap(view)
        canvas.requestRender()
    }

    private func answer(_ id: String) {
        guard let row = room.log[id], !row.name.isEmpty, bar.answer(row) else { return Haptics.fail(view) }
        Haptics.pick(view)
        bar.field.focus()
        screen.light(id, for: 1.6)
        fade(1.6)
        canvas.requestRender()
    }

    /// Redraws once a highlight has run out.
    private func fade(_ time: TimeInterval = 3.2) {
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(time + 0.05))
            self?.canvas.requestRender()
        }
    }

    private func react(_ id: String, _ kind: ReactionKind) {
        guard bar.access == .joined, let row = room.log[id], room.send(.react(id, row.mine == kind ? nil : kind)) else { return Haptics.fail(view) }
        Haptics.tap(view)
    }

    private func choose(_ row: ChatRow, _ what: String) {
        let parts = what.split(separator: "|"), item = parts.count > 1 ? String(parts[1]) : ""
        switch parts[0] {
        case "nick": answer(row.id)
        case "face": openProfile(row.row)
        case "photo": enlarge(row)
        case "chip": if let kind = ReactionKind(rawValue: item) { react(row.id, kind) }
        case "fold":
            opened.formSymmetricDifference([row.id])
            held = row.id
            layout()
        case "mention":
            guard let n = Int(item), n < row.mentions.count, let source = row.mentions[n].source else { return }
            if let lit = screen.lit, lit.id == source, lit.mention?.row == row.id, lit.mention?.n == n { return jump(source, from: row.id) }
            screen.light(source, from: (row.id, n))
            fade()
        default: break
        }
    }

    private func jump(_ source: String, from row: String) {
        pending = (row, source)
        arrive()
        if pending != nil { room.schedule(0) }
    }

    /// Goes to the message a mention answers once it is here, or gives up when the history ends without it.
    private func arrive() {
        guard let pending else { return }
        if screen.row(pending.source) != nil {
            self.pending = nil
            if screen.reveal(pending.source), pending.row != "" { screen.answered(pending.row) }
            screen.light(pending.source)
            fade()
        } else if room.log.older.isEmpty || room.log.floor < ChatLog.position(pending.source).time {
            self.pending = nil
            room.forget(pending.source)
        }
    }

    private func act(_ id: String) {
        let (kind, name, _) = ChatScreen.parts(id)
        switch id {
        case "chat.back": navigationController?.popViewController(animated: true)
        case "chat.news":
            screen.showsNews.toggle()
            UserDefaults.standard.set(screen.showsNews, forKey: "chat-news")
            Haptics.pick(view)
            show()
        case "chat.sound":
            screen.hasSound.toggle()
            UserDefaults.standard.set(screen.hasSound, forKey: "chat-sound")
            Haptics.pick(view)
        case "chat.save": save()
        case "chat.live":
            screen.follow()
            screen.returned()
            room.unmark()
            layout()
        case "chat.join": join()
        case "chat.silenced": openSilenced()
        case "toast.undo": if let name = screen.toast?.undo { _ = room.send(.unmute(name)) }
        case "chat.reply":
            guard let reply = screen.reply else { return }
            screen.returned()
            screen.reveal(reply)
        case "chat.help":
            bar.showsHelp.toggle()
            if bar.showsHelp { bar.closeNames() }
        case "chat.formats": bar.showsHelp = false
        case "chat.entry": bar.field.focus()
        case "chat.send": submit()
        case "chat.attach": pickPhoto()
        case "chat.detach": bar.detach()
        case "source.go": if let lit = screen.lit { jump(lit.id, from: lit.mention?.row ?? "") }
        case "vote.source": if let source = screen.vote?.source { jump(source, from: "") }
        case "vote.yes":
            guard let vote = screen.vote, !vote.passed, vote.ends > room.now else { return }
            confirmBan(vote.target, .supportBan(vote.id), t("This affects Home chat only. Your vote counts immediately."))
        case _ where kind == "silence": silence(name)
        case _ where ["copyphoto", "savephoto", "sharephoto"].contains(kind): take(name, String(kind))
        case _ where kind == "remove": confirmRemoval(name)
        case _ where kind == "ban": ban(name)
        case _ where kind == "pick": if let row = screen.picking, let kind = ReactionKind(rawValue: name) { react(row, kind) }
        case _ where kind == "speaker": answer(name)
        case "chat", "search", "submit", "inbox", "login", "account": break
        default: view.endEditing(true)
        }
        if kind == "pick" { screen.closePopups() }
        canvas.requestRender()
    }

    private func confirmRemoval(_ id: String) {
        guard let row = room.log[id], !row.name.isEmpty else { return }
        let dialog = Dialog.show(in: view.topmost, title: t("Remove this message from Home chat?"), quote: "@\(row.name) · \(row.summary)", paragraphs: [
            [Markdown.Span(text: t("Everyone will see “Message removed” in place of the message, its author and its reactions. You can’t undo this."))],
        ], actions: [Dialog.Action(title: t("Cancel")) { [weak self] in self?.removing = nil }, Dialog.Action(title: t("Remove message"), isDanger: true) { [weak self] in
            self?.removing = nil
            _ = self?.room.send(.remove(id))
        }], isChat: true)
        self.dialog = dialog
        removing = (dialog, id)
    }

    private func ban(_ id: String) {
        guard bar.access == .joined, let row = room.log[id], !row.name.isEmpty, row.name != screen.me, screen.vote == nil else { return }
        confirmBan(row.name, .requestBan(id), t("This starts a two-minute vote. A majority of active pass holders must agree, with at least two votes. Your vote counts immediately."))
    }

    private func confirmBan(_ name: String, _ action: ChatAction, _ rule: String) {
        guard !screen.isVoting else { return }
        let dialog = Dialog.show(in: view.topmost, title: t("Ban @\(name) from Home chat for 1 hour?"), paragraphs: [
            [Markdown.Span(text: rule)],
            [Markdown.Span(text: t("Everyone who votes pays ")), Markdown.Span(text: t("1 streetcred"), style: .bold), Markdown.Span(text: t(", even if the vote fails. You can’t take your vote back."))],
        ], actions: [Dialog.Action(title: t("Cancel")) { [weak self] in self?.asked = nil }, Dialog.Action(title: t("Vote for"), price: 1) { [weak self] in
            guard let self else { return }
            asked = nil
            screen.isVoting = room.send(action)
            canvas.requestRender()
        }], isChat: true)
        self.dialog = dialog
        let vote: String? = if case .supportBan(let id) = action { id } else { nil }
        asked = (dialog, vote)
    }

    private func save() {
        guard saving == nil else { return }
        screen.canSave = false
        saving = Task { [weak self] in
            do {
                guard let text = try await self?.room.transcript(news: self?.screen.showsNews == true), let self, !Task.isCancelled else { return }
                let file = URL.temporaryDirectory.appending(path: ChatTranscript.name(.now))
                try Data(text.utf8).write(to: file, options: .guarded)
                export(file)
            } catch {
                guard let self else { return }
                bar.error = (error as? ChatError)?.notice ?? t("Connection interrupted. Please try again.")
                Haptics.fail(view)
            }
            self?.saving = nil
            self?.screen.canSave = self?.room.isClosed == false
            self?.canvas.requestRender()
        }
    }
}

#if os(iOS)
extension ChatViewController: UIDropInteractionDelegate {
    func dropInteraction(_ interaction: UIDropInteraction, canHandle session: any UIDropSession) -> Bool { takesPhotos && !PhotoPicker.photos(in: session.items.map(\.itemProvider)).isEmpty }
    func dropInteraction(_ interaction: UIDropInteraction, sessionDidUpdate session: any UIDropSession) -> UIDropProposal { UIDropProposal(operation: .copy) }
    func dropInteraction(_ interaction: UIDropInteraction, performDrop session: any UIDropSession) { attach(PhotoPicker.photos(in: session.items.map(\.itemProvider))) }
}
#endif
