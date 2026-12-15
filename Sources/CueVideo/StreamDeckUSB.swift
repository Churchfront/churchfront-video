import Foundation
import AppKit
import IOKit
import IOKit.hid
import ImageIO
import UniformTypeIdentifiers

// Elgato Stream Decks over USB, with no Elgato software needed. The USB messages follow the
// python-elgato-streamdeck project's description of them (MIT).

/// One kind of Stream Deck: how many keys, how big, and how it wants its pictures.
struct DeckModel: Equatable {
    /// newer: JPEG pictures in 1024-byte pieces. mini and first: BMP pictures, each its own way.
    enum Wire { case newer, mini, first }
    let name: String
    let columns: Int, rows: Int
    /// A key's picture, in pixels each way.
    let pixels: Int
    let wire: Wire
    /// Pictures go to the deck upside down (turned 180°).
    var upsideDown = true
    /// The Neo's two touch buttons, left and right of its info bar: the page before and after.
    var pageKeys = false
    var keys: Int { columns * rows }

    static let vendor = 0x0FD9

    static func find(_ product: Int) -> DeckModel? {
        switch product {
        case 0x006D, 0x0080, 0x00A5, 0x00B9: return standard
        case 0x006C, 0x008F, 0x00BA: return xl
        case 0x0063, 0x0090, 0x00B3, 0x00B8: return mini
        case 0x0084: return plus
        case 0x009A: return neo
        case 0x0060: return DeckModel(name: "Stream Deck (first model)", columns: 5, rows: 3, pixels: 72, wire: .first)
        default: return nil
        }
    }

    static let standard = DeckModel(name: "Stream Deck", columns: 5, rows: 3, pixels: 72, wire: .newer)
    static let xl = DeckModel(name: "Stream Deck XL", columns: 8, rows: 4, pixels: 96, wire: .newer)
    static let mini = DeckModel(name: "Stream Deck Mini", columns: 3, rows: 2, pixels: 80, wire: .mini)
    static let plus = DeckModel(name: "Stream Deck +", columns: 4, rows: 2, pixels: 120, wire: .newer, upsideDown: false)
    static let neo = DeckModel(name: "Stream Deck Neo", columns: 4, rows: 2, pixels: 96, wire: .newer, pageKeys: true)

    // MARK: Messages

    var resetMessage: [UInt8] {
        wire == .newer ? pad([0x03, 0x02], 32) : pad([0x0B, 0x63], 17)
    }

    func brightnessMessage(_ percent: Int) -> [UInt8] {
        let p = UInt8(min(100, max(0, percent)))
        return wire == .newer ? pad([0x03, 0x08, p], 32) : pad([0x05, 0x55, 0xAA, 0xD1, 0x01, p], 17)
    }

    /// A key's picture cut into the messages that send it.
    func imageMessages(key: Int, _ image: [UInt8]) -> [[UInt8]] {
        let length = wire == .first ? 8191 : 1024
        let piece: Int
        switch wire {
        case .newer: piece = length - 8
        case .mini: piece = length - 16
        case .first: piece = (image.count + 1) / 2
        }
        var out: [[UInt8]] = [], at = 0, page = 0
        while at < image.count {
            let n = min(piece, image.count - at)
            let last: UInt8 = at + n == image.count ? 1 : 0
            var m: [UInt8]
            switch wire {
            case .newer:
                m = [0x02, 0x07, UInt8(key), last, UInt8(n & 0xFF), UInt8(n >> 8), UInt8(page & 0xFF), UInt8(page >> 8)]
            case .mini:
                m = pad([0x02, 0x01, UInt8(page), 0, last, UInt8(key + 1)], 16)
            case .first:
                m = pad([0x02, 0x01, UInt8(page + 1), 0, last, UInt8(mirrored(key) + 1)], 16)
            }
            m += image[at..<(at + n)]
            out.append(pad(m, length))
            at += n; page += 1
        }
        return out
    }

    /// Which keys are down, from a message the deck sent. Nil when it's about something else
    /// (a dial or the touch strip on the Stream Deck +).
    func pressed(_ m: [UInt8]) -> [Bool]? {
        guard m.first == 0x01 else { return nil }
        let start = wire == .newer ? 4 : 1
        if wire == .newer, m.count > 1, m[1] != 0 { return nil }
        let count = keys + (pageKeys ? 2 : 0)
        guard m.count >= start + count else { return nil }
        let raw = m[start..<(start + count)].map { $0 != 0 }
        return wire == .first ? (0..<keys).map { raw[mirrored($0)] } : raw
    }

    /// The first model counts its keys from the right.
    private func mirrored(_ key: Int) -> Int { key - key % columns + (columns - 1 - key % columns) }
    private func pad(_ b: [UInt8], _ n: Int) -> [UInt8] { b.count >= n ? b : b + [UInt8](repeating: 0, count: n - b.count) }

