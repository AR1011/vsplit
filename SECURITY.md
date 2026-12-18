# Security Policy

VSplit runs locally on your Mac. It opens no listening sockets, sends no telemetry, and makes no background network connections. The only network request VSplit can ever make is an explicit, user-triggered **Check for Updates…** read-only HTTPS GET to `https://api.github.com/repos/AR1011/vsplit/releases/latest`.

## Permissions used

- **Screen Recording (required):** Used solely by `ScreenCaptureKit` to capture the virtual displays created by VSplit and composite them onto your physical monitor via Metal. Frames remain in local GPU memory (`IOSurface`) and are never written to disk or transmitted.
- **Accessibility (optional):** Used only when you enable automatic window migration or click **Gather Windows**, to move existing application windows from the parked physical display onto their matching split panes.

## Local storage

- Configuration is stored locally at `~/Library/Application Support/VSplit/config.json`.
- Diagnostic logs are stored locally at `~/Library/Logs/VSplit.log` (mode `0600`, auto-rotated at 4 MB).

## Reporting a vulnerability

If you discover a security issue, please open a private security advisory on GitHub (`AR1011/vsplit`) rather than a public issue.
