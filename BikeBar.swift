import AppKit
import QuartzCore
import ServiceManagement

// BikeBar — a tiny animated bicycle for the macOS menu bar.
// Left-click: ding the bell and pause/resume the animation.
// Right-click (or control-click): menu with Bicycle Style, Launch at Login, and Quit.
//
// Power notes: the animation is a short loop of frames rasterised lazily for
// the active bicycle style, display scale, and menu bar appearance, then handed
// directly to Core Animation (CAKeyframeAnimation with discrete keyframes and
// an explicit frame-rate range). Once committed, BikeBar itself wakes up ~0
// times/sec while animating — WindowServer swaps the pre-rendered frames on a
// single CALayer with no offscreen mask pass. The animation halves its rate in
// Low Power Mode and stops entirely whenever the bike is paused or can't be
// seen (display asleep, system asleep, screen locked, another user's session,
// or menu bar hidden in full screen). The bell sound is synthesized lazily on
// first click.

enum BikeStyle: String, CaseIterable {
    case classic = "classic"
    case road = "road"
    case mtb = "mtb"
    case aluminum = "aluminum"
    case frontLoadCargo = "frontLoadCargo"
    case longTailCargo = "longTailCargo"
    case tarranT1Pro = "tarranT1Pro"
    case univegaGranTurismo = "univegaGranTurismo"

    var displayName: String {
        switch self {
        case .classic: return "Classic"
        case .road: return "Road Bike"
        case .mtb: return "MTB"
        case .aluminum: return "Aluminum"
        case .frontLoadCargo: return "Front-Load Cargo"
        case .longTailCargo: return "Long-Tail Cargo"
        case .tarranT1Pro: return "Tarran T1 Pro"
        case .univegaGranTurismo: return "Univega Gran Turismo"
        }
    }

    static let graphicScale: CGFloat = 1.25
    static let displayHeight: CGFloat = 22

    var designSize: NSSize {
        switch self {
        case .classic, .road, .aluminum: return NSSize(width: 30, height: 18)
        case .mtb: return NSSize(width: 32, height: 18)
        case .longTailCargo: return NSSize(width: 36, height: 18)
        case .frontLoadCargo, .tarranT1Pro: return NSSize(width: 38, height: 18)
        case .univegaGranTurismo: return NSSize(width: 34, height: 18)
        }
    }

    var size: NSSize {
        NSSize(
            width: (designSize.width * Self.graphicScale).rounded(.up),
            height: Self.displayHeight
        )
    }

    /// The Tarran T1 Pro deploys its Dynamic Dualdrive landing gear when stopped.
    var hasLandingGear: Bool { self == .tarranT1Pro }

    /// Only front-load cargo bikes have a front cargo box for companions.
    var supportsCompanion: Bool {
        self == .frontLoadCargo || self == .tarranT1Pro
    }
}

enum BikeCompanion: String, CaseIterable {
    case none = "none"
    case dog = "dog"
    case cat = "cat"
    case dogAndCat = "dogAndCat"
    case kid = "kid"

    var displayName: String {
        switch self {
        case .none: return "None"
        case .dog: return "Dog"
        case .cat: return "Cat"
        case .dogAndCat: return "Dog & Cat"
        case .kid: return "Kid"
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private static let styleDefaultsKey = "BikeStyle"
    private static let companionDefaultsKey = "BikeCompanion"
    private static let pausedDefaultsKey = "BikePaused"

    private var statusItem: NSStatusItem!
    private var bikeStyle: BikeStyle = .classic
    private var companion: BikeCompanion = .none
    private let bikeView = BikeView(frame: NSRect(origin: .zero, size: BikeStyle.classic.size))
    private weak var observedWindow: NSWindow?

    private var paused = false          // toggled by clicking
    private var screensAwake = true     // displays are powered on
    private var systemAwake = true      // system is not sleeping
    private var sessionActive = true    // our login session is active
    private var screenLocked = false    // lock screen is not active

    // Synthesize audio and load CoreAudio/NSSound only if the user actually clicks.
    private var bellSound: NSSound?
    private var bellSoundStyle: BikeStyle?

    /// One loop = half a crank turn = one full wheel turn (the drawing repeats
    /// after that), so the loop is seamless. 40 frames at 20 FPS keeps the exact
    /// same 2-second wheel cadence as 16@8 FPS while giving 9° wheel steps
    /// (~1.4px/frame at 2x Retina) and dividing both 60 Hz and 120 Hz displays
    /// evenly with zero vsync judder.
    static let frameCount = 40
    private let framesPerSecond = 20.0
    private let lowPowerFramesPerSecond = 10.0

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let saved = UserDefaults.standard.string(forKey: Self.styleDefaultsKey),
           let restored = BikeStyle(rawValue: saved) {
            bikeStyle = restored
        }
        if let savedCompanion = UserDefaults.standard.string(forKey: Self.companionDefaultsKey),
           let restoredCompanion = BikeCompanion(rawValue: savedCompanion) {
            companion = restoredCompanion
        }
        paused = UserDefaults.standard.bool(forKey: Self.pausedDefaultsKey)

        // Fixed length for the chosen style so the menu bar never re-lays itself out while animating.
        statusItem = NSStatusBar.system.statusItem(withLength: bikeStyle.size.width + 10)
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(clicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.toolTip = paused ? "BikeBar — click to ding and resume" : "BikeBar — click to ding and pause"
            button.setAccessibilityLabel("BikeBar")
            bikeView.autoresizingMask = [.minXMargin, .maxXMargin, .minYMargin, .maxYMargin]
            bikeView.onWindowChanged = { [weak self] window in
                self?.observeOcclusion(of: window)
            }
            button.addSubview(bikeView)
            bikeView.setCompanion(companion)
            applyStyle(bikeStyle, persist: false)
            observeOcclusion(of: button.window)
        }

        // Stop animating when nobody can see it; halve the rate in Low Power Mode.
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self, selector: #selector(screensDidSleep),
                              name: NSWorkspace.screensDidSleepNotification, object: nil)
        workspace.addObserver(self, selector: #selector(screensDidWake),
                              name: NSWorkspace.screensDidWakeNotification, object: nil)
        workspace.addObserver(self, selector: #selector(systemWillSleep),
                              name: NSWorkspace.willSleepNotification, object: nil)
        workspace.addObserver(self, selector: #selector(systemDidWake),
                              name: NSWorkspace.didWakeNotification, object: nil)
        workspace.addObserver(self, selector: #selector(sessionDidResign),
                              name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        workspace.addObserver(self, selector: #selector(sessionDidBecomeActive),
                              name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)

        let distributed = DistributedNotificationCenter.default()
        distributed.addObserver(self, selector: #selector(screenDidLock),
                                name: Notification.Name("com.apple.screenIsLocked"), object: nil)
        distributed.addObserver(self, selector: #selector(screenDidUnlock),
                                name: Notification.Name("com.apple.screenIsUnlocked"), object: nil)

        NotificationCenter.default.addObserver(
            self, selector: #selector(conditionsChanged),
            name: .NSProcessInfoPowerStateDidChange, object: nil)
        workspace.addObserver(self, selector: #selector(conditionsChanged),
                              name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)

        updateAnimation()
    }

    // MARK: Style & Animation state

    private func applyStyle(_ style: BikeStyle, persist: Bool) {
        if bikeStyle != style {
            bellSound?.stop()
            bellSound = nil
            bellSoundStyle = nil
        }
        bikeStyle = style
        if persist {
            UserDefaults.standard.set(style.rawValue, forKey: Self.styleDefaultsKey)
        }

        let targetLength = style.size.width + 8
        statusItem.length = targetLength
        if let button = statusItem.button {
            let buttonHeight = button.bounds.height > 0 ? button.bounds.height : NSStatusBar.system.thickness
            bikeView.frame = NSRect(
                x: ((targetLength - style.size.width) / 2).rounded(),
                y: ((buttonHeight - style.size.height) / 2).rounded(),
                width: style.size.width,
                height: style.size.height
            )
        }
        bikeView.setStyle(style)
        updateAccessibility()
    }

    private var lowPowerMode: Bool {
        if #available(macOS 12.0, *) { return ProcessInfo.processInfo.isLowPowerModeEnabled }
        return false
    }

    /// True when the menu bar item is actually on screen.
    private var itemVisible: Bool {
        guard let window = statusItem.button?.window else { return true }
        return window.occlusionState.contains(.visible)
    }

    private func observeOcclusion(of window: NSWindow?) {
        guard window !== observedWindow else { return }
        let center = NotificationCenter.default
        if let old = observedWindow {
            center.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: old)
        }
        observedWindow = window
        if let window = window {
            center.addObserver(self, selector: #selector(conditionsChanged),
                               name: NSWindow.didChangeOcclusionStateNotification,
                               object: window)
        }
        updateAnimation()
    }

    private var reduceMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    private func updateAccessibility() {
        guard let button = statusItem?.button else { return }
        button.setAccessibilityLabel("BikeBar, \(bikeStyle.displayName)")
        button.setAccessibilityValue(paused ? "Paused" : (reduceMotion ? "Paused, Reduce Motion on" : "Animating"))
    }

