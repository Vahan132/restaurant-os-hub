# ArtRestOS Print Agent (Windows)

A small background program for a Windows POS till. The POS web page hands it
the receipt and it prints on a printer already installed in Windows — USB,
network or Bluetooth, with the printer's normal driver. No browser print
window, no device chooser.

## Install on a till

Sign in to Windows as the user the till runs under, open PowerShell (not as
administrator) and run:

```powershell
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12; irm https://raw.githubusercontent.com/Vahan132/restaurant-os-hub/main/install-print-agent.ps1 | iex
```

Or download `install-print-agent.bat`, `install-print-agent.ps1` and
`artrestos-print-agent.ps1` into one folder and double-click the `.bat`.

Then, in Admin → Settings → Operations → Receipt printer, turn on direct
printing and set the connection to **Windows print service**. On the till,
open the POS, press **Printer** and choose the printer.

Run the installer again to update. `install-print-agent.ps1 -Uninstall` removes it.

## How it works

- Listens on `127.0.0.1:17777` only — not reachable from other computers.
- Answers only pages from `*.artrestos.am` and from local-network addresses
  (the offline hub). Extra sites can be added to `allowedOrigins` in the
  settings file.
- Starts when the Windows user signs in (per-user `Run` entry) and runs as that
  user, so it sees that user's printers.
- Settings (`config.json`) and the log (`agent.log`) are in
  `%LOCALAPPDATA%\ArtRestOS\PrintAgent`.

| Request | Purpose |
| --- | --- |
| `GET /status` | Version, installed printers, the printer in use, mode |
| `POST /printer` | `{ "name": "...", "mode": "raw" \| "driver" }` — choose printer / mode |
| `POST /print` | Body = ESC/POS bytes (mode `raw`) |
| `POST /print-image` | Body = PNG of the receipt (mode `driver`) |

**Modes.** `raw` (default) sends the POS's ESC/POS job straight to the printer:
sharp text, paper cut, cash drawer. `driver` prints the receipt picture through
the Windows driver, for printers that do not understand ESC/POS.

## Files

`artrestos-print-agent.ps1`, `install-print-agent.ps1` and
`install-print-agent.bat` live in `api/windows/` next to the hub installers
because `mirror-hub.yml` already publishes that folder to the public
`restaurant-os-hub` repo, which is where tills download them from. The agent
itself has nothing to do with the hub: it runs on the till.
