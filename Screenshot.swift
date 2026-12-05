// AllTab – Screenshot tool (Lightshot-style)
// Kısayol → ekran dondurulur → sürükleyerek alan seç → kırmızı çerçeve / ok / kalem ile işaretle
// ⌘C kopyala, ⌘S kaydet, ⌘Z geri al, Enter kopyala, Esc iptal.

import AppKit
import Carbon.HIToolbox
import ScreenCaptureKit

// MARK: - Kısayol ayarı

enum ShotHotkey {
    static var enabled: Bool {
        get { UserDefaults.standard.object(forKey: "shotEnabled") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "shotEnabled") }
    }
    /// Varsayılan: keycode 33 (Türkçe Q'da Ğ, ABD'de [) + ⌘
    static var keyCode: Int64 {
        get { UserDefaults.standard.object(forKey: "shotKey") as? Int64 ?? 33 }
        set { UserDefaults.standard.set(newValue, forKey: "shotKey") }
    }
    static var modifiers: UInt64 {
        get { UserDefaults.standard.object(forKey: "shotMods") as? UInt64 ?? CGEventFlags.maskCommand.rawValue }
        set { UserDefaults.standard.set(newValue, forKey: "shotMods") }
    }
    /// Ayarlar penceresinde "Değiştir" basılınca true olur, sonraki tuş kombinasyonu kaydedilir.
    static var recording = false
    static let changed = Notification.Name("alltab.shotHotkeyChanged")

    static let modMask: CGEventFlags = [.maskCommand, .maskAlternate, .maskControl, .maskShift]

    static func matches(_ key: Int64, _ flags: CGEventFlags) -> Bool {
        key == keyCode && flags.intersection(modMask).rawValue == modifiers
    }

    /// Kayıt modunda gelen tuşu kaydeder. En az bir değiştirici (⌘⌥⌃) gerekir, Esc iptal eder.
    static func record(_ key: Int64, _ flags: CGEventFlags) {
        if key != 53 { // Esc değilse
            let mods = flags.intersection(modMask)
            guard !mods.intersection([.maskCommand, .maskAlternate, .maskControl]).isEmpty else { return }
            keyCode = key
            modifiers = mods.rawValue
        }
        recording = false
        NotificationCenter.default.post(name: changed, object: nil)
    }

    static var display: String {
        let f = CGEventFlags(rawValue: modifiers)
        var s = ""
        if f.contains(.maskControl) { s += "⌃" }
        if f.contains(.maskAlternate) { s += "⌥" }
        if f.contains(.maskShift) { s += "⇧" }
        if f.contains(.maskCommand) { s += "⌘" }
        return s + keyName(UInt16(keyCode))
    }

    /// Geçerli klavye düzenine göre tuşun adı (Türkçe'de 33 → Ğ, ABD'de [).
    static func keyName(_ code: UInt16) -> String {
        let special: [UInt16: String] = [36: "↩", 48: "⇥", 49: "Space", 51: "⌫", 53: "⎋", 123: "←", 124: "→", 125: "↓", 126: "↑",
                                         122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6", 98: "F7", 100: "F8",
                                         101: "F9", 109: "F10", 103: "F11", 111: "F12"]
        if let s = special[code] { return s }
        guard let src = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let ptr = TISGetInputSourceProperty(src, kTISPropertyUnicodeKeyLayoutData) else { return "#\(code)" }
        let data = unsafeBitCast(ptr, to: CFData.self) as Data
        var chars = [UniChar](repeating: 0, count: 4)
        var len = 0
        var dead: UInt32 = 0
        let err = data.withUnsafeBytes { raw -> OSStatus in
            let layout = raw.bindMemory(to: UCKeyboardLayout.self).baseAddress!
            return UCKeyTranslate(layout, code, UInt16(kUCKeyActionDisplay), 0, UInt32(LMGetKbdType()),
                                  UInt32(kUCKeyTranslateNoDeadKeysBit), &dead, 4, &len, &chars)
        }
        guard err == noErr, len > 0 else { return "#\(code)" }
        return String(utf16CodeUnits: chars, count: len).uppercased(with: Locale(identifier: "tr"))
    }
}

// MARK: - İşaretler

enum Mark {
    case rect(CGRect)
    case arrow(CGPoint, CGPoint)
    case pen([CGPoint])

    static let color = CGColor(red: 0.95, green: 0.18, blue: 0.18, alpha: 1)
    static let width: CGFloat = 3

