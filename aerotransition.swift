// aerotransition: crossfade between AeroSpace workspaces.
//
// AeroSpace switches workspaces instantly (it moves windows off-screen) and has
// no animations. This daemon fakes one: it screenshots the focused monitor,
// covers it with that frozen image, runs the switch command underneath, then
// fades the image out, so the old workspace dissolves into the new one.
//
// The command must go through this tool (not exec-on-workspace-change), because
// the old workspace has to be captured before it disappears.
//
// Build: make install   (see README)
// Run:   aerotransition --daemon [--fade 0.15] [--settle 0.04] [--verbose]   (launchd: local.aerotransition)
// Use:   aerotransition 'aerospace workspace 3'
//        Sends the command to the daemon; runs it directly if no daemon is up.
//
// Needs Screen Recording permission (System Settings → Privacy & Security).
// Without it, commands still run, just without the fade.

import AppKit
import ScreenCaptureKit

let portName = "local.aerotransition" as CFString

func log(_ s: String) {
    let ts = ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withFullDate, .withFullTime])
    FileHandle.standardError.write("\(ts) \(s)\n".data(using: .utf8)!)
}

func option(_ name: String, _ fallback: Double) -> Double {
    let args = CommandLine.arguments
    if let i = args.firstIndex(of: name), i + 1 < args.count, let v = Double(args[i + 1]) { return v }
    return fallback
}

// MARK: - Client

func runClient(_ command: String) -> Never {
    if let port = CFMessagePortCreateRemote(nil, portName) {
        let data = Data(command.utf8) as CFData
        if CFMessagePortSendRequest(port, 0, data, 1.0, 0, nil, nil) == kCFMessagePortSuccess {
            exit(0)
        }
    }
    // No daemon: switch without the transition rather than not at all.
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/sh")
    p.arguments = ["-c", command]
    do { try p.run() } catch { exit(1) }
    p.waitUntilExit()
    exit(p.terminationStatus)
}

// MARK: - Daemon

final class OverlayWindow: NSWindow {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

extension NSScreen {
    var displayID: CGDirectDisplayID {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
    }
}

@MainActor
final class Transitioner {
    let fade = option("--fade", 0.15)
    let settle = option("--settle", 0.04)
    let verbose = CommandLine.arguments.contains("--verbose")
    let maxCover = 1.5 // never keep the screen frozen longer than this

    let window: OverlayWindow
    var displays: [CGDirectDisplayID: SCDisplay] = [:]
    var generation = 0
    var previous: Task<Void, Never>?

