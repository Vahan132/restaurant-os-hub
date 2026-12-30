<#
  HUB-NATIVE - Restaurant OS Edge Hub installer for Windows, WITHOUT Docker.

  Use this on Windows PCs where Docker Desktop cannot run (old Windows 10 builds,
  no virtualization, little memory). It installs the same hub as install-hub.ps1 -
  API, POS, Kitchen, Admin and a local PostgreSQL - as ordinary Windows programs:

    * downloads the hub bundle (or uses the copy lying next to this script, for a
      PC with no internet),
    * unpacks its own private Node.js and PostgreSQL into the hub folder (nothing
      is installed system-wide except the Microsoft VC++ runtime, if missing),
    * creates the settings file with fresh secrets (.env.edge),
    * runs PostgreSQL as a Windows service and the hub as a task that starts with
      Windows - before anyone signs in, so it comes back after a power cut,
    * opens the LAN ports in Windows Firewall.

  Double-click install-hub-native.bat. It asks for administrator rights once.
  Run it again at any time to repair or update the installation; settings, the
  pairing and the database are kept.

  Offline install: put hub-windows.json and the two hub-*.zip files (from the
  "win-bundle" release of the public hub repo) in the same folder as this script.

  Pre-paired hub: put the .env.edge you downloaded from the dashboard in the same
  folder as this script.

  Exit codes: 0 ok, 1 failed (the message says why), 2 this PC cannot run the hub.

  Keep this file plain ASCII (Windows PowerShell 5.1).
#>
[CmdletBinding()]
param(
  [string]$InstallDir = 'C:\RestaurantOS',            # where the hub lives
  [int]$Port = 3001,                                  # API / setup page port
  [int]$HttpPort = 80,                                # LAN port for POS / Kitchen / Admin
  [int]$PgPort = 54320,                               # local PostgreSQL port (this PC only)
  [string]$CloudUrl = '',                             # optional: your platform base URL
  [string]$BundleDir = '',                            # folder with hub-windows.json + zips (offline install)
  [string]$ManifestUrl = 'https://github.com/Vahan132/restaurant-os-hub/releases/download/win-bundle/hub-windows.json',
  [int]$HealthTimeoutSeconds = 300,                   # how long to wait for the hub to answer
  [switch]$KeepPowerSettings,                         # do not turn off sleep on mains power
  [switch]$Force,                                     # install even next to a Docker hub in the same folder
  [switch]$NoPause,                                   # do not wait for Enter at the end
  [switch]$Elevated                                   # internal: set when relaunched as administrator
)

$ErrorActionPreference = 'Stop'
# Old Windows 10 builds default to TLS 1.0, which GitHub refuses.
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
Set-StrictMode -Version Latest
$ProgressPreference = 'SilentlyContinue'   # the progress bar makes downloads many times slower

$TaskName = 'RestaurantOS Hub'
$ServiceName = 'RestaurantOSPostgres'
$SafeName = '^[A-Za-z0-9][A-Za-z0-9._+-]*$'

