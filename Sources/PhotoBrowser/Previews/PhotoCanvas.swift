import AppKit
import SwiftUI
import MetalKit
import CoreImage
import BrowserCore

enum HDRHighlightPreferences {
    static let key = "hdrHighlightLimit"
    static let defaultLimit = 1.75
    static let range: ClosedRange<Double> = 1...3

    static func clamped(_ limit: Double) -> Double {
        guard limit.isFinite else { return defaultLimit }
        return min(range.upperBound, max(range.lowerBound, limit))
    }
}

struct PhotoCanvas: NSViewRepresentable {
    @AppStorage(HDRHighlightPreferences.key) private var hdrHighlightLimit = HDRHighlightPreferences.defaultLimit
    let photo: DisplayPhoto?
    let identity: String
    let hdr: Bool
    @Binding var zoom: Double
    @Binding var fitScale: Double
    var focusRegions: [FocusRegion] = []
    var autoEnhanceHDR = false
    var report: (String) -> Void

    func makeNSView(context: Context) -> CanvasView {
        let view = CanvasView()
        configure(view)
        return view
    }
    func updateNSView(_ view: CanvasView, context: Context) { configure(view) }
    private func configure(_ view: CanvasView) {
        view.onZoom = { zoom = $0 }
        view.onFitScale = { fitScale = $0 }
        view.onFailure = report
        view.configure(photo: photo, identity: identity, hdr: hdr, zoom: zoom, focusRegions: focusRegions,
                       autoEnhanceHDR: autoEnhanceHDR, hdrHighlightLimit: hdrHighlightLimit)
    }
}

@MainActor final class CanvasView: MTKView, MTKViewDelegate {
    private var ciContext: CIContext?
    private var queue: MTLCommandQueue?
    private let outputSpace = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!
    private var photo: DisplayPhoto?
    private var identity = ""
    private var hdr = true
    private var autoEnhanceHDR = false
    private var hdrHighlightLimit = HDRHighlightPreferences.defaultLimit
    private var toneAdjustment: PhotoToneAdjustment?
    private var autoAdjustmentTask: Task<Void, Never>?
    private var zoom: Double = 1
    private var pan = CGPoint.zero
    private var focusRegions: [FocusRegion] = []
    private var dragPoint: CGPoint?
    private var screenObserver: NSObjectProtocol?
    private var lastReportedFit: Double = 0
    private var frameRevision: UInt64 = 0
    private var retriedFrame = false
    var onZoom: ((Double) -> Void)?
    var onFitScale: ((Double) -> Void)?
    var onFailure: ((String) -> Void)?

