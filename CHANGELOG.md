# Changelog

## 1.3.0 - 2026-12-27

- New name: **BlameTheISP**, formerly PowerShell-NetworkLog
- The script is now `BlameTheISP.ps1` instead of `PingMonitorRealtime.ps1`. Update any shortcuts or scheduled tasks

## 1.2.0 - 2026-12-27

- Real internet speed test for download and upload, before monitoring and with the S key
- Speed results in the dashboard, session summary, HTML report and JSON export
- Removed the Download and Upload columns from the exports. They were estimates based on ping, not real speeds

## 1.1.0 - 2026-12-27

- New color dashboard with panels, a progress bar and graphs of recent pings
- The display updates in place, without flicker, and adapts to the window width
- New start screen and session summary
- Soft sonar-style sound after each check, with a volume setting and an M key to mute
- Simpler wording in the HTML report
- Plain text display for terminals without color, or with `Display.Modern` set to `$false`

## 1.0.0 - 2026-12-27

First public release.

- Live dashboard for your router, internet targets and DNS
- Plain-language diagnosis of where a problem is likely to be
- Latency, jitter, packet loss, minimum, maximum and 95th percentile
- Sound alerts with configurable thresholds
- HTML report with offline charts, and optional CSV and JSON exports
- Automatic start after a countdown, or `-Minutes` to skip the prompt
- Support for Windows PowerShell 5.1 and PowerShell 7+
