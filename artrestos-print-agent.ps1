<#
  PRINT-2 - ArtRestOS Print Agent (Windows)

  A tiny background program for a POS till. It listens ONLY on this computer
  (127.0.0.1) and prints the receipts the POS web page sends it, on a printer
  that is already installed in Windows - USB, network or Bluetooth, with its
  normal driver. No browser print window, no device chooser, no driver swap.

  The POS (https://<restaurant>.artrestos.am/pos, or the offline hub's LAN
  address) calls:
    GET  /status        -> agent version, installed printers, chosen printer
    POST /printer       -> { "name": "...", "mode": "raw" | "driver" }  choose printer
    POST /print         -> body = ESC/POS bytes        (mode "raw", the default)
    POST /print-image   -> body = PNG of the receipt   (mode "driver")

  Modes:
    raw     sends the POS's ESC/POS job straight to the printer (crisp, cuts the
            paper, can open the cash drawer). Right for thermal receipt printers.
    driver  prints the receipt picture through the Windows driver. For printers
            that do not understand ESC/POS.

  Installed and started at logon by install-print-agent.ps1. Runs as the
  logged-in user so it sees exactly that user's printers. Settings and the log
  live in %LOCALAPPDATA%\ArtRestOS\PrintAgent.

  Keep this file plain ASCII: Windows PowerShell 5.1 reads BOM-less scripts as ANSI.
#>
[CmdletBinding()]
param(
    [int]$Port = 17777,
    [string]$DataDir = ''
)

$ErrorActionPreference = 'Stop'
$AgentVersion = '1.0.0'
# Test mode (set by the automated check, never on a till): fake printers, and
# jobs are written to a file instead of a printer.
$TestMode = [bool]$env:ARTRESTOS_PRINT_AGENT_TEST
$MaxBodyBytes = 8MB

if (-not $DataDir) { $DataDir = Join-Path $env:LOCALAPPDATA 'ArtRestOS\PrintAgent' }
if (-not (Test-Path $DataDir)) { New-Item -ItemType Directory -Path $DataDir -Force | Out-Null }
$ConfigPath = Join-Path $DataDir 'config.json'
$LogPath = Join-Path $DataDir 'agent.log'