    init() {
        window = OverlayWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
        window.level = .screenSaver // above menu bar, SketchyBar and full-screen apps
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        window.ignoresMouseEvents = true
        window.isOpaque = true
        window.hasShadow = false
        window.backgroundColor = .black
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        let view = NSView()
        view.wantsLayer = true
        view.layer?.contentsGravity = .resize
        window.contentView = view

        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.displays = [:] }
        }
    }

    // Requests run in order: each waits until the previous one has switched
    // (not until its fade has finished), so quick repeated swipes stay snappy.
    func enqueue(_ command: String) {
        let prev = previous
        previous = Task { @MainActor in
            await prev?.value
            await self.transition(command)
        }
    }

    func transition(_ command: String) async {
        generation += 1
        let gen = generation
        let clock = ContinuousClock()
        let t0 = clock.now
        func ms(_ since: ContinuousClock.Instant) -> Int {
            let d = clock.now - since
            return Int(d.components.seconds * 1000 + d.components.attoseconds / 1_000_000_000_000_000)
        }
        let screen = await targetScreen()

        guard let screen, let image = await capture(screen) else {
            _ = await shell(command)
            return
        }

        let captured = ms(t0)

        // Cover the screen with the frozen image (this also cancels a fade
        // still running from a previous request).
        window.setFrame(screen.frame, display: false)
        window.contentView?.layer?.contents = image
        NSAnimationContext.runAnimationGroup({ $0.duration = 0; self.window.animator().alphaValue = 1 }, completionHandler: nil)
        window.orderFrontRegardless()
        window.displayIfNeeded()
        CATransaction.flush()
        try? await Task.sleep(for: .milliseconds(20)) // let the window server show it

        // Safety net: if the command hangs, don't leave the screen frozen.
        DispatchQueue.main.asyncAfter(deadline: .now() + maxCover) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.generation == gen, self.window.alphaValue == 1 else { return }
                log("command still running after \(self.maxCover)s, uncovering")
                self.fadeOut(gen)
            }
        }

        let t1 = clock.now
        let status = await shell(command)
        if status != 0 { log("command exited \(status): \(command)") }
        if verbose { log("capture \(captured)ms, command \(ms(t1))ms") }
        try? await Task.sleep(for: .seconds(settle)) // let windows redraw
        if generation == gen { fadeOut(gen) }
    }

    func fadeOut(_ gen: Int) {
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = fade
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            window.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.generation == gen else { return }
                self.window.orderOut(nil)
                self.window.contentView?.layer?.contents = nil
            }
        })
    }

    // The monitor AeroSpace considers focused.
    func targetScreen() async -> NSScreen? {
        let screens = NSScreen.screens
        if screens.count <= 1 { return screens.first }
        let out = await shellOutput("aerospace list-monitors --focused --format '%{monitor-appkit-nsscreen-screens-id}'")
        if let i = Int(out.trimmingCharacters(in: .whitespacesAndNewlines)), i >= 1, i <= screens.count {
            return screens[i - 1]
        }
        return NSScreen.main ?? screens.first
    }

    func capture(_ screen: NSScreen) async -> CGImage? {
        // Check quietly first: a denied SCShareableContent call pops the
        // permission prompt again, on every single switch.
        guard CGPreflightScreenCaptureAccess() else {
            if verbose { log("no Screen Recording permission, switching without fade") }
            return nil
        }
        let id = screen.displayID
        if displays[id] == nil {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                displays = Dictionary(uniqueKeysWithValues: content.displays.map { ($0.displayID, $0) })
            } catch {
                log("cannot list displays (Screen Recording permission?): \(error.localizedDescription)")
                return nil
            }
        }
        guard let display = displays[id] else { return nil }
        let config = SCStreamConfiguration()
        config.width = Int(screen.frame.width * screen.backingScaleFactor)
        config.height = Int(screen.frame.height * screen.backingScaleFactor)
        config.showsCursor = false
        config.captureResolution = .best
        do {
            return try await SCScreenshotManager.captureImage(
                contentFilter: SCContentFilter(display: display, excludingWindows: []),
                configuration: config)
        } catch {
            log("capture failed: \(error.localizedDescription)")
            displays = [:]
            return nil
        }
    }

    func shell(_ command: String) async -> Int32 {
        await withCheckedContinuation { cont in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = ["-c", command]
            p.terminationHandler = { cont.resume(returning: $0.terminationStatus) }
            do { try p.run() } catch { cont.resume(returning: -1) }
        }
    }

    func shellOutput(_ command: String) async -> String {
        await withCheckedContinuation { cont in
            let p = Process()
            let pipe = Pipe()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = ["-c", command]
            p.standardOutput = pipe
            p.terminationHandler = { _ in
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                cont.resume(returning: String(decoding: data, as: UTF8.self))
            }
            do { try p.run() } catch { cont.resume(returning: "") }
        }
    }
}

@MainActor var transitioner: Transitioner!

func runDaemon() -> Never {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)

    if !CGPreflightScreenCaptureAccess() {
        log("no Screen Recording permission yet, requesting (commands run without fade until granted)")
        CGRequestScreenCaptureAccess()
    }

    MainActor.assumeIsolated { transitioner = Transitioner() }

    let callback: CFMessagePortCallBack = { _, _, data, _ in
        if let data, let command = String(data: data as Data, encoding: .utf8) {
            MainActor.assumeIsolated { transitioner.enqueue(command) }
        }
        return nil
    }
    guard let port = CFMessagePortCreateLocal(nil, portName, callback, nil, nil) else {
        log("another aerotransition daemon is running")
        exit(1)
    }
    CFRunLoopAddSource(CFRunLoopGetMain(), CFMessagePortCreateRunLoopSource(nil, port, 0), .commonModes)

    log("aerotransition daemon ready (fade \(option("--fade", 0.15))s, settle \(option("--settle", 0.04))s)")
    app.run()
    exit(0)
}

// MARK: - Main

let args = Array(CommandLine.arguments.dropFirst())
if args.first == "--daemon" {
    runDaemon()
} else if !args.isEmpty {
    runClient(args.joined(separator: " "))
} else {
    FileHandle.standardError.write("usage: aerotransition --daemon | aerotransition <shell command>\n".data(using: .utf8)!)
    exit(2)
}
