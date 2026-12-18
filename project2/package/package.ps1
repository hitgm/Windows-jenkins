[CmdletBinding(DefaultParameterSetName = 'Interactive')]
param(
    [Parameter(Mandatory, ParameterSetName = 'Package')]
    [switch]$Package,

    [Parameter(Mandatory, ParameterSetName = 'Copy')]
    [string]$Destination,

    [Parameter(ParameterSetName = 'Package')]
    [switch]$SkipGameServer,
    [Parameter(ParameterSetName = 'Package')]
    [Parameter(ParameterSetName = 'Copy')]
    [switch]$IncludeMServer,
    [Parameter(ParameterSetName = 'Package')]
    [ValidateSet('Full', 'Apps', 'GameData')]
    [string]$GameContent = 'Full',
    [Parameter(ParameterSetName = 'Package')]
    [Parameter(ParameterSetName = 'Copy')]
    [ValidateSet('All', 'Db')]
    [string]$GameDataScope = 'Db',
    [Parameter(ParameterSetName = 'Package')]
    [string]$FileList,
    [string]$SourceDir,
    [string]$OutputRoot
)

$ErrorActionPreference = 'Stop'

function Get-Application($Name, $Fallback) {
    $application = Get-Command $Name -CommandType Application -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if ($application) { return $application.Source }
    if ($Fallback -and (Test-Path -LiteralPath $Fallback -PathType Leaf)) { return $Fallback }
    throw "$Name was not found. Install it or add its directory to PATH."
}

function Get-FullPath($Path) {
    $resolved = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
    $root = [IO.Path]::GetPathRoot($resolved)
    if ($resolved -eq $root) { return $root }
    return $resolved.TrimEnd('\')
}

function Test-PathWithin($Path, $Parent) {
    return $Path.Equals($Parent, [StringComparison]::OrdinalIgnoreCase) -or
        $Path.StartsWith($Parent.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)
}

function Assert-PlainPath($Path) {
    for ($current = $Path; $current; $current = Split-Path -Path $current -Parent) {
        if (Test-Path -LiteralPath $current) {
            $item = Get-Item -LiteralPath $current -Force
            if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
                throw "Linked paths are not supported: $current"
            }
        }
    }
}

function Invoke-Svn($Arguments) {
    # An empty peg revision allows working-copy paths containing '@'.
    & $svn @Arguments
    if ($LASTEXITCODE -ne 0) { throw "SVN $($Arguments[0]) failed (exit $LASTEXITCODE)." }
}

function Assert-CleanSource {
    Write-Host '[SVN] Checking working copy and externals...'
    $status = Invoke-Svn @('status', '--xml', '--no-ignore', '--', "$SourceDir@")
    $xml = [xml]($status -join [Environment]::NewLine)
    $bad = @($xml.SelectNodes('//entry/wc-status') | Where-Object {
        $_.item -notin @('normal', 'external', 'none') -or
        $_.props -notin @('normal', 'none') -or
        $_.'tree-conflicted' -eq 'true' -or $_.'wc-locked' -eq 'true'
    })
    if ($bad.Count -gt 0) {
        foreach ($entry in $bad) {
            Write-Host "  $($entry.item) / $($entry.props) : $($entry.ParentNode.path)"
        }
        throw 'Source contains local changes, untracked/ignored files, or conflicts.'
    }
}

function Copy-ResourceTree($From, $To, $FilePattern = '*', [switch]$Overwrite) {
    if (!(Test-Path -LiteralPath $From -PathType Container)) {
        throw "Missing directory: $From"
    }
    Assert-PlainPath $From
    Assert-PlainPath $To
    $options = @('/XD', '.svn', '/XF', '.svn', '/XJ', '/R:2', '/W:1', '/NFL', '/NDL', '/NJH', '/NJS', '/NP')
    $options += if ($FilePattern -eq '*') { '/E' } else { '/S' }
    if ($Overwrite) { $options += '/IS', '/IT' }
    & robocopy.exe $From $To $FilePattern @options
    if ($LASTEXITCODE -ge 8) { throw "Robocopy failed (exit ${LASTEXITCODE}): $From -> $To" }
}

