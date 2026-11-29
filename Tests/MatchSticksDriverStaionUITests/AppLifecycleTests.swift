import AppKit

@MainActor
func appLifecycleTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    let delegate = AppLifecycleDelegate()
    check(delegate.applicationShouldTerminateAfterLastWindowClosed(NSApplication.shared),
          "closing the last window terminates the app instead of leaving a background process")

    let repositoryRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    let appSource = (try? String(contentsOf: repositoryRoot.appendingPathComponent(
        "Sources/MatchSticksDriverStaion/MatchSticksDriverStaionApp.swift"), encoding: .utf8)) ?? ""
    let buildScript = (try? String(contentsOf: repositoryRoot.appendingPathComponent(
        "scripts/build-app.sh"), encoding: .utf8)) ?? ""
    check(appSource.contains("@NSApplicationDelegateAdaptor(AppLifecycleDelegate.self)"),
          "the main app installs the last-window lifecycle delegate through NSApplicationDelegateAdaptor")
    check(!appSource.contains("NSApplication.shared.delegate ="),
          "the main app does not assign NSApplication.shared.delegate directly (SwiftUI overwrites it in App.run())")
    check(!buildScript.contains("LSBackgroundOnly") && !buildScript.contains("LSUIElement"),
          "the packaged app is not declared as a background-only or agent application")
}
