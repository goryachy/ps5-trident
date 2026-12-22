<p align="center">
  <img src="assets/banner.png" alt="PS5 Trident" width="100%">
</p>

<p align="center">
  <strong>A native macOS app that installs PS5 jailbreaks on firmware 14.xx and bundles<br>
  an ELF payload loader with repository, version and backup tracking.</strong>
</p>

<p align="center">
  <img alt="Platform" src="https://img.shields.io/badge/macOS-13%2B-black?logo=apple">
  <img alt="Arch" src="https://img.shields.io/badge/universal-arm64%20%2B%20x86__64-blue">
  <img alt="Firmware" src="https://img.shields.io/badge/PS5%20firmware-14.00%E2%80%9314.23-2563EB">
</p>

<p align="center">
  <a href="https://github.com/goryachy/ps5-trident/releases/latest"><img alt="Download" src="https://img.shields.io/badge/%E2%AC%87%20Download%20the%20app-latest%20release-2563EB?style=for-the-badge"></a>
</p>

<p align="center"><sub>Universal <code>.app</code> in the release assets. After unzipping, clear the quarantine once:<br>
<code>xattr -dr com.apple.quarantine "/Applications/PS5 Trident.app"</code></sub></p>

Two things in one window:

1. **Jailbreak installer** — pick your chain on the **🔓 Jail** tab and the app
   runs the whole flow for you:
   - **Kraken** — firmware **14.00 / 14.10** (ELF chain; the Mac hosts `host.py`).
   - **ElNino** by BreadJS — firmware **14.22 / 14.23** (DNS + browser chain).
2. **ELF loader** — send payloads to the console (port 9021), add your own git
   repositories of `.elf`/`.bin`, pick any version per file from git history, and
   roll back to saved backups.

> ⚠️ **Firmware:** only PS5 **14.xx** in the ranges above. Newer firmware
> (e.g. 14.42) is **not** supported — don't update if you plan to use it.

Runs on **macOS 13+** as a **universal** build for **Apple Silicon (M1+)** and
**Intel**. Non-commercial, for use on your own console. The exploits and payloads
are the Kraken / AniketosHEN / kstuff-ng / BreadJS projects; this app is the GUI.

---

## Screenshots

**Choose your jailbreak** — pick the chain for your firmware, then follow the steps.

![Jailbreak tab](assets/screenshot-jailbreak.png)

**Load ELF** — connect to the console and send payloads; multi-select, ordered sending, a version picker per file.

![Load ELF tab](assets/screenshot-load-elf.png)

**Sources** — add any git repo of prebuilt payloads; releases become the version list.

![Sources tab](assets/screenshot-sources.png)

---

## Features

- **Guided install** — step-by-step flow per jailbreak; once the host is up
  (Kraken) or the DNS is set (ElNino), the exact on-console steps appear in the
  app, taken from the official guides.
- **Automatic payloads** — clones the Kraken repo (`host.py`, HEN, `kstuff`); no
  manual downloads.
- **Built-in ELF loader** — send payloads to port 9021, grouped into collapsible
  accordions by source; multi-select and ordered sending with a configurable
  pause; a Disconnect button to switch between consoles.
- **Add repositories** — point the app at any git repo of ready `.elf`/`.bin`
  payloads; they show up in the loader under that source.
- **Version tracking** — every payload defaults to its latest build; expand it to
  pick any earlier version straight from git history (works offline).
- **Backups & rollback** — updates keep a dated backup; restore any saved
  exploit version from the Versions tab.
- **Self-updating** — checks GitHub on launch and offers to update itself.
- **5 languages** — English, Spanish, Portuguese, Russian, Ukrainian.

---

## 1. Opening the app (READ THIS FIRST)

The app is self-signed, so on first launch macOS shows a warning like
"cannot be opened because the developer cannot be verified" or "is damaged".
This is expected. Open it **once** the right way; after that a normal
double-click works.

**Normal way:**
1. **Right-click** `PS5 Trident.app` (or Ctrl-click).
2. Choose **Open**.
3. Click **Open** again in the dialog.

**If macOS says the app is "damaged and can't be opened":**
Open **Terminal** and run this once (drag `PS5 Trident.app` into the window to
fill in the path):

```bash
xattr -dr com.apple.quarantine "/path/to/PS5 Trident.app"
```

Then launch it with a double-click.

---

## 2. First launch — what happens

On the very first open, the app gets everything ready:

- **Checks developer tools** (`git` and `python3`). If they're missing, it
  offers to install the Command Line Tools — click Install, wait for macOS to
  finish, then reopen PS5 Trident.
- **Downloads the files** — it offers to clone the `PS5-Kraken-Jailbreak` repo
  (which contains `host.py`, HEN and the ready `kstuff` payloads) into
  `~/Documents/ps5-dev/PS5-Kraken-Jailbreak`. Click Download.

Nothing else needs to be fetched by hand.

---

## 3. Jailbreaking

### Kraken (firmware 14.00 / 14.10)

1. **Put the PS5 and the Mac on the same Wi-Fi/LAN.**
2. On the **🔓 Jail** tab pick **Kraken**, enter the PS5's IP and press Check.
3. Press **Start host.py** — a Terminal opens; type your Mac password there
   (ports 443/53 need admin rights). Keep that window open.