    init() {
        super.init(frame: .zero, device: MTLCreateSystemDefaultDevice())
        colorPixelFormat = .rgba16Float; framebufferOnly = false
        isPaused = true; enableSetNeedsDisplay = true; autoResizeDrawable = true
        delegate = self
        if let device, let queue = device.makeCommandQueue() {
            self.queue = queue
            ciContext = CIContext(mtlCommandQueue: queue, options: [.workingColorSpace: outputSpace, .workingFormat: CIFormat.RGBAh, .cacheIntermediates: false])
        }
        (layer as? CAMetalLayer)?.colorspace = outputSpace
        screenObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.needsDisplay = true }
        }
    }
    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    deinit {
        autoAdjustmentTask?.cancel()
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
    }
    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { false }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); needsDisplay = true }
    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties(); reportFit(); needsDisplay = true
    }

    func configure(photo: DisplayPhoto?, identity: String, hdr: Bool, zoom: Double, focusRegions: [FocusRegion] = [],
                   autoEnhanceHDR: Bool = false, hdrHighlightLimit: Double = HDRHighlightPreferences.defaultLimit) {
        let photoChanged = self.photo?.image !== photo?.image
        let highlightLimit = HDRHighlightPreferences.clamped(hdrHighlightLimit)
        guard photoChanged || self.identity != identity || self.hdr != hdr || self.zoom != zoom ||
              self.focusRegions != focusRegions || self.autoEnhanceHDR != autoEnhanceHDR ||
              self.hdrHighlightLimit != highlightLimit else { return }
        if photoChanged {
            autoAdjustmentTask?.cancel()
            autoAdjustmentTask = nil
            toneAdjustment = nil
        }
        if self.identity != identity { pan = .zero; self.identity = identity }
        self.photo = photo; self.hdr = hdr; self.zoom = zoom
        self.focusRegions = focusRegions
        self.autoEnhanceHDR = autoEnhanceHDR
        self.hdrHighlightLimit = highlightLimit
        frameRevision &+= 1; retriedFrame = false
        reportFit()
        if zoom == 1 { pan = .zero }
        (layer as? CAMetalLayer)?.wantsExtendedDynamicRangeContent = hdr && photo != nil && (photo?.isHDR == true || autoEnhanceHDR)
        prepareAutoAdjustment()
        if ciContext == nil, photo != nil { DispatchQueue.main.async { [weak self] in self?.onFailure?(L10n.text("当前 Mac 无法建立 Metal 预览，请检查图形设备。")) } }
        needsDisplay = true
    }

    private func prepareAutoAdjustment() {
        guard hdr, autoEnhanceHDR, let photo, !photo.isHDR, toneAdjustment == nil, autoAdjustmentTask == nil else { return }
        let image = photo.image
        autoAdjustmentTask = Task { [weak self] in
            let adjustment = await AutoPhotoAdjustment.shared.analyze(image)
            guard !Task.isCancelled, let self else { return }
            self.autoAdjustmentTask = nil
            self.toneAdjustment = adjustment
            self.frameRevision &+= 1
            self.retriedFrame = false
            self.needsDisplay = true
        }
    }

    private var fit: Double {
        guard let photo, photo.size.width > 0, photo.size.height > 0 else { return 1 }
        return max(0.0001, min(bounds.width / photo.size.width, bounds.height / photo.size.height))
    }
    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        reportFit(); needsDisplay = true
    }
    private func reportFit() {
        let value = fit
        guard abs(value - lastReportedFit) > 0.000001 else { return }
        lastReportedFit = value
        DispatchQueue.main.async { [weak self] in self?.onFitScale?(value) }
    }
    func draw(in view: MTKView) {
        guard bounds.width > 0, bounds.height > 0,
              let drawable = currentDrawable, let command = makeFrameCommandBuffer() else { return }
        let drawStarted = ProcessInfo.processInfo.systemUptime
        do { try encodeFrame(to: drawable.texture, command: command) }
        catch { DispatchQueue.main.async { [weak self] in self?.onFailure?(error.localizedDescription) }; return }
        frameRevision &+= 1
        let revision = frameRevision, retainedImage = photo?.image
        trackFrameMetrics(command, started: drawStarted)
        command.addCompletedHandler { [weak self, retainedImage] buffer in
            withExtendedLifetime(retainedImage) {}
            let message = buffer.error?.localizedDescription
            Task { @MainActor [weak self] in
                guard let self, self.frameRevision == revision else { return }
                if let message {
                    if self.retriedFrame { self.onFailure?(message) }
                    else { self.retriedFrame = true; self.needsDisplay = true }
                } else { self.retriedFrame = false }
            }
        }
        command.present(drawable); command.commit()
    }

    /// Shared by the onscreen canvas and pixel-level render checks.
    func makeFrameCommandBuffer() -> MTLCommandBuffer? { queue?.makeCommandBuffer() }
    func trackFrameMetrics(_ command: MTLCommandBuffer, started: TimeInterval) {
        guard photo != nil, let sample = PreviewDiagnostics.shared.currentSample(path: identity) else { return }
        command.addCompletedHandler { buffer in
            if buffer.error == nil { PreviewDiagnostics.shared.rendered(sample, milliseconds: (ProcessInfo.processInfo.systemUptime - started) * 1000) }
            else { PreviewDiagnostics.shared.failed(sample) }
        }
    }

    func encodeFrame(to texture: MTLTexture, command: MTLCommandBuffer) throws {
        guard bounds.width > 0, bounds.height > 0, let ciContext else { return }
        let viewport = CGRect(x: 0, y: 0, width: texture.width, height: texture.height)
        let background = CIImage(color: .black).cropped(to: viewport)
        var frame = background
        if let photo {
            var image = photo.image
            let headroom = hdr ? max(1, window?.screen?.maximumExtendedDynamicRangeColorComponentValue ?? 1) : 1
            if #available(macOS 15, *), photo.isHDR {
                if let mapped = CIFilter(name: "CIToneMapHeadroom", parameters: [kCIInputImageKey: image, "inputSourceHeadroom": photo.headroom, "inputTargetHeadroom": Float(headroom)])?.outputImage { image = mapped }
            } else if hdr, autoEnhanceHDR, !photo.isHDR, let toneAdjustment {
                image = toneAdjustment.apply(to: image, headroom: headroom, highlightLimit: hdrHighlightLimit)
            }
            let scale = min(viewport.width / photo.size.width, viewport.height / photo.size.height) * zoom
            let x = (viewport.width - photo.size.width * scale) / 2 + pan.x * viewport.width / bounds.width
            let y = (viewport.height - photo.size.height * scale) / 2 + pan.y * viewport.height / bounds.height
            let placed = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
                .transformed(by: CGAffineTransform(translationX: x, y: y))
            frame = placed.composited(over: background).cropped(to: viewport)
            // Draw after tone mapping, using exactly the image's drawable-size and pan transform.
            // Border widths stay constant on screen, including when zooming or using Retina.
            let line = 2 * viewport.width / bounds.width
            let ordered = focusRegions.filter { $0.kind != .inFocus } + focusRegions.filter { $0.kind == .inFocus }
            for region in ordered {
                let rect = CGRect(x: x + region.rect.minX * photo.size.width * scale,
                                  y: y + (1 - region.rect.maxY) * photo.size.height * scale,
                                  width: region.rect.width * photo.size.width * scale,
                                  height: region.rect.height * photo.size.height * scale)
                let color: CIColor
                switch region.kind {
                case .inFocus: color = CIColor(red: 1, green: 0.05, blue: 0.05)
                case .selected: color = CIColor(red: 1, green: 0.85, blue: 0)
                case .recorded: color = CIColor(red: 0, green: 0.85, blue: 1)
                }
                frame = border(rect, width: line + 2, color: .black, over: frame)
                frame = border(rect, width: line, color: color, over: frame)
            }
            frame = frame.cropped(to: viewport)
        }
        let destination = CIRenderDestination(mtlTexture: texture, commandBuffer: command)
        destination.colorSpace = outputSpace
        destination.isFlipped = true
        destination.alphaMode = .none
        _ = try ciContext.startTask(toRender: frame, from: viewport, to: destination, at: .zero)
    }

    private func border(_ rect: CGRect, width: CGFloat, color: CIColor, over image: CIImage) -> CIImage {
        let outer = rect.insetBy(dx: -width / 2, dy: -width / 2)
        let thickness = min(width, min(outer.width, outer.height) / 2)
        let strips = [CGRect(x: outer.minX, y: outer.minY, width: outer.width, height: thickness),
                      CGRect(x: outer.minX, y: outer.maxY - thickness, width: outer.width, height: thickness),
                      CGRect(x: outer.minX, y: outer.minY, width: thickness, height: outer.height),
                      CGRect(x: outer.maxX - thickness, y: outer.minY, width: thickness, height: outer.height)]
        return strips.reduce(image) { CIImage(color: color).cropped(to: $1).composited(over: $0) }
    }
    private func changeZoom(_ value: Double, at anchor: CGPoint) {
        let new = min(10, max(0.1, value)), ratio = new / zoom
        let centered = CGPoint(x: anchor.x - bounds.midX, y: anchor.y - bounds.midY)
        pan = CGPoint(x: centered.x - (centered.x - pan.x) * ratio, y: centered.y - (centered.y - pan.y) * ratio)
        zoom = new; onZoom?(new); needsDisplay = true
    }
    override func magnify(with event: NSEvent) { changeZoom(zoom * max(0.1, 1 + event.magnification), at: convert(event.locationInWindow, from: nil)) }
    override func scrollWheel(with event: NSEvent) {
        if event.modifierFlags.contains(.command) || event.modifierFlags.contains(.option) {
            changeZoom(zoom * exp(event.scrollingDeltaY * 0.015), at: convert(event.locationInWindow, from: nil))
        } else {
            let multiplier: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 14
            // Precise touch gestures grab the photo, independent of the system scroll preference.
            let direction: CGFloat = event.hasPreciseScrollingDeltas && !event.isDirectionInvertedFromDevice ? -1 : 1
            pan.x += event.scrollingDeltaX * multiplier * direction
            // AppKit's vertical scroll axis is opposite to the Core Image canvas Y axis.
            pan.y -= event.scrollingDeltaY * multiplier * direction
            needsDisplay = true
        }
    }
    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        if event.clickCount == 2 {
            let pixelZoom = min(10, max(0.1, 1 / (fit * (window?.backingScaleFactor ?? 2))))
            changeZoom(abs(zoom - 1) < 0.001 ? pixelZoom : 1, at: convert(event.locationInWindow, from: nil))
            if zoom == 1 { pan = .zero }; return
        }
        dragPoint = convert(event.locationInWindow, from: nil); NSCursor.closedHand.push()
    }
    override func mouseDragged(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if let previous = dragPoint { pan.x += point.x - previous.x; pan.y += point.y - previous.y; needsDisplay = true }
        dragPoint = point
    }
    override func mouseUp(with event: NSEvent) { if dragPoint != nil { NSCursor.pop() }; dragPoint = nil }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }
}

