<#
  PRINT-2 - ArtRestOS Print Agent installer (Windows)

  Installs the print agent for the CURRENT Windows user and starts it:
    * copies artrestos-print-agent.ps1 to %LOCALAPPDATA%\ArtRestOS\PrintAgent
      (downloads it from the public ArtRestOS hub repo when it is not next to
      this installer),
    * makes it start automatically each time this user signs in,
    * starts it now and checks that it answers.

  No administrator rights are needed: nothing is installed system-wide. Run it
  as the Windows user the till is used with (double-click install-print-agent.bat).
  Run it again at any time to update the agent.

    .\install-print-agent.ps1              install or update
    .\install-print-agent.ps1 -Uninstall   remove

  Keep this file plain ASCII (Windows PowerShell 5.1).
#>
[CmdletBinding()]
param(
    [switch]$Uninstall,
    [int]$Port = 17777,
    [string]$RawBase = 'https://raw.githubusercontent.com/Vahan132/restaurant-os-hub/main'
)

$ErrorActionPreference = 'Stop'
# Old Windows 10 builds default to TLS 1.0, which GitHub refuses. Set TLS 1.2
# first so every download in this session works.
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
$AgentFile = 'artrestos-print-agent.ps1'
$InstallDir = Join-Path $env:LOCALAPPDATA 'ArtRestOS\PrintAgent'
$Target = Join-Path $InstallDir $AgentFile
$RunKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
$RunName = 'ArtRestOSPrintAgent'

function Stop-Agent {
    # Only the PowerShell processes that are running OUR script.
    $running = Get-CimInstance Win32_Process -Filter "Name = 'powershell.exe'" |
        Where-Object { $_.CommandLine -and $_.CommandLine -like "*$AgentFile*" }
    foreach ($p in $running) {
        try { Stop-Process -Id $p.ProcessId -Force -ErrorAction Stop } catch { }
    }
}

if ($Uninstall) {
    Stop-Agent
    Remove-ItemProperty -Path $RunKey -Name $RunName -ErrorAction SilentlyContinue
    if (Test-Path $Target) { Remove-Item -Path $Target -Force }
    Write-Host 'ArtRestOS print agent removed. (Its settings and log were left in' $InstallDir ')'
    return
}

Write-Host 'Installing the ArtRestOS print agent...'
if (-not (Test-Path $InstallDir)) { New-Item -ItemType Directory -Path $InstallDir -Force | Out-Null }

Stop-Agent

# Use the copy next to this installer when there is one; otherwise download it.
$local = ''
if ($PSScriptRoot) { $local = Join-Path $PSScriptRoot $AgentFile }
if ($local -and (Test-Path $local)) {
    Copy-Item -Path $local -Destination $Target -Force
} else {
    Invoke-WebRequest -Uri "$RawBase/$AgentFile" -OutFile $Target -UseBasicParsing
}

$command = "powershell.exe -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$Target`" -Port $Port"
Set-ItemProperty -Path $RunKey -Name $RunName -Value $command

Start-Process -FilePath 'powershell.exe' -WindowStyle Hidden -ArgumentList @(
    '-NoProfile', '-WindowStyle', 'Hidden', '-ExecutionPolicy', 'Bypass', '-File', "`"$Target`"", '-Port', "$Port"
)

# Wait for it to answer.
$status = $null
for ($i = 0; $i -lt 20 -and -not $status; $i++) {
    Start-Sleep -Milliseconds 500
    try { $status = Invoke-RestMethod -Uri "http://127.0.0.1:$Port/status" -TimeoutSec 2 } catch { }
}

if (-not $status) {
    Write-Host ''
    Write-Host 'The agent was installed but is not answering yet.' -ForegroundColor Yellow
    Write-Host "Look at the log: $InstallDir\agent.log"
    # `return`, not `exit`: this script is also run with `irm ... | iex`, where
    # `exit` would close the PowerShell window before the message can be read.
    return
}

Write-Host ''
Write-Host "ArtRestOS print agent $($status.version) is running." -ForegroundColor Green
Write-Host 'Printers on this computer:'
foreach ($p in $status.printers) {
    $mark = '   '
    if ($p.name -eq $status.printer) { $mark = ' * ' }
    Write-Host "$mark$($p.name)"
}
Write-Host ''
Write-Host "(*) is the printer receipts will go to. To change it, open the POS on this"
Write-Host "computer and press the Printer button."
