#requires -Version 4.0
[CmdletBinding()]
param(
    [ValidateSet('Check','Status','Stop','Start','Restart','Update','Update-Restart','Sync-Time')]
    [string]$Action = 'Check',
    [string]$AssetsDir = (Join-Path $PSScriptRoot '..'),
    [switch]$SkipSvn,
    [switch]$Headless,
    [ValidateRange(3,300)][int]$ObserveSeconds = 20,
    [ValidateRange(-1,2147483647)][int]$MaxClockSkewMinutes = 5
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false)
$OutputEncoding = [Console]::OutputEncoding
$root = (Resolve-Path -LiteralPath $AssetsDir).ProviderPath.TrimEnd('\')
$prefix = $root + '\'
$lock = $null
$script:plan = $null
function Log([string]$Message) { Write-Host ('[{0:HH:mm:ss}] {1}' -f (Get-Date), $Message) }
function Convert-MasterTimeSample([string]$DateHeader, [datetime]$AgentStartUtc, [datetime]$AgentEndUtc, [double]$ElapsedSeconds) {
    if ($ElapsedSeconds -lt 0 -or $ElapsedSeconds -gt 5) { throw 'Master time response was too slow to trust (limit: 5 seconds).' }
    if ([Math]::Abs(($AgentEndUtc - $AgentStartUtc).TotalSeconds - $ElapsedSeconds) -gt 1) {
        throw 'Agent clock changed while checking master time; operation cancelled.'
    }
    try {
        $masterUtc = [DateTimeOffset]::ParseExact($DateHeader, 'r', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal).UtcDateTime
    } catch { throw 'Jenkins master did not return a valid HTTP Date header; operation cancelled.' }
    # HTTP Date has second-level precision; compensate approximately for network transit.
    $masterAtReceive = $masterUtc.AddSeconds($ElapsedSeconds / 2.0)
    [pscustomobject]@{
        AgentUtc=$AgentEndUtc
        MasterUtc=$masterAtReceive
        OffsetSeconds=($masterAtReceive - $AgentEndUtc).TotalSeconds
        RoundtripSeconds=$ElapsedSeconds
    }
}
function Get-MasterTimeSample {
    $url = $env:MASTER_TIME_URL
    if ([string]::IsNullOrWhiteSpace($url)) { $url = $env:JENKINS_URL }
    if ([string]::IsNullOrWhiteSpace($url)) { throw 'Master time URL is missing. Set MASTER_TIME_URL to the direct Jenkins master URL, or provide JENKINS_URL.' }
    $uri = $null
    if (-not [uri]::TryCreate($url, [UriKind]::Absolute, [ref]$uri) -or $uri.Scheme -notin @('http','https') -or $uri.UserInfo) {
        throw 'Master time URL must be an HTTP(S) URL without embedded credentials.'
    }
    $builder = New-Object UriBuilder($uri)
    $query = $builder.Query.TrimStart('?')
    if ($query) { $query += '&' }
    $builder.Query = $query + 'jenkins_timecheck=' + [Guid]::NewGuid().ToString('N')
    $request = [Net.HttpWebRequest]::Create($builder.Uri)
    $request.Method = 'HEAD'
    $request.AllowAutoRedirect = $false
    $request.Timeout = 5000
    $request.ReadWriteTimeout = 5000
    $request.Proxy = $null
    $request.CachePolicy = New-Object Net.Cache.RequestCachePolicy([Net.Cache.RequestCacheLevel]::NoCacheNoStore)
    $request.Headers['Cache-Control'] = 'no-cache, no-store'
    $response = $null
    $started = [DateTime]::UtcNow
    $timer = [Diagnostics.Stopwatch]::StartNew()
    try {
        try { $response = $request.GetResponse() } catch [Net.WebException] {
            # A Jenkins login/permission response still has the master's Date header.
            $response = $_.Exception.Response
            if (-not $response) { throw 'Cannot contact Jenkins master for time verification; operation cancelled.' }
        }
        $received = [DateTime]::UtcNow
        $timer.Stop()
        $status = [int]$response.StatusCode
        if (($status -lt 200 -or $status -ge 400) -and $status -notin @(401,403)) {
            throw ('Master time request failed with HTTP ' + $status + '; operation cancelled.')
        }
        $age = [string]$response.Headers['Age']
        if ($age -and $age -ne '0') { throw 'Cached master time response rejected. Use the direct Jenkins master URL.' }
        Log ('Master time source=' + $uri.GetLeftPart([UriPartial]::Authority) + '; HTTP=' + $status)
        return Convert-MasterTimeSample ([string]$response.Headers['Date']) $started $received $timer.Elapsed.TotalSeconds
    } finally {
        $timer.Stop()
        if ($response) { $response.Dispose() }
    }
}
function Assert-MasterClock([Parameter(Mandatory)][int]$LimitMinutes) {
    if ($LimitMinutes -eq -1) {
        Log 'Master time check skipped: MaxClockSkewMinutes=-1.'
        return
    }
    $limitSeconds = [double]$LimitMinutes * 60.0
    $sample = Get-MasterTimeSample
    $difference = [Math]::Abs([double]$sample.OffsetSeconds)
    Log ('Master time check: AgentUTC=' + $sample.AgentUtc.ToString('o') + '; MasterUTC=' + $sample.MasterUtc.ToString('o') + '; absolute difference=' + $difference.ToString('F3', [Globalization.CultureInfo]::InvariantCulture) + ' seconds; limit=' + $LimitMinutes + ' minutes (' + $limitSeconds + ' seconds)')
    if ($difference -gt $limitSeconds) {
        throw ('Agent/master clock difference exceeds ' + $LimitMinutes + ' minutes. Operation cancelled before stopping or starting servers. Correct the clock and retry.')
    }
    Log 'Master time check passed.'
}

function Read-NtpSampleLines([string[]]$Lines) {
    foreach ($line in $Lines) {
        if ($line -match '^\s*\d{1,2}:\d{2}:\d{2}\s*,\s*([+-]\d+(?:[.,]\d+)?)s\s*$') {
            [double]::Parse($Matches[1].Replace(',', '.'), [Globalization.CultureInfo]::InvariantCulture)
        }
    }
}
function Get-NtpMedian([double[]]$Samples) {
    if ($Samples.Count -lt 3 -or $Samples.Count -gt 15) { throw 'At least three NTP samples are required within one collection phase.' }
    $ordered = @($Samples | Sort-Object)
    if (($ordered[-1] - $ordered[0]) -gt 2) { throw 'NTP samples disagree by more than two seconds; clock was not trusted.' }
    $middle = [int][Math]::Floor($ordered.Count / 2.0)
    $median = [double]$ordered[$middle]
    if (($ordered.Count % 2) -eq 0) { $median = ([double]$ordered[$middle-1] + [double]$ordered[$middle]) / 2.0 }
    return $median
}
function Get-TimeOffsetOnce([string]$Server) {
    if ($Server -notmatch '\A[A-Za-z0-9][A-Za-z0-9.-]{0,252}\z') { throw 'TIME_SERVER must be a DNS hostname or IPv4 address.' }
    $info = New-Object Diagnostics.ProcessStartInfo
    $info.FileName = (Join-Path $env:SystemRoot 'System32\w32tm.exe')
    $info.Arguments = '/stripchart /computer:' + $Server + ' /samples:5 /period:1 /dataonly'
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $info.StandardOutputEncoding = [Text.Encoding]::Default
    $info.StandardErrorEncoding = [Text.Encoding]::Default
    $p = New-Object Diagnostics.Process
    $p.StartInfo = $info
    try {
        $null = $p.Start()
        $stdout = $p.StandardOutput.ReadToEndAsync()
        $stderr = $p.StandardError.ReadToEndAsync()
        if (-not $p.WaitForExit(20000)) {
            $p.Kill()
            $p.WaitForExit()
            throw 'NTP query timed out after 20 seconds.'
        }
        $output = $stdout.Result
        $errorOutput = $stderr.Result
        $endpoints = @([regex]::Matches($output, '\b(?:\d{1,3}\.){3}\d{1,3}:123\b') | ForEach-Object { $_.Value } | Sort-Object -Unique)
        if ($endpoints.Count -gt 1) { throw 'Ambiguous NTP endpoint; samples were not accepted.' }
        $peer = $Server.ToLowerInvariant() + ':123'
        if ($endpoints.Count -eq 1) { $peer = $endpoints[0]; Log ('NTP resolved endpoint=' + $peer) }
        $codes = @([regex]::Matches(($output + ' ' + $errorOutput), '0x[0-9A-Fa-f]{8}') | ForEach-Object { $_.Value } | Sort-Object -Unique)
        if ($p.ExitCode -ne 0) { throw ('NTP query failed; exit=' + $p.ExitCode + '; codes=' + ($codes -join ',') + '.') }
        $samples = @(Read-NtpSampleLines ($output -split '\r?\n'))
        if ($samples.Count -gt 5) { throw 'Unexpected extra NTP samples.' }
        return [pscustomobject]@{Peer=$peer; Samples=$samples; Codes=$codes}
    } finally { $p.Dispose() }
}
function Resolve-NtpIPv4([string]$Server) {
    $lookup = [Net.Dns]::GetHostAddressesAsync($Server)
    if (-not $lookup.Wait(5000)) { throw 'NTP IPv4 DNS lookup timed out after 5 seconds.' }
    $addresses = @($lookup.Result | Where-Object {
        $_.AddressFamily -eq [Net.Sockets.AddressFamily]::InterNetwork
    } | ForEach-Object { $_.IPAddressToString } | Sort-Object -Unique)
    if ($addresses.Count -eq 0) { throw 'No IPv4 address was returned for the NTP server.' }
    return $addresses
}
function Get-TimeOffset([string]$Server) {
    # Pools are local to this call: pre-adjustment samples never enter verification.
    $pools = @{}
    $target = $Server
    $ipv4 = @()
    $pinned = $false
    $started = [DateTime]::UtcNow
    $timer = [Diagnostics.Stopwatch]::StartNew()
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        Log ('NTP attempt=' + $attempt + '/3; reference=' + $Server + '; target=' + $target + '; transport=UDP/123')
        try {
            $result = Get-TimeOffsetOnce $target
            if ([Math]::Abs(([DateTime]::UtcNow - $started).TotalSeconds - $timer.Elapsed.TotalSeconds) -gt 1) {
                throw 'Local clock changed during NTP sampling; samples were discarded.'
            }
            $peer = [string]$result.Peer
            if (-not $pools.ContainsKey($peer)) { $pools[$peer] = @() }
            $pools[$peer] = @($pools[$peer]) + @($result.Samples)
            $count = @($pools[$peer]).Count
            Log ('NTP samples: received=' + @($result.Samples).Count + '/5; accumulated=' + $count + '; peer=' + $peer + '; codes=' + ($result.Codes -join ','))
            if ($count -ge 3) {
                $median = Get-NtpMedian $pools[$peer]
                Log ('NTP accepted=' + $count + ' same-peer samples; median offset=' + $median.ToString('F6', [Globalization.CultureInfo]::InvariantCulture) + ' seconds')
                return $median
            }
            if (@($result.Samples).Count -gt 0 -and $peer -match '\A((?:\d{1,3}\.){3}\d{1,3}):123\z') {
                $target = $Matches[1]
                $pinned = $true
            }
            $reason = 'Insufficient NTP samples; same-peer accumulated=' + $count + '/3; codes=' + ($result.Codes -join ',') + '.'
        } catch {
            $reason = $_.Exception.Message
            if ($reason -notmatch '0x800705[Bb]4|timed out') { throw }
        }
        if ($attempt -eq 3) { throw ('NTP collection failed after three attempts. ' + $reason + ' Check TIME_SERVER, DNS, and UDP 123.') }
        if ($attempt -eq 1 -and -not $pinned) {
            try {
                $ipv4 = @(Resolve-NtpIPv4 $Server)
                Log ('NTP IPv4 DNS addresses=' + ($ipv4 -join ','))
            } catch { Log 'WARN: IPv4 DNS fallback unavailable; retrying the original hostname.' }
        }
        if (-not $pinned -and $ipv4.Count -gt 0) { $target = $ipv4[($attempt-1) % $ipv4.Count] }
        Log ('WARN: ' + $reason + ' Retrying in 2 seconds.')
        Start-Sleep -Seconds 2
    }
}