    func draw(in ctx: CGContext) {
        ctx.saveGState()
        ctx.setStrokeColor(Mark.color)
        ctx.setFillColor(Mark.color)
        ctx.setLineWidth(Mark.width)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        switch self {
        case .rect(let r):
            ctx.addPath(CGPath(roundedRect: r.standardized, cornerWidth: 2, cornerHeight: 2, transform: nil))
            ctx.strokePath()
        case .arrow(let a, let b):
            ctx.move(to: a); ctx.addLine(to: b); ctx.strokePath()
            let ang = atan2(b.y - a.y, b.x - a.x)
            let len: CGFloat = 14, spread: CGFloat = .pi / 7
            ctx.move(to: b)
            ctx.addLine(to: CGPoint(x: b.x - len * cos(ang - spread), y: b.y - len * sin(ang - spread)))
            ctx.addLine(to: CGPoint(x: b.x - len * cos(ang + spread), y: b.y - len * sin(ang + spread)))
            ctx.closePath(); ctx.fillPath()
        case .pen(let pts):
            guard let f = pts.first else { break }
            ctx.move(to: f)
            for p in pts.dropFirst() { ctx.addLine(to: p) }
            ctx.strokePath()
        }
        ctx.restoreGState()
    }
}

enum Tool: Int { case rect, arrow, pen, move }

extension Mark {
    /// The same mark shifted by (dx, dy), used when the selection is moved.
    func translated(_ dx: CGFloat, _ dy: CGFloat) -> Mark {
        func t(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x + dx, y: p.y + dy) }
        switch self {
        case .rect(let r): return .rect(r.offsetBy(dx: dx, dy: dy))
        case .arrow(let a, let b): return .arrow(t(a), t(b))
        case .pen(let pts): return .pen(pts.map(t))
        }
    }
}

// MARK: - Kaplama penceresi

final class ShotWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

final class ShotView: NSView {
    let image: CGImage
    let scale: CGFloat
    var selection: CGRect?
    var marks: [Mark] = []
    var tool: Tool = .rect
    var onDone: (() -> Void)?

    private var dragStart: CGPoint?
    private var live: Mark?
    private var selecting = false
    private var moving = false
    private var spaceDown = false
    private let toolbar = NSVisualEffectView()
    private let tools = NSSegmentedControl(labels: [L.t("▭ Rectangle", "▭ Çerçeve"), L.t("→ Arrow", "→ Ok"), L.t("✎ Pen", "✎ Kalem"), L.t("✥ Move", "✥ Taşı")], trackingMode: .selectOne, target: nil, action: nil)
    private let sizeLabel = NSTextField(labelWithString: "")

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    init(image: CGImage, scale: CGFloat, frame: CGRect) {
        self.image = image
        self.scale = scale
        super.init(frame: frame)
        wantsLayer = true
        buildToolbar()
        sizeLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        sizeLabel.textColor = .white
        sizeLabel.backgroundColor = NSColor.black.withAlphaComponent(0.6)
        sizeLabel.drawsBackground = true
        sizeLabel.isHidden = true
        addSubview(sizeLabel)
    }
    required init?(coder: NSCoder) { fatalError() }

    private func buildToolbar() {
        toolbar.material = .hudWindow
        toolbar.state = .active
        toolbar.appearance = NSAppearance(named: .darkAqua)
        toolbar.wantsLayer = true
        toolbar.layer?.cornerRadius = 8
        toolbar.isHidden = true
        tools.selectedSegment = 0
        tools.target = self; tools.action = #selector(toolChanged)
        let undo = NSButton(title: L.t("↶ Undo", "↶ Geri Al"), target: self, action: #selector(undo))
        let copy = NSButton(title: L.t("Copy ⌘C", "Kopyala ⌘C"), target: self, action: #selector(copyAndClose))
        let save = NSButton(title: L.t("Save ⌘S", "Kaydet ⌘S"), target: self, action: #selector(saveAndClose))
        let cancel = NSButton(title: L.t("Cancel", "İptal"), target: self, action: #selector(cancel))
        copy.keyEquivalent = "\r"
        let stack = NSStackView(views: [tools, undo, NSBox.separatorBox(), copy, save, cancel])
        stack.orientation = .horizontal
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 10)
        stack.translatesAutoresizingMaskIntoConstraints = false
        toolbar.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: toolbar.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: toolbar.trailingAnchor),
            stack.topAnchor.constraint(equalTo: toolbar.topAnchor),
            stack.bottomAnchor.constraint(equalTo: toolbar.bottomAnchor),
        ])
        addSubview(toolbar)
    }