function Test-IsElevated {
  $id = [Security.Principal.WindowsIdentity]::GetCurrent()
  (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole([Security.Principal.WindowsBuiltinRole]::Administrator)
}

function Stop-Install {
  param([string]$Message, [int]$Code = 1)
  Write-Host ''
  Write-Host $Message -ForegroundColor Red
  if (-not $NoPause) { Read-Host 'Press Enter to close' | Out-Null }
  exit $Code
}

# ---- 0. Administrator rights -------------------------------------------------
# Unlike the Docker installer, everything here is machine-wide (a service, a boot
# task, firewall rules), so the whole script runs elevated.
if (-not (Test-IsElevated)) {
  if (-not $PSCommandPath) {
    Write-Host 'Save install-hub-native.ps1 to a folder and run install-hub-native.bat from there.' -ForegroundColor Yellow
    return
  }
  $forward = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"", '-Elevated')
  foreach ($entry in $PSBoundParameters.GetEnumerator()) {
    if ($entry.Value -is [switch]) {
      if ($entry.Value.IsPresent) { $forward += "-$($entry.Key)" }
    } else {
      $forward += "-$($entry.Key)"
      $forward += "`"$($entry.Value)`""
    }
  }
  try {
    $child = Start-Process powershell.exe -Verb RunAs -Wait -PassThru -ArgumentList $forward
    exit $child.ExitCode
  } catch {
    Write-Host 'The installer needs administrator rights (the prompt was declined).' -ForegroundColor Yellow
    exit 1
  }
}

# ---- helpers -----------------------------------------------------------------

function Quote-Arg {
  param([string]$Value)
  if ($Value -match '[\s"]') { return '"' + ($Value -replace '"', '\"') + '"' }
  return $Value
}

function Invoke-Tool {
  # Run a program and return its exit code + output. Start-Process (not `&`) on
  # purpose: under $ErrorActionPreference='Stop', PowerShell 5.1 turns anything a
  # native command writes to stderr into a terminating error.
  param([string]$Exe, [string[]]$Arguments, [hashtable]$Environment = @{})
  $stamp = [guid]::NewGuid().ToString('N')
  $outFile = Join-Path $env:TEMP "hub-install-$stamp.out"
  $errFile = Join-Path $env:TEMP "hub-install-$stamp.err"
  $saved = @{}
  foreach ($key in $Environment.Keys) {
    $saved[$key] = [Environment]::GetEnvironmentVariable($key, 'Process')
    [Environment]::SetEnvironmentVariable($key, [string]$Environment[$key], 'Process')
  }
  try {
    $argLine = ($Arguments | ForEach-Object { Quote-Arg $_ }) -join ' '
    $proc = Start-Process -FilePath $Exe -ArgumentList $argLine -Wait -PassThru -NoNewWindow `
      -RedirectStandardOutput $outFile -RedirectStandardError $errFile
    $text = ''
    foreach ($file in @($outFile, $errFile)) {
      if (Test-Path $file) { $text += (Get-Content -Path $file -Raw -ErrorAction SilentlyContinue) }
    }
    return [pscustomobject]@{ Code = $proc.ExitCode; Output = ([string]$text).Trim() }
  } finally {
    foreach ($key in $saved.Keys) { [Environment]::SetEnvironmentVariable($key, $saved[$key], 'Process') }
    Remove-Item -Path $outFile, $errFile -Force -ErrorAction SilentlyContinue
  }
}

function Write-TextFile {
  # UTF-8 WITHOUT a byte-order mark (PowerShell 5.1's -Encoding UTF8 adds one).
  param([string]$Path, [string]$Text)
  [System.IO.File]::WriteAllText($Path, $Text)
}

function Get-EnvValue {
  param([string]$Path, [string]$Key, [string]$Default = '')
  if (Test-Path $Path) {
    foreach ($line in [System.IO.File]::ReadAllLines($Path)) {
      if ($line -match "^\s*$([regex]::Escape($Key))\s*=(.*)$") {
        $value = $Matches[1].Trim()
        if ($value.Length -ge 2 -and (($value[0] -eq "'" -and $value[-1] -eq "'") -or ($value[0] -eq '"' -and $value[-1] -eq '"'))) {
          $value = $value.Substring(1, $value.Length - 2)
        }
        if ($value) { return $value }
      }
    }
  }
  return $Default
}

function Set-EnvValue {
  param([string]$Path, [string]$Key, [string]$Value)
  $line = "$Key=$Value"
  $result = New-Object 'System.Collections.Generic.List[string]'
  $found = $false
  if (Test-Path $Path) {
    foreach ($existing in [System.IO.File]::ReadAllLines($Path)) {
      if (-not $found -and $existing -match "^\s*$([regex]::Escape($Key))\s*=") {
        $found = $true
        $result.Add($line)
      } else {
        $result.Add($existing)
      }
    }
  }
  if (-not $found) { $result.Add($line) }
  Write-TextFile -Path $Path -Text (($result -join "`n") + "`n")
}

function New-Secret {
  # 24 random bytes -> 48 hex chars (well above the 16-char minimum).
  $bytes = New-Object 'System.Byte[]' 24
  [System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
  -join ($bytes | ForEach-Object { $_.ToString('x2') })
}

function Get-FileSha256 {
  param([string]$Path)
  (Get-FileHash -Path $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function Get-RemoteFile {
  param([string]$Url, [string]$OutFile)
  $curl = Join-Path $env:SystemRoot 'System32\curl.exe'
  if (Test-Path $curl) {
    # curl resumes and retries; it ships with Windows 10 1803 and later.
    $r = Invoke-Tool -Exe $curl -Arguments @('-fsSL', '--retry', '3', '--connect-timeout', '30', '-o', $OutFile, $Url)
    if ($r.Code -eq 0) { return }
  }
  (New-Object System.Net.WebClient).DownloadFile($Url, $OutFile)
}

function Get-BundleFile {
  # Make sure a bundle file is present and matches its checksum. Uses the local
  # copy (offline install) when there is one, else downloads it.
  param([string]$Name, [string]$Sha256, [string]$LocalDir, [string]$DownloadDir, [string]$BaseUrl)
  if ($Name -notmatch $SafeName) { Stop-Install "The hub bundle list names an unexpected file: $Name" }
  foreach ($dir in @($LocalDir, $DownloadDir)) {
    if (-not $dir) { continue }
    $candidate = Join-Path $dir $Name
    if ((Test-Path $candidate) -and ((Get-FileSha256 $candidate) -eq $Sha256.ToLowerInvariant())) { return $candidate }
  }
  if (-not $BaseUrl) { Stop-Install "$Name is missing (or damaged) in $LocalDir. Copy it there again and re-run." }
  $target = Join-Path $DownloadDir $Name
  Write-Host "  downloading $Name ..."
  Get-RemoteFile -Url "$BaseUrl/$Name" -OutFile $target
  if ((Get-FileSha256 $target) -ne $Sha256.ToLowerInvariant()) {
    Remove-Item $target -Force -ErrorAction SilentlyContinue
    Stop-Install "$Name was damaged during download (checksum mismatch). Check the connection and run the installer again."
  }
  return $target
}

function Expand-ZipWithSystemTools {
  # Only for the small runtime zip (Node is inside it, so node cannot unpack it).
  param([string]$Zip, [string]$Destination)
  New-Item -ItemType Directory -Force -Path $Destination | Out-Null
  $tar = Join-Path $env:SystemRoot 'System32\tar.exe'
  if (Test-Path $tar) {
    $r = Invoke-Tool -Exe $tar -Arguments @('-xf', $Zip, '-C', $Destination)
    if ($r.Code -eq 0) { return }
  }
  Add-Type -AssemblyName System.IO.Compression.FileSystem
  Remove-Item -Path $Destination -Recurse -Force -ErrorAction SilentlyContinue
  [System.IO.Compression.ZipFile]::ExtractToDirectory($Zip, $Destination)
}

function Test-PortListening {
  param([int]$PortNumber)
  $client = New-Object System.Net.Sockets.TcpClient
  try {
    $async = $client.BeginConnect('127.0.0.1', $PortNumber, $null, $null)
    if (-not $async.AsyncWaitHandle.WaitOne(1500)) { return $false }
    $client.EndConnect($async)
    return $true
  } catch { return $false } finally { $client.Close() }
}

function Get-PortOwner {
  param([int]$PortNumber)
  try {
    $conn = Get-NetTCPConnection -State Listen -LocalPort $PortNumber -ErrorAction Stop | Select-Object -First 1
    $proc = Get-Process -Id $conn.OwningProcess -ErrorAction Stop
    return "$($proc.ProcessName) (process $($proc.Id))"
  } catch { return 'another program' }
}

function Stop-HubProcesses {
  try { Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue } catch { }
  $prefix = (Join-Path $InstallDir 'runtime') + '\'
  $procs = Get-CimInstance Win32_Process | Where-Object {
    ($_.Name -eq 'node.exe' -and $_.ExecutablePath -and
      $_.ExecutablePath.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) -or
    ($_.Name -eq 'powershell.exe' -and $_.CommandLine -and $_.CommandLine -like "*$InstallDir\hub-run.ps1*")
  }
  foreach ($p in $procs) {
    try { Stop-Process -Id $p.ProcessId -Force -ErrorAction Stop } catch { }
  }
}

function Resolve-AccountName {
  # Built-in accounts have translated names on non-English Windows; ask Windows.
  param([string]$Sid)
  (New-Object Security.Principal.SecurityIdentifier $Sid).Translate([Security.Principal.NTAccount]).Value
}

# ---- 1. Can this PC run the hub? ----------------------------------------------
Write-Host 'Restaurant OS Edge Hub installer (no Docker)' -ForegroundColor Cyan
Write-Host "  folder : $InstallDir"
Write-Host "  ports  : $HttpPort (apps), $Port (API / setup)"
Write-Host ''

if (-not [Environment]::Is64BitOperatingSystem) {
  Stop-Install 'This PC runs 32-bit Windows. The hub needs 64-bit Windows 10 or newer.' 2
}
if ([Environment]::OSVersion.Version.Major -lt 10) {
  Stop-Install 'The hub needs Windows 10 or newer (any build - no update is required).' 2
}
if ((Test-Path (Join-Path $InstallDir 'docker-compose.edge.yml')) -and -not $Force) {
  Stop-Install @"
$InstallDir already holds a Docker-based hub. The two cannot share a folder.
Either install into another folder:   install-hub-native.bat -InstallDir C:\RestaurantOSNative
or stop the Docker hub first and re-run with -Force (its data stays in Docker
and is NOT moved over).
"@
}
$drive = Get-PSDrive -Name ([System.IO.Path]::GetPathRoot($InstallDir).Substring(0, 1)) -ErrorAction SilentlyContinue
if ($drive -and $drive.Free -lt 4GB) {
  Stop-Install "Not enough free disk space on $($drive.Name): - the hub needs about 4 GB." 2
}

New-Item -ItemType Directory -Force -Path $InstallDir | Out-Null
$downloads = Join-Path $InstallDir 'downloads'
New-Item -ItemType Directory -Force -Path $downloads | Out-Null

# A hub that is already running here is stopped first (repair / update run).
Stop-HubProcesses
Start-Sleep -Seconds 1
foreach ($check in @($HttpPort, $Port)) {
  if (Test-PortListening $check) {
    Stop-Install @"
Port $check is already used by $(Get-PortOwner $check).
Stop that program, or choose other ports:
  install-hub-native.bat -HttpPort 8080 -Port 3001
"@
  }
}

# ---- 2. The hub bundle ---------------------------------------------------------
$localDir = $BundleDir
if (-not $localDir) { $localDir = $PSScriptRoot }
$manifestFile = $null
$baseUrl = ''
if ($localDir -and (Test-Path (Join-Path $localDir 'hub-windows.json'))) {
  $manifestFile = Join-Path $localDir 'hub-windows.json'
  Write-Host "Using the hub bundle in $localDir (offline install)."
} else {
  Write-Host 'Downloading the hub bundle list ...'
  $manifestFile = Join-Path $downloads 'hub-windows.json'
  try {
    Get-RemoteFile -Url $ManifestUrl -OutFile $manifestFile
  } catch {
    Stop-Install @"
Could not download the hub bundle (no internet connection?).
For a PC without internet: on another computer download hub-windows.json and the
two hub-*.zip files from
  https://github.com/Vahan132/restaurant-os-hub/releases/tag/win-bundle
put them next to install-hub-native.bat and run it again.
"@
  }
  $baseUrl = $ManifestUrl.Substring(0, $ManifestUrl.LastIndexOf('/'))
}
try {
  $manifest = Get-Content -Path $manifestFile -Raw | ConvertFrom-Json
  $bundle = [string]$manifest.bundle
  $runtimeId = [string]$manifest.runtime.id
} catch {
  Stop-Install 'hub-windows.json could not be read. Download it again.'
}
if ($bundle -notmatch $SafeName -or $runtimeId -notmatch $SafeName) {
  Stop-Install 'hub-windows.json is not a valid hub bundle list. Download it again.'
}
Write-Host "  hub version : $bundle"

$runtimeDir = Join-Path $InstallDir "runtime\$runtimeId"
$releaseDir = Join-Path $InstallDir "releases\$bundle"
$node = Join-Path $runtimeDir 'node\node.exe'

if (-not (Test-Path $node)) {
  $zip = Get-BundleFile -Name ([string]$manifest.runtime.file) -Sha256 ([string]$manifest.runtime.sha256) `
    -LocalDir $localDir -DownloadDir $downloads -BaseUrl $baseUrl
  Write-Host 'Unpacking Node.js and PostgreSQL ...'
  $tmp = "$runtimeDir.tmp"
  Remove-Item -Path $tmp -Recurse -Force -ErrorAction SilentlyContinue
  Expand-ZipWithSystemTools -Zip $zip -Destination $tmp
  Remove-Item -Path $runtimeDir -Recurse -Force -ErrorAction SilentlyContinue
  Move-Item -Path $tmp -Destination $runtimeDir
  if (-not (Test-Path $node)) { Stop-Install 'The runtime bundle is incomplete (node.exe is missing).' }
}

if (-not (Test-Path (Join-Path $releaseDir 'hub\supervisor.cjs'))) {
  $zip = Get-BundleFile -Name ([string]$manifest.app.file) -Sha256 ([string]$manifest.app.sha256) `
    -LocalDir $localDir -DownloadDir $downloads -BaseUrl $baseUrl
  Write-Host 'Unpacking the hub (this takes a minute or two) ...'
  $tmp = "$releaseDir.tmp"
  Remove-Item -Path $tmp -Recurse -Force -ErrorAction SilentlyContinue
  $r = Invoke-Tool -Exe $node -Arguments @((Join-Path $runtimeDir 'tools\unzip.cjs'), $zip, $tmp)
  if ($r.Code -ne 0) { Stop-Install "Could not unpack the hub: $($r.Output)" }
  Remove-Item -Path $releaseDir -Recurse -Force -ErrorAction SilentlyContinue
  Move-Item -Path $tmp -Destination $releaseDir
  if (-not (Test-Path (Join-Path $releaseDir 'hub\supervisor.cjs'))) { Stop-Install 'The hub bundle is incomplete.' }
}

# ---- 3. Microsoft VC++ runtime (PostgreSQL and the database driver need it) ----
$vcInstalled = $false
foreach ($key in @('HKLM:\SOFTWARE\Microsoft\VisualStudio\14.0\VC\Runtimes\x64',
                   'HKLM:\SOFTWARE\WOW6432Node\Microsoft\VisualStudio\14.0\VC\Runtimes\x64')) {
  try {
    if ((Get-ItemProperty -Path $key -ErrorAction Stop).Installed -eq 1) { $vcInstalled = $true }
  } catch { }
}
if (-not $vcInstalled) {
  $vc = Join-Path $runtimeDir 'vc_redist.x64.exe'
  if (Test-Path $vc) {
    Write-Host 'Installing the Microsoft Visual C++ runtime ...'
    $r = Invoke-Tool -Exe $vc -Arguments @('/install', '/quiet', '/norestart')
    # 0 = ok, 3010 = ok (restart recommended), 1638 = a newer version is already there
    if (@(0, 3010, 1638) -notcontains $r.Code) {
      Write-Warning "The VC++ runtime installer returned code $($r.Code). If the hub does not start, install it by hand: https://aka.ms/vs/17/release/vc_redist.x64.exe"
    }
  }
}

# ---- 4. Settings + secrets -------------------------------------------------------
$envFile = Join-Path $InstallDir '.env.edge'
if (Test-Path $envFile) {
  Write-Host '.env.edge already exists - keeping your settings (not regenerating secrets).'
} elseif ($localDir -and (Test-Path (Join-Path $localDir '.env.edge'))) {
  Write-Host 'Using the .env.edge found next to the installer (pre-paired hub).'
  Copy-Item -Path (Join-Path $localDir '.env.edge') -Destination $envFile
} else {
  Write-Host 'Creating .env.edge with fresh secrets ...'
  Copy-Item -Path (Join-Path $releaseDir 'hub\env.edge.example') -Destination $envFile
  foreach ($k in 'JWT_ACCESS_SECRET', 'JWT_REFRESH_SECRET', 'CONSUMER_JWT_ACCESS_SECRET', 'CONSUMER_JWT_REFRESH_SECRET', 'EDGE_DB_PASSWORD') {
    Set-EnvValue -Path $envFile -Key $k -Value (New-Secret)
  }
  if ($CloudUrl) { Set-EnvValue -Path $envFile -Key 'CLOUD_URL' -Value $CloudUrl }
}
# Ports: explicit parameters win; otherwise keep what the file already says.
if ($PSBoundParameters.ContainsKey('Port') -or -not (Get-EnvValue $envFile 'PORT')) { Set-EnvValue -Path $envFile -Key 'PORT' -Value $Port }
if ($PSBoundParameters.ContainsKey('HttpPort') -or -not (Get-EnvValue $envFile 'HTTP_PORT')) { Set-EnvValue -Path $envFile -Key 'HTTP_PORT' -Value $HttpPort }
if (-not (Get-EnvValue $envFile 'EDGE_PG_PORT')) { Set-EnvValue -Path $envFile -Key 'EDGE_PG_PORT' -Value $PgPort }
$Port = [int](Get-EnvValue $envFile 'PORT' "$Port")
$HttpPort = [int](Get-EnvValue $envFile 'HTTP_PORT' "$HttpPort")
$PgPort = [int](Get-EnvValue $envFile 'EDGE_PG_PORT' "$PgPort")
$dbUser = Get-EnvValue $envFile 'EDGE_DB_USER' 'restaurantos'
$dbPassword = Get-EnvValue $envFile 'EDGE_DB_PASSWORD' 'restaurantos'
$dbName = Get-EnvValue $envFile 'EDGE_DB_NAME' 'restaurantos'

# ---- 5. Folder permissions -------------------------------------------------------
# The folder holds the hub's secrets: administrators + SYSTEM get full control,
# the low-privilege LOCAL SERVICE account (which runs the hub and its database)
# may modify, and nobody else can read it. The installing account is added
# explicitly because PostgreSQL's own tools drop the Administrators group.
foreach ($sub in 'data\edge', 'data', 'logs') { New-Item -ItemType Directory -Force -Path (Join-Path $InstallDir $sub) | Out-Null }
$me = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
$r = Invoke-Tool -Exe (Join-Path $env:SystemRoot 'System32\icacls.exe') -Arguments @(
  $InstallDir, '/inheritance:r',
  '/grant:r', '*S-1-5-32-544:(OI)(CI)F',
  '/grant:r', '*S-1-5-18:(OI)(CI)F',
  '/grant:r', '*S-1-5-19:(OI)(CI)M',
  '/grant:r', "*${me}:(OI)(CI)F")
if ($r.Code -ne 0) { Write-Warning "Could not restrict access to ${InstallDir}: $($r.Output)" }

# ---- 6. PostgreSQL (its own Windows service) --------------------------------------
$localService = Resolve-AccountName 'S-1-5-19'
$pgData = Join-Path $InstallDir 'data\pg'
$service = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
if (-not $service) {
  $pgBin = Join-Path $runtimeDir 'pgsql\bin'
  if (Test-PortListening $PgPort) {
    Stop-Install "Port $PgPort (the hub's database) is already used by $(Get-PortOwner $PgPort). Re-run with another one, e.g. -PgPort 54321."
  }
  if (-not (Test-Path (Join-Path $pgData 'PG_VERSION'))) {
    Write-Host 'Creating the local database ...'
    $pwFile = Join-Path $InstallDir 'data\pg-init.tmp'
    Write-TextFile -Path $pwFile -Text $dbPassword
    try {
      $r = Invoke-Tool -Exe (Join-Path $pgBin 'initdb.exe') -Arguments @(
        '-D', $pgData, '-U', $dbUser, "--pwfile=$pwFile", '-A', 'scram-sha-256', '-E', 'UTF8', '--locale=C')
    } finally {
      Remove-Item -Path $pwFile -Force -ErrorAction SilentlyContinue
    }
    if ($r.Code -ne 0) { Stop-Install "Could not create the database:`n$($r.Output)" }
    # Reachable from this PC only.
    Add-Content -Path (Join-Path $pgData 'postgresql.conf') -Encoding ASCII -Value @(
      '', '# Restaurant OS hub', "listen_addresses = '127.0.0.1'", "port = $PgPort")
  }
  $r = Invoke-Tool -Exe (Join-Path $pgBin 'pg_ctl.exe') -Arguments @(
    'register', '-N', $ServiceName, '-D', $pgData, '-S', 'auto', '-U', $localService)
  if ($r.Code -ne 0) { Stop-Install "Could not register the database service:`n$($r.Output)" }
  Write-TextFile -Path (Join-Path $InstallDir 'pg-runtime.txt') -Text "$runtimeId`n"
  & sc.exe description $ServiceName 'Restaurant OS hub - local PostgreSQL database' | Out-Null
  & sc.exe failure $ServiceName reset= 86400 actions= restart/5000/restart/5000/restart/60000 | Out-Null
}
if ((Get-Service -Name $ServiceName).Status -ne 'Running') {
  Write-Host 'Starting the database ...'
  try { Start-Service -Name $ServiceName } catch {
    Stop-Install "The database service did not start. See the newest file in $pgData\log, then run the installer again."
  }
}
$deadline = (Get-Date).AddSeconds(90)
while (-not (Test-PortListening $PgPort)) {
  if ((Get-Date) -gt $deadline) { Stop-Install "The database did not come up on port $PgPort within 90 seconds." }
  Start-Sleep -Seconds 2
}

# The hub's own database inside the cluster (created once).
$pgRuntime = $runtimeId
$pgRuntimeFile = Join-Path $InstallDir 'pg-runtime.txt'
if (Test-Path $pgRuntimeFile) { $pgRuntime = ([string](Get-Content $pgRuntimeFile -TotalCount 1)).Trim() }
$pgTools = Join-Path $InstallDir "runtime\$pgRuntime\pgsql\bin"
$pgEnv = @{ PGPASSWORD = $dbPassword }
$exists = $null
for ($i = 0; $i -lt 15; $i++) {
  $exists = Invoke-Tool -Exe (Join-Path $pgTools 'psql.exe') -Environment $pgEnv -Arguments @(
    '-h', '127.0.0.1', '-p', "$PgPort", '-U', $dbUser, '-d', 'postgres', '-tAc',
    "SELECT 1 FROM pg_database WHERE datname = '$($dbName -replace "'", "''")'")
  if ($exists.Code -eq 0) { break }
  Start-Sleep -Seconds 2   # the server accepts connections a moment after the port opens
}
if ($exists.Code -ne 0) {
  Stop-Install @"
Could not sign in to the local database:
$($exists.Output)
If you replaced .env.edge, its EDGE_DB_PASSWORD must be the one the database was
created with.
"@
}
if ($exists.Output -ne '1') {
  $r = Invoke-Tool -Exe (Join-Path $pgTools 'createdb.exe') -Environment $pgEnv -Arguments @(
    '-h', '127.0.0.1', '-p', "$PgPort", '-U', $dbUser, '-E', 'UTF8', $dbName)
  if ($r.Code -ne 0) { Stop-Install "Could not create the hub database:`n$($r.Output)" }
}

# ---- 7. Make this release the current one ------------------------------------------
$currentRelease = Join-Path $InstallDir 'current-release.txt'
$currentRuntime = Join-Path $InstallDir 'current-runtime.txt'
if (Test-Path $currentRelease) {
  $old = ([string](Get-Content $currentRelease -TotalCount 1)).Trim()
  if ($old -and $old -ne $bundle -and (Test-Path $currentRuntime)) {
    Copy-Item -Path $currentRelease -Destination (Join-Path $InstallDir 'previous-release.txt') -Force
    Copy-Item -Path $currentRuntime -Destination (Join-Path $InstallDir 'previous-runtime.txt') -Force
  }
}
Write-TextFile -Path $currentRelease -Text "$bundle`n"
Write-TextFile -Path $currentRuntime -Text "$runtimeId`n"
Remove-Item -Path (Join-Path $InstallDir 'pending-update.json') -Force -ErrorAction SilentlyContinue
Copy-Item -Path (Join-Path $releaseDir 'hub\root\*') -Destination $InstallDir -Force

# ---- 8. Start with Windows (before anyone signs in) ---------------------------------
Write-Host 'Registering the hub to start with Windows ...'
$action = New-ScheduledTaskAction -Execute 'powershell.exe' -WorkingDirectory $InstallDir `
  -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$InstallDir\hub-run.ps1`""
# Two triggers: at boot, and a watchdog every 5 minutes. The watchdog does nothing
# while the hub runs (MultipleInstances IgnoreNew) and starts it again if the
# launcher itself was ever killed - so the hub survives restarts AND crashes.
$watchdog = New-ScheduledTaskTrigger -Once -At (Get-Date).Date -RepetitionInterval (New-TimeSpan -Minutes 5)
$trigger = @((New-ScheduledTaskTrigger -AtStartup), $watchdog)
$principal = New-ScheduledTaskPrincipal -UserId $localService -LogonType ServiceAccount
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable `
  -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1) -MultipleInstances IgnoreNew
Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings `
  -Description 'Restaurant OS hub: API, POS, Kitchen and Admin for this branch.' -Force | Out-Null

# ---- 9. Firewall (tablets / phones on the LAN) ----------------------------------------
foreach ($p in @($HttpPort, $Port)) {
  $ruleName = "RestaurantOS Hub $p"
  if (-not (Get-NetFirewallRule -DisplayName $ruleName -ErrorAction SilentlyContinue)) {
    New-NetFirewallRule -DisplayName $ruleName -Direction Inbound -Action Allow -Protocol TCP -LocalPort $p -Profile Any | Out-Null
    Write-Host "Opened inbound TCP $p in Windows Firewall."
  }
}

# ---- 10. A sleeping PC is a stopped hub ------------------------------------------------
if (-not $KeepPowerSettings) {
  & powercfg.exe /change standby-timeout-ac 0 | Out-Null
  & powercfg.exe /change hibernate-timeout-ac 0 | Out-Null
  Write-Host 'Turned off sleep on mains power, so the hub stays reachable.'
}

# ---- 11. Start and wait until it answers -------------------------------------------------
Write-Host 'Starting the hub (the first start prepares the database and can take a few minutes) ...' -ForegroundColor Cyan
Start-ScheduledTask -TaskName $TaskName
$healthy = $false
$deadline = (Get-Date).AddSeconds($HealthTimeoutSeconds)
while ((Get-Date) -lt $deadline) {
  Start-Sleep -Seconds 5
  try {
    $resp = Invoke-WebRequest -Uri "http://127.0.0.1:$Port/health" -UseBasicParsing -TimeoutSec 5
    if ($resp.StatusCode -eq 200) { $healthy = $true; break }
  } catch { }
}

$suffix = ''
if ($HttpPort -ne 80) { $suffix = ":$HttpPort" }
$lan = Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
  Where-Object { $_.IPAddress -notlike '169.254.*' -and $_.IPAddress -ne '127.0.0.1' } |
  Select-Object -First 1 -ExpandProperty IPAddress

Write-Host ''
if (-not $healthy) {
  Write-Host "The hub was installed but is not answering yet." -ForegroundColor Yellow
  Write-Host "Give it a few more minutes, then double-click hub.cmd in $InstallDir to check."
  Write-Host "If it stays down, look at the files in $InstallDir\logs (hub.log first, then api.log)."
  if (-not $NoPause) { Read-Host 'Press Enter to close' | Out-Null }
  exit 1
}

Write-Host 'Done. The hub is running.' -ForegroundColor Green
Write-Host "  Pair it here    : http://localhost:$Port/setup"
if ($lan) { Write-Host "  From a tablet   : http://$lan`:$Port/setup" }
Write-Host "  On this PC      : http://localhost$suffix/pos  |  /kitchen  |  /admin"
if ($lan) { Write-Host "  On the network  : http://$lan$suffix/pos  |  http://$lan$suffix/kitchen  |  http://$lan$suffix/admin" }
Write-Host ''
Write-Host 'The hub starts by itself with Windows and keeps itself up to date.'
Write-Host "To check or control it later, double-click hub.cmd in $InstallDir."
if (-not $NoPause) { Read-Host 'Press Enter to close' | Out-Null }
exit 0