function Copy-ToCheckout($Target) {
    $serverDirectory = Join-Path $Target 'qjsjserver'
    if ((Split-Path -Path $Target -Leaf) -ne 'qjsjserver' -and
        (Test-Path -LiteralPath $serverDirectory -PathType Container)) {
        $Target = $serverDirectory
    }
    if (!(Test-Path -LiteralPath $Target -PathType Container)) {
        throw "Destination directory must already exist: $Target"
    }
    if ((Test-PathWithin $Target $SourceDir) -or (Test-PathWithin $SourceDir $Target)) {
        throw 'Source and destination must be separate directories.'
    }
    Assert-PlainPath $Target
    $sourceRoot = Invoke-Svn @('info', '--show-item', 'wc-root', '--', "$SourceDir@")
    $targetRoot = Invoke-Svn @('info', '--show-item', 'wc-root', '--', "$Target@")
    if ($sourceRoot -eq $targetRoot) { throw 'Destination must be a separate SVN working copy.' }

    # Exclude reparse points in the destination as well as in the source.
    $pending = [Collections.Generic.Stack[string]]::new()
    $pending.Push($Target)
    while ($pending.Count -gt 0) {
        foreach ($item in Get-ChildItem -LiteralPath $pending.Pop() -Force) {
            if ($item.Name -eq '.svn') { continue }
            if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
                throw "Destination contains a linked resource: $($item.FullName)"
            }
            if ($item.PSIsContainer) { $pending.Push($item.FullName) }
        }
    }

    $timestamp = Get-Date
    $stage = Join-Path ([IO.Path]::GetTempPath()) ('qjsjserver-copy-' + [Guid]::NewGuid().ToString('N'))
    [IO.Directory]::CreateDirectory($stage) | Out-Null
    try {
        New-PackageTree $stage
        Write-Host "[COPY] Full package contents -> $Target"
        Copy-ResourceTree $stage $Target -Overwrite
        Write-Host '[DONE] Review the destination with svn status before committing.'
    } finally {
        try {
            [IO.Directory]::Delete($stage, $true)
        } catch {
            Write-Warning "Could not clean staging directory: $stage"
        }
    }
}

function Write-VersionFile($WorkingCopy, $To) {
    [string]$version = & $svnVersion $WorkingCopy
    if ($LASTEXITCODE -ne 0 -or $version -notmatch '^\d+(?::\d+)?[MSP]*$') {
        throw "Cannot read the SVN revision for $WorkingCopy."
    }
    $contents = $versionTemplate.Replace('$svnVersion', $version).Replace('$upTime', $timestamp.ToString('yyyyMMdd HH:mm:ss'))
    [IO.File]::WriteAllText($To, $contents, [Text.UTF8Encoding]::new($false))
}

function New-PackageTree($packageDir) {
    $servers = @()
    if (!$SkipGameServer) {
        $servers += @(
            @{ Directory = 'GameServer'; Exe = 'GameServer.exe'; Pdb = 'GameServer.pdb' }
            @{ Directory = 'GameServer1'; Exe = 'GameServer1.exe'; Pdb = 'GameServer.pdb' }
            @{ Directory = 'GameServer2'; Exe = 'GameServer2.exe'; Pdb = 'GameServer.pdb' }
            @{ Directory = 'KFGameServer10'; Exe = 'GameServer10.exe'; Pdb = 'GameServer.pdb' }
        )
    }
    if ($IncludeMServer) {
        $servers += @(
            @{ Directory = 'NewMServer'; Exe = 'NewMserver.exe'; Pdb = 'NewMserver.pdb'; MServer = $true }
            @{ Directory = 'KFNewMServer'; Exe = 'KFNewMServer.exe'; Pdb = 'NewMserver.pdb'; MServer = $true }
        )
    }
    foreach ($server in $servers) {
        Write-Host "[PACK] $($server.Directory)"
        $from = Join-Path $SourceDir $server.Directory
        $to = Join-Path $packageDir $server.Directory
        Assert-PlainPath $from
        [IO.Directory]::CreateDirectory($to) | Out-Null
        if ($server.MServer -or $GameContent -ne 'GameData') {
            foreach ($file in @($server.Exe, $server.Pdb)) {
                $entry = Join-Path $from $file
                Assert-PlainPath $entry
                [IO.File]::Copy($entry, (Join-Path $to $file))
            }
        }
        if (!$server.MServer -and $GameContent -ne 'Apps') {
            if ($GameDataScope -eq 'All') {
                foreach ($directory in 'db', 'map', 'npcscript') {
                    $dataPath = Join-Path 'gamedata' $directory
                    Copy-ResourceTree (Join-Path $from $dataPath) (Join-Path $to $dataPath)
                }
            } else {
                [IO.Directory]::CreateDirectory((Join-Path $to 'gamedata')) | Out-Null
                Copy-ResourceTree (Join-Path $from 'gamedata\db') (Join-Path $to 'gamedata\db') -FilePattern '*.xml'
            }
        }
    }

    Write-VersionFile $SourceDir (Join-Path $packageDir 'update_version.txt')
    if (!$SkipGameServer -and $GameContent -ne 'Apps') {
        Write-VersionFile (Join-Path $SourceDir 'GameServer\gamedata') (Join-Path $packageDir 'GameServer\gamedata\update_version.txt')
    }
}

