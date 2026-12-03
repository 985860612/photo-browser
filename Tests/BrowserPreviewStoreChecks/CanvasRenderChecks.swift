import AppKit
import CoreImage
import Metal
import BrowserCore

extension PreviewStoreChecks {
    @MainActor static func canvasRenderChecks(root: URL) async throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw BrowserFailure.message("Metal unavailable for canvas checks")
        }
        let space = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!
        let source = CIImage(color: CIColor(red: 0.3, green: 0.5, blue: 0.7, colorSpace: space)!)
            .cropped(to: CGRect(x: 0, y: 0, width: 6000, height: 4000))
        let url = root.appendingPathComponent("canvas.png")
        try CIContext().writePNGRepresentation(of: source, to: url, format: .RGBA8, colorSpace: space)
        let cache = DisplayPhotoCache(memoryBudget: 0), file = PhotoFile(url: url, kind: .rendered)
        let photo = try await cache.image(file, hdr: true)
        let browsing = try await cache.image(file, hdr: true, maximum: 2800)
        let canvas = CanvasView()
        canvas.frame = CGRect(x: 0, y: 0, width: 600, height: 400)
        canvas.configure(photo: photo, identity: url.path, hdr: true, zoom: 1)
        // During resizing, a drawable may still be from the preceding surface size.
        // Every pixel in that actual surface must be written before it is presented.
        canvas.drawableSize = CGSize(width: 640, height: 480)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: 1536, height: 1024, mipmapped: false)
        descriptor.usage = [.shaderRead, .shaderWrite, .renderTarget]; descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor) else { throw BrowserFailure.message("Canvas texture unavailable") }
        let zero = [UInt16](repeating: 0, count: texture.width * texture.height * 4)
        zero.withUnsafeBytes { texture.replace(region: MTLRegionMake2D(0, 0, texture.width, texture.height), mipmapLevel: 0,
                                               withBytes: $0.baseAddress!, bytesPerRow: texture.width * 8) }
        guard let command = canvas.makeFrameCommandBuffer() else { throw BrowserFailure.message("Canvas command unavailable") }
        let sample = PreviewDiagnostics.shared.begin(file)
        PreviewDiagnostics.shared.loaded(sample, cached: false, timing: photo.timing)
        let drawStarted = ProcessInfo.processInfo.systemUptime
        try canvas.encodeFrame(to: texture, command: command)
        canvas.trackFrameMetrics(command, started: drawStarted)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            command.addCompletedHandler { _ in continuation.resume() }; command.commit()
        }
        if let error = command.error { throw error }
        try expect(PreviewDiagnostics.shared.snapshot().samples.last(where: { $0.id == sample })?.render != nil,
                   "render diagnostics complete only after the actual Metal command buffer finishes")
        for y in stride(from: 16, to: texture.height, by: 128) {
            for x in stride(from: 16, to: texture.width, by: 128) {
                var pixel = [UInt16](repeating: 0, count: 4)
                pixel.withUnsafeMutableBytes {
                    texture.getBytes($0.baseAddress!, bytesPerRow: 8, from: MTLRegionMake2D(x, y, 1, 1), mipmapLevel: 0)
                }
                guard Float(Float16(bitPattern: pixel[0])) > 0.1 else {
                    throw BrowserFailure.message("Canvas left a black block at (\(x), \(y))")
                }
            }
        }
        try expect(true, "canvas writes the entire actual drawable when its size differs from the requested size")
        for index in 0..<12 {
            let empty = index % 4 == 0
            canvas.frame = CGRect(x: 0, y: 0, width: index % 2 == 0 ? 600 : 640, height: 400)
            canvas.drawableSize = CGSize(width: 1024, height: 768)
            canvas.configure(photo: empty ? nil : (index % 2 == 0 ? photo : browsing), identity: "frame-\(index)",
                             hdr: index % 3 == 0, zoom: index % 2 == 0 ? 1 : 2)
            guard let next = canvas.makeFrameCommandBuffer() else { throw BrowserFailure.message("Canvas command unavailable") }
            try canvas.encodeFrame(to: texture, command: next)
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                next.addCompletedHandler { _ in continuation.resume() }; next.commit()
            }
            if let error = next.error { throw error }
            for point in [(16, 16), (1500, 16), (16, 1000), (1500, 1000), (768, 512)] {
                var pixel = [UInt16](repeating: 0, count: 4)
                pixel.withUnsafeMutableBytes {
                    texture.getBytes($0.baseAddress!, bytesPerRow: 8, from: MTLRegionMake2D(point.0, point.1, 1, 1), mipmapLevel: 0)
                }
                let red = Float(Float16(bitPattern: pixel[0]))
                guard empty ? red < 0.001 : red > 0.1 else { throw BrowserFailure.message("Incomplete canvas frame \(index)") }
            }
        }
        try expect(true, "switching preview resolutions, zoom, HDR mode and view size fully rewrites reused pixels; empty selections clear the surface")
        try await autoAdjustmentChecks(canvas: canvas, photo: browsing, space: space, texture: texture)
        try adaptiveHighlightChecks(context: CIContext(mtlDevice: device, options: [.workingColorSpace: space]), space: space)
    }

    @MainActor private static func autoAdjustmentChecks(canvas: CanvasView, photo: DisplayPhoto, space: CGColorSpace,
                                                       texture: MTLTexture) async throws {
        func renderCenter() throws -> [Float] {
            guard let command = canvas.makeFrameCommandBuffer() else { throw BrowserFailure.message("Canvas command unavailable") }
            try canvas.encodeFrame(to: texture, command: command)
            command.commit()
            command.waitUntilCompleted()
            if let error = command.error { throw error }
            var pixel = [UInt16](repeating: 0, count: 4)
            pixel.withUnsafeMutableBytes {
                texture.getBytes($0.baseAddress!, bytesPerRow: 8,
                                 from: MTLRegionMake2D(texture.width / 2, texture.height / 2, 1, 1), mipmapLevel: 0)
            }
            return pixel.map { Float(Float16(bitPattern: $0)) }
        }

        try expect(!photo.isHDR, "the automatic adjustment fixture decodes as SDR")
        let scale = 512 / max(photo.size.width, photo.size.height)
        let sample = photo.image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let filters = sample.autoAdjustmentFilters(options: [.enhance: true, .redEye: false, .crop: false, .level: false])
        let reference = filters.reduce(photo.image) { image, filter in
            filter.setValue(image, forKey: kCIInputImageKey)
            return filter.outputImage ?? image
        }
        var applePixel = [Float](repeating: 0, count: 4)
        let context = CIContext(options: [.workingColorSpace: space])
        applePixel.withUnsafeMutableBytes {
            context.render(reference, toBitmap: $0.baseAddress!, rowBytes: 16,
                           bounds: CGRect(x: photo.size.width / 2, y: photo.size.height / 2, width: 1, height: 1),
                           format: .RGBAf, colorSpace: space)
        }
        canvas.configure(photo: photo, identity: "auto-adjustment", hdr: true, zoom: 1)
        let original = try renderCenter()
        func luminance(_ channels: [Float]) -> Float {
            0.2290 * channels[0] + 0.6917 * channels[1] + 0.0793 * channels[2]
        }
        let appleGain = min(1.16, max(0.84, luminance(applePixel) / luminance(original)))
        let expected = original.prefix(3).map { $0 * (1 + 0.30 * (appleGain - 1)) } + [original[3]]
        func matchesAdjustment(_ pixel: [Float]) -> Bool {
            zip(pixel, expected).allSatisfy { abs($0 - $1) < 0.004 }
        }

        canvas.configure(photo: photo, identity: "auto-adjustment", hdr: true, zoom: 1, autoEnhanceHDR: true)
        try expect(!matchesAdjustment(original), "the automatic adjustment changes the fixture's brightness")
        let deadline = ContinuousClock.now + .seconds(5)
        while try !matchesAdjustment(renderCenter()) {
            guard ContinuousClock.now < deadline else { throw BrowserFailure.message("The canvas did not render Apple's per-photo adjustment") }
            try await Task.sleep(for: .milliseconds(20))
        }
        try expect(true, "on an SDR display, HDR auto enhancement uses Apple's brightness adjustment and preserves RGB ratios")

        canvas.configure(photo: photo, identity: "auto-adjustment", hdr: false, zoom: 1, autoEnhanceHDR: true)
        try expect(renderCenter() == original, "turning off HDR disables the automatic light and color adjustment")
    }

    private static func adaptiveHighlightChecks(context: CIContext, space: CGColorSpace) throws {
        let bounds = CGRect(x: 0, y: 0, width: 8, height: 8)
        let black = CIImage(color: .black).cropped(to: bounds)
        let white = CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: 4, height: 8))
        let halfWhite = white.composited(over: black)
        try expect(abs(PhotoToneAdjustment.brightAreaFraction(of: halfWhite, context: context) - 0.5) < 0.01,
                   "bright-area analysis measures the share of the SDR image above its highlight threshold")

        let original = CIImage(color: CIColor(red: 0.98, green: 0.95, blue: 0.8, colorSpace: space)!).cropped(to: bounds)
        func channels(_ source: CIImage, brightFraction: Float, headroom: CGFloat,
                      highlightLimit: Double = HDRHighlightPreferences.defaultLimit) -> [Float] {
            let adjustment = PhotoToneAdjustment(adjusted: source, brightAreaFraction: brightFraction)
            let image = adjustment.apply(to: source, headroom: headroom, highlightLimit: highlightLimit)
            var pixel = [Float](repeating: 0, count: 4)
            pixel.withUnsafeMutableBytes {
                context.render(image, toBitmap: $0.baseAddress!, rowBytes: 16,
                               bounds: CGRect(x: 3, y: 3, width: 1, height: 1), format: .RGBAf, colorSpace: space)
            }
            return pixel
        }
        let originalChannels = channels(original, brightFraction: 0, headroom: 1)
        let isolatedHighlight = channels(original, brightFraction: 0.02, headroom: 3)
        let cappedHighlight = channels(original, brightFraction: 0.02, headroom: 1.75)
        let broadHighlight = channels(original, brightFraction: 0.65, headroom: 3)
        let limitedHighlight = channels(original, brightFraction: 0.02, headroom: 1.10)
        try expect(isolatedHighlight == cappedHighlight && isolatedHighlight[0] > 1.6 && isolatedHighlight[0] <= 1.752,
                   "small highlights can use the higher HDR ceiling on a capable display")
        try expect(broadHighlight[0] > 1 && broadHighlight[0] <= 1.202,
                   "a mostly bright scene receives a softer HDR lift")
        try expect(limitedHighlight[0] <= 1.102 && limitedHighlight[0] < isolatedHighlight[0],
                   "the highlight boost follows the display's headroom")
        let lowerSetting = channels(original, brightFraction: 0.02, headroom: 3, highlightLimit: 1.10)
        let higherSetting = channels(original, brightFraction: 0.02, headroom: 3, highlightLimit: 2.50)
        let higherSettingLimited = channels(original, brightFraction: 0.02, headroom: 1.10, highlightLimit: 2.50)
        try expect(lowerSetting == limitedHighlight && higherSettingLimited == limitedHighlight &&
                   higherSetting[0] > isolatedHighlight[0] + 0.5 && higherSetting[0] <= 2.502,
                   "the saved highlight limit changes the boost within the available display headroom")
        let mutedHighlight = CIImage(color: CIColor(red: 0.72, green: 0.72, blue: 0.72, colorSpace: space)!).cropped(to: bounds)
        let boosted = channels(mutedHighlight, brightFraction: 0.02, headroom: 1.20)
        try expect(boosted[0] > 0.76 && boosted[0] < 0.80,
                   "a darker scene starts lifting highlights even when the display has modest headroom")
        let originalRatio = originalChannels[0] / originalChannels[2]
        try expect(abs(isolatedHighlight[0] / isolatedHighlight[2] - originalRatio) < 0.004 &&
                   abs(broadHighlight[0] / broadHighlight[2] - originalRatio) < 0.004,
                   "HDR highlight expansion preserves the original RGB ratios")
    }
}