    private func updateAnimation() {
        let shouldRun = !paused && !reduceMotion && screensAwake && systemAwake && sessionActive && !screenLocked && itemVisible
        let fps = lowPowerMode ? lowPowerFramesPerSecond : framesPerSecond
        bikeView.setAnimation(running: shouldRun, paused: paused || reduceMotion, framesPerSecond: fps)
        updateAccessibility()
    }

    @objc private func screensDidSleep() {
        DispatchQueue.main.async { self.screensAwake = false; self.updateAnimation() }
    }

    @objc private func screensDidWake() {
        DispatchQueue.main.async { self.screensAwake = true; self.updateAnimation() }
    }

    @objc private func systemWillSleep() {
        DispatchQueue.main.async { self.systemAwake = false; self.updateAnimation() }
    }

    @objc private func systemDidWake() {
        DispatchQueue.main.async { self.systemAwake = true; self.updateAnimation() }
    }

    @objc private func sessionDidResign() {
        DispatchQueue.main.async { self.sessionActive = false; self.updateAnimation() }
    }

    @objc private func sessionDidBecomeActive() {
        DispatchQueue.main.async { self.sessionActive = true; self.updateAnimation() }
    }

    @objc private func screenDidLock() {
        DispatchQueue.main.async { self.screenLocked = true; self.updateAnimation() }
    }

    @objc private func screenDidUnlock() {
        DispatchQueue.main.async { self.screenLocked = false; self.updateAnimation() }
    }

    @objc private func conditionsChanged() {
        DispatchQueue.main.async { self.updateAnimation() }
    }

    // MARK: Clicks & Menu

    @objc private func clicked(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent
        let isRightClick = event?.type == .rightMouseUp
            || event?.modifierFlags.contains(.control) == true
        if isRightClick {
            showMenu(from: sender)
            return
        }

        ding()
        paused.toggle()
        UserDefaults.standard.set(paused, forKey: Self.pausedDefaultsKey)
        sender.toolTip = paused
            ? "BikeBar — click to ding and resume"
            : "BikeBar — click to ding and pause"
        updateAnimation()
    }

    private func ding() {
        if bellSound == nil || bellSoundStyle != bikeStyle {
            bellSound = NSSound(data: makeBellWAV(for: bikeStyle))
            bellSoundStyle = bikeStyle
        }
        guard let bell = bellSound else { NSSound.beep(); return }
        bell.stop()
        bell.play()
    }

    private func showMenu(from button: NSStatusBarButton) {
        let menu = NSMenu()

        let styleMenu = NSMenu()
        for style in BikeStyle.allCases {
            let item = NSMenuItem(
                title: style.displayName,
                action: #selector(selectStyle(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = style.rawValue
            item.state = (style == bikeStyle) ? .on : .off
            styleMenu.addItem(item)
        }
        let styleRoot = NSMenuItem(title: "Bicycle Style", action: nil, keyEquivalent: "")
        styleRoot.submenu = styleMenu
        menu.addItem(styleRoot)

        if bikeStyle.supportsCompanion {
            let companionMenu = NSMenu()
            for option in BikeCompanion.allCases {
                let item = NSMenuItem(
                    title: option.displayName,
                    action: #selector(selectCompanion(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.representedObject = option.rawValue
                item.state = (option == companion) ? .on : .off
                companionMenu.addItem(item)
            }
            let companionRoot = NSMenuItem(title: "Companions", action: nil, keyEquivalent: "")
            companionRoot.submenu = companionMenu
            menu.addItem(companionRoot)
        } else {
            menu.autoenablesItems = false
            let disabledCompanion = NSMenuItem(
                title: "Companions (Front-Load Only)",
                action: nil,
                keyEquivalent: ""
            )
            disabledCompanion.isEnabled = false
            menu.addItem(disabledCompanion)
        }
        menu.addItem(.separator())

        if #available(macOS 13.0, *) {
            let status = SMAppService.mainApp.status
            let loginItem = NSMenuItem(
                title: status == .requiresApproval
                    ? "Launch at Login (Approve in Settings…)"
                    : "Launch at Login",
                action: #selector(toggleLaunchAtLogin(_:)),
                keyEquivalent: ""
            )
            loginItem.target = self
            loginItem.state = (status == .enabled) ? .on : .off
            menu.addItem(loginItem)
            menu.addItem(.separator())
        }

        let quit = NSMenuItem(title: "Quit BikeBar",
                              action: #selector(NSApplication.terminate(_:)),
                              keyEquivalent: "q")
        quit.target = NSApp
        menu.addItem(quit)
        menu.popUp(positioning: nil,
                   at: NSPoint(x: 0, y: button.bounds.height + 4),
                   in: button)
    }

    @objc private func selectStyle(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let style = BikeStyle(rawValue: raw),
              style != bikeStyle else { return }
        applyStyle(style, persist: true)
    }

    @objc private func selectCompanion(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let chosen = BikeCompanion(rawValue: raw),
              chosen != companion else { return }
        companion = chosen
        UserDefaults.standard.set(chosen.rawValue, forKey: Self.companionDefaultsKey)
        bikeView.setCompanion(chosen)
    }

    @available(macOS 13.0, *)
    @objc private func toggleLaunchAtLogin(_ sender: NSMenuItem) {
        let service = SMAppService.mainApp
        do {
            switch service.status {
            case .enabled:
                try service.unregister()
            case .requiresApproval:
                SMAppService.openSystemSettingsLoginItems()
            default:
                try service.register()
                if service.status == .requiresApproval {
                    SMAppService.openSystemSettingsLoginItems()
                }
            }
        } catch {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = "Couldn't Update Launch at Login"
            alert.informativeText = error.localizedDescription
            alert.alertStyle = .warning
            alert.runModal()
        }
    }
}

// MARK: - View & Core Animation

/// Displays the animated bicycle on a single CALayer with no offscreen mask
/// pass. Frames are rasterised lazily for only the active bicycle style,
/// menu bar label color, and display scale factor, then animated entirely
/// inside Core Animation.
final class BikeView: NSView {
    private static let animationKey = "bikeBarFrameLoop"

    var onWindowChanged: ((NSWindow?) -> Void)?

    private var style: BikeStyle = .classic
    private var companion: BikeCompanion = .none
    private var frames: [CGImage] = []
    private var renderedStyle: BikeStyle?
    private var renderedCompanion: BikeCompanion = .none
    private var renderedScale: Int = 0
    private var renderedColor: CGColor?
    private var cachedInkColor: CGColor?
    private var deployedGearIndex: Int = -1
    private var deployedGearImage: CGImage?

    private var isAnimating = false
    private var isUserPaused = false
    private var activeFPS: Double = 0
    private var currentFrameIndex = 0
    private var animationStartTime: CFTimeInterval = 0
    private var animationStartIndex = 0

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var wantsUpdateLayer: Bool { true }

    override func makeBackingLayer() -> CALayer {
        let layer = CALayer()
        layer.contentsGravity = .center
        layer.allowsEdgeAntialiasing = false
        if #available(macOS 10.13, *) {
            // 8-bit unorm matches the pre-rendered BGRA frames and avoids a
            // 10-bit/float backing store for a 1-bit-looking menu bar glyph.
            layer.contentsFormat = .RGBA8Uint
        }
        // Disable implicit cross-fades when swapping static frames or resizing.
        layer.actions = [
            "contents": NSNull(),
            "contentsScale": NSNull(),
            "bounds": NSNull(),
            "position": NSNull(),
        ]
        return layer
    }

