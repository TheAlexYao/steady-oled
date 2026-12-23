import AppKit
import SteadyOLEDCore

let arguments = CommandLine.arguments

if arguments.count == 3, arguments[1] == "--render-icon" {
    exit(Icons.renderIconSet(to: arguments[2]) ? 0 : 1)
}
if arguments.dropFirst().first == Watchdog.argument {
    exit(Watchdog.run())
}

// Single instance. The kernel releases the lock if this process dies, so it cannot go stale.
let supportDirectory = RecoveryJournal.standard.directory
try? FileManager.default.createDirectory(at: supportDirectory, withIntermediateDirectories: true)
guard let instanceLock = FileLock(url: supportDirectory.appendingPathComponent("app.lock")) else {
    FileHandle.standardError.write(Data("SteadyOLED is already running, or its support folder is not writable.\n".utf8))
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)

// Ctrl-C and `pkill` arrive as signals. Handling them on the main queue makes it safe to talk to
// the display, so the panel is handed back before the process exits. A write to a helper that has
// died must not kill the app either.
signal(SIGPIPE, SIG_IGN)
let signalSources = [SIGINT, SIGTERM].map { number in
    signal(number, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
    source.setEventHandler {
        MainActor.assumeIsolated { delegate.controller.shutDown() }
        exit(0)
    }
    source.resume()
    return source
}

withExtendedLifetime((instanceLock, signalSources)) { app.run() }
