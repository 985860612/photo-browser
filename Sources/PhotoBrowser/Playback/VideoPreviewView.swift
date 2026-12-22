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
            NativeVideoPlayer(player: playback.player, showsControls: !file.isLivePhoto,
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
        let style: AVPlayerViewControlsStyle = showsControls ? .floating : .none
        if view.controlsStyle != style { view.controlsStyle = style }
        if view.player !== player { view.player = player }
    }
    static func dismantleNSView(_ view: PreviewPlayerView, coordinator: ()) {
        view.toggleFullscreen = nil
        view.player = nil
    }
}
