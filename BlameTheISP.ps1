<#
.SYNOPSIS
    BlameTheISP: finds out if a connection problem is your router, your ISP or DNS.

.DESCRIPTION
    Tests your internet speed, pings your router and internet targets, checks DNS, and
    shows a live dashboard with a plain-language diagnosis. Saves a log and an HTML report with charts.

    Works in Windows PowerShell 5.1 and PowerShell 7+ on Windows.
    Settings are in the CENTRAL CONFIGURATION section of this script.

.PARAMETER Minutes
    How long to monitor, in whole minutes. Skips the start-up prompt.

.EXAMPLE
    .\BlameTheISP.ps1

    Asks for a duration, and starts with the default if nothing is entered.

.EXAMPLE
    .\BlameTheISP.ps1 -Minutes 30

    Monitors for 30 minutes without asking.

.NOTES
    Version : 1.3.0
    License : MIT
#>

param(
    # 0 means "ask".
    [ValidateRange(0, 525600)]
    [int]$Minutes = 0
)

$ErrorActionPreference = "Continue"

Clear-Host

# ============================================================
# CENTRAL CONFIGURATION
# ============================================================

$Config = @{

    Startup = @{
        DefaultMinutes   = 1
        AutoStartSeconds = 10
    }

    Display = @{
        # $false uses the plain text display, for terminals that show odd symbols.
        Modern = $true
    }

    SpeedTest = @{
        # Runs before monitoring starts. Press S while running to test again.
        Enabled      = $true
        SecondsEach  = 6
        # Data limit for each direction. A faster line reaches it sooner and stops early.
        MaxMegabytes = 250
        Server       = "https://speed.cloudflare.com"
    }

    Sound = @{
        # A soft sonar-style sound after each check. Press M while running to mute.
        Enabled = $true
        Volume  = 35
    }

    MonitoringTargets = @(
        @{
            Name = "GoogleDNS"
            Host = "8.8.8.8"
        },
        @{
            Name = "Cloudflare"
            Host = "1.1.1.1"
        }
    )

    Monitoring = @{
        RollingWindowSize = 10
        MaxEventHistory   = 10
        DashboardRefresh  = 1
        LossWindowSize   = 30

        # A spike must also exceed the average by this much, so 1 ms -> 2 ms is ignored.
        MinSpikeIncreaseMs = 10

        # Also ping your router (auto-detected), to tell home faults from ISP faults.
        IncludeRouter    = $true
    }

    Dns = @{
        Enabled         = $true
        TestName        = "www.google.com"
        IntervalSeconds = 5
        TimeoutMs       = 2000
        SlowMs          = 200
    }

    AlertProfiles = @{

        WARNING = @{
            MinPingMs     = 100
            MinJitterMs   = 10
            MinLossPct    = 1
            BeepFrequency = 900
            BeepDuration  = 150
        }

        UNSTABLE = @{
            MinPingMs     = 200
            MinJitterMs   = 30
            MinLossPct    = 5
            BeepFrequency = 1200
            BeepDuration  = 300
        }

        CRITICAL = @{
            ConsecutiveFailures = 3
            MinLossPct          = 20
            BeepFrequency       = 1800
            BeepDuration        = 700
        }
    }

    Html = @{
        AutoOpenReport            = $true
        ChartJsBundleRelativePath = "assets\chart.umd.min.js"
    }


    Export = @{
        EnableCsv  = $false
        EnableJson = $false
    }

}

# ============================================================
# CONFIG SHORTCUTS
# ============================================================

$monitoringTargets =
    $Config.MonitoringTargets

$rollingWindowSize =
    $Config.Monitoring.RollingWindowSize

$maxEventHistory =
    $Config.Monitoring.MaxEventHistory

$dashboardRefresh =
    $Config.Monitoring.DashboardRefresh

# ============================================================
# SPEED TEST
# ============================================================
# Moves real data to and from Cloudflare's speed test servers over several
# connections at once. Pings are paused meanwhile, so they are not distorted.

$global:speedTest = @{
    Status       = "NONE"
    Step         = ""
    LiveMbps     = $null
    DownloadMbps = $null
    UploadMbps   = $null
    TestedAt     = $null
    Limited      = $false
}

$speedTestRequested = $false

