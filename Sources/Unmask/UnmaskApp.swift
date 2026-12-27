import SwiftUI
import AppKit
import ImageIO

/// Handles Finder "Open With…" / Dock drops, confirms quitting mid-export, and flushes pending recipes on quit.
final class UnmaskAppDelegate: NSObject, NSApplicationDelegate {
    func application(_ application: NSApplication, open urls: [URL]) {
        FilmRollViewModel.shared.importURLs(urls)
        NSApplication.shared.activate(ignoringOtherApps: true)
        NSApplication.shared.windows.first?.makeKeyAndOrderFront(nil)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let vm = FilmRollViewModel.shared
        guard vm.isExporting else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "Export in Progress"
        alert.informativeText = "Unmask is currently exporting your converted images. Quitting now will cancel the remaining files."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Keep Exporting")
        alert.addButton(withTitle: "Quit Anyway")
        if alert.runModal() == .alertSecondButtonReturn {
            vm.cancelExport()
            return .terminateNow
        }
        return .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) {
        FilmRollViewModel.shared.flushSidecars(synchronously: true)
    }
}

@main
public struct UnmaskApp: App {
    @NSApplicationDelegateAdaptor(UnmaskAppDelegate.self) private var appDelegate
    @StateObject private var viewModel = FilmRollViewModel.shared

    public init() {
        if CommandLine.arguments.contains("--self-test") {
            Self.runSelfTest()
        }
        NSApplication.shared.setActivationPolicy(.regular)
        if let iconURL = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
           let iconImage = NSImage(contentsOf: iconURL) {
            NSApplication.shared.applicationIconImage = iconImage
        }
    }

    private static func runSelfTest() -> Never {
        let w = 64
        let h = 48
        var pixels = Array<Float>(repeating: 0.5, count: w * h * 4)
        for i in 0..<(w * h) {
            pixels[i * 4 + 0] = 0.85
            pixels[i * 4 + 1] = 0.45
            pixels[i * 4 + 2] = 0.25
            pixels[i * 4 + 3] = 1.0
        }
        let stats = RollAnalyzer.analyzeFrame(width: w, height: h, pixelsSRGBA: pixels, customBase: nil)
        let testItem = FilmItem(
            sourceURL: nil,
            title: "SelfTest",
            isSyntheticSample: true,
            fileFormatBadge: "TEST",
            dimensionsDescription: "64×48",
            fullWidth: w,
            fullHeight: h,
            fullPixelsRGBA: pixels,
            analysisWidth: w,
            analysisHeight: h,
            analysisPixelsRGBA: pixels,
            frameStats: stats,
            recipe: FilmEditRecipe()
        )

        // Background-thread render of a snapshot (the path the app uses for every preview)
        let snapshot = testItem.renderSnapshot()
        final class ResultBox: @unchecked Sendable { var image: NSImage? }
        let box = ResultBox()
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            box.image = MetalFilmProcessor.shared.renderPreviewAndHistogram(for: snapshot, activeStats: stats).image
            done.signal()
        }
        done.wait()
        guard let img = box.image, img.size.width > 0 else {
            print("SELF-TEST FAILED: Metal preview render returned nil")
            exit(1)
        }
        guard testItem.hasFullPixels, !testItem.canReleaseFullPixels else {
            print("SELF-TEST FAILED: synthetic frame must keep its preview buffer")
            exit(1)
        }
        let mapped = FilmRollViewModel.sourceCoordinates(u: 0.25, v: 0.10, recipe: {
            var r = FilmEditRecipe(); r.rotationQuarterTurns = 1; return r
        }())
        guard abs(mapped.u - 0.10) < 1e-9, abs(mapped.v - 0.75) < 1e-9 else {
            print("SELF-TEST FAILED: eyedropper coordinate mapping (rot 90)")
            exit(1)
        }
        let mappedFlipped = FilmRollViewModel.sourceCoordinates(u: 0.25, v: 0.10, recipe: {
            var r = FilmEditRecipe(); r.rotationQuarterTurns = 1; r.flipHorizontal = true; return r
        }())
        guard abs(mappedFlipped.u - 0.10) < 1e-9, abs(mappedFlipped.v - 0.25) < 1e-9 else {
            print("SELF-TEST FAILED: eyedropper coordinate mapping (rot 90 + flip)")
            exit(1)
        }

