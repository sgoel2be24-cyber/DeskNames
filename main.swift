import Cocoa
import SwiftUI
import ServiceManagement

// Private, read-only window-server calls: the only way to list desktops in order.
@_silgen_name("CGSMainConnectionID") func CGSMainConnectionID() -> Int32
@_silgen_name("CGSCopyManagedDisplaySpaces") func CGSCopyManagedDisplaySpaces(_ cid: Int32) -> Unmanaged<CFArray>?

struct Space: Identifiable, Equatable {
    let id: String        // stable key, survives reordering
    let number: Int?      // "Desktop N"; nil for full-screen apps
    let isCurrent: Bool
    var systemName: String { number.map { "Desktop \($0)" } ?? "Full-screen app" }
}
struct DisplaySpaces: Equatable { let display: String; let spaces: [Space] }

func readSpaces() -> [DisplaySpaces] {
    guard let raw = CGSCopyManagedDisplaySpaces(CGSMainConnectionID())?.takeRetainedValue() as? [[String: Any]] else { return [] }
    var n = 0
    return raw.map { d in
        let display = d["Display Identifier"] as? String ?? "Main"
        let current = (d["Current Space"] as? [String: Any])?["ManagedSpaceID"] as? Int
        let spaces = (d["Spaces"] as? [[String: Any]] ?? []).map { s -> Space in
            let isDesktop = (s["type"] as? Int ?? 0) == 0
            if isDesktop { n += 1 }
            let uuid = s["uuid"] as? String ?? ""
            return Space(id: uuid.isEmpty ? "first-\(display)" : uuid,
                         number: isDesktop ? n : nil,
                         isCurrent: s["ManagedSpaceID"] as? Int == current)
        }
        return DisplaySpaces(display: display, spaces: spaces)
    }
}

final class Store: ObservableObject {
    static let shared = Store()
    @Published var displays: [DisplaySpaces] = readSpaces()
    @Published var trusted = AXIsProcessTrusted()
    @Published var names = UserDefaults.standard.dictionary(forKey: "names") as? [String: String] ?? [:] {
        didSet { UserDefaults.standard.set(names, forKey: "names") }
    }
    var desktops: [Space] { displays.flatMap(\.spaces).filter { $0.number != nil } }

    func refresh() {
        let new = readSpaces()
        if new != displays { displays = new }
    }
    func customName(_ s: Space) -> String? {
        guard let n = names[s.id]?.trimmingCharacters(in: .whitespacesAndNewlines), !n.isEmpty else { return nil }
        return n
    }
    func name(_ s: Space) -> String { customName(s) ?? s.systemName }
}

// MARK: - Mission Control overlay

struct Label: Equatable { let rect: CGRect; let text: String; let current: Bool; let compact: Bool }   // rect: global, top-left origin

final class OverlayView: NSView {
    var labels: [Label] = [] { didSet { if labels != oldValue { needsDisplay = true } } }
    override var isFlipped: Bool { true }

