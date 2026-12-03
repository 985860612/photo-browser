import SwiftUI
import AppKit
import BrowserCore

struct PreviewSettingsView: View {
    @EnvironmentObject private var store: BrowserStore
    @AppStorage(HDRHighlightPreferences.key) private var savedHighlightLimit = HDRHighlightPreferences.defaultLimit
    @State private var selectedTab: SettingsTab = .browsing
    @State private var windowHeight: CGFloat = 540
    @State private var interfaceLanguage = InterfaceLanguage.saved

    private enum SettingsTab { case browsing, ai, cache, diagnostics, updates }

    private enum InterfaceLanguage: String {
        case system, simplifiedChinese = "zh-Hans", english = "en"

        static var saved: Self {
            guard let identifier = Bundle.main.bundleIdentifier,
                  let languages = UserDefaults.standard.persistentDomain(forName: identifier)?["AppleLanguages"] as? [String],
                  !languages.isEmpty else { return .system }
            let language = Bundle.preferredLocalizations(from: ["en", "zh-Hans"], forPreferences: languages).first ?? "en"
            return Self(rawValue: language) ?? .system
        }

        func save() {
            // Only override this app's language. Removing the override restores system preferences.
            if self == .system { UserDefaults.standard.removeObject(forKey: "AppleLanguages") }
            else { UserDefaults.standard.set([rawValue], forKey: "AppleLanguages") }
        }
    }

    var body: some View {
        TabView(selection: $selectedTab) {
            settingsForm { browsingSections }
                .tabItem { Label(L10n.text("浏览"), systemImage: "photo") }.tag(SettingsTab.browsing)
            settingsForm { AIModelSettingsView(defaults: store.preferencesDefaults) }
                .tabItem { Label(L10n.text("AI 模型"), systemImage: "sparkles") }.tag(SettingsTab.ai)
            settingsForm { CacheSettingsView() }
                .tabItem { Label(L10n.text("缓存"), systemImage: "internaldrive") }.tag(SettingsTab.cache)
            settingsForm { PreviewDiagnosticsSettingsView() }
                .tabItem { Label(L10n.text("诊断"), systemImage: "chart.bar") }.tag(SettingsTab.diagnostics)
            settingsForm { UpdateSettingsView() }
                .tabItem { Label(L10n.text("更新"), systemImage: "arrow.down.circle") }.tag(SettingsTab.updates)
        }
        .frame(width: 560, height: windowHeight)
        .background(SettingsWindowMarker(contentHeight: $windowHeight))
        .task(id: selectedTab) {
            guard selectedTab == .cache || selectedTab == .diagnostics else { return }
            while !Task.isCancelled {
                await store.updateCacheStatus()
                if selectedTab == .diagnostics { await store.updateAdjacentReadiness() }
                do { try await Task.sleep(for: .seconds(2)) } catch { break }
            }
        }
        .onChange(of: store.diskLimitGB) { _, _ in Task { await store.applyDiskLimit() } }
        .onChange(of: interfaceLanguage) { _, language in language.save() }
    }

