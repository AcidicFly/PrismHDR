import AppKit
import SwiftUI

// appkit bridges for the one window: hand the hosting NSWindow to the model (which then sets up the
// chrome), keep a delegate proxy around swiftui's own delegate, and an interaction view under the hud
// that drags the window / double click toggles fullscreen

struct WindowAccessor: NSViewRepresentable {
    let onWindow: (NSWindow) -> Void

    func makeNSView(context: Context) -> WindowReaderView {
        let view = WindowReaderView()
        view.onWindow = onWindow
        return view
    }

    func updateNSView(_ nsView: WindowReaderView, context: Context) {
        nsView.onWindow = onWindow
        if let window = nsView.window {
            onWindow(window)
        }
    }
}

final class WindowReaderView: NSView {
    var onWindow: ((NSWindow) -> Void)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let window {
            onWindow?(window)
        }
    }

    // purely a probe, never eats clicks
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

// MARK: - delegate proxy

// windowDidFailToEnterFullScreen only exists as a delegate callback (no notification), and the window's
// delegate belongs to swiftui. so this sits in front of it: the two fullscreen failure callbacks are ours,
// everything else (and those two as well) goes straight thru to swiftui's delegate via objc forwarding
@MainActor
final class WindowDelegateProxy: NSObject, NSWindowDelegate {
    // strong on purpose: the window only holds its delegate weakly, once we replace it nobody else might.
    // unsafe bc the objc forwarding hooks below are nonisolated, but it's only ever written on main
    nonisolated(unsafe) private var original: NSWindowDelegate?
    private weak var window: NSWindow?
    var onFailToEnterFullScreen: (() -> Void)?
    var onFailToExitFullScreen: (() -> Void)?
    // the content aspect to hold during a live drag resize, nil == free (aspect lock off / fullscreen)
    var lockedAspect: (() -> CGSize?)?

    // (re)wraps whatever delegate the window has right now, cheap to call on every swiftui update
    func install(on window: NSWindow) {
        if window.delegate === self, self.window === window { return }
        if let current = window.delegate, current !== self {
            original = current
        }
        self.window = window
        window.delegate = self
    }

    nonisolated override func responds(to selector: Selector!) -> Bool {
        super.responds(to: selector) || (original?.responds(to: selector) ?? false)
    }

    nonisolated override func forwardingTarget(for selector: Selector!) -> Any? {
        if let original, original.responds(to: selector) {
            return original
        }
        return super.forwardingTarget(for: selector)
    }

    func windowDidFailToEnterFullScreen(_ window: NSWindow) {
        original?.windowDidFailToEnterFullScreen?(window)
        onFailToEnterFullScreen?()
    }

    func windowDidFailToExitFullScreen(_ window: NSWindow) {
        original?.windowDidFailToExitFullScreen?(window)
        onFailToExitFullScreen?()
    }

    // real edge-to-edge fullscreen: auto-hide menu bar + dock so nothing stays pinned over the video
    func window(_ window: NSWindow, willUseFullScreenPresentationOptions proposedOptions: NSApplication.PresentationOptions = []) -> NSApplication.PresentationOptions {
        [.fullScreen, .autoHideMenuBar, .autoHideDock]
    }

