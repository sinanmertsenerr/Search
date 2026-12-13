import AppKit
import SwiftUI

// The bookmarks bar: the top of the bookmarks, in a thin row above the page.
// Folders open as anchored popovers right beneath their pills, with hover
// switching between adjacent folders. On a glass theme the bar sits directly
// on the window's backdrop above the rounded page card rather than cutting
// across it with an opaque strip.
//
// Off unless asked for — Settings › Tabs, or Bookmarks › Show Bookmarks Bar.
// It folds away with the tabs (⌘S) and when a video takes the screen.

struct BookmarksBar: View {
    @ObservedObject var browser: Browser
    @ObservedObject var bookmarks: Bookmarks
    @ObservedObject var prefs: Preferences

    static let height: CGFloat = 30

    @State private var openFolderID: Bookmark.ID?
    @State private var overflowOpen = false
    @State private var viewportWidth: CGFloat = 0
    @State private var contentWidth: CGFloat = 0
    @State private var barTargeted = false

    private var overflowing: Bool {
        contentWidth > viewportWidth + 2 && viewportWidth > 0
    }

    var body: some View {
        HStack(spacing: 2) {
            if bookmarks.isEmpty {
                Text("Press \(Shortcuts.shared.keys(.addBookmark)?.label ?? "⇧⌘B") or drag a link here to bookmark")
                    .font(.system(size: 11.5))
                    .foregroundStyle(Palette.muted)
                    .padding(.horizontal, 6)
                Spacer(minLength: 0)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 2) {
                        ForEach(Array(bookmarks.roots.enumerated()), id: \.element.id) { index, node in
                            BarItem(
                                browser: browser,
                                bookmarks: bookmarks,
                                node: node,
                                index: index,
                                isOpen: openFolderID == node.id,
                                anyFolderOpen: openFolderID != nil,
                                openFolder: { openFolderID = openFolderID == node.id ? nil : node.id },
                                hoverSwitch: {
                                    if node.isFolder, openFolderID != nil, openFolderID != node.id {
                                        openFolderID = node.id
                                    }
                                },
                                closeFolder: { openFolderID = nil },
                                handleDrop: { providers, folderID, at in
                                    handleBarDrop(providers, into: folderID, at: at, excluding: node.id)
                                }
                            )
                        }
                    }
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { contentWidth = $0 }
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { viewportWidth = $0 }
                .mask {
                    if overflowing {
                        HStack(spacing: 0) {
                            Rectangle()
                            LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                                .frame(width: 22)
                        }
                    } else {
                        Rectangle()
                    }
                }

                if overflowing {
                    Button {
                        openFolderID = nil
                        overflowOpen.toggle()
                    } label: {
                        Image(systemName: "chevron.right.2")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(overflowOpen ? Palette.ink : Palette.muted)
                            .frame(width: 22, height: 22)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(overflowOpen ? Palette.wash : .clear)
                            )
                            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    .buttonStyle(TactileScaleStyle())
                    .help("All top-level bookmarks")
                    .popover(isPresented: $overflowOpen, arrowEdge: .bottom) {
                        BarFolderPopover(
                            browser: browser,
                            bookmarks: bookmarks,
                            rootFolder: nil,
                            close: { overflowOpen = false }
                        )
                    }
                }
            }
        }
        .padding(.leading, prefs.theme.isGlass && prefs.sidebar ? 2 : 10)
        .padding(.trailing, 10)
        .frame(height: BookmarksBar.height)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            if prefs.theme.isGlass {
                barTargeted ? Palette.hover : Color.clear
            } else {
                barTargeted ? Palette.hover : Palette.ground
            }
        }
        .overlay(alignment: .bottom) {
            if !prefs.theme.isGlass {
                Rectangle().fill(Palette.hairline).frame(height: 1)
            }
        }
        .onDrop(of: [.url, .text], isTargeted: $barTargeted) { providers in
            handleBarDrop(providers, into: nil, at: nil, excluding: nil)
        }
        .onChange(of: bookmarks.roots) { _, _ in
            if let openFolderID, bookmarks.folder(with: openFolderID) == nil {
                self.openFolderID = nil
            }
        }
        .animation(Motion.quick, value: barTargeted)
    }

    /// Accepts either a dragged bookmark UUID (reordering / filing) or a link
    /// dragged from a page or tab to save it directly onto the bar.
    @discardableResult
    private func handleBarDrop(
        _ providers: [NSItemProvider],
        into folderID: Bookmark.ID?,
        at index: Int?,
        excluding selfID: Bookmark.ID?
    ) -> Bool {
        if let provider = providers.first(where: { $0.canLoadObject(ofClass: String.self) }) {
            _ = provider.loadObject(ofClass: String.self) { text, _ in
                guard let text else { return }
                DispatchQueue.main.async {
                    if let id = UUID(uuidString: text) {
                        guard id != selfID else { return }
                        withAnimation(Motion.settle) {
                            bookmarks.move(id, into: folderID, at: index)
                        }
                    } else if let url = Address.url(from: text) {
                        if let made = bookmarks.add(url, title: Address.pretty(url), into: folderID, at: index) {
                            browser.bookmarkPulse += 1
                            browser.showBookmarkNotice(.saved(made.id))
                        }
                    }
                }
            }
            return true
        }
        if let provider = providers.first(where: { $0.canLoadObject(ofClass: URL.self) }) {
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                guard let url else { return }
                DispatchQueue.main.async {
                    if let made = bookmarks.add(url, title: Address.pretty(url), into: folderID, at: index) {
                        browser.bookmarkPulse += 1
                        browser.showBookmarkNotice(.saved(made.id))
                    }
                }
            }
            return true
        }
        return false
    }

    private struct BarItem: View {
        @ObservedObject var browser: Browser
        @ObservedObject var bookmarks: Bookmarks
        let node: Bookmark
        let index: Int
        let isOpen: Bool
        let anyFolderOpen: Bool
        let openFolder: () -> Void
        let hoverSwitch: () -> Void
        let closeFolder: () -> Void
        let handleDrop: ([NSItemProvider], Bookmark.ID?, Int?) -> Bool

        @State private var hovering = false
        @State private var targeted = false

        var body: some View {
            Button {
                if node.isFolder {
                    browser.dismissBookmarkNotice()
                    openFolder()
                } else if let text = node.url, let url = URL(string: text) {
                    closeFolder()
                    browser.pickBookmark(url)
                }
            } label: {
                HStack(spacing: 6) {
                    if node.isFolder {
                        Image(systemName: "folder")
                            .font(.system(size: 10.5))
                            .foregroundStyle(Palette.muted)
                    } else {
                        Mark(icon: Favicons.shared.cached(node.host ?? ""), letter: String((node.host ?? "•").prefix(1)).uppercased(), size: 13)
                    }
                    Text(node.title)
                        .font(.system(size: 12))
                        .foregroundStyle(Palette.ink)
                        .lineLimit(1)
                        .frame(maxWidth: 150, alignment: .leading)
                        .fixedSize(horizontal: true, vertical: false)
                    if node.isFolder {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 7.5, weight: .semibold))
                            .foregroundStyle(isOpen ? Palette.muted : Palette.faint)
                            .rotationEffect(.degrees(isOpen ? 180 : 0))
                    }
                }
                .padding(.horizontal, 8)
                .frame(height: 22)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(targeted || isOpen ? Palette.wash : (hovering ? Palette.hover : .clear))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(targeted ? Palette.faint : .clear, lineWidth: 1)
                )
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .buttonStyle(TactileScaleStyle())
            .onHover { over in
                hovering = over
                if over, anyFolderOpen { hoverSwitch() }
            }
            .help(node.url ?? node.title)
            .onDrag { NSItemProvider(object: node.id.uuidString as NSString) }
            .onDrop(of: [.url, .text], isTargeted: $targeted) { providers in
                handleDrop(providers, node.isFolder ? node.id : nil, node.isFolder ? nil : index)
            }
            .contextMenu {
                BookmarkContextMenu(browser: browser, bookmarks: bookmarks, node: node) {
                    closeFolder()
                    browser.editingBookmarkID = node.id
                    browser.bookmarksOpen = true
                }
            }
            .popover(
                isPresented: Binding(
                    get: { node.isFolder && isOpen },
                    set: { open in if !open, isOpen { closeFolder() } }
                ),
                arrowEdge: .bottom
            ) {
                BarFolderPopover(
                    browser: browser,
                    bookmarks: bookmarks,
                    rootFolder: node,
                    close: closeFolder
                )
            }
            .animation(Motion.quick, value: hovering)
            .animation(Motion.quick, value: isOpen)
            .animation(Motion.quick, value: targeted)
        }
    }
}

