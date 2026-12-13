import SwiftUI
import AppKit
import Darwin

// A window, a row of titles, and a field. Typing an address gets you a page;
// there is nothing else to learn and nothing else to press.

@main
struct SearchApp: App {
    @StateObject private var browser = Browser()
    /// Links from other apps, and the Dock icon.
    @NSApplicationDelegateAdaptor(Links.self) private var links
    /// The keys drawn beside the menus' commands, as Settings › Shortcuts has them.
    @ObservedObject private var shortcuts = Shortcuts.shared
    /// Translate or Show Original in the View menu, as the page on screen is.
    @ObservedObject private var translator = Translator.shared

    init() {
        // Writing to a closed pipe or socket should return EPIPE rather than
        // end the browser: individual handles set F_SETNOSIGPIPE / SO_NOSIGPIPE,
        // and ignoring SIGPIPE here covers everything else across the process.
        signal(SIGPIPE, SIG_IGN)
        Launch.mark("app")
        // Another Mac's settings, before anything here reads one (see Sync.swift).
        SettingsSync.pullAtLaunch()
    }

    var body: some Scene {
        Window("Search", id: "browser") {
            ContentView(browser: browser)
                .frame(minWidth: 640, minHeight: 420)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1180, height: 780)
        .commands {
            // One window. Tabs are the only kind of "new" there is.
            CommandGroup(replacing: .newItem) {
                Button("New Tab") { browser.newTab() }
                    .keyboardShortcut(shortcuts.menu(.newTab))
                Button("New Private Tab") { browser.newShyTab() }
                    .keyboardShortcut(shortcuts.menu(.newPrivateTab))
                Button("Reopen Closed Tab") { browser.reopen() }
                    .keyboardShortcut(shortcuts.menu(.reopenTab))
                    .disabled(browser.ghosts.isEmpty)
                Divider()
                Button("Open Address…") { browser.edit() }
                    .keyboardShortcut(shortcuts.menu(.openAddress))
                Button("Open File…") { browser.openFile() }
                    .keyboardShortcut(shortcuts.menu(.openFile))
                Divider()
                Button("Close Tab") {
                    if browser.glance != nil {
                        browser.closeGlance()
                    } else if let tab = browser.active {
                        browser.close(tab, asking: true)
                    }
                }
                    .keyboardShortcut(shortcuts.menu(.closeTab))
            }
            CommandGroup(replacing: .printItem) {
                Button("Share…") { browser.share() }
                    .disabled(browser.active?.isBlank ?? true)
                Button("Print…") { browser.printPage() }
                    .keyboardShortcut(shortcuts.menu(.print))
                    .disabled(browser.active?.isBlank ?? true)
                Button("Download This Page") { browser.downloadPage() }
                    .keyboardShortcut(shortcuts.menu(.savePage))
                    .disabled(browser.active?.isBlank ?? true)
            }
            CommandGroup(after: .pasteboard) {
                Divider()
                Button("Find on Page…") { browser.openFind() }
                    .keyboardShortcut(shortcuts.menu(.find))
                    .disabled(browser.active?.isBlank ?? true)
                Button("Find Next") { browser.look(forward: true) }
                    .keyboardShortcut(shortcuts.menu(.findNext))
                    .disabled(!browser.finding)
                Button("Find Previous") { browser.look(forward: false) }
                    .keyboardShortcut(shortcuts.menu(.findPrevious))
                    .disabled(!browser.finding)
            }
            CommandGroup(replacing: .toolbar) {
                Toggle("Show Tabs in Sidebar", isOn: Binding(
                    get: { browser.prefs.sidebar },
                    set: { _ in browser.toggleSidebar() }
                ))
                .keyboardShortcut(shortcuts.menu(.sidebar))
                // Folded away, not moved (see Fold.swift) — the column, or the
                // strip across the top.
                Button(browser.prefs.sidebar
                       ? (browser.folded ? "Show Sidebar" : "Hide Sidebar")
                       : (browser.folded ? "Show Tab Bar" : "Hide Tab Bar")) { browser.toggleFold() }
                    .keyboardShortcut(shortcuts.menu(.foldSidebar))
                Picker("Tabs Wear", selection: Binding(
                    get: { browser.prefs.glyph },
                    set: { browser.prefs.glyph = $0 }
                )) {
                    ForEach(Glyph.allCases) { glyph in
                        Text(glyph.title).tag(glyph)
                    }
                }
                Divider()
                Button("Reload Page") { browser.reload() }
                    .keyboardShortcut(shortcuts.menu(.reload))
                Button("Hard Reload") { browser.hardReload() }
                    .keyboardShortcut(shortcuts.menu(.hardReload))
                Button("Empty Cache and Reload") { browser.reloadEmptied() }
                    .keyboardShortcut(shortcuts.menu(.emptyCacheReload))
                Button("Reading Mode") { browser.toggleReader() }
                    .keyboardShortcut(shortcuts.menu(.readingMode))
                Button(browser.activeID.map { translator.translated.contains($0) } == true
                       ? "Show Original" : "Translate to \(translator.targetName)") { browser.toggleTranslation() }
                    .keyboardShortcut(shortcuts.menu(.translatePage))
                    .disabled(!translator.available || browser.active?.isBlank ?? true)
                Button("Float Video") { browser.toggleFloat() }
                    .keyboardShortcut(shortcuts.menu(.floatVideo))
                Divider()
                Button("Hide Elements…") { browser.toggleHiding() }
                    .keyboardShortcut(shortcuts.menu(.hideElements))
                Button("Hidden on This Site…") { browser.reviewing.toggle() }
                    .keyboardShortcut(shortcuts.menu(.hiddenOnSite))
                Divider()
                Button("Zoom In") { browser.zoom(by: 1.1) }
                    .keyboardShortcut(shortcuts.menu(.zoomIn))
                Button("Zoom Out") { browser.zoom(by: 1 / 1.1) }
                    .keyboardShortcut(shortcuts.menu(.zoomOut))
                Button("Actual Size") { browser.resetZoom() }
                    .keyboardShortcut(shortcuts.menu(.actualSize))
                Divider()
                // The Web Inspector, on the keys Chrome and Arc use (see Inspector.swift).
                Button("Web Inspector") { browser.toggleInspector() }
                    .keyboardShortcut(shortcuts.menu(.webInspector))
                Button("JavaScript Console") { browser.showConsole() }
                    .keyboardShortcut(shortcuts.menu(.javaScriptConsole))
                Button("Inspect Element") { browser.inspectElement() }
                    .keyboardShortcut(shortcuts.menu(.inspectElement))
            }
            CommandMenu("Tabs") {
                Button("Back") { browser.back() }
                    .keyboardShortcut(shortcuts.menu(.back))
                    .disabled(browser.active?.canGoBack != true)
                Button("Forward") { browser.forward() }
                    .keyboardShortcut(shortcuts.menu(.forward))
                    .disabled(browser.active?.canGoForward != true)
                Divider()
                Button("Next Tab") { browser.step(1) }
                    .keyboardShortcut(shortcuts.menu(.nextTab))
                Button("Previous Tab") { browser.step(-1) }
                    .keyboardShortcut(shortcuts.menu(.previousTab))
                Button("Search Tabs…") { browser.summon() }
                    .keyboardShortcut(shortcuts.menu(.searchTabs))
                Divider()
                if let tab = browser.active {
                    if tab.pin == nil {
                        if tab.kept {
                            Button("Unpin Tab") { browser.unkeep(tab) }
                        } else {
                            Button("Pin Tab") { browser.keep(tab) }
                                .disabled(tab.isBlank)
                        }
                        Button("Add to Essentials") { browser.pin(tab) }
                            .disabled(tab.isBlank)
                    } else {
                        Button("Change Letter") { browser.editLetter(tab) }
                        Button("Move to Pinned Tabs") { browser.keep(tab) }
                        Button("Remove from Essentials") { browser.unpin(tab) }
                    }
                }
                Button("Rename Tab") { if let tab = browser.active { browser.beginTabRename(tab) } }
                    .disabled(browser.active == nil)
                Button("Duplicate Tab") { browser.duplicate() }
                    .keyboardShortcut(shortcuts.menu(.duplicateTab))
                    .disabled(browser.active?.isBlank ?? true)
                Button("Copy Address") { browser.copyAddress() }
                    .keyboardShortcut(shortcuts.menu(.copyAddress))
                    .disabled(browser.active?.isBlank ?? true)
                Button("Copy as Markdown Link") { browser.copyMarkdownLink() }
                    .disabled(browser.active?.isBlank ?? true)
                Button("Paste and Go") { browser.pasteAndGo() }
                    .keyboardShortcut(shortcuts.menu(.pasteAndGo))
                // The browsers Import.swift reads, both ways (see Transfer.swift).
                Menu("Transfer Tabs") {
                    Menu("Bring Tabs from") {
                        ForEach(Chromium.sessions) { source in
                            Button(source.name) { browser.bringTabs(from: source) }
                        }
                    }
                    .disabled(Chromium.sessions.isEmpty)
                    Divider()
                    Menu("Send This Tab to") {
                        ForEach(Chromium.apps, id: \.source.id) { app in
                            Button(app.source.name) { browser.sendTabs(to: app.app, named: app.source.name, all: false) }
                        }
                    }
                    .disabled(Chromium.apps.isEmpty || browser.active?.isBlank != false || browser.active?.shy == true)
                    Menu("Send All Tabs to") {
                        ForEach(Chromium.apps, id: \.source.id) { app in
                            Button(app.source.name) { browser.sendTabs(to: app.app, named: app.source.name, all: true) }
                        }
                    }
                    .disabled(Chromium.apps.isEmpty)
                }
                Divider()
                Button("Close Other Tabs") { if let tab = browser.active { browser.closeOthers(but: tab) } }
                    .disabled(browser.tabs.count < 2)
                Button(browser.closeAfterTitle) { if let tab = browser.active { browser.closeAfter(tab) } }
                    .disabled(browser.active.map { browser.tabsAfter($0).isEmpty } ?? true)
                Button("Stop Sound in Tab") { browser.pauseMedia() }
                    .keyboardShortcut(shortcuts.menu(.stopSound))
            }
            CommandMenu("Bookmarks") {
                Button("Add This Page") { browser.bookmarkCurrent() }
                    .keyboardShortcut(shortcuts.menu(.addBookmark))
                    .disabled(browser.active?.isBlank ?? true)
                Button("Show Bookmarks…") { browser.bookmarking = true }
                    .keyboardShortcut(shortcuts.menu(.bookmarks))
                Button("Import Bookmarks…") { browser.importBookmarks() }
                Button("Export Bookmarks…") { browser.exportBookmarks() }
                Toggle("Show Bookmarks Bar", isOn: Binding(
                    get: { browser.prefs.bookmarksBar },
                    set: { on in withAnimation(Motion.glide) { browser.prefs.bookmarksBar = on } }
                ))
                // The bookmarks themselves follow, put in by AppKit (see
                // BookmarkMenu in Bookmarks.swift).
            }
            CommandMenu("History") {
                Section("Recently Visited") {
                    ForEach(browser.recentlyVisited) { trace in
                        Button {
                            browser.open(trace.url, foreground: true)
                        } label: {
                            MenuLine(title: trace.title.isEmpty ? trace.key : trace.title, url: trace.url)
                        }
                    }
                }
                if !browser.ghosts.isEmpty {
                    Section("Recently Closed") {
                        ForEach(browser.ghosts.reversed().prefix(10)) { ghost in
                            Button {
                                browser.reopen(ghost)
                            } label: {
                                MenuLine(title: ghost.label, url: ghost.url)
                            }
                        }
                    }
                }
                Divider()
                Button("Show History…") { browser.recalling = true }
                    .keyboardShortcut(shortcuts.menu(.history))
                Button("Downloads…") { browser.hoarding = true }
                    .keyboardShortcut(shortcuts.menu(.downloads))
                Divider()
                Button("Clear History") { browser.clearHistory() }
            }
            CommandGroup(after: .appSettings) {
                Button("Settings…") { browser.tuning = true }
                    .keyboardShortcut(shortcuts.menu(.settings))
                Button("Welcome…") { browser.welcoming = true }
                Button("Passwords…") { browser.managing = true }
                    .keyboardShortcut(shortcuts.menu(.passwords))
            }
            CommandGroup(replacing: .help) {
                Button("Send Feedback…") { Links.writeFeedback() }
            }
        }
    }
}