    override func updateLayer() {
        // While Core Animation owns the layer, touching `contents` every layout
        // pass only generates extra commits. Rebuild/apply only when the
        // raster cache is actually stale (appearance, scale, style).
        if rebuildFramesIfNeeded() {
            applyLayerState(forceRestartAnimation: isAnimating)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        onWindowChanged?(window)
        if rebuildFramesIfNeeded() {
            applyLayerState(forceRestartAnimation: isAnimating)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        cachedInkColor = nil
        if rebuildFramesIfNeeded() {
            applyLayerState(forceRestartAnimation: isAnimating)
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        if rebuildFramesIfNeeded() {
            applyLayerState(forceRestartAnimation: isAnimating)
        }
    }

    // Let clicks fall through to the status bar button.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func setStyle(_ newStyle: BikeStyle) {
        if isAnimating {
            currentFrameIndex = currentDisplayedFrameIndex()
        }
        style = newStyle
        if rebuildFramesIfNeeded() {
            applyLayerState(forceRestartAnimation: isAnimating)
        }
    }

    func setCompanion(_ newCompanion: BikeCompanion) {
        if isAnimating {
            currentFrameIndex = currentDisplayedFrameIndex()
        }
        companion = newCompanion
        if rebuildFramesIfNeeded() {
            applyLayerState(forceRestartAnimation: isAnimating)
        }
    }

    func setAnimation(running: Bool, paused: Bool, framesPerSecond: Double) {
        if running == isAnimating && paused == isUserPaused && (!running || framesPerSecond == activeFPS) {
            return
        }

        // Snapshot the current frame index before stopping or changing speed
        // so pausing and Low Power Mode transitions stay visually seamless.
        if isAnimating {
            currentFrameIndex = currentDisplayedFrameIndex()
        }

        isAnimating = running
        isUserPaused = paused
        activeFPS = framesPerSecond
        rebuildFramesIfNeeded()
        applyLayerState(forceRestartAnimation: running)
    }

    private func currentScaleFactor() -> Int {
        let raw = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        return max(1, min(3, Int(raw.rounded())))
    }

    private func resolvedInkColor() -> CGColor {
        if let cachedInkColor { return cachedInkColor }
        var resolved: CGColor?
        effectiveAppearance.performAsCurrentDrawingAppearance {
            resolved = NSColor.labelColor.usingColorSpace(.sRGB)?.cgColor
                ?? NSColor.labelColor.cgColor
        }
        // labelColor is ~85% opaque; force full alpha so large filled areas
        // (the Tarran cargo box) don't look translucent against the menu bar.
        let color = (resolved ?? CGColor(gray: 1.0, alpha: 1.0)).copy(alpha: 1.0)
            ?? CGColor(gray: 1.0, alpha: 1.0)
        cachedInkColor = color
        return color
    }

    @discardableResult
    private func rebuildFramesIfNeeded() -> Bool {
        let scale = currentScaleFactor()
        let color = resolvedInkColor()
        let effectiveCompanion: BikeCompanion = style.supportsCompanion ? companion : .none
        if !frames.isEmpty && style == renderedStyle && effectiveCompanion == renderedCompanion
            && scale == renderedScale && color == renderedColor {
            return false
        }

        frames = bicycleFrames(
            style: style,
            companion: effectiveCompanion,
            count: AppDelegate.frameCount,
            scale: scale,
            color: color
        )
        renderedStyle = style
        renderedCompanion = effectiveCompanion
        renderedScale = scale
        renderedColor = color
        deployedGearIndex = -1
        deployedGearImage = nil
        return true
    }

    private func currentDisplayedFrameIndex() -> Int {
        guard isAnimating, activeFPS > 0, !frames.isEmpty else { return currentFrameIndex }
        let elapsed = max(0, CACurrentMediaTime() - animationStartTime)
        let steps = Int(floor(elapsed * activeFPS))
        return (animationStartIndex + steps) % frames.count
    }

    private func applyLayerState(forceRestartAnimation: Bool) {
        guard let layer = layer, !frames.isEmpty else { return }

        let scale = CGFloat(renderedScale)
        if layer.contentsScale != scale {
            layer.contentsScale = scale
        }
        let idx = currentFrameIndex % frames.count

        guard isAnimating, activeFPS > 0 else {
            layer.removeAnimation(forKey: Self.animationKey)
            if isUserPaused && style.hasLandingGear, let color = renderedColor {
                if deployedGearIndex != idx || deployedGearImage == nil {
                    let progress = CGFloat(idx) / CGFloat(frames.count)
                    let effectiveCompanion: BikeCompanion = style.supportsCompanion ? companion : .none
                    deployedGearImage = bicycleFrame(
                        style: style,
                        companion: effectiveCompanion,
                        progress: progress,
                        wheelAngle: -2 * .pi * progress,
                        crankAngle: -.pi * progress,
                        scale: renderedScale,
                        color: color,
                        landingGearDeployed: true
                    )
                    deployedGearIndex = idx
                }
                layer.contents = deployedGearImage ?? frames[idx]
            } else {
                layer.contents = frames[idx]
            }
            return
        }

        // Don't stomp `contents` while a discrete keyframe animation is already
        // driving it — that only produces extra WindowServer commits.
        if !forceRestartAnimation && layer.animation(forKey: Self.animationKey) != nil {
            return
        }

        // Rotate values so the loop resumes seamlessly from the current frame.
        // 40 image refs is cheaper and more reliable than timeOffset on an
        // infinite discrete keyframe animation (which can phase-slip on repeat).
        let orderedFrames: [CGImage]
        if idx == 0 {
            orderedFrames = frames
        } else {
            orderedFrames = Array(frames[idx...]) + Array(frames[..<idx])
        }

        let anim = CAKeyframeAnimation(keyPath: "contents")
        anim.values = orderedFrames
        anim.calculationMode = .discrete
        anim.duration = Double(frames.count) / activeFPS
        anim.repeatCount = .infinity
        anim.isRemovedOnCompletion = false
        if #available(macOS 12.0, *) {
            let rate = Float(activeFPS)
            anim.preferredFrameRateRange = CAFrameRateRange(
                minimum: rate, maximum: rate, preferred: rate
            )
        }

        animationStartTime = CACurrentMediaTime()
        animationStartIndex = idx
        layer.contents = frames[idx]
        layer.add(anim, forKey: Self.animationKey)
    }
}

// MARK: - Bicycle Rendering

private let bikeBitmapColorSpace: CGColorSpace = CGColorSpaceCreateDeviceRGB()
private let bikeBitmapInfo: UInt32 =
    CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

private func makeBikeBitmapContext(width: Int, height: Int) -> CGContext? {
    CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: bikeBitmapColorSpace,
        bitmapInfo: bikeBitmapInfo
    )
}

private func configureBikeBitmapContext(_ ctx: CGContext, color: CGColor) {
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    ctx.interpolationQuality = .none
    ctx.setStrokeColor(color)
    ctx.setFillColor(color)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
}

@inline(__always)
private func drawBikeIntoContext(
    _ ctx: CGContext,
    style: BikeStyle,
    companion: BikeCompanion,
    progress: CGFloat,
    wheelAngle: CGFloat,
    crankAngle: CGFloat,
    scale: Int,
    landingGearDeployed: Bool
) {
    let totalScale = CGFloat(scale) * BikeStyle.graphicScale
    ctx.scaleBy(x: totalScale, y: totalScale)
    ctx.translateBy(x: 0, y: -0.2)

    switch style {
    case .classic:
        drawClassicBike(in: ctx, wheelAngle: wheelAngle, crankAngle: crankAngle)
    case .road:
        drawRoadBike(in: ctx, wheelAngle: wheelAngle, crankAngle: crankAngle)
    case .mtb:
        drawMTBBike(in: ctx, wheelAngle: wheelAngle, crankAngle: crankAngle)
    case .aluminum:
        drawAluminumBike(in: ctx, wheelAngle: wheelAngle, crankAngle: crankAngle)
    case .frontLoadCargo:
        drawFrontLoadCargoBike(in: ctx, wheelAngle: wheelAngle, crankAngle: crankAngle)
        if companion != .none {
            drawCompanion(in: ctx, companion: companion, style: style, progress: progress)
        }
    case .longTailCargo:
        drawLongTailCargoBike(in: ctx, wheelAngle: wheelAngle, crankAngle: crankAngle)
    case .univegaGranTurismo:
        drawUnivegaGranTurismoBike(in: ctx, wheelAngle: wheelAngle, crankAngle: crankAngle)
    case .tarranT1Pro:
        drawTarranT1ProBike(
            in: ctx,
            wheelAngle: wheelAngle,
            crankAngle: crankAngle,
            landingGearDeployed: landingGearDeployed
        )
        if companion != .none {
            drawCompanion(in: ctx, companion: companion, style: style, progress: progress)
        }
    }
}

/// Rasterises the full animation loop into one reused bitmap context so style
/// / appearance changes pay for a single buffer instead of 40 allocations.
func bicycleFrames(
    style: BikeStyle,
    companion: BikeCompanion,
    count: Int,
    scale: Int,
    color: CGColor
) -> [CGImage] {
    let size = style.size
    let width = Int(size.width) * scale
    let height = Int(size.height) * scale
    guard count > 0, let ctx = makeBikeBitmapContext(width: width, height: height) else {
        return []
    }
    configureBikeBitmapContext(ctx, color: color)

    let bounds = CGRect(x: 0, y: 0, width: width, height: height)
    var frames: [CGImage] = []
    frames.reserveCapacity(count)
    let invCount = 1 / CGFloat(count)

    for i in 0..<count {
        ctx.saveGState()
        ctx.clear(bounds)
        let progress = CGFloat(i) * invCount
        // The bike faces right, so rolling forward is clockwise (negative angle).
        drawBikeIntoContext(
            ctx,
            style: style,
            companion: companion,
            progress: progress,
            wheelAngle: -2 * .pi * progress,
            crankAngle: -.pi * progress,
            scale: scale,
            landingGearDeployed: false
        )
        if let image = ctx.makeImage() {
            frames.append(image)
        }
        ctx.restoreGState()
    }
    return frames
}

