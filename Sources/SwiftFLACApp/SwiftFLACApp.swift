import AppKit
import os
import SwiftFLAC
import SwiftUI

@MainActor
private final class SwiftFLACAppDelegate: NSObject, NSApplicationDelegate {
    let store = EncoderStore()
    let workspace = UIWorkspaceState()
    let chartState = ChartSelectionState()
    private var captureWindow: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        ArdvisTheme.applyToApplication()
        let args = CommandLine.arguments
        if let idx = args.firstIndex(of: "--screenshot"), idx + 1 < args.count {
            NSApplication.shared.setActivationPolicy(.accessory)
            let targetPath = args[idx + 1]
            let shouldQuit = args.contains("--quit-after-screenshot")
            Task { @MainActor in
                await self.captureDemoScreenshot(to: targetPath, quitAfter: shouldQuit)
            }
            return
        }
        if args.contains("--profile-workload") {
            NSApplication.shared.setActivationPolicy(.regular)
            NSApplication.shared.activate(ignoringOtherApps: true)
            Task { @MainActor in
                await self.runProfileWorkload(args: args)
            }
            return
        }
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    /// Reproducible release-build UI profiling workload for `xcrun xctrace`
    /// (identical 26-file batch, Ultra encoding, 200 interaction ticks, tab switches, and inspector toggles).
    @MainActor
    private func runProfileWorkload(args: [String]) async {
        let signposter = OSSignposter(subsystem: "com.ardhitama.swift-flac", category: "ProfileWorkload")
        let store = self.store
        let workspace = self.workspace
        let chartState = self.chartState

        try? await Task.sleep(for: .milliseconds(250))
        let win: NSWindow
        if let existing = NSApplication.shared.windows.first {
            win = existing
        } else {
            let rootView = ContentView(store: store, workspace: workspace, chartState: chartState)
                .ardvisTheme()
                .environment(\.colorScheme, .dark)
                .frame(width: 1320, height: 780)
            let hosting = NSHostingView(rootView: rootView)
            hosting.appearance = NSAppearance(named: .darkAqua)
            hosting.frame = NSRect(x: 0, y: 0, width: 1320, height: 780)
            win = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 1320, height: 780),
                styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            win.appearance = NSAppearance(named: .darkAqua)
            win.title = "SwiftFLAC"
            win.backgroundColor = .windowBackgroundColor
            win.contentView = hosting
            self.captureWindow = win
        }
        win.setContentSize(NSSize(width: 1320, height: 780))
        win.center()
        win.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
        try? await Task.sleep(for: .milliseconds(250))