    // aspect lock, the only place it lives: shapes the user's own corner / edge drags and nothing else.
    // tiling, window -> fill, zoom + fullscreen set frames programmatically (not a live resize) and always
    // get the whole tile
    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        let proposed = original?.windowWillResize?(sender, to: frameSize) ?? frameSize
        guard sender.inLiveResize, !sender.styleMask.contains(.fullScreen),
              let aspect = lockedAspect?(), aspect.width > 0, aspect.height > 0 else { return proposed }
        return Self.constrain(proposed, of: sender, aspect: aspect.width / aspect.height)
    }

    // zoom / fill: edge to edge over the screen's visible area, the video letterboxes inside the canvas
    func windowWillUseStandardFrame(_ window: NSWindow, defaultFrame newFrame: NSRect) -> NSRect {
        window.screen?.visibleFrame ?? newFrame
    }

    // follows whichever edge the user is really dragging, then derives the other one from the aspect
    static func constrain(_ proposed: NSSize, of window: NSWindow, aspect: CGFloat) -> NSSize {
        let current = window.contentRect(forFrameRect: window.frame).size
        var content = window.contentRect(forFrameRect: NSRect(origin: .zero, size: proposed)).size
        guard current.width > 0, current.height > 0, content.width > 0, content.height > 0 else { return proposed }
        let widthChange = abs(content.width - current.width) / current.width
        let heightChange = abs(content.height - current.height) / current.height
        if widthChange >= heightChange {
            content.height = (content.width / aspect).rounded()
        } else {
            content.width = (content.height * aspect).rounded()
        }
        // never below the window's own minimum, grow both sides together if needed
        let minimum = window.contentMinSize
        let grow = max(minimum.width / max(content.width, 1), minimum.height / max(content.height, 1), 1)
        content = NSSize(width: (content.width * grow).rounded(), height: (content.height * grow).rounded())
        return window.frameRect(forContentRect: NSRect(origin: .zero, size: content)).size
    }
}

// MARK: - window interaction

// lives right above the metal canvas + below every hud overlay, so it only ever sees clicks that landed on
// the bare video. a press only becomes a window drag once the pointer really moves (> 3 pt), and fullscreen
// only toggles on a double click this view tracked itself: two clean clicks on the video, both while the
// window was already key, no popover open, close in time + space, below the titlebar / top bar strip. any
// click anywhere else in the app in between (a button, a popover, a pill) breaks the pair, so a click on
// the hud followed by a click on the video can never read as a double click. it also reports real pointer
// movement + clicks itself, so waking the hud never depends on swiftui hover making it thru an appkit view
struct WindowInteractionView: NSViewRepresentable {
    var onActivity: () -> Void = {}
    // only true while live video is on screen: the standby screen never toggles fullscreen
    var canToggleFullScreen: () -> Bool = { true }
    var isPopoverOpen: () -> Bool = { false }
    var isHUDVisible: () -> Bool = { true }
    let onDoubleClick: () -> Void

    func makeNSView(context: Context) -> WindowInteractionNSView {
        let view = WindowInteractionNSView()
        configure(view)
        return view
    }

    func updateNSView(_ nsView: WindowInteractionNSView, context: Context) {
        configure(nsView)
    }

    private func configure(_ view: WindowInteractionNSView) {
        view.onActivity = onActivity
        view.onDoubleClick = onDoubleClick
        view.canToggleFullScreen = canToggleFullScreen
        view.isPopoverOpen = isPopoverOpen
        view.isHUDVisible = isHUDVisible
    }
}

final class WindowInteractionNSView: NSView {
    // jitter below this (trackpad noise, a resting hand) isn't activity
    static let movementThreshold: CGFloat = 1.5
    // a press has to travel this far before it turns into a window drag
    static let dragThreshold: CGFloat = 3.0
    // the two clicks of a double click have to land this close together
    static let doubleClickSlop: CGFloat = 6.0
    // windowed: never less than the unified titlebar + top bar band
    static let minimumTopStrip: CGFloat = 54
    // fullscreen w/ the hud up: the top bar's band
    static let fullScreenHUDStrip: CGFloat = 56

    var onActivity: (() -> Void)?
    var onDoubleClick: (() -> Void)?
    var canToggleFullScreen: () -> Bool = { true }
    var isPopoverOpen: () -> Bool = { false }
    var isHUDVisible: () -> Bool = { true }

    private var lastMovePoint: NSPoint?

    // the press in progress
    private var downEvent: NSEvent?
    private var downPoint: NSPoint = .zero
    private var wasKeyOnDown = false
    private var hadOpenPopoverOnDown = false
    private var dragged = false
    // the last clean single click on the video, the only thing a second click may pair w/
    private var lastCleanTap: (time: TimeInterval, point: NSPoint)?
    private var clickMonitor: Any?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        // .activeAlways: an always on top window you're not typing into still wakes its hud on hover
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    // MARK: foreign click monitor

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil { removeClickMonitor() }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            removeClickMonitor()
            resetPress()
        } else if clickMonitor == nil {
            // sees every left click in the app before it's dispatched: one that won't land on this view
            // (a hud button, a pill, a popover, another window) breaks any half finished double click
            clickMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
                MainActor.assumeIsolated {
                    self?.noteClick(event)
                }
                return event
            }
        }
    }

    private func removeClickMonitor() {
        if let clickMonitor {
            NSEvent.removeMonitor(clickMonitor)
        }
        clickMonitor = nil
    }

    private func noteClick(_ event: NSEvent) {
        guard lastCleanTap != nil else { return }
        guard let window, event.window === window, let contentView = window.contentView else {
            lastCleanTap = nil
            return
        }
        // the same hit test appkit dispatches w/: from the window's frame view (so titlebar buttons count
        // as somewhere else too). hitTest takes the point in the receiver's superview space
        let root = contentView.superview ?? contentView
        let point = root.superview?.convert(event.locationInWindow, from: nil) ?? event.locationInWindow
        guard let hit = root.hitTest(point), hit === self || hit.isDescendant(of: self) else {
            lastCleanTap = nil
            return
        }
    }

    // MARK: pointer

    override func mouseMoved(with event: NSEvent) {
        let point = event.locationInWindow
        if let last = lastMovePoint, hypot(point.x - last.x, point.y - last.y) <= Self.movementThreshold { return }
        lastMovePoint = point
        onActivity?()
    }

    override func mouseExited(with event: NSEvent) {
        lastMovePoint = nil
    }

    // we drag by hand (performDrag), the background drag heuristics would fight it
    override var mouseDownCanMoveWindow: Bool { false }

    // the first click on an inactive window should already grab it
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override var isFlipped: Bool { true }

    override func mouseDown(with event: NSEvent) {
        onActivity?()
        guard let window else { return }
        // never drag right here: a plain click must stay a click (performDrag swallows the mouse up)
        downEvent = event
        downPoint = convert(event.locationInWindow, from: nil)
        wasKeyOnDown = window.isKeyWindow
        hadOpenPopoverOnDown = isPopoverOpen()
        dragged = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard !dragged, let window, let downEvent, !window.styleMask.contains(.fullScreen) else { return }
        let point = convert(event.locationInWindow, from: nil)
        guard hypot(point.x - downPoint.x, point.y - downPoint.y) > Self.dragThreshold else { return }
        dragged = true
        lastCleanTap = nil
        // appkit's own drag (snapping, spaces, tiling), started from the original press
        window.performDrag(with: downEvent)
    }

    override func mouseUp(with event: NSEvent) {
        defer { resetPress() }
        guard let window else { return }
        // a drag, the click that activated the window, or the click that dismissed a popover is never half
        // of a double click
        if dragged || !wasKeyOnDown || hadOpenPopoverOnDown {
            lastCleanTap = nil
            return
        }

        let point = convert(event.locationInWindow, from: nil)
        let strip: CGFloat
        if window.styleMask.contains(.fullScreen) {
            strip = isHUDVisible() ? Self.fullScreenHUDStrip : 0
        } else {
            strip = max(window.frame.height - window.contentLayoutRect.height, Self.minimumTopStrip)
        }
        let belowStrip = point.y > strip

        switch event.clickCount {
        case 1:
            lastCleanTap = belowStrip ? (time: event.timestamp, point: point) : nil
        case 2:
            let tap = lastCleanTap
            lastCleanTap = nil
            guard belowStrip, canToggleFullScreen(), let tap,
                  event.timestamp - tap.time <= NSEvent.doubleClickInterval,
                  hypot(point.x - tap.point.x, point.y - tap.point.y) <= Self.doubleClickSlop else { return }
            onDoubleClick?()
        default:
            // triple clicks + beyond are never a fullscreen toggle
            lastCleanTap = nil
        }
    }

    private func resetPress() {
        downEvent = nil
        dragged = false
        wasKeyOnDown = false
        hadOpenPopoverOnDown = false
    }
}