function Get-CustomPackageFiles($Lines) {
    $paths = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $invalidChars = [IO.Path]::GetInvalidFileNameChars()
    for ($index = 0; $index -lt $Lines.Count; $index++) {
        $entry = $Lines[$index].Trim()
        if (!$entry) { continue }
        if ($entry.StartsWith('"') -and $entry.EndsWith('"')) {
            $entry = $entry.Trim('"').Trim()
        }
        $lineNumber = $index + 1
        $path = $entry
        if ($path -match '^(?:[a-z][a-z0-9+.-]*://|\^/)') {
            $path = [Uri]::UnescapeDataString($path)
        }
        if ($path -notmatch '(?:^|[\\/])qjsjserver[\\/](.+)$') {
            throw "File list line $($lineNumber): expected a file path containing qjsjserver: $entry"
        }
        $segments = $Matches[1] -split '[\\/]'
        foreach ($segment in $segments) {
            if (!$segment -or $segment -eq '.svn' -or $segment.EndsWith('.') -or
                $segment.EndsWith(' ') -or $segment.IndexOfAny($invalidChars) -ge 0) {
                throw "File list line $($lineNumber): invalid file path: $entry"
            }
        }
        $relativePath = $segments -join '\'
        $source = Join-Path $SourceDir $relativePath
        if (!(Test-Path -LiteralPath $source -PathType Leaf)) {
            throw "File list line $($lineNumber): file does not exist: $source (input: $entry)"
        }
        Assert-PlainPath $source
        if ($paths.Add($relativePath)) { $relativePath }
    }
    if ($paths.Count -eq 0) { throw 'Enter at least one file to package.' }
}

function Publish-Package($Stage, $Archive, $FinalArchive) {
    $packageDir = Join-Path $Stage 'qjsjserver'
    $finalDir = Join-Path $OutputRoot 'qjsjserver'
    $previousDir = Join-Path $Stage 'previous'
    Assert-PlainPath $finalDir

    if (Test-Path -LiteralPath $finalDir) { [IO.Directory]::Move($finalDir, $previousDir) }
    try {
        [IO.Directory]::Move($packageDir, $finalDir)
        try {
            [IO.File]::Move($Archive, $FinalArchive)
        } catch {
            [IO.Directory]::Move($finalDir, $packageDir)
            throw
        }
    } catch {
        if (Test-Path -LiteralPath $previousDir) { [IO.Directory]::Move($previousDir, $finalDir) }
        throw
    }
}

function Read-Choice($Prompt, $Choices, $Default) {
    do {
        $selection = (Read-Host "$Prompt [$Default]").Trim()
        if (!$selection) { return $Default }
    } until ($selection -in $Choices)
    return $selection
}