        let outDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SwiftFLACProfileOut-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: outDir) }
        store.outputMode = .customFolder
        store.customOutputDirectory = outDir

        // Phase 1: Batch Audio Loading (background discovery + async WAV/FLAC sample synthesis).
        let loadStart = ContinuousClock.now
        let loadState = signposter.beginInterval("LoadAudio")
        if let idx = args.firstIndex(of: "--profile-inputs"), idx + 1 < args.count {
            let inputsURL = URL(fileURLWithPath: args[idx + 1])
            await store.addFilesAsync([inputsURL], autoEncode: false)
        }
        await store.generateAndQueueHarmonicWaveAsync(autoEncode: false)
        await store.generateAndQueueSampleFlacToFlacAsync(autoEncode: false)
        store.sortItemsBySizeAscending()
        signposter.endInterval("LoadAudio", loadState)
        let loadDurationMs = durationMillis(ContinuousClock.now - loadStart)

        // Phase 2: Background Ultra Batch Encoding + Continuous Interactive UI Work (200 ticks @ ~45 ms).
        let interactState = signposter.beginInterval("EncodeAndInteract")
        store.encodeAll()

        let tabs = ProofChartTab.allCases
        let totalTicks = 200
        let targetIntervalMs = 45.0
        var maxTickGapMs = 0.0
        var stallsOver20Ms = 0
        var stallsOver50Ms = 0
        var lastTick = ContinuousClock.now

        for tick in 0..<totalTicks {
            let now = ContinuousClock.now
            let gapMs = durationMillis(now - lastTick)
            if tick > 0 {
                let overshoot = gapMs - targetIntervalMs
                if gapMs > maxTickGapMs { maxTickGapMs = gapMs }
                if overshoot > 20.0 { stallsOver20Ms += 1 }
                if overshoot > 50.0 { stallsOver50Ms += 1 }
            }
            lastTick = now

            // Cycle selection cleanly (no global withAnimation wrapping DetailView text!)
            let completed = store.items.filter { $0.state.isCompleted }
            if !completed.isEmpty && (tick % 4 != 3) {
                store.select(completed[tick % completed.count].id)
            } else if !store.items.isEmpty {
                store.select(store.items[tick % store.items.count].id)
            }

            // Cycle proof visualization tab every tick (Waveform -> Spectrum -> Frames).
            chartState.tab = tabs[tick % tabs.count]

            // Toggle inspector every 25 ticks.
            if tick > 0 && tick % 25 == 0 {
                withAnimation(ArdvisMotion.panel(reduceMotion: false)) {
                    workspace.showInspector.toggle()
                }
            }

            try? await Task.sleep(for: .milliseconds(45))
        }
        signposter.endInterval("EncodeAndInteract", interactState)

        let completedCount = store.totalCompletedCount
        let totalItems = store.items.count
        store.cancelEncoding()
        try? await Task.sleep(for: .milliseconds(150))

        print(String(
            format: "PROFILE_WORKLOAD_DONE items=%d completed=%d loadMs=%.2f maxTickGapMs=%.2f stallsOver20ms=%d stallsOver50ms=%d",
            totalItems, completedCount, loadDurationMs, maxTickGapMs, stallsOver20Ms, stallsOver50Ms
        ))
        fflush(stdout)
        NSApplication.shared.terminate(nil)
    }

    private func durationMillis(_ d: Duration) -> Double {
        let c = d.components
        return Double(c.seconds) * 1000.0 + Double(c.attoseconds) / 1e15
    }

    @MainActor
    private func captureDemoScreenshot(to targetPath: String, quitAfter: Bool) async {
        let store = self.store
        let workspace = self.workspace
        let chartState = self.chartState

        await store.generateAndQueueHarmonicWaveAsync(autoEncode: false)
        await store.generateAndQueueSampleFlacToFlacAsync(autoEncode: false)
        if let extraPath = ProcessInfo.processInfo.environment["SWIFT_FLAC_DEMO_EXTRA"],
           FileManager.default.fileExists(atPath: extraPath)
        {
            await store.addFilesAsync([URL(fileURLWithPath: extraPath)], autoEncode: false)
        }
        store.encodeAll()
        while store.isEncodingBatch {
            try? await Task.sleep(for: .milliseconds(80))
        }
        store.select(store.items.first?.id)

        let rootView = ContentView(store: store, workspace: workspace, chartState: chartState)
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

        try? await Task.sleep(for: .milliseconds(600))

        let targetURL = URL(fileURLWithPath: targetPath)
        try? FileManager.default.createDirectory(
            at: targetURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        if let frameView = win.contentView?.superview ?? win.contentView {
            frameView.layoutSubtreeIfNeeded()
            let bounds = frameView.bounds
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

    init() {
        ArdvisTheme.applyToApplication()
    }

    var body: some Scene {
        WindowGroup("SwiftFLAC") {
            ContentView(store: appDelegate.store, workspace: appDelegate.workspace, chartState: appDelegate.chartState)
                .ardvisTheme()
                .task {
                    let args = CommandLine.arguments
                    if args.contains("--demo") && !args.contains("--screenshot") && !args.contains("--profile-workload") {
                        appDelegate.store.generateAndQueueHarmonicWave(autoEncode: true)
                        appDelegate.store.generateAndQueueSampleFlacToFlac(autoEncode: true)
                    }
                }
        }
        .defaultSize(width: 1320, height: 780)
        .commands {
            CommandGroup(after: .newItem) {
                Button("Add Harmonic Proof Wave") {
                    appDelegate.store.generateAndQueueHarmonicWave(autoEncode: true)
                }
                .keyboardShortcut("g", modifiers: [.command, .shift])

                Button("Add Sample FLAC → FLAC") {
                    appDelegate.store.generateAndQueueSampleFlacToFlac(autoEncode: true)
                }

                Divider()

                Button("Convert All") {
                    appDelegate.store.encodeAll()
                }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(!appDelegate.store.hasItems || appDelegate.store.isEncodingBatch)

                Button("Clear Completed") {
                    appDelegate.store.clearCompleted()
                }
                .keyboardShortcut(.delete, modifiers: .command)
                .disabled(appDelegate.store.totalCompletedCount == 0)
            }
        }
    }
}
