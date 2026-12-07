import Foundation
import PrismHDRCore

// `PrismHDR --probe-elgato` prints the card's live hdmi state + raw infoframes and exits. strictly read
// only (only GET style at commands), so it's safe to run any time, even next to elgato studio
//
// exit codes: 0 everything answered, 1 the card answered but some queries failed, 2 no card on usb,
// 3 the usb queue didn't come back in time
if CommandLine.arguments.contains("--probe-elgato") {
    exit(ElgatoProbe.run())
}

PrismHDRApp.main()

enum ElgatoProbe {
    static func run() -> Int32 {
        let controller = Elgato4KXController()
        guard let snapshot = controller.performBlocking(timeout: .seconds(20), { $0.readSnapshot() }) else {
            print("the usb queue didn't answer within 20s (wedged card?)")
            return 3
        }
        func line(_ label: String, _ value: String?) {
            print(label.padding(toLength: 18, withPad: " ", startingAt: 0) + (value ?? "—"))
        }
        guard let device = snapshot.device else {
            print("no elgato 4k x found: \(snapshot.errors.joined(separator: ", "))")
            return 2
        }
        line("device", "\(device.productName) \(String(format: "%04X:%04X", device.vendorID, device.productID)) serial \(device.serial)")
        line("usb", "\(device.speedLabel) · \(device.identity)")
        line("firmware", snapshot.firmware)
        line("cable", snapshot.signal.cableConnected.map { $0 ? "connected" : "unplugged" })
        line("video stable", snapshot.signal.videoStable.map { $0 ? "yes" : "no" })
        line("timing", snapshot.signal.timing.map { timing in
            var text = timing.description
            if timing.hTotal > 0 { text += "  total \(timing.hTotal)×\(timing.vTotal)" }
            if let clock = timing.pixelClockMHz { text += String(format: "  %.2f MHz", clock) }
            return text
        })
        line("hdr (drm)", drmText(snapshot))
        line("avi", snapshot.signal.avi?.summary)
        line("spd", snapshot.signal.spd.map { "\($0.vendor) / \($0.product) (\($0.sourceTypeLabel))" })
        line("vrr (vtem)", vtemText(snapshot))
        line("card tone map", snapshot.cardToneMappingEnabled.map { $0 ? "ON (card outputs sdr)" : "OFF (raw hdr passthrough)" })
        line("hdr2sdr engaged", snapshot.hdr2sdrEngaged.map { $0 ? "yes" : "no" })
        line("telemetry", snapshot.signal.telemetryLabel)
        print("")
        for (name, bytes) in [("timing", snapshot.raw.timing), ("drm", snapshot.raw.drm), ("avi", snapshot.raw.avi),
                              ("spd", snapshot.raw.spd), ("vtem", snapshot.raw.vtem), ("color range", snapshot.raw.colorRange)] where !bytes.isEmpty {
            print("raw \(name):")
            print(HDMIInfoFrameParser.hexDump(bytes))
        }
        if !snapshot.errors.isEmpty {
            print("\nerrors (elgato studio running at the same time causes most of these):")
            snapshot.errors.forEach { print("  - \($0)") }
            return 1
        }
        return 0
    }

    // a failed read is not the same thing as "the source is sdr"
    private static func drmText(_ snapshot: ElgatoSnapshot) -> String {
        if let hdr = snapshot.signal.hdr {
            return "\(hdr.summary)  [\(hdr.layout.rawValue)]"
        }
        if snapshot.signal.cableConnected == false {
            return "no hdmi cable"
        }
        if snapshot.raw.drm.isEmpty {
            return "drm read failed (see errors) - hdr state unknown"
        }
        if !snapshot.raw.drm.contains(where: { $0 != 0 }) {
            return "no drm infoframe (sdr)"
        }
        return "unrecognised drm reply - hdr state unknown"
    }

    private static func vtemText(_ snapshot: ElgatoSnapshot) -> String {
        if let vtem = snapshot.signal.vtem {
            return vtem.summary
        }
        if snapshot.raw.vtem.isEmpty {
            return snapshot.signal.cableConnected == false ? "no hdmi cable" : "vtem read failed (see errors)"
        }
        return HDMIInfoFrameParser.classifyVTEM(snapshot.raw.vtem) == .empty ? "no vtem (vrr off)" : "unrecognised vtem reply"
    }
}