/// Rasterises one pre-tinted animation frame directly via Core Graphics at the
/// given scale (1, 2, or 3), avoiding NSBitmapImageRep/NSBezierPath overhead.
func bicycleFrame(
    style: BikeStyle,
    companion: BikeCompanion = .none,
    progress: CGFloat = 0,
    wheelAngle: CGFloat,
    crankAngle: CGFloat,
    scale: Int,
    color: CGColor,
    landingGearDeployed: Bool = false
) -> CGImage? {
    let size = style.size
    let width = Int(size.width) * scale
    let height = Int(size.height) * scale
    guard let ctx = makeBikeBitmapContext(width: width, height: height) else { return nil }
    configureBikeBitmapContext(ctx, color: color)
    drawBikeIntoContext(
        ctx,
        style: style,
        companion: companion,
        progress: progress,
        wheelAngle: wheelAngle,
        crankAngle: crankAngle,
        scale: scale,
        landingGearDeployed: landingGearDeployed
    )
    return ctx.makeImage()
}

@inline(__always)
private func strokeLine(_ ctx: CGContext, _ a: CGPoint, _ b: CGPoint, width: CGFloat) {
    ctx.setLineWidth(width)
    ctx.move(to: a)
    ctx.addLine(to: b)
    ctx.strokePath()
}

@inline(__always)
private func polar(_ c: CGPoint, _ r: CGFloat, _ angle: CGFloat) -> CGPoint {
    CGPoint(x: c.x + r * cos(angle), y: c.y + r * sin(angle))
}

private func drawWheel(
    in ctx: CGContext,
    hub: CGPoint,
    radius: CGFloat,
    tyreWidth: CGFloat,
    angle: CGFloat
) {
    ctx.setLineWidth(tyreWidth)
    ctx.strokeEllipse(in: CGRect(
        x: hub.x - radius, y: hub.y - radius,
        width: radius * 2, height: radius * 2
    ))

    ctx.setLineWidth(0.6)
    let spokeRadius = radius - max(0.55, tyreWidth * 0.48)
    for i in 0..<2 {
        let a = angle + CGFloat(i) * .pi / 2
        let dx = spokeRadius * cos(a)
        let dy = spokeRadius * sin(a)
        ctx.move(to: CGPoint(x: hub.x + dx, y: hub.y + dy))
        ctx.addLine(to: CGPoint(x: hub.x - dx, y: hub.y - dy))
    }
    ctx.strokePath()
}

private func drawDrivetrain(
    in ctx: CGContext,
    bottomBracket: CGPoint,
    crankAngle: CGFloat,
    crankLength: CGFloat = 3.2
) {
    ctx.fillEllipse(in: CGRect(
        x: bottomBracket.x - 1.3, y: bottomBracket.y - 1.3,
        width: 2.6, height: 2.6
    ))
    for i in 0..<2 {
        let a = crankAngle + CGFloat(i) * .pi
        let pedal = polar(bottomBracket, crankLength, a)
        strokeLine(ctx, bottomBracket, pedal, width: 1.0)
        strokeLine(ctx,
                   CGPoint(x: pedal.x - 1.15, y: pedal.y),
                   CGPoint(x: pedal.x + 1.15, y: pedal.y), width: 1.15)
    }
}

/// 1. Classic — the original 30×18pt diamond-frame commuter bicycle.
private func drawClassicBike(in ctx: CGContext, wheelAngle: CGFloat, crankAngle: CGFloat) {
    let rear = CGPoint(x: 6.5, y: 6.5)
    let front = CGPoint(x: 23.5, y: 6.5)
    let bb = CGPoint(x: 13.5, y: 6.5)
    let seatCluster = CGPoint(x: 11.6, y: 13.0)
    let headTube = CGPoint(x: 20.6, y: 13.0)

    drawWheel(in: ctx, hub: rear, radius: 5.2, tyreWidth: 1.3, angle: wheelAngle)
    drawWheel(in: ctx, hub: front, radius: 5.2, tyreWidth: 1.3, angle: wheelAngle)

    ctx.setLineWidth(1.2)
    ctx.move(to: rear)
    ctx.addLine(to: bb)
    ctx.addLine(to: seatCluster)
    ctx.addLine(to: rear)
    ctx.move(to: seatCluster)
    ctx.addLine(to: headTube)
    ctx.addLine(to: bb)
    ctx.move(to: headTube)
    ctx.addLine(to: front)
    ctx.strokePath()

    strokeLine(ctx, seatCluster, CGPoint(x: 11.1, y: 14.8), width: 1.0)
    strokeLine(ctx, CGPoint(x: 9.3, y: 15.2), CGPoint(x: 12.9, y: 15.2), width: 1.5)
    strokeLine(ctx, headTube, CGPoint(x: 20.1, y: 15.4), width: 1.0)
    strokeLine(ctx, CGPoint(x: 20.1, y: 15.4), CGPoint(x: 22.6, y: 15.9), width: 1.3)

    drawDrivetrain(in: ctx, bottomBracket: bb, crankAngle: crankAngle)
}

/// 2. Road Bike — slim tyres, horizontal top tube, tall race saddle, and drop bars.
private func drawRoadBike(in ctx: CGContext, wheelAngle: CGFloat, crankAngle: CGFloat) {
    let rear = CGPoint(x: 6.5, y: 6.6)
    let front = CGPoint(x: 23.5, y: 6.6)
    let bb = CGPoint(x: 13.6, y: 6.3)
    let seatCluster = CGPoint(x: 11.3, y: 13.3)
    let headTop = CGPoint(x: 20.8, y: 13.3)
    let headBot = CGPoint(x: 21.3, y: 11.5)

    drawWheel(in: ctx, hub: rear, radius: 5.3, tyreWidth: 1.0, angle: wheelAngle)
    drawWheel(in: ctx, hub: front, radius: 5.3, tyreWidth: 1.0, angle: wheelAngle)

    // Sleek race frame.
    ctx.setLineWidth(1.0)
    ctx.move(to: rear)
    ctx.addLine(to: bb)
    ctx.addLine(to: seatCluster)
    ctx.addLine(to: rear)
    ctx.move(to: seatCluster)
    ctx.addLine(to: headTop)
    ctx.addLine(to: headBot)
    ctx.addLine(to: bb)
    ctx.move(to: headBot)
    ctx.addLine(to: front)
    ctx.strokePath()

    // High seat post and narrow race saddle.
    strokeLine(ctx, seatCluster, CGPoint(x: 10.6, y: 15.8), width: 0.95)
    strokeLine(ctx, CGPoint(x: 8.8, y: 16.0), CGPoint(x: 12.1, y: 16.0), width: 1.25)

    // Forward stem and curved drop handlebars.
    ctx.setLineWidth(1.05)
    ctx.move(to: headTop)
    ctx.addLine(to: CGPoint(x: 20.5, y: 14.9))
    ctx.addLine(to: CGPoint(x: 23.1, y: 14.9))
    ctx.addArc(center: CGPoint(x: 23.1, y: 13.4), radius: 1.5,
               startAngle: .pi / 2, endAngle: -.pi / 2, clockwise: true)
    ctx.addLine(to: CGPoint(x: 21.9, y: 11.9))
    ctx.strokePath()

    drawDrivetrain(in: ctx, bottomBracket: bb, crankAngle: crankAngle, crankLength: 3.1)
}

/// 3. MTB — chunky tyres, slack suspension fork, sloped top tube, rear shock, riser bar.
private func drawMTBBike(in ctx: CGContext, wheelAngle: CGFloat, crankAngle: CGFloat) {
    let rear = CGPoint(x: 6.6, y: 6.4)
    let front = CGPoint(x: 25.4, y: 6.4)
    let bb = CGPoint(x: 14.6, y: 6.5)
    let seatCluster = CGPoint(x: 12.2, y: 11.4)
    let headTop = CGPoint(x: 20.6, y: 13.7)
    let headBot = CGPoint(x: 21.3, y: 11.9)
    let forkMid = CGPoint(x: 23.2, y: 9.2)

    drawWheel(in: ctx, hub: rear, radius: 5.1, tyreWidth: 1.75, angle: wheelAngle)
    drawWheel(in: ctx, hub: front, radius: 5.1, tyreWidth: 1.75, angle: wheelAngle)

    // Sloping trail frame.
    ctx.setLineWidth(1.25)
    ctx.move(to: rear)
    ctx.addLine(to: bb)
    ctx.addLine(to: seatCluster)
    ctx.addLine(to: rear)
    ctx.move(to: seatCluster)
    ctx.addLine(to: headTop)
    ctx.addLine(to: headBot)
    ctx.addLine(to: bb)
    ctx.strokePath()

    // Full-suspension rear shock strut inside main triangle.
    strokeLine(ctx, CGPoint(x: 12.6, y: 10.6), CGPoint(x: 16.4, y: 12.4), width: 0.9)
    strokeLine(ctx, CGPoint(x: 13.7, y: 11.1), CGPoint(x: 15.4, y: 11.9), width: 1.75)

    // Slack front suspension fork: thinner upper stanchion + beefier lower leg.
    strokeLine(ctx, headBot, forkMid, width: 0.95)
    strokeLine(ctx, forkMid, front, width: 1.7)

    // Dropper-style seat post & trail saddle.
    strokeLine(ctx, seatCluster, CGPoint(x: 11.2, y: 14.5), width: 1.0)
    strokeLine(ctx, CGPoint(x: 9.5, y: 14.8), CGPoint(x: 12.9, y: 14.6), width: 1.45)

    // Short stem and wide riser bar.
    strokeLine(ctx, headTop, CGPoint(x: 20.2, y: 15.4), width: 1.05)
    strokeLine(ctx, CGPoint(x: 18.8, y: 15.7), CGPoint(x: 21.6, y: 15.9), width: 1.3)

    drawDrivetrain(in: ctx, bottomBracket: bb, crankAngle: crankAngle, crankLength: 3.1)
}

