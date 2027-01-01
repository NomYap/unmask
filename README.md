# Unmask

**Turn film negatives into natural positives, right in your browser.**

Unmask is a free, open-source film negative converter for camera-scanned colour (C-41) and black-and-white film. Everything runs locally on your computer with zero uploads, no accounts, no watermarks, and no subscriptions.

- **Use in your browser (Windows, Linux & Mac):** [unmaskfilm.com](https://unmaskfilm.com)
- **Download the native Mac app (Apple Silicon, macOS 14+):** [Unmask-AppleSilicon.dmg](https://github.com/NomYap/unmask/releases/latest/download/Unmask-AppleSilicon.dmg) ([Release notes](https://github.com/NomYap/unmask/releases/latest))

---

## Why Unmask

- **100% local and private:** Opening a file reads it straight from your drive, the same way a desktop app does. Turn off Wi-Fi and Unmask keeps working.
- **Natural first-pass conversions:** Built around Rec.2020 film-density inversion with automatic film-base black anchoring, smooth highlight rolloff, and three calibrated modes (**Colour**, **Soft**, and **B&W**).
- **Whole-roll workflow:** Match colour across a roll with **Roll Analysis**, crop one frame or apply a crop across the roll, inspect sharpness at `100%` / `200%`, snap tricky indoor casts neutral in one click with **Pick Neutral**, and batch export to a folder or `.zip`.
- **Archival exports with film details:** Save full-resolution **JPEG**, lossless **PNG**, or **16-bit TIFF** (with sRGB ICC profile) with your film stock, ISO, analog camera, lens, and notes embedded in EXIF/TIFF metadata.

---

## Browser Studio vs Native Mac App

Both clients share the exact same colour science, non-destructive crop, Roll Analysis, Pick Neutral white balance, and export formats.

| | Browser Studio ([unmaskfilm.com](https://unmaskfilm.com)) | Native Mac App (`Unmask.app`) |
|---|---|---|
| **Platform** | Windows, Linux & any Mac (zero install, works offline) | Apple Silicon Macs (`macOS 14+`, M1 to M4) |
| **RAW export speed** | ~4 s per 24 MP RAW (WebAssembly) | ~0.35 s per 24 MP RAW (Apple Silicon Metal) |
| **Large rolls** | Batch save to folder (Chrome/Edge) or streaming `.zip` | Multi-GB 36-frame 16-bit TIFF rolls straight to disk |
| **Saved edits** | Session-based | Automatic per-photo memory, **Finder Open With…**, Recent Rolls |
| **Zoom & scanner files** | `Fit / 100% / 200%` Focus Loupe + sRGB scanner TIFFs | Up to `400%` zoom + wide-gamut VueScan/SilverFast TIFFs & HEIC |

---

## Supported File Formats

- **Camera RAW:** Nikon (`NEF`, `NRW`), Canon (`CR3`, `CR2`), Sony (`ARW`), Fujifilm (`RAF`), `DNG`, Olympus (`ORF`), Panasonic (`RW2`), Pentax (`PEF`), Leica (`RWL`), Hasselblad (`3FR`, `FFF`), Phase One (`IIQ`), Sigma (`X3F`), Samsung (`SRW`), Epson (`ERF`), Leaf (`MOS`).
- **Scanner & Standard Images:** 16-bit and 8-bit `TIFF` (uncompressed, LZW, Deflate from VueScan, SilverFast, Epson Scan, Lightroom), `JPEG`, `PNG`, `WebP` (plus `HEIC` in the Mac app).

---

## Installing on macOS

1. Download [Unmask-AppleSilicon.dmg](https://github.com/NomYap/unmask/releases/latest/download/Unmask-AppleSilicon.dmg) and drag `Unmask.app` into `/Applications`.
2. Because Unmask is free and not notarised through a paid Apple Developer account, macOS blocks the first launch. Open it once, then go to **System Settings → Privacy & Security** and click **Open Anyway**.
3. Alternatively, run this once in Terminal:

```zsh
xattr -cr /Applications/Unmask.app
```

---

## Keyboard Shortcuts

<details>
<summary>Show all Browser Studio and macOS shortcuts</summary>

| Action | Browser Studio (`unmaskfilm.com`) | macOS App (`Unmask.app`) |
|---|---|---|
| Previous / Next Frame | `←` / `→` (`⇧` extends selection) | `←` / `→` (`⇧` extends selection) |
| Multi-select / Select All | `⌘`/`Ctrl`-click, `⇧`-click / `⌥⌘A` (`Ctrl+Alt+A`) | `⌘`-click, `⇧`-click / `⌥⌘A` |
| Before / After Negative | `\` or **Before / After** button | `\` or `⌘\` |
| Focus Loupe / Zoom | `Z` (`Fit / 100% / 200%`), `0` (Fit), double-click | `⌘+` / `⌘-` / `⌘0` |
| Crop Frame | `C` (`Enter` applies, `Esc` cancels) | `C` (`Enter` applies, `Esc` cancels) |
| Flip Horizontal | `H` | `H` |
| Rotate Left / Right (90°) | `⌘[` / `⌘]` (`Ctrl+[` / `Ctrl+]`) | `⌘[` / `⌘]` |
| Pick Neutral White Balance | `W` (`Esc` cancels) | `W` (`Esc` cancels) |
| Pick Film Base | Toolbar button (`Esc` cancels) | `⇧⌘B` (`Esc` cancels) |
| Fullscreen Darkroom | `F` (`Esc` exits) | `⌃⌘F` |
| Undo / Redo | `⌘Z` / `⇧⌘Z` (`Ctrl+Z` / `Ctrl+Y`) | `⌘Z` / `⇧⌘Z` |
| Copy / Paste / Sync Settings | `⇧⌘C` / `⇧⌘V` / `⇧⌘S` | `⇧⌘C` / `⇧⌘V` / `⇧⌘S` |
| Remove Selected Frames | `⌘⌫` (`Ctrl+Backspace`) | `⌘⌫` |
| Reset Single Slider | Double-click slider label | Double-click slider label |
| Export Current / Batch | `⌘E` / `⇧⌘E` (`Ctrl+E` / `Ctrl+Shift+E`) | `⌘E` / `⇧⌘E` |
| Toggle Roll Analysis | **Roll Analysis** button | `⌥⌘R` |
| Match Reference Positive | - | `⌥⌘M` |

</details>

---

## Building & Testing from Source

Requires macOS 14+ on Apple Silicon with Xcode Command Line Tools (`swiftc`) for the native Mac app, and Node.js 22+ for the zero-dependency parity and encoder test suite.

```zsh
# Build and ad-hoc sign Unmask.app (Apple Silicon)
zsh build_app.sh

# Run the built-in Metal, export, and golden-fixture self-test
./Unmask.app/Contents/MacOS/Unmask --self-test --golden-test tests/golden-fixtures.json

# Run the Web engine, crop, encoder, and hygiene test suite (also runs in GitHub Actions CI)
node --test tests/parity-test.mjs

# Launch the Mac app
open Unmask.app
```

---

## Support

Made by [Paymon](https://paymon.co.uk). Unmask is free and open source forever. If it saved you time on your scans and you would like to say thanks, you can optionally [buy me a coffee](https://buymeacoffee.com/paymon).

---

## License & Third-Party Notices

Unmask is licensed under the [GNU General Public License v3.0](LICENSE).

The Browser Studio's on-demand RAW decoder bundles LibRaw 0.22.1 (LGPL-2.1 / CDDL-1.0) via `@colorhythm/libraw-wasm` v1.1.1 (MIT). See [website/wasm/THIRD_PARTY_LICENSES.txt](website/wasm/THIRD_PARTY_LICENSES.txt) ([live copy](https://unmaskfilm.com/wasm/THIRD_PARTY_LICENSES.txt)) for full notices and Corresponding Source links.