    // MARK: Çizim

    override func draw(_ dirty: NSRect) {
        let ctx = NSGraphicsContext.current!.cgContext
        // The frozen screen itself is the contents of the layer behind this view (see ScreenshotTool.present),
        // so a mouse move no longer redraws the whole full-resolution image on the main thread.

        // Seçim dışını karart
        ctx.setFillColor(CGColor(gray: 0, alpha: 0.45))
        if let sel = selection?.standardized {
            ctx.addRect(bounds); ctx.addRect(sel)
            ctx.fillPath(using: .evenOdd)
            ctx.setStrokeColor(CGColor(gray: 1, alpha: 0.9))
            ctx.setLineWidth(1)
            ctx.stroke(sel.insetBy(dx: -0.5, dy: -0.5))
            ctx.saveGState()
            ctx.clip(to: sel)
            for m in marks { m.draw(in: ctx) }
            live?.draw(in: ctx)
            ctx.restoreGState()
        } else {
            ctx.fill(bounds)
        }
    }

    private func layoutChrome() {
        guard let sel = selection?.standardized, !selecting else {
            toolbar.isHidden = true
            if let sel = selection?.standardized, selecting { updateSizeLabel(sel) } else { sizeLabel.isHidden = true }
            return
        }
        updateSizeLabel(sel)
        toolbar.isHidden = false
        toolbar.layoutSubtreeIfNeeded()
        let size = toolbar.fittingSize
        var x = sel.midX - size.width / 2
        x = max(8, min(x, bounds.width - size.width - 8))
        var y = sel.maxY + 8
        if y + size.height > bounds.height - 8 { y = sel.minY - size.height - 8 }
        if y < 8 { y = sel.maxY - size.height - 8 }
        toolbar.frame = CGRect(x: x, y: y, width: size.width, height: size.height)
    }

    private func updateSizeLabel(_ sel: CGRect) {
        sizeLabel.stringValue = " \(Int(sel.width * scale)) × \(Int(sel.height * scale)) "
        sizeLabel.sizeToFit()
        var y = sel.minY - sizeLabel.frame.height - 4
        if y < 4 { y = sel.minY + 4 }
        sizeLabel.frame.origin = CGPoint(x: max(4, sel.minX), y: y)
        sizeLabel.isHidden = false
    }

    // MARK: Fare

    override func mouseDown(with e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        if let sel = selection?.standardized, sel.contains(p), tool == .move || spaceDown {
            // Seçimi taşı (Taşı aracı ya da Space basılı)
            moving = true
            dragStart = p
            NSCursor.closedHand.set()
        } else if let sel = selection?.standardized, sel.contains(p), tool != .move {
            // Seçim içinde: işaret çiz
            dragStart = p
            switch tool {
            case .rect: live = .rect(CGRect(origin: p, size: .zero))
            case .arrow: live = .arrow(p, p)
            case .pen: live = .pen([p])
            case .move: break
            }
        } else {
            // Yeni seçim
            selection = CGRect(origin: p, size: .zero)
            marks = []
            selecting = true
            dragStart = p
            toolbar.isHidden = true
        }
        needsDisplay = true
    }

    override func mouseDragged(with e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        guard let s = dragStart else { return }
        if moving {
            move(by: CGPoint(x: p.x - s.x, y: p.y - s.y))
            dragStart = p
        } else if selecting {
            selection = CGRect(x: s.x, y: s.y, width: p.x - s.x, height: p.y - s.y)
            if let sel = selection?.standardized { updateSizeLabel(sel) }
        } else if let l = live {
            switch l {
            case .rect: live = .rect(CGRect(x: s.x, y: s.y, width: p.x - s.x, height: p.y - s.y))
            case .arrow: live = .arrow(s, p)
            case .pen(var pts): pts.append(p); live = .pen(pts)
            }
        }
        needsDisplay = true
    }

    /// Moves the selection together with its marks, keeping it fully on screen.
    private func move(by d: CGPoint) {
        guard let sel = selection?.standardized else { return }
        let dx = min(max(d.x, -sel.minX), bounds.width - sel.maxX)
        let dy = min(max(d.y, -sel.minY), bounds.height - sel.maxY)
        guard dx != 0 || dy != 0 else { return }
        selection = sel.offsetBy(dx: dx, dy: dy)
        marks = marks.map { $0.translated(dx, dy) }
        layoutChrome()
        needsDisplay = true
    }