/// 4. Aluminum — chunky oversized hydroformed alloy tubes & straight-blade fork.
private func drawAluminumBike(in ctx: CGContext, wheelAngle: CGFloat, crankAngle: CGFloat) {
    let rear = CGPoint(x: 6.5, y: 6.5)
    let front = CGPoint(x: 23.5, y: 6.5)
    let bb = CGPoint(x: 13.6, y: 6.5)
    let seatCluster = CGPoint(x: 11.5, y: 12.5)
    let headTop = CGPoint(x: 20.5, y: 13.6)
    let headBot = CGPoint(x: 21.0, y: 11.8)

    drawWheel(in: ctx, hub: rear, radius: 5.2, tyreWidth: 1.25, angle: wheelAngle)
    drawWheel(in: ctx, hub: front, radius: 5.2, tyreWidth: 1.25, angle: wheelAngle)

    // Slimmer rear stays for classic alloy contrast.
    ctx.setLineWidth(1.1)
    ctx.move(to: rear)
    ctx.addLine(to: bb)
    ctx.move(to: rear)
    ctx.addLine(to: seatCluster)
    ctx.strokePath()

    // Signature oversized hydroformed main tubes and straight alloy fork.
    strokeLine(ctx, bb, headBot, width: 2.15)
    strokeLine(ctx, seatCluster, headTop, width: 1.8)
    strokeLine(ctx, bb, seatCluster, width: 1.65)
    strokeLine(ctx, headTop, headBot, width: 1.75)
    strokeLine(ctx, headBot, front, width: 1.55)

    // Seat post + saddle.
    strokeLine(ctx, seatCluster, CGPoint(x: 10.9, y: 15.0), width: 1.05)
    strokeLine(ctx, CGPoint(x: 9.2, y: 15.2), CGPoint(x: 12.6, y: 15.2), width: 1.45)

    // Sporty flat bar.
    strokeLine(ctx, headTop, CGPoint(x: 20.2, y: 15.4), width: 1.1)
    strokeLine(ctx, CGPoint(x: 20.2, y: 15.4), CGPoint(x: 22.5, y: 15.4), width: 1.3)

    drawDrivetrain(in: ctx, bottomBracket: bb, crankAngle: crankAngle, crankLength: 3.1)
}

/// 5. Front-Load Cargo (bakfiets / Bullitt) — front cargo bin & smaller fast-spinning front wheel.
private func drawFrontLoadCargoBike(in ctx: CGContext, wheelAngle: CGFloat, crankAngle: CGFloat) {
    let rear = CGPoint(x: 6.3, y: 6.3)
    let front = CGPoint(x: 33.2, y: 5.0)
    let bb = CGPoint(x: 13.2, y: 6.3)
    let seatCluster = CGPoint(x: 11.4, y: 12.2)
    let steerBase = CGPoint(x: 18.2, y: 6.3)
    let steerTop = CGPoint(x: 17.2, y: 14.8)
    let frontHeadTop = CGPoint(x: 29.6, y: 9.2)
    let frontHeadBot = CGPoint(x: 30.0, y: 6.3)

    // Smaller front wheel spins 1.25× faster (-2.5π per loop, seamless with 4 symmetric spokes).
    drawWheel(in: ctx, hub: rear, radius: 5.0, tyreWidth: 1.3, angle: wheelAngle)
    drawWheel(in: ctx, hub: front, radius: 3.7, tyreWidth: 1.25, angle: wheelAngle * 1.25)

    // Rear triangle + low step-through & steering column.
    ctx.setLineWidth(1.2)
    ctx.move(to: rear)
    ctx.addLine(to: bb)
    ctx.addLine(to: seatCluster)
    ctx.addLine(to: rear)
    ctx.move(to: seatCluster)
    ctx.addLine(to: CGPoint(x: 17.7, y: 10.6))
    ctx.move(to: steerBase)
    ctx.addLine(to: steerTop)
    ctx.strokePath()

    // Heavy lower cargo boom + front head tube & fork.
    strokeLine(ctx, bb, frontHeadBot, width: 1.55)
    strokeLine(ctx, frontHeadTop, frontHeadBot, width: 1.25)
    strokeLine(ctx, frontHeadBot, front, width: 1.2)

    // Front cargo box (angled bakfiets profile) with side slat.
    ctx.setLineWidth(1.2)
    ctx.move(to: CGPoint(x: 18.4, y: 6.6))
    ctx.addLine(to: CGPoint(x: 18.0, y: 12.3))
    ctx.addLine(to: CGPoint(x: 30.1, y: 11.5))
    ctx.addLine(to: CGPoint(x: 28.8, y: 6.6))
    ctx.closePath()
    ctx.strokePath()
    strokeLine(ctx, CGPoint(x: 18.2, y: 9.5), CGPoint(x: 29.4, y: 9.1), width: 0.75)

    // Saddle and upright swept-back handlebars.
    strokeLine(ctx, seatCluster, CGPoint(x: 10.8, y: 14.7), width: 1.0)
    strokeLine(ctx, CGPoint(x: 9.1, y: 15.0), CGPoint(x: 12.6, y: 15.0), width: 1.5)
    strokeLine(ctx, steerTop, CGPoint(x: 14.8, y: 15.3), width: 1.25)

    drawDrivetrain(in: ctx, bottomBracket: bb, crankAngle: crankAngle, crankLength: 3.0)
}

/// 6. Long-Tail Cargo — stretched rear triangle with integrated rear cargo deck & rack.
private func drawLongTailCargoBike(in ctx: CGContext, wheelAngle: CGFloat, crankAngle: CGFloat) {
    let rear = CGPoint(x: 6.6, y: 6.1)
    let front = CGPoint(x: 29.8, y: 6.1)
    let bb = CGPoint(x: 19.0, y: 6.1)
    let seatCluster = CGPoint(x: 17.2, y: 12.6)
    let headTube = CGPoint(x: 26.6, y: 12.9)

    drawWheel(in: ctx, hub: rear, radius: 4.8, tyreWidth: 1.35, angle: wheelAngle)
    drawWheel(in: ctx, hub: front, radius: 4.8, tyreWidth: 1.35, angle: wheelAngle)

    // Stretched main frame & fork.
    ctx.setLineWidth(1.25)
    ctx.move(to: rear)
    ctx.addLine(to: bb)
    ctx.addLine(to: seatCluster)
    ctx.addLine(to: headTube)
    ctx.addLine(to: bb)
    ctx.move(to: headTube)
    ctx.addLine(to: front)
    ctx.strokePath()

    // Long rear cargo deck + rack struts + side rail.
    strokeLine(ctx, CGPoint(x: 2.2, y: 12.6), seatCluster, width: 1.45)
    strokeLine(ctx, CGPoint(x: 3.4, y: 12.6), rear, width: 1.0)
    strokeLine(ctx, CGPoint(x: 11.0, y: 12.6), CGPoint(x: 12.5, y: 6.1), width: 1.0)
    strokeLine(ctx, CGPoint(x: 4.9, y: 9.6), CGPoint(x: 17.8, y: 9.6), width: 0.85)

    // Seat post + saddle.
    strokeLine(ctx, seatCluster, CGPoint(x: 16.7, y: 14.9), width: 1.0)
    strokeLine(ctx, CGPoint(x: 15.0, y: 15.2), CGPoint(x: 18.4, y: 15.2), width: 1.5)

    // Upright stem + commuter handlebar.
    strokeLine(ctx, headTube, CGPoint(x: 26.0, y: 15.3), width: 1.05)
    strokeLine(ctx, CGPoint(x: 26.0, y: 15.3), CGPoint(x: 28.2, y: 15.8), width: 1.3)

    drawDrivetrain(in: ctx, bottomBracket: bb, crankAngle: crankAngle, crankLength: 3.0)
}