$speedWorkerScript = {

    param($State, $Index, $Direction, $BaseUrl)

    $bytes = $State.Bytes
    $token = $State.Cancel.Token
    $client = $null

    try
    {
        Add-Type -AssemblyName System.Net.Http

        $client = New-Object System.Net.Http.HttpClient
        $client.Timeout = [timespan]::FromSeconds(30)

        if ($Direction -eq "Download")
        {
            $buffer = New-Object 'byte[]' 131072
            $headersOnly = [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead

            # The server limits large downloads per hour (error 429), so step down in size.
            $sizes = @(25000000, 5000000, 1000000)
            $sizeIndex = 0

            while (-not $State.Stop)
            {
                $response = $client.GetAsync("$BaseUrl/__down?bytes=$($sizes[$sizeIndex])", $headersOnly, $token).GetAwaiter().GetResult()

                try
                {
                    if ([int]$response.StatusCode -eq 429 -and $sizeIndex -lt $sizes.Count - 1)
                    {
                        $sizeIndex++
                        continue
                    }

                    $null = $response.EnsureSuccessStatusCode()
                    $stream = $response.Content.ReadAsStreamAsync().GetAwaiter().GetResult()

                    do
                    {
                        $read = $stream.ReadAsync($buffer, 0, $buffer.Length, $token).GetAwaiter().GetResult()
                        $bytes[$Index] += $read
                    }
                    while ($read -gt 0 -and -not $State.Stop)
                }
                finally
                {
                    $response.Dispose()
                }
            }
        }
        else
        {
            # Random data, so it can't be compressed on the way.
            $data = New-Object 'byte[]' 4194304
            (New-Object System.Random).NextBytes($data)
            $size = 16384

            while (-not $State.Stop)
            {
                $timer = [System.Diagnostics.Stopwatch]::StartNew()
                $content = New-Object System.Net.Http.ByteArrayContent($data, 0, $size)
                $response = $client.PostAsync("$BaseUrl/__up", $content, $token).GetAwaiter().GetResult()

                try
                {
                    $null = $response.EnsureSuccessStatusCode()
                    $bytes[$Index] += $size
                }
                finally
                {
                    $response.Dispose()
                }

                # Grow the chunks until each takes a fraction of a second.
                if ($timer.Elapsed.TotalSeconds -lt 0.3)
                {
                    $size = [math]::Min($data.Length, $size * 2)
                }
            }
        }
    }
    catch
    {
        if (-not $State.Stop)
        {
            $State.Error = $_.Exception.GetBaseException().Message
        }
    }
    finally
    {
        if ($client)
        {
            $client.Dispose()
        }
    }
}

function Format-Mbps
{
    param([object]$Value)

    if ($null -eq $Value)
    {
        return "-"
    }

    if ($Value -ge 100)
    {
        return "$([math]::Round($Value)) Mbps"
    }

    return "$([math]::Round($Value, 1)) Mbps"
}

# Returns the speed in Mbps, or $null when it could not be measured.
function Measure-Speed
{
    param(
        [string]$Direction,
        [datetime]$StartTime
    )

    $workerCount = 6
    $maxBytes = $Config.SpeedTest.MaxMegabytes * 1000000

    $state = [hashtable]::Synchronized(@{
        Stop   = $false
        Error  = $null
        Bytes  = New-Object 'long[]' $workerCount
        Cancel = New-Object System.Threading.CancellationTokenSource
    })

    $workers = @(
        for ($i = 0; $i -lt $workerCount; $i++)
        {
            $worker = [powershell]::Create()

            $null = $worker.
                AddScript($speedWorkerScript).
                AddArgument($state).
                AddArgument($i).
                AddArgument($Direction).
                AddArgument($Config.SpeedTest.Server)

            @{ PowerShell = $worker; Handle = $worker.BeginInvoke() }
        }
    )

    $timer = [System.Diagnostics.Stopwatch]::StartNew()
    $nextUpdate = 0
    $baseBytes = 0
    $baseSeconds = 0
    $speed = $null

    try
    {
        while ($true)
        {
            Start-Sleep -Milliseconds 100

            $seconds = $timer.Elapsed.TotalSeconds
            $total = ($state.Bytes | Measure-Object -Sum).Sum

            # Leave out the first moments, while the connections are still speeding up.
            if ($baseSeconds -eq 0 -and $seconds -ge 1.5)
            {
                $baseSeconds = $seconds
                $baseBytes = $total
            }

            if ($seconds -gt $baseSeconds -and $total -gt $baseBytes)
            {
                $speed = ($total - $baseBytes) * 8 / 1000000 / ($seconds - $baseSeconds)
            }

            $finished = @($workers | Where-Object { -not $_.Handle.IsCompleted }).Count -eq 0

            if ($seconds -ge $Config.SpeedTest.SecondsEach -or $total -ge $maxBytes -or $finished)
            {
                break
            }

            if (Test-StopKey)
            {
                $script:stopRequested = $true
                break
            }

            if ($seconds -ge $nextUpdate)
            {
                $nextUpdate = $seconds + 0.5
                $global:speedTest.LiveMbps = $speed

                # Before the first check, keep the monitoring clock at zero.
                if ($null -eq $global:diagnosis.Since)
                {
                    $StartTime = Get-Date
                }

                if ($modernUi)
                {
                    Render-ModernDashboard -StartTime $StartTime
                }
            }
        }
    }
    finally
    {
        $state.Stop = $true
        $state.Cancel.Cancel()

        foreach ($worker in $workers)
        {
            # A stuck connection is abandoned rather than waited for.
            if ($worker.Handle.AsyncWaitHandle.WaitOne(1000))
            {
                $worker.PowerShell.Dispose()
            }
            else
            {
                $null = $worker.PowerShell.BeginStop($null, $null)
            }
        }
    }

    if ($null -eq $speed -and $state.Error)
    {
        if ($state.Error -match "429")
        {
            $global:speedTest.Limited = $true
        }

        Write-Log "Speed test ($Direction): $($state.Error)"
    }

    return $speed
}

function Invoke-SpeedTest
{
    param([datetime]$StartTime)

    $result = $global:speedTest
    $result.Status = "TESTING"
    $result.Limited = $false
    $result.DownloadMbps = $null
    $result.UploadMbps = $null

    # Windows PowerShell 5.1 allows only two connections per server by default.
    [System.Net.ServicePointManager]::DefaultConnectionLimit =
        [math]::Max(16, [System.Net.ServicePointManager]::DefaultConnectionLimit)

    [System.Net.ServicePointManager]::SecurityProtocol =
        [System.Net.ServicePointManager]::SecurityProtocol -bor [System.Net.SecurityProtocolType]::Tls12

    if (-not $modernUi)
    {
        Write-Host "Testing internet speed (about $($Config.SpeedTest.SecondsEach * 2) seconds)..." -ForegroundColor Cyan
    }

    foreach ($direction in "Download", "Upload")
    {
        if ($stopRequested)
        {
            break
        }

        $result.Step = $direction
        $result.LiveMbps = $null
        $result["${direction}Mbps"] = Measure-Speed -Direction $direction -StartTime $StartTime
    }

    $result.TestedAt = Get-Date

    if ($stopRequested)
    {
        # A test that was cut short would show misleading numbers.
        $result.Status = "NONE"
        $result.DownloadMbps = $null
        $result.UploadMbps = $null
    }
    elseif ($null -eq $result.DownloadMbps -and $null -eq $result.UploadMbps)
    {
        $result.Status = "FAILED"
        Add-Event "SPEED TEST FAILED"
    }
    else
    {
        $result.Status = "OK"
        Add-Event "SPEED TEST | Download=$(Format-Mbps $result.DownloadMbps) | Upload=$(Format-Mbps $result.UploadMbps)"
    }

    # The pause must not count towards any diagnosis.
    if ($null -ne $global:diagnosis.Since)
    {
        $global:diagnosis.Since = Get-Date
    }

    $script:speedTestRequested = $false
}

function Get-SpeedSummaryText
{
    $result = $global:speedTest

    switch ($result.Status)
    {
        "OK"      { return "Download $(Format-Mbps $result.DownloadMbps) | Upload $(Format-Mbps $result.UploadMbps) | Tested $($result.TestedAt.ToString('HH:mm:ss'))" }
        "FAILED"
        {
            if ($result.Limited)
            {
                return "Too many speed tests in a short time, try again in an hour"
            }

            return "The speed test server could not be reached"
        }
        "TESTING" { return "Testing..." }
    }

    return "Not tested"
}

function Get-SpeedRow
{
    param([int]$Width)

    $result = $global:speedTest

    $segments = switch ($result.Status)
    {
        "TESTING"
        {
            New-Segment "$($glyph.Dot) " "Accent"

            if ($result.Step -eq "Upload")
            {
                New-Segment "Download " "Dim"
                New-Segment "$(Format-Mbps $result.DownloadMbps)   " "Good"
            }

            New-Segment "Testing $($result.Step.ToLower())  " "Text"
            New-Segment (Format-Mbps $result.LiveMbps) "Accent"
            New-Segment "   pings are paused" "Dim"
        }
        "OK"
        {
            New-Segment "$($glyph.Dot) " "Good"
            New-Segment "Download " "Dim"
            New-Segment (Format-Mbps $result.DownloadMbps) "Good"
            New-Segment "   Upload " "Dim"
            New-Segment (Format-Mbps $result.UploadMbps) "Good"
            New-Segment "   tested $($result.TestedAt.ToString('HH:mm:ss'))" "Dim"

            if ($result.Limited)
            {
                New-Segment "   too many tests, try again in an hour" "Warn"
            }
        }
        "FAILED"
        {
            New-Segment "$($glyph.Dot) " "Bad"
            New-Segment (Get-SpeedSummaryText) "Bad"
        }
        default
        {
            New-Segment "$($glyph.Dot) " "Dim"
            New-Segment "Not tested" "Dim"
        }
    }

    Join-Segments $segments $Width
}

# ============================================================
# SOUND
# ============================================================
# The sounds are generated here, so no audio files are needed.

$soundOn = $Config.Sound.Enabled
$sounds = @{}

function New-Sound
{
    param(
        [object[]]$Tones,
        [int]$Volume
    )

    $rate = 22050
    $count = $rate
    $mix = New-Object 'double[]' $count

    foreach ($tone in $Tones)
    {
        $first = [int]($tone.Start * $rate)

        # Each tone fades out, and is silent after about seven decay times.
        $last = [math]::Min($count, $first + [int]($tone.Decay * 7 * $rate))
        $step = 2 * [math]::PI * $tone.Hz / $rate
        $fade = [math]::Exp(-1 / ($tone.Decay * $rate))
        $level = $tone.Level

        for ($i = $first; $i -lt $last; $i++)
        {
            $age = $i - $first
            $value = $level * [math]::Sin($step * $age)

            # A short fade-in avoids a click.
            if ($age -lt 130)
            {
                $value *= $age / 130
            }

            $mix[$i] += $value
            $level *= $fade
        }
    }

    $peak = 0.001

    foreach ($value in $mix)
    {
        $size = [math]::Abs($value)

        if ($size -gt $peak)
        {
            $peak = $size
        }
    }

    $scale = 32767 * [math]::Max(0, [math]::Min(100, $Volume)) / 100 / $peak

    $stream = New-Object System.IO.MemoryStream
    $writer = New-Object System.IO.BinaryWriter($stream)
    $ascii = [System.Text.Encoding]::ASCII

    # WAV header: 16-bit mono.
    $writer.Write($ascii.GetBytes("RIFF"))
    $writer.Write([int](36 + $count * 2))
    $writer.Write($ascii.GetBytes("WAVEfmt "))
    $writer.Write([int]16)
    $writer.Write([int16]1)
    $writer.Write([int16]1)
    $writer.Write([int]$rate)
    $writer.Write([int]($rate * 2))
    $writer.Write([int16]2)
    $writer.Write([int16]16)
    $writer.Write($ascii.GetBytes("data"))
    $writer.Write([int]($count * 2))

    # Fade the last moments to silence.
    $tail = 1100

    for ($i = 0; $i -lt $count; $i++)
    {
        $left = $count - 1 - $i
        $value = $mix[$i] * $scale

        if ($left -lt $tail)
        {
            $value *= $left / $tail
        }

        $writer.Write([int16]$value)
    }

    $writer.Flush()
    $stream.Position = 0

    $player = New-Object System.Media.SoundPlayer($stream)
    $player.Load()

    return $player
}

function Initialize-Sounds
{
    $volume = $Config.Sound.Volume

    # All OK: a clear sonar ping with two echoes over a low note.
    $script:sounds.OK = New-Sound -Volume $volume -Tones @(
        @{ Hz = 1174.7; Start = 0.00; Decay = 0.14; Level = 0.60 }
        @{ Hz = 2349.3; Start = 0.00; Decay = 0.05; Level = 0.10 }
        @{ Hz = 1174.7; Start = 0.28; Decay = 0.12; Level = 0.20 }
        @{ Hz = 1174.7; Start = 0.56; Decay = 0.09; Level = 0.07 }
        @{ Hz = 146.8;  Start = 0.00; Decay = 0.14; Level = 0.25 }
    )

    # Warning: two close notes that sound tense together.
    $script:sounds.WARN = New-Sound -Volume $volume -Tones @(
        @{ Hz = 587.3; Start = 0.00; Decay = 0.14; Level = 0.45 }
        @{ Hz = 622.3; Start = 0.00; Decay = 0.14; Level = 0.40 }
        @{ Hz = 587.3; Start = 0.30; Decay = 0.10; Level = 0.18 }
        @{ Hz = 196.0; Start = 0.00; Decay = 0.14; Level = 0.35 }
    )

    # Failure: a low double pulse.
    $script:sounds.BAD = New-Sound -Volume $volume -Tones @(
        @{ Hz = 220.0; Start = 0.00; Decay = 0.12; Level = 0.55 }
        @{ Hz = 233.1; Start = 0.00; Decay = 0.12; Level = 0.50 }
        @{ Hz = 440.0; Start = 0.00; Decay = 0.06; Level = 0.20 }
        @{ Hz = 220.0; Start = 0.32; Decay = 0.09; Level = 0.45 }
        @{ Hz = 233.1; Start = 0.32; Decay = 0.09; Level = 0.40 }
    )
}

function Play-CheckSound
{
    if (-not $soundOn)
    {
        return
    }

    $player = $sounds[$global:diagnosis.Level]

    if ($null -eq $player)
    {
        return
    }

    try
    {
        # Plays in the background, so it never delays the checks.
        $player.Play()
    }
    catch
    {
        # No sound device: continue silently.
        $script:soundOn = $false
    }
}

# ============================================================
# MODERN DISPLAY : THEME
# ============================================================
# Symbols are built from character codes because Windows PowerShell 5.1
# misreads non-ASCII text in scripts saved without a BOM.

$appVersion = "1.3.0"
$esc = [char]27

# Falls back to the classic display when the terminal has no ANSI support, or when
# PowerShell 7 is set to plain text (e.g. NO_COLOR), which removes ANSI codes.
$modernUi =
    $Config.Display.Modern -and
    $Host.UI.SupportsVirtualTerminal -and
    -not [Console]::IsOutputRedirected -and
    "$($PSStyle.OutputRendering)" -ne "PlainText"

$theme = @{
    Accent  = "${esc}[38;2;0;229;255m"
    Good    = "${esc}[38;2;0;230;130m"
    Warn    = "${esc}[38;2;255;209;102m"
    Orange  = "${esc}[38;2;255;140;66m"
    Bad     = "${esc}[38;2;255;77;109m"
    Purple  = "${esc}[38;2;199;125;255m"
    Text    = "${esc}[38;2;225;228;235m"
    Dim     = "${esc}[38;2;125;133;150m"
    Line    = "${esc}[38;2;62;70;90m"
    Title   = "${esc}[1;38;2;0;229;255m"
    Reset   = "${esc}[0m"
}

$glyph = @{
    Dot      = [string][char]0x25CF
    Bar      = [string][char]0x2501
    Across   = [string][char]0x2500
    Down     = [string][char]0x2502
    TopLeft  = [string][char]0x250C
    TopRight = [string][char]0x2510
    LowLeft  = [string][char]0x2514
    LowRight = [string][char]0x2518
    Ellipsis = [string][char]0x2026
    Middle   = [string][char]0x00B7
    Failed   = [string][char]0x00D7
}

# Eight bar heights, lowest to highest. The graph leaves out the tallest, so rows never touch.
$sparkLevels = @(0x2581..0x2588 | ForEach-Object { [string][char]$_ })

# ============================================================
# MODERN DISPLAY : BUILDING BLOCKS
# ============================================================

function New-Segment
{
    param(
        [string]$Text,
        [string]$Color = "Text",
        [int]$Width = 0
    )

    if ($Width -gt 0)
    {
        if ($Text.Length -ge $Width)
        {
            $Text = $Text.Substring(0, [math]::Max(0, $Width - 2)) + $glyph.Ellipsis
        }

        $Text = $Text.PadRight($Width)
    }

    return @{ Text = $Text; Color = $Color }
}

# Joins colored segments into one line of exactly $Width visible characters.
function Join-Segments
{
    param(
        [object[]]$Segments,
        [int]$Width
    )

    $line = New-Object System.Text.StringBuilder
    $used = 0

    foreach ($segment in $Segments)
    {
        $room = $Width - $used
        $text = $segment.Text

        if ($room -le 0)
        {
            break
        }

        if ($text.Length -gt $room)
        {
            $text = $text.Substring(0, $room - 1) + $glyph.Ellipsis
        }

        $null = $line.Append($theme[$segment.Color]).Append($text).Append($theme.Reset)
        $used += $text.Length
    }

    return $line.Append(" " * ($Width - $used)).ToString()
}

# Rows must already be $Width - 4 visible characters wide.
function Get-Panel
{
    param(
        [string]$Title,
        [string[]]$Rows,
        [int]$Width
    )

    $edge = $theme.Line
    $reset = $theme.Reset
    $rule = $glyph.Across * ($Width - $Title.Length - 5)

    "$edge$($glyph.TopLeft)$($glyph.Across) $reset$($theme.Title)$Title$reset $edge$rule$($glyph.TopRight)$reset"

    foreach ($row in $Rows)
    {
        "$edge$($glyph.Down)$reset $row $edge$($glyph.Down)$reset"
    }

    "$edge$($glyph.LowLeft)$($glyph.Across * ($Width - 2))$($glyph.LowRight)$reset"
}

function Get-ProgressSegments
{
    param(
        [double]$Percent,
        [int]$Width,
        [string]$Color = "Accent"
    )

    $Percent = [math]::Max(0, [math]::Min(100, $Percent))
    $filled = [int][math]::Round($Width * $Percent / 100)

    New-Segment ($glyph.Bar * $filled) $Color
    New-Segment ($glyph.Bar * ($Width - $filled)) "Line"
}

# One bar per recent ping; a red cross marks a lost ping.
function Get-SparklineSegments
{
    param(
        [System.Collections.Generic.List[object]]$History,
        [int]$Width,
        [string]$Color
    )

    $count = [math]::Min($Width, $History.Count)

    if ($count -eq 0)
    {
        return
    }

    $recent = $History.GetRange($History.Count - $count, $count)
    $replies = @($recent | Where-Object { $null -ne $_ })

    $low = 0
    $span = 1

    if ($replies.Count -gt 0)
    {
        $range = $replies | Measure-Object -Minimum -Maximum
        $low = $range.Minimum

        # At least 10 ms tall, so normal 1-2 ms changes look calm.
        $span = [math]::Max(10, $range.Maximum - $range.Minimum)
    }

    foreach ($value in $recent)
    {
        if ($null -eq $value)
        {
            New-Segment $glyph.Failed "Bad"
        }
        else
        {
            New-Segment $sparkLevels[1 + [int][math]::Floor(($value - $low) / $span * 5)] $Color
        }
    }
}

function Get-HealthColor
{
    param([string]$Health)

    switch ($Health)
    {
        "STABLE"   { "Good" }
        "OK"       { "Good" }
        "WARNING"  { "Warn" }
        "SLOW"     { "Warn" }
        "UNSTABLE" { "Orange" }
        "CRITICAL" { "Bad" }
        "FAILED"   { "Bad" }
        "SPIKE"    { "Purple" }
        default    { "Dim" }
    }
}

function Get-EventColor
{
    param([string]$Message)

    switch -Regex ($Message)
    {
        "CRITICAL|TIMEOUT|FAILED|failing|not answering" { return "Bad" }
        "UNSTABLE"         { return "Orange" }
        "WARNING|slow"     { return "Warn" }
        "SPIKE"            { return "Purple" }
        "RECOVERED|All OK" { return "Good" }
    }

    return "Text"
}

function Get-DisplayWidth
{
    return [math]::Max(60, [math]::Min(130, [Console]::WindowWidth - 1))
}

# ============================================================
# MODERN DISPLAY : START SCREEN
# ============================================================

function Show-StartScreen
{
    if (-not $modernUi)
    {
        Write-Host ""
        Write-Host "============================================================" -ForegroundColor Cyan
        Write-Host "            BlameTheISP $appVersion" -ForegroundColor Cyan
        Write-Host "============================================================" -ForegroundColor Cyan
        Write-Host ""
        return
    }

    $width = [math]::Min(76, (Get-DisplayWidth))

    $targets = ($monitoringTargets | ForEach-Object { $_.Name }) -join ", "

    $rows = @(
        Join-Segments @(New-Segment "Is it your router, your ISP or DNS? Find out before you call.") ($width - 4)
        Join-Segments @(New-Segment "") ($width - 4)
        Join-Segments @((New-Segment "Targets   " "Dim"), (New-Segment $targets)) ($width - 4)
        Join-Segments @((New-Segment "Reports   " "Dim"), (New-Segment "Saved in the logs folder")) ($width - 4)

        if ($Config.SpeedTest.Enabled)
        {
            $limit = "Runs first, uses up to $($Config.SpeedTest.MaxMegabytes) MB each way"
            Join-Segments @((New-Segment "Speed     " "Dim"), (New-Segment $limit)) ($width - 4)
        }
    )

    Write-Host ""
    Get-Panel "BlameTheISP $appVersion" $rows $width | ForEach-Object { Write-Host $_ }
    Write-Host ""
}

# ============================================================
# MODERN DISPLAY : TARGET TABLE
# ============================================================

function Get-TargetTableRows
{
    param([int]$Width)

    # Columns with the highest Drop number go first when the window is narrow.
    $columns = @(
        @{ Title = "TARGET";  Width = 14; Drop = 0 }
        @{ Title = "PING";    Width = 10; Drop = 0 }
        @{ Title = "AVG";     Width = 10; Drop = 2 }
        @{ Title = "MIN";     Width = 8;  Drop = 5 }
        @{ Title = "MAX";     Width = 9;  Drop = 4 }
        @{ Title = "P95";     Width = 9;  Drop = 3 }
        @{ Title = "JITTER";  Width = 10; Drop = 2 }
        @{ Title = "LOSS";    Width = 8;  Drop = 1 }
        @{ Title = "SESSION"; Width = 9;  Drop = 6 }
        @{ Title = "HEALTH";  Width = 10; Drop = 0 }
    )

    $trendMinimum = 10

    while ($true)
    {
        $used = 2 + ($columns | ForEach-Object { $_.Width } | Measure-Object -Sum).Sum
        $highest = ($columns | ForEach-Object { $_.Drop } | Measure-Object -Maximum).Maximum

        if ($used + $trendMinimum -le $Width -or $highest -eq 0)
        {
            break
        }

        $columns = @($columns | Where-Object { $_.Drop -ne $highest })
    }

    $trendWidth = [math]::Max(0, $Width - $used)

    $header = @(New-Segment "  " "Dim")
    $header += $columns | ForEach-Object { New-Segment $_.Title "Dim" $_.Width }
    $header += New-Segment "RECENT PINGS" "Dim"

    Join-Segments $header $Width

    foreach ($target in $monitoringTargets)
    {
        $stats = $global:targetStats[$target.Name]

        $health = $stats.HealthStatus

        if ($health -eq "STABLE" -and $stats.SpikeDetected -eq "YES")
        {
            $health = "SPIKE"
        }

        $healthColor = Get-HealthColor $health

        $values = @{
            TARGET  = $target.Name
            PING    = $stats.CurrentPing
            AVG     = $stats.AveragePing
            MIN     = Format-Ms (Get-Percentile $stats.SortedPings 0)
            MAX     = Format-Ms (Get-Percentile $stats.SortedPings 100)
            P95     = Format-Ms (Get-Percentile $stats.SortedPings 95)
            JITTER  = $stats.Jitter
            LOSS    = $stats.PacketLoss
            SESSION = $stats.SessionLoss
            HEALTH  = $health
        }

        $segments = @(New-Segment "$($glyph.Dot) " $healthColor)

        foreach ($column in $columns)
        {
            $cellColor = switch ($column.Title)
            {
                "TARGET" { "Text" }
                "PING"   { $healthColor }
                "HEALTH" { $healthColor }
                default  { "Dim" }
            }

            if ($column.Title -in @("LOSS", "SESSION") -and $values[$column.Title] -ne "0%")
            {
                $cellColor = "Warn"
            }

            $segments += New-Segment $values[$column.Title] $cellColor $column.Width
        }

        $segments += @(Get-SparklineSegments $stats.PingHistory $trendWidth $healthColor)

        Join-Segments $segments $Width
    }

    $dns = $global:dnsStats

    if ($dns.Server)
    {
        $checks = $dns.SuccessCount + $dns.FailCount
        $failed = "0%"

        if ($checks -gt 0)
        {
            $failed = "$([math]::Round($dns.FailCount / $checks * 100, 2))%"
        }

        $dnsColor = Get-HealthColor $dns.Status

        $values = @{
            TARGET  = "DNS lookup"
            PING    = Format-Ms $dns.CurrentMs
            AVG     = ""
            MIN     = Format-Ms (Get-Percentile $dns.SortedMs 0)
            MAX     = Format-Ms (Get-Percentile $dns.SortedMs 100)
            P95     = Format-Ms (Get-Percentile $dns.SortedMs 95)
            JITTER  = ""
            LOSS    = ""
            SESSION = $failed
            HEALTH  = $dns.Status
        }

        $segments = @(New-Segment "$($glyph.Dot) " $dnsColor)

        foreach ($column in $columns)
        {
            $cellColor = switch ($column.Title)
            {
                "TARGET" { "Text" }
                "PING"   { $dnsColor }
                "HEALTH" { $dnsColor }
                default  { "Dim" }
            }

            $segments += New-Segment $values[$column.Title] $cellColor $column.Width
        }

        $segments += New-Segment "via $($dns.Server)" "Dim"

        Join-Segments $segments $Width
    }
}

# ============================================================
# MODERN DISPLAY : LIVE DASHBOARD
# ============================================================

function Get-DashboardLines
{
    param(
        [datetime]$StartTime,
        [int]$Width,
        [int]$Height
    )

    $inner = $Width - 4
    $now = Get-Date
    $endTime = $StartTime.AddSeconds($durationSeconds)
    $remaining = $endTime - $now

    if ($remaining -lt [timespan]::Zero)
    {
        $remaining = [timespan]::Zero
    }

    # Total hours, so runs longer than a day still read correctly.
    $remainingText = "{0:00}:{1:00}:{2:00} left" -f [math]::Floor($remaining.TotalHours), $remaining.Minutes, $remaining.Seconds
    $percent = [math]::Min(100, ($now - $StartTime).TotalSeconds / $durationSeconds * 100)

    $title = " BlameTheISP"
    $version = "  $appVersion"
    $gap = [math]::Max(1, $Width - $title.Length - $version.Length - $remainingText.Length - 1)

    $times = "  {0,3:0}%   {1:HH:mm:ss} {2} {3:HH:mm:ss} " -f $percent, $StartTime, $glyph.Across, $endTime

    $lines = @(
        Join-Segments @(
            New-Segment $title "Title"
            New-Segment ($version + (" " * $gap)) "Dim"
            New-Segment $remainingText "Text"
        ) $Width

        Join-Segments @(
            New-Segment " "
            Get-ProgressSegments $percent ($Width - $times.Length - 1)
            New-Segment $times "Dim"
        ) $Width

        ""
    )

    $diagnosisColor = switch ($global:diagnosis.Level)
    {
        "OK"    { "Good" }
        "WARN"  { "Warn" }
        "BAD"   { "Bad" }
        default { "Dim" }
    }

    $lines += Get-Panel "DIAGNOSIS" @(
        Join-Segments @(
            New-Segment "$($glyph.Dot) " $diagnosisColor
            New-Segment $global:diagnosis.Text $diagnosisColor
        ) $inner
    ) $Width

    $lines += Get-Panel "INTERNET SPEED" @(Get-SpeedRow $inner) $Width

    $lines += Get-Panel "TARGETS" @(Get-TargetTableRows $inner) $Width

    # Events use the height that is left: two borders and one footer line.
    $eventRoom = [math]::Min($maxEventHistory, $Height - $lines.Count - 3)

    if ($eventRoom -gt 0)
    {
        $recentEvents = @($global:eventHistory | Select-Object -Last $eventRoom)

        $eventRows = @(
            for ($i = 0; $i -lt $eventRoom; $i++)
            {
                if ($i -lt $recentEvents.Count)
                {
                    $time, $message = $recentEvents[$i].TrimStart("[") -split "\] ", 2

                    Join-Segments @(
                        New-Segment "$time  " "Dim"
                        New-Segment $message (Get-EventColor $message)
                    ) $inner
                }
                else
                {
                    " " * $inner
                }
            }
        )

        $lines += Get-Panel "EVENTS" $eventRows $Width
    }

    $footer = @()

    if ($ctrlCHandled)
    {
        $footer += New-Segment " Ctrl+C" "Accent"
        $footer += New-Segment " stop and save  $($glyph.Middle) " "Dim"

        if ($sounds.Count -gt 0)
        {
            $soundText = " mute sound"

            if (-not $soundOn)
            {
                $soundText = " sound is off, turn on"
            }

            $footer += New-Segment " M" "Accent"
            $footer += New-Segment "$soundText  $($glyph.Middle) " "Dim"
        }

        $footer += New-Segment " S" "Accent"
        $footer += New-Segment " speed test  $($glyph.Middle) " "Dim"
    }

    $footer += New-Segment " Log: $(Split-Path -Leaf $global:logFilePath)" "Dim"

    $lines += Join-Segments $footer $Width

    return @($lines | Select-Object -First ([math]::Max(1, $Height)))
}

function Render-ModernDashboard
{
    param([datetime]$StartTime)

    $lines =
        Get-DashboardLines `
            -StartTime $StartTime `
            -Width (Get-DisplayWidth) `
            -Height ([Console]::WindowHeight - 1)

    # Redraw over the previous frame instead of clearing it, so nothing flickers.
    $frame = ($lines | ForEach-Object { "$_${esc}[K" }) -join "`r`n"

    Write-Host "${esc}[H$frame${esc}[J" -NoNewline
}

# ============================================================
# MODERN DISPLAY : FINAL SUMMARY
# ============================================================

function Render-ModernSummary
{
    param([int]$Width = (Get-DisplayWidth))

    $Width = [math]::Min(110, $Width)
    $inner = $Width - 4

    $titles = @("TARGET", "UPTIME", "MIN", "MAX", "P95", "SESSION LOSS", "DOWNTIME", "SCORE")
    $widths = @(16, 10, 10, 10, 10, 14, 12, 10)

    $header = @(New-Segment "  " "Dim")

    for ($i = 0; $i -lt $titles.Count; $i++)
    {
        $header += New-Segment $titles[$i] "Dim" $widths[$i]
    }

    $rows = @(Join-Segments $header $inner)

    foreach ($target in $monitoringTargets)
    {
        $stats = $global:targetStats[$target.Name]
        $total = $stats.SuccessCount + $stats.TimeoutCount
        $uptime = "-"

        if ($total -gt 0)
        {
            $uptime = "$([math]::Round($stats.SuccessCount / $total * 100, 2))%"
        }

        $statusColor = "Good"

        if ($stats.TimeoutCount -gt 0)
        {
            $statusColor = "Warn"
        }

        if ($total -eq 0 -or $stats.SuccessCount -eq 0)
        {
            $statusColor = "Bad"
        }

        $rows += Join-Segments @(
            New-Segment "$($glyph.Dot) " $statusColor
            New-Segment $target.Name "Text" $widths[0]
            New-Segment $uptime $statusColor $widths[1]
            New-Segment (Format-Ms (Get-Percentile $stats.SortedPings 0)) "Dim" $widths[2]
            New-Segment (Format-Ms (Get-Percentile $stats.SortedPings 100)) "Dim" $widths[3]
            New-Segment (Format-Ms (Get-Percentile $stats.SortedPings 95)) "Dim" $widths[4]
            New-Segment $stats.SessionLoss "Dim" $widths[5]
            New-Segment "$($stats.TotalDowntimeSec) sec" "Dim" $widths[6]
            New-Segment "$($stats.RankingScore)" "Text" $widths[7]
        ) $inner
    }

    if ($global:dnsStats.Server)
    {
        $rows += " " * $inner
        $rows += Join-Segments @(New-Segment (Get-DnsSummaryText) "Dim") $inner
    }

    $diagnosisRows = @(
        foreach ($item in Get-DiagnosisSummary)
        {
            $itemColor = "Warn"

            if ($item.Diagnosis -eq "All OK")
            {
                $itemColor = "Good"
            }

            Join-Segments @(
                Get-ProgressSegments $item.Percent 20 $itemColor
                New-Segment ("  {0,5}%  " -f $item.Percent) "Text"
                New-Segment $item.Diagnosis $itemColor
            ) $inner
        }
    )

    if ($diagnosisRows.Count -eq 0)
    {
        $diagnosisRows = @(Join-Segments @(New-Segment "Not enough data" "Dim") $inner)
    }

    if ($global:speedTest.Status -ne "NONE")
    {
        $rows += Join-Segments @(New-Segment "Speed test : $(Get-SpeedSummaryText)" "Dim") $inner
    }

    Write-Host ""
    Get-Panel "SESSION SUMMARY" $rows $Width | ForEach-Object { Write-Host $_ }
    Get-Panel "DIAGNOSIS" $diagnosisRows $Width | ForEach-Object { Write-Host $_ }
}

Show-StartScreen

# ============================================================
# FUNCTION : READ DURATION
# ============================================================
# Starts with the default when the countdown ends. Typing stops the countdown.

function Read-DurationText
{
    param(
        [int]$DefaultMinutes,
        [int]$AutoStartSeconds
    )

    $text = ""
    $typing = $false
    $shownLine = ""
    $timer = [System.Diagnostics.Stopwatch]::StartNew()

    while ($true)
    {
        while ([Console]::KeyAvailable)
        {
            $key = [Console]::ReadKey($true)

            if ($key.Key -eq "Enter")
            {
                Write-Host ""
                return $text
            }

            if ($key.Key -eq "Backspace")
            {
                $typing = $true

                if ($text.Length -gt 0)
                {
                    $text = $text.Substring(0, $text.Length - 1)
                }
            }
            elseif (-not [char]::IsControl($key.KeyChar) -and $text.Length -lt 10)
            {
                $typing = $true
                $text += $key.KeyChar
            }
        }

        $secondsLeft = [math]::Ceiling($AutoStartSeconds - $timer.Elapsed.TotalSeconds)

        if (-not $typing -and $secondsLeft -le 0)
        {
            Write-Host ""
            return ""
        }

        $line = "Duration in minutes [$DefaultMinutes]: $text"

        if (-not $typing)
        {
            $line = "Duration in minutes [$DefaultMinutes] - Enter to start now, auto-start in ${secondsLeft}s: "
        }

        if ($line -ne $shownLine)
        {
            # Blank out the old line first, so nothing is left behind it.
            Write-Host ("`r" + (" " * $shownLine.Length) + "`r" + $line) -NoNewline
            $shownLine = $line
        }

        Start-Sleep -Milliseconds 50
    }
}

while ($Minutes -lt 1)
{
    $durationText = ""

    try
    {
        $durationText =
            Read-DurationText `
                -DefaultMinutes $Config.Startup.DefaultMinutes `
                -AutoStartSeconds $Config.Startup.AutoStartSeconds
    }
    catch
    {
        # No interactive console (e.g. a scheduled task): use the default.
        Write-Host "Starting with the default duration."
    }

    $parsedMinutes = 0

    if ([string]::IsNullOrWhiteSpace($durationText))
    {
        $Minutes = [math]::Max(1, $Config.Startup.DefaultMinutes)
    }
    elseif (
        [int]::TryParse($durationText.Trim(), [ref]$parsedMinutes) -and
        $parsedMinutes -ge 1 -and
        $parsedMinutes -le 525600
    )
    {
        $Minutes = $parsedMinutes
    }
    else
    {
        Write-Host "Please enter a whole number of minutes from 1 to 525600." -ForegroundColor Yellow
    }
}

$durationSeconds = $Minutes * 60

Write-Host "Monitoring for $Minutes minute(s). Starting..." -ForegroundColor Green

# ============================================================
# GLOBAL STORAGE
# ============================================================

# eventHistory: latest events for the dashboard. eventLog: every event, for reports.
$global:eventHistory = @()
$global:eventLog = [System.Collections.Generic.List[object]]::new()
$global:targetStats = @{}

# Seconds spent in each diagnosis, in order of first appearance.
$global:diagnosisSeconds = [ordered]@{}

$global:diagnosis = @{
    Text  = "Collecting data..."
    Level = "NONE"
    Since = $null
}

$global:dnsStats = @{
    Server          = $null
    Status          = "WAITING"
    CurrentMs       = $null
    SuccessCount    = 0
    FailCount       = 0
    ConsecutiveFail = 0
    SortedMs        = [System.Collections.Generic.List[double]]::new()
}

# ============================================================
# LOGGING ENGINE
# ============================================================

$logsFolder = Join-Path $PSScriptRoot "logs"

if (-not (Test-Path $logsFolder))
{
    New-Item -Path $logsFolder -ItemType Directory | Out-Null
}

$logTimestamp = Get-Date -Format "yyyyMMdd_HHmmss"

$global:logFilePath = Join-Path $logsFolder "monitor_$logTimestamp.log"

$global:htmlReportPath = Join-Path $logsFolder "report_$logTimestamp.html"

$global:csvExportPath = Join-Path $logsFolder "export_$logTimestamp.csv"

$global:jsonExportPath = Join-Path $logsFolder "export_$logTimestamp.json"

"Monitoring Started: $(Get-Date)" | Out-File $global:logFilePath

# ============================================================
# FUNCTION : WRITE LOG
# ============================================================

function Write-Log
{
    param([string]$Message)

    $timestamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    Add-Content -Path $global:logFilePath -Value "[$timestamp] $Message"
}

# ============================================================
# FUNCTION : WRITE ERROR LOG
# ============================================================

function Write-ErrorLog
{
    param(
        [string]$Context,
        [object]$Exception
    )

    $errorMessage = @"

============================================================
ERROR DETECTED
============================================================

Time      : $(Get-Date)
Context   : $Context

Message   : $($Exception.Exception.Message)

Details   :
$Exception

============================================================

"@

    Add-Content -Path $global:logFilePath -Value $errorMessage
}

# ============================================================
# FUNCTION : ADD EVENT
# ============================================================

function Add-Event
{
    param([string]$Message)

    $timestamp = Get-Date -Format "HH:mm:ss"

    $eventEntry = "[$timestamp] $Message"

    $global:eventHistory += $eventEntry
    $global:eventLog.Add($eventEntry)

    Write-Log $Message

    if ($global:eventHistory.Count -gt $maxEventHistory)
    {
        $global:eventHistory =
            $global:eventHistory[-$maxEventHistory..-1]
    }
}

# ============================================================
# FUNCTION : INITIALIZE TARGETS
# ============================================================

function Initialize-Targets
{
    foreach ($target in $monitoringTargets)
    {
        $global:targetStats[$target.Name] = @{
            Status            = "UNKNOWN"

            HealthStatus      = "UNKNOWN"
            PreviousHealth    = "UNKNOWN"

            AlertLevel        = "NONE"
            PreviousAlert     = "NONE"

            SpikeDetected     = "NO"

            CurrentPing       = "-"
            AveragePing       = "-"
            Jitter            = "N/A"
            # PacketLoss covers the last LossWindowSize pings; SessionLoss the whole run.
            PacketLoss        = "0%"
            SessionLoss       = "0%"
            RecentFailures    = @()

            SuccessCount      = 0
            TimeoutCount      = 0

            PreviousPing      = $null
            ConsecutiveFail   = 0

            RecentPings       = @()
            RecentJitters     = @()

            # Every successful ping this session, kept sorted for min / max / P95.
            SortedPings       = [System.Collections.Generic.List[double]]::new()

            # ========================================================
            # HISTORICAL ANALYTICS
            # ========================================================

            WorstPing          = 0
            WorstJitter        = 0

            TotalDowntimeSec   = 0
            CurrentOutageStart = $null

            RecoveryTimes      = @()

            LongestOutageSec   = 0

            # State changes only (see Update-Health); not aligned to ping samples.
            HealthTransitionLog = @()

            # ========================================================
            # TIME SERIES HISTORY ENGINE
            # ========================================================

            # One value per ping sample, aligned with TimestampHistory / PingHistory.
            # Lists, not arrays: the whole session is kept, and += on arrays gets slow.
            SampleHealthHistory = [System.Collections.Generic.List[object]]::new()

            PingHistory        = [System.Collections.Generic.List[object]]::new()
            JitterHistory      = [System.Collections.Generic.List[object]]::new()
            LossHistory        = [System.Collections.Generic.List[object]]::new()


            TimestampHistory   = [System.Collections.Generic.List[object]]::new()

            StateChanges       = 0
        }
    }
}

# ============================================================
# FUNCTIONS : MIN / MAX / PERCENTILE HELPERS
# ============================================================

function Add-SortedValue
{
    param(
        [System.Collections.Generic.List[double]]$List,
        [double]$Value
    )

    $index = $List.BinarySearch($Value)

    if ($index -lt 0)
    {
        $index = -bnot $index
    }

    $List.Insert($index, $Value)
}

function Get-Percentile
{
    param(
        [System.Collections.Generic.List[double]]$SortedValues,
        [double]$Percent
    )

    if ($SortedValues.Count -eq 0)
    {
        return $null
    }

    $rank = [int][math]::Ceiling($SortedValues.Count * $Percent / 100)

    return $SortedValues[[math]::Max(1, $rank) - 1]
}

function Format-Ms
{
    param([object]$Value)

    if ($null -eq $Value)
    {
        return "-"
    }

    return "$Value ms"
}

# ============================================================
# FUNCTION : FIND ROUTER AND DNS SERVER
# ============================================================

function Get-NetworkPath
{
    $path = @{
        Router    = $null
        DnsServer = $null
    }

    try
    {
        $route =
            Get-NetRoute -DestinationPrefix "0.0.0.0/0" -ErrorAction Stop |
            Sort-Object { $_.RouteMetric + $_.InterfaceMetric } |
            Select-Object -First 1

        # VPNs can have a default route with no router address.
        if ($route.NextHop -and $route.NextHop -ne "0.0.0.0")
        {
            $path.Router = $route.NextHop
        }

        $path.DnsServer =
            (
                Get-DnsClientServerAddress `
                    -InterfaceIndex $route.InterfaceIndex `
                    -AddressFamily IPv4 `
                    -ErrorAction Stop
            ).ServerAddresses |
            Select-Object -First 1
    }
    catch
    {
        Write-ErrorLog -Context "Router / DNS Detection" -Exception $_
    }

    return $path
}

