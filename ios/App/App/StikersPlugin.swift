import Foundation
import UIKit
import Capacitor
import AVFoundation
import CoreImage
import SDWebImage
import SDWebImageWebPCoder

// Stikers Sound native bridge (original code, WhatsApp pasteboard API per
// https://github.com/WhatsApp/stickers/blob/main/iOS/README.md).
// Packs live in Documents/packs/<id>/ with meta.json, tray.png,
// sticker .webp files and optional sounds (.opus preferred, .m4a fallback).
@objc(StikersPlugin)
public class StikersPlugin: CAPPlugin, CAPBridgedPlugin {
    public let identifier = "StikersPlugin"
    public let jsName = "Stikers"
    public let pluginMethods: [CAPPluginMethod] = [
        CAPPluginMethod(name: "getPacks", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "createPack", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "deletePack", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "removeSticker", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "addStaticSticker", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "beginAnimated", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "addFrame", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "finishAnimated", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "cancelAnimated", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "addToWhatsApp", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "beginSave", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "appendSaveChunk", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "finishSave", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "setLanguage", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "onCreationSuccess", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "getLastCrash", returnType: CAPPluginReturnPromise),
    ]

    private let fm = FileManager.default
    private var animPackId: String?
    private var animFps: Int = 12
    private var animFrames: [UIImage] = []
    private var saveName: String?
    private var saveData = Data()

    // MARK: - Storage helpers

    private var packsDir: URL {
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("packs", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    private func packDir(_ id: String) -> URL { packsDir.appendingPathComponent(id, isDirectory: true) }

    private struct StickerMeta: Codable { var file: String; var sound: String? }
    private struct PackMeta: Codable {
        var id: String; var name: String; var publisher: String
        var animated: Bool; var stickers: [StickerMeta]
    }
    private func loadMeta(_ id: String) -> PackMeta? {
        let url = packDir(id).appendingPathComponent("meta.json")
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(PackMeta.self, from: data)
    }
    private func saveMeta(_ meta: PackMeta) {
        let url = packDir(meta.id).appendingPathComponent("meta.json")
        if let data = try? JSONEncoder().encode(meta) { try? data.write(to: url) }
    }
    private func allPacks() -> [PackMeta] {
        let ids = (try? fm.contentsOfDirectory(atPath: packsDir.path)) ?? []
        return ids.sorted().compactMap { loadMeta($0) }
    }

    private func ok(_ call: CAPPluginCall, _ extra: [String: Any] = [:]) {
        var out = extra; out["ok"] = true; call.resolve(out)
    }
    private func fail(_ call: CAPPluginCall, _ msg: String) {
        call.resolve(["ok": false, "error": msg])
    }

    private func decodeImage(_ s: String) -> UIImage? {
        let b64 = s.contains(",") ? String(s.split(separator: ",", maxSplits: 1)[1]) : s
        guard let data = Data(base64Encoded: b64) else { return nil }
        return UIImage(data: data)
    }
    private func resized(_ image: UIImage, _ size: CGFloat) -> UIImage {
        let target = CGSize(width: size, height: size)
        // scale=1 explicitly: default renderer uses device scale (3x),
        // which made the 96 tray 288x288 px and WhatsApp rejected it.
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: target, format: format)
        return renderer.image { _ in image.draw(in: CGRect(origin: .zero, size: target)) }
    }

    private func pngPixelSize(_ data: Data) -> (Int, Int)? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int,
              let h = props[kCGImagePropertyPixelHeight] as? Int else { return nil }
        return (w, h)
    }

