<#
.SYNOPSIS
    Guided, idempotent installer for Docker Web Desktop on Windows - no Docker Desktop required.

.DESCRIPTION
    1. Enables the Windows features WSL2 needs (and resumes by itself after the restart).
    2. Installs / updates WSL and a Linux distro (Ubuntu by default, or reuses an existing one).
    3. Installs Docker Engine + Docker Compose inside that distro, with systemd.
    4. Makes `docker` and `docker-compose` work from any Windows terminal, and exposes the
       Docker API on tcp://127.0.0.1:2375 (DOCKER_HOST) for Windows tools.
    5. Keeps the engine running in the background from sign-in, like Docker Desktop does.
    6. Builds and starts the application, adds Start Menu / Desktop shortcuts and opens the app.

    Every step checks the current state first, so running it again only repairs what is missing.

.EXAMPLE
    install.cmd                      # guided install (double-click)
    install.cmd -Unattended          # no questions, uses the defaults
    install.cmd -Distro Ubuntu-24.04 # pick the WSL distro
    install.cmd -NoLaunch            # do not open the app when setup finishes
    install.cmd -Uninstall           # remove the integration (keeps the distro and its data)
#>
[CmdletBinding()]
param(
    [string]$Distro = '',
    [switch]$Resume,
    [switch]$Unattended,
    [switch]$SkipApp,
    [switch]$NoLaunch,
    [switch]$NoTcp,
    [switch]$Uninstall,
    [switch]$Purge,
    [string]$ForUser = ''
)

$ErrorActionPreference = 'Stop'
$env:WSL_UTF8 = '1'   # make wsl.exe print UTF-8 instead of UTF-16