/// The page lifted off the theme's glass: set in from the window's edges,
/// its corners rounded, a hairline and a soft shadow round it. The page's own
/// view is AppKit's and is rounded by its stage (see StageView); this rounds
/// what SwiftUI draws over it. Beside the column the page needs no air on its
/// left — the column's own padding is that.
struct PageCard: ViewModifier {
    let on: Bool
    /// Nothing above it: no strip, which leaves its own air.
    let top: Bool
    /// Nothing beside it on the left: no column.
    let leading: Bool

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: on ? Theme.corner : 0, style: .continuous)
        content
            .clipShape(shape)
            .overlay(shape.strokeBorder(Palette.ink.opacity(on ? 0.08 : 0), lineWidth: 1).allowsHitTesting(false))
            .background(shape.fill(Palette.ground).shadow(color: .black.opacity(on ? 0.14 : 0), radius: 6, y: 1))
            .padding(.top, on && top ? Theme.inset : 0)
            .padding(.leading, on && leading ? Theme.inset : 0)
            .padding([.trailing, .bottom], on ? Theme.inset : 0)
    }
}

/// A page, as a line in a menu: its icon if one is known, and its name.
private struct MenuLine: View {
    let title: String
    let url: URL

    var body: some View {
        if let host = url.host()?.lowercased(),
           let icon = Favicons.shared.cached(host) {
            Label {
                Text(title)
            } icon: {
                Image(nsImage: MenuLine.small(icon))
            }
        } else {
            Text(title)
        }
    }