    // Static WebP <= 100 KB, animated <= 500 KB (WhatsApp limits).
    // Quality: binary search for the highest quality that fits the cap,
    // instead of coarse steps that left quality on the table.
    private var lastQuality: Double = 0
    private var lastFps: Double = 0
    private func sharpened(_ image: UIImage) -> UIImage {
        guard let cg = image.cgImage,
              let f = CIFilter(name: "CIUnsharpMask") else { return image }
        f.setValue(CIImage(cgImage: cg), forKey: kCIInputImageKey)
        f.setValue(2.0, forKey: kCIInputRadiusKey)
        f.setValue(0.35, forKey: kCIInputIntensityKey)
        guard let out = f.outputImage,
              let cgOut = CIContext().createCGImage(out, from: out.extent) else { return image }
        return UIImage(cgImage: cgOut)
    }
    private func encodeStaticWebP(_ image: UIImage) -> Data? {
        let img = sharpened(resized(image, 512))
        var lo = 0.3, hi = 0.98, best: Data? = nil, bestQ = 0.0
        for _ in 0..<7 {
            let q = (lo + hi) / 2
            guard let d = SDImageWebPCoder.shared.encodedData(with: img, format: .webP,
                    options: [.encodeCompressionQuality: q]) else { break }
            if d.count <= 99_000 { best = d; bestQ = q; lo = q } else { hi = q }
        }
        if let best = best { lastQuality = bestQ; return best }
        lastQuality = 0.2
        return SDImageWebPCoder.shared.encodedData(with: img, format: .webP,
            options: [.encodeCompressionQuality: 0.2])
    }
    private func encodeAnimatedWebP(_ frames: [UIImage], fps: Int) -> Data? {
        var use = frames
        var frameDuration = 1.0 / Double(fps)
        while use.count >= 2 {
            let sdFrames = use.map { SDImageFrame(image: sharpened(resized($0, 512)), duration: frameDuration) }
            // Coarse scan then refine upward: max quality under 495 KB.
            var best: Data? = nil, bestQ = 0.0
            for q in [0.92, 0.82, 0.72, 0.62, 0.52, 0.42, 0.32, 0.24] {
                if let d = SDImageWebPCoder.shared.encodedData(with: sdFrames, loopCount: 0,
                        format: .webP, options: [.encodeCompressionQuality: q]), d.count <= 495_000 {
                    best = d; bestQ = q; break
                }
            }
            if var d = best {
                for q in [bestQ + 0.04, bestQ + 0.08] where q <= 0.96 {
                    if let cand = SDImageWebPCoder.shared.encodedData(with: sdFrames, loopCount: 0,
                            format: .webP, options: [.encodeCompressionQuality: q]), cand.count <= 495_000 {
                        d = cand; bestQ = q
                    } else { break }
                }
                lastQuality = bestQ
                lastFps = 1.0 / frameDuration
                return fixAnimatedWebP(d)
            }
            // Still too big even at q0.24: drop every second frame.
            use = stride(from: 0, to: use.count, by: 2).map { use[$0] }
            frameDuration *= 2
        }
        return nil
    }

    // SDWebImageWebPCoder muxes animated WebP with dispose=BACKGROUND on
    // every frame and transparent bgcolor: WhatsApp shows the pack preview
    // but the tray sticker goes blank after the animation clears the
    // canvas. Clear the ANMF disposal bit (byte 15, bit 0) so frames stay,
    // and set ANIM background to opaque white.
    private func fixAnimatedWebP(_ data: Data) -> Data {
        var b = [UInt8](data)
        guard b.count > 20 else { return data }
        var i = 12
        while i + 8 <= b.count {
            let type = String(bytes: b[i..<(i+4)], encoding: .ascii) ?? ""
            let size = Int(b[i+4]) | Int(b[i+5]) << 8 | Int(b[i+6]) << 16 | Int(b[i+7]) << 24
            let body = i + 8
            guard size >= 0, body + size <= b.count else { break }
            if type == "ANMF", size >= 16 {
                b[body+15] &= ~UInt8(0x01)  // dispose = none
            } else if type == "ANIM", size >= 6 {
                b[body] = 0xFF; b[body+1] = 0xFF; b[body+2] = 0xFF; b[body+3] = 0xFF
            }
            i = body + size + (size % 2)
        }
        return Data(b)
    }

