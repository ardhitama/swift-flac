import AppKit
import SwiftFLAC
import SwiftUI

@MainActor
private final class SwiftFLACAppDelegate: NSObject, NSApplicationDelegate {
    var store: EncoderStore?
    private var captureWindow: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        ArdvisTheme.applyToApplication()
        let args = CommandLine.arguments
        if let idx = args.firstIndex(of: "--screenshot"), idx + 1 < args.count {
            // Headless-safe offscreen Retina window capture for automated visual verification.
            NSApplication.shared.setActivationPolicy(.accessory)
            let targetPath = args[idx + 1]
            let shouldQuit = args.contains("--quit-after-screenshot")
            Task { @MainActor in
                await self.captureDemoScreenshot(to: targetPath, quitAfter: shouldQuit)
            }
            return
        }
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    @MainActor
    private func captureDemoScreenshot(to targetPath: String, quitAfter: Bool) async {
        let store = self.store ?? EncoderStore()
        // Use real SwiftFLAC encoding (default .ultra profile!) on a 24-bit WAV + FLAC -> FLAC files.
        store.generateAndQueueHarmonicWave(autoEncode: false)
        store.generateAndQueueSampleFlacToFlac(autoEncode: false)
        if let extraPath = ProcessInfo.processInfo.environment["SWIFT_FLAC_DEMO_EXTRA"],
           FileManager.default.fileExists(atPath: extraPath)
        {
            store.addFiles([URL(fileURLWithPath: extraPath)], autoEncode: false)
        }
        store.encodeAll()
        while store.isEncodingBatch {
            try? await Task.sleep(for: .milliseconds(80))
        }
        store.selectedItemID = store.items.first?.id

        let rootView = ContentView(store: store)
            .ardvisTheme()
            .environment(\.colorScheme, .dark)
            .frame(width: 1320, height: 780)

        let hosting = NSHostingView(rootView: rootView)
        hosting.appearance = NSAppearance(named: .darkAqua)
        hosting.frame = NSRect(x: 0, y: 0, width: 1320, height: 780)

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1320, height: 780),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.appearance = NSAppearance(named: .darkAqua)
        win.title = "SwiftFLAC"
        win.titlebarAppearsTransparent = false
        win.backgroundColor = .windowBackgroundColor
        win.contentView = hosting
        win.center()
        win.orderFront(nil)
        self.captureWindow = win

        // Let SwiftUI layout + inspector + Canvas settle cleanly.
        try? await Task.sleep(for: .milliseconds(600))

        let targetURL = URL(fileURLWithPath: targetPath)
        try? FileManager.default.createDirectory(
            at: targetURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        if let frameView = win.contentView?.superview ?? win.contentView {
            frameView.layoutSubtreeIfNeeded()
            let bounds = frameView.bounds
            // Render at crisp 2x Retina scale.
            let pxW = Int(bounds.width * 2)
            let pxH = Int(bounds.height * 2)
            if let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: pxW,
                pixelsHigh: pxH,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0
            ) {
                rep.size = bounds.size
                NSGraphicsContext.saveGraphicsState()
                if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
                    NSGraphicsContext.current = ctx
                    frameView.displayIgnoringOpacity(bounds, in: ctx)
                }
                NSGraphicsContext.restoreGraphicsState()
                if let png = rep.representation(using: .png, properties: [:]) {
                    try? png.write(to: targetURL, options: .atomic)
                }
            }
        }

        if quitAfter {
            NSApplication.shared.terminate(nil)
        }
    }
}

@main
struct SwiftFLACStudioApp: App {
    @NSApplicationDelegateAdaptor(SwiftFLACAppDelegate.self) private var appDelegate
    @State private var store = EncoderStore()

    init() {
        ArdvisTheme.applyToApplication()
    }

    var body: some Scene {
        WindowGroup("SwiftFLAC") {
            ContentView(store: store)
                .ardvisTheme()
                .onAppear {
                    appDelegate.store = store
                }
                .task {
                    let args = CommandLine.arguments
                    if args.contains("--demo") && !args.contains("--screenshot") {
                        store.generateAndQueueHarmonicWave(autoEncode: true)
                        store.generateAndQueueSampleFlacToFlac(autoEncode: true)
                    }
                }
        }
        .defaultSize(width: 1320, height: 780)
        .commands {
            CommandGroup(after: .newItem) {
                Button("Add Harmonic Proof Wave") {
                    store.generateAndQueueHarmonicWave(autoEncode: true)
                }
                .keyboardShortcut("g", modifiers: [.command, .shift])

                Button("Add Sample FLAC → FLAC") {
                    store.generateAndQueueSampleFlacToFlac(autoEncode: true)
                }

                Divider()

                Button("Encode All") {
                    store.encodeAll()
                }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(store.items.isEmpty || store.isEncodingBatch)

                Button("Clear Completed") {
                    store.clearCompleted()
                }
                .keyboardShortcut(.delete, modifiers: .command)
                .disabled(store.totalCompletedCount == 0)
            }
        }
    }
}