    /// The cached icon is sixty-four points across; a menu wants sixteen.
    private static func small(_ icon: NSImage) -> NSImage {
        let copy = icon.copy() as! NSImage
        copy.size = NSSize(width: 16, height: 16)
        return copy
    }
}

/// The base a sheet draws on, and the reason a panel is legible over a page
/// that has hidden its own cursor.
///
/// WebKit turns `cursor: none` into an AppKit cursor rect over the whole web
/// view. SwiftUI panels layered on top add no rect of their own, so when the
/// pointer crosses from the page into a sheet the invisible rect still wins,
/// and the sheet reads as empty air. This gives the sheet one arrow-sized
/// rect to win with, frontmost because its NSView sits above the web view
/// (a sheet is drawn by `.overlay { panels }` on `ContentView.body`).
private struct CursorGround: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { CursorGroundView() }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

private final class CursorGroundView: NSView {
    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .arrow)
    }

    // Re-arm the rect each time this view joins a window or changes size, so
    // AppKit notices it even if the pointer has not moved since the sheet
    // appeared. Without this the arrow only shows after a twitch.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.invalidateCursorRects(for: self)
    }

    override func layout() {
        super.layout()
        window?.invalidateCursorRects(for: self)
    }
}

struct ContentView: View {
    @ObservedObject var browser: Browser

    @State private var keys: Any?
    @State private var window: NSWindow?
    @State private var resting: RestingLights?
    /// The room the page leaves for the column and the strip, set without
    /// animation (see `make(room:after:)`); nil only before the window is up.
    @State private var room: CGSize?
    @State private var roomTicket = 0


    /// The window: room at the top, one stage for the page, and the row when
    /// there is one.
    private var window_: some View {
        ZStack(alignment: .topLeading) {
            // Black while a page has the screen, so the frame of our own window
            // that survives the transition is not a white band across the top.
            if browser.active?.immersed == true {
                Color.black
            } else if theme.isGlass {
                Backdrop(theme: theme)
            } else {
                Palette.ground
            }

            // One stage, always. It starts beside the column and under the
            // strip, not behind them — a page sliding beneath floating chrome
            // is a browser showing off, and it costs a compositing pass.
            //
            // When the column or the strip comes or goes, the page slides with
            // it and is resized once, not on every frame of the slide: laid out
            // again thirty times a second, the page juddered along its right
            // edge and overshot the window with the spring (see `room`).
            stage
                .padding(.leading, roomed.width)
                .padding(.top, roomed.height)
                .offset(x: chrome.width - roomed.width, y: chrome.height - roomed.height)

            // The column of tabs, in the way that has one. It takes the full
            // height, so the traffic lights sit in its own corner rather than
            // over the page.
            if sidebar {
                SideBar(browser: browser, prefs: browser.prefs)
                    .frame(maxHeight: .infinity, alignment: .top)
                    .transition(.move(edge: .leading))
            }

            if !browser.prefs.sidebar, !browser.folded, browser.active?.immersed != true {
                TabBar(browser: browser)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }

            // The bookmarks bar, under the strip or beside the column's top.
            if barShown {
                BookmarksBar(browser: browser, bookmarks: browser.bookmarks, prefs: browser.prefs)
                    .padding(.leading, chrome.width)
                    .padding(.top, band)
                    .transition(.opacity)
            }
        }
        .ignoresSafeArea()
        .animation(Motion.glide, value: browser.prefs.sidebar)
        .animation(.easeOut(duration: 0.12), value: browser.active?.immersed)
        .onAppear { if room == nil { room = chrome } }
        .onChange(of: chrome) { old, new in make(room: new, after: old) }
    }