    // Filler sticker (payload only, never stored): green/white S logo,
    // matching pack type so a 1-2 sticker pack reaches WhatsApp's min 3.
    // Final Android logo redrawn: mint bg, white sticker border, green
    // rounded square smiley, dark-green sound arcs on the right.
    private func fillerImage(waves: Int) -> UIImage {
        let fmt = UIGraphicsImageRendererFormat(); fmt.scale = 1; fmt.opaque = true
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 512, height: 512), format: fmt)
        return renderer.image { ctx in
            UIColor(red: 0.93, green: 0.99, blue: 0.95, alpha: 1).setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 512, height: 512))
            UIColor.white.setFill()
            UIBezierPath(roundedRect: CGRect(x: 59, y: 59, width: 360, height: 360),
                         cornerRadius: 95).fill()
            UIColor(red: 0.145, green: 0.827, blue: 0.40, alpha: 1).setFill()
            UIBezierPath(roundedRect: CGRect(x: 79, y: 79, width: 320, height: 320),
                         cornerRadius: 82).fill()
            UIColor(red: 0.04, green: 0.10, blue: 0.07, alpha: 1).setFill()
            for cx in [175.0, 295.0] {
                UIBezierPath(ovalIn: CGRect(x: cx - 21, y: 215 - 21, width: 42, height: 42)).fill()
            }
            let smile = UIBezierPath(arcCenter: CGPoint(x: 239, y: 265), radius: 72,
                                     startAngle: 0.45, endAngle: 2.69, clockwise: true)
            smile.lineWidth = 17; smile.lineCapStyle = .round
            UIColor(red: 0.04, green: 0.10, blue: 0.07, alpha: 1).setStroke()
            smile.stroke()
            UIColor(red: 0.078, green: 0.553, blue: 0.294, alpha: 1).setStroke()
            for k in 0..<waves {
                let r = CGFloat(150 + k * 42)
                let arc = UIBezierPath(arcCenter: CGPoint(x: 239, y: 239), radius: r,
                                       startAngle: -0.91, endAngle: 0.91, clockwise: true)
                arc.lineWidth = 15; arc.lineCapStyle = .round; arc.stroke()
            }
        }
    }
    private func fillerWebP(animated: Bool) -> Data? {
        if animated {
            guard let d = encodeAnimatedWebP([fillerImage(waves: 1), fillerImage(waves: 3)], fps: 2)
            else { return nil }
            return fixAnimatedWebP(d)
        }
        return encodeStaticWebP(fillerImage(waves: 2))
    }

    private func refreshTray(_ meta: PackMeta) {
        let dir = packDir(meta.id)
        var tray: UIImage?
        if let first = meta.stickers.first,
           let data = try? Data(contentsOf: dir.appendingPathComponent(first.file)),
           let img = SDImageWebPCoder.shared.decodedImage(with: data, options: nil) {
            tray = resized(img, 96)
        }
        if tray == nil {
            tray = resized(fillerImage(waves: 2), 96)
        }
        // WhatsApp tray limit: 51.2 KB. Photo PNGs at 96px can exceed it,
        // so posterize colors until it fits, else fall back to the S icon.
        var png = tray?.pngData()
        if let img = tray, (png?.count ?? 0) > 50_000, let cg = img.cgImage {
            for levels in [32.0, 16.0, 8.0, 4.0] {
                let ci = CIImage(cgImage: cg)
                guard let f = CIFilter(name: "CIColorPosterize") else { break }
                f.setValue(ci, forKey: kCIInputImageKey)
                f.setValue(levels, forKey: "inputLevels")
                guard let out = f.outputImage,
                      let cgOut = CIContext().createCGImage(out, from: out.extent) else { break }
                let candidate = UIImage(cgImage: cgOut).pngData()
                if let c = candidate, c.count <= 50_000 { png = c; break }
                png = candidate
            }
        }
        if (png?.count ?? 0) > 50_000 {
            png = resized(fillerImage(waves: 2), 96).pngData()
        }
        // Final guard: WhatsApp requires tray exactly 96x96 px and <=51.2 KB.
        var finalPng = png
        if let png = png {
            let dims = pngPixelSize(png)
            if dims?.0 != 96 || dims?.1 != 96 || png.count > 50_000 {
                finalPng = resized(fillerImage(waves: 2), 96).pngData()
            }
        }
        if let finalPng = finalPng {
            try? finalPng.write(to: dir.appendingPathComponent("tray.png"))
        }
    }

    // MARK: - Sound: Ogg Opus (from JS libopus WASM) preferred;
    // WAV -> AAC .m4a fallback (edit list stripped).

    private func storeOpus(base64: String, packId: String, base: String) -> String? {
        let b64 = base64.contains(",") ? String(base64.split(separator: ",", maxSplits: 1)[1]) : base64
        guard let data = Data(base64Encoded: b64), data.count > 100,
              data.count <= 256_000,
              data.prefix(4) == Data("OggS".utf8),
              data.range(of: Data("OpusHead".utf8)) != nil,
              opusInfo(data).error == nil else { return nil }
        let name = "\(base).opus"
        do { try data.write(to: packDir(packId).appendingPathComponent(name)) }
        catch { return nil }
        return name
    }


    private func convertSound(wavBase64: String, packId: String, base: String) -> String? {
        let b64 = wavBase64.contains(",") ? String(wavBase64.split(separator: ",", maxSplits: 1)[1]) : wavBase64
        guard let wav = Data(base64Encoded: b64), wav.count > 44 else { return nil }
        let tmp = fm.temporaryDirectory.appendingPathComponent("sound-\(base).wav")
        let outName = "\(base).m4a"
        let out = packDir(packId).appendingPathComponent(outName)
        do {
            try wav.write(to: tmp)
            let inFile = try AVAudioFile(forReading: tmp)
            let duration = Double(inFile.length) / inFile.fileFormat.sampleRate
            guard duration > 0.1, duration <= 10.5 else { return nil }
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 44100,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: 64000,
            ]
            let outFile = try AVAudioFile(forWriting: out, settings: settings)
            let converter = AVAudioConverter(from: inFile.processingFormat, to: outFile.processingFormat)
            guard let converter = converter else { return nil }
            let buffer = AVAudioPCMBuffer(pcmFormat: inFile.processingFormat,
                                           frameCapacity: AVAudioFrameCount(inFile.length))!
            try inFile.read(into: buffer)
            let outCapacity = AVAudioFrameCount(Double(buffer.frameLength) *
                outFile.processingFormat.sampleRate / inFile.processingFormat.sampleRate) + 4096
            let outBuffer = AVAudioPCMBuffer(pcmFormat: outFile.processingFormat,
                                              frameCapacity: outCapacity)!
            var fed = false
            var convError: NSError?
            converter.convert(to: outBuffer, error: &convError) { _, status in
                if fed { status.pointee = .endOfStream; return nil }
                fed = true; status.pointee = .haveData; return buffer
            }
            if convError != nil { return nil }
            try outFile.write(from: outBuffer)
        } catch {
            return nil
        }
        // Strip any 'edts' edit-list box (WhatsApp rejects .m4a with one).
        if var data = try? Data(contentsOf: out) {
            data = Self.stripEditList(data)
            try? data.write(to: out)
            if data.count > 256_000 { try? fm.removeItem(at: out); return nil }
            return outName
        }
        return nil
    }

    // Remove top-level-nested 'edts' boxes inside moov>trak, fixing parent sizes.
    static func stripEditList(_ data: Data) -> Data {
        func boxes(_ d: Data, _ range: Range<Int>) -> [(type: String, range: Range<Int>)] {
            var out: [(String, Range<Int>)] = []
            var i = range.lowerBound
            while i + 8 <= range.upperBound {
                let size = Int(d[i]) << 24 | Int(d[i+1]) << 16 | Int(d[i+2]) << 8 | Int(d[i+3])
                guard size >= 8, i + size <= range.upperBound else { break }
                let type = String(bytes: d[(i+4)..<(i+8)], encoding: .ascii) ?? ""
                out.append((type, i..<(i+size)))
                i += size
            }
            return out
        }
        func rebuild(_ d: Data, _ range: Range<Int>, drop: Set<String>) -> Data {
            var result = Data()
            for box in boxes(d, range) {
                if drop.contains(box.type) { continue }
                if box.type == "moov" || box.type == "trak" {
                    let inner = rebuild(d, (box.range.lowerBound+8)..<box.range.upperBound,
                                        drop: box.type == "trak" ? ["edts"] : [])
                    var header = Data()
                    let size = inner.count + 8
                    header.append(UInt8((size >> 24) & 0xff)); header.append(UInt8((size >> 16) & 0xff))
                    header.append(UInt8((size >> 8) & 0xff)); header.append(UInt8(size & 0xff))
                    header.append(box.type.data(using: .ascii)!)
                    result.append(header); result.append(inner)
                } else {
                    result.append(d[box.range])
                }
            }
            return result
        }
        return rebuild(data, 0..<data.count, drop: [])
    }


    // MARK: - Pre-send validation (mirrors WhatsApp iOS Limits:
    // tray 96x96 PNG <=50KB, static <=100KB, animated <=500KB,
    // frame >=8ms, total <=10s, sound <=256KB <=10s, pack 3-30,
    // name/publisher/identifier <=128 chars, emojis <=3.)

    private func webpInfo(_ data: Data) -> (w: Int, h: Int, animated: Bool,
                                           frames: Int, minDurMs: Int, totalMs: Int)? {
        let b = [UInt8](data)
        guard b.count > 20, String(bytes: b[0..<4], encoding: .ascii) == "RIFF",
              String(bytes: b[8..<12], encoding: .ascii) == "WEBP" else { return nil }
        var w = 0, h = 0, animated = false, frames = 0
        var minDur = Int.max, total = 0
        var i = 12
        while i + 8 <= b.count {
            let type = String(bytes: b[i..<(i+4)], encoding: .ascii) ?? ""
            let size = Int(b[i+4]) | Int(b[i+5]) << 8 | Int(b[i+6]) << 16 | Int(b[i+7]) << 24
            let body = i + 8
            guard size >= 0, body + size <= b.count else { break }
            if type == "VP8X", size >= 10 {
                animated = (b[body] & 0x02) != 0
                w = (Int(b[body+4]) | Int(b[body+5]) << 8 | Int(b[body+6]) << 16) + 1
                h = (Int(b[body+7]) | Int(b[body+8]) << 8 | Int(b[body+9]) << 16) + 1
            } else if type == "ANIM" {
                animated = true
            } else if type == "ANMF", size >= 16 {
                animated = true; frames += 1
                let dur = Int(b[body+12]) | Int(b[body+13]) << 8 | Int(b[body+14]) << 16
                minDur = min(minDur, dur); total += dur
            }
            i = body + size + (size % 2)
        }
        if w == 0, let dims = pngPixelSize(data) { w = dims.0; h = dims.1 }
        return (w, h, animated, frames, frames > 0 ? minDur : 0, total)
    }

    // Ogg Opus: pages must be sequential, granule monotonic (no gaps),
    // duration = (last granule - pre-skip) / 48kHz, must be 0-10s.
    private func opusInfo(_ data: Data) -> (durationMs: Int, error: String?) {
        let b = [UInt8](data)
        guard b.count >= 47, String(bytes: b[0..<4], encoding: .ascii) == "OggS",
              String(bytes: b[28..<36], encoding: .ascii) == "OpusHead" else {
            return (0, "not Ogg Opus (OpusHead missing)")
        }
        let preSkip = Int(b[38]) | Int(b[39]) << 8
        var i = 0, lastGranule: Int64 = -1, pages = 0
        while i + 27 <= b.count {
            guard String(bytes: b[i..<(i+4)], encoding: .ascii) == "OggS" else {
                return (0, "ogg page \(pages) corrupt at byte \(i)")
            }
            var granule: Int64 = 0
            for k in (0..<8).reversed() { granule = (granule << 8) | Int64(b[i+6+k]) }
            let segCount = Int(b[i+26])
            guard i + 27 + segCount <= b.count else { return (0, "ogg page truncated") }
            var payload = 0
            for k in 0..<segCount { payload += Int(b[i+27+k]) }
            if granule != -1 {
                if granule < lastGranule { return (0, "ogg granule goes backwards (gap)") }
                lastGranule = granule
            }
            pages += 1
            i += 27 + segCount + payload
        }
        guard lastGranule > Int64(preSkip) else { return (0, "ogg granule/pre-skip invalid") }
        let ms = Int((lastGranule - Int64(preSkip)) * 1000 / 48000)
        if ms > 10_000 { return (ms, "sound \(ms)ms > 10000ms") }
        if ms <= 0 { return (ms, "sound duration 0") }
        return (ms, nil)
    }

    // Returns (error, summary). Error names the exact culprit so one
    // screenshot identifies it; summary is shown in diag on success.
    private func validatePack(_ meta: PackMeta, tray: Data) -> (String?, String) {
        let kb = { (n: Int) in n / 1024 }
        if meta.id.isEmpty || meta.id.count > 128 { return ("identifier invalid (\(meta.id.count) chars)", "") }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-. "))
        if meta.id.unicodeScalars.contains(where: { !allowed.contains($0) }) {
            return ("identifier has illegal chars: \(meta.id)", "")
        }
        if meta.name.isEmpty || meta.name.count > 128 { return ("name invalid", "") }
        if meta.publisher.isEmpty || meta.publisher.count > 128 { return ("publisher invalid", "") }
        if meta.stickers.count < 1 || meta.stickers.count > 30 {
            return ("pack count \(meta.stickers.count) not in 1-30", "")
        }
        let trayDims = pngPixelSize(tray)
        if tray.count > 50 * 1024 { return ("tray \(kb(tray.count))KB > 50KB", "") }
        if trayDims?.0 != 96 || trayDims?.1 != 96 {
            return ("tray \(trayDims?.0 ?? 0)x\(trayDims?.1 ?? 0) != 96x96", "")
        }
        var parts: [String] = ["tray 96x96 \(kb(tray.count))KB",
                               meta.animated ? "animated pack" : "static pack"]
        for (idx, st) in meta.stickers.enumerated() {
            let n = idx + 1
            guard let img = try? Data(contentsOf: packDir(meta.id).appendingPathComponent(st.file)) else {
                return ("sticker \(n) file missing", "")
            }
            guard let info = webpInfo(img) else { return ("sticker \(n) not WebP", "") }
            if info.w != 512 || info.h != 512 {
                return ("sticker \(n) \(info.w)x\(info.h) != 512x512", "")
            }
            if info.animated != meta.animated {
                return ("sticker \(n) animated=\(info.animated) but pack animated=\(meta.animated) (mixed pack)", "")
            }
            let limit = meta.animated ? 500 * 1024 : 100 * 1024
            if img.count > limit {
                return ("sticker \(n) \(kb(img.count))KB > \(limit/1024)KB", "")
            }
            var part = "#\(n) 512x512 \(kb(img.count))KB"
            if meta.animated {
                if info.frames < 2 { return ("sticker \(n) animated but \(info.frames) frames", "") }
                if info.minDurMs < 8 { return ("sticker \(n) frame \(info.minDurMs)ms < 8ms", "") }
                if info.totalMs > 10_000 { return ("sticker \(n) anim \(info.totalMs)ms > 10000ms", "") }
                part += " \(info.frames)f \(info.totalMs)ms"
            }
            if let sound = st.sound {
                guard let snd = try? Data(contentsOf: packDir(meta.id).appendingPathComponent(sound)) else {
                    return ("sticker \(n) sound file missing", "")
                }
                if snd.count > 256 * 1024 {
                    return ("sticker \(n) sound \(kb(snd.count))KB > 256KB", "")
                }
                if sound.hasSuffix(".opus") {
                    let oi = opusInfo(snd)
                    if let e = oi.error { return ("sticker \(n) opus: \(e)", "") }
                    part += " opus \(kb(snd.count))KB \(oi.durationMs)ms"
                } else if sound.hasSuffix(".m4a") {
                    if snd.range(of: Data("edts".utf8)) != nil {
                        return ("sticker \(n) m4a has edit list", "")
                    }
                    part += " m4a \(kb(snd.count))KB"
                } else {
                    return ("sticker \(n) sound format \(sound)", "")
                }
            } else {
                part += " no-sound"
            }
            parts.append(part)
        }
        return (nil, parts.joined(separator: " · "))
    }

    // MARK: - Plugin methods

    @objc func getPacks(_ call: CAPPluginCall) {
        let packs: [[String: Any]] = allPacks().map { meta in
            var o: [String: Any] = [
                "id": meta.id, "name": meta.name, "publisher": meta.publisher,
                "animated": meta.animated, "count": meta.stickers.count,
            ]
            let trayURL = packDir(meta.id).appendingPathComponent("tray.png")
            if let tray = try? Data(contentsOf: trayURL) {
                o["tray"] = "data:image/png;base64," + tray.base64EncodedString()
            }
            o["stickers"] = meta.stickers.map { s -> [String: Any] in
                var item: [String: Any] = ["file": s.file, "hasSound": s.sound != nil]
                let url = packDir(meta.id).appendingPathComponent(s.file)
                if let data = try? Data(contentsOf: url),
                   let img = SDImageWebPCoder.shared.decodedImage(with: data, options: nil),
                   let jpg = resized(img, 128).jpegData(compressionQuality: 0.7) {
                    item["thumb"] = "data:image/jpeg;base64," + jpg.base64EncodedString()
                }
                return item
            }
            return o
        }
        let wa = URL(string: "whatsapp://stickerPack").map { UIApplication.shared.canOpenURL($0) } ?? false
        let waBiz = URL(string: "whatsapp-business://").map { UIApplication.shared.canOpenURL($0) } ?? false
        ok(call, ["packs": packs, "whatsappInstalled": wa, "whatsappBusinessInstalled": waBiz])
    }

    @objc func createPack(_ call: CAPPluginCall) {
        let name = call.getString("name") ?? "Stikers Sound"
        let id = "pack-\(Int(Date().timeIntervalSince1970 * 1000))"
        try? fm.createDirectory(at: packDir(id), withIntermediateDirectories: true)
        let meta = PackMeta(id: id, name: name, publisher: "Moro (@stickerat.sot)",
                            animated: false, stickers: [])
        saveMeta(meta); refreshTray(meta)
        ok(call, ["id": id, "name": name])
    }

    @objc func deletePack(_ call: CAPPluginCall) {
        guard let id = call.getString("packId") else { return fail(call, "pack missing") }
        try? fm.removeItem(at: packDir(id))
        ok(call)
    }

    @objc func removeSticker(_ call: CAPPluginCall) {
        guard let id = call.getString("packId"), let file = call.getString("file"),
              var meta = loadMeta(id) else { return fail(call, "sticker missing") }
        if let s = meta.stickers.first(where: { $0.file == file }), let sound = s.sound {
            try? fm.removeItem(at: packDir(id).appendingPathComponent(sound))
        }
        meta.stickers.removeAll { $0.file == file }
        try? fm.removeItem(at: packDir(id).appendingPathComponent(file))
        saveMeta(meta); refreshTray(meta)
        ok(call)
    }

    private func addSticker(call: CAPPluginCall, packId: String, webp: Data,
                            animated: Bool, soundData: String?, soundFormat: String?) {
        guard var meta = loadMeta(packId) else { return fail(call, "pack missing") }
        if meta.stickers.count >= 30 { return fail(call, "pack full (30)") }
        if !meta.stickers.isEmpty && meta.animated != animated {
            return fail(call, "pack type mismatch")
        }
        meta.animated = animated
        let base = "sticker-\(Int(Date().timeIntervalSince1970 * 1000))"
        let file = "\(base).webp"
        do { try webp.write(to: packDir(packId).appendingPathComponent(file)) }
        catch { return fail(call, "write failed: \(error.localizedDescription)") }
        var soundName: String? = nil
        if let data = soundData, !data.isEmpty {
            if soundFormat == "opus" {
                soundName = storeOpus(base64: data, packId: packId, base: base)
            } else {
                soundName = convertSound(wavBase64: data, packId: packId, base: base)
            }
        }
        meta.stickers.append(StickerMeta(file: file, sound: soundName))
        saveMeta(meta); refreshTray(meta)
        var soundKb = 0; var storedFormat = ""
        if let soundName = soundName {
            storedFormat = soundName.hasSuffix(".opus") ? "opus" : "m4a"
            if let attrs = try? fm.attributesOfItem(
                atPath: packDir(packId).appendingPathComponent(soundName).path),
               let size = attrs[.size] as? Int { soundKb = size / 1024 }
        }
        let info = webpInfo(webp)
        var out: [String: Any] = ["file": file, "sizeKb": webp.count / 1024,
                  "hasSound": soundName != nil, "count": meta.stickers.count,
                  "soundFormat": storedFormat, "soundKb": soundKb,
                  "width": info?.w ?? 0, "height": info?.h ?? 0,
                  "animated": info?.animated ?? animated,
                  "frames": info?.frames ?? 0, "animMs": info?.totalMs ?? 0,
                  "quality": Int((lastQuality * 100).rounded()), "fps": Int(lastFps.rounded())]
        if let data = soundData, !data.isEmpty, soundName == nil {
            out["soundError"] = "sound rejected by plugin (format/duration/size)"
        }
        ok(call, out)
    }

    @objc func addStaticSticker(_ call: CAPPluginCall) {
        guard let packId = call.getString("packId"),
              let imageStr = call.getString("image"),
              let image = decodeImage(imageStr) else { return fail(call, "image unreadable") }
        guard let webp = encodeStaticWebP(image) else { return fail(call, "webp encode failed") }
        if webp.count > 100_000 { return fail(call, "sticker too big (\(webp.count / 1024) KB > 100 KB)") }
        addSticker(call: call, packId: packId, webp: webp, animated: false,
                   soundData: call.getString("sound"),
                   soundFormat: call.getString("soundFormat"))
    }

    @objc func beginAnimated(_ call: CAPPluginCall) {
        animPackId = call.getString("packId")
        animFps = max(1, call.getInt("fps") ?? 12)
        animFrames = []
        ok(call)
    }

    @objc func addFrame(_ call: CAPPluginCall) {
        guard let imageStr = call.getString("image"),
              let image = decodeImage(imageStr) else { return fail(call, "frame unreadable") }
        animFrames.append(image)
        ok(call, ["frames": animFrames.count])
    }

    @objc func finishAnimated(_ call: CAPPluginCall) {
        guard let packId = animPackId, animFrames.count >= 2 else {
            return fail(call, "animation not started")
        }
        let frames = animFrames; let fps = animFps
        animFrames = []; animPackId = nil
        guard let webp = encodeAnimatedWebP(frames, fps: fps) else {
            return fail(call, "animated webp encode failed / too big")
        }
        if webp.count > 500_000 { return fail(call, "animated sticker too big (\(webp.count / 1024) KB > 500 KB)") }
        addSticker(call: call, packId: packId, webp: webp, animated: true,
                   soundData: call.getString("sound"),
                   soundFormat: call.getString("soundFormat"))
    }

    @objc func cancelAnimated(_ call: CAPPluginCall) {
        animFrames = []; animPackId = nil; ok(call)
    }

    @objc func addToWhatsApp(_ call: CAPPluginCall) {
        guard let packId = call.getString("packId"),
              let meta = loadMeta(packId) else { return fail(call, "pack missing") }
        guard meta.stickers.count >= 1 else {
            return fail(call, "Create at least 1 sticker first")
        }
        guard let url = URL(string: "whatsapp://stickerPack"),
              UIApplication.shared.canOpenURL(url) else {
            return fail(call, "WhatsApp not installed")
        }
        refreshTray(meta)
        let dir = packDir(packId)
        guard let tray = try? Data(contentsOf: dir.appendingPathComponent("tray.png")) else {
            return fail(call, "tray missing")
        }
        let (validationError, summary) = validatePack(meta, tray: tray)
        if let validationError = validationError {
            return fail(call, "Validation: \(validationError)")
        }
        var stickers: [[String: Any]] = []
        for s in meta.stickers {
            guard let img = try? Data(contentsOf: dir.appendingPathComponent(s.file)) else { continue }
            // Fix disposal on already-stored animated stickers too.
            let fixed = meta.animated ? fixAnimatedWebP(img) : img
            var item: [String: Any] = [
                "image_data": fixed.base64EncodedString(),
                "emojis": ["😂"],
            ]
            if let sound = s.sound,
               let snd = try? Data(contentsOf: dir.appendingPathComponent(sound)) {
                item["sound_data"] = snd.base64EncodedString()
            }
            stickers.append(item)
        }
        // Auto-fill to WhatsApp's minimum 3 with logo fillers (payload
        // only; user pack/history untouched, no sound on fillers).
        var fillerCount = 0
        while stickers.count < 3 {
            guard let filler = fillerWebP(animated: meta.animated),
                  let fi = webpInfo(filler), fi.w == 512, fi.h == 512,
                  fi.animated == meta.animated else {
                return fail(call, "filler sticker encode failed")
            }
            stickers.append(["image_data": filler.base64EncodedString(),
                             "emojis": ["😂"]])
            fillerCount += 1
        }
        var payload: [String: Any] = [
            "identifier": meta.id,
            "name": meta.name,
            "publisher": meta.publisher,
            "tray_image": tray.base64EncodedString(),
            "stickers": stickers,
        ]
        // Required for animated packs (official StickerPack.sendToWhatsApp
        // sets it only when animated). Without it WhatsApp treats the pack
        // as static and rejects animated stickers with a generic error.
        if meta.animated { payload["animated_sticker_pack"] = true }
        guard let json = try? JSONSerialization.data(withJSONObject: payload) else {
            return fail(call, "pack encode failed")
        }
        DispatchQueue.main.async {
            UIPasteboard.general.setItems(
                [["net.whatsapp.third-party.sticker-pack": json]],
                options: [.localOnly: true,
                          .expirationDate: Date(timeIntervalSinceNow: 120)])
            UIApplication.shared.open(url, options: [:]) { opened in
                if opened { self.ok(call, ["pending": true,
                    "validation": summary + (fillerCount > 0 ? " · +\(fillerCount) filler" : "")]) }
                else { self.fail(call, "could not open WhatsApp") }
            }
        }
    }

    // Save MP4/PNG: write to Documents, then share sheet (Save Video / WhatsApp).
    @objc func beginSave(_ call: CAPPluginCall) {
        saveName = call.getString("name") ?? "stiker.mp4"
        saveData = Data()
        ok(call)
    }
    @objc func appendSaveChunk(_ call: CAPPluginCall) {
        if let b64 = call.getString("data"), let chunk = Data(base64Encoded: b64) {
            saveData.append(chunk)
        }
        ok(call, ["bytes": saveData.count])
    }
    @objc func finishSave(_ call: CAPPluginCall) {
        let name = saveName ?? "stiker.mp4"
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let url = docs.appendingPathComponent(name)
        do { try saveData.write(to: url) }
        catch { return fail(call, "save failed: \(error.localizedDescription)") }
        let sizeKb = saveData.count / 1024
        saveData = Data()
        DispatchQueue.main.async {
            if let vc = self.bridge?.viewController {
                let sheet = UIActivityViewController(activityItems: [url], applicationActivities: nil)
                sheet.popoverPresentationController?.sourceView = vc.view
                vc.present(sheet, animated: true)
            }
            self.ok(call, ["where": "Share", "sizeKb": sizeKb])
        }
    }

    @objc func setLanguage(_ call: CAPPluginCall) { ok(call) }
    @objc func onCreationSuccess(_ call: CAPPluginCall) { ok(call) }
    @objc func getLastCrash(_ call: CAPPluginCall) { ok(call, ["crash": ""]) }
}