/// 8. Univega Gran Turismo — 1979 vintage sport-touring bike with long
/// wheelbase, relaxed angles, drop bars, 700c Pasela-width tyres, hammered
/// hammered fenders, fluttering safety flag, and Wald basket on a Jack rack.
private func drawUnivegaGranTurismoBike(in ctx: CGContext, wheelAngle: CGFloat, crankAngle: CGFloat) {
    let rear = CGPoint(x: 6.8, y: 6.4)
    let front = CGPoint(x: 27.6, y: 6.4)
    let bb = CGPoint(x: 15.2, y: 6.2)
    let seatCluster = CGPoint(x: 12.4, y: 13.2)
    let headTop = CGPoint(x: 23.4, y: 13.8)
    let headBot = CGPoint(x: 24.0, y: 11.6)

    // 700c wheels with plush Pasela Protite tyres.
    drawWheel(in: ctx, hub: rear, radius: 5.4, tyreWidth: 1.4, angle: wheelAngle)
    drawWheel(in: ctx, hub: front, radius: 5.4, tyreWidth: 1.4, angle: wheelAngle)

    // Relaxed sport-touring diamond frame.
    ctx.setLineWidth(1.15)
    ctx.move(to: rear)
    ctx.addLine(to: bb)
    ctx.addLine(to: seatCluster)
    ctx.addLine(to: rear)
    ctx.move(to: seatCluster)
    ctx.addLine(to: headTop)
    ctx.addLine(to: headBot)
    ctx.addLine(to: bb)
    ctx.move(to: headBot)
    ctx.addLine(to: front)
    ctx.strokePath()

    // Long seat post and broad touring saddle.
    strokeLine(ctx, seatCluster, CGPoint(x: 11.4, y: 16.0), width: 0.95)
    strokeLine(ctx, CGPoint(x: 9.2, y: 16.3), CGPoint(x: 13.4, y: 16.3), width: 1.45)

    // Stem and classic rando-style drop bars.
    ctx.setLineWidth(1.0)
    ctx.move(to: headTop)
    ctx.addLine(to: CGPoint(x: 23.0, y: 16.0))
    ctx.addLine(to: CGPoint(x: 25.7, y: 16.0))
    ctx.addArc(center: CGPoint(x: 25.7, y: 14.6), radius: 1.4,
               startAngle: .pi / 2, endAngle: -.pi / 2, clockwise: true)
    ctx.addLine(to: CGPoint(x: 24.6, y: 13.2))
    ctx.strokePath()

    // Hammered fenders hugging both 700c wheels, Clay's signature touch.
    ctx.setLineWidth(1.0)
    ctx.addArc(center: rear, radius: 5.95, startAngle: .pi * 0.08,
               endAngle: .pi * 0.92, clockwise: false)
    ctx.strokePath()
    ctx.addArc(center: front, radius: 5.95, startAngle: .pi * 0.05,
               endAngle: .pi * 0.95, clockwise: false)
    ctx.strokePath()
    // Fender stays down to the axles.
    strokeLine(ctx, CGPoint(x: 1.6, y: 8.6), rear, width: 0.6)
    strokeLine(ctx, CGPoint(x: 33.0, y: 8.4), front, width: 0.6)

    // Safety flag on a whippy pole off the rear axle, fluttering in the
    // breeze. Phase is tied to wheelAngle (2 cycles per loop) so the
    // animation loop stays seamless; when paused it holds its pose.
    let flutter = sin(wheelAngle * 2)
    // Pennant trails backward, streaming behind the bike as it rides.
    let flagTip = CGPoint(x: 0.5 - 0.3 * flutter, y: 15.95 + 0.45 * cos(wheelAngle * 2))
    strokeLine(ctx, rear, CGPoint(x: 4.1 + 0.15 * flutter, y: 16.8), width: 0.65)
    ctx.move(to: CGPoint(x: 4.1 + 0.15 * flutter, y: 16.8))
    ctx.addLine(to: flagTip)
    ctx.addLine(to: CGPoint(x: 4.4 + 0.1 * flutter, y: 14.9))
    ctx.closePath()
    ctx.fillPath()

    // Jack the Front Rack + Wald basket: wire trapezoid with vertical
    // slats sitting on the rack platform above the front wheel.
    strokeLine(ctx, CGPoint(x: 23.2, y: 12.4), CGPoint(x: 30.6, y: 12.4), width: 0.9)
    strokeLine(ctx, CGPoint(x: 23.6, y: 12.4), CGPoint(x: 24.2, y: 11.0), width: 0.7)
    ctx.setLineWidth(0.95)
    ctx.move(to: CGPoint(x: 24.0, y: 12.4))
    ctx.addLine(to: CGPoint(x: 23.5, y: 14.6))
    ctx.addLine(to: CGPoint(x: 31.0, y: 14.6))
    ctx.addLine(to: CGPoint(x: 30.4, y: 12.4))
    ctx.closePath()
    ctx.strokePath()
    for slatX in [25.4, 27.2, 29.0] as [CGFloat] {
        strokeLine(ctx, CGPoint(x: slatX, y: 12.5), CGPoint(x: slatX, y: 14.5), width: 0.55)
    }
    strokeLine(ctx, CGPoint(x: 23.8, y: 13.5), CGPoint(x: 30.7, y: 13.5), width: 0.55)

    drawDrivetrain(in: ctx, bottomBracket: bb, crankAngle: crankAngle, crankLength: 3.1)
}

/// 7. Tarran T1 Pro — compact monocoque e-cargo bike with matching 20" stout
/// tyres, KISKA-style rounded EPP front cargo pod, full suspension, integrated
/// rear MIK rack, cockpit display, and Dynamic Dualdrive landing gear that
/// deploys automatically when paused.
private func drawTarranT1ProBike(
    in ctx: CGContext,
    wheelAngle: CGFloat,
    crankAngle: CGFloat,
    landingGearDeployed: Bool
) {
    let rear = CGPoint(x: 6.3, y: 5.3)
    let front = CGPoint(x: 32.8, y: 5.3)
    let bb = CGPoint(x: 14.2, y: 5.9)
    let seatCluster = CGPoint(x: 12.0, y: 11.5)
    let steerBase = CGPoint(x: 18.0, y: 6.0)
    let steerTop = CGPoint(x: 16.9, y: 14.4)
    let frontHeadTop = CGPoint(x: 29.8, y: 10.4)
    let frontHeadBot = CGPoint(x: 30.8, y: 8.4)

    // Rear 20" stout cargo wheel (Schwalbe Pick-Up profile).
    drawWheel(in: ctx, hub: rear, radius: 4.0, tyreWidth: 1.55, angle: wheelAngle)

    // Integrated rear MIK utility rack over rear 20" wheel.
    strokeLine(ctx, CGPoint(x: 2.2, y: 10.8), CGPoint(x: 11.6, y: 10.8), width: 1.15)
    strokeLine(ctx, CGPoint(x: 3.4, y: 10.8), rear, width: 0.9)

    // Monocoque aluminum rear swingarm, seatmast, and rear suspension shock.
    strokeLine(ctx, rear, bb, width: 1.35)
    strokeLine(ctx, bb, seatCluster, width: 1.75)
    strokeLine(ctx, CGPoint(x: 8.4, y: 8.6), CGPoint(x: 12.6, y: 9.9), width: 1.35)
    strokeLine(ctx, rear, CGPoint(x: 8.8, y: 8.9), width: 0.95)

    // Low-CG monocoque main beam (dual-battery deck).
    strokeLine(ctx, bb, CGPoint(x: 27.2, y: 6.0), width: 1.8)

    // Flat-topped, solid-filled EPP front cargo box extending forward over the
    // front 20" wheel, with a crisp circular wheel-well cutout for the tyre.
    let boxRect = CGRect(x: 17.7, y: 6.0, width: 17.1, height: 6.2)
    let boxPath = CGPath(roundedRect: boxRect, cornerWidth: 1.0, cornerHeight: 1.0, transform: nil)
    ctx.addPath(boxPath)
    ctx.fillPath()

    ctx.saveGState()
    ctx.setBlendMode(.clear)
    let archRadius: CGFloat = 5.45
    ctx.fillEllipse(in: CGRect(
        x: front.x - archRadius, y: front.y - archRadius,
        width: archRadius * 2, height: archRadius * 2
    ))
    ctx.restoreGState()

    // Suntour 20" front suspension fork & front wheel tucked cleanly under the box nose.
    strokeLine(ctx, frontHeadTop, frontHeadBot, width: 1.35)
    strokeLine(ctx, frontHeadBot, front, width: 1.3)
    drawWheel(in: ctx, hub: front, radius: 4.0, tyreWidth: 1.55, angle: wheelAngle)

    // Dynamic Dualdrive landing gear under the cargo box:
    // retracted while riding, auto-deployed to the ground when paused.
    let gearX: CGFloat = 22.8
    if landingGearDeployed {
        strokeLine(ctx, CGPoint(x: gearX, y: 5.6), CGPoint(x: gearX, y: 2.55), width: 1.05)
        ctx.setLineWidth(0.9)
        ctx.strokeEllipse(in: CGRect(x: gearX - 1.25, y: 1.3, width: 2.5, height: 2.5))
    } else {
        ctx.fillEllipse(in: CGRect(x: gearX - 0.85, y: 3.9, width: 1.7, height: 1.7))
    }

    // Upright steering column, comfort handlebar, and 5.2" cockpit display.
    strokeLine(ctx, steerBase, steerTop, width: 1.3)
    strokeLine(ctx, steerTop, CGPoint(x: 14.9, y: 14.9), width: 1.25)
    strokeLine(ctx, CGPoint(x: 16.9, y: 14.6), CGPoint(x: 18.4, y: 15.5), width: 1.35)

    // Two-stage seat post and saddle.
    strokeLine(ctx, seatCluster, CGPoint(x: 11.1, y: 14.7), width: 1.05)
    strokeLine(ctx, CGPoint(x: 9.4, y: 15.0), CGPoint(x: 12.9, y: 14.9), width: 1.5)

    // Mid-drive motor housing & cranks.
    ctx.fillEllipse(in: CGRect(x: bb.x - 1.7, y: bb.y - 1.7, width: 3.4, height: 3.4))
    drawDrivetrain(in: ctx, bottomBracket: bb, crankAngle: crankAngle, crankLength: 2.8)
}