function Set-ClockOffset([double]$Offset) {
    Log ('Requested correction=' + $Offset.ToString('F6', [Globalization.CultureInfo]::InvariantCulture) + ' seconds')
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $before = Get-Date
    # Adjust the time at execution; do not reuse a timestamp captured before logging.
    $null = Set-Date -Adjust ([TimeSpan]::FromSeconds($Offset)) -ErrorAction Stop
    $after = Get-Date
    $timer.Stop()
    $applied = ($after - $before).TotalSeconds - $timer.Elapsed.TotalSeconds
    Log ('Before=' + $before.ToString('o') + '; After=' + $after.ToString('o'))
    Log ('Observed clock step=' + $applied.ToString('F6', [Globalization.CultureInfo]::InvariantCulture) + '; elapsed=' + $timer.Elapsed.TotalSeconds.ToString('F6', [Globalization.CultureInfo]::InvariantCulture) + ' seconds')
    if ([Math]::Abs($applied - $Offset) -gt 1) {
        throw 'Observed clock adjustment differs from the request. Check change-time privileges or another clock provider, including VM host time synchronization.'
    }
}

function Sync-Clock {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    try {
        $principal = New-Object Security.Principal.WindowsPrincipal($identity)
        if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
            throw 'Sync-Time requires an elevated administrator Agent.'
        }
    } finally { $identity.Dispose() }
    $server = $env:TIME_SERVER
    if ([string]::IsNullOrWhiteSpace($server)) { $server = 'time.windows.com' }
    Log ('One-time clock sync; NTP server=' + $server)
    $offset = Get-TimeOffset $server
    Set-ClockOffset $offset
    try { $remaining = Get-TimeOffset $server } catch {
        throw ('Clock was already set, but verification could not complete. ' + $_.Exception.Message)
    }
    Log ('Verification offset=' + $remaining.ToString('F6', [Globalization.CultureInfo]::InvariantCulture) + ' seconds; reference=' + $server)
    if ([Math]::Abs($remaining) -gt 2) {
        throw ('Clock was set, but verification failed; remaining offset=' + $remaining.ToString('F6', [Globalization.CultureInfo]::InvariantCulture) + ' seconds.')
    }
    Log ('PASS: time synchronized; remaining offset=' + $remaining.ToString('F6', [Globalization.CultureInfo]::InvariantCulture) + ' seconds. Automatic synchronization settings were not changed.')
}