    private func capsule(_ r: CGRect, _ fill: NSColor, stroke: NSColor? = nil) {
        fill.setFill()
        NSBezierPath(roundedRect: r, xRadius: r.height / 2, yRadius: r.height / 2).fill()
        if let stroke {
            stroke.setStroke()
            let i = r.insetBy(dx: 0.25, dy: 0.25)
            let p = NSBezierPath(roundedRect: i, xRadius: i.height / 2, yRadius: i.height / 2)
            p.lineWidth = 0.5; p.stroke()
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let base = NSColor(white: dark ? 0.15 : 0.95, alpha: 1)
        let edge = dark ? NSColor(white: 1, alpha: 0.12) : NSColor(white: 0, alpha: 0.10)
        let selected = NSColor(white: dark ? 0.36 : 0.80, alpha: 1)

        // Neighbouring text-only labels share one bar; a full-screen app between them splits it.
        var runs: [CGRect] = []
        for l in labels {
            if l.compact, let last = runs.last, l.rect.minX - last.maxX < 3 { runs[runs.count - 1] = last.union(l.rect) }
            else { runs.append(l.rect) }
        }
        for r in runs { capsule(r, base, stroke: edge) }

        for l in labels {
            if l.compact && l.current { capsule(l.rect.insetBy(dx: 3, dy: 3), selected) }
            let p = NSMutableParagraphStyle(); p.alignment = .center; p.lineBreakMode = .byTruncatingTail
            let color = dark ? NSColor.white : NSColor.black
            let s = NSAttributedString(string: l.text, attributes: [
                .font: NSFont.systemFont(ofSize: 13, weight: l.current ? .semibold : .regular), .paragraphStyle: p,
                .foregroundColor: color.withAlphaComponent(l.current ? 1 : 0.85)])
            let h = ceil(s.size().height)
            s.draw(with: CGRect(x: l.rect.minX + 8, y: l.rect.midY - h / 2, width: l.rect.width - 16, height: h),
                   options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        }
    }
}

final class Overlay {
    private var windows: [CGDirectDisplayID: NSWindow] = [:]
    private var timer: Timer?
    private var observer: AXObserver?
    private var dockPID: pid_t = 0
    private var dock: AXUIElement?
    private var active = false
    private var lastLog = ""

    func start() { schedule(0.3) }

    private func schedule(_ t: TimeInterval) {
        timer?.invalidate()
        let new = Timer(timeInterval: t, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(new, forMode: .common)
        timer = new
    }

    private func attr(_ e: AXUIElement, _ k: String) -> AnyObject? {
        var v: AnyObject?
        return AXUIElementCopyAttributeValue(e, k as CFString, &v) == .success ? v : nil
    }
    private func kids(_ e: AXUIElement) -> [AXUIElement] {
        for k in ["AXChildren", "AXVisibleChildren", "AXContents", "AXWindows"] {
            if let c = attr(e, k) as? [AXUIElement], !c.isEmpty { return c }
        }
        return []
    }
    /// macOS 27 draws the desktop strip in WindowManager; earlier versions draw it in the Dock.
    private func windowManager() -> AXUIElement? {
        guard let info = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]],
              let pid = info.first(where: { $0["kCGWindowOwnerName"] as? String == "WindowManager" })?["kCGWindowOwnerPID"] as? pid_t
        else { return nil }
        let el = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(el, 0.25)
        return el
    }
    private func ident(_ e: AXUIElement) -> String { attr(e, "AXIdentifier") as? String ?? "" }
    private func frame(_ e: AXUIElement) -> CGRect? {
        var r = CGRect.zero
        if let f = attr(e, "AXFrame"), CFGetTypeID(f) == AXValueGetTypeID(), AXValueGetValue(f as! AXValue, .cgRect, &r) { return r }
        // Not every Mission Control element offers AXFrame.
        guard let p = attr(e, "AXPosition"), CFGetTypeID(p) == AXValueGetTypeID(),
              let z = attr(e, "AXSize"), CFGetTypeID(z) == AXValueGetTypeID(),
              AXValueGetValue(p as! AXValue, .cgPoint, &r.origin), AXValueGetValue(z as! AXValue, .cgSize, &r.size) else { return nil }
        return r
    }
    /// One on-screen element for a desktop: its number, or its position in the list if it has no readable number.
    private struct Hit { let el: AXUIElement; let number: Int?; let index: Int?; let isText: Bool }
    private var hits: [Hit] = []
    private var bars: [AXUIElement] = []
    private var lastScan = Date.distantPast

    private func attributeNames(_ e: AXUIElement) -> String {
        guard UserDefaults.standard.bool(forKey: "debugLog") else { return "" }
        var n: CFArray?
        let r = AXUIElementCopyAttributeNames(e, &n)
        return r == .success ? (n as? [String] ?? []).joined(separator: ",") : "error \(r.rawValue)"
    }
    private func desktopNumber(_ e: AXUIElement) -> Int? {
        for k in ["AXTitle", "AXDescription", "AXValue"] {
            if let t = attr(e, k) as? String, let m = t.firstMatch(of: /^(?:.* )?Desktop (\d+)(?:,.*)?$/) { return Int(m.1) }
        }
        return nil
    }
    private func scan(_ e: AXUIElement, depth: Int, inSpaces: Bool, index: Int, found: inout [Hit], tree: inout String) {
        let id = ident(e), role = attr(e, "AXRole") as? String ?? ""
        let number = desktopNumber(e)
        // Other titles can be private window names, so they are never logged.
        tree += String(repeating: "  ", count: depth) + "\(role) \(id) n=\(number.map(String.init) ?? "-") \(frame(e).map { "\($0)" } ?? "no frame") attrs=\(attributeNames(e))\n"
        if id == "mc.spaces" { bars.append(e) }
        if id == "mc.windows" || depth > 9 { return }
        if number != nil || (inSpaces && role == "AXButton") {
            found.append(Hit(el: e, number: number, index: inSpaces ? index : nil, isText: role == "AXStaticText"))
        }
        for (i, c) in kids(e).enumerated() {
            scan(c, depth: depth + 1, inSpaces: id.hasSuffix("spaces.list"), index: i, found: &found, tree: &tree)
        }
    }

    private func attachToDock() {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first else { dock = nil; return }
        if app.processIdentifier == dockPID, dock != nil { return }
        dockPID = app.processIdentifier
        let el = AXUIElementCreateApplication(dockPID)
        AXUIElementSetMessagingTimeout(el, 0.25)
        dock = el
        // Wakes us the instant Mission Control opens; the slow timer is a fallback.
        var o: AXObserver?
        AXObserverCreate(dockPID, { _, _, _, ctx in
            Unmanaged<Overlay>.fromOpaque(ctx!).takeUnretainedValue().tick()
        }, &o)
        if let o {
            for n in ["AXExposeShowAllWindows", "AXExposeShowFrontWindows", "AXExposeExit"] {
                AXObserverAddNotification(o, el, n as CFString, Unmanaged.passUnretained(self).toOpaque())
            }
            CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(o), .commonModes)
        }
        observer = o
    }