// MARK: - Front-Load Cargo Companions

private func drawCompanion(
    in ctx: CGContext,
    companion: BikeCompanion,
    style: BikeStyle,
    progress: CGFloat
) {
    let isTarran = (style == .tarranT1Pro)
    let rimY: CGFloat = isTarran ? 12.1 : 11.8
    let centerX: CGFloat = isTarran ? 25.4 : 24.4

    switch companion {
    case .none:
        break
    case .dog:
        drawDogCompanion(in: ctx, x: centerX, rimY: rimY, progress: progress, includeTail: true)
    case .cat:
        drawCatCompanion(in: ctx, x: centerX, rimY: rimY, progress: progress)
    case .dogAndCat:
        let catX: CGFloat = isTarran ? 22.2 : 21.5
        let dogX: CGFloat = isTarran ? 28.4 : 26.2
        drawCatCompanion(in: ctx, x: catX, rimY: rimY, progress: progress)
        drawDogCompanion(in: ctx, x: dogX, rimY: rimY, progress: progress, includeTail: false)
    case .kid:
        drawKidCompanion(in: ctx, x: centerX, rimY: rimY, progress: progress)
    }
}

/// Happy pup facing into the wind with a flapping ear and wagging tail.
private func drawDogCompanion(
    in ctx: CGContext,
    x: CGFloat,
    rimY: CGFloat,
    progress: CGFloat,
    includeTail: Bool
) {
    let bob = 0.22 * sin(2 * .pi * progress)
    let earFlap = 0.55 * sin(2 * .pi * progress)
    let tailWag = 0.65 * sin(4 * .pi * progress)

    // Chest/neck rising out of the cargo box.
    strokeLine(ctx, CGPoint(x: x - 0.6, y: rimY - 0.2), CGPoint(x: x + 0.4, y: rimY + 2.2 + bob), width: 2.5)

    // Rounded head + forward snout & cute nose tip.
    ctx.fillEllipse(in: CGRect(x: x - 0.65, y: rimY + 1.5 + bob, width: 2.85, height: 2.85))
    strokeLine(ctx, CGPoint(x: x + 1.4, y: rimY + 2.75 + bob), CGPoint(x: x + 3.25, y: rimY + 2.6 + bob), width: 1.45)
    ctx.fillEllipse(in: CGRect(x: x + 3.1, y: rimY + 2.65 + bob, width: 0.9, height: 0.85))

    // Floppy ear streaming back in the breeze.
    ctx.setLineWidth(1.15)
    ctx.move(to: CGPoint(x: x + 0.1, y: rimY + 3.75 + bob))
    ctx.addQuadCurve(
        to: CGPoint(x: x - 1.55, y: rimY + 2.3 + bob + earFlap),
        control: CGPoint(x: x - 1.0, y: rimY + 3.55 + bob + earFlap * 0.6)
    )
    ctx.strokePath()

    // Wagging tail peeking up behind the dog.
    if includeTail {
        ctx.setLineWidth(0.9)
        ctx.move(to: CGPoint(x: x - 2.3, y: rimY + 0.1))
        ctx.addQuadCurve(
            to: CGPoint(x: x - 3.3 + tailWag, y: rimY + 2.35),
            control: CGPoint(x: x - 3.0 + tailWag * 0.4, y: rimY + 1.2)
        )
        ctx.strokePath()
    }
}

/// Perched kitty with sharp pointed ears and a gently swaying curled tail.
private func drawCatCompanion(
    in ctx: CGContext,
    x: CGFloat,
    rimY: CGFloat,
    progress: CGFloat
) {
    let bob = 0.16 * sin(2 * .pi * progress)
    let tailSway = 0.50 * sin(2 * .pi * progress)

    // Perched shoulders & round feline head.
    ctx.fillEllipse(in: CGRect(x: x - 1.5, y: rimY - 0.5, width: 3.1, height: 2.3))
    ctx.fillEllipse(in: CGRect(x: x - 0.75, y: rimY + 1.3 + bob, width: 2.7, height: 2.65))

    // Iconic pointed triangular cat ears.
    ctx.move(to: CGPoint(x: x - 0.55, y: rimY + 3.3 + bob))
    ctx.addLine(to: CGPoint(x: x - 0.35, y: rimY + 4.95 + bob))
    ctx.addLine(to: CGPoint(x: x + 0.45, y: rimY + 3.75 + bob))
    ctx.closePath()
    ctx.fillPath()

    ctx.move(to: CGPoint(x: x + 0.55, y: rimY + 3.75 + bob))
    ctx.addLine(to: CGPoint(x: x + 1.45, y: rimY + 4.9 + bob))
    ctx.addLine(to: CGPoint(x: x + 1.75, y: rimY + 3.3 + bob))
    ctx.closePath()
    ctx.fillPath()

    // Graceful upright curled cat tail swaying gently.
    ctx.setLineWidth(0.9)
    ctx.move(to: CGPoint(x: x - 1.55, y: rimY + 0.2))
    ctx.addQuadCurve(
        to: CGPoint(x: x - 2.35 + tailSway * 0.5, y: rimY + 3.1),
        control: CGPoint(x: x - 2.85, y: rimY + 1.6)
    )
    ctx.addQuadCurve(
        to: CGPoint(x: x - 1.6 + tailSway, y: rimY + 4.15),
        control: CGPoint(x: x - 2.25 + tailSway * 0.8, y: rimY + 3.95)
    )
    ctx.strokePath()
}

/// Helmeted little family co-pilot peeking happily out of the cargo box.
private func drawKidCompanion(
    in ctx: CGContext,
    x: CGFloat,
    rimY: CGFloat,
    progress: CGFloat
) {
    let bob = 0.20 * sin(2 * .pi * progress)

    // Little shoulders emerging from the box.
    ctx.fillEllipse(in: CGRect(x: x - 1.9, y: rimY - 0.7, width: 3.9, height: 2.3))

    // Head.
    ctx.fillEllipse(in: CGRect(x: x - 1.2, y: rimY + 1.15 + bob, width: 2.6, height: 2.55))

    // Rounded bike helmet dome + forward visor brim.
    let helmetCenter = CGPoint(x: x + 0.05, y: rimY + 2.85 + bob)
    ctx.move(to: CGPoint(x: helmetCenter.x - 1.7, y: helmetCenter.y))
    ctx.addArc(center: helmetCenter, radius: 1.7, startAngle: .pi, endAngle: 0, clockwise: true)
    ctx.closePath()
    ctx.fillPath()
    strokeLine(
        ctx,
        CGPoint(x: helmetCenter.x - 1.6, y: helmetCenter.y + 0.1),
        CGPoint(x: helmetCenter.x + 2.25, y: helmetCenter.y + 0.25),
        width: 0.9
    )
}

// MARK: - Bell sounds

private struct BellPartial {
    let freq: Double
    let level: Double
    let decay: Double
}

private struct BellStrike {
    let startTime: Double
    let gain: Double
    let attackTime: Double
    let partials: [BellPartial]
}

