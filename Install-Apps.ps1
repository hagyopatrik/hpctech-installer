#Requires -Version 5.1
<#
=================================================================
  HPC Tech App Installer (winget + Chocolatey)

      irm https://installer.hpctech.hu | iex

  - Opens a GUI (WPF) in the HPC Tech look. Falls back to a console
    menu when WPF is not available, or when $env:HPCTECH_CONSOLE = 1.
  - Every install is silent, in the order the apps were selected.
  - winget first, automatic Chocolatey fallback.
  - App list comes from apps.json (next to this script, or from GitHub).
  - System settings (tweaks) with an automatic restore point.
  - Self-elevates to Administrator.

  NOTE: keep this file pure ASCII. Windows PowerShell 5.1 misreads
  UTF-8 files without BOM. Hungarian text uses \u escapes (see T)
  and XML entities in the XAML.
=================================================================
#>

$ErrorActionPreference = 'Continue'
$ProgressPreference    = 'SilentlyContinue'

$script:RepoRaw       = 'https://raw.githubusercontent.com/hagyopatrik/hpctech-installer/main'
$script:MainScriptUrl = "$script:RepoRaw/Install-Apps.ps1"
$script:CatalogUrl    = "$script:RepoRaw/apps.json"
$script:Relaunched    = $args -contains '-Relaunched'

# Older Windows 10 builds default to TLS 1.0 -> GitHub / Chocolatey downloads fail
try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
} catch {}

