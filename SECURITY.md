# Security Policy

## Architecture

Unmask runs 100% locally on your device, both in Browser Studio ([unmaskfilm.com](https://unmaskfilm.com)) and in the native macOS app (`Unmask.app`). There are no user accounts, no backend upload endpoints, and no third-party analytics or tracking scripts.

## Supported Versions

Security fixes apply to the latest published release:

| Version | Supported |
|---|---|
| `0.3.x` | Yes |
| `< 0.3.0` | No |

## Reporting a Vulnerability

If you discover a security issue (for example, a parser bug in RAW/TIFF/EXIF handling, a Content Security Policy bypass, or a macOS app vulnerability), please report it privately rather than opening a public issue:

- Use **[GitHub Private Vulnerability Reporting](https://github.com/NomYap/unmask/security/advisories/new)** on this repository.

Please include clear steps to reproduce the issue (and a minimal test file if relevant). You can expect an acknowledgement within a few days.
