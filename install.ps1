<#
=================================================================
  Bootstrap launcher for the HPC Tech App Installer
  -----------------------------------------------------------------
  Downloads and runs the main installer (Install-Apps.ps1).

      irm https://installer.hpctech.hu | iex
=================================================================
#>

$mainScript = "https://raw.githubusercontent.com/hagyopatrik/hpctech-installer/main/Install-Apps.ps1"

# Older Windows 10 builds default to TLS 1.0, which GitHub rejects
try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
} catch {}

Write-Host "Fetching the latest installer..." -ForegroundColor Cyan

try {
    $code = Invoke-RestMethod -Uri $mainScript -UseBasicParsing -ErrorAction Stop
}
catch {
    Write-Host "[!] Failed to download the installer." -ForegroundColor Red
    Write-Host "    URL: $mainScript" -ForegroundColor DarkGray
    Write-Host "    $($_.Exception.Message)" -ForegroundColor DarkGray
    Read-Host "Press Enter to exit"
    return
}

Invoke-Expression $code
