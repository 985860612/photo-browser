import AppKit
import SwiftUI
import BrowserCore

extension BrowserStore {
    func handleKeyDown(_ event: NSEvent, in window: NSWindow?) -> NSEvent? {
        guard !isMoving else { return event }
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if isFullscreenPreview, event.keyCode == 53, modifiers.intersection([.command, .control, .option]).isEmpty { closeFullscreenPreview(); return nil }
        guard let window, !(window.firstResponder is NSTextView), !(window.firstResponder is NSTextField),
              window.identifier?.rawValue != "PhotoBrowser.Settings",
              !isLoading, window.attachedSheet == nil, NSApp.modalWindow == nil else { return event }
        if event.keyCode == 8, modifiers == .command, canCopyFiles {
            copyFilesToClipboard(); return nil
        }
        if event.keyCode == 8, modifiers == [.command, .shift], selectedFolderID == nil, focusedFile != nil, focusedFile?.kind != .video {
            if !event.isARepeat { copyImageToClipboard() }
            return nil
        }
        guard modifiers.intersection([.command, .control, .option]).isEmpty else { return event }
        if event.keyCode == 51 || event.keyCode == 117 {
            // Holding Delete must not remove the next automatically selected photo.
            if !event.isARepeat { deleteSelection() }
            return nil
        }
        if event.keyCode == 123 || event.keyCode == 124 {
            step(event.keyCode == 123 ? -1 : 1, extendingSelection: event.modifierFlags.contains(.shift))
            return nil
        }
        if (event.keyCode == 36 || event.keyCode == 76), selectedFolderID != nil {
            openSelectedFolder(); return nil
        }
        if event.keyCode == 49, focusedFile != nil, selectedFolderID == nil {
            if focusedFile?.kind == .video { if !event.isARepeat { toggleVideoPlayback() }; return nil }
            if playbackFile?.isLivePhoto == true { if !event.isARepeat { video.toggle() }; return nil }
            toggleFullscreenPreview(); return nil
        }
        if let key = event.charactersIgnoringModifiers?.lowercased(), key.utf8.count == 1,
           let initial = key.first, initial.isLetter || initial.isNumber {
            jumpToInitial(initial)
            return nil
        }
        return event
    }

    private func jumpToInitial(_ initial: Character) {
        let folders = scope == "all" && !isFullscreenPreview ? navigationEntries : []
        let photos = visibleAssets
        let count = folders.count + photos.count
        func matches(_ index: Int) -> Bool {
            let name = index < folders.count ? folders[index].lastPathComponent : photos[index - folders.count].name
            return Self.nameInitial(name) == initial
        }

        let current: Int?
        if let selectedFolderID {
            current = folders.firstIndex { $0.path == selectedFolderID }
        } else {
            current = visibleIndex(of: focusedID).map { folders.count + $0 }
        }
        // Cycle only when the current card already matches this initial.
        let start = current.flatMap { matches($0) ? $0 + 1 : nil } ?? 0
        guard let next = (start..<count).first(where: matches) ?? (0..<start).first(where: matches) else { return }
        if next < folders.count {
            selectFolder(folders[next])
        } else {
            select(photos[next - folders.count], modifiers: [])
        }
        navigationScrollTarget = selectedItemID
    }

    private static let initials = NSCache<NSString, NSString>()

    private static func nameInitial(_ name: String) -> Character? {
        guard let first = name.first else { return nil }
        if first.isASCII { return first.lowercased().first }
        // Keep some context for polyphonic characters and bound work on long filenames.
        let prefix = String(name.prefix(4))
        if let cached = initials.object(forKey: prefix as NSString) { return (cached as String).first }
        let latin = prefix.applyingTransform(.mandarinToLatin, reverse: false) ?? prefix
        let initial = String(latin.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil).prefix(1))
        initials.setObject(initial as NSString, forKey: prefix as NSString)
        return initial.first
    }
}
