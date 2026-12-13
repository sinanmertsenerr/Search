import SwiftUI
import WebKit
import Combine

// Everything the window knows: which tabs exist, which one is showing, and
// whether the address field is up. Small enough to read in one sitting, which
// is the point of a browser with no features.

@MainActor
final class Browser: NSObject, ObservableObject {
    @Published private(set) var tabs: [Tab] = [] {
        didSet {
            pinCounts = nil
            groupAvailable = nil
            // A closed tab's question goes with it.
            if !asks.isEmpty { refreshAsking() }
            // And a group's last tab, the group.
            if !groups.isEmpty { dropEmptyGroups() }
        }
    }
    @Published var activeID: Tab.ID? {
        didSet {
            // A tab's question waits for the tab (see Permissions.swift).
            if oldValue != activeID {
                if !asks.isEmpty { refreshAsking() }
                if blockedPopup != nil { blockedPopup = nil }
            }
            // The tab just left is the tab just looked at. Whether a tab has
            // gone unwatched long enough to sleep is counted from here, not
            // from when it was first picked.
            guard oldValue != activeID, let old = oldValue else { return }
            // Full screen in the window stays with its tab, however another
            // came on screen — ⌘T, or this one closed (see Fullscreen.swift).
            fullscreenStays()
            linkStatus.dismiss()
            // The find bar's count was of the page just left.
            findLeft()
            tabs.first { $0.id == old }?.touch()
            // A glance belongs to the page it was taken from, and goes when
            // that page does.
            if let glance, glance.from != activeID { closeGlance() }
        }
    }

    /// A link looked at over its page rather than opened (see Glance.swift).
    @Published private(set) var glance: Glance?

    /// The tab whose page is currently out in the little window. Nothing
    /// floating means no window: the two are checked against each other rather
    /// than trusted to stay in step.
    @Published private(set) var floating: Tab.ID? {
        didSet {
            guard floating == nil, floater.showing else { return }
            floater.drop()
        }
    }

    /// Everything there is to set. Held here so the whole window redraws when
    /// one of them changes.
    let prefs = Preferences()
    let linkStatus = LinkStatus()
    /// The settings panel.
    @Published var tuning = false
    /// The first-launch walk-through, over everything. Also from the menu.
    @Published var welcoming = false

    // MARK: - bookmarks

    let bookmarks = Bookmarks()
    /// The full manager panel (⌥⌘B).
    @Published var bookmarking = false {
        didSet { if bookmarking { dismissBookmarkNotice() } }
    }
    /// The drill-down popover off the bookmark door.
    @Published var bookmarksOpen = false {
        didSet { if bookmarksOpen { dismissBookmarkNotice() } }
    }
    /// The translation popover anchored to the sidebar address pill.
    @Published var translationOpen = false
    /// Incremented when a page is saved, so the bookmark door gives a subtle pulse.
    @Published var bookmarkPulse = 0
    /// Optional bookmark to open directly in inline-edit mode when the popover appears.
    var editingBookmarkID: Bookmark.ID?
    /// Inner Escape handler installed by BookmarksPanel so Escape cancels an
    /// active inline edit, folder rename/create, or multi-select before closing.
    var bookmarkPanelCancel: (() -> Bool)?

    /// The one-beat bottom capsule shown after saving or removing a bookmark.
    enum BookmarkNotice: Equatable {
        case saved(Bookmark.ID)
        case removed(Bookmarks.Removed)
    }

    @Published var bookmarkNotice: BookmarkNotice?
    private var bookmarkNoticeTimer: DispatchWorkItem?
    private var bookmarkNoticeHeld = false

    /// ⇧⌘B, or clicking Save inside the popover. Saves immediately into
    /// `folderID` (or top level) with no modal interruption; if already saved,
    /// raises the Saved Capsule so the user can refile, rename or remove it.
    func bookmarkCurrent(into folderID: Bookmark.ID? = nil, quietly: Bool = false) {
        guard let tab = active, let url = tab.address else { return }
        if let existing = bookmarks.find(url: url) {
            if !quietly { showBookmarkNotice(.saved(existing.node.id), duration: 4.8) }
            return
        }
        guard let made = bookmarks.add(url, title: tab.title, into: folderID) else { return }
        bookmarkPulse += 1
        if !quietly, !bookmarksOpen {
            showBookmarkNotice(.saved(made.id), duration: 4.4)
        }
    }

    func removeBookmark(_ id: Bookmark.ID) {
        guard let removed = bookmarks.remove(id) else { return }
        showBookmarkNotice(.removed(removed), duration: 5.0)
    }

    func restoreBookmark(_ removed: Bookmarks.Removed) {
        bookmarks.restore(removed)
        dismissBookmarkNotice()
        bookmarkPulse += 1
    }

    func showBookmarkNotice(_ notice: BookmarkNotice, duration: TimeInterval = 4.4) {
        bookmarkNoticeTimer?.cancel()
        bookmarkNoticeHeld = false
        withAnimation(Motion.settle) { bookmarkNotice = notice }
        scheduleBookmarkNoticeDismiss(after: duration)
    }

    func holdBookmarkNotice(_ hold: Bool) {
        bookmarkNoticeHeld = hold
        if hold {
            bookmarkNoticeTimer?.cancel()
            bookmarkNoticeTimer = nil
        } else if bookmarkNotice != nil {
            scheduleBookmarkNoticeDismiss(after: 2.6)
        }
    }

    func refreshBookmarkNoticeTimer() {
        guard bookmarkNotice != nil, !bookmarkNoticeHeld else { return }
        scheduleBookmarkNoticeDismiss(after: 3.2)
    }

    func dismissBookmarkNotice() {
        bookmarkNoticeTimer?.cancel()
        bookmarkNoticeTimer = nil
        bookmarkNoticeHeld = false
        if bookmarkNotice != nil {
            withAnimation(Motion.settle) { bookmarkNotice = nil }
        }
    }