# ============================================================
# DNS QUERY (RUNS IN A RUNSPACE)
# ============================================================
# Asks the DNS server directly over UDP, so Windows' DNS cache can't hide a problem.

$dnsQueryScript = {

    param($Server, $Name, $TimeoutMs)

    $udp = New-Object System.Net.Sockets.UdpClient

    try
    {
        $id = Get-Random -Minimum 0 -Maximum 65536
        $idHigh = [byte]($id -shr 8)
        $idLow = [byte]($id -band 255)

        # Header (recursion desired, one question), then the name, then type A / class IN.
        $query = [System.Collections.Generic.List[byte]]::new()
        $query.AddRange([byte[]]@($idHigh, $idLow, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0))

        foreach ($label in $Name.Split('.'))
        {
            $query.Add([byte]$label.Length)
            $query.AddRange([System.Text.Encoding]::ASCII.GetBytes($label))
        }

        $query.AddRange([byte[]]@(0, 0, 1, 0, 1))

        $udp.Client.ReceiveTimeout = $TimeoutMs
        $udp.Connect($Server, 53)

        $timer = [System.Diagnostics.Stopwatch]::StartNew()
        $null = $udp.Send($query.ToArray(), $query.Count)

        do
        {
            $remote = New-Object System.Net.IPEndPoint([System.Net.IPAddress]::Any, 0)
            $reply = $udp.Receive([ref]$remote)
        }
        while (
            ($reply[0] -ne $idHigh -or $reply[1] -ne $idLow) -and
            $timer.ElapsedMilliseconds -lt $TimeoutMs
        )

        $elapsed = [math]::Round($timer.Elapsed.TotalMilliseconds)

        # Reply code 0 means the name was resolved.
        $resolved =
            $reply[0] -eq $idHigh -and
            $reply[1] -eq $idLow -and
            ($reply[3] -band 15) -eq 0

        return @{ Success = $resolved; Ms = $elapsed }
    }
    catch
    {
        return @{ Success = $false; Ms = $null }
    }
    finally
    {
        $udp.Close()
    }
}

