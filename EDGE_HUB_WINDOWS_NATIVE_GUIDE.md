# Setting up your Restaurant OS hub on Windows — without Docker

Use this guide when the hub computer **cannot run Docker Desktop**: an older
Windows 10 (before version 22H2), a PC without virtualization, or one with little
memory. The hub does the same job — it runs your restaurant locally and keeps
working when the internet is down — but as ordinary Windows programs.

If the PC runs Docker Desktop fine, you can use either guide; this one is lighter
on the computer.

You'll need: the hub computer (64-bit Windows 10 or newer, about 4 GB of free
disk space), its power and network cable, and the **pairing code** from your
Restaurant OS dashboard.

---

## The quick way — a ready-made package from the dashboard

In the dashboard open **Hubs → Download hub package**, choose **Windows without
Docker**, and download. On the hub computer unzip the file and **double-click
`install.cmd`**. Click **Yes** when Windows asks for permission. That one file
does everything, and the hub starts already paired — skip Steps 1 and 2 below.

The steps below are for installing by hand with a pairing code.

---

## Step 1 — Run the installer

1. From **https://github.com/Vahan132/restaurant-os-hub** download
   `install-hub-native.bat` and `install-hub-native.ps1` into one folder.
2. **Double-click `install-hub-native.bat`.**
3. Windows asks for permission ("Do you want to allow this app to make
   changes?") — click **Yes**.
4. A window opens and does everything: it downloads the hub, sets up its
   database, makes it start with Windows and opens the network ports. The first
   start takes a few minutes. Wait for **"Done. The hub is running."**

The installer prints the addresses to use in the next step.

### No internet on the hub computer?

On another computer open
**https://github.com/Vahan132/restaurant-os-hub/releases/tag/win-bundle** and
download `hub-windows.json` and the two `hub-…zip` files. Copy them, together
with `install-hub-native.bat` and `install-hub-native.ps1`, into one folder on
the hub computer (a USB stick works) and double-click `install-hub-native.bat`.

For a dashboard package on a computer without internet, copy those same files
into the unzipped package folder before double-clicking `install.cmd`.

---

## Step 2 — Pair the hub

1. On the hub computer open **http://localhost:3001/setup**.
2. Type in your **pairing code** and confirm.
3. The page tells you it's connected. The hub restarts itself and is live.

---

## Step 3 — Open the apps

On any device on the same network, open the hub's address (the installer printed
it; it looks like `http://192.168.1.50`):

| App     | Address                   |
| ------- | ------------------------- |
| POS     | `http://<hub-address>/pos`     |
| Kitchen | `http://<hub-address>/kitchen` |
| Admin   | `http://<hub-address>/admin`   |

Ask whoever manages your network to give the hub computer a **fixed address**, so
these links keep working.

---

## Everyday use

In the hub folder (`C:\RestaurantOS`) double-click **`hub.cmd`** to see whether
the hub is running and which version it has. From a terminal you can also run:

| Command          | What it does                                          |
| ---------------- | ----------------------------------------------------- |
| `hub status`     | Is it running, which version, the addresses           |
| `hub restart`    | Stop and start the hub                                |
| `hub update`     | Update now                                            |
| `hub logs`       | Open the log folder                                   |
| `hub uninstall`  | Remove the hub (your data folder is kept)             |

**Updates.** The hub updates itself in the background. If a new version does not
start properly, the hub goes back to the previous one by itself. You can also
press **Update now** on the Hubs page of the dashboard.

**Restarts and crashes.** The hub starts with Windows — nobody has to sign in.
If one of its programs stops, it is started again within seconds; if the whole
hub is ever stopped, Windows starts it again within five minutes. The database
runs as a Windows service with the same protection.

**After a power cut.** The hub comes back as soon as Windows is running. For
the computer itself to switch back on when power returns, turn on "restore on AC
power loss" (the name varies) in the computer's BIOS settings.

**Sleep.** The installer turns off sleep while the PC is plugged in, because a
sleeping PC is a stopped hub.

---

## If something is wrong

- **The installer says a port is already in use.** Another program uses port 80
  or 3001. Close it, or install on other ports:
  `install-hub-native.bat -HttpPort 8080` (the apps are then at
  `http://<hub-address>:8080/pos`).
- **"The hub was installed but is not answering yet."** Wait a few minutes and
  run `hub status`. If it stays down, send the files from `C:\RestaurantOS\logs`
  (`hub.log` and `api.log` first) to support.
- **Run the installer again** at any time — it repairs the installation and keeps
  your settings, pairing and data.

## What gets installed

Everything lives in `C:\RestaurantOS`: the hub programs, their own copy of
Node.js and PostgreSQL, your settings (`.env.edge`), the database (`data\pg`),
the pairing and uploaded pictures (`data\edge`) and the logs. Outside that folder
the installer adds a Windows service for the database (`RestaurantOSPostgres`), a
scheduled task (`RestaurantOS Hub`), two firewall rules and — only if it is
missing — the Microsoft Visual C++ runtime.

This is a separate installation from the Docker-based hub. Data is **not** moved
between the two.