    private func scheduleBookmarkNoticeDismiss(after seconds: TimeInterval) {
        bookmarkNoticeTimer?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.bookmarkNoticeHeld else { return }
                withAnimation(Motion.settle) { self.bookmarkNotice = nil }
            }
        }
        bookmarkNoticeTimer = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    /// Another browser's bookmarks, folders and all — and, behind them, the
    /// icons it had for those sites, so the menu wears them from the start
    /// instead of a letter each. Returns how many pages came over.
    @discardableResult
    func takeBookmarks(from source: Chromium.Source) -> Int {
        let found = Chromium.bookmarks(in: source)
        bookmarks.take(found, from: source.name)
        let count = Bookmarks.count(found)
        announce(count == 0 ? "No bookmarks in \(source.name)" : "\(count) bookmarks from \(source.name)")
        let urls = Bookmarks.urls(found)
        DispatchQueue.global(qos: .utility).async {
            let icons = Chromium.icons(in: source, for: urls)
            Task { @MainActor in
                for (host, data) in icons { await Favicons.shared.adopt(data, for: host) }
                self.objectWillChange.send()
            }
        }
        return count
    }

    /// ⇧⌘S. The same tabs, down the left or across the top.
    func toggleSidebar() {
        withAnimation(Motion.glide) { prefs.sidebar.toggle() }
    }

    func searchURL(for text: String) -> URL? {
        Engine.url(for: text, template: prefs.engine.template(custom: prefs.customEngine))
    }

    func destination(for typed: String) -> URL? {
        Address.url(from: typed) ?? searchURL(for: typed)
    }

    /// ⌘S: the column folded away, and slid out over the page for a look
    /// while it is (see Fold.swift).
    @Published var folded = false
    @Published var peeking = false

    /// The address field, raised over a page by ⌘L. A blank tab shows it
    /// without being asked — there is nothing else for that tab to show.
    @Published var editing = false {
        didSet {
            if editing { translationOpen = false }
            if !editing { opening = false }
        }
    }
    /// The field is up over the page for a tab that doesn't exist yet (the
    /// new tab over the page, in Settings): where it goes opens one, and
    /// Escape leaves nothing behind.
    private(set) var opening = false
    /// What is in the field. Every change re-reads the history, because the
    /// list under the field and the grey ending inside it are both just
    /// answers to this string.
    @Published var typed = "" { didSet { guess() } }

    let history = History()
    /// What the field is offering, best first.
    @Published private(set) var offers: [Suggestion] = []
    /// The rest of the best match, drawn grey after the caret. Tab takes it.
    @Published private(set) var ending: String?
    /// Which row the arrow keys have walked to, if any.
    @Published var picked: Int?
    /// Bumped when what was typed isn't an address and can't be searched for.
    @Published private(set) var refusals = 0
    /// Bumped whenever the cursor should go back into the field.
    @Published private(set) var focusRequest = 0

    /// True while the field is a switcher rather than an address bar. ⌘K asks
    /// one question — which of the pages I already have open — and answering it
    /// with somewhere you went last week would be answering a different one.
    @Published private(set) var summoning = false
    /// True between the first ⌘K and letting go of ⌘.
    var cycling = false

    var active: Tab? { tabs.first { $0.id == activeID } }
    var fieldShowing: Bool { editing || active?.isBlank ?? true }
    /// The field is up over a page and unfurls from the address at the head
    /// of the column, rather than standing in the middle of the page: the
    /// column is there to hold it, and it is the page's own address being
    /// changed — not a new tab's, nor ⌘K's switcher (see SideAddress.swift).
    var fieldInColumn: Bool {
        prefs.sidebar && prefs.sideAddress && editing && !opening && !summoning
            && active?.isBlank == false && (!folded || peeking)
    }

    /// Typed plus whatever the field is quietly finishing for you.
    var completed: String {
        if let picked, offers.indices.contains(picked) { return offers[picked].key }
        return typed + (ending ?? "")
    }

    // MARK: - looking for something on the page

    @Published var finding = false
    @Published var needle = "" { didSet { look(forward: true, anew: true) } }
    /// Set when the page doesn't hold what was asked for.
    @Published private(set) var missed = false
    @Published private(set) var findFocus = 0
    /// How many the page holds and which one is shown, beside the field;
    /// nil with nothing looked for, or a WebKit that doesn't count.
    @Published private(set) var tally: FindTally?
    /// WebKit's answers to a find (see PageFind). Its own, kept here.
    private lazy var findEars: FindEars = {
        let ears = FindEars()
        ears.found = { [weak self] web, text, count, index in self?.heard(web, text, count: count, at: index) }
        ears.missed = { [weak self] web, text in self?.heard(web, text, count: nil, at: 0) }
        return ears
    }()
    /// The number WebKit gives for the match can be taken: the word was
    /// begun at the top of this page, and every step since was the find's.
    private var findCounted = false
    /// A find has begun on the page on screen. Another tab, or another page
    /// in this one, begins again.
    private var findBegun = false

    /// A word begun at the top of the page, or a step to the next match or
    /// the one before.
    private enum FindJob { case begin, step(forward: Bool) }
    /// One at a time, in the order asked. WebKit answers a find with the
    /// word and nothing else to tell two answers apart, and each find begins
    /// where the selection is: a second one sent before the first was
    /// answered — a key typed on the heels of another, Return held down —
    /// is a number given to the wrong match.
    private var findJobs: [FindJob] = []
    /// The one under way, until WebKit has answered and the page has kept
    /// the match.
    private var findRunning: (text: String, web: WKWebView, turn: Int)?
    private var findTurn = 0

    func openFind() {
        guard active?.isBlank == false else { return }
        finding = true
        findFocus += 1
    }

    func closeFind() {
        guard finding else { return }
        finding = false
        needle = ""
        findLeft()
        // There is no public way to call off a find, but letting go of the
        // selection is what taking the highlight away amounts to.
        active?.web.evaluateQuietly("window.getSelection().removeAllRanges()", in: .page)
        if let web = active?.built, PageFind.counts(web) { PageFind.forget(in: web) }
    }

    /// The page on screen is another one now — another tab, or this one gone
    /// somewhere: the numbers were the last page's, and the next find begins
    /// again at its top.
    func findLeft() {
        findBegun = false
        findJobs = []
        findRunning = nil
        if tally != nil { tally = nil }
        if missed { missed = false }
    }

    func look(forward: Bool) { look(forward: forward, anew: false) }

    /// `anew`: another word than before. It begins at the top of the page,
    /// which is what lets the matches be numbered (see PageFind).
    private func look(forward: Bool, anew: Bool) {
        guard let web = active?.web, !needle.isEmpty else {
            missed = false
            tally = nil
            findJobs = []
            return
        }
        guard PageFind.counts(web) else {
            let configuration = WKFindConfiguration()
            configuration.backwards = !forward
            configuration.caseSensitive = false
            configuration.wraps = true
            web.find(needle, configuration: configuration) { [weak self] result in
                MainActor.assumeIsolated { self?.missed = !result.matchFound }
            }
            return
        }
        if anew || !findBegun {
            // A new word takes the place of whatever was still waiting, and
            // of the words typed before it that never got their turn.
            findBegun = true
            findJobs = [.begin]
        } else if findJobs.count < 8 {
            // Return held down runs no further ahead than this.
            findJobs.append(.step(forward: forward))
        }
        runFind()
    }

    private func runFind() {
        guard findRunning == nil, !findJobs.isEmpty, let web = active?.built, !needle.isEmpty else { return }
        let job = findJobs.removeFirst()
        let text = needle
        findTurn += 1
        let turn = findTurn
        findRunning = (text, web, turn)
        // Never left waiting on a page that doesn't answer.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, findRunning?.turn == turn else { return }
            findDone()
        }
        let ask: (Bool) -> Void = { [weak self, weak web] back in
            guard let self, let web, self.findRunning?.turn == turn else { return }
            PageFind.look(for: text, backwards: back, in: web, heard: self.findEars)
        }
        switch job {
        case .begin:
            web.evaluateQuietly(PageFind.begin) { [weak self, weak web] kind, _ in
                MainActor.assumeIsolated {
                    guard let self, let web, self.findRunning?.turn == turn else { return }
                    self.findCounted = (kind as? String).map { !$0.lowercased().contains("pdf") } ?? false
                    PageFind.forget(in: web)
                    ask(false)
                }
            }
        case .step(let forward):
            guard findCounted else { return ask(!forward) }
            // Numbered only while the selection is still the match the last
            // step left: a click in the page since, and WebKit goes on from
            // there with a number that no longer means anything.
            web.evaluateQuietly(PageFind.still) { [weak self] same, _ in
                MainActor.assumeIsolated {
                    if (same as? Bool) != true { self?.findCounted = false }
                    ask(!forward)
                }
            }
        }
    }

    /// WebKit's answer to the find under way: not there (`count` nil), or
    /// how many there are and the number of the one shown — taken once the
    /// page has said the match is in its own text, where a count from the
    /// top puts it.
    private func heard(_ web: WKWebView, _ text: String, count: Int?, at index: Int) {
        guard let running = findRunning, running.web === web, running.text == text else { return }
        // Another word typed meanwhile: its turn is next, and says its own.
        guard text == needle else { return findDone() }
        guard let count else {
            missed = true
            tally = FindTally(count: 0, place: nil)
            findDone()
            return
        }
        missed = false
        let turn = running.turn
        let over = count < 0 || count > PageFind.most
        web.evaluateQuietly(PageFind.keep) { [weak self] held, _ in
            MainActor.assumeIsolated {
                guard let self, self.findRunning?.turn == turn else { return }
                if (held as? Bool) != true { self.findCounted = false }
                let known = self.findCounted && !over && (0..<count).contains(index)
                self.tally = FindTally(count: over ? PageFind.most + 1 : count, place: known ? index + 1 : nil)
                self.findDone()
            }
        }
    }

    private func findDone() {
        findRunning = nil
        runFind()
    }

    /// ⌘⇧M. Whatever is making noise in this tab stops making noise.
    func pauseMedia() {
        guard let tab = active else { return }
        tab.web.pauseAllMediaPlayback()
        announce("Paused")
    }

    // MARK: - taking things off pages

    let curtain = Curtain()
    let floater = Float()
    /// True while the pointer is picking things to hide.
    @Published private(set) var veiling = false
    /// True while the list of what is hidden here is up.
    @Published var reviewing = false {
        didSet { if !reviewing { stopPeeking() } }
    }

    var hereHost: String? { curtain.host(of: active?.address) }
    var hereVeils: [Veil] { curtain.veils(on: hereHost) }

    /// ⌘⇧H. Point at anything on the page and it goes, for good, on this site.
    func toggleHiding() {
        guard let tab = active, !tab.isBlank else { return }
        if veiling {
            veiling = false
            tab.stopPicking()
        } else {
            reviewing = false
            veiling = true
            tab.startPicking()
        }
    }

    /// ⌘Z, while pointing: the last thing you took off comes back.
    func undoHiding() {
        guard let host = hereHost, let back = curtain.undo(on: host) else { return }
        redress()
        announce("\(back.label) is back")
    }

    /// The pointer resting on a row in the list brings that one thing back,
    /// outlined, and scrolls the page to it.
    func peek(_ veil: Veil) {
        guard let tab = active else { return }
        tab.peek(veil.selector, keeping: curtain.css(on: hereHost, without: veil.selector))
    }

    func stopPeeking() {
        active?.unpeek(curtain.css(on: hereHost))
    }

    func restore(_ veil: Veil) {
        guard let host = hereHost else { return }
        curtain.restore(veil, on: host)
        redress()
    }

    func restoreAll() {
        guard let host = hereHost else { return }
        curtain.restoreAll(on: host)
        redress()
        reviewing = false
        announce("Everything is back")
    }

    /// Both the page in front of you and the one that loads next time.
    private func redress() {
        guard let tab = active else { return }
        let css = curtain.css(on: hereHost)
        tab.arm(hiding: css)
        tab.applyVeils(css)
    }

    // MARK: - passwords

    /// A name and password a page has just sent, waiting to be offered a place
    /// in the keychain. Held only until you answer.
    @Published private(set) var offering: Offer?

    struct Offer: Equatable {
        let login: Login
        /// The same account is already kept, with a different password.
        let changed: Bool
    }

    /// The accounts kept for the site whose sign-in box has the caret, and
    /// where that box is — a list hangs from it, and a click fills the form.
    /// Nothing is put into a page until you have pointed at it.
    @Published private(set) var suggesting: Suggesting?

    struct Suggesting: Equatable {
        let tab: Tab.ID
        let spot: CGRect
        let logins: [Login]
        /// The page the list was made for: its site, and whether it came in
        /// the clear. A click fills only a page that still is that one.
        let host: String
        let clear: Bool
        /// A box asking for a new password: one made for it, offered first.
        var strong: String? = nil
    }

    /// The addresses or cards kept, hanging from a form's box the caret is
    /// in (see AutoFill.swift).
    @Published var autofilling: AutoFillOffer?
    /// Settings › Passwords › Addresses and cards.
    @Published var fillingForms = false
    /// Set once you have picked, so the list doesn't come straight back for
    /// the box you are still in. Cleared when the caret leaves the boxes.
    private var pickedInto: Tab.ID?
    /// The list is taken down a beat after the caret leaves, not the same
    /// instant: clicking a row can take the caret out of the page first, and
    /// a list that vanished on the way down would never be clicked.
    private var lowering: DispatchWorkItem?

    func keepOffer() {
        guard let offer = offering else { return }
        offering = nil
        let login = offer.login
        guard Vault.save(host: login.host, user: login.user, password: login.password, used: Date(), clear: login.clear) else {
            announce("The keychain refused it")
            return
        }
        relist()
        announce(offer.changed ? "Password updated for \(login.host)" : "Password saved for \(login.host)")
    }

    func dropOffer() { offering = nil }

    /// Never for this site. Some sites you sign into on purpose with nothing
    /// you want remembered.
    func neverOffer() {
        guard let offer = offering else { return }
        Vault.never(offer.login.host)
        offering = nil
        announce("Never for \(offer.login.host)")
    }

    /// One of the accounts in the list, picked by name.
    func choose(_ login: Login) {
        lowering?.cancel()
        guard let list = suggesting, let tab = tabs.first(where: { $0.id == list.tab }) else { return }
        suggesting = nil
        // The tab may have gone somewhere else while the list was up: a
        // redirect, a script. What was offered for one site is never put
        // into another's page.
        guard curtain.host(of: tab.address) == list.host,
              (tab.address?.scheme?.lowercased() == "http") == list.clear
        else { return }
        pickedInto = tab.id
        guard let password = Vault.password(of: login) else {
            announce("The keychain didn't give up the password")
            return
        }
        tab.fill(user: login.user, password: password, on: list.host) { [weak self] worked in
            if !worked { self?.announce("Couldn't find the sign-in fields anymore") }
        }
        Vault.touch(login)
    }

    func dropChoice() { suggesting = nil }

    /// Whether a password used on this site, in this tab, is offered to be
    /// kept: not in a private tab, not for a site you said never to, not
    /// with saving off — nor when a password manager extension asked
    /// Chrome's way to do the saving itself.
    func keepsPasswords(on host: String, in tab: Tab) -> Bool {
        guard prefs.savesPasswords, !tab.shy, !Vault.isNever(host) else { return false }
        if #available(macOS 15.4, *), Extensions.shared.passwordSavingTakenBy != nil { return false }
        return true
    }

    /// The strong password offered, into every box of the form that asks
    /// for the new one. Offered to be kept once the sign-up has gone through,
    /// as any password is.
    func useStrongPassword() {
        lowering?.cancel()
        guard let list = suggesting, let strong = list.strong, let tab = tabs.first(where: { $0.id == list.tab }) else { return }
        suggesting = nil
        guard curtain.host(of: tab.address) == list.host else { return }
        pickedInto = tab.id
        tab.fillNewPassword(strong) { [weak self] worked in
            if !worked { self?.announce("Couldn't find the password boxes anymore") }
        }
    }

    // The list of what is kept.

    @Published var managing = false { didSet { if managing { relist() } } }
    @Published private(set) var saved: [Login] = []
    @Published var hunting = ""

    struct SiteRow {
        let host: String
        let logins: [Login]
    }

    /// Grouped by site, filtered by what has been typed.
    var shownSites: [SiteRow] {
        let needle = hunting.trimmingCharacters(in: .whitespaces).lowercased()
        let rows = needle.isEmpty ? saved : saved.filter {
            $0.host.contains(needle) || $0.user.lowercased().contains(needle)
        }
        let groups = Dictionary(grouping: rows, by: \.host)
        return groups.keys.sorted().map { host in
            SiteRow(host: host, logins: groups[host]!.sorted { $0.user < $1.user })
        }
    }

    func relist() { saved = Vault.all() }

    func keep(host: String, user: String, password: String) {
        guard Vault.save(host: host, user: user, password: password) else {
            announce("The keychain refused it")
            return
        }
        relist()
        announce("Kept for \(host)")
    }

    func forget(_ login: Login) {
        Vault.forget(host: login.host, user: login.user)
        relist()
    }

    /// A password copied is asked for the way one shown is. It goes on this
    /// Mac's clipboard only, not to your other devices', marked concealed
    /// and transient, which is what clipboard managers go by to keep it out
    /// of their history, and it is taken off again after a minute and a
    /// half unless something else has been copied since.
    func copy(_ login: Login) {
        Vault.prove("copy the password for \(login.host)") { [weak self] ok in
            guard ok, let self else { return }
            guard let password = Vault.password(of: login) else {
                announce("The keychain didn't give up the password")
                return
            }
            let board = NSPasteboard.general
            board.prepareForNewContents(with: .currentHostOnly)
            board.setString(password, forType: .string)
            board.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
            board.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
            let copied = board.changeCount
            DispatchQueue.main.asyncAfter(deadline: .now() + 90) {
                if board.changeCount == copied { board.clearContents() }
            }
            announce("Password copied")
        }
    }

    /// What came back from another browser's store, put in the keychain.
    func took(_ outcome: Result<Chromium.Found, Error>, from source: Chromium.Source) {
        switch outcome {
        case .success(let found):
            var kept = 0
            for login in found.logins
            where Vault.save(host: login.host, user: login.user, password: login.password, used: login.used, clear: login.clear) {
                kept += 1
            }
            var never = Vault.never
            found.never.forEach { never.insert($0) }
            Vault.never = never
            relist()
            announce(kept == 0 ? "Nothing new in \(source.name)" : "\(kept) passwords from \(source.name)")
        case .failure(Chromium.Trouble.noPassphrase):
            announce("\(source.name) didn't give up its keychain key")
        case .failure:
            announce("Nothing readable in \(source.name)")
        }
    }

    /// The other browser's history, into this one's. Off the main thread for
    /// the reading; the merge itself is a moment.
    func takePlaces(from source: Chromium.Source, then done: @escaping (Int) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let places = Chromium.places(in: source)
            DispatchQueue.main.async {
                for place in places {
                    self.history.take(place.url, title: place.title, count: place.count, last: place.last)
                }
                self.history.settle()
                done(places.count)
            }
        }
    }

    /// Takes in a CSV as Google Password Manager exports one. The file is read
    /// once and never copied.
    func importPasswords() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.commaSeparatedText, .plainText]
        panel.allowsMultipleSelection = false
        panel.prompt = "Import"
        panel.message = "A passwords export, as Chrome, Dia or Google Password Manager write it."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let text = try? String(contentsOf: url, encoding: .utf8) else {
            announce("Couldn't read that file as text")
            return
        }
        let result = Vault.take(csv: text)
        relist()
        announce(
            result.skipped == 0
                ? "\(result.kept) passwords in the keychain"
                : "\(result.kept) in the keychain, \(result.skipped) skipped"
        )
    }

    // MARK: - what is kept, and getting rid of it

    @Published var recalling = false
    @Published var hoarding = false
    @Published var recallHunt = ""

    /// Cookies, caches, local storage — everything a site left on this Mac,
    /// in every space. Clearing it signs you out of everything, which is
    /// the point.
    func clearSites() {
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        for space in spaces {
            Spaces.store(for: space.id).removeData(ofTypes: types, modifiedSince: .distantPast) {}
        }
        announce("Signed out of everything")
    }

    /// Only what was fetched to draw pages, not what identifies you.
    func clearCache() {
        let types: Set<String> = [
            WKWebsiteDataTypeDiskCache,
            WKWebsiteDataTypeMemoryCache,
            WKWebsiteDataTypeOfflineWebApplicationCache,
        ]
        for space in spaces {
            Spaces.store(for: space.id).removeData(ofTypes: types, modifiedSince: .distantPast) {}
        }
        announce("Cache cleared")
    }

    func clearHistory() {
        history.forget()
        announce("History cleared")
    }

    /// The last few places, for the History menu.
    var recentlyVisited: [History.Trace] {
        history.recent()
    }

    // MARK: - what sites may use

    /// The question at the top of the page — a site asking for the camera, the
    /// microphone, where you are, notifications or your screen — and every
    /// one waiting behind it (see Permissions.swift).
    @Published var asking: PermissionAsk?
    var asks: [PermissionAsk] = []
    /// A window a page tried to open on its own, just stopped.
    @Published var blockedPopup: BlockedPopup?
    /// A page allowed to know where you are asked, and macOS said Search may
    /// not (see Location.swift).
    @Published var locationRefused = false
    /// A page wanted to turn what you say into text, and macOS said no — why
    /// (see SpeechAccess.swift).
    @Published var speechRefused: SpeechAccess.Refusal?

    /// Everything every site has been allowed or refused, for the day you
    /// want to change your mind.
    func forgetSitePermissions() {
        SitePermissions.shared.forgetAll()
        announce("Every site will ask again")
    }

    // MARK: - pinning

    /// The pinned tab whose letter is being typed over, in place. There is no
    /// dialog: pinning happens at once, with a letter guessed from the address,
    /// and that letter arrives selected so the next keystroke replaces it.
    @Published var editingPin: Tab.ID?

    /// The groups of the row on screen, in the order they are drawn.
    @Published var groups: [TabGroup] = [] {
        didSet { groupAvailable = nil }
    }
    /// Groups just closed, each while its line offers Undo.
    @Published private(set) var closedGroups: [ClosedGroup] = []
    /// The group whose name is being typed.
    @Published var editingGroup: TabGroup.ID?

    // Every change of place publishes the row, even if its order didn't
    // change (see put). A selection or a resize needn't scan it again.
    private var pinCounts: (essential: Int, kept: Int)?
    private var counts: (essential: Int, kept: Int) {
        if let pinCounts { return pinCounts }
        var result = (essential: 0, kept: 0)
        for tab in tabs {
            switch tab.place {
            case .essential: result.essential += 1
            case .kept: result.kept += 1
            case .loose: break
            }
        }
        pinCounts = result
        return result
    }

    var pinnedCount: Int { counts.essential }

    /// The tabs pinned as lines in the column, which come straight after the
    /// squares in the row.
    var keptCount: Int { counts.kept }

    /// The three blocks the row is made of, in this order: the squares (the
    /// Essentials), the lines pinned under them, and the rest. Which one a
    /// tab is in is `Tab.place`.
    enum Place: Int, CaseIterable, Comparable {
        case essential, kept, loose

        static func < (a: Place, b: Place) -> Bool { a.rawValue < b.rawValue }
    }

    /// Where a block sits in the row.
    func block(_ place: Place) -> Range<Int> {
        let pins = counts
        let loose = pins.essential + pins.kept
        switch place {
        case .essential: return 0..<pins.essential
        case .kept: return pins.essential..<loose
        case .loose: return loose..<tabs.count
        }
    }

    /// A row in the order the blocks keep. Every change here keeps that
    /// order; this puts right a row written down that doesn't, rather than
    /// let `block` count across one it would misread.
    static func ordered(_ row: [Tab], groups: [TabGroup] = [], freeFirst: Bool = false) -> [Tab] {
        let known = Set(groups.map(\.id))
        return Place.allCases.flatMap { place -> [Tab] in
            let here = row.filter { $0.place == place }
            guard place == .loose, !known.isEmpty else { return here }
            let members = Dictionary(grouping: here, by: \.group)
            let grouped = groups.flatMap { members[$0.id] ?? [] }
            let free = here.filter { tab in tab.group.map { !known.contains($0) } ?? true }
            return freeFirst ? free + grouped : grouped + free
        }
    }

    /// Makes the tab one of `place`'s, at `slot` among them — at their end
    /// when none is given — whichever block it was in before.
    func put(_ tab: Tab, _ place: Place, at slot: Int? = nil) {
        guard let here = tabs.firstIndex(where: { $0.id == tab.id }) else { return }
        // A tab with no address has nothing to keep: pinned, ⌘W would have
        // no page to put down, and it could never be closed.
        guard place == .loose || !tab.isBlank else { return }
        if place != .essential, editingPin == tab.id { editingPin = nil }
        // A tab pinned as a line is never pinned out of sight, under a
        // heading folded earlier — nor let go of there mid-drag.
        if place == .kept { prefs.pinnedFolded = false }
        if place == .essential, tab.pin == nil { tab.pin = tab.monogram }
        if place != .essential { tab.pin = nil }
        tab.kept = place == .kept
        tab.group = nil
        var row = tabs
        row.remove(at: here)
        // Among the ordinary tabs, a place is one among those in no group:
        // the groups' stay together on whichever side of them Settings asks for.
        let grouped = place == .loose ? row.filter { $0.place == .loose && $0.group != nil }.count : 0
        let start = row.filter { $0.place < place }.count + (freeFirst ? 0 : grouped)
        let count = row.filter { $0.place == place }.count - grouped
        row.insert(tab, at: start + min(max(0, slot ?? count), count))
        // Always, even when the tab kept its index: which block a tab is in
        // lives on the tab, which the browser doesn't watch, and the column
        // only redraws its blocks when the row is published anew.
        tabs = row
        writeSession(now: true)
    }

    /// Add to Essentials. Squares live at the head of the row in the order
    /// they were pinned, so their letters never move under your hand. No
    /// dialog and no waiting cursor: the letter is taken from the address
    /// and applied. Changing it is a separate act, for the day it matters —
    /// which is why it is not folded into this one.
    func pin(_ tab: Tab) {
        guard tab.pin == nil else { return }
        put(tab, .essential)
    }

    /// The spaces whose tabs were loaded this session. Once: a tab put down
    /// after that stays put down, however often its space is come back to.
    private var pinnedWoken: Set<UUID> = []
    /// Tabs waiting their turn to load. One put down with ⌘W before its turn
    /// comes is taken off, and left down.
    private var pinnedWaking: Set<Tab.ID> = []
    private var startupLoads: Task<Void, Never>?

    /// The squares and the pinned lines of the row on screen — or only the
    /// squares, every tab, or none, as Settings › Tabs › Load with Search
    /// says — loaded the first time this session the row is shown. Pinned is
    /// open and ready, as in Zen and Arc, not something to click before it
    /// is there. After the tab on screen and one at a time, so the window is
    /// up and its page on the way before any of them takes a turn.
    func wakePinned() {
        startupLoads?.cancel()
        let load = prefs.startLoad
        guard load != .none else { return }
        let space = spaceID
        if pinnedWoken.insert(space).inserted {
            for tab in tabs where load.loads(tab.place) && tab.asleep && tab.id != activeID {
                pinnedWaking.insert(tab.id)
            }
        }
        // When returning to a space, resume only its unfinished work. Hold
        // IDs, not pages: closing a tab must release it before its turn.
        let waiting = tabs.compactMap { pinnedWaking.contains($0.id) ? $0.id : nil }
        guard !waiting.isEmpty else { return }
        startupLoads = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .seconds(1))
                weak var previous = self?.active
                for id in waiting {
                    guard self?.pinnedWaking.contains(id) == true else { continue }
                    // Yield to a slow load, but never let a stalled page
                    // hold the rest of startup indefinitely.
                    for _ in 0..<8 {
                        guard previous?.built?.isLoading == true else { break }
                        try await Task.sleep(for: .milliseconds(250))
                    }
                    guard let self, spaceID == space, !Task.isCancelled else { return }
                    guard pinnedWaking.remove(id) != nil,
                          let tab = tabs.first(where: { $0.id == id }),
                          tab.id != activeID, prefs.startLoad.loads(tab.place),
                          tab.wake(background: true) else { continue }
                    previous = tab
                    try await Task.sleep(for: .milliseconds(250))
                }
            } catch { /* Switched spaces. */ }
        }
    }

    /// Pin as a line in the column, at the end of the others.
    func keep(_ tab: Tab) {
        put(tab, .kept)
    }

    /// Back among the ordinary tabs, at their head.
    func unkeep(_ tab: Tab) {
        put(tab, .loose, at: 0)
    }

    /// Clear, on the line under the pinned tabs: every ordinary tab goes, as
    /// in Zen. The squares, the pinned lines and the groups stay, and you land
    /// on the one of them you last looked at — or on a new tab, with none
    /// awake.
    func clearTabs() {
        // Each page is asked whether it may go (see `mayGo`); one that is
        // still being asked goes when it has answered, or stays.
        sweep(tabs.filter { $0.place == .loose && $0.group == nil && mayGo($0) })
    }

    /// Tabs that may go, gone in one breath.
    private func sweep(_ going: [Tab]) {
        guard !going.isEmpty else { return }
        cancelTabEdit()
        if let floating, going.contains(where: { $0.id == floating }) { land() }
        let gone = Set(going.map(\.id))
        let wasActive = activeID.map(gone.contains) ?? false
        // Only the last twelve can survive in Recently Closed. Keep their
        // original positions and publish the new menu once for the batch.
        var recent: [Ghost] = []
        let closed = Date()
        for (index, tab) in tabs.enumerated().reversed() where gone.contains(tab.id) {
            guard !tab.shy, let url = tab.address else { continue }
            recent.append(Ghost(url: url, title: tab.title, index: index, memory: tab.remembered, closed: closed))
            if recent.count == 12 { break }
        }
        recall(Array(recent.reversed()))
        pinnedWaking.subtract(gone)
        parting.subtract(gone)
        for tab in going {
            Bench.shared.forget(tab)
            tab.close()
        }
        tabs.removeAll { gone.contains($0.id) }
        if wasActive {
            activeID = nil
            if let back = tabs.filter({ !$0.asleep }).max(by: { $0.touched < $1.touched }) {
                select(back)
            } else {
                newTab()
            }
        }
        writeSession(now: true)
    }

    // MARK: - groups

    /// Whether ungrouped ordinary tabs sit directly under the pinned ones,
    /// above any tab groups, rather than after them.
    var freeFirst: Bool { prefs.newTabSpot == .top }

    /// Where the ungrouped ordinary tabs sit in the row: first under the
    /// pinned blocks when new tabs open at the top, and after the groups
    /// otherwise.
    var freeRange: Range<Int> {
        let loose = block(.loose)
        if freeFirst {
            let count = tabs.filter { $0.place == .loose && $0.group == nil }.count
            return loose.lowerBound..<(loose.lowerBound + count)
        }
        let grouped = tabs.filter { $0.place == .loose && $0.group != nil }.count
        return (loose.lowerBound + grouped)..<loose.upperBound
    }

    /// The start of the ungrouped ordinary tabs — where a new tab at the top
    /// lands.
    var freeStart: Int { freeRange.lowerBound }

    /// The site a tab could be grouped by, if it could be grouped at all. A
    /// script's tabs are the script's, and a private tab keeps to itself.
    private func groupingSite(of tab: Tab) -> String? {
        guard tab.place == .loose, tab.group == nil, !tab.bench, !tab.shy else { return nil }
        return TabGroup.site(of: tab.pending ?? tab.address)
    }

    private var groupAvailable: Bool?

    /// Whether Group has anything to do: a site with two tabs out, or with
    /// one and a group of its own to go to. A site's one tab stays where it
    /// is, as a group of one would only lengthen the column by a line.
    var canGroup: Bool {
        if let groupAvailable { return groupAvailable }
        var seen = Set(groups.map(\.site))
        let available = tabs.contains { tab in
            guard let site = groupingSite(of: tab) else { return false }
            return !seen.insert(site).inserted
        }
        groupAvailable = available
        return available
    }

    /// Group, beside Clear: every ordinary tab into the group of its site,
    /// which is made if there are two to put in it.
    func groupBySite() {
        // Preserve first appearance and resolve each page's site only once.
        var sites: [String] = []
        var members: [String: [Tab]] = [:]
        for tab in tabs {
            guard let site = groupingSite(of: tab) else { continue }
            if members[site] == nil { sites.append(site) }
            members[site, default: []].append(tab)
        }
        let existing = Dictionary(groups.map { ($0.site, $0.id) }, uniquingKeysWith: { first, _ in first })
        var additions: [TabGroup] = []
        for site in sites {
            guard let pages = members[site] else { continue }
            let id: TabGroup.ID
            if let found = existing[site] {
                id = found
            } else {
                guard pages.count >= 2 else { continue }
                let fresh = TabGroup(site: site, name: TabGroup.name(of: site, from: pages.map(\.title)))
                additions.append(fresh)
                id = fresh.id
            }
            for tab in pages { tab.group = id }
        }
        if !additions.isEmpty { groups += additions }
        tabs = Browser.ordered(tabs, groups: groups, freeFirst: freeFirst)
        writeSession(now: true)
    }

    /// Ungroup: the group goes and its tabs stay, among the ungrouped.
    func ungroup(_ id: TabGroup.ID) {
        guard groups.contains(where: { $0.id == id }) else { return }
        if editingGroup == id { editingGroup = nil }
        for tab in tabs where tab.group == id { tab.group = nil }
        groups.removeAll { $0.id == id }
        tabs = Browser.ordered(tabs, groups: groups, freeFirst: freeFirst)
        writeSession(now: true)
    }

    /// The group's cross: its tabs go with it, each page asked first as Clear
    /// asks, and its line offers them back for a moment. One still being
    /// asked stays in the group until it has answered.
    func closeGroup(_ id: TabGroup.ID) {
        guard let at = groups.firstIndex(where: { $0.id == id }) else { return }
        let group = groups[at]
        let going = tabs.filter { $0.group == id && mayGo($0) }
        guard !going.isEmpty else { return }
        if editingGroup == id { editingGroup = nil }
        let pages = going.compactMap { tab in
            tab.address.map { ClosedGroup.Page(url: $0, title: tab.title, name: tab.name, memory: tab.remembered) }
        }
        let looked = going.filter { $0.address != nil }.firstIndex { $0.id == activeID }
        let before = Set(ghosts.map(\.id))
        sweep(going)
        let line = ClosedGroup(
            group: group, pages: pages, at: at, looked: looked,
            ghosts: ghosts.map(\.id).filter { !before.contains($0) }
        )
        closedGroups.append(line)
        DispatchQueue.main.asyncAfter(deadline: .now() + ClosedGroup.patience) { [weak self] in
            self?.closedGroups.removeAll { $0.id == line.id }
        }
    }

    /// Undo, on the line of a group just closed. Asleep, as tabs from last
    /// time are, with what they knew: only the one you were on loads now.
    func reopenGroup(_ closed: ClosedGroup) {
        guard closedGroups.contains(where: { $0.id == closed.id }) else { return }
        closedGroups.removeAll { $0.id == closed.id }
        ghosts.removeAll { closed.ghosts.contains($0.id) }
        // Group pressed in the meantime may have made the site a new group:
        // its tabs join that one rather than make a second.
        var home = groups.first { $0.id == closed.group.id || $0.site == closed.group.site }?.id
        if home == nil {
            groups.insert(closed.group, at: min(closed.at, groups.count))
            home = closed.group.id
        }
        let back = closed.pages.map { page -> Tab in
            let tab = Tab()
            prepare(tab)
            tab.restore(url: page.url, title: page.title, name: page.name, memory: page.memory)
            tab.group = home
            return tab
        }
        tabs = Browser.ordered(tabs + back, groups: groups, freeFirst: freeFirst)
        if let looked = closed.looked, back.indices.contains(looked) { select(back[looked]) }
        writeSession(now: true)
    }

    /// A tab dragged or sent into a group, at `slot` among its tabs and at
    /// their end with none; or, with no group, among the ungrouped.
    func put(_ tab: Tab, into group: TabGroup.ID?, at slot: Int? = nil) {
        guard let here = tabs.firstIndex(where: { $0.id == tab.id }) else { return }
        if editingPin == tab.id { editingPin = nil }
        tab.pin = nil
        tab.kept = false
        tab.group = group
        var row = tabs
        row.remove(at: here)
        let beside = row.filter { $0.place == .loose && $0.group == group }
        var at = row.count
        if let slot, beside.indices.contains(slot) {
            at = row.firstIndex { $0.id == beside[slot].id } ?? at
        } else if let last = beside.last {
            at = (row.firstIndex { $0.id == last.id } ?? at - 1) + 1
        }
        row.insert(tab, at: at)
        tabs = Browser.ordered(row, groups: groups, freeFirst: freeFirst)
        rememberSession()
    }

    func toggleFold(_ id: TabGroup.ID) {
        guard let at = groups.firstIndex(where: { $0.id == id }) else { return }
        groups[at].folded.toggle()
        rememberSession()
    }

    func beginGroupRename(_ id: TabGroup.ID) {
        cancelTabEdit()
        editingGroup = id
    }

    /// Return, or a press anywhere else. Nothing typed keeps the name it had.
    func finishGroupRename(_ id: TabGroup.ID, name: String) {
        guard editingGroup == id else { return }
        editingGroup = nil
        let typed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !typed.isEmpty, let at = groups.firstIndex(where: { $0.id == id }) else { return }
        groups[at].name = typed
        writeSession(now: true)
    }

    /// A group is there for as long as it has tabs.
    private func dropEmptyGroups() {
        let inUse = Set(tabs.compactMap(\.group))
        guard groups.contains(where: { !inUse.contains($0.id) }) else { return }
        groups.removeAll { !inUse.contains($0.id) }
    }

    /// The choice in Settings changed: put the ungrouped tabs above or below
    /// the groups to match, in this space and the parked ones.
    private func reorderForSpot(_ spot: NewTabSpot) {
        let first = spot == .top
        if !groups.isEmpty {
            tabs = Browser.ordered(tabs, groups: groups, freeFirst: first)
        }
        for space in parked.keys {
            guard let row = parked[space], !row.groups.isEmpty else { continue }
            parked[space]?.tabs = Browser.ordered(row.tabs, groups: row.groups, freeFirst: first)
        }
        writeSession(now: true)
    }

    /// The switch in Settings turned off: every space's tabs back among the
    /// others, and nothing left to come back on its own.
    func dissolveGroups() {
        closedGroups = []
        editingGroup = nil
        for tab in tabs + parkedTabs { tab.group = nil }
        groups = []
        for space in parked.keys { parked[space]?.groups = [] }
        tabs = Browser.ordered(tabs)
        writeSession(now: true)
    }

    /// Which of a row's saved groups it still has tabs in. Any other is
    /// forgotten, and with the switch off all of them are, tabs and all.
    private func settle(_ saved: [TabGroup]?, on row: [Tab]) -> [TabGroup] {
        let inUse = Set(row.compactMap(\.group))
        let kept = prefs.tabGroups ? (saved ?? []).filter { inUse.contains($0.id) } : []
        let known = Set(kept.map(\.id))
        for tab in row where tab.group.map({ !known.contains($0) }) == true { tab.group = nil }
        return kept
    }

    /// Change Letter, or a double-click on the square itself.
    func editLetter(_ tab: Tab) {
        guard tab.pin != nil else { return }
        editingPin = tab.id
    }

    /// Typed into the square. Empty leaves the letter as it was — a pinned tab
    /// with nothing on it would be a blank square you could never identify.
    func letter(_ typed: String, for tab: Tab) {
        guard let first = typed.trimmingCharacters(in: .whitespacesAndNewlines).first else {
            return
        }
        tab.pin = String(first).uppercased()
    }

    func endPinEdit() {
        guard editingPin != nil else { return }
        editingPin = nil
        writeSession(now: true)
    }

    func unpin(_ tab: Tab) {
        // Back out of the pinned block, to the head of the loose tabs.
        put(tab, .loose, at: 0)
    }

    // MARK: - the address, in the tab itself

    /// Clicking the tab you are already on turns it into the address, short
    /// form, ready to be changed.
    @Published private(set) var editingTab: Tab.ID?
    @Published var tabDraft = ""
    /// Set while that field is being used to name the tab rather than to go
    /// somewhere: the same field, the same keys, a different thing at the end.
    @Published private(set) var renamingTab = false

    func beginTabEdit(_ tab: Tab) {
        guard let url = tab.address else {
            edit()
            return
        }
        renamingTab = false
        tabDraft = Address.pretty(url)
        editingTab = tab.id
    }

    /// Rename. The name the tab is wearing arrives selected, so typing
    /// replaces it; emptying the field gives the page its own title back.
    func beginTabRename(_ tab: Tab) {
        renamingTab = true
        tabDraft = tab.label
        editingTab = tab.id
    }

    func commitTabEdit() {
        guard let id = editingTab, let tab = tabs.first(where: { $0.id == id }) else { return }
        if renamingTab {
            let typed = tabDraft.trimmingCharacters(in: .whitespacesAndNewlines)
            tab.name = typed.isEmpty ? nil : typed
            cancelTabEdit()
            writeSession(now: true)
            return
        }
        guard let url = destination(for: tabDraft) else {
            // Stay put and say so, rather than quietly throwing the edit away.
            refusals += 1
            return
        }
        editingTab = nil
        tab.go(to: url)
    }

    func cancelTabEdit() {
        editingTab = nil
        renamingTab = false
        tabDraft = ""
    }

    /// A click somewhere else — the page, the column below, the rest of the
    /// strip — while a tab's address or name is being edited in the tab: what
    /// was typed is kept, as Return keeps it. An address left as it was loads
    /// nothing again, and a field left empty is let go.
    func finishTabEdit() {
        guard let id = editingTab, let tab = tabs.first(where: { $0.id == id }) else { return }
        if renamingTab {
            commitTabEdit()
            return
        }
        let draft = tabDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        if draft.isEmpty || tab.address.map({ Address.pretty($0) == draft }) == true
            || destination(for: draft) == nil {
            cancelTabEdit()
            return
        }
        commitTabEdit()
    }

    // MARK: - saying so

    /// A line that rises from the bottom, says one thing, and leaves.
    @Published private(set) var announcement: String?
    /// Claude's access as the settings file had it at launch, higher than
    /// Settings left it: the question at the bottom of the window, until
    /// answered (see Preferences.claude).
    @Published private(set) var claudeAsking: ClaudeAccess?
    /// The level Claude had before the last change, to tell going up from down.
    private var claudeWas = ClaudeAccess.off

    /// Yes: the level the settings file had, with Settings' own mark now.
    func allowClaude() {
        guard let level = claudeAsking else { return }
        claudeAsking = nil
        prefs.claude = level
    }

    /// No: Claude stays where Settings last put it, and isn't asked again.
    func keepClaudeAsIs() {
        claudeAsking = nil
        prefs.keepClaudeWithheld()
    }

    /// ⌘⇧C. The address, in the clipboard, and a line that says as much.
    func copyAddress() {
        guard let url = active?.address else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.absoluteString, forType: .string)
        announce("Address copied")
    }

    /// For pasting into notes and messages that read Markdown: a title that
    /// links, not a bare address to explain in your own words.
    func copyMarkdownLink() {
        guard let tab = active, let url = tab.address else { return }
        // A backslash first, so the ones added next aren't doubled; then both
        // brackets, either of which would end or break the link's text.
        let title = tab.label
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "[", with: "\\[")
            .replacingOccurrences(of: "]", with: "\\]")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("[\(title)](\(url.absoluteString))", forType: .string)
        announce("Link copied")
    }

    func announce(_ text: String) {
        announcement = text
        hush?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.announcement = nil }
        hush = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.7, execute: work)
    }

    /// The zoom level, when it shows somewhere other than the bottom, on the
    /// same clock as the line there.
    @Published private(set) var zoomNote: String?

    private func showZoom(_ text: String) {
        zoomNote = text
        zoomHush?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.zoomNote = nil }
        zoomHush = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.7, execute: work)
    }

    /// The names extensions asked their downloads to be saved under.
    var namedDownloads: [URL: String] = [:]

    /// Tabs you closed, newest last, so ⌘⇧T can put them back where they were
    /// and the History menu can offer them by name.
    @Published private(set) var ghosts: [Ghost] = []

    struct Ghost: Identifiable, Equatable {
        let id = UUID()
        let url: URL
        let title: String
        let index: Int
        /// The page's own history as it closed — its back list, and where
        /// it was scrolled to — so it comes back as the tab it was and not
        /// only as its last address. Nil for a page there is none to take
        /// from: one that never loaded, an extension's.
        var memory: Any?
        /// When it closed. Nil for a tab left behind at launch, which only
        /// came into the list then.
        var closed: Date?

        var label: String { title.isEmpty ? Address.pretty(url) : title }

        static func == (a: Ghost, b: Ghost) -> Bool { a.id == b.id }
    }

    private var bag = Set<AnyCancellable>()
    /// The minute-by-minute look for tabs to put to sleep, and the ear for
    /// macOS saying memory is short. See Sleep.swift.
    var dozing: Timer?
    var pressure: DispatchSourceMemoryPressure?
    /// Tabs whose sleep is already under way, and how many Retina snapshots
    /// are in flight, so memory-pressure bursts don't pile work on the same
    /// tab or spike allocations ahead of jetsam.
    var sleeping: Set<Tab.ID> = []
    var snapshotting = 0
    /// The Chrome Web Store's pages, told when installs come and go. See StoreRelay.swift.
    var storeWatch: AnyCancellable?
    private var hush: DispatchWorkItem?
    private var zoomHush: DispatchWorkItem?
    private var zoomShown = 100
    private var remembering = false
    /// Spaces (see Spaces.swift): every one, the one on screen, and the
    /// rows of tabs of the others.
    @Published var spaces = Spaces.read() {
        didSet { Spaces.sharing = Set(spaces.filter { $0.sharesSignIns == true }.map(\.id)) }
    }
    @Published var spaceID = Space.firstID
    var parked: [UUID: Parked] = [:]
    /// How far the column's rows have followed two fingers sideways, and
    /// whether the card for a new space stands in for them (see SpaceSwipe).
    @Published var spaceSwipe: CGFloat = 0
    @Published var makingSpace = false
    /// A link's page, peeked at over this one (see Peek.swift).
    @Published var peekTab: Tab?
    /// Which way the last change of space went: 1 to the next, -1 back.
    @Published var spaceStep = 1

    // MARK: - beginning and ending

    override init() {
        Launch.mark("browser")
        super.init()
        Downloads.shared.browser = self
        Shield.shared.enabled = prefs.shielded
        Shield.shared.compile()
        if #available(macOS 15.4, *) { Extensions.shared.start(for: self) }
        if prefs.claude != .off { Bench.shared.start(for: self) }
        // Set higher than Settings left it: held at what Settings said, and
        // you are asked (see Preferences.claude).
        claudeAsking = prefs.claudeWithheld
        claudeWas = prefs.claude
        welcoming = !prefs.welcomed
        // Asked to stay out of the way: it starts that way (see Fold.swift).
        folded = prefs.sidebar && prefs.sideHides
        // Once a day, quietly: is there a newer one?
        Updater.shared.checkIfDue { [weak self] line in self?.announce(line) }
        // Settings › General › Sync settings through iCloud Drive (see Sync.swift).
        SettingsSync.start { [weak self] line in self?.announce(line) }
        LocationFeed.shared.onRefused = { [weak self] in self?.locationRefused = true }
        SpeechAccess.onRefused = { [weak self] in self?.speechRefused = $0 }
        FormRelay.passkeysOffered = prefs.passkeys

        // The History menu lists what the history holds, and the menu is drawn
        // from this object's changes — so the history's are passed on.
        history.objectWillChange
            .sink { [weak self] in self?.objectWillChange.send() }
            .store(in: &bag)
        bookmarks.objectWillChange
            .sink { [weak self] in self?.objectWillChange.send() }
            .store(in: &bag)

        // An icon that arrives is put on every tab showing that site, not only
        // the one that happened to ask for it.
        Favicons.shared.arrived = { [weak self] host, image in
            guard let self else { return }
            for tab in tabs + parkedTabs where tab.address?.host()?.lowercased() == host {
                tab.icon = image
            }
        }
        // The little window's own three buttons.
        floater.onReturn = { [weak self] in
            guard let self else { return }
            // The window closes first, and unconditionally. Hanging that on
            // finding the tab again is how a little window survives the button
            // meant to dismiss it.
            let came = self.floating
            self.land()
            if let came, let tab = self.tabs.first(where: { $0.id == came }) {
                self.select(tab)
            }
            NSApp.activate(ignoringOtherApps: true)
            Links.bringWindow()
        }
        floater.onSkip = { [weak self] seconds in
            guard let self, let id = self.floating,
                  let tab = self.tabs.first(where: { $0.id == id })
            else { return }
            tab.web.evaluateInSearch(Isolate.skip(seconds))
        }
        floater.onProgress = { [weak self] answer in
            guard let self, let id = self.floating,
                  let tab = self.tabs.first(where: { $0.id == id })
            else { return }
            tab.web.evaluateInSearch(Isolate.where_) { found in
                MainActor.assumeIsolated {
                    guard let pair = found as? [Any], pair.count == 2,
                          let through = pair[0] as? Double,
                          let playing = pair[1] as? Bool
                    else { return }
                    answer(through, playing)
                }
            }
        }
        floater.onPlayPause = { [weak self] answer in
            guard let self, let id = self.floating,
                  let tab = self.tabs.first(where: { $0.id == id })
            else { return }
            tab.web.evaluateInSearch(Isolate.toggle) { playing in
                MainActor.assumeIsolated { answer((playing as? Bool) ?? true) }
            }
        }
        floater.onClose = { [weak self] in self?.land() }

        // Yesterday's tabs, or one empty one. Either way a web view is built
        // now, which starts a content process while the window is still being
        // drawn — so the first address you type navigates instead of waiting
        // for WebKit to get up.
        defer {
            follow()
            watchForSleep()
        }

        // What a deleted space left behind, if WebKit wouldn't let it go then.
        Spaces.sweep()
        Spaces.sharing = Set(spaces.filter { $0.sharesSignIns == true }.map(\.id))
        // The space you were in, when there are spaces (see Spaces.swift).
        if prefs.usesSpaces, let last = Store.settings.string(forKey: "space.current").flatMap(UUID.init),
           spaces.contains(where: { $0.id == last }) {
            spaceID = last
            Spaces.current = last
        }
        restoreSession()
        if prefs.usesSpaces { preloadSpaces() }
        Launch.mark("restored")
    }

    /// The row of tabs the space on screen had last time, or one empty tab.
    func restoreSession() {
        let (saved, left) = lastRow(of: spaceID)
        recall(left)
        // A blank tab costs nothing until it is asked for its page. Its web
        // view — and with it WebKit's helper processes — is built a moment
        // after the window is up, so that the first address typed finds
        // everything already running, and the first frame never had to
        // share the CPU with it.
        func blank() {
            let tab = Tab()
            adopt(tab)
            activeID = tab.id
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak tab] in
                guard let tab, tab.isBlank else { return }
                _ = tab.web
            }
        }
        guard !saved.tabs.isEmpty else {
            blank()
            return
        }
        let row = restoredTabs(saved.tabs)
        guard !row.isEmpty else {
            adopt(Tab())
            return
        }
        groups = settle(saved.groups, on: row)
        tabs = Browser.ordered(row, groups: groups, freeFirst: freeFirst)
        guard prefs.restoresTabs else {
            // A fresh start: a new tab on screen, after the pinned ones,
            // which load as Settings › Tabs › Load with Search says.
            blank()
            wakePinned()
            return
        }
        // Where you were is kept by tab, not by index, through the reorder.
        let looked = row[min(max(0, saved.active), row.count - 1)].id
        let here = tabs.firstIndex { $0.id == looked } ?? 0
        activeID = tabs[here].id
        // The one you were looking at loads now; the pinned ones follow,
        // and nothing else loads until it is looked at.
        tabs[here].wake()
        wakePinned()
    }

    /// A space's row as its session left it — or, with Settings › Tabs ›
    /// Open with the tabs from last time off, only what was pinned of it:
    /// the Essentials and the pinned lines are places kept, not pages left
    /// open. The tabs left out are handed back as closed ones, the one
    /// that was on screen last of them, so that ⇧⌘T brings back first what
    /// you were looking at (see `recall`).
    private func lastRow(of space: UUID) -> (row: Session.Shape, left: [Ghost]) {
        let saved = Session.read(space: space)
        guard !prefs.restoresTabs else { return (saved, []) }
        var left = saved.tabs.enumerated().filter { $0.element.pin == nil && $0.element.kept != true }
        if let looked = left.firstIndex(where: { $0.offset == saved.active }) { left.append(left.remove(at: looked)) }
        let gone = left.compactMap { place, entry in
            URL(string: entry.url).map { Ghost(url: $0, title: entry.title, index: place) }
        }
        return (Session.Shape(tabs: saved.tabs.filter { $0.pin != nil || $0.kept == true }, active: 0), gone)
    }

    /// Tabs a row was opened without, into Recently Closed — as its row
    /// comes on screen, so ⇧⌘T in a space brings back that space's.
    func recall(_ left: [Ghost]) {
        guard !left.isEmpty else { return }
        ghosts = Array((ghosts + left).suffix(12))
    }

    /// The few settings that something else has to be told about. The rest are
    /// read where they are used.
    private func follow() {
        followStore()
        // Spaces turned off: back to the first, whose tabs are the ones there
        // were before (see Spaces.swift).
        prefs.$usesSpaces
            .dropFirst()
            .sink { [weak self] on in if on { self?.preloadSpaces() } else { self?.leaveSpaces() } }
            .store(in: &bag)
        prefs.$shielded
            .dropFirst()
            .sink { [weak self] on in
                guard let self else { return }
                Shield.shared.enabled = on
                Shield.shared.apply(to: tabs.compactMap { $0.built?.configuration.userContentController })
                announce(on ? "Ads and trackers blocked" : "Blocking off — reload to see the difference")
            }
            .store(in: &bag)

        // The look changes — from Settings, or from the Mac while set to
        // System — and the icons a site keeps for each scheme change with it.
        // A beat after, so the appearance has actually turned over.
        prefs.$look
            .dropFirst()
            .sink { [weak self] _ in
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self?.relook() }
            }
            .store(in: &bag)
        DistributedNotificationCenter.default().publisher(for: Notification.Name("AppleInterfaceThemeChangedNotification"))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard self?.prefs.look == .system else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self?.relook() }
            }
            .store(in: &bag)

        prefs.$claude
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] level in
                guard let self else { return }
                let was = claudeWas
                claudeWas = level
                if level == .off {
                    // A turn later: a request that turned it off still gets its answer.
                    DispatchQueue.main.async { if self.prefs.claude == .off { Bench.shared.stop() } }
                    announce("Claude can't use Search")
                    return
                }
                if was == .off { Bench.shared.start(for: self) }
                Bench.shared.access(changed: level, browser: self)
                if was != .off { announce("Claude: \(level.title.lowercased())") } else { announce("Claude can use Search: \(level.title.lowercased())") }
            }
            .store(in: &bag)

        // Every tab's next page, and the page each is showing now (see AutoScroll.swift).
        prefs.$autoScroll
            .dropFirst()
            .sink { [weak self] on in
                guard let self else { return }
                for tab in tabs + parkedTabs {
                    tab.arm(hiding: curtain.css(on: curtain.host(of: tab.address)))
                    tab.built?.evaluateQuietly(on ? AutoScroll.script : AutoScroll.off)
                }
            }
            .store(in: &bag)

        // Every tab's next page, and the page each is showing now.
        prefs.$showsLinks
            .dropFirst()
            .sink { [weak self] on in
                guard let self else { return }
                if !on { linkStatus.dismiss() }
                for tab in tabs + parkedTabs {
                    tab.arm(hiding: curtain.css(on: curtain.host(of: tab.address)))
                    tab.built?.evaluateQuietly(on ? HoveredLink.script : HoveredLink.off, in: .defaultClient)
                }
            }
            .store(in: &bag)

        prefs.$passkeys
            .dropFirst()
            .sink { [weak self] on in
                guard let self else { return }
                FormRelay.passkeysOffered = on
                // Each tab keeps whatever is hidden on the site it is showing:
                // re-arming with nothing would quietly restore every element
                // this person had taken off, everywhere.
                for tab in tabs {
                    tab.arm(hiding: curtain.css(on: curtain.host(of: tab.address)))
                }
                announce(on ? "Passkeys offered again — reload the page" : "Sites will ask for a password instead")
            }
            .store(in: &bag)

        // The window and the menus are drawn from this object; a setting that
        // changes what they show has to be heard here.
        prefs.objectWillChange
            .sink { [weak self] in self?.objectWillChange.send() }
            .store(in: &bag)

        // WebKit read the defaults once at the start and keeps its own copy.
        // The only way to change its mind while running is the same action
        // the Edit menu would send it, which also writes the default back.
        prefs.$tabGroups
            .dropFirst()
            .sink { [weak self] on in if !on { self?.dissolveGroups() } }
            .store(in: &bag)
        prefs.$newTabSpot
            .dropFirst()
            .sink { [weak self] spot in self?.reorderForSpot(spot) }
            .store(in: &bag)
        prefs.$autocorrect
            .dropFirst()
            .sink { [weak self] on in
                guard let self, let web = active?.web else { return }
                let selector = NSSelectorFromString("toggleAutomaticSpellingCorrection:")
                guard web.responds(to: selector) else { return }
                // Toggling is all there is, so it is only sent when the two
                // actually disagree.
                if UserDefaults.standard.bool(forKey: "WebAutomaticSpellingCorrectionEnabled") != on {
                    web.perform(selector, with: nil)
                }
                Preferences.tellWebKit(autocorrect: on)
                announce(on ? "Autocorrect on" : "Autocorrect off")
            }
            .store(in: &bag)
    }

    private func relook() {
        Favicons.shared.relook(tabs.filter { !$0.asleep })
    }

    func writeSession(now: Bool = false) {
        Session.write(
            now: now,
            space: spaceID,
            .init(
                tabs: tabs.compactMap { tab in
                    guard !tab.shy, !tab.bench else { return nil }
                    // A sleeping tab holds its address in `pending`; asking for
                    // it there too means a pin can never be written out of
                    // existence by whatever its web view happens to be showing.
                    guard let url = tab.pending ?? tab.address,
                          url.scheme?.hasPrefix("http") == true
                    else { return nil }
                    return Session.Entry(
                        url: url.absoluteString, title: tab.title, pin: tab.pin,
                        kept: tab.kept ? true : nil, name: tab.name, group: tab.group
                    )
                },
                active: tabs.firstIndex { $0.id == activeID } ?? 0,
                groups: groups.isEmpty ? nil : groups
            )
        )
    }

    private func rememberSession() {
        guard !remembering else { return }
        remembering = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            guard let self else { return }
            remembering = false
            writeSession()
        }
    }

    /// The app is quitting. Whatever the debounce above was waiting out, it
    /// stops waiting: this writes straight to disk, on the thread asking to
    /// quit, before there is a process left to finish the wait on its behalf.
    func flushSession() {
        writeSession(now: true)
    }

    // MARK: - tabs

    func newTab() {
        // On a private tab, a new one is private too: ⌘T from a page that
        // keeps nothing and landing on one that keeps everything is how a
        // private search ends up in the history.
        if active?.shy == true {
            newShyTab()
            return
        }
        // An extension's new tab page, if one asked and you said yes.
        if #available(macOS 15.4, *), let page = Extensions.shared.newTabPage {
            open(page, foreground: true, at: newTabSlot())
            summoning = false
            rememberSession()
            return
        }
        // Over the page, if asked for: the field comes up where you are, and
        // a tab is only made once there is somewhere for it to go.
        if prefs.newTabOver, let here = active, !here.isBlank {
            cancelTabEdit()
            summoning = false
            // Up before it is emptied, so the empty field has its list of
            // what is open.
            editing = true
            opening = true
            typed = ""
            focusRequest += 1
            return
        }
        // Never two empty tabs. One already open anywhere in the row comes to
        // its end and is the one opened, with whatever was typed into it and
        // never gone to cleared away — a row of identical empty tabs is what
        // pressing ⌘T twice, or holding it, used to leave.
        if let blank = tabs.last(where: { $0.isBlank && !$0.bench && !$0.shy }) {
            bring(blank, to: newTabSlot())
            if activeID != blank.id { leaving() }
            activeID = blank.id
            summoning = false
            typed = ""
            editing = false
            focusRequest += 1
            rememberSession()
            return
        }
        let tab = Tab()
        adopt(tab, at: newTabSlot())
        leaving()
        activeID = tab.id
        summoning = false
        typed = ""
        editing = false
        focusRequest += 1
        rememberSession()
        if #available(macOS 15.4, *) { Extensions.shared.offerNewTabPage(into: tab) }
    }

    /// A blank tab given an extension's new tab page: the page needs a view
    /// built from that extension's configuration, so it is a new tab in the
    /// blank one's place.
    func replaceBlank(_ tab: Tab, with url: URL) {
        guard let index = tabs.firstIndex(where: { $0.id == tab.id }) else { return }
        let url = Browser.page(url)
        let page = Tab(configuration: Browser.extensionConfiguration(for: url))
        prepare(page)
        tabs[index] = page
        page.go(to: url)
        if activeID == tab.id { activeID = page.id; editing = false }
        tab.close()
    }

    func select(_ tab: Tab) {
        // A peek is over the tab it was opened from; another tab puts it away.
        if peekTab != nil, tab.id != activeID { closePeek() }
        cancelTabEdit()
        translationOpen = false
        summoning = false
        suggesting = nil
        guard tab.id != activeID else { return }
        // Coming back to the tab whose video is out brings it home first, so
        // it is never lifted and landed in the same breath.
        if floating == tab.id { land() }
        // A page full screen in the window stays in its tab, as in Chrome.
        active?.leaveFullscreen()
        leaving()
        active?.left()
        activeID = tab.id
        tab.touch()
        tab.returned()
        // A tab brought back from last time, or waking from ⌘W while pinned,
        // opens the moment you look at it — and only if there was nothing to
        // wake is this the other case, one whose page quietly died while you
        // were elsewhere, which revive() checks for on its own.
        let woke = tab.wake()
        if !woke {
            tab.revive()
            Translator.shared.tabActivated(tab, browser: self)
        }
        rememberSession()
        editing = false
        typed = ""
    }

    private func restPin(_ tab: Tab) {
        pinnedWaking.remove(tab.id)
        Agent.clearWarm(tab.id)
        tab.rest()
    }

    /// ⌘W, or the cross on the tab. Closing the last one leaves a blank tab
    /// behind; closing that blank tab closes the window.
    ///
    /// `asking`: closed by hand, so its page is asked first whether it may go
    /// (see `mayGo`), as every browser asks one holding unsaved changes. Not
    /// for a tab a script, an extension or the page itself closes.
    func close(_ tab: Tab, asking: Bool = false) {
        guard let index = tabs.firstIndex(where: { $0.id == tab.id }) else { return }
        if asking, !mayGo(tab) { return }
        parting.remove(tab.id)

        // A tab whose page is out in the little window takes the window with
        // it. Left alone, the window would go on holding a page belonging to a
        // tab that no longer exists.
        if floating == tab.id { land() }

        // A pinned tab is not closed by ⌘W — it is put down. The letter or
        // the line keeps its place, the page is let go, and you land on
        // whatever you were looking at before. Only Unpin takes it out of
        // the row.
        if tab.place != .loose, !tab.isBlank {
            restPin(tab)
            // Put down from its cross or the middle button while another
            // tab is on screen, it leaves that one where it is.
            if activeID == tab.id {
                // Ordinary tabs first. Falling back to the most recent tab of
                // any kind meant closing one pin landed you on another pin,
                // and ⌘W bounced between the two instead of getting you out
                // of them.
                let others = tabs.filter { $0.id != tab.id && !$0.asleep }
                let loose = others.filter { $0.place == .loose }
                if let back = (loose.isEmpty ? others : loose).max(by: { $0.touched < $1.touched }) {
                    select(back)
                } else {
                    newTab()
                }
            }
            writeSession(now: true)
            return
        }

        pinnedWaking.remove(tab.id)
        if tabs.count == 1 {
            if tab.isBlank {
                NSApp.keyWindow?.performClose(nil)
            } else {
                let fresh = Tab()
                remember(tab, at: 0)
                Bench.shared.forget(tab)
                tab.close()
                adopt(fresh)
                tabs = [fresh]
                activeID = fresh.id
                typed = ""
            }
            return
        }

        remember(tab, at: index)
        Bench.shared.forget(tab)
        tab.close()
        tabs.remove(at: index)
        if activeID == tab.id {
            // The neighbour on the right, or the last one if there is no
            // right — through select(), same as everywhere else you land on
            // a tab, so one that was never built yet actually wakes up
            // instead of sitting there blank until a manual reload.
            select(tabs[min(index, tabs.count - 1)])
        }
        rememberSession()
    }

    /// Everything but this one. Pinned tabs are put down rather than removed —
    /// they are not open pages so much as places kept.
    func closeOthers(but keep: Tab) {
        select(keep)
        let approved = tabs.filter { $0.id != keep.id && mayGo($0) }
        var going: [Tab] = []
        for tab in approved {
            if tab.place != .loose, !tab.isBlank {
                if floating == tab.id { land() }
                restPin(tab)
            } else {
                going.append(tab)
            }
        }
        sweep(going)
    }

    /// Tabs closed by hand whose pages are being asked whether they may go,
    /// until each has answered.
    private(set) var parting: Set<Tab.ID> = []

    /// Whether a tab being closed by hand can go now. A page that listens
    /// for being left is asked by WebKit first (tryClose): one with nothing
    /// to say answers within moments, through `webViewDidClose`, and the
    /// close is finished from there; one holding unsaved changes has you
    /// asked (Dialogs.swift), and stays if you say so. A tab asleep, empty,
    /// or a script's has nobody to ask.
    private func mayGo(_ tab: Tab) -> Bool {
        guard !tab.bench, !tab.isBlank, let web = tab.built else { return true }
        // Asked already: ⌘W again, while the question is up, asks nothing new.
        guard !parting.contains(tab.id) else { return false }
        if web.tryClose() { return true }
        parting.insert(tab.id)
        return false
    }

    /// The question was answered with Stay: the tab is not closing after all.
    func stays(_ tab: Tab) { parting.remove(tab.id) }

    /// Pages given a load of our own to refuse, and pages just told to be
    /// stayed on (see Dialogs.swift, `stayed`). By the view itself, held
    /// weakly: neither outlives it.
    let refusing = NSHashTable<WKWebView>.weakObjects()
    let staying = NSHashTable<WKWebView>.weakObjects()
    /// The questions waiting to be asked, one at a time, and the one that
    /// is up (see Dialogs.swift, `askToLeave`).
    var leaveAsks: [LeaveAsk] = []
    var leaveAsking: LeaveAsk?

    /// Every ordinary tab after this one: below it in the column, to its
    /// right in the row across the top — Close Tabs to the Right, as every
    /// other browser's tab menu has it. Pinned tabs come before the ordinary
    /// ones and are never among them; from a pinned tab, every ordinary one
    /// is after it. A script's tabs are the script's to close.
    func closeAfter(_ tab: Tab) {
        let going = tabsAfter(tab)
        guard !going.isEmpty else { return }
        // The tab on screen among them: this one takes the screen first.
        // Closed where it stood, the next in the row would have come on
        // screen, woken, and been closed in its turn, all the way down.
        if going.contains(where: { $0.id == activeID }) { select(tab) }
        sweep(going.filter { mayGo($0) })
    }

    /// The tabs `closeAfter` closes — for the menus, which offer it only
    /// when there are any.
    func tabsAfter(_ tab: Tab) -> [Tab] {
        guard let here = tabs.firstIndex(where: { $0.id == tab.id }) else { return [] }
        return tabs[(here + 1)...].filter { $0.place == .loose && !$0.bench }
    }

    /// What the menus call it: the tabs are a column or a row.
    var closeAfterTitle: String { prefs.sidebar ? "Close Tabs Below" : "Close Tabs to the Right" }

    /// A link let go of over the tabs becomes a tab among them.
    func take(_ providers: [NSItemProvider]) -> Bool {
        var took = false
        for provider in providers {
            if provider.canLoadObject(ofClass: URL.self) {
                took = true
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    guard let url else { return }
                    DispatchQueue.main.async { self.open(url, foreground: true) }
                }
            } else if provider.canLoadObject(ofClass: String.self) {
                took = true
                _ = provider.loadObject(ofClass: String.self) { text, _ in
                    guard let text, let url = Address.url(from: text) else { return }
                    DispatchQueue.main.async { self.open(url, foreground: true) }
                }
            }
        }
        return took
    }

    /// ⌘⇧T. Back into the row at the place it left.
    func reopen() {
        guard let ghost = ghosts.last else { return }
        reopen(ghost)
    }

    /// Every one of them, oldest first, so each goes back to its place in
    /// the row and the newest ends up the tab on screen.
    func reopenAll() {
        for ghost in ghosts { reopen(ghost) }
    }

    /// One of them by name, from the History menu.
    func reopen(_ ghost: Ghost) {
        ghosts.removeAll { $0.id == ghost.id }
        let tab = Tab()
        prepare(tab)
        leaving()
        // Never into the pinned blocks or among groups: it comes back as an ordinary tab.
        tabs.insert(tab, at: min(max(ghost.index, freeRange.lowerBound), freeRange.upperBound))
        activeID = tab.id
        editing = false
        typed = ""
        tab.reopen(ghost.url, title: ghost.title, memory: ghost.memory)
    }

    /// Before the tab is thrown away: its page is asked for its history
    /// while there is still a page to ask.
    private func remember(_ tab: Tab, at index: Int) {
        guard !tab.shy, let url = tab.address else { return }
        ghosts.append(Ghost(url: url, title: tab.title, index: index, memory: tab.remembered, closed: Date()))
        if ghosts.count > 12 { ghosts.removeFirst() }
    }

    /// Dragged from one place in the row to another.
    func move(_ tab: Tab, to index: Int) {
        guard let here = tabs.firstIndex(where: { $0.id == tab.id }),
              index != here, tabs.indices.contains(index)
        else { return }
        // The pinned blocks and the loose one don't mix: a letter that wandered
        // into the middle of the titles would stop meaning anything. Moving
        // from one to another is put(_:_:at:).
        guard block(tab.place).contains(index) else { return }
        tabs.move(fromOffsets: IndexSet(integer: here), toOffset: index > here ? index + 1 : index)
        rememberSession()
    }

    func step(_ direction: Int) {
        guard tabs.count > 1, let here = tabs.firstIndex(where: { $0.id == activeID }) else { return }
        let next = (here + direction + tabs.count) % tabs.count
        select(tabs[next])
    }

    func select(index: Int) {
        guard tabs.indices.contains(index) else { return }
        select(tabs[index])
    }

    /// A link opened from a page lands next to the page it came from, not at
    /// the far end of the row — unless it is one of a batch, which keeps the
    /// order it came in.
    ///
    /// `from`: the tab it was opened out of. A private one's opens private,
    /// in the same store, as a link that asks for a new window already does.
    @discardableResult
    func open(_ url: URL, foreground: Bool, atEnd: Bool = false, at index: Int? = nil, from source: Tab? = nil) -> Tab {
        // An extension's own page is served only to a view built from that
        // extension's configuration.
        let url = Browser.page(url)
        let tab = tab(going: url, from: source)
        let placed = atEnd || index != nil
        let destination = index.map { min(max(0, $0), tabs.count) }
            ?? newTabSlot(from: atEnd ? nil : (source ?? active)?.id)
        tabs.insert(tab, at: destination)
        tab.parent = !placed && prefs.newTabSpot == .under ? source?.id : nil
        tab.go(to: url)
        if foreground {
            leaving()
            activeID = tab.id
            editing = false
            typed = ""
        } else {
            // Opened behind: laid out now, as it would be on screen, so the
            // page — and an extension working in it — has something to work on.
            Backstage.park(tab.web)
        }
        return tab
    }

    /// A link you opened behind the page you are on — ⌘-click, the middle
    /// button. Nothing in front of you changes, so a line at the bottom says
    /// the click did something. Tabs an extension or another app opens
    /// behind say nothing: you didn't just ask for them.
    func openBehind(_ url: URL, from source: Tab?) {
        open(url, foreground: false, from: source)
        announce("Opened in a background tab")
    }

    /// A tab for a page opened out of `source`, not yet anywhere.
    private func tab(going url: URL, from source: Tab?) -> Tab {
        let page = Browser.extensionConfiguration(for: url)
        // Out of a private tab of Claude's, a store of its own: what Claude
        // signed in to there isn't yours, and what you sign in to here —
        // your password manager included — isn't Claude's.
        let tab = if let source, source.shy, page == nil {
            Tab(shy: true, configuration: Web.configuration(shy: true, store: source.bench ? nil : source.store))
        } else {
            Tab(configuration: page)
        }
        prepare(tab)
        return tab
    }

    // MARK: - glance

    /// A link clicked with the glance key: over the page, in a card, and in
    /// no row. A second one takes the first one's place.
    func glance(_ url: URL, from source: Tab) {
        closeGlance()
        let tab = tab(going: Browser.page(url), from: source)
        tab.parent = source.id
        tab.go(to: url)
        glance = Glance(tab: tab, from: source.id)
    }

    /// esc, ⌘W, a click beside the card, or its cross. The page is let go
    /// once the card has faded, not while it is still being seen.
    func closeGlance() {
        guard let glance else { return }
        self.glance = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { glance.tab.close() }
    }

    /// The arrow beside the card: the glance kept, as a tab straight under
    /// the one it was taken from, and gone to. In two steps: the card's
    /// stage goes first, and only then is the page handed to the window's.
    /// Handed over in one update, both stages are told to show it, and the
    /// card's — asked last, on its way out — took it out of the window.
    func expandGlance() {
        guard let glance else { return }
        var still = Transaction()
        still.disablesAnimations = true
        withTransaction(still) { self.glance = nil }
        DispatchQueue.main.async { [self] in
            guard tabs.contains(where: { $0.id == glance.from }) else {
                glance.tab.close()
                return
            }
            withTransaction(still) {
                leaving()
                if prefs.newTabSpot != .under { glance.tab.parent = nil }
                tabs.insert(glance.tab, at: newTabSlot(from: glance.from))
                activeID = glance.tab.id
                editing = false
                typed = ""
            }
            rememberSession()
        }
    }

    /// An extension's page sending its own tab to a website — 1Password's
    /// "Sign in" does, when its Mac app isn't connected. The page's view was
    /// built from the extension's configuration, which WebKit keeps to that
    /// extension's own pages, so the load went nowhere and the button did
    /// nothing. The tab is swapped where it stands for an ordinary one on
    /// the site: to the eye, the page went there. The other way round too:
    /// an extension sending a website's tab to one of its own pages.
    func replace(_ tab: Tab, going url: URL) {
        guard let index = tabs.firstIndex(where: { $0.id == tab.id }) else { return }
        // A private tab stays private, and keeps its own sign-ins when it
        // had them; an extension's page it showed was in that extension's
        // store, so going back to the web takes a new private one. Claude's
        // stays without extensions (see benchOpen).
        let page = Browser.extensionConfiguration(for: url)
        let fresh = if tab.shy {
            Tab(shy: true, bench: tab.bench, configuration: page
                ?? Web.configuration(shy: true, store: tab.store.isPersistent ? nil : tab.store, extensions: !tab.bench))
        } else {
            Tab(bench: tab.bench, configuration: page)
        }
        prepare(fresh)
        // The same tab, to the eye: pinned where it was pinned, and named
        // what it was named — a new one loose in the pinned block would also
        // throw every count of the blocks out.
        fresh.pin = tab.pin
        fresh.kept = tab.kept
        fresh.group = tab.group
        fresh.name = tab.name
        let wasActive = activeID == tab.id
        tabs[index] = fresh
        fresh.go(to: url)
        if wasActive { activeID = fresh.id }
        tab.close()
        rememberSession()
    }

    /// An address from before extensions moved to chrome-extension://, as
    /// it is now; any other, as it is.
    static func page(_ url: URL) -> URL {
        if #available(macOS 15.4, *) { return Extensions.unpopped(Extensions.current(url)) }
        return url
    }

    /// The extension an address belongs to, or nil for the web.
    static func extensionHost(of url: URL) -> String? {
        guard #available(macOS 15.4, *) else { return nil }
        let url = Extensions.current(url)
        return url.scheme == Extensions.scheme ? url.host : nil
    }

    /// The configuration for an extension's page, or nil for anything else.
    static func extensionConfiguration(for url: URL) -> WKWebViewConfiguration? {
        guard #available(macOS 15.4, *) else { return nil }
        let url = Extensions.current(url)
        guard url.scheme == Extensions.scheme else { return nil }
        return Extensions.shared.controller.extensionContext(for: url)?.webViewConfiguration
    }

    /// A page for the bench or Claude: behind whatever you are looking at,
    /// placed where Settings puts new tabs, and marked as not yours.
    @discardableResult
    func benchOpen(_ url: URL, userAgent: String? = nil, privately: Bool = false) -> Tab {
        let url = Browser.page(url)
        // At "Its own tabs", in Claude's own store, signed in to nothing of
        // yours, and without extensions — a password manager's would fill in
        // your passwords for it (see Agent.ownStore).
        let own = prefs.claude == .own ? Web.configuration(store: Agent.ownStore, extensions: false) : nil
        // Private, at any level: a store of its own that starts empty and
        // goes with the tab — signed in to nothing, yours or Claude's — and no
        // extensions, as a visitor who has never been to the site sees it.
        // Without it, the only way to see a site signed out was to sign you
        // out of it, everywhere, or to load it with its scripts off.
        let fresh = privately ? Web.configuration(shy: true, extensions: false) : nil
        let tab = Tab(shy: privately, bench: true, configuration: fresh ?? own ?? Browser.extensionConfiguration(for: url))
        prepare(tab)
        if let userAgent { tab.web.customUserAgent = userAgent }
        tabs.insert(tab, at: newTabSlot())
        tab.go(to: url)
        return tab
    }

    /// A link from another app. A blank tab with nothing typed in it takes
    /// the page rather than staying behind as an empty one; otherwise the
    /// page gets a tab of its own, in front.
    func arrive(_ url: URL) {
        if let active, active.isBlank, typed.isEmpty, !active.floating {
            active.go(to: url)
            editing = false
        } else {
            open(url, foreground: true)
        }
    }

    /// A bookmark, opened as a normal tab: an empty ordinary tab takes the page
    /// rather than staying behind as a blank one; otherwise the bookmark gets a
    /// new normal tab of its own, leaving Essentials, pinned tabs, and loaded
    /// pages untouched. Holding ⌘ opens it in a background tab (or foreground
    /// with ⌘⇧, following the ⌘-click setting).
    func visit(_ url: URL) {
        let mods = NSApp.currentEvent?.modifierFlags ?? []
        if mods.contains(.command) {
            let foreground = mods.contains(.shift) != prefs.commandClickFront
            if foreground {
                open(url, foreground: true, from: active)
            } else {
                openBehind(url, from: active)
            }
            return
        }
        if let active, active.place == .loose, active.group == nil, active.isBlank, !active.bench, !active.floating {
            let page = Browser.page(url)
            if Browser.extensionConfiguration(for: page) != nil {
                replaceBlank(active, with: page)
            } else {
                active.go(to: page)
            }
            editing = false
            typed = ""
        } else {
            open(url, foreground: true, from: active)
        }
    }

    /// A bookmark picked from the button's list or the full one. Either
    /// goes as the page starts: the list off the button used to stay open
    /// over the page it had just sent you to.
    func pickBookmark(_ url: URL) {
        bookmarking = false
        bookmarksOpen = false
        dismissBookmarkNotice()
        visit(url)
    }

    /// ⌘⇧N. A tab that keeps nothing — its own cookies, its own sign-ins, no
    /// history, and no place in tomorrow's session.
    func newShyTab() {
        // Never two empty private tabs, as ⌘T never makes two empty ones:
        // one already open comes to the end of the row and is the one opened.
        if let blank = tabs.last(where: { $0.isBlank && $0.shy && !$0.bench }) {
            bring(blank, to: newTabSlot())
            if activeID != blank.id { leaving() }
            activeID = blank.id
            summoning = false
            typed = ""
            editing = false
            focusRequest += 1
            return
        }
        let tab = Tab(shy: true)
        adopt(tab, at: newTabSlot())
        leaving()
        activeID = tab.id
        summoning = false
        typed = ""
        editing = false
        focusRequest += 1
        announce("A tab that keeps nothing")
    }

    /// ⌘D. The same page, beside itself.
    func duplicate() {
        guard let url = active?.address else { return }
        open(url, foreground: true, from: active)
    }

    // MARK: - transfer

    /// Tabs › Transfer Tabs › Bring Tabs from. What the other browser has
    /// open, asleep at the end of the row as the last session comes back:
    /// its pinned tabs among the pinned ones here, and a page already open
    /// here not opened twice. The first one brought is the one you land on.
    func bringTabs(from source: Chromium.Source) {
        var seen = Set(tabs.compactMap { $0.address?.absoluteString })
        let found = Chromium.openTabs(in: source).filter { seen.insert($0.url.absoluteString).inserted }
        guard !found.isEmpty else {
            announce("No open tabs in \(source.name) to bring")
            return
        }
        var first: Tab?
        var unpinnedOffset = 0
        for page in found {
            let tab = Tab()
            prepare(tab)
            tab.restore(url: page.url, title: page.title)
            tab.kept = page.pinned
            if page.pinned {
                tabs.insert(tab, at: block(.kept).upperBound)
            } else {
                let base = newTabSlot()
                let at = (prefs.newTabSpot == .top || prefs.newTabSpot == .under)
                    ? min(base + unpinnedOffset, freeRange.upperBound)
                    : base
                tabs.insert(tab, at: at)
                unpinnedOffset += 1
            }
            first = first ?? tab
        }
        if let first {
            leaving()
            activeID = first.id
            editing = false
            typed = ""
            first.wake()
        }
        rememberSession()
        announce(found.count == 1 ? "1 tab from \(source.name)" : "\(found.count) tabs from \(source.name)")

        let urls = found.map(\.url)
        DispatchQueue.global(qos: .utility).async {
            let icons = Chromium.icons(in: source, for: urls)
            Task { @MainActor in
                for (host, data) in icons { await Favicons.shared.adopt(data, for: host) }
                self.objectWillChange.send()
            }
        }
    }

    /// Tabs › Transfer Tabs › Send … to. The pages, opened in the other
    /// browser as new tabs; they stay open here too. A private tab is never
    /// sent: over there it would be kept in the history it was kept out of.
    func sendTabs(to app: URL, named name: String, all: Bool) {
        let going = (all ? tabs : active.map { [$0] } ?? []).filter { !$0.shy }
        let urls = going.compactMap(\.address).filter { $0.scheme == "http" || $0.scheme == "https" }
        guard !urls.isEmpty else {
            announce("Nothing here to send to \(name)")
            return
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.open(urls, withApplicationAt: app, configuration: configuration) { _, error in
            guard error != nil else { return }
            Task { @MainActor in self.announce("\(name) didn't take the tabs") }
        }
        announce(urls.count == 1 ? "Sent to \(name)" : "\(urls.count) tabs sent to \(name)")
    }

    /// ⌘⇧V, when nothing is being typed. What is in the clipboard, if it is a
    /// place — or a search — in the tab you're on.
    func pasteAndGo() {
        guard let text = NSPasteboard.general.string(forType: .string),
              let url = destination(for: text.trimmingCharacters(in: .whitespacesAndNewlines))
        else {
            refusals += 1
            return
        }
        go(to: url)
        editing = false
        typed = ""
    }

    /// ⌥⌘S. What the tab is showing, downloaded: a PDF open in it, a
    /// picture, the page itself. Fetched again through the tab, with its
    /// sign-ins, and kept like any download.
    func downloadPage() {
        guard let tab = active, !tab.isBlank, let url = tab.built?.url ?? tab.address,
              ["http", "https", "file", "blob", "data"].contains(url.scheme?.lowercased() ?? "")
        else { return }
        tab.web.startDownload(using: URLRequest(url: url)) { [weak self] download in
            MainActor.assumeIsolated { self?.keep(download) }
        }
    }

    /// Build the row before publishing it. An address restored here is not
    /// a navigation: attach the site's change listener only once it's set.
    private func restoredTabs(_ entries: [Session.Entry], space: UUID? = nil) -> [Tab] {
        entries.compactMap { entry in
            guard let url = URL(string: entry.url) else { return nil }
            let tab = Tab(configuration: Web.configuration(space: space))
            tab.restore(url: url, title: entry.title, name: entry.name)
            tab.pin = entry.pin
            tab.kept = entry.pin == nil && entry.kept == true
            tab.group = entry.pin == nil && entry.kept != true ? entry.group : nil
            prepare(tab)
            return tab
        }
    }

    /// A space's row as its session left it, made without touching the one
    /// on screen: tabs with an address and no page yet, which cost next to
    /// nothing until one is looked at (see Spaces.swift).
    func loadRow(_ space: UUID) -> Parked {
        let (saved, left) = lastRow(of: space)
        let row = restoredTabs(saved.tabs, space: space)
        let groups = settle(saved.groups, on: row)
        guard prefs.restoresTabs || row.isEmpty else {
            // A fresh start here too: a new tab after what was pinned.
            let fresh = Tab(configuration: Web.configuration(space: space))
            prepare(fresh)
            return Parked(tabs: Browser.ordered(row + [fresh], groups: groups, freeFirst: freeFirst), active: fresh.id, left: left, groups: groups)
        }
        let active = row.indices.contains(saved.active) ? row[saved.active].id : row.first?.id
        return Parked(tabs: Browser.ordered(row, groups: groups, freeFirst: freeFirst), active: active, groups: groups)
    }

    /// Another space's row put on screen in place of this one (see
    /// Spaces.swift) — empty, for one that restores its own.
    func showRow(_ row: [Tab], active: Tab.ID?, groups: [TabGroup] = []) {
        closedGroups = []
        editingGroup = nil
        self.groups = groups
        tabs = row
        activeID = active ?? row.first?.id
    }

    /// Where a new tab goes, by Settings (see `newTabSlot(from:)`).
    func placeForNew() -> Int {
        newTabSlot()
    }

    /// A tab made outside the row — a peek being kept — put in it at `index`.
    func insert(_ tab: Tab, at index: Int) {
        let range = groups.isEmpty ? 0...tabs.count : freeRange.lowerBound...freeRange.upperBound
        tabs.insert(tab, at: min(max(range.lowerBound, index), range.upperBound))
        rememberSession()
    }

    private func adopt(_ tab: Tab, at index: Int? = nil) {
        prepare(tab)
        tabs.insert(tab, at: index.map { min(max(0, $0), tabs.count) } ?? newTabSlot())
        if activeID == nil { activeID = tab.id }
    }

    /// Where every new tab goes, by Settings: directly below the pinned ones
    /// (above any tab groups), at the bottom of the row, or just under or over
    /// `source` (the active tab when none is given). Never among the pins or
    /// groups — from a pinned or grouped tab, under and over both land at the
    /// head of the ungrouped tabs.
    func newTabSlot(from source: Tab.ID? = nil) -> Int {
        let range = freeRange
        let origin = source ?? activeID
        switch prefs.newTabSpot {
        case .top:
            return range.lowerBound
        case .bottom:
            return range.upperBound
        case .under:
            guard let origin, let here = tabs.firstIndex(where: { $0.id == origin }) else { return range.upperBound }
            var at = max(here + 1, range.lowerBound)
            while at < range.upperBound, tabs[at].parent == origin { at += 1 }
            return min(at, range.upperBound)
        case .over:
            guard let origin, let here = tabs.firstIndex(where: { $0.id == origin }) else { return range.upperBound }
            return min(max(here, range.lowerBound), range.upperBound)
        }
    }

    /// An empty tab already open, moved to where a new one would have gone.
    /// `slot` counts the row with the tab still in it.
    private func bring(_ tab: Tab, to slot: Int) {
        guard let from = tabs.firstIndex(where: { $0.id == tab.id }) else { return }
        let to = min(slot > from ? slot - 1 : slot, tabs.count - 1)
        if to != from { move(tab, to: to) }
    }

    /// Stepping away from a tab. A video you were watching does not stop
    /// existing because you went to look something up.
    private func leaving() {
        guard prefs.floatsOnLeave else { return }
        lift(active, quietly: true)
    }

    /// Another app in front: the video comes along, as in Arc (Settings ›
    /// General). Only one lifted this way goes home on its own when Search
    /// comes back.
    private var liftedAway = false

    /// The window last in front. Asked once the app has gone to the back,
    /// macOS no longer says which window was main.
    static weak var front: Browser?

    func appLeft() {
        guard prefs.floatsAway, Browser.front == nil || Browser.front === self else { return }
        liftedAway = !floater.showing
        lift(active, quietly: true)
    }

    /// Back, and still on the tab it came from: into the tab again.
    func appBack() {
        defer { liftedAway = false }
        if liftedAway, let id = floating, id == activeID { land() }
    }

    /// ⌘⇧P, for lifting one out by hand.
    func toggleFloat() {
        if floater.showing {
            land()
            return
        }
        lift(active, quietly: false)
    }

    /// Everything but the video goes out of the way, and the page it lives in
    /// moves house — into a small window that stays above everything.
    private func lift(_ tab: Tab?, quietly: Bool) {
        // A tab just put down with ⌘W has no page to lift a video out of, and
        // asking it would only build an empty view to ask.
        guard let tab, !tab.isBlank, !tab.asleep, !floater.showing else { return }
        // On its own, only from a site whose video is the point of the site.
        // A hero background on a studio's home page is a video too, and it
        // followed people around the desktop. ⌘⇧P still lifts from anywhere.
        if quietly, !Players.knows(tab.address) { return }
        tab.web.evaluateInSearch(Isolate.on) { [weak self] answer in
            MainActor.assumeIsolated {
                guard let self else { return }
                guard (answer as? String) == "floating" else {
                    if !quietly { self.announce("Nothing is playing here") }
                    return
                }
                self.floating = tab.id
                tab.floating = true
                self.floater.lift(tab.web)
            }
        }
    }

    /// Back into its tab. The stage takes the page again on its next layout,
    /// which is what the self-healing there is for.
    func land() {
        // The window closes whatever else is true. Tying that to the bookkeeping
        // is how a little window outlives the thing that opened it.
        if floater.showing { floater.drop() }
        guard let id = floating, let tab = tabs.first(where: { $0.id == id }) else { return }
        floating = nil
        tab.floating = false
        tab.web.evaluateInSearch(Isolate.off)
    }

    func prepare(_ tab: Tab) {
        tab.delegate = self
        // Group availability must track pages outside the lazy sidebar too.
        tab.onSiteChange = { [weak self] tab in
            guard let self, tab.place == .loose, tab.group == nil, !tab.shy, !tab.bench else { return }
            // A hidden sidebar can come back after a background navigation.
            groupAvailable = nil
            if prefs.sidebar && prefs.tabGroups { objectWillChange.send() }
        }
        tab.onWholeWindow = { [weak self] tab, on in self?.wholeWindow(tab, on) }
        // The window hears the browser, not each tab: a page giving the screen
        // back — f on YouTube, esc — said nothing it heard, and the column and
        // the strip stayed away, a folded column deaf to its edge, until
        // something else happened to be said. Going in showed only because
        // "Full screen — esc to leave" was.
        tab.onImmersed = { [weak self] tab in
            guard let self, tab.id == activeID else { return }
            objectWillChange.send()
        }
        tab.onLink = { [weak self] tab, address in
            guard let self, prefs.showsLinks, tab.id == activeID else { return }
            linkStatus.show(address, over: tab.built)
        }
        tab.onPick = { [weak self] tab, selector, label, note in
            guard let self, let host = curtain.host(of: tab.address) else { return }
            curtain.hide(selector, label: label, note: note, on: host)
            let css = curtain.css(on: host)
            tab.arm(hiding: css)
            tab.applyVeils(css)
            announce("Hidden — ⌘Z puts it back")
        }
        tab.onPickEnd = { [weak self] _ in self?.veiling = false }
        tab.onImageMenu = { [weak self] tab, url in self?.showImageMenu(for: tab, at: url) }
        tab.searchName = { [weak self] in self.map { $0.prefs.engine.name(custom: $0.prefs.customEngine) } }
        tab.onSearch = { [weak self] tab, text in
            guard let self, let url = self.searchURL(for: text) else { return }
            // From a private tab, the search is private too (see open(_:foreground:atEnd:from:)).
            self.open(url, foreground: true, from: tab)
        }
        tab.onStoreAdd = { [weak self] tab in self?.addFromStore(tab) }
        // The middle button on a link opens it beside the tab you are on, as
        // it does in every other browser (see MiddleRelay).
        // From a private tab, the new one is private too, as for ⌘-click.
        tab.onMiddleClick = { [weak self] tab, url in self?.openBehind(url, from: tab) }
        // Three fingers on a link: a small window of its own, in front (see
        // Little.swift). From a private tab, the window's tab is private too.
        tab.onThreeFingerClick = { [weak self] tab, url in
            guard let self else { return }
            LittleWindow.show(url, for: self, shy: tab.shy, front: !LittleWindow.offscreen)
        }
        tab.onCross = { [weak self] tab, url in self?.replace(tab, going: url) }
        // A page reached without a load is kept like one reached with it, or
        // the video you went on to from another is nowhere in the history.
        // Only when it is another page: a #section of the same one isn't.
        // The title may still be the last page's; it is put right as the
        // page sets its own (see retitle).
        tab.onMovedInPlace = { [weak self] tab, from, to in
            guard let self, History.key(for: from) != History.key(for: to) else { return }
            Translator.shared.movedInPlace(tab, browser: self)
            guard !tab.shy, !tab.bench else { return }
            history.record(to, title: tab.title)
        }

        // The caret in a sign-in box: the accounts kept for this site hang
        // from the box, and go when the caret does. Nothing is filled on
        // its own — the way Safari does it, and what a person expects.
        tab.onField = { [weak self] tab, spot in
            guard let self else { return }
            guard let spot else {
                if pickedInto == tab.id { pickedInto = nil }
                guard suggesting?.tab == tab.id else { return }
                lowering?.cancel()
                let work = DispatchWorkItem { [weak self] in
                    guard let self, suggesting?.tab == tab.id else { return }
                    suggesting = nil
                }
                lowering = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: work)
                return
            }
            lowering?.cancel()
            guard tab.id == activeID, pickedInto != tab.id,
                  let host = curtain.host(of: tab.address)
            else { return }
            // A box for a new password: a strong one to use, and nothing
            // kept — an account kept for the site is no use in a sign-up.
            // Only where it will be offered to be kept once the sign-up has
            // gone through: a random password nobody is asked to keep is an
            // account nobody can sign in to again.
            if tab.freshField, prefs.suggestsPasswords, keepsPasswords(on: host, in: tab) {
                suggesting = Suggesting(tab: tab.id, spot: spot, logins: [], host: host, clear: tab.address?.scheme?.lowercased() == "http", strong: AutoFill.strongPassword())
                return
            }
            guard prefs.fillsPasswords else { return }
            // A page that came over plain http can have been written by
            // anyone on the way here — a café's network, a hotel's. It is
            // offered only what was kept from plain http too, never an
            // account kept from the https site of the same name.
            let inTheClear = tab.address?.scheme?.lowercased() == "http"
            let known = Array(Vault.logins(matching: host).filter { !inTheClear || $0.clear }.prefix(5))
            suggesting = known.isEmpty ? nil : Suggesting(tab: tab.id, spot: spot, logins: known, host: host, clear: inTheClear)
        }

        tab.onAutoFill = { [weak self] tab, category, spot in
            self?.autoFillFocused(tab, category: category, spot: spot)
        }

        tab.onCredentials = { [weak self] tab, host, user, password, clear in
            guard let self, !password.isEmpty, keepsPasswords(on: host, in: tab) else { return }
            // Only the account just signed in with is read, not the site's
            // every one — and not at all if its prompt was denied already.
            let same = Vault.logins(for: host).first { $0.user == user }
            if var same {
                guard let kept = Vault.password(of: same, asked: false) else { return }
                // Nothing to ask about one that is already known.
                if kept == password {
                    // Where it was last used is where it is offered from now on.
                    same.clear = clear
                    Vault.touch(same)
                    return
                }
            }
            let offer = Offer(
                login: Login(host: host, user: user, password: password, used: nil, clear: clear),
                changed: same != nil
            )
            guard offering != offer else { return }
            offering = offer
        }
        tab.onPickTrouble = { [weak self] _, reason in
            self?.announce("Couldn't hide that — \(reason)")
        }
        tab.onSwipeClose = { [weak self] tab in self?.close(tab, asking: true) }

        // The line at the bottom doubles as the zoom read-out: it keeps being
        // rewritten while you pinch and fades a moment after you stop. Put
        // somewhere else in Settings › Customization, it is a line of its own
        // there, and whatever else was being said at the bottom stays said.
        tab.onZoom = { [weak self] _, value in
            guard let self else { return }
            let percent = Int((value * 100).rounded())
            guard percent != zoomShown else { return }
            zoomShown = percent
            if prefs.zoomSpot == .bottom {
                announce("\(percent)%")
            } else {
                showZoom("\(percent)%")
            }
        }

        // A page's title lands a beat after the page itself, and a history
        // entry that only ever holds an address is half a memory.
        // Anywhere a tab lands is worth remembering for next launch.
        tab.$address
            .dropFirst()
            .sink { [weak self] _ in self?.rememberSession() }
            .store(in: &bag)

        tab.$title
            .dropFirst()
            .sink { [weak self, weak tab] title in
                guard let tab, !tab.shy, let url = tab.address else { return }
                self?.history.retitle(url, title)
            }
            .store(in: &bag)
    }

    /// Put the cursor back in the field, from wherever asked.
    func askFocus() { focusRequest += 1 }

    // MARK: - guessing

    /// ⌘K again, with ⌘ still down: one step further down the list.
    func stepSummon() {
        cycling = true
        walk(1)
    }

    /// ⌘ let go of: take whatever the walk landed on.
    func landSummon() {
        guard cycling else { return }
        cycling = false
        guard picked != nil else { return }
        submit()
    }

    /// ⌘K. Only what is open, nothing else.
    func summon() {
        reviewing = false
        cancelTabEdit()
        summoning = true
        opening = false
        typed = ""
        editing = true
        focusRequest += 1
    }

    private func guess() {
        guard !summoning else {
            offers = openPages(matching: typed)
            ending = nil
            // The most recent page is already chosen, so ⌘K then Return is the
            // whole gesture.
            picked = offers.isEmpty ? nil : 0
            return
        }

        // With new tabs opened over the page, the field is also where you
        // go back to a tab, as in Zen: empty, it lists what is open; typed
        // into, the open pages that match come first. Off, it stays the
        // quieter field it was, and ⌘K is where the open pages are.
        let tabbing = prefs.newTabOver

        guard !typed.trimmingCharacters(in: .whitespaces).isEmpty else {
            // Only while the field is up: a list worked out for a field
            // that has just gone would be waiting, stale, for the next one.
            offers = tabbing && fieldShowing ? Array(openPages(matching: "").prefix(5)) : []
            ending = nil
            picked = nil
            return
        }

        // Three places and, if it can't be a place, a search. No open pages
        // unless asked for: ⌘K exists for those, and mixing them in here made
        // the list long enough that reading it cost more than typing the
        // address would have. Asked for, as in Zen, the list is where pages
        // are found again, and holds five: the open ones first.
        let open = tabbing ? Array(openPages(matching: typed).prefix(2)) : []
        let places = history.suggestions(
            for: typed,
            limit: tabbing ? 5 - open.count : 3,
            bookmarks: bookmarks.suggestionPlaces
        )
        var list = open + places.filter { place in !open.contains { $0.url == place.url } }
        // Last in the list, and only when what was typed cannot be a place.
        if !typed.isEmpty,
           Address.url(from: typed) == nil,
           let asked = searchURL(for: typed) {
            list.append(
                Suggestion(key: typed, title: prefs.engine.name(custom: prefs.customEngine), url: asked, kind: .search)
            )
        }
        offers = list
        ending = history.completion(for: typed, among: offers.filter { $0.kind != .open })
        // Where Return would go, connected to ahead of it: a place already
        // been to, or the search engine. Only the host is reached — nothing
        // typed leaves the Mac before Return.
        let lower = typed.lowercased()
        let completed = ending == nil ? nil : offers.first { $0.kind != .open && $0.kind != .search && $0.key.hasPrefix(lower) }
        if let bound = completed ?? offers.last(where: { $0.kind == .search }) {
            Preconnect.to(bound.url, through: active?.built)
        }
        // A row that was picked stops being the right row the moment the
        // question changes.
        picked = nil
    }

    /// What is open, most recently looked at first, filtered by what has been
    /// typed. On an empty field this is the whole point of the summon: it is
    /// the tab strip, except you read it only when you ask for it.
    private func openPages(matching typed: String) -> [Suggestion] {
        let words = Words(typed)
        return tabs
            .filter { $0.id != activeID && !$0.isBlank }
            .filter { tab in
                guard !words.isEmpty else { return true }
                let address = tab.address.map { Address.pretty($0) } ?? ""
                return !words.isLetters && words.fit(in: Words.fold(tab.label + " " + address)) != nil
            }
            .sorted { $0.touched > $1.touched }
            .prefix(words.isEmpty ? 6 : 3)
            .compactMap { tab in
                guard let url = tab.address else { return nil }
                return Suggestion(
                    key: tab.label,
                    title: Address.pretty(url),
                    url: url,
                    kind: .open,
                    tab: tab.id
                )
            }
    }

    /// A row clicked in the list, taken directly rather than through the
    /// keyboard's selection. The pointer and the arrow keys are answering the
    /// same question but must not share an answer: a list that appears under a
    /// resting cursor would otherwise rewrite the field before you had moved.
    func take(_ offer: Suggestion) {
        summoning = false
        if let id = offer.tab, let tab = tabs.first(where: { $0.id == id }) {
            select(tab)
        } else {
            go(to: offer.url)
        }
        editing = false
        typed = ""
        picked = nil
    }

    /// A backspace means the ending was not wanted. Recomputing it on the very
    /// next keystroke is right; putting it back on this one is what makes a
    /// field impossible to shorten.
    func stopCompleting() { ending = nil }

    /// Tab, or the right arrow at the end of the line: take what is offered.
    func acceptEnding() {
        guard let ending, !ending.isEmpty else { return }
        typed += ending
    }

    /// The arrow keys walk the list, and walking off the top lets go of it.
    func walk(_ step: Int) {
        guard !offers.isEmpty else { return }
        switch picked {
        case nil:
            picked = step > 0 ? 0 : offers.count - 1
        case let here?:
            let next = here + step
            picked = (next < 0 || next >= offers.count) ? nil : next
        }
    }

    // MARK: - the address field

    /// ⌘L. The current address comes up selected, so typing over it replaces it
    /// and Escape puts it back.
    func edit() {
        summoning = false
        opening = false
        typed = active?.address?.absoluteString ?? ""
        editing = true
        focusRequest += 1
    }

    func dismiss() {
        summoning = false
        cycling = false
        // A blank tab has nothing behind the field to go back to.
        guard active?.isBlank == false else { return }
        editing = false
        typed = ""
    }

    /// Return. A row picked from the list wins; otherwise what the field was
    /// finishing for you wins; otherwise what you actually typed. If none of
    /// those is a place, nothing happens and the field says so.
    func submit() {
        // A page already open is switched to, not opened again.
        if let picked, offers.indices.contains(picked),
           let id = offers[picked].tab,
           let tab = tabs.first(where: { $0.id == id }) {
            summoning = false
            select(tab)
            editing = false
            typed = ""
            return
        }

        // The switcher proposes nothing but pages you have open. It still has
        // to accept an address typed into it, though — the two fields look
        // alike, and a Return that quietly does nothing is the worst answer
        // either of them could give.
        if summoning {
            summoning = false
            guard !typed.trimmingCharacters(in: .whitespaces).isEmpty else {
                editing = false
                return
            }
        }

        let target: URL?
        if let picked, offers.indices.contains(picked) {
            target = offers[picked].url
        } else if ending != nil {
            target = Address.url(from: completed)
        } else {
            target = destination(for: typed)
        }

        guard let url = target else {
            refusals += 1
            return
        }
        go(to: url)
        editing = false
        typed = ""
    }

    /// Where the field sends you: the tab it stands over, or a new one if it
    /// was raised for a new tab.
    private func go(to url: URL) {
        if opening, let here = active {
            open(url, foreground: true, at: newTabSlot(), from: here)
            rememberSession()
        } else {
            (active ?? tabs.first)?.go(to: url)
        }
    }

    // MARK: - the page

    func zoom(by factor: CGFloat) { active?.magnify(by: factor) }
    func resetZoom() { active?.resetZoom() }

    /// The article, and nothing that was arranged around it.
    func toggleReader() {
        guard let tab = active else { return }
        tab.toggleReader { [weak self] worked in
            guard !worked else { return }
            self?.announce("Nothing to read on this page")
        }
    }

    func reload() { active?.reload() }
    func hardReload() { active?.hardReload() }
    func reloadEmptied() { active?.reloadEmptied() }
    func back() { active?.back() }
    func forward() { active?.forward() }
}