    override func mouseUp(with e: NSEvent) {
        if moving {
            moving = false
            NSCursor.arrow.set()
        } else if selecting {
            selecting = false
            if let sel = selection?.standardized, sel.width < 4 || sel.height < 4 { selection = nil }
            else { selection = selection?.standardized }
        } else if let l = live {
            marks.append(l)
            live = nil
        }
        dragStart = nil
        layoutChrome()
        needsDisplay = true
    }

    // MARK: Klavye

    override func keyDown(with e: NSEvent) {
        let cmd = e.modifierFlags.contains(.command)
        switch (e.keyCode, cmd) {
        case (53, _): cancel()                                   // Esc
        case (36, _), (76, _): copyAndClose()                    // Enter
        case (8, true): copyAndClose()                           // ⌘C
        case (1, true): saveAndClose()                           // ⌘S
        case (6, true): undo()                                   // ⌘Z
        case (18, false): tools.selectedSegment = 0; toolChanged() // 1
        case (19, false): tools.selectedSegment = 1; toolChanged() // 2
        case (20, false): tools.selectedSegment = 2; toolChanged() // 3
        case (21, false): tools.selectedSegment = 3; toolChanged() // 4
        case (49, _): spaceDown = true                            // Space: hold to move the selection
        case (123, _), (124, _), (125, _), (126, _):              // arrows nudge the selection (Shift = 10 px)
            let n: CGFloat = e.modifierFlags.contains(.shift) ? 10 : 1
            move(by: CGPoint(x: e.keyCode == 123 ? -n : e.keyCode == 124 ? n : 0,
                             y: e.keyCode == 126 ? -n : e.keyCode == 125 ? n : 0))
        default: break
        }
    }

    override func keyUp(with e: NSEvent) { if e.keyCode == 49 { spaceDown = false } }

    @objc private func toolChanged() { tool = Tool(rawValue: tools.selectedSegment) ?? .rect }
    @objc private func undo() { _ = marks.popLast(); needsDisplay = true }
    @objc private func cancel() { done() }

    /// Closes the overlay once; a second Esc or a late click does nothing.
    private func done() { let d = onDone; onDone = nil; d?() }

    // MARK: Çıktı

    /// Seçili alanı işaretlerle birlikte, ekranın gerçek piksel çözünürlüğünde üretir.
    func render() -> CGImage? {
        guard let sel = selection?.standardized else { return nil }
        let px = CGRect(x: sel.minX * scale, y: sel.minY * scale, width: sel.width * scale, height: sel.height * scale).integral
        guard let crop = image.cropping(to: px),
              let ctx = CGContext(data: nil, width: Int(px.width), height: Int(px.height), bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue)
        else { return nil }
        ctx.draw(crop, in: CGRect(x: 0, y: 0, width: px.width, height: px.height))
        // Görünüm (üst-sol, nokta) → çıktı (alt-sol, piksel)
        ctx.translateBy(x: 0, y: px.height)
        ctx.scaleBy(x: scale, y: -scale)
        ctx.translateBy(x: -sel.minX, y: -sel.minY)
        ctx.clip(to: sel)
        for m in marks { m.draw(in: ctx) }
        return ctx.makeImage()
    }

    private func pngData() -> Data? {
        guard let img = render() else { return nil }
        let rep = NSBitmapImageRep(cgImage: img)
        rep.size = NSSize(width: CGFloat(img.width) / scale, height: CGFloat(img.height) / scale)
        return rep.representation(using: .png, properties: [:])
    }

    @objc func copyAndClose() {
        guard let img = render() else { cancel(); return }
        let pb = NSPasteboard.general
        pb.clearContents()
        let ns = NSImage(cgImage: img, size: NSSize(width: CGFloat(img.width) / scale, height: CGFloat(img.height) / scale))
        pb.writeObjects([ns])
        if let png = pngData() { pb.setData(png, forType: .png) }
        done()
    }

    @objc func saveAndClose() {
        guard let png = pngData() else { cancel(); return }
        let done = onDone
        onDone = nil
        window?.orderOut(nil)
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        let df = DateFormatter(); df.dateFormat = "yyyy-MM-dd HH.mm.ss"
        panel.nameFieldStringValue = L.t("Screenshot", "Ekran Görüntüsü") + " \(df.string(from: Date())).png"
        panel.canCreateDirectories = true
        NSApp.activate(ignoringOtherApps: true)
        panel.begin { resp in
            if resp == .OK, let url = panel.url { try? png.write(to: url) }
            done?()
        }
    }
}

