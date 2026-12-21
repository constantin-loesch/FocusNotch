import AppKit
import ServiceManagement

/// Removes FocusNotch from this Mac: app (to the Trash), widget, login item, settings and statistics.
@MainActor
enum AppRemover {
    private static let lsregister =
        "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

    /// Throws if the app can't be moved to the Trash – in that case the settings and statistics are untouched.
    static func removeApp(model: PomodoroModel) throws {
        let bundle = Bundle.main.bundleURL
        guard bundle.pathExtension == "app", let bundleID = Bundle.main.bundleIdentifier else {
            throw CocoaError(.fileNoSuchFile)
        }

        // Both need the app in its original place, so they come before the move (and are undone if it fails)
        let loginItem = SMAppService.mainApp.status == .enabled
        if loginItem { try? SMAppService.mainApp.unregister() }
        runLSRegister("-u", bundle)

        do {
            try FileManager.default.trashItem(at: bundle, resultingItemURL: nil)
        } catch {
            runLSRegister("-f", bundle)
            if loginItem { try? SMAppService.mainApp.register() }
            throw error
        }

        model.stopSaving() // otherwise the data would be written again right away
        UserDefaults.standard.removePersistentDomain(forName: bundleID)
        try? FileManager.default.removeItem(at: SharedStore.directory)
    }

    private static func runLSRegister(_ option: String, _ bundle: URL) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: lsregister)
        p.arguments = [option, bundle.path]
        do { try p.run(); p.waitUntilExit() } catch { NSLog("lsregister: \(error)") }
    }
}