// MARK: - WebKit

extension Browser: WKNavigationDelegate, WKUIDelegate {
    /// Links the window has no business showing — mail, calls, an app's own
    /// scheme — are handed to whoever does own them.
    func webView(
        _ webView: WKWebView,
        decidePolicyFor action: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        // A load of our own, made only to be refused (see `stayed`).
        if refusing.contains(webView), action.navigationType == .other, action.targetFrame?.isMainFrame ?? true {
            refusing.remove(webView)
            decisionHandler(.cancel)
            return
        }
        // A page from this Mac may need putting right on the way in, and a
        // form sent to one has to go with it (see LocalUpgrade.swift).
        LocalUpgrade.shared.asking(action, in: webView)
        // "Download Image", "Download Linked File" from the page's own
        // context menu, and a link with the `download` attribute all arrive
        // as an ordinary-looking action with this one flag set. Answered
        // with `.allow`, as anything else here was, WebKit tries to load it
        // as if it were the next page — nowhere for that to go, so nothing
        // happens and nothing says why. `.download` is what turns it into
        // the `WKDownload` that `didBecome download:` below already knows
        // what to do with.
        // The glance key held: over the page, rather than in a tab. Before
        // the download check, in case WebKit takes ⌥-click for Safari's
        // "download this link". Not from a glance itself — a link in one is
        // followed there.
        if prefs.glances, action.navigationType == .linkActivated, action.buttonNumber != 2,
           let url = action.request.url, ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
           action.modifierFlags.intersection([.command, .option, .shift, .control]) == prefs.glanceTrigger.flags,
           let source = tabs.first(where: { $0.built === webView }) {
            glance(url, from: source)
            decisionHandler(.cancel)
            return
        }

        guard !action.shouldPerformDownload else {
            decisionHandler(.download)
            return
        }
        guard let url = action.request.url, let scheme = url.scheme?.lowercased() else {
            decisionHandler(.allow)
            return
        }

        // An extension's OAuth sign-in coming back: the address is the
        // answer, handed to the extension, and never loaded.
        if ExtensionAuth.intercept(url, browser: self, from: webView) {
            decisionHandler(.cancel)
            return
        }

        // An extension's page sending its own tab to a website (see
        // replace(_:going:)).
        if #available(macOS 15.4, *), ["http", "https"].contains(scheme),
           action.targetFrame?.isMainFrame ?? true,
           webView.url?.scheme == Extensions.scheme,
           let tab = tab(for: webView) {
            decisionHandler(.cancel)
            DispatchQueue.main.async { [weak self] in self?.replace(tab, going: url) }
            return
        }

        // ⌘-click opens beside this tab and leaves you where you are; ⌘⇧-click
        // takes you with it. Settings can turn that round — and ⇧⌘, the
        // glance's keys out of the box, is the glance's when glancing is on
        // (see above).
        //
        // The middle button is not judged here. WebKit hands the browser a
        // navigation action for a ⌘-click and none at all for a middle one,
        // and where it does report a button it answers with a mask — 1 left,
        // 2 right, 4 middle — so a check for 2 here would have meant the right
        // button, not the middle (see MiddleRelay, which is where the middle
        // button is answered).
        //
        // Should a WebKit ever hand one over for the middle button after all,
        // it is cancelled: MiddleRelay has already opened the link in a tab of
        // its own, and letting this one through would take the page there too.
        if action.navigationType == .linkActivated, action.buttonNumber == 4 {
            decisionHandler(.cancel)
            return
        }
        // Shift-click, when Settings says so: a peek at the link, over this
        // page (see Peek.swift). Only from a tab in the row — within a peek,
        // a link just goes.
        if prefs.peeksLinks, action.navigationType == .linkActivated,
           ["http", "https"].contains(scheme),
           action.modifierFlags.intersection([.shift, .command, .option, .control]) == .shift,
           let from = tab(for: webView), peekTab == nil {
            decisionHandler(.cancel)
            DispatchQueue.main.async { [weak self] in self?.peek(url, from: from) }
            return
        }
        if action.navigationType == .linkActivated,
           ["http", "https"].contains(scheme),
           action.modifierFlags.contains(.command) {
            if action.modifierFlags.contains(.shift) != prefs.commandClickFront {
                open(url, foreground: true, from: tab(for: webView))
            } else {
                openBehind(url, from: tab(for: webView))
            }
            decisionHandler(.cancel)
            return
        }

        // The next document gets this site's stylesheet of hidden things,
        // decided here because here is the last moment before it loads.
        if action.targetFrame?.isMainFrame ?? true, let tab = tab(for: webView) {
            let host = curtain.host(of: url)
            tab.arm(hiding: curtain.css(on: host))
            // And the blocker, on or off for where it is going.
            Shield.shared.tune(webView.configuration.userContentController, for: host)
        }

        // chrome-extension: an extension's own pages — options, a side
        // panel, a tab it opened. WebKit serves them; nothing else here does.
        if ["http", "https", "file", "about", "data", "blob", "chrome-extension", "webkit-extension"].contains(scheme) {
            decisionHandler(.allow)
        } else {
            decisionHandler(.cancel)
            handOff(url, scheme: scheme, action: action, from: webView)
        }
    }