extension NSBox {
    static func separatorBox() -> NSBox {
        let b = NSBox(); b.boxType = .separator
        b.widthAnchor.constraint(equalToConstant: 1).isActive = true
        b.heightAnchor.constraint(equalToConstant: 20).isActive = true
        return b
    }
}

// MARK: - Yakalama akışı

final class ScreenshotTool {
    private var window: ShotWindow?
    private var previousApp: NSRunningApplication?
    /// When the capture in flight started. The overlay opens only once the capture is back, so until then
    /// `window` is still nil. Without this a held shortcut (key repeat) started a second capture and opened
    /// a second overlay over the first, and the first one could never be closed: the screen looked frozen.
    private var captureStarted: TimeInterval?

    var isActive: Bool { window != nil || captureStarted != nil }

    /// Fare hangi ekrandaysa onu dondurur ve seçim kaplamasını açar.
    func start() {
        let now = ProcessInfo.processInfo.systemUptime
        if window != nil { return }
        // A capture that never answers must not lock the tool, so a pending one only counts for 3 s.
        if let t = captureStarted, now - t < 3 { dlog("shot: yakalama suruyor, tekrar istek atlandi"); return }
        guard Permissions.screenRecording else { Permissions.openScreenRecording(); return }
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main ?? NSScreen.screens[0]
        guard let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else { return }
        previousApp = NSWorkspace.shared.frontmostApplication
        captureStarted = now
        dlog("shot: yakalama basladi")
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { [weak self] content, _ in
            guard let display = content?.displays.first(where: { $0.displayID == displayID }) else {
                DispatchQueue.main.async { self?.captureStarted = nil }
                return
            }
            let scale = screen.backingScaleFactor
            let cfg = SCStreamConfiguration()
            cfg.width = Int(screen.frame.width * scale)
            cfg.height = Int(screen.frame.height * scale)
            cfg.showsCursor = false
            cfg.captureResolution = .best
            let filter = SCContentFilter(display: display, excludingWindows: [])
            SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg) { img, _ in
                DispatchQueue.main.async { self?.captured(img, scale: scale, on: screen) }
            }
        }
    }

    private func captured(_ img: CGImage?, scale: CGFloat, on screen: NSScreen) {
        captureStarted = nil
        guard let img else { dlog("shot: yakalama basarisiz"); return }
        // Never two overlays: a late capture (one that took over 3 s) is dropped.
        guard window == nil else { dlog("shot: kaplama zaten acik, ikincisi acilmadi"); return }
        present(img, scale: scale, on: screen)
    }

    /// Closes the open overlay (debug hook).
    func cancel() { finish(window) }

    private func present(_ img: CGImage, scale: CGFloat, on screen: NSScreen) {
        let w = ShotWindow(contentRect: screen.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        w.level = .screenSaver
        w.isOpaque = true
        w.backgroundColor = .black
        w.hasShadow = false
        w.isReleasedWhenClosed = false
        w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        w.acceptsMouseMovedEvents = true
        let frame = CGRect(origin: .zero, size: screen.frame.size)
        // The frozen screen is a layer's contents: shown once, not redrawn by the CPU on every mouse move.
        let frozen = NSView(frame: frame)
        frozen.wantsLayer = true
        frozen.layer?.contents = img
        frozen.layer?.contentsGravity = .resize
        let view = ShotView(image: img, scale: scale, frame: frame)
        view.autoresizingMask = [.width, .height]
        frozen.addSubview(view)
        view.onDone = { [weak self, weak w] in self?.finish(w) }
        w.contentView = frozen
        window = w
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
        w.makeFirstResponder(view)
        NSCursor.crosshair.push()
        dlog("shot: kaplama acildi")
    }

    /// Closes `w` itself rather than whatever `window` points to now, so an overlay can always be dismissed.
    private func finish(_ w: ShotWindow?) {
        guard let w else { return }
        w.orderOut(nil)
        NSCursor.pop()
        dlog("shot: kaplama kapandi")
        guard w === window else { return }
        window = nil
        // Odağı önceki uygulamaya geri ver (⌘V hemen çalışsın)
        previousApp?.activate(options: [])
        previousApp = nil
    }
}