# ============================================================
# FUNCTION : PROCESS DNS RESULT
# ============================================================

function Process-DnsResult
{
    param([hashtable]$Result)

    $dns = $global:dnsStats

    if ($Result.Success)
    {
        if ($dns.ConsecutiveFail -gt 0)
        {
            Add-Event "DNS RECOVERED | Lookup=$($Result.Ms) ms"
        }

        $dns.SuccessCount++
        $dns.ConsecutiveFail = 0
        $dns.CurrentMs = $Result.Ms
        $dns.Status = "OK"

        if ($Result.Ms -ge $Config.Dns.SlowMs)
        {
            $dns.Status = "SLOW"
        }

        Add-SortedValue -List $dns.SortedMs -Value $Result.Ms
    }
    else
    {
        if ($dns.ConsecutiveFail -eq 0)
        {
            Add-Event "DNS LOOKUP FAILED | Server=$($dns.Server)"
        }

        $dns.FailCount++
        $dns.ConsecutiveFail++
        $dns.CurrentMs = $null
        $dns.Status = "FAILED"
    }
}

# ============================================================
# FUNCTION : DIAGNOSIS
# ============================================================

function Get-Diagnosis
{
    # Two failures in a row count as down, so one lost packet doesn't change the verdict.
    $downAfter = 2

    $routerTarget = $monitoringTargets | Where-Object { $_.IsRouter } | Select-Object -First 1
    $internetTargets = @($monitoringTargets | Where-Object { -not $_.IsRouter })

    $router = $null

    if ($routerTarget)
    {
        $router = $global:targetStats[$routerTarget.Name]
    }

    $down = @()
    $poor = @()

    foreach ($target in $internetTargets)
    {
        $stats = $global:targetStats[$target.Name]

        if ($stats.ConsecutiveFail -ge $downAfter)
        {
            $down += $target.Name
        }
        elseif ($stats.HealthStatus -notin @("STABLE", "UNKNOWN"))
        {
            $poor += $target.Name
        }
    }

    $total = $internetTargets.Count
    $routerDown = $router -and $router.ConsecutiveFail -ge $downAfter
    $routerEverReplied = $router -and $router.SuccessCount -gt 0

    $routerPoor =
        $routerEverReplied -and
        -not $routerDown -and
        $router.HealthStatus -notin @("STABLE", "UNKNOWN")

    if ($total -gt 0 -and $down.Count -eq $total)
    {
        if ($routerDown -and $routerEverReplied)
        {
            return @{ Level = "BAD"; Text = "Router not answering: check your Wi-Fi, cable or router" }
        }

        if (-not $router -or $routerDown)
        {
            return @{ Level = "BAD"; Text = "Internet failing: can't tell where, because the router can't be checked" }
        }

        return @{ Level = "BAD"; Text = "Router OK, internet failing: likely your modem or ISP" }
    }

    if ($global:dnsStats.ConsecutiveFail -ge $downAfter)
    {
        return @{ Level = "BAD"; Text = "Internet OK, DNS failing: websites may not load" }
    }

    if ($down.Count -gt 0)
    {
        return @{ Level = "WARN"; Text = "$($down -join ', ') not answering, others OK: likely that service, not your connection" }
    }

    if ($routerPoor)
    {
        return @{ Level = "WARN"; Text = "Home network unstable: check Wi-Fi signal, cable or router load" }
    }

    if ($total -gt 0 -and $poor.Count -eq $total)
    {
        if ($routerEverReplied -and -not $routerDown)
        {
            return @{ Level = "WARN"; Text = "Router OK, internet slow or unstable: likely beyond your router" }
        }

        return @{ Level = "WARN"; Text = "Internet slow or unstable" }
    }

    if ($poor.Count -gt 0)
    {
        return @{ Level = "WARN"; Text = "$($poor -join ', ') slow or unstable, others OK: likely that service or its route" }
    }

    if ($global:dnsStats.Status -eq "SLOW")
    {
        return @{ Level = "WARN"; Text = "Internet OK, DNS slow: websites may be slow to start loading" }
    }

    return @{ Level = "OK"; Text = "All OK" }
}

