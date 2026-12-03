import AppKit
import SnipsApp
import SnipsCore

@main
enum SnipsMain {
    @MainActor
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) {
            app.run()
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var controller: AppController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Two copies would both expand every trigger, so only one may run. Tell the running
        // one, so the user sees why nothing new appeared.
        if NSRunningApplication.runningApplications(withBundleIdentifier: AppInfo.bundleIdentifier)
            .contains(where: { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }) {
            DistributedNotificationCenter.default().postNotificationName(
                AppInfo.alreadyRunningNotification, object: nil, userInfo: nil, deliverImmediately: true
            )
            NSApp.terminate(nil)
            return
        }

        if ApplicationsFolder.offerMoveIfNeeded() { return }

        let controller = AppController(store: SnippetStore(fileURL: SnippetStore.defaultFileURL()))
        controller.start()
        self.controller = controller
    }

    func applicationWillTerminate(_ notification: Notification) {
        controller?.stop()
    }
}

/// Opened straight from the downloaded disk image, Snips would run from a temporary, read-only
/// location: the Accessibility permission and Open at Login would point at a copy that
/// disappears. Offer to move it to Applications first.
@MainActor
enum ApplicationsFolder {
    /// Returns true when the app is quitting (moved and relaunching, or the user chose Quit).
    private static let lastMoveKey = "lastMoveToApplications"

    static func offerMoveIfNeeded() -> Bool {
        let bundle = Bundle.main.bundleURL
        guard bundle.pathExtension == "app", isTemporaryLocation(bundle) else { return false }

        // Still in a temporary location right after moving: don't offer again in a loop.
        if let last = UserDefaults.standard.object(forKey: lastMoveKey) as? Date, Date().timeIntervalSince(last) < 120 {
            UserDefaults.standard.removeObject(forKey: lastMoveKey)
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Snips couldn't finish moving"
            alert.informativeText = "Quit Snips, drag it from the disk image into your Applications folder in Finder, then open it from Applications."
            alert.addButton(withTitle: "Quit")
            alert.runModal()
            NSApp.terminate(nil)
            return true
        }

        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Move Snips to your Applications folder?"
        alert.informativeText = "Snips is running from the disk image. It needs to be in Applications to keep working after you eject the disk image or restart."
        alert.addButton(withTitle: "Move to Applications")
        alert.addButton(withTitle: "Quit")
        guard alert.runModal() == .alertFirstButtonReturn else {
            NSApp.terminate(nil)
            return true
        }

        do {
            let destination = try install(bundle)
            UserDefaults.standard.set(Date(), forKey: lastMoveKey)
            relaunch(destination)
        } catch {
            let failure = NSAlert()
            failure.alertStyle = .warning
            failure.messageText = "Couldn't move Snips"
            failure.informativeText = "Drag Snips into your Applications folder yourself, then open it from there.\n\n\(error.localizedDescription)"
            failure.runModal()
            NSApp.terminate(nil)
        }
        return true
    }

    private static func isTemporaryLocation(_ url: URL) -> Bool {
        if url.path.contains("/AppTranslocation/") { return true }
        return (try? url.resourceValues(forKeys: [.volumeIsReadOnlyKey]))?.volumeIsReadOnly == true
    }

    private static func install(_ bundle: URL) throws -> URL {
        let fileManager = FileManager.default
        var folder = URL(fileURLWithPath: "/Applications", isDirectory: true)
        if !fileManager.isWritableFile(atPath: folder.path) {
            folder = fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true)
            try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let destination = folder.appendingPathComponent(bundle.lastPathComponent)
        if fileManager.fileExists(atPath: destination.path) {
            try fileManager.trashItem(at: destination, resultingItemURL: nil)
        }
        try fileManager.copyItem(at: bundle, to: destination)
        removeQuarantine(destination)
        return destination
    }

    /// A copy made by an app (not by dragging in Finder) keeps the download quarantine, and
    /// macOS would keep running it from a temporary location. The app was already checked by
    /// Gatekeeper when it was opened from the disk image, so the mark can go.
    private static func removeQuarantine(_ app: URL) {
        let attribute = "com.apple.quarantine"
        var paths = [app.path]
        if let enumerator = FileManager.default.enumerator(at: app, includingPropertiesForKeys: nil) {
            for case let url as URL in enumerator { paths.append(url.path) }
        }
        for path in paths {
            removexattr(path, attribute, XATTR_NOFOLLOW)
        }
    }

    /// Opens the moved copy once this one has quit (only one copy may run at a time).
    private static func relaunch(_ app: URL) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "sleep 1; /usr/bin/open \"$0\"", app.path]
        try? process.run()
        NSApp.terminate(nil)
    }
}