function Write-Log([string]$Message) {
    try {
        if ((Test-Path $LogPath) -and ((Get-Item $LogPath).Length -gt 1MB)) {
            Move-Item -Path $LogPath -Destination ($LogPath + '.old') -Force
        }
        Add-Content -Path $LogPath -Value ("{0}  {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message) -Encoding UTF8
    } catch { }
}

# ---- settings ---------------------------------------------------------------

function Read-Config {
    $cfg = @{ printer = ''; mode = 'raw'; allowedOrigins = @() }
    if (Test-Path $ConfigPath) {
        try {
            $raw = Get-Content -Path $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($raw.printer) { $cfg.printer = [string]$raw.printer }
            if ($raw.mode -eq 'driver') { $cfg.mode = 'driver' }
            if ($raw.allowedOrigins) { $cfg.allowedOrigins = @($raw.allowedOrigins | ForEach-Object { [string]$_ }) }
        } catch { Write-Log "config unreadable, using defaults: $($_.Exception.Message)" }
    }
    return $cfg
}

function Save-Config($cfg) {
    $json = $cfg | ConvertTo-Json -Depth 4
    [System.IO.File]::WriteAllText($ConfigPath, $json, (New-Object System.Text.UTF8Encoding($false)))
}

# ---- who may call -----------------------------------------------------------

# The POS on the cloud, and the POS served by an offline hub on the LAN.
$OriginPatterns = @(
    '^https://([a-z0-9-]+\.)*artrestos\.am$',
    '^https?://(localhost|127\.0\.0\.1)(:\d+)?$',
    '^https?://([a-z0-9-]+\.)*localhost(:\d+)?$',
    '^https?://[a-z0-9-]+\.local(:\d+)?$',
    '^https?://10\.\d{1,3}\.\d{1,3}\.\d{1,3}(:\d+)?$',
    '^https?://192\.168\.\d{1,3}\.\d{1,3}(:\d+)?$',
    '^https?://172\.(1[6-9]|2\d|3[01])\.\d{1,3}\.\d{1,3}(:\d+)?$',
    '^https?://100\.(6[4-9]|[7-9]\d|1[01]\d|12[0-7])\.\d{1,3}\.\d{1,3}(:\d+)?$'
)

function Test-Origin([string]$Origin, $cfg) {
    if (-not $Origin) { return $false }
    $o = $Origin.ToLowerInvariant()
    foreach ($p in $OriginPatterns) { if ($o -match $p) { return $true } }
    foreach ($extra in $cfg.allowedOrigins) { if ($o -eq $extra.ToLowerInvariant()) { return $true } }
    return $false
}

# ---- printers ---------------------------------------------------------------

# Kept apart from Get-Printers so that test mode never touches System.Drawing.
function Get-InstalledPrinters {
    Add-Type -AssemblyName System.Drawing
    $default = (New-Object System.Drawing.Printing.PrinterSettings).PrinterName
    $list = @()
    foreach ($name in [System.Drawing.Printing.PrinterSettings]::InstalledPrinters) {
        $list += @{ name = [string]$name; isDefault = ([string]$name -eq $default) }
    }
    return $list
}

function Get-Printers {
    if ($TestMode) {
        return @(
            @{ name = 'Test Receipt Printer'; isDefault = $true },
            @{ name = 'Test Office Printer'; isDefault = $false }
        )
    }
    return @(Get-InstalledPrinters)
}

# The chosen printer if it is still installed, else the Windows default printer.
function Resolve-Printer($cfg, $printers) {
    if ($cfg.printer) {
        foreach ($p in $printers) { if ($p.name -eq $cfg.printer) { return $p.name } }
    }
    foreach ($p in $printers) { if ($p.isDefault) { return $p.name } }
    return ''
}

$RawPrinterSource = @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;

public static class ArtRestOsRawPrinter
{
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private class DOCINFO
    {
        [MarshalAs(UnmanagedType.LPWStr)] public string pDocName;
        [MarshalAs(UnmanagedType.LPWStr)] public string pOutputFile;
        [MarshalAs(UnmanagedType.LPWStr)] public string pDataType;
    }

    [DllImport("winspool.drv", EntryPoint = "OpenPrinterW", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern bool OpenPrinter(string printerName, out IntPtr handle, IntPtr defaults);

    [DllImport("winspool.drv", SetLastError = true)]
    private static extern bool ClosePrinter(IntPtr handle);

    [DllImport("winspool.drv", EntryPoint = "StartDocPrinterW", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern int StartDocPrinter(IntPtr handle, int level, [In] DOCINFO docInfo);

    [DllImport("winspool.drv", SetLastError = true)]
    private static extern bool EndDocPrinter(IntPtr handle);

    [DllImport("winspool.drv", SetLastError = true)]
    private static extern bool StartPagePrinter(IntPtr handle);

    [DllImport("winspool.drv", SetLastError = true)]
    private static extern bool EndPagePrinter(IntPtr handle);

    [DllImport("winspool.drv", SetLastError = true)]
    private static extern bool WritePrinter(IntPtr handle, byte[] bytes, int count, out int written);

    // Hands the bytes to the Windows spooler untouched ("RAW"), so the printer
    // itself interprets them (ESC/POS).
    public static void Send(string printerName, byte[] data, string docName, string dataType)
    {
        IntPtr handle;
        if (!OpenPrinter(printerName, out handle, IntPtr.Zero))
            throw new Win32Exception(Marshal.GetLastWin32Error(), "Cannot open printer '" + printerName + "'");
        try
        {
            DOCINFO doc = new DOCINFO();
            doc.pDocName = docName;
            doc.pOutputFile = null;
            doc.pDataType = dataType;
            if (StartDocPrinter(handle, 1, doc) == 0)
                throw new Win32Exception(Marshal.GetLastWin32Error(), "Cannot start a print job");
            try
            {
                if (!StartPagePrinter(handle))
                    throw new Win32Exception(Marshal.GetLastWin32Error(), "Cannot start a page");
                try
                {
                    int written;
                    if (!WritePrinter(handle, data, data.Length, out written))
                        throw new Win32Exception(Marshal.GetLastWin32Error(), "Cannot write to the printer");
                    if (written != data.Length)
                        throw new Exception("Printer accepted " + written + " of " + data.Length + " bytes");
                }
                finally { EndPagePrinter(handle); }
            }
            finally { EndDocPrinter(handle); }
        }
        finally { ClosePrinter(handle); }
    }
}
'@

# Newer "class" (v4) drivers only pass bytes through under the XPS_PASS data
# type; classic (v3) drivers - nearly every receipt printer - use RAW.
function Get-RawDataType([string]$Printer) {
    try {
        $p = Get-Printer -Name $Printer -ErrorAction Stop
        $d = Get-PrinterDriver -Name $p.DriverName -ErrorAction Stop
        if ($d.MajorVersion -eq 4) { return 'XPS_PASS' }
    } catch { }
    return 'RAW'
}

function Send-Raw([string]$Printer, [byte[]]$Data) {
    if ($TestMode) {
        [System.IO.File]::WriteAllBytes((Join-Path $DataDir 'last-job.bin'), $Data)
        return
    }
    if (-not ('ArtRestOsRawPrinter' -as [type])) { Add-Type -TypeDefinition $RawPrinterSource }
    [ArtRestOsRawPrinter]::Send($Printer, $Data, 'ArtRestOS receipt', (Get-RawDataType $Printer))
}

# Print the receipt picture through the Windows driver. The picture is in
# printer dots (203 per inch), so its size on paper is pixels / 203 inches.
function Send-Image([string]$Printer, [byte[]]$Png) {
    if ($TestMode) {
        [System.IO.File]::WriteAllBytes((Join-Path $DataDir 'last-job.png'), $Png)
        return
    }
    Send-ImageToDriver $Printer $Png
}

function Send-ImageToDriver([string]$Printer, [byte[]]$Png) {
    Add-Type -AssemblyName System.Drawing
    $stream = New-Object System.IO.MemoryStream(, $Png)
    $image = [System.Drawing.Image]::FromStream($stream)
    try {
        # PaperSize and DrawImage both work in hundredths of an inch.
        $width = [int][Math]::Ceiling($image.Width / 203.0 * 100)
        $height = [int][Math]::Ceiling($image.Height / 203.0 * 100)
        $doc = New-Object System.Drawing.Printing.PrintDocument
        $doc.DocumentName = 'ArtRestOS receipt'
        $doc.PrinterSettings.PrinterName = $Printer
        # No "Printing..." progress window.
        $doc.PrintController = New-Object System.Drawing.Printing.StandardPrintController
        $doc.DefaultPageSettings.PaperSize = New-Object System.Drawing.Printing.PaperSize('Receipt', $width, $height)
        $doc.DefaultPageSettings.Margins = New-Object System.Drawing.Printing.Margins(0, 0, 0, 0)
        $doc.OriginAtMargins = $false
        $handler = {
            param($sender, $e)
            $e.Graphics.DrawImage($image, 0, 0, $width, $height)
            $e.HasMorePages = $false
        }.GetNewClosure()
        $doc.add_PrintPage($handler)
        $doc.Print()
        $doc.Dispose()
    } finally {
        $image.Dispose()
        $stream.Dispose()
    }
}

# ---- minimal HTTP over a loopback socket ------------------------------------
# A plain TcpListener on 127.0.0.1 needs no administrator rights, no URL
# reservation and no firewall rule (unlike HttpListener / http.sys).

function Read-Request([System.Net.Sockets.NetworkStream]$Stream) {
    $buffer = New-Object byte[] 8192
    $data = New-Object System.IO.MemoryStream
    $headerEnd = -1
    while ($headerEnd -lt 0) {
        $n = $Stream.Read($buffer, 0, $buffer.Length)
        if ($n -le 0) { return $null }
        $data.Write($buffer, 0, $n)
        if ($data.Length -gt 65536) { throw 'Request header too large' }
        $bytes = $data.GetBuffer()
        for ($i = 3; $i -lt $data.Length; $i++) {
            if ($bytes[$i] -eq 10 -and $bytes[$i - 1] -eq 13 -and $bytes[$i - 2] -eq 10 -and $bytes[$i - 3] -eq 13) {
                $headerEnd = $i + 1
                break
            }
        }
    }
    $all = $data.ToArray()
    $headText = [System.Text.Encoding]::ASCII.GetString($all, 0, $headerEnd)
    $lines = $headText -split "`r`n"
    $parts = $lines[0] -split ' '
    if ($parts.Length -lt 2) { throw 'Bad request line' }
    $headers = @{}
    for ($i = 1; $i -lt $lines.Length; $i++) {
        $idx = $lines[$i].IndexOf(':')
        if ($idx -gt 0) { $headers[$lines[$i].Substring(0, $idx).Trim().ToLowerInvariant()] = $lines[$i].Substring($idx + 1).Trim() }
    }
    $length = 0
    if ($headers.ContainsKey('content-length')) { $length = [int]$headers['content-length'] }
    if ($length -gt $MaxBodyBytes) { throw 'Request body too large' }
    $body = New-Object System.IO.MemoryStream
    $already = $all.Length - $headerEnd
    if ($already -gt 0) { $body.Write($all, $headerEnd, $already) }
    while ($body.Length -lt $length) {
        $n = $Stream.Read($buffer, 0, $buffer.Length)
        if ($n -le 0) { throw 'Connection closed before the whole body arrived' }
        $body.Write($buffer, 0, $n)
    }
    return @{
        method  = $parts[0].ToUpperInvariant()
        path    = ($parts[1] -split '\?')[0]
        headers = $headers
        body    = $body.ToArray()
    }
}

function Send-Response([System.Net.Sockets.NetworkStream]$Stream, [int]$Status, [string]$Reason, [hashtable]$Headers, [byte[]]$Body) {
    if ($null -eq $Body) { $Body = New-Object byte[] 0 }
    $head = "HTTP/1.1 $Status $Reason`r`n"
    foreach ($k in $Headers.Keys) { $head += "${k}: $($Headers[$k])`r`n" }
    $head += "Content-Length: $($Body.Length)`r`nConnection: close`r`n`r`n"
    $headBytes = [System.Text.Encoding]::ASCII.GetBytes($head)
    $Stream.Write($headBytes, 0, $headBytes.Length)
    if ($Body.Length -gt 0) { $Stream.Write($Body, 0, $Body.Length) }
    $Stream.Flush()
}

function Send-Json([System.Net.Sockets.NetworkStream]$Stream, [int]$Status, [string]$Reason, [hashtable]$Cors, $Payload) {
    $headers = @{ 'Content-Type' = 'application/json; charset=utf-8'; 'Cache-Control' = 'no-store' }
    foreach ($k in $Cors.Keys) { $headers[$k] = $Cors[$k] }
    $json = $Payload | ConvertTo-Json -Depth 5 -Compress
    Send-Response $Stream $Status $Reason $headers ([System.Text.Encoding]::UTF8.GetBytes($json))
}

function Get-Status($cfg) {
    $printers = @(Get-Printers)
    return @{
        ok       = $true
        agent    = 'artrestos-print-agent'
        version  = $AgentVersion
        printers = $printers
        printer  = (Resolve-Printer $cfg $printers)
        chosen   = [bool]$cfg.printer
        mode     = $cfg.mode
    }
}

function Invoke-Request([System.Net.Sockets.NetworkStream]$Stream) {
    $req = Read-Request $Stream
    if ($null -eq $req) { return }
    $cfg = Read-Config
    $origin = ''
    if ($req.headers.ContainsKey('origin')) { $origin = $req.headers['origin'] }
    $allowed = Test-Origin $origin $cfg

    $cors = @{}
    if ($allowed) {
        $cors['Access-Control-Allow-Origin'] = $origin
        $cors['Vary'] = 'Origin'
        # Chrome asks for this before a public site may call a local address.
        $cors['Access-Control-Allow-Private-Network'] = 'true'
    }

    if ($req.method -eq 'OPTIONS') {
        $pre = @{}
        foreach ($k in $cors.Keys) { $pre[$k] = $cors[$k] }
        $pre['Access-Control-Allow-Methods'] = 'GET, POST, OPTIONS'
        $pre['Access-Control-Allow-Headers'] = 'content-type'
        $pre['Access-Control-Max-Age'] = '600'
        Send-Response $Stream 204 'No Content' $pre $null
        return
    }

    # A page from any other site gets nothing; printing always needs a known site.
    if (($origin -and -not $allowed) -or ($req.method -eq 'POST' -and -not $allowed)) {
        Write-Log "refused $($req.method) $($req.path) from origin '$origin'"
        Send-Json $Stream 403 'Forbidden' $cors @{ ok = $false; code = 'ORIGIN_NOT_ALLOWED'; error = 'This site is not allowed to use the print agent.' }
        return
    }

    try {
        if ($req.method -eq 'GET' -and $req.path -eq '/status') {
            Send-Json $Stream 200 'OK' $cors (Get-Status $cfg)
            return
        }

        if ($req.method -eq 'POST' -and $req.path -eq '/printer') {
            $in = [System.Text.Encoding]::UTF8.GetString($req.body) | ConvertFrom-Json
            if ($null -ne $in.name) {
                $name = [string]$in.name
                if ($name -and -not (@(Get-Printers) | Where-Object { $_.name -eq $name })) {
                    Send-Json $Stream 404 'Not Found' $cors @{ ok = $false; code = 'PRINTER_NOT_FOUND'; error = "Printer '$name' is not installed on this computer." }
                    return
                }
                $cfg.printer = $name
            }
            if ($in.mode -eq 'raw' -or $in.mode -eq 'driver') { $cfg.mode = [string]$in.mode }
            Save-Config $cfg
            Write-Log "printer set to '$($cfg.printer)', mode $($cfg.mode)"
            Send-Json $Stream 200 'OK' $cors (Get-Status $cfg)
            return
        }

        if ($req.method -eq 'POST' -and ($req.path -eq '/print' -or $req.path -eq '/print-image')) {
            if ($req.body.Length -eq 0) {
                Send-Json $Stream 400 'Bad Request' $cors @{ ok = $false; code = 'EMPTY_JOB'; error = 'Nothing to print.' }
                return
            }
            $printer = Resolve-Printer $cfg @(Get-Printers)
            if (-not $printer) {
                Send-Json $Stream 409 'Conflict' $cors @{ ok = $false; code = 'NO_PRINTER'; error = 'No printer is installed or chosen on this computer.' }
                return
            }
            if ($req.path -eq '/print') { Send-Raw $printer $req.body } else { Send-Image $printer $req.body }
            Write-Log "printed $($req.body.Length) bytes on '$printer' ($($req.path))"
            Send-Json $Stream 200 'OK' $cors @{ ok = $true; printer = $printer; bytes = $req.body.Length }
            return
        }

        Send-Json $Stream 404 'Not Found' $cors @{ ok = $false; code = 'NOT_FOUND'; error = 'Unknown request.' }
    } catch {
        $message = $_.Exception.Message
        if ($_.Exception.InnerException) { $message = $_.Exception.InnerException.Message }
        Write-Log "error on $($req.method) $($req.path): $message"
        Send-Json $Stream 500 'Internal Server Error' $cors @{ ok = $false; code = 'PRINT_FAILED'; error = $message }
    }
}

# ---- main loop --------------------------------------------------------------

$listener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, $Port)
try {
    $listener.Start()
} catch {
    # Almost always: another copy of the agent already owns the port.
    Write-Log "cannot listen on 127.0.0.1:$Port - $($_.Exception.Message)"
    exit 1
}
Write-Log "ArtRestOS print agent $AgentVersion listening on 127.0.0.1:$Port"

while ($true) {
    $client = $null
    try {
        $client = $listener.AcceptTcpClient()
        # One request at a time; a silent connection must not hold up the next one.
        $client.ReceiveTimeout = 2000
        $client.SendTimeout = 5000
        Invoke-Request $client.GetStream()
    } catch {
        Write-Log "connection error: $($_.Exception.Message)"
    } finally {
        if ($client) { try { $client.Close() } catch { } }
    }
}