struct PhotoToneAdjustment {
    static let colorSpace = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!
    private static let luminanceWeights = CIVector(x: 0.2290, y: 0.6917, z: 0.0793)
    private static let preserveColor = CIColorKernel(source: """
        kernel vec4 adjustLuminance(__sample source, __sample adjusted, vec3 weights,
                                   float highlightStart, float highlightBoost, float peak) {
            vec3 rgb = unpremultiply(source).rgb;
            float originalY = max(dot(rgb, weights), 0.0001);
            float adjustedY = dot(unpremultiply(adjusted).rgb, weights);
            float baseGain = 1.0 + 0.30 * (clamp(adjustedY / originalY, 0.84, 1.16) - 1.0);
            float highlightGain = 1.0 + highlightBoost * smoothstep(highlightStart, 1.0, originalY * baseGain);
            float maxChannel = max(max(rgb.r, max(rgb.g, rgb.b)), 0.0001);
            float gain = min(baseGain * highlightGain, peak / maxChannel);
            return vec4(source.rgb * gain, source.a);
        }
        """)

    let adjusted: CIImage
    let brightAreaFraction: Float

    func apply(to image: CIImage, headroom: CGFloat, highlightLimit: Double = HDRHighlightPreferences.defaultLimit) -> CIImage {
        let coverage = min(1, max(0, (brightAreaFraction - 0.04) / 0.21))
        let brightWeight = coverage * coverage * (3 - 2 * coverage)
        let peak = Float(min(max(1, headroom), HDRHighlightPreferences.clamped(highlightLimit)))
        let availableBoost = peak - 1
        let protectedBoost = min(0.35 * availableBoost, 0.20)
        let highlightStart: Float = 0.50 + 0.31 * brightWeight
        let highlightBoost = availableBoost + (protectedBoost - availableBoost) * brightWeight
        return Self.preserveColor?.apply(extent: image.extent, arguments: [
            image, adjusted, Self.luminanceWeights, highlightStart, highlightBoost, peak
        ]) ?? image
    }