/// Anchored popover for a folder pill on the bookmarks bar (or the bar's
/// overflow list when `rootFolder` is nil), supporting subfolder drill-down
/// and Open All in Tabs in the same visual language as BookmarksDropdown.
private struct BarFolderPopover: View {
    @ObservedObject var browser: Browser
    @ObservedObject var bookmarks: Bookmarks
    let rootFolder: Bookmark?
    let close: () -> Void

    @State private var trail: [Bookmark.ID] = []
    @State private var goingBack = false
    @Environment(\.accessibilityReduceMotion) private var still

    private var activeFolderID: Bookmark.ID? { trail.last ?? rootFolder?.id }
    private var activeFolder: Bookmark? { activeFolderID.flatMap { bookmarks.folder(with: $0) } }
    private var items: [Bookmark] { bookmarks.children(of: activeFolderID) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !trail.isEmpty, let folder = activeFolder {
                HStack(spacing: 4) {
                    Button {
                        goingBack = true
                        withAnimation(still ? Motion.quick : Motion.glide) { _ = trail.popLast() }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 10, weight: .semibold))
                            Text(folder.title)
                                .font(.system(size: 12, weight: .semibold))
                                .lineLimit(1)
                        }
                        .foregroundStyle(Palette.ink)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 4)
                    }
                    .buttonStyle(.plain)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 4)
                .padding(.top, 5)
                .padding(.bottom, 2)
                Divider().overlay(Palette.hairline)
            }

            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 1) {
                    if items.isEmpty {
                        Text("Empty folder")
                            .font(.system(size: 12))
                            .foregroundStyle(Palette.muted)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 10)
                    } else {
                        ForEach(items) { node in
                            FolderPopRow(
                                browser: browser,
                                bookmarks: bookmarks,
                                node: node,
                                act: {
                                    if node.isFolder {
                                        goingBack = false
                                        withAnimation(still ? Motion.quick : Motion.glide) { trail.append(node.id) }
                                    } else if let text = node.url, let url = URL(string: text) {
                                        close()
                                        browser.pickBookmark(url)
                                    }
                                },
                                edit: {
                                    close()
                                    browser.editingBookmarkID = node.id
                                    browser.bookmarksOpen = true
                                }
                            )
                        }
                    }
                }
                .padding(5)
                .id(activeFolderID?.uuidString ?? "overflow")
                .transition(still ? .opacity : .asymmetric(
                    insertion: .move(edge: goingBack ? .leading : .trailing).combined(with: .opacity),
                    removal: .move(edge: goingBack ? .trailing : .leading).combined(with: .opacity)
                ))
            }
            .frame(maxHeight: 320)
            .clipped()

            if let folder = activeFolder {
                let urls = Bookmarks.urls(folder.children ?? [])
                if !urls.isEmpty {
                    Divider().overlay(Palette.hairline)
                    OpenAllFoot(count: urls.count) {
                        close()
                        for url in urls { browser.open(url, foreground: false) }
                    }
                    .padding(5)
                }
            }
        }
        .frame(width: 256)
        .background(Palette.ground)
        .onChange(of: bookmarks.roots) { _, _ in
            trail = trail.filter { bookmarks.folder(with: $0) != nil }
        }
    }

    private struct FolderPopRow: View {
        @ObservedObject var browser: Browser
        @ObservedObject var bookmarks: Bookmarks
        let node: Bookmark
        let act: () -> Void
        let edit: () -> Void

        @State private var hovering = false

        var body: some View {
            HStack(spacing: 8) {
                if node.isFolder {
                    Image(systemName: "folder.fill")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Palette.muted)
                        .frame(width: 15, height: 15)
                } else {
                    Mark(icon: Favicons.shared.cached(node.host ?? ""), letter: String((node.host ?? "•").prefix(1)).uppercased(), size: 15)
                }
                Text(node.title)
                    .font(.system(size: 12.5))
                    .foregroundStyle(Palette.ink)
                    .lineLimit(1)
                Spacer(minLength: 6)
                if node.isFolder {
                    let count = Bookmarks.count(node.children ?? [])
                    if count > 0 {
                        Text("\(count)")
                            .font(.system(size: 11))
                            .monospacedDigit()
                            .foregroundStyle(Palette.faint)
                    }
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(Palette.faint)
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(hovering ? Palette.wash : .clear))
            .contentShape(Rectangle())
            .onTapGesture(perform: act)
            .onHover { hovering = $0 }
            .contextMenu {
                BookmarkContextMenu(browser: browser, bookmarks: bookmarks, node: node, onEdit: edit)
            }
            .animation(Motion.quick, value: hovering)
        }
    }

    private struct OpenAllFoot: View {
        let count: Int
        let act: () -> Void
        @State private var hovering = false

        var body: some View {
            HStack {
                Text("Open All in Tabs (\(count))")
                    .font(.system(size: 12))
                    .foregroundStyle(Palette.ink)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(hovering ? Palette.wash : .clear))
            .contentShape(Rectangle())
            .onTapGesture(perform: act)
            .onHover { hovering = $0 }
            .animation(Motion.quick, value: hovering)
        }
    }
}

/// Instant subtle scale response on pointer-down (Apple HIG fluid press feel).
private struct TactileScaleStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
    }
}