    private func settingsForm<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(spacing: 0) {
            Form(content: content).formStyle(.grouped).scrollBounceBehavior(.basedOnSize)
            if selectedTab == .browsing {
                Text(L10n.text("语言更改将在下次启动时生效，其他更改立即生效并自动保存。"))
                    .font(.caption).foregroundStyle(.secondary).padding(.bottom, 12)
            } else if selectedTab == .cache {
                Text(L10n.text("更改立即生效并自动保存。"))
                    .font(.caption).foregroundStyle(.secondary).padding(.bottom, 12)
            }
        }
    }

    @ViewBuilder private var browsingSections: some View {
        Section {
            Picker(L10n.text("界面语言"), selection: $interfaceLanguage) {
                Text(L10n.text("跟随系统")).tag(InterfaceLanguage.system)
                Text(verbatim: "简体中文").tag(InterfaceLanguage.simplifiedChinese)
                Text(verbatim: "English").tag(InterfaceLanguage.english)
            }
        } header: { Label(L10n.text("语言"), systemImage: "character.bubble") }
        Section {
            FocusPointToggle(enabled: $store.showFocusPoints)
        } header: { Label(L10n.text("照片预览"), systemImage: "viewfinder") }
        footer: { Text(L10n.text("显示相机记录的对焦区域；红色为已合焦，黄色为已选择，青色为记录位置。")) }
        Section {
            HStack(spacing: 12) {
                Slider(value: highlightLimit, in: HDRHighlightPreferences.range, step: 0.05) {
                    Text(L10n.text("HDR 高光上限"))
                }
                Text(verbatim: highlightLimit.wrappedValue.formatted(.number.precision(.fractionLength(2))) + "×")
                    .monospacedDigit().frame(minWidth: 48, alignment: .trailing)
            }
        } header: { Label(L10n.text("HDR / EDR 预览"), systemImage: "sun.max") }
        footer: { Text(L10n.text("适用于魔杖自动增强，实际亮度取决于屏幕的可用 HDR 余量。")) }
        Section {
            Picker(L10n.text("未识别时优先使用"), selection: $store.preferredCoordinateSystem) {
                ForEach(PhotoCoordinateSystem.allCases, id: \.self) { system in
                    Text(system.label).tag(system)
                }
            }
        } header: { Label(L10n.text("照片坐标系"), systemImage: "globe") }
        footer: { Text(L10n.text("照片中的坐标系标记优先；无法识别时使用此设置。")) }
        Section {
            Stepper(value: $store.previewBefore, in: PreviewPreferences.range) {
                HStack { Text(L10n.text("向前预加载")); Spacer(); Text(L10n.text("\(store.previewBefore) 张")).monospacedDigit() }
            }
            Stepper(value: $store.previewAfter, in: PreviewPreferences.range) {
                HStack { Text(L10n.text("向后预加载")); Spacer(); Text(L10n.text("\(store.previewAfter) 张")).monospacedDigit() }
            }
            Stepper(value: $store.previewDecodeConcurrency, in: PreviewPreferences.concurrencyRange) {
                HStack { Text(L10n.text("后台解码并发")); Spacer(); Text(L10n.text("\(store.previewDecodeConcurrency) 路")).monospacedDigit() }
            }
            Button(L10n.text("恢复默认（前 2 张，后 5 张，4 路）")) {
                store.previewBefore = 2; store.previewAfter = 5; store.previewDecodeConcurrency = PreviewPreferences.defaultConcurrency
            }
        } header: { Label(L10n.text("预览缓存"), systemImage: "photo.stack") }
        footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text(L10n.text("按当前浏览顺序预加载；设为 0 可关闭该方向。"))
                Text(L10n.text("主窗口与全屏共用预加载范围，缓存受内存预算限制，当前照片优先。"))
                Text(L10n.text("解码默认 4 路，范围 1–8 路；调整后，正在解码的任务会继续完成。"))
            }.fixedSize(horizontal: false, vertical: true)
        }
    }

    private var highlightLimit: Binding<Double> {
        Binding(get: { HDRHighlightPreferences.clamped(savedHighlightLimit) },
                set: { savedHighlightLimit = HDRHighlightPreferences.clamped($0) })
    }
}

private struct SettingsWindowMarker: NSViewRepresentable {
    @Binding var contentHeight: CGFloat
    func makeNSView(context: Context) -> SettingsMarkerView {
        let view = SettingsMarkerView()
        view.contentHeight = $contentHeight
        return view
    }
    func updateNSView(_ view: SettingsMarkerView, context: Context) { view.contentHeight = $contentHeight }
}
private final class SettingsMarkerView: NSView {
    var contentHeight: Binding<CGFloat>?
    private var needsPlacement = true

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self)
        guard let window else { return }
        window.identifier = NSUserInterfaceItemIdentifier("PhotoBrowser.Settings")
        needsPlacement = true
        NotificationCenter.default.addObserver(self, selector: #selector(placeOnOpen),
            name: NSWindow.didBecomeKeyNotification, object: window)
        NotificationCenter.default.addObserver(self, selector: #selector(prepareForNextOpen),
            name: NSWindow.willCloseNotification, object: window)
        placeOnOpen()
    }

    @objc private func prepareForNextOpen() { needsPlacement = true }

    @objc private func placeOnOpen() {
        // SwiftUI finishes restoring and sizing its Settings window after attachment.
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = self.window, window.isVisible, self.needsPlacement else { return }
            self.needsPlacement = false
            let browser = NSApp.orderedWindows.first {
                $0 !== window && $0.isVisible && $0.frameAutosaveName == "PhotoBrowser.MainWindow"
            }
            guard let screen = browser?.screen ?? window.screen ?? NSScreen.main else { return }
            let available = screen.visibleFrame.insetBy(dx: 16, dy: 16)
            let chromeHeight = window.frame.height - window.contentRect(forFrameRect: window.frame).height
            let height = min(540, max(1, available.height - chromeHeight))
            self.contentHeight?.wrappedValue = height
            let size = NSSize(width: window.frame.width, height: height + chromeHeight)
            let anchor = browser?.frame ?? available
            let frame = NSRect(
                x: min(max(anchor.midX - size.width / 2, available.minX), available.maxX - size.width),
                y: min(max(anchor.midY - size.height / 2, available.minY), available.maxY - size.height),
                width: size.width, height: size.height)
            // Apply after the new SwiftUI content height has reached the hosting view.
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self, let window, self.window === window, window.isVisible else { return }
                window.setFrame(frame, display: true)
            }
        }
    }

    deinit { NotificationCenter.default.removeObserver(self) }
}
