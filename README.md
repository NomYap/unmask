# Unmask — Film Negative Converter for Browser & Mac

**Unmask** ([unmaskfilm.com](https://unmaskfilm.com) · [GitHub](https://github.com/NomYap/unmask)) is a free, open-source film negative converter for camera-scanned C-41 and black-and-white negatives — available as both a **100% local Web Studio** at [unmaskfilm.com](https://unmaskfilm.com) (Windows, Linux, and macOS — WebGL2 + lazy-loaded RAW WebAssembly for `.NEF`, `.CR3`, `.ARW`, `.DNG`, 16-bit TIFF, Roll Analysis, EXIF Film Metadata, batch Folder/ZIP export, offline PWA, zero uploads) and a **native macOS (`SwiftUI` + `Metal` + `ImageIO`) app** for ultra-fast Apple Silicon Metal GPU roll workflows (`0.35s`/frame, Finder integration, persistent internal recipes). Built as a lightweight replacement for Lightroom + Negative Lab Pro.

---

## Highlights

- **1-Click Negative Conversion (Metal GPU)**
  - Native linear-light RAW decoding via `CIRAWFilter` and GPU-accelerated conversion in `Metal`.
  - Modes: **Colour**, **Colour (Soft)** (gentler highlight/shadow roll-off for heavier grading), and **Black & White**.
  - Optional **Roll Analysis** to lock a consistent colour balance across an entire roll while keeping per-frame exposure normalisation.
  - **Pick Base** eyedropper to sample the unexposed film rebate directly (works with rotation/flip), plus **Match Reference Positive** exponent fitting.
- **Fast, Non-Blocking Roll Workflow**
  - Parallel background RAW import with progressive filmstrip loading, live progress, and cancel.
  - Coalesced background Metal preview & histogram rendering so slider drags stay fluid.
  - Automatic preview-buffer memory budget so full 36-exposure 6000×4000 RAW rolls stay responsive.
  - Multi-select in the filmstrip (`⌘`-click / `⇧`-click), **Copy / Paste Settings** (`⇧⌘C` / `⇧⌘V`), **Sync Roll / Selection** (`⇧⌘S`), full **Undo / Redo** (`⌘Z` / `⇧⌘Z`), and non-destructive per-frame recipes stored internally in `~/Library/Application Support/Unmask/Recipes/` (never creating sidecar files inside your scan folders).
- **Full-Resolution Export & Film Metadata**
  - **JPEG** (primary default, with quality slider) and **16-bit TIFF** export at configurable resolution scale (`25%–100%`).
  - Background single and batch export with progress, cancel, remembered output folder, and filename templates (`{name}_Unmask` by default; supports `{name}`, `{n}`, `{stock}`, `{date}`).
  - Optional **Film Metadata** (Film Stock, ISO, Camera, Lens, Notes) embedded into exported EXIF, TIFF, and IPTC tags.
  - Finder **Open With…**, drag-and-drop for files and folders, and **File → Open Recent** / empty-screen **Recent Rolls** for quick reopening.

---

## Keyboard Shortcuts

| Action | Shortcut |
|---|---|
| Import Negatives / Folder | `⌘O` |
| Previous / Next Frame | `←` / `→` (add `⇧` to extend selection) |
| Multi-select / Select All Frames | `⌘`-click, `⇧`-click / `⌥⌘A` |
| Before / After Negative Preview | `\` (or `⌘\`) |
| Toggle Conversion | `⌘I` |
| Toggle Roll Analysis | `⌥⌘R` |
| Pick Film Base (Eyedropper) | `⇧⌘B` (`Esc` to cancel) |
| Rotate Left / Right | `⌘[` / `⌘]` |
| Zoom In / Out / Fit | `⌘+` / `⌘-` / `⌘0` |
| Undo / Redo | `⌘Z` / `⇧⌘Z` |
| Copy / Paste Settings | `⇧⌘C` / `⇧⌘V` |
| Sync Settings to Selection / Roll | `⇧⌘S` |
| Reset Frame Adjustments | `⇧⌘R` (or double-click any slider label) |
| Remove Selected Frames from Roll | `⌘⌫` |
| Export Current / Batch Export | `⌘E` / `⇧⌘E` |

---

## Installing from Releases

Download the latest `.dmg` from [GitHub Releases](https://github.com/NomYap/unmask/releases/latest), open it, and drag `Unmask.app` into `/Applications`. Because the release binary is not notarised with a paid Apple Developer account, macOS Gatekeeper may block the first launch — run `xattr -cr /Applications/Unmask.app` in Terminal, or open **System Settings → Privacy & Security** and click **Open Anyway**.

Want to convert Camera RAWs (`.NEF`, `.CR3`, `.ARW`, `.DNG`), TIFFs, or full rolls on **Windows, Linux, or macOS** without installing anything? Open **[unmaskfilm.com](https://unmaskfilm.com)** to run the exact same Rec.2020 conversion engine 100% locally in your browser (with Roll Analysis, 16-bit RGB TIFF, EXIF Film Metadata, and batch Folder/ZIP export — photos never leave your device).

---

## Building from Source

Requires macOS 14+ on Apple Silicon with Xcode Command Line Tools (`swiftc`).

```zsh
# Build Unmask.app
zsh build_app.sh

# Run the built-in Metal & export self-test
./Unmask.app/Contents/MacOS/Unmask --self-test

# Launch the app
open Unmask.app
```

---

## Support

Unmask is free and open source forever — no accounts, no subscriptions, no nags. If it saved you time on your scans and you'd like to say thanks, you can optionally [buy me a coffee](https://buymeacoffee.com/paymon).

---

## License

Unmask is free, open-source software licensed under the [GNU General Public License v3.0](LICENSE).