private func bellRecipe(for style: BikeStyle) -> (duration: Double, strikes: [BellStrike]) {
    switch style {
    case .classic:
        // Original bright brass single "ding!"
        let f = 2_350.0
        return (1.4, [
            BellStrike(startTime: 0.0, gain: 0.80, attackTime: 0.002, partials: [
                BellPartial(freq: f * 1.00, level: 1.00, decay: 3.5),
                BellPartial(freq: f * 2.76, level: 0.50, decay: 5.0),
                BellPartial(freq: f * 5.40, level: 0.25, decay: 8.0),
                BellPartial(freq: f * 8.93, level: 0.12, decay: 12.0),
            ]),
        ])

    case .road:
        // Minimalist high-pitched titanium "ting-ting!" with long crystalline sustain.
        let f = 3_150.0
        let partials = [
            BellPartial(freq: f * 1.00, level: 1.00, decay: 2.3),
            BellPartial(freq: f * 2.76, level: 0.38, decay: 4.0),
            BellPartial(freq: f * 4.55, level: 0.18, decay: 6.5),
            BellPartial(freq: f * 5.40, level: 0.10, decay: 9.0),
        ]
        return (1.6, [
            BellStrike(startTime: 0.00, gain: 0.72, attackTime: 0.0015, partials: partials),
            BellStrike(startTime: 0.13, gain: 0.58, attackTime: 0.0015, partials: partials),
        ])

    case .mtb:
        // Rugged brass trail-bell double "clink-clink!" with warm beating overtones.
        let f = 1_480.0
        let partials = [
            BellPartial(freq: f * 1.000, level: 1.00, decay: 4.8),
            BellPartial(freq: f * 1.013, level: 0.55, decay: 5.2),
            BellPartial(freq: f * 2.180, level: 0.45, decay: 7.5),
            BellPartial(freq: f * 3.450, level: 0.28, decay: 11.0),
            BellPartial(freq: f * 5.100, level: 0.14, decay: 16.0),
        ]
        return (1.2, [
            BellStrike(startTime: 0.00, gain: 0.78, attackTime: 0.0015, partials: partials),
            BellStrike(startTime: 0.11, gain: 0.68, attackTime: 0.0015, partials: partials),
        ])

    case .aluminum:
        // Crisp, glassy machined-alloy "PING~" with a shimmering beat harmonic.
        let f = 2_780.0
        return (1.6, [
            BellStrike(startTime: 0.0, gain: 0.80, attackTime: 0.001, partials: [
                BellPartial(freq: f * 1.0000, level: 1.00, decay: 2.4),
                BellPartial(freq: f * 1.0045, level: 0.65, decay: 2.6),
                BellPartial(freq: f * 2.6200, level: 0.40, decay: 4.5),
                BellPartial(freq: f * 4.8500, level: 0.20, decay: 7.5),
                BellPartial(freq: f * 6.1000, level: 0.10, decay: 11.0),
            ]),
        ])

    case .frontLoadCargo:
        // Dutch rotary bakfiets "brrr-ing!" — rapid mechanical striker across twin domes.
        func dome(_ f: Double) -> [BellPartial] {
            [
                BellPartial(freq: f * 1.00, level: 1.00, decay: 3.6),
                BellPartial(freq: f * 2.74, level: 0.48, decay: 5.8),
                BellPartial(freq: f * 4.95, level: 0.22, decay: 9.5),
            ]
        }
        let lowDome = dome(1_220.0)
        let highDome = dome(1_530.0)
        return (1.45, [
            BellStrike(startTime: 0.000, gain: 0.62, attackTime: 0.0015, partials: lowDome),
            BellStrike(startTime: 0.065, gain: 0.68, attackTime: 0.0015, partials: highDome),
            BellStrike(startTime: 0.130, gain: 0.62, attackTime: 0.0015, partials: lowDome),
            BellStrike(startTime: 0.195, gain: 0.75, attackTime: 0.0015, partials: highDome),
        ])

    case .longTailCargo:
        // Classic oversized cruiser "DING–DONG!" (C6 -> G#5 major-third twin brass domes).
        func bigDome(_ f: Double) -> [BellPartial] {
            [
                BellPartial(freq: f * 1.00, level: 1.00, decay: 2.7),
                BellPartial(freq: f * 2.76, level: 0.42, decay: 4.8),
                BellPartial(freq: f * 5.20, level: 0.18, decay: 8.5),
            ]
        }
        return (1.65, [
            BellStrike(startTime: 0.00, gain: 0.78, attackTime: 0.0025, partials: bigDome(1_046.5)),
            BellStrike(startTime: 0.23, gain: 0.80, attackTime: 0.0025, partials: bigDome(830.6)),
        ])

    case .univegaGranTurismo:
        // 1970s steel sidepull "ding-DING!" — warm aged brass, a touch lower
        // and slower than the classic bell, with a soft metallic shimmer.
        let f = 1_880.0
        let partials = [
            BellPartial(freq: f * 1.00, level: 1.00, decay: 3.0),
            BellPartial(freq: f * 2.71, level: 0.46, decay: 4.6),
            BellPartial(freq: f * 4.90, level: 0.20, decay: 7.2),
            BellPartial(freq: f * 7.80, level: 0.09, decay: 10.5),
        ]
        return (1.5, [
            BellStrike(startTime: 0.00, gain: 0.76, attackTime: 0.002, partials: partials),
            BellStrike(startTime: 0.18, gain: 0.66, attackTime: 0.002, partials: partials),
        ])

    case .tarranT1Pro:
        // Modern integrated electric bike chime — clean ascending E6 -> B6 fifth
        // with glassy harmonic shimmer.
        func smartChime(_ f: Double) -> [BellPartial] {
            [
                BellPartial(freq: f * 1.00, level: 1.00, decay: 3.2),
                BellPartial(freq: f * 2.00, level: 0.35, decay: 5.5),
                BellPartial(freq: f * 3.00, level: 0.14, decay: 8.5),
                BellPartial(freq: f * 4.02, level: 0.08, decay: 11.0),
            ]
        }
        return (1.35, [
            BellStrike(startTime: 0.00, gain: 0.72, attackTime: 0.004, partials: smartChime(1_318.5)),
            BellStrike(startTime: 0.12, gain: 0.78, attackTime: 0.004, partials: smartChime(1_975.5)),
        ])
    }
}

/// Synthesises a style-specific bicycle bell as an in-memory 16-bit mono WAV
/// using a damped complex-oscillator recurrence (zero trig/exp calls in the
/// sample loop) written into a single pre-sized buffer.
func makeBellWAV(for style: BikeStyle) -> Data {
    let sampleRate = 44_100.0
    let dt = 1.0 / sampleRate
    let recipe = bellRecipe(for: style)
    let count = Int(sampleRate * recipe.duration)
    let pcmBytes = count * 2

    var mix = [Double](repeating: 0.0, count: count)

    for strike in recipe.strikes {
        let startIdx = Int(strike.startTime * sampleRate)
        guard startIdx < count else { continue }

        let totalLevel = strike.partials.reduce(0.0) { $0 + $1.level }
        guard totalLevel > 0 else { continue }
        let strikeScale = strike.gain / totalLevel
        let attackSamples = max(1.0, strike.attackTime * sampleRate)

        for partial in strike.partials {
            let r = exp(-partial.decay * dt)
            let w = 2.0 * .pi * partial.freq * dt
            let dr = r * cos(w)
            let di = r * sin(w)

            var re = partial.level * strikeScale
            var im = 0.0

            for n in startIdx..<count {
                let local = n - startIdx
                let env = local < Int(attackSamples) ? (Double(local) / attackSamples) : 1.0
                mix[n] += im * env

                let nextRe = re * dr - im * di
                im = re * di + im * dr
                re = nextRe
            }
        }
    }

    // Apply smooth tail fade-out and guard against clipping on multi-strike overlaps.
    let releaseSamples = Int(0.05 * sampleRate)
    let releaseStart = max(0, count - releaseSamples)
    var peak = 0.0
    for n in 0..<count {
        if n >= releaseStart {
            mix[n] *= Double(count - n) / Double(releaseSamples)
        }
        let a = abs(mix[n])
        if a > peak { peak = a }
    }
    let norm = peak > 0.82 ? (0.82 / peak) : 1.0

    var wav = Data(count: 44 + pcmBytes)
    wav.withUnsafeMutableBytes { raw in
        guard let base = raw.baseAddress else { return }

        @inline(__always)
        func writeASCII(_ offset: Int, _ s: StaticString) {
            s.withUTF8Buffer { buf in
                base.advanced(by: offset).copyMemory(from: buf.baseAddress!, byteCount: buf.count)
            }
        }
        @inline(__always)
        func writeU32(_ offset: Int, _ value: UInt32) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { base.advanced(by: offset).copyMemory(from: $0.baseAddress!, byteCount: 4) }
        }
        @inline(__always)
        func writeU16(_ offset: Int, _ value: UInt16) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { base.advanced(by: offset).copyMemory(from: $0.baseAddress!, byteCount: 2) }
        }

        // Standard 44-byte PCM WAV header.
        writeASCII(0, "RIFF")
        writeU32(4, UInt32(36 + pcmBytes))
        writeASCII(8, "WAVE")
        writeASCII(12, "fmt ")
        writeU32(16, 16)                        // fmt chunk size
        writeU16(20, 1)                         // PCM
        writeU16(22, 1)                         // mono
        writeU32(24, UInt32(sampleRate))
        writeU32(28, UInt32(sampleRate) * 2)    // byte rate
        writeU16(32, 2)                         // block align
        writeU16(34, 16)                        // bits per sample
        writeASCII(36, "data")
        writeU32(40, UInt32(pcmBytes))

        let samples = base.advanced(by: 44).assumingMemoryBound(to: Int16.self)
        let maxInt16 = Double(Int16.max)
        for n in 0..<count {
            let v = max(-1.0, min(1.0, mix[n] * norm))
            samples[n] = Int16(v * maxInt16).littleEndian
        }
    }

    return wav
}

// MARK: - Entry point

// Single instance: if another BikeBar is already running, bow out quietly.
let bundleID = Bundle.main.bundleIdentifier ?? "local.bikebar"
let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
    .filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
if !others.isEmpty {
    others.first?.activate()
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)   // menu bar only, no Dock icon
app.run()
