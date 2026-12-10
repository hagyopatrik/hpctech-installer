# 🚀 HPC Tech App Installer

A **PowerShell** tool with a **graphical interface** in the HPC Tech look that provisions a fresh Windows machine in minutes.
Tick the apps you want, click **Telepítés**, and they install **silently, in the order you picked them**, with no installer windows to click through.

Powered by **winget**, with an automatic **Chocolatey** fallback.

---

## 📥 Quick start

Run it with a single line, **no download needed**:

```powershell
irm https://installer.hpctech.hu | iex
```

Direct raw URL:

```powershell
irm https://raw.githubusercontent.com/hagyopatrik/hpctech-installer/main/Install-Apps.ps1 | iex
```

If script execution is blocked on the machine:

```powershell
powershell -ExecutionPolicy Bypass -Command "irm https://installer.hpctech.hu | iex"
```

> 💡 The script **self-elevates**: if it isn't running as Administrator, it saves a copy to `%TEMP%` and relaunches itself elevated. It also relaunches in Windows PowerShell when started from PowerShell 7, because the GUI needs it.

---

## ✨ Features

- 🖥️ **GUI in the HPC Tech brand**: dark theme, mint/green accents, the vector logo drawn straight from the brand SVG
- 🤫 **Everything is silent**: winget `--silent`, Chocolatey `-y`, nothing to choose
- ✅ **Multi-select**: apps install **in the order you ticked them**
- 🔎 **Search**, plus **Alapcsomag** (Default Pack), **Mind** (all) and **Egyik sem** (none)
- 🟢 **Already-installed apps are marked** when the tool starts
- 🍫 **Automatic Chocolatey fallback**: if winget fails for an app, it retries with Chocolatey (installed on demand)
- 👤 **User-scope apps** (Spotify, Discord) are installed as the signed-in user, because their installers refuse admin rights
- 🏭 **OEM tools**: the tool detects the manufacturer; only the matching HP / Lenovo / Dell tool is offered
- 🔄 **Összes frissítése**: `winget upgrade --all` + `choco upgrade all`
- 🗑️ **Eltávolítás**: silently uninstalls the selected apps, after a confirmation prompt. It runs each app's own uninstaller with the right silent switches (MSI, Inno, NSIS, Chromium, Squirrel, Office), and falls back to winget
- ⚙️ **Rendszerbeállítások** (system settings), with an automatic **restore point** first
- 🩺 **winget self-repair**: registers, installs or updates winget on fresh PCs
- 📋 **Napló tab + log file** in `%TEMP%\hpctech-installer_*.log`
- ⌨️ **Console fallback**: if WPF isn't available (for example, on Server Core), a text menu opens instead

---

## ⚙️ System settings (Rendszerbeállítások)

| Setting | Recommended |
|---------|:-----------:|
| Never sleep on AC power | ✅ |
| Show file extensions | ✅ |
| Disable ads, suggested apps and tips | ✅ |
| Disable Bing web search in Start | ✅ |
| Remove bloatware (Candy Crush, TikTok, Clipchamp, Solitaire, News, Skype…) | ✅ |
| Start Windows Update | ✅ |
| High performance power plan | |
| Show hidden files | |
| Classic right-click menu (Windows 11) | |
| Left-aligned taskbar (Windows 11) | |
| Disable Fast Startup | |
| Enable Remote Desktop | |

**Ajánlottak** selects the recommended set. A system restore point is created before any change, and Explorer restarts automatically when needed.

---

## 📦 App list (`apps.json`)

The list of apps lives in **[`apps.json`](apps.json)**. To add an app, edit that file; you don't need to touch the script.
The script uses the `apps.json` next to it if one exists; otherwise it downloads the latest one from GitHub.

```json
{ "name": "Google Chrome", "id": "Google.Chrome", "choco": "googlechrome" }
```

| Field | Meaning |
|-------|---------|
| `name` | display name |
| `id` | winget package id |
| `choco` | Chocolatey id, used as a fallback if winget fails (optional) |
| `source` | `"choco"` to use Chocolatey only (optional) |
| `noAdmin` | `true` if the installer refuses to run as admin; it is then started as the signed-in user (optional) |
| `oem` | `"HP"`, `"Lenovo"` or `"Dell"`: only offered on that manufacturer's PCs (optional) |

`defaultPack` lists the ids of the **Alapcsomag** (Default Pack), in install order.

> Category names use `é`-style escapes so the file stays plain ASCII.

Find package ids with:

```powershell
winget search "app name"
choco search "app name"
```

### Included apps

| Category | Apps |
|----------|------|
| Browsers | Google Chrome, Mozilla Firefox, Brave |
| Compression | 7-Zip, WinRAR |
| Media | VLC, Spotify |
| Development | Visual Studio Code, Python 3, Notepad++ |
| Gaming & torrent | Steam, qBittorrent |
| Communication & remote support | Discord, Microsoft Teams, TeamViewer, AnyDesk |
| Office & documents | Microsoft 365, Adobe Acrobat Reader |
| Manufacturer tools | HP Support Assistant, Lenovo System Update, Dell Command Update |
| System & diagnostics | AIDA64 Extreme, HWiNFO, CrystalDiskMark, Driver Booster |

---

## ⌨️ Console mode

The console menu opens automatically if the GUI can't start. To force it:

```powershell
$env:HPCTECH_CONSOLE = 1; irm https://installer.hpctech.hu | iex
```

| Input | Meaning |
|-------|---------|
| `1 4 8` / `1,4,8` / `3-7` | install these items, in this order |
| `A` / `P` | install all / install the Default Pack |
| `G` | update all installed apps |
| `S` | system settings |
| `U 3 5` | uninstall items 3 and 5 |
| `X` | uninstall all (asks for `YES`) |
| `Q` | quit |

---

## ✅ Requirements

- Windows 10 / 11
- Administrator rights (the script self-elevates)
- Internet connection
- winget is installed or repaired automatically if it's missing

---

## 🛠️ For developers

Keep `Install-Apps.ps1` **pure ASCII**: Windows PowerShell 5.1 misreads UTF-8 files without a BOM. In PowerShell code, write Hungarian text as `T 'Telepítés'`; in XAML, use `&#237;`-style entities.

## 📄 License

MIT: free to use, modify and share for personal or internal IT purposes.