        let roll = RollAnalyzer.analyzeRoll(stats: [stats, stats])
        let applied = RollAnalyzer.applyRoll(roll, to: stats)
        guard roll.frameCount == 2, applied.rollBalanced else {
            print("SELF-TEST FAILED: RollAnalyzer roll analysis check failed")
            exit(1)
        }

        let testExportURL = URL(fileURLWithPath: "/tmp/unmask_selftest_output.tiff")
        let testJPEGURL = URL(fileURLWithPath: "/tmp/unmask_selftest_output.jpg")
        do {
            try MetalFilmProcessor.shared.exportProcessedImage(
                item: testItem,
                activeStats: testItem.frameStats,
                destinationURL: testExportURL,
                as16BitTIFF: true
            )
            let extraProps: [CFString: Any] = [
                kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFImageDescription: "Unmask SelfTest"]
            ]
            try MetalFilmProcessor.shared.exportProcessedImage(
                item: testItem,
                activeStats: applied,
                destinationURL: testJPEGURL,
                as16BitTIFF: false,
                jpegQuality: 0.95,
                scaleFactor: 1.0,
                extraProperties: extraProps
            )
            print("SELF-TEST PASSED: Rendered \(Int(img.size.width))x\(Int(img.size.height)) via Metal GPU (background thread), verified Roll Analysis & exported 16-bit TIFF + JPEG.")
            exit(0)
        } catch {
            print("SELF-TEST FAILED: \(error)")
            exit(1)
        }
    }

    public var body: some Scene {
        Window("Unmask — Film Negative Converter", id: "main") {
            MainWorkspaceView(viewModel: viewModel)
                .frame(minWidth: 1080, minHeight: 720)
                .onAppear {
                    viewModel.installKeyMonitorIfNeeded()
                    NSApplication.shared.activate(ignoringOtherApps: true)
                }
        }
        .windowStyle(.titleBar)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Import Negative Scans…") {
                    viewModel.openImportPanel()
                }
                .keyboardShortcut("o", modifiers: [.command])

                Menu("Open Recent") {
                    if viewModel.recentRolls.isEmpty {
                        Text("No Recent Rolls")
                    } else {
                        ForEach(viewModel.recentRolls) { entry in
                            Button(action: { viewModel.openRecent(entry) }) {
                                Label(entry.displayName, systemImage: entry.isDirectory ? "folder" : "doc")
                            }
                        }
                        Divider()
                        Button("Clear Menu") {
                            viewModel.clearRecents()
                        }
                    }
                }

                Divider()

                Button("Export Current Frame…") {
                    viewModel.exportSelectedFrame()
                }
                .keyboardShortcut("e", modifiers: [.command])
                .disabled(viewModel.items.isEmpty || viewModel.isExporting)

                Button(viewModel.multiSelectionCount > 1
                       ? "Export \(viewModel.multiSelectionCount) Selected Frames…"
                       : "Export All Frames…") {
                    viewModel.batchExportRoll()
                }
                .keyboardShortcut("e", modifiers: [.command, .shift])
                .disabled(viewModel.items.isEmpty || viewModel.isExporting)

                if !viewModel.lastExportedURLs.isEmpty {
                    Button("Show Last Export in Finder") {
                        viewModel.revealLastExport()
                    }
                }

                Divider()

                Button("Remove Selected Frames from Roll") {
                    viewModel.removeSelectedFramesFromShortcut()
                }
                .keyboardShortcut(.delete, modifiers: [.command])
                .disabled(viewModel.items.isEmpty)

                Button("Clear Roll") {
                    viewModel.clearAllItems()
                }
                .disabled(viewModel.items.isEmpty)
            }

            CommandGroup(replacing: .undoRedo) {
                Button("Undo") { viewModel.undo() }
                    .keyboardShortcut("z", modifiers: [.command])
                Button("Redo") { viewModel.redo() }
                    .keyboardShortcut("z", modifiers: [.command, .shift])
            }

            CommandGroup(after: .pasteboard) {
                Divider()
                Button("Select All Frames") { viewModel.selectAll() }
                    .keyboardShortcut("a", modifiers: [.command, .option])
                    .disabled(viewModel.items.isEmpty)
                Button("Copy Settings") { viewModel.copySettings() }
                    .keyboardShortcut("c", modifiers: [.command, .shift])
                    .disabled(viewModel.selectedItem == nil)
                Button(viewModel.multiSelectionCount > 1
                       ? "Paste Settings to \(viewModel.multiSelectionCount) Frames"
                       : "Paste Settings") { viewModel.pasteSettings() }
                    .keyboardShortcut("v", modifiers: [.command, .shift])
                    .disabled(viewModel.copiedRecipe == nil || viewModel.selectedItem == nil)
            }

            CommandMenu("Film Lab") {
                Button("Toggle Negative Conversion") {
                    viewModel.updateSelectedRecipe { $0.isConverted.toggle() }
                }
                .keyboardShortcut("i", modifiers: [.command])
                .disabled(viewModel.items.isEmpty)

                Button("Toggle Roll Analysis") {
                    viewModel.toggleRollAnalysis()
                }
                .keyboardShortcut("r", modifiers: [.command, .option])
                .disabled(viewModel.items.count < 2 && !viewModel.useRollAnalysis)

                Button("Toggle Before / After Negative Preview") {
                    viewModel.toggleBeforeAfter()
                }
                .keyboardShortcut("\\", modifiers: [.command])
                .disabled(viewModel.items.isEmpty)

                Button("Reset Adjustments") {
                    viewModel.updateSelectedRecipe { $0.resetAdjustments() }
                }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(viewModel.items.isEmpty)

                Divider()

                Button("Rotate Left") { viewModel.rotateSelected(clockwise: false) }
                    .keyboardShortcut("[", modifiers: [.command])
                    .disabled(viewModel.items.isEmpty)
                Button("Rotate Right") { viewModel.rotateSelected(clockwise: true) }
                    .keyboardShortcut("]", modifiers: [.command])
                    .disabled(viewModel.items.isEmpty)
                Button("Flip Horizontal") { viewModel.updateSelectedRecipe { $0.flipHorizontal.toggle() } }
                    .disabled(viewModel.items.isEmpty)

                Divider()

                Button("Previous Frame") { viewModel.navigateFromMenu(offset: -1) }
                    .keyboardShortcut(.leftArrow, modifiers: [.command])
                    .disabled(viewModel.items.count < 2)
                Button("Next Frame") { viewModel.navigateFromMenu(offset: 1) }
                    .keyboardShortcut(.rightArrow, modifiers: [.command])
                    .disabled(viewModel.items.count < 2)

                Divider()

                Button("Zoom In") { viewModel.zoomIn() }
                    .keyboardShortcut("=", modifiers: [.command])
                    .disabled(viewModel.items.isEmpty)
                Button("Zoom Out") { viewModel.zoomOut() }
                    .keyboardShortcut("-", modifiers: [.command])
                    .disabled(viewModel.items.isEmpty)
                Button("Zoom to Fit") { viewModel.resetZoom() }
                    .keyboardShortcut("0", modifiers: [.command])
                    .disabled(viewModel.items.isEmpty)

                Divider()

                Button("Pick Film Base (Eyedropper)") {
                    viewModel.isPickingFilmBase.toggle()
                }
                .keyboardShortcut("b", modifiers: [.command, .shift])
                .disabled(viewModel.items.isEmpty)

                Button("Match Reference Positive Photo…") {
                    viewModel.matchReferencePositive()
                }
                .keyboardShortcut("m", modifiers: [.command])
                .disabled(viewModel.items.isEmpty)

                Button(viewModel.multiSelectionCount > 1
                       ? "Sync Settings to \(viewModel.multiSelectionCount) Selected Frames"
                       : "Sync Settings Across All Frames") {
                    viewModel.syncCurrentSettingsToEntireRoll()
                }
                .keyboardShortcut("s", modifiers: [.command, .shift])
                .disabled(viewModel.items.count < 2)
            }

            CommandGroup(after: .help) {
                Divider()
                Button("Support Unmask (Buy Me a Coffee)…") {
                    if let url = URL(string: "https://buymeacoffee.com/paymon") {
                        NSWorkspace.shared.open(url)
                    }
                }
            }
        }
    }
}