    /// An address for another app — mail, a call, a meeting. Only the page
    /// itself may ask, or a click inside one of its frames; a frame that
    /// asks on its own (an advertisement, say) is ignored. And the other app
    /// opens only once you have said so, as in Safari — except a mail or
    /// phone link you just clicked on, which is exactly what it says.
    private func handOff(_ url: URL, scheme: String, action: WKNavigationAction, from webView: WKWebView) {
        let clicked = action.navigationType == .linkActivated
        guard action.targetFrame?.isMainFrame ?? true || clicked else { return }
        guard let app = NSWorkspace.shared.urlForApplication(toOpen: url) else { return }
        if clicked, ["mailto", "tel"].contains(scheme) {
            NSWorkspace.shared.open(url)
            return
        }
        let name = FileManager.default.displayName(atPath: app.path).replacingOccurrences(of: ".app", with: "")
        let alert = NSAlert()
        alert.messageText = "Open \u{201C}\(name)\u{201D}?"
        alert.informativeText = "\(webView.url?.host() ?? "This page") wants to open \(name)."
        alert.addButton(withTitle: "Open")
        alert.addButton(withTitle: "Cancel")
        Dialogs.show(alert, over: webView) { answer in
            guard answer == .alertFirstButtonReturn else { return }
            NSWorkspace.shared.open(url)
        }
    }