    private func tick() {
        let store = Store.shared
        let t = AXIsProcessTrusted()
        if t != store.trusted { store.trusted = t }
        guard t else { dock = nil; hide(); return }
        attachToDock()
        guard let dock, let mc = kids(dock).first(where: { ident($0) == "mc" }) else {
            if active { active = false; hits = []; lastScan = .distantPast; hide(); schedule(0.3) }
            return
        }
        if !active { active = true; schedule(1.0 / 30) }
        store.refresh()

        let primaryHeight = CGDisplayBounds(CGMainDisplayID()).height
        var log = ""
        if hits.isEmpty || Date().timeIntervalSince(lastScan) > 0.25 {
            var found: [Hit] = []
            bars = []
            scan(mc, depth: 0, inSpaces: false, index: 0, found: &found, tree: &log)
            if found.isEmpty, let wm = windowManager() { scan(wm, depth: 0, inSpaces: false, index: 0, found: &found, tree: &log) }
            hits = found; lastScan = Date()
        }
        let placed = hits.compactMap { h in frame(h.el).flatMap { $0.width > 1 && $0.height > 1 ? (h, $0) : nil } }
        for screen in NSScreen.screens {
            guard let did = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else { continue }
            let bounds = CGDisplayBounds(did)
            let uuid = CGDisplayCreateUUIDFromDisplayID(did).map { CFUUIDCreateString(nil, $0.takeRetainedValue()) as String }
            let own = (store.displays.first { $0.display == uuid } ?? store.displays.first)?.spaces ?? []
            var best: [String: (CGRect, Space, Bool)] = [:]
            for (h, f) in placed where bounds.contains(CGPoint(x: f.midX, y: f.midY)) {
                let space = h.number.flatMap { n in store.desktops.first { $0.number == n } }
                    ?? h.index.flatMap { own.indices.contains($0) ? own[$0] : nil }
                guard let space else { continue }
                // A real text element is exactly where the label is, so it beats the thumbnail.
                if let b = best[space.id], b.2 || !h.isText { continue }
                best[space.id] = (f, space, h.isText)
            }
            let bar = bars.compactMap(frame).first { bounds.contains(CGPoint(x: $0.midX, y: $0.midY)) }
            let labels = layout(best.values.map { ($0.0, $0.1) }.sorted { $0.0.minX < $1.0.minX },
                                bar: bar, screenMidX: bounds.midX)
            if !log.isEmpty { log += "labels: \(labels.map { "\($0.rect)" })\n" }
            let w = window(for: did, bounds: bounds, primaryHeight: primaryHeight)
            (w.contentView as! OverlayView).labels = labels.map {
                Label(rect: $0.rect.offsetBy(dx: -bounds.minX, dy: -bounds.minY), text: $0.text, current: $0.current, compact: $0.compact)
            }
            w.orderFrontRegardless()
        }
        if UserDefaults.standard.bool(forKey: "debugLog"), !log.isEmpty, log != lastLog {
            lastLog = log
            let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/DeskNames.log")
            let old = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
            try? (old.suffix(20000) + "---\n" + log).write(to: url, atomically: true, encoding: .utf8)
        }
    }