    @ViewBuilder
    private var stage: some View {
        if let tab = browser.active {
            Page(tab: tab, corner: carded ? Theme.corner : 0)
                .overlay(alignment: .top) {
                    // One line per tab: another tab's is not what this one
                    // grows from.
                    if browser.prefs.showsLoading { LoadingBar(tab: tab).id(tab.id) }
                }
                .overlay {
                    if browser.prefs.showsLinks { LinkBubble(status: browser.linkStatus) }
                }
                .overlay(alignment: .topTrailing) {
                    if browser.finding {
                        FindBar(browser: browser)
                            .transition(.move(edge: .top).combined(with: .opacity))
                    }
                }
                .overlay(alignment: .topLeading) {
                    if let asked = browser.suggesting, asked.tab == tab.id {
                        AccountList(browser: browser, asked: asked)
                            .transition(.opacity)
                    } else if let offer = browser.autofilling, offer.tab == tab.id {
                        // Addresses and cards, hanging from a form's box (see AutoFill.swift).
                        AutoFillList(browser: browser, offer: offer)
                            .transition(.opacity)
                    }
                }
                // A site asking for something of yours, a window it tried to
                // open by itself, and a page in another language: at the top
                // of its page, where Chrome and Safari ask, not at the foot
                // where nobody looks.
                .overlay(alignment: .top) {
                    VStack(spacing: 8) {
                        if let ask = browser.asking {
                            PermissionCard(ask: ask, browser: browser)
                                .id(ask.id)
                                .transition(.move(edge: .top).combined(with: .opacity))
                        }
                        if let blocked = browser.blockedPopup, blocked.tab == tab.id {
                            PopupNotice(blocked: blocked, browser: browser)
                                .transition(.move(edge: .top).combined(with: .opacity))
                        }
                        if browser.locationRefused {
                            LocationNotice(browser: browser)
                                .transition(.move(edge: .top).combined(with: .opacity))
                        }
                        if let refusal = browser.speechRefused {
                            SpeechNotice(refusal: refusal, browser: browser)
                                .transition(.move(edge: .top).combined(with: .opacity))
                        }
                        // A page in another language offered in yours, and the
                        // translation under way (see Translate.swift).
                        TranslateNotice(tab: tab, browser: browser)
                    }
                    .padding(.top, 10)
                    .padding(.horizontal, 16)
                }
                .animation(Motion.settle, value: browser.asking)
                .animation(Motion.settle, value: browser.blockedPopup)
                .animation(Motion.settle, value: browser.locationRefused)
                .animation(Motion.settle, value: browser.speechRefused)
                .animation(Motion.quick, value: browser.suggesting)
                .animation(Motion.quick, value: browser.autofilling)
                .overlay(alignment: browser.prefs.zoomSpot.alignment) { zoomNote }
                .overlay {
                    if let glance = browser.glance, glance.from == tab.id {
                        GlanceLayer(browser: browser, glance: glance)
                    }
                }
                .animation(Motion.settle, value: browser.glance)
                .modifier(PageCard(on: carded, top: chrome.height == 0, leading: !sidebar))
        } else {
            Palette.ground
                .modifier(PageCard(on: carded, top: chrome.height == 0, leading: !sidebar))
        }
    }

    /// What the column and the strip take from the page right now: animated
    /// as they come and go.
    private var chrome: CGSize {
        CGSize(width: sidebar ? browser.prefs.sideWidth : 0, height: band + (barShown ? BookmarksBar.height : 0))
    }

    /// The bookmarks bar is up: asked for, and the tabs aren't folded away or
    /// under a video filling the screen. Shown even when empty so turning the
    /// setting on gives immediate feedback.
    private var barShown: Bool {
        browser.prefs.bookmarksBar && !browser.folded
            && browser.active?.immersed != true
    }

    /// The room the page is laid out to leave them, which is not animated.
    private var roomed: CGSize { room ?? chrome }

