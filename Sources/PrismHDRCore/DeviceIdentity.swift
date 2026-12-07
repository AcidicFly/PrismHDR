import Foundation

// ties the three views of one physical capture card together: the avfoundation video device, its usb
// audio interface, and the IOKit usb device the AT protocol talks to. pure string work so it's testable
// w/o hardware (the fixtures in the tests are the real 4k x strings from macos 26)

// MARK: - usb identity of a uvc camera

public struct USBCameraIdentity: Sendable, Hashable {
    public var locationID: UInt32
    public var vendorID: UInt16
    public var productID: UInt16

    public init(locationID: UInt32, vendorID: UInt16, productID: UInt16) {
        self.locationID = locationID
        self.vendorID = vendorID
        self.productID = productID
    }

    // avfoundation names uvc cameras "0x" + location id + vid + pid as one hex number, e.g. the 4k x at
    // location 0x01200000 is "0x12000000fd9009b". anything else (continuity camera uuids, ...) is nil
    public init?(avCaptureUniqueID: String) {
        guard avCaptureUniqueID.hasPrefix("0x") || avCaptureUniqueID.hasPrefix("0X") else { return nil }
        let hex = avCaptureUniqueID.dropFirst(2)
        guard (9...16).contains(hex.count), let value = UInt64(hex, radix: 16) else { return nil }
        let vendor = UInt16(truncatingIfNeeded: value >> 16)
        let product = UInt16(truncatingIfNeeded: value)
        guard vendor != 0 else { return nil }
        self.init(locationID: UInt32(truncatingIfNeeded: value >> 32), vendorID: vendor, productID: product)
    }

    // "UVC Camera VendorID_4057 ProductID_155", decimal on purpose (that's what macos uses)
    public static func vendorProduct(fromModelID modelID: String) -> (vendor: UInt16, product: UInt16)? {
        func number(after key: String) -> UInt16? {
            guard let range = modelID.range(of: key) else { return nil }
            let digits = modelID[range.upperBound...].prefix { $0.isNumber }
            return UInt16(digits)
        }
        guard let vendor = number(after: "VendorID_"), let product = number(after: "ProductID_") else { return nil }
        return (vendor, product)
    }

    // the "0FD9:009B" token usb audio devices carry in their model id
    public var vendorProductToken: String {
        String(format: "%04X:%04X", vendorID, productID)
    }
}

// MARK: - pairing a video device w/ its audio interface

public struct CaptureDeviceDescriptor: Sendable, Equatable {
    public var uniqueID: String
    public var name: String
    public var modelID: String

    public init(uniqueID: String, name: String, modelID: String) {
        self.uniqueID = uniqueID
        self.name = name
        self.modelID = modelID
    }

    public var usbIdentity: USBCameraIdentity? { USBCameraIdentity(avCaptureUniqueID: uniqueID) }

    public var vendorProduct: (vendor: UInt16, product: UInt16)? {
        if let usb = usbIdentity { return (usb.vendorID, usb.productID) }
        return USBCameraIdentity.vendorProduct(fromModelID: modelID)
    }
}

public struct AudioDeviceCandidate: Sendable, Equatable {
    public var uniqueID: String
    public var name: String
    public var modelID: String
    // came back from the video device's AVCaptureDevice.linkedDevices
    public var isLinked: Bool

    public init(uniqueID: String, name: String, modelID: String, isLinked: Bool = false) {
        self.uniqueID = uniqueID
        self.name = name
        self.modelID = modelID
        self.isLinked = isLinked
    }
}

public enum AudioDeviceMatcher {
    // strictly the selected capture device's own audio, never "some microphone":
    //   1. avfoundation's own physical link
    //   2. same usb vid:pid in the audio model id, disambiguated by the usb serial when there's > 1
    //   3. identical device name (other uvc cards usually share it between video + audio)
    // nil == leave the speakers alone
    public static func bestMatch(video: CaptureDeviceDescriptor,
                                 usbSerial: String?,
                                 candidates: [AudioDeviceCandidate]) -> Int? {
        if let linked = candidates.firstIndex(where: \.isLinked) {
            return linked
        }
        if let (vendor, product) = video.vendorProduct {
            let token = String(format: "%04X:%04X", vendor, product)
            let sameModel = candidates.indices.filter { candidates[$0].modelID.uppercased().contains(token) }
            if let serial = usbSerial?.trimmingCharacters(in: .whitespaces), !serial.isEmpty,
               let exact = sameModel.first(where: { candidates[$0].uniqueID.contains(serial) }) {
                return exact
            }
            if sameModel.count == 1 {
                return sameModel[0]
            }
            if sameModel.count > 1 {
                // two identical cards and nothing to tell them apart, guessing would be worse than silence
                return nil
            }
        }
        let named = candidates.indices.filter { candidates[$0].name == video.name }
        return named.count == 1 ? named[0] : nil
    }
}
