# Unmask: Turn Film Negatives Into Positives, Right in Your Browser (`v0.3.5`)

**Unmask** ([unmaskfilm.com](https://unmaskfilm.com) · [GitHub](https://github.com/NomYap/unmask)) is a free, open-source film negative converter for camera-scanned C-41 colour and black-and-white negatives. Open single shots or a whole roll directly in your browser at **[unmaskfilm.com](https://unmaskfilm.com)** (Windows, Linux, and macOS, including Intel Macs), or grab the optional **native Apple Silicon Mac app** (`macOS 14+`, M1 to M4) for faster bulk roll workflows and saved edits.

Picking a file on Unmask opens it directly inside your browser like a desktop app (turn off Wi-Fi and it still works). Nothing is ever uploaded, and there are no accounts, watermarks, or subscriptions.

---

## What It Does

- **Browser Studio ([unmaskfilm.com](https://unmaskfilm.com)) · Works on Any OS**
  - **Real Film Scans**: Opens Nikon NEF, Canon CR3 and CR2, Sony ARW, Fuji RAF, DNG, Olympus ORF, Panasonic RW2, Pentax PEF, Samsung SRW, Epson ERF, Hasselblad 3FR/FFF, Phase One IIQ, Leaf MOS, Leica RWL, Sigma X3F, uncompressed/LZW/Deflate 16-bit sRGB scanner TIFFs (VueScan, SilverFast, Epson Scan, Lightroom), JPEG, PNG, and WebP.
  - **Interactive Demo Reveal**: Click **Try Sample** to load a real 35mm Barbican Conservatory negative and click **Convert to Positive →** to watch the conversion live.
  - **Light & Dark Mode + Fullscreen Darkroom**: Automatically follows your OS Light or Dark appearance with a manual theme toggle in the header, plus a distraction-free **Fullscreen** darkroom mode (`F`, `Esc` exits).
  - **Non-Destructive Crop, Focus Loupe & Pick Neutral**: Icon-only interactive **Crop** tool (`C`, starting at a smart `3.5%` border inset) with Free, `3:2`, `4:5`, `1:1`, and Original aspect ratios plus **Apply to Roll**, **100% / 200% Focus Loupe** (`Z`, `0` to Fit, click-drag pan), **1-Click Pick Neutral** white balance eyedropper (`W`), Flip Horizontal (`H`), and 90° Rotate CCW/CW (`⌘[` / `⌘]`).
  - **1-Click Colour & B&W Darkroom**: **Colour** (natural darkroom colour look with balanced blacks and smooth highlights), **Soft** (luminous matte look with gentler contrast and extra highlight latitude for harsh sun or further editing), and **B&W** (silver-gelatin black-and-white print look with rich blacks, with automatic Silver B&W detection plus tinted-base film support for T-Max and Fomapan), plus **Roll Analysis**, **Pick Base** (with automatic film-holder/backlight guard), viewport-only **Before / After** (`\`), and a border-aware live RGB histogram.
  - **Full-Resolution Exports with Live File-Size Estimates**: Export **JPEG** (with quality slider), lossless **PNG**, or **16-bit RGB TIFF** (with sRGB ICC profile) at `25%–100%` scale, with live estimated file sizes (`~X.X MB`) updating as you adjust Format, Quality, Resolution, or Crop. Save directly to a folder (Chrome/Edge) or download a streaming ZIP64 `.zip` archive, with optional **Film Metadata** (Film Stock, ISO, Analog Camera, Lens, Notes, plus an **Embed in exports** toggle and Unicode `UserComment` / `DateTimeDigitized` EXIF tags).
- **Prefer a Native Mac App? (`Apple Silicon · macOS 14+`)**
  - Built for high-volume rolls on Apple Silicon Macs (`~0.35s` per 24 MP RAW export on Apple Silicon GPU).
  - Supports Linear and ProPhoto ICC 16-bit scanner TIFFs, Finder **Open With…**, **Recent Rolls**, persistent **Match Reference Positive…** (`⌥⌘M`), EXIF/TIFF/IPTC Film Metadata, and saved non-destructive edits stored quietly in `~/Library/Application Support/Unmask/Recipes/`.

---

## Keyboard Shortcuts

| Action | Web Studio (`unmaskfilm.com`) | macOS App (Apple Silicon) |
|---|---|---|
| Previous / Next Frame | `←` / `→` (`⇧` extends/shrinks selection; sliders unaffected) | `←` / `→` (`⇧` extends/shrinks selection) |
| Multi-select / Select All Frames | `⌘`/`Ctrl`-click, `⇧`-click / `⌥⌘A` (`Ctrl+Alt+A`) | `⌘`-click, `⇧`-click / `⌥⌘A` |
| Before / After Negative Preview | `\` or **Before / After** button (viewport-only) | `\` or `⌘\` (US, UK/ISO & JIS keyboards; viewport-only) |
| Fullscreen Darkroom | `F` (`Esc` exits) | Standard macOS Fullscreen (`⌃⌘F`) |
| Flip Horizontal | `H` or toolbar button | `H` or toolbar button |
| Crop Frame (`Apply` / `Cancel`) | `C` (`Enter` applies, `Esc` cancels) | `C` (`Enter` applies, `Esc` cancels) |
| Rotate Left / Right (90°) | `⌘[` / `⌘]` (`Ctrl+[` / `Ctrl+]`) or toolbar buttons | `⌘[` / `⌘]` |
| Pick Film Base (Eyedropper) | Toolbar button (`Esc` to cancel) | `⇧⌘B` (`Esc` to cancel) |
| Pick Neutral White Balance | `W` or Colour tab button (`Esc` to cancel) | `W` or Colour section button (`Esc` to cancel) |
| Undo / Redo | `⌘Z` / `⇧⌘Z` (`Ctrl+Z` / `Ctrl+Shift+Z` or `Ctrl+Y`) | `⌘Z` / `⇧⌘Z` |
| Copy / Paste Settings | `⇧⌘C` / `⇧⌘V` (`Ctrl+Shift+C` / `Ctrl+Shift+V`) | `⇧⌘C` / `⇧⌘V` |
| Sync Settings to Selection / Roll | `⇧⌘S` (`Ctrl+Shift+S`) | `⇧⌘S` |
| Remove Selected Frames from Roll | `⌘⌫` (`Ctrl+Backspace`) | `⌘⌫` |
| Reset Single Slider | Double-click slider label | Double-click slider label |
| Reset Tone & Colour Sliders | **Reset Sliders** button | `⇧⌘R` |
| Export Current / Batch Export | `⌘E` / `⇧⌘E` (`Ctrl+E` / `Ctrl+Shift+E`) or Export panel | `⌘E` / `⇧⌘E` |
| Import Negatives / Folder | **Open Scans** button or drag-and-drop | `⌘O` |
| Toggle Roll Analysis | **Roll Analysis** toolbar button | `⌥⌘R` |
| Match Reference Positive… | - | `⌥⌘M` |
| Zoom In / Out / Fit | `Z` (`Fit / 100% / 200%`), `0` (Fit), double-click | `⌘+` / `⌘-` / `⌘0` |

---

## Using Unmask

**Browser (Windows, Linux, or any Mac · Zero Install):** Open **[unmaskfilm.com](https://unmaskfilm.com)** to convert single negatives or a whole roll 100% locally in your browser (installable as an offline web app).

**Native macOS App (`Apple Silicon · macOS 14+`):** Download the latest `.dmg` from [GitHub Releases](https://github.com/NomYap/unmask/releases/latest), open it, and drag `Unmask.app` into `/Applications`. Because the release binary is not notarised with a paid Apple Developer account, macOS Gatekeeper may block the first launch: run `xattr -cr /Applications/Unmask.app` in Terminal, or open **System Settings → Privacy & Security** and click **Open Anyway**.

---

## Building & Testing from Source

Requires macOS 14+ on Apple Silicon with Xcode Command Line Tools (`swiftc`) for the native Mac app, and Node.js 22+ for the zero-dependency parity & encoder test suite.

```zsh
# Build & ad-hoc sign Unmask.app (Apple Silicon)
zsh build_app.sh

# Run the built-in Metal, export & golden-fixture self-test
./Unmask.app/Contents/MacOS/Unmask --self-test --golden-test tests/golden-fixtures.json

# Run the zero-dependency Web engine, crop, encoder, em-dash & version-lockstep test suite (also runs in GitHub Actions CI)
node --test tests/parity-test.mjs

# Launch the Mac app
open Unmask.app
```

---

## Support

Unmask is free and open source forever: no accounts, no subscriptions, no nags. If it saved you time on your scans and you'd like to say thanks, you can optionally [buy me a coffee](https://buymeacoffee.com/paymon).

Looking for planned future ideas? See [ROADMAP.md](./ROADMAP.md).

---

## License & Third-Party Notices

Unmask is free, open-source software licensed under the [GNU General Public License v3.0](LICENSE).

The Web Studio's on-demand in-browser RAW decoder bundles LibRaw 0.22.1 (LGPL-2.1 / CDDL-1.0) via `@colorhythm/libraw-wasm` v1.1.1 (MIT); see [website/wasm/THIRD_PARTY_LICENSES.txt](website/wasm/THIRD_PARTY_LICENSES.txt) ([live copy](https://unmaskfilm.com/wasm/THIRD_PARTY_LICENSES.txt)) for full third-party license notices and Corresponding Source links.