try {
    $copyOnly = $PSCmdlet.ParameterSetName -eq 'Copy'
    $customPackage = $PSBoundParameters.ContainsKey('FileList')
    $customLines = @()
    if ($PSCmdlet.ParameterSetName -eq 'Interactive') {
        Write-Host '1 - Create a release archive (default)'
        Write-Host '2 - Copy full package contents to another SVN working copy'
        Write-Host '3 - Create a custom archive from a file list'
        $mode = Read-Choice 'Mode' @('1', '2', '3') '1'
        $copyOnly = $mode -eq '2'
        $customPackage = $mode -eq '3'
        if ($customPackage) {
            Write-Host 'Enter one file path per line. Press Enter on an empty line to finish.'
            $customLines = @(while ($line = Read-Host) {
                if (!$line.Trim()) { break }
                $line
            })
        } elseif ($copyOnly) {
            $Destination = (Read-Host 'Destination server directory').Trim().Trim('"')
            if (!$Destination) { throw 'Enter the destination server directory.' }
            $IncludeMServer = (Read-Choice 'Copy both MServers? Y/N' @('Y', 'N') 'N') -eq 'Y'
        } else {
            $SkipGameServer = (Read-Choice 'Package all four GameServers? Y/N' @('Y', 'N') 'Y') -eq 'N'
            if (!$SkipGameServer) {
                Write-Host '1 - Full (EXE + PDB + gamedata)'
                Write-Host '2 - Apps (EXE + PDB)'
                Write-Host '3 - gamedata only'
                $GameContent = @{ '1' = 'Full'; '2' = 'Apps'; '3' = 'GameData' }[(Read-Choice 'GameServer contents' @('1', '2', '3') '1')]
            }
            $IncludeMServer = (Read-Choice 'Package both MServers? Y/N' @('Y', 'N') 'N') -eq 'Y'
        }
        if (!$customPackage -and !$SkipGameServer -and $GameContent -ne 'Apps') {
            $GameDataScope = @{ '1' = 'All'; '2' = 'Db' }[(Read-Choice 'gamedata (1 = db, map, npcscript; 2 = db XML only)' @('1', '2') '2')]
        }
    }
    if (!$copyOnly -and !$customPackage -and $SkipGameServer -and !$IncludeMServer) {
        throw 'Select GameServer or MServer.'
    }

    if (!$SourceDir) { $SourceDir = Join-Path $PSScriptRoot '..\..\qjsjserver' }
    $SourceDir = Get-FullPath $SourceDir
    if (!(Test-Path -LiteralPath $SourceDir -PathType Container)) {
        throw "Source directory does not exist: $SourceDir"
    }
    Assert-PlainPath $SourceDir
    $svnBin = Join-Path $env:ProgramFiles 'TortoiseSVN\bin'
    $svn = Get-Application 'svn.exe' (Join-Path $svnBin 'svn.exe')
    $svnVersion = Get-Application 'svnversion.exe' (Join-Path $svnBin 'svnversion.exe')
    $versionTemplate = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\update_version_template.txt') -Raw

    if ($copyOnly) {
        Copy-ToCheckout (Get-FullPath $Destination)
        return
    }

    $rar = Get-Application 'Rar.exe' (Join-Path $env:ProgramFiles 'WinRAR\Rar.exe')
    if (!$OutputRoot) { $OutputRoot = Join-Path $PSScriptRoot '..\..\release' }
    $OutputRoot = Get-FullPath $OutputRoot
    if ((Test-PathWithin $OutputRoot $SourceDir) -or (Test-PathWithin $SourceDir $OutputRoot)) {
        throw 'Source and release output must be separate directories.'
    }
    Assert-PlainPath $OutputRoot
    [IO.Directory]::CreateDirectory($OutputRoot) | Out-Null

    # The local output has a fixed unpacked directory. Serialize runs using that output.
    $lockPath = Join-Path $OutputRoot '.package.lock'
    Assert-PlainPath $lockPath
    $lock = [IO.File]::Open($lockPath, 'OpenOrCreate', 'ReadWrite', 'None')
    try {
        Invoke-Svn @('info', '--', "$SourceDir@") | Out-Null
        Assert-CleanSource
        Write-Host '[SVN] Updating source and externals...'
        Invoke-Svn @('update', '--', "$SourceDir@") | Out-Host
        Assert-CleanSource

        if ($customPackage) {
            if ($PSBoundParameters.ContainsKey('FileList')) {
                $customLines = @(Get-Content -LiteralPath $FileList -Encoding UTF8)
            }
            $customFiles = @(Get-CustomPackageFiles $customLines)
        }

        $timestamp = Get-Date
        $archiveName = 'qjsjserver_{0:yyyyMMddHHmm}.rar' -f $timestamp
        $finalArchive = Join-Path $OutputRoot $archiveName
        if (Test-Path -LiteralPath $finalArchive) {
            throw "Archive already exists for this minute. Retry in the next minute: $finalArchive"
        }

        $stage = Join-Path $OutputRoot ('.package-' + [Guid]::NewGuid().ToString('N'))
        $packageDir = Join-Path $stage 'qjsjserver'
        [IO.Directory]::CreateDirectory($packageDir) | Out-Null
        $completed = $false
        try {
            if ($customPackage) {
                foreach ($path in $customFiles) {
                    $target = Join-Path $packageDir $path
                    [IO.Directory]::CreateDirectory((Split-Path -LiteralPath $target)) | Out-Null
                    [IO.File]::Copy((Join-Path $SourceDir $path), $target)
                    Write-Host "[PACK] qjsjserver\$path"
                }
            } else {
                New-PackageTree $packageDir
            }

            $archive = Join-Path $stage $archiveName
            Push-Location -LiteralPath $stage
            try {
                & $rar a -r -idq $archive 'qjsjserver'
                if ($LASTEXITCODE -ne 0) { throw "RAR creation failed (exit $LASTEXITCODE)." }
            } finally {
                Pop-Location
            }
            Publish-Package $stage $archive $finalArchive
            $completed = $true
        } finally {
            if ($completed -or !(Test-Path -LiteralPath (Join-Path $stage 'previous'))) {
                try {
                    [IO.Directory]::Delete($stage, $true)
                } catch {
                    Write-Warning "Could not clean staging directory: $stage"
                }
            }
        }
        Write-Host "[DONE] $finalArchive"
    } finally {
        $lock.Dispose()
    }
} catch {
    [Console]::Error.WriteLine('[ERROR] ' + $_.Exception.Message)
    exit 1
}
