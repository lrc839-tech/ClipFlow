import AppKit
import Carbon
import Vision

public struct CaptureShortcut: Equatable {
    public static let modifiers: [(String, UInt32)] = [
        ("Option", UInt32(optionKey)), ("Control", UInt32(controlKey)),
        ("Option + Shift", UInt32(optionKey | shiftKey)),
        ("Control + Shift", UInt32(controlKey | shiftKey)),
        ("Command + Shift", UInt32(cmdKey | shiftKey)),
        ("Command + Option", UInt32(cmdKey | optionKey)),
        ("Control + Option", UInt32(controlKey | optionKey))
    ]
    private static let codes: [UInt32] = [0,11,8,2,14,3,5,4,34,38,40,37,46,45,31,35,12,15,1,17,32,9,13,7,16,6]
    public static let standard = CaptureShortcut("0:A")!
    public let value: String
    public let label: String
    public let key: UInt32
    public let flags: UInt32
    public init?(_ raw: String) {
        let parts = raw.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, let m = Int(parts[0]), Self.modifiers.indices.contains(m),
              parts[1].utf8.count == 1, let c = parts[1].utf8.first, (65...90).contains(c),
              raw == "\(m):\(parts[1])", raw != "3:C" else { return nil }
        value = raw
        label = Self.modifiers[m].0 + " + " + parts[1]
        key = Self.codes[Int(c)-65]
        flags = Self.modifiers[m].1
    }
}

public enum CaptureMark {
    case box(CGRect)
    case text(String, CGPoint)
    @MainActor public func draw() {
        let red = NSColor(srgbRed: 0.97, green: 0.12, blue: 0.15, alpha: 1)
        switch self {
        case let .box(rect):
            red.setStroke()
            let path = NSBezierPath(rect: rect.insetBy(dx: 1.5, dy: 1.5))
            path.lineWidth = 3
            path.stroke()
        case let .text(text, point):
            (text as NSString).draw(at: point, withAttributes: [.font: NSFont.systemFont(ofSize: 20, weight: .semibold),
                .foregroundColor: red, .strokeColor: NSColor.white, .strokeWidth: -2])
        }
    }
}

public enum Screenshot {
    public static func rect(_ a: CGPoint, _ b: CGPoint) -> CGRect {
        CGRect(x:min(a.x,b.x), y:min(a.y,b.y), width:abs(a.x-b.x), height:abs(a.y-b.y))
    }

    // Local AppKit coordinates have a bottom-left origin. CGImage crops from the top.
    public static func pixels(_ rect: CGRect, canvas: CGSize, image: CGSize) -> CGRect {
        guard canvas.width > 0, canvas.height > 0 else { return .null }
        let r = rect.intersection(CGRect(origin: .zero, size: canvas))
        guard !r.isEmpty else { return .null }
        let x = image.width / canvas.width, y = image.height / canvas.height
        return CGRect(x:r.minX*x, y:(canvas.height-r.maxY)*y, width:r.width*x, height:r.height*y)
            .integral.intersection(CGRect(origin:.zero,size:image))
    }

    public static func suggested(at p: CGPoint, bounds: CGRect, candidates: [CGRect]) -> CGRect {
        for candidate in candidates {
            let r = candidate.intersection(bounds)
            if r.contains(p), r.width >= 36, r.height >= 18 { return r }
        }
        return bounds
    }

    @MainActor public static func render(_ image: CGImage, canvas: CGSize, selection: CGRect,
                                        marks: [CaptureMark]) -> CGImage? {
        let size = CGSize(width:image.width, height:image.height)
        let crop = pixels(selection,canvas:canvas,image:size)
        guard !crop.isEmpty, let part = image.cropping(to:crop) else { return nil }
        if marks.isEmpty { return part }
        guard let ctx = CGContext(data:nil,width:part.width,height:part.height,bitsPerComponent:8,
                bytesPerRow:0,space:CGColorSpace(name:CGColorSpace.sRGB)!,
                bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.draw(part,in:CGRect(origin:.zero,size:crop.size))
        ctx.translateBy(x:-crop.minX,y:crop.maxY-size.height)
        ctx.scaleBy(x:size.width/canvas.width,y:size.height/canvas.height)
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext:ctx,flipped:false)
        marks.forEach { $0.draw() }
        return ctx.makeImage()
    }

    // One local warm-up per launch. Never pass screen or clipboard data to it.
    // Keep only the task, not the sample image or any recognized user text.
    private static let warmup = Task.detached(priority: .utility) { () -> Bool in
        guard let sample = await sampleImage() else { return false }
        return (try? lines(sample).isEmpty) == false
    }

    @MainActor private static func sampleImage() -> CGImage? {
        guard let ctx = CGContext(data:nil,width:400,height:100,bitsPerComponent:8,bytesPerRow:0,
                space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.fill(CGRect(x:0,y:0,width:400,height:100))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext:ctx,flipped:false)
        ("截图文字识别 Mac 2026" as NSString).draw(at:CGPoint(x:40,y:30),
            withAttributes:[.font:NSFont.systemFont(ofSize:32),.foregroundColor:NSColor.black])
        return ctx.makeImage()
    }

    public static func prepareRecognition() async -> Bool { await warmup.value }

    public static func recognize(_ image: CGImage) async throws -> String {
        _ = await prepareRecognition()
        try Task.checkCancellation()
        let task = Task.detached(priority: .userInitiated) {
            let full = try lines(image)
            if !full.isEmpty || image.height <= 1100 {
                return full.map(\.text).joined(separator:"\n")
            }
            // A tall page of small type can yield no observations at full scale.
            // Overlap strips so a line crossing a boundary isn't clipped.
            var result = [String]()
            for top in stride(from:0,to:image.height,by:840) {
                try Task.checkCancellation()
                let bottom = min(image.height,top+840)
                let start = max(0,top-48), end = min(image.height,bottom+48)
                guard let strip = image.cropping(to:CGRect(x:0,y:start,width:image.width,height:end-start)) else { continue }
                for line in try lines(strip) {
                    let y = CGFloat(start) + line.centerY
                    if y >= CGFloat(top), y < CGFloat(bottom) { result.append(line.text) }
                }
            }
            return result.joined(separator:"\n")
        }
        return try await withTaskCancellationHandler(operation: { try await task.value },
                                                     onCancel: { task.cancel() })
    }

    private static func lines(_ image: CGImage) throws -> [(text:String,centerY:CGFloat)] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["zh-Hans","en-US"]
        request.usesLanguageCorrection = true
        try VNImageRequestHandler(cgImage:image,options:[:]).perform([request])
        return (request.results ?? []).compactMap { observation in
            guard let text = observation.topCandidates(1).first?.string else {return nil}
            return (text,(1-observation.boundingBox.midY)*CGFloat(image.height))
        }
    }
}