function Update-Diagnosis
{
    param([datetime]$Now = (Get-Date))

    $new = Get-Diagnosis

    if ($null -ne $global:diagnosis.Since)
    {
        $global:diagnosisSeconds[$new.Text] =
            [double]$global:diagnosisSeconds[$new.Text] +
            ($Now - $global:diagnosis.Since).TotalSeconds
    }

    if ($new.Text -ne $global:diagnosis.Text)
    {
        Add-Event "DIAGNOSIS -> $($new.Text)"
    }

    $global:diagnosis = @{
        Text  = $new.Text
        Level = $new.Level
        Since = $Now
    }
}

function Get-DiagnosisSummary
{
    $totalSeconds = ($global:diagnosisSeconds.Values | Measure-Object -Sum).Sum

    foreach ($text in $global:diagnosisSeconds.Keys)
    {
        $seconds = $global:diagnosisSeconds[$text]
        $percent = 0

        if ($totalSeconds -gt 0)
        {
            $percent = [math]::Round($seconds / $totalSeconds * 100, 1)
        }

        [PSCustomObject]@{
            Diagnosis = $text
            Seconds   = [math]::Round($seconds)
            Percent   = $percent
        }
    }
}

# ============================================================
# FUNCTION : UPDATE HEALTH
# ============================================================

function Update-Health
{
    param(
        [hashtable]$Stats,
        [string]$TargetName
    )

    $Stats.HealthStatus = "STABLE"

    $lossValue = [double]($Stats.PacketLoss.Replace("%",""))

    $currentPing = 0

    if ($Stats.CurrentPing -ne "TIMEOUT" -and $Stats.CurrentPing -ne "-")
    {
        $currentPing = [double]($Stats.CurrentPing.Replace(" ms",""))
    }

    $currentJitter = 0

    if ($Stats.Jitter -ne "N/A")
    {
        $currentJitter = [double]($Stats.Jitter.Replace(" ms",""))
    }

    $warning  = $Config.AlertProfiles.WARNING
    $unstable = $Config.AlertProfiles.UNSTABLE
    $critical = $Config.AlertProfiles.CRITICAL

    if ($Stats.ConsecutiveFail -ge $critical.ConsecutiveFailures -or $lossValue -ge $critical.MinLossPct)
    {
        $Stats.HealthStatus = "CRITICAL"
    }
    elseif ($lossValue -ge $unstable.MinLossPct -or $currentJitter -ge $unstable.MinJitterMs -or $currentPing -ge $unstable.MinPingMs)
    {
        $Stats.HealthStatus = "UNSTABLE"
    }
    elseif ($lossValue -ge $warning.MinLossPct -or $currentJitter -ge $warning.MinJitterMs -or $currentPing -ge $warning.MinPingMs)
    {
        $Stats.HealthStatus = "WARNING"
    }

    if ($Stats.HealthStatus -ne $Stats.PreviousHealth)
    {
        Add-Event "$TargetName HEALTH -> $($Stats.HealthStatus) | Ping=$($Stats.CurrentPing) | Jitter=$($Stats.Jitter) | Loss=$($Stats.PacketLoss)"

        # Only on transition - not duplicated in Process-PingResult (that uses SampleHealthHistory).
        $Stats.HealthTransitionLog += $Stats.HealthStatus

        if ($Stats.HealthTransitionLog.Count -gt 20)
        {
            $Stats.HealthTransitionLog =
                $Stats.HealthTransitionLog[-20..-1]
        }

        $Stats.StateChanges++

        $Stats.PreviousHealth = $Stats.HealthStatus
    }
}

# ============================================================
# FUNCTION : UPDATE ALERT PROFILE
# ============================================================

function Update-AlertProfile
{
    param(
        [hashtable]$Stats,
        [string]$TargetName
    )

    switch ($Stats.HealthStatus)
    {
        "STABLE"
        {
            $Stats.AlertLevel = "NONE"
        }

        "WARNING"
        {
            $Stats.AlertLevel = "WARNING"
        }

        "UNSTABLE"
        {
            $Stats.AlertLevel = "UNSTABLE"
        }

        "CRITICAL"
        {
            $Stats.AlertLevel = "CRITICAL"
        }

        default
        {
            $Stats.AlertLevel = "NONE"
        }
    }

    if ($Stats.AlertLevel -ne $Stats.PreviousAlert)
    {
        Add-Event "$TargetName ALERT -> $($Stats.AlertLevel)"

        $alertProfile = $Config.AlertProfiles[$Stats.AlertLevel]

        if ($null -ne $alertProfile)
        {
            [console]::Beep($alertProfile.BeepFrequency, $alertProfile.BeepDuration)
        }

        $Stats.PreviousAlert = $Stats.AlertLevel
    }
}

# ============================================================
# FUNCTION : PROCESS PING RESULT
# ============================================================

function Process-PingResult
{
    param([hashtable]$Result)

    $name = $Result.Name
    $stats = $global:targetStats[$name]

    if ($Result.Success)
    {
        $time = [int]$Result.ResponseTime

        $stats.Status = "ONLINE"
        $stats.CurrentPing = "$time ms"

        $stats.SuccessCount++
        $stats.ConsecutiveFail = 0
        
        # ========================================================
        # OUTAGE RECOVERY TRACKING
        # ========================================================

        if ($stats.CurrentOutageStart -ne $null)
        {
            $recoverySec = [math]::Round(
                (
                    (Get-Date) - $stats.CurrentOutageStart
                ).TotalSeconds,
                2
            )

            $stats.TotalDowntimeSec += $recoverySec

            $stats.RecoveryTimes += $recoverySec

            if ($recoverySec -gt $stats.LongestOutageSec)
            {
                $stats.LongestOutageSec = $recoverySec
            }

            Add-Event `
            "$name RECOVERED | Outage=${recoverySec}s"

            $stats.CurrentOutageStart = $null
        }

        $stats.RecentPings += $time

        Add-SortedValue -List $stats.SortedPings -Value $time

        if ($time -gt $stats.WorstPing)
        {
            $stats.WorstPing = $time
        }

        if ($stats.RecentPings.Count -gt $rollingWindowSize)
        {
            $stats.RecentPings = $stats.RecentPings[-$rollingWindowSize..-1]
        }

        $avg = [math]::Round((($stats.RecentPings | Measure-Object -Average).Average),2)

        $stats.AveragePing = "$avg ms"

        $previousSpike = $stats.SpikeDetected
        $stats.SpikeDetected = "NO"

        if (
            $avg -gt 0 -and
            $time -ge ($avg * 2) -and
            ($time - $avg) -ge $Config.Monitoring.MinSpikeIncreaseMs
        )
        {
            $stats.SpikeDetected = "YES"

            if ($previousSpike -ne "YES")
            {
                Add-Event "$name SPIKE DETECTED | Ping=${time}ms | Avg=${avg}ms"
            }
        }

        if ($stats.PreviousPing -ne $null)
        {
            $jitter = [math]::Abs($time - $stats.PreviousPing)

            $stats.RecentJitters += $jitter

            if ($stats.RecentJitters.Count -gt $rollingWindowSize)
            {
                $stats.RecentJitters = $stats.RecentJitters[-$rollingWindowSize..-1]
            }

            $avgJitter = [math]::Round((($stats.RecentJitters | Measure-Object -Average).Average),2)

            $stats.Jitter = "$avgJitter ms"

            if ($avgJitter -gt $stats.WorstJitter)
            {
                $stats.WorstJitter = $avgJitter
            }
        }

        $stats.PreviousPing = $time
    }
    else
    {
        $stats.Status = "TIMEOUT"
        $stats.CurrentPing = "TIMEOUT"
        $stats.TimeoutCount++
        $stats.ConsecutiveFail++

        # ========================================================
        # START OUTAGE TIMER
        # ========================================================

        if ($stats.CurrentOutageStart -eq $null)
        {
            $stats.CurrentOutageStart = Get-Date
        }

        Add-Event "$name REQUEST TIMEOUT"
    }

    $totalPackets = $stats.SuccessCount + $stats.TimeoutCount

    if ($totalPackets -gt 0)
    {
        $sessionLoss = [math]::Round((($stats.TimeoutCount / $totalPackets) * 100),2)
        $stats.SessionLoss = "$sessionLoss%"
    }

    # Health uses recent loss, so a target can recover after an outage.
    $stats.RecentFailures += [int](-not $Result.Success)

    if ($stats.RecentFailures.Count -gt $Config.Monitoring.LossWindowSize)
    {
        $stats.RecentFailures =
            @($stats.RecentFailures | Select-Object -Last $Config.Monitoring.LossWindowSize)
    }

    $recentLoss = [math]::Round((($stats.RecentFailures | Measure-Object -Average).Average * 100),2)
    $stats.PacketLoss = "$recentLoss%"

    Update-Health -Stats $stats -TargetName $name
    Update-AlertProfile -Stats $stats -TargetName $name

    # ========================================================
    # TIME SERIES HISTORY ENGINE
    # ========================================================

    $currentTimestamp =
        Get-Date -Format "HH:mm:ss"

    $lossValue =
        [double](
            $stats.PacketLoss.Replace("%","")
        )

    if ($Result.Success)
    {
        $pingValue =
            [double](
                $stats.CurrentPing.Replace(" ms","")
            )

        if ($stats.Jitter -ne "N/A")
        {
            $jitterValue =
                [double](
                    $stats.Jitter.Replace(" ms","")
                )
        }
        else
        {
            $jitterValue = 0
        }

        $stats.PingHistory.Add($pingValue)
        $stats.JitterHistory.Add($jitterValue)
        $stats.LossHistory.Add($lossValue)
    }
    else
    {
        # Use $null — never 0 ms (that would look like perfect latency in charts/exports).
        $stats.PingHistory.Add($null)
        $stats.JitterHistory.Add($null)
        $stats.LossHistory.Add($lossValue)
    }

    $stats.SampleHealthHistory.Add($stats.HealthStatus)

    $stats.TimestampHistory.Add($currentTimestamp)
}

# ============================================================
# FUNCTION : RENDER EVENTS
# ============================================================

function Render-Events
{
    Write-Host ""
    Write-Host "Recent Events" -ForegroundColor Cyan
    Write-Host "--------------------------------------------------------------------------------------------------------------------------------"

    foreach ($event in $global:eventHistory)
    {
        if ($event -match "CRITICAL")
        {
            Write-Host $event -ForegroundColor Red
        }
        elseif ($event -match "UNSTABLE")
        {
            Write-Host $event -ForegroundColor DarkYellow
        }
        elseif ($event -match "WARNING")
        {
            Write-Host $event -ForegroundColor Yellow
        }
        elseif ($event -match "SPIKE")
        {
            Write-Host $event -ForegroundColor Magenta
        }
        elseif ($event -match "RECOVERED")
        {
            Write-Host $event -ForegroundColor Green
        }
        elseif ($event -match "TIMEOUT|FAILED|failing|not answering")
        {
            Write-Host $event -ForegroundColor Red
        }
        else
        {
            Write-Host $event -ForegroundColor Gray
        }
    }
}

# ============================================================
# FUNCTION : RENDER ANALYTICS
# ============================================================

function Render-Analytics
{
    Write-Host ""
    Write-Host "Analytics Summary" -ForegroundColor Cyan
    Write-Host "--------------------------------------------------------------------------------------------------------------------------------"

    foreach ($target in $monitoringTargets)
    {
        $stats = $global:targetStats[$target.Name]

        $totalPackets =
            $stats.SuccessCount +
            $stats.TimeoutCount

        $uptime = 100

        if ($totalPackets -gt 0)
        {
            $uptime = [math]::Round(
                ($stats.SuccessCount / $totalPackets) * 100,
                2
            )
        }

        $avgRecovery = 0

        if ($stats.RecoveryTimes.Count -gt 0)
        {
            $avgRecovery = [math]::Round(
                (
                    $stats.RecoveryTimes |
                    Measure-Object -Average
                ).Average,
                2
            )
        }

        # ====================================================
        # STABILITY TREND
        # ====================================================

        $trend = "STABLE"

        $changeRate = 0

        if ($totalPackets -gt 0)
        {
            $changeRate = [math]::Round(
                ($stats.StateChanges / $totalPackets) * 100,
                2
            )
        }

        if ($changeRate -ge 15)
        {
            $trend = "VOLATILE"
        }
        elseif ($changeRate -ge 5)
        {
            $trend = "FLUCTUATING"
        }

        Write-Host ""
        Write-Host ("Target               : {0}" -f $target.Name) -ForegroundColor Yellow
        Write-Host ("Host                 : {0}" -f $target.Host)

        Write-Host ("Uptime               : {0}%" -f $uptime)
        Write-Host ("Session Loss         : {0}" -f $stats.SessionLoss)
        Write-Host ("Total Downtime       : {0} sec" -f $stats.TotalDowntimeSec)
        Write-Host ("Longest Outage       : {0} sec" -f $stats.LongestOutageSec)

        Write-Host ("Average Recovery     : {0} sec" -f $avgRecovery)

        Write-Host ("Min / Max / P95 Ping : {0} / {1} / {2}" -f `
            (Format-Ms (Get-Percentile $stats.SortedPings 0)),
            (Format-Ms (Get-Percentile $stats.SortedPings 100)),
            (Format-Ms (Get-Percentile $stats.SortedPings 95)))
        Write-Host ("Worst Jitter         : {0} ms" -f $stats.WorstJitter)

        Write-Host ("State Changes        : {0}" -f $stats.StateChanges)

        Write-Host ("Stability Trend      : {0}" -f $trend)
    }

    if ($global:dnsStats.Server)
    {
        Write-Host ""
        Write-Host "DNS" -ForegroundColor Yellow
        Write-Host (Get-DnsSummaryText)
    }

    Write-Host ""
    Write-Host "Internet Speed" -ForegroundColor Yellow
    Write-Host (Get-SpeedSummaryText)

    Write-Host ""
    Write-Host "Diagnosis (share of session)" -ForegroundColor Yellow

    foreach ($item in Get-DiagnosisSummary)
    {
        Write-Host ("{0,6}%  {1}" -f $item.Percent, $item.Diagnosis)
    }

    Write-Host "--------------------------------------------------------------------------------------------------------------------------------"
}

