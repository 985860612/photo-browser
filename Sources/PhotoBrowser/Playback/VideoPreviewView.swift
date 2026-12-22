import AVKit
import SwiftUI
import BrowserCore

struct VideoPreviewView: View {
    @EnvironmentObject private var store: BrowserStore
    let file: PhotoFile
    @ObservedObject var playback: VideoPlayback
    var body: some View {
        ZStack {
            Color.black
            NativeVideoPlayer(player: playback.player, showsControls: !file.isLivePhoto, isPlaying: playback.isPlaying,
                              toggleFullscreen: { store.toggleFullscreenPreview() })
            if playback.fileID == file.id {
                if let failure = playback.failure {
                    ContentUnavailableView(L10n.text("视频播放失败"), systemImage: "film", description: Text(failure))
                } else if playback.loading { ProgressView(L10n.text("加载视频…")) }
            }
        }
        .overlay(alignment: .topTrailing) {
            // Use the browser's fullscreen mode so Esc and the filmstrip stay in sync.
            if !file.isLivePhoto && !store.isFullscreenPreview {
                Button { store.toggleFullscreenPreview() } label: {
                    Label(L10n.text("全屏播放"), systemImage: "arrow.up.left.and.arrow.down.right")
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12).padding(.vertical, 8)
                        .background(.black.opacity(0.65), in: Capsule())
                }
                .buttonStyle(.plain)
                .padding(12)
            }
        }
        .task(id: file) { await playback.load(file) }
    }
}

private final class PreviewPlayerView: AVPlayerView {
    var toggleFullscreen: (() -> Void)?

    private var hideTask: Task<Void, Never>?
    private var mouseMonitor: Any?
    private weak var enabledMouseWindow: NSWindow?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateMouseDelivery()
    }

    private func updateMouseDelivery() {
        if enabledMouseWindow !== window || mouseMonitor == nil {
            enabledMouseWindow?.acceptsMouseMovedEvents = false
            enabledMouseWindow = nil
        }
        if mouseMonitor != nil, let window, !window.acceptsMouseMovedEvents {
            window.acceptsMouseMovedEvents = true
            enabledMouseWindow = window
        }
    }

    func configureControls(enabled: Bool, playing: Bool) {
        guard enabled && playing else {
            if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
            mouseMonitor = nil
            updateMouseDelivery()
            hideTask?.cancel()
            hideTask = nil
            let style: AVPlayerViewControlsStyle = enabled ? .floating : .none
            if controlsStyle != style { controlsStyle = style }
            return
        }
        guard mouseMonitor == nil else { return }
        // AVKit's subviews can receive mouse movement before the player view does.
        mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged, .leftMouseUp]) { [weak self] event in
            if let self, let window = self.window, event.window === window,
               self.visibleRect.contains(self.convert(event.locationInWindow, from: nil)) {
                self.revealControls()
            }
            return event
        }
        updateMouseDelivery()
        revealControls()
    }

    // The floating panel can be moved. Hit-test its actual position instead of reserving a fixed strip.
    private var pointerOverControls: Bool {
        guard let window, let superview else { return false }
        let point = superview.convert(window.mouseLocationOutsideOfEventStream, from: nil)
        var hit = hitTest(point)
        while let view = hit, view !== self {
            if view is NSControl || (view.bounds.height < bounds.height && view.bounds.width <= bounds.width) {
                return true
            }
            hit = view.superview
        }
        return false
    }

    private func revealControls() {
        if controlsStyle != .floating { controlsStyle = .floating }
        hideTask?.cancel()
        hideTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            guard let self, self.mouseMonitor != nil else { return }
            if NSEvent.pressedMouseButtons != 0 || self.pointerOverControls {
                self.revealControls()
            } else {
                self.controlsStyle = .none
            }
        }
    }

    // Let the native controls handle their own clicks and drag gestures.
    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2, let toggleFullscreen {
            toggleFullscreen()
            return
        }
        super.mouseDown(with: event)
    }
}

private struct NativeVideoPlayer: NSViewRepresentable {
    let player: AVPlayer
    let showsControls: Bool
    let isPlaying: Bool
    let toggleFullscreen: () -> Void
    func makeNSView(context: Context) -> PreviewPlayerView {
        let view = PreviewPlayerView()
        view.controlsStyle = showsControls ? .floating : .none; view.videoGravity = .resizeAspect; view.player = player
        view.showsFullScreenToggleButton = false
        view.showsSharingServiceButton = false
        return view
    }
    func updateNSView(_ view: PreviewPlayerView, context: Context) {
        view.toggleFullscreen = showsControls ? toggleFullscreen : nil
        view.configureControls(enabled: showsControls, playing: isPlaying)
        if view.player !== player { view.player = player }
    }
    static func dismantleNSView(_ view: PreviewPlayerView, coordinator: ()) {
        view.configureControls(enabled: false, playing: false)
        view.toggleFullscreen = nil
        view.player = nil
    }
}