    /// A link that asks for a new window gets a new tab. The configuration
    /// WebKit hands over has to be the one the new view is built with, or the
    /// opener and the opened can't talk to each other.
    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for action: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        // A window opened by the page on its own, without a click or a key,
        // only where pop-ups were let through (see Permissions.swift).
        guard mayOpen(action, from: webView) else { return nil }
        let opener = tab(for: webView)
        // From a glance, under the page the glance was taken from.
        let from = glance?.tab.built === webView ? glance?.from : opener?.id ?? activeID
        // WebKit's copy of the opener's configuration still holds the
        // opener's user content controller — its scripts and its message
        // handlers. Shared, the new tab claimed the opener's handlers as its
        // own, and closing or sleeping it took them off the opener's page:
        // right-click on a picture on X, after following a link out of it,
        // did nothing at all. Each tab gets a controller of its own.
        configuration.userContentController = WKUserContentController()
        // From a tab of Claude's that Claude works in out of sight: Claude's
        // too, beside it, out of your way and not in front (see Agent.swift).
        // The one in front of you is yours to use, though, and a window opened
        // from it comes to you as from any tab, below. Held back with Claude's,
        // a sign-in window never showed: Continue with Google on a page Claude
        // had opened did nothing anyone could see, however often it was pressed.
        if let opener, opener.bench, opener.id != activeID {
            // WebKit's configuration carries the opener's store; a private
            // one's window is private as well, as from any private tab.
            let tab = Tab(shy: opener.shy, bench: true, configuration: configuration)
            prepare(tab)
            tabs.insert(tab, at: newTabSlot(from: opener.id))
            tab.opener = opener.id
            tab.parent = prefs.newTabSpot == .under ? opener.id : nil
            Agent.popups.append((opener.id, tab.id))
            if let url = action.request.url { tab.setAddressOptimistically(url) }
            let web = tab.web
            Bench.shared.house(tab)
            return web
        }
        let tab = Tab(shy: opener?.shy ?? false, bench: opener?.bench ?? false, configuration: configuration)
        tab.popup = windowFeatures.width != nil || windowFeatures.height != nil
            || windowFeatures.toolbarsVisibility?.boolValue == false
        prepare(tab)
        tabs.insert(tab, at: newTabSlot(from: from))
        tab.opener = from
        tab.parent = prefs.newTabSpot == .under ? from : nil
        // Opened from Claude's, it is Claude's still, and Claude hears of it
        // with its next answer.
        if let opener, opener.bench { Agent.popups.append((opener.id, tab.id)) }
        // In front, unless Settings says to leave it behind. A sign-in window
        // comes forward regardless: it's waiting on you.
        if prefs.newWindowFront || tab.popup {
            activeID = tab.id
            editing = false
        } else {
            Backstage.park(tab.web)
            // Only a click opens a window here (pages can't on their own,
            // see Tab), so this one was asked for too: say where it went.
            announce("Opened in a background tab")
        }
        // Returning the view is what makes it the target. WebKit loads the
        // request into it itself when the action carries one.
        if let url = action.request.url { tab.setAddressOptimistically(url) }
        return tab.web
    }

    /// Anything the window can't show is something to keep instead.
    func webView(
        _ webView: WKWebView,
        decidePolicyFor response: WKNavigationResponse,
        decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void
    ) {
        // A redirect (3xx) has nowhere to be shown and carries no content of
        // its own, but must be followed rather than downloaded — even if its
        // headers say `application/binary` or `application/octet-stream`, as
        // youtube.com and some servers do on their redirects.
        if let http = response.response as? HTTPURLResponse, (300...399).contains(http.statusCode) {
            decisionHandler(.allow)
            return
        }
        // A server that says "attachment" means a file to keep, even one
        // WebKit could show. Gmail's download button loads the attachment
        // into a hidden frame and counts on exactly that: a PDF shown there
        // instead was the button doing nothing at all.
        if let http = response.response as? HTTPURLResponse,
           let disposition = http.value(forHTTPHeaderField: "Content-Disposition"),
           disposition.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("attachment") {
            decisionHandler(.download)
            return
        }
        // A page from this Mac asking for every file over https, which its
        // dev server doesn't speak: kept, and shown without asking that
        // (see LocalUpgrade.swift).
        if LocalUpgrade.shared.wants(response, in: webView) {
            decisionHandler(.download)
            return
        }
        decisionHandler(response.canShowMIMEType ? .allow : .download)
    }

    func webView(
        _ webView: WKWebView,
        navigationAction: WKNavigationAction,
        didBecome download: WKDownload
    ) {
        keep(download)
        dropIfOnlyForDownload(webView)
    }

    func webView(
        _ webView: WKWebView,
        navigationResponse: WKNavigationResponse,
        didBecome download: WKDownload
    ) {
        // Not a download at all: a page of this Mac's being put right.
        if LocalUpgrade.shared.take(download, response: navigationResponse.response, in: webView) { return }
        keep(download)
        dropIfOnlyForDownload(webView)
    }

    /// A tab opened only to fetch a file — a link to it with target=_blank,
    /// a window.open — has nothing to show once the file is on its way. It
    /// goes, as in Safari and Chrome, and the page it came from is back on
    /// screen. Not into the closed tabs either: there was never a page in it
    /// to reopen. The download carries on without it.
    private func dropIfOnlyForDownload(_ webView: WKWebView) {
        guard let tab = tabs.first(where: { $0.built === webView }), let opener = tab.opener,
              tab.place == .loose, !tab.bench, tabs.count > 1,
              webView.backForwardList.currentItem == nil
        else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, let index = self.tabs.firstIndex(where: { $0.id == tab.id }) else { return }
            let wasActive = self.activeID == tab.id
            tab.close()
            self.tabs.remove(at: index)
            if wasActive, !self.tabs.isEmpty {
                self.select(self.tabs.first { $0.id == opener } ?? self.tabs[min(index, self.tabs.count - 1)])
            }
            self.writeSession(now: true)
        }
    }

    /// Every download this window has going, heard from until it ends — and
    /// counted, so a tab still sending one to disk is never put to sleep
    /// (see Downloads.swift).
    func keep(_ download: WKDownload) {
        Downloads.shared.track(download, page: download.webView?.url)
    }

    /// Without this WebKit refuses every request out of hand, and a page that
    /// asks for the camera simply never gets an answer.
    func webView(
        _ webView: WKWebView,
        requestMediaCapturePermissionFor origin: WKSecurityOrigin,
        initiatedByFrame frame: WKFrameInfo,
        type: WKMediaCaptureType,
        decisionHandler: @escaping (WKPermissionDecision) -> Void
    ) {
        let host = SitePermissions.host(of: origin, page: webView)

        // A page in one of Claude's tabs never gets the camera or the
        // microphone, whatever was once allowed for its site: nobody is there
        // to be asked, and the question would wait in your window for good.
        // Claude hears it was refused with its next answer.
        if let tab = tab(for: webView), tab.bench {
            Agent.asked[tab.id, default: []].append(["kind": Browser.name(for: type), "message": "\(host) asked for the \(Browser.name(for: type))", "accepted": false])
            decisionHandler(.deny)
            return
        }

        // Remembered per site, so a call you take every week asks once; a
        // second question while one is up waits its turn (see Permissions.swift).
        ask(Permission.kinds(for: type), host: host, from: webView) { decisionHandler($0 ? .grant : .deny) }
    }

    private static func name(for type: WKMediaCaptureType) -> String {
        switch type {
        case .camera: return "camera"
        case .microphone: return "microphone"
        case .cameraAndMicrophone: return "camera and microphone"
        @unknown default: return "camera and microphone"
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        fail(webView, error)
    }

    func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: Error
    ) {
        fail(webView, error)
    }

    /// A page asking to close itself.
    ///
    /// Signing in with Google — or with anything using OAuth — happens in a
    /// window the page opens, and that window calls close() when it is done.
    /// With nobody listening for it, what is left behind is a tab holding the
    /// blank page the flow ended on: nothing to look at, and nothing for
    /// reload to fetch, because there is no longer an address to fetch.
    func webViewDidClose(_ webView: WKWebView) {
        guard let tab = tab(for: webView) else { return }
        // Not the page closing itself: a tab closed by hand, whose page was
        // asked whether it might go (see `mayGo`) and may. Closed as ⌘W
        // closes — a pinned tab put down, not unpinned as below.
        if parting.remove(tab.id) != nil {
            close(tab)
            return
        }
        // Back to whoever opened it, so you land where you started the sign-in
        // rather than wherever the row happens to put you — if it was the one
        // in front of you. One closing out of sight leaves you where you are:
        // a sign-in window of Claude's, done with behind your back, brought
        // Claude's tab over the page you were on.
        if tab.id == activeID, let opener = tab.opener, let home = tabs.first(where: { $0.id == opener }) {
            select(home)
        }
        tab.pin = nil
        tab.kept = false
        close(tab)
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        Launch.mark("firstCommit")
        guard let tab = anyTab(for: webView) else { return }
        // A new document: whatever was full screen in the window went with the old one.
        tab.fullscreenGone()
        if tab.id == activeID {
            linkStatus.dismiss()
            findLeft()
        }
        tab.failure = nil
        tab.typing = false
        Agent.clearWarm(tab.id)
        Agent.clearDiffCache(tab.id)
        tab.navigationCommitted(webView.url)
        // Whatever you last set this site to, before it draws a single frame
        // at the wrong size.
        tab.applyRememberedZoom()
        // A tab waking from sleep: the new document is in, and a moment
        // after it is on screen the picture of the old one can go.
        tab.uncover(after: 0.45)
        // Translated, it was the last page (see Translate.swift).
        Translator.shared.forget(tab.id)
    }

    /// The download button of WebKit's own PDF viewer: the file, handed
    /// over whole. Unanswered, the button did nothing at all — a PDF opened
    /// in a tab had no way to be kept (see Downloads.keep).
    ///
    /// Everything but the web view may come as nil from WebKit's side.
    @objc(_webView:saveDataToFile:suggestedFilename:mimeType:originatingURL:)
    func webView(_ webView: WKWebView, saveDataToFile data: NSData?, suggestedFilename: NSString?, mimeType: NSString?, originatingURL: NSURL?) {
        guard let data else { return }
        let source = (originatingURL as URL?) ?? webView.url
        Downloads.shared.keep(data as Data, named: (suggestedFilename as String?) ?? "", type: mimeType as String?,
                              from: source, page: tab(for: webView)?.address ?? source)
    }

    /// A content rule list stopped a load. The lists an extension's request
    /// rules are compiled into carry the extension's id, and the extension
    /// hears of it from Search (see Extensions.blocked); the ad blocker's
    /// own list is Search's and needs nobody told.
    ///
    /// WebKit may pass nil for the URL (a malformed blocked subresource or
    /// beacon) or the other arguments; non-optional Swift parameters would
    /// trap in the Objective-C bridging thunk before this body ever ran.
    @objc(_webView:contentRuleListWithIdentifier:performedAction:forURL:)
    func webView(_ webView: WKWebView, contentRuleListWithIdentifier identifier: NSString?, performedAction action: NSObject?, forURL url: NSURL?) {
        guard let identifier = identifier as String?,
              let action,
              let url = url as URL?,
              action.responds(to: NSSelectorFromString("blockedLoad")),
              action.value(forKey: "blockedLoad") as? Bool == true,
              let tab = anyTab(for: webView)
        else { return }
        if #available(macOS 15.4, *) { Extensions.shared.blocked(url, by: identifier, in: tab) }
    }

    /// The page has drawn something: a view kept out of sight until now, so
    /// as not to show the white it starts as, comes in. WebKit calls this only
    /// on a view asked to — see `PageView.holdForFirstFrame()`.
    @objc(_webView:renderingProgressDidChange:)
    func webView(_ webView: WKWebView, renderingProgressDidChange events: UInt) {
        guard events & PageView.firstFrame != 0 else { return }
        (webView as? PageView)?.showFirstFrame()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Launch.mark("firstFinish")
        // A page with nothing to lay out never has a first frame. Done is
        // done, and it is shown.
        (webView as? PageView)?.showFirstFrame()
        guard let tab = anyTab(for: webView), let url = tab.address else { return }
        tab.uncover()
        tellStore(tab)
        // A page that arrived after a password went out: did the sign-in take?
        tab.settleSignIn()
        // The icon is asked for whether or not the tab is showing one: it may
        // be turned on a moment later, and a tab that then has to wait for a
        // fetch looks broken.
        Favicons.shared.fetch(for: tab)
        // What the page is written in, and whether to offer it in yours.
        Translator.shared.read(tab, browser: self)
        // A page of this Mac's that asked for https in a <meta> tag: put to
        // sleep and woken, which is a new view with the same history.
        LocalUpgrade.shared.check(webView) { [weak tab] in
            guard let tab else { return }
            tab.sleep(picture: nil)
            tab.reload()
        }
        guard !tab.shy, !tab.bench else { return }
        history.record(url, title: tab.title)
    }

    private func fail(_ webView: WKWebView, _ error: Error) {
        anyTab(for: webView)?.uncover()
        let nsError = error as NSError
        let code = nsError.code
        // Cancelled is not a failure: it's what a redirect, a stopped load, or
        // a second Return in quick succession looks like from here.
        guard code != NSURLErrorCancelled else { return }
        // Nor is a page that turned into a download: WebKit ends that
        // navigation with "frame load interrupted" (102) while the file goes
        // on arriving. Answered as a failure, it covered the page with "The
        // page didn't load" over a download that had worked — clicked again,
        // it downloaded again.
        guard !(nsError.domain == "WebKitErrorDomain" && code == 102) else { return }
        // Nor is a video or a sound opened by its own address — a link to an
        // .mp4, an .mp3. WebKit hands the file to its player and ends the
        // navigation that fetched it with "plug-in handled load" (204), after
        // the page is already in. Answered as a failure, "The page didn't
        // load" stood over a video that was playing under it.
        guard !(nsError.domain == "WebKitErrorDomain" && code == 204) else { return }
        anyTab(for: webView)?.failure = message(for: code)
    }

    private func message(for code: Int) -> String {
        switch code {
        case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed:
            return "No site at that address."
        case NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost:
            return "No connection."
        case NSURLErrorTimedOut:
            return "The site took too long to answer."
        case NSURLErrorCannotConnectToHost:
            return "The site refused the connection."
        case NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateUntrusted:
            return "The connection isn't secure."
        default:
            return "The page didn't load."
        }
    }

    func tab(for webView: WKWebView) -> Tab? {
        if let glance, glance.tab.built === webView { return glance.tab }
        return tabs.first { $0.built === webView }
    }

    /// The tab a page belongs to, in the space on screen, another space, or a
    /// peek: a parked page that finishes loading or loses its process still
    /// reaches its tab.
    func anyTab(for webView: WKWebView) -> Tab? {
        if let found = tab(for: webView) { return found }
        if let peekTab, peekTab.built === webView { return peekTab }
        return parkedTabs.first { $0.built === webView }
    }
}
