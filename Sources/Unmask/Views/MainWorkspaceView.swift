import SwiftUI
import AppKit
import UniformTypeIdentifiers

// NOTE: no @State anywhere: all UI state lives on FilmRollViewModel (the SwiftUI macro plugin is unavailable in this build setup).

public struct MainWorkspaceView: View {
    @ObservedObject public var viewModel: FilmRollViewModel

    public init(viewModel: FilmRollViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        VStack(spacing: 0) {
            topToolbar
            if viewModel.isCropping {
                Divider().background(Color.black)
                cropToolbar
            }
            Divider().background(Color.black)

            HStack(spacing: 0) {
                centerViewportAndFilmstrip
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                Divider().background(Color.black)

                rightInspector
                    .frame(width: 332)
            }

            Divider().background(Color.black)
            bottomStatusBar
        }
        .background(DarkroomTheme.chromeBg)
        .preferredColorScheme(.dark)
        .onDrop(of: [.fileURL], isTargeted: $viewModel.isDropTargeted) { providers in
            viewModel.handleDroppedProviders(providers)
        }
    }

    private var hasItems: Bool { !viewModel.items.isEmpty }

    private var isViewingNegative: Bool {
        hasItems && (viewModel.holdingBeforePreview || viewModel.selectedItem?.recipe.isConverted == false)
    }