    /// The strip has two forms: small text-only labels, and (pointer at the top) thumbnails with labels beneath.
    /// macOS reports thumbnail-sized frames for both, so in the text-only form the frames overlap.
    func layout(_ items: [(CGRect, Space)], bar: CGRect?, screenMidX: CGFloat) -> [Label] {
        guard let first = items.first?.0, items.contains(where: { Store.shared.customName($0.1) != nil }) else { return [] }
        let mids = items.map(\.0.midX).sorted()
        let pitch = zip(mids.dropFirst(), mids).map { $0 - $1 }.filter { $0 > 1 }.min()
        let compact = pitch.map { $0 < first.width * 0.9 } ?? (bar.map { $0.height < first.height - 10 } ?? false)
        // macOS 27 reports each frame's centre as its origin; earlier versions report the corner.
        // The strip is always centred on screen, so that tells us which one we were given.
        let left = items.map(\.0.minX).reduce(0, +) / CGFloat(items.count)
        let middle = mids.reduce(0, +) / CGFloat(items.count)
        let originIsCentre = abs(left - screenMidX) < abs(middle - screenMidX)
        // Fine adjustment in points, settable with `defaults write` without rebuilding.
        let nudge = UserDefaults.standard.double(forKey: "nudgeY")
        let nudgeX = UserDefaults.standard.double(forKey: "nudgeX")
        let centers = items.map { (originIsCentre ? $0.0.minX : $0.0.midX) + nudgeX }

        return items.enumerated().compactMap { i, item in
            let (f, s) = item
            guard s.number != nil else { return nil }
            let c = centers[i], name = Store.shared.name(s)
            // The label sits 11 points above the bottom of its frame in both forms.
            let y = (originIsCentre ? f.minY + f.height / 2 : f.maxY) - 11 + nudge
            if compact {
                // Cells meet halfway between neighbours, so nothing underneath shows through.
                let half = (pitch ?? 90) / 2
                let l = i > 0 ? (centers[i - 1] + c) / 2 : c - half
                let r = i < centers.count - 1 ? (c + centers[i + 1]) / 2 : c + half
                return Label(rect: CGRect(x: l, y: y - 15, width: r - l, height: 30), text: name, current: s.isCurrent, compact: true)
            }
            guard Store.shared.customName(s) != nil else { return nil }
            let font: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13, weight: .semibold)]
            let need = max((name as NSString).size(withAttributes: font).width, (s.systemName as NSString).size(withAttributes: font).width) + 24
            let width = min(need, max((pitch ?? 200) - 6, 60))
            return Label(rect: CGRect(x: c - width / 2, y: y - 9.5, width: width, height: 19), text: name, current: s.isCurrent, compact: false)
        }
    }

    private func hide() { for w in windows.values { w.orderOut(nil) } }

    private func window(for id: CGDirectDisplayID, bounds: CGRect, primaryHeight: CGFloat) -> NSWindow {
        let h: CGFloat = 320
        let r = NSRect(x: bounds.minX, y: primaryHeight - bounds.minY - h, width: bounds.width, height: h)
        if let w = windows[id] { if w.frame != r { w.setFrame(r, display: true) }; return w }
        let w = NSWindow(contentRect: r, styleMask: .borderless, backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.isOpaque = false; w.backgroundColor = .clear; w.hasShadow = false
        w.ignoresMouseEvents = true
        w.animationBehavior = .none
        w.level = .screenSaver
        w.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        w.contentView = OverlayView()
        windows[id] = w
        return w
    }
}