    static func brightAreaFraction(of image: CIImage, context: CIContext) -> Float {
        let scale = min(1, 128 / max(image.extent.width, image.extent.height))
        let sample = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let bounds = sample.extent.integral
        let rowBytes = Int(bounds.width) * 4
        var pixels = [UInt8](repeating: 0, count: rowBytes * Int(bounds.height))
        pixels.withUnsafeMutableBytes {
            context.render(sample, toBitmap: $0.baseAddress!, rowBytes: rowBytes, bounds: bounds,
                           format: .RGBA8, colorSpace: colorSpace)
        }
        let weights = luminanceWeights
        var totalAlpha = 0
        var brightAlpha = 0
        for index in stride(from: 0, to: pixels.count, by: 4) {
            let alpha = Int(pixels[index + 3])
            totalAlpha += alpha
            let y = weights.x * CGFloat(pixels[index]) + weights.y * CGFloat(pixels[index + 1]) + weights.z * CGFloat(pixels[index + 2])
            if y >= 0.75 * CGFloat(alpha) { brightAlpha += alpha }
        }
        return totalAlpha > 0 ? Float(brightAlpha) / Float(totalAlpha) : 0
    }
}

private actor AutoPhotoAdjustment {
    static let shared = AutoPhotoAdjustment()
    private let context = CIContext(options: [.workingColorSpace: PhotoToneAdjustment.colorSpace])

    func analyze(_ image: CIImage) -> PhotoToneAdjustment? {
        guard !Task.isCancelled else { return nil }
        let scale = min(1, 512 / max(image.extent.width, image.extent.height))
        let sample = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        // The decoded image is already oriented. Keep its geometry for zoom and focus overlays.
        let filters = sample.autoAdjustmentFilters(options: [.enhance: true, .redEye: false, .crop: false, .level: false])
        guard !Task.isCancelled else { return nil }
        let adjusted = filters.reduce(image) { current, filter in
            filter.setValue(current, forKey: kCIInputImageKey)
            return filter.outputImage ?? current
        }
        return PhotoToneAdjustment(adjusted: adjusted, brightAreaFraction: PhotoToneAdjustment.brightAreaFraction(of: image, context: context))
    }
}
