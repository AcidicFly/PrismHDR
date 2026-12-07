import AppKit
import PrismHDRCore
import SwiftUI

// app entry: single edge to edge window, transparent titlebar, menu commands + bare key shortcuts,
// and the bounded quit path that puts the card's tone mapping back the way we found it

struct PrismHDRApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        Window("PrismHDR", id: "main") {
            ContentView()
                .environment(appDelegate.model)
                .frame(minWidth: 820, minHeight: 460)
                .preferredColorScheme(.dark)
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentMinSize)
        .defaultSize(width: 1280, height: 720)
        .commands {
            PrismCommands(model: appDelegate.model)
        }
    }
}

// MARK: - app delegate

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    // idle -> cleaning (restore running, every further quit request just waits) -> done (reply sent)
    enum TerminationPhase {
        case idle
        case cleaning
        case done
    }

    // one budget for *all* usb / at work on the way out, comfortably under the point where quitting
    // feels stuck
    static let terminationBudget: Duration = .milliseconds(1750)

    let model = AppModel()
    private var keyMonitor: Any?
    private var terminationPhase = TerminationPhase.idle

    func applicationDidFinishLaunching(_ notification: Notification) {
        // matters for `swift run`, where there's no Info.plist telling launch services we're a real app
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        model.start()
        installKeyMonitor()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        switch terminationPhase {
        case .done:
            return .terminateNow
        case .cleaning:
            // a second cmd-q while we're restoring: stay pending, the first request replies for both
            return .terminateLater
        case .idle:
            terminationPhase = .cleaning
            let deadline = ContinuousClock.now + Self.terminationBudget
            model.beginTermination(deadline: deadline) { [weak self] in
                guard let self, self.terminationPhase == .cleaning else { return }
                self.terminationPhase = .done
                sender.reply(toApplicationShouldTerminate: true)
            }
            return .terminateLater
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        model.terminateSynchronously()
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
        }
    }

    // bare (no modifier) keys: f fullscreen, space freeze, h hud, m mute, i calibration, esc to back out
    private func installKeyMonitor() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let handled = MainActor.assumeIsolated { () -> Bool in
                guard let self else { return false }
                return self.handleKeyDown(event)
            }
            return handled ? nil : event
        }
    }

    private func handleKeyDown(_ event: NSEvent) -> Bool {
        // our window only, never a sheet / panel / some other window that happens to be key
        guard let window = model.window, event.window === window, !model.isTerminating else { return false }
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad, .function])
        guard modifiers.isEmpty else { return false }
        let responder = window.firstResponder
        if Self.isTyping(responder) { return false }
        guard let key = BareKey(event: event) else { return false }
        // space belongs to a focused button / checkbox / popup (that's how you press it)
        if key == .freeze, responder is NSControl { return false }
        // a popover (format picker) gets esc first, that's how it closes
        if key == .escape, model.hud.popoverOpen { return false }
        // holding a key down must not machine gun toggles (still swallowed, so no system beep)
        if event.isARepeat { return true }

        switch key {
        case .fullScreen:
            model.toggleFullScreen()
        case .freeze:
            model.toggleFreeze()
            // the frozen state shows in the hud, so this one is worth revealing it for
            model.hud.registerActivity()
        case .hud:
            model.hud.toggle()
        case .mute:
            model.toggleMute(feedback: true)
        case .calibration:
            model.toggleCalibration()
        case .escape:
            if model.hud.calibrationOpen {
                model.toggleCalibration()
            } else if model.isFullScreen {
                model.toggleFullScreen()
            } else {
                return false
            }
        }
        return true
    }

    // only a real editable text view counts as typing (the field editor of a text field is one), a
    // selectable label or some random NSText subclass doesn't swallow shortcuts
    private static func isTyping(_ responder: NSResponder?) -> Bool {
        guard let textView = responder as? NSTextView else { return false }
        return textView.isEditable
    }
}

// the bare key shortcuts, matched by character first and by ansi key code as a fallback, so they keep
// working on non latin keyboard layouts where `f` doesn't produce an "f". the fallback only kicks in when
// the key typed something non ascii: on azerty the ansi `m` position types "," and must stay a comma
enum BareKey {
    case fullScreen
    case freeze
    case hud
    case mute
    case calibration
    case escape

