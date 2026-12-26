<#
.SYNOPSIS
    Real-time network monitor that shows where a connection problem is.

.DESCRIPTION
    Pings your router and internet targets, checks DNS, and shows a live dashboard
    with a plain-language diagnosis. Saves a log and an HTML report with charts.

    Works in Windows PowerShell 5.1 and PowerShell 7+ on Windows.
    Settings are in the CENTRAL CONFIGURATION section of this script.

.PARAMETER Minutes
    How long to monitor, in whole minutes. Skips the start-up prompt.

.EXAMPLE
    .\PingMonitorRealtime.ps1

    Asks for a duration, and starts with the default if nothing is entered.

.EXAMPLE
    .\PingMonitorRealtime.ps1 -Minutes 30

    Monitors for 30 minutes without asking.

.NOTES
    Version : 1.0.0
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
        SpeedWindowSize  = 10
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

    AsciiGraph = @{
        Width            = 52
        Height           = 6
        PaddingFraction  = 0.08
        MinScaleSpanMs   = 1.0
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

$speedWindowSize =
    $Config.Monitoring.SpeedWindowSize

    Write-Host ""
    Write-Host "============================================================" -ForegroundColor Cyan
    Write-Host "            NETWORK MONITOR INITIALIZATION" -ForegroundColor Cyan
    Write-Host "============================================================" -ForegroundColor Cyan
    Write-Host ""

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

            RecentDownloadSpeeds = @()
            RecentUploadSpeeds   = @()

            CurrentDownloadSpeed = "-"
            CurrentUploadSpeed   = "-"

            CurrentDownloadMbps  = $null
            CurrentUploadMbps    = $null

            AverageDownloadSpeed = "-"
            AverageUploadSpeed   = "-"

            PeakDownloadSpeed    = 0
            PeakUploadSpeed      = 0

            LowestDownloadSpeed  = 999999
            LowestUploadSpeed    = 999999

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

            DownloadHistory    = [System.Collections.Generic.List[object]]::new()
            UploadHistory      = [System.Collections.Generic.List[object]]::new()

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
# FUNCTION : UPDATE THROUGHPUT
# ============================================================

function Update-Throughput
{
    param(
        [hashtable]$Stats,
        [int]$PingMs
    )

    # ========================================================
    # LATENCY-DERIVED THROUGHPUT ESTIMATE (NOT a speed test)
    # ========================================================
    # Formula below is a rough visual proxy only. Real throughput requires
    # byte transfers (HTTP/iPerf/etc.). Treat DOWN/UP as "Est." everywhere.

    # A reply under 1 ms is reported as 0, which has no meaningful estimate.
    if ($PingMs -le 0)
    {
        $Stats.CurrentDownloadSpeed = "-"
        $Stats.CurrentUploadSpeed   = "-"
        $Stats.CurrentDownloadMbps  = $null
        $Stats.CurrentUploadMbps    = $null

        return
    }

    $downloadMbps =
        [math]::Round(
            1000 / $PingMs * 1.8,
            2
        )

    $uploadMbps =
        [math]::Round(
            $downloadMbps * 0.28,
            2
        )

    # ========================================================
    # UNIT FORMATTER
    # ========================================================

    function Format-Speed
    {
        param([double]$Value)

        if ($Value -lt 1)
        {
            return "$([math]::Round($Value * 1024,2)) Kbps"
        }

        return "$Value Mbps"
    }

    # ========================================================
    # STORE CURRENT
    # ========================================================

    $Stats.CurrentDownloadSpeed =
        Format-Speed $downloadMbps

    $Stats.CurrentUploadSpeed =
        Format-Speed $uploadMbps

    $Stats.CurrentDownloadMbps = $downloadMbps
    $Stats.CurrentUploadMbps   = $uploadMbps

    # ========================================================
    # STORE HISTORY
    # ========================================================

    $Stats.RecentDownloadSpeeds += $downloadMbps
    $Stats.RecentUploadSpeeds += $uploadMbps

    if ($Stats.RecentDownloadSpeeds.Count -gt $Config.Monitoring.SpeedWindowSize)
    {
        $Stats.RecentDownloadSpeeds =
            $Stats.RecentDownloadSpeeds[
                -$Config.Monitoring.SpeedWindowSize..-1
            ]
    }

    if ($Stats.RecentUploadSpeeds.Count -gt $Config.Monitoring.SpeedWindowSize)
    {
        $Stats.RecentUploadSpeeds =
            $Stats.RecentUploadSpeeds[
                -$Config.Monitoring.SpeedWindowSize..-1
            ]
    }

    # ========================================================
    # AVERAGES
    # ========================================================

    $avgDown =
        [math]::Round(
            (
                $Stats.RecentDownloadSpeeds |
                Measure-Object -Average
            ).Average,
            2
        )

    $avgUp =
        [math]::Round(
            (
                $Stats.RecentUploadSpeeds |
                Measure-Object -Average
            ).Average,
            2
        )

    $Stats.AverageDownloadSpeed =
        Format-Speed $avgDown

    $Stats.AverageUploadSpeed =
        Format-Speed $avgUp

    # ========================================================
    # PEAKS
    # ========================================================

    if ($downloadMbps -gt $Stats.PeakDownloadSpeed)
    {
        $Stats.PeakDownloadSpeed = $downloadMbps
    }

    if ($uploadMbps -gt $Stats.PeakUploadSpeed)
    {
        $Stats.PeakUploadSpeed = $uploadMbps
    }

    # ========================================================
    # LOWEST
    # ========================================================

    if ($downloadMbps -lt $Stats.LowestDownloadSpeed)
    {
        $Stats.LowestDownloadSpeed = $downloadMbps
    }

    if ($uploadMbps -lt $Stats.LowestUploadSpeed)
    {
        $Stats.LowestUploadSpeed = $uploadMbps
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

        Update-Throughput `
            -Stats $stats `
            -PingMs $time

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
        $stats.DownloadHistory.Add($stats.CurrentDownloadMbps)
        $stats.UploadHistory.Add($stats.CurrentUploadMbps)
    }
    else
    {
        # Use $null — never 0 ms (that would look like perfect latency in charts/exports).
        $stats.PingHistory.Add($null)
        $stats.JitterHistory.Add($null)
        $stats.LossHistory.Add($lossValue)
        $stats.DownloadHistory.Add($null)
        $stats.UploadHistory.Add($null)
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
# FUNCTION : ASCII TIME-SERIES GRAPH (TERMINAL)
# ============================================================

function Format-AsciiTimeSeriesGraph
{
    param(
        [string]$Title,
        [array]$Values,
        [int]$Width = 52,
        [int]$Height = 6,
        [double]$PaddingFraction = 0.08,
        [double]$MinScaleSpanMs = 1.0
    )

    if ($null -eq $Values -or $Values.Count -lt 2)
    {
        return @(
            "$Title  (not enough samples)",
            ""
        )
    }

    $numeric = @()

    foreach ($v in $Values)
    {
        if ($null -ne $v)
        {
            $numeric += [double]$v
        }
    }

    if ($numeric.Count -lt 2)
    {
        return @(
            "$Title  (waiting for samples...)",
            ""
        )
    }

    $take = [math]::Min(
        $Width,
        $numeric.Count
    )

    $arr = @(
        $numeric |
        Select-Object -Last $take
    )

    $dataMin = (
        $arr |
        Measure-Object -Minimum
    ).Minimum

    $dataMax = (
        $arr |
        Measure-Object -Maximum
    ).Maximum

    $rawSpan = $dataMax - $dataMin

    $span = [math]::Max(
        $rawSpan,
        $MinScaleSpanMs
    )

    $padAmount = $span * $PaddingFraction

    $scaleMin = $dataMin - $padAmount
    $scaleMax = $dataMax + $padAmount

    if ($scaleMax -le $scaleMin)
    {
        $scaleMax = $scaleMin + $MinScaleSpanMs
    }

    $grid = New-Object 'object[,]' $Height, $take

    for ($r = 0; $r -lt $Height; $r++)
    {
        for ($c = 0; $c -lt $take; $c++)
        {
            $grid[$r, $c] = ' '
        }
    }

    for ($c = 0; $c -lt $take; $c++)
    {
        $t =
            ($arr[$c] - $scaleMin) /
            ($scaleMax - $scaleMin)

        $t = [math]::Max(0.0, [math]::Min(1.0, $t))

        $row = [int][math]::Round(
            (1.0 - $t) * [math]::Max(0, $Height - 1)
        )

        $grid[$row, $c] = '*'
    }

    $lines = @()

    $lines += $Title

    $caption =
        "  data {0:n1}-{1:n1} ms   (last {2} samples)" -f `
        $dataMin,
        $dataMax,
        $take

    if (
        ($scaleMax - $scaleMin) -gt ($dataMax - $dataMin) + 0.0001 -or
        $rawSpan -lt $MinScaleSpanMs
    )
    {
        $caption +=
            "   vertical scale {0:n1}-{1:n1} ms" -f `
            $scaleMin,
            $scaleMax
    }

    $lines += $caption

    for ($r = 0; $r -lt $Height; $r++)
    {
        $rowChars = New-Object System.Collections.Generic.List[string]

        $rowChars.Add('|') | Out-Null

        for ($c = 0; $c -lt $take; $c++)
        {
            $rowChars.Add(
                [string]($grid[$r, $c])
            ) | Out-Null
        }

        $lines += [string]::Join('', $rowChars)
    }

    $lines += ('+' + ('-' * $take))

    return $lines
}

# ============================================================
# FUNCTION : RENDER DASHBOARD (HEADER)
# ============================================================

function Render-DashboardHeader
{
    param([datetime]$StartTime)

    Write-Host ""
    Write-Host "============================================================================================================" -ForegroundColor Cyan
    Write-Host "                                         NETWORK MONITOR DASHBOARD"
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
    }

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
# FUNCTION : RENDER DASHBOARD (ASCII PING GRAPHS)
# ============================================================

function Render-DashboardAsciiPingGraphs
{
    Write-Host ""
    Write-Host "Ping (ms) - ASCII" -ForegroundColor Cyan
    Write-Host "--------------------------------------------------------------------------------------------------------------------------------"

    $gWidth = $Config.AsciiGraph.Width
    $gHeight = $Config.AsciiGraph.Height
    $gPad = $Config.AsciiGraph.PaddingFraction
    $gMinSpan = $Config.AsciiGraph.MinScaleSpanMs

    foreach ($target in $monitoringTargets)
    {
        $stats = $global:targetStats[$target.Name]

        $pingSeries = @(
            $stats.PingHistory |
            Where-Object { $null -ne $_ } |
            Select-Object -Last $gWidth
        )

        $graphLines =
            Format-AsciiTimeSeriesGraph `
                -Title ("  {0} ({1})" -f $target.Name, $target.Host) `
                -Values $pingSeries `
                -Width $gWidth `
                -Height $gHeight `
                -PaddingFraction $gPad `
                -MinScaleSpanMs $gMinSpan

        foreach ($gLine in $graphLines)
        {
            Write-Host $gLine
        }

        Write-Host ""
    }

    Write-Host "--------------------------------------------------------------------------------------------------------------------------------"
}

# ============================================================
# FUNCTION : RENDER DASHBOARD
# ============================================================

function Render-Dashboard
{
    param([datetime]$StartTime)

    Clear-Host

    Render-DashboardHeader -StartTime $StartTime

    Render-DashboardTargetsTable

    # Render-DashboardAsciiPingGraphs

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
                Download   = $stats.DownloadHistory[$i]
                Upload     = $stats.UploadHistory[$i]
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
                    Download  = $stats.DownloadHistory[$i]
                    Upload    = $stats.UploadHistory[$i]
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
            "Chart.js $chartEngineVersion is bundled as <code>$chartBundleFileName</code> beside this report (works offline)."
    }
    else
    {
        $chartScriptSrc = $chartCdn

        $chartLoadBlurb =
            "Charts load <a href='$chartCdn' style='color:#00e5ff'>Chart.js $chartEngineVersion</a> from jsDelivr (needs network). For portable HTML, add the UMD file at <code>$($Config.Html.ChartJsBundleRelativePath)</code> under the monitor script folder."
    }

    $html = @"
<!DOCTYPE html>

<html>

<head>

<title>Network Monitor Report</title>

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

<h1>NETWORK MONITOR REPORT</h1>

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
    <h2>Time series (Chart.js)</h2>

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
    }

    return $false
}

$startTime = Get-Date

# ============================================================
# MAIN LOOP - PARALLEL RUNSPACES
# ============================================================

try
{

while (-not $stopRequested -and ((Get-Date) - $startTime).TotalSeconds -lt $durationSeconds)
{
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

Render-Analytics

Render-Rankings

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