import Testing
@testable import PrismHDRCore

// pairing the selected video device w/ its own usb audio, using the strings macos 26 really reports for a
// 4k x (read off the live card) next to a built in mic + a second identical card

private enum LiveDevices {
    static let video = CaptureDeviceDescriptor(uniqueID: "0x12000000fd9009b",
                                               name: "Game Capture 4K X",
                                               modelID: "UVC Camera VendorID_4057 ProductID_155")
    static let cardAudio = AudioDeviceCandidate(uniqueID: "AppleUSBAudioEngine:Elgato:Game Capture 4K X:A7SNB546205JYV:3",
                                                name: "Game Capture 4K X",
                                                modelID: "Game Capture 4K X:0FD9:009B")
    static let secondCardAudio = AudioDeviceCandidate(uniqueID: "AppleUSBAudioEngine:Elgato:Game Capture 4K X:B9XQZ000000000:3",
                                                      name: "Game Capture 4K X",
                                                      modelID: "Game Capture 4K X:0FD9:009B")
    static let builtInMic = AudioDeviceCandidate(uniqueID: "BuiltInMicrophoneDevice",
                                                 name: "MacBook Pro Microphone",
                                                 modelID: "Digital Mic")
    static let usbMic = AudioDeviceCandidate(uniqueID: "AppleUSBAudioEngine:Shure:MV7:0001:1",
                                             name: "Shure MV7",
                                             modelID: "MV7:14ED:1012")
}

@Suite("usb camera identity")
struct USBCameraIdentityTests {
    @Test("avfoundation's uvc unique id is location + vid + pid")
    func parsesLiveID() throws {
        let identity = try #require(USBCameraIdentity(avCaptureUniqueID: LiveDevices.video.uniqueID))
        #expect(identity.locationID == 0x0120_0000)
        #expect(identity.vendorID == 0x0FD9)
        #expect(identity.productID == 0x009B)
        #expect(identity.vendorProductToken == "0FD9:009B")
        #expect(LiveDevices.video.usbIdentity == identity)
    }

    @Test("model id carries vid / pid in decimal")
    func modelID() throws {
        let pair = try #require(USBCameraIdentity.vendorProduct(fromModelID: LiveDevices.video.modelID))
        #expect(pair.vendor == 4057 && pair.product == 155)
        #expect(USBCameraIdentity.vendorProduct(fromModelID: "iPhone15,2") == nil)
    }

    @Test("non uvc ids aren't usb identities")
    func rejectsOthers() {
        #expect(USBCameraIdentity(avCaptureUniqueID: "4F0C2E7A-0E6B-4F0B-9C55-3D7B6C1A2B3C") == nil)
        #expect(USBCameraIdentity(avCaptureUniqueID: "0x") == nil)
        #expect(USBCameraIdentity(avCaptureUniqueID: "0xZZZZZZZZZZ") == nil)
        #expect(USBCameraIdentity(avCaptureUniqueID: "0x1200000000000000000") == nil)
        // vid 0 is never a real usb device
        #expect(USBCameraIdentity(avCaptureUniqueID: "0x1200000000009b") == nil)
    }
}

@Suite("audio device matching")
struct AudioDeviceMatcherTests {
    @Test("the card's own usb audio wins over the built in mic")
    func vidPidMatch() {
        let candidates = [LiveDevices.builtInMic, LiveDevices.usbMic, LiveDevices.cardAudio]
        #expect(AudioDeviceMatcher.bestMatch(video: LiveDevices.video, usbSerial: nil, candidates: candidates) == 2)
    }

    @Test("avfoundation's physical link beats everything")
    func linkedWins() {
        var linked = LiveDevices.usbMic
        linked.isLinked = true
        let candidates = [LiveDevices.cardAudio, linked]
        #expect(AudioDeviceMatcher.bestMatch(video: LiveDevices.video, usbSerial: nil, candidates: candidates) == 1)
    }

    @Test("two identical cards: the usb serial picks the right one")
    func serialDisambiguates() {
        let candidates = [LiveDevices.secondCardAudio, LiveDevices.cardAudio]
        #expect(AudioDeviceMatcher.bestMatch(video: LiveDevices.video, usbSerial: "A7SNB546205JYV", candidates: candidates) == 1)
        #expect(AudioDeviceMatcher.bestMatch(video: LiveDevices.video, usbSerial: " A7SNB546205JYV ", candidates: candidates) == 1)
    }

    @Test("two identical cards + no serial: silence beats guessing")
    func ambiguousIsNil() {
        let candidates = [LiveDevices.secondCardAudio, LiveDevices.cardAudio]
        #expect(AudioDeviceMatcher.bestMatch(video: LiveDevices.video, usbSerial: nil, candidates: candidates) == nil)
        #expect(AudioDeviceMatcher.bestMatch(video: LiveDevices.video, usbSerial: "", candidates: candidates) == nil)
    }

    @Test("no audio from this device: never route some unrelated mic")
    func neverAnUnrelatedMic() {
        let candidates = [LiveDevices.builtInMic, LiveDevices.usbMic]
        #expect(AudioDeviceMatcher.bestMatch(video: LiveDevices.video, usbSerial: "A7SNB546205JYV", candidates: candidates) == nil)
        #expect(AudioDeviceMatcher.bestMatch(video: LiveDevices.video, usbSerial: nil, candidates: []) == nil)
    }

    @Test("other uvc cards fall back to an identical name")
    func nameFallback() {
        let video = CaptureDeviceDescriptor(uniqueID: "0x14100000534d2109", name: "USB3 Video", modelID: "UVC Camera VendorID_21325 ProductID_8457")
        let audio = AudioDeviceCandidate(uniqueID: "AppleUSBAudioEngine:Unknown:USB3 Video:1:2", name: "USB3 Video", modelID: "USB3 Video:FFFF:0000")
        #expect(AudioDeviceMatcher.bestMatch(video: video, usbSerial: nil, candidates: [LiveDevices.builtInMic, audio]) == 1)
        // two devices w/ that name and nothing else to go on: no match
        #expect(AudioDeviceMatcher.bestMatch(video: video, usbSerial: nil, candidates: [audio, audio]) == nil)
    }
}