function Test-Admin {
    $principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

# ------------------------------------------------------------------ self-elevation
if (-not (Test-Admin)) {
    $forward = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"")
    foreach ($entry in $PSBoundParameters.GetEnumerator()) {
        if ($entry.Value -is [System.Management.Automation.SwitchParameter]) {
            if ($entry.Value.IsPresent) { $forward += "-$($entry.Key)" }
        }
        else {
            $forward += "-$($entry.Key)"
            $forward += "`"$($entry.Value)`""
        }
    }
    if (-not $ForUser) {
        $forward += '-ForUser'
        $forward += "`"$([Security.Principal.WindowsIdentity]::GetCurrent().Name)`""
    }
    try {
        $proc = Start-Process -FilePath 'powershell.exe' -ArgumentList $forward -Verb RunAs -Wait -PassThru
        exit $proc.ExitCode
    }
    catch {
        Write-Host 'Administrator permission is required to install Docker Web Desktop.' -ForegroundColor Red
        exit 1
    }
}
if (-not $ForUser) { $ForUser = [Security.Principal.WindowsIdentity]::GetCurrent().Name }

# ------------------------------------------------------------------ constants
$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$AppName = 'Docker Web Desktop'
$DataDir = Join-Path $env:ProgramData 'DockerWebDesktop'
$BinDir = Join-Path $DataDir 'bin'
$StateFile = Join-Path $DataDir 'state.json'
$LogFile = Join-Path $DataDir 'install.log'
$HiddenRunner = Join-Path $DataDir 'run-hidden.vbs'
$Launcher = Join-Path $PSScriptRoot 'Start-DockerWebDesktop.ps1'
$EngineScript = Join-Path $RepoRoot 'installer\common\install-docker-engine.sh'
$IconFile = Join-Path $RepoRoot 'frontend\public\favicon.ico'
$DefaultDistro = 'Ubuntu-22.04'
$EngineTask = 'DockerWebDesktop-Engine'
$UninstallKey = 'HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall\DockerWebDesktop'
$RunOnceKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\RunOnce'
$MachineEnvKey = 'SYSTEM\CurrentControlSet\Control\Session Manager\Environment'
$DockerTcpHost = 'tcp://127.0.0.1:2375'
$FrontendUrl = 'http://localhost:5174'
$TotalSteps = 9
$script:StepNumber = 0

# ------------------------------------------------------------------ output helpers
function Write-Step([string]$Title) {
    $script:StepNumber++
    Write-Host ''
    Write-Host "[$script:StepNumber/$TotalSteps] $Title" -ForegroundColor Cyan
}
function Write-Ok([string]$Message) { Write-Host "  [OK] $Message" -ForegroundColor Green }
function Write-Info([string]$Message) { Write-Host "  $Message" }
function Write-Warn([string]$Message) { Write-Host "  [!] $Message" -ForegroundColor Yellow }

function Confirm-Choice([string]$Question, [bool]$Default = $true) {
    if ($Unattended) { return $Default }
    $hint = if ($Default) { '[Y/n]' } else { '[y/N]' }
    while ($true) {
        $answer = (Read-Host "  $Question $hint").Trim().ToLowerInvariant()
        if (-not $answer) { return $Default }
        if (@('y', 'yes', 's', 'sim') -contains $answer) { return $true }
        if (@('n', 'no', 'nao') -contains $answer) { return $false }
    }
}

# ------------------------------------------------------------------ native command helpers
function Invoke-Native {
    param([string]$FilePath, [string[]]$Arguments, [switch]$Quiet)
    # Native stderr must not turn into terminating errors.
    $ErrorActionPreference = 'Continue'
    if ($Quiet) {
        $output = & $FilePath @Arguments 2>&1 | Out-String
        return [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = ($output -replace "`0", '').Trim() }
    }
    & $FilePath @Arguments | Out-Host
    return [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = '' }
}

function Invoke-Wsl([string[]]$Arguments, [switch]$Quiet) {
    return Invoke-Native -FilePath 'wsl.exe' -Arguments $Arguments -Quiet:$Quiet
}

function Get-WslDistros {
    $list = @()
    $result = Invoke-Wsl @('--list', '--verbose') -Quiet
    if ($result.ExitCode -ne 0) { return $list }
    foreach ($line in ($result.Output -split "`r?`n")) {
        $clean = $line.Trim().TrimStart('*').Trim()
        $match = [regex]::Match($clean, '^(?<name>\S+)\s+(?<state>.+?)\s+(?<version>\d+)$')
        if (-not $match.Success) { continue }
        $name = $match.Groups['name'].Value
        if ($name -like 'docker-desktop*') { continue }
        $list += [pscustomobject]@{ Name = $name; State = $match.Groups['state'].Value; Version = [int]$match.Groups['version'].Value }
    }
    return $list
}

function Test-DistroRegistered([string]$Name) {
    return [bool](@(Get-WslDistros) | Where-Object { $_.Name -ieq $Name })
}

function Test-Url([string]$Url) {
    try { return (Invoke-WebRequest -UseBasicParsing -Uri $Url -TimeoutSec 3).StatusCode -lt 500 }
    catch { return $false }
}

# ------------------------------------------------------------------ state / environment helpers
function Read-State {
    if (Test-Path $StateFile) {
        try { return Get-Content -Raw $StateFile | ConvertFrom-Json } catch { }
    }
    return $null
}

function Write-State([string]$TargetDistro) {
    [pscustomobject]@{
        distro      = $TargetDistro
        repoRoot    = $RepoRoot
        user        = $ForUser
        installedAt = (Get-Date).ToString('s')
    } | ConvertTo-Json | Set-Content -Path $StateFile -Encoding UTF8
}

function Send-EnvironmentChanged {
    if (-not ('DockerWebDesktop.Native' -as [type])) {
        Add-Type -Namespace 'DockerWebDesktop' -Name 'Native' -MemberDefinition @'
[DllImport("user32.dll", SetLastError = true, CharSet = CharSet.Auto)]
public static extern IntPtr SendMessageTimeout(IntPtr hWnd, uint Msg, UIntPtr wParam, string lParam, uint fuFlags, uint uTimeout, out UIntPtr lpdwResult);
'@
    }
    $result = [UIntPtr]::Zero
    [void][DockerWebDesktop.Native]::SendMessageTimeout([IntPtr]0xffff, 0x1A, [UIntPtr]::Zero, 'Environment', 2, 5000, [ref]$result)
}

# PATH is read/written raw so %SystemRoot%-style entries keep their REG_EXPAND_SZ form.
function Get-MachinePath {
    $key = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($MachineEnvKey)
    try { return [string]$key.GetValue('Path', '', 'DoNotExpandEnvironmentNames') } finally { $key.Close() }
}

function Set-MachinePath([string]$Value) {
    $key = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($MachineEnvKey, $true)
    try { $key.SetValue('Path', $Value, [Microsoft.Win32.RegistryValueKind]::ExpandString) } finally { $key.Close() }
}

function Add-MachinePathEntry([string]$Dir) {
    $parts = @((Get-MachinePath) -split ';' | Where-Object { $_ })
    if ($parts | Where-Object { $_.TrimEnd('\') -ieq $Dir.TrimEnd('\') }) { return $false }
    Set-MachinePath (($parts + $Dir) -join ';')
    return $true
}

function Remove-MachinePathEntry([string]$Dir) {
    $parts = @((Get-MachinePath) -split ';' | Where-Object { $_ })
    $kept = @($parts | Where-Object { $_.TrimEnd('\') -ine $Dir.TrimEnd('\') })
    if ($kept.Count -eq $parts.Count) { return $false }
    Set-MachinePath ($kept -join ';')
    return $true
}

function Set-MachineVariable([string]$Name, [string]$Value) {
    if ([Environment]::GetEnvironmentVariable($Name, 'Machine') -ne $Value) {
        [Environment]::SetEnvironmentVariable($Name, $Value, 'Machine')
    }
    Set-Item -Path "Env:$Name" -Value $Value
}

function Remove-MachineVariableIf([string]$Name, [string]$ExpectedValue) {
    $current = [Environment]::GetEnvironmentVariable($Name, 'Machine')
    if ($current -and ((-not $ExpectedValue) -or ($current -ieq $ExpectedValue))) {
        [Environment]::SetEnvironmentVariable($Name, $null, 'Machine')
    }
}

function Write-LfFile([string]$Path, [string]$Content) {
    [IO.File]::WriteAllText($Path, ($Content -replace "`r`n", "`n"), (New-Object Text.UTF8Encoding $false))
}

function Get-WslPath([string]$TargetDistro, [string]$WindowsPath) {
    $result = Invoke-Wsl @('-d', $TargetDistro, '-u', 'root', '-e', 'wslpath', '-a', $WindowsPath) -Quiet
    if ($result.ExitCode -ne 0) { throw "Could not translate '$WindowsPath' to a WSL path: $($result.Output)" }
    return $result.Output
}

# Runs installer/common/install-docker-engine.sh inside the distro (as root, with LF line endings).
function Invoke-EngineScript([string]$TargetDistro, [string[]]$ScriptArgs) {
    $copy = Join-Path $DataDir 'install-docker-engine.sh'
    Write-LfFile $copy (Get-Content -Raw $EngineScript)
    $wslArgs = @('-d', $TargetDistro, '-u', 'root', '-e', 'bash', (Get-WslPath $TargetDistro $copy)) + $ScriptArgs
    try { return (Invoke-Wsl $wslArgs).ExitCode } finally { Remove-Item $copy -ErrorAction SilentlyContinue }
}

function New-Shortcut([string]$Path, [string]$Arguments, [string]$Description) {
    $shell = New-Object -ComObject WScript.Shell
    $link = $shell.CreateShortcut($Path)
    $link.TargetPath = Join-Path $env:windir 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $link.Arguments = $Arguments
    $link.WorkingDirectory = $RepoRoot
    $link.Description = $Description
    if (Test-Path $IconFile) { $link.IconLocation = $IconFile }
    $link.Save()
}

function Get-ShortcutPaths {
    return @(
        (Join-Path ([Environment]::GetFolderPath('Programs')) "$AppName.lnk"),
        (Join-Path ([Environment]::GetFolderPath('Desktop')) "$AppName.lnk")
    )
}

# ------------------------------------------------------------------ install steps
function Request-Restart {
    if (-not (Test-Path $RunOnceKey)) { New-Item -Path $RunOnceKey | Out-Null }
    Set-ItemProperty -Path $RunOnceKey -Name 'DockerWebDesktopSetup' -Value ('"' + (Join-Path $RepoRoot 'install.cmd') + '" -Resume')
    Write-Host ''
    Write-Warn 'Windows must restart to finish enabling WSL2.'
    Write-Info 'Setup continues automatically after you sign in again.'
    if (Confirm-Choice 'Restart now?' (-not $Unattended)) {
        Restart-Computer -Force
    }
    else {
        Write-Info 'Restart when convenient - setup resumes after the next sign-in.'
    }
}

function Select-Distro($Distros, $State) {
    if ($Distro) { return $Distro }
    $names = @($Distros | ForEach-Object { $_.Name })
    foreach ($candidate in @($State.distro, [Environment]::GetEnvironmentVariable('DOCKER_WSL_DISTRO', 'Machine'))) {
        if ($candidate -and ($names -contains $candidate)) { return $candidate }
    }
    $ubuntu = $names | Where-Object { $_ -like 'Ubuntu*' } | Select-Object -First 1
    if ($ubuntu) { return $ubuntu }
    return $DefaultDistro
}

function Install-Distro([string]$Name) {
    Write-Info "Downloading and installing $Name (this can take a few minutes)..."
    $result = Invoke-Wsl @('--install', '-d', $Name, '--no-launch')
    if ($result.ExitCode -ne 0) {
        $result = Invoke-Wsl @('--install', '-d', $Name, '--no-launch', '--web-download')
    }
    if (Test-DistroRegistered $Name) { return }

    # Store-packaged distros register on first launch; registering as root skips the interactive user prompt.
    $launcher = ''
    if ($Name -match '^Ubuntu-(\d+)\.(\d+)$') { $launcher = "ubuntu$($Matches[1])$($Matches[2]).exe" }
    elseif ($Name -ieq 'Ubuntu') { $launcher = 'ubuntu.exe' }
    if ($launcher -and (Get-Command $launcher -ErrorAction SilentlyContinue)) {
        Invoke-Native -FilePath $launcher -Arguments @('install', '--root') | Out-Null
    }
    if (-not (Test-DistroRegistered $Name)) {
        throw "WSL distro '$Name' could not be installed. Run 'wsl --install -d $Name' once, then run this installer again."
    }
}

function Remove-LegacyShims {
    $legacyDir = Join-Path $env:ProgramData 'docker-wsl\bin'
    $files = @('docker.bat', 'docker-compose.bat', 'docker.cmd', 'docker-compose.cmd') |
        ForEach-Object { Join-Path $env:windir "System32\$_" }
    $files += @(Get-ChildItem -Path $legacyDir -File -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName })
    foreach ($file in $files) {
        if ((Test-Path $file) -and ((Get-Content -Raw $file) -match 'wsl(\.exe)?\s+-e\s+docker')) {
            Remove-Item -Force $file
            Write-Info "Removed old shim $file"
        }
    }
    if (Remove-MachinePathEntry $legacyDir) { Write-Info "Removed $legacyDir from PATH" }
    if ((Test-Path $legacyDir) -and -not (Get-ChildItem $legacyDir -ErrorAction SilentlyContinue)) {
        Remove-Item $legacyDir -Force -ErrorAction SilentlyContinue
    }
}

function Register-EngineTask([string]$TargetDistro) {
    Write-LfFile $HiddenRunner @'
' Runs a command line without showing a window. Installed by Docker Web Desktop.
Set shell = CreateObject("WScript.Shell")
cmd = ""
For i = 0 To WScript.Arguments.Count - 1
    arg = WScript.Arguments(i)
    If InStr(arg, " ") > 0 Then arg = Chr(34) & arg & Chr(34)
    cmd = cmd & arg & " "
Next
shell.Run Trim(cmd), 0, False
'@
    $action = New-ScheduledTaskAction -Execute 'wscript.exe' `
        -Argument "`"$HiddenRunner`" wsl.exe -d $TargetDistro -u root -e /usr/local/bin/dwd-keepalive"
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User $ForUser
    $principal = New-ScheduledTaskPrincipal -UserId $ForUser -LogonType Interactive -RunLevel Limited
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
        -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew
    Register-ScheduledTask -TaskName $EngineTask -Description "Keeps Docker Engine running in WSL ($TargetDistro) for $AppName." `
        -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force | Out-Null
    Start-ScheduledTask -TaskName $EngineTask
}

function Register-UninstallEntry {
    if (-not (Test-Path $UninstallKey)) { New-Item -Path $UninstallKey | Out-Null }
    $values = @{
        DisplayName     = $AppName
        Publisher       = $AppName
        DisplayVersion  = '1.0.0'
        InstallLocation = $RepoRoot
        UninstallString = '"' + (Join-Path $RepoRoot 'install.cmd') + '" -Uninstall'
        DisplayIcon     = $IconFile
    }
    foreach ($name in $values.Keys) { Set-ItemProperty -Path $UninstallKey -Name $name -Value $values[$name] }
    Set-ItemProperty -Path $UninstallKey -Name 'NoModify' -Value 1 -Type DWord
    Set-ItemProperty -Path $UninstallKey -Name 'NoRepair' -Value 1 -Type DWord
}

function Install-DockerWebDesktop {
    Write-Host ''
    Write-Host '  ==============================================' -ForegroundColor Cyan
    Write-Host "     $AppName - Windows setup" -ForegroundColor Cyan
    Write-Host '     WSL2 + Docker Engine (no Docker Desktop)' -ForegroundColor Cyan
    Write-Host '  ==============================================' -ForegroundColor Cyan
    if ($Resume) { Write-Info 'Resuming setup after restart...' }
    else {
        Write-Info 'This will set up WSL2, Docker Engine and Docker Compose, then start the app.'
        Write-Info 'It is safe to run again: steps that are already done are skipped.'
        if (-not (Confirm-Choice 'Continue?' $true)) { return 0 }
    }

    # 1 ----------------------------------------------------------------
    Write-Step 'Checking this computer'
    $build = [int](Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion').CurrentBuildNumber
    if ($build -lt 19041) { throw "Windows 10 version 2004 (build 19041) or newer is required. This computer has build $build." }
    Write-Ok "Windows build $build"
    $computer = Get-CimInstance Win32_ComputerSystem
    $cpu = Get-CimInstance Win32_Processor | Select-Object -First 1
    if ($computer.HypervisorPresent -or $cpu.VirtualizationFirmwareEnabled) { Write-Ok 'Hardware virtualization is available' }
    else { Write-Warn 'Virtualization looks disabled. If WSL fails to start, enable VT-x / AMD-V (SVM) in the BIOS/UEFI.' }
    if (Test-Path (Join-Path $env:ProgramFiles 'Docker\Docker\Docker Desktop.exe')) {
        Write-Warn 'Docker Desktop is installed. It is not needed, and its docker.exe may take precedence over the commands set up here.'
        if (-not (Confirm-Choice 'Continue anyway?' $true)) { return 0 }
    }

    # 2 ----------------------------------------------------------------
    Write-Step 'Enabling the Windows features for WSL2'
    $rebootNeeded = $false
    foreach ($feature in @('Microsoft-Windows-Subsystem-Linux', 'VirtualMachinePlatform')) {
        $state = [string](Get-WindowsOptionalFeature -Online -FeatureName $feature).State
        if ($state -eq 'Enabled') { Write-Ok "$feature is enabled"; continue }
        if ($state -eq 'EnablePending') { Write-Warn "$feature is waiting for a restart"; $rebootNeeded = $true; continue }
        Write-Info "Enabling $feature..."
        $change = Enable-WindowsOptionalFeature -Online -FeatureName $feature -All -NoRestart -WarningAction SilentlyContinue
        if ($change.RestartNeeded) { $rebootNeeded = $true }
        Write-Ok "$feature enabled"
    }

    # 3 ----------------------------------------------------------------
    Write-Step 'Installing / updating WSL'
    if (-not $rebootNeeded) {
        if ((Invoke-Wsl @('--status') -Quiet).ExitCode -ne 0) {
            Write-Info 'Installing the WSL platform...'
            if ((Invoke-Wsl @('--install', '--no-distribution')).ExitCode -ne 0) { Invoke-Wsl @('--update') | Out-Null }
            if ((Invoke-Wsl @('--status') -Quiet).ExitCode -ne 0) { $rebootNeeded = $true }
        }
        else {
            Write-Info 'Checking for WSL updates...'
            Invoke-Wsl @('--update') -Quiet | Out-Null
        }
    }
    if ($rebootNeeded) {
        Request-Restart
        return 0
    }
    Invoke-Wsl @('--set-default-version', '2') -Quiet | Out-Null
    Write-Ok 'WSL2 is ready'

    # 4 ----------------------------------------------------------------
    Write-Step 'Preparing the Linux distribution'
    $distros = @(Get-WslDistros)
    $target = Select-Distro $distros (Read-State)
    $existing = $distros | Where-Object { $_.Name -ieq $target } | Select-Object -First 1
    if (-not $existing) {
        Install-Distro $target
    }
    elseif ($existing.Version -ne 2) {
        Write-Info "Converting $target to WSL2 (this can take a while)..."
        if ((Invoke-Wsl @('--set-version', $target, '2')).ExitCode -ne 0) { throw "Could not convert '$target' to WSL2." }
    }
    $probe = Invoke-Wsl @('-d', $target, '-u', 'root', '-e', 'true') -Quiet
    if ($probe.ExitCode -ne 0) {
        if ($probe.Output -match '0x80070569|ERROR_LOGON_TYPE_NOT_GRANTED') {
            # ERROR_LOGON_TYPE_NOT_GRANTED: usually a (domain) policy that removed the VM account from "Log on as a service".
            throw ("WSL cannot create its virtual machine (0x80070569): the account 'NT VIRTUAL MACHINE\Virtual Machines' " +
                "lacks the 'Log on as a service' right. Ask IT to add it to that policy " +
                "(Computer Configuration > Windows Settings > Security Settings > Local Policies > User Rights Assignment), " +
                "run 'gpupdate /force', restart, then run this installer again.")
        }
        throw "Could not start WSL distro '$target': $($probe.Output)"
    }
    Write-Ok "Using WSL distro '$target'"

    # 5 ----------------------------------------------------------------
    Write-Step "Installing Docker Engine and Docker Compose in $target"
    $linuxUser = (Invoke-Wsl @('-d', $target, '-e', 'id', '-un') -Quiet).Output
    $scriptArgs = @('--wsl')
    if (-not $NoTcp) { $scriptArgs += '--expose-tcp' }
    if ($linuxUser -and $linuxUser -ne 'root' -and $linuxUser -notmatch '\s') { $scriptArgs += @('--user', $linuxUser) }
    $code = Invoke-EngineScript $target $scriptArgs
    if ($code -eq 10) {
        Write-Info "Restarting $target to boot it with systemd..."
        Invoke-Wsl @('--terminate', $target) -Quiet | Out-Null
    }
    elseif ($code -ne 0) {
        throw "Docker installation inside '$target' failed (exit code $code). See the messages above."
    }

    # 6 ----------------------------------------------------------------
    Write-Step 'Starting Docker Engine in the background'
    if ((Invoke-Wsl @('-d', $target, '-u', 'root', '-e', '/usr/local/bin/dwd-engine-start')).ExitCode -ne 0) {
        throw "Docker Engine did not start inside '$target'."
    }
    Register-EngineTask $target
    Write-Ok "Docker Engine is running and starts automatically when $ForUser signs in"

    # 7 ----------------------------------------------------------------
    Write-Step 'Making docker and docker-compose available in Windows terminals'
    Remove-LegacyShims
    New-Item -ItemType Directory -Force -Path $BinDir | Out-Null
    Set-Content -Path (Join-Path $BinDir 'docker.cmd') -Encoding Ascii -Value "@echo off`r`nwsl.exe -d $target -e docker %*"
    Set-Content -Path (Join-Path $BinDir 'docker-compose.cmd') -Encoding Ascii -Value "@echo off`r`nwsl.exe -d $target -e docker compose %*"
    if (Add-MachinePathEntry $BinDir) { Write-Info "Added $BinDir to PATH" }
    $env:Path = "$env:Path;$BinDir"
    Set-MachineVariable 'DOCKER_WSL_DISTRO' $target
    Set-MachineVariable 'WSL_DISTRO' $target
    if ($NoTcp) { Remove-MachineVariableIf 'DOCKER_HOST' $DockerTcpHost }
    elseif (-not [Environment]::GetEnvironmentVariable('DOCKER_HOST', 'Machine')) { Set-MachineVariable 'DOCKER_HOST' $DockerTcpHost }
    Send-EnvironmentChanged
    Write-Ok 'docker / docker-compose commands installed (open a new terminal to use them)'

    Write-State $target
    Register-UninstallEntry

    # 8 ----------------------------------------------------------------
    Write-Step "Starting $AppName"
    $launchArgs = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$Launcher`""
    foreach ($shortcut in Get-ShortcutPaths) { New-Shortcut $shortcut $launchArgs "Start $AppName" }
    Write-Ok 'Start Menu and Desktop shortcuts created'
    $appStarted = $false
    if ($SkipApp) {
        Write-Info 'Skipped (-SkipApp).'
    }
    else {
        Write-Info 'Building and starting the containers (the first build takes a few minutes)...'
        $compose = Invoke-Wsl @('-d', $target, '-u', 'root', '--cd', $RepoRoot, '-e', 'docker', 'compose', 'up', '-d', '--build')
        if ($compose.ExitCode -ne 0) { throw 'docker compose up failed. See the messages above.' }
        Write-Info "Waiting for $FrontendUrl ..."
        $deadline = (Get-Date).AddMinutes(3)
        while (-not ($appStarted = Test-Url $FrontendUrl) -and (Get-Date) -lt $deadline) { Start-Sleep -Seconds 3 }
        if ($appStarted) { Write-Ok "$AppName is running at $FrontendUrl" }
        else { Write-Warn "The containers started but $FrontendUrl is not answering yet. Check: docker compose logs" }
    }

    # 9 ----------------------------------------------------------------
    Write-Step 'Verifying'
    $version = Invoke-Native -FilePath (Join-Path $BinDir 'docker.cmd') -Arguments @('version', '--format', '{{.Server.Version}}') -Quiet
    if ($version.ExitCode -eq 0) { Write-Ok "docker (Windows) -> Docker Engine $($version.Output)" } else { Write-Warn "docker from Windows failed: $($version.Output)" }
    $composeVersion = Invoke-Native -FilePath (Join-Path $BinDir 'docker-compose.cmd') -Arguments @('version', '--short') -Quiet
    if ($composeVersion.ExitCode -eq 0) { Write-Ok "docker-compose (Windows) -> Compose $($composeVersion.Output)" } else { Write-Warn "docker-compose from Windows failed: $($composeVersion.Output)" }
    if (-not $NoTcp) {
        if (Test-Url 'http://127.0.0.1:2375/_ping') { Write-Ok "Docker API reachable at $DockerTcpHost" }
        else { Write-Warn "Docker API is not reachable at $DockerTcpHost (WSL localhost forwarding may be disabled in .wslconfig)" }
    }

    Write-Host ''
    Write-Host '  ==============================================' -ForegroundColor Green
    Write-Host '     Setup complete' -ForegroundColor Green
    Write-Host '  ==============================================' -ForegroundColor Green
    Write-Info "WSL distro      : $target"
    Write-Info "App             : $FrontendUrl  (shortcut: '$AppName')"
    Write-Info 'Terminal        : open a NEW terminal, then run docker / docker compose / docker-compose'
    Write-Info "Log             : $LogFile"
    Write-Info 'Uninstall       : Settings > Apps, or install.cmd -Uninstall'

    if (-not $SkipApp -and -not $NoLaunch -and (Confirm-Choice "Open $AppName now?" $true)) {
        # Launch through Explorer so the app and browser run as the signed-in user, not elevated.
        Start-Process -FilePath 'explorer.exe' -ArgumentList ('"' + (Get-ShortcutPaths)[0] + '"')
        Write-Ok "Opening $FrontendUrl"
    }
    return 0
}

# ------------------------------------------------------------------ uninstall
function Uninstall-DockerWebDesktop {
    Write-Host ''
    Write-Host "  $AppName - uninstall" -ForegroundColor Cyan
    Write-Info 'Removes the app containers, background task, shortcuts and Windows docker commands.'
    Write-Info 'The WSL distro and your other containers/images are kept (use -Purge to remove Docker Engine too).'
    if (-not (Confirm-Choice 'Continue?' $true)) { return 0 }

    $state = Read-State
    $target = if ($Distro) { $Distro } elseif ($state) { $state.distro } else { [Environment]::GetEnvironmentVariable('DOCKER_WSL_DISTRO', 'Machine') }

    if ($target -and (Test-DistroRegistered $target)) {
        Write-Info "Stopping the application containers in $target..."
        Invoke-Wsl @('-d', $target, '-u', 'root', '--cd', $RepoRoot, '-e', 'docker', 'compose', 'down', '--remove-orphans') | Out-Null
        if ($Purge -and (Confirm-Choice "Also remove Docker Engine and ALL images, containers and volumes from '$target'?" $false)) {
            Invoke-EngineScript $target @('--purge') | Out-Null
        }
    }

    Unregister-ScheduledTask -TaskName $EngineTask -Confirm:$false -ErrorAction SilentlyContinue
    if ($target) { Invoke-Wsl @('--terminate', $target) -Quiet | Out-Null }

    if (Remove-MachinePathEntry $BinDir) { Write-Info "Removed $BinDir from PATH" }
    Remove-MachineVariableIf 'DOCKER_HOST' $DockerTcpHost
    if ($target) {
        Remove-MachineVariableIf 'DOCKER_WSL_DISTRO' $target
        Remove-MachineVariableIf 'WSL_DISTRO' $target
    }
    Send-EnvironmentChanged

    foreach ($shortcut in Get-ShortcutPaths) { Remove-Item $shortcut -Force -ErrorAction SilentlyContinue }
    Remove-Item $UninstallKey -Recurse -Force -ErrorAction SilentlyContinue
    Remove-ItemProperty -Path $RunOnceKey -Name 'DockerWebDesktopSetup' -ErrorAction SilentlyContinue
    Remove-Item $DataDir -Recurse -Force -ErrorAction SilentlyContinue

    Write-Ok "$AppName was removed. The project folder itself was not deleted: $RepoRoot"
    return 0
}

# ------------------------------------------------------------------ entry point
$exitCode = 0
try {
    if ($Uninstall) {
        $exitCode = [int](Uninstall-DockerWebDesktop | Select-Object -Last 1)
    }
    else {
        New-Item -ItemType Directory -Force -Path $DataDir | Out-Null
        Start-Transcript -Path $LogFile -Append | Out-Null
        $exitCode = [int](Install-DockerWebDesktop | Select-Object -Last 1)
    }
}
catch {
    Write-Host ''
    Write-Host "  [ERROR] $($_.Exception.Message)" -ForegroundColor Red
    Write-Host '  Fix the problem above and run the installer again - it continues where it stopped.' -ForegroundColor Yellow
    if (-not $Uninstall) { Write-Host "  Log: $LogFile" -ForegroundColor Yellow }
    $exitCode = 1
}
finally {
    if (-not $Uninstall) { try { Stop-Transcript | Out-Null } catch { } }
    if (-not $Unattended) {
        Write-Host ''
        Read-Host '  Press Enter to close' | Out-Null
    }
}
exit $exitCode
