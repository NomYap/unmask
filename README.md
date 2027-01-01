<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/hero-dark.jpg">
  <img src="docs/images/hero-light.jpg" width="900" alt="Unmask film negative converter running locally in the browser with a converted 35mm Barbican Conservatory frame, live RGB histogram, and amber filmstrip rebate frames.">
</picture>

<br><br>

[![Open Browser Studio](https://img.shields.io/badge/Open_Browser_Studio-unmaskfilm.com-15747E?style=for-the-badge&labelColor=19191E)](https://unmaskfilm.com)
[![Download Mac App](https://img.shields.io/badge/Download_Mac_App-v0.3.6_(.dmg)-C85E20?style=for-the-badge&labelColor=19191E)](https://github.com/NomYap/unmask/releases/latest/download/Unmask-AppleSilicon.dmg)

[![License: GPLv3](https://img.shields.io/badge/license-GPLv3-15747E?style=flat-square&labelColor=19191E)](LICENSE)
[![Engine](https://img.shields.io/badge/engine-WebGL2_%C2%B7_Metal-C85E20?style=flat-square&labelColor=19191E)](#browser-studio-vs-native-mac-app)
[![macOS 14+](https://img.shields.io/badge/macOS-14%2B_Apple_Silicon-15747E?style=flat-square&labelColor=19191E)](#installing-on-macos)
[![Privacy](https://img.shields.io/badge/privacy-100%25_Local_%C2%B7_Zero_Uploads-C85E20?style=flat-square&labelColor=19191E)](#what-it-does)

<sub>Turn camera-scanned colour (C-41) and black-and-white film negatives into natural positives.<br>100% local, free, and open source. No Lightroom, no accounts, no uploads.</sub>

</div>

---

## See it

<img src="docs/images/modes-strip.jpg" width="900" alt="One 35mm film negative shown across four panels: 01A Original Negative, 02A Colour, 03A Soft, and 04A Black and White.">

<sub>One real 35mm scan across all three modes, converted in one click. Browser Studio and the Mac app run the exact same colour engine.</sub>

---

## What it does

<table>
  <tr>
    <td width="33%" valign="top">
      <h3>100% local and private</h3>
      Files open straight from your drive. Turn off Wi-Fi and Unmask keeps working. Zero uploads, zero trackers, zero watermarks.
    </td>
    <td width="33%" valign="top">
      <h3>Natural first-pass colour</h3>
      Automatic film-base black anchoring and smooth highlight rolloff across three calibrated looks: <b>Colour</b>, <b>Soft</b>, and silver-gelatin <b>B&amp;W</b>.
    </td>
    <td width="33%" valign="top">
      <h3>Built for whole rolls</h3>
      Match colour across frames with <b>Roll Analysis</b>, crop once with <b>Apply to Roll</b>, inspect grain at 100% or 200%, and snap casts neutral in one click (<code>W</code>).
    </td>
  </tr>
  <tr>
    <td width="33%" valign="top">
      <h3>Camera RAW and scanner TIFF</h3>
      Nikon NEF, Canon CR3/CR2, Sony ARW, Fuji RAF, DNG, 16-bit VueScan and SilverFast TIFFs, JPEG, PNG, and WebP (plus HEIC on Mac).
    </td>
    <td width="33%" valign="top">
      <h3>Archival exports</h3>
      Save full-resolution <b>JPEG</b>, lossless <b>PNG</b>, or <b>16-bit TIFF</b> (sRGB ICC) with film stock, ISO, camera, lens, and notes in EXIF/IPTC.
    </td>
    <td width="33%" valign="top">
      <h3>Fast native Mac app</h3>
      Optional Apple Silicon app exports 24 MP RAWs in ~0.35 s, writes multi-GB TIFF rolls straight to disk, zooms to 400%, and remembers your edits.
    </td>
  </tr>
</table>

---

## Browser Studio vs Native Mac App

Both clients share the exact same colour science, non-destructive crop, Roll Analysis, Pick Neutral white balance, and export formats.

| | Browser Studio ([unmaskfilm.com](https://unmaskfilm.com)) | Native Mac App (`Unmask.app`) |
|---|---|---|
| **Platform** | Windows, Linux & any Mac (zero install, works offline) | Apple Silicon Macs (`macOS 14+`, M1 to M4) |
| **24 MP RAW export** | ~4 s (WebAssembly) | ~0.35 s (Apple Silicon Metal) |
| **Large rolls** | Save to folder (Chrome/Edge) or streaming `.zip` | Multi-GB 36-frame 16-bit TIFF rolls straight to disk |
| **Saved edits** | Session-based | Automatic per-photo memory, **Finder Open With…**, Recent Rolls |
| **Zoom & scanner files** | `Fit / 100% / 200%` Focus Loupe + sRGB scanner TIFFs | Up to `400%` zoom + wide-gamut VueScan/SilverFast TIFFs & HEIC |

---

## Supported Formats

- **Camera RAW:** Nikon (`NEF`, `NRW`), Canon (`CR3`, `CR2`), Sony (`ARW`), Fujifilm (`RAF`), `DNG`, Olympus (`ORF`), Panasonic (`RW2`), Pentax (`PEF`), Leica (`RWL`), Hasselblad (`3FR`, `FFF`), Phase One (`IIQ`), Sigma (`X3F`), Samsung (`SRW`), Epson (`ERF`), Leaf (`MOS`).
- **Scanner & Standard Images:** 16-bit and 8-bit `TIFF` (uncompressed, LZW, Deflate), `JPEG`, `PNG`, `WebP` (plus `HEIC` on macOS).

---

## Installing on macOS

1. Download [Unmask-AppleSilicon.dmg](https://github.com/NomYap/unmask/releases/latest/download/Unmask-AppleSilicon.dmg), open it, and drag `Unmask.app` into `/Applications`.
2. Because Unmask is free and not notarised through a paid Apple Developer account, macOS blocks the first launch. Open it once, then go to **System Settings -> Privacy & Security** and click **Open Anyway**.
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