    // MARK: - Top Toolbar
    private var topToolbar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 7) {
                Image(systemName: "film.stack.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(DarkroomTheme.amber)
                Text("Unmask")
                    .font(.system(size: 14, weight: .bold))
                    .tracking(0.3)
            }

            Divider().frame(height: 18)

            Button(action: { viewModel.openImportPanel() }) {
                HStack(spacing: 5) {
                    Image(systemName: "plus")
                    Text("Add Scans")
                }
            }
            .buttonStyle(DarkroomButtonStyle(role: .amberProminent))
            .help("Add RAW/TIFF/JPEG/WebP negatives or a whole folder (⌘O), or drag them onto the window")

            HStack(spacing: 3) {
                Button(action: { viewModel.undo(allowTextFieldUndo: false) }) {
                    Image(systemName: "arrow.uturn.backward")
                }
                .buttonStyle(DarkroomButtonStyle(role: .neutral, iconOnly: true))
                .disabled(!viewModel.canUndo)
                .help("Undo (⌘Z)")

                Button(action: { viewModel.redo(allowTextFieldUndo: false) }) {
                    Image(systemName: "arrow.uturn.forward")
                }
                .buttonStyle(DarkroomButtonStyle(role: .neutral, iconOnly: true))
                .disabled(!viewModel.canRedo)
                .help("Redo (⇧⌘Z)")
            }

            Button(action: { viewModel.syncCurrentSettingsToEntireRoll() }) {
                Label(
                    viewModel.multiSelectionCount > 1 ? "Sync (\(viewModel.multiSelectionCount))" : "Sync Roll",
                    systemImage: "arrow.triangle.2.circlepath"
                )
            }
            .buttonStyle(DarkroomButtonStyle(role: .neutral))
            .disabled(viewModel.items.count < 2)
            .help("Copy this frame's conversion & edits (and a picked film base) to the selected frames, or the whole roll (⇧⌘S). ⌘/⇧-click frames to select.")

            Spacer(minLength: 4)

            HStack(spacing: 6) {
                Button(action: { viewModel.togglePickFilmBase() }) {
                    Label(
                        viewModel.isPickingFilmBase ? "Click Rebate…" : "Pick Base",
                        systemImage: "eyedropper.halffull"
                    )
                }
                .buttonStyle(DarkroomButtonStyle(role: viewModel.isPickingFilmBase ? .amberActive : .neutral))
                .disabled(!hasItems)
                .help("Click the blank orange film border if colours look off (⇧⌘B · Esc cancels)")

                if viewModel.selectedItem?.recipe.hasCustomFilmBase == true {
                    Button("Auto") {
                        viewModel.resetFilmBaseToAuto()
                    }
                    .buttonStyle(DarkroomButtonStyle(role: .neutral, compact: true))
                    .help("Reset Film Base to automatic estimate")
                }

                HStack(spacing: 3) {
                    let straightenDeg = viewModel.selectedItem?.recipe.straightenDegrees ?? 0.0
                    let hasStraighten = abs(straightenDeg) > 0.05
                    let cropHighlighted = viewModel.isCropping || viewModel.selectedItem?.recipe.crop != nil || hasStraighten
                    Button(action: { viewModel.toggleCropMode() }) {
                        if !viewModel.isCropping && hasStraighten {
                            HStack(spacing: 4) {
                                Image(systemName: "crop")
                                Text(String(format: "%+.1f°", straightenDeg))
                                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                    .monospacedDigit()
                            }
                        } else {
                            Image(systemName: "crop")
                        }
                    }
                    .buttonStyle(DarkroomButtonStyle(
                        role: cropHighlighted ? .amberActive : .neutral,
                        iconOnly: !(!viewModel.isCropping && hasStraighten)
                    ))
                    .help("Crop & straighten frame (C)")

                    Button(action: { viewModel.flipSelectedHorizontal() }) {
                        Image(systemName: "arrow.left.and.right.righttriangle.left.righttriangle.right")
                    }
                    .buttonStyle(DarkroomButtonStyle(role: .neutral, iconOnly: true))
                    .help("Flip horizontal (H)")

                    Button(action: {
                        let clockwise = NSEvent.modifierFlags.contains(.option)
                            || (NSApp?.currentEvent?.modifierFlags.contains(.option) == true)
                        viewModel.rotateSelected(clockwise: clockwise)
                    }) {
                        Image(systemName: "rotate.left")
                    }
                    .buttonStyle(DarkroomButtonStyle(role: .neutral, iconOnly: true))
                    .help("Rotate 90° left (⌥-click for right · ⌘[ / ⌘])")
                }
                .disabled(!hasItems)

                Button(action: { viewModel.toggleBeforeAfter() }) {
                    Label(
                        viewModel.holdingBeforePreview ? "Viewing Negative" : "Before / After",
                        systemImage: viewModel.holdingBeforePreview ? "eye.slash.fill" : "eye.fill"
                    )
                }
                .buttonStyle(DarkroomButtonStyle(role: viewModel.holdingBeforePreview ? .amberActive : .neutral))
                .disabled(!hasItems)
                .help("Compare original negative scan vs converted positive (Shortcut: \\)")
            }

            Divider().frame(height: 18)

            HStack(spacing: 6) {
                Button(action: { viewModel.exportSelectedFrame() }) {
                    Label("Export", systemImage: "square.and.arrow.up")
                }
                .buttonStyle(DarkroomButtonStyle(role: .tealSubtle))
                .disabled(!hasItems || viewModel.isExporting)
                .help("Export the current frame as \(viewModel.exportFormat.pickerLabel) (⌘E)")

                Button(action: { viewModel.batchExportRoll() }) {
                    Label(
                        viewModel.multiSelectionCount > 1
                            ? "Export \(viewModel.multiSelectionCount) Selected"
                            : "Export All (\(viewModel.items.count))",
                        systemImage: "square.stack.3d.up.fill"
                    )
                }
                .buttonStyle(DarkroomButtonStyle(role: .tealProminent))
                .disabled(!hasItems || viewModel.isExporting)
                .help("Export every frame (or the selected frames) to a folder (⇧⌘E)")
            }
        }
        .lineLimit(1)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(DarkroomTheme.toolbarBg)
    }

    // MARK: - Interactive Crop Bar (visible only while cropping)
    private var cropToolbar: some View {
        HStack(spacing: 8) {
            Text("ASPECT")
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .tracking(0.6)
                .foregroundColor(.secondary)

            HStack(spacing: 3) {
                ForEach(CropAspect.allCases) { aspect in
                    let active = (viewModel.cropAspect == aspect)
                    Button(aspect.label) {
                        viewModel.setCropAspect(aspect)
                    }
                    .buttonStyle(DarkroomButtonStyle(role: active ? .amberActive : .neutral, compact: true))
                    .help(aspect == .free ? "Freeform crop" : "Lock \(aspect.label) aspect ratio (matches frame orientation)")
                }
            }

            Divider().frame(height: 16)

            HStack(spacing: 6) {
                Text("STRAIGHTEN")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .tracking(0.6)
                    .foregroundColor(.secondary)

                Slider(
                    value: Binding(
                        get: { viewModel.draftStraighten },
                        set: { viewModel.setDraftStraighten($0) }
                    ),
                    in: -10.0...10.0,
                    step: 0.1,
                    onEditingChanged: { editing in
                        viewModel.isAdjustingStraighten = editing
                    }
                )
                .controlSize(.small)
                .frame(width: 112)
                .help("Fine tilt straightening (-10.0° to +10.0°)")

                let tilted = abs(viewModel.draftStraighten) > 0.05
                Button(action: { viewModel.resetDraftStraighten() }) {
                    Text(tilted ? String(format: "%+.1f°", viewModel.draftStraighten) : "0.0°")
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                        .frame(minWidth: 42)
                }
                .buttonStyle(DarkroomButtonStyle(role: tilted ? .amberActive : .neutral, compact: true))
                .help("Reset tilt to 0.0°")
            }

            Spacer(minLength: 8)

            if let item = viewModel.selectedItem {
                let dims = viewModel.draftCropPixelDimensions(for: item)
                Text("\(dims.width) × \(dims.height) px")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundColor(DarkroomTheme.amber)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(
                        RoundedRectangle(cornerRadius: DarkroomTheme.radiusBadge)
                            .fill(DarkroomTheme.cardBg)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: DarkroomTheme.radiusBadge)
                            .stroke(DarkroomTheme.amberBorder, lineWidth: 1)
                    )
            }

            Button("Apply") {
                viewModel.applyCrop()
            }
            .buttonStyle(DarkroomButtonStyle(role: .amberProminent, compact: true))
            .help("Apply crop (Enter)")

            if viewModel.items.count >= 2 {
                Button(viewModel.multiSelectionCount > 1
                       ? "Apply to \(viewModel.multiSelectionCount) Selected"
                       : "Apply to Roll") {
                    viewModel.applyCropToRoll()
                }
                .buttonStyle(DarkroomButtonStyle(role: .neutral, compact: true))
                .help(viewModel.multiSelectionCount > 1
                      ? "Use this crop and tilt on the selected frames"
                      : "Use this crop and tilt on every frame in the roll")
            }

            Button("Reset Crop") {
                viewModel.resetDraftCrop()
            }
            .buttonStyle(DarkroomButtonStyle(role: .neutral, compact: true))
            .help("Reset to the full frame")

            Button("Cancel") {
                viewModel.cancelCrop()
            }
            .buttonStyle(DarkroomButtonStyle(role: .neutral, compact: true))
            .help("Cancel crop (Esc)")
        }
        .lineLimit(1)
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(DarkroomTheme.panelBg)
    }

    // MARK: - Center Viewport & Bottom Filmstrip
    private var centerViewportAndFilmstrip: some View {
        VStack(spacing: 0) {
            ZStack {
                DarkroomTheme.viewportBg

                if !hasItems {
                    emptyState
                } else if let nsImage = viewModel.currentPreviewImage {
                    previewCanvas(nsImage)
                } else {
                    ProgressView()
                        .controlSize(.large)
                }

                viewportHUD

                if viewModel.isDropTargeted {
                    RoundedRectangle(cornerRadius: DarkroomTheme.radiusControl)
                        .stroke(DarkroomTheme.amber, lineWidth: 2)
                        .background(
                            RoundedRectangle(cornerRadius: DarkroomTheme.radiusControl)
                                .fill(DarkroomTheme.amber.opacity(0.10))
                        )
                        .padding(12)
                        .allowsHitTesting(false)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()

            if hasItems {
                Divider().background(Color.black)
                filmstrip
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 14) {
            if viewModel.isImporting {
                ProgressView()
                    .controlSize(.large)
                Text("Decoding your negatives…")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(.secondary)
            } else {
                Image(systemName: "film.stack")
                    .font(.system(size: 48, weight: .light))
                    .foregroundColor(DarkroomTheme.amber.opacity(0.9))
                Text("Drop a roll of film negatives here")
                    .font(.system(size: 17, weight: .semibold))
                Text("Camera RAW (NEF, CR3, ARW, DNG…), TIFF, JPEG, PNG or WebP. Files or whole folders.\nEvery frame is converted automatically.")
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                Button(action: { viewModel.openImportPanel() }) {
                    HStack(spacing: 5) {
                        Image(systemName: "plus")
                        Text("Add Scans…")
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                }
                .buttonStyle(DarkroomButtonStyle(role: .amberProminent))
                Text("← → move between frames · ⌘/⇧-click to multi-select · \\ before/after · ⌘Z undo")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(.secondary.opacity(0.8))
                    .padding(.top, 4)

                if !viewModel.recentRolls.isEmpty {
                    recentRollsPanel
                        .padding(.top, 10)
                }
            }
        }
        .padding(.horizontal, 40)
        .padding(.vertical, 24)
    }

    private var recentRollsPanel: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("RECENT ROLLS")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .tracking(0.6)
                    .foregroundColor(.secondary)
                Spacer()
                Button("Clear") {
                    viewModel.clearRecents()
                }
                .buttonStyle(.link)
                .font(.system(size: 10))
            }
            .padding(.horizontal, 4)

            VStack(spacing: 3) {
                ForEach(viewModel.recentRolls) { entry in
                    Button(action: { viewModel.openRecent(entry) }) {
                        HStack(spacing: 8) {
                            Image(systemName: entry.isDirectory ? "folder.fill" : "photo")
                                .font(.system(size: 11))
                                .foregroundColor(DarkroomTheme.amber.opacity(0.88))
                                .frame(width: 14)

                            Text(entry.displayName)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundColor(.primary.opacity(0.92))
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .layoutPriority(1)

                            Text(entry.parentHint)
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundColor(.secondary.opacity(0.75))
                                .lineLimit(1)
                                .truncationMode(.head)

                            Spacer(minLength: 4)

                            Image(systemName: "chevron.right")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundColor(.secondary.opacity(0.5))
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .background(
                        RoundedRectangle(cornerRadius: DarkroomTheme.radiusBadge)
                            .fill(Color.white.opacity(0.03))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: DarkroomTheme.radiusBadge)
                            .stroke(DarkroomTheme.borderSubtle, lineWidth: 1)
                    )
                    .help(entry.url.path)
                }
            }
        }
        .padding(10)
        .frame(maxWidth: 400)
        .background(
            RoundedRectangle(cornerRadius: DarkroomTheme.radiusControl)
                .fill(DarkroomTheme.cardBg)
        )
        .overlay(
            RoundedRectangle(cornerRadius: DarkroomTheme.radiusControl)
                .stroke(DarkroomTheme.borderHairline, lineWidth: 1)
        )
    }

    private func previewCanvas(_ nsImage: NSImage) -> some View {
        GeometryReader { geo in
            let fitted = calculateAspectFitRect(imageSize: nsImage.size, in: geo.size, padding: 24)
            let size = CGSize(width: fitted.width * viewModel.zoomScale, height: fitted.height * viewModel.zoomScale)

            if viewModel.zoomScale > 1.001 {
                ScrollView([.horizontal, .vertical], showsIndicators: true) {
                    previewImage(nsImage, size: size)
                        .padding(24)
                        .frame(minWidth: geo.size.width, minHeight: geo.size.height)
                }
            } else {
                previewImage(nsImage, size: size)
                    .position(x: geo.size.width / 2.0, y: geo.size.height / 2.0)
            }
        }
    }

    private func previewImage(_ nsImage: NSImage, size: CGSize) -> some View {
        let isPickingAny = (viewModel.isPickingFilmBase || viewModel.isPickingNeutral) && !viewModel.isCropping
        return Image(nsImage: nsImage)
            .resizable()
            .interpolation(.high)
            .frame(width: size.width, height: size.height)
            .shadow(color: .black.opacity(0.65), radius: 16, x: 0, y: 6)
            .overlay(
                Rectangle()
                    .stroke(isPickingAny ? DarkroomTheme.amber : Color.clear, lineWidth: 2)
            )
            .overlay {
                if viewModel.isCropping {
                    cropOverlayView(imageSize: size)
                }
            }
            .onTapGesture(coordinateSpace: .local) { location in
                guard !viewModel.isCropping else { return }
                let u = min(max(location.x / max(1.0, size.width), 0.0), 1.0)
                let v = min(max(location.y / max(1.0, size.height), 0.0), 1.0)
                if viewModel.isPickingFilmBase {
                    NSCursor.arrow.set()
                    viewModel.sampleFilmBaseAtNormalizedPoint(u: u, v: v)
                } else if viewModel.isPickingNeutral {
                    NSCursor.arrow.set()
                    viewModel.sampleNeutralWhiteBalanceAtNormalizedPoint(u: u, v: v)
                }
            }
            .onHover { hovering in
                viewModel.isHoveringPreview = hovering
                if hovering && (viewModel.isPickingFilmBase || viewModel.isPickingNeutral) && !viewModel.isCropping {
                    NSCursor.crosshair.set()
                } else {
                    NSCursor.arrow.set()
                }
            }
            .onChange(of: viewModel.isPickingFilmBase) { _, picking in
                if (picking || viewModel.isPickingNeutral) && viewModel.isHoveringPreview && !viewModel.isCropping {
                    NSCursor.crosshair.set()
                } else {
                    NSCursor.arrow.set()
                }
            }
            .onChange(of: viewModel.isPickingNeutral) { _, picking in
                if (picking || viewModel.isPickingFilmBase) && viewModel.isHoveringPreview && !viewModel.isCropping {
                    NSCursor.crosshair.set()
                } else {
                    NSCursor.arrow.set()
                }
            }
    }

    /// Interactive non-destructive crop overlay rendered directly over the image frame (zero @State).
    private func cropOverlayView(imageSize: CGSize) -> some View {
        let crop = viewModel.draftCrop
        let rect = CGRect(
            x: crop.x * imageSize.width,
            y: crop.y * imageSize.height,
            width: crop.w * imageSize.width,
            height: crop.h * imageSize.height
        )
        let dims = viewModel.selectedItem.map { viewModel.draftCropPixelDimensions(for: $0) }

        return ZStack(alignment: .topLeading) {
            // Darkened outer mask hiding white inverted film-holder surround
            Path { path in
                path.addRect(CGRect(origin: .zero, size: imageSize))
                path.addRect(rect)
            }
            .fill(Color.black.opacity(0.65), style: FillStyle(eoFill: true))
            .allowsHitTesting(false)

            // Interior move drag area
            Rectangle()
                .fill(Color.clear)
                .contentShape(Rectangle())
                .frame(width: max(1, rect.width), height: max(1, rect.height))
                .position(x: rect.midX, y: rect.midY)
                .gesture(
                    DragGesture(minimumDistance: 0, coordinateSpace: .named("cropSpace"))
                        .onChanged { value in
                            viewModel.updateCropDrag(handle: .move, translation: value.translation, imageSize: imageSize)
                        }
                        .onEnded { _ in
                            viewModel.endCropDrag()
                        }
                )

            // Crisp border + fine 8x8 levelling grid while straightening (rule-of-thirds otherwise)
            Path { path in
                path.addRect(rect)
                let divisions = viewModel.isAdjustingStraighten ? 8 : 3
                for i in 1..<divisions {
                    let frac = CGFloat(i) / CGFloat(divisions)
                    let vx = rect.minX + rect.width * frac
                    let hy = rect.minY + rect.height * frac
                    path.move(to: CGPoint(x: vx, y: rect.minY))
                    path.addLine(to: CGPoint(x: vx, y: rect.maxY))
                    path.move(to: CGPoint(x: rect.minX, y: hy))
                    path.addLine(to: CGPoint(x: rect.maxX, y: hy))
                }
            }
            .stroke(
                viewModel.isAdjustingStraighten ? DarkroomTheme.amber.opacity(0.42) : Color.white.opacity(0.45),
                lineWidth: viewModel.isAdjustingStraighten ? 0.65 : 0.75
            )
            .allowsHitTesting(false)

            Path { path in
                path.addRect(rect)
            }
            .stroke(Color.white.opacity(0.95), lineWidth: 1.5)
            .allowsHitTesting(false)

            // Live cropped pixel dimensions readout
            if let dims, rect.width >= 90 && rect.height >= 36 {
                Text("\(dims.width) × \(dims.height) px")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundColor(DarkroomTheme.amber)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(
                        RoundedRectangle(cornerRadius: DarkroomTheme.radiusBadge)
                            .fill(Color.black.opacity(0.78))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: DarkroomTheme.radiusBadge)
                            .stroke(DarkroomTheme.amberBorder, lineWidth: 1)
                    )
                    .position(x: rect.midX, y: max(rect.minY + 16, min(rect.maxY - 16, rect.minY + 18)))
                    .allowsHitTesting(false)
            }

            // 4 edge handles
            cropEdgeHandle(.n, at: CGPoint(x: rect.midX, y: rect.minY), horizontal: true, imageSize: imageSize)
            cropEdgeHandle(.s, at: CGPoint(x: rect.midX, y: rect.maxY), horizontal: true, imageSize: imageSize)
            cropEdgeHandle(.w, at: CGPoint(x: rect.minX, y: rect.midY), horizontal: false, imageSize: imageSize)
            cropEdgeHandle(.e, at: CGPoint(x: rect.maxX, y: rect.midY), horizontal: false, imageSize: imageSize)

            // 4 corner handles
            cropCornerHandle(.nw, at: CGPoint(x: rect.minX, y: rect.minY), imageSize: imageSize)
            cropCornerHandle(.ne, at: CGPoint(x: rect.maxX, y: rect.minY), imageSize: imageSize)
            cropCornerHandle(.sw, at: CGPoint(x: rect.minX, y: rect.maxY), imageSize: imageSize)
            cropCornerHandle(.se, at: CGPoint(x: rect.maxX, y: rect.maxY), imageSize: imageSize)
        }
        .frame(width: imageSize.width, height: imageSize.height)
        .coordinateSpace(name: "cropSpace")
    }

    private func cropCornerHandle(_ handle: CropDragHandle, at point: CGPoint, imageSize: CGSize) -> some View {
        ZStack {
            Color.clear.frame(width: 24, height: 24)
            RoundedRectangle(cornerRadius: 2)
                .fill(Color.white)
                .overlay(RoundedRectangle(cornerRadius: 2).stroke(DarkroomTheme.amber, lineWidth: 1.5))
                .frame(width: 11, height: 11)
                .shadow(color: .black.opacity(0.6), radius: 2)
        }
        .contentShape(Rectangle())
        .position(point)
        .gesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .named("cropSpace"))
                .onChanged { value in
                    viewModel.updateCropDrag(handle: handle, translation: value.translation, imageSize: imageSize)
                }
                .onEnded { _ in
                    viewModel.endCropDrag()
                }
        )
    }

    private func cropEdgeHandle(_ handle: CropDragHandle, at point: CGPoint, horizontal: Bool, imageSize: CGSize) -> some View {
        ZStack {
            Color.clear.frame(width: 24, height: 24)
            RoundedRectangle(cornerRadius: 1.5)
                .fill(Color.white.opacity(0.95))
                .overlay(RoundedRectangle(cornerRadius: 1.5).stroke(Color.black.opacity(0.45), lineWidth: 0.75))
                .frame(width: horizontal ? 22 : 5, height: horizontal ? 5 : 22)
                .shadow(color: .black.opacity(0.6), radius: 2)
        }
        .contentShape(Rectangle())
        .position(point)
        .gesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .named("cropSpace"))
                .onChanged { value in
                    viewModel.updateCropDrag(handle: handle, translation: value.translation, imageSize: imageSize)
                }
                .onEnded { _ in
                    viewModel.endCropDrag()
                }
        )
    }

    private var viewportHUD: some View {
        VStack {
            HStack(alignment: .top) {
                if viewModel.isPickingFilmBase {
                    Label("Click the unexposed film border (rebate) to sample the base · Esc to cancel", systemImage: "eyedropper.halffull")
                        .font(.system(size: 11.5, weight: .semibold))
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: DarkroomTheme.radiusControl)
                                .fill(DarkroomTheme.amber)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: DarkroomTheme.radiusControl)
                                .stroke(Color.black.opacity(0.25), lineWidth: 1)
                        )
                        .foregroundColor(.black)
                        .shadow(color: .black.opacity(0.45), radius: 6, y: 2)
                        .allowsHitTesting(false)
                } else if viewModel.isPickingNeutral {
                    Label("Click a white or grey surface to balance colour · Esc to cancel", systemImage: "eyedropper")
                        .font(.system(size: 11.5, weight: .semibold))
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: DarkroomTheme.radiusControl)
                                .fill(DarkroomTheme.amber)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: DarkroomTheme.radiusControl)
                                .stroke(Color.black.opacity(0.25), lineWidth: 1)
                        )
                        .foregroundColor(.black)
                        .shadow(color: .black.opacity(0.45), radius: 6, y: 2)
                        .allowsHitTesting(false)
                } else if isViewingNegative {
                    Label("ORIGINAL NEGATIVE SCAN", systemImage: "film")
                        .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                        .tracking(0.5)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(
                            RoundedRectangle(cornerRadius: DarkroomTheme.radiusControl)
                                .fill(Color(red: 0.12, green: 0.08, blue: 0.05).opacity(0.92))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: DarkroomTheme.radiusControl)
                                .stroke(DarkroomTheme.amber.opacity(0.75), lineWidth: 1)
                        )
                        .foregroundColor(DarkroomTheme.amber)
                        .allowsHitTesting(false)
                }
                Spacer()

                if hasItems && !viewModel.isCropping {
                    let isPreset = abs(viewModel.zoomScale - 1.0) < 0.001
                        || abs(viewModel.zoomScale - 1.5) < 0.001
                        || abs(viewModel.zoomScale - 2.0) < 0.001
                    HStack(spacing: 6) {
                        zoomButton("Fit", 1.0)
                        Text("·").foregroundColor(.secondary)
                        zoomButton("150%", 1.5)
                        Text("·").foregroundColor(.secondary)
                        zoomButton("200%", 2.0)
                        if !isPreset {
                            Text("·").foregroundColor(.secondary)
                            Text("\(Int(round(viewModel.zoomScale * 100)))%")
                                .font(.system(size: 11, weight: .bold, design: .monospaced))
                                .monospacedDigit()
                                .foregroundColor(DarkroomTheme.amber)
                        }
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(
                        RoundedRectangle(cornerRadius: DarkroomTheme.radiusControl)
                            .fill(Color.black.opacity(0.72))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: DarkroomTheme.radiusControl)
                            .stroke(DarkroomTheme.borderHairline, lineWidth: 1)
                    )
                }
            }
            .padding(12)
            Spacer()
            HStack {
                if viewModel.isPreviewLoading && hasItems {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("Loading full preview…")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(
                        RoundedRectangle(cornerRadius: DarkroomTheme.radiusControl)
                            .fill(Color.black.opacity(0.72))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: DarkroomTheme.radiusControl)
                            .stroke(DarkroomTheme.borderHairline, lineWidth: 1)
                    )
                    .allowsHitTesting(false)
                }
                Spacer()
                if let item = viewModel.selectedItem, viewModel.items.count > 1 {
                    let frameIdx = viewModel.frameNumber(of: item)
                    HStack(spacing: 6) {
                        Text(String(format: "%02dA", frameIdx))
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .monospacedDigit()
                            .foregroundColor(DarkroomTheme.amber)
                        Text("Frame \(frameIdx) of \(viewModel.items.count)")
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                            .monospacedDigit()
                            .foregroundColor(.secondary)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: DarkroomTheme.radiusControl)
                            .fill(Color.black.opacity(0.68))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: DarkroomTheme.radiusControl)
                            .stroke(DarkroomTheme.borderHairline, lineWidth: 1)
                    )
                    .allowsHitTesting(false)
                }
            }
            .padding(12)
        }
    }

    private func zoomButton(_ title: String, _ scale: CGFloat) -> some View {
        let active = abs(viewModel.zoomScale - scale) < 0.001
        return Button(title) { viewModel.zoomScale = scale }
            .buttonStyle(.plain)
            .font(.system(size: 11, weight: active ? .bold : .regular, design: .monospaced))
            .monospacedDigit()
            .foregroundColor(active ? DarkroomTheme.amber : .secondary)
    }

    private var filmstrip: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label("ROLL (\(viewModel.items.count))", systemImage: "film")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .monospacedDigit()
                    .tracking(0.5)
                    .foregroundColor(.secondary)

                if viewModel.multiSelectionCount > 1 {
                    Text("· \(viewModel.multiSelectionCount) selected")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundColor(DarkroomTheme.amber)
                    Button("Clear Selection") {
                        viewModel.clearMultiSelection()
                    }
                    .buttonStyle(.link)
                    .font(.system(size: 10))
                }

                Spacer()

                if viewModel.multiSelectionCount <= 1 {
                    Text("⌘/⇧-click to select several · right-click for options")
                        .font(.system(size: 10))
                        .foregroundColor(.secondary.opacity(0.7))
                        .lineLimit(1)
                }

                Button("Clear Roll") {
                    viewModel.clearAllItems()
                }
                .buttonStyle(.link)
                .font(.system(size: 11))
                .disabled(viewModel.isImporting)
            }
            .padding(.horizontal, 12)
            .padding(.top, 6)

            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: true) {
                    LazyHStack(spacing: 10) {
                        ForEach(Array(viewModel.items.enumerated()), id: \.element.id) { index, item in
                            FilmstripCard(
                                item: item,
                                frameNumber: index + 1,
                                isPrimary: viewModel.selectedItem?.id == item.id,
                                isSelected: viewModel.selectedIDs.contains(item.id)
                            )
                            .id(item.id)
                            .onTapGesture { viewModel.handleFilmstripClick(item) }
                            .contextMenu { filmstripContextMenu(for: item) }
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.bottom, 8)
                }
                .onChange(of: viewModel.selectedItemID) { _, newID in
                    guard let newID else { return }
                    withAnimation(.easeInOut(duration: 0.15)) {
                        proxy.scrollTo(newID, anchor: .center)
                    }
                }
            }
        }
        .frame(height: 146)
        .background(DarkroomTheme.chromeBg)
    }

    @ViewBuilder
    private func filmstripContextMenu(for item: FilmItem) -> some View {
        let inSelection = viewModel.selectedIDs.contains(item.id) && viewModel.multiSelectionCount > 1
        Button("Copy Settings") {
            viewModel.selectItem(item)
            viewModel.copySettings()
        }
        Button(inSelection ? "Paste Settings to \(viewModel.multiSelectionCount) Selected" : "Paste Settings") {
            if !inSelection { viewModel.selectItem(item) }
            viewModel.pasteSettings()
        }
        .disabled(viewModel.copiedRecipe == nil)
        Divider()
        if item.sourceURL != nil {
            Button("Show in Finder") { viewModel.revealInFinder(item) }
        }
        Button(inSelection ? "Remove \(viewModel.multiSelectionCount) Frames from Roll" : "Remove from Roll") {
            if inSelection {
                viewModel.removeSelectedFrames()
            } else {
                viewModel.removeItems(withIDs: [item.id])
            }
        }
    }

    // MARK: - Right-Hand Darkroom Inspector
    private var rightInspector: some View {
        ScrollView {
            if let item = viewModel.selectedItem {
                VStack(alignment: .leading, spacing: 12) {
                    HistogramView(
                        histogram: viewModel.currentHistogram,
                        stats: viewModel.activeStats(for: item),
                        hasCustomBase: item.recipe.hasCustomFilmBase
                    )

                    if viewModel.multiSelectionCount > 1 {
                        Label("\(viewModel.multiSelectionCount) frames selected · edits apply to \(item.title); Sync or ⇧⌘V copies them to the selection", systemImage: "square.stack.3d.down.right")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundColor(DarkroomTheme.amber)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(
                                RoundedRectangle(cornerRadius: DarkroomTheme.radiusControl)
                                    .fill(DarkroomTheme.amberSoft)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: DarkroomTheme.radiusControl)
                                    .stroke(DarkroomTheme.amberBorder, lineWidth: 1)
                            )
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    VStack(alignment: .leading, spacing: 12) {
                        conversionSection(item)
                        toneSection(item)
                        colorSection(item)
                    }
                    .id(item.id)

                    exportSection(item)
                    metadataSection
                }
                .padding(12)
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    HistogramView(histogram: .empty, stats: ChannelDensityStats(), hasCustomBase: false)
                        .opacity(0.4)
                    Text("Import negatives to start. Adjustments, export and film metadata settings appear here.")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    exportPrefsOnly
                    metadataSection
                }
                .padding(12)
            }
        }
        .background(DarkroomTheme.panelBg)
    }

    private func conversionSection(_ item: FilmItem) -> some View {
        let itemID = item.id
        return GroupBox(label: sectionHeader("1-CLICK CONVERSION", icon: "wand.and.stars")) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Toggle(isOn: Binding(
                        get: { viewModel.items.first(where: { $0.id == itemID })?.recipe.isConverted ?? true },
                        set: { val in
                            guard viewModel.selectedItem?.id == itemID,
                                  let current = viewModel.selectedItem?.recipe.isConverted,
                                  val != current else { return }
                            viewModel.updateRecipe(for: itemID) { $0.isConverted = val }
                        }
                    )) {
                        Text("Convert Negative")
                            .font(.system(size: 12, weight: .bold))
                    }
                    .toggleStyle(.switch)
                    .tint(DarkroomTheme.teal)

                    Spacer()

                    Button("Reset Sliders") {
                        viewModel.updateRecipe(for: itemID) { $0.resetAdjustments() }
                    }
                    .buttonStyle(DarkroomButtonStyle(role: .neutral, compact: true))
                    .help("Reset all tone and colour sliders of this frame (⇧⌘R)")
                }

                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Toggle(isOn: Binding(
                            get: { viewModel.useRollAnalysis },
                            set: { viewModel.setRollAnalysis($0) }
                        )) {
                            Text("Roll Analysis")
                                .font(.system(size: 11, weight: .semibold))
                        }
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .tint(DarkroomTheme.teal)
                        .disabled(viewModel.items.count < 2 && !viewModel.useRollAnalysis)

                        Spacer()

                        if viewModel.useRollAnalysis && viewModel.rollAnalysis.frameCount >= 2 {
                            Text("\(viewModel.rollAnalysis.frameCount) frames")
                                .font(.system(size: 9, weight: .semibold, design: .monospaced))
                                .monospacedDigit()
                                .foregroundColor(DarkroomTheme.teal)
                        } else if viewModel.items.count < 2 {
                            Text("2+ frames")
                                .font(.system(size: 9, design: .monospaced))
                                .foregroundColor(.secondary)
                        }
                    }
                    Text("Lock consistent colour balance across the roll; keeps per-frame exposure")
                        .font(.system(size: 9.5))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                VStack(alignment: .leading, spacing: 5) {
                    Text("Conversion Mode")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(.secondary)

                    HStack(spacing: 4) {
                        ForEach(ConversionModel.allCases) { mode in
                            let selected = (item.recipe.conversionModel == mode)
                            Button(action: {
                                guard viewModel.selectedItem?.id == itemID,
                                      viewModel.selectedItem?.recipe.conversionModel != mode else { return }
                                viewModel.updateRecipe(for: itemID) { $0.conversionModel = mode }
                            }) {
                                Text(mode.displayName)
                                    .lineLimit(1)
                            }
                            .buttonStyle(DarkroomButtonStyle(
                                role: selected ? .amberActive : .neutral,
                                compact: true,
                                fillWidth: true
                            ))
                            .help(mode.subtitle)
                        }
                    }

                    Text(item.recipe.conversionModel.subtitle)
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if item.recipe.hasFittedReference || item.frameStats.hasFittedReference {
                    HStack {
                        Label("Reference fit active", systemImage: "checkmark.seal.fill")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundColor(DarkroomTheme.teal)
                        Spacer()
                        Button("Clear") { viewModel.clearFittedReference() }
                            .buttonStyle(DarkroomButtonStyle(role: .neutral, compact: true))
                    }
                }

                if item.isTIFFSource {
                    Divider()

                    HStack(spacing: 6) {
                        Toggle(isOn: Binding(
                            get: {
                                guard !item.hasAutoLinearizedICC else { return false }
                                return viewModel.items.first(where: { $0.id == itemID })?.recipe.linearInput ?? false
                            },
                            set: { val in
                                guard viewModel.selectedItem?.id == itemID, !item.hasAutoLinearizedICC else { return }
                                viewModel.setLinearInput(val, for: itemID)
                            }
                        )) {
                            Text("Linear input (γ 1.0)")
                                .font(.system(size: 11, weight: .semibold))
                        }
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .tint(DarkroomTheme.amber)
                        .disabled(item.hasAutoLinearizedICC)
                        .help(item.hasAutoLinearizedICC
                              ? "This TIFF embeds a linear ICC profile that macOS ColorSync already converted accurately."
                              : "For untagged gamma-1.0 raw scanner TIFFs (such as VueScan Raw file output) to prevent double linearization.")

                        Spacer(minLength: 4)

                        if item.hasAutoLinearizedICC {
                            Text("Auto-detected linear ICC")
                                .font(.system(size: 8.5, weight: .semibold, design: .monospaced))
                                .foregroundColor(DarkroomTheme.teal)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 2)
                                .background(
                                    RoundedRectangle(cornerRadius: DarkroomTheme.radiusBadge)
                                        .fill(DarkroomTheme.tealSoft)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: DarkroomTheme.radiusBadge)
                                        .stroke(DarkroomTheme.tealBorder, lineWidth: 1)
                                )
                                .lineLimit(1)
                                .help("Linear ICC profile converted automatically via macOS ColorSync.")
                        } else if item.recipe.linearInput {
                            Text("GAMMA 1.0")
                                .font(.system(size: 9, weight: .semibold, design: .monospaced))
                                .foregroundColor(DarkroomTheme.amber)
                        }
                    }
                }

                Divider()

                VStack(spacing: 3) {
                    HStack {
                        Text("Density")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(.primary.opacity(0.9))
                        Spacer()
                        Text(String(format: "%.2f", item.recipe.refExponent))
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .monospacedDigit()
                            .foregroundColor(abs(item.recipe.refExponent - 1.0) > 0.01 ? DarkroomTheme.amber : .secondary)
                    }
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) {
                        viewModel.updateRecipe(for: itemID) { $0.refExponent = 1.0 }
                    }
                    .help("Adjusts emulsion contrast. Double-click label to reset.")

                    Slider(value: recipeBinding(for: itemID, \.refExponent, key: "refExponent", neutral: 1.0), in: 0.50...1.80)
                        .controlSize(.small)
                }
            }
        }
        .groupBoxStyle(DarkroomCardStyle())
    }

    private func toneSection(_ item: FilmItem) -> some View {
        let id = item.id
        return GroupBox(label: sectionHeader("TONE & EXPOSURE", icon: "slider.horizontal.below.rectangle")) {
            VStack(spacing: 10) {
                basicSlider(label: "Exposure", value: recipeBinding(for: id, \.exposure, key: "exposure"))
                basicSlider(label: "Contrast", value: recipeBinding(for: id, \.contrast, key: "contrast"))
                basicSlider(label: "Highlights", value: recipeBinding(for: id, \.highlights, key: "highlights"))
                basicSlider(label: "Shadows", value: recipeBinding(for: id, \.shadows, key: "shadows"))
                basicSlider(label: "Blacks", value: recipeBinding(for: id, \.blacks, key: "blacks"))
                basicSlider(label: "Sharpness", value: recipeBinding(for: id, \.sharpness, key: "sharpness"))
            }
        }
        .groupBoxStyle(DarkroomCardStyle())
    }

    private func colorSection(_ item: FilmItem) -> some View {
        let id = item.id
        let isBW = (item.recipe.conversionModel == .blackAndWhite)
        return GroupBox(label: sectionHeader("COLOR BALANCE", icon: "paintpalette.fill")) {
            VStack(spacing: 12) {
                HStack {
                    Button(action: { viewModel.togglePickNeutral() }) {
                        Label(
                            viewModel.isPickingNeutral ? "Click Neutral…" : "Pick Neutral",
                            systemImage: "eyedropper"
                        )
                    }
                    .buttonStyle(DarkroomButtonStyle(
                        role: viewModel.isPickingNeutral ? .amberActive : .neutral,
                        compact: true
                    ))
                    .disabled(isBW)
                    .help("Click a white or grey surface in the photo to balance colour (W)")

                    Spacer()

                    if viewModel.isPickingNeutral {
                        Button("Cancel") {
                            viewModel.isPickingNeutral = false
                        }
                        .buttonStyle(.link)
                        .font(.system(size: 10))
                    }
                }

                colorGradientSlider(
                    label: "Warmth",
                    leftColor: .blue,
                    rightColor: .yellow,
                    value: recipeBinding(for: id, \.temperature, key: "temperature")
                )
                colorGradientSlider(
                    label: "Tint (G ↔ M)",
                    leftColor: .green,
                    rightColor: Color(red: 0.95, green: 0.25, blue: 0.80),
                    value: recipeBinding(for: id, \.tint, key: "tint")
                )
                basicSlider(label: "Saturation", value: recipeBinding(for: id, \.saturation, key: "saturation"))
            }
        }
        .groupBoxStyle(DarkroomCardStyle())
    }

    private func exportSection(_ item: FilmItem) -> some View {
        let outputFileName = "\(viewModel.exportBaseName(for: item)).\(viewModel.exportFileExtension)"
        return GroupBox(label: sectionHeader("EXPORT", icon: "square.and.arrow.up", accent: DarkroomTheme.teal)) {
            VStack(alignment: .leading, spacing: 10) {
                formatPicker

                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text("Output Size")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(.primary.opacity(0.9))
                        Spacer()
                        Text("\(Int(viewModel.exportScalePercent))%")
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .monospacedDigit()
                            .foregroundColor(DarkroomTheme.amber)
                    }
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) {
                        viewModel.exportScalePercent = 100.0
                    }

                    Slider(value: $viewModel.exportScalePercent, in: 25...100, step: 5)
                        .controlSize(.small)

                    Text(viewModel.estimatedExportMetaText(for: item))
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .monospacedDigit()
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                qualitySlider

                filenameField

                VStack(alignment: .leading, spacing: 6) {
                    Text(outputFileName)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .help(outputFileName)

                    Button(action: { viewModel.exportSelectedFrame() }) {
                        Label(viewModel.exportFormat.exportButtonTitle, systemImage: "square.and.arrow.up")
                            .lineLimit(1)
                    }
                    .buttonStyle(DarkroomButtonStyle(role: .tealProminent, fillWidth: true))
                    .disabled(viewModel.isExporting)
                    .help("Export the current frame as \(viewModel.exportFormat.pickerLabel) (⌘E)")
                }

                if let folder = viewModel.lastExportFolderURL {
                    HStack(spacing: 4) {
                        Image(systemName: "folder")
                            .font(.system(size: 9))
                        Text(folder.lastPathComponent)
                            .font(.system(size: 10))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        if !viewModel.lastExportedURLs.isEmpty {
                            Button("Show Last Export") { viewModel.revealLastExport() }
                                .buttonStyle(.link)
                                .font(.system(size: 10))
                        }
                    }
                    .foregroundColor(.secondary)
                    .help(folder.path)
                }
            }
        }
        .groupBoxStyle(DarkroomCardStyle())
    }

    /// Export preferences shown before anything is imported
    private var exportPrefsOnly: some View {
        GroupBox(label: sectionHeader("EXPORT", icon: "square.and.arrow.up", accent: DarkroomTheme.teal)) {
            VStack(alignment: .leading, spacing: 10) {
                formatPicker
                qualitySlider
                filenameField
            }
        }
        .groupBoxStyle(DarkroomCardStyle())
    }

    private var formatPicker: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Format")
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(.primary.opacity(0.9))
            Picker("", selection: $viewModel.exportFormat) {
                ForEach(ExportFormat.allCases) { fmt in
                    Text(fmt.pickerLabel).tag(fmt)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
        }
    }

    @ViewBuilder
    private var qualitySlider: some View {
        if viewModel.exportFormat == .jpeg {
            VStack(spacing: 3) {
                HStack {
                    Text("JPEG Quality")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(.primary.opacity(0.9))
                    Spacer()
                    Text("\(Int(viewModel.exportQualityPercent))%")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundColor(DarkroomTheme.amber)
                }
                .contentShape(Rectangle())
                .onTapGesture(count: 2) {
                    viewModel.exportQualityPercent = 98.0
                }

                Slider(value: $viewModel.exportQualityPercent, in: 50...100, step: 1)
                    .controlSize(.small)
            }
        }
    }

    private var filenameField: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("File Name")
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(.primary.opacity(0.9))
            TextField(FilmRollViewModel.defaultFilenameTemplate, text: $viewModel.exportFilenameTemplate)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11, design: .monospaced))
            Text("Tokens: {name} {n} frame no. {stock} {date}")
                .font(.system(size: 9))
                .foregroundColor(.secondary)
        }
    }

    private var metadataSection: some View {
        GroupBox {
            DisclosureGroup(isExpanded: $viewModel.showMetadataSection) {
                VStack(alignment: .leading, spacing: 7) {
                    Text("Enter your film stock and analog camera once per roll. Your scan file's EXIF records the digital scanner, not the film.")
                        .font(.system(size: 9.5))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Toggle("Embed in exported files", isOn: $viewModel.embedFilmMetadata)
                        .font(.system(size: 11))
                        .toggleStyle(.checkbox)
                    metadataField("Film Stock", "e.g. Kodak Portra 400", $viewModel.metaFilmStock)
                    metadataField("ISO", "e.g. 400", $viewModel.metaISO)
                    metadataField("Camera", "e.g. Nikon FM2", $viewModel.metaCamera)
                    metadataField("Lens", "e.g. 50mm f/1.8", $viewModel.metaLens)
                    metadataField("Notes", "Location, lab, push/pull…", $viewModel.metaNotes)
                    Text("Applies to the whole roll. Written to EXIF/TIFF/IPTC (description, camera model, lens, ISO, keywords).")
                        .font(.system(size: 9))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.top, 6)
            } label: {
                sectionHeader("FILM METADATA", icon: "tag.fill")
                    .contentShape(Rectangle())
                    .onTapGesture { viewModel.showMetadataSection.toggle() }
            }
        }
        .groupBoxStyle(DarkroomCardStyle())
    }

    private func metadataField(_ label: String, _ placeholder: String, _ text: Binding<String>) -> some View {
        HStack(spacing: 6) {
            Text(label)
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(.primary.opacity(0.9))
                .frame(width: 68, alignment: .leading)
            TextField(placeholder, text: text)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11))
        }
    }

    // MARK: - Bottom Status Bar
    private var bottomStatusBar: some View {
        HStack(spacing: 10) {
            if let activity = viewModel.importActivity {
                activityView(activity, cancel: { viewModel.cancelImport() })
            }
            if let activity = viewModel.exportActivity {
                activityView(activity, cancel: { viewModel.cancelExport() })
            }
            if viewModel.importActivity == nil && viewModel.exportActivity == nil {
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(isViewingNegative ? DarkroomTheme.amber : DarkroomTheme.teal)
                    .frame(width: 6, height: 6)
            }

            Text(viewModel.statusBannerMessage)
                .font(.system(size: 11))
                .foregroundColor(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)

            Spacer()

            if let item = viewModel.selectedItem {
                HStack(spacing: 6) {
                    Text(String(format: "%02dA", viewModel.frameNumber(of: item)))
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundColor(DarkroomTheme.amber)
                    Text("\(item.title) · \(item.fileFormatBadge) · \(item.dimensionsDescription)")
                        .font(.system(size: 10, design: .monospaced))
                        .monospacedDigit()
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .frame(maxWidth: 380, alignment: .trailing)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(DarkroomTheme.chromeBg)
    }

    private func activityView(_ activity: BackgroundActivity, cancel: @escaping () -> Void) -> some View {
        HStack(spacing: 6) {
            ProgressView(value: activity.fraction)
                .progressViewStyle(.linear)
                .frame(width: 120)
                .tint(activity.kind == .exporting ? DarkroomTheme.teal : DarkroomTheme.amber)
            Text("\(activity.title) \(activity.completed)/\(activity.total)")
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .monospacedDigit()
                .foregroundColor(.primary.opacity(0.85))
            Button(action: cancel) {
                Image(systemName: "xmark.circle.fill")
            }
            .buttonStyle(.plain)
            .foregroundColor(.secondary)
            .help("Cancel")
        }
    }

    // MARK: - Helper UI Builders

    /// Binding to a numeric recipe field of a specific frame; ignores float rounding jitter and coalesces drags into one undo step.
    private func recipeBinding(
        for itemID: UUID,
        _ keyPath: WritableKeyPath<FilmEditRecipe, Double>,
        key: String,
        neutral: Double = 0
    ) -> Binding<Double> {
        Binding(
            get: { viewModel.items.first(where: { $0.id == itemID })?.recipe[keyPath: keyPath] ?? neutral },
            set: { v in
                guard viewModel.selectedItem?.id == itemID,
                      let current = viewModel.selectedItem?.recipe[keyPath: keyPath] else { return }
                let snapped = abs(v - neutral) < 1e-3 ? neutral : v
                guard abs(snapped - current) > 1e-4 else { return }
                viewModel.updateRecipe(for: itemID, coalesceKey: key) { $0[keyPath: keyPath] = snapped }
            }
        )
    }

    private func sectionHeader(_ title: String, icon: String, accent: Color = DarkroomTheme.amber) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.system(size: 10, weight: .bold))
                .foregroundColor(accent)
            Text(title)
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .tracking(0.5)
                .foregroundColor(.secondary)
        }
    }

    private func basicSlider(label: String, value: Binding<Double>, range: ClosedRange<Double> = -100...100) -> some View {
        VStack(spacing: 3) {
            HStack {
                Text(label)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.primary.opacity(0.9))
                Spacer()
                Text(abs(value.wrappedValue) < 0.5 ? "0" : String(format: "%+.0f", value.wrappedValue))
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundColor(abs(value.wrappedValue) > 0.4 ? DarkroomTheme.amber : .secondary)
            }
            .contentShape(Rectangle())
            .onTapGesture(count: 2) {
                value.wrappedValue = 0.0
            }
            .help("Double-click to reset")

            Slider(value: value, in: range)
                .controlSize(.small)
        }
    }

    private func colorGradientSlider(
        label: String,
        leftColor: Color,
        rightColor: Color,
        value: Binding<Double>
    ) -> some View {
        VStack(spacing: 4) {
            HStack {
                Text(label)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.primary.opacity(0.9))
                Spacer()
                Text(abs(value.wrappedValue) < 0.5 ? "0" : String(format: "%+.0f", value.wrappedValue))
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundColor(abs(value.wrappedValue) > 0.4 ? DarkroomTheme.amber : .secondary)
            }
            .contentShape(Rectangle())
            .onTapGesture(count: 2) {
                value.wrappedValue = 0.0
            }
            .help("Double-click to reset")

            ZStack {
                LinearGradient(
                    gradient: Gradient(colors: [leftColor.opacity(0.55), Color.gray.opacity(0.15), rightColor.opacity(0.55)]),
                    startPoint: .leading,
                    endPoint: .trailing
                )
                .frame(height: 5)
                .clipShape(RoundedRectangle(cornerRadius: 2))
                .overlay(
                    RoundedRectangle(cornerRadius: 2)
                        .stroke(Color.white.opacity(0.10), lineWidth: 0.75)
                )

                Slider(value: value, in: -100...100)
                    .controlSize(.small)
            }
        }
    }

    private func calculateAspectFitRect(imageSize: NSSize, in containerSize: CGSize, padding: CGFloat) -> CGSize {
        let availW = max(100, containerSize.width - padding * 2)
        let availH = max(100, containerSize.height - padding * 2)
        guard imageSize.width > 0, imageSize.height > 0 else {
            return CGSize(width: availW, height: availH)
        }
        let scale = min(availW / imageSize.width, availH / imageSize.height)
        return CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
    }
}