    /// Chrome going away gives the page its room at once, the page sliding
    /// out from under it at its new size. Chrome arriving slides over a page
    /// still at its old size, which gives up the room once the slide is over.
    /// A column being dragged wider or narrower is followed as it goes.
    private func make(room new: CGSize, after old: CGSize) {
        let now = roomed
        let arriving = (old.width == 0 && new.width > 0, old.height == 0 && new.height > 0)
        var at = now
        if !arriving.0 { at.width = new.width }
        if !arriving.1 { at.height = new.height }
        roomTicket += 1
        var still = Transaction()
        still.disablesAnimations = true
        withTransaction(still) { room = at }
        guard arriving.0 || arriving.1 else { return }
        let ticket = roomTicket
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.42) {
            guard ticket == roomTicket else { return }
            withTransaction(still) { room = chrome }
        }
    }

    /// Everything that rises from the bottom edge to say one thing.
    private var bars: some View {
        VStack(spacing: 8) {
            announcement
            if !browser.bookmarking {
                BookmarkSavedCapsule(browser: browser, bookmarks: browser.bookmarks)
            }

            if let offer = browser.offering {
                keepAsking(offer)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            if let level = browser.claudeAsking {
                claudeAsking(level)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            StoreOffer(browser: browser)
            if browser.veiling {
                hint("Click anything to hide it   ⌘Z undo   esc done")
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .padding(.bottom, 30)
        .animation(Motion.settle, value: browser.veiling)
        .animation(Motion.settle, value: browser.bookmarkNotice)
        .animation(Motion.settle, value: browser.offering)
        .animation(Motion.settle, value: browser.claudeAsking)
    }

    /// The address field: raised over a page by ⌘L or ⌘K, and standing on its
    /// own whenever a tab has nowhere to be yet.
    @ViewBuilder
    private var field: some View {
        if browser.fieldShowing, browser.fieldInColumn {
            // The page out of the way as it is for the field in the middle,
            // and the column left as it is: the field is unfurling from it.
            Rectangle()
                .fill(Palette.ground.opacity(0.5))
                .padding(.leading, browser.prefs.sideWidth)
                .contentShape(Rectangle())
                .onTapGesture { browser.dismiss() }
                .ignoresSafeArea()
                .transition(.opacity)
            ColumnField(browser: browser)
                .ignoresSafeArea()
                .transition(.asymmetric(insertion: .identity, removal: .opacity))
        } else if browser.fieldShowing {
            Omnibox(browser: browser, over: !(browser.active?.isBlank ?? true))
                // Centred on the page, not on the window. The column of tabs
                // is not what the field is standing over, and dimming it along
                // with the page says otherwise.
                .padding(.leading, sidebar ? browser.prefs.sideWidth : 0)
                .transition(.scale(scale: 0.97).combined(with: .opacity))
        }
    }

    /// The panels. All the same kind of thing, so they are built the same way.
    @ViewBuilder
    private var panels: some View {
        if browser.recalling {
            sheet { HistoryPanel(browser: browser) } close: { browser.recalling = false }
        }
        if browser.hoarding {
            sheet { DownloadsPanel(browser: browser, downloads: .shared) }
                close: { browser.hoarding = false }
        }
        if browser.tuning {
            sheet { SettingsPanel(browser: browser, prefs: browser.prefs) }
                close: { browser.tuning = false }
        }
        if browser.bookmarking {
            sheet { BookmarksPanel(browser: browser, bookmarks: browser.bookmarks) }
                close: { browser.bookmarking = false }
        }
        if browser.welcoming {
            WelcomePanel(browser: browser, prefs: browser.prefs)
                .ignoresSafeArea()
        }
        if browser.managing {
            sheet { PasswordsPanel(browser: browser) } close: { browser.managing = false }
        }
        if browser.fillingForms {
            sheet { AutoFillPanel(browser: browser) } close: { browser.fillingForms = false }
        }
        if browser.reviewing {
            // No dimming for this one: the whole point is to keep looking at
            // the page while the list offers to put things back on it.
            ZStack(alignment: .topTrailing) {
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture { browser.reviewing = false }
                HiddenPanel(browser: browser)
                    .padding(.top, Metrics.strip + 8)
                    .padding(.trailing, 14)
                    .transition(.scale(scale: 0.97, anchor: .topTrailing).combined(with: .opacity))
            }
            .ignoresSafeArea()
            .transition(.opacity)
        }
    }

    var body: some View {
        window_
            // Where macOS's translation runs, lent to a view (see Translate.swift).
            .background {
                if #available(macOS 15, *) { TranslationRunner() }
            }
            // The column folded away, and out again at the edge (see Fold.swift).
            .overlay(alignment: .leading) { Fold(browser: browser, prefs: browser.prefs) }
            .overlay(alignment: .bottom) { bars }
            // A download's icon on its way to the button (see DownloadsUI.swift).
            .overlay { Flights().ignoresSafeArea() }
            .overlay {
                // Over the page only: the column, the strip and the bookmarks
                // bar stay as they are, uncovered and in reach.
                PeekLayer(browser: browser)
                    .padding(.leading, chrome.width)
                    .padding(.top, chrome.height)
                    // From the window's own top edge, as the page is:
                    // the title bar's band is page too.
                    .ignoresSafeArea()
            }
            .overlay { field }
            .overlay { panels }
            // Where the address in the column is measured and the field
            // unfurled from it is placed: one space for the window, the
            // column's own and the one folded out over the page alike.
            .coordinateSpace(.named(SideAddress.space))
            // The field comes on its spring, and goes quickly: once Return
            // is pressed the page is on its way, and the field is not what
            // there is to watch.
            .animation(browser.fieldShowing ? Motion.settle : Motion.quick, value: browser.fieldShowing)
            .background(WindowSetup { window = $0; dress($0) })
            .onChange(of: browser.prefs.sidebar) { _, _ in
                DispatchQueue.main.async { measureLights() }
            }
            .onChange(of: browser.prefs.theme) { _, _ in
                if let window { paint(window) }
            }
            // Stepping away to another app: macOS draws its own resting
            // buttons, and on a light window they come out nearly white. Ours
            // go on in their place until the app comes back.
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
                measureLights()
                resting?.isHidden = false
                // Only the window you were in, or every window's video would come.
                browser.appLeft()
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { note in
                if let window, (note.object as? NSWindow) === window { Browser.front = browser }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                resting?.isHidden = true
                browser.appBack()
            }
            .onChange(of: browser.fieldShowing) { _, showing in
                if showing {
                    DispatchQueue.main.async { browser.askFocus() }
                } else {
                    handBack()
                }
            }
            .onChange(of: browser.activeID) { _, _ in handBack() }
            .onChange(of: browser.glance) { _, glance in if glance == nil { handBack() } }
            .animation(Motion.settle, value: browser.recalling)
            .animation(Motion.settle, value: browser.hoarding)
            .animation(Motion.settle, value: browser.tuning)
            .animation(Motion.settle, value: browser.welcoming)
            .animation(Motion.settle, value: browser.bookmarking)
            .animation(Motion.settle, value: browser.managing)
            .animation(Motion.settle, value: browser.fillingForms)
            .animation(Motion.settle, value: browser.reviewing)
        .onAppear {
            watchKeys()
            browser.askFocus()
            // Addresses from other apps have somewhere to go from here on.
            Links.hand(to: browser)
            BookmarkMenu.shared.start(for: browser)
        }
    }

    /// Give the keyboard back to the page once the field is done with it.
    ///
    /// Nothing did this before, so after typing an address the window's first
    /// responder was a text field that no longer existed: typing went nowhere
    /// until you clicked the page. It also mattered more than it looked —
    /// WebAuthn refuses to run on a document that isn't focused, and so do a
    /// number of paste and shortcut handlers pages install for themselves.
    private func handBack() {
        guard !browser.fieldShowing, browser.editingTab == nil else { return }
        DispatchQueue.main.async {
            guard let web = browser.active?.web, let window = web.window else { return }
            window.makeFirstResponder(web)
        }
    }

    // MARK: - the window

    /// A line that rises from the bottom, says one thing, and leaves.
    @ViewBuilder
    private var announcement: some View {
        if let text = browser.announcement {
            note(text)
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .animation(Motion.settle, value: browser.announcement)
        }
    }

    /// The zoom level, in the spot picked for it along the top of the page.
    /// Clear of the find bar, which has the top right first.
    private var zoomNote: some View {
        let spot = browser.prefs.zoomSpot
        return ZStack {
            if let text = browser.zoomNote, spot != .bottom {
                note(text)
                    .padding(.top, spot == .topRight && browser.finding ? 60 : 12)
                    .padding(.horizontal, 14)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(Motion.settle, value: browser.zoomNote)
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(Palette.ink)
            .padding(.horizontal, 15)
            .padding(.vertical, 9)
            .background(Palette.ground, in: Capsule())
            .overlay(Capsule().strokeBorder(Palette.hairline, lineWidth: 1))
            .shadow(color: .black.opacity(0.10), radius: 18, y: 6)
    }

    /// AI agents' access, as the settings file had it at launch, higher than
    /// Settings left it — a build signed another way can't read the mark the
    /// last one left, or something other than you wrote the file. Held where
    /// Settings put it until you say (see Preferences.claude).
    private func claudeAsking(_ level: ClaudeAccess) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "sparkle")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Palette.muted)
            Text("Let AI agents use Search — “\(level.title)”? It was set outside Settings")
                .font(.system(size: 12.5))
                .foregroundStyle(Palette.ink)
                .lineLimit(1)
            Button { browser.allowClaude() } label: {
                Text("Allow")
                    .font(.system(size: 12))
                    .foregroundStyle(Palette.ground)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 5)
                    .background(Palette.ink, in: Capsule())
            }
            .buttonStyle(.plain)
            Button { browser.keepClaudeAsIs() } label: {
                Text("Don't allow")
                    .font(.system(size: 12))
                    .foregroundStyle(Palette.muted)
            }
            .buttonStyle(.plain)
        }
        .padding(.leading, 16)
        .padding(.trailing, 10)
        .padding(.vertical, 9)
        .background(Palette.ground, in: Capsule())
        .overlay(Capsule().strokeBorder(Palette.hairline, lineWidth: 1))
        .shadow(color: .black.opacity(0.12), radius: 20, y: 6)
    }

    /// Offered once, answered once. The password is never shown back to you —
    /// there is nothing to be learned from reading your own password.
    private func keepAsking(_ offer: Browser.Offer) -> some View {
        let login = offer.login
        return HStack(spacing: 12) {
            Text(offer.changed
                 ? "Update the password for \(login.user) on \(login.host)?"
                 : (login.user.isEmpty
                    ? "Save this password for \(login.host)?"
                    : "Save the password for \(login.user) on \(login.host)?"))
                .font(.system(size: 12.5))
                .foregroundStyle(Palette.ink)
                .lineLimit(1)
            Button(offer.changed ? "Update" : "Save") { browser.keepOffer() }
                .buttonStyle(.plain)
                .font(.system(size: 12))
                .foregroundStyle(Palette.ground)
                .padding(.horizontal, 11)
                .padding(.vertical, 5)
                .background(Palette.ink, in: Capsule())
            Button("Not now") { browser.dropOffer() }
                .buttonStyle(.plain)
                .font(.system(size: 12))
                .foregroundStyle(Palette.muted)
            if !offer.changed {
                Button("Never here") { browser.neverOffer() }
                    .buttonStyle(.plain)
                    .font(.system(size: 12))
                    .foregroundStyle(Palette.muted)
            }
        }
        .padding(.leading, 16)
        .padding(.trailing, 12)
        .padding(.vertical, 9)
        .background(Palette.ground, in: Capsule())
        .overlay(Capsule().strokeBorder(Palette.hairline, lineWidth: 1))
        .shadow(color: .black.opacity(0.12), radius: 20, y: 6)
    }


    /// A dark pill, for the one mode this browser has. It stays up for as long
    /// as the mode does, which is how you know you are still in it.
    private func hint(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11.5))
            .foregroundStyle(Palette.ground.opacity(0.92))
            .padding(.horizontal, 15)
            .padding(.vertical, 9)
            .background(Palette.ink.opacity(0.92), in: Capsule())
            .shadow(color: .black.opacity(0.18), radius: 18, y: 6)
    }

    /// The same dimmed ground and spring for every panel that floats over a
    /// page, so they read as one kind of thing.
    @ViewBuilder
    private func sheet<Panel: View>(
        @ViewBuilder _ panel: () -> Panel,
        close: @escaping () -> Void
    ) -> some View {
        ZStack {
            // The floor owns the cursor; see CursorGround.
            CursorGround()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .ignoresSafeArea()
            Color.black.opacity(0.10)
                .ignoresSafeArea()
                .onTapGesture(perform: close)
            panel()
                .transition(.scale(scale: 0.97).combined(with: .opacity))
        }
        .transition(.opacity)
    }

    private var theme: Theme { browser.prefs.theme }

    /// The page as a card on the theme's glass — not while it has the screen.
    private var carded: Bool {
        theme.isGlass && browser.active?.immersed != true
    }

    /// True while the tabs are down the left, and not folded away (see Fold.swift).
    private var sidebar: Bool {
        browser.prefs.sidebar && !browser.folded && browser.active?.immersed != true
    }

    /// The column has its own corner for the lights, so the page beside it
    /// starts at the very top; the strip needs a band.
    private var band: CGFloat {
        guard browser.active?.immersed != true else { return 0 }
        // Folded, the strip is out of the window and the page has its height.
        return browser.prefs.sidebar || browser.folded ? 0 : Metrics.strip
    }

    /// Put the resting circles in the title bar, exactly over the buttons.
    private func measureLights() {
        guard let window,
              let close = window.standardWindowButton(.closeButton),
              let titlebar = close.superview
        else { return }

        let view = resting ?? RestingLights()
        if view.superview !== titlebar {
            view.frame = titlebar.bounds
            view.autoresizingMask = [.width, .height]
            titlebar.addSubview(view, positioned: .above, relativeTo: nil)
            resting = view
        }
        view.spots = [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton]
            .compactMap { window.standardWindowButton($0) }
            .map { $0.convert($0.bounds, to: titlebar) }
        view.isHidden = NSApp.isActive
    }

    private func dress(_ window: NSWindow) {
        Links.window = window
        // Light or dark is the app's to say (Settings › Customization ›
        // Appearance); the window only has to be the ground colour that goes
        // with it.
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        paint(window)
        // The strip does the dragging, so the page underneath can't be grabbed
        // by accident while selecting text.
        window.isMovableByWindowBackground = false
        // Nor by its title bar, which the strip is all the way down: AppKit
        // would move the window on any drag there, a tab picked up to take
        // it elsewhere in the row included. DragStrip moves it instead.
        window.isMovable = false
        // Where you left it, at the size you left it. A test run keeps its
        // own: the name lives in the app's standard defaults, which every
        // copy shares, and a probe resized for a test once changed the size
        // the real window came back at.
        window.setFrameAutosaveName(Store.world.map { "search (\($0))" } ?? "search")

        // The traffic lights set in from the corner and centred in the strip's
        // height, in both modes, without a toolbar's rounder corners — see
        // Lights.swift. The column's first row is the strip's height too, so
        // its three doors sit on the lights' line.
        Lights.keep(window) { measureLights() }
        DispatchQueue.main.async { measureLights() }

        // The traffic lights are drawn — measured, they paint themselves — but
        // the window shows white where they are. The content view fills the
        // whole window, title bar included, and its layer was compositing over
        // the title bar's own. AppKit's subview order said otherwise; Core
        // Animation is the one actually deciding, so it is told directly.
        DispatchQueue.main.async {
            guard let close = window.standardWindowButton(.closeButton),
                  let container = close.superview?.superview,
                  let content = window.contentView,
                  let frame = content.superview
            else { return }
            frame.addSubview(container, positioned: .above, relativeTo: content)
            container.wantsLayer = true
            container.layer?.zPosition = 10
        }
    }

    /// The ground colour that goes with the appearance, or nothing at all
    /// for glass, which the window's content then draws itself.
    private func paint(_ window: NSWindow) {
        let glass = browser.prefs.theme.isGlass
        window.isOpaque = !glass
        window.backgroundColor = glass ? .clear : Palette.NS.ground
    }

    // MARK: - keys

    /// A web view takes first responder and keeps most of the keyboard, so the
    /// shortcuts are caught before the event ever reaches it. The menu carries
    /// the same commands for anyone looking for them, and never sees these
    /// keystrokes because this runs first.
    private func watchKeys() {
        guard keys == nil else { return }
        keys = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { event in
            guard event.type == .keyDown else {
                // ⌘ let go of ends a ⌘K walk, wherever it stopped.
                if !event.modifierFlags.contains(.command) { browser.landSummon() }
                return event
            }
            return take(event) ? nil : event
        }
        ContentView.keyHook = { event in take(event) ? nil : event }
    }

    /// The same handling the key monitor gives an event, for the bench to
    /// put a key through the app's own path.
    static var keyHook: ((NSEvent) -> NSEvent?)?

    /// The last key handed to the page before Search acted on it (see
    /// `pageFirst`): if WebKit sends it back unused, it is Search's.
    private static var passed: NSEvent?

    /// A key a page may want for itself — ⌘K in Slack, ⌘F in a Google Doc,
    /// ⌘S in an editor — goes to the page first, as it does in Chrome, and is
    /// Search's only if the page leaves it unused: WebKit then sends the same
    /// event back through the app, and it comes here a second time. Only
    /// while the page has the keyboard; in the address field or a panel,
    /// Search's keys are Search's. The keys that make and close tabs and move
    /// between them stay Search's first, as Chrome keeps them its own (see
    /// Command.reserved), and so does ⌘Z while hiding things on a page.
    private func pageFirst(_ event: NSEvent) -> Bool {
        guard event.window?.firstResponder is PageView else { return false }
        if let passed = ContentView.passed, PageView.same(passed, event) {
            ContentView.passed = nil
            return false
        }
        ContentView.passed = event
        return true
    }

    /// The keys of the top row, by where they sit rather than what they type.
    static let digits: [UInt16: Int] = [
        18: 1, 19: 2, 20: 3, 21: 4, 23: 5, 22: 6, 26: 7, 28: 8, 25: 9, 29: 0,
    ]

    private func take(_ event: NSEvent) -> Bool {
        // A small window's keys are its own (see Little.swift).
        if let little = LittleWindow.owning(event.window) { return little.take(event) }
        // A key being chosen in Settings › Shortcuts is only that.
        if let recorder = Shortcuts.shared.recorder { return recorder(event) }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

        // Escape puts the page back. On a blank tab there is no page to put
        // back, so it belongs to whatever else wants it.
        if event.keyCode == 53 {
            if browser.editingTab != nil {
                browser.cancelTabEdit()
                return true
            }
            if browser.peekTab != nil {
                browser.closePeek()
                return true
            }
            if browser.makingSpace {
                withAnimation(Motion.glide) { browser.makingSpace = false }
                return true
            }
            if browser.tuning {
                browser.tuning = false
                return true
            }
            if browser.bookmarking {
                if browser.bookmarkPanelCancel?() == true { return true }
                browser.bookmarking = false
                return true
            }
            if browser.bookmarkNotice != nil {
                browser.dismissBookmarkNotice()
                return true
            }
            if browser.managing {
                browser.managing = false
                return true
            }
            if browser.fillingForms {
                browser.fillingForms = false
                return true
            }
            if browser.recalling {
                browser.recalling = false
                return true
            }
            if browser.hoarding {
                browser.hoarding = false
                return true
            }
            if browser.suggesting != nil {
                browser.dropChoice()
                return true
            }
            if browser.glance != nil {
                browser.closeGlance()
                return true
            }
            if browser.veiling {
                browser.toggleHiding()
                return true
            }
            if browser.reviewing {
                browser.reviewing = false
                return true
            }
            if browser.finding {
                browser.closeFind()
                return true
            }
            // One step at a time: the list first, then the field.
            if browser.picked != nil {
                browser.picked = nil
                return true
            }
            guard browser.editing, browser.active?.isBlank == false else { return false }
            browser.dismiss()
            return true
        }

        // Tab is the page's: it moves between a form's fields and a page's
        // links, as in every browser. It used to walk the row of tabs, which
        // took it from anyone filling in a form. ⌃Tab walks the row and comes
        // round to the first again, ⌃⇧Tab the other way — the keys every
        // other browser uses for that.
        //
        // While an address is being typed, the list under the field is what
        // there is to move through, and Return takes whatever the walk landed on.
        if event.keyCode == 48, !flags.contains(.command), !flags.contains(.option) {
            if flags.contains(.control) {
                browser.step(flags.contains(.shift) ? -1 : 1)
                return true
            }
            if browser.editingTab != nil { return true }
            if browser.fieldShowing, !browser.offers.isEmpty {
                browser.walk(flags.contains(.shift) ? -1 : 1)
                return true
            }
            return false
        }

        // ⌃1–⌃9 go to that space, when there are spaces — by the key, as
        // ⌘1–⌘9 are below, so the top row works on every layout.
        if browser.prefs.usesSpaces, flags.contains(.control),
           flags.isDisjoint(with: [.command, .option, .shift]),
           let number = ContentView.digits[event.keyCode], number > 0 {
            browser.switchSpace(index: number - 1)
            return true
        }

        // The browser's own keys, as they are in Settings › Shortcuts —
        // before an extension's, since a key someone gave Search is one
        // they chose.
        if let command = Shortcuts.shared.command(for: event) {
            // The page's turn first, for the keys it may want (Refs #147).
            let ours = command.reserved || (command == .undoHide && browser.veiling)
            if !ours, pageFirst(event) { return false }
            return run(command, event)
        }

        // A shortcut an extension registered — ⌥⇧D, ⌃⇧Y.
        if #available(macOS 15.4, *), !flags.intersection([.command, .option, .control]).isEmpty,
           Extensions.shared.take(event) {
            return true
        }

        guard flags.contains(.command) else { return false }
        let shifted = flags.contains(.shift)

        // Anything with ⌥ or ⌃ on top is somebody else's.
        guard !flags.contains(.option), !flags.contains(.control) else { return false }

        // ⌘1 through ⌘9 by the key rather than the character it types. On
        // AZERTY and many other layouts the top row types &, é, "… unless
        // shift is held, so matching the character left these shortcuts dead
        // there; the shortcut belongs to the key, as it does in every other
        // browser. The ninth is the last tab, however many. (⌘0 is Actual
        // Size, and can be changed.)
        if !shifted, let number = ContentView.digits[event.keyCode], number > 0 {
            browser.select(index: number == 9 ? browser.tabs.count - 1 : number - 1)
            return true
        }

        // Moving or selecting text belongs to the editor, not the page's
        // history — in web forms and in the browser's own fields alike.
        guard !shifted, browser.active?.typing != true,
              !(event.window?.firstResponder is NSTextView)
        else { return false }
        // ⌘← and ⌘→, for hands that never learned the brackets.
        if event.keyCode == 123 { browser.back(); return true }
        if event.keyCode == 124 { browser.forward(); return true }
        return false
    }

    /// What a command does from the keyboard. Some do it only when there is
    /// something for them to do, and otherwise leave the key to whoever
    /// wants it next.
    private func run(_ command: Command, _ event: NSEvent) -> Bool {
        switch command {
        case .newTab: browser.newTab()
        case .reopenTab: browser.reopen()
        case .newPrivateTab: browser.newShyTab()
        case .openAddress: browser.edit()
        case .openFile: browser.openFile()
        case .closeTab:
            // A glance first: it is what is in front.
            if browser.glance != nil {
                browser.closeGlance()
            } else if browser.peekTab != nil {
                browser.closePeek()
            } else if let tab = browser.active {
                browser.close(tab, asking: true)
            }
        case .duplicateTab: browser.duplicate()
        case .back: browser.back()
        case .forward: browser.forward()
        case .nextTab: browser.step(1)
        case .previousTab: browser.step(-1)
        case .searchTabs:
            // Held down, ⌘K walks the list a step at a time; letting go of ⌘
            // takes wherever it stopped.
            if browser.editing, !browser.offers.isEmpty {
                browser.stepSummon()
            } else {
                browser.summon()
            }
        case .reload: browser.reload()
        case .hardReload: browser.hardReload()
        case .emptyCacheReload: browser.reloadEmptied()
        case .readingMode: browser.toggleReader()
        case .translatePage: browser.toggleTranslation()
        case .floatVideo: browser.toggleFloat()
        case .stopSound: browser.pauseMedia()
        case .print: browser.printPage()
        case .savePage: browser.downloadPage()
        case .find: browser.openFind()
        case .findNext: browser.look(forward: true)
        case .findPrevious: browser.look(forward: false)
        case .copyAddress: browser.copyAddress()
        case .pasteAndGo:
            // In a text field ⇧⌘V is paste without formatting — a Google
            // Doc, a form, the address field. It only means Paste and Go when
            // nothing is being typed. Passing the key on is not enough: WebKit
            // has no use for ⌘⇧V, hands it back, and the menu's Paste and Go
            // takes it. So the plain paste is done here, as Chrome does.
            // A web view has an input context only while the caret is in
            // something editable, in any frame — including frames the page's
            // own script can't look into, like the one a Google Doc types in.
            if browser.active?.typing == true || browser.active?.built?.inputContext != nil
                || browser.editing || event.window?.firstResponder is NSTextView {
                _ = event.window?.firstResponder?.tryToPerform(#selector(NSTextView.pasteAsPlainText(_:)), with: nil)
            } else {
                browser.pasteAndGo()
            }
        case .addBookmark: browser.bookmarkCurrent()
        case .bookmarks: browser.bookmarking.toggle()
        case .sidebar: browser.toggleSidebar()
        // The column or the strip, folded away (see Fold.swift).
        case .foldSidebar: browser.toggleFold()
        case .zoomIn: browser.zoom(by: 1.1)
        case .zoomOut: browser.zoom(by: 1 / 1.1)
        case .actualSize: browser.resetZoom()
        case .hideElements: browser.toggleHiding()
        case .undoHide:
            // Only while pointing. Everywhere else undo belongs to the page.
            guard browser.veiling else { return false }
            browser.undoHiding()
        case .hiddenOnSite: browser.reviewing.toggle()
        case .history: browser.recalling.toggle()
        case .downloads: browser.hoarding.toggle()
        case .passwords: browser.managing.toggle()
        case .settings: browser.tuning.toggle()
        case .webInspector: browser.toggleInspector()
        case .javaScriptConsole: browser.showConsole()
        case .inspectElement: browser.inspectElement()
        }
        return true
    }
}