function Read-Plan([bool]$RequireFiles, [bool]$BeforeCopy = $false) {
    $xml = New-Object System.Xml.XmlDocument
    $xml.XmlResolver = $null
    $xml.Load((Join-Path $root 'pathlist.xml'))
    $open = @($xml.SelectNodes('/config/open/file') | ForEach-Object {
        $name = $_.GetAttribute('path')
        if ($name -notmatch '\A[A-Za-z0-9_-]+\.exe\z' -or $name -ieq 'ServerManage.exe') {
            throw 'Unsupported executable name in pathlist.xml.'
        }
        $delay = 0
        if (-not [int]::TryParse($_.GetAttribute('sleep'), [ref]$delay) -or $delay -lt 0 -or $delay -gt 60000) {
            throw ('Invalid sleep value: ' + $name)
        }
        [pscustomobject]@{Name=$name; Delay=$delay; Source=(Join-Path $root $name); Target=(Join-Path $root ('temp\' + $name))}
    })
    if ($open.Count -eq 0) { throw 'The open list is empty.' }
    if (@($open.Name | Sort-Object -Unique).Count -ne $open.Count) { throw 'Duplicate open entries.' }
    $close = @($xml.SelectNodes('/config/close/file') | ForEach-Object {
        $name = $_.GetAttribute('path')
        if ($name -notmatch '\A[A-Za-z0-9_-]+\.exe\z' -or $name -ieq 'ServerManage.exe') {
            throw 'Unsupported close entry.'
        }
        $name
    })
    foreach ($item in $open) {
        if ($item.Name -notin $close) { throw ('Not in close list: ' + $item.Name) }
        if ($RequireFiles -and -not (Test-Path -LiteralPath $item.Source -PathType Leaf)) {
            $generated = $BeforeCopy -and $item.Name -in @('gameserver302.exe','gameserver303.exe','gameserver304.exe','gameserver305.exe','gameserver306.exe') -and (Test-Path -LiteralPath (Join-Path $root 'gameserver.exe') -PathType Leaf)
            if (-not $generated) { throw ('Missing source executable: ' + $item.Source) }
            Log ('Will generate with copy.bat: ' + $item.Name)
        }
    }
    [pscustomobject]@{Open=$open; Close=$close; Names=@(($close + @($open.Name)) | Sort-Object -Unique)}
}
function Snapshot {
    $rows = @(Get-CimInstance Win32_Process | Where-Object { $_.Name -in $script:plan.Names })
    foreach ($row in $rows) {
        if ([string]::IsNullOrWhiteSpace($row.ExecutablePath)) {
            throw ('Cannot inspect process path: ' + $row.Name + ' PID=' + $row.ProcessId + '. Check account permissions.')
        }
        if ($row.ExecutablePath.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) { $row }
    }
}
function Get-Token {
    try {
        $config = New-Object System.Xml.XmlDocument
        $config.XmlResolver = $null
        $config.Load((Join-Path $root 'config.xml'))
        $url = [string]$config.SelectSingleNode('/config/global/verifyurl').InnerText
        $uri = [uri]$url.Trim()
        if ($uri.Scheme -notin @('http','https')) { throw 'Invalid URL' }
        $request = [Net.HttpWebRequest]::Create($uri)
        $request.Timeout = 10000
        $request.ReadWriteTimeout = 10000
        $request.AllowAutoRedirect = $false
        $response = $null
        $reader = $null
        try {
            $response = $request.GetResponse()
            if ([int]$response.StatusCode -ne 200) { throw 'HTTP failure' }
            $reader = New-Object IO.StreamReader($response.GetResponseStream(), [Text.Encoding]::UTF8, $true)
            $buffer = New-Object char[] 8193
            $count = 0
            while ($count -lt $buffer.Length) {
                $read = $reader.Read($buffer, $count, $buffer.Length - $count)
                if ($read -eq 0) { break }
                $count += $read
            }
            if ($count -ge 8193) { throw 'Too long' }
            $token = (-join $buffer[0..([Math]::Max(0,$count-1))]).Trim().Trim([char]0xFEFF).Trim()
            if ($token -notmatch '\A[\x21-\x7e]{1,8192}\z' -or $token -match '["\\]' -or $token -match '\A[<{\[]') {
                throw 'Not a single plain token'
            }
            return $token
        } finally {
            if ($reader) { $reader.Dispose() }
            if ($response) { $response.Dispose() }
        }
    } catch { throw 'Token fetch/validation failed. Expected HTTP 200 and one plain-text token; response is not logged.' }
}
function Check-Svn([switch]$ResolveConflicts, [switch]$Preflight) {
    $null = Get-Command svn.exe -ErrorAction Stop
    & svn.exe info --non-interactive $root | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'Assets is not an accessible SVN working copy.' }
    $status = & svn.exe status --depth infinity --xml --non-interactive $root
    if ($LASTEXITCODE -ne 0) { throw 'SVN status failed.' }
    $doc = [xml]($status -join [Environment]::NewLine)
    foreach ($entry in $doc.SelectNodes("//entry[wc-status[@item='conflicted' or @props='conflicted' or @tree-conflicted='true']]")) {
        $path = $entry.GetAttribute('path')
        if ($Preflight) { Log ('SVN conflict pending update: ' + $path); continue }
        if (-not $ResolveConflicts) { throw ('Unresolved SVN conflict: ' + $path) }
        Log ('Accept incoming SVN version: ' + $path)
        & svn.exe resolve --non-interactive --depth empty --accept theirs-full -- ($path + '@')
        if ($LASTEXITCODE -ne 0) { throw ('Cannot accept incoming SVN version: ' + $path) }
    }
}
function Open-DeploymentLock {
    [IO.File]::Open((Join-Path $root '.jenkins-deploy.lock'), [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
}
function Update-Svn {
    Log 'SVN update begins (including svn:externals).'
    Check-Svn -ResolveConflicts
    & svn.exe update --depth infinity --non-interactive --accept theirs-full $root
    if ($LASTEXITCODE -ne 0) { throw 'SVN update failed.' }
    Check-Svn -ResolveConflicts
    Check-Svn
    Log 'SVN update completed.'
}
function Report-ServerProcesses {
    $rows = @(Get-CimInstance Win32_Process | Where-Object {
        $_.Name -in $script:plan.Names -or $_.Name -ieq 'ServerManage.exe'
    })
    Log ('Process inventory on ' + $env:COMPUTERNAME + '; target Assets=' + $root)
    foreach ($row in $rows) {
        $path = [string]$row.ExecutablePath
        $scope = 'OTHER-DIRECTORY'
        if ([string]::IsNullOrWhiteSpace($path)) { $path = '<unreadable>'; $scope = 'UNREADABLE' }
        elseif ($path.StartsWith($prefix,[StringComparison]::OrdinalIgnoreCase)) { $scope = 'TARGET' }
        if ($row.Name -ieq 'ServerManage.exe') { $scope = 'MANAGER-PRESERVED' }
        Log ($scope + ' ' + $row.Name + ' PID=' + $row.ProcessId + '; Session=' + $row.SessionId + '; EXE=' + $path)
    }
    if ($rows.Count -eq 0) { Log 'No listed server processes or ServerManage found.' }
}
function Confirm-ServersStopped {
    for ($i=0; $i -lt 5; $i++) {
        Start-Sleep -Seconds 1
        $remaining = @(Snapshot)
        if ($remaining.Count -gt 0) {
            Report-ServerProcesses
            throw ('Target server processes remain or reappeared after stop; PID=' + (($remaining | ForEach-Object {$_.ProcessId}) -join ',') + '. Check watchdogs or other launchers.')
        }
    }
    Report-ServerProcesses
    Log ('STOP VERIFIED: no listed server processes under ' + $root + ' for five seconds. Other directories and ServerManage are preserved.')
}

function Stop-Servers {
    foreach ($name in $script:plan.Close) {
        foreach ($row in @(Snapshot | Where-Object { $_.Name -ieq $name })) {
            $p = $null
            try {
                $p = [Diagnostics.Process]::GetProcessById([int]$row.ProcessId)
                $null = $p.Handle
                if (-not [string]::Equals($p.MainModule.FileName, $row.ExecutablePath, [StringComparison]::OrdinalIgnoreCase)) {
                    throw 'Process identity changed.'
                }
                Log ('Stop ' + $name + ' PID=' + $row.ProcessId + '; Session=' + $row.SessionId + '; EXE=' + $row.ExecutablePath)
                $p.Kill()
                if (-not $p.WaitForExit(10000)) { throw ('Stop timed out: ' + $name) }
            } catch {
                if (@(Snapshot | Where-Object { $_.ProcessId -eq $row.ProcessId }).Count -gt 0) { throw }
            } finally { if ($p) { $p.Dispose() } }
        }
    }
    Confirm-ServersStopped
}
function Invoke-ApplicationCopy {
    $copyScript = Join-Path $root 'copy.bat'
    if (-not (Test-Path -LiteralPath $copyScript -PathType Leaf)) { throw 'Assets\copy.bat is missing; startup was cancelled.' }
    if (@(Snapshot).Count -gt 0) { throw 'Stop deployment processes before copying application files.' }
    Log 'Run Assets\copy.bat before startup.'
    Push-Location -LiteralPath $root
    try {
        & $env:ComSpec /d /c 'call copy.bat'
        if ($LASTEXITCODE -ne 0) { throw ('Assets\copy.bat failed with exit code ' + $LASTEXITCODE + '; startup was cancelled.') }
    } finally { Pop-Location }
    Log 'Assets\copy.bat completed.'
}

function Start-Servers([string]$Token) {
    if (@(Snapshot).Count -gt 0) { throw 'Deployment processes already exist. Use Restart or Update-Restart.' }
    $null = New-Item -ItemType Directory -Path (Join-Path $root 'temp') -Force
    foreach ($item in $script:plan.Open) {
        Copy-Item -LiteralPath $item.Source -Destination $item.Target -Force
        $pdb = [IO.Path]::ChangeExtension($item.Source, '.pdb')
        if (Test-Path -LiteralPath $pdb -PathType Leaf) {
            Copy-Item -LiteralPath $pdb -Destination ([IO.Path]::ChangeExtension($item.Target, '.pdb')) -Force
        }
    }
    $env:BUILD_ID = 'keep-sro-servers'
    $env:JENKINS_NODE_COOKIE = 'keep-sro-servers'
    foreach ($item in $script:plan.Open) {
        $info = New-Object Diagnostics.ProcessStartInfo
        $info.FileName = $item.Target
        $info.WorkingDirectory = $root
        $info.Arguments = '"' + $Token + '"'
        $info.UseShellExecute = $true
        $info.WindowStyle = [Diagnostics.ProcessWindowStyle]::Normal
        try { $p = [Diagnostics.Process]::Start($info) } catch { throw ('Launch failed: ' + $item.Name) }
        if (-not $p) { throw ('No process handle returned: ' + $item.Name) }
        Log ('Start ' + $item.Name + ' PID=' + $p.Id + '; Session=' + $p.SessionId + '; EXE=' + $item.Target)
        $p.Dispose()
        if ($item.Delay -gt 0) { Start-Sleep -Milliseconds $item.Delay }
    }
    for ($i=0; $i -lt $ObserveSeconds; $i++) {
        Start-Sleep -Seconds 1
        $running = @(Snapshot)
        foreach ($item in $script:plan.Open) {
            if (@($running | Where-Object { $_.ExecutablePath -ieq $item.Target }).Count -ne 1) {
                throw ('Startup process check failed: ' + $item.Name + '. Check Assets\log. Already started processes are left running.')
            }
        }
    }
    Report-ServerProcesses
    Log ('PASS: all expected processes remained alive for ' + $ObserveSeconds + ' seconds. Business readiness is not tested.')
}
$code = 1
try {
    Log ('Action=' + $Action + '; Assets=' + $root)
    Log ('Script=' + $PSCommandPath + '; clock-fix=relative-v4-pooled; maintenance-fix=process-diag-v1; time-guard=master-v3-config')
    Log ('Runtime: Windows PowerShell=' + $PSVersionTable.PSVersion + '; CLR=' + [Environment]::Version + '; 64bit=' + [Environment]::Is64BitProcess)
    if ($Action -in @('Start','Restart','Update-Restart')) { Assert-MasterClock -LimitMinutes $MaxClockSkewMinutes }
    if ($Action -eq 'Sync-Time') {
        Sync-Clock
    } elseif ($Action -eq 'Update') {
        $lock = Open-DeploymentLock
        Update-Svn
    } else {
    $starting = $Action -in @('Start','Restart','Update-Restart')
    $script:plan = Read-Plan ($starting -or $Action -eq 'Check') $starting
    foreach ($item in $script:plan.Open) { Log ('Plan: ' + $item.Name + '; delay=' + $item.Delay + 'ms') }
    if ($Action -eq 'Check') {
        Log 'CHECK OK. No HTTP, process operations, SVN update, or file writes performed.'
    } elseif ($Action -eq 'Status') {
        Report-ServerProcesses
        $running = @(Snapshot)
        foreach ($item in $script:plan.Open) {
            $matches = @($running | Where-Object { $_.ExecutablePath -ieq $item.Target -or $_.ExecutablePath -ieq $item.Source })
            if ($matches.Count -eq 0) { throw ('ABSENT: ' + $item.Name) }
            foreach ($row in $matches) { Log ('RUNNING ' + $row.Name + ' PID=' + $row.ProcessId + ' Session=' + $row.SessionId) }
        }
    } else {
        if ($starting -and -not $Headless -and [Diagnostics.Process]::GetCurrentProcess().SessionId -eq 0) {
            throw 'Desktop required: Agent must run in the logged-on desktop session, not a WinSW service. Headless permits background operation.'
        }
        $lock = Open-DeploymentLock
        $null = Snapshot
        $watchers = @(Get-CimInstance Win32_Process | Where-Object {
            $_.CommandLine -and $_.CommandLine -match 'server_watchdog\.py' -and $_.CommandLine.IndexOf($root,[StringComparison]::OrdinalIgnoreCase) -ge 0
        })
        if ($watchers.Count -gt 0) { throw 'Stop the watchdog for this Assets deployment before maintenance; wait for it to exit.' }
        if ($Action -eq 'Update-Restart' -and -not $SkipSvn) { Check-Svn -Preflight }
        if ($starting) {
            if (-not (Test-Path -LiteralPath (Join-Path $root 'copy.bat') -PathType Leaf)) { throw 'Assets\copy.bat is missing.' }
            $token = Get-Token; Log 'Token preflight OK (value hidden).'
        }
        if ($Action -in @('Stop','Restart','Update-Restart')) { Stop-Servers }
        if ($Action -eq 'Update-Restart' -and -not $SkipSvn) {
            Update-Svn
            $script:plan = Read-Plan $true $true
        }
        if ($starting) {
            Invoke-ApplicationCopy
            $script:plan = Read-Plan $true
            $token = Get-Token
            Start-Servers $token
            $token = $null
        }
    }
    }
    $code = 0
} catch { Log ('ERROR: ' + $_.Exception.Message) } finally {
    if ($lock) { $lock.Dispose() }
}
exit $code