    init?(event: NSEvent) {
        let characters = event.charactersIgnoringModifiers?.lowercased() ?? ""
        switch characters {
        case "f": self = .fullScreen
        case " ": self = .freeze
        case "h": self = .hud
        case "m": self = .mute
        case "i": self = .calibration
        case "\u{1b}": self = .escape
        default:
            guard characters.unicodeScalars.contains(where: { !$0.isASCII }) else { return nil }
            switch event.keyCode {
            case 3: self = .fullScreen // kVK_ANSI_F
            case 49: self = .freeze // kVK_Space
            case 4: self = .hud // kVK_ANSI_H
            case 46: self = .mute // kVK_ANSI_M
            case 34: self = .calibration // kVK_ANSI_I
            case 53: self = .escape // kVK_Escape
            default: return nil
            }
        }
    }
}

// MARK: - menu commands

struct PrismCommands: Commands {
    let model: AppModel

    var body: some Commands {
        CommandGroup(replacing: .newItem) {}

        CommandMenu("Capture") {
            Button(model.isFrozen ? "Resume Live" : "Freeze Frame") { model.toggleFreeze() }
                .keyboardShortcut("l", modifiers: .command)
            Button("Reconnect Capture Card") { model.reconnect() }
                .keyboardShortcut("r", modifiers: .command)
            if model.isDemoMode {
                Button(model.demoConnected ? "Simulate Disconnect" : "Simulate Connect") { model.toggleDemoConnection() }
                    .keyboardShortcut("d", modifiers: [.command, .shift])
            }
            Divider()
            Button("Take HDR Snapshot") { model.takeSnapshot() }
                .keyboardShortcut("s", modifiers: .command)
            Divider()
            Button(model.hardware.effectiveCardToneMapping ? "Switch Card to Raw HDR10" : "Switch Card to SDR Tone Mapping") {
                model.setCardToneMapping(!model.hardware.effectiveCardToneMapping)
            }
            .keyboardShortcut("t", modifiers: [.command, .shift])
            .disabled(!model.hardware.matchesSelectedCapture || model.hardware.isApplyingToneMapping)
            Button("Quit Elgato Studio") { model.quitElgatoStudio() }
                .disabled(!model.hardware.elgatoStudioRunning)
        }

        // the system already puts "Enter Full Screen" (ctrl-cmd-f / fn-f) in the view menu, so no second
        // copy here, just the hud bits
        CommandGroup(after: .toolbar) {
            Button(model.hud.calibrationOpen ? "Hide Calibration" : "Show Calibration") { model.toggleCalibration() }
                .keyboardShortcut("i", modifiers: .command)
            Button("Toggle HUD") { model.hud.toggle() }
                .keyboardShortcut("h", modifiers: [.command, .shift])
            Divider()
            Toggle("Split SDR / HDR Compare", isOn: Binding(get: { model.settings.splitCompare }, set: { model.settings.splitCompare = $0 }))
                .keyboardShortcut("1", modifiers: .command)
            Toggle("False Color Heatmap", isOn: Binding(get: { model.settings.falseColorHeatmap }, set: { model.settings.falseColorHeatmap = $0 }))
                .keyboardShortcut("2", modifiers: .command)
            Divider()
            Toggle("Always on Top", isOn: Binding(get: { model.settings.alwaysOnTop }, set: { model.settings.alwaysOnTop = $0 }))
                .keyboardShortcut("t", modifiers: .command)
            Toggle("Lock Aspect Ratio", isOn: Binding(get: { model.settings.aspectLock }, set: { model.settings.aspectLock = $0 }))
                .keyboardShortcut("a", modifiers: [.command, .shift])
            Divider()
        }

        CommandMenu("Audio") {
            Button(model.audio.isMuted ? "Unmute" : "Mute") { model.toggleMute(feedback: true) }
                .keyboardShortcut("m", modifiers: [.command, .shift])
            Button("Volume Up") { model.nudgeVolume(by: 0.1) }
                .keyboardShortcut(.upArrow, modifiers: .command)
            Button("Volume Down") { model.nudgeVolume(by: -0.1) }
                .keyboardShortcut(.downArrow, modifiers: .command)
        }
    }
}