# =================================================================
#  ENGINE - shared by the console menu and the GUI worker thread.
#  Everything it prints goes through Write-Out (defined by the caller).
# =================================================================
$script:EngineSource = {

function T([string]$s) { [regex]::Unescape($s) }

function ConvertFrom-Hex([string]$hex) { [Convert]::ToInt32($hex, 16) }

$script:AlreadyCodes  = @((ConvertFrom-Hex '8A15002B'), (ConvertFrom-Hex '8A150061'))   # up to date / already installed
$script:RebootCodes   = @(3010, 1641, (ConvertFrom-Hex '8A150109'))                       # success, restart required
$script:NotFoundCodes = @((ConvertFrom-Hex '8A150014'))                                   # nothing installed to remove

$script:WingetExe     = $null
$script:WingetCommon  = @('--accept-source-agreements')
$script:CaptureNative = $false

function Get-Status([int]$Code, [string]$Mode) {
    if ($Code -eq 0)                         { return 'OK' }
    if ($script:RebootCodes -contains $Code) { return 'Reboot' }
    if ($Mode -eq 'install'   -and $script:AlreadyCodes  -contains $Code) { return 'Already' }
    if ($Mode -eq 'uninstall' -and $script:NotFoundCodes -contains $Code) { return 'NotInstalled' }
    return 'Failed'
}

# ---------------- Running programs ----------------

# Returns ONLY the exit code. Console: output goes straight to the window.
# GUI ($script:CaptureNative): output is read line by line into the log.
function Invoke-Native {
    param([string]$FilePath, [string[]]$ArgumentList, [switch]$Quiet)
    if ($Quiet) {
        try { & $FilePath @ArgumentList *> $null; return [int]$LASTEXITCODE } catch { return -1 }
    }
    if ($script:CaptureNative) { return Invoke-NativeCaptured $FilePath $ArgumentList }
    try {
        $p = Start-Process -FilePath $FilePath -ArgumentList $ArgumentList -NoNewWindow -PassThru -ErrorAction Stop
        $null = $p.Handle          # cache the handle so ExitCode is reliable
        $p.WaitForExit()
        return [int]$p.ExitCode
    } catch {
        Write-Out " [!!] Could not start ${FilePath}: $($_.Exception.Message)" 'Red'
        return -1
    }
}

function Invoke-NativeCaptured([string]$FilePath, [string[]]$ArgumentList) {
    try {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName               = $FilePath
        $psi.Arguments              = ($ArgumentList -join ' ')
        $psi.UseShellExecute        = $false
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError  = $true
        $psi.CreateNoWindow         = $true
        $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
        $psi.StandardErrorEncoding  = [System.Text.Encoding]::UTF8
        $p = [System.Diagnostics.Process]::Start($psi)
        $errTask = $p.StandardError.ReadToEndAsync()
        $last = ''
        while ($null -ne ($line = $p.StandardOutput.ReadLine())) {
            $clean = $line.Trim()
            if (-not $clean -or $clean -eq $last) { continue }
            # skip spinners and progress bars
            if ($clean -match '^[\s\-\\|/]+$' -or $clean -match '[\u2580-\u259F]' -or
                $clean -match '^\d+(\.\d+)?\s*[KMG]?B\s*/' -or $clean -match '^\d+\s*%$') { continue }
            $last = $clean
            Write-Out "   $clean" 'DarkGray'
        }
        $p.WaitForExit()
        $err = $errTask.Result
        if ($err) {
            foreach ($l in ($err -split "`r?`n")) { if ($l.Trim()) { Write-Out "   $($l.Trim())" 'DarkGray' } }
        }
        return [int]$p.ExitCode
    } catch {
        Write-Out " [!!] Could not start ${FilePath}: $($_.Exception.Message)" 'Red'
        return -1
    }
}

# Runs a command line as the signed-in (non-elevated) user via Explorer
# and waits for it. Needed for user-scope installers (Spotify, Discord).
function Invoke-Unelevated {
    param([string]$CommandLine, [int]$TimeoutMinutes = 20)
    $dir = $env:PUBLIC
    if (-not $dir) { $dir = 'C:\Users\Public' }
    $tag    = [guid]::NewGuid().ToString('N')
    $bat    = Join-Path $dir "hpctech_$tag.cmd"
    $marker = Join-Path $dir "hpctech_$tag.exit"
    $content = "@echo off`r`ntitle HPC Tech - user install`r`n$CommandLine`r`n>`"$marker`" echo %ERRORLEVEL%`r`n"
    Set-Content -LiteralPath $bat -Value $content -Encoding ASCII

    Write-Out " (runs as the signed-in user without admin rights - a separate window opens)" 'DarkGray'
    Start-Process explorer.exe -ArgumentList "`"$bat`""

    $deadline = (Get-Date).AddMinutes($TimeoutMinutes)
    while (-not (Test-Path -LiteralPath $marker) -and (Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 2
    }
    $code = -1
    if (Test-Path -LiteralPath $marker) {
        Start-Sleep -Milliseconds 500
        $raw = "$(Get-Content -LiteralPath $marker -Raw)".Trim()
        if (-not [int]::TryParse($raw, [ref]$code)) { $code = -1 }
    } else {
        Write-Out " [!!] Timed out after $TimeoutMinutes minutes." 'Red'
    }
    Remove-Item -LiteralPath $bat, $marker -Force -ErrorAction SilentlyContinue
    return $code
}

# ---------------- winget ----------------

function Find-Winget {
    $cmd = Get-Command winget.exe -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    $alias = Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\winget.exe'
    if (Test-Path -LiteralPath $alias) { return $alias }
    # Elevated with another account / fresh profile: call the package exe directly
    $pkg = Get-ChildItem -Path "$env:ProgramFiles\WindowsApps\Microsoft.DesktopAppInstaller_*__8wekyb3d8bbwe\winget.exe" -ErrorAction SilentlyContinue |
        Sort-Object { try { [version](($_.Directory.Name -split '_')[1]) } catch { [version]'0.0' } } -Descending |
        Select-Object -First 1
    if ($pkg) { return $pkg.FullName }
    return $null
}

function Get-WingetVersion {
    if (-not $script:WingetExe) { return $null }
    try {
        $out = & $script:WingetExe --version 2>$null | Select-Object -First 1
        if ("$out" -match '(\d+\.\d+(\.\d+)?)') { return [version]$Matches[1] }
    } catch {}
    return $null
}

function Ensure-Winget {
    $minVersion = [version]'1.6.0'
    $script:WingetExe = Find-Winget
    $ver = Get-WingetVersion
    if ($ver -and $ver -ge $minVersion) { return $ver }

    if ($ver) { Write-Out " winget $ver is outdated - updating it..." 'Yellow' }
    else      { Write-Out " winget not found - trying to register / install it..." 'Yellow' }

    # 1) App Installer is often present but not registered for this user (fresh PC)
    try { Add-AppxPackage -RegisterByFamilyName -MainPackage Microsoft.DesktopAppInstaller_8wekyb3d8bbwe -ErrorAction Stop } catch {}
    $script:WingetExe = Find-Winget
    $ver = Get-WingetVersion
    if ($ver -and $ver -ge $minVersion) { return $ver }

    # 2) Official repair path: Microsoft.WinGet.Client -> Repair-WinGetPackageManager
    Write-Out " Installing winget via the Microsoft.WinGet.Client module (can take a few minutes)..." 'Yellow'
    try {
        $nuget = Get-PackageProvider -ListAvailable -Name NuGet -ErrorAction SilentlyContinue |
            Where-Object { $_.Version -ge [version]'2.8.5.201' }
        if (-not $nuget) {
            Install-PackageProvider -Name NuGet -MinimumVersion 2.8.5.201 -Force -Scope AllUsers -ErrorAction Stop | Out-Null
        }
    } catch {}
    try {
        Install-Module -Name Microsoft.WinGet.Client -Repository PSGallery -Force -AllowClobber -Scope AllUsers -ErrorAction Stop | Out-Null
        Import-Module Microsoft.WinGet.Client -Force -ErrorAction Stop
        Repair-WinGetPackageManager -AllUsers -Latest -Force -ErrorAction Stop | Out-Null
    } catch {
        Write-Out " [!!] winget repair failed: $($_.Exception.Message)" 'Red'
    }

    $env:Path = [Environment]::GetEnvironmentVariable('Path', 'Machine') + ';' + [Environment]::GetEnvironmentVariable('Path', 'User')
    $script:WingetExe = Find-Winget
    $ver = Get-WingetVersion
    if ($ver -and $ver -lt $minVersion) {
        Write-Out " [!] Still on winget $ver - some installs may fail. Update 'App Installer' from the Microsoft Store." 'Yellow'
    }
    return $ver
}

function Initialize-Winget {
    $ver = Ensure-Winget
    if (-not $script:WingetExe) { return $null }
    if ($ver -and $ver -ge [version]'1.4' -and $script:WingetCommon -notcontains '--disable-interactivity') {
        $script:WingetCommon += '--disable-interactivity'
    }
    Update-WingetSource
    return $ver
}

function Update-WingetSource {
    Write-Out " Updating winget source..." 'Yellow'
    $code = Invoke-Native $script:WingetExe @('source', 'update', '--name', 'winget')
    if ($code -eq 0) { return }

    Write-Out " Source update failed - resetting the winget source..." 'Yellow'
    $null = Invoke-Native $script:WingetExe @('source', 'reset', '--force')
    $code = Invoke-Native $script:WingetExe @('source', 'update', '--name', 'winget')
    if ($code -eq 0) { return }

    try { Add-AppxPackage -Path 'https://cdn.winget.microsoft.com/cache/source.msix' -ErrorAction Stop } catch {}
    $null = Invoke-Native $script:WingetExe @('source', 'update', '--name', 'winget')
}

# Ids of everything installed (winget ids + Chocolatey package names)
function Get-InstalledIds {
    $ids = New-Object 'System.Collections.Generic.List[string]'
    if ($script:WingetExe) {
        $tmp = Join-Path $env:TEMP ("hpctech-export-{0}.json" -f [guid]::NewGuid().ToString('N'))
        $null = Invoke-Native $script:WingetExe @('export', '-o', $tmp, '--source', 'winget', '--accept-source-agreements') -Quiet
        if (Test-Path -LiteralPath $tmp) {
            try {
                $data = Get-Content -LiteralPath $tmp -Raw | ConvertFrom-Json
                foreach ($src in $data.Sources) { foreach ($pkg in $src.Packages) { $ids.Add("$($pkg.PackageIdentifier)") } }
            } catch {}
            Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        }
    }
    $lib = Join-Path $env:ProgramData 'chocolatey\lib'
    if (Test-Path -LiteralPath $lib) {
        foreach ($d in (Get-ChildItem -LiteralPath $lib -Directory -ErrorAction SilentlyContinue)) { $ids.Add($d.Name) }
    }
    return ,($ids.ToArray())
}

# ---------------- Chocolatey ----------------

function Get-ChocoExe {
    $cmd = Get-Command choco.exe -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    $path = Join-Path $env:ProgramData 'chocolatey\bin\choco.exe'
    if (Test-Path -LiteralPath $path) { return $path }
    return $null
}

function Ensure-Choco {
    if (Get-ChocoExe) { return $true }
    Write-Out ""
    Write-Out " Chocolatey not found - installing it now..." 'Yellow'
    try {
        $installer = (New-Object System.Net.WebClient).DownloadString('https://community.chocolatey.org/install.ps1')
        Invoke-Expression $installer 2>&1 | ForEach-Object { if ("$_".Trim()) { Write-Out "   $_" 'DarkGray' } }
    } catch {
        Write-Out " [!!] Chocolatey install failed: $($_.Exception.Message)" 'Red'
    }
    $env:Path = [Environment]::GetEnvironmentVariable('Path', 'Machine') + ';' + [Environment]::GetEnvironmentVariable('Path', 'User')
    if (Get-ChocoExe) {
        Write-Out " [OK] Chocolatey ready." 'Green'
        return $true
    }
    Write-Out " [!!] Chocolatey is still not available." 'Red'
    return $false
}

# ---------------- Install / uninstall ----------------
# All installs are silent: winget --silent, choco -y.

function Install-ViaWinget($item) {
    $wgArgs = @('install', '--id', $item.Id, '--exact', '--source', 'winget', '--silent', '--accept-package-agreements') + $script:WingetCommon
    if ($item.NoAdmin) {
        return Invoke-Unelevated ("winget " + ($wgArgs -join ' '))
    }
    return Invoke-Native $script:WingetExe $wgArgs
}

function Install-ViaChoco([string]$id) {
    if (-not (Ensure-Choco)) { return -1 }
    return Invoke-Native (Get-ChocoExe) @('install', $id, '-y', '--no-progress')
}

function Test-OemMatch($item) {
    if (-not $item.Oem) { return $true }
    switch ($item.Oem) {
        'HP'     { return $script:Manufacturer -match 'HP|Hewlett' }
        'Lenovo' { return $script:Manufacturer -match 'Lenovo' }
        'Dell'   { return $script:Manufacturer -match 'Dell' }
    }
    return $true
}

function Write-ItemHeader([string]$verb, $item) {
    Write-Out ""
    Write-Out "----------------------------------------------------------------"
    Write-Out " ${verb}: $($item.Name)  ($($item.Id)) [$($item.Source)]" 'White'
    Write-Out "----------------------------------------------------------------"
}

function Install-App($item) {
    Write-ItemHeader 'Installing' $item

    if (-not (Test-OemMatch $item)) {
        Write-Out " [skip] This PC is not a $($item.Oem) machine ($script:Manufacturer)." 'Yellow'
        return [pscustomobject]@{ Name = $item.Name; Status = 'Skipped'; Via = '-' }
    }

    if ($item.Source -eq 'choco') {
        $via    = 'choco'
        $status = Get-Status (Install-ViaChoco $item.Id) 'install'
    } else {
        $via    = 'winget'
        $status = Get-Status (Install-ViaWinget $item) 'install'
        if ($status -eq 'Failed' -and $item.Choco) {
            Write-Out " winget failed - trying Chocolatey ($($item.Choco))..." 'Yellow'
            $via    = 'choco'
            $status = Get-Status (Install-ViaChoco $item.Choco) 'install'
        }
    }

    switch ($status) {
        'OK'      { Write-Out " [OK] $($item.Name) installed." 'Green' }
        'Already' { Write-Out " [OK] $($item.Name) is already installed and up to date." 'Green' }
        'Reboot'  { Write-Out " [OK] $($item.Name) installed - restart required." 'Yellow' }
        default   { Write-Out " [!!] $($item.Name) failed." 'Red' }
    }
    return [pscustomobject]@{ Name = $item.Name; Status = $status; Via = $via }
}

# ---- Silent uninstall via the app's own registry entry ----
# winget only runs an uninstaller silently when the app registers a
# QuietUninstallString - most do not, so their wizard pops up. We read the
# Add/Remove Programs entry ourselves and add the right silent switches.

function Get-ArpEntries([string]$Pattern) {
    if (-not $Pattern) { return @() }
    $roots = @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall',
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall',
        'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall'
    )
    $found = @()
    foreach ($root in $roots) {
        if (-not (Test-Path -LiteralPath $root)) { continue }
        foreach ($key in (Get-ChildItem -LiteralPath $root -ErrorAction SilentlyContinue)) {
            $p = Get-ItemProperty -LiteralPath $key.PSPath -ErrorAction SilentlyContinue
            if (-not $p -or -not $p.DisplayName) { continue }
            if ($p.SystemComponent -eq 1 -or $p.ParentKeyName) { continue }
            if (-not $p.UninstallString -and -not $p.QuietUninstallString) { continue }
            if ($p.DisplayName -like $Pattern) { $found += $p }
        }
    }
    return $found
}

function Split-CommandLine([string]$Cmd) {
    $Cmd = $Cmd.Trim()
    if ($Cmd.StartsWith('"')) {
        $end = $Cmd.IndexOf('"', 1)
        if ($end -gt 0) { return @($Cmd.Substring(1, $end - 1), $Cmd.Substring($end + 1).Trim()) }
    }
    $m = [regex]::Match($Cmd, '^(.+?\.exe)(\s+.*)?$', 'IgnoreCase')
    if ($m.Success) { return @($m.Groups[1].Value, $m.Groups[2].Value.Trim()) }
    return @($Cmd, '')
}

# Returns @(exe, args) for a silent uninstall, or $null if the type is unknown.
function Get-SilentUninstall($entry, [string]$Override) {
    if ($entry.QuietUninstallString -and -not $Override) { return Split-CommandLine $entry.QuietUninstallString }
    $cmd = "$($entry.UninstallString)"
    if (-not $cmd) { return $null }

    if ($cmd -match '(?i)msiexec') {
        $guid = [regex]::Match($cmd, '\{[0-9A-Fa-f\-]{36}\}').Value
        if (-not $guid -and $entry.PSChildName -match '^\{[0-9A-Fa-f\-]{36}\}$') { $guid = $entry.PSChildName }
        if (-not $guid) { return $null }
        return @("$env:SystemRoot\System32\msiexec.exe", "/x $guid /qn /norestart")
    }

    $parts = Split-CommandLine $cmd
    $exe   = $parts[0]
    $args0 = $parts[1]
    $name  = [IO.Path]::GetFileName($exe).ToLower()
    if ($Override) { return @($exe, $Override) }

    # Inno Setup
    if ($name -match '^unins\d+\.exe$') { return @($exe, "$args0 /VERYSILENT /SUPPRESSMSGBOXES /NORESTART".Trim()) }
    # Chromium installers (Chrome, Brave, Edge-style)
    if ($name -eq 'setup.exe' -and $args0 -match '--uninstall') { return @($exe, "$args0 --force-uninstall") }
    # Squirrel (Discord and similar)
    if ($name -eq 'update.exe' -and $args0 -match '--uninstall') { return @($exe, "$args0 -s") }
    # Office Click-to-Run
    if ($name -eq 'officeclicktorun.exe') { return @($exe, "$args0 DisplayLevel=False") }
    # Spotify
    if ($name -eq 'spotify.exe' -or $name -eq 'spotifyuninstall.exe') { return @($exe, "/uninstall /silent") }
    # WiX burn bundles (Python and others live in the Package Cache)
    if ($exe -match '(?i)\\Package Cache\\') { return @($exe, "$args0 /quiet /norestart".Trim()) }
    # NSIS-style uninstallers (VLC, WinRAR, 7-Zip, Steam, Notepad++, TeamViewer, Firefox helper...)
    if ($name -match '^(uninst|uninstall|uninstaller|helper|au_)[^\\]*\.exe$') { return @($exe, "$args0 /S".Trim()) }
    return $null
}

function Wait-ArpGone([string]$Pattern, [int]$Seconds = 90) {
    $deadline = (Get-Date).AddSeconds($Seconds)
    while ((Get-Date) -lt $deadline) {
        if (@(Get-ArpEntries $Pattern).Count -eq 0) { return $true }
        Start-Sleep -Seconds 2
    }
    return $false
}

# Returns an exit code, or $null when no silent method was found (caller falls back to winget).
function Invoke-SilentArpUninstall($item) {
    $pattern = $item.Arp
    if (-not $pattern) { $pattern = "$($item.Name)*" }
    $entries = @(Get-ArpEntries $pattern)
    if ($entries.Count -eq 0) { return $null }

    $plans = @()
    foreach ($e in $entries) {
        $plan = Get-SilentUninstall $e $item.UninstallArgs
        if (-not $plan) { return $null }        # unknown type: let winget try
        $plans += ,@($e.DisplayName, $plan[0], $plan[1])
    }

    $code = 0
    foreach ($p in $plans) {
        Write-Out "   silent: $($p[0])" 'DarkGray'
        if ($item.NoAdmin) { $c = Invoke-Unelevated ("`"$($p[1])`" $($p[2])") }
        else               { $c = Invoke-Native $p[1] @($p[2]) }
        if ($c -ne 0 -and $code -eq 0) { $code = $c }
    }
    # NSIS uninstallers return at once and keep working in the background.
    if (Wait-ArpGone $pattern) { return 0 }
    return $code
}

function Uninstall-App($item) {
    Write-ItemHeader 'Uninstalling' $item

    if ($item.Source -eq 'choco') {
        $choco = Get-ChocoExe
        if (-not $choco -or -not (Test-Path -LiteralPath (Join-Path $env:ProgramData "chocolatey\lib\$($item.Id)"))) {
            Write-Out " [skip] Not installed." 'DarkGray'
            return [pscustomobject]@{ Name = $item.Name; Status = 'NotInstalled'; Via = 'choco' }
        }
        $via    = 'choco'
        $status = Get-Status (Invoke-Native $choco @('uninstall', $item.Id, '-y')) 'uninstall'
    } else {
        $via  = 'silent'
        $code = Invoke-SilentArpUninstall $item
        if ($null -eq $code -or (Get-Status $code 'uninstall') -notin @('OK', 'Reboot')) {
            $via    = 'winget'
            $wgArgs = @('uninstall', '--id', $item.Id, '--exact', '--silent', '--force') + $script:WingetCommon
            if ($item.NoAdmin) { $code = Invoke-Unelevated ("winget " + ($wgArgs -join ' ')) }
            else               { $code = Invoke-Native $script:WingetExe $wgArgs }
        }
        $status = Get-Status $code 'uninstall'
        # Installed through the Chocolatey fallback? Remove it there too.
        if ($status -ne 'OK' -and $item.Choco -and (Test-Path -LiteralPath (Join-Path $env:ProgramData "chocolatey\lib\$($item.Choco)"))) {
            $via    = 'choco'
            $status = Get-Status (Invoke-Native (Get-ChocoExe) @('uninstall', $item.Choco, '-y')) 'uninstall'
        }
    }

    switch ($status) {
        'OK'           { Write-Out " [OK] $($item.Name) removed." 'Green' }
        'Reboot'       { Write-Out " [OK] $($item.Name) removed - restart required." 'Yellow' }
        'NotInstalled' { Write-Out " [skip] $($item.Name) is not installed." 'DarkGray' }
        default        { Write-Out " [!!] $($item.Name) could not be removed." 'Red' }
    }
    return [pscustomobject]@{ Name = $item.Name; Status = $status; Via = $via }
}

function Update-All {
    $results = @()
    Write-Out ""
    Write-Out " Updating every app winget can upgrade..." 'Cyan'
    $code = Invoke-Native $script:WingetExe (@('upgrade', '--all', '--silent', '--accept-package-agreements') + $script:WingetCommon)
    $results += [pscustomobject]@{ Name = 'winget upgrade --all'; Status = (Get-Status $code 'install'); Via = 'winget' }

    $choco = Get-ChocoExe
    if ($choco) {
        Write-Out ""
        Write-Out " Updating Chocolatey packages..." 'Cyan'
        $code = Invoke-Native $choco @('upgrade', 'all', '-y', '--no-progress')
        $results += [pscustomobject]@{ Name = 'choco upgrade all'; Status = (Get-Status $code 'install'); Via = 'choco' }
    }
    return $results
}

# ---------------- System settings (tweaks) ----------------

function Set-Reg([string]$Path, [string]$Name, $Value, [string]$Type = 'DWord') {
    if (-not (Test-Path -LiteralPath $Path)) { New-Item -Path $Path -Force | Out-Null }
    New-ItemProperty -LiteralPath $Path -Name $Name -Value $Value -PropertyType $Type -Force | Out-Null
}

function Get-Tweaks {
    @(
        [pscustomobject]@{
            Id = 'power-ac'; Recommended = $true; Explorer = $false
            Name = T 'H\u00e1l\u00f3zati \u00e1ramon ne aludjon el'
            Desc = T 'Alv\u00e1s \u00e9s hibern\u00e1l\u00e1s kikapcsol\u00e1sa t\u00f6lt\u0151n. Akkumul\u00e1toron nem v\u00e1ltozik.'
            Action = {
                powercfg /change standby-timeout-ac 0
                powercfg /change hibernate-timeout-ac 0
            }
        }
        [pscustomobject]@{
            Id = 'power-high'; Recommended = $false; Explorer = $false
            Name = T 'Nagy teljes\u00edtm\u00e9ny\u0171 energias\u00e9ma'
            Desc = T 'Asztali g\u00e9pekhez aj\u00e1nlott, laptopon t\u00f6bbet fogyaszt.'
            Action = {
                $hp = '8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c'
                powercfg /setactive $hp 2>$null
                if ($LASTEXITCODE -ne 0) {
                    $o = powercfg /duplicatescheme $hp
                    if ("$o" -match '([0-9a-fA-F-]{36})') { powercfg /setactive $Matches[1] }
                }
            }
        }
        [pscustomobject]@{
            Id = 'file-ext'; Recommended = $true; Explorer = $true
            Name = T 'F\u00e1jlkiterjeszt\u00e9sek megjelen\u00edt\u00e9se'
            Desc = T 'Pl. a szamla.pdf.exe azonnal felismerhet\u0151.'
            Action = { Set-Reg 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced' 'HideFileExt' 0 }
        }
        [pscustomobject]@{
            Id = 'hidden-files'; Recommended = $false; Explorer = $true
            Name = T 'Rejtett f\u00e1jlok megjelen\u00edt\u00e9se'
            Desc = T 'A rejtett mapp\u00e1k \u00e9s f\u00e1jlok l\u00e1that\u00f3k lesznek az F\u00e1jlkezel\u0151ben.'
            Action = { Set-Reg 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced' 'Hidden' 1 }
        }
        [pscustomobject]@{
            Id = 'no-ads'; Recommended = $true; Explorer = $true
            Name = T 'Rekl\u00e1mok \u00e9s javasolt appok tilt\u00e1sa'
            Desc = T 'Start men\u00fc aj\u00e1nl\u00e1sok, mag\u00e1t\u00f3l telep\u00fcl\u0151 appok \u00e9s tippek kikapcsol\u00e1sa.'
            Action = {
                $cdm = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager'
                foreach ($n in 'SilentInstalledAppsEnabled', 'SystemPaneSuggestionsEnabled', 'SoftLandingEnabled',
                               'PreInstalledAppsEnabled', 'OemPreInstalledAppsEnabled',
                               'SubscribedContent-338388Enabled', 'SubscribedContent-338389Enabled',
                               'SubscribedContent-353694Enabled', 'SubscribedContent-353696Enabled',
                               'SubscribedContent-310093Enabled') {
                    Set-Reg $cdm $n 0
                }
                Set-Reg 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced' 'Start_IrisRecommendations' 0
                Set-Reg 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced' 'ShowSyncProviderNotifications' 0
                Set-Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\CloudContent' 'DisableWindowsConsumerFeatures' 1
            }
        }
        [pscustomobject]@{
            Id = 'no-bing'; Recommended = $true; Explorer = $true
            Name = T 'Bing webes keres\u00e9s kikapcsol\u00e1sa'
            Desc = T 'A Start men\u00fc keres\u0151je csak a g\u00e9pen keres.'
            Action = {
                Set-Reg 'HKCU:\Software\Policies\Microsoft\Windows\Explorer' 'DisableSearchBoxSuggestions' 1
                Set-Reg 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Search' 'BingSearchEnabled' 0
                Set-Reg 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Search' 'CortanaConsent' 0
            }
        }
        [pscustomobject]@{
            Id = 'debloat'; Recommended = $true; Explorer = $false
            Name = T 'Bloatware elt\u00e1vol\u00edt\u00e1sa'
            Desc = T 'Candy Crush, TikTok, Clipchamp, Solitaire, News, Skype \u00e9s hasonl\u00f3 el\u0151re telep\u00edtett appok t\u00f6rl\u00e9se.'
            Action = {
                $patterns = @(
                    'Clipchamp.Clipchamp', 'Microsoft.BingNews', 'Microsoft.MicrosoftSolitaireCollection',
                    'Microsoft.WindowsFeedbackHub', 'Microsoft.GetHelp', 'Microsoft.MicrosoftOfficeHub',
                    'Microsoft.People', 'Microsoft.SkypeApp', 'Microsoft.MixedReality.Portal',
                    'Microsoft.549981C3F5F10', 'Microsoft.Microsoft3DViewer', 'Microsoft.3DBuilder',
                    'Microsoft.Print3D', 'Microsoft.ZuneVideo', 'Microsoft.Messaging', 'Microsoft.OneConnect',
                    'MicrosoftCorporationII.MicrosoftFamily', '*CandyCrush*', '*king.com*', '*TikTok*',
                    '*Disney*', '*Facebook*', '*Instagram*', '*Twitter*'
                )
                $provisioned = @(Get-AppxProvisionedPackage -Online -ErrorAction SilentlyContinue)
                foreach ($p in $patterns) {
                    foreach ($pkg in @(Get-AppxPackage -AllUsers -Name $p -ErrorAction SilentlyContinue)) {
                        Write-Out "   - $($pkg.Name)" 'DarkGray'
                        try { Remove-AppxPackage -Package $pkg.PackageFullName -AllUsers -ErrorAction Stop }
                        catch { Write-Out "     $($_.Exception.Message)" 'DarkGray' }
                    }
                    foreach ($pp in @($provisioned | Where-Object { $_.DisplayName -like $p })) {
                        try { Remove-AppxProvisionedPackage -Online -PackageName $pp.PackageName -ErrorAction Stop | Out-Null } catch {}
                    }
                }
            }
        }
        [pscustomobject]@{
            Id = 'classic-menu'; Recommended = $false; Explorer = $true
            Name = T 'Klasszikus jobbklikk men\u00fc (Windows 11)'
            Desc = T 'R\u00f6gt\u00f6n a teljes helyi men\u00fc jelenik meg, a "Tov\u00e1bbi lehet\u0151s\u00e9gek" kattint\u00e1s n\u00e9lk\u00fcl.'
            Action = { New-Item -Path 'HKCU:\Software\Classes\CLSID\{86ca1aa0-34aa-4e8b-a509-50c905bae2a2}\InprocServer32' -Value '' -Force | Out-Null }
        }
        [pscustomobject]@{
            Id = 'taskbar-left'; Recommended = $false; Explorer = $true
            Name = T 'T\u00e1lca balra igaz\u00edt\u00e1sa (Windows 11)'
            Desc = T 'A Start gomb a bal sarokba ker\u00fcl, mint Windows 10-en.'
            Action = { Set-Reg 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced' 'TaskbarAl' 0 }
        }
        [pscustomobject]@{
            Id = 'no-faststartup'; Recommended = $false; Explorer = $false
            Name = T 'Gyors rendszerind\u00edt\u00e1s kikapcsol\u00e1sa'
            Desc = T 'Val\u00f3di le\u00e1ll\u00edt\u00e1s, kevesebb illeszt\u0151program- \u00e9s friss\u00edt\u00e9si hiba.'
            Action = { Set-Reg 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Power' 'HiberbootEnabled' 0 }
        }
        [pscustomobject]@{
            Id = 'rdp'; Recommended = $false; Explorer = $false
            Name = T 'T\u00e1voli asztal enged\u00e9lyez\u00e9se'
            Desc = T 'RDP bekapcsol\u00e1sa \u00e9s enged\u00e9lyez\u00e9se a t\u0171zfalon.'
            Action = {
                Set-Reg 'HKLM:\System\CurrentControlSet\Control\Terminal Server' 'fDenyTSConnections' 0
                Enable-NetFirewallRule -Group '@FirewallAPI.dll,-28752' -ErrorAction SilentlyContinue
            }
        }
        [pscustomobject]@{
            Id = 'windows-update'; Recommended = $true; Explorer = $false
            Name = T 'Windows Update ind\u00edt\u00e1sa'
            Desc = T 'Friss\u00edt\u00e9sek keres\u00e9se \u00e9s a Windows Update megnyit\u00e1sa a v\u00e9g\u00e9n.'
            Action = {
                $uso = Join-Path $env:SystemRoot 'System32\UsoClient.exe'
                if (Test-Path -LiteralPath $uso) { Start-Process -FilePath $uso -ArgumentList 'StartInteractiveScan' -WindowStyle Hidden }
                Start-Process 'ms-settings:windowsupdate'
            }
        }
    )
}

function New-RestorePoint {
    Write-Out ""
    Write-Out " Creating a system restore point..." 'Cyan'
    try {
        Enable-ComputerRestore -Drive "$env:SystemDrive\" -ErrorAction Stop
        Set-Reg 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\SystemRestore' 'SystemRestorePointCreationFrequency' 0
        Checkpoint-Computer -Description 'HPC Tech Installer' -RestorePointType MODIFY_SETTINGS -ErrorAction Stop
        Write-Out " [OK] Restore point created." 'Green'
    } catch {
        Write-Out " [!] Restore point could not be created: $($_.Exception.Message)" 'Yellow'
    }
}

function Invoke-Tweak($t) {
    Write-Out ""
    Write-Out " Applying: $($t.Name)" 'White'
    try {
        & $t.Action 2>&1 | ForEach-Object { if ("$_".Trim()) { Write-Out "   $_" 'DarkGray' } }
        Write-Out " [OK] $($t.Name)" 'Green'
        return 'OK'
    } catch {
        Write-Out " [!!] $($t.Name): $($_.Exception.Message)" 'Red'
        return 'Failed'
    }
}

function Restart-Explorer {
    Write-Out " Restarting Explorer to apply the changes..." 'DarkGray'
    Get-Process -Name explorer -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 2
    if (-not (Get-Process -Name explorer -ErrorAction SilentlyContinue)) { Start-Process explorer.exe }
}

}   # end of EngineSource

. $script:EngineSource

# Console implementation of the engine's output function
function Write-Out([string]$Text, [string]$Color = 'Gray') { Write-Host $Text -ForegroundColor $Color }

# =================================================================
#  Startup helpers
# =================================================================

function Test-Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    return ([Security.Principal.WindowsPrincipal]$id).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

# Restarts this script in Windows PowerShell (STA, optionally elevated)
function Restart-Self([switch]$Elevate) {
    $self = $PSCommandPath
    if (-not $self -or -not (Test-Path -LiteralPath $self)) {
        # Running via irm | iex -> no file on disk. Save a copy and run that.
        $self = Join-Path $env:TEMP 'hpctech-Install-Apps.ps1'
        try {
            Invoke-WebRequest -Uri $script:MainScriptUrl -UseBasicParsing -OutFile $self -ErrorAction Stop
        } catch {
            Write-Host "[!] Could not download the installer: $($_.Exception.Message)" -ForegroundColor Red
            Write-Host "    Open PowerShell as Administrator and run the command again." -ForegroundColor Yellow
            Read-Host "Press Enter to exit"
            return
        }
    }
    $sp = @{
        FilePath     = 'powershell.exe'
        ArgumentList = "-NoProfile -ExecutionPolicy Bypass -STA -File `"$self`" -Relaunched"
        ErrorAction  = 'Stop'
    }
    if ($Elevate) { $sp.Verb = 'RunAs' }
    try {
        Start-Process @sp
    } catch {
        Write-Host "[!] Could not restart the installer: $($_.Exception.Message)" -ForegroundColor Red
        Read-Host "Press Enter to exit"
    }
}

# Loads apps.json (local copy next to the script first, then GitHub)
function Get-Catalog {
    $data = $null
    if ($PSCommandPath) {
        $local = Join-Path (Split-Path -Parent $PSCommandPath) 'apps.json'
        if (Test-Path -LiteralPath $local) {
            try {
                $data = Get-Content -LiteralPath $local -Raw -Encoding UTF8 | ConvertFrom-Json
                Write-Host "Using local app list: $local" -ForegroundColor DarkGray
            } catch {
                Write-Host "[!] $local is invalid: $($_.Exception.Message)" -ForegroundColor Red
            }
        }
    }
    if (-not $data) {
        try {
            $resp = Invoke-WebRequest -Uri $script:CatalogUrl -UseBasicParsing -ErrorAction Stop
            $data = $resp.Content | ConvertFrom-Json
        } catch {
            Write-Host "[!] Could not load the app list: $($_.Exception.Message)" -ForegroundColor Red
            return $null
        }
    }

    $flat  = New-Object System.Collections.ArrayList
    $index = 0
    foreach ($cat in $data.categories) {
        foreach ($app in $cat.apps) {
            $index++
            $src = 'winget'
            if ($app.source) { $src = "$($app.source)" }
            [void]$flat.Add([pscustomobject]@{
                Num      = $index
                Name     = "$($app.name)"
                Id       = "$($app.id)"
                Source   = $src
                Choco    = $app.choco
                NoAdmin  = [bool]$app.noAdmin
                Oem      = $app.oem
                Arp      = $app.arp
                UninstallArgs = $app.uninstallArgs
                Category = "$($cat.name)"
            })
        }
    }
    return @{ Flat = $flat; DefaultPack = @($data.defaultPack) }
}

# =================================================================
#  CONSOLE MENU (fallback)
# =================================================================

function Show-Menu {
    Clear-Host
    Write-Host "================================================================" -ForegroundColor Cyan
    Write-Host "               HPC Tech App INSTALLER  (winget + choco)"          -ForegroundColor Cyan
    Write-Host "================================================================" -ForegroundColor Cyan
    Write-Host ("  PC: {0} {1}   |   winget {2}" -f $script:Manufacturer, $script:Model, $script:WingetVersion) -ForegroundColor DarkGray
    $lastCat = ""
    foreach ($item in $script:Flat) {
        if ($item.Category -ne $lastCat) {
            Write-Host ""
            Write-Host "  --- $($item.Category) ---" -ForegroundColor DarkGray
            $lastCat = $item.Category
        }
        $tag = ""
        if ($item.Source -eq 'choco') { $tag += "  [choco]" }
        if ($item.Oem) {
            if (Test-OemMatch $item) { $tag += "  <- this PC" } else { $tag += "  (not this PC)" }
        }
        $color = if ($item.Oem -and -not (Test-OemMatch $item)) { 'DarkGray' } else { 'Gray' }
        Write-Host ("{0,4})  {1}{2}" -f $item.Num, $item.Name, $tag) -ForegroundColor $color
    }
    Write-Host "----------------------------------------------------------------"
    Write-Host "     A)  Install ALL of the above"           -ForegroundColor Green
    Write-Host "     P)  Default App Pack"                   -ForegroundColor Green
    Write-Host "     G)  Update all installed apps"          -ForegroundColor Green
    Write-Host "     S)  System settings (tweaks)"           -ForegroundColor Green
    Write-Host "     U)  Uninstall selected  (e.g. U 3 5)"   -ForegroundColor Magenta
    Write-Host "     X)  Uninstall all listed apps"          -ForegroundColor Magenta
    Write-Host "     Q)  Quit"                               -ForegroundColor Red
    Write-Host "================================================================" -ForegroundColor Cyan
    Write-Host ""
    Write-Host "  Type numbers separated by spaces or commas (order = install order)."
    Write-Host "  Ranges work too.  Example:  1 4 8-10 15     (all installs are silent)"
    Write-Host ""
}

function Resolve-Selection([string]$text) {
    $result = New-Object System.Collections.ArrayList
    foreach ($tok in ($text -split '[,;\s]+')) {
        if (-not $tok) { continue }
        $nums = @()
        if ($tok -match '^(\d{1,3})-(\d{1,3})$') {
            $nums = [int]$Matches[1]..[int]$Matches[2]     # 8-10 or 10-8 both work
        } elseif ($tok -match '^\d{1,3}$') {
            $nums = @([int]$tok)
        } else {
            Write-Host " [skip] '$tok' is not a valid number." -ForegroundColor Yellow
            continue
        }
        foreach ($n in $nums) {
            $found = $script:Flat | Where-Object { $_.Num -eq $n }
            if (-not $found) {
                Write-Host " [skip] '$n' is not in the list." -ForegroundColor Yellow
            } elseif (-not ($result | Where-Object { $_.Num -eq $n })) {
                [void]$result.Add($found)
            }
        }
    }
    return ,$result
}

function Show-Summary($results) {
    $results = @($results)
    Write-Host ""
    Write-Host "================================================================" -ForegroundColor Cyan
    Write-Host " Summary" -ForegroundColor Cyan
    Write-Host "================================================================" -ForegroundColor Cyan
    foreach ($r in $results) {
        $color = switch ($r.Status) {
            'OK'           { 'Green' }
            'Already'      { 'Green' }
            'Reboot'       { 'Yellow' }
            'Skipped'      { 'DarkGray' }
            'NotInstalled' { 'DarkGray' }
            default        { 'Red' }
        }
        Write-Host ("  {0,-36} {1,-13} {2}" -f $r.Name, $r.Status, $r.Via) -ForegroundColor $color
    }
    $ok   = @($results | Where-Object { $_.Status -in 'OK', 'Already', 'Reboot' }).Count
    $fail = @($results | Where-Object { $_.Status -eq 'Failed' }).Count
    Write-Host "----------------------------------------------------------------"
    Write-Host " Successful: $ok   Failed: $fail   Total: $($results.Count)" -ForegroundColor Cyan
    if ($results | Where-Object { $_.Status -eq 'Reboot' }) {
        Write-Host " A restart is required to finish some installs." -ForegroundColor Yellow
    }
    if ($fail -gt 0 -and $script:LogPath) {
        Write-Host " Log: $script:LogPath" -ForegroundColor DarkGray
    }
    Write-Host "================================================================" -ForegroundColor Cyan
    Write-Host ""
}

function Start-ConsoleTweaks {
    $tweaks = @(Get-Tweaks)
    Clear-Host
    Write-Host "================================================================" -ForegroundColor Cyan
    Write-Host "               System settings"                                   -ForegroundColor Cyan
    Write-Host "================================================================" -ForegroundColor Cyan
    for ($i = 0; $i -lt $tweaks.Count; $i++) {
        $rec = if ($tweaks[$i].Recommended) { '  *' } else { '' }
        Write-Host ("{0,4})  {1}{2}" -f ($i + 1), $tweaks[$i].Name, $rec)
        Write-Host ("        {0}" -f $tweaks[$i].Desc) -ForegroundColor DarkGray
    }
    Write-Host "----------------------------------------------------------------"
    Write-Host "  * = recommended.   R) recommended set   B) back"
    Write-Host "  A restore point is created automatically before any change."
    Write-Host ""
    $in = (Read-Host "Your selection").Trim().ToUpper()
    if (-not $in -or $in -eq 'B') { return $null }

    if ($in -eq 'R') {
        $sel = @($tweaks | Where-Object { $_.Recommended })
    } else {
        $sel = @(foreach ($tok in ($in -split '[,;\s]+')) {
            if ($tok -match '^\d{1,2}$' -and [int]$tok -ge 1 -and [int]$tok -le $tweaks.Count) { $tweaks[[int]$tok - 1] }
        })
    }
    if ($sel.Count -eq 0) { return $null }

    New-RestorePoint
    $results = foreach ($t in $sel) { [pscustomobject]@{ Name = $t.Name; Status = (Invoke-Tweak $t); Via = '-' } }
    if (@($sel | Where-Object { $_.Explorer }).Count -gt 0) { Restart-Explorer }
    return $results
}

function Start-Console($catalog) {
    $script:Flat = $catalog.Flat
    $defaultPack = $catalog.DefaultPack

    try { Start-Transcript -Path $script:LogPath -ErrorAction Stop | Out-Null } catch { $script:LogPath = $null }

    Write-Host "Checking winget..." -ForegroundColor Yellow
    $script:WingetVersion = Initialize-Winget
    if (-not $script:WingetExe) {
        Write-Host "[!] winget is not available and could not be installed." -ForegroundColor Red
        Write-Host "    Install 'App Installer' from the Microsoft Store: https://aka.ms/getwinget" -ForegroundColor Yellow
        Read-Host "Press Enter to exit"
        return
    }

    while ($true) {
        Show-Menu
        $choice = Read-Host "Your selection"
        if ([string]::IsNullOrWhiteSpace($choice)) { continue }
        $c = $choice.Trim().ToUpper()
        if ($c -eq 'Q') { break }

        $results = $null
        if ($c -eq 'X') {
            Write-Host ""
            Write-Host " WARNING: This will uninstall EVERY app listed in this menu." -ForegroundColor Magenta
            if ((Read-Host " Type YES to continue") -ne 'YES') { Write-Host " Cancelled." -ForegroundColor Yellow; Start-Sleep 2; continue }
            $results = foreach ($item in $script:Flat) { Uninstall-App $item }
        }
        elseif ($c -match '^U\s*(.*)$') {
            $rest = $Matches[1]
            if ([string]::IsNullOrWhiteSpace($rest)) { $rest = Read-Host " Numbers to uninstall" }
            $sel = Resolve-Selection $rest
            if ($sel.Count -eq 0) { Start-Sleep 2; continue }
            Write-Host ""
            Write-Host " Will uninstall: $(($sel | ForEach-Object { $_.Name }) -join ', ')" -ForegroundColor Magenta
            if ((Read-Host " Continue? (Y/N)").Trim().ToUpper() -ne 'Y') { continue }
            $results = foreach ($item in $sel) { Uninstall-App $item }
        }
        elseif ($c -eq 'G') {
            $results = Update-All
        }
        elseif ($c -eq 'S') {
            $results = Start-ConsoleTweaks
            if ($null -eq $results) { continue }
        }
        else {
            if ($c -eq 'A') {
                $sel = $script:Flat
            } elseif ($c -eq 'P') {
                $sel = foreach ($id in $defaultPack) { $script:Flat | Where-Object { $_.Id -eq $id } }
            } else {
                $sel = Resolve-Selection $choice
            }
            if (@($sel).Count -eq 0) {
                Write-Host " Nothing selected." -ForegroundColor Yellow
                Start-Sleep 2
                continue
            }
            $results = foreach ($item in $sel) { Install-App $item }
        }

        Show-Summary $results
        $again = Read-Host "Back to the menu? (Y/n)"
        if ($again.Trim().ToUpper() -eq 'N') { break }
    }

    Write-Host ""
    Write-Host " Bye!" -ForegroundColor Cyan
}

# =================================================================
#  GUI (WPF) - HPC Tech brand colors:
#  dark #0F1B1E / #111A1E, green #0E7C5A, mint #5FD4A3
# =================================================================

$script:LogoXaml = @'
<Canvas Width="478" Height="120">
  <Rectangle Width="120" Height="120" RadiusX="28" RadiusY="28" Fill="#FFFFFF"/>
  <Path Data="M36,32 V88 M84,32 V88" Stroke="#0F1B1E" StrokeThickness="14" StrokeStartLineCap="Round" StrokeEndLineCap="Round"/>
  <Path Data="M36,60 H84" Stroke="#0F1B1E" StrokeThickness="7"/>
  <Ellipse Canvas.Left="49.5" Canvas.Top="49.5" Width="21" Height="21" Fill="#0E7C5A"/>
  <Canvas>
    <Canvas.RenderTransform>
      <TransformGroup><ScaleTransform ScaleX="0.5" ScaleY="0.5"/><TranslateTransform X="160" Y="35"/></TransformGroup>
    </Canvas.RenderTransform>
    <Path Canvas.Left="0"   Stroke="#FFFFFF" StrokeThickness="16" Data="M8,0 V100 M60,0 V100 M8,50 H60"/>
    <Path Canvas.Left="90"  Stroke="#FFFFFF" StrokeThickness="16" Data="M8,100 V8 H37 A23,23 0 0 1 37,54 H8"/>
    <Path Canvas.Left="180" Stroke="#FFFFFF" StrokeThickness="16" Data="M68,8 H38 A30,30 0 0 0 8,38 V62 A30,30 0 0 0 38,92 H68"/>
    <Path Canvas.Left="298" Stroke="#5FD4A3" StrokeThickness="16" Data="M0,8 H68 M34,8 V100"/>
    <Path Canvas.Left="388" Stroke="#5FD4A3" StrokeThickness="16" Data="M68,8 H8 V92 H68 M8,50 H58"/>
    <Path Canvas.Left="478" Stroke="#5FD4A3" StrokeThickness="16" Data="M68,8 H38 A30,30 0 0 0 8,38 V62 A30,30 0 0 0 38,92 H68"/>
    <Path Canvas.Left="568" Stroke="#5FD4A3" StrokeThickness="16" Data="M8,0 V100 M60,0 V100 M8,50 H60"/>
  </Canvas>
</Canvas>
'@

$script:IconXaml = @'
<Viewbox xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" Width="64" Height="64">
  <Canvas Width="120" Height="120">
    <Rectangle Width="120" Height="120" RadiusX="28" RadiusY="28" Fill="#0F1B1E"/>
    <Path Data="M36,32 V88 M84,32 V88" Stroke="#FFFFFF" StrokeThickness="14" StrokeStartLineCap="Round" StrokeEndLineCap="Round"/>
    <Path Data="M36,60 H84" Stroke="#FFFFFF" StrokeThickness="7"/>
    <Ellipse Canvas.Left="49.5" Canvas.Top="49.5" Width="21" Height="21" Fill="#5FD4A3"/>
  </Canvas>
</Viewbox>
'@

$script:MainXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="HPC Tech &#8211; Alkalmaz&#225;s-telep&#237;t&#337;"
        Width="1120" Height="780" MinWidth="900" MinHeight="600"
        WindowStartupLocation="CenterScreen" Background="#111A1E"
        FontFamily="Segoe UI Variable Text, Segoe UI" FontSize="13" Foreground="#E8EEEF"
        UseLayoutRounding="True" SnapsToDevicePixels="True">
  <Window.Resources>
    <SolidColorBrush x:Key="Surface"      Color="#16242A"/>
    <SolidColorBrush x:Key="SurfaceHover" Color="#1C2E35"/>
    <SolidColorBrush x:Key="Line"         Color="#243940"/>
    <SolidColorBrush x:Key="LineHover"    Color="#335159"/>
    <SolidColorBrush x:Key="Muted"        Color="#8FA3A8"/>
    <SolidColorBrush x:Key="Mint"         Color="#5FD4A3"/>
    <SolidColorBrush x:Key="Green"        Color="#0E7C5A"/>

    <Style TargetType="ScrollBar">
      <Setter Property="Width" Value="8"/>
      <Setter Property="MinWidth" Value="8"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="ScrollBar">
            <Track x:Name="PART_Track" IsDirectionReversed="True">
              <Track.Thumb>
                <Thumb>
                  <Thumb.Template>
                    <ControlTemplate TargetType="Thumb"><Border Background="#2C434A" CornerRadius="4"/></ControlTemplate>
                  </Thumb.Template>
                </Thumb>
              </Track.Thumb>
            </Track>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style x:Key="Btn" TargetType="Button">
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="BorderBrush" Value="#2C434A"/>
      <Setter Property="Foreground" Value="#E8EEEF"/>
      <Setter Property="Padding" Value="16,9"/>
      <Setter Property="Margin" Value="8,0,0,0"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}"
                    BorderThickness="1" CornerRadius="8" Padding="{TemplateBinding Padding}">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
      <Style.Triggers>
        <Trigger Property="IsMouseOver" Value="True"><Setter Property="Background" Value="#1C2E35"/></Trigger>
        <Trigger Property="IsEnabled" Value="False"><Setter Property="Opacity" Value="0.4"/></Trigger>
      </Style.Triggers>
    </Style>
    <Style x:Key="PrimaryBtn" TargetType="Button" BasedOn="{StaticResource Btn}">
      <Setter Property="Background" Value="#0E7C5A"/>
      <Setter Property="BorderBrush" Value="#0E7C5A"/>
      <Setter Property="Foreground" Value="#FFFFFF"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="Padding" Value="22,9"/>
      <Style.Triggers>
        <Trigger Property="IsMouseOver" Value="True"><Setter Property="Background" Value="#11946C"/></Trigger>
        <Trigger Property="IsEnabled" Value="False"><Setter Property="Opacity" Value="0.4"/></Trigger>
      </Style.Triggers>
    </Style>
    <Style x:Key="DangerBtn" TargetType="Button" BasedOn="{StaticResource Btn}">
      <Setter Property="Foreground" Value="#E89090"/>
      <Setter Property="BorderBrush" Value="#4A2E31"/>
    </Style>
    <Style x:Key="SmallBtn" TargetType="Button" BasedOn="{StaticResource Btn}">
      <Setter Property="Padding" Value="12,6"/>
      <Setter Property="FontSize" Value="12"/>
      <Setter Property="Foreground" Value="#B8C6C9"/>
    </Style>

    <Style x:Key="NavTab" TargetType="RadioButton">
      <Setter Property="Foreground" Value="#8FA3A8"/>
      <Setter Property="FontSize" Value="14"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="Margin" Value="0,0,28,0"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="RadioButton">
            <Border x:Name="bd" BorderBrush="Transparent" BorderThickness="0,0,0,2" Padding="2,10,2,10" Background="Transparent">
              <ContentPresenter/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True"><Setter Property="Foreground" Value="#E8EEEF"/></Trigger>
              <Trigger Property="IsChecked" Value="True">
                <Setter Property="Foreground" Value="#5FD4A3"/>
                <Setter TargetName="bd" Property="BorderBrush" Value="#5FD4A3"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style x:Key="AppTile" TargetType="ToggleButton">
      <Setter Property="Width" Value="238"/>
      <Setter Property="MinHeight" Value="58"/>
      <Setter Property="Margin" Value="0,0,10,10"/>
      <Setter Property="Foreground" Value="#E8EEEF"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="ToggleButton">
            <Border x:Name="bd" Background="#16242A" BorderBrush="#243940" BorderThickness="1" CornerRadius="10" Padding="14,10">
              <Grid>
                <Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition Width="*"/></Grid.ColumnDefinitions>
                <Border x:Name="box" Width="18" Height="18" CornerRadius="5" BorderBrush="#3A555D" BorderThickness="1.5"
                        VerticalAlignment="Top" Margin="0,1,12,0">
                  <Path x:Name="tick" Data="M3,7.5 L6,10.5 L12,4" Stroke="#0F1B1E" StrokeThickness="2.2"
                        StrokeStartLineCap="Round" StrokeEndLineCap="Round" StrokeLineJoin="Round" Visibility="Collapsed"/>
                </Border>
                <ContentPresenter Grid.Column="1" VerticalAlignment="Center"/>
              </Grid>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="bd" Property="Background" Value="#1C2E35"/>
                <Setter TargetName="bd" Property="BorderBrush" Value="#335159"/>
              </Trigger>
              <Trigger Property="IsChecked" Value="True">
                <Setter TargetName="bd" Property="BorderBrush" Value="#5FD4A3"/>
                <Setter TargetName="box" Property="Background" Value="#5FD4A3"/>
                <Setter TargetName="box" Property="BorderBrush" Value="#5FD4A3"/>
                <Setter TargetName="tick" Property="Visibility" Value="Visible"/>
              </Trigger>
              <Trigger Property="IsEnabled" Value="False">
                <Setter TargetName="bd" Property="Opacity" Value="0.45"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style x:Key="SearchBox" TargetType="TextBox">
      <Setter Property="Foreground" Value="#E8EEEF"/>
      <Setter Property="CaretBrush" Value="#5FD4A3"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="TextBox">
            <Border Background="#16242A" BorderBrush="#243940" BorderThickness="1" CornerRadius="8" Padding="10,6">
              <ScrollViewer x:Name="PART_ContentHost" VerticalAlignment="Center"/>
            </Border>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style TargetType="ProgressBar">
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="ProgressBar">
            <Grid>
              <Border x:Name="PART_Track" Background="#1C2E35" CornerRadius="3"/>
              <Border x:Name="PART_Indicator" Background="#5FD4A3" CornerRadius="3" HorizontalAlignment="Left"/>
            </Grid>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
  </Window.Resources>

  <Grid>
    <Grid.RowDefinitions>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="*"/>
      <RowDefinition Height="Auto"/>
    </Grid.RowDefinitions>

    <!-- Header -->
    <Grid Grid.Row="0" Margin="28,22,28,0">
      <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
        <Viewbox x:Name="LogoHost" Height="34" Stretch="Uniform"/>
        <Border BorderBrush="#2C434A" BorderThickness="1,0,0,0" Margin="18,4,0,4" Padding="18,0,0,0">
          <TextBlock Text="Alkalmaz&#225;s-telep&#237;t&#337;" Foreground="#8FA3A8" FontSize="15" VerticalAlignment="Center"/>
        </Border>
      </StackPanel>
      <StackPanel HorizontalAlignment="Right" VerticalAlignment="Center">
        <TextBlock x:Name="PcInfo" Foreground="#C9D3D5" FontSize="12.5" HorizontalAlignment="Right"/>
        <TextBlock x:Name="WingetInfo" Foreground="#8FA3A8" FontSize="11.5" HorizontalAlignment="Right" Margin="0,2,0,0"/>
      </StackPanel>
    </Grid>

    <!-- Navigation -->
    <Border Grid.Row="1" Margin="28,18,28,0" BorderBrush="#243940" BorderThickness="0,0,0,1">
      <DockPanel LastChildFill="False">
        <StackPanel Orientation="Horizontal" DockPanel.Dock="Left">
          <RadioButton x:Name="NavApps"   Style="{StaticResource NavTab}" GroupName="nav" IsChecked="True" Content="Alkalmaz&#225;sok"/>
          <RadioButton x:Name="NavTweaks" Style="{StaticResource NavTab}" GroupName="nav" Content="Rendszerbe&#225;ll&#237;t&#225;sok"/>
          <RadioButton x:Name="NavLog"    Style="{StaticResource NavTab}" GroupName="nav" Content="Napl&#243;"/>
        </StackPanel>
        <StackPanel x:Name="AppsToolbar" Orientation="Horizontal" DockPanel.Dock="Right" VerticalAlignment="Center" Margin="0,0,0,6">
          <Grid Width="220">
            <TextBox x:Name="SearchBox" Style="{StaticResource SearchBox}"/>
            <TextBlock x:Name="SearchHint" Text="Keres&#233;s&#8230;" Foreground="#6E8287" Margin="12,0,0,0"
                       VerticalAlignment="Center" IsHitTestVisible="False"/>
          </Grid>
          <Button x:Name="BtnPack" Style="{StaticResource SmallBtn}" Content="Alapcsomag"/>
          <Button x:Name="BtnAll"  Style="{StaticResource SmallBtn}" Content="Mind"/>
          <Button x:Name="BtnNone" Style="{StaticResource SmallBtn}" Content="Egyik sem"/>
        </StackPanel>
        <StackPanel x:Name="TweaksToolbar" Orientation="Horizontal" DockPanel.Dock="Right" VerticalAlignment="Center" Margin="0,0,0,6" Visibility="Collapsed">
          <Button x:Name="BtnRecommended" Style="{StaticResource SmallBtn}" Content="Aj&#225;nlottak"/>
          <Button x:Name="BtnTweaksNone"  Style="{StaticResource SmallBtn}" Content="Egyik sem"/>
        </StackPanel>
      </DockPanel>
    </Border>

    <!-- Pages -->
    <Grid Grid.Row="2" Margin="28,16,12,12">
      <ScrollViewer x:Name="PageApps" VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled">
        <StackPanel x:Name="AppsPanel" Margin="0,0,12,0"/>
      </ScrollViewer>

      <Grid x:Name="PageTweaks" Visibility="Collapsed">
        <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="*"/></Grid.RowDefinitions>
        <TextBlock Foreground="#8FA3A8" Margin="0,0,0,14" TextWrapping="Wrap"
                   Text="A m&#243;dos&#237;t&#225;sok el&#337;tt automatikusan rendszer-vissza&#225;ll&#237;t&#225;si pont k&#233;sz&#252;l."/>
        <ScrollViewer Grid.Row="1" VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled">
          <WrapPanel x:Name="TweaksPanel" Margin="0,0,12,0"/>
        </ScrollViewer>
      </Grid>

      <Border x:Name="PageLog" Visibility="Collapsed" Background="#0B1417" BorderBrush="#243940" BorderThickness="1"
              CornerRadius="10" Padding="14,10" Margin="0,0,16,0">
        <RichTextBox x:Name="LogBox" IsReadOnly="True" Background="Transparent" BorderThickness="0"
                     Foreground="#B8C4C7" FontFamily="Cascadia Mono, Consolas" FontSize="12"
                     VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled">
          <FlowDocument PagePadding="0"><Paragraph Margin="0" LineHeight="18"/></FlowDocument>
        </RichTextBox>
      </Border>
    </Grid>

    <!-- Footer -->
    <Border Grid.Row="3" Background="#0F1B1E" BorderBrush="#243940" BorderThickness="0,1,0,0" Padding="28,14">
      <Grid>
        <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
        <StackPanel VerticalAlignment="Center" Margin="0,0,20,0">
          <TextBlock x:Name="StatusText" Foreground="#C9D3D5" TextTrimming="CharacterEllipsis" Text="El&#337;k&#233;sz&#237;t&#233;s&#8230;"/>
          <ProgressBar x:Name="Progress" Height="6" Margin="0,8,0,0" Maximum="1" Value="0" Visibility="Collapsed"/>
        </StackPanel>
        <StackPanel Grid.Column="1" Orientation="Horizontal">
          <Button x:Name="BtnRestart"   Style="{StaticResource Btn}"        Content="&#218;jraind&#237;t&#225;s most" Visibility="Collapsed"/>
          <Button x:Name="BtnCancel"    Style="{StaticResource DangerBtn}"  Content="Megszak&#237;t&#225;s" Visibility="Collapsed"/>
          <Button x:Name="BtnUpdate"    Style="{StaticResource Btn}"        Content="&#214;sszes friss&#237;t&#233;se"/>
          <Button x:Name="BtnUninstall" Style="{StaticResource DangerBtn}"  Content="Elt&#225;vol&#237;t&#225;s"/>
          <Button x:Name="BtnInstall"   Style="{StaticResource PrimaryBtn}" Content="Telep&#237;t&#233;s"/>
          <Button x:Name="BtnApply"     Style="{StaticResource PrimaryBtn}" Content="Be&#225;ll&#237;t&#225;sok alkalmaz&#225;sa" Visibility="Collapsed"/>
        </StackPanel>
      </Grid>
    </Border>
  </Grid>
</Window>
'@

# ---------------- Worker (background runspace) scripts ----------------
# They run in a separate runspace so the window never freezes. They talk
# to the UI only through $sync.Queue; the UI drains it with a timer.

$script:WorkerInit = @'
$ErrorActionPreference = 'Continue'
$ProgressPreference    = 'SilentlyContinue'
. ([scriptblock]::Create($sync.Engine))
function Write-Out([string]$Text, [string]$Color = 'Gray') { $sync.Queue.Enqueue(@{ T = 'log'; Text = $Text; Color = $Color }) }
function Send-UI([hashtable]$Msg) { $sync.Queue.Enqueue($Msg) }
$script:CaptureNative = $true
$script:Manufacturer  = $sync.Manufacturer
'@

$script:JobStartup = @'
Write-Out 'Checking winget...' 'Cyan'
$v = Initialize-Winget
if (-not $script:WingetExe) { Send-UI @{ T = 'fatal' }; return }
Write-Out 'Detecting installed apps...' 'Cyan'
$ids = Get-InstalledIds
Send-UI @{ T = 'ready'; Version = "$v"; Installed = $ids }
'@

$script:JobApps = @'
$items = @($sync.JobItems); $mode = $sync.JobMode
$n = $items.Count; $i = 0; $results = @()
foreach ($it in $items) { Send-UI @{ T = 'status'; Num = $it.Num; Status = 'Queued' } }
foreach ($it in $items) {
    if ($sync.Cancel) { Send-UI @{ T = 'status'; Num = $it.Num; Status = 'Cancelled' }; continue }
    Send-UI @{ T = 'progress'; Done = $i; Total = $n; Name = $it.Name }
    Send-UI @{ T = 'status'; Num = $it.Num; Status = 'Running' }
    if ($mode -eq 'uninstall') { $r = Uninstall-App $it } else { $r = Install-App $it }
    $i++
    Send-UI @{ T = 'status'; Num = $it.Num; Status = $r.Status }
    $results += $r
}
Send-UI @{ T = 'done'; Results = $results }
'@

$script:JobUpdate = @'
Send-UI @{ T = 'progress'; Done = 0; Total = 1; Name = 'winget upgrade --all' }
$results = Update-All
Send-UI @{ T = 'done'; Results = $results }
'@

$script:JobTweaks = @'
$all = @(Get-Tweaks)
$sel = @(foreach ($id in $sync.JobTweaks) { $all | Where-Object { $_.Id -eq $id } })
Send-UI @{ T = 'progress'; Done = 0; Total = ($sel.Count + 1); Name = 'Restore point' }
New-RestorePoint
$results = @(); $i = 1; $explorer = $false
foreach ($t in $sel) {
    if ($sync.Cancel) { Send-UI @{ T = 'tweak'; Id = $t.Id; Status = 'Cancelled' }; continue }
    Send-UI @{ T = 'progress'; Done = $i; Total = ($sel.Count + 1); Name = $t.Name }
    Send-UI @{ T = 'tweak'; Id = $t.Id; Status = 'Running' }
    $s = Invoke-Tweak $t
    $i++
    if ($t.Explorer -and $s -eq 'OK') { $explorer = $true }
    Send-UI @{ T = 'tweak'; Id = $t.Id; Status = $s }
    $results += [pscustomobject]@{ Name = $t.Name; Status = $s; Via = '-' }
}
if ($explorer) { Restart-Explorer }
Send-UI @{ T = 'done'; Results = $results }
'@

# ---------------- GUI helpers (run on the UI thread) ----------------

function New-Brush([string]$hex) { (New-Object Windows.Media.BrushConverter).ConvertFromString($hex) }

function New-Text([string]$Text, [double]$Size, $Brush, [switch]$Bold, [switch]$Wrap) {
    $tb = New-Object Windows.Controls.TextBlock
    $tb.Text = $Text
    $tb.FontSize = $Size
    $tb.Foreground = $Brush
    if ($Bold) { $tb.FontWeight = [Windows.FontWeights]::SemiBold }
    if ($Wrap) { $tb.TextWrapping = 'Wrap' } else { $tb.TextTrimming = 'CharacterEllipsis' }
    return $tb
}

function Add-LogLine([string]$Text, [string]$Color) {
    $G = $script:G
    $brush = $G.LogBrushes[$Color]
    if (-not $brush) { $brush = $G.LogBrushes['Gray'] }
    $run = New-Object Windows.Documents.Run $Text
    $run.Foreground = $brush
    $G.LogPara.Inlines.Add($run)
    $G.LogPara.Inlines.Add((New-Object Windows.Documents.LineBreak))
    $G.LogBox.ScrollToEnd()
    if ($G.LogWriter) { try { $G.LogWriter.WriteLine($Text) } catch {} }
}

function Set-Sub($sub, [string]$Text, $Brush) {
    $sub.Text = $Text
    $sub.Foreground = $Brush
    $sub.Visibility = if ($Text) { 'Visible' } else { 'Collapsed' }
}

function Get-StatusView([string]$Status, [string]$Mode) {
    $B = $script:G.Brushes
    switch ($Status) {
        'Queued'       { return @{ Text = (T 'Sorban \u00e1ll'); Brush = $B.Muted } }
        'Running'      {
            if ($Mode -eq 'uninstall') { return @{ Text = (T 'Elt\u00e1vol\u00edt\u00e1s...'); Brush = $B.Mint } }
            if ($Mode -eq 'tweaks')    { return @{ Text = (T 'Alkalmaz\u00e1s...'); Brush = $B.Mint } }
            return @{ Text = (T 'Telep\u00edt\u00e9s...'); Brush = $B.Mint }
        }
        'OK'           {
            if ($Mode -eq 'uninstall') { return @{ Text = (T 'Elt\u00e1vol\u00edtva'); Brush = $B.Muted } }
            if ($Mode -eq 'tweaks')    { return @{ Text = (T 'Alkalmazva'); Brush = $B.Mint } }
            return @{ Text = (T 'Telep\u00edtve'); Brush = $B.Mint }
        }
        'Already'      { return @{ Text = (T 'M\u00e1r telep\u00edtve, naprak\u00e9sz'); Brush = $B.Mint } }
        'Reboot'       { return @{ Text = (T '\u00dajraind\u00edt\u00e1s sz\u00fcks\u00e9ges'); Brush = $B.Amber } }
        'Skipped'      { return @{ Text = (T 'Kihagyva (nem ehhez a g\u00e9phez)'); Brush = $B.Muted } }
        'NotInstalled' { return @{ Text = (T 'Nincs telep\u00edtve'); Brush = $B.Muted } }
        'Cancelled'    { return @{ Text = (T 'Megszak\u00edtva'); Brush = $B.Muted } }
        default        { return @{ Text = (T 'Hiba \u2013 r\u00e9szletek a Napl\u00f3ban'); Brush = $B.Danger } }
    }
}

function Set-TileStatus([int]$Num, [string]$Status) {
    $tile = $script:G.Tiles[$Num]
    if (-not $tile) { return }
    $v = Get-StatusView $Status $script:G.JobMode
    Set-Sub $tile.Sub $v.Text $v.Brush
    if ($Status -in 'OK', 'Already', 'Reboot') { $tile.Installed = ($script:G.JobMode -ne 'uninstall') }
}

function Set-TweakStatus([string]$Id, [string]$Status) {
    $tile = $script:G.TweakTiles[$Id]
    if (-not $tile) { return }
    $v = Get-StatusView $Status 'tweaks'
    Set-Sub $tile.Sub $v.Text $v.Brush
}

function Update-InstallButton {
    $G = $script:G
    $n = $G.Order.Count
    $label = T 'Telep\u00edt\u00e9s'
    if ($n -gt 0) { $label = "$label ($n)" }
    $G.BtnInstall.Content = $label
}

function Set-Busy([bool]$Busy) {
    $G = $script:G
    $G.Busy = $Busy
    $enabled = (-not $Busy) -and $G.Ready
    foreach ($b in 'BtnInstall', 'BtnUninstall', 'BtnUpdate', 'BtnApply', 'BtnPack', 'BtnAll', 'BtnNone', 'BtnRecommended', 'BtnTweaksNone') {
        $G[$b].IsEnabled = $enabled
    }
    $G.AppsPanel.IsHitTestVisible   = -not $Busy
    $G.TweaksPanel.IsHitTestVisible = -not $Busy
    $G.BtnCancel.Visibility = if ($Busy -and $G.Ready) { 'Visible' } else { 'Collapsed' }
    $G.BtnCancel.IsEnabled  = $true
    $G.Progress.Visibility  = if ($Busy -and $G.Ready) { 'Visible' } else { 'Collapsed' }
}

function Start-WorkerJob([string]$Job, [string]$Mode) {
    $G = $script:G
    $G.Cancel  = $false
    $G.JobMode = $Mode
    $G.Progress.Value = 0
    $G.BtnRestart.Visibility = 'Collapsed'
    $ps = [powershell]::Create()
    $ps.Runspace = $G.Runspace
    $wrapped = "try {`n$Job`n} catch { Write-Out ('[!!] ' + `$_.Exception.Message) 'Red' } finally { `$sync.Queue.Enqueue(@{ T = 'finished' }) }"
    [void]$ps.AddScript($wrapped)
    $G.PS     = $ps
    $G.Handle = $ps.BeginInvoke()
    Set-Busy $true
}

function Show-Page([string]$Page) {
    $G = $script:G
    $isApps = $Page -eq 'apps'; $isTweaks = $Page -eq 'tweaks'
    $G.PageApps.Visibility      = if ($isApps)   { 'Visible' } else { 'Collapsed' }
    $G.PageTweaks.Visibility    = if ($isTweaks) { 'Visible' } else { 'Collapsed' }
    $G.PageLog.Visibility       = if ($Page -eq 'log') { 'Visible' } else { 'Collapsed' }
    $G.AppsToolbar.Visibility   = if ($isApps)   { 'Visible' } else { 'Collapsed' }
    $G.TweaksToolbar.Visibility = if ($isTweaks) { 'Visible' } else { 'Collapsed' }
    foreach ($b in 'BtnInstall', 'BtnUninstall', 'BtnUpdate') { $G[$b].Visibility = if ($isTweaks) { 'Collapsed' } else { 'Visible' } }
    $G.BtnApply.Visibility      = if ($isTweaks) { 'Visible' } else { 'Collapsed' }
}

function Invoke-Filter {
    $G = $script:G
    $q = [Management.Automation.WildcardPattern]::Escape($G.SearchBox.Text.Trim())
    $G.SearchHint.Visibility = if ($G.SearchBox.Text) { 'Collapsed' } else { 'Visible' }
    foreach ($cat in $G.Cats) {
        $any = $false
        foreach ($tile in $cat.Tiles) {
            $show = (-not $q) -or ($tile.Item.Name -like "*$q*") -or ($tile.Item.Id -like "*$q*")
            $tile.Btn.Visibility = if ($show) { 'Visible' } else { 'Collapsed' }
            if ($show) { $any = $true }
        }
        $cat.Header.Visibility = if ($any) { 'Visible' } else { 'Collapsed' }
        $cat.Wrap.Visibility   = if ($any) { 'Visible' } else { 'Collapsed' }
    }
}

function Clear-AppSelection {
    foreach ($tile in $script:G.Tiles.Values) { $tile.Btn.IsChecked = $false }
    $script:G.Order.Clear()
    Update-InstallButton
}

function Build-AppTiles {
    $G = $script:G
    $style = $G.Window.FindResource('AppTile')
    $first = $true
    # group by category, keeping the order of apps.json
    $groups = [ordered]@{}
    foreach ($item in $G.Flat) {
        if (-not $groups.Contains($item.Category)) { $groups[$item.Category] = New-Object System.Collections.ArrayList }
        [void]$groups[$item.Category].Add($item)
    }
    foreach ($catName in $groups.Keys) {
        $header = New-Text ($catName.ToUpper()) 11.5 $G.Brushes.Mint -Bold
        $header.Margin = if ($first) { '0,2,0,10' } else { '0,14,0,10' }
        $first = $false
        $wrap = New-Object Windows.Controls.WrapPanel
        $cat = @{ Header = $header; Wrap = $wrap; Tiles = @() }

        foreach ($item in $groups[$catName]) {
            $btn = New-Object Windows.Controls.Primitives.ToggleButton
            $btn.Style = $style
            $btn.Tag = $item.Num
            $stack = New-Object Windows.Controls.StackPanel
            $name = New-Text $item.Name 13.5 $G.Brushes.Text -Bold
            $sub  = New-Text '' 11.5 $G.Brushes.Muted
            $sub.Margin = '0,2,0,0'
            [void]$stack.Children.Add($name)
            [void]$stack.Children.Add($sub)
            $btn.Content = $stack
            $tile = @{ Btn = $btn; Sub = $sub; Item = $item; Installed = $false }

            if (-not (Test-OemMatch $item)) {
                $btn.IsEnabled = $false
                Set-Sub $sub (T 'Nem ehhez a g\u00e9phez') $G.Brushes.Muted
            } else {
                Set-Sub $sub '' $G.Brushes.Muted
            }

            $btn.Add_Checked({ param($s, $e)
                $num = [int]$s.Tag
                if (-not $script:G.Order.Contains($num)) { [void]$script:G.Order.Add($num) }
                Update-InstallButton
            })
            $btn.Add_Unchecked({ param($s, $e)
                $script:G.Order.Remove([int]$s.Tag)
                Update-InstallButton
            })

            [void]$wrap.Children.Add($btn)
            $G.Tiles[[int]$item.Num] = $tile
            $cat.Tiles += $tile
        }
        [void]$G.AppsPanel.Children.Add($header)
        [void]$G.AppsPanel.Children.Add($wrap)
        $G.Cats += $cat
    }
}

function Build-TweakTiles {
    $G = $script:G
    $style = $G.Window.FindResource('AppTile')
    foreach ($t in (Get-Tweaks)) {
        $btn = New-Object Windows.Controls.Primitives.ToggleButton
        $btn.Style = $style
        $btn.Width = 486
        $btn.Tag = $t.Id
        $stack = New-Object Windows.Controls.StackPanel
        $title = New-Object Windows.Controls.StackPanel
        $title.Orientation = 'Horizontal'
        [void]$title.Children.Add((New-Text $t.Name 13.5 $G.Brushes.Text -Bold))
        if ($t.Recommended) {
            $badge = New-Text (T 'AJ\u00c1NLOTT') 10 $G.Brushes.Mint -Bold
            $badge.Margin = '10,2,0,0'
            [void]$title.Children.Add($badge)
        }
        $desc = New-Text $t.Desc 12 $G.Brushes.Muted -Wrap
        $desc.Margin = '0,3,0,0'
        $sub = New-Text '' 11.5 $G.Brushes.Mint
        $sub.Margin = '0,4,0,0'
        Set-Sub $sub '' $G.Brushes.Mint
        [void]$stack.Children.Add($title)
        [void]$stack.Children.Add($desc)
        [void]$stack.Children.Add($sub)
        $btn.Content = $stack
        [void]$G.TweaksPanel.Children.Add($btn)
        $G.TweakTiles[$t.Id] = @{ Btn = $btn; Sub = $sub; Tweak = $t }
    }
}

function Select-RecommendedTweaks {
    foreach ($tile in $script:G.TweakTiles.Values) { $tile.Btn.IsChecked = [bool]$tile.Tweak.Recommended }
}

function Invoke-QueueMessage($msg) {
    $G = $script:G
    switch ($msg.T) {
        'log'      { Add-LogLine $msg.Text $msg.Color }
        'status'   { Set-TileStatus $msg.Num $msg.Status }
        'tweak'    { Set-TweakStatus $msg.Id $msg.Status }
        'progress' {
            $G.Progress.Maximum = [Math]::Max(1, $msg.Total)
            $G.Progress.Value   = $msg.Done
            $G.StatusText.Text  = "{0}/{1}  {2}  {3}" -f ($msg.Done + 1), $msg.Total, [char]0x00B7, $msg.Name
        }
        'ready'    {
            $G.Ready = $true
            $G.WingetInfo.Text = "winget $($msg.Version)"
            $installed = @($msg.Installed)
            foreach ($tile in $G.Tiles.Values) {
                if ($installed -contains $tile.Item.Id -or ($tile.Item.Choco -and $installed -contains $tile.Item.Choco)) {
                    $tile.Installed = $true
                    if ($tile.Btn.IsEnabled) { Set-Sub $tile.Sub (T 'Telep\u00edtve') $G.Brushes.Mint }
                }
            }
            $G.StatusText.Text = T 'K\u00e9sz. V\u00e1lassz alkalmaz\u00e1sokat \u2013 minden telep\u00edt\u00e9s csendes (silent) m\u00f3dban fut.'
        }
        'fatal'    {
            $G.StatusText.Text = T 'A winget nem el\u00e9rhet\u0151.'
            [Windows.MessageBox]::Show($G.Window,
                (T 'A winget nem el\u00e9rhet\u0151, \u00e9s nem siker\u00fclt telep\u00edteni.\n\nTelep\u00edtsd az App Installert a Microsoft Store-b\u00f3l (https://aka.ms/getwinget), majd ind\u00edtsd \u00fajra a telep\u00edt\u0151t.'),
                'HPC Tech', 'OK', 'Error') | Out-Null
        }
        'done'     {
            $results = @($msg.Results)
            $ok   = @($results | Where-Object { $_.Status -in 'OK', 'Already', 'Reboot' }).Count
            $fail = @($results | Where-Object { $_.Status -eq 'Failed' }).Count
            $text = (T 'K\u00e9sz: {0} sikeres, {1} hiba.') -f $ok, $fail
            if ($fail -gt 0) { $text += ' ' + (T 'R\u00e9szletek a Napl\u00f3ban.') }
            if ($results | Where-Object { $_.Status -eq 'Reboot' }) {
                $text += ' ' + (T '\u00dajraind\u00edt\u00e1s sz\u00fcks\u00e9ges.')
                $G.BtnRestart.Visibility = 'Visible'
            }
            if ($G.Cancel) { $text = (T 'Megszak\u00edtva. ') + $text }
            $G.StatusText.Text = $text
            $G.Progress.Value = $G.Progress.Maximum
            if ($G.JobMode -in 'install', 'uninstall') { Clear-AppSelection }
            Add-LogLine '' 'Gray'
            Add-LogLine ("==== " + $text) 'Cyan'
        }
        'finished' {
            try { [void]$G.PS.EndInvoke($G.Handle) } catch {}
            try { $G.PS.Dispose() } catch {}
            $G.PS = $null
            Set-Busy $false
        }
    }
}

function Start-Gui($catalog) {
    Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase -ErrorAction Stop
    try {
        Add-Type -Namespace HpcTech -Name Native -ErrorAction Stop -MemberDefinition @'
[DllImport("dwmapi.dll")] public static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, ref int value, int size);
[DllImport("kernel32.dll")] public static extern IntPtr GetConsoleWindow();
[DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
'@
    } catch {}

    $G = [hashtable]::Synchronized(@{})
    $script:G = $G
    $G.Queue        = New-Object 'System.Collections.Concurrent.ConcurrentQueue[object]'
    $G.Engine       = $script:EngineSource.ToString()
    $G.Manufacturer = $script:Manufacturer
    $G.Flat         = $catalog.Flat
    $G.DefaultPack  = $catalog.DefaultPack
    $G.Tiles        = @{}
    $G.TweakTiles   = @{}
    $G.Cats         = @()
    $G.Order        = New-Object System.Collections.ArrayList
    $G.Ready        = $false
    $G.Busy         = $true
    $G.Brushes = @{
        Text   = New-Brush '#E8EEEF'; Muted = New-Brush '#8FA3A8'; Mint = New-Brush '#5FD4A3'
        Amber  = New-Brush '#E5B567'; Danger = New-Brush '#E89090'
    }
    $G.LogBrushes = @{
        Gray = New-Brush '#B8C4C7'; DarkGray = New-Brush '#6E8287'; White = New-Brush '#E8EEEF'
        Green = New-Brush '#5FD4A3'; Cyan = New-Brush '#8FD9E8'; Yellow = New-Brush '#E5B567'
        Red = New-Brush '#E89090'; Magenta = New-Brush '#D7A1E0'
    }
    if ($script:LogPath) {
        try { $G.LogWriter = New-Object IO.StreamWriter($script:LogPath, $true); $G.LogWriter.AutoFlush = $true } catch {}
    }

    $window = [Windows.Markup.XamlReader]::Parse($script:MainXaml)
    $G.Window = $window
    foreach ($n in 'LogoHost', 'PcInfo', 'WingetInfo', 'NavApps', 'NavTweaks', 'NavLog', 'AppsToolbar', 'TweaksToolbar',
                   'SearchBox', 'SearchHint', 'BtnPack', 'BtnAll', 'BtnNone', 'BtnRecommended', 'BtnTweaksNone',
                   'PageApps', 'AppsPanel', 'PageTweaks', 'TweaksPanel', 'PageLog', 'LogBox',
                   'StatusText', 'Progress', 'BtnRestart', 'BtnCancel', 'BtnUpdate', 'BtnUninstall', 'BtnInstall', 'BtnApply') {
        $G[$n] = $window.FindName($n)
    }
    $G.LogPara = $G.LogBox.Document.Blocks.FirstBlock

    # Logo (vector, from the brand SVG) and window icon
    $G.LogoHost.Child = [Windows.Markup.XamlReader]::Parse($script:LogoXaml.Replace('<Canvas Width="478"', '<Canvas xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" Width="478"'))
    try {
        $iv = [Windows.Markup.XamlReader]::Parse($script:IconXaml)
        $iv.Measure((New-Object Windows.Size 64, 64))
        $iv.Arrange((New-Object Windows.Rect 0, 0, 64, 64))
        $rtb = New-Object Windows.Media.Imaging.RenderTargetBitmap 64, 64, 96, 96, ([Windows.Media.PixelFormats]::Pbgra32)
        $rtb.Render($iv)
        $window.Icon = $rtb
    } catch {}

    $G.PcInfo.Text = ("{0} {1}" -f $script:Manufacturer, $script:Model).Trim()
    $G.WingetInfo.Text = T 'winget ellen\u0151rz\u00e9se...'

    Build-AppTiles
    Build-TweakTiles
    Update-InstallButton
    Set-Busy $true

    # ---- Events ----
    $G.NavApps.Add_Checked({ Show-Page 'apps' })
    $G.NavTweaks.Add_Checked({ Show-Page 'tweaks' })
    $G.NavLog.Add_Checked({ Show-Page 'log' })
    $G.SearchBox.Add_TextChanged({ Invoke-Filter })

    $G.BtnNone.Add_Click({ Clear-AppSelection })
    $G.BtnAll.Add_Click({
        foreach ($tile in ($script:G.Tiles.GetEnumerator() | Sort-Object Name)) {
            $t = $tile.Value
            if ($t.Btn.IsEnabled -and $t.Btn.Visibility -eq 'Visible') { $t.Btn.IsChecked = $true }
        }
    })
    $G.BtnPack.Add_Click({
        Clear-AppSelection
        foreach ($id in $script:G.DefaultPack) {
            foreach ($t in $script:G.Tiles.Values) { if ($t.Item.Id -eq $id -and $t.Btn.IsEnabled) { $t.Btn.IsChecked = $true } }
        }
    })
    $G.BtnRecommended.Add_Click({ Select-RecommendedTweaks })
    $G.BtnTweaksNone.Add_Click({ foreach ($t in $script:G.TweakTiles.Values) { $t.Btn.IsChecked = $false } })

    $G.BtnInstall.Add_Click({
        $G = $script:G
        if ($G.Order.Count -eq 0) { $G.StatusText.Text = T 'Nincs kiv\u00e1lasztott alkalmaz\u00e1s.'; return }
        $G.JobItems = @(foreach ($num in $G.Order) { $G.Tiles[[int]$num].Item })
        Start-WorkerJob $script:JobApps 'install'
    })
    $G.BtnUninstall.Add_Click({
        $G = $script:G
        if ($G.Order.Count -eq 0) { $G.StatusText.Text = T 'Jel\u00f6ld ki az elt\u00e1vol\u00edtand\u00f3 alkalmaz\u00e1sokat.'; return }
        $items = @(foreach ($num in $G.Order) { $G.Tiles[[int]$num].Item })
        $names = ($items | ForEach-Object { $_.Name }) -join "`n"
        $answer = [Windows.MessageBox]::Show($G.Window, ((T 'Biztosan elt\u00e1vol\u00edtod ezeket?') + "`n`n" + $names), 'HPC Tech', 'YesNo', 'Warning')
        if ($answer -ne 'Yes') { return }
        $G.JobItems = $items
        Start-WorkerJob $script:JobApps 'uninstall'
    })
    $G.BtnUpdate.Add_Click({ Start-WorkerJob $script:JobUpdate 'update' })
    $G.BtnApply.Add_Click({
        $G = $script:G
        $ids = @(foreach ($t in $G.TweakTiles.Values) { if ($t.Btn.IsChecked) { $t.Tweak.Id } })
        if ($ids.Count -eq 0) { $G.StatusText.Text = T 'Nincs kiv\u00e1lasztott be\u00e1ll\u00edt\u00e1s.'; return }
        # keep the catalog order
        $G.JobTweaks = @(foreach ($tw in (Get-Tweaks)) { if ($ids -contains $tw.Id) { $tw.Id } })
        Start-WorkerJob $script:JobTweaks 'tweaks'
    })
    $G.BtnCancel.Add_Click({
        $script:G.Cancel = $true
        $script:G.BtnCancel.IsEnabled = $false
        $script:G.StatusText.Text = T 'Megszak\u00edt\u00e1s az aktu\u00e1lis l\u00e9p\u00e9s ut\u00e1n...'
    })
    $G.BtnRestart.Add_Click({
        $answer = [Windows.MessageBox]::Show($script:G.Window, (T '\u00dajraind\u00edtod most a sz\u00e1m\u00edt\u00f3g\u00e9pet?'), 'HPC Tech', 'YesNo', 'Question')
        if ($answer -eq 'Yes') { Restart-Computer -Force }
    })

    $window.Add_SourceInitialized({
        try {
            $h = (New-Object Windows.Interop.WindowInteropHelper $script:G.Window).Handle
            $on = 1;              [void][HpcTech.Native]::DwmSetWindowAttribute($h, 20, [ref]$on, 4)        # dark title bar
            $color = 0x001E1A11;  [void][HpcTech.Native]::DwmSetWindowAttribute($h, 35, [ref]$color, 4)     # caption #111A1E (Win 11)
        } catch {}
    })
    $window.Add_Loaded({
        if ($script:Relaunched) { try { [void][HpcTech.Native]::ShowWindow([HpcTech.Native]::GetConsoleWindow(), 0) } catch {} }
        $rs = [runspacefactory]::CreateRunspace()
        $rs.ThreadOptions = 'ReuseThread'
        $rs.Open()
        $rs.SessionStateProxy.SetVariable('sync', $script:G)
        $script:G.Runspace = $rs
        Start-WorkerJob ($script:WorkerInit + "`n" + $script:JobStartup) 'startup'
    })
    $window.Add_Closing({ param($s, $e)
        if ($script:G.Busy -and $script:G.Ready) {
            $answer = [Windows.MessageBox]::Show($script:G.Window, (T 'Egy m\u0171velet m\u00e9g fut. Biztosan kil\u00e9psz?'), 'HPC Tech', 'YesNo', 'Warning')
            if ($answer -ne 'Yes') { $e.Cancel = $true }
        }
    })

    $timer = New-Object Windows.Threading.DispatcherTimer
    $timer.Interval = [TimeSpan]::FromMilliseconds(120)
    $timer.Add_Tick({
        $msg = $null
        $n = 0
        while ($n -lt 400 -and $script:G.Queue.TryDequeue([ref]$msg)) {
            $n++
            try { Invoke-QueueMessage $msg } catch {}
        }
    })
    $timer.Start()

    [void]$window.ShowDialog()

    $timer.Stop()
    if ($G.PS) { try { [void]$G.PS.BeginStop($null, $null) } catch {} }
    if ($G.LogWriter) { try { $G.LogWriter.Dispose() } catch {} }
}

# =================================================================
#  Main
# =================================================================

function Main {
    if (-not (Test-Admin)) {
        Write-Host "Elevation required - restarting as Administrator..." -ForegroundColor Yellow
        Restart-Self -Elevate
        return
    }

    $wantGui = -not $env:HPCTECH_CONSOLE

    # WPF needs an STA thread (PowerShell 7 is MTA) -> relaunch in Windows PowerShell
    if ($wantGui -and [Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') {
        Restart-Self
        return
    }

    try { $Host.UI.RawUI.WindowTitle = 'HPC Tech App Installer' } catch {}
    $script:LogPath = Join-Path $env:TEMP ("hpctech-installer_{0:yyyyMMdd_HHmmss}.log" -f (Get-Date))

    try {
        $cs = Get-CimInstance Win32_ComputerSystem -ErrorAction Stop
        $script:Manufacturer = "$($cs.Manufacturer)".Trim()
        $script:Model        = "$($cs.Model)".Trim()
    } catch { $script:Manufacturer = 'Unknown'; $script:Model = '' }

    Write-Host "Loading the app list..." -ForegroundColor Yellow
    $catalog = Get-Catalog
    if (-not $catalog) { Read-Host "Press Enter to exit"; return }

    if ($wantGui) {
        try {
            Start-Gui $catalog
            return
        } catch {
            try { [void][HpcTech.Native]::ShowWindow([HpcTech.Native]::GetConsoleWindow(), 5) } catch {}
            Write-Host "[!] The GUI could not start: $($_.Exception.Message)" -ForegroundColor Red
            Write-Host "    Falling back to the console menu..." -ForegroundColor Yellow
            Start-Sleep -Seconds 3
        }
    }
    Start-Console $catalog
}

try {
    Main
} catch {
    try { [void][HpcTech.Native]::ShowWindow([HpcTech.Native]::GetConsoleWindow(), 5) } catch {}
    Write-Host ""
    Write-Host "[!] Unexpected error: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host "    $($_.InvocationInfo.PositionMessage)" -ForegroundColor DarkGray
    Read-Host "Press Enter to exit"
} finally {
    try { Stop-Transcript | Out-Null } catch {}
}