# ============================================================
# FUNCTION : CALCULATE TARGET SCORES
# ============================================================

function Calculate-Rankings
{
    $rankingResults = @()

    foreach ($target in $monitoringTargets)
    {
        $stats = $global:targetStats[$target.Name]

        # ====================================================
        # UPTIME SCORE (40)
        # ====================================================

        $totalPackets =
            $stats.SuccessCount +
            $stats.TimeoutCount

        $uptime = 100

        if ($totalPackets -gt 0)
        {
            $uptime = (
                $stats.SuccessCount / $totalPackets
            ) * 100
        }

        $uptimeScore = ($uptime / 100) * 40

        # ====================================================
        # PACKET LOSS SCORE (20)
        # ====================================================

        $lossPct =
            [double](
                $stats.SessionLoss.Replace("%","")
            )

        $lossScore =
            [math]::Max(
                0,
                20 - ($lossPct * 2)
            )

        # ====================================================
        # JITTER SCORE (15)
        # ====================================================

        $jitterValue = 0

        if ($stats.WorstJitter -gt 0)
        {
            $jitterValue = $stats.WorstJitter
        }

        $jitterScore =
            [math]::Max(
                0,
                15 - ($jitterValue / 2)
            )

        # ====================================================
        # WORST PING SCORE (10)
        # ====================================================

        $worstPing = $stats.WorstPing

        $pingScore =
            [math]::Max(
                0,
                10 - ($worstPing / 50)
            )

        # ====================================================
        # RECOVERY SCORE (10)
        # ====================================================

        $avgRecovery = 0

        if ($stats.RecoveryTimes.Count -gt 0)
        {
            $avgRecovery =
                (
                    $stats.RecoveryTimes |
                    Measure-Object -Average
                ).Average
        }

        $recoveryScore =
            [math]::Max(
                0,
                10 - $avgRecovery
            )

        # ====================================================
        # STABILITY SCORE (5)
        # ====================================================

        $stabilityScore =
            [math]::Max(
                0,
                5 - ($stats.StateChanges * 0.5)
            )

        # ====================================================
        # FINAL SCORE
        # ====================================================

        $finalScore =
            [math]::Round(
                $uptimeScore +
                $lossScore +
                $jitterScore +
                $pingScore +
                $recoveryScore +
                $stabilityScore,
                2
            )

        $stats.RankingScore = $finalScore

        $rankingResults += [PSCustomObject]@{
            Target = $target.Name
            Score  = $finalScore
        }
    }

    # ========================================================
    # SORT & ASSIGN POSITIONS
    # ========================================================

    $sorted =
        $rankingResults |
        Sort-Object Score -Descending

    $position = 1

    foreach ($item in $sorted)
    {
        $global:targetStats[$item.Target].RankingPosition =
            $position

        $position++
    }
}

# ============================================================
# FUNCTION : RENDER RANKINGS
# ============================================================

function Render-Rankings
{
    Write-Host ""
    Write-Host "Target Rankings" -ForegroundColor Cyan
    Write-Host "--------------------------------------------------------------------------------------------------------------------------------"

    $rankedTargets =
        $monitoringTargets |
        Sort-Object {
            $global:targetStats[$_.Name].RankingScore
        } -Descending

    foreach ($target in $rankedTargets)
    {
        $stats = $global:targetStats[$target.Name]

        $line =
            "#{0} {1,-15} Score={2}/100" -f `
            $stats.RankingPosition,
            $target.Name,
            $stats.RankingScore

        if ($stats.RankingPosition -eq 1)
        {
            Write-Host $line -ForegroundColor Green
        }
        elseif ($stats.RankingPosition -eq 2)
        {
            Write-Host $line -ForegroundColor Yellow
        }
        else
        {
            Write-Host $line -ForegroundColor Gray
        }
    }

    Write-Host "--------------------------------------------------------------------------------------------------------------------------------"
}

# ============================================================
# FUNCTION : SAFE HTML / CHART ELEMENT ID
# ============================================================

function Get-SafeChartElementId
{
    param([string]$Name)

    return (
        $Name -replace '[^a-zA-Z0-9_]',
        '_'
    )
}

# ============================================================
# FUNCTION : RENDER DASHBOARD (HEADER)
# ============================================================

function Render-DashboardHeader
{
    param([datetime]$StartTime)

    Write-Host ""
    Write-Host "============================================================================================================" -ForegroundColor Cyan
    Write-Host "                                              BlameTheISP $appVersion"
    Write-Host "============================================================================================================" -ForegroundColor Cyan

    Write-Host ""
    Write-Host ("Started At      : {0}" -f $StartTime)
    $endTime = $StartTime.AddSeconds($durationSeconds)
    $remaining = $endTime - (Get-Date)

    if ($remaining -lt [timespan]::Zero)
    {
        $remaining = [timespan]::Zero
    }

    # Total hours, so runs longer than a day still read correctly.
    $remainingText = "{0:00}:{1:00}:{2:00}" -f [math]::Floor($remaining.TotalHours), $remaining.Minutes, $remaining.Seconds

    Write-Host ("Time Remaining  : {0} (ends {1})" -f $remainingText, $endTime)
    Write-Host ("Rolling Window  : Last {0} pings (loss: last {1})" -f $rollingWindowSize, $Config.Monitoring.LossWindowSize)
    Write-Host ("Log File        : {0}" -f $global:logFilePath)

    if ($ctrlCHandled)
    {
        Write-Host "Stop Early      : Press Ctrl+C (the report is still saved)"

        if ($sounds.Count -gt 0)
        {
            Write-Host "Sound           : Press M to turn on or off"
        }
    }

    Write-Host "Internet Speed  : $(Get-SpeedSummaryText)"

    $diagnosisColor = switch ($global:diagnosis.Level)
    {
        "OK"    { "Green" }
        "WARN"  { "Yellow" }
        "BAD"   { "Red" }
        default { "Gray" }
    }

    Write-Host ""
    Write-Host ("Diagnosis       : {0}" -f $global:diagnosis.Text) -ForegroundColor $diagnosisColor

    Write-Host ""
    Write-Host "--------------------------------------------------------------------------------------------------------------------------------"
}

# ============================================================
# FUNCTION : DNS SUMMARY TEXT
# ============================================================

function Get-DnsSummaryText
{
    $dns = $global:dnsStats

    return "DNS {0} : {1} {2} | Min {3} | Max {4} | P95 {5} | Failed {6} of {7}" -f `
        $dns.Server,
        $dns.Status,
        (Format-Ms $dns.CurrentMs),
        (Format-Ms (Get-Percentile $dns.SortedMs 0)),
        (Format-Ms (Get-Percentile $dns.SortedMs 100)),
        (Format-Ms (Get-Percentile $dns.SortedMs 95)),
        $dns.FailCount,
        ($dns.SuccessCount + $dns.FailCount)
}

# ============================================================
# FUNCTION : RENDER DASHBOARD (TARGET TABLE)
# ============================================================

function Render-DashboardTargetsTable
{
    $header = "{0,-12} {1,-9} {2,-9} {3,-8} {4,-10} {5,-8} {6,-8} {7,-8} {8,-9} {9,-7} {10,-10} {11,-9} {12,-5}" -f `
    "TARGET",
    "STATE",
    "HEALTH",
    "PING",
    "ROLL-AVG",
    "MIN",
    "MAX",
    "P95",
    "ROLL-JIT",
    "LOSS",
    "SESS-LOSS",
    "ALERT",
    "SPIKE"

    Write-Host $header -ForegroundColor Yellow

    Write-Host "--------------------------------------------------------------------------------------------------------------------------------"

    foreach ($target in $monitoringTargets)
    {
        $stats = $global:targetStats[$target.Name]

        $row = "{0,-12} {1,-9} {2,-9} {3,-8} {4,-10} {5,-8} {6,-8} {7,-8} {8,-9} {9,-7} {10,-10} {11,-9} {12,-5}" -f `
        $target.Name,
        $stats.Status,
        $stats.HealthStatus,
        $stats.CurrentPing,
        $stats.AveragePing,
        (Format-Ms (Get-Percentile $stats.SortedPings 0)),
        (Format-Ms (Get-Percentile $stats.SortedPings 100)),
        (Format-Ms (Get-Percentile $stats.SortedPings 95)),
        $stats.Jitter,
        $stats.PacketLoss,
        $stats.SessionLoss,
        $stats.AlertLevel,
        $stats.SpikeDetected

        switch ($stats.AlertLevel)
        {
            "CRITICAL" { Write-Host $row -ForegroundColor Red }
            "UNSTABLE" { Write-Host $row -ForegroundColor DarkYellow }
            "WARNING"  { Write-Host $row -ForegroundColor Yellow }
            default
            {
                if ($stats.SpikeDetected -eq "YES")
                {
                    Write-Host $row -ForegroundColor Magenta
                }
                else
                {
                    Write-Host $row -ForegroundColor Green
                }
            }
        }
    }

    Write-Host "--------------------------------------------------------------------------------------------------------------------------------"

    if ($global:dnsStats.Server)
    {
        $dnsColor = switch ($global:dnsStats.Status)
        {
            "OK"     { "Green" }
            "SLOW"   { "Yellow" }
            "FAILED" { "Red" }
            default  { "Gray" }
        }

        Write-Host (Get-DnsSummaryText) -ForegroundColor $dnsColor
    }

    Write-Host "  MIN / MAX / P95 cover the whole session. P95: 95% of pings were this fast or faster." -ForegroundColor DarkGray
}

# ============================================================
# FUNCTION : RENDER DASHBOARD
# ============================================================

function Render-Dashboard
{
    param([datetime]$StartTime)

    if ($modernUi)
    {
        Render-ModernDashboard -StartTime $StartTime
        return
    }

    Clear-Host

    Render-DashboardHeader -StartTime $StartTime

    Render-DashboardTargetsTable

    Render-Events
}

# ============================================================
# FUNCTION : EXPORT CSV / JSON
# ============================================================