/// One filmstrip thumbnail with Kodak-style dark rebate top bar & crisp rectangular selection outline.
/// Observes its own FilmItem so background thumbnail updates redraw just this card.
struct FilmstripCard: View {
    @ObservedObject var item: FilmItem
    let frameNumber: Int
    let isPrimary: Bool
    let isSelected: Bool

    private var rebateCode: String {
        String(format: "%02dA", frameNumber)
    }

    var body: some View {
        VStack(spacing: 4) {
            VStack(spacing: 0) {
                // Dark film rebate stencil top bar
                HStack(spacing: 4) {
                    Text(rebateCode)
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .monospacedDigit()
                        .tracking(0.6)
                        .foregroundColor(isPrimary ? DarkroomTheme.amber : DarkroomTheme.amber.opacity(0.84))

                    Spacer(minLength: 2)

                    if !item.recipe.isConverted {
                        Text("NEG")
                            .font(.system(size: 8, weight: .bold, design: .monospaced))
                            .foregroundColor(DarkroomTheme.amber)
                            .help("Showing original negative")
                    } else if isEdited {
                        RoundedRectangle(cornerRadius: 1)
                            .fill(DarkroomTheme.amber)
                            .frame(width: 5, height: 5)
                            .help("Edited")
                    } else {
                        RoundedRectangle(cornerRadius: 1)
                            .fill(DarkroomTheme.teal.opacity(0.85))
                            .frame(width: 5, height: 5)
                            .help("Converted positive")
                    }
                }
                .padding(.horizontal, 6)
                .frame(width: 124, height: 18)
                .background(Color(red: 0.04, green: 0.04, blue: 0.048))
                .overlay(
                    Rectangle()
                        .fill(Color.white.opacity(0.08))
                        .frame(height: 0.5),
                    alignment: .bottom
                )

                // Flush rectangular preview image
                ZStack {
                    Color.black
                    if let thumb = item.thumbnail {
                        Image(nsImage: thumb)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                            .frame(width: 124, height: 74)
                            .clipped()
                    } else {
                        ProgressView()
                            .controlSize(.small)
                    }
                }
                .frame(width: 124, height: 74)
            }
            .clipShape(RoundedRectangle(cornerRadius: DarkroomTheme.radiusBadge))
            .overlay(
                RoundedRectangle(cornerRadius: DarkroomTheme.radiusBadge)
                    .stroke(borderColor, lineWidth: isPrimary ? 2 : (isSelected ? 1.5 : 1))
            )

            Text(item.title)
                .font(.system(size: 10, weight: isPrimary ? .semibold : .regular))
                .foregroundColor(isSelected ? .white : .secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(width: 124)
                .help(item.title)
        }
        .contentShape(Rectangle())
    }

    private var borderColor: Color {
        if isPrimary { return DarkroomTheme.amber }
        if isSelected { return DarkroomTheme.amber.opacity(0.55) }
        return Color.white.opacity(0.14)
    }

    private var isEdited: Bool {
        !item.recipe.isEffectivelyDefault || item.frameStats.hasFittedReference
    }
}
