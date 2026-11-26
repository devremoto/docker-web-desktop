<#
.SYNOPSIS
    Starts Docker Web Desktop (target of the Start Menu / Desktop shortcut).
    Makes sure Docker Engine is running in WSL, starts the containers and opens the browser.
#>
param([switch]$NoBrowser)

$ErrorActionPreference = 'Stop'
$env:WSL_UTF8 = '1'

$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$DataDir = Join-Path $env:ProgramData 'DockerWebDesktop'
$StateFile = Join-Path $DataDir 'state.json'
$HiddenRunner = Join-Path $DataDir 'run-hidden.vbs'
$FrontendUrl = 'http://localhost:5174'

function Show-Error([string]$Message) {
    Add-Type -AssemblyName PresentationFramework
    [void][System.Windows.MessageBox]::Show($Message, 'Docker Web Desktop', 'OK', 'Error')
}

function Test-Url([string]$Url) {
    try { return (Invoke-WebRequest -UseBasicParsing -Uri $Url -TimeoutSec 3).StatusCode -lt 500 }
    catch { return $false }
}

try {
    $distro = $null
    if (Test-Path $StateFile) { $distro = (Get-Content -Raw $StateFile | ConvertFrom-Json).distro }
    if (-not $distro) { $distro = [Environment]::GetEnvironmentVariable('DOCKER_WSL_DISTRO', 'Machine') }
    if (-not $distro) { throw 'Docker Web Desktop is not installed yet. Run install.cmd first.' }

    if (-not (Test-Url $FrontendUrl)) {
        # Keep-alive is idempotent (flock), so starting it again when it already runs is harmless.
        if (Test-Path $HiddenRunner) {
            Start-Process -FilePath 'wscript.exe' -ArgumentList "`"$HiddenRunner`" wsl.exe -d $distro -u root -e /usr/local/bin/dwd-keepalive"
        }
        & wsl.exe -d $distro -u root -e /usr/local/bin/dwd-engine-start | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "Docker Engine did not start in the WSL distro '$distro'. Run install.cmd again to repair it." }

        & wsl.exe -d $distro -u root --cd $RepoRoot -e docker compose up -d | Out-Null
        if ($LASTEXITCODE -ne 0) { throw 'Could not start the application containers (docker compose up). Run install.cmd again to repair it.' }

        $deadline = (Get-Date).AddMinutes(2)
        while (-not (Test-Url $FrontendUrl) -and (Get-Date) -lt $deadline) { Start-Sleep -Seconds 2 }
    }
    if (-not $NoBrowser) { Start-Process $FrontendUrl }
}
catch {
    Show-Error $_.Exception.Message
    exit 1
}