function Export-MonitorData
{
    param(
        [datetime]$StartTime,
        [datetime]$EndTime
    )

    $durationMin =
        [math]::Round(
            ($EndTime - $StartTime).TotalMinutes,
            4
        )

    $csvRows = foreach ($target in $monitoringTargets)
    {
        $stats = $global:targetStats[$target.Name]

        $n = $stats.TimestampHistory.Count

        for ($i = 0; $i -lt $n; $i++)
        {
            [PSCustomObject]@{
                Timestamp  = $stats.TimestampHistory[$i]
                Target     = $target.Name
                Host       = $target.Host
                PingMs     = $stats.PingHistory[$i]
                JitterMs   = $stats.JitterHistory[$i]
                LossPct    = $stats.LossHistory[$i]
                Health     = $stats.SampleHealthHistory[$i]
            }
        }
    }

    $result = @{
        CsvPath  = $null
        JsonPath = $null
    }

    if ($Config.Export.EnableCsv)
    {
        $csvRows |
        Export-Csv `
            -Path $global:csvExportPath `
            -NoTypeInformation `
            -Encoding UTF8

        Write-Log "CSV export: $($global:csvExportPath)"

        $result.CsvPath = $global:csvExportPath
    }

    if ($Config.Export.EnableJson)
    {
        $targetPayloads = @()

        foreach ($target in $monitoringTargets)
        {
            $stats = $global:targetStats[$target.Name]

            $series = @(for ($i = 0; $i -lt $stats.TimestampHistory.Count; $i++)
            {
                [ordered]@{
                    Timestamp = $stats.TimestampHistory[$i]
                    PingMs    = $stats.PingHistory[$i]
                    JitterMs  = $stats.JitterHistory[$i]
                    LossPct   = $stats.LossHistory[$i]
                    Health    = $stats.SampleHealthHistory[$i]
                }
            })

            $targetPayloads += [ordered]@{
                Name    = $target.Name
                Host    = $target.Host
                Summary = [ordered]@{
                    HealthStatus     = $stats.HealthStatus
                    RankingScore     = $stats.RankingScore
                    RankingPosition  = $stats.RankingPosition
                    SuccessCount     = $stats.SuccessCount
                    TimeoutCount     = $stats.TimeoutCount
                    PacketLoss       = $stats.SessionLoss
                    RecentPacketLoss = $stats.PacketLoss
                    WorstPing        = $stats.WorstPing
                    MinPing          = Get-Percentile $stats.SortedPings 0
                    P95Ping          = Get-Percentile $stats.SortedPings 95
                    WorstJitter      = $stats.WorstJitter
                    TotalDowntimeSec = $stats.TotalDowntimeSec
                }
                Series = $series
            }
        }

        $doc = [ordered]@{
            Session = [ordered]@{
                StartedUtc  = $StartTime.ToUniversalTime().ToString('o')
                EndedUtc    = $EndTime.ToUniversalTime().ToString('o')
                DurationMin = $durationMin
            }
            SpeedTest = [ordered]@{
                Status       = $global:speedTest.Status
                DownloadMbps = $global:speedTest.DownloadMbps
                UploadMbps   = $global:speedTest.UploadMbps
            }
            Diagnosis = @(Get-DiagnosisSummary)
            Dns = [ordered]@{
                Server       = $global:dnsStats.Server
                SuccessCount = $global:dnsStats.SuccessCount
                FailCount    = $global:dnsStats.FailCount
                MinMs        = Get-Percentile $global:dnsStats.SortedMs 0
                MaxMs        = Get-Percentile $global:dnsStats.SortedMs 100
                P95Ms        = Get-Percentile $global:dnsStats.SortedMs 95
            }
            Targets = $targetPayloads
            Events  = $global:eventLog.ToArray()
        }

        $doc |
        ConvertTo-Json -Depth 12 |
        Set-Content `
            -Path $global:jsonExportPath `
            -Encoding UTF8

        Write-Log "JSON export: $($global:jsonExportPath)"

        $result.JsonPath = $global:jsonExportPath
    }

    return $result
}

# ============================================================
# FUNCTION : GENERATE HTML REPORT
# ============================================================

function Generate-HtmlReport
{
    param(
        [datetime]$StartTime,
        [datetime]$EndTime
    )

    $duration =
        [math]::Round(
            ($EndTime - $StartTime).TotalMinutes,
            2
        )

    $generatedAtMarker = Get-Date

    $cardsHtml = ""

    foreach ($target in $monitoringTargets)
    {
        $stats = $global:targetStats[$target.Name]

        $healthColor = "#00ff88"

        switch ($stats.HealthStatus)
        {
            "WARNING"  { $healthColor = "#ffd166" }
            "UNSTABLE" { $healthColor = "#ff8c42" }
            "CRITICAL" { $healthColor = "#ff4d6d" }
        }

        $cardsHtml += @"
<div class='card'>
    <h2>$($target.Name)</h2>

    <div class='metric'>
        Host:
        <span>$($target.Host)</span>
    </div>

    <div class='metric'>
        Health:
        <span style='color:$healthColor'>
            $($stats.HealthStatus)
        </span>
    </div>

    <div class='metric'>
        Ping:
        <span>$($stats.CurrentPing)</span>
    </div>

    <div class='metric'>
        Avg Ping:
        <span>$($stats.AveragePing)</span>
    </div>

    <div class='metric'>
        Min / Max / P95:
        <span>$(Format-Ms (Get-Percentile $stats.SortedPings 0)) / $(Format-Ms (Get-Percentile $stats.SortedPings 100)) / $(Format-Ms (Get-Percentile $stats.SortedPings 95))</span>
    </div>

    <div class='metric'>
        Jitter:
        <span>$($stats.Jitter)</span>
    </div>

    <div class='metric'>
        Recent Loss:
        <span>$($stats.PacketLoss)</span>
    </div>

    <div class='metric'>
        Session Loss:
        <span>$($stats.SessionLoss)</span>
    </div>

    <div class='metric'>
        Alert:
        <span>$($stats.AlertLevel)</span>
    </div>

    <div class='metric'>
        Ranking Score:
        <span>$($stats.RankingScore)/100</span>
    </div>
</div>
"@
    }

    if ($global:dnsStats.Server)
    {
        $dns = $global:dnsStats

        $cardsHtml += @"
<div class='card'>
    <h2>DNS</h2>

    <div class='metric'>
        Server:
        <span>$($dns.Server)</span>
    </div>

    <div class='metric'>
        Last Lookup:
        <span>$($dns.Status) $(Format-Ms $dns.CurrentMs)</span>
    </div>

    <div class='metric'>
        Min / Max / P95:
        <span>$(Format-Ms (Get-Percentile $dns.SortedMs 0)) / $(Format-Ms (Get-Percentile $dns.SortedMs 100)) / $(Format-Ms (Get-Percentile $dns.SortedMs 95))</span>
    </div>

    <div class='metric'>
        Failed Lookups:
        <span>$($dns.FailCount) of $($dns.SuccessCount + $dns.FailCount)</span>
    </div>
</div>
"@
    }

    if ($global:speedTest.Status -ne "NONE")
    {
        $speed = $global:speedTest

        $cardsHtml += @"
<div class='card'>
    <h2>Internet Speed</h2>

    <div class='metric'>
        Download:
        <span>$(Format-Mbps $speed.DownloadMbps)</span>
    </div>

    <div class='metric'>
        Upload:
        <span>$(Format-Mbps $speed.UploadMbps)</span>
    </div>

    <div class='metric'>
        Tested At:
        <span>$($speed.TestedAt.ToString("HH:mm:ss"))</span>
    </div>
</div>
"@
    }

    $diagnosisHtml = ""

    foreach ($item in Get-DiagnosisSummary)
    {
        $diagnosisHtml += @"
<tr>
    <td>$($item.Diagnosis)</td>
    <td>$([timespan]::FromSeconds($item.Seconds))</td>
    <td>$($item.Percent)%</td>
</tr>
"@
    }

    $eventsHtml = ""

    foreach ($event in $global:eventLog)
    {
        $eventColor = "#d1d5db"

        if ($event -match "TIMEOUT|FAILED|failing|not answering")
        {
            $eventColor = "#ff4d6d"
        }
        elseif ($event -match "WARNING")
        {
            $eventColor = "#ffd166"
        }
        elseif ($event -match "UNSTABLE")
        {
            $eventColor = "#ff8c42"
        }
        elseif ($event -match "CRITICAL")
        {
            $eventColor = "#ff0033"
        }
        elseif ($event -match "RECOVERED")
        {
            $eventColor = "#00ff88"
        }
        elseif ($event -match "SPIKE")
        {
            $eventColor = "#ff00ff"
        }

        $eventsHtml += @"
<tr>
    <td style='color:$eventColor'>
        $event
    </td>
</tr>
"@
    }

    $rankingHtml = ""

    $rankedTargets =
        $monitoringTargets |
        Sort-Object {
            $global:targetStats[$_.Name].RankingScore
        } -Descending

    foreach ($target in $rankedTargets)
    {
        $stats = $global:targetStats[$target.Name]

        $rankingHtml += @"
<tr>
    <td>#$($stats.RankingPosition)</td>
    <td>$($target.Name)</td>
    <td>$($target.Host)</td>
    <td>$($stats.RankingScore)/100</td>
    <td>$($stats.HealthStatus)</td>
</tr>
"@
    }

    $chartEngineVersion = "4.4.1"

    $chartCdn =
        "https://cdn.jsdelivr.net/npm/chart.js@$chartEngineVersion/dist/chart.umd.min.js"

    $chartsBlockHtml = ""

    $chartInitLines = @()

    foreach ($target in $monitoringTargets)
    {
        $stats = $global:targetStats[$target.Name]

        $cid =
            Get-SafeChartElementId `
                -Name $target.Name

        $labelsJson =
            ConvertTo-Json -Compress -InputObject $stats.TimestampHistory.ToArray()

        $pingJson =
            ConvertTo-Json -Compress -InputObject $stats.PingHistory.ToArray()

        $jitterJson =
            ConvertTo-Json -Compress -InputObject $stats.JitterHistory.ToArray()

        $lossJson =
            ConvertTo-Json -Compress -InputObject $stats.LossHistory.ToArray()

        $chartsBlockHtml += @"
<div class='chart-wrap'>
    <h3>$($target.Name) <span class='host-label'>$($target.Host)</span></h3>
    <div class='chart-canvas-box'>
        <canvas id='chart_$cid'></canvas>
    </div>
</div>
"@

        $chartInitLines += (
            'try { createTargetChart(' +
            "'chart_" + $cid + "', " +
            $labelsJson + ', ' +
            $pingJson + ', ' +
            $jitterJson + ', ' +
            $lossJson +
            '); } catch (e) { console.error(e); }'
        )
    }

    $chartInitJs = $chartInitLines -join "`n"

    $chartStaticJs = @'
function createTargetChart(canvasId, labels, pingData, jitterData, lossData)
{
    const el = document.getElementById(canvasId);

    if (!el)
    {
        return;
    }

    const norm = function (a)
    {
        return (a || []).map(function (v)
        {
            if (v === null || v === undefined || v === "")
            {
                return null;
            }

            return Number(v);
        });
    };

    new Chart(el, {
        type: "line",
        data: {
            labels: labels || [],
            datasets: [
                {
                    label: "Ping (ms)",
                    data: norm(pingData),
                    borderColor: "#00e5ff",
                    backgroundColor: "rgba(0,229,255,0.06)",
                    tension: 0.2,
                    spanGaps: false,
                    yAxisID: "y"
                },
                {
                    label: "Jitter (ms)",
                    data: norm(jitterData),
                    borderColor: "#ffd166",
                    backgroundColor: "rgba(255,209,102,0.05)",
                    tension: 0.2,
                    spanGaps: false,
                    yAxisID: "y"
                },
                {
                    label: "Recent loss %",
                    data: norm(lossData),
                    borderColor: "#ff4d6d",
                    backgroundColor: "rgba(255,77,109,0.05)",
                    tension: 0.15,
                    spanGaps: false,
                    yAxisID: "y1"
                }
            ]
        },
        options: {
            responsive: true,
            maintainAspectRatio: false,
            elements: {
                point: {
                    radius: (labels || []).length > 300 ? 0 : 3
                }
            },
            interaction: {
                mode: "index",
                intersect: false
            },
            plugins: {
                legend: {
                    labels: {
                        color: "#d1d5db"
                    }
                }
            },
            scales: {
                x: {
                    ticks: {
                        color: "#9ca3af",
                        maxTicksLimit: 14
                    },
                    grid: {
                        color: "#2c3242"
                    }
                },
                y: {
                    position: "left",
                    ticks: {
                        color: "#9ca3af"
                    },
                    grid: {
                        color: "#2c3242"
                    },
                    title: {
                        display: true,
                        text: "Latency (ms)",
                        color: "#9ca3af"
                    }
                },
                y1: {
                    position: "right",
                    ticks: {
                        color: "#9ca3af"
                    },
                    grid: {
                        drawOnChartArea: false
                    },
                    title: {
                        display: true,
                        text: "Loss %",
                        color: "#9ca3af"
                    }
                }
            }
        }
    });
}

'@

    $reportDir = Split-Path -Parent $global:htmlReportPath

    $chartBundleSource =
        Join-Path $PSScriptRoot $Config.Html.ChartJsBundleRelativePath

    $chartBundleFileName = "chart.umd.min.js"

    $chartBundleDest =
        Join-Path $reportDir $chartBundleFileName

    if (Test-Path -LiteralPath $chartBundleSource)
    {
        Copy-Item `
            -LiteralPath $chartBundleSource `
            -Destination $chartBundleDest `
            -Force

        $chartScriptSrc = $chartBundleFileName

        $chartLoadBlurb =
            ""
    }
    else
    {
        $chartScriptSrc = $chartCdn

        $chartLoadBlurb =
            "The charts need an internet connection, because <code>$($Config.Html.ChartJsBundleRelativePath)</code> was not found."
    }

    $html = @"
<!DOCTYPE html>

<html>

<head>

<title>BlameTheISP Report</title>

<style>

body
{
    background:#0f1117;
    color:#d1d5db;
    font-family:Consolas;
    padding:20px;
}

h1
{
    color:#00e5ff;
    border-bottom:2px solid #00e5ff;
    padding-bottom:10px;
}

h2
{
    color:#00e5ff;
}

.card-container
{
    display:flex;
    flex-wrap:wrap;
    gap:20px;
}

.card
{
    background:#1a1d29;
    border:1px solid #2c3242;
    border-radius:10px;
    padding:20px;
    width:320px;
}

.metric
{
    margin-top:10px;
}

.metric span
{
    color:white;
    font-weight:bold;
}

table
{
    width:100%;
    border-collapse:collapse;
    margin-top:20px;
}

th
{
    background:#00e5ff;
    color:black;
    padding:12px;
    text-align:left;
}

td
{
    padding:12px;
    border-bottom:1px solid #2c3242;
}

tr:hover
{
    background:#1f2433;
}

.section
{
    margin-top:40px;
}

.chart-note
{
    color:#6b7280;
    font-size:0.9em;
    margin:0 0 16px;
    max-width:900px;
}

.chart-wrap
{
    margin-top:24px;
    background:#1a1d29;
    border:1px solid #2c3242;
    border-radius:10px;
    padding:16px 20px 20px;
}

.chart-wrap h3
{
    margin:0 0 12px;
    color:#00e5ff;
    font-size:1.05em;
}

.host-label
{
    color:#6b7280;
    font-size:0.85em;
    font-weight:normal;
}

.chart-canvas-box
{
    position:relative;
    height:320px;
    width:100%;
}

</style>

</head>

<body>

<h1>BlameTheISP Report</h1>

<div>
    <strong>Generated At:</strong> $generatedAtMarker
</div>

<div>
    <strong>Monitoring Started:</strong> $StartTime
</div>

<div>
    <strong>Monitoring Ended:</strong> $EndTime
</div>

<div>
    <strong>Duration:</strong> $duration minutes
</div>

<div class='section'>
    <h2>Diagnosis</h2>

    <table>

        <tr>
            <th>Diagnosis</th>
            <th>Time</th>
            <th>Share of session</th>
        </tr>

        $diagnosisHtml

    </table>
</div>

<div class='section'>
    <h2>Target Analytics</h2>

    <div class='card-container'>
        $cardsHtml
    </div>
</div>

<div class='section'>
    <h2>Ping History</h2>

    <p class='chart-note'>
        Ping and jitter use the left axis (milliseconds). Packet loss over the last $($Config.Monitoring.LossWindowSize) pings uses the right axis (percent).
        $chartLoadBlurb
    </p>

    $chartsBlockHtml
</div>

<div class='section'>
    <h2>Target Rankings</h2>

    <table>

        <tr>
            <th>Rank</th>
            <th>Target</th>
            <th>Host</th>
            <th>Score</th>
            <th>Health</th>
        </tr>

        $rankingHtml

    </table>
</div>

<div class='section'>
    <h2>Event Timeline</h2>

    <table>

        <tr>
            <th>Events</th>
        </tr>

        $eventsHtml

    </table>
</div>

<script src='$chartScriptSrc'></script>

<script>
$chartStaticJs
$chartInitJs
</script>

</body>

</html>
"@

    Set-Content `
        -Path $global:htmlReportPath `
        -Value $html `
        -Encoding UTF8

    return $global:htmlReportPath
}

# ============================================================
# FUNCTION : OPEN HTML REPORT
# ============================================================

function Open-HtmlReport
{
    param([string]$Path)

    try
    {
        Start-Process $Path -ErrorAction Stop
        return
    }
    catch
    {
        # The app set for .html files may be missing: use the default web browser instead.
    }

    try
    {
        $browserExe = "msedge.exe"

        $userChoice =
            Get-ItemProperty `
                -Path "HKCU:\Software\Microsoft\Windows\Shell\Associations\UrlAssociations\https\UserChoice" `
                -ErrorAction SilentlyContinue

        if ($userChoice.ProgId)
        {
            $openCommand =
                (
                    Get-ItemProperty `
                        -LiteralPath "Registry::HKEY_CLASSES_ROOT\$($userChoice.ProgId)\shell\open\command" `
                        -ErrorAction SilentlyContinue
                ).'(default)'

            if ($openCommand -match '^"([^"]+\.exe)"' -and (Test-Path -LiteralPath $Matches[1]))
            {
                $browserExe = $Matches[1]
            }
        }

        # A file:// address has no spaces, so it is safe as a single argument.
        Start-Process $browserExe -ArgumentList ([uri]$Path).AbsoluteUri -ErrorAction Stop
    }
    catch
    {
        Write-Host "Could not open the report automatically. Open the file above in a browser." -ForegroundColor Yellow
    }
}

# ============================================================
# INITIALIZE
# ============================================================

if ($Config.Monitoring.IncludeRouter -or $Config.Dns.Enabled)
{
    $networkPath = Get-NetworkPath

    if ($Config.Monitoring.IncludeRouter -and $networkPath.Router)
    {
        $monitoringTargets = @(
            @{
                Name     = "Router"
                Host     = $networkPath.Router
                IsRouter = $true
            }
        ) + $monitoringTargets
    }

    if ($Config.Dns.Enabled)
    {
        $global:dnsStats.Server = $networkPath.DnsServer
    }
}

$dnsTimer = $null

if ($soundOn)
{
    try
    {
        Initialize-Sounds
    }
    catch
    {
        $soundOn = $false
        Write-ErrorLog -Context "Sound Setup" -Exception $_
    }
}

Initialize-Targets

# Read Ctrl+C as a key press, so stopping early still saves the report.
$stopRequested = $false
$ctrlCHandled = $false

try
{
    [Console]::TreatControlCAsInput = $true
    $ctrlCHandled = $true
}
catch
{
    # No interactive console (e.g. redirected input): Ctrl+C keeps its default behavior.
}

function Test-StopKey
{
    while ($ctrlCHandled -and [Console]::KeyAvailable)
    {
        $key = [Console]::ReadKey($true)

        if ($key.Key -eq 'C' -and ($key.Modifiers -band [ConsoleModifiers]::Control))
        {
            return $true
        }

        if ($key.Key -eq 'M')
        {
            $script:soundOn = -not $script:soundOn
        }

        if ($key.Key -eq 'S')
        {
            $script:speedTestRequested = $true
        }
    }

    return $false
}

$startTime = Get-Date

# ============================================================
# MAIN LOOP - PARALLEL RUNSPACES
# ============================================================

try
{

if ($modernUi)
{
    # Use a separate screen and hide the cursor; both are undone in the finally block.
    Write-Host "${esc}[?1049h${esc}[?25l" -NoNewline
}

if ($Config.SpeedTest.Enabled)
{
    Invoke-SpeedTest -StartTime (Get-Date)

    # The monitoring time starts after the test.
    $startTime = Get-Date
}

while (-not $stopRequested -and ((Get-Date) - $startTime).TotalSeconds -lt $durationSeconds)
{
    if ($speedTestRequested)
    {
        Invoke-SpeedTest -StartTime $startTime

        if ($stopRequested)
        {
            break
        }
    }

    $runspaces = @()

    foreach ($target in $monitoringTargets)
    {
        $powershell = [powershell]::Create()

        $null = $powershell.AddScript({

            param($Target)

            try
            {
                $ping = Test-Connection -ComputerName $Target.Host -Count 1 -ErrorAction Stop

                if ($ping.PSObject.Properties['Latency'])
                {
                    # PowerShell 7+: failures may be reported via Status instead of an error.
                    if ($ping.Status -ne 'Success')
                    {
                        throw "Ping failed: $($ping.Status)"
                    }

                    $responseTime = $ping.Latency
                }
                else
                {
                    # Windows PowerShell 5.1
                    $responseTime = $ping.ResponseTime
                }

                return @{
                    Name         = $Target.Name
                    Success      = $true
                    ResponseTime = $responseTime
                }
            }
            catch
            {
                return @{
                    Name    = $Target.Name
                    Success = $false
                }
            }

        }).AddArgument($target)

        $handle = $powershell.BeginInvoke()

        $runspaces += @{
            PowerShell = $powershell
            Handle     = $handle
        }
    }

    # DNS runs alongside the pings, but less often.
    $dnsPowerShell = $null

    if (
        $global:dnsStats.Server -and
        ($null -eq $dnsTimer -or $dnsTimer.Elapsed.TotalSeconds -ge $Config.Dns.IntervalSeconds)
    )
    {
        $dnsTimer = [System.Diagnostics.Stopwatch]::StartNew()

        $dnsPowerShell = [powershell]::Create()

        $null = $dnsPowerShell.
            AddScript($dnsQueryScript).
            AddArgument($global:dnsStats.Server).
            AddArgument($Config.Dns.TestName).
            AddArgument($Config.Dns.TimeoutMs)

        $dnsHandle = $dnsPowerShell.BeginInvoke()
    }

    foreach ($runspace in $runspaces)
    {
        try
        {
            $results = $runspace.PowerShell.EndInvoke($runspace.Handle)

            foreach ($result in $results)
            {
                $processedResult = @{
                    Name         = $result.Name
                    Success      = $result.Success
                    ResponseTime = $result.ResponseTime
                }

                Process-PingResult -Result $processedResult
            }
        }
        catch
        {
            Write-ErrorLog -Context "Runspace Result Processing" -Exception $_
        }
        finally
        {
            $runspace.PowerShell.Dispose()
        }
    }

    if ($dnsPowerShell)
    {
        try
        {
            foreach ($result in $dnsPowerShell.EndInvoke($dnsHandle))
            {
                Process-DnsResult -Result @{ Success = $result.Success; Ms = $result.Ms }
            }
        }
        catch
        {
            Write-ErrorLog -Context "DNS Result Processing" -Exception $_
        }
        finally
        {
            $dnsPowerShell.Dispose()
        }
    }

    Update-Diagnosis

    Play-CheckSound

    try
    {
        Render-Dashboard -StartTime $startTime
    }
    catch
    {
        Write-ErrorLog -Context "Dashboard Rendering" -Exception $_
    }

    $refreshTimer = [System.Diagnostics.Stopwatch]::StartNew()

    do
    {
        $stopRequested = Test-StopKey

        if (-not $stopRequested)
        {
            Start-Sleep -Milliseconds 100
        }
    }
    while (-not $stopRequested -and $refreshTimer.Elapsed.TotalSeconds -lt $dashboardRefresh)
}

}
finally
{
    if ($modernUi)
    {
        Write-Host "${esc}[?25h${esc}[?1049l" -NoNewline
    }

    if ($ctrlCHandled)
    {
        [Console]::TreatControlCAsInput = $false
    }
}

if ($stopRequested)
{
    Write-Host ""
    Write-Host "Stopping early - saving the report..." -ForegroundColor Yellow
    Write-Log "Stopped early by user (Ctrl+C)."
}

# ============================================================
# CLOSE ACTIVE OUTAGES
# ============================================================

foreach ($target in $monitoringTargets)
{
    $stats = $global:targetStats[$target.Name]

    if ($stats.CurrentOutageStart -ne $null)
    {
        $finalOutage = [math]::Round(
            (
                (Get-Date) - $stats.CurrentOutageStart
            ).TotalSeconds,
            2
        )

        $stats.TotalDowntimeSec += $finalOutage

        if ($finalOutage -gt $stats.LongestOutageSec)
        {
            $stats.LongestOutageSec = $finalOutage
        }

        Add-Event "$($target.Name) OUTAGE ACTIVE AT SHUTDOWN | Duration=${finalOutage}s"
    }
}

# ============================================================
# FINAL
# ============================================================

Write-Log "Monitoring session completed."

Calculate-Rankings

if ($modernUi)
{
    Render-ModernSummary
}
else
{
    Render-Analytics

    Render-Rankings
}

$sessionEnd = Get-Date

$generatedHtml =
    Generate-HtmlReport `
        -StartTime $startTime `
        -EndTime $sessionEnd

$exportPaths =
    Export-MonitorData `
        -StartTime $startTime `
        -EndTime $sessionEnd

Write-Host ""
Write-Host "Monitoring Completed." -ForegroundColor Cyan
Write-Host ("Log File Saved : {0}" -f $global:logFilePath) -ForegroundColor Green

Write-Host ("HTML Report Saved : {0}" -f $generatedHtml) -ForegroundColor Cyan

if ($exportPaths.CsvPath)
{
    Write-Host ("CSV Export Saved  : {0}" -f $exportPaths.CsvPath) -ForegroundColor Green
}

if ($exportPaths.JsonPath)
{
    Write-Host ("JSON Export Saved : {0}" -f $exportPaths.JsonPath) -ForegroundColor Green
}

if ($Config.Html.AutoOpenReport)
{
    Open-HtmlReport -Path $generatedHtml
}

Read-Host "Press ENTER to exit"