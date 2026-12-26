# PowerShell-NetworkLog

[![Checks](https://github.com/studiousdip/PowerShell-NetworkLog/actions/workflows/checks.yml/badge.svg)](https://github.com/studiousdip/PowerShell-NetworkLog/actions/workflows/checks.yml)
[![Release](https://img.shields.io/github/v/release/studiousdip/PowerShell-NetworkLog)](https://github.com/studiousdip/PowerShell-NetworkLog/releases/latest)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
![PowerShell 5.1 and 7+](https://img.shields.io/badge/PowerShell-5.1%20%7C%207%2B-5391FE)

A real-time network monitor for Windows that tells you **where** a connection problem is: your router, your ISP, or DNS. It's a single PowerShell script with nothing to install.

![Live dashboard in Windows Terminal](docs/dashboard.png)

## Features

- **Plain-language diagnosis**, such as `Router OK, internet failing: likely your modem or ISP`
- **Real speed test** for download and upload, when it starts and whenever you press S
- **Automatic router detection**, to separate home network faults from ISP faults
- **Direct DNS checks** that bypass the Windows DNS cache
- **Modern live dashboard** with status colors, a progress bar and a graph of recent pings
- **Live statistics:** latency, jitter, packet loss, minimum, maximum and 95th percentile
- **Sonar-style sounds** that follow the diagnosis, plus alert beeps with configurable thresholds. Press M to mute the sonar sounds
- **HTML report** with charts that work offline, plus optional CSV and JSON exports
- **Safe early exit:** Ctrl+C still saves the report

## Requirements

- Windows 10 or 11
- Windows PowerShell 5.1 (included with Windows) or PowerShell 7+

Administrator rights are not needed. [Windows Terminal](https://aka.ms/terminal) gives the best display. If the terminal can't show colors, the script uses a plain text display.

## Quick start

Download the [latest release](https://github.com/studiousdip/PowerShell-NetworkLog/releases/latest) (Source code, zip) and extract it, or clone the repository with `git clone https://github.com/studiousdip/PowerShell-NetworkLog.git`. Then open a terminal in the folder and run:

```powershell
powershell -ExecutionPolicy Bypass -File .\PingMonitorRealtime.ps1
```

For PowerShell 7, use `pwsh` instead of `powershell`.

Type a duration in minutes, or press Enter to use the default of 1 minute. If you do nothing, monitoring starts after 10 seconds.

To skip the prompt:

```powershell
.\PingMonitorRealtime.ps1 -Minutes 30
```

For built-in help, run `Get-Help .\PingMonitorRealtime.ps1 -Detailed`.

## Speed test

The script measures your download and upload speed before monitoring starts, which takes about 12 seconds. Press **S** at any time to test again; pings pause meanwhile, so the results don't affect each other.

Each test moves real data: up to 250 MB each way on a fast connection. On a limited data plan, lower `SpeedTest.MaxMegabytes` or set `SpeedTest.Enabled` to `$false`.

Results can differ from other speed test sites, because each uses its own servers. The server also limits how often one address can test; if you reach the limit, wait an hour.

## Report

When monitoring ends, the report opens in your browser.

![Example HTML report](docs/report.png)

Everything is saved in the `logs` folder:

| File | Contents |
|---|---|
| `monitor_<date>_<time>.log` | Events and errors |
| `report_<date>_<time>.html` | Diagnosis summary, statistics, charts and event timeline |
| `export_<date>_<time>.csv` / `.json` | Every sample (off by default) |

## What the diagnosis means

| Diagnosis | Likely cause |
|---|---|
| Router not answering | Wi-Fi, cable or router |
| Home network unstable | Weak Wi-Fi signal, cable or router load |
| Router OK, internet failing | Modem or ISP |
| Router OK, internet slow or unstable | Something beyond your router |
| Internet OK, DNS failing or slow | Your DNS server, which is often the router |
| One target failing, others OK | That service, not your connection |

A target counts as down after two failed checks in a row. The diagnosis is a strong hint, not proof: some routers ignore pings, for example.

## Configuration

Edit the `CENTRAL CONFIGURATION` section at the top of the script.

| Setting | Default | Purpose |
|---|---|---|
| `Startup.DefaultMinutes` | 1 | Duration used when none is entered |
| `Startup.AutoStartSeconds` | 10 | Countdown before starting automatically |
| `Display.Modern` | `$true` | Use the color dashboard; `$false` shows plain text |
| `SpeedTest.Enabled` | `$true` | Test the internet speed before monitoring |
| `SpeedTest.SecondsEach` | 6 | Length of the download and upload tests |
| `SpeedTest.MaxMegabytes` | 250 | Data limit for each direction |
| `Sound.Enabled` | `$true` | Play a soft sound after each check |
| `Sound.Volume` | 35 | Loudness of those sounds, 0 to 100 |
| `MonitoringTargets` | Google DNS, Cloudflare | Hosts to ping |
| `Monitoring.IncludeRouter` | `$true` | Also ping your router |
| `Monitoring.RollingWindowSize` | 10 | Pings used for rolling average and jitter |
| `Monitoring.LossWindowSize` | 30 | Pings used for recent packet loss |
| `Dns.Enabled` | `$true` | Check DNS lookups |
| `Dns.TestName` | `www.google.com` | Name to look up |
| `AlertProfiles` | see script | Thresholds and beeps for each alert level |
| `Html.AutoOpenReport` | `$true` | Open the report when finished |
| `Export.EnableCsv` / `EnableJson` | `$false` | Save raw samples |

## Privacy

The script pings the configured targets and sends DNS lookups for the test name to your DNS server. The speed test exchanges random data with Cloudflare's servers (`speed.cloudflare.com`), so Cloudflare sees your public IP address, as any website does. Your logs and reports are never uploaded. Logs and reports stay on your computer; they include your router's local IP address, so check them before sharing.

## Contributing

Issues and pull requests are welcome. See [CONTRIBUTING.md](CONTRIBUTING.md), and [CHANGELOG.md](CHANGELOG.md) for what has changed.

## License

[MIT](LICENSE). Charts use [Chart.js](https://www.chartjs.org), which is bundled in `assets` and also MIT licensed.