    // MARK: Pictures

    /// A key's picture (drawn the right way up, `pixels` square) in the form this deck takes.
    func encode(_ image: CGImage) -> [UInt8] {
        switch wire {
        case .newer:
            let data = NSMutableData()
            guard let turned = redraw(image, turn: upsideDown ? .half : .none),
                  let d = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return [] }
            CGImageDestinationAddImage(d, turned, [kCGImageDestinationLossyCompressionQuality: 0.92] as CFDictionary)
            return CGImageDestinationFinalize(d) ? [UInt8](data as Data) : []
        case .first: return bmp(redraw(image, turn: .half))
        case .mini: return bmp(redraw(image, turn: .miniWay))
        }
    }

    private enum Turn { case none, half, miniWay }

    private func context() -> CGContext? {
        CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: pixels * 4,
                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
    }

    private func redraw(_ image: CGImage, turn: Turn) -> CGImage? {
        guard let c = context() else { return nil }
        let p = CGFloat(pixels)
        switch turn {
        case .none: break
        case .half: c.translateBy(x: p, y: p); c.scaleBy(x: -1, y: -1)
        // A quarter turn to the left, then flipped top to bottom.
        case .miniWay: c.concatenate(CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: p, ty: 0).concatenating(CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: p)))
        }
        c.draw(image, in: CGRect(x: 0, y: 0, width: p, height: p))
        return c.makeImage()
    }

    /// A 24-bit BMP file.
    private func bmp(_ image: CGImage?) -> [UInt8] {
        guard let image, let c = context() else { return [] }
        c.draw(image, in: CGRect(x: 0, y: 0, width: pixels, height: pixels))
        guard let d = c.data?.assumingMemoryBound(to: UInt8.self) else { return [] }
        let body = pixels * pixels * 3
        func le(_ v: Int, _ n: Int) -> [UInt8] { (0..<n).map { UInt8((v >> (8 * $0)) & 0xFF) } }
        var out: [UInt8] = [0x42, 0x4D] + le(54 + body, 4) + le(0, 4) + le(54, 4)
        out += le(40, 4) + le(pixels, 4) + le(pixels, 4) + le(1, 2) + le(24, 2) + le(0, 4) + le(body, 4) + le(3780, 4) + le(3780, 4) + le(0, 8)
        out.reserveCapacity(54 + body)
        // BMP rows run bottom to top; the context's first row in memory is the top one.
        for y in stride(from: pixels - 1, through: 0, by: -1) {
            for x in 0..<pixels {
                let i = (y * pixels + x) * 4
                out.append(d[i + 2]); out.append(d[i + 1]); out.append(d[i])
            }
        }
        return out
    }
}

/// Where a deck's messages go: the USB device, or a pretend one in tests.
protocol DeckLink: AnyObject {
    func output(_ message: [UInt8])
    func feature(_ message: [UInt8])
}

/// A Stream Deck plugged into this Mac.
final class USBDeck: DeckLink {
    let device: IOHIDDevice
    let model: DeckModel
    /// Called on the main thread with the deck's messages.
    var heard: ([UInt8]) -> Void = { _ in }
    private let queue = DispatchQueue(label: "cuevideo.streamdeck")
    private let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 1024)

    init(device: IOHIDDevice, model: DeckModel) { self.device = device; self.model = model }
    deinit { buffer.deallocate() }

    func open() -> Bool {
        guard IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone)) == kIOReturnSuccess else { return false }
        IOHIDDeviceRegisterInputReportCallback(device, buffer, 1024, { context, _, _, _, _, report, length in
            guard let context else { return }
            let deck = Unmanaged<USBDeck>.fromOpaque(context).takeUnretainedValue()
            deck.heard([UInt8](UnsafeBufferPointer(start: report, count: length)))
        }, Unmanaged.passUnretained(self).toOpaque())
        IOHIDDeviceScheduleWithRunLoop(device, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        return true
    }

    func close() {
        IOHIDDeviceRegisterInputReportCallback(device, buffer, 1024, nil, nil)
        IOHIDDeviceUnscheduleFromRunLoop(device, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        queue.sync {}   // let what's already on its way out finish
        IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone))
    }

    func output(_ m: [UInt8]) { send(m, kIOHIDReportTypeOutput) }
    func feature(_ m: [UInt8]) { send(m, kIOHIDReportTypeFeature) }
    private func send(_ m: [UInt8], _ type: IOHIDReportType) {
        queue.async { [device] in _ = IOHIDDeviceSetReport(device, type, CFIndex(m[0]), m, m.count) }
    }
}
