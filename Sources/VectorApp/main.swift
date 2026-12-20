import AppKit
import VectorCore
import VectorKit

// Vector menu-bar app. LSUIElement in Info.plist (no Dock icon); accessory policy for bare-binary runs too.
//
//   VectorApp                      normal launch (status item)
//   VectorApp --check-permissions  print permission status as JSON and exit (never prompts); run it through
//                                  `open -n -W --stdout <file>` or the Automation states are the terminal's
//   VectorApp --run-setup          ask for every permission (same as the menu item), then print the JSON and exit;
//                                  use `open -n build/Vector.app --args --run-setup` so prompts name Vector.app

let args = CommandLine.arguments.dropFirst()
if args.contains("--check-permissions") {
    print(Permissions.reportJSON())
    fflush(stdout)
    exit(0)
}

if args.contains("--run-setup") {
    // A real app run loop, so the system's consent prompts can appear and their callbacks arrive.
    MainActor.assumeIsolated {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let config = VectorConfig.fromEnvironment()
        let log = AppLog(directory: config.logsDirectory)
        let window = PermissionsWindow()
        window.show()                                     // makes Vector the frontmost app while it asks
        Task.detached {
            log("--run-setup started")
            let lines = await AppSetup.run { line in
                log("setup: \(line)"); print(line); fflush(stdout)
                Task { @MainActor in window.setActivity(line) }
            }
            print(AppSetup.summary(lines))
            await MainActor.run { window.setActivity("Setup finished. This window closes in 5 s.") }
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            let json = Permissions.reportJSON()
            log("--run-setup done: " + json.replacingOccurrences(of: "\n", with: " "))
            print(json)
            fflush(stdout)
            exit(0)
        }
        app.run()
        _ = window
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
    _ = delegate
}