// MARK: - Rename window

struct RenameView: View {
    @ObservedObject var store = Store.shared
    @State private var login = SMAppService.mainApp.status == .enabled

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if !store.trusted {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Allow Accessibility to show names in Mission Control").font(.headline)
                    Text("Turn on DeskNames in System Settings. It is only used to find where the desktop labels are.")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Button("Open System Settings") { requestAccess() }
                }
                .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
            }
            ForEach(store.desktops) { s in
                HStack {
                    Text(s.systemName).frame(width: 90, alignment: .leading)
                        .fontWeight(s.isCurrent ? .semibold : .regular)
                    TextField(s.systemName, text: Binding(
                        get: { store.names[s.id] ?? "" },
                        set: { store.names[s.id] = $0.isEmpty ? nil : $0 }))
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel("Name for \(s.systemName)")
                }
            }
            Text("Names save as you type. Leave one empty to use the original.")
                .font(.callout).foregroundStyle(.secondary)
            Toggle("Open DeskNames at login", isOn: $login).onChange(of: login) { _, on in
                do { if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } }
                catch { NSLog("Login item: \(error)") }
                let actual = SMAppService.mainApp.status == .enabled
                if actual != login { login = actual }
            }
        }
        .padding(20).frame(width: 380)
    }
}

func requestAccess() {
    _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let overlay = Overlay()
    var item: NSStatusItem!
    var window: NSWindow?

    func applicationDidFinishLaunching(_ n: Notification) {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu(); menu.delegate = self; item.menu = menu
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { _ in Store.shared.refresh() }

        // Lets Cmd-C/V/A/Z work in the text fields of a menu-bar-only app.
        let main = NSMenu(), edit = NSMenuItem(), sub = NSMenu(title: "Edit")
        for (t, a, k) in [("Undo", "undo:", "z"), ("Cut", "cut:", "x"), ("Copy", "copy:", "c"), ("Paste", "paste:", "v"), ("Select All", "selectAll:", "a"), ("Close", "performClose:", "w")] {
            sub.addItem(withTitle: t, action: Selector((a)), keyEquivalent: k)
        }
        edit.submenu = sub; main.addItem(edit); NSApp.mainMenu = main

        setIcon()
        overlay.start()
        if Store.shared.names.isEmpty || !Store.shared.trusted { showWindow() }
    }
    func applicationShouldHandleReopen(_ a: NSApplication, hasVisibleWindows: Bool) -> Bool { showWindow(); return false }

    func setIcon() {
        let i = NSImage(systemSymbolName: "rectangle.3.group", accessibilityDescription: "DeskNames")
        i?.isTemplate = true
        item.button?.image = i
    }
    func menuNeedsUpdate(_ menu: NSMenu) {
        Store.shared.refresh()
        menu.removeAllItems()
        for s in Store.shared.desktops {
            let custom = Store.shared.customName(s)
            let i = NSMenuItem(title: "\(s.number!). \(custom ?? s.systemName)", action: #selector(showWindow), keyEquivalent: "")
            i.target = self; i.state = s.isCurrent ? .on : .off
            menu.addItem(i)
        }
        menu.addItem(.separator())
        let r = NSMenuItem(title: "Rename Desktops…", action: #selector(showWindow), keyEquivalent: ""); r.target = self
        menu.addItem(r)
        menu.addItem(NSMenuItem(title: "Quit DeskNames", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }
    @objc func showWindow() {
        Store.shared.refresh()
        if window == nil {
            let c = NSHostingController(rootView: RenameView())
            c.sizingOptions = .preferredContentSize
            let w = NSWindow(contentViewController: c)
            w.title = "Rename Desktops"; w.styleMask = [.titled, .closable]
            w.isReleasedWhenClosed = false
            w.collectionBehavior = .moveToActiveSpace
            w.center(); window = w
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

if CommandLine.arguments.contains("--list") {
    for s in readSpaces().flatMap(\.spaces) { print(s.systemName, s.id, s.isCurrent ? "(current)" : "") }
    exit(0)
}
let delegate = AppDelegate()
NSApplication.shared.delegate = delegate
NSApp.setActivationPolicy(.accessory)
NSApp.run()
