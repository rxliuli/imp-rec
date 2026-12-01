import AppKit
import Foundation
import OSLog

private let logger = Logger(subsystem: "com.rxliuli.imp-rec", category: "SaveDirectoryStore")

final class ScopedDirectoryAccess {
    let url: URL
    private var isAccessing: Bool

    init(url: URL, isAccessing: Bool) {
        self.url = url
        self.isAccessing = isAccessing
    }

    func stopAccessing() {
        guard isAccessing else { return }
        isAccessing = false
        url.stopAccessingSecurityScopedResource()
    }

    deinit {
        stopAccessing()
    }
}

enum SaveDirectoryStore {
    private static let bookmarkKey = "saveDirectoryBookmark"

    @MainActor
    static func resolveOrSelectDirectory() async -> ScopedDirectoryAccess? {
        if let existing = resolveStoredBookmark() {
            return existing
        }
        return await promptForDirectory()
    }

    private static func resolveStoredBookmark() -> ScopedDirectoryAccess? {
        guard let data = UserDefaults.standard.data(forKey: bookmarkKey) else {
            return nil
        }

        do {
            var isStale = false
            let url = try URL(
                resolvingBookmarkData: data,
                options: [.withSecurityScope],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )

            guard url.startAccessingSecurityScopedResource() else {
                logger.warning("Failed to start accessing security-scoped save directory")
                clearStoredBookmark()
                return nil
            }

            guard isValidWritableDirectory(url) else {
                logger.warning("Stored save directory is no longer available or writable")
                url.stopAccessingSecurityScopedResource()
                clearStoredBookmark()
                return nil
            }

            if isStale {
                storeBookmark(for: url)
            }

            return ScopedDirectoryAccess(url: url, isAccessing: true)
        } catch {
            logger.warning(
                "Failed to resolve save directory bookmark: \(error.localizedDescription, privacy: .public)"
            )
            clearStoredBookmark()
            return nil
        }
    }

    @MainActor
    private static func promptForDirectory() async -> ScopedDirectoryAccess? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Save Here"
        panel.message = "Choose a folder to save your recordings."

        NSApp.activate(ignoringOtherApps: true)

        let response: NSApplication.ModalResponse
        if let window = NSApp.keyWindow
            ?? NSApp.windows.first(where: { $0.isVisible && $0.canBecomeKey })
        {
            response = await panel.beginSheetModal(for: window)
        } else {
            response = panel.runModal()
        }

        guard response == .OK, let selectedURL = panel.url else {
            return nil
        }

        guard isValidWritableDirectory(selectedURL) else {
            logger.warning("Selected save directory is not writable")
            return nil
        }

        storeBookmark(for: selectedURL)
        let started = selectedURL.startAccessingSecurityScopedResource()
        return ScopedDirectoryAccess(url: selectedURL, isAccessing: started)
    }

    private static func storeBookmark(for url: URL) {
        do {
            let data = try url.bookmarkData(
                options: [.withSecurityScope],
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
            UserDefaults.standard.set(data, forKey: bookmarkKey)
        } catch {
            logger.error(
                "Failed to persist save directory bookmark: \(error.localizedDescription, privacy: .public)"
            )
        }
    }

    private static func clearStoredBookmark() {
        UserDefaults.standard.removeObject(forKey: bookmarkKey)
    }

    private static func isValidWritableDirectory(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        guard
            FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
            isDirectory.boolValue,
            FileManager.default.isWritableFile(atPath: url.path)
        else {
            return false
        }

        var relationship: FileManager.URLRelationship = .other
        if (try? FileManager.default.getRelationship(
            &relationship, of: .trashDirectory, in: .allDomainsMask, toItemAt: url)) != nil,
            relationship == .contains
        {
            return false
        }

        return true
    }
}