4. The app now shows the on-console steps: set the PS5 **Primary DNS** to your
   **Mac's IP** (shown in the Host step), open **Settings → User's Guide**, then
   on the Inkjet page press **Jailbreak** (a first-try miss is normal — reopen
   and retry), and finally **Load HEN**.
5. When the header lights up **🎉 HACKED**, the console is jailbroken.
6. With **Auto-JB / Auto-HEN** checked, the kernel payload and HEN are sent
   automatically. Otherwise send them by hand from the payload step.

### ElNino (firmware 14.22 / 14.23, BreadJS)

The Mac is not involved — it's a DNS + browser chain:

1. On the **🔓 Jail** tab pick **ElNino**; step 1 shows the **DNS** to set on the
   console.
2. Step 2 shows the page address, plus the on-console instructions: open
   **Settings → User's Guide** (with the DNS set this opens the browser), go to
   the address, and the chain runs on its own — watch the on-screen Logs panel.

> ⚠️ The ElNino DNS/URL come from public sources and route your console's
> traffic through a third-party server. Fakes exist — use only the official
> BreadJS source. Firmware 14.42 is not supported; do not update.

---

## 4. The tabs

Five tabs on the left; the log is always visible at the bottom.

- **🔓 Jail** — the main screen. Pick your jailbreak with a card for your
  firmware. For Kraken, an exploit-version dropdown appears below: available
  versions are fetched on launch, the chosen one is downloaded on click, and if
  a newer one ships the app offers to update. Below that are the steps for the
  selected jailbreak (host + Auto-JB/Auto-HEN for Kraken; DNS + page for ElNino),
  with the on-console instructions appearing at the right moment.
- **📤 Load ELF** — manual payload sending. Enter the PS5 IP/port and press
  **Connect** (the indicator shows whether `elfldr` is open on 9021); a
  **Disconnect** button lets you clear the current console and connect another
  one if you own several. Payloads are grouped into collapsible **accordions by
  source** (jail folder, each added repo, your own files). Only loadable
  payloads are shown (`.elf` / `.bin`, since port 9021 only accepts executable
  ELF). Each row has its own version picker; check the ones you want and send
  them in order. The action bar (selection count, pause between sends, **Load
  selected**) and the **Add your own** button sit at the top.
- **🌐 Sources** — add your own git repo of ready `.elf`/`.bin` payloads (URL +
  firmware). Found payloads show up in the Load ELF loader under that source's
  name. Note: source-code repos that need `make` do **not** contain ready
  payloads; only add sources you trust — a foreign payload goes straight into
  the PS5 kernel.
- **🧩 Versions** — roll back to previously saved exploit versions (backups) and
  delete old copies (one by one, or "Delete all"). The working exploit version
  is chosen from the dropdown on the **🔓 Jail** tab.
- **⚙️ Settings** — update the jail files (with a backup), one **data folder**
  (the root where downloads and backups live, with "Open in Finder"), check for
  app updates, and a link to the project's GitHub. Per-jailbreak subfolders are
  managed automatically. `host.py` and Auto-JB/HEN live on the Jail tab (step 2)
  since they're Kraken-only.

---

## 5. Updates

On each launch PS5 Trident checks GitHub. If there are new commits it shows
**Update available → Download / Later**. Download saves the current version to a
backup and pulls the new one (`backups/<date>/…`, restorable from the
**🧩 Versions** tab).

---

## 6. Which payload for which firmware

- **14.00 (retail)** — `kstuff-ng-14.00-notf-fpkgp2-p3.elf` (P3, working
  fake-SELF launch).
- **14.10** — `kstuff-ng-14.10-notf-fpkgp2.elf` (P2). FPKG install works;
  **PS4-game / fake-SELF launch on 14.10 is not yet confirmed** — a limitation
  of the chain itself, not the app.

The Kraken chain does not support firmware newer than 14.10. ElNino covers
14.22 / 14.23. Nothing above 14.23 is supported.

---

## 7. Troubleshooting

- **"Damaged" / won't open** — see section 1.
- **host.py won't start** — make sure you typed the Mac password in the Terminal
  window; ports 443/53 require admin rights.
- **Exploit doesn't fire** — check that the PS5 DNS points at your Mac's IP and
  both machines are on the same network. For Kraken, a first-try miss is normal;
  reopen User's Guide and press Jailbreak again, sometimes several times.
- **No payloads in the list** — on the **⚙️ Settings** tab update the
  repositories.

---

## Platforms

- **macOS Apple Silicon (M1 and newer)** — the primary, tested build.
- **macOS on Intel** — shipped in the same universal binary (arm64 + x86_64).
- **Windows / Linux** — there is no native app yet: the UI is written in
  SwiftUI/AppKit (Apple-only frameworks). The jailbreak chain itself is not
  limited by this, though — `host.py` is cross-platform and can be run from the
  terminal on Windows/Linux directly (see the upstream Kraken repo).

---

## Building from source

Requires the Xcode Command Line Tools (`swiftc`, `lipo`, `codesign`). The whole
app is a single Swift file. To build the universal `.app`:

```bash
./build.sh
```

This compiles for arm64 and x86_64, merges them with `lipo`, and signs the
bundle. The result is `PS5 Trident.app`.

---

*Community tool for personal use on your own console. The app is only the GUI —
the exploits and payloads are the Kraken / AniketosHEN / kstuff-ng / BreadJS
projects.*
