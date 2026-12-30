# Unmask — Film Negative Converter for Browser & Mac

**Unmask** ([unmaskfilm.com](https://unmaskfilm.com) · [GitHub](https://github.com/NomYap/unmask)) is a free, open-source film negative converter for camera-scanned C-41 and black-and-white negatives — available as both a **100% local Web Studio** at [unmaskfilm.com](https://unmaskfilm.com) (Windows, Linux, and macOS — WebGL2 + lazy-loaded RAW WebAssembly for `.NEF`, `.CR3`, `.ARW`, `.DNG`, uncompressed/LZW/Deflate 16-bit scanner TIFFs, Roll Analysis, EXIF Film Metadata, JPEG / lossless PNG / 16-bit RGB TIFF export, batch Folder/ZIP64 export, offline PWA, zero uploads, zero third-party requests) and a **native macOS (`SwiftUI` + `Metal` + `ImageIO`) app** for ultra-fast Apple Silicon Metal GPU roll workflows (`0.35s`/frame, Finder integration, persistent internal recipes). Built as a lightweight replacement for Lightroom + Negative Lab Pro.

---

## Highlights

- **1-Click Negative Conversion (Metal GPU & Browser WebGL2)**
  - Native linear-light RAW decoding via `CIRAWFilter` (macOS) or lazy-loaded LibRaw WebAssembly (Web Studio), plus uncompressed, LZW, and Deflate-compressed 16-bit scanner TIFFs (VueScan, SilverFast, Epson Scan, Lightroom).
  - GPU-accelerated Rec.2020 conversion in `Metal` (macOS) and `WebGL2` (Web Studio, including GPU 16-bit export).
  - Modes: **Colour**, **Colour (Soft)** (gentler highlight/shadow roll-off for heavier grading), and **Black & White**.
  - Optional **Roll Analysis** to lock a consistent colour balance across an entire roll while keeping per-frame exposure normalisation.
  - **Pick Base** eyedropper to sample the unexposed film rebate directly (works with rotation/flip), plus **Match Reference Positive** exponent fitting on macOS.
- **Fast, Non-Blocking Roll Workflow**
  - Parallel background RAW import with progressive filmstrip loading, live progress, and cancel.
  - Coalesced background Metal / WebGL2 preview & histogram rendering so slider drags stay fluid.
  - Automatic preview-buffer memory budget so full 36-exposure 6000×4000 RAW rolls stay responsive.
  - Multi-select in the filmstrip (`⌘`/`Ctrl`-click, `⇧`-click), **Copy / Paste Settings**, **Sync Roll / Selection**, full **Undo / Redo**, and non-destructive per-frame recipes stored internally on macOS in `~/Library/Application Support/Unmask/Recipes/` (never creating sidecar files inside your scan folders).
- **Full-Resolution Export & Film Metadata**
  - **JPEG** (with quality slider), lossless **PNG** (Web Studio), and **48bpp 16-bit RGB TIFF** (with sRGB ICC profile) export at configurable resolution scale (`25%–100%`).
  - Background single and batch export with progress, cancel, remembered output folder (macOS) or direct Save-to-Folder / streaming ZIP64 `.zip` archive (Web Studio), and filename templates (`{name}_Unmask` by default; supports `{name}`, `{n}`, `{stock}`, `{date}`).
  - Optional **Film Metadata** (Film Stock, ISO, Camera, Lens, Notes) embedded into exported EXIF, TIFF, and IPTC tags (with Unicode `UserComment` support in Web Studio).
  - Finder **Open With…**, drag-and-drop for files and folders, and **File → Open Recent** / empty-screen **Recent Rolls** on macOS.

---

## Keyboard Shortcuts

| Action | macOS App | Web Studio (`unmaskfilm.com`) |
|---|---|---|
| Previous / Next Frame | `←` / `→` (`⇧` extends selection) | `←` / `→` (`⇧` extends selection; sliders unaffected) |
| Multi-select / Select All Frames | `⌘`-click, `⇧`-click / `⌥⌘A` | `⌘`/`Ctrl`-click, `⇧`-click / `⌥⌘A` (`Ctrl+Alt+A`) |
| Before / After Negative Preview | `\` (or `⌘\`) | `\` (or hold **Before / After** button) |
| Cancel Pick Film Base (Eyedropper) | `Esc` (activate with `⇧⌘B`) | `Esc` (activate via toolbar button) |
| Undo / Redo | `⌘Z` / `⇧⌘Z` | `⌘Z` / `⇧⌘Z` (`Ctrl+Z` / `Ctrl+Shift+Z` or `Ctrl+Y`) |
| Copy / Paste Settings | `⇧⌘C` / `⇧⌘V` | `⇧⌘C` / `⇧⌘V` (`Ctrl+Shift+C` / `Ctrl+Shift+V`) |
| Sync Settings to Selection / Roll | `⇧⌘S` | `⇧⌘S` (`Ctrl+Shift+S`) |
| Remove Selected Frames from Roll | `⌘⌫` | `⌘⌫` (`Ctrl+Backspace`) |
| Reset Single Slider | Double-click slider label | Double-click slider label |
| Import Negatives / Folder | `⌘O` | **Open Scans** button or drag-and-drop |
| Toggle Conversion | `⌘I` | — |
| Toggle Roll Analysis | `⌥⌘R` | **Roll Analysis** toolbar button |
| Rotate Left / Right | `⌘[` / `⌘]` | **Rotate** toolbar button |
| Zoom In / Out / Fit | `⌘+` / `⌘-` / `⌘0` | — |
| Reset Tone & Colour Adjustments | `⇧⌘R` | **Reset All** button |
| Export Current / Batch Export | `⌘E` / `⇧⌘E` | **Export** panel button |

---

## Installing from Releases

Download the latest `.dmg` from [GitHub Releases](https://github.com/NomYap/unmask/releases/latest), open it, and drag `Unmask.app` into `/Applications`. Because the release binary is not notarised with a paid Apple Developer account, macOS Gatekeeper may block the first launch — run `xattr -cr /Applications/Unmask.app` in Terminal, or open **System Settings → Privacy & Security** and click **Open Anyway**.

Want to convert Camera RAWs (`.NEF`, `.CR3`, `.ARW`, `.DNG`), uncompressed/LZW/Deflate 16-bit scanner TIFFs, or full rolls on **Windows, Linux, or macOS** without installing anything? Open **[unmaskfilm.com](https://unmaskfilm.com)** to run the exact same Rec.2020 conversion engine 100% locally in your browser (with Roll Analysis, JPEG, lossless PNG, and 16-bit RGB TIFF export, EXIF Film Metadata, and batch Folder/ZIP64 export — photos never leave your device).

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

## License & Third-Party Notices

Unmask is free, open-source software licensed under the [GNU General Public License v3.0](LICENSE).

The Web Studio's lazy-loaded in-browser RAW decoder bundles LibRaw (LGPL-2.1 / CDDL-1.0) via `@colorhythm/libraw-wasm` (MIT); see [website/wasm/THIRD_PARTY_LICENSES.txt](website/wasm/THIRD_PARTY_LICENSES.txt) ([live copy](https://unmaskfilm.com/wasm/THIRD_PARTY_LICENSES.txt)) for full third-party license notices.
