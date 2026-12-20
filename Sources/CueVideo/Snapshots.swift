import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import Vision
import CueATEM

/// Still pictures from the cameras, measured for color, so Claude can compare them.
enum Snapshots {
    struct Result {
        var info: [String: Any]
        var image: [String: Any]?
        /// The same measurements as numbers, for matching cameras. Nil when there was no picture.
        var reading: PictureReading? = nil
    }

    /// Measuring (face finding included) happens here, one picture at a time, off the main thread.
    private static let measuring = DispatchQueue(label: "CueVideo.Snapshots.measuring", qos: .userInitiated)

    /// The pictures' results as they come in: written only on `measuring`, read once all are in.
    private final class Collected: @unchecked Sendable {
        var results: [Result?]
        init(_ n: Int) { results = Array(repeating: nil, count: n) }
    }

    /// - role: which of an RTSP camera's streams to read. `.monitor` (usually the main, full
    ///   size stream) finds smaller faces than the tiles' small stream; it waits longer for the
    ///   stream to start.
    static func take(_ cams: [PTZCamera], pictures: Bool, role: PictureRole = .tile, done: @escaping ([Result]) -> Void) {
        let collected = Collected(cams.count)
        let group = DispatchGroup()
        for (i, c) in cams.enumerated() {
            group.enter()
            func finish(_ img: CGImage?) { measuring.async { record(img) } }
            func record(_ img: CGImage?) {
                defer { group.leave() }
                guard let img else { collected.results[i] = Result(info: ["camera": c.name, "error": "No picture from \(c.name)."]); return }
                let rd = reading(img)
                var info = rd.map(measure) ?? [:]
                info["camera"] = c.name
                var image: [String: Any]?
                if pictures, let small = jpeg(img, width: 640) {
                    image = ["label": c.name, "mimeType": "image/jpeg", "data": small.base64EncodedString()]
                }
                collected.results[i] = Result(info: info, image: image, reading: rd)
            }
            // A camera seen over RTSP or NDI: take the next frame of its picture (waiting up to
            // 4 s, or 8 s for a monitor's stream, for it to start if nothing is showing it now).
            let isCanon: Bool = { if case .canon? = CameraPicture.of(c, role: role) { return true }; return false }()
            if !isCanon {
                DispatchQueue.main.async {
                    guard let picture = CameraPicture.of(c, role: role) else {
                        measuring.async {
                            collected.results[i] = Result(info: ["camera": c.name, "error": "\(c.name) has no picture in Churchfront Video. Set its picture (RTSP or NDI) in Setup, Cameras."])
                            group.leave()
                        }
                        return
                    }
                    picture.retain()
                    var tries = 0
                    func look() {
                        if let img = picture.liveImage { picture.release(); finish(img); return }
                        tries += 1
                        if tries > (role == .monitor ? 80 : 40) { picture.release(); finish(nil); return }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { look() }
                    }
                    look()
                }
                continue
            }
            let port = c.port == 80 ? "" : ":\(c.port)"
            guard let url = URL(string: "http://\(c.host)\(port)/-wvhttp-01-/image.cgi") else { group.leave(); continue }
            var r = URLRequest(url: url, timeoutInterval: 5)
            r.cachePolicy = .reloadIgnoringLocalCacheData
            URLSession.shared.dataTask(with: r) { data, _, _ in
                finish(data.flatMap { CGImageSourceCreateWithData($0 as CFData, nil) }.flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
            }.resume()
        }
        group.notify(queue: measuring) {
            let out = collected.results.compactMap { $0 }
            DispatchQueue.main.async { done(out) }
        }
    }

    /// Averages over a 160×90 copy: color, cast, brightness, clipping.
    static func measure(_ img: CGImage) -> [String: Any] { reading(img).map(measure) ?? [:] }

    static func measure(_ m: PictureReading) -> [String: Any] {
        func r2(_ v: Double) -> NSDecimalNumber { NSDecimalNumber(string: String(format: "%.2f", v)) }
        var d: [String: Any] = [
            "average_rgb": [Int(m.averageRed), Int(m.averageGreen), Int(m.averageBlue)],
            "brightness": Int(m.brightness),
            "clipped_percent": r2(m.clipped),
            "crushed_percent": r2(m.crushed),
        ]
        if let rg = m.redOverGreen, let bg = m.blueOverGreen {
            d["red_over_green"] = r2(rg)
            d["blue_over_green"] = r2(bg)
            d["cast"] = rg - bg > 0.06 ? "warm (orange)" : (bg - rg > 0.06 ? "cool (blue)" : "neutral")
        }
        if let f = m.face {
            var face: [String: Any] = [
                "brightness": Int(f.brightness),
                "clipped_percent": r2(f.clipped),
                "box": [r2(f.box.minX), r2(f.box.minY), r2(f.box.width), r2(f.box.height)],
            ]
            if let r = f.red, let g = f.green, let b = f.blue {
                face["skin_rgb"] = [Int(r), Int(g), Int(b)]
                face["red_over_green"] = r2(r / g)
                face["blue_over_green"] = r2(b / g)
            }
            d["face"] = face
        }
        return d
    }

    /// The picture's averages over a 160×90 copy, as numbers.
    static func reading(_ img: CGImage) -> PictureReading? {
        let w = 160, h = 90
        var px = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.interpolationQuality = .medium
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        var r = 0.0, g = 0.0, b = 0.0, clipped = 0, crushed = 0
        var nr = 0.0, ng = 0.0, nb = 0.0, nn = 0.0  // mid-tones only, for the color cast
        for i in stride(from: 0, to: px.count, by: 4) {
            let R = Double(px[i]), G = Double(px[i + 1]), B = Double(px[i + 2])
            r += R; g += G; b += B
            let y = 0.2126 * R + 0.7152 * G + 0.0722 * B
            if y > 250 { clipped += 1 } else if y < 8 { crushed += 1 }
            if y > 40, y < 220 { nr += R; ng += G; nb += B; nn += 1 }
        }
        let n = Double(w * h)
        var m = PictureReading(averageRed: r / n, averageGreen: g / n, averageBlue: b / n,
                               brightness: (0.2126 * r + 0.7152 * g + 0.0722 * b) / n,
                               clipped: Double(clipped) / n * 100, crushed: Double(crushed) / n * 100)
        if nn > 50, ng > 0, nr > 0, nb > 0 { m.midRed = nr / nn; m.midGreen = ng / nn; m.midBlue = nb / nn }
        m.face = faceBoxes(img).lazy.compactMap { skin(img, face: $0) }.first
        return m
    }

    /// Faces in the picture, largest first, 0 to 1 with the origin top left (Apple's Vision,
    /// on this Mac). Only where the face is: nothing about who it is.
    static func faceBoxes(_ img: CGImage) -> [CGRect] {
        let req = VNDetectFaceRectanglesRequest()
        do { try VNImageRequestHandler(cgImage: img).perform([req]) } catch { return [] }
        return (req.results ?? [])
            .filter { $0.confidence >= 0.5 && $0.boundingBox.width >= 0.02 }
            .map { o in let b = o.boundingBox; return CGRect(x: b.minX, y: 1 - b.maxY, width: b.width, height: b.height) }
            .sorted { $0.width * $0.height > $1.width * $1.height }
    }

    /// The skin in the middle of a face (`face` 0 to 1, origin top left): across the cheeks,
    /// from below the eyes to the chin, so hair, eyes and the background are left out. Nil
    /// when the face is too small to read.
    static func skin(_ img: CGImage, face: CGRect) -> FaceSample? {
        let W = CGFloat(img.width), H = CGFloat(img.height)
        let patch = CGRect(x: face.minX + face.width * 0.22, y: face.minY + face.height * 0.48,
                           width: face.width * 0.56, height: face.height * 0.37)
        let r = CGRect(x: patch.minX * W, y: patch.minY * H, width: patch.width * W, height: patch.height * H)
            .integral.intersection(CGRect(x: 0, y: 0, width: W, height: H))
        guard r.width >= 6, r.height >= 5, let crop = img.cropping(to: r) else { return nil }
        // At most 48 pixels across: enough to average, and a clipped pixel stays a clipped pixel.
        let k = min(1, 48 / r.width)
        let w = max(1, Int(r.width * k)), h = max(1, Int(r.height * k))
        var px = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.interpolationQuality = .low
        ctx.draw(crop, in: CGRect(x: 0, y: 0, width: w, height: h))
        var y = 0.0, clipped = 0, sr = 0.0, sg = 0.0, sb = 0.0, ns = 0.0
        for i in stride(from: 0, to: px.count, by: 4) {
            let R = Double(px[i]), G = Double(px[i + 1]), B = Double(px[i + 2])
            let l = 0.2126 * R + 0.7152 * G + 0.0722 * B
            y += l
            if max(R, G, B) >= 250 { clipped += 1; continue }
            if l > 25 { sr += R; sg += G; sb += B; ns += 1 }
        }
        let n = Double(w * h)
        var f = FaceSample(box: face, brightness: y / n, clipped: Double(clipped) / n * 100)
        if ns >= max(12, n * 0.3), sr > 0, sg > 0, sb > 0 { f.red = sr / ns; f.green = sg / ns; f.blue = sb / ns }
        return f
    }

    static func jpeg(_ img: CGImage, width: Int) -> Data? {
        let h = Int(Double(width) * Double(img.height) / Double(max(1, img.width)))
        guard let ctx = CGContext(data: nil, width: width, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: width, height: h))
        guard let small = ctx.makeImage() else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, small, [kCGImageDestinationLossyCompressionQuality: 0.75] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }
}
