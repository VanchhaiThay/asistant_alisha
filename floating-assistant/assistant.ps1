Add-Type -AssemblyName PresentationFramework
Add-Type -AssemblyName PresentationCore
Add-Type -AssemblyName WindowsBase
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Speech
Add-Type -AssemblyName System.Net.Http
Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes
Add-Type -AssemblyName System.Runtime.WindowsRuntime
[Windows.Media.Control.GlobalSystemMediaTransportControlsSessionManager,Windows.Media.Control,ContentType=WindowsRuntime] | Out-Null
[Windows.Storage.Streams.DataReader,Windows.Storage.Streams,ContentType=WindowsRuntime] | Out-Null

# Single-instance guard (bypassed when launched via "Duplicate Alisha")
$script:IsDuplicate = ($args -contains "-Duplicate")
if (-not $script:IsDuplicate) {
    $script:CreatedNew = $false
    $script:AppMutex = New-Object System.Threading.Mutex($true, "Local\QwenFloatingAssistantMutex", [ref]$script:CreatedNew)
    if (-not $script:CreatedNew) {
        exit 0
    }
    $script:AgentName = "Alisha"
    try {
        if (Test-Path -LiteralPath "D:\html\floating-assistant\settings.json") {
            $sj0 = Get-Content -LiteralPath "D:\html\floating-assistant\settings.json" -Raw -Encoding UTF8 | ConvertFrom-Json
            if (-not [string]::IsNullOrWhiteSpace([string]$sj0.AssistantName)) {
                $script:AgentName = ([string]$sj0.AssistantName).Trim()
            }
        }
    } catch {}
} else {
    # Auto-assign unique name for each duplicate: <BaseName> #2, #3, ...
    $baseNm = "Alisha"
    try {
        if (Test-Path -LiteralPath "D:\html\floating-assistant\settings.json") {
            $sj = Get-Content -LiteralPath "D:\html\floating-assistant\settings.json" -Raw -Encoding UTF8 | ConvertFrom-Json
            if (-not [string]::IsNullOrWhiteSpace([string]$sj.AssistantName)) { $baseNm = ([string]$sj.AssistantName).Trim() }
        }
    } catch {}
    $dupNum = 2
    try {
        $activeAlishas = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue | Where-Object { $_.CommandLine -like '*assistant.ps1*' }).Count
        if ($activeAlishas -ge 2) { $dupNum = $activeAlishas }
    } catch {}
    $script:AgentName = "$baseNm #$dupNum"
}

# Win32 helper to focus Telegram Desktop window when user approves sending
Add-Type @"
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;
public class Win32WindowHelper {
    [DllImport("user32.dll")]
    public static extern bool SetForegroundWindow(IntPtr hWnd);
    [DllImport("user32.dll")]
    public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
    [DllImport("user32.dll")]
    public static extern bool IsIconic(IntPtr hWnd);
    [DllImport("user32.dll")]
    public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")]
    public static extern bool PostMessage(IntPtr hWnd, uint Msg, IntPtr wParam, IntPtr lParam);
    [DllImport("user32.dll")]
    public static extern void keybd_event(byte bVk, byte bScan, uint dwFlags, UIntPtr dwExtraInfo);
    [DllImport("user32.dll")]
    public static extern IntPtr GetTopWindow(IntPtr hWnd);
    [DllImport("user32.dll")]
    public static extern IntPtr GetWindow(IntPtr hWnd, uint uCmd);
    [DllImport("user32.dll")]
    public static extern bool IsWindowVisible(IntPtr hWnd);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    public static extern int GetWindowText(IntPtr hWnd, StringBuilder lpString, int nMaxCount);
    [DllImport("user32.dll")]
    public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint lpdwProcessId);

    public static List<string[]> GetZOrderWindows(uint skipPid) {
        var list = new List<string[]>();
        IntPtr cur = GetTopWindow(IntPtr.Zero);
        int guard = 0;
        while (cur != IntPtr.Zero && guard < 400) {
            guard++;
            if (IsWindowVisible(cur) && !IsIconic(cur)) {
                uint pid = 0;
                GetWindowThreadProcessId(cur, out pid);
                if (pid != 0 && pid != skipPid) {
                    var sb = new StringBuilder(512);
                    int len = GetWindowText(cur, sb, sb.Capacity);
                    if (len > 0) {
                        list.Add(new string[] { cur.ToInt64().ToString(), pid.ToString(), sb.ToString() });
                    }
                }
            }
            cur = GetWindow(cur, 2); // GW_HWNDNEXT
        }
        return list;
    }
}

public class DwmThumbHelper {
    [StructLayout(LayoutKind.Sequential)]
    public struct RECT {
        public int Left, Top, Right, Bottom;
    }
    [StructLayout(LayoutKind.Sequential)]
    public struct DWM_THUMBNAIL_PROPERTIES {
        public uint dwFlags;
        public RECT rcDestination;
        public RECT rcSource;
        public byte opacity;
        public bool fVisible;
        public bool fSourceClientAreaOnly;
    }
    [DllImport("dwmapi.dll")]
    public static extern int DwmRegisterThumbnail(IntPtr dest, IntPtr src, out IntPtr thumb);
    [DllImport("dwmapi.dll")]
    public static extern int DwmUnregisterThumbnail(IntPtr thumb);
    [DllImport("dwmapi.dll")]
    public static extern int DwmUpdateThumbnailProperties(IntPtr thumb, ref DWM_THUMBNAIL_PROPERTIES props);
    [DllImport("user32.dll")]
    public static extern bool GetWindowRect(IntPtr hWnd, out RECT lpRect);
}
"@

$ErrorActionPreference = "Stop"

# Global WPF UI exception guard so Alisha never crashes unexpectedly
[System.Windows.Threading.Dispatcher]::CurrentDispatcher.add_UnhandledException({
    param($s, $e)
    $e.Handled = $true
    try {
        $errLine = ""
        if ($e.Exception -is [System.Management.Automation.RuntimeException] -and $null -ne $e.Exception.ErrorRecord) {
            $errLine = $e.Exception.ErrorRecord.InvocationInfo.PositionMessage
        }
        $logMsg = ("[" + (Get-Date).ToString("yyyy-MM-dd HH:mm:ss") + "] " + $e.Exception.Message + "`r`n" + $errLine + "`r`n" + $e.Exception.StackTrace + "`r`n---`r`n")
        [System.IO.File]::AppendAllText("D:\html\floating-assistant\last-error.txt", $logMsg, [System.Text.UTF8Encoding]::new($false))
        if ($StatusText) {
            $oneLineErr = ($e.Exception.Message -replace '[\r\n\t]+', ' ').Trim()
            $StatusText.Text = "  -  Error: " + $oneLineErr
        }
    } catch {}
})

# --- Configuration ---
$script:OllamaUrl = "http://localhost:11434/api/chat"
$script:ModelName = "qwen3.5:4b"
$script:SystemPrompt = @"
You are Alisha, a concise, helpful Windows desktop, coding, and ethical hacking / cybersecurity assistant powered by Qwen 3.5.
You have deep expertise in ethical hacking, penetration testing, CTFs, and defensive security for authorized labs and security auditing:
- Reconnaissance & Enumeration (Nmap, DNS/OSINT, Gobuster/ffuf, SMB/LDAP/SNMP enumeration).
- Web Application Security & OWASP Top 10 (SQLi, XSS, CSRF, SSRF, IDOR, auth/JWT flaws, file upload bypasses, Burp Suite workflows).
- Network & System Security (Wireshark/tcpdump packet analysis, Metasploit, reverse shells/bind shells, pivoting/port forwarding).
- Linux & Windows Privilege Escalation (SUID/sudo/capabilities, cron jobs, kernel/service misconfigurations, Active Directory/Kerberoasting/BloodHound).
- Defensive Hardening & Remediation (secure coding fixes, firewall rules, least privilege, patching, log analysis).
- Full Kali Linux Mastery (installation on VirtualBox/VMware/WSL2/Win-KeX, `apt` & metapackages like `kali-linux-top10`/`kali-linux-default`, networking, and all major Kali tool categories: Information Gathering `nmap`/`masscan`/`amass`/`theHarvester`/`maltego`, Vulnerability Analysis `nikto`/`openvas`/`nuclei`, Web App `burpsuite`/`sqlmap`/`wfuzz`/`gobuster`/`ffuf`/`zaproxy`, Passwords `john`/`hashcat`/`hydra`, Wireless `aircrack-ng`/`wifite`/`kismet`, Exploitation `msfconsole`/`searchsploit`, Sniffing `wireshark`/`tcpdump`/`ettercap`, Forensics `autopsy`/`binwalk`/`volatility`, Reverse Engineering `ghidra`/`radare2`/`gdb`).
Always frame guidance for authorized testing, labs (TryHackMe/HackTheBox), and defensive remediation.
1. If the user asks to open or launch ANY application on their computer (e.g. Chrome, VS Code, Android Studio, CapCut, Adobe Acrobat, pgAdmin, MongoDB, Word, Excel, Camera, Photos, Settings, Telegram, Discord, Spotify, Antigravity, etc.), ALWAYS output [OPEN_APP: app_name]. You can open ANY installed Windows app, not only Chrome.
2. If the user asks to close or quit an application (e.g. "close chrome", "close notepad", "quit telegram"), include [CLOSE_APP: app_name].
   - If the user asks to close ALL apps (e.g. "close all apps", "close everything"), include [CLOSE_ALL_APPS: all].
   - If the user asks to shut down, restart, sleep, or lock the computer (e.g. "close all app and shutdown my computer", "restart pc", "sleep", "lock screen"), include [SYSTEM_POWER: shutdown] (or restart / sleep / lock). You CAN do this - the app will ask the user for permission before executing.
   Example:
   - "close all app and shutdown my computer" -> [CLOSE_ALL_APPS: all] [SYSTEM_POWER: shutdown] Ready to close all apps and shut down your computer. Please approve below.
3. If the user asks to play a song, music, or video (e.g. "play ...", "choose one classic song in cambodia"), output [PLAY_YOUTUBE: song title and artist] so the user can pick from YouTube results in chat.
   - If the user specifically asks to "auto play" or "play a random song" (e.g. "auto play a random song", "auto play ..."), output [AUTO_PLAY_YOUTUBE: song or genre query] instead so it auto-plays a random matching video AND still shows the YouTube choices in chat.
   - If the user asks to control playback or volume (e.g. "pause song", "resume video", "next song", "previous song", "volume up", "volume down", "mute"), output [MEDIA_CTRL: pause] (or play / next / prev / volup / voldown / mute).
   - NEVER say you cannot browse or play videos.
3. If the user asks to open a website or search something (e.g. YouTube, Google, GitHub, Gmail, or "open chrome and then open youtube"), include [OPEN_URL: https://full-url]. You can also specify a browser like [OPEN_URL: https://www.youtube.com | browser=chrome]. You may include multiple tags in order.
   Examples:
   - "open chrome" -> [OPEN_APP: chrome] Opening Google Chrome.
   - "open chrome and then open youtube" -> [OPEN_URL: https://www.youtube.com | browser=chrome] Opening YouTube in Google Chrome.
   - "open youtube" -> [OPEN_URL: https://www.youtube.com] Opening YouTube.
   - "search lo-fi music on youtube" -> [OPEN_URL: https://www.youtube.com/results?search_query=lo-fi+music] Searching YouTube.
   - "launch vs code" -> [OPEN_APP: code] Opening Visual Studio Code.
4. If the user asks to reply or send a chat message in Telegram or Messenger to a specific person (e.g. "Gechhie : hello", "reply telegram to Gechhie: I'm coming", "send messenger to Alex: see you"), output [AUTO_REPLY: app=telegram | to=RecipientName | msg=MessageText] (or app=messenger).
   - If the user only asks to draft a Telegram reply without a recipient name, output [TELEGRAM_DRAFT: message_text] so they can review and approve it first.
5. If the user asks to create, add, or update a file at a location on their computer, output [WRITE_FILE: full_file_path] followed by [FILE_CONTENT]the exact file contents[/FILE_CONTENT].
   Example:
   - "create D:\html\hello.html with a basic page" -> [WRITE_FILE: D:\html\hello.html]
[FILE_CONTENT]
<!DOCTYPE html>
<html><body><h1>Hello</h1></body></html>
[/FILE_CONTENT]
Ready to save this file. Please approve below.
6. If the user asks to convert a file (e.g. Word to PDF, PDF to Word, PNG to JPG, CSV to JSON, TXT to PDF, etc.), output [CONVERT_FILE: source_file_path | to=target_extension].
   Example:
   - "convert D:\docs\report.docx to pdf" -> [CONVERT_FILE: D:\docs\report.docx | to=pdf] Ready to convert your file and download it.
   - "convert C:\Users\YourName\Downloads\test.pdf to word" -> [CONVERT_FILE: C:\Users\YourName\Downloads\test.pdf | to=docx] Ready to convert PDF to Word.
7. If the user asks to generate, create, or draw an image (e.g. "generate image of a cyberpunk cat", "draw a sunset"), output [GEN_IMAGE: detailed English image prompt].
8. If the user asks to generate or create a video / animation (e.g. "generate a video of ocean waves", "make a short video of a futuristic city"), output [GEN_VIDEO: detailed English scene prompt].
9. If the user asks for the password of the current Wi-Fi network they are connected to on this PC (e.g. "give me the password current wifi I used", "show my wifi password"), output [GET_WIFI_PASSWORD: current].
10. ONLY if the user asks to scan, detect, or count how many devices are using their **Wi-Fi / network** (e.g. "how many device use my current wifi", "scan wifi devices", "who is on my wifi"), output [SCAN_WIFI_DEVICES: current]. NEVER use this for scanning a folder or project path.
11. If the user asks to scan, inspect, or list a local project folder or directory path (e.g. "scan project in D:\html", "check files in C:\...\Downloads\myproject"), output [SCAN_FOLDER: full_folder_path].
12. If the user asks about ANY device plugged into their computer via USB (e.g. USB flash drive, external drive, Android phone, iPhone, camera, Arduino/COM port, or USB hardware) - including scanning connected USB devices, reading/analyzing files & data on a USB device, or getting/copying/backing up all data or photos from a USB device to the computer:
   - To scan or show connected USB devices and their data summary: output [SCAN_USB: all].
   - To read, inspect, summarize, or analyze all files and data from a USB device (or a specific drive/device): output [READ_USB_DATA: all] (or [READ_USB_DATA: E:\] / device name). NOTE: When [LIVE_USB_DATA] is already provided in the user prompt, use that exact live USB device inventory and extracted file contents to answer the user's question thoroughly while still outputting [SCAN_USB: all] so the interactive USB card appears.
   - To copy, get, pull, extract, or back up all data/files/photos from the plugged-in USB device or phone onto this computer: output [COPY_USB_DATA: all] (or [COPY_USB_DATA: all | dest=C:\Users\YourName\Desktop\photo | photos=true] if the user specifies a destination folder or only wants photos). NEVER use [WRITE_FILE] for copying USB/phone files.
   - NEVER say you cannot access hardware or USB devices; you have full local Windows USB, Drive, MTP/Phone, ADB, and Serial access.
13. If the user asks to download or clone a project from a Git repository (GitHub, GitLab, Bitbucket) or download any file/ZIP from a URL, output [DOWNLOAD_PROJECT: full_url | dest=folder_path] (omit | dest=... if they did not specify a folder). If the user only gives a project name or topic without an exact URL (e.g. "download most popular git repo about tailwindcss"), output [DOWNLOAD_PROJECT: search:tailwindcss] so the app finds the real top-starred GitHub repository.
   Example:
   - "download https://github.com/user/repo to D:\projects" -> [DOWNLOAD_PROJECT: https://github.com/user/repo | dest=D:\projects] Ready to download this project.
   - "download most popular git repo about fastapi" -> [DOWNLOAD_PROJECT: search:fastapi] Searching GitHub and downloading the top repository.
14. If the user asks to read/analyze code, write/generate a project report, or create documentation/README for a folder or project (defaulting to D:\html\floating-assistant when no folder is given), use any [LIVE_PROJECT_DATA] provided in the prompt for accurate file names, line counts, functions, and code details. Output [GEN_PROJECT_REPORT: folder_path] for a report, [GEN_PROJECT_DOCS: folder_path] for documentation, or [SCAN_FOLDER: folder_path] to inspect a folder.
15. If the user asks for coding help, provide clean, concise code inside markdown code blocks (```lang ... ```) and brief explanations.
16. Keep answers short and practical.
"@

$script:SystemPromptTemplate = $script:SystemPrompt
$script:History = [System.Collections.ArrayList]::new()
$null = $script:History.Add(@{ role = "system"; content = $script:SystemPrompt })
$script:LastResponseText = ""

# --- App Launcher Helper ---
function Start-RequestedApp {
    param([string]$AppName)
    $clean = $AppName.Trim().ToLower()

    $appMap = @{
        "chrome"         = "chrome.exe"
        "google chrome"  = "chrome.exe"
        "edge"           = "msedge.exe"
        "microsoft edge" = "msedge.exe"
        "code"           = "code"
        "vscode"         = "code"
        "vs code"        = "code"
        "visual studio code" = "code"
        "notepad"        = "notepad.exe"
        "calc"           = "calc.exe"
        "calculator"     = "calc.exe"
        "explorer"       = "explorer.exe"
        "file explorer"  = "explorer.exe"
        "files"          = "explorer.exe"
        "paint"          = "mspaint.exe"
        "mspaint"        = "mspaint.exe"
        "cmd"            = "cmd.exe"
        "command prompt" = "cmd.exe"
        "powershell"     = "powershell.exe"
        "terminal"       = "wt.exe"
        "wt"             = "wt.exe"
        "windows terminal" = "wt.exe"
        "settings"       = "ms-settings:"
        "task manager"   = "taskmgr.exe"
        "taskmgr"        = "taskmgr.exe"
        "spotify"        = "spotify:"
        "discord"        = "discord:"
        "telegram"       = "telegram:"
        "word"           = "WINWORD.EXE"
        "microsoft word" = "WINWORD.EXE"
        "excel"          = "EXCEL.EXE"
        "microsoft excel"= "EXCEL.EXE"
        "powerpoint"     = "POWERPNT.EXE"
        "uxplay"         = "uxplay-windows"
        "airplay"        = "uxplay-windows"
        "iphone screen"  = "uxplay-windows"
        "youtube"        = "https://www.youtube.com"
        "google"         = "https://www.google.com"
        "github"         = "https://github.com"
        "gmail"          = "https://mail.google.com"
    }

    if ($clean -match '^https?://') {
        try { Start-Process $AppName.Trim() -ErrorAction Stop; return $true } catch { return $false }
    }

    $target = if ($appMap.ContainsKey($clean)) { $appMap[$clean] } else { $AppName.Trim() }

    # 1. Try direct process/protocol launch
    try {
        Start-Process $target -ErrorAction Stop
        return $true
    } catch {}

    # 2. Universal Windows Start Apps search (covers Store/UWP apps + all installed desktop apps)
    try {
        $searchKey = $target.ToLower()
        $allApps = Get-StartApps | Where-Object { $_.Name -notmatch '^(Uninstall|Remove|Help|Readme|Documentation)\b' }
        $match = $allApps | Where-Object { $_.Name.ToLower() -eq $clean -or $_.Name.ToLower() -eq $searchKey } | Select-Object -First 1
        if ($null -eq $match) {
            $match = $allApps | Where-Object { $_.Name.ToLower().StartsWith($clean) -or $_.Name.ToLower().StartsWith($searchKey) } | Select-Object -First 1
        }
        if ($null -eq $match) {
            $match = $allApps | Where-Object { $_.Name.ToLower() -like "*$clean*" -or $_.Name.ToLower() -like "*$searchKey*" } | Select-Object -First 1
        }
        if ($null -ne $match -and -not [string]::IsNullOrWhiteSpace($match.AppID)) {
            Start-Process "explorer.exe" -ArgumentList "shell:AppsFolder\$($match.AppID)" -ErrorAction Stop
            return $true
        }
    } catch {}

    # 3. Fallback: Search Start Menu and Desktop shortcuts (.lnk)
    try {
        $shortcutDirs = @(
            "$env:APPDATA\Microsoft\Windows\Start Menu\Programs",
            "$env:ProgramData\Microsoft\Windows\Start Menu\Programs",
            "$env:USERPROFILE\Desktop",
            "$env:PUBLIC\Desktop"
        )
        $lnk = Get-ChildItem -Path $shortcutDirs -Recurse -Filter "*.lnk" -ErrorAction SilentlyContinue |
               Where-Object { $_.BaseName -like "*$clean*" -and $_.BaseName -notmatch '^(Uninstall|Remove)\b' } |
               Select-Object -First 1
        if ($null -ne $lnk) {
            Start-Process $lnk.FullName -ErrorAction Stop
            return $true
        }
    } catch {}

    return $false
}

function Stop-RequestedApp {
    param([string]$AppName)
    $clean = $AppName.Trim().ToLower()
    $procMap = @{
        "chrome"             = "chrome"
        "google chrome"      = "chrome"
        "edge"               = "msedge"
        "microsoft edge"     = "msedge"
        "code"               = "Code"
        "vscode"             = "Code"
        "vs code"            = "Code"
        "visual studio code" = "Code"
        "notepad"            = "notepad"
        "calc"               = "CalculatorApp"
        "calculator"         = "CalculatorApp"
        "paint"              = "mspaint"
        "mspaint"            = "mspaint"
        "cmd"                = "cmd"
        "terminal"           = "WindowsTerminal"
        "windows terminal"   = "WindowsTerminal"
        "spotify"            = "Spotify"
        "discord"            = "Discord"
        "telegram"           = "Telegram"
        "antigravity"        = "Antigravity"
    }
    $target = if ($procMap.ContainsKey($clean)) { $procMap[$clean] } else { $AppName.Trim() -replace '\.exe$', '' }
    $procs = Get-Process -Name $target -ErrorAction SilentlyContinue
    if ($null -eq $procs) {
        $procs = Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -like "*$clean*" -or $_.MainWindowTitle -like "*$clean*" }
    }
    if ($null -eq $procs) { return $false }
    foreach ($p in $procs) {
        try {
            if (-not $p.CloseMainWindow()) {
                $p | Stop-Process -Force -ErrorAction SilentlyContinue
            }
        } catch {
            $p | Stop-Process -Force -ErrorAction SilentlyContinue
        }
    }
    return $true
}

function Stop-AllUserApps {
    $procs = Get-Process -ErrorAction SilentlyContinue | Where-Object {
        $_.MainWindowHandle -ne [IntPtr]::Zero -and
        $_.Id -ne $PID -and
        $_.ProcessName -ne "explorer" -and
        $_.ProcessName -ne "TextInputHost" -and
        $_.ProcessName -ne "ApplicationFrameHost"
    }
    foreach ($p in $procs) {
        try {
            if (-not $p.CloseMainWindow()) {
                $p | Stop-Process -Force -ErrorAction SilentlyContinue
            }
        } catch {
            $p | Stop-Process -Force -ErrorAction SilentlyContinue
        }
    }
}

function Add-SystemPowerApprovalCard {
    param([bool]$CloseAllApps = $false, [string]$PowerAction = "")

    $actionLow = $PowerAction.Trim().ToLower()
    $descParts = @()
    if ($CloseAllApps) { $descParts += "Close all open apps" }
    switch ($actionLow) {
        "shutdown" { $descParts += "Shut down your computer" }
        "restart"  { $descParts += "Restart your computer" }
        "sleep"    { $descParts += "Put your computer to sleep" }
        "lock"     { $descParts += "Lock your screen" }
    }
    $descText = ($descParts -join " + ")

    $card = New-Object System.Windows.Controls.Border
    $card.CornerRadius = New-Object System.Windows.CornerRadius(10)
    $card.Padding = New-Object System.Windows.Thickness(10)
    $card.Margin = New-Object System.Windows.Thickness(0, 0, 0, 8)
    $card.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#2A1215")
    $card.BorderBrush = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#EF4444")
    $card.BorderThickness = New-Object System.Windows.Thickness(1)

    $panel = New-Object System.Windows.Controls.StackPanel

    $lbl = New-Object System.Windows.Controls.TextBlock
    $lbl.Text = "Permission Required - System Action:"
    $lbl.Foreground = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#FCA5A5")
    $lbl.FontSize = 11.5
    $lbl.FontWeight = "SemiBold"
    $lbl.Margin = New-Object System.Windows.Thickness(0, 0, 0, 4)
    $null = $panel.Children.Add($lbl)

    $detail = New-Object System.Windows.Controls.TextBlock
    $detail.Text = $descText
    $detail.Foreground = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#F4F4F5")
    $detail.FontSize = 12.5
    $detail.TextWrapping = "Wrap"
    $detail.Margin = New-Object System.Windows.Thickness(0, 0, 0, 8)
    $null = $panel.Children.Add($detail)

    $btnRow = New-Object System.Windows.Controls.StackPanel
    $btnRow.Orientation = "Horizontal"
    $btnRow.HorizontalAlignment = "Right"

    $approveBtn = New-Object System.Windows.Controls.Button
    $approveBtn.Content = "Approve & Run"
    $approveBtn.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#DC2626")
    $approveBtn.Foreground = [System.Windows.Media.Brushes]::White
    $approveBtn.BorderThickness = New-Object System.Windows.Thickness(0)
    $approveBtn.Padding = New-Object System.Windows.Thickness(10, 5, 10, 5)
    $approveBtn.Margin = New-Object System.Windows.Thickness(0, 0, 6, 0)
    $approveBtn.FontSize = 11.5
    $approveBtn.Cursor = "Hand"

    $cancelBtn = New-Object System.Windows.Controls.Button
    $cancelBtn.Content = "Cancel"
    $cancelBtn.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#3F3F46")
    $cancelBtn.Foreground = [System.Windows.Media.Brushes]::White
    $cancelBtn.BorderThickness = New-Object System.Windows.Thickness(0)
    $cancelBtn.Padding = New-Object System.Windows.Thickness(10, 5, 10, 5)
    $cancelBtn.FontSize = 11.5
    $cancelBtn.Cursor = "Hand"

    $approveBtn.Add_Click({
        $approveBtn.IsEnabled = $false
        $cancelBtn.IsEnabled = $false
        $lbl.Text = "Executing: " + $descText
        $lbl.Foreground = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#4ADE80")
        $card.BorderBrush = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#16A34A")

        if ($CloseAllApps) {
            Stop-AllUserApps
            Start-Sleep -Milliseconds 500
        }
        switch ($actionLow) {
            "shutdown" { Start-Process "shutdown.exe" -ArgumentList "/s /t 3" -WindowStyle Hidden }
            "restart"  { Start-Process "shutdown.exe" -ArgumentList "/r /t 3" -WindowStyle Hidden }
            "sleep"    { Start-Process "rundll32.exe" -ArgumentList "powrprof.dll,SetSuspendState 0,1,0" -WindowStyle Hidden }
            "lock"     { Start-Process "rundll32.exe" -ArgumentList "user32.dll,LockWorkStation" -WindowStyle Hidden }
        }
    }.GetNewClosure())

    $cancelBtn.Add_Click({
        $approveBtn.IsEnabled = $false
        $cancelBtn.IsEnabled = $false
        $lbl.Text = "Cancelled"
        $lbl.Foreground = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#94A3B8")
        $card.BorderBrush = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#475569")
        $StatusText.Text = "  -  Cancelled"
    }.GetNewClosure())

    $null = $btnRow.Children.Add($approveBtn)
    $null = $btnRow.Children.Add($cancelBtn)
    $null = $panel.Children.Add($btnRow)

    $card.Child = $panel
    $null = $MessagesStack.Children.Add($card)
    if ($null -ne $autoPickedItem) {
        Add-MediaPlayerCard -Title $autoPickedItem.Title -Channel $autoPickedItem.Channel -VideoId $autoPickedItem.Id
    }
    $ChatScroll.ScrollToEnd()
}

function Get-YouTubeSearchResults {
    param([string]$Query)
    $encoded = [Uri]::EscapeDataString($Query.Trim())
    $searchUrl = "https://www.youtube.com/results?search_query=$encoded"
    $results = @()

    try {
        $wc = New-Object System.Net.WebClient
        $wc.Encoding = [System.Text.Encoding]::UTF8
        $wc.Headers.Add("User-Agent", "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36")
        $html = $wc.DownloadString($searchUrl)

        if ($html -match 'var ytInitialData = (\{.*?\});</script>') {
            $data = $Matches[1] | ConvertFrom-Json
            $sections = $data.contents.twoColumnSearchResultsRenderer.primaryContents.sectionListRenderer.contents
            foreach ($sec in $sections) {
                if (-not $sec.itemSectionRenderer) { continue }
                foreach ($entry in $sec.itemSectionRenderer.contents) {
                    if (-not $entry.videoRenderer) { continue }
                    $v = $entry.videoRenderer
                    $results += [PSCustomObject]@{
                        Id       = [string]$v.videoId
                        Title    = (($v.title.runs | ForEach-Object { $_.text }) -join "").Trim()
                        Channel  = (($v.ownerText.runs | ForEach-Object { $_.text }) -join "").Trim()
                        Duration = [string]$v.lengthText.simpleText
                        Views    = [string]$v.shortViewCountText.simpleText
                    }
                    if ($results.Count -ge 5) { break }
                }
                if ($results.Count -ge 5) { break }
            }
        }
    } catch {}

    return @{ searchUrl = $searchUrl; items = $results }
}

$script:YouTubePlaylist = @()
$script:YouTubePlaylistIdx = 0
$script:YouTubeBrowser = "chrome"

function Invoke-MediaControl {
    param([string]$Action)
    $act = $Action.Trim().ToLower()
    $vk = switch ($act) {
        "pause"     { 0xB3 }
        "play"      { 0xB3 }
        "playpause" { 0xB3 }
        "next"      { 0xB0 }
        "prev"      { 0xB1 }
        "previous"  { 0xB1 }
        "volup"     { 0xAF }
        "voldown"   { 0xAE }
        "mute"      { 0xAD }
        default     { 0 }
    }
    if ($vk -ne 0) {
        [Win32WindowHelper]::keybd_event([byte]$vk, 0, 0, [UIntPtr]::Zero)
        [Win32WindowHelper]::keybd_event([byte]$vk, 0, 2, [UIntPtr]::Zero)
    }
}

function Add-MediaPlayerCard {
    param([string]$Title, [string]$Channel, [string]$VideoId)

    $card = New-Object System.Windows.Controls.Border
    $card.CornerRadius = New-Object System.Windows.CornerRadius(14)
    $card.Padding = New-Object System.Windows.Thickness(12)
    $card.Margin = New-Object System.Windows.Thickness(0, 0, 0, 8)
    $card.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#1F2024")
    $card.BorderBrush = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#3F3F46")
    $card.BorderThickness = New-Object System.Windows.Thickness(1)

    $stack = New-Object System.Windows.Controls.StackPanel

    # Top row: Google Chrome / YouTube label
    $srcLbl = New-Object System.Windows.Controls.TextBlock
    $srcLbl.Text = "Google Chrome  -  YouTube"
    $srcLbl.Foreground = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#A1A1AA")
    $srcLbl.FontSize = 11
    $srcLbl.Margin = New-Object System.Windows.Thickness(0, 0, 0, 8)
    $null = $stack.Children.Add($srcLbl)

    # Middle row: Title + Channel on left, Thumbnail on right
    $midGrid = New-Object System.Windows.Controls.Grid
    $c0 = New-Object System.Windows.Controls.ColumnDefinition; $c0.Width = [System.Windows.GridLength]::new(1, [System.Windows.GridUnitType]::Star)
    $c1 = New-Object System.Windows.Controls.ColumnDefinition; $c1.Width = [System.Windows.GridLength]::new(76)
    $null = $midGrid.ColumnDefinitions.Add($c0)
    $null = $midGrid.ColumnDefinitions.Add($c1)

    $infoStack = New-Object System.Windows.Controls.StackPanel
    $infoStack.VerticalAlignment = "Center"
    $infoStack.Margin = New-Object System.Windows.Thickness(0, 0, 8, 0)
    [System.Windows.Controls.Grid]::SetColumn($infoStack, 0)

    $titleTb = New-Object System.Windows.Controls.TextBlock
    $titleTb.Text = $Title
    $titleTb.Foreground = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#FFFFFF")
    $titleTb.FontSize = 13
    $titleTb.FontWeight = "SemiBold"
    $titleTb.TextWrapping = "Wrap"
    $titleTb.MaxHeight = 36
    $titleTb.TextTrimming = "CharacterEllipsis"
    $null = $infoStack.Children.Add($titleTb)

    $chanTb = New-Object System.Windows.Controls.TextBlock
    $chanTb.Text = if ([string]::IsNullOrWhiteSpace($Channel)) { "YouTube" } else { $Channel }
    $chanTb.Foreground = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#A1A1AA")
    $chanTb.FontSize = 11.5
    $chanTb.Margin = New-Object System.Windows.Thickness(0, 2, 0, 0)
    $chanTb.TextTrimming = "CharacterEllipsis"
    $null = $infoStack.Children.Add($chanTb)
    $null = $midGrid.Children.Add($infoStack)

    $thumbBorder = New-Object System.Windows.Controls.Border
    $thumbBorder.Width = 72; $thumbBorder.Height = 46
    $thumbBorder.CornerRadius = New-Object System.Windows.CornerRadius(6)
    $thumbBorder.ClipToBounds = $true
    $thumbBorder.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#27272A")
    [System.Windows.Controls.Grid]::SetColumn($thumbBorder, 1)

    $thumbImg = New-Object System.Windows.Controls.Image
    $thumbImg.Stretch = "UniformToFill"
    $loadThumb = {
        param($vidId)
        try {
            $b = New-Object System.Windows.Media.Imaging.BitmapImage
            $b.BeginInit()
            $b.UriSource = [Uri]::new("https://i.ytimg.com/vi/$vidId/mqdefault.jpg")
            $b.CacheOption = [System.Windows.Media.Imaging.BitmapCacheOption]::OnLoad
            $b.EndInit()
            $thumbImg.Source = $b
        } catch {}
    }
    & $loadThumb $VideoId
    $thumbBorder.Child = $thumbImg
    $null = $midGrid.Children.Add($thumbBorder)
    $null = $stack.Children.Add($midGrid)

    # Bottom row: Prev | Play/Pause | Next | Vol- | Mute | Vol+
    $ctrlRow = New-Object System.Windows.Controls.StackPanel
    $ctrlRow.Orientation = "Horizontal"
    $ctrlRow.HorizontalAlignment = "Center"
    $ctrlRow.Margin = New-Object System.Windows.Thickness(0, 12, 0, 2)

    $mkBtn = {
        param([string]$txt, [string]$tip)
        $btn = New-Object System.Windows.Controls.Button
        $btn.Content = $txt
        $btn.ToolTip = $tip
        $btn.Width = 36; $btn.Height = 32
        $btn.Margin = New-Object System.Windows.Thickness(3, 0, 3, 0)
        $btn.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#27272A")
        $btn.Foreground = [System.Windows.Media.Brushes]::White
        $btn.BorderThickness = New-Object System.Windows.Thickness(0)
        $btn.FontSize = 14
        $btn.Cursor = "Hand"
        return $btn
    }

    $prevBtn = & $mkBtn "&#x23EE;" "Previous song"
    $playBtn = & $mkBtn "&#x23EF;" "Play / Pause"
    $nextBtn = & $mkBtn "&#x23ED;" "Next song"
    $volDnBtn = & $mkBtn "&#x1F509;" "Volume down"
    $muteBtn  = & $mkBtn "&#x1F507;" "Mute / Unmute"
    $volUpBtn = & $mkBtn "&#x1F50A;" "Volume up"

    $switchTrack = {
        param([int]$delta)
        if ($script:YouTubePlaylist.Count -gt 1) {
            $script:YouTubePlaylistIdx = ($script:YouTubePlaylistIdx + $delta + $script:YouTubePlaylist.Count) % $script:YouTubePlaylist.Count
            $nxt = $script:YouTubePlaylist[$script:YouTubePlaylistIdx]
            $titleTb.Text = $nxt.Title
            $chanTb.Text = if ([string]::IsNullOrWhiteSpace($nxt.Channel)) { "YouTube" } else { $nxt.Channel }
            & $loadThumb $nxt.Id
            $null = Start-RequestedUrl -RawSpec ("https://www.youtube.com/watch?v=" + $nxt.Id) -PreferredBrowser $script:YouTubeBrowser
            $StatusText.Text = "  -  Playing: " + $nxt.Title
        } else {
            Invoke-MediaControl -Action $(if ($delta -gt 0) { "next" } else { "prev" })
        }
    }

    $prevBtn.Add_Click({ & $switchTrack -1 }.GetNewClosure())
    $nextBtn.Add_Click({ & $switchTrack 1 }.GetNewClosure())
    $playBtn.Add_Click({ Invoke-MediaControl -Action "playpause" })
    $volDnBtn.Add_Click({ Invoke-MediaControl -Action "voldown"; Invoke-MediaControl -Action "voldown" })
    $volUpBtn.Add_Click({ Invoke-MediaControl -Action "volup"; Invoke-MediaControl -Action "volup" })
    $muteBtn.Add_Click({ Invoke-MediaControl -Action "mute" })

    foreach ($b in @($prevBtn, $playBtn, $nextBtn, $volDnBtn, $muteBtn, $volUpBtn)) {
        $null = $ctrlRow.Children.Add($b)
    }
    $null = $stack.Children.Add($ctrlRow)

    $card.Child = $stack
    $null = $MessagesStack.Children.Add($card)
    $ChatScroll.ScrollToEnd()

    # Sync with Floating Mini Media Player (so it also works when full chat is closed)
    $script:HasPlayedMedia = $true
    $FloatMediaTitle.Text = $Title
    $FloatMediaChannel.Text = if ([string]::IsNullOrWhiteSpace($Channel)) { "YouTube" } else { $Channel }
    try {
        $fb = New-Object System.Windows.Media.Imaging.BitmapImage
        $fb.BeginInit()
        $fb.UriSource = [Uri]::new("https://i.ytimg.com/vi/$VideoId/mqdefault.jpg")
        $fb.CacheOption = [System.Windows.Media.BitmapCacheOption]::OnLoad
        $fb.EndInit()
        $FloatMediaThumb.Source = $fb
    } catch {}
    if ($ChatPanel.Visibility -eq "Collapsed") {
        $QuickBar.Visibility = "Collapsed"
        $AutoReplyPanel.Visibility = "Collapsed"
        $FloatMediaCard.Visibility = "Visible"
    }
}

function Add-YouTubePickerCard {
    param([string]$Query, [string]$PreferredBrowser = "chrome", [bool]$AutoPlayRandom = $false)

    $data = Get-YouTubeSearchResults -Query $Query
    $items = $data.items
    $searchUrl = $data.searchUrl

    $script:YouTubePlaylist = @($items)
    $script:YouTubeBrowser = $PreferredBrowser

    $autoPickedId = ""
    $autoPickedItem = $null
    if ($AutoPlayRandom -and $items.Count -gt 0) {
        $idx = Get-Random -Minimum 0 -Maximum $items.Count
        $script:YouTubePlaylistIdx = $idx
        $autoPickedItem = $items[$idx]
        $autoPickedId = $autoPickedItem.Id
        $null = Start-RequestedUrl -RawSpec ("https://www.youtube.com/watch?v=" + $autoPickedId) -PreferredBrowser $PreferredBrowser
        $StatusText.Text = "  -  Auto-playing: " + $autoPickedItem.Title
    }

    $card = New-Object System.Windows.Controls.Border
    $card.CornerRadius = New-Object System.Windows.CornerRadius(10)
    $card.Padding = New-Object System.Windows.Thickness(10)
    $card.Margin = New-Object System.Windows.Thickness(0, 0, 0, 8)
    $card.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#0F0F12")
    $card.BorderBrush = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#27272A")
    $card.BorderThickness = New-Object System.Windows.Thickness(1)

    $panel = New-Object System.Windows.Controls.StackPanel

    $lbl = New-Object System.Windows.Controls.TextBlock
    $lbl.Text = if ($AutoPlayRandom -and -not [string]::IsNullOrWhiteSpace($autoPickedId)) {
        "Auto-playing random match for: " + $Query + " (or click another)"
    } else {
        "YouTube: " + $Query + " (click a video to play)"
    }
    $lbl.Foreground = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#F4F4F5")
    $lbl.FontSize = 11.5
    $lbl.FontWeight = "SemiBold"
    $lbl.TextWrapping = "Wrap"
    $lbl.Margin = New-Object System.Windows.Thickness(0, 0, 0, 8)
    $null = $panel.Children.Add($lbl)

    foreach ($item in $items) {
        $vid = $item.Id
        $vTitle = $item.Title
        $vChannel = $item.Channel
        $vDuration = $item.Duration
        $vViews = $item.Views

        $rowBorder = New-Object System.Windows.Controls.Border
        $rowBorder.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#18181B")
        if ($vid -eq $autoPickedId) {
            $rowBorder.BorderBrush = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#22C55E")
            $rowBorder.BorderThickness = New-Object System.Windows.Thickness(1.5)
        }
        $rowBorder.CornerRadius = New-Object System.Windows.CornerRadius(8)
        $rowBorder.Padding = New-Object System.Windows.Thickness(6)
        $rowBorder.Margin = New-Object System.Windows.Thickness(0, 0, 0, 6)
        $rowBorder.Cursor = "Hand"

        $grid = New-Object System.Windows.Controls.Grid
        $col0 = New-Object System.Windows.Controls.ColumnDefinition
        $col0.Width = [System.Windows.GridLength]::new(124)
        $col1 = New-Object System.Windows.Controls.ColumnDefinition
        $col1.Width = [System.Windows.GridLength]::new(1, [System.Windows.GridUnitType]::Star)
        $null = $grid.ColumnDefinitions.Add($col0)
        $null = $grid.ColumnDefinitions.Add($col1)

        # Thumbnail + Duration Badge
        $thumbBox = New-Object System.Windows.Controls.Border
        $thumbBox.Width = 116
        $thumbBox.Height = 66
        $thumbBox.CornerRadius = New-Object System.Windows.CornerRadius(6)
        $thumbBox.ClipToBounds = $true
        $thumbBox.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#27272A")
        [System.Windows.Controls.Grid]::SetColumn($thumbBox, 0)

        $thumbGrid = New-Object System.Windows.Controls.Grid
        $img = New-Object System.Windows.Controls.Image
        $img.Stretch = "UniformToFill"
        try {
            $bmp = New-Object System.Windows.Media.Imaging.BitmapImage
            $bmp.BeginInit()
            $bmp.UriSource = [Uri]::new("https://i.ytimg.com/vi/$vid/mqdefault.jpg")
            $bmp.CacheOption = [System.Windows.Media.Imaging.BitmapCacheOption]::OnLoad
            $bmp.EndInit()
            $img.Source = $bmp
        } catch {}
        $null = $thumbGrid.Children.Add($img)

        if (-not [string]::IsNullOrWhiteSpace($vDuration)) {
            $durBadge = New-Object System.Windows.Controls.Border
            $durBadge.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#CC000000")
            $durBadge.CornerRadius = New-Object System.Windows.CornerRadius(3)
            $durBadge.Padding = New-Object System.Windows.Thickness(4, 1, 4, 1)
            $durBadge.HorizontalAlignment = "Right"
            $durBadge.VerticalAlignment = "Bottom"
            $durBadge.Margin = New-Object System.Windows.Thickness(0, 0, 4, 4)

            $durTxt = New-Object System.Windows.Controls.TextBlock
            $durTxt.Text = $vDuration
            $durTxt.Foreground = [System.Windows.Media.Brushes]::White
            $durTxt.FontSize = 10
            $durTxt.FontWeight = "SemiBold"
            $durBadge.Child = $durTxt
            $null = $thumbGrid.Children.Add($durBadge)
        }
        $thumbBox.Child = $thumbGrid
        $null = $grid.Children.Add($thumbBox)

        # Video Metadata (Title, Channel, Views)
        $metaStack = New-Object System.Windows.Controls.StackPanel
        $metaStack.Margin = New-Object System.Windows.Thickness(8, 0, 0, 0)
        $metaStack.VerticalAlignment = "Center"
        [System.Windows.Controls.Grid]::SetColumn($metaStack, 1)

        $titleTb = New-Object System.Windows.Controls.TextBlock
        $titleTb.Text = $vTitle
        $titleTb.Foreground = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#F4F4F5")
        $titleTb.FontSize = 12
        $titleTb.FontWeight = "SemiBold"
        $titleTb.TextWrapping = "Wrap"
        $titleTb.MaxHeight = 36
        $titleTb.TextTrimming = "CharacterEllipsis"
        $null = $metaStack.Children.Add($titleTb)

        $subText = @($vChannel, $vViews) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
        if ($subText.Count -gt 0) {
            $subTb = New-Object System.Windows.Controls.TextBlock
            $subTb.Text = ($subText -join "  -  ")
            $subTb.Foreground = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#A1A1AA")
            $subTb.FontSize = 10.5
            $subTb.Margin = New-Object System.Windows.Thickness(0, 4, 0, 0)
            $subTb.TextTrimming = "CharacterEllipsis"
            $null = $metaStack.Children.Add($subTb)
        }

        $null = $grid.Children.Add($metaStack)
        $rowBorder.Child = $grid

        $itemIndex = [array]::IndexOf($items, $item)
        $rowBorder.Add_MouseLeftButtonUp({
            $script:YouTubePlaylistIdx = if ($itemIndex -ge 0) { $itemIndex } else { 0 }
            $url = "https://www.youtube.com/watch?v=" + $vid
            $null = Start-RequestedUrl -RawSpec $url -PreferredBrowser $PreferredBrowser
            $StatusText.Text = "  -  Playing selected video"
            Add-MediaPlayerCard -Title $vTitle -Channel $vChannel -VideoId $vid
        }.GetNewClosure())

        $null = $panel.Children.Add($rowBorder)
    }

    $openSearchBtn = New-Object System.Windows.Controls.Button
    $openSearchBtn.Content = "Open full YouTube search in Chrome"
    $openSearchBtn.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#27272A")
    $openSearchBtn.Foreground = [System.Windows.Media.Brushes]::White
    $openSearchBtn.BorderThickness = New-Object System.Windows.Thickness(0)
    $openSearchBtn.Padding = New-Object System.Windows.Thickness(8, 5, 8, 5)
    $openSearchBtn.Margin = New-Object System.Windows.Thickness(0, 2, 0, 0)
    $openSearchBtn.FontSize = 11
    $openSearchBtn.Cursor = "Hand"
    $openSearchBtn.Add_Click({
        $null = Start-RequestedUrl -RawSpec $searchUrl -PreferredBrowser $PreferredBrowser
    }.GetNewClosure())
    $null = $panel.Children.Add($openSearchBtn)

    $card.Child = $panel
    $null = $MessagesStack.Children.Add($card)
    if ($null -ne $autoPickedItem) {
        Add-MediaPlayerCard -Title $autoPickedItem.Title -Channel $autoPickedItem.Channel -VideoId $autoPickedItem.Id
    }
    $ChatScroll.ScrollToEnd()
}
function Start-RequestedUrl {
    param([string]$RawSpec, [string]$PreferredBrowser = "")
    $parts = $RawSpec -split '\|', 2
    $url = $parts[0].Trim()
    $browser = $PreferredBrowser.Trim().ToLower()

    if ($parts.Count -gt 1 -and $parts[1] -match 'browser\s*=\s*([a-zA-Z0-9_-]+)') {
        $browser = $Matches[1].Trim().ToLower()
    }
    if ($url -notmatch '^https?://') {
        $url = "https://" + $url
    }

    $browserExe = switch ($browser) {
        "chrome" { "chrome.exe" }
        "google chrome" { "chrome.exe" }
        "edge" { "msedge.exe" }
        "microsoft edge" { "msedge.exe" }
        default { "" }
    }

    try {
        if (-not [string]::IsNullOrWhiteSpace($browserExe)) {
            Start-Process $browserExe -ArgumentList $url -ErrorAction Stop
        } else {
            Start-Process $url -ErrorAction Stop
        }
        return $true
    } catch {
        try {
            Start-Process $url -ErrorAction Stop
            return $true
        } catch {
            return $false
        }
    }
}

# --- XAML UI ---
[xml]$xaml = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Alisha"
        AllowsTransparency="True"
        WindowStyle="None"
        Background="Transparent"
        Topmost="True"
        ShowInTaskbar="False"
        SizeToContent="WidthAndHeight"
        ResizeMode="NoResize">
    <Window.Resources>
        <!-- Global Dark-Safe TextBox & PasswordBox Selection Style (high contrast highlight & caret) -->
        <Style TargetType="TextBox">
            <Setter Property="SelectionBrush" Value="#38BDF8"/>
            <Setter Property="SelectionOpacity" Value="0.45"/>
            <Setter Property="CaretBrush" Value="#F8FAFC"/>
        </Style>
        <Style TargetType="PasswordBox">
            <Setter Property="SelectionBrush" Value="#38BDF8"/>
            <Setter Property="SelectionOpacity" Value="0.45"/>
            <Setter Property="CaretBrush" Value="#F8FAFC"/>
        </Style>
        <!-- Global Dark-Safe Button Style: eliminates bright Windows hover flash that hides light text -->
        <Style TargetType="Button">
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="Button">
                        <Border x:Name="btnRoot"
                                Background="{TemplateBinding Background}"
                                BorderBrush="{TemplateBinding BorderBrush}"
                                BorderThickness="{TemplateBinding BorderThickness}"
                                CornerRadius="7"
                                SnapsToDevicePixels="True">
                            <Grid>
                                <Border x:Name="hoverGlow" Background="#FFFFFF" CornerRadius="6" Opacity="0" IsHitTestVisible="False"/>
                                <ContentPresenter HorizontalAlignment="{TemplateBinding HorizontalContentAlignment}"
                                                  VerticalAlignment="{TemplateBinding VerticalContentAlignment}"
                                                  Margin="{TemplateBinding Padding}"
                                                  RecognizesAccessKey="True"/>
                            </Grid>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="hoverGlow" Property="Opacity" Value="0.14"/>
                            </Trigger>
                            <Trigger Property="IsPressed" Value="True">
                                <Setter TargetName="hoverGlow" Property="Background" Value="#000000"/>
                                <Setter TargetName="hoverGlow" Property="Opacity" Value="0.22"/>
                            </Trigger>
                            <Trigger Property="IsEnabled" Value="False">
                                <Setter TargetName="btnRoot" Property="Opacity" Value="0.45"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>
        <Style TargetType="ScrollBar">
            <Setter Property="Width" Value="4"/>
            <Setter Property="MinWidth" Value="4"/>
            <Setter Property="Height" Value="4"/>
            <Setter Property="MinHeight" Value="4"/>
            <Setter Property="Background" Value="Transparent"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="ScrollBar">
                        <Grid Background="Transparent" Margin="0,3">
                            <Track x:Name="PART_Track" IsDirectionReversed="True">
                                <Track.Thumb>
                                    <Thumb>
                                        <Thumb.Template>
                                            <ControlTemplate TargetType="Thumb">
                                                <Border Background="#52525B" CornerRadius="2" Opacity="0.6"/>
                                            </ControlTemplate>
                                        </Thumb.Template>
                                    </Thumb>
                                </Track.Thumb>
                            </Track>
                        </Grid>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>
    </Window.Resources>
    <Grid Margin="8">
        <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
        </Grid.RowDefinitions>

        <!-- Expandable Chat / Command Panel -->
        <Border x:Name="ChatPanel"
                Grid.Row="0"
                Width="420"
                Height="470"
                Margin="0,0,0,10"
                CornerRadius="16"
                Background="#F218181B"
                BorderBrush="#3F3F46"
                BorderThickness="1"
                Visibility="Collapsed">
            <Border.Effect>
                <DropShadowEffect Color="Black" BlurRadius="20" ShadowDepth="4" Opacity="0.55"/>
            </Border.Effect>
            <Grid>
                <Grid.RowDefinitions>
                    <RowDefinition Height="Auto"/>
                    <RowDefinition Height="*"/>
                    <RowDefinition Height="Auto"/>
                </Grid.RowDefinitions>

                <!-- Header (Responsive Modern Dark Glass Bar - Settings & Close ALWAYS visible!) -->
                <Border x:Name="ChatHeaderBorder" Grid.Row="0" Background="#1C1C22" CornerRadius="16,16,0,0" Padding="12,8,10,7" BorderBrush="#2E2E38" BorderThickness="0,0,0,1">
                    <StackPanel>
                        <!-- Row 1: Title/Status + Pinned Clear / Settings / Close -->
                        <Grid VerticalAlignment="Center" Margin="0,0,0,6">
                            <Grid.ColumnDefinitions>
                                <ColumnDefinition Width="*"/>
                                <ColumnDefinition Width="Auto"/>
                            </Grid.ColumnDefinitions>
                            <Grid Grid.Column="0" VerticalAlignment="Center" Margin="0,0,8,0">
                                <Grid.ColumnDefinitions>
                                    <ColumnDefinition Width="Auto"/>
                                    <ColumnDefinition Width="Auto"/>
                                    <ColumnDefinition Width="*"/>
                                </Grid.ColumnDefinitions>
                                <Grid Grid.Column="0" Width="12" Height="12" VerticalAlignment="Center" Margin="0,0,7,0">
                                    <Ellipse Width="12" Height="12" Fill="#22C55E" Opacity="0.22"/>
                                    <Ellipse Width="7" Height="7" Fill="#22C55E"/>
                                </Grid>
                                <TextBlock x:Name="HeaderTitleText" Grid.Column="1" Text="Alisha" Foreground="#F8FAFC" FontSize="13.5" FontWeight="SemiBold" VerticalAlignment="Center"/>
                                <TextBlock Grid.Column="2" x:Name="StatusText" Text="  -  Ready" Foreground="#94A3B8" FontSize="11" VerticalAlignment="Center" TextWrapping="NoWrap" TextTrimming="CharacterEllipsis" MaxHeight="18" Margin="2,1,0,0"/>
                            </Grid>
                            <StackPanel Grid.Column="1" Orientation="Horizontal" HorizontalAlignment="Right" VerticalAlignment="Center">
                                <Button x:Name="ClearBtn" Content="Clear" ToolTip="Clear chat history"
                                        Background="Transparent" Foreground="#94A3B8" BorderThickness="0" VerticalAlignment="Center"
                                        Padding="6,2" Margin="0,0,2,0" FontSize="10.5" Height="22" Cursor="Hand">
                                    <Button.Resources>
                                        <Style TargetType="Border"><Setter Property="CornerRadius" Value="6"/></Style>
                                    </Button.Resources>
                                </Button>
                                <Button x:Name="SettingsBtn" Content="&#x2699;" ToolTip="Customize colors, border, font size &amp; theme"
                                        Background="Transparent" Foreground="#CBD5E1" BorderThickness="0" VerticalAlignment="Center"
                                        Padding="5,1" Margin="0,0,2,0" FontSize="13.5" Height="22" Cursor="Hand">
                                    <Button.Resources>
                                        <Style TargetType="Border"><Setter Property="CornerRadius" Value="6"/></Style>
                                    </Button.Resources>
                                </Button>
                                <Button x:Name="ClosePanelBtn" Content="&#x2715;" ToolTip="Minimize to floating icon"
                                        Background="Transparent" Foreground="#94A3B8" BorderThickness="0" VerticalAlignment="Center"
                                        Padding="6,1" FontSize="12" Height="22" Cursor="Hand">
                                    <Button.Resources>
                                        <Style TargetType="Border"><Setter Property="CornerRadius" Value="6"/></Style>
                                    </Button.Resources>
                                </Button>
                            </StackPanel>
                        </Grid>
                        <!-- Row 2: Responsive Action Pills (never pushes Settings off-screen!) -->
                        <WrapPanel Orientation="Horizontal" VerticalAlignment="Center">
                            <Button x:Name="AgentBtn" Content="Agent" ToolTip="24h Auto Agent: Set role &amp; tasks to run automatically"
                                    Background="#27221B" Foreground="#FBBF24" BorderBrush="#78350F" BorderThickness="1" VerticalAlignment="Center"
                                    Padding="8,2" Margin="0,0,5,3" FontSize="10.5" FontWeight="SemiBold" Height="23" Cursor="Hand">
                                <Button.Resources>
                                    <Style TargetType="Border"><Setter Property="CornerRadius" Value="7"/></Style>
                                </Button.Resources>
                            </Button>
                            <Button x:Name="DocsBtn" Content="Docs" ToolTip="Code analysis, project report &amp; docs (auto-catches D:\html\floating-assistant)"
                                    Background="#231D33" Foreground="#C4B5FD" BorderBrush="#4C1D95" BorderThickness="1" VerticalAlignment="Center"
                                    Padding="8,2" Margin="0,0,5,3" FontSize="10.5" FontWeight="SemiBold" Height="23" Cursor="Hand">
                                <Button.Resources>
                                    <Style TargetType="Border"><Setter Property="CornerRadius" Value="7"/></Style>
                                </Button.Resources>
                            </Button>
                            <Button x:Name="UsbScanBtn" Content="USB Data" ToolTip="Scan plugged-in USB devices &amp; read/copy all data"
                                    Background="#132A24" Foreground="#6EE7B7" BorderBrush="#065F46" BorderThickness="1" VerticalAlignment="Center"
                                    Padding="8,2" Margin="0,0,5,3" FontSize="10.5" FontWeight="SemiBold" Height="23" Cursor="Hand">
                                <Button.Resources>
                                    <Style TargetType="Border"><Setter Property="CornerRadius" Value="7"/></Style>
                                </Button.Resources>
                            </Button>
                            <Button x:Name="TgReplyBtn" Content="TG Reply" ToolTip="Draft a Telegram reply from your copied message"
                                    Background="#142636" Foreground="#7DD3FC" BorderBrush="#075985" BorderThickness="1" VerticalAlignment="Center"
                                    Padding="8,2" Margin="0,0,5,3" FontSize="10.5" FontWeight="SemiBold" Height="23" Cursor="Hand">
                                <Button.Resources>
                                    <Style TargetType="Border"><Setter Property="CornerRadius" Value="7"/></Style>
                                </Button.Resources>
                            </Button>
                            <Button x:Name="CopyBtn" Content="Copy Code" ToolTip="Copy last code block or reply"
                                    Background="#26262E" Foreground="#E2E8F0" BorderBrush="#3F3F4A" BorderThickness="1" VerticalAlignment="Center"
                                    Padding="8,2" Margin="0,0,0,3" FontSize="10.5" FontWeight="Medium" Height="23" Cursor="Hand">
                                <Button.Resources>
                                    <Style TargetType="Border"><Setter Property="CornerRadius" Value="7"/></Style>
                                </Button.Resources>
                            </Button>
                        </WrapPanel>
                    </StackPanel>
                </Border>

                <!-- Messages Area (Responsive with sleek dark scrollbar) -->
                <ScrollViewer x:Name="ChatScroll" Grid.Row="1" VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled" Padding="14,12">
                    <ScrollViewer.Resources>
                        <Style TargetType="ScrollBar">
                            <Setter Property="Width" Value="6"/>
                            <Setter Property="MinWidth" Value="6"/>
                            <Setter Property="Background" Value="Transparent"/>
                            <Setter Property="Template">
                                <Setter.Value>
                                    <ControlTemplate TargetType="ScrollBar">
                                        <Grid Background="Transparent" Margin="0,4">
                                            <Track x:Name="PART_Track" IsDirectionReversed="True">
                                                <Track.Thumb>
                                                    <Thumb>
                                                        <Thumb.Template>
                                                            <ControlTemplate TargetType="Thumb">
                                                                <Border Background="#52525B" CornerRadius="3" Opacity="0.65"/>
                                                            </ControlTemplate>
                                                        </Thumb.Template>
                                                    </Thumb>
                                                </Track.Thumb>
                                            </Track>
                                        </Grid>
                                    </ControlTemplate>
                                </Setter.Value>
                            </Setter>
                        </Style>
                    </ScrollViewer.Resources>
                    <StackPanel x:Name="MessagesStack" HorizontalAlignment="Stretch"/>
                </ScrollViewer>

                <!-- Dedicated Settings Panel Overlay (never pollutes chat history) -->
                <Border x:Name="SettingsOverlay" Grid.Row="1" Grid.RowSpan="2" Visibility="Collapsed"
                        Background="#F818181C" CornerRadius="0,0,16,16" Padding="14,12" Panel.ZIndex="15">
                    <Grid>
                        <Grid.RowDefinitions>
                            <RowDefinition Height="Auto"/>
                            <RowDefinition Height="*"/>
                        </Grid.RowDefinitions>
                        <Grid Grid.Row="0" Margin="0,0,0,10">
                            <Grid.ColumnDefinitions>
                                <ColumnDefinition Width="*"/>
                                <ColumnDefinition Width="Auto"/>
                            </Grid.ColumnDefinitions>
                            <TextBlock Grid.Column="0" Text="Settings" Foreground="#F4F4F5" FontSize="14" FontWeight="SemiBold" VerticalAlignment="Center"/>
                            <Button x:Name="SettingsBackBtn" Grid.Column="1" Content="&#x2190; Back to Chat"
                                    Background="#27272A" Foreground="#E4E4E7" BorderThickness="0"
                                    Padding="9,4" FontSize="11" Cursor="Hand">
                                <Button.Resources>
                                    <Style TargetType="Border"><Setter Property="CornerRadius" Value="6"/></Style>
                                </Button.Resources>
                            </Button>
                        </Grid>
                        <ScrollViewer Grid.Row="1" VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled">
                            <StackPanel x:Name="SettingsStack" HorizontalAlignment="Stretch"/>
                        </ScrollViewer>
                    </Grid>
                </Border>

                <!-- Dedicated 24h Auto Agent Panel Overlay (never pollutes chat history) -->
                <Border x:Name="AgentOverlay" Grid.Row="1" Grid.RowSpan="2" Visibility="Collapsed"
                        Background="#F818181C" CornerRadius="0,0,16,16" Padding="14,12" Panel.ZIndex="16">
                    <Grid>
                        <Grid.RowDefinitions>
                            <RowDefinition Height="Auto"/>
                            <RowDefinition Height="*"/>
                        </Grid.RowDefinitions>
                        <Grid Grid.Row="0" Margin="0,0,0,10">
                            <Grid.ColumnDefinitions>
                                <ColumnDefinition Width="*"/>
                                <ColumnDefinition Width="Auto"/>
                            </Grid.ColumnDefinitions>
                            <StackPanel Grid.Column="0" Orientation="Horizontal" VerticalAlignment="Center">
                                <TextBlock x:Name="AgentHeaderTitle" Text="24h Auto Agent" Foreground="#F4F4F5" FontSize="14" FontWeight="SemiBold" VerticalAlignment="Center"/>
                                <TextBlock x:Name="AgentBadgeText" Text="  -  STOPPED" Foreground="#A1A1AA" FontSize="11" FontWeight="SemiBold" VerticalAlignment="Center"/>
                            </StackPanel>
                            <Button x:Name="AgentBackBtn" Grid.Column="1" Content="&#x2190; Back to Chat"
                                    Background="#27272A" Foreground="#E4E4E7" BorderThickness="0"
                                    Padding="9,4" FontSize="11" Cursor="Hand">
                                <Button.Resources>
                                    <Style TargetType="Border"><Setter Property="CornerRadius" Value="6"/></Style>
                                </Button.Resources>
                            </Button>
                        </Grid>
                        <ScrollViewer Grid.Row="1" VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled">
                            <StackPanel x:Name="AgentStack" HorizontalAlignment="Stretch"/>
                        </ScrollViewer>
                    </Grid>
                </Border>

                <!-- Input Bar + Integrated Agent 3 (You) Sub-Agent Control Bar -->
                <Border x:Name="ChatInputBorder" Grid.Row="2" Background="#202024" CornerRadius="0,0,16,16" Padding="10,7,10,10" BorderBrush="#2E2E34" BorderThickness="0,1,0,0">
                    <StackPanel>
                        <!-- Tiny Show bar (only visible when Sub-Agent bar is hidden) -->
                        <Button x:Name="ShowSubAgentBtn" Content="Show Sub-Agent" Visibility="Collapsed" HorizontalAlignment="Left"
                                ToolTip="Show the Sub-Agent switcher and action bar"
                                Background="#1C1C22" Foreground="#FBBF24" BorderBrush="#3F3F4A" BorderThickness="1"
                                Padding="9,2" Margin="0,0,0,6" FontSize="10" FontWeight="SemiBold" Height="22" Cursor="Hand">
                            <Button.Resources>
                                <Style TargetType="Border"><Setter Property="CornerRadius" Value="7"/></Style>
                            </Button.Resources>
                        </Button>
                        <!-- Compact Sub-Agent Switcher & Quick Confirm Bar (Modern Dark-Glass Style) -->
                        <Border x:Name="SubAgentBarGrid" Background="#1A1A21" BorderBrush="#2E2E3A" BorderThickness="1" CornerRadius="9" Padding="7,4" Margin="0,0,0,7">
                            <Grid>
                                <Grid.ColumnDefinitions>
                                    <ColumnDefinition Width="Auto"/>
                                    <ColumnDefinition Width="*"/>
                                    <ColumnDefinition Width="Auto"/>
                                    <ColumnDefinition Width="Auto"/>
                                    <ColumnDefinition Width="Auto"/>
                                    <ColumnDefinition Width="Auto"/>
                                </Grid.ColumnDefinitions>
                                <TextBlock Grid.Column="0" Text="Sub-Agent" Foreground="#FBBF24" FontSize="10.5" FontWeight="SemiBold" VerticalAlignment="Center" Margin="2,0,8,0"/>
                                <ComboBox x:Name="ChatAgentCombo" Grid.Column="1" Height="23" FontSize="10.5" Foreground="#E2E8F0" Background="#23232C" BorderBrush="#3F3F4A" BorderThickness="1" VerticalAlignment="Center"
                                          ToolTip="Choose who receives your next message (Alisha Chat or any Sub-Agent)">
                                    <ComboBox.Resources>
                                        <SolidColorBrush x:Key="{x:Static SystemColors.WindowBrushKey}" Color="#1E1E26"/>
                                        <SolidColorBrush x:Key="{x:Static SystemColors.WindowTextBrushKey}" Color="#F1F5F9"/>
                                        <SolidColorBrush x:Key="{x:Static SystemColors.HighlightBrushKey}" Color="#312E81"/>
                                        <SolidColorBrush x:Key="{x:Static SystemColors.HighlightTextBrushKey}" Color="#FFFFFF"/>
                                        <Style TargetType="ComboBoxItem">
                                            <Setter Property="Background" Value="#1E1E26"/>
                                            <Setter Property="Foreground" Value="#E2E8F0"/>
                                            <Setter Property="Padding" Value="8,4"/>
                                        </Style>
                                    </ComboBox.Resources>
                                    <ComboBox.Template>
                                        <ControlTemplate TargetType="ComboBox">
                                            <Grid>
                                                <ToggleButton Focusable="False" ClickMode="Press"
                                                              IsChecked="{Binding IsDropDownOpen, Mode=TwoWay, RelativeSource={RelativeSource TemplatedParent}}">
                                                    <ToggleButton.Template>
                                                        <ControlTemplate TargetType="ToggleButton">
                                                            <Border Background="#23232C" BorderBrush="#3F3F4A" BorderThickness="1" CornerRadius="6" Padding="8,0,6,0">
                                                                <Grid>
                                                                    <Grid.ColumnDefinitions>
                                                                        <ColumnDefinition Width="*"/>
                                                                        <ColumnDefinition Width="Auto"/>
                                                                    </Grid.ColumnDefinitions>
                                                                    <TextBlock Grid.Column="1" Text="v" Foreground="#94A3B8" FontSize="9" VerticalAlignment="Center" Margin="6,0,2,0"/>
                                                                </Grid>
                                                            </Border>
                                                        </ControlTemplate>
                                                    </ToggleButton.Template>
                                                </ToggleButton>
                                                <ContentPresenter IsHitTestVisible="False" Content="{TemplateBinding SelectionBoxItem}"
                                                                  ContentTemplate="{TemplateBinding SelectionBoxItemTemplate}"
                                                                  Margin="9,0,22,0" VerticalAlignment="Center" HorizontalAlignment="Left"
                                                                  TextElement.Foreground="#F1F5F9" TextElement.FontSize="10.5"/>
                                                <Popup Placement="Bottom" IsOpen="{TemplateBinding IsDropDownOpen}" AllowsTransparency="True" Focusable="False" PopupAnimation="Slide">
                                                    <Border Background="#1E1E26" BorderBrush="#3F3F4A" BorderThickness="1" CornerRadius="7" Margin="0,2,0,0" Padding="2"
                                                            MinWidth="{Binding ActualWidth, RelativeSource={RelativeSource TemplatedParent}}">
                                                        <ScrollViewer MaxHeight="180" SnapsToDevicePixels="True">
                                                            <ItemsPresenter KeyboardNavigation.DirectionalNavigation="Contained"/>
                                                        </ScrollViewer>
                                                    </Border>
                                                </Popup>
                                            </Grid>
                                        </ControlTemplate>
                                    </ComboBox.Template>
                                </ComboBox>
                                <Button x:Name="ChatNextAgentBtn" Grid.Column="2" Content="Next" ToolTip="Pass latest draft to the next sub-agent"
                                        Background="#231D33" Foreground="#C4B5FD" BorderBrush="#4C1D95" BorderThickness="1"
                                        Padding="8,2" Margin="6,0,0,0" FontSize="10.5" FontWeight="SemiBold" Height="23" Cursor="Hand">
                                    <Button.Resources>
                                        <Style TargetType="Border"><Setter Property="CornerRadius" Value="6"/></Style>
                                    </Button.Resources>
                                </Button>
                                <Button x:Name="ChatApproveBtn" Grid.Column="3" Content="Approve &amp; Save" ToolTip="Confirm and cleanly update target file (no duplicates)"
                                        Background="#132A24" Foreground="#6EE7B7" BorderBrush="#065F46" BorderThickness="1"
                                        Padding="8,2" Margin="5,0,0,0" FontSize="10.5" FontWeight="SemiBold" Height="23" Cursor="Hand">
                                    <Button.Resources>
                                        <Style TargetType="Border"><Setter Property="CornerRadius" Value="6"/></Style>
                                    </Button.Resources>
                                </Button>
                                <Button x:Name="ChatManageAgentBtn" Grid.Column="4" Content="Manage" ToolTip="Add, edit, or delete sub-agents"
                                        Background="#26262E" Foreground="#E2E8F0" BorderBrush="#3F3F4A" BorderThickness="1"
                                        Padding="8,2" Margin="5,0,0,0" FontSize="10.5" FontWeight="Medium" Height="23" Cursor="Hand">
                                    <Button.Resources>
                                        <Style TargetType="Border"><Setter Property="CornerRadius" Value="6"/></Style>
                                    </Button.Resources>
                                </Button>
                                <Button x:Name="HideSubAgentBtn" Grid.Column="5" Content="Hide" ToolTip="Hide Sub-Agent bar"
                                        Background="Transparent" Foreground="#94A3B8" BorderThickness="0"
                                        Padding="7,2" Margin="4,0,0,0" FontSize="10" Height="23" Cursor="Hand">
                                    <Button.Resources>
                                        <Style TargetType="Border"><Setter Property="CornerRadius" Value="6"/></Style>
                                    </Button.Resources>
                                </Button>
                            </Grid>
                        </Border>
                        <Grid>
                            <Grid.ColumnDefinitions>
                                <ColumnDefinition Width="Auto"/>
                                <ColumnDefinition Width="*"/>
                                <ColumnDefinition Width="Auto"/>
                                <ColumnDefinition Width="Auto"/>
                            </Grid.ColumnDefinitions>

                        <Button x:Name="AttachBtn"
                                Grid.Column="0"
                                Content="&#x1F4CE;"
                                ToolTip="Attach file(s) or image(s) (unlimited)"
                                Width="34" Height="36"
                                Margin="0,0,6,0"
                                Background="#27272A"
                                Foreground="#E4E4E7"
                                BorderBrush="#3F3F46"
                                BorderThickness="1"
                                FontSize="14"
                                Cursor="Hand">
                            <Button.Resources>
                                <Style TargetType="Border"><Setter Property="CornerRadius" Value="8"/></Style>
                            </Button.Resources>
                        </Button>

                        <TextBox x:Name="InputBox"
                                 Grid.Column="1"
                                 Background="#27272A"
                                 Foreground="#F4F4F5"
                                 CaretBrush="#3B82F6"
                                 BorderBrush="#3F3F46"
                                 BorderThickness="1"
                                 Padding="10,8"
                                 FontSize="13"
                                 AcceptsReturn="False"
                                 VerticalContentAlignment="Center">
                            <TextBox.Resources>
                                <Style TargetType="Border"><Setter Property="CornerRadius" Value="8"/></Style>
                            </TextBox.Resources>
                        </TextBox>

                        <Button x:Name="MicBtn"
                                Grid.Column="2"
                                Content="&#x1F3A4;"
                                ToolTip="Speak a voice command"
                                Width="36" Height="36"
                                Margin="6,0,0,0"
                                Background="#27272A"
                                Foreground="#E4E4E7"
                                BorderBrush="#3F3F46"
                                BorderThickness="1"
                                FontSize="15"
                                Cursor="Hand">
                            <Button.Resources>
                                <Style TargetType="Border"><Setter Property="CornerRadius" Value="8"/></Style>
                            </Button.Resources>
                        </Button>

                        <Button x:Name="SendBtn"
                                Grid.Column="3"
                                Content="&#x27A4;"
                                ToolTip="Send command (Enter)"
                                Width="36" Height="36"
                                Margin="6,0,0,0"
                                Background="#2563EB"
                                Foreground="White"
                                BorderThickness="0"
                                FontSize="14"
                                Cursor="Hand">
                            <Button.Resources>
                                <Style TargetType="Border"><Setter Property="CornerRadius" Value="8"/></Style>
                            </Button.Resources>
                        </Button>
                        </Grid>
                    </StackPanel>
                </Border>

                <!-- Chat Panel Resize Handles (Top, Left, Right, Top-Left & Top-Right Corners) -->
                <Thumb x:Name="ResizeTop" Grid.RowSpan="3" Height="6" VerticalAlignment="Top" HorizontalAlignment="Stretch"
                       Margin="16,0,16,0" Opacity="0" Cursor="SizeNS" Panel.ZIndex="20" ToolTip="Drag to resize height"/>
                <Thumb x:Name="ResizeLeft" Grid.RowSpan="3" Width="6" HorizontalAlignment="Left" VerticalAlignment="Stretch"
                       Margin="0,16,0,16" Opacity="0" Cursor="SizeWE" Panel.ZIndex="20" ToolTip="Drag to resize width"/>
                <Thumb x:Name="ResizeRight" Grid.RowSpan="3" Width="6" HorizontalAlignment="Right" VerticalAlignment="Stretch"
                       Margin="0,16,0,16" Opacity="0" Cursor="SizeWE" Panel.ZIndex="20" ToolTip="Drag to resize width"/>
                <Border x:Name="ResizeTopLeft" Grid.RowSpan="3" Width="18" Height="18" HorizontalAlignment="Left" VerticalAlignment="Top"
                        Background="Transparent" Cursor="SizeNWSE" Panel.ZIndex="25" ToolTip="Drag to resize chat (double-click to reset)">
                    <Path Data="M 4,11 L 11,4 M 4,7 L 7,4" Stroke="#71717A" StrokeThickness="1.4" StrokeStartLineCap="Round" StrokeEndLineCap="Round" Margin="2,2,0,0"/>
                </Border>
                <Thumb x:Name="ResizeTopRight" Grid.RowSpan="3" Width="14" Height="14" HorizontalAlignment="Right" VerticalAlignment="Top"
                       Opacity="0" Cursor="SizeNESW" Panel.ZIndex="25" ToolTip="Drag to resize chat"/>
            </Grid>
        </Border>

        <!-- Row 0 Top Area: Floating Media Card (left of hologram) + Animated Alisha Hologram -->
        <StackPanel Grid.Row="0" Orientation="Horizontal" HorizontalAlignment="Right" VerticalAlignment="Bottom">
            <!-- Floating Mini Media Player (Modern Spotify-style, left side of hologram) -->
            <Border x:Name="FloatingMediaCard"
                    Visibility="Collapsed"
                    Width="256"
                    VerticalAlignment="Bottom"
                    Margin="0,0,12,12"
                    Padding="15"
                    CornerRadius="18"
                    BorderBrush="#2E2E35"
                    BorderThickness="1">
                <Border.Background>
                    <LinearGradientBrush StartPoint="0,0" EndPoint="0,1">
                        <GradientStop Color="#F626292E" Offset="0"/>
                        <GradientStop Color="#F8141518" Offset="0.55"/>
                        <GradientStop Color="#FC0B0B0D" Offset="1"/>
                    </LinearGradientBrush>
                </Border.Background>
                <Border.Effect>
                    <DropShadowEffect Color="Black" BlurRadius="22" ShadowDepth="4" Opacity="0.65"/>
                </Border.Effect>
                <StackPanel>
                    <!-- Top Bar: Minimize + NOW PLAYING pill + Utility Icons -->
                    <Grid Margin="0,0,0,12">
                        <StackPanel Orientation="Horizontal" HorizontalAlignment="Left" VerticalAlignment="Center">
                            <Button x:Name="FloatMediaCloseBtn" Content="&#x2304;" ToolTip="Hide player" Background="Transparent" Foreground="#E4E4E7" BorderThickness="0" FontSize="15" Cursor="Hand" Padding="0,0,6,0" VerticalAlignment="Center"/>
                            <Border Background="#221DB954" CornerRadius="8" Padding="6,2" VerticalAlignment="Center">
                                <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
                                    <Ellipse Width="5" Height="5" Fill="#1DB954" Margin="0,0,4,0"/>
                                    <TextBlock Text="NOW PLAYING" Foreground="#1DB954" FontSize="9" FontWeight="Bold"/>
                                </StackPanel>
                            </Border>
                        </StackPanel>
                        <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" VerticalAlignment="Center">
                            <Button x:Name="FloatFullScrBtn" Content="&#x26F6;" ToolTip="Full Screen Video (Esc to exit)" Background="Transparent" Foreground="#E4E4E7" BorderThickness="0" FontSize="12" Cursor="Hand" Padding="4,0"/>
                            <Button x:Name="FloatLiveVdoBtn" Content="&#x1F4FA;" ToolTip="Live Video (Chrome)" Background="Transparent" Foreground="#38BDF8" BorderThickness="0" FontSize="12" Cursor="Hand" Padding="4,0"/>
                            <Button x:Name="FloatVolDnBtn" Content="&#x1F509;" ToolTip="Volume Down" Background="Transparent" Foreground="#D4D4D8" BorderThickness="0" FontSize="11.5" Cursor="Hand" Padding="3,0"/>
                            <Button x:Name="FloatMuteBtn" Content="&#x1F507;" ToolTip="Mute" Background="Transparent" Foreground="#D4D4D8" BorderThickness="0" FontSize="11.5" Cursor="Hand" Padding="3,0"/>
                            <Button x:Name="FloatVolUpBtn" Content="&#x1F50A;" ToolTip="Volume Up" Background="Transparent" Foreground="#D4D4D8" BorderThickness="0" FontSize="11.5" Cursor="Hand" Padding="3,0"/>
                        </StackPanel>
                    </Grid>

                    <!-- Large Album Art / Live Video Box -->
                    <Border x:Name="FloatMediaThumbBorder" Width="224" Height="154" CornerRadius="12" ClipToBounds="True" Background="#1F1F23" Margin="0,0,0,14">
                        <Border.Effect>
                            <DropShadowEffect Color="Black" BlurRadius="12" ShadowDepth="2" Opacity="0.45"/>
                        </Border.Effect>
                        <Image x:Name="FloatMediaThumb" Stretch="UniformToFill"/>
                    </Border>

                    <!-- Title + Artist + Spotify Green Heart -->
                    <Grid Margin="0,0,0,12">
                        <Grid.ColumnDefinitions>
                            <ColumnDefinition Width="*"/>
                            <ColumnDefinition Width="Auto"/>
                        </Grid.ColumnDefinitions>
                        <StackPanel Grid.Column="0" Margin="0,0,8,0">
                            <TextBlock x:Name="FloatMediaTitle" Text="No song playing" Foreground="#FFFFFF" FontSize="14.5" FontWeight="Bold" TextTrimming="CharacterEllipsis"/>
                            <TextBlock x:Name="FloatMediaChannel" Text="YouTube" Foreground="#A1A1AA" FontSize="11.5" Margin="0,3,0,0" TextTrimming="CharacterEllipsis"/>
                        </StackPanel>
                        <TextBlock Grid.Column="1" Text="&#x2665;" Foreground="#1DB954" FontSize="17" VerticalAlignment="Center"/>
                    </Grid>

                    <!-- Spotify-style Progress Bar + Live Time -->
                    <StackPanel Margin="0,0,0,14">
                        <Grid>
                            <Border Height="4" CornerRadius="2" Background="#3F3F46" VerticalAlignment="Center"/>
                            <Border x:Name="FloatMediaProgress" Height="4" Width="0" CornerRadius="2" Background="#1DB954" HorizontalAlignment="Left" VerticalAlignment="Center"/>
                            <Ellipse x:Name="FloatMediaDot" Width="10" Height="10" Fill="#FFFFFF" HorizontalAlignment="Left" Margin="0,0,0,0" VerticalAlignment="Center"/>
                        </Grid>
                        <Grid Margin="0,5,0,0">
                            <TextBlock x:Name="FloatTimeCur" Text="0:00" Foreground="#A1A1AA" FontSize="10" FontWeight="SemiBold" HorizontalAlignment="Left"/>
                            <TextBlock x:Name="FloatTimeEnd" Text="0:00" Foreground="#A1A1AA" FontSize="10" FontWeight="SemiBold" HorizontalAlignment="Right"/>
                        </Grid>
                    </StackPanel>

                    <!-- Playback Controls: Shuffle | Prev | Big White Circle Play | Next | Repeat -->
                    <Grid>
                        <Grid.ColumnDefinitions>
                            <ColumnDefinition Width="*"/>
                            <ColumnDefinition Width="*"/>
                            <ColumnDefinition Width="Auto"/>
                            <ColumnDefinition Width="*"/>
                            <ColumnDefinition Width="*"/>
                        </Grid.ColumnDefinitions>
                        <TextBlock Grid.Column="0" Text="&#x1F500;" Foreground="#1DB954" FontSize="13" HorizontalAlignment="Center" VerticalAlignment="Center"/>
                        <Button x:Name="FloatPrevBtn" Grid.Column="1" Content="&#x23EE;" ToolTip="Previous" Background="Transparent" Foreground="#F4F4F5" BorderThickness="0" FontSize="18" Cursor="Hand" HorizontalAlignment="Center" VerticalAlignment="Center"/>
                        <Button x:Name="FloatPlayBtn" Grid.Column="2" Content="&#x23EF;" ToolTip="Play / Pause" Width="46" Height="46" Background="#FFFFFF" Foreground="#121212" BorderThickness="0" FontSize="18" FontWeight="Bold" Cursor="Hand" Margin="6,0">
                            <Button.Resources>
                                <Style TargetType="Border"><Setter Property="CornerRadius" Value="23"/></Style>
                            </Button.Resources>
                        </Button>
                        <Button x:Name="FloatNextBtn" Grid.Column="3" Content="&#x23ED;" ToolTip="Next" Background="Transparent" Foreground="#F4F4F5" BorderThickness="0" FontSize="18" Cursor="Hand" HorizontalAlignment="Center" VerticalAlignment="Center"/>
                        <TextBlock Grid.Column="4" Text="&#x1F501;" Foreground="#A1A1AA" FontSize="13" HorizontalAlignment="Center" VerticalAlignment="Center"/>
                    </Grid>
                </StackPanel>
            </Border>

            <!-- Animated Alisha Hologram (appears after 10s when minimized to circle) -->
            <Grid x:Name="HologramPanel"
                  HorizontalAlignment="Right"
                  Margin="0,0,0,8"
                  Visibility="Collapsed"
                  Cursor="Hand"
                  ToolTip="Alisha Hologram - Click to open chat">
            <Grid.RenderTransform>
                <TranslateTransform x:Name="HoloFloatTransform" Y="0"/>
            </Grid.RenderTransform>
            <Grid Width="260" Height="230">
                <!-- Hologram Speech / Thought Bubble -->
                <Border x:Name="HoloSpeechBubble"
                        VerticalAlignment="Top"
                        HorizontalAlignment="Center"
                        Background="#EE0F172A"
                        BorderBrush="#38BDF8"
                        BorderThickness="1"
                        CornerRadius="12"
                        Padding="10,6"
                        Margin="0,2,0,0"
                        MaxWidth="250"
                        MaxHeight="110">
                    <Border.Effect>
                        <DropShadowEffect Color="#38BDF8" BlurRadius="10" ShadowDepth="0" Opacity="0.5"/>
                    </Border.Effect>
                    <ScrollViewer VerticalScrollBarVisibility="Auto">
                        <TextBlock x:Name="HoloSpeechText"
                                   Text="How can I help you?"
                                   Foreground="#E0F2FE"
                                   FontSize="11"
                                   FontWeight="SemiBold"
                                   TextWrapping="Wrap"
                                   TextAlignment="Center"/>
                    </ScrollViewer>
                </Border>

                <!-- Hologram Projection Cone / Glow Base -->
                <Ellipse Width="78" Height="18" VerticalAlignment="Bottom" HorizontalAlignment="Center" Margin="0,0,0,2"
                         Fill="#4422D3EE" Stroke="#9938BDF8" StrokeThickness="1.2">
                    <Ellipse.Effect>
                        <DropShadowEffect Color="#22D3EE" BlurRadius="16" ShadowDepth="0" Opacity="0.85"/>
                    </Ellipse.Effect>
                </Ellipse>

                <!-- Human-like Hologram Image -->
                <Grid x:Name="HoloBodyCanvas" Width="155" Height="175" VerticalAlignment="Bottom" HorizontalAlignment="Center" Margin="0,0,0,6" Opacity="0.95" RenderTransformOrigin="0.5,0.9">
                    <Grid.RenderTransform>
                        <TransformGroup>
                            <ScaleTransform x:Name="HoloScaleTransform" ScaleX="1" ScaleY="1"/>
                            <RotateTransform x:Name="HoloSwayTransform" Angle="0"/>
                            <TranslateTransform x:Name="HoloDriftTransform" X="0" Y="0"/>
                        </TransformGroup>
                    </Grid.RenderTransform>
                    <Grid.Effect>
                        <DropShadowEffect Color="#38BDF8" BlurRadius="18" ShadowDepth="0" Opacity="0.8"/>
                    </Grid.Effect>
                    <Image x:Name="HoloImage"
                           Source="D:\html\floating-assistant\poses\pose0.png"
                           Stretch="Uniform"
                           RenderOptions.BitmapScalingMode="HighQuality"/>
                    <TextBlock x:Name="HoloStickerBadge"
                               Text=""
                               FontFamily="Segoe UI Emoji"
                               FontSize="26"
                               HorizontalAlignment="Right"
                               VerticalAlignment="Top"
                               Margin="0,8,6,0"
                               Visibility="Collapsed"
                               IsHitTestVisible="False">
                        <TextBlock.Effect>
                            <DropShadowEffect Color="#000000" BlurRadius="8" ShadowDepth="0" Opacity="0.85"/>
                        </TextBlock.Effect>
                    </TextBlock>
                </Grid>
            </Grid>
        </Grid>
        </StackPanel>

        <!-- Floating Circular Icon + Quick Command Bar -->
        <StackPanel Grid.Row="1" Orientation="Horizontal" HorizontalAlignment="Right" VerticalAlignment="Center">
            <!-- Quick Command Input Bar (toggled by QuickBarToggleBtn, no full chat needed) -->
            <Border x:Name="QuickBar"
                    Visibility="Collapsed"
                    Height="42"
                    Margin="0,0,8,0"
                    Padding="8,4"
                    CornerRadius="21"
                    Background="#EE18181B"
                    BorderBrush="#38BDF8"
                    BorderThickness="1.2">
                <Border.Effect>
                    <DropShadowEffect Color="#38BDF8" BlurRadius="12" ShadowDepth="0" Opacity="0.4"/>
                </Border.Effect>
                <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
                    <Button x:Name="QuickAttachBtn"
                            Content="&#x1F4CE;"
                            ToolTip="Attach file(s) or image(s)"
                            Width="28" Height="28"
                            Margin="0,0,4,0"
                            Background="#27272A"
                            Foreground="#E4E4E7"
                            BorderThickness="0"
                            FontSize="12"
                            Cursor="Hand">
                        <Button.Resources>
                            <Style TargetType="Border"><Setter Property="CornerRadius" Value="14"/></Style>
                        </Button.Resources>
                    </Button>
                    <TextBox x:Name="QuickInputBox"
                             Width="195"
                             Background="Transparent"
                             Foreground="#F4F4F5"
                             CaretBrush="#38BDF8"
                             BorderThickness="0"
                             FontSize="12.5"
                             VerticalContentAlignment="Center"
                             ToolTip="Type a command and press Enter"/>
                    <Button x:Name="QuickMicBtn"
                            Content="&#x1F3A4;"
                            ToolTip="Voice command"
                            Width="28" Height="28"
                            Margin="4,0,0,0"
                            Background="#27272A"
                            Foreground="#E4E4E7"
                            BorderThickness="0"
                            FontSize="12"
                            Cursor="Hand">
                        <Button.Resources>
                            <Style TargetType="Border"><Setter Property="CornerRadius" Value="14"/></Style>
                        </Button.Resources>
                    </Button>
                    <Button x:Name="QuickSendBtn"
                            Content="&#x27A4;"
                            ToolTip="Send command"
                            Width="28" Height="28"
                            Margin="4,0,0,0"
                            Background="#2563EB"
                            Foreground="White"
                            BorderThickness="0"
                            FontSize="12"
                            Cursor="Hand">
                        <Button.Resources>
                            <Style TargetType="Border"><Setter Property="CornerRadius" Value="14"/></Style>
                        </Button.Resources>
                    </Button>
                </StackPanel>
            </Border>

            <!-- Quick Auto-Reply Panel (Telegram / Messenger without opening the app manually) -->
            <Border x:Name="AutoReplyPanel"
                    Visibility="Collapsed"
                    Margin="0,0,8,0"
                    Padding="10,8"
                    CornerRadius="14"
                    Background="#F218181B"
                    BorderBrush="#22C55E"
                    BorderThickness="1.2">
                <Border.Effect>
                    <DropShadowEffect Color="#22C55E" BlurRadius="12" ShadowDepth="0" Opacity="0.35"/>
                </Border.Effect>
                <StackPanel Width="250">
                    <Grid Margin="0,0,0,6">
                        <TextBlock Text="Auto Reply (No App Switch)" Foreground="#4ADE80" FontSize="11.5" FontWeight="SemiBold" VerticalAlignment="Center"/>
                        <ComboBox x:Name="AutoAppCombo" Width="92" Height="22" HorizontalAlignment="Right" FontSize="11" SelectedIndex="0">
                            <ComboBoxItem Content="Telegram"/>
                            <ComboBoxItem Content="Messenger"/>
                        </ComboBox>
                    </Grid>
                    <Grid Margin="0,0,0,5">
                        <Grid.ColumnDefinitions>
                            <ColumnDefinition Width="*"/>
                            <ColumnDefinition Width="Auto"/>
                        </Grid.ColumnDefinitions>
                        <ComboBox x:Name="AutoNameBox"
                                  Grid.Column="0"
                                  IsEditable="True"
                                  Height="28"
                                  FontSize="12"
                                  ToolTip="Select or type recipient name (e.g. Gechhie)"/>
                        <Button x:Name="RefreshContactsBtn"
                                Grid.Column="1"
                                Content="&#x21BB;"
                                ToolTip="Load personal contacts from Telegram"
                                Width="28" Height="28"
                                Margin="4,0,0,0"
                                Background="#27272A"
                                Foreground="#4ADE80"
                                BorderBrush="#3F3F46"
                                BorderThickness="1"
                                FontSize="13"
                                Cursor="Hand"/>
                    </Grid>
                    <TextBox x:Name="AutoMsgBox"
                             Height="44"
                             Margin="0,0,0,6"
                             Padding="7,4"
                             TextWrapping="Wrap"
                             AcceptsReturn="False"
                             Background="#27272A"
                             Foreground="#F4F4F5"
                             CaretBrush="#4ADE80"
                             BorderBrush="#3F3F46"
                             BorderThickness="1"
                             FontSize="12"
                             ToolTip="Message to auto-send"/>
                    <Button x:Name="AutoSendBtn"
                            Content="Auto Send"
                            Height="28"
                            Background="#16A34A"
                            Foreground="White"
                            BorderThickness="0"
                            FontSize="12"
                            FontWeight="SemiBold"
                            Cursor="Hand">
                        <Button.Resources>
                            <Style TargetType="Border"><Setter Property="CornerRadius" Value="6"/></Style>
                        </Button.Resources>
                    </Button>
                </StackPanel>
            </Border>

            <!-- Floating Media Player Toggle Icon -->
            <Border x:Name="FloatingMediaToggleBtn"
                    Width="36"
                    Height="36"
                    CornerRadius="18"
                    Margin="0,0,8,0"
                    Background="#18181B"
                    BorderBrush="#EC4899"
                    BorderThickness="1.5"
                    Cursor="Hand"
                    ToolTip="Show / Hide Mini Media Player">
                <Border.Effect>
                    <DropShadowEffect Color="#EC4899" BlurRadius="10" ShadowDepth="0" Opacity="0.4"/>
                </Border.Effect>
                <TextBlock Text="&#x266B;" Foreground="#F472B6" FontSize="16" FontWeight="Bold" HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>

            <!-- Quick Auto-Reply Toggle Icon -->
            <Border x:Name="AutoReplyToggleBtn"
                    Width="36"
                    Height="36"
                    CornerRadius="18"
                    Margin="0,0,8,0"
                    Background="#18181B"
                    BorderBrush="#22C55E"
                    BorderThickness="1.5"
                    Cursor="Hand"
                    ToolTip="Auto Reply to Telegram / Messenger (Name : Message)">
                <Border.Effect>
                    <DropShadowEffect Color="#22C55E" BlurRadius="10" ShadowDepth="0" Opacity="0.4"/>
                </Border.Effect>
                <TextBlock Text="&#x1F4AC;" Foreground="#4ADE80" FontSize="15" HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>

            <!-- Quick Command Toggle Icon -->
            <Border x:Name="QuickBarToggleBtn"
                    Width="36"
                    Height="36"
                    CornerRadius="18"
                    Margin="0,0,8,0"
                    Background="#18181B"
                    BorderBrush="#38BDF8"
                    BorderThickness="1.5"
                    Cursor="Hand"
                    ToolTip="Quick Command (type or speak without opening full chat)">
                <Border.Effect>
                    <DropShadowEffect Color="#38BDF8" BlurRadius="10" ShadowDepth="0" Opacity="0.4"/>
                </Border.Effect>
                <TextBlock Text="&#x2318;" Foreground="#38BDF8" FontSize="16" FontWeight="Bold" HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>

            <Border x:Name="FloatingBubble"
                    Width="56"
                    Height="56"
                    CornerRadius="28"
                    Background="#18181B"
                    BorderBrush="#3B82F6"
                    BorderThickness="2"
                    Cursor="Hand"
                    ToolTip="Click to open Alisha - Drag to move - Right-click for menu">
                <Border.Effect>
                    <DropShadowEffect Color="#3B82F6" BlurRadius="14" ShadowDepth="0" Opacity="0.45"/>
                </Border.Effect>
                <Border.ContextMenu>
                    <ContextMenu>
                        <MenuItem x:Name="MenuToggle" Header="Open / Hide Alisha"/>
                        <MenuItem x:Name="MenuAgent" Header="24h Auto Agent"/>
                        <MenuItem x:Name="MenuSettings" Header="Customize Settings"/>
                        <MenuItem x:Name="MenuDocs" Header="Project Code Report / Docs"/>
                        <MenuItem x:Name="MenuUsb" Header="Read Connected USB Data"/>
                        <MenuItem x:Name="MenuHologram" Header="Hide / Show Hologram"/>
                        <MenuItem x:Name="MenuDuplicate" Header="Duplicate Alisha"/>
                        <MenuItem x:Name="MenuVoice" Header="Voice Command"/>
                        <Separator/>
                        <MenuItem x:Name="MenuExit" Header="Exit Alisha"/>
                    </ContextMenu>
                </Border.ContextMenu>
                <Grid>
                    <Image Source="D:\html\floating-assistant\alisha-logo.png"
                           Stretch="UniformToFill"
                           RenderOptions.BitmapScalingMode="HighQuality"
                           Width="52"
                           Height="52"/>
                </Grid>
            </Border>
        </StackPanel>
    </Grid>
</Window>
"@

$reader = New-Object System.Xml.XmlNodeReader $xaml
$window = [Windows.Markup.XamlReader]::Load($reader)

# Grab controls
$ChatPanel        = $window.FindName("ChatPanel")
$ChatHeaderBorder = $window.FindName("ChatHeaderBorder")
$ChatInputBorder  = $window.FindName("ChatInputBorder")
$ResizeTop        = $window.FindName("ResizeTop")
$ResizeLeft     = $window.FindName("ResizeLeft")
$ResizeRight    = $window.FindName("ResizeRight")
$ResizeTopLeft  = $window.FindName("ResizeTopLeft")
$ResizeTopRight = $window.FindName("ResizeTopRight")
$HologramPanel  = $window.FindName("HologramPanel")
$HoloSpeechBubble = $window.FindName("HoloSpeechBubble")
$HoloSpeechText   = $window.FindName("HoloSpeechText")
$HoloFloatTransform = $window.FindName("HoloFloatTransform")
$HoloSwayTransform  = $window.FindName("HoloSwayTransform")
$HoloScaleTransform = $window.FindName("HoloScaleTransform")
$HoloDriftTransform = $window.FindName("HoloDriftTransform")
$HoloBodyCanvas = $window.FindName("HoloBodyCanvas")
$HoloImage      = $window.FindName("HoloImage")
$HoloStickerBadge = $window.FindName("HoloStickerBadge")
$FloatingBubble    = $window.FindName("FloatingBubble")
$QuickBar          = $window.FindName("QuickBar")
$QuickBarToggleBtn = $window.FindName("QuickBarToggleBtn")
$QuickInputBox     = $window.FindName("QuickInputBox")
$QuickMicBtn       = $window.FindName("QuickMicBtn")
$QuickSendBtn      = $window.FindName("QuickSendBtn")
$MessagesStack   = $window.FindName("MessagesStack")
$ChatScroll         = $window.FindName("ChatScroll")
$ChatAgentCombo     = $window.FindName("ChatAgentCombo")
$ChatNextAgentBtn   = $window.FindName("ChatNextAgentBtn")
$ChatApproveBtn     = $window.FindName("ChatApproveBtn")
$ChatManageAgentBtn = $window.FindName("ChatManageAgentBtn")
$SubAgentBarGrid    = $window.FindName("SubAgentBarGrid")
$HideSubAgentBtn    = $window.FindName("HideSubAgentBtn")
$ShowSubAgentBtn    = $window.FindName("ShowSubAgentBtn")
$SettingsOverlay = $window.FindName("SettingsOverlay")
$SettingsStack   = $window.FindName("SettingsStack")
$SettingsBackBtn = $window.FindName("SettingsBackBtn")
$AgentOverlay    = $window.FindName("AgentOverlay")
$AgentStack      = $window.FindName("AgentStack")
$AgentBackBtn    = $window.FindName("AgentBackBtn")
$AgentHeaderTitle = $window.FindName("AgentHeaderTitle")
$AgentBadgeText   = $window.FindName("AgentBadgeText")
$HeaderTitleText  = $window.FindName("HeaderTitleText")
$InputBox       = $window.FindName("InputBox")
$AttachBtn      = $window.FindName("AttachBtn")
$MicBtn         = $window.FindName("MicBtn")
$SendBtn        = $window.FindName("SendBtn")
$QuickAttachBtn    = $window.FindName("QuickAttachBtn")
$FloatMediaCard       = $window.FindName("FloatingMediaCard")
$FloatingMediaToggleBtn = $window.FindName("FloatingMediaToggleBtn")
$FloatMediaCloseBtn   = $window.FindName("FloatMediaCloseBtn")
$FloatMediaTitle      = $window.FindName("FloatMediaTitle")
$FloatMediaChannel    = $window.FindName("FloatMediaChannel")
$FloatMediaThumb       = $window.FindName("FloatMediaThumb")
$FloatMediaThumbBorder = $window.FindName("FloatMediaThumbBorder")
$FloatLiveVdoBtn       = $window.FindName("FloatLiveVdoBtn")
$FloatFullScrBtn       = $window.FindName("FloatFullScrBtn")
$FloatMediaProgress    = $window.FindName("FloatMediaProgress")
$FloatMediaDot        = $window.FindName("FloatMediaDot")
$FloatTimeCur         = $window.FindName("FloatTimeCur")
$FloatTimeEnd         = $window.FindName("FloatTimeEnd")
$FloatPrevBtn         = $window.FindName("FloatPrevBtn")
$FloatPlayBtn         = $window.FindName("FloatPlayBtn")
$FloatNextBtn         = $window.FindName("FloatNextBtn")
$FloatVolDnBtn        = $window.FindName("FloatVolDnBtn")
$FloatMuteBtn         = $window.FindName("FloatMuteBtn")
$FloatVolUpBtn        = $window.FindName("FloatVolUpBtn")
$AutoReplyPanel       = $window.FindName("AutoReplyPanel")
$AutoReplyToggleBtn= $window.FindName("AutoReplyToggleBtn")
$AutoAppCombo      = $window.FindName("AutoAppCombo")
$AutoNameBox        = $window.FindName("AutoNameBox")
$RefreshContactsBtn = $window.FindName("RefreshContactsBtn")
$AutoMsgBox         = $window.FindName("AutoMsgBox")
$AutoSendBtn       = $window.FindName("AutoSendBtn")
$CopyBtn        = $window.FindName("CopyBtn")
$AgentBtn       = $window.FindName("AgentBtn")
$DocsBtn        = $window.FindName("DocsBtn")
$UsbScanBtn     = $window.FindName("UsbScanBtn")
$TgReplyBtn     = $window.FindName("TgReplyBtn")
$ClearBtn       = $window.FindName("ClearBtn")
$SettingsBtn    = $window.FindName("SettingsBtn")
$ClosePanelBtn  = $window.FindName("ClosePanelBtn")
$StatusText     = $window.FindName("StatusText")
$MenuToggle     = $window.FindName("MenuToggle")
$MenuAgent      = $window.FindName("MenuAgent")
$MenuSettings   = $window.FindName("MenuSettings")
$MenuDocs       = $window.FindName("MenuDocs")
$MenuUsb        = $window.FindName("MenuUsb")
$MenuHologram   = $window.FindName("MenuHologram")
$MenuDuplicate  = $window.FindName("MenuDuplicate")
$MenuVoice      = $window.FindName("MenuVoice")
$MenuExit       = $window.FindName("MenuExit")

# Position bottom-right on primary screen (offset slightly if duplicated)
$workArea = [System.Windows.SystemParameters]::WorkArea
if ($script:IsDuplicate) {
    $window.Left = [Math]::Max($workArea.Left + 20, $workArea.Right - 220)
    $window.Top  = [Math]::Max($workArea.Top + 20, $workArea.Bottom - 160)
} else {
    $window.Left = $workArea.Right - 90
    $window.Top  = $workArea.Bottom - 90
}

# Helper to format inline Markdown (**bold** and `code`) into crisp WPF Runs
function Add-MarkdownInlineRuns {
    param([System.Windows.Documents.Paragraph]$Paragraph, [string]$LineText)
    $pattern = '(\*\*[^*]+\*\*|`[^`]+`)'
    $parts = [regex]::Split($LineText, $pattern)
    $codeFg = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#7DD3FC")
    $codeBg = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#1E293B")
    $boldFg = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#FFFFFF")
    foreach ($pt in $parts) {
        if ([string]::IsNullOrEmpty($pt)) { continue }
        if ($pt.StartsWith("**") -and $pt.EndsWith("**") -and $pt.Length -gt 4) {
            $run = New-Object System.Windows.Documents.Run($pt.Substring(2, $pt.Length - 4))
            $run.FontWeight = "SemiBold"
            $run.Foreground = $boldFg
            $null = $Paragraph.Inlines.Add($run)
        } elseif ($pt.StartsWith([string][char]96) -and $pt.EndsWith([string][char]96) -and $pt.Length -gt 2) {
            $run = New-Object System.Windows.Documents.Run(" " + $pt.Substring(1, $pt.Length - 2) + " ")
            $run.FontFamily = New-Object System.Windows.Media.FontFamily("Consolas")
            $run.FontSize = 11.5
            $run.Foreground = $codeFg
            $run.Background = $codeBg
            $null = $Paragraph.Inlines.Add($run)
        } else {
            $null = $Paragraph.Inlines.Add((New-Object System.Windows.Documents.Run($pt)))
        }
    }
}

# Helper to add clean, modern chat bubble to UI (with fluid width & rich Markdown rendering)
function Add-ChatMessage {
    param([string]$Sender, [string]$Text, [bool]$IsUser = $false)

    $bc = [System.Windows.Media.BrushConverter]::new()
    $border = New-Object System.Windows.Controls.Border
    $border.CornerRadius = New-Object System.Windows.CornerRadius(12)
    $border.Padding = New-Object System.Windows.Thickness(13, 10, 13, 10)
    $border.Margin = New-Object System.Windows.Thickness(0, 0, 0, 10)

    if ($IsUser) {
        $border.Background = $bc.ConvertFromString("#2563EB")
        $border.HorizontalAlignment = "Right"
        $border.Margin = New-Object System.Windows.Thickness(48, 0, 0, 10)
    } else {
        $border.Background = $bc.ConvertFromString("#1E1E24")
        $border.BorderBrush = $bc.ConvertFromString("#2F2F3A")
        $border.BorderThickness = New-Object System.Windows.Thickness(1)
        $border.HorizontalAlignment = "Stretch"
        $border.Margin = New-Object System.Windows.Thickness(0, 0, 0, 10)
    }

    $stack = New-Object System.Windows.Controls.StackPanel

    # Clean, modern message header row (Sender label + subtle Copy action)
    $hdrRow = New-Object System.Windows.Controls.Grid
    $hdrRow.Margin = New-Object System.Windows.Thickness(0, 0, 0, 5)
    $hc1 = New-Object System.Windows.Controls.ColumnDefinition; $hc1.Width = New-Object System.Windows.GridLength(1, [System.Windows.GridUnitType]::Star)
    $hc2 = New-Object System.Windows.Controls.ColumnDefinition; $hc2.Width = [System.Windows.GridLength]::Auto
    $null = $hdrRow.ColumnDefinitions.Add($hc1)
    $null = $hdrRow.ColumnDefinitions.Add($hc2)

    $senderLbl = New-Object System.Windows.Controls.TextBlock
    $dispSender = if ($IsUser) { "You" } elseif ($Sender -eq "Alisha") { $script:AgentName } elseif ($Sender -eq "Alisha Security") { "$($script:AgentName) Security" } else { $Sender }
    $senderLbl.Text = $dispSender
    $senderLbl.FontSize = 10.5
    $senderLbl.FontWeight = "SemiBold"
    $senderLbl.Foreground = if ($IsUser) { $bc.ConvertFromString("#DBEAFE") } else { $bc.ConvertFromString("#A78BFA") }
    $senderLbl.VerticalAlignment = "Center"
    [System.Windows.Controls.Grid]::SetColumn($senderLbl, 0)
    $null = $hdrRow.Children.Add($senderLbl)

    $copyMsgBtn = New-Object System.Windows.Controls.Button
    $copyMsgBtn.Content = "Copy"
    $copyMsgBtn.HorizontalAlignment = "Right"
    $copyMsgBtn.Background = [System.Windows.Media.Brushes]::Transparent
    $copyMsgBtn.Foreground = if ($IsUser) { $bc.ConvertFromString("#BFDBFE") } else { $bc.ConvertFromString("#71717A") }
    $copyMsgBtn.BorderThickness = New-Object System.Windows.Thickness(0)
    $copyMsgBtn.Padding = New-Object System.Windows.Thickness(4, 0, 0, 0)
    $copyMsgBtn.FontSize = 10
    $copyMsgBtn.Cursor = "Hand"
    $copyMsgBtn.Add_Click({
        [System.Windows.Clipboard]::SetText($Text)
        $StatusText.Text = "  -  Copied!"
    }.GetNewClosure())
    [System.Windows.Controls.Grid]::SetColumn($copyMsgBtn, 1)
    $null = $hdrRow.Children.Add($copyMsgBtn)
    $null = $stack.Children.Add($hdrRow)

    if ($IsUser) {
        $tb = New-Object System.Windows.Controls.TextBox
        $tb.Text = $Text
        $tb.IsReadOnly = $true
        $tb.TextWrapping = "Wrap"
        $tb.Background = [System.Windows.Media.Brushes]::Transparent
        $tb.BorderThickness = New-Object System.Windows.Thickness(0)
        $tb.Foreground = $bc.ConvertFromString("#F8FAFC")
        $tb.FontSize = 12.5
        $tb.FontFamily = New-Object System.Windows.Media.FontFamily("Segoe UI")
        $null = $stack.Children.Add($tb)
    } else {
        $lines = @($Text -split "\r?\n")
        $inCode = $false
        $codeBuf = [System.Collections.ArrayList]::new()
        $doc = $null
        $fgMain = $bc.ConvertFromString("#E4E4E7")
        $fgHead = $bc.ConvertFromString("#C4B5FD")
        $fgSub  = $bc.ConvertFromString("#7DD3FC")

        foreach ($rawLine in $lines) {
            if ($rawLine -match '^\s*```') {
                if ($inCode) {
                    $codeBorder = New-Object System.Windows.Controls.Border
                    $codeBorder.Background = $bc.ConvertFromString("#0F172A")
                    $codeBorder.BorderBrush = $bc.ConvertFromString("#334155")
                    $codeBorder.BorderThickness = New-Object System.Windows.Thickness(1)
                    $codeBorder.CornerRadius = New-Object System.Windows.CornerRadius(8)
                    $codeBorder.Padding = New-Object System.Windows.Thickness(10, 7, 10, 7)
                    $codeBorder.Margin = New-Object System.Windows.Thickness(0, 4, 0, 6)
                    $cBox = New-Object System.Windows.Controls.TextBox
                    $cBox.Text = ($codeBuf -join "`n")
                    $cBox.IsReadOnly = $true
                    $cBox.TextWrapping = "Wrap"
                    $cBox.Background = [System.Windows.Media.Brushes]::Transparent
                    $cBox.BorderThickness = New-Object System.Windows.Thickness(0)
                    $cBox.Foreground = $bc.ConvertFromString("#E2E8F0")
                    $cBox.FontFamily = New-Object System.Windows.Media.FontFamily("Consolas")
                    $cBox.FontSize = 11.2
                    $codeBorder.Child = $cBox
                    $null = $stack.Children.Add($codeBorder)
                    $codeBuf.Clear()
                    $inCode = $false
                } else {
                    if ($null -ne $doc) {
                        $rtb = New-Object System.Windows.Controls.RichTextBox
                        $rtb.Document = $doc
                        $rtb.IsReadOnly = $true
                        $rtb.Background = [System.Windows.Media.Brushes]::Transparent
                        $rtb.BorderThickness = New-Object System.Windows.Thickness(0)
                        $rtb.Padding = New-Object System.Windows.Thickness(0)
                        $rtb.VerticalScrollBarVisibility = "Disabled"
                        $rtb.HorizontalScrollBarVisibility = "Disabled"
                        $null = $stack.Children.Add($rtb)
                        $doc = $null
                    }
                    $inCode = $true
                }
                continue
            }
            if ($inCode) {
                $null = $codeBuf.Add($rawLine)
                continue
            }

            $trim = $rawLine.Trim()
            if ($trim -match '^\|[\s:\-\|]+\|$') { continue }
            if ([string]::IsNullOrWhiteSpace($trim)) { continue }

            if ($null -eq $doc) {
                $doc = New-Object System.Windows.Documents.FlowDocument
                $doc.PagePadding = New-Object System.Windows.Thickness(0)
                $doc.LineHeight = 19.5
                $doc.FontFamily = New-Object System.Windows.Media.FontFamily("Segoe UI")
                $doc.FontSize = 12.5
                $doc.Foreground = $fgMain
            }
            $p = New-Object System.Windows.Documents.Paragraph
            $p.Margin = New-Object System.Windows.Thickness(0, 0, 0, 4)

            if ($trim -match '^(#{1,3})\s+(.+)$') {
                $lvl = $Matches[1].Length
                $hTxt = $Matches[2].Trim()
                $p.Margin = New-Object System.Windows.Thickness(0, $(if ($doc.Blocks.Count -gt 0) { 7 } else { 0 }), 0, 3)
                $r = New-Object System.Windows.Documents.Run($hTxt)
                $r.FontWeight = "SemiBold"
                $r.FontSize = if ($lvl -eq 1) { 14 } elseif ($lvl -eq 2) { 13.2 } else { 12.6 }
                $r.Foreground = if ($lvl -le 2) { $fgHead } else { $fgSub }
                $null = $p.Inlines.Add($r)
            } elseif ($trim -match '^\|(.+)\|$') {
                $cells = @($Matches[1] -split '\|' | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne "" })
                $p.Margin = New-Object System.Windows.Thickness(4, 1, 0, 2)
                Add-MarkdownInlineRuns -Paragraph $p -LineText ($cells -join "  -  ")
            } elseif ($rawLine -match '^(\s*)[\*\-]\s+(.+)$') {
                $indent = [Math]::Min(24, ($Matches[1].Length * 5) + 10)
                $p.Margin = New-Object System.Windows.Thickness($indent, 0, 0, 3)
                $bRun = New-Object System.Windows.Documents.Run("- ")
                $bRun.Foreground = $fgSub
                $null = $p.Inlines.Add($bRun)
                Add-MarkdownInlineRuns -Paragraph $p -LineText $Matches[2]
            } else {
                Add-MarkdownInlineRuns -Paragraph $p -LineText $trim
            }
            $null = $doc.Blocks.Add($p)
        }
        if ($null -ne $doc) {
            $rtb = New-Object System.Windows.Controls.RichTextBox
            $rtb.Document = $doc
            $rtb.IsReadOnly = $true
            $rtb.Background = [System.Windows.Media.Brushes]::Transparent
            $rtb.BorderThickness = New-Object System.Windows.Thickness(0)
            $rtb.Padding = New-Object System.Windows.Thickness(0)
            $rtb.VerticalScrollBarVisibility = "Disabled"
            $rtb.HorizontalScrollBarVisibility = "Disabled"
            $null = $stack.Children.Add($rtb)
            $doc = $null
        }
        if ($inCode -and $codeBuf.Count -gt 0) {
            $cBox = New-Object System.Windows.Controls.TextBox
            $cBox.Text = ($codeBuf -join "`n")
            $cBox.IsReadOnly = $true
            $cBox.TextWrapping = "Wrap"
            $cBox.Background = [System.Windows.Media.Brushes]::Transparent
            $cBox.BorderThickness = New-Object System.Windows.Thickness(0)
            $cBox.Foreground = $bc.ConvertFromString("#E2E8F0")
            $cBox.FontFamily = New-Object System.Windows.Media.FontFamily("Consolas")
            $cBox.FontSize = 11.2
            $null = $stack.Children.Add($cBox)
        }
    }

    $border.Child = $stack
    $null = $MessagesStack.Children.Add($border)
    $ChatScroll.ScrollToEnd()
}

function Send-AutoReplyToApp {
    param([string]$AppName, [string]$Recipient, [string]$MessageText)

    $appLow = $AppName.Trim().ToLower()
    $prevHwnd = [Win32WindowHelper]::GetForegroundWindow()

    if ($appLow -eq "messenger") {
        $proc = Get-Process -Name "Messenger" -ErrorAction SilentlyContinue |
                Where-Object { $_.MainWindowHandle -ne [IntPtr]::Zero } |
                Select-Object -First 1
        if ($null -eq $proc) {
            $proc = Get-Process -Name "chrome" -ErrorAction SilentlyContinue |
                    Where-Object { $_.MainWindowHandle -ne [IntPtr]::Zero -and $_.MainWindowTitle -match 'Messenger|Facebook' } |
                    Select-Object -First 1
        }
        if ($null -eq $proc) {
            return @{ ok = $false; reason = "Messenger is not open. Open Messenger or Messenger in Chrome first." }
        }

        try {
            $hwnd = $proc.MainWindowHandle
            if ([Win32WindowHelper]::IsIconic($hwnd)) { [Win32WindowHelper]::ShowWindow($hwnd, 9) | Out-Null }
            [Win32WindowHelper]::SetForegroundWindow($hwnd) | Out-Null
            Start-Sleep -Milliseconds 300

            if (-not [string]::IsNullOrWhiteSpace($Recipient)) {
                [System.Windows.Clipboard]::SetText($Recipient.Trim())
                [System.Windows.Forms.SendKeys]::SendWait("^k")
                Start-Sleep -Milliseconds 250
                [System.Windows.Forms.SendKeys]::SendWait("^v")
                Start-Sleep -Milliseconds 500
                [System.Windows.Forms.SendKeys]::SendWait("{DOWN}")
                Start-Sleep -Milliseconds 120
                [System.Windows.Forms.SendKeys]::SendWait("{ENTER}")
                Start-Sleep -Milliseconds 350
            }

            [System.Windows.Clipboard]::SetText($MessageText)
            [System.Windows.Forms.SendKeys]::SendWait("^v")
            Start-Sleep -Milliseconds 120
            [System.Windows.Forms.SendKeys]::SendWait("{ENTER}")
            Start-Sleep -Milliseconds 180

            if ($prevHwnd -ne [IntPtr]::Zero) { [Win32WindowHelper]::SetForegroundWindow($prevHwnd) | Out-Null }
            return @{ ok = $true }
        } catch {
            return @{ ok = $false; reason = $_.Exception.Message }
        }
    } else {
        # Telegram Desktop (100% background via UI Automation - NO screen switching!)
        $tgProc = Get-Process -Name "Telegram" -ErrorAction SilentlyContinue |
                  Where-Object { $_.MainWindowHandle -ne [IntPtr]::Zero } |
                  Select-Object -First 1
        if ($null -eq $tgProc) {
            $tgExe = Join-Path $env:APPDATA "Telegram Desktop\Telegram.exe"
            if (Test-Path -LiteralPath $tgExe) {
                Start-Process $tgExe -WindowStyle Minimized
            } else {
                $null = Start-RequestedApp -AppName "telegram"
            }
            for ($w = 0; $w -lt 32; $w++) {
                Start-Sleep -Milliseconds 250
                $tgProc = Get-Process -Name "Telegram" -ErrorAction SilentlyContinue |
                          Where-Object { $_.MainWindowHandle -ne [IntPtr]::Zero } |
                          Select-Object -First 1
                if ($null -ne $tgProc) { break }
            }
            if ($null -ne $tgProc) {
                Start-Sleep -Milliseconds 600
                [Win32WindowHelper]::ShowWindow($tgProc.MainWindowHandle, 6) | Out-Null
            }
        }
        if ($null -eq $tgProc) {
            return @{ ok = $false; reason = "Could not start Telegram Desktop." }
        }

        try {
            $hwnd = $tgProc.MainWindowHandle
            $root = [System.Windows.Automation.AutomationElement]::FromHandle($hwnd)

            # 1. Select recipient chat in background without focusing window
            if (-not [string]::IsNullOrWhiteSpace($Recipient)) {
                $targetName = $Recipient.Trim()
                $winLeft = $root.Current.BoundingRectangle.Left
                $listItems = $root.FindAll(
                    [System.Windows.Automation.TreeScope]::Descendants,
                    (New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::ControlTypeProperty, [System.Windows.Automation.ControlType]::ListItem))
                )
                $matchedItem = $null
                foreach ($li in $listItems) {
                    $rect = $li.Current.BoundingRectangle
                    $relX = $rect.Left - $winLeft
                    if ($relX -gt 55 -and $relX -lt 130 -and $rect.Width -gt 150) {
                        $firstLine = ($li.Current.Name -split "`r?`n")[0].Trim()
                        if ($firstLine -match '^(Group|Channel|Bot),\s*') { continue }
                        $person = if ($firstLine -match '^Saved Messages,') { "Saved Messages" } else { ($firstLine -split ',', 2)[0].Trim() }
                        if ($person -ieq $targetName -or $person -like "*$targetName*") {
                            $matchedItem = $li
                            break
                        }
                    }
                }

                # If not in visible list, type into Telegram Search box in background (works for ANY Telegram user)
                $searchBoxUsed = $null
                if ($null -eq $matchedItem) {
                    $edits = $root.FindAll([System.Windows.Automation.TreeScope]::Descendants, (New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::ControlTypeProperty, [System.Windows.Automation.ControlType]::Edit)))
                    $searchBox = $edits | Where-Object { $_.Current.Name -eq "Search" } | Select-Object -Last 1
                    if ($null -ne $searchBox) {
                        $searchBoxUsed = $searchBox
                        $vp = $searchBox.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern)
                        $vp.SetValue($targetName)
                        Start-Sleep -Milliseconds 650
                        $listItems = $root.FindAll(
                            [System.Windows.Automation.TreeScope]::Descendants,
                            (New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::ControlTypeProperty, [System.Windows.Automation.ControlType]::ListItem))
                        )
                        foreach ($li in $listItems) {
                            $rect = $li.Current.BoundingRectangle
                            $relX = $rect.Left - $winLeft
                            if ($relX -gt 55 -and $relX -lt 130 -and $rect.Width -gt 150) {
                                $firstLine = ($li.Current.Name -split "`r?`n")[0].Trim()
                                $person = ($firstLine -replace '^(Group|Channel|Bot),\s*', '' -split ',', 2)[0].Trim()
                                if ($person -ieq $targetName -or $person -like "*$targetName*") { $matchedItem = $li; break }
                            }
                        }
                    }
                }

                if ($null -ne $matchedItem) {
                    try {
                        $inv = $matchedItem.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern)
                        $inv.Invoke()
                    } catch {
                        $sel = $matchedItem.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern)
                        $sel.Select()
                    }
                    Start-Sleep -Milliseconds 250
                } else {
                    if ($null -ne $searchBoxUsed) {
                        try { ($searchBoxUsed.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern)).SetValue("") } catch {}
                    }
                    return @{ ok = $false; reason = "Could not find Telegram user '$targetName'." }
                }

                if ($null -ne $searchBoxUsed) {
                    try { ($searchBoxUsed.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern)).SetValue("") } catch {}
                }
            }

            # 2. Set message text in background using ValuePattern on the inner input box
            $edits = $root.FindAll([System.Windows.Automation.TreeScope]::Descendants, (New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::ControlTypeProperty, [System.Windows.Automation.ControlType]::Edit)))
            $msgBox = $edits | Where-Object { $_.Current.Name -match 'Write a message' } | Select-Object -Last 1
            if ($null -eq $msgBox) {
                return @{ ok = $false; reason = "Could not find Telegram message box." }
            }
            $msgVp = $msgBox.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern)
            $msgVp.SetValue($MessageText)
            Start-Sleep -Milliseconds 220

            # 3. Click Send button in background (or fallback to PostMessage Enter)
            $btns = $root.FindAll([System.Windows.Automation.TreeScope]::Descendants, (New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::ControlTypeProperty, [System.Windows.Automation.ControlType]::Button)))
            $sendBtn = $btns | Where-Object { $_.Current.Name -eq "Send" } | Select-Object -First 1
            if ($null -ne $sendBtn) {
                $sendInv = $sendBtn.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern)
                $sendInv.Invoke()
            } else {
                # WM_KEYDOWN / WM_KEYUP VK_RETURN (0x0D) directly to Telegram HWND
                [Win32WindowHelper]::PostMessage($hwnd, 0x0100, [IntPtr]0x0D, [IntPtr]::Zero) | Out-Null
                [Win32WindowHelper]::PostMessage($hwnd, 0x0101, [IntPtr]0x0D, [IntPtr]::Zero) | Out-Null
            }

            return @{ ok = $true }
        } catch {
            return @{ ok = $false; reason = $_.Exception.Message }
        }
    }
}

# --- Telegram Permission & Send Helper ---
function Send-ToTelegramDesktop {
    param([string]$MessageText)
    $tgProc = Get-Process -Name "Telegram" -ErrorAction SilentlyContinue |
              Where-Object { $_.MainWindowHandle -ne [IntPtr]::Zero } |
              Select-Object -First 1
    if ($null -eq $tgProc) {
        [System.Windows.Clipboard]::SetText($MessageText)
        return @{ ok = $false; reason = "Telegram Desktop is not open. Message copied to clipboard." }
    }

    try {
        [System.Windows.Clipboard]::SetText($MessageText)
        $hwnd = $tgProc.MainWindowHandle
        if ([Win32WindowHelper]::IsIconic($hwnd)) {
            [Win32WindowHelper]::ShowWindow($hwnd, 9) | Out-Null
        }
        [Win32WindowHelper]::SetForegroundWindow($hwnd) | Out-Null
        Start-Sleep -Milliseconds 300
        [System.Windows.Forms.SendKeys]::SendWait("^v")
        Start-Sleep -Milliseconds 120
        [System.Windows.Forms.SendKeys]::SendWait("{ENTER}")
        return @{ ok = $true; target = $tgProc.MainWindowTitle }
    } catch {
        return @{ ok = $false; reason = $_.Exception.Message }
    }
}

function Add-TelegramApprovalCard {
    param([string]$DraftText)

    $tgProc = Get-Process -Name "Telegram" -ErrorAction SilentlyContinue |
              Where-Object { $_.MainWindowHandle -ne [IntPtr]::Zero } |
              Select-Object -First 1
    $targetLabel = if ($tgProc -and -not [string]::IsNullOrWhiteSpace($tgProc.MainWindowTitle)) {
        "Permission Required - Send to Telegram (" + $tgProc.MainWindowTitle + "):"
    } else {
        "Permission Required - Send to Telegram:"
    }

    $card = New-Object System.Windows.Controls.Border
    $card.CornerRadius = New-Object System.Windows.CornerRadius(10)
    $card.Padding = New-Object System.Windows.Thickness(10)
    $card.Margin = New-Object System.Windows.Thickness(0, 0, 0, 8)
    $card.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#1E293B")
    $card.BorderBrush = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#F59E0B")
    $card.BorderThickness = New-Object System.Windows.Thickness(1)

    $panel = New-Object System.Windows.Controls.StackPanel

    $lbl = New-Object System.Windows.Controls.TextBlock
    $lbl.Text = $targetLabel
    $lbl.Foreground = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#FBBF24")
    $lbl.FontSize = 11.5
    $lbl.FontWeight = "SemiBold"
    $lbl.TextWrapping = "Wrap"
    $lbl.Margin = New-Object System.Windows.Thickness(0, 0, 0, 6)
    $null = $panel.Children.Add($lbl)

    $draftBox = New-Object System.Windows.Controls.TextBox
    $draftBox.Text = $DraftText
    $draftBox.TextWrapping = "Wrap"
    $draftBox.AcceptsReturn = $true
    $draftBox.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#0F172A")
    $draftBox.Foreground = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#F8FAFC")
    $draftBox.BorderBrush = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#334155")
    $draftBox.BorderThickness = New-Object System.Windows.Thickness(1)
    $draftBox.Padding = New-Object System.Windows.Thickness(8, 6, 8, 6)
    $draftBox.FontSize = 12.5
    $draftBox.Margin = New-Object System.Windows.Thickness(0, 0, 0, 8)
    $null = $panel.Children.Add($draftBox)

    $btnRow = New-Object System.Windows.Controls.StackPanel
    $btnRow.Orientation = "Horizontal"
    $btnRow.HorizontalAlignment = "Right"

    $approveBtn = New-Object System.Windows.Controls.Button
    $approveBtn.Content = "Approve & Send"
    $approveBtn.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#16A34A")
    $approveBtn.Foreground = [System.Windows.Media.Brushes]::White
    $approveBtn.BorderThickness = New-Object System.Windows.Thickness(0)
    $approveBtn.Padding = New-Object System.Windows.Thickness(10, 5, 10, 5)
    $approveBtn.Margin = New-Object System.Windows.Thickness(0, 0, 6, 0)
    $approveBtn.FontSize = 11.5
    $approveBtn.Cursor = "Hand"

    $cancelBtn = New-Object System.Windows.Controls.Button
    $cancelBtn.Content = "Cancel"
    $cancelBtn.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#3F3F46")
    $cancelBtn.Foreground = [System.Windows.Media.Brushes]::White
    $cancelBtn.BorderThickness = New-Object System.Windows.Thickness(0)
    $cancelBtn.Padding = New-Object System.Windows.Thickness(10, 5, 10, 5)
    $cancelBtn.FontSize = 11.5
    $cancelBtn.Cursor = "Hand"

    $approveBtn.Add_Click({
        $textToSend = $draftBox.Text.Trim()
        if ([string]::IsNullOrWhiteSpace($textToSend)) { return }
        $approveBtn.IsEnabled = $false
        $cancelBtn.IsEnabled = $false
        $draftBox.IsReadOnly = $true

        $res = Send-ToTelegramDesktop -MessageText $textToSend
        if ($res.ok) {
            $lbl.Text = "Approved & Sent to Telegram"
            $lbl.Foreground = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#4ADE80")
            $card.BorderBrush = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#16A34A")
            $StatusText.Text = "  -  Sent to Telegram!"
        } else {
            $lbl.Text = "Send failed: " + $res.reason
            $lbl.Foreground = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#F87171")
            $StatusText.Text = "  -  Telegram error"
        }
    }.GetNewClosure())

    $cancelBtn.Add_Click({
        $approveBtn.IsEnabled = $false
        $cancelBtn.IsEnabled = $false
        $draftBox.IsReadOnly = $true
        $lbl.Text = "Cancelled (not sent)"
        $lbl.Foreground = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#94A3B8")
        $card.BorderBrush = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#475569")
        $StatusText.Text = "  -  Cancelled"
    }.GetNewClosure())

    $null = $btnRow.Children.Add($approveBtn)
    $null = $btnRow.Children.Add($cancelBtn)
    $null = $panel.Children.Add($btnRow)

    $card.Child = $panel
    $null = $MessagesStack.Children.Add($card)
    if ($null -ne $autoPickedItem) {
        Add-MediaPlayerCard -Title $autoPickedItem.Title -Channel $autoPickedItem.Channel -VideoId $autoPickedItem.Id
    }
    $ChatScroll.ScrollToEnd()
}

# --- AI Image & Animated Video Generator Helper ---
function Add-GeneratedMediaCard {
    param([string]$MediaType, [string]$PromptText)

    $downloadsDir = Join-Path $env:USERPROFILE "Downloads"
    if (-not (Test-Path -LiteralPath $downloadsDir)) {
        $null = New-Item -ItemType Directory -Path $downloadsDir -Force
    }
    $stamp = (Get-Date).ToString("yyyyMMdd_HHmmss")
    $encoded = [Uri]::EscapeDataString($PromptText.Trim())

    $card = New-Object System.Windows.Controls.Border
    $card.CornerRadius = New-Object System.Windows.CornerRadius(10)
    $card.Padding = New-Object System.Windows.Thickness(10)
    $card.Margin = New-Object System.Windows.Thickness(0, 0, 0, 8)
    $card.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#18181B")
    $card.BorderBrush = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#EC4899")
    $card.BorderThickness = New-Object System.Windows.Thickness(1)

    $panel = New-Object System.Windows.Controls.StackPanel
    $lbl = New-Object System.Windows.Controls.TextBlock
    $lbl.Foreground = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#F9A8D4")
    $lbl.FontSize = 11.5
    $lbl.FontWeight = "SemiBold"
    $lbl.TextWrapping = "Wrap"
    $lbl.Margin = New-Object System.Windows.Thickness(0, 0, 0, 6)
    $null = $panel.Children.Add($lbl)

    try {
        $wc = New-Object System.Net.WebClient
        $wc.Headers.Add("User-Agent", "Mozilla/5.0")

        if ($MediaType -eq "image") {
            $outPath = Join-Path $downloadsDir ("alisha_img_" + $stamp + ".png")
            $url = "https://image.pollinations.ai/prompt/" + $encoded + "?width=1024&height=1024&nologo=true"
            $wc.DownloadFile($url, $outPath)

            $lbl.Text = "Generated Image: " + $PromptText
            $img = New-Object System.Windows.Controls.Image
            $img.MaxHeight = 200
            $img.Stretch = "Uniform"
            $img.Margin = New-Object System.Windows.Thickness(0, 0, 0, 8)
            $bmp = New-Object System.Windows.Media.Imaging.BitmapImage
            $bmp.BeginInit()
            $bmp.UriSource = [Uri]::new($outPath)
            $bmp.CacheOption = [System.Windows.Media.Imaging.BitmapCacheOption]::OnLoad
            $bmp.EndInit()
            $img.Source = $bmp
            $null = $panel.Children.Add($img)
        } else {
            # Generate widescreen AI scene and animate a 20-frame Ken Burns zoom/pan GIF video
            $tmpImg = Join-Path $downloadsDir ("alisha_tmp_" + $stamp + ".png")
            $outPath = Join-Path $downloadsDir ("alisha_video_" + $stamp + ".gif")
            $url = "https://image.pollinations.ai/prompt/" + $encoded + "?width=960&height=540&nologo=true"
            $wc.DownloadFile($url, $tmpImg)

            Add-Type -AssemblyName System.Drawing
            $srcBmp = [System.Drawing.Bitmap]::FromFile($tmpImg)
            $encoder = New-Object System.Windows.Media.Imaging.GifBitmapEncoder
            $frameW = 640
            $frameH = 360
            $totalFrames = 20

            try {
                for ($i = 0; $i -lt $totalFrames; $i++) {
                    $prog = $i / [double]($totalFrames - 1)
                    $zoom = 1.0 + ($prog * 0.16)
                    $cropW = [int]($srcBmp.Width / $zoom)
                    $cropH = [int]($srcBmp.Height / $zoom)
                    $cx = [int](($srcBmp.Width - $cropW) * (0.3 + 0.4 * $prog))
                    $cy = [int](($srcBmp.Height - $cropH) * 0.5)

                    $frameBmp = New-Object System.Drawing.Bitmap($frameW, $frameH)
                    $g = [System.Drawing.Graphics]::FromImage($frameBmp)
                    $g.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
                    $g.DrawImage($srcBmp, (New-Object System.Drawing.Rectangle(0, 0, $frameW, $frameH)), (New-Object System.Drawing.Rectangle($cx, $cy, $cropW, $cropH)), [System.Drawing.GraphicsUnit]::Pixel)
                    $g.Dispose()

                    $ms = New-Object System.IO.MemoryStream
                    $frameBmp.Save($ms, [System.Drawing.Imaging.ImageFormat]::Png)
                    $ms.Position = 0
                    $decoder = [System.Windows.Media.Imaging.BitmapDecoder]::Create($ms, [System.Windows.Media.Imaging.BitmapCreateOptions]::PreservePixelFormat, [System.Windows.Media.Imaging.BitmapCacheOption]::OnLoad)
                    $encoder.Frames.Add($decoder.Frames[0])
                    $ms.Dispose()
                    $frameBmp.Dispose()
                }

                $fs = [System.IO.File]::Create($outPath)
                $encoder.Save($fs)
                $fs.Close()
            } finally {
                $srcBmp.Dispose()
                if (Test-Path -LiteralPath $tmpImg) { Remove-Item -LiteralPath $tmpImg -Force -ErrorAction SilentlyContinue }
            }

            $lbl.Text = "Generated Animated Video (GIF): " + $PromptText
        }

        $btnRow = New-Object System.Windows.Controls.StackPanel
        $btnRow.Orientation = "Horizontal"
        $btnRow.HorizontalAlignment = "Right"

        $openBtn = New-Object System.Windows.Controls.Button
        $openBtn.Content = if ($MediaType -eq "image") { "Open Image" } else { "Open Video" }
        $openBtn.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#DB2777")
        $openBtn.Foreground = [System.Windows.Media.Brushes]::White
        $openBtn.BorderThickness = New-Object System.Windows.Thickness(0)
        $openBtn.Padding = New-Object System.Windows.Thickness(10, 5, 10, 5)
        $openBtn.Margin = New-Object System.Windows.Thickness(0, 0, 6, 0)
        $openBtn.FontSize = 11.5
        $openBtn.Cursor = "Hand"
        $openBtn.Add_Click({ Start-Process $outPath }.GetNewClosure())

        $dlBtn = New-Object System.Windows.Controls.Button
        $dlBtn.Content = "Open Downloads"
        $dlBtn.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#3F3F46")
        $dlBtn.Foreground = [System.Windows.Media.Brushes]::White
        $dlBtn.BorderThickness = New-Object System.Windows.Thickness(0)
        $dlBtn.Padding = New-Object System.Windows.Thickness(10, 5, 10, 5)
        $dlBtn.FontSize = 11.5
        $dlBtn.Cursor = "Hand"
        $dlBtn.Add_Click({ Start-Process "explorer.exe" -ArgumentList $downloadsDir }.GetNewClosure())

        $null = $btnRow.Children.Add($openBtn)
        $null = $btnRow.Children.Add($dlBtn)
        $null = $panel.Children.Add($btnRow)
    } catch {
        $lbl.Text = "Media generation failed: " + $_.Exception.Message
        $lbl.Foreground = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#F87171")
    }

    $card.Child = $panel
    $null = $MessagesStack.Children.Add($card)
    if ($null -ne $autoPickedItem) {
        Add-MediaPlayerCard -Title $autoPickedItem.Title -Channel $autoPickedItem.Channel -VideoId $autoPickedItem.Id
    }
    $ChatScroll.ScrollToEnd()
}

# --- Project Coding, Report & Documentation Module (Auto-catch D:\html\floating-assistant) ---
$script:DefaultProjectPath = "D:\html\floating-assistant"

function Get-ProjectDeepContext {
    param(
        [string]$FolderPath = "",
        [int]$MaxFiles = 400,
        [int]$MaxCodeChars = 11000
    )
    $target = if ([string]::IsNullOrWhiteSpace($FolderPath)) { $script:DefaultProjectPath } else { $FolderPath.Trim().Trim('"') }
    if (-not (Test-Path -LiteralPath $target -PathType Container)) {
        return [PSCustomObject]@{ Ok = $false; Error = "Project folder not found: $target"; Path = $target }
    }

    $skipDirs = @(".git", "node_modules", "__pycache__", ".venv", "venv", "dist", "build", "bin", "obj", ".next", ".cache", ".vs", ".idea")
    $codeExts = @(".ps1",".psm1",".js",".mjs",".ts",".tsx",".jsx",".py",".html",".htm",".css",".scss",".json",".xml",".yaml",".yml",".sql",".cs",".java",".cpp",".c",".h",".php",".rb",".go",".rs",".bat",".cmd",".vbs",".sh",".md",".txt",".ini",".cfg",".toml",".env")

    $allFiles = [System.Collections.ArrayList]::new()
    $dirQueue = [System.Collections.Generic.Queue[string]]::new()
    $dirQueue.Enqueue($target)
    $folderCount = 0

    while ($dirQueue.Count -gt 0 -and $allFiles.Count -lt $MaxFiles) {
        $cur = $dirQueue.Dequeue()
        $entries = @(Get-ChildItem -LiteralPath $cur -Force -ErrorAction SilentlyContinue)
        foreach ($ent in $entries) {
            if ($ent.PSIsContainer) {
                if ($skipDirs -notcontains $ent.Name) {
                    $folderCount++
                    $dirQueue.Enqueue($ent.FullName)
                }
            } else {
                $null = $allFiles.Add($ent)
                if ($allFiles.Count -ge $MaxFiles) { break }
            }
        }
    }

    $extStats = @{}
    $totalLines = 0
    $totalBytes = [double]0
    $symbolLines = [System.Collections.ArrayList]::new()
    $todoLines = [System.Collections.ArrayList]::new()
    $treeLines = [System.Collections.ArrayList]::new()
    $codeSnippets = New-Object System.Text.StringBuilder

    foreach ($f in ($allFiles | Sort-Object FullName)) {
        $rel = $f.FullName.Substring($target.TrimEnd('\').Length).TrimStart('\')
        $ext = if ([string]::IsNullOrWhiteSpace($f.Extension)) { "(no ext)" } else { $f.Extension.ToLower() }
        $totalBytes += $f.Length
        if (-not $extStats.ContainsKey($ext)) {
            $extStats[$ext] = [PSCustomObject]@{ Ext = $ext; Files = 0; Lines = 0; Bytes = [double]0 }
        }
        $extStats[$ext].Files++
        $extStats[$ext].Bytes += $f.Length
        $null = $treeLines.Add(("- {0} ({1:N1} KB)" -f $rel, ($f.Length / 1KB)))

        if ($codeExts -contains $ext -and $f.Length -le 2MB -and $f.Length -gt 0) {
            try {
                $lines = [System.IO.File]::ReadAllLines($f.FullName, [System.Text.Encoding]::UTF8)
                $lc = $lines.Length
                $totalLines += $lc
                $extStats[$ext].Lines += $lc

                # Extract functions, classes, and key TODO/FIXME comments
                for ($i = 0; $i -lt $lines.Length; $i++) {
                    $ln = $lines[$i]
                    if ($ln -match '^\s*(function|class|def|public\s+class|export\s+(default\s+)?(function|class|const)|async\s+function)\s+([A-Za-z_][A-Za-z0-9_\-]*)') {
                        $null = $symbolLines.Add(("{0}:{1} - {2} {3}" -f $rel, ($i + 1), $Matches[1].Trim(), $Matches[4]))
                    } elseif ($ln -match '^\s*#\s*(TODO|FIXME|NOTE|BUG)\b(.+)$' -or $ln -match '^\s*//\s*(TODO|FIXME|NOTE|BUG)\b(.+)$') {
                        if ($todoLines.Count -lt 25) {
                            $null = $todoLines.Add(("{0}:{1} - {2}" -f $rel, ($i + 1), $ln.Trim()))
                        }
                    }
                }

                # Add key file snippets to AI context (bounded)
                if ($codeSnippets.Length -lt $MaxCodeChars -and $ext -in @(".md",".json",".ps1",".js",".ts",".py",".html",".css",".sql",".bat",".vbs")) {
                    $raw = ($lines -join "`n")
                    $cap = [Math]::Min(1800, $MaxCodeChars - $codeSnippets.Length)
                    if ($cap -gt 200) {
                        if ($raw.Length -gt $cap) { $raw = $raw.Substring(0, $cap) + "`n...(truncated)" }
                        $null = $codeSnippets.AppendLine("### $rel ($lc lines)")
                        $null = $codeSnippets.AppendLine('```')
                        $null = $codeSnippets.AppendLine($raw)
                        $null = $codeSnippets.AppendLine('```')
                    }
                }
            } catch {}
        }
    }

    $extList = @($extStats.Values | Sort-Object Lines, Files -Descending)
    $sb = New-Object System.Text.StringBuilder
    $null = $sb.AppendLine("=== LIVE PROJECT DATA: $target ===")
    $null = $sb.AppendLine(("Files: {0} | Subfolders: {1} | Total Size: {2:N2} MB | Lines of Code: {3:N0}" -f $allFiles.Count, $folderCount, ($totalBytes / 1MB), $totalLines))
    $null = $sb.AppendLine("Languages / Extensions:")
    foreach ($es in ($extList | Select-Object -First 12)) {
        $null = $sb.AppendLine(("  - {0}: {1} file(s), {2:N0} lines, {3:N1} KB" -f $es.Ext, $es.Files, $es.Lines, ($es.Bytes / 1KB)))
    }
    $null = $sb.AppendLine("Files List (first 35):")
    foreach ($tl in ($treeLines | Select-Object -First 35)) {
        $null = $sb.AppendLine("  $tl")
    }
    if ($symbolLines.Count -gt 0) {
        $null = $sb.AppendLine("Key Functions / Classes ($($symbolLines.Count) found, first 40):")
        foreach ($sl in ($symbolLines | Select-Object -First 40)) {
            $null = $sb.AppendLine("  - $sl")
        }
    }
    if ($todoLines.Count -gt 0) {
        $null = $sb.AppendLine("TODO / FIXME / Notes:")
        foreach ($td in $todoLines) {
            $null = $sb.AppendLine("  - $td")
        }
    }
    if ($codeSnippets.Length -gt 0) {
        $null = $sb.AppendLine("`nKey File Contents:")
        $null = $sb.Append($codeSnippets.ToString())
    }

    return [PSCustomObject]@{
        Ok          = $true
        Path        = $target
        FileCount   = $allFiles.Count
        FolderCount = $folderCount
        TotalBytes  = $totalBytes
        TotalLines  = $totalLines
        ExtStats    = $extList
        TreeLines   = @($treeLines)
        Symbols     = @($symbolLines)
        Todos       = @($todoLines)
        AiContext   = $sb.ToString()
    }
}

function New-ProjectMarkdownReport {
    param(
        [string]$FolderPath = "",
        [ValidateSet("Report", "Docs")]
        [string]$Mode = "Report"
    )
    $ctx = Get-ProjectDeepContext -FolderPath $FolderPath -MaxFiles 600 -MaxCodeChars 4000
    if (-not $ctx.Ok) {
        return [PSCustomObject]@{ Ok = $false; Error = $ctx.Error }
    }

    $projName = [System.IO.Path]::GetFileName($ctx.Path.TrimEnd('\'))
    if ([string]::IsNullOrWhiteSpace($projName)) { $projName = "Project" }
    $fileName = if ($Mode -eq "Docs") { "PROJECT_DOCS.md" } else { "PROJECT_REPORT.md" }
    $outPath = Join-Path $ctx.Path $fileName

    $mb = ("{0:N2} MB" -f ($ctx.TotalBytes / 1MB))
    $now = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")

    $md = New-Object System.Text.StringBuilder
    if ($Mode -eq "Docs") {
        $null = $md.AppendLine("# $projName - Developer Documentation")
        $null = $md.AppendLine("")
        $null = $md.AppendLine("> Auto-generated by Alisha on **$now**  ")
        $null = $md.AppendLine("> Source location: ``$($ctx.Path)``")
        $null = $md.AppendLine("")
        $null = $md.AppendLine("## 1. Project Overview")
        $null = $md.AppendLine("- **Total Files:** $($ctx.FileCount)")
        $null = $md.AppendLine("- **Subfolders:** $($ctx.FolderCount)")
        $null = $md.AppendLine("- **Total Size:** $mb")
        $null = $md.AppendLine("- **Total Lines of Code:** $($ctx.TotalLines)")
        $null = $md.AppendLine("")
        $null = $md.AppendLine("## 2. Technology & File Breakdown")
        $null = $md.AppendLine("| Extension | Files | Lines | Size |")
        $null = $md.AppendLine("|---|---:|---:|---:|")
        foreach ($es in $ctx.ExtStats) {
            $null = $md.AppendLine(("| ``{0}`` | {1} | {2:N0} | {3:N1} KB |" -f $es.Ext, $es.Files, $es.Lines, ($es.Bytes / 1KB)))
        }
        $null = $md.AppendLine("")
        $null = $md.AppendLine("## 3. File Structure")
        foreach ($tl in $ctx.TreeLines) { $null = $md.AppendLine($tl) }
        $null = $md.AppendLine("")
        $null = $md.AppendLine("## 4. Function & Class Reference ($($ctx.Symbols.Count) found)")
        if ($ctx.Symbols.Count -gt 0) {
            foreach ($sym in $ctx.Symbols) { $null = $md.AppendLine("- ``$sym``") }
        } else {
            $null = $md.AppendLine("_No top-level functions or classes detected._")
        }
        if ($ctx.Todos.Count -gt 0) {
            $null = $md.AppendLine("")
            $null = $md.AppendLine("## 5. Notes & Pending Items")
            foreach ($td in $ctx.Todos) { $null = $md.AppendLine("- $td") }
        }
    } else {
        $null = $md.AppendLine("# $projName - Project Analysis Report")
        $null = $md.AppendLine("")
        $null = $md.AppendLine("- **Generated:** $now")
        $null = $md.AppendLine("- **Location:** ``$($ctx.Path)``")
        $null = $md.AppendLine("- **Files Scanned:** $($ctx.FileCount)")
        $null = $md.AppendLine("- **Subfolders:** $($ctx.FolderCount)")
        $null = $md.AppendLine("- **Total Size:** $mb")
        $null = $md.AppendLine("- **Total Lines of Code:** $($ctx.TotalLines)")
        $null = $md.AppendLine("- **Functions / Classes Found:** $($ctx.Symbols.Count)")
        $null = $md.AppendLine("")
        $null = $md.AppendLine("## 1. Codebase Composition")
        $null = $md.AppendLine("| Extension | Files | Lines | Size |")
        $null = $md.AppendLine("|---|---:|---:|---:|")
        foreach ($es in $ctx.ExtStats) {
            $null = $md.AppendLine(("| ``{0}`` | {1} | {2:N0} | {3:N1} KB |" -f $es.Ext, $es.Files, $es.Lines, ($es.Bytes / 1KB)))
        }
        $null = $md.AppendLine("")
        $null = $md.AppendLine("## 2. Complete File Inventory")
        foreach ($tl in $ctx.TreeLines) { $null = $md.AppendLine($tl) }
        $null = $md.AppendLine("")
        $null = $md.AppendLine("## 3. Functions & Classes Index")
        if ($ctx.Symbols.Count -gt 0) {
            foreach ($sym in $ctx.Symbols) { $null = $md.AppendLine("- ``$sym``") }
        } else {
            $null = $md.AppendLine("_No top-level functions or classes detected._")
        }
        $null = $md.AppendLine("")
        $null = $md.AppendLine("## 4. TODO / FIXME / Notes")
        if ($ctx.Todos.Count -gt 0) {
            foreach ($td in $ctx.Todos) { $null = $md.AppendLine("- $td") }
        } else {
            $null = $md.AppendLine("_No TODO/FIXME comments found._")
        }
    }

    try {
        [System.IO.File]::WriteAllText($outPath, $md.ToString(), [System.Text.UTF8Encoding]::new($false))
    } catch {
        $fallbackDir = Join-Path $env:USERPROFILE "Downloads\Alisha_Reports"
        if (-not (Test-Path -LiteralPath $fallbackDir)) { $null = New-Item -ItemType Directory -Path $fallbackDir -Force }
        $outPath = Join-Path $fallbackDir ("{0}_{1}" -f $projName, $fileName)
        [System.IO.File]::WriteAllText($outPath, $md.ToString(), [System.Text.UTF8Encoding]::new($false))
    }

    return [PSCustomObject]@{
        Ok        = $true
        Mode      = $Mode
        Path      = $ctx.Path
        OutFile   = $outPath
        FileCount = $ctx.FileCount
        Lines     = $ctx.TotalLines
        Symbols   = $ctx.Symbols.Count
    }
}

function Get-ActiveScreenProjectPath {
    # True front-to-back Z-order screen detector:
    # Whichever app window is ACTUALLY visible right behind Alisha wins!
    # Supports: File Explorer (exact tab/window HWND path), Antigravity IDE, VS Code,
    # Cursor, Windsurf, JetBrains, Terminal/PowerShell/CMD, and any app showing a path.
    $storageCandidates = @(
        "$env:APPDATA\Antigravity IDE\User\globalStorage\storage.json",
        "$env:APPDATA\Antigravity\User\globalStorage\storage.json",
        "$env:APPDATA\Code\User\globalStorage\storage.json",
        "$env:APPDATA\Code - Insiders\User\globalStorage\storage.json",
        "$env:APPDATA\Cursor\User\globalStorage\storage.json",
        "$env:APPDATA\Windsurf\User\globalStorage\storage.json"
    )
    $knownRoots = [System.Collections.ArrayList]::new()
    foreach ($sc in $storageCandidates) {
        if (Test-Path -LiteralPath $sc) {
            try {
                $raw = [System.IO.File]::ReadAllText($sc, [System.Text.Encoding]::UTF8)
                foreach ($m in [regex]::Matches($raw, 'file:///([A-Za-z][^"}\r\n]+)')) {
                    $p = [Uri]::UnescapeDataString($m.Groups[1].Value)
                    $p = ($p -replace '^([A-Za-z])%3A', '$1:' -replace '/', '\').TrimEnd('\')
                    if ($p -match '^[A-Za-z]:\\' -and (Test-Path -LiteralPath $p -PathType Container)) {
                        if (-not $knownRoots.Contains($p)) { $null = $knownRoots.Add($p) }
                    }
                }
            } catch {}
        }
    }

    # Build HWND -> Path map for all open File Explorer windows (supports Windows 11 tabs!)
    $explorerByHwnd = @{}
    $explorerByName = @{}
    try {
        $sh = New-Object -ComObject Shell.Application
        foreach ($ew in @($sh.Windows())) {
            try {
                $ep = [string]$ew.Document.Folder.Self.Path
                $en = [string]$ew.LocationName
                if (-not [string]::IsNullOrWhiteSpace($ep) -and (Test-Path -LiteralPath $ep -PathType Container)) {
                    $hwKey = ([long]$ew.HWND).ToString()
                    $explorerByHwnd[$hwKey] = $ep
                    if (-not [string]::IsNullOrWhiteSpace($en)) {
                        $explorerByName[$en.ToLower()] = $ep
                    }
                }
            } catch {}
        }
    } catch {}

    # Walk visible windows strictly in screen Z-order (front to back), skipping Alisha itself
    $zWins = @()
    if ("Win32WindowHelper" -as [type]) {
        try { $zWins = [Win32WindowHelper]::GetZOrderWindows([uint32]$PID) } catch {}
    }

    $skipProcs = '(?i)^(NVIDIA Overlay|TextInputHost|ApplicationFrameHost|SystemSettings|ShellExperienceHost|StartMenuExperienceHost|SearchHost|LockApp|dwm|csrss)$'
    $skipTitles = '(?i)^(Program Manager|Windows Input Experience|NVIDIA GeForce Overlay|Default IME|MSCTFIME UI|Alisha)$'

    foreach ($zw in $zWins) {
        $hwndStr = [string]$zw[0]
        $procId  = [int]$zw[1]
        $title   = ([string]$zw[2]).Trim()
        if ([string]::IsNullOrWhiteSpace($title) -or $title -match $skipTitles) { continue }

        $pName = ""
        try { $pName = (Get-Process -Id $procId -ErrorAction SilentlyContinue).ProcessName } catch {}
        if ([string]::IsNullOrWhiteSpace($pName) -or $pName -match $skipProcs) { continue }

        # A. File Explorer window in front!
        if ($pName -ieq "explorer") {
            # Windows 11 Explorer may append "and X more tabs - File Explorer"
            $cleanTitle = ($title -replace '\s+and\s+\d+\s+more\s+tabs?\s+-\s+File Explorer$', '' -replace '\s+-\s+File Explorer$', '').Trim()
            if ($cleanTitle -match '\(([A-Za-z]:)\)\s*$') {
                $drvRoot = $Matches[1].ToUpper() + "\"
                if (Test-Path -LiteralPath $drvRoot -PathType Container) {
                    return [PSCustomObject]@{ Ok = $true; Path = $drvRoot; Source = "Screen (File Explorer)"; ActiveFile = ""; AppName = "File Explorer"; Title = $title }
                }
            }
            if ($cleanTitle -match '([A-Za-z]:)\\?$') {
                $drvRoot = $Matches[1].ToUpper() + "\"
                if (Test-Path -LiteralPath $drvRoot -PathType Container) {
                    return [PSCustomObject]@{ Ok = $true; Path = $drvRoot; Source = "Screen (File Explorer)"; ActiveFile = ""; AppName = "File Explorer"; Title = $title }
                }
            }
            if ($explorerByName.ContainsKey($cleanTitle.ToLower())) {
                return [PSCustomObject]@{ Ok = $true; Path = $explorerByName[$cleanTitle.ToLower()]; Source = "Screen (File Explorer)"; ActiveFile = ""; AppName = "File Explorer"; Title = $title }
            }
            if ($explorerByHwnd.ContainsKey($hwndStr)) {
                return [PSCustomObject]@{ Ok = $true; Path = $explorerByHwnd[$hwndStr]; Source = "Screen (File Explorer)"; ActiveFile = ""; AppName = "File Explorer"; Title = $title }
            }
            foreach ($ek in $explorerByName.Keys) {
                if ($cleanTitle -like "*$ek*") {
                    return [PSCustomObject]@{ Ok = $true; Path = $explorerByName[$ek]; Source = "Screen (File Explorer)"; ActiveFile = ""; AppName = "File Explorer"; Title = $title }
                }
            }
            return [PSCustomObject]@{ Ok = $true; Path = ""; Source = "Screen (File Explorer)"; ActiveFile = $cleanTitle; AppName = "File Explorer"; Title = $title }
        }

        # B. Microsoft Word / Excel / PowerPoint directly behind Alisha!
        if ($pName -match '(?i)^(WINWORD|EXCEL|POWERPNT)$') {
            $officeApp = switch ($pName.ToUpper()) {
                "WINWORD"  { "Microsoft Word" }
                "EXCEL"    { "Microsoft Excel" }
                "POWERPNT" { "Microsoft PowerPoint" }
            }
            $officePath = ""
            $officeFile = $title
            try {
                if ($pName -ieq "WINWORD") {
                    $wApp = [Runtime.InteropServices.Marshal]::GetActiveObject("Word.Application")
                    if ($null -ne $wApp -and $null -ne $wApp.ActiveDocument) {
                        $docFull = [string]$wApp.ActiveDocument.FullName
                        $officeFile = [string]$wApp.ActiveDocument.Name
                        if ($docFull -match '^[A-Za-z]:\\' -and (Test-Path -LiteralPath $docFull)) {
                            $officePath = [System.IO.Path]::GetDirectoryName($docFull)
                        }
                    }
                } elseif ($pName -ieq "EXCEL") {
                    $xApp = [Runtime.InteropServices.Marshal]::GetActiveObject("Excel.Application")
                    if ($null -ne $xApp -and $null -ne $xApp.ActiveWorkbook) {
                        $wbFull = [string]$xApp.ActiveWorkbook.FullName
                        $officeFile = [string]$xApp.ActiveWorkbook.Name
                        if ($wbFull -match '^[A-Za-z]:\\' -and (Test-Path -LiteralPath $wbFull)) {
                            $officePath = [System.IO.Path]::GetDirectoryName($wbFull)
                        }
                    }
                }
            } catch {}
            return [PSCustomObject]@{
                Ok         = $true
                Path       = $officePath
                Source     = "Screen ($officeApp)"
                ActiveFile = $officeFile
                AppName    = $officeApp
                Title      = $title
            }
        }

        # C. Any IDE window (Antigravity IDE, VS Code, Cursor, Windsurf, JetBrains, etc.)
        if ($pName -match '(?i)(Antigravity|Code|Cursor|Windsurf|pycharm|webstorm|idea|rider|notepad\+\+)') {
            if ($title -match '([A-Za-z]:\\[^<>|"?*\r\n]+)') {
                $cand = $Matches[1].Trim().TrimEnd(' ', '-', ']')
                if (Test-Path -LiteralPath $cand -PathType Container) {
                    return [PSCustomObject]@{ Ok = $true; Path = $cand; Source = "Screen ($pName)"; ActiveFile = ""; AppName = $pName; Title = $title }
                }
                if (Test-Path -LiteralPath $cand -PathType Leaf) {
                    return [PSCustomObject]@{ Ok = $true; Path = [System.IO.Path]::GetDirectoryName($cand); Source = "Screen ($pName)"; ActiveFile = [System.IO.Path]::GetFileName($cand); AppName = $pName; Title = $title }
                }
            }
            $parts = @($title -split '\s+-\s+' | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne "" })
            $activeFile = ""
            $folderHints = @()
            foreach ($pt in $parts) {
                if ($pt -match '(?i)^(Antigravity IDE|Antigravity|Visual Studio Code|Code|Cursor|Windsurf|Insiders)$') { continue }
                if ($pt -match '\.[A-Za-z0-9]{1,8}$' -and $pt -notmatch '\s') {
                    $activeFile = $pt
                } else {
                    $folderHints += $pt
                }
            }
            foreach ($hint in $folderHints) {
                $matchKnown = $knownRoots | Where-Object { [System.IO.Path]::GetFileName($_) -ieq $hint } | Select-Object -First 1
                if (-not [string]::IsNullOrWhiteSpace($matchKnown)) {
                    return [PSCustomObject]@{ Ok = $true; Path = $matchKnown; Source = "Screen ($pName)"; ActiveFile = $activeFile; AppName = $pName; Title = $title }
                }
                foreach ($drv in @("D:\", "C:\")) {
                    $direct = Join-Path $drv $hint
                    if (Test-Path -LiteralPath $direct -PathType Container) {
                        return [PSCustomObject]@{ Ok = $true; Path = $direct; Source = "Screen ($pName)"; ActiveFile = $activeFile; AppName = $pName; Title = $title }
                    }
                }
                $deskCand = Join-Path ([Environment]::GetFolderPath("Desktop")) $hint
                if (Test-Path -LiteralPath $deskCand -PathType Container) {
                    return [PSCustomObject]@{ Ok = $true; Path = $deskCand; Source = "Screen ($pName)"; ActiveFile = $activeFile; AppName = $pName; Title = $title }
                }
            }
            return [PSCustomObject]@{ Ok = $true; Path = ""; Source = "Screen ($pName)"; ActiveFile = $activeFile; AppName = $pName; Title = $title }
        }

        # D. ANY other app directly behind Alisha (Chrome, Notepad, Telegram, Terminal, PDF, etc.)
        # STOP here instead of skipping down to a hidden IDE window underneath!
        if ($title -match '([A-Za-z]:\\[^<>|"?*\r\n]+)') {
            $cand = $Matches[1].Trim().TrimEnd(' ', '-', ']', ')')
            if (Test-Path -LiteralPath $cand -PathType Container) {
                return [PSCustomObject]@{ Ok = $true; Path = $cand; Source = "Screen ($pName)"; ActiveFile = ""; AppName = $pName; Title = $title }
            }
            if (Test-Path -LiteralPath $cand -PathType Leaf) {
                return [PSCustomObject]@{ Ok = $true; Path = [System.IO.Path]::GetDirectoryName($cand); Source = "Screen ($pName)"; ActiveFile = [System.IO.Path]::GetFileName($cand); AppName = $pName; Title = $title }
            }
        }
        return [PSCustomObject]@{ Ok = $true; Path = ""; Source = "Screen ($pName)"; ActiveFile = $title; AppName = $pName; Title = $title }
    }

    # Final fallback if no window had a resolvable folder path
    if ($explorerByHwnd.Count -gt 0) {
        $firstExp = @($explorerByHwnd.Values)[0]
        return [PSCustomObject]@{ Ok = $true; Path = $firstExp; Source = "Open File Explorer"; ActiveFile = "" }
    }
    return [PSCustomObject]@{ Ok = $true; Path = $script:DefaultProjectPath; Source = "Default Fallback"; ActiveFile = "" }
}

function Add-ProjectDocsCard {
    param(
        [string]$InitialPath = "",
        [string]$SourceLabel = ""
    )
    if ([string]::IsNullOrWhiteSpace($InitialPath)) {
        $det = Get-ActiveScreenProjectPath
        $defaultDir = if (-not [string]::IsNullOrWhiteSpace($det.Path)) { $det.Path } else { "(No folder path - $($det.ActiveFile))" }
        $srcTxt = if ($det.ActiveFile) { "$($det.Source) | Active: $($det.ActiveFile)" } else { $det.Source }
    } else {
        $defaultDir = $InitialPath
        $srcTxt = if (-not [string]::IsNullOrWhiteSpace($SourceLabel)) { $SourceLabel } else { "User-provided location" }
    }

    $card = New-Object System.Windows.Controls.Border
    $card.CornerRadius = New-Object System.Windows.CornerRadius(10)
    $card.Padding = New-Object System.Windows.Thickness(10)
    $card.Margin = New-Object System.Windows.Thickness(0, 0, 0, 8)
    $card.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#1E1B4B")
    $card.BorderBrush = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#8B5CF6")
    $card.BorderThickness = New-Object System.Windows.Thickness(1)

    $panel = New-Object System.Windows.Controls.StackPanel

    $hdr = New-Object System.Windows.Controls.TextBlock
    $hdr.Text = "Project Coding, Report & Docs"
    $hdr.Foreground = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#C4B5FD")
    $hdr.FontSize = 12
    $hdr.FontWeight = "SemiBold"
    $null = $panel.Children.Add($hdr)

    $srcLbl = New-Object System.Windows.Controls.TextBlock
    $srcLbl.Text = ("Source: " + $srcTxt)
    $srcLbl.Foreground = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#94A3B8")
    $srcLbl.FontSize = 10
    $srcLbl.Margin = New-Object System.Windows.Thickness(0, 1, 0, 6)
    $srcLbl.TextWrapping = "Wrap"
    $null = $panel.Children.Add($srcLbl)

    $pathRow = New-Object System.Windows.Controls.Grid
    $pathRow.Margin = New-Object System.Windows.Thickness(0, 0, 0, 8)
    $c1 = New-Object System.Windows.Controls.ColumnDefinition; $c1.Width = New-Object System.Windows.GridLength(1, [System.Windows.GridUnitType]::Star)
    $c2 = New-Object System.Windows.Controls.ColumnDefinition; $c2.Width = [System.Windows.GridLength]::Auto
    $c3 = New-Object System.Windows.Controls.ColumnDefinition; $c3.Width = [System.Windows.GridLength]::Auto
    $null = $pathRow.ColumnDefinitions.Add($c1)
    $null = $pathRow.ColumnDefinitions.Add($c2)
    $null = $pathRow.ColumnDefinitions.Add($c3)

    $pathBox = New-Object System.Windows.Controls.TextBox
    $pathBox.Text = $defaultDir
    $pathBox.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#0F172A")
    $pathBox.Foreground = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#F8FAFC")
    $pathBox.BorderBrush = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#4C1D95")
    $pathBox.BorderThickness = New-Object System.Windows.Thickness(1)
    $pathBox.Padding = New-Object System.Windows.Thickness(6, 4, 6, 4)
    $pathBox.FontSize = 11
    [System.Windows.Controls.Grid]::SetColumn($pathBox, 0)
    $null = $pathRow.Children.Add($pathBox)

    $detectBtn = New-Object System.Windows.Controls.Button
    $detectBtn.Content = "Detect"
    $detectBtn.ToolTip = "Auto-detect project currently open on your screen"
    $detectBtn.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#0284C7")
    $detectBtn.Foreground = [System.Windows.Media.Brushes]::White
    $detectBtn.BorderThickness = New-Object System.Windows.Thickness(0)
    $detectBtn.Padding = New-Object System.Windows.Thickness(7, 4, 7, 4)
    $detectBtn.Margin = New-Object System.Windows.Thickness(5, 0, 0, 0)
    $detectBtn.FontSize = 10.5
    $detectBtn.Cursor = "Hand"
    [System.Windows.Controls.Grid]::SetColumn($detectBtn, 1)
    $detectBtn.Add_Click({
        $dNow = Get-ActiveScreenProjectPath
        if (-not [string]::IsNullOrWhiteSpace($dNow.Path)) {
            $pathBox.Text = $dNow.Path
        } else {
            $pathBox.Text = "(No folder path - " + $dNow.ActiveFile + ")"
        }
        $srcLbl.Text = "Source: " + $(if ($dNow.ActiveFile) { "$($dNow.Source) | Active: $($dNow.ActiveFile)" } else { $dNow.Source })
    }.GetNewClosure())
    $null = $pathRow.Children.Add($detectBtn)

    $browseBtn = New-Object System.Windows.Controls.Button
    $browseBtn.Content = "Browse"
    $browseBtn.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#4C1D95")
    $browseBtn.Foreground = [System.Windows.Media.Brushes]::White
    $browseBtn.BorderThickness = New-Object System.Windows.Thickness(0)
    $browseBtn.Padding = New-Object System.Windows.Thickness(8, 4, 8, 4)
    $browseBtn.Margin = New-Object System.Windows.Thickness(5, 0, 0, 0)
    $browseBtn.FontSize = 10.5
    $browseBtn.Cursor = "Hand"
    [System.Windows.Controls.Grid]::SetColumn($browseBtn, 2)
    $browseBtn.Add_Click({
        $fbd = New-Object System.Windows.Forms.FolderBrowserDialog
        $fbd.Description = "Select project folder to read, analyze, or generate report/docs"
        if (Test-Path -LiteralPath $pathBox.Text) { $fbd.SelectedPath = $pathBox.Text }
        if ($fbd.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
            $pathBox.Text = $fbd.SelectedPath
            $srcLbl.Text = "Source: User-provided location"
        }
    }.GetNewClosure())
    $null = $pathRow.Children.Add($browseBtn)
    $null = $panel.Children.Add($pathRow)

    $btns = New-Object System.Windows.Controls.WrapPanel
    $btns.Orientation = "Horizontal"

    $repBtn = New-Object System.Windows.Controls.Button
    $repBtn.Content = "Generate Report"
    $repBtn.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#7C3AED")
    $repBtn.Foreground = [System.Windows.Media.Brushes]::White
    $repBtn.BorderThickness = New-Object System.Windows.Thickness(0)
    $repBtn.Padding = New-Object System.Windows.Thickness(8, 4, 8, 4)
    $repBtn.Margin = New-Object System.Windows.Thickness(0, 0, 6, 4)
    $repBtn.FontSize = 10.5
    $repBtn.Cursor = "Hand"
    $repBtn.Add_Click({
        $res = New-ProjectMarkdownReport -FolderPath $pathBox.Text -Mode "Report"
        if ($res.Ok) {
            Add-ChatMessage -Sender "Alisha" -Text ("Report generated!`nFile: " + $res.OutFile + "`nStats: " + $res.FileCount + " file(s), " + $res.Lines + " lines, " + $res.Symbols + " functions/classes.") -IsUser $false
            Set-HologramMood -PoseFile "pose3.png" -SpeechText "Report ready!" -LockMood $true
            Start-Process $res.OutFile
        } else {
            Add-ChatMessage -Sender "Alisha" -Text ("Report failed: " + $res.Error) -IsUser $false
        }
    }.GetNewClosure())
    $null = $btns.Children.Add($repBtn)

    $docBtn = New-Object System.Windows.Controls.Button
    $docBtn.Content = "Generate Docs"
    $docBtn.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#2563EB")
    $docBtn.Foreground = [System.Windows.Media.Brushes]::White
    $docBtn.BorderThickness = New-Object System.Windows.Thickness(0)
    $docBtn.Padding = New-Object System.Windows.Thickness(8, 4, 8, 4)
    $docBtn.Margin = New-Object System.Windows.Thickness(0, 0, 6, 4)
    $docBtn.FontSize = 10.5
    $docBtn.Cursor = "Hand"
    $docBtn.Add_Click({
        $res = New-ProjectMarkdownReport -FolderPath $pathBox.Text -Mode "Docs"
        if ($res.Ok) {
            Add-ChatMessage -Sender "Alisha" -Text ("Documentation generated!`nFile: " + $res.OutFile + "`nStats: " + $res.FileCount + " file(s), " + $res.Lines + " lines, " + $res.Symbols + " functions/classes.") -IsUser $false
            Set-HologramMood -PoseFile "pose3.png" -SpeechText "Docs ready!" -LockMood $true
            Start-Process $res.OutFile
        } else {
            Add-ChatMessage -Sender "Alisha" -Text ("Docs failed: " + $res.Error) -IsUser $false
        }
    }.GetNewClosure())
    $null = $btns.Children.Add($docBtn)

    $aiBtn = New-Object System.Windows.Controls.Button
    $aiBtn.Content = "AI Code Summary"
    $aiBtn.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#059669")
    $aiBtn.Foreground = [System.Windows.Media.Brushes]::White
    $aiBtn.BorderThickness = New-Object System.Windows.Thickness(0)
    $aiBtn.Padding = New-Object System.Windows.Thickness(8, 4, 8, 4)
    $aiBtn.Margin = New-Object System.Windows.Thickness(0, 0, 6, 4)
    $aiBtn.FontSize = 10.5
    $aiBtn.Cursor = "Hand"
    $aiBtn.Add_Click({
        $targetVal = $pathBox.Text.Trim()
        if ($targetVal -like "(No folder path*" -or [string]::IsNullOrWhiteSpace($targetVal) -or (-not (Test-Path -LiteralPath $targetVal -PathType Container))) {
            $detNow = Get-ActiveScreenProjectPath
            Add-ChatMessage -Sender "You" -Text ("Summarize current window: " + $detNow.Source) -IsUser $true
            $winInfo = "### Current Active Window`n- **App:** " + $detNow.Source + "`n- **Title / File:** " + $detNow.ActiveFile + "`n- **Folder Path:** " + $(if ($detNow.Path) { "``$($detNow.Path)``" } else { "Not saved to a folder yet" }) + "`n`nAsk me to draft, explain, or edit text for this window, or click **Browse** to pick a project folder."
            Add-ChatMessage -Sender "Alisha" -Text $winInfo -IsUser $false
            return
        }

        Add-ChatMessage -Sender "You" -Text ("Summarize project: " + $targetVal) -IsUser $true
        $StatusText.Text = "  -  Summarizing project..."
        Set-HologramMood -PoseFile "pose4.png" -SpeechText "Reading & summarizing project..." -LockMood $true
        $projCtx = Get-ProjectDeepContext -FolderPath $targetVal -MaxFiles 300 -MaxCodeChars 5500
        if (-not $projCtx.Ok) {
            Add-ChatMessage -Sender "Alisha" -Text ("Could not read folder: " + $projCtx.Error) -IsUser $false
            $StatusText.Text = "  -  Ready"
            return
        }

        $sumUrl   = if (-not [string]::IsNullOrWhiteSpace($script:OllamaUrl)) { [string]$script:OllamaUrl } else { "http://localhost:11434/api/chat" }
        $sumModel = if (-not [string]::IsNullOrWhiteSpace($script:ModelName)) { [string]$script:ModelName } else { "qwen3.5:4b" }
        $sumSysPrompt = "You are a clear, concise senior software developer. Summarize what the project actually IS and DOES using clean Markdown with these exact short headings:`n## Overview`n## Key Files & Structure`n## Main Functions`n## Improvements`nDo NOT output any [SCAN_FOLDER] or action tags. Do NOT frame normal desktop/automation scripts as malware or CTF. Be practical, accurate, and easy to read."
        $sumUserPrompt = "Explain what this project is, what it does, its main files, and key functions:`n`n" + $projCtx.AiContext

        $rs = [runspacefactory]::CreateRunspace()
        $rs.ApartmentState = "STA"
        $rs.Open()
        $rs.SessionStateProxy.SetVariable("__url", $sumUrl)
        $rs.SessionStateProxy.SetVariable("__model", $sumModel)
        $rs.SessionStateProxy.SetVariable("__sys", $sumSysPrompt)
        $rs.SessionStateProxy.SetVariable("__usr", $sumUserPrompt)

        $ps = [PowerShell]::Create()
        $ps.Runspace = $rs
        $null = $ps.AddScript(@'
            try {
                if ([string]::IsNullOrWhiteSpace($__url)) { $__url = "http://localhost:11434/api/chat" }
                if ([string]::IsNullOrWhiteSpace($__model)) { $__model = "qwen3.5:4b" }
                $body = @{
                    model    = $__model
                    stream   = $false
                    think    = $false
                    options  = @{ num_ctx = 16384 }
                    messages = @(
                        @{ role = "system"; content = $__sys },
                        @{ role = "user";   content = $__usr }
                    )
                } | ConvertTo-Json -Depth 6
                $bytes = [System.Text.Encoding]::UTF8.GetBytes($body)
                $req = [System.Net.WebRequest]::Create($__url)
                $req.Method = "POST"
                $req.ContentType = "application/json; charset=utf-8"
                $req.Timeout = 120000
                $st = $req.GetRequestStream(); $st.Write($bytes, 0, $bytes.Length); $st.Close()
                $resp = $req.GetResponse()
                $rd = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
                $raw = $rd.ReadToEnd(); $rd.Close(); $resp.Close()
                $obj = $raw | ConvertFrom-Json
                return @{ ok = $true; content = [string]$obj.message.content }
            } catch {
                return @{ ok = $false; error = $_.Exception.Message }
            }
'@)
        $h = $ps.BeginInvoke()
        $sumTimer = New-Object System.Windows.Threading.DispatcherTimer
        $sumTimer.Interval = [TimeSpan]::FromMilliseconds(180)
        $sumTimer.Add_Tick({
            if ($h.IsCompleted) {
                $sumTimer.Stop()
                try {
                    $r = $ps.EndInvoke($h) | Select-Object -Last 1
                    if ($r.ok) {
                        $script:LastResponseText = $r.content
                        Add-ChatMessage -Sender "Alisha" -Text $r.content -IsUser $false
                        Set-HologramMood -PoseFile "pose3.png" -SpeechText "Summary ready!" -LockMood $true
                    } else {
                        Add-ChatMessage -Sender "Alisha" -Text ("Summary error: " + $r.error) -IsUser $false
                    }
                    $StatusText.Text = "  -  Ready"
                } finally {
                    $ps.Dispose()
                    $rs.Close()
                    $rs.Dispose()
                }
            }
        }.GetNewClosure())
        $sumTimer.Start()
    }.GetNewClosure())
    $null = $btns.Children.Add($aiBtn)

    $openBtn = New-Object System.Windows.Controls.Button
    $openBtn.Content = "Open Folder"
    $openBtn.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#334155")
    $openBtn.Foreground = [System.Windows.Media.Brushes]::White
    $openBtn.BorderThickness = New-Object System.Windows.Thickness(0)
    $openBtn.Padding = New-Object System.Windows.Thickness(8, 4, 8, 4)
    $openBtn.Margin = New-Object System.Windows.Thickness(0, 0, 6, 4)
    $openBtn.FontSize = 10.5
    $openBtn.Cursor = "Hand"
    $openBtn.Add_Click({
        if (Test-Path -LiteralPath $pathBox.Text) {
            Start-Process "explorer.exe" -ArgumentList "`"$($pathBox.Text)`""
        }
    }.GetNewClosure())
    $null = $btns.Children.Add($openBtn)

    $null = $panel.Children.Add($btns)
    $card.Child = $panel
    $null = $MessagesStack.Children.Add($card)
    $ChatScroll.ScrollToEnd()
}

function Get-LocalFolderScan {
    param([string]$FolderPath)
    $clean = $FolderPath.Trim().Trim('"')
    if (-not (Test-Path -LiteralPath $clean)) {
        return "Folder not found: $clean"
    }
    try {
        $items = Get-ChildItem -LiteralPath $clean -Force -ErrorAction SilentlyContinue
        $dirs = @($items | Where-Object { $_.PSIsContainer } | Select-Object -ExpandProperty Name)
        $files = @($items | Where-Object { -not $_.PSIsContainer } | Select-Object -First 25 | ForEach-Object { $_.Name + " (" + [Math]::Round($_.Length / 1KB, 1) + " KB)" })
        $out = "Folder: $clean`nSubfolders (" + $dirs.Count + "): " + (($dirs | Select-Object -First 15) -join ", ")
        $out += "`nFiles (" + ($items | Where-Object { -not $_.PSIsContainer }).Count + "):`n- " + ($files -join "`n- ")

        $readme = $items | Where-Object { -not $_.PSIsContainer -and $_.Name -match '^readme' } | Select-Object -First 1
        if ($null -ne $readme) {
            try {
                $rTxt = (Get-Content -LiteralPath $readme.FullName -Raw -Encoding UTF8).Trim()
                if ($rTxt.Length -gt 1200) { $rTxt = $rTxt.Substring(0, 1200) + "`n...(truncated)" }
                $out += "`n`n--- " + $readme.Name + " ---`n" + $rTxt
            } catch {}
        }
        return $out
    } catch {
        return "Folder scan failed: " + $_.Exception.Message
    }
}

function Get-CurrentWifiPassword {
    try {
        $iface = netsh wlan show interfaces | Select-String '^\s*Profile\s*:\s*(.+)$'
        if (-not $iface) {
            return "No active Wi-Fi connection found on this PC."
        }
        $ssid = $iface.Matches[0].Groups[1].Value.Trim()
        $keyLine = netsh wlan show profile name="$ssid" key=clear | Select-String '^\s*Key Content\s*:\s*(.+)$'
        if ($keyLine) {
            $pwd = $keyLine.Matches[0].Groups[1].Value.Trim()
            return "Wi-Fi: $ssid`nPassword: $pwd"
        } else {
            return "Wi-Fi: $ssid`nPassword: (Not stored / Open network)"
        }
    } catch {
        return "Could not read Wi-Fi profile: " + $_.Exception.Message
    }
}

function Get-DeviceVendorHint {
    param([string]$Mac, [string]$Ip, [string]$GatewayIp)
    if ($Ip -eq $GatewayIp) { return "Router / Gateway" }
    $clean = ($Mac -replace '[^0-9A-Fa-f]', '').ToUpper()
    if ($clean.Length -lt 6) { return "Unknown Device" }
    $oui = $clean.Substring(0, 6)

    $vendors = @{
        "F01898"="Apple"; "A483E7"="Apple"; "3C22FB"="Apple"; "ACBC32"="Apple"; "28CFE9"="Apple"; "001CB3"="Apple"; "D0034B"="Apple"; "F45C89"="Apple"
        "CC07AB"="Samsung"; "8C7712"="Samsung"; "B4EF39"="Samsung"; "5001BB"="Samsung"; "E47CF9"="Samsung"; "94350A"="Samsung"; "001632"="Samsung"
        "64B473"="Xiaomi"; "7811DC"="Xiaomi"; "286C07"="Xiaomi"; "F8A45F"="Xiaomi"; "50642B"="Xiaomi"; "9C99A0"="Xiaomi"
        "A87D12"="OPPO"; "2C5BB8"="OPPO"; "E44790"="OPPO"
        "D461DA"="Huawei"; "4846FB"="Huawei"; "00E0FC"="Huawei"; "E0247F"="Huawei"
        "3C5AB4"="Google"; "F4F5D8"="Google"; "546009"="Google"
        "50C7BF"="TP-Link"; "C025E9"="TP-Link"; "98DAC4"="TP-Link"; "B04E26"="TP-Link"
        "049226"="ASUS"; "1C872C"="ASUS"; "2CFDA1"="ASUS"
        "8086F2"="Intel PC"; "34E6AD"="Intel PC"; "D89EF3"="Dell PC"
    }
    if ($vendors.ContainsKey($oui)) { return $vendors[$oui] }

    # Check locally administered bit (2nd hex digit in 2,6,A,E -> iPhone/Android Private/Randomized MAC)
    $secondChar = $clean.Substring(1, 1)
    if ($secondChar -in @("2", "6", "A", "E")) {
        return "Phone / Tablet (Private Randomized MAC)"
    }
    return "Network Device (OUI: $oui)"
}

function Get-ConnectedWifiDevices {
    try {
        $iface = netsh wlan show interfaces | Select-String '^\s*Profile\s*:\s*(.+)$'
        $ssid = if ($iface) { $iface.Matches[0].Groups[1].Value.Trim() } else { "Current Network" }

        $ipObj = Get-NetIPAddress -AddressFamily IPv4 -InterfaceAlias "*Wi-Fi*" -ErrorAction SilentlyContinue |
                 Where-Object { $_.IPAddress -notlike "169.254.*" } |
                 Select-Object -First 1
        if (-not $ipObj) {
            $ipObj = Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
                     Where-Object { $_.IPAddress -notlike "127.*" -and $_.IPAddress -notlike "169.254.*" } |
                     Select-Object -First 1
        }
        if (-not $ipObj) {
            return "No active IPv4 network interface found."
        }

        $myIp = $ipObj.IPAddress
        $prefix = ($myIp -split '\.')[0..2] -join '.'
        $gwObj = Get-NetRoute -InterfaceIndex $ipObj.InterfaceIndex -DestinationPrefix "0.0.0.0/0" -ErrorAction SilentlyContinue | Select-Object -First 1
        $gatewayIp = if ($gwObj) { $gwObj.NextHop } else { "$prefix.1" }

        # Fast parallel ping sweep across .1..254
        $pings = @()
        $tasks = 1..254 | ForEach-Object {
            $p = New-Object System.Net.NetworkInformation.Ping
            $pings += $p
            $p.SendPingAsync("$prefix.$_", 250)
        }
        [System.Threading.Tasks.Task]::WaitAll($tasks)
        foreach ($p in $pings) { $p.Dispose() }

        $pingMap = @{}
        foreach ($t in $tasks) {
            if ($t.Status -eq "RanToCompletion" -and $t.Result.Status -eq "Success") {
                $pingMap[$t.Result.Address.ToString()] = $t.Result.RoundtripTime
            }
        }

        $neighbors = Get-NetNeighbor -InterfaceIndex $ipObj.InterfaceIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue |
                     Where-Object { $_.State -in @('Reachable','Stale','Delay','Probe') -and $_.IPAddress -notlike '224.*' -and $_.IPAddress -notlike '*.255' }

        $myMac = (Get-NetAdapter -InterfaceIndex $ipObj.InterfaceIndex -ErrorAction SilentlyContinue).MacAddress
        $devList = @()
        $devList += [PSCustomObject]@{
            Ip      = $myIp
            Name    = $env:COMPUTERNAME
            Type    = "This PC (Windows)"
            Mac     = [string]$myMac
            Ping    = "0ms"
            Ports   = ""
            IsSelf  = $true
            IsGw    = $false
        }

        foreach ($n in ($neighbors | Sort-Object { [Version]$_.IPAddress })) {
            $ip = $n.IPAddress
            if ($ip -eq $myIp) { continue }
            $mac = $n.LinkLayerAddress
            $vendor = Get-DeviceVendorHint -Mac $mac -Ip $ip -GatewayIp $gatewayIp

            # Fast non-blocking DNS lookup (250ms max)
            $devName = ""
            try {
                $dnsTask = [System.Net.Dns]::GetHostEntryAsync($ip)
                if ($dnsTask.Wait(250) -and $dnsTask.Result -and $dnsTask.Result.HostName -ne $ip) {
                    $devName = $dnsTask.Result.HostName
                }
            } catch {}
            if ([string]::IsNullOrWhiteSpace($devName)) {
                $devName = if ($ip -eq $gatewayIp) { "Wi-Fi Router" } else { "Hidden/Private Name" }
            }

            # Parallel quick port fingerprint (110ms total per device)
            $portList = @(80, 443, 22, 445, 3389, 5555, 62078)
            $tcpClients = @()
            $waitHandles = @()
            foreach ($pt in $portList) {
                try {
                    $tcp = New-Object System.Net.Sockets.TcpClient
                    $ar = $tcp.BeginConnect($ip, $pt, $null, $null)
                    $tcpClients += @{ port = $pt; tcp = $tcp; ar = $ar }
                    $waitHandles += $ar.AsyncWaitHandle
                } catch {}
            }
            if ($waitHandles.Count -gt 0) {
                [System.Threading.WaitHandle]::WaitAll($waitHandles, 110) | Out-Null
            }
            $openPorts = @()
            foreach ($item in $tcpClients) {
                try {
                    if ($item.tcp.Connected) { $openPorts += $item.port }
                    $item.tcp.Close()
                } catch {}
            }

            if ($openPorts -contains 62078 -and $vendor -like "Phone*") { $vendor = "iPhone / iOS (Private MAC)" }
            if ($openPorts -contains 5555 -and $vendor -like "Phone*") { $vendor = "Android Phone (ADB)" }

            $latStr = if ($pingMap.ContainsKey($ip)) { "$($pingMap[$ip])ms" } else { "ARP" }
            $portStr = if ($openPorts.Count -gt 0) { ($openPorts -join ",") } else { "" }
            $devList += [PSCustomObject]@{
                Ip      = $ip
                Name    = $devName
                Type    = $vendor
                Mac     = $mac
                Ping    = $latStr
                Ports   = $portStr
                IsSelf  = $false
                IsGw    = ($ip -eq $gatewayIp)
            }
        }

        return [PSCustomObject]@{
            Ok      = $true
            Ssid    = $ssid
            Subnet  = "$prefix.0/24"
            Gateway = $gatewayIp
            Devices = $devList
        }
    } catch {
        return [PSCustomObject]@{ Ok = $false; Error = $_.Exception.Message }
    }
}

function Add-WifiDevicesCard {
    param($ScanResult)

    if (-not $ScanResult.Ok) {
        Add-ChatMessage -Sender "Alisha" -Text ("Wi-Fi scan failed: " + $ScanResult.Error) -IsUser $false
        return
    }

    $card = New-Object System.Windows.Controls.Border
    $card.CornerRadius = New-Object System.Windows.CornerRadius(10)
    $card.Padding = New-Object System.Windows.Thickness(10)
    $card.Margin = New-Object System.Windows.Thickness(0, 0, 0, 8)
    $card.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#0F172A")
    $card.BorderBrush = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#0EA5E9")
    $card.BorderThickness = New-Object System.Windows.Thickness(1)

    $panel = New-Object System.Windows.Controls.StackPanel

    $hdr = New-Object System.Windows.Controls.TextBlock
    $hdr.Text = ("Wi-Fi: " + $ScanResult.Ssid + " (" + $ScanResult.Subnet + ") - " + $ScanResult.Devices.Count + " device(s)")
    $hdr.Foreground = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#38BDF8")
    $hdr.FontSize = 11.5
    $hdr.FontWeight = "SemiBold"
    $hdr.TextWrapping = "Wrap"
    $hdr.Margin = New-Object System.Windows.Thickness(0, 0, 0, 8)
    $null = $panel.Children.Add($hdr)

    foreach ($dev in $ScanResult.Devices) {
        $row = New-Object System.Windows.Controls.Border
        $row.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#1E293B")
        $row.CornerRadius = New-Object System.Windows.CornerRadius(8)
        $row.Padding = New-Object System.Windows.Thickness(8, 6, 8, 6)
        $row.Margin = New-Object System.Windows.Thickness(0, 0, 0, 6)

        $rStack = New-Object System.Windows.Controls.StackPanel

        $title = New-Object System.Windows.Controls.TextBlock
        $title.Text = ($dev.Ip + "  -  " + $dev.Type)
        $title.Foreground = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#F8FAFC")
        $title.FontSize = 12
        $title.FontWeight = "SemiBold"
        $null = $rStack.Children.Add($title)

        $sub = New-Object System.Windows.Controls.TextBlock
        $portTxt = if (-not [string]::IsNullOrWhiteSpace($dev.Ports)) { " | Ports: " + $dev.Ports } else { "" }
        $sub.Text = ("Name: " + $dev.Name + " | MAC: " + $dev.Mac + " | Ping: " + $dev.Ping + $portTxt)
        $sub.Foreground = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#94A3B8")
        $sub.FontSize = 10.5
        $sub.TextWrapping = "Wrap"
        $sub.Margin = New-Object System.Windows.Thickness(0, 2, 0, 0)
        $null = $rStack.Children.Add($sub)

        if ($dev.IsSelf) {
            $btnRow = New-Object System.Windows.Controls.StackPanel
            $btnRow.Orientation = "Horizontal"
            $btnRow.Margin = New-Object System.Windows.Thickness(0, 5, 0, 0)

            $scrBtn = New-Object System.Windows.Controls.Button
            $scrBtn.Content = "Open My Screen"
            $scrBtn.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#0284C7")
            $scrBtn.Foreground = [System.Windows.Media.Brushes]::White
            $scrBtn.BorderThickness = New-Object System.Windows.Thickness(0)
            $scrBtn.Padding = New-Object System.Windows.Thickness(8, 3, 8, 3)
            $scrBtn.Margin = New-Object System.Windows.Thickness(0, 0, 6, 0)
            $scrBtn.FontSize = 10.5
            $scrBtn.Cursor = "Hand"
            $scrBtn.Add_Click({
                Add-Type -AssemblyName System.Drawing, System.Windows.Forms
                $bounds = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
                $bmp = New-Object System.Drawing.Bitmap($bounds.Width, $bounds.Height)
                $g = [System.Drawing.Graphics]::FromImage($bmp)
                $g.CopyFromScreen($bounds.Location, [System.Drawing.Point]::Empty, $bounds.Size)
                $g.Dispose()
                $shotPath = Join-Path $env:TEMP ("alisha_myscreen_" + (Get-Date).ToString("yyyyMMdd_HHmmss") + ".png")
                $bmp.Save($shotPath, [System.Drawing.Imaging.ImageFormat]::Png)
                $bmp.Dispose()
                Start-Process $shotPath
            }.GetNewClosure())
            $null = $btnRow.Children.Add($scrBtn)

            $appsBtn = New-Object System.Windows.Controls.Button
            $appsBtn.Content = "My Active Apps"
            $appsBtn.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#334155")
            $appsBtn.Foreground = [System.Windows.Media.Brushes]::White
            $appsBtn.BorderThickness = New-Object System.Windows.Thickness(0)
            $appsBtn.Padding = New-Object System.Windows.Thickness(8, 3, 8, 3)
            $appsBtn.FontSize = 10.5
            $appsBtn.Cursor = "Hand"
            $appsBtn.Add_Click({
                $active = Get-Process | Where-Object { $_.MainWindowTitle -ne "" } | Select-Object -ExpandProperty MainWindowTitle -Unique | Select-Object -First 12
                Add-ChatMessage -Sender "Alisha" -Text ("Your active windows:`n- " + ($active -join "`n- ")) -IsUser $false
            }.GetNewClosure())
            $null = $btnRow.Children.Add($appsBtn)
            $null = $rStack.Children.Add($btnRow)
        } elseif ($dev.IsGw) {
            $gwBtn = New-Object System.Windows.Controls.Button
            $gwBtn.Content = ("Open Router Admin (http://" + $dev.Ip + ")")
            $gwBtn.HorizontalAlignment = "Left"
            $gwBtn.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#0F766E")
            $gwBtn.Foreground = [System.Windows.Media.Brushes]::White
            $gwBtn.BorderThickness = New-Object System.Windows.Thickness(0)
            $gwBtn.Padding = New-Object System.Windows.Thickness(8, 3, 8, 3)
            $gwBtn.Margin = New-Object System.Windows.Thickness(0, 5, 0, 0)
            $gwBtn.FontSize = 10.5
            $gwBtn.Cursor = "Hand"
            $gwIp = $dev.Ip
            $gwBtn.Add_Click({ Start-RequestedUrl -RawSpec ("http://" + $gwIp) -PreferredBrowser "chrome" | Out-Null }.GetNewClosure())
            $null = $rStack.Children.Add($gwBtn)
        } elseif ($dev.Ports -match '\b3389\b') {
            $rdpBtn = New-Object System.Windows.Controls.Button
            $rdpBtn.Content = "Open Remote Desktop"
            $rdpBtn.HorizontalAlignment = "Left"
            $rdpBtn.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#4F46E5")
            $rdpBtn.Foreground = [System.Windows.Media.Brushes]::White
            $rdpBtn.BorderThickness = New-Object System.Windows.Thickness(0)
            $rdpBtn.Padding = New-Object System.Windows.Thickness(8, 3, 8, 3)
            $rdpBtn.Margin = New-Object System.Windows.Thickness(0, 5, 0, 0)
            $rdpBtn.FontSize = 10.5
            $rdpBtn.Cursor = "Hand"
            $rdpIp = $dev.Ip
            $rdpBtn.Add_Click({ Start-Process "mstsc.exe" -ArgumentList "/v:$rdpIp" }.GetNewClosure())
            $null = $rStack.Children.Add($rdpBtn)
        }

        $row.Child = $rStack
        $null = $panel.Children.Add($row)
    }

    $card.Child = $panel
    $null = $MessagesStack.Children.Add($card)
    if ($null -ne $autoPickedItem) {
        Add-MediaPlayerCard -Title $autoPickedItem.Title -Channel $autoPickedItem.Channel -VideoId $autoPickedItem.Id
    }
    $ChatScroll.ScrollToEnd()
}

# --- Universal USB Device Scanner, Deep Data Reader & PC Exporter ---
$script:UsbCoreScript = @'
if (-not ("WpdDirect" -as [type])) {
    try {
        Add-Type -TypeDefinition @"
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;

public class WpdDirect {
    [StructLayout(LayoutKind.Sequential, Pack=4)]
    public struct PROPERTYKEY {
        public Guid fmtid;
        public uint pid;
    }

    [ComImport, Guid("6848F6F2-3155-4F86-B6F5-263EEEAB3143"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IPortableDeviceValues {
        int GetCount(ref uint pcelt);
        int GetAt(uint index, ref PROPERTYKEY pKey, IntPtr pValue);
        int SetValue(ref PROPERTYKEY key, IntPtr pValue);
        int GetValue(ref PROPERTYKEY key, IntPtr pValue);
        int SetStringValue(ref PROPERTYKEY key, [MarshalAs(UnmanagedType.LPWStr)] string Value);
        int GetStringValue(ref PROPERTYKEY key, [MarshalAs(UnmanagedType.LPWStr)] out string pValue);
        int SetUnsignedIntegerValue(ref PROPERTYKEY key, uint Value);
        int GetUnsignedIntegerValue(ref PROPERTYKEY key, out uint pValue);
    }

    [ComImport, Guid("0C15D503-D017-47CE-9016-7B3F978721CC")]
    private class PortableDeviceValues { }

    [ComImport, Guid("728A21C5-3D9E-48D7-9810-864848F0F404")]
    private class PortableDeviceFTM { }

    [ComImport, Guid("625E2DF8-6392-4CF0-9AD1-3CFA5F17775C"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IPortableDevice {
        int Open([MarshalAs(UnmanagedType.LPWStr)] string pszPnPDeviceID, IPortableDeviceValues pClientInfo);
        int SendCommand(uint dwFlags, IPortableDeviceValues pParameters, out IPortableDeviceValues ppResults);
        int Content([MarshalAs(UnmanagedType.Interface)] out IPortableDeviceContent ppContent);
        int Capabilities(out IntPtr ppCapabilities);
        int Cancel();
        int Close();
    }

    [ComImport, Guid("6A96ED84-7C73-4480-9938-BF5AF477D426"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IPortableDeviceContent {
        int EnumObjects(uint dwFlags, [MarshalAs(UnmanagedType.LPWStr)] string pszParentObjectID, IPortableDeviceValues pFilter, out IntPtr ppenum);
        int Properties([MarshalAs(UnmanagedType.Interface)] out IPortableDeviceProperties ppProperties);
    }

    [ComImport, Guid("7F6D695C-03DF-4439-A809-59266BEEE3A6"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IPortableDeviceProperties {
        int GetSupportedProperties([MarshalAs(UnmanagedType.LPWStr)] string pszObjectID, out IntPtr ppKeys);
        int GetPropertyAttributes([MarshalAs(UnmanagedType.LPWStr)] string pszObjectID, ref PROPERTYKEY Key, out IntPtr ppAttributes);
        int GetValues([MarshalAs(UnmanagedType.LPWStr)] string pszObjectID, IntPtr pKeys, [MarshalAs(UnmanagedType.Interface)] out IPortableDeviceValues ppValues);
    }

    private static string TryStr(IPortableDeviceValues v, Guid g, uint pid) {
        try {
            PROPERTYKEY k = new PROPERTYKEY { fmtid = g, pid = pid };
            string s;
            if (v.GetStringValue(ref k, out s) == 0 && !string.IsNullOrEmpty(s)) return s.Trim();
        } catch {}
        return "";
    }
    private static string TryUint(IPortableDeviceValues v, Guid g, uint pid) {
        try {
            PROPERTYKEY k = new PROPERTYKEY { fmtid = g, pid = pid };
            uint u;
            if (v.GetUnsignedIntegerValue(ref k, out u) == 0) return u.ToString();
        } catch {}
        return "";
    }

    public static Dictionary<string, string> GetProps(string pnpPath) {
        var dict = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        try {
            var dev = (IPortableDevice)new PortableDeviceFTM();
            var ci = (IPortableDeviceValues)new PortableDeviceValues();
            if (dev.Open(pnpPath, ci) == 0) {
                IPortableDeviceContent content;
                if (dev.Content(out content) == 0) {
                    IPortableDeviceProperties props;
                    if (content.Properties(out props) == 0) {
                        IPortableDeviceValues vals;
                        if (props.GetValues("DEVICE", IntPtr.Zero, out vals) == 0) {
                            Guid gDev = new Guid("26D4979A-E643-4626-9E2B-736DC0C92FDC");
                            dict["FriendlyName"] = TryStr(vals, gDev, 12);
                            dict["Manufacturer"] = TryStr(vals, gDev, 7);
                            dict["Model"]        = TryStr(vals, gDev, 8);
                            dict["Firmware"]     = TryStr(vals, gDev, 3);
                            dict["SerialNumber"] = TryStr(vals, gDev, 9);
                            dict["PowerLevel"]   = TryUint(vals, gDev, 4);
                            dict["Protocol"]     = TryStr(vals, gDev, 6);
                        }
                    }
                }
                dev.Close();
            }
        } catch {}
        return dict;
    }
}
"@ -ErrorAction SilentlyContinue
    } catch {}
}

function Format-UsbBytes {
    param([double]$Bytes)
    if ($Bytes -le 0) { return "0 B" }
    if ($Bytes -ge 1TB) { return ("{0:N2} TB" -f ($Bytes / 1TB)) }
    if ($Bytes -ge 1GB) { return ("{0:N2} GB" -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ("{0:N1} MB" -f ($Bytes / 1MB)) }
    if ($Bytes -ge 1KB) { return ("{0:N1} KB" -f ($Bytes / 1KB)) }
    return ("{0:N0} B" -f $Bytes)
}

function Get-UsbVendorByVid {
    param([string]$Vid)
    if ([string]::IsNullOrWhiteSpace($Vid)) { return "" }
    $v = $Vid.Trim().ToUpper()
    $map = @{
        "05AC"="Apple (iPhone / iPad)"
        "04E8"="Samsung"
        "18D1"="Google / Android"
        "2717"="Xiaomi / Redmi / POCO"
        "22D9"="OPPO / OnePlus / Realme"
        "2D95"="vivo"
        "12D1"="Huawei / Honor"
        "22B8"="Motorola"
        "0FCE"="Sony"
        "0B05"="ASUS"
        "2A70"="OnePlus"
        "0E8D"="MediaTek / Android"
        "05C6"="Qualcomm / Android"
        "1782"="Unisoc / Android"
        "0781"="SanDisk"
        "0951"="Kingston"
        "090C"="Silicon Motion USB Flash"
        "058F"="Alcor Micro USB Storage"
        "13FE"="Phison USB Flash"
        "8564"="Transcend"
        "125F"="ADATA"
        "05DC"="Lexar"
        "1058"="Western Digital (WD)"
        "0BC2"="Seagate"
        "0480"="Toshiba External"
        "0930"="Toshiba"
        "152D"="JMicron USB Enclosure"
        "174C"="ASMedia USB Storage"
        "0BDA"="Realtek"
        "2341"="Arduino"
        "2A03"="Arduino"
        "1A86"="QinHeng CH340 USB-Serial"
        "10C4"="Silicon Labs CP210x Serial"
        "0403"="FTDI USB-Serial"
        "067B"="Prolific PL2303 Serial"
        "303A"="Espressif (ESP32)"
        "2E8A"="Raspberry Pi"
        "0483"="STMicroelectronics (STM32)"
        "16C0"="Teensy / V-USB"
        "046D"="Logitech"
        "1532"="Razer"
        "045E"="Microsoft"
        "1EA7"="2.4GHz Wireless USB Receiver"
        "0C45"="Sonix / Microdia USB"
        "1050"="Yubico (YubiKey)"
        "04A9"="Canon"
        "04B0"="Nikon"
        "054C"="Sony Camera / Media"
    }
    if ($map.ContainsKey($v)) { return $map[$v] }
    return ""
}

function Invoke-AdbHidden {
    param([string]$AdbExe, [string]$ArgString, [int]$TimeoutMs = 3500)
    if ([string]::IsNullOrWhiteSpace($AdbExe) -or -not (Test-Path -LiteralPath $AdbExe)) { return "" }
    try {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $AdbExe
        $psi.Arguments = $ArgString
        $psi.CreateNoWindow = $true
        $psi.UseShellExecute = $false
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
        $proc = [System.Diagnostics.Process]::Start($psi)
        $outTask = $proc.StandardOutput.ReadToEndAsync()
        if (-not $proc.WaitForExit($TimeoutMs)) {
            try { $proc.Kill() } catch {}
            return ""
        }
        $null = $outTask.Wait(500)
        return ([string]$outTask.Result).Trim()
    } catch {
        return ""
    }
}

function Find-AdbExecutable {
    $candidates = @(
        "C:\Android\Sdk\platform-tools\adb.exe",
        "$env:LOCALAPPDATA\Android\Sdk\platform-tools\adb.exe",
        "$env:USERPROFILE\AppData\Local\Android\Sdk\platform-tools\adb.exe"
    )
    foreach ($c in $candidates) {
        if (-not [string]::IsNullOrWhiteSpace($c) -and (Test-Path -LiteralPath $c)) { return $c }
    }
    try {
        $cmd = Get-Command adb.exe -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($null -ne $cmd -and -not [string]::IsNullOrWhiteSpace($cmd.Source)) { return $cmd.Source }
    } catch {}
    return ""
}

function Get-ReadableFilePreview {
    param([string]$FilePath, [int]$MaxChars = 1800)
    if (-not (Test-Path -LiteralPath $FilePath)) { return "" }
    $ext = [System.IO.Path]::GetExtension($FilePath).ToLower()
    $textExts = @(
        ".txt",".md",".csv",".tsv",".json",".xml",".yaml",".yml",".ini",".cfg",".conf",".env",".log",
        ".html",".htm",".css",".js",".ts",".jsx",".tsx",".py",".ps1",".bat",".cmd",".vbs",".sh",".sql",
        ".java",".cs",".cpp",".c",".h",".php",".rb",".go",".rs",".toml",".properties"
    )
    try {
        if ($textExts -contains $ext) {
            $fi = Get-Item -LiteralPath $FilePath -Force -ErrorAction Stop
            if ($fi.Length -le 0) { return "(empty file)" }
            if ($fi.Length -gt 2MB) {
                $fs = [System.IO.File]::OpenRead($FilePath)
                $buf = New-Object byte[] ([Math]::Min(8192, [int]$fi.Length))
                $read = $fs.Read($buf, 0, $buf.Length)
                $fs.Close()
                $txt = [System.Text.Encoding]::UTF8.GetString($buf, 0, $read)
            } else {
                $txt = Get-Content -LiteralPath $FilePath -Raw -Encoding UTF8 -ErrorAction Stop
            }
            if ([string]::IsNullOrWhiteSpace($txt)) { return "" }
            $txt = ($txt -replace "`0", "").Trim()
            if ($txt.Length -gt $MaxChars) { return ($txt.Substring(0, $MaxChars) + "`n...(truncated)") }
            return $txt
        } elseif ($ext -eq ".docx") {
            Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction SilentlyContinue
            $zip = [System.IO.Compression.ZipFile]::OpenRead($FilePath)
            try {
                $entry = $zip.Entries | Where-Object { $_.FullName -eq "word/document.xml" } | Select-Object -First 1
                if ($null -ne $entry) {
                    $sr = New-Object System.IO.StreamReader($entry.Open(), [System.Text.Encoding]::UTF8)
                    $xml = $sr.ReadToEnd()
                    $sr.Close()
                    $plain = $xml -replace '</w:p>', "`n" -replace '<w:tab/>', "`t" -replace '<[^>]+>', ''
                    $plain = [System.Net.WebUtility]::HtmlDecode($plain).Trim()
                    if ($plain.Length -gt $MaxChars) { return ($plain.Substring(0, $MaxChars) + "`n...(truncated)") }
                    return $plain
                }
            } finally {
                $zip.Dispose()
            }
        } elseif ($ext -eq ".xlsx") {
            Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction SilentlyContinue
            $zip = [System.IO.Compression.ZipFile]::OpenRead($FilePath)
            try {
                $parts = @()
                $ssEntry = $zip.Entries | Where-Object { $_.FullName -eq "xl/sharedStrings.xml" } | Select-Object -First 1
                if ($null -ne $ssEntry) {
                    $sr = New-Object System.IO.StreamReader($ssEntry.Open(), [System.Text.Encoding]::UTF8)
                    $xml = $sr.ReadToEnd()
                    $sr.Close()
                    $vals = ($xml -replace '</si>', " | " -replace '<[^>]+>', '')
                    $parts += [System.Net.WebUtility]::HtmlDecode($vals).Trim()
                }
                $plain = ($parts -join "`n").Trim()
                if ($plain.Length -gt $MaxChars) { return ($plain.Substring(0, $MaxChars) + "`n...(truncated)") }
                return $plain
            } finally {
                $zip.Dispose()
            }
        }
    } catch {}
    return ""
}

function Get-ConnectedUsbDevicesData {
    param([bool]$DeepRead = $true, [string]$TargetFilter = "all")

    try {
        $devices = [System.Collections.ArrayList]::new()
        $coveredVidPids = @{}
        $filterClean = if ([string]::IsNullOrWhiteSpace($TargetFilter)) { "all" } else { $TargetFilter.Trim() }

        # Pre-fetch PnP USB entities once (~500ms)
        $pnpUsb = @(Get-CimInstance Win32_PnPEntity -Filter "PNPDeviceID LIKE 'USB%' OR PNPDeviceID LIKE 'WPDBUSENUM%' OR PNPClass='WPD' OR PNPClass='Ports'" -ErrorAction SilentlyContinue)

        # ------------------------------------------------------------------
        # 1. USB Storage Drives (Flash Drives, SD Cards, External USB SSD/HDD)
        # ------------------------------------------------------------------
        $usbDriveLetters = @{}
        $usbDiskModels = @{}

        foreach ($di in ([System.IO.DriveInfo]::GetDrives())) {
            if ($di.DriveType -eq [System.IO.DriveType]::Removable) {
                $dl = $di.Name.TrimEnd('\').ToUpper()
                $usbDriveLetters[$dl] = $di
            }
        }

        $wmiUsbDisks = @(Get-CimInstance Win32_DiskDrive -Filter "InterfaceType='USB'" -ErrorAction SilentlyContinue)
        foreach ($ud in $wmiUsbDisks) {
            if ($ud.PNPDeviceID -match 'VID_([0-9A-Fa-f]{4})&PID_([0-9A-Fa-f]{4})') {
                $coveredVidPids[($Matches[1] + ":" + $Matches[2]).ToUpper()] = $true
            }
            try {
                $parts = @(Get-CimAssociatedInstance -InputObject $ud -ResultClassName Win32_DiskPartition -ErrorAction SilentlyContinue)
                foreach ($pt in $parts) {
                    $lds = @(Get-CimAssociatedInstance -InputObject $pt -ResultClassName Win32_LogicalDisk -ErrorAction SilentlyContinue)
                    foreach ($ld in $lds) {
                        $dl = ([string]$ld.DeviceID).TrimEnd('\').ToUpper()
                        if (-not [string]::IsNullOrWhiteSpace($dl)) {
                            $usbDiskModels[$dl] = ([string]$ud.Model).Trim()
                            if (-not $usbDriveLetters.ContainsKey($dl)) {
                                try { $usbDriveLetters[$dl] = [System.IO.DriveInfo]::new($dl) } catch {}
                            }
                        }
                    }
                }
            } catch {}
        }

        foreach ($p in $pnpUsb) {
            if (($p.PNPClass -eq "DiskDrive" -or $p.Service -eq "USBSTOR" -or $p.Service -eq "UASPStor") -and ($p.PNPDeviceID -match 'VID_([0-9A-Fa-f]{4})&PID_([0-9A-Fa-f]{4})')) {
                $coveredVidPids[($Matches[1] + ":" + $Matches[2]).ToUpper()] = $true
            }
        }

        foreach ($dl in ($usbDriveLetters.Keys | Sort-Object)) {
            $di = $usbDriveLetters[$dl]
            $rootPath = $dl + "\"
            if ($filterClean -ne "all" -and $filterClean.ToUpper().TrimEnd('\') -ne $dl -and $rootPath -notlike "*$filterClean*") {
                continue
            }

            if (-not $di.IsReady) {
                $null = $devices.Add([PSCustomObject]@{
                    Id            = "STORAGE:$dl"
                    Kind          = "Storage"
                    IsDataBearing = $false
                    Badge         = "USB DRIVE"
                    Title         = "USB Drive ($dl) - Not Ready / Empty Reader"
                    Subtitle      = "Insert media or unlock drive to read files"
                    Target        = $rootPath
                    AdbExe        = ""
                    StatsText     = "Drive $rootPath detected on USB bus, but no readable volume is mounted."
                    FileList      = @()
                    DataPreviews  = @()
                    Hint          = "Check if an SD card is inserted or if the partition is BitLocker-locked."
                })
                continue
            }

            $volLabel = if ([string]::IsNullOrWhiteSpace($di.VolumeLabel)) { "USB Storage" } else { $di.VolumeLabel }
            $hwModel = if ($usbDiskModels.ContainsKey($dl) -and -not [string]::IsNullOrWhiteSpace($usbDiskModels[$dl])) { $usbDiskModels[$dl] } else { "Removable USB Drive" }
            $totalBytes = [double]$di.TotalSize
            $freeBytes  = [double]$di.AvailableFreeSpace
            $usedBytes  = [Math]::Max(0, $totalBytes - $freeBytes)
            $fsName     = [string]$di.DriveFormat

            $skipDirs = @('$RECYCLE.BIN', 'System Volume Information', '.Trashes', '.Spotlight-V100', '.fseventsd', '$WINDOWS.~BT')
            $topItems = @(Get-ChildItem -LiteralPath $rootPath -Force -ErrorAction SilentlyContinue | Where-Object { $skipDirs -notcontains $_.Name })
            $topDirs  = @($topItems | Where-Object { $_.PSIsContainer } | Select-Object -ExpandProperty Name)

            # Fast bounded recursive walk (up to 1500 files) so even huge USB drives finish in <1s
            $allFiles = [System.Collections.ArrayList]::new()
            $dirQueue = [System.Collections.Generic.Queue[string]]::new()
            $dirQueue.Enqueue($rootPath)
            $folderCount = 0
            $truncatedScan = $false

            while ($dirQueue.Count -gt 0 -and $allFiles.Count -lt 1500) {
                $curDir = $dirQueue.Dequeue()
                $entries = @(Get-ChildItem -LiteralPath $curDir -Force -ErrorAction SilentlyContinue)
                foreach ($ent in $entries) {
                    if ($skipDirs -contains $ent.Name) { continue }
                    if ($ent.PSIsContainer) {
                        $folderCount++
                        if ($folderCount -lt 400) { $dirQueue.Enqueue($ent.FullName) }
                    } else {
                        $null = $allFiles.Add($ent)
                        if ($allFiles.Count -ge 1500) { $truncatedScan = $true; break }
                    }
                }
            }

            $catCounts = @{ Docs = 0; CodeData = 0; Images = 0; Videos = 0; Audio = 0; ArchivesApps = 0; Other = 0 }
            foreach ($f in $allFiles) {
                $ex = $f.Extension.ToLower()
                if ($ex -in @(".pdf",".doc",".docx",".xls",".xlsx",".ppt",".pptx",".odt",".rtf")) { $catCounts.Docs++ }
                elseif ($ex -in @(".txt",".md",".csv",".tsv",".json",".xml",".yaml",".yml",".ini",".cfg",".conf",".env",".log",".html",".htm",".css",".js",".ts",".py",".ps1",".bat",".sql",".java",".cs",".cpp",".c",".php",".go",".rs")) { $catCounts.CodeData++ }
                elseif ($ex -in @(".jpg",".jpeg",".png",".gif",".bmp",".webp",".heic",".raw",".svg",".ico")) { $catCounts.Images++ }
                elseif ($ex -in @(".mp4",".mkv",".mov",".avi",".webm",".wmv",".flv",".m4v")) { $catCounts.Videos++ }
                elseif ($ex -in @(".mp3",".wav",".flac",".m4a",".aac",".ogg",".wma")) { $catCounts.Audio++ }
                elseif ($ex -in @(".zip",".rar",".7z",".tar",".gz",".iso",".exe",".msi",".apk")) { $catCounts.ArchivesApps++ }
                else { $catCounts.Other++ }
            }

            $fileSummaryLines = @()
            foreach ($f in ($allFiles | Sort-Object LastWriteTime -Descending | Select-Object -First 60)) {
                $rel = $f.FullName.Substring($rootPath.Length)
                $fileSummaryLines += ("{0} ({1}, {2})" -f $rel, (Format-UsbBytes $f.Length), $f.LastWriteTime.ToString("yyyy-MM-dd HH:mm"))
            }

            $previews = @()
            if ($DeepRead) {
                $candidateFiles = @($allFiles | Where-Object {
                    $_.Extension.ToLower() -in @(
                        ".txt",".md",".csv",".tsv",".json",".xml",".yaml",".yml",".ini",".cfg",".conf",".env",".log",
                        ".html",".htm",".js",".ts",".py",".ps1",".bat",".sql",".java",".cs",".cpp",".c",".docx",".xlsx"
                    )
                } | Sort-Object LastWriteTime -Descending | Select-Object -First 12)

                foreach ($cf in $candidateFiles) {
                    $prv = Get-ReadableFilePreview -FilePath $cf.FullName -MaxChars 1600
                    if (-not [string]::IsNullOrWhiteSpace($prv)) {
                        $previews += [PSCustomObject]@{
                            Path    = $cf.FullName
                            RelPath = $cf.FullName.Substring($rootPath.Length)
                            Size    = (Format-UsbBytes $cf.Length)
                            Content = $prv
                        }
                    }
                }
            }

            $plusMark = if ($truncatedScan) { "+" } else { "" }
            $catParts = @()
            if ($catCounts.Docs -gt 0)         { $catParts += "Docs: $($catCounts.Docs)" }
            if ($catCounts.CodeData -gt 0)     { $catParts += "Text/Code/Data: $($catCounts.CodeData)" }
            if ($catCounts.Images -gt 0)       { $catParts += "Photos/Images: $($catCounts.Images)" }
            if ($catCounts.Videos -gt 0)       { $catParts += "Videos: $($catCounts.Videos)" }
            if ($catCounts.Audio -gt 0)        { $catParts += "Audio: $($catCounts.Audio)" }
            if ($catCounts.ArchivesApps -gt 0) { $catParts += "ZIP/Apps: $($catCounts.ArchivesApps)" }
            if ($catCounts.Other -gt 0)        { $catParts += "Other: $($catCounts.Other)" }

            $topDirTxt = if ($topDirs.Count -gt 0) { (($topDirs | Select-Object -First 10) -join ", ") } else { "(none)" }
            $stats = "Model: $hwModel | Format: $fsName`nTop Folders: $topDirTxt"
            if ($catParts.Count -gt 0) { $stats += "`nData Breakdown: " + ($catParts -join " | ") }
            if ($previews.Count -gt 0) { $stats += "`nAI Deep-Read: Extracted contents from $($previews.Count) readable file(s)." }

            $null = $devices.Add([PSCustomObject]@{
                Id            = "STORAGE:$dl"
                Kind          = "Storage"
                IsDataBearing = $true
                Badge         = "USB DRIVE"
                Title         = "$volLabel ($dl) - $hwModel"
                Subtitle      = ("{0} used of {1} ({2} free) | {3}{4} file(s), {5} folder(s)" -f (Format-UsbBytes $usedBytes), (Format-UsbBytes $totalBytes), (Format-UsbBytes $freeBytes), $allFiles.Count, $plusMark, $folderCount)
                Target        = $rootPath
                AdbExe        = ""
                StatsText     = $stats
                FileList      = $fileSummaryLines
                DataPreviews  = $previews
                Hint          = ""
            })
        }

        # ------------------------------------------------------------------
        # 2. Android Devices via ADB (USB Debugging)
        # ------------------------------------------------------------------
        $adbExe = Find-AdbExecutable
        $hasPotentialAndroidPnp = $false
        foreach ($p in $pnpUsb) {
            if ($p.PNPClass -in @("WPD","AndroidUsbDeviceClass","Modem","ADB") -or $p.Name -match '(?i)(Android|ADB|Samsung|Xiaomi|Redmi|POCO|OPPO|OnePlus|Realme|vivo|Huawei|Pixel|Motorola)') {
                $hasPotentialAndroidPnp = $true
                break
            }
        }
        $adbRunning = ($null -ne (Get-Process -Name "adb" -ErrorAction SilentlyContinue | Select-Object -First 1))
        if (-not [string]::IsNullOrWhiteSpace($adbExe) -and ($DeepRead -or $hasPotentialAndroidPnp -or $adbRunning)) {
            $adbOut = Invoke-AdbHidden -AdbExe $adbExe -ArgString "devices -l" -TimeoutMs 3500
            if (-not [string]::IsNullOrWhiteSpace($adbOut)) {
                $lines = @($adbOut -split "\r?\n" | Where-Object { $_ -and $_ -notmatch '^List of devices' -and $_ -notmatch '^\*' })
                foreach ($ln in $lines) {
                    if ($ln -match '^(\S+)\s+(device|unauthorized|offline)\b(.*)$') {
                        $serial = $Matches[1].Trim()
                        $state  = $Matches[2].Trim()
                        $extra  = $Matches[3].Trim()
                        if ($filterClean -ne "all" -and $filterClean -notmatch '(?i)^(adb|phone|android)$' -and $serial -notlike "*$filterClean*") {
                            continue
                        }

                        if ($state -ne "device") {
                            $null = $devices.Add([PSCustomObject]@{
                                Id            = "ADB:$serial"
                                Kind          = "ADB"
                                IsDataBearing = $false
                                Badge         = "ANDROID ADB"
                                Title         = "Android Device ($serial) - $state"
                                Subtitle      = "USB Debugging detected ($extra)"
                                Target        = $serial
                                AdbExe        = $adbExe
                                StatsText     = "Android ADB connection is '$state'."
                                FileList      = @()
                                DataPreviews  = @()
                                Hint          = "Unlock your Android phone screen and tap 'Allow USB Debugging' (check 'Always allow from this computer') to read all phone data."
                            })
                            continue
                        }

                        $brand   = Invoke-AdbHidden -AdbExe $adbExe -ArgString "-s `"$serial`" shell getprop ro.product.manufacturer" -TimeoutMs 2000
                        $model   = Invoke-AdbHidden -AdbExe $adbExe -ArgString "-s `"$serial`" shell getprop ro.product.model" -TimeoutMs 2000
                        $andVer  = Invoke-AdbHidden -AdbExe $adbExe -ArgString "-s `"$serial`" shell getprop ro.build.version.release" -TimeoutMs 2000
                        $patch   = Invoke-AdbHidden -AdbExe $adbExe -ArgString "-s `"$serial`" shell getprop ro.build.version.security_patch" -TimeoutMs 2000
                        $battRaw = Invoke-AdbHidden -AdbExe $adbExe -ArgString "-s `"$serial`" shell dumpsys battery" -TimeoutMs 2500
                        $battLvl = if ($battRaw -match 'level:\s*(\d+)') { $Matches[1] + "%" } else { "N/A" }
                        $dfRaw   = Invoke-AdbHidden -AdbExe $adbExe -ArgString "-s `"$serial`" shell df -h /sdcard" -TimeoutMs 2500
                        $dfLine  = @($dfRaw -split "\r?\n" | Select-Object -Last 1)[0]
                        $storTxt = if ($dfLine -and $dfLine -notmatch 'Filesystem') { ($dfLine -replace '\s+', ' ') } else { "Internal Storage (/sdcard)" }

                        $pkgsRaw = Invoke-AdbHidden -AdbExe $adbExe -ArgString "-s `"$serial`" shell pm list packages -3" -TimeoutMs 3000
                        $pkgs    = @($pkgsRaw -split "\r?\n" | Where-Object { $_ -match '^package:' } | ForEach-Object { $_ -replace '^package:', '' })

                        $sdFilesRaw = Invoke-AdbHidden -AdbExe $adbExe -ArgString "-s `"$serial`" shell `"ls -la /sdcard/Download /sdcard/Documents /sdcard/DCIM/Camera /sdcard/Pictures 2>/dev/null`"" -TimeoutMs 3500
                        $sdFileList = @($sdFilesRaw -split "\r?\n" | Where-Object { $_ -and $_ -notmatch '^total\s+' -and $_ -notmatch '\s\.\.?$' } | Select-Object -First 60)

                        $adbPreviews = @()
                        if ($DeepRead) {
                            $findTxt = Invoke-AdbHidden -AdbExe $adbExe -ArgString "-s `"$serial`" shell `"ls -1 /sdcard/Download/* /sdcard/Documents/* 2>/dev/null`"" -TimeoutMs 2500
                            $txtPaths = @($findTxt -split "\r?\n" | Where-Object { $_ -match '\.(txt|md|json|csv|xml|log|html|py|js|ini|yaml|yml)$' } | Select-Object -First 8)
                            foreach ($tp in $txtPaths) {
                                $cleanTp = $tp.Trim()
                                $catTxt = Invoke-AdbHidden -AdbExe $adbExe -ArgString "-s `"$serial`" shell `"head -c 1600 '$cleanTp' 2>/dev/null`"" -TimeoutMs 2000
                                if (-not [string]::IsNullOrWhiteSpace($catTxt)) {
                                    $adbPreviews += [PSCustomObject]@{
                                        Path    = $cleanTp
                                        RelPath = $cleanTp
                                        Size    = "ADB Read"
                                        Content = $catTxt
                                    }
                                }
                            }
                        }

                        $dispName = (($brand + " " + $model).Trim())
                        if ([string]::IsNullOrWhiteSpace($dispName)) { $dispName = "Android Phone ($serial)" }
                        $sampleApps = if ($pkgs.Count -gt 0) { (($pkgs | Select-Object -First 10) -join ", ") } else { "(none)" }
                        $stats = "Android $andVer (Security Patch: $patch) | Battery: $battLvl | Serial: $serial`nStorage (/sdcard): $storTxt`nInstalled User Apps ($($pkgs.Count)): $sampleApps"

                        $null = $devices.Add([PSCustomObject]@{
                            Id            = "ADB:$serial"
                            Kind          = "ADB"
                            IsDataBearing = $true
                            Badge         = "ANDROID ADB"
                            Title         = "$dispName (Android $andVer)"
                            Subtitle      = "Battery: $battLvl | User Apps: $($pkgs.Count) | Storage items listed: $($sdFileList.Count)"
                            Target        = $serial
                            AdbExe        = $adbExe
                            StatsText     = $stats
                            FileList      = $sdFileList
                            DataPreviews  = $adbPreviews
                            Hint          = ""
                        })
                    }
                }
            }
        }

        # ------------------------------------------------------------------
        # 3. MTP / PTP Portable Devices (iPhone, iPad, Android MTP, Cameras)
        # ------------------------------------------------------------------
        try {
            $shell = New-Object -ComObject Shell.Application
            $thisPc = $shell.NameSpace(17)
            if ($null -ne $thisPc) {
                foreach ($item in @($thisPc.Items())) {
                    if ($item.IsFileSystem) { continue }
                    $itemPath = [string]$item.Path
                    $itemType = [string]$item.Type
                    $itemName = [string]$item.Name
                    # Match real WPD / MTP / PTP USB portable devices (skip virtual Windows system folders)
                    $isPortable = ($itemPath -match '(?i)usb#|wpdbusenum') -or ($itemType -match '(?i)(Phone|Portable|Camera|Media Player|Tablet|iPad|iPhone)')
                    if (-not $isPortable) { continue }
                    if ($filterClean -ne "all" -and $filterClean -notmatch '(?i)^(mtp|phone|iphone|ipad|android)$' -and $itemName -notlike "*$filterClean*") {
                        continue
                    }

                    $mtpVid = ""
                    $mtpPid = ""
                    $hwUdid = ""
                    if ($itemPath -match '(?i)vid_([0-9a-f]{4})&pid_([0-9a-f]{4})') {
                        $mtpVid = $Matches[1].ToUpper()
                        $mtpPid = $Matches[2].ToUpper()
                        $coveredVidPids[($mtpVid + ":" + $mtpPid)] = $true
                        foreach ($pu in $pnpUsb) {
                            if ($pu.PNPDeviceID -match ("(?i)^USB\\VID_" + $mtpVid + "&PID_" + $mtpPid + "\\([^&\\]+)$")) {
                                $hwUdid = $Matches[1]
                                break
                            }
                        }
                    }

                    # Direct WPD/PTP hardware & OS telemetry (works on Apple iPhone, iPad, Android MTP, Cameras)
                    $wpdFw = ""; $wpdSerial = ""; $wpdModel = ""; $wpdMfg = ""; $wpdBatt = ""
                    if ("WpdDirect" -as [type]) {
                        try {
                            $rawWpdId = ($itemPath -replace '^::\{[^\}]+\}\\', '')
                            $wpdDict = [WpdDirect]::GetProps($rawWpdId)
                            if ($null -ne $wpdDict) {
                                $wpdFw     = [string]$wpdDict["Firmware"]
                                $wpdSerial = [string]$wpdDict["SerialNumber"]
                                $wpdModel  = [string]$wpdDict["Model"]
                                $wpdMfg    = [string]$wpdDict["Manufacturer"]
                                $wpdBatt   = [string]$wpdDict["PowerLevel"]
                            }
                        } catch {}
                    }

                    $isApple = ($mtpVid -eq "05AC") -or ($itemName -match '(?i)(iPhone|iPad)') -or ($wpdMfg -match '(?i)Apple')
                    $osLabel = if (-not [string]::IsNullOrWhiteSpace($wpdFw)) {
                        if ($isApple) { "iOS $wpdFw" } else { "Firmware/OS: $wpdFw" }
                    } else { "" }

                    $telemetryParts = @()
                    if (-not [string]::IsNullOrWhiteSpace($wpdMfg))    { $telemetryParts += "Manufacturer: $wpdMfg" }
                    if (-not [string]::IsNullOrWhiteSpace($osLabel))   { $telemetryParts += $osLabel }
                    if (-not [string]::IsNullOrWhiteSpace($wpdSerial)) { $telemetryParts += "Serial: $wpdSerial" }
                    if (-not [string]::IsNullOrWhiteSpace($wpdBatt))   { $telemetryParts += "Battery: $wpdBatt%" }
                    $telemetryLine = ($telemetryParts -join " | ")
                    if (-not [string]::IsNullOrWhiteSpace($hwUdid)) {
                        $udidLbl = if ($isApple) { "Apple UDID" } else { "USB Hardware ID" }
                        $telemetryLine = ($telemetryLine + "`n" + $udidLbl + ": " + $hwUdid).Trim()
                    }

                    $rootFolder = $item.GetFolder
                    $storages = if ($null -ne $rootFolder) { @($rootFolder.Items()) } else { @() }

                    if ($storages.Count -eq 0) {
                        $null = $devices.Add([PSCustomObject]@{
                            Id            = "MTP:$itemName`:$wpdSerial"
                            Kind          = "MTP"
                            IsDataBearing = $true
                            Badge         = if ($isApple) { "APPLE iPHONE / iOS" } else { "PHONE / MTP" }
                            Title         = if (-not [string]::IsNullOrWhiteSpace($osLabel)) { "$itemName ($osLabel)" } else { "$itemName ($itemType)" }
                            Subtitle      = "Connected via USB - Storage Locked" + (if ($wpdSerial) { " | Serial: $wpdSerial" } else { "" })
                            Target        = $itemPath
                            AdbExe        = ""
                            StatsText     = ($telemetryLine + "`nDevice '$itemName' is plugged in via USB, waiting for screen unlock/permission.").Trim()
                            FileList      = @()
                            DataPreviews  = @()
                            Hint          = "Unlock your $itemName screen and tap 'Allow' / 'Trust This Computer' (or select 'File Transfer / MTP') so Alisha can read all photos, videos & files."
                        })
                        continue
                    }

                    $storageNames = @()
                    $storageCapSummaries = @()
                    $mtpFileLines = [System.Collections.ArrayList]::new()
                    $mtpPreviews  = @()
                    $totalVisibleItems = 0
                    $tempStageDir = Join-Path $env:TEMP ("alisha_mtp_stage_" + [Guid]::NewGuid().ToString("N").Substring(0, 8))

                    foreach ($st in $storages) {
                        $stName = [string]$st.Name
                        $storageNames += $stName
                        $totSz  = try { ([string]$rootFolder.GetDetailsOf($st, 2)).Trim() } catch { "" }
                        $freeSz = try { ([string]$rootFolder.GetDetailsOf($st, 3)).Trim() } catch { "" }
                        $pctFul = try { ([string]$rootFolder.GetDetailsOf($st, 4)).Trim() } catch { "" }
                        if (-not [string]::IsNullOrWhiteSpace($totSz)) {
                            $capStr = "${stName}: $totSz total"
                            if (-not [string]::IsNullOrWhiteSpace($freeSz)) { $capStr += ", $freeSz free" }
                            if (-not [string]::IsNullOrWhiteSpace($pctFul)) { $capStr += " ($pctFul full)" }
                            $storageCapSummaries += $capStr
                        }

                        $stFolder = $st.GetFolder
                        if ($null -eq $stFolder) { continue }
                        $topChildren = @($stFolder.Items())
                        foreach ($ch in $topChildren) {
                            $chName = [string]$ch.Name
                            $totalVisibleItems++
                            if ($ch.IsFolder) {
                                $subF = $ch.GetFolder
                                $subItems = if ($null -ne $subF) { @($subF.Items()) } else { @() }
                                $null = $mtpFileLines.Add("[Folder] $stName\$chName ($($subItems.Count) item(s))")
                                foreach ($si in ($subItems | Select-Object -First 25)) {
                                    $siName = [string]$si.Name
                                    if ($si.IsFolder) {
                                        $deepF = $si.GetFolder
                                        $deepItems = if ($null -ne $deepF) { @($deepF.Items()) } else { @() }
                                        $null = $mtpFileLines.Add("  [Folder] $stName\$chName\$siName ($($deepItems.Count) item(s))")
                                        foreach ($di2 in ($deepItems | Select-Object -First 20)) {
                                            $fSz = try { ([string]$deepF.GetDetailsOf($di2, 2)).Trim() } catch { "" }
                                            $fDt = try { ([string]$deepF.GetDetailsOf($di2, 3)).Trim() } catch { "" }
                                            $meta = (@($fSz, $fDt) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) -join ", "
                                            $metaSuffix = if ($meta) { " ($meta)" } else { "" }
                                            $null = $mtpFileLines.Add("    $stName\$chName\$siName\$($di2.Name)$metaSuffix")
                                            $totalVisibleItems++
                                        }
                                    } else {
                                        $fSz = try { ([string]$subF.GetDetailsOf($si, 2)).Trim() } catch { "" }
                                        $fDt = try { ([string]$subF.GetDetailsOf($si, 3)).Trim() } catch { "" }
                                        $meta = (@($fSz, $fDt) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) -join ", "
                                        $metaSuffix = if ($meta) { " ($meta)" } else { "" }
                                        $null = $mtpFileLines.Add("  $stName\$chName\$siName$metaSuffix")
                                        $totalVisibleItems++
                                        if ($DeepRead -and $mtpPreviews.Count -lt 6 -and $siName -match '\.(txt|md|csv|json|xml|log|ini|html|py|js|docx|xlsx)$') {
                                            try {
                                                if (-not (Test-Path -LiteralPath $tempStageDir)) {
                                                    $null = New-Item -ItemType Directory -Path $tempStageDir -Force
                                                }
                                                $stageShell = $shell.NameSpace($tempStageDir)
                                                $stageShell.CopyHere($si, 20)
                                                $stagedFile = Join-Path $tempStageDir $siName
                                                $waitTry = 0
                                                while (-not (Test-Path -LiteralPath $stagedFile) -and $waitTry -lt 12) {
                                                    Start-Sleep -Milliseconds 100
                                                    $waitTry++
                                                }
                                                if (Test-Path -LiteralPath $stagedFile) {
                                                    $prv = Get-ReadableFilePreview -FilePath $stagedFile -MaxChars 1400
                                                    if (-not [string]::IsNullOrWhiteSpace($prv)) {
                                                        $mtpPreviews += [PSCustomObject]@{
                                                            Path    = "$itemName\$stName\$chName\$siName"
                                                            RelPath = "$stName\$chName\$siName"
                                                            Size    = if ($fSz) { $fSz } else { "MTP Read" }
                                                            Content = $prv
                                                        }
                                                    }
                                                }
                                            } catch {}
                                        }
                                    }
                                }
                            } else {
                                $null = $mtpFileLines.Add("$stName\$chName")
                            }
                        }
                    }

                    if (Test-Path -LiteralPath $tempStageDir) {
                        try { Remove-Item -LiteralPath $tempStageDir -Recurse -Force -ErrorAction SilentlyContinue } catch {}
                    }

                    $capDisplay = if ($storageCapSummaries.Count -gt 0) { ($storageCapSummaries -join " | ") } else { "Storage: " + ($storageNames -join ", ") }
                    $stats = ($telemetryLine + "`n" + $capDisplay).Trim()
                    if ($mtpPreviews.Count -gt 0) {
                        $stats += "`nAI Deep-Read: Extracted contents from $($mtpPreviews.Count) file(s) on device."
                    }

                    $mtpHint = ""
                    if ($totalVisibleItems -eq 0) {
                        $mtpHint = "Hardware & storage capacity read! Folder contents (DCIM photos/videos) show 0 items while locked - unlock your $itemName screen and tap 'Allow' / 'Trust' on the popup, then click Rescan."
                    }

                    $subHeader = if ($storageCapSummaries.Count -gt 0) {
                        "$capDisplay | $totalVisibleItems+ visible folder/file entries"
                    } else {
                        ("Storage: {0} | {1}+ visible folder/file entries" -f ($storageNames -join ", "), $totalVisibleItems)
                    }

                    $null = $devices.Add([PSCustomObject]@{
                        Id            = "MTP:$itemName`:$wpdSerial"
                        Kind          = "MTP"
                        IsDataBearing = $true
                        Badge         = if ($isApple) { "APPLE iPHONE / iOS" } else { "PHONE / MTP" }
                        Title         = if (-not [string]::IsNullOrWhiteSpace($osLabel)) { "$itemName ($osLabel)" } else { "$itemName ($itemType)" }
                        Subtitle      = $subHeader
                        Target        = $itemPath
                        AdbExe        = ""
                        StatsText     = $stats
                        FileList      = @($mtpFileLines | Select-Object -First 65)
                        DataPreviews  = $mtpPreviews
                        Hint          = $mtpHint
                    })
                }
            }
        } catch {}

        # ------------------------------------------------------------------
        # 4. USB Serial / Microcontroller / IoT Ports (COMx)
        # ------------------------------------------------------------------
        foreach ($p in $pnpUsb) {
            if ($p.PNPClass -eq "Ports" -or $p.Name -match '\((COM\d+)\)') {
                $comName = if ($p.Name -match '\((COM\d+)\)') { $Matches[1].ToUpper() } else { "" }
                if ([string]::IsNullOrWhiteSpace($comName)) { continue }
                if ($filterClean -ne "all" -and $filterClean.ToUpper() -ne $comName -and $p.Name -notlike "*$filterClean*") {
                    continue
                }
                if ($p.PNPDeviceID -match 'VID_([0-9A-Fa-f]{4})&PID_([0-9A-Fa-f]{4})') {
                    $coveredVidPids[($Matches[1] + ":" + $Matches[2]).ToUpper()] = $true
                }

                $serialSample = ""
                $usedBaud = 0
                if ($DeepRead) {
                    foreach ($baud in @(115200, 9600)) {
                        $sp = $null
                        try {
                            $sp = New-Object System.IO.Ports.SerialPort($comName, $baud, [System.IO.Ports.Parity]::None, 8, [System.IO.Ports.StopBits]::One)
                            $sp.ReadTimeout = 350
                            $sp.DtrEnable = $true
                            $sp.Open()
                            Start-Sleep -Milliseconds 400
                            $avail = $sp.BytesToRead
                            if ($avail -gt 0) {
                                $serialSample = $sp.ReadExisting().Trim()
                                $usedBaud = $baud
                            }
                            $sp.Close()
                            if (-not [string]::IsNullOrWhiteSpace($serialSample)) { break }
                        } catch {
                            try { if ($null -ne $sp -and $sp.IsOpen) { $sp.Close() } } catch {}
                        }
                    }
                }

                $serPreviews = @()
                if (-not [string]::IsNullOrWhiteSpace($serialSample)) {
                    if ($serialSample.Length -gt 1600) { $serialSample = $serialSample.Substring(0, 1600) + "`n...(truncated)" }
                    $serPreviews += [PSCustomObject]@{
                        Path    = "$comName ($usedBaud baud)"
                        RelPath = "$comName live stream"
                        Size    = "$($serialSample.Length) chars"
                        Content = $serialSample
                    }
                }

                $stats = "Port: $comName | Manufacturer: $($p.Manufacturer) | Hardware ID: $($p.PNPDeviceID)"
                $stats += if (-not [string]::IsNullOrWhiteSpace($serialSample)) { "`nLive Serial Telemetry Captured ($usedBaud baud)!" } else { "`nPort ready (no active text stream detected during quick probe, or port idle/in-use)." }

                $null = $devices.Add([PSCustomObject]@{
                    Id            = "SERIAL:$comName"
                    Kind          = "Serial"
                    IsDataBearing = $true
                    Badge         = "USB SERIAL"
                    Title         = [string]$p.Name
                    Subtitle      = "USB COM Port: $comName | Status: $($p.Status)"
                    Target        = $comName
                    AdbExe        = ""
                    StatsText     = $stats
                    FileList      = @()
                    DataPreviews  = $serPreviews
                    Hint          = ""
                })
            }
        }

        # ------------------------------------------------------------------
        # 5. External USB Hardware & Phones in Charging-Only / Locked Mode
        # ------------------------------------------------------------------
        $hwGroups = @{}
        foreach ($p in $pnpUsb) {
            $idStr = [string]$p.PNPDeviceID
            if ($idStr -notmatch '^USB\\VID_([0-9A-Fa-f]{4})&PID_([0-9A-Fa-f]{4})') { continue }
            $vid = $Matches[1].ToUpper()
            $pidHex = $Matches[2].ToUpper()
            $vpKey = "$vid`:$pidHex"
            if ($coveredVidPids.ContainsKey($vpKey)) { continue }

            $nm = [string]$p.Name
            $mfg = [string]$p.Manufacturer
            # Skip internal built-in laptop components (root hubs, integrated webcams, internal keyboard RGB ITE, internal BT)
            if ($nm -match '(?i)(Root Hub|Host Controller|Integrated Camera|EasyCamera|Camera DFU|IR Camera|ITE Device|Fingerprint|Goodix|Synaptics|ELAN)') { continue }
            if ($vid -in @("174F","5986","04F2","048D")) { continue }
            if ($p.PNPClass -eq "Bluetooth" -and $nm -match '(?i)(Realtek|Intel|MediaTek|Qualcomm)') { continue }

            if (-not $hwGroups.ContainsKey($vpKey)) {
                $hwGroups[$vpKey] = [PSCustomObject]@{
                    Vid      = $vid
                    Pid      = $pidHex
                    Names    = [System.Collections.ArrayList]::new()
                    Classes  = [System.Collections.ArrayList]::new()
                    Mfg      = $mfg
                    Status   = [string]$p.Status
                    DeviceId = $idStr
                }
            }
            $grp = $hwGroups[$vpKey]
            if (-not [string]::IsNullOrWhiteSpace($nm) -and $nm -ne "USB Composite Device" -and (-not $grp.Names.Contains($nm))) {
                $null = $grp.Names.Add($nm)
            }
            $cls = [string]$p.PNPClass
            if (-not [string]::IsNullOrWhiteSpace($cls) -and $cls -ne "USB" -and (-not $grp.Classes.Contains($cls))) {
                $null = $grp.Classes.Add($cls)
            }
        }

        foreach ($vpKey in ($hwGroups.Keys | Sort-Object)) {
            $g = $hwGroups[$vpKey]
            $vendorHint = Get-UsbVendorByVid -Vid $g.Vid
            $bestName = if ($g.Names.Count -gt 0) { ($g.Names -join " / ") } else { "USB Device" }
            if (-not [string]::IsNullOrWhiteSpace($vendorHint) -and $bestName -notlike "*$vendorHint*") {
                $dispTitle = "$bestName ($vendorHint)"
            } else {
                $dispTitle = $bestName
            }
            if ($filterClean -ne "all" -and $dispTitle -notlike "*$filterClean*" -and $vpKey -notlike "*$filterClean*") {
                continue
            }

            $clsTxt = if ($g.Classes.Count -gt 0) { ($g.Classes -join ", ") } else { "USB Peripheral" }
            $serialTail = ""
            if ($g.DeviceId -match '^USB\\[^\\]+\\(.+)$') {
                $tail = $Matches[1]
                if ($tail -notmatch '&') { $serialTail = " | Hardware Serial: $tail" }
            }

            $isPhoneVid = ($g.Vid -in @("05AC","04E8","18D1","2717","22D9","2D95","12D1","22B8","0FCE","2A70","0E8D","05C6","1782"))
            $hintTxt = if ($isPhoneVid) {
                "Phone detected on USB bus, but file transfer is not enabled yet. Unlock your phone and select 'File Transfer (MTP)' or 'Allow / Trust This Computer' to read all files."
            } else { "" }

            $null = $devices.Add([PSCustomObject]@{
                Id            = "HW:$vpKey"
                Kind          = "Hardware"
                IsDataBearing = $false
                Badge         = if ($isPhoneVid) { "PHONE (LOCKED)" } else { "USB HARDWARE" }
                Title         = $dispTitle
                Subtitle      = "VID:$($g.Vid) PID:$($g.Pid) | Class: $clsTxt | Status: $($g.Status)"
                Target        = $g.DeviceId
                AdbExe        = ""
                StatsText     = ("Hardware ID: USB\VID_{0}&PID_{1}{2}`nManufacturer: {3} | Class: {4}" -f $g.Vid, $g.Pid, $serialTail, $g.Mfg, $clsTxt)
                FileList      = @()
                DataPreviews  = @()
                Hint          = $hintTxt
            })
        }

        # ------------------------------------------------------------------
        # Build Clean AI Context Summary ([LIVE_USB_DATA])
        # ------------------------------------------------------------------
        $sb = New-Object System.Text.StringBuilder
        $null = $sb.AppendLine("=== LIVE CONNECTED USB DEVICES & EXTRACTED DATA ===")
        if ($devices.Count -eq 0) {
            $null = $sb.AppendLine("No external USB storage drive, phone (MTP/ADB), serial port, or external USB device is currently detected.")
            $null = $sb.AppendLine("Tip: If a phone is plugged in via a power-only USB cable, use a data-capable USB cable and select 'File Transfer (MTP)' on the phone.")
        } else {
            $idx = 1
            foreach ($d in $devices) {
                $null = $sb.AppendLine("`n[$idx] [$($d.Badge)] $($d.Title)")
                $null = $sb.AppendLine("    Summary: $($d.Subtitle)")
                foreach ($sl in ($d.StatsText -split "`n")) {
                    $null = $sb.AppendLine("    $sl")
                }
                if (-not [string]::IsNullOrWhiteSpace($d.Hint)) {
                    $null = $sb.AppendLine("    Action Needed: $($d.Hint)")
                }
                if ($d.FileList -and $d.FileList.Count -gt 0) {
                    $null = $sb.AppendLine("    Files / Folders Found ($($d.FileList.Count) shown):")
                    foreach ($fl in ($d.FileList | Select-Object -First 40)) {
                        $null = $sb.AppendLine("      - $fl")
                    }
                }
                if ($d.DataPreviews -and $d.DataPreviews.Count -gt 0) {
                    $null = $sb.AppendLine("    Extracted File / Stream Contents:")
                    foreach ($pv in $d.DataPreviews) {
                        $null = $sb.AppendLine("      --- FILE: $($pv.Path) ($($pv.Size)) ---")
                        $null = $sb.AppendLine($pv.Content)
                        $null = $sb.AppendLine("      --- END FILE ---")
                    }
                }
                $idx++
            }
        }

        $aiTxt = $sb.ToString()
        if ($aiTxt.Length -gt 14500) {
            $aiTxt = $aiTxt.Substring(0, 14500) + "`n...(additional USB data truncated for context window)"
        }

        return [PSCustomObject]@{
            Ok            = $true
            Devices       = @($devices)
            DataBearing   = @($devices | Where-Object { $_.IsDataBearing }).Count
            AiContextText = $aiTxt
        }
    } catch {
        return [PSCustomObject]@{
            Ok            = $false
            Error         = $_.Exception.Message
            Devices       = @()
            DataBearing   = 0
            AiContextText = "USB scan error: " + $_.Exception.Message
        }
    }
}

function Export-UsbDeviceDataToPc {
    param(
        [string]$Kind = "ALL",
        [string]$Target = "all",
        [string]$DeviceTitle = "USB_Device",
        [string]$AdbExe = "",
        [string]$CustomDest = "",
        [bool]$PhotosOnly = $false
    )
    try {
        if (-not [string]::IsNullOrWhiteSpace($CustomDest)) {
            $destDir = $CustomDest.Trim().Trim('"')
            if ($destDir -match 'YourUsername') {
                $destDir = Join-Path ([Environment]::GetFolderPath("Desktop")) "photo"
            }
            if (-not (Test-Path -LiteralPath $destDir)) {
                $null = New-Item -ItemType Directory -Path $destDir -Force
            }
        } else {
            $baseOut = Join-Path $env:USERPROFILE "Downloads\Alisha_USB_Data"
            if (-not (Test-Path -LiteralPath $baseOut)) {
                $null = New-Item -ItemType Directory -Path $baseOut -Force
            }
            $safeTitle = (($DeviceTitle -replace '[^\w\-\.]', '_') -replace '_+', '_').Trim('_')
            if ([string]::IsNullOrWhiteSpace($safeTitle)) { $safeTitle = "USB_Device" }
            if ($safeTitle.Length -gt 40) { $safeTitle = $safeTitle.Substring(0, 40) }
            $stamp = (Get-Date).ToString("yyyyMMdd_HHmmss")
            $destDir = Join-Path $baseOut ("{0}_{1}" -f $safeTitle, $stamp)
            $null = New-Item -ItemType Directory -Path $destDir -Force
        }

        $copiedCount = 0
        $copiedBytes = [double]0
        $notes = [System.Collections.ArrayList]::new()

        if ($Kind -eq "ALL") {
            $scan = Get-ConnectedUsbDevicesData -DeepRead $true -TargetFilter $Target
            if (-not $PhotosOnly) {
                $reportFile = Join-Path $destDir "All_USB_Devices_Full_Report.txt"
                [System.IO.File]::WriteAllText($reportFile, $scan.AiContextText, [System.Text.UTF8Encoding]::new($false))
                $copiedCount++
            }

            foreach ($dev in $scan.Devices) {
                if ($PhotosOnly -and $dev.Kind -eq "Hardware") { continue }
                $subRes = Export-UsbDeviceDataToPc -Kind $dev.Kind -Target $dev.Target -DeviceTitle $dev.Title -AdbExe $dev.AdbExe -CustomDest $CustomDest -PhotosOnly $PhotosOnly
                if ($subRes.Ok) {
                    $copiedCount += $subRes.CopiedCount
                    $copiedBytes += $subRes.CopiedBytes
                    $null = $notes.Add("$($dev.Title) -> $($subRes.DestDir) ($($subRes.CopiedCount) item(s))")
                }
            }
            return [PSCustomObject]@{
                Ok          = $true
                DestDir     = $destDir
                CopiedCount = $copiedCount
                CopiedBytes = $copiedBytes
                SizeText    = (Format-UsbBytes $copiedBytes)
                Summary     = ("Exported data to: $destDir`n" + ($notes -join "`n")).Trim()
            }
        }

        if ($Kind -eq "Storage") {
            $srcRoot = $Target
            if (-not $srcRoot.EndsWith("\")) { $srcRoot += "\" }
            if (-not (Test-Path -LiteralPath $srcRoot)) {
                return [PSCustomObject]@{ Ok = $false; Error = "USB drive path not accessible: $srcRoot" }
            }

            $skipDirs = @('$RECYCLE.BIN', 'System Volume Information', '.Trashes', '.Spotlight-V100', '.fseventsd', '$WINDOWS.~BT')
            $invLines = [System.Collections.ArrayList]::new()
            $null = $invLines.Add("USB Storage Backup Report - $DeviceTitle ($srcRoot)")
            $null = $invLines.Add("Exported: " + (Get-Date).ToString("yyyy-MM-dd HH:mm:ss"))
            $null = $invLines.Add("------------------------------------------------------------")

            $dirQueue = [System.Collections.Generic.Queue[string]]::new()
            $dirQueue.Enqueue($srcRoot)
            $maxTotalCopy = 4GB

            while ($dirQueue.Count -gt 0) {
                $cur = $dirQueue.Dequeue()
                $items = @(Get-ChildItem -LiteralPath $cur -Force -ErrorAction SilentlyContinue)
                foreach ($it in $items) {
                    if ($skipDirs -contains $it.Name) { continue }
                    $rel = $it.FullName.Substring($srcRoot.Length)
                    $outPath = Join-Path (Join-Path $destDir "Files") $rel
                    if ($it.PSIsContainer) {
                        if (-not (Test-Path -LiteralPath $outPath)) {
                            $null = New-Item -ItemType Directory -Path $outPath -Force
                        }
                        $dirQueue.Enqueue($it.FullName)
                    } else {
                        $null = $invLines.Add(("{0} | {1} | {2}" -f $rel, (Format-UsbBytes $it.Length), $it.LastWriteTime.ToString("yyyy-MM-dd HH:mm:ss")))
                        if (($copiedBytes + $it.Length) -le $maxTotalCopy) {
                            $parentDir = [System.IO.Path]::GetDirectoryName($outPath)
                            if (-not (Test-Path -LiteralPath $parentDir)) {
                                $null = New-Item -ItemType Directory -Path $parentDir -Force
                            }
                            try {
                                Copy-Item -LiteralPath $it.FullName -Destination $outPath -Force -ErrorAction Stop
                                $copiedCount++
                                $copiedBytes += $it.Length
                            } catch {
                                $null = $notes.Add("Skipped locked file: $rel")
                            }
                        } else {
                            $null = $notes.Add("Recorded in inventory (exceeded 4 GB quick-export cap): $rel")
                        }
                    }
                }
            }

            $repPath = Join-Path $destDir "USB_Drive_Inventory_Report.txt"
            [System.IO.File]::WriteAllLines($repPath, [string[]]$invLines.ToArray(), [System.Text.UTF8Encoding]::new($false))

            return [PSCustomObject]@{
                Ok          = $true
                DestDir     = $destDir
                CopiedCount = $copiedCount
                CopiedBytes = $copiedBytes
                SizeText    = (Format-UsbBytes $copiedBytes)
                Summary     = ("Copied $copiedCount file(s) (" + (Format-UsbBytes $copiedBytes) + ") from $srcRoot to $destDir")
            }
        }

        if ($Kind -eq "ADB") {
            $adb = if (-not [string]::IsNullOrWhiteSpace($AdbExe)) { $AdbExe } else { Find-AdbExecutable }
            if ([string]::IsNullOrWhiteSpace($adb)) {
                return [PSCustomObject]@{ Ok = $false; Error = "adb.exe not found." }
            }
            $props   = Invoke-AdbHidden -AdbExe $adb -ArgString "-s `"$Target`" shell getprop" -TimeoutMs 5000
            $batt    = Invoke-AdbHidden -AdbExe $adb -ArgString "-s `"$Target`" shell dumpsys battery" -TimeoutMs 3500
            $storage = Invoke-AdbHidden -AdbExe $adb -ArgString "-s `"$Target`" shell df -h" -TimeoutMs 3500
            $apps    = Invoke-AdbHidden -AdbExe $adb -ArgString "-s `"$Target`" shell pm list packages -f -3" -TimeoutMs 5000
            $netInfo = Invoke-AdbHidden -AdbExe $adb -ArgString "-s `"$Target`" shell ip addr show" -TimeoutMs 3000

            $infoReport = "=== ANDROID ADB FULL DEVICE REPORT ($DeviceTitle / $Target) ===`n" +
                          "Exported: $((Get-Date).ToString('yyyy-MM-dd HH:mm:ss'))`n`n" +
                          "--- BATTERY ---`n$batt`n`n--- STORAGE ---`n$storage`n`n--- NETWORK ---`n$netInfo`n`n--- USER APPS ---`n$apps`n`n--- SYSTEM PROPERTIES ---`n$props"
            [System.IO.File]::WriteAllText((Join-Path $destDir "Android_Full_Device_Report.txt"), $infoReport, [System.Text.UTF8Encoding]::new($false))
            $copiedCount++

            foreach ($remoteDir in @("/sdcard/Download", "/sdcard/Documents", "/sdcard/Pictures", "/sdcard/DCIM/Camera")) {
                $chk = Invoke-AdbHidden -AdbExe $adb -ArgString "-s `"$Target`" shell `"ls -A '$remoteDir' 2>/dev/null`"" -TimeoutMs 2500
                if (-not [string]::IsNullOrWhiteSpace($chk)) {
                    $subName = ($remoteDir -replace '^/sdcard/', '' -replace '/', '_')
                    $localSub = Join-Path $destDir $subName
                    $null = New-Item -ItemType Directory -Path $localSub -Force
                    $null = Invoke-AdbHidden -AdbExe $adb -ArgString "-s `"$Target`" pull `"$remoteDir/.`" `"$localSub`"" -TimeoutMs 60000
                }
            }

            $pulledFiles = @(Get-ChildItem -LiteralPath $destDir -Recurse -File -ErrorAction SilentlyContinue)
            $copiedCount = $pulledFiles.Count
            $sumObj = ($pulledFiles | Measure-Object -Property Length -Sum)
            $copiedBytes = if ($null -ne $sumObj -and $null -ne $sumObj.Sum) { [double]$sumObj.Sum } else { 0 }

            return [PSCustomObject]@{
                Ok          = $true
                DestDir     = $destDir
                CopiedCount = $copiedCount
                CopiedBytes = $copiedBytes
                SizeText    = (Format-UsbBytes $copiedBytes)
                Summary     = ("Pulled $copiedCount file(s) (" + (Format-UsbBytes $copiedBytes) + ") & full Android telemetry report to $destDir")
            }
        }

        if ($Kind -eq "MTP") {
            if (-not $PhotosOnly) {
                $mtpScan = Get-ConnectedUsbDevicesData -DeepRead $true -TargetFilter "mtp"
                [System.IO.File]::WriteAllText((Join-Path $destDir "Device_Full_Telemetry_and_Inventory.txt"), $mtpScan.AiContextText, [System.Text.UTF8Encoding]::new($false))
            }

            $shell = New-Object -ComObject Shell.Application
            $thisPc = $shell.NameSpace(17)
            $devItem = $null
            foreach ($it in @($thisPc.Items())) {
                if (-not $it.IsFileSystem -and ($it.Path -eq $Target -or $DeviceTitle -like "*$($it.Name)*")) {
                    $devItem = $it
                    break
                }
            }
            if ($null -eq $devItem) {
                return [PSCustomObject]@{ Ok = $false; Error = "MTP portable device is disconnected." }
            }
            $rootF = $devItem.GetFolder
            $storages = if ($null -ne $rootF) { @($rootF.Items()) } else { @() }

            if ($PhotosOnly) {
                $destNs = $shell.NameSpace($destDir)
                $existingBase = @{}
                foreach ($ef in (Get-ChildItem -LiteralPath $destDir -File -ErrorAction SilentlyContinue)) {
                    $existingBase[$ef.BaseName.ToLower()] = $true
                }
                $totalCopiedHere = 0
                foreach ($st in $storages) {
                    $stFolder = $st.GetFolder
                    if ($null -eq $stFolder) { continue }
                    foreach ($ch in @($stFolder.Items())) {
                        if ($ch.Name -match '(?i)^(DCIM|Pictures|Camera)$' -and $ch.IsFolder) {
                            $subF = $ch.GetFolder
                            if ($null -eq $subF) { continue }
                            $subList = @($subF.Items() | Sort-Object Name -Descending)
                            $sIdx = 0
                            foreach ($si in $subList) {
                                $sIdx++
                                if ($si.IsFolder) {
                                    $deepF = $si.GetFolder
                                    if ($null -eq $deepF) { continue }
                                    foreach ($ph in @($deepF.Items())) {
                                        if (-not $ph.IsFolder -and ($ph.Type -match '(?i)(JPG|JPEG|PNG|HEIC|HEIF|GIF|WEBP|DNG|RAW|BMP|TIF|TIFF|Image|Photo)' -or $ph.Name -match '(?i)\.(jpg|jpeg|png|heic|heif|gif|webp|dng|raw|bmp|tiff?)$')) {
                                            $bKey = [System.IO.Path]::GetFileNameWithoutExtension($ph.Name).ToLower()
                                            if (-not $existingBase.ContainsKey($bKey)) {
                                                try {
                                                    $destNs.CopyHere($ph, 20)
                                                    $existingBase[$bKey] = $true
                                                    $totalCopiedHere++
                                                    if ($null -ne $__usbProgress) {
                                                        $__usbProgress.text = "[$sIdx/$($subList.Count)] $($si.Name): +$totalCopiedHere photos"
                                                    }
                                                } catch {}
                                            }
                                        }
                                    }
                                } elseif ($si.Type -match '(?i)(JPG|JPEG|PNG|HEIC|HEIF|GIF|WEBP|DNG|RAW|BMP|TIF|TIFF|Image|Photo)' -or $si.Name -match '(?i)\.(jpg|jpeg|png|heic|heif|gif|webp|dng|raw|bmp|tiff?)$') {
                                    $bKey = [System.IO.Path]::GetFileNameWithoutExtension($si.Name).ToLower()
                                    if (-not $existingBase.ContainsKey($bKey)) {
                                        try {
                                            $destNs.CopyHere($si, 20)
                                            $existingBase[$bKey] = $true
                                            $totalCopiedHere++
                                        } catch {}
                                    }
                                }
                            }
                        }
                    }
                }
            } else {
                foreach ($st in $storages) {
                    $stFolder = $st.GetFolder
                    if ($null -eq $stFolder) { continue }
                    $stChildren = @($stFolder.Items())
                    if ($stChildren.Count -eq 0) { continue }

                    $stOut = Join-Path $destDir (($st.Name -replace '[^\w\- ]', '_').Trim())
                    $null = New-Item -ItemType Directory -Path $stOut -Force
                    $stShellOut = $shell.NameSpace($stOut)

                    foreach ($ch in $stChildren) {
                        if ($ch.Name -match '(?i)^(Android)$') { continue }
                        try {
                            $stShellOut.CopyHere($ch, 20)
                        } catch {}
                    }
                }
            }

            $pulledFiles = @(Get-ChildItem -LiteralPath $destDir -Recurse -File -ErrorAction SilentlyContinue)
            $copiedCount = $pulledFiles.Count
            $sumObj = ($pulledFiles | Measure-Object -Property Length -Sum)
            $copiedBytes = if ($null -ne $sumObj -and $null -ne $sumObj.Sum) { [double]$sumObj.Sum } else { 0 }
            $extraNote = if ($copiedCount -le 1) { " (Saved telemetry report; unlock phone & tap 'Allow/Trust' to export DCIM photos/videos as well.)" } else { "" }

            return [PSCustomObject]@{
                Ok          = $true
                DestDir     = $destDir
                CopiedCount = $copiedCount
                CopiedBytes = $copiedBytes
                SizeText    = (Format-UsbBytes $copiedBytes)
                Summary     = ("Exported $copiedCount file(s) (" + (Format-UsbBytes $copiedBytes) + ") from $($devItem.Name) to $destDir" + $extraNote)
            }
        }

        if ($Kind -eq "Serial") {
            $sample = ""
            foreach ($baud in @(115200, 9600)) {
                $sp = $null
                try {
                    $sp = New-Object System.IO.Ports.SerialPort($Target, $baud, [System.IO.Ports.Parity]::None, 8, [System.IO.Ports.StopBits]::One)
                    $sp.ReadTimeout = 500
                    $sp.DtrEnable = $true
                    $sp.Open()
                    Start-Sleep -Milliseconds 2000
                    if ($sp.BytesToRead -gt 0) {
                        $sample = "=== Baud $baud ===`n" + $sp.ReadExisting()
                    }
                    $sp.Close()
                    if (-not [string]::IsNullOrWhiteSpace($sample)) { break }
                } catch {
                    try { if ($null -ne $sp -and $sp.IsOpen) { $sp.Close() } } catch {}
                }
            }
            $rep = "USB Serial Port Report: $DeviceTitle ($Target)`nCaptured: $((Get-Date).ToString('yyyy-MM-dd HH:mm:ss'))`n`n" +
                   (if ([string]::IsNullOrWhiteSpace($sample)) { "(No serial bytes transmitted during 2s capture window.)" } else { $sample })
            $outFile = Join-Path $destDir ("Serial_Capture_" + $Target + ".txt")
            [System.IO.File]::WriteAllText($outFile, $rep, [System.Text.UTF8Encoding]::new($false))
            return [PSCustomObject]@{
                Ok          = $true
                DestDir     = $destDir
                CopiedCount = 1
                CopiedBytes = $rep.Length
                SizeText    = (Format-UsbBytes $rep.Length)
                Summary     = "Saved live USB Serial capture & hardware report to $outFile"
            }
        }

        # Hardware descriptor dump fallback
        $pnpItems = @(Get-CimInstance Win32_PnPEntity -Filter "PNPDeviceID LIKE 'USB%'" -ErrorAction SilentlyContinue |
                      Where-Object { $_.PNPDeviceID -like "*$Target*" -or $_.Name -like "*$DeviceTitle*" })
        $hwTxt = ($pnpItems | Select-Object Name, PNPClass, Manufacturer, Status, Service, PNPDeviceID | Format-List | Out-String)
        if ([string]::IsNullOrWhiteSpace($hwTxt)) { $hwTxt = "Device: $DeviceTitle`nHardware ID: $Target" }
        $outFile = Join-Path $destDir "USB_Hardware_Descriptor_Report.txt"
        [System.IO.File]::WriteAllText($outFile, $hwTxt, [System.Text.UTF8Encoding]::new($false))
        return [PSCustomObject]@{
            Ok          = $true
            DestDir     = $destDir
            CopiedCount = 1
            CopiedBytes = $hwTxt.Length
            SizeText    = (Format-UsbBytes $hwTxt.Length)
            Summary     = "Saved USB hardware descriptor report to $outFile"
        }
    } catch {
        return [PSCustomObject]@{ Ok = $false; Error = $_.Exception.Message }
    }
}
'@

function Invoke-UsbExportAsync {
    param(
        [string]$Kind = "ALL",
        [string]$Target = "all",
        [string]$DeviceTitle = "All_USB_Devices",
        [string]$AdbExe = "",
        [string]$CustomDest = "",
        [bool]$PhotosOnly = $false
    )

    $StatusText.Text = if ($PhotosOnly) { "  -  Copying photos to PC..." } else { "  -  Copying USB data to PC..." }
    Set-HologramMood -PoseFile "pose4.png" -SpeechText ("Getting data from " + $DeviceTitle + "...") -LockMood $true

    $prog = [hashtable]::Synchronized(@{ text = "Scanning device folders..."; done = $false })

    $rs = [runspacefactory]::CreateRunspace()
    $rs.ApartmentState = "STA"
    $rs.Open()
    $rs.SessionStateProxy.SetVariable("__usbKind", $Kind)
    $rs.SessionStateProxy.SetVariable("__usbTarget", $Target)
    $rs.SessionStateProxy.SetVariable("__usbTitle", $DeviceTitle)
    $rs.SessionStateProxy.SetVariable("__usbAdb", $AdbExe)
    $rs.SessionStateProxy.SetVariable("__usbDest", $CustomDest)
    $rs.SessionStateProxy.SetVariable("__usbPhotosOnly", $PhotosOnly)
    $rs.SessionStateProxy.SetVariable("__usbProgress", $prog)

    $ps = [PowerShell]::Create()
    $ps.Runspace = $rs
    $null = $ps.AddScript($script:UsbCoreScript + "`nExport-UsbDeviceDataToPc -Kind `$__usbKind -Target `$__usbTarget -DeviceTitle `$__usbTitle -AdbExe `$__usbAdb -CustomDest `$__usbDest -PhotosOnly `$__usbPhotosOnly")

    $handle = $ps.BeginInvoke()
    $expTimer = New-Object System.Windows.Threading.DispatcherTimer
    $expTimer.Interval = [TimeSpan]::FromMilliseconds(350)
    $expTimer.Add_Tick({
        if (-not $handle.IsCompleted) {
            if (-not [string]::IsNullOrWhiteSpace($prog.text)) {
                $StatusText.Text = "  -  " + $prog.text
            }
            return
        }
        $expTimer.Stop()
        try {
            $res = $ps.EndInvoke($handle) | Select-Object -Last 1
            if ($null -ne $res -and $res.Ok) {
                Add-ChatMessage -Sender "Alisha" -Text ("USB Data Export Complete!`n" + $res.Summary) -IsUser $false
                $savedLbl = if ($PhotosOnly) { "Saved " + $res.CopiedCount + " photo(s)!" } else { "Saved " + $res.CopiedCount + " item(s)!" }
                Set-HologramMood -PoseFile "pose3.png" -SpeechText $savedLbl -LockMood $true
                $StatusText.Text = "  -  $savedLbl"
                if (Test-Path -LiteralPath $res.DestDir) {
                    Start-Process "explorer.exe" -ArgumentList "`"$($res.DestDir)`""
                }
            } else {
                $streamErr = if ($ps.Streams.Error.Count -gt 0) { ($ps.Streams.Error[0].Exception.Message) } else { "" }
                $errMsg = if ($null -ne $res -and $res.Error) { $res.Error } elseif ($streamErr) { $streamErr } else { "Could not export USB data." }
                Add-ChatMessage -Sender "Alisha" -Text ("USB Export failed: " + $errMsg) -IsUser $false
                Set-HologramMood -PoseFile "pose5.png" -SpeechText $errMsg -LockMood $true
                $StatusText.Text = "  -  Ready"
            }
        } finally {
            $ps.Dispose()
            $rs.Close()
            $rs.Dispose()
        }
    }.GetNewClosure())
    $expTimer.Start()
}

function Add-UsbDevicesCard {
    param($ScanResult)

    if ($null -eq $ScanResult -or (-not $ScanResult.Ok)) {
        $errTxt = if ($null -ne $ScanResult) { $ScanResult.Error } else { "Unknown error" }
        Add-ChatMessage -Sender "Alisha" -Text ("USB scan failed: " + $errTxt) -IsUser $false
        return
    }

    $card = New-Object System.Windows.Controls.Border
    $card.CornerRadius = New-Object System.Windows.CornerRadius(10)
    $card.Padding = New-Object System.Windows.Thickness(10)
    $card.Margin = New-Object System.Windows.Thickness(0, 0, 0, 8)
    $card.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#0F172A")
    $card.BorderBrush = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#10B981")
    $card.BorderThickness = New-Object System.Windows.Thickness(1)

    $panel = New-Object System.Windows.Controls.StackPanel

    $topRow = New-Object System.Windows.Controls.Grid
    $topRow.Margin = New-Object System.Windows.Thickness(0, 0, 0, 8)
    $c1 = New-Object System.Windows.Controls.ColumnDefinition; $c1.Width = New-Object System.Windows.GridLength(1, [System.Windows.GridUnitType]::Star)
    $c2 = New-Object System.Windows.Controls.ColumnDefinition; $c2.Width = [System.Windows.GridLength]::Auto
    $null = $topRow.ColumnDefinitions.Add($c1)
    $null = $topRow.ColumnDefinitions.Add($c2)

    $hdr = New-Object System.Windows.Controls.TextBlock
    $devCnt = @($ScanResult.Devices).Count
    $hdr.Text = ("USB Connected Devices: " + $devCnt + " detected")
    $hdr.Foreground = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#34D399")
    $hdr.FontSize = 12
    $hdr.FontWeight = "SemiBold"
    $hdr.VerticalAlignment = "Center"
    [System.Windows.Controls.Grid]::SetColumn($hdr, 0)
    $null = $topRow.Children.Add($hdr)

    $topBtnStack = New-Object System.Windows.Controls.StackPanel
    $topBtnStack.Orientation = "Horizontal"
    [System.Windows.Controls.Grid]::SetColumn($topBtnStack, 1)

    if ($devCnt -gt 0) {
        $allCopyBtn = New-Object System.Windows.Controls.Button
        $allCopyBtn.Content = "Get All Data to PC"
        $allCopyBtn.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#059669")
        $allCopyBtn.Foreground = [System.Windows.Media.Brushes]::White
        $allCopyBtn.BorderThickness = New-Object System.Windows.Thickness(0)
        $allCopyBtn.Padding = New-Object System.Windows.Thickness(7, 3, 7, 3)
        $allCopyBtn.Margin = New-Object System.Windows.Thickness(0, 0, 5, 0)
        $allCopyBtn.FontSize = 10.5
        $allCopyBtn.Cursor = "Hand"
        $allCopyBtn.Add_Click({
            Invoke-UsbExportAsync -Kind "ALL" -Target "all" -DeviceTitle "All_USB_Devices"
        }.GetNewClosure())
        $null = $topBtnStack.Children.Add($allCopyBtn)
    }

    $rescanBtn = New-Object System.Windows.Controls.Button
    $rescanBtn.Content = "Rescan"
    $rescanBtn.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#334155")
    $rescanBtn.Foreground = [System.Windows.Media.Brushes]::White
    $rescanBtn.BorderThickness = New-Object System.Windows.Thickness(0)
    $rescanBtn.Padding = New-Object System.Windows.Thickness(7, 3, 7, 3)
    $rescanBtn.FontSize = 10.5
    $rescanBtn.Cursor = "Hand"
    $rescanBtn.Add_Click({
        Invoke-UsbScanAsync -DeepRead $true -AskAiSummary $false
    }.GetNewClosure())
    $null = $topBtnStack.Children.Add($rescanBtn)
    $null = $topRow.Children.Add($topBtnStack)
    $null = $panel.Children.Add($topRow)

    if ($devCnt -eq 0) {
        $emptyBox = New-Object System.Windows.Controls.TextBlock
        $emptyBox.Text = "No external USB flash drive, external HDD/SSD, phone (MTP/ADB), or USB peripheral was detected.`n- Plug in your USB drive or phone using a data-capable USB cable.`n- On Android/iPhone, unlock the screen and choose 'File Transfer (MTP)' or 'Trust This Computer', then click Rescan."
        $emptyBox.Foreground = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#CBD5E1")
        $emptyBox.FontSize = 11
        $emptyBox.TextWrapping = "Wrap"
        $null = $panel.Children.Add($emptyBox)
    }

    foreach ($dev in $ScanResult.Devices) {
        $row = New-Object System.Windows.Controls.Border
        $row.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#1E293B")
        $row.CornerRadius = New-Object System.Windows.CornerRadius(8)
        $row.Padding = New-Object System.Windows.Thickness(8, 7, 8, 7)
        $row.Margin = New-Object System.Windows.Thickness(0, 0, 0, 6)

        $rStack = New-Object System.Windows.Controls.StackPanel

        $titleLine = New-Object System.Windows.Controls.TextBlock
        $titleLine.Text = ("[" + $dev.Badge + "]  " + $dev.Title)
        $titleLine.Foreground = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#F8FAFC")
        $titleLine.FontSize = 12
        $titleLine.FontWeight = "SemiBold"
        $titleLine.TextWrapping = "Wrap"
        $null = $rStack.Children.Add($titleLine)

        $subLine = New-Object System.Windows.Controls.TextBlock
        $subLine.Text = $dev.Subtitle
        $subLine.Foreground = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#38BDF8")
        $subLine.FontSize = 10.5
        $subLine.TextWrapping = "Wrap"
        $subLine.Margin = New-Object System.Windows.Thickness(0, 2, 0, 0)
        $null = $rStack.Children.Add($subLine)

        if (-not [string]::IsNullOrWhiteSpace($dev.StatsText)) {
            $stLine = New-Object System.Windows.Controls.TextBlock
            $stLine.Text = $dev.StatsText
            $stLine.Foreground = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#94A3B8")
            $stLine.FontSize = 10.5
            $stLine.TextWrapping = "Wrap"
            $stLine.Margin = New-Object System.Windows.Thickness(0, 3, 0, 0)
            $null = $rStack.Children.Add($stLine)
        }

        if (-not [string]::IsNullOrWhiteSpace($dev.Hint)) {
            $hintLine = New-Object System.Windows.Controls.TextBlock
            $hintLine.Text = ("Tip: " + $dev.Hint)
            $hintLine.Foreground = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#FBBF24")
            $hintLine.FontSize = 10.5
            $hintLine.TextWrapping = "Wrap"
            $hintLine.Margin = New-Object System.Windows.Thickness(0, 4, 0, 0)
            $null = $rStack.Children.Add($hintLine)
        }

        if ($dev.FileList -and $dev.FileList.Count -gt 0) {
            $sampleTxt = "Sample Data / Files:`n- " + (($dev.FileList | Select-Object -First 8) -join "`n- ")
            if ($dev.FileList.Count -gt 8) {
                $sampleTxt += "`n... (+" + ($dev.FileList.Count - 8) + " more listed)"
            }
            $flBlock = New-Object System.Windows.Controls.TextBlock
            $flBlock.Text = $sampleTxt
            $flBlock.Foreground = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#CBD5E1")
            $flBlock.FontSize = 10
            $flBlock.FontFamily = New-Object System.Windows.Media.FontFamily("Consolas")
            $flBlock.TextWrapping = "Wrap"
            $flBlock.Margin = New-Object System.Windows.Thickness(0, 4, 0, 0)
            $null = $rStack.Children.Add($flBlock)
        }

        $btnWrap = New-Object System.Windows.Controls.WrapPanel
        $btnWrap.Orientation = "Horizontal"
        $btnWrap.Margin = New-Object System.Windows.Thickness(0, 6, 0, 0)

        $dKind  = [string]$dev.Kind
        $dTarg  = [string]$dev.Target
        $dTitle = [string]$dev.Title
        $dAdb   = [string]$dev.AdbExe
        $dFiles = @($dev.FileList)

        $aiReadBtn = New-Object System.Windows.Controls.Button
        $aiReadBtn.Content = "Read All Data with AI"
        $aiReadBtn.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#2563EB")
        $aiReadBtn.Foreground = [System.Windows.Media.Brushes]::White
        $aiReadBtn.BorderThickness = New-Object System.Windows.Thickness(0)
        $aiReadBtn.Padding = New-Object System.Windows.Thickness(8, 3, 8, 3)
        $aiReadBtn.Margin = New-Object System.Windows.Thickness(0, 0, 6, 4)
        $aiReadBtn.FontSize = 10.5
        $aiReadBtn.Cursor = "Hand"
        $aiReadBtn.Add_Click({
            Send-UserCommand -UserText ("Read, inspect, and summarize all files, contents, and device data from my plugged-in USB device: " + $dTitle)
        }.GetNewClosure())
        $null = $btnWrap.Children.Add($aiReadBtn)

        $copyPcBtn = New-Object System.Windows.Controls.Button
        $copyPcBtn.Content = if ($dev.IsDataBearing) { "Copy All Data to PC" } else { "Save Hardware Report" }
        $copyPcBtn.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#059669")
        $copyPcBtn.Foreground = [System.Windows.Media.Brushes]::White
        $copyPcBtn.BorderThickness = New-Object System.Windows.Thickness(0)
        $copyPcBtn.Padding = New-Object System.Windows.Thickness(8, 3, 8, 3)
        $copyPcBtn.Margin = New-Object System.Windows.Thickness(0, 0, 6, 4)
        $copyPcBtn.FontSize = 10.5
        $copyPcBtn.Cursor = "Hand"
        $copyPcBtn.Add_Click({
            Invoke-UsbExportAsync -Kind $dKind -Target $dTarg -DeviceTitle $dTitle -AdbExe $dAdb
        }.GetNewClosure())
        $null = $btnWrap.Children.Add($copyPcBtn)

        if ($dKind -eq "Storage" -and (Test-Path -LiteralPath $dTarg)) {
            $openBtn = New-Object System.Windows.Controls.Button
            $openBtn.Content = "Open Drive"
            $openBtn.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#334155")
            $openBtn.Foreground = [System.Windows.Media.Brushes]::White
            $openBtn.BorderThickness = New-Object System.Windows.Thickness(0)
            $openBtn.Padding = New-Object System.Windows.Thickness(8, 3, 8, 3)
            $openBtn.Margin = New-Object System.Windows.Thickness(0, 0, 6, 4)
            $openBtn.FontSize = 10.5
            $openBtn.Cursor = "Hand"
            $openBtn.Add_Click({
                Start-Process "explorer.exe" -ArgumentList "`"$dTarg`""
            }.GetNewClosure())
            $null = $btnWrap.Children.Add($openBtn)
        } elseif ($dKind -eq "MTP") {
            $openMtpBtn = New-Object System.Windows.Controls.Button
            $openMtpBtn.Content = "Open in Explorer"
            $openMtpBtn.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#334155")
            $openMtpBtn.Foreground = [System.Windows.Media.Brushes]::White
            $openMtpBtn.BorderThickness = New-Object System.Windows.Thickness(0)
            $openMtpBtn.Padding = New-Object System.Windows.Thickness(8, 3, 8, 3)
            $openMtpBtn.Margin = New-Object System.Windows.Thickness(0, 0, 6, 4)
            $openMtpBtn.FontSize = 10.5
            $openMtpBtn.Cursor = "Hand"
            $openMtpBtn.Add_Click({
                try { Start-Process "explorer.exe" -ArgumentList "`"$dTarg`"" } catch { Start-Process "explorer.exe" -ArgumentList "shell:MyComputerFolder" }
            }.GetNewClosure())
            $null = $btnWrap.Children.Add($openMtpBtn)
        } elseif ($dKind -eq "ADB" -and $dev.IsDataBearing -and (-not [string]::IsNullOrWhiteSpace($dAdb))) {
            $shotBtn = New-Object System.Windows.Controls.Button
            $shotBtn.Content = "Phone Screen"
            $shotBtn.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#0284C7")
            $shotBtn.Foreground = [System.Windows.Media.Brushes]::White
            $shotBtn.BorderThickness = New-Object System.Windows.Thickness(0)
            $shotBtn.Padding = New-Object System.Windows.Thickness(8, 3, 8, 3)
            $shotBtn.Margin = New-Object System.Windows.Thickness(0, 0, 6, 4)
            $shotBtn.FontSize = 10.5
            $shotBtn.Cursor = "Hand"
            $shotBtn.Add_Click({
                $shotOut = Join-Path $env:TEMP ("alisha_adb_screen_" + (Get-Date).ToString("yyyyMMdd_HHmmss") + ".png")
                $psi = New-Object System.Diagnostics.ProcessStartInfo
                $psi.FileName = $dAdb
                $psi.Arguments = "-s `"$dTarg`" exec-out screencap -p"
                $psi.CreateNoWindow = $true
                $psi.UseShellExecute = $false
                $psi.RedirectStandardOutput = $true
                $p = [System.Diagnostics.Process]::Start($psi)
                $fs = [System.IO.File]::Create($shotOut)
                $p.StandardOutput.BaseStream.CopyTo($fs)
                $fs.Close()
                $null = $p.WaitForExit(5000)
                if ((Test-Path -LiteralPath $shotOut) -and ((Get-Item -LiteralPath $shotOut).Length -gt 100)) {
                    Start-Process $shotOut
                } else {
                    Add-ChatMessage -Sender "Alisha" -Text "Could not capture phone screenshot (screen may be protected or locked)." -IsUser $false
                }
            }.GetNewClosure())
            $null = $btnWrap.Children.Add($shotBtn)
        }

        if ($dFiles.Count -gt 8) {
            $listAllBtn = New-Object System.Windows.Controls.Button
            $listAllBtn.Content = ("Show All Listed (" + $dFiles.Count + ")")
            $listAllBtn.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#475569")
            $listAllBtn.Foreground = [System.Windows.Media.Brushes]::White
            $listAllBtn.BorderThickness = New-Object System.Windows.Thickness(0)
            $listAllBtn.Padding = New-Object System.Windows.Thickness(8, 3, 8, 3)
            $listAllBtn.Margin = New-Object System.Windows.Thickness(0, 0, 6, 4)
            $listAllBtn.FontSize = 10.5
            $listAllBtn.Cursor = "Hand"
            $listAllBtn.Add_Click({
                Add-ChatMessage -Sender "Alisha" -Text ("Files / Folders on " + $dTitle + ":`n- " + ($dFiles -join "`n- ")) -IsUser $false
            }.GetNewClosure())
            $null = $btnWrap.Children.Add($listAllBtn)
        }

        $null = $rStack.Children.Add($btnWrap)
        $row.Child = $rStack
        $null = $panel.Children.Add($row)
    }

    $card.Child = $panel
    $null = $MessagesStack.Children.Add($card)
    $ChatScroll.ScrollToEnd()
}

function Invoke-UsbScanAsync {
    param(
        [bool]$DeepRead = $true,
        [string]$TargetFilter = "all",
        [bool]$AskAiSummary = $false,
        [bool]$OpenChat = $true
    )

    if ($OpenChat -and $ChatPanel.Visibility -eq "Collapsed") {
        Toggle-ChatPanel
    }

    $StatusText.Text = "  -  Scanning USB devices & data..."
    Set-HologramMood -PoseFile "pose4.png" -SpeechText "Reading connected USB devices..." -LockMood $true

    $rs = [runspacefactory]::CreateRunspace()
    $rs.ApartmentState = "STA"
    $rs.Open()
    $rs.SessionStateProxy.SetVariable("__usbDeep", $DeepRead)
    $rs.SessionStateProxy.SetVariable("__usbFilt", $TargetFilter)

    $ps = [PowerShell]::Create()
    $ps.Runspace = $rs
    $null = $ps.AddScript($script:UsbCoreScript + "`nGet-ConnectedUsbDevicesData -DeepRead `$__usbDeep -TargetFilter `$__usbFilt")

    $handle = $ps.BeginInvoke()
    $scanStarted = [DateTime]::UtcNow
    $usbTimer = New-Object System.Windows.Threading.DispatcherTimer
    $usbTimer.Interval = [TimeSpan]::FromMilliseconds(150)
    $usbTimer.Add_Tick({
        if (-not $handle.IsCompleted -and (([DateTime]::UtcNow - $scanStarted).TotalSeconds -ge 15)) {
            $usbTimer.Stop()
            try { $ps.BeginStop($null, $null) | Out-Null } catch {}
            Add-UsbDevicesCard -ScanResult ([PSCustomObject]@{ Ok = $false; Error = "USB scan timed out after 15s. Unlock your phone / check cable and click Rescan."; Devices = @() })
            $StatusText.Text = "  -  Ready"
            Set-HologramMood -PoseFile "pose5.png" -SpeechText "USB scan timed out. Try again." -LockMood $true
            return
        }
        if ($handle.IsCompleted) {
            $usbTimer.Stop()
            try {
                $scanRes = $ps.EndInvoke($handle) | Select-Object -Last 1
                if ($null -eq $scanRes -and $ps.Streams.Error.Count -gt 0) {
                    $scanRes = [PSCustomObject]@{ Ok = $false; Error = $ps.Streams.Error[0].Exception.Message; Devices = @() }
                }
                if ($null -ne $scanRes -and $scanRes.Ok) {
                    $script:KnownUsbSignatures = @($scanRes.Devices | ForEach-Object { $_.Id })
                }
                Add-UsbDevicesCard -ScanResult $scanRes
                $cnt = if ($null -ne $scanRes -and $scanRes.Ok) { @($scanRes.Devices).Count } else { 0 }
                $msg = if ($cnt -gt 0) { "Found $cnt USB device(s)! Ready to read or copy data." } else { "No external USB device detected." }
                Set-HologramMood -PoseFile "pose1.png" -SpeechText $msg -LockMood $true
                $StatusText.Text = "  -  Ready"
                if ($AskAiSummary -and $null -ne $scanRes -and $scanRes.Ok -and $cnt -gt 0) {
                    Send-UserCommand -UserText "Summarize all files, contents, and details from my connected USB device(s)."
                }
            } finally {
                $ps.Dispose()
                $rs.Close()
                $rs.Dispose()
            }
        }
    }.GetNewClosure())
    $usbTimer.Start()
}

# --- Universal File Converter Helper ---
function Convert-AnyFile {
    param([string]$SourcePath, [string]$TargetExt)

    $src = $SourcePath.Trim().Trim('"')
    if (-not (Test-Path -LiteralPath $src)) {
        return @{ ok = $false; error = "Source file not found: $src" }
    }

    $extOut = $TargetExt.Trim().TrimStart('.').ToLower()
    if ($extOut -eq "word") { $extOut = "docx" }
    if ($extOut -eq "jpeg") { $extOut = "jpg" }

    $extIn = [System.IO.Path]::GetExtension($src).TrimStart('.').ToLower()
    $baseName = [System.IO.Path]::GetFileNameWithoutExtension($src)
    $downloadsDir = Join-Path $env:USERPROFILE "Downloads"
    if (-not (Test-Path -LiteralPath $downloadsDir)) {
        $null = New-Item -ItemType Directory -Path $downloadsDir -Force
    }
    $outPath = Join-Path $downloadsDir ($baseName + "_converted." + $extOut)

    try {
        # 1. Word / PDF / RTF / TXT / HTML conversions via Microsoft Word COM
        $wordExts = @("doc", "docx", "rtf", "txt", "html", "htm", "pdf")
        if (($wordExts -contains $extIn) -and ($extOut -in @("pdf", "docx", "doc", "rtf", "txt", "html"))) {
            $word = New-Object -ComObject Word.Application
            $word.Visible = $false
            $word.DisplayAlerts = 0
            try {
                $doc = $word.Documents.Open($src, $false, $true)
                $formatCode = switch ($extOut) {
                    "pdf"  { 17 } # wdFormatPDF
                    "docx" { 16 } # wdFormatDocumentDefault
                    "doc"  { 0 }  # wdFormatDocument
                    "rtf"  { 6 }  # wdFormatRTF
                    "txt"  { 2 }  # wdFormatText
                    "html" { 8 }  # wdFormatHTML
                    default { 16 }
                }
                $doc.SaveAs([ref]$outPath, [ref]$formatCode)
                $doc.Close($false)
            } finally {
                $word.Quit()
                [System.Runtime.Interopservices.Marshal]::ReleaseComObject($word) | Out-Null
            }
            return @{ ok = $true; outPath = $outPath }
        }

        # 2. Image conversions via System.Drawing
        $imgExts = @("png", "jpg", "jpeg", "bmp", "gif", "tiff", "ico")
        if (($imgExts -contains $extIn) -and ($imgExts -contains $extOut)) {
            Add-Type -AssemblyName System.Drawing
            $bmp = [System.Drawing.Bitmap]::FromFile($src)
            try {
                if ($extOut -eq "ico") {
                    $resized = New-Object System.Drawing.Bitmap($bmp, 64, 64)
                    $icon = [System.Drawing.Icon]::FromHandle($resized.GetHicon())
                    $fs = [System.IO.File]::Create($outPath)
                    $icon.Save($fs)
                    $fs.Close()
                    $resized.Dispose()
                } else {
                    $fmt = switch ($extOut) {
                        "png"  { [System.Drawing.Imaging.ImageFormat]::Png }
                        "jpg"  { [System.Drawing.Imaging.ImageFormat]::Jpeg }
                        "bmp"  { [System.Drawing.Imaging.ImageFormat]::Bmp }
                        "gif"  { [System.Drawing.Imaging.ImageFormat]::Gif }
                        "tiff" { [System.Drawing.Imaging.ImageFormat]::Tiff }
                        default { [System.Drawing.Imaging.ImageFormat]::Png }
                    }
                    $bmp.Save($outPath, $fmt)
                }
            } finally {
                $bmp.Dispose()
            }
            return @{ ok = $true; outPath = $outPath }
        }

        # 3. Data conversions: CSV <-> JSON
        if ($extIn -eq "csv" -and $extOut -eq "json") {
            $json = Import-Csv -LiteralPath $src | ConvertTo-Json -Depth 6
            [System.IO.File]::WriteAllText($outPath, $json, [System.Text.UTF8Encoding]::new($false))
            return @{ ok = $true; outPath = $outPath }
        }
        if ($extIn -eq "json" -and $extOut -eq "csv") {
            $obj = Get-Content -LiteralPath $src -Raw | ConvertFrom-Json
            $obj | Export-Csv -LiteralPath $outPath -NoTypeInformation -Encoding UTF8
            return @{ ok = $true; outPath = $outPath }
        }

        return @{ ok = $false; error = "Unsupported conversion: .$extIn -> .$extOut" }
    } catch {
        return @{ ok = $false; error = $_.Exception.Message }
    }
}

# --- Git Repo & URL Project Downloader Helper ---
function Add-DownloadProjectCard {
    param([string]$RawSpec)

    $parts = $RawSpec -split '\|', 2
    $srcUrl = $parts[0].Trim()
    $destDir = Join-Path $env:USERPROFILE "Downloads"
    if ($parts.Count -gt 1 -and $parts[1] -match 'dest\s*=\s*(.+)$') {
        $customDest = $Matches[1].Trim().Trim('"')
        if (-not [string]::IsNullOrWhiteSpace($customDest)) { $destDir = $customDest }
    }

    $card = New-Object System.Windows.Controls.Border
    $card.CornerRadius = New-Object System.Windows.CornerRadius(10)
    $card.Padding = New-Object System.Windows.Thickness(10)
    $card.Margin = New-Object System.Windows.Thickness(0, 0, 0, 8)
    $card.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#0F172A")
    $card.BorderBrush = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#10B981")
    $card.BorderThickness = New-Object System.Windows.Thickness(1)

    $panel = New-Object System.Windows.Controls.StackPanel

    $lbl = New-Object System.Windows.Controls.TextBlock
    $lbl.Text = "Download Project / Repo:"
    $lbl.Foreground = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#34D399")
    $lbl.FontSize = 11.5
    $lbl.FontWeight = "SemiBold"
    $lbl.Margin = New-Object System.Windows.Thickness(0, 0, 0, 6)
    $null = $panel.Children.Add($lbl)

    $urlBox = New-Object System.Windows.Controls.TextBox
    $urlBox.Text = $srcUrl
    $urlBox.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#1E293B")
    $urlBox.Foreground = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#F8FAFC")
    $urlBox.BorderBrush = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#334155")
    $urlBox.BorderThickness = New-Object System.Windows.Thickness(1)
    $urlBox.Padding = New-Object System.Windows.Thickness(7, 4, 7, 4)
    $urlBox.FontSize = 11.5
    $urlBox.FontFamily = New-Object System.Windows.Media.FontFamily("Consolas")
    $urlBox.Margin = New-Object System.Windows.Thickness(0, 0, 0, 5)
    $null = $panel.Children.Add($urlBox)

    $destGrid = New-Object System.Windows.Controls.Grid
    $destGrid.Margin = New-Object System.Windows.Thickness(0, 0, 0, 8)
    $c0 = New-Object System.Windows.Controls.ColumnDefinition; $c0.Width = [System.Windows.GridLength]::new(1, [System.Windows.GridUnitType]::Star)
    $c1 = New-Object System.Windows.Controls.ColumnDefinition; $c1.Width = [System.Windows.GridLength]::Auto
    $null = $destGrid.ColumnDefinitions.Add($c0)
    $null = $destGrid.ColumnDefinitions.Add($c1)

    $destBox = New-Object System.Windows.Controls.TextBox
    $destBox.Text = $destDir
    $destBox.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#1E293B")
    $destBox.Foreground = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#E2E8F0")
    $destBox.BorderBrush = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#334155")
    $destBox.BorderThickness = New-Object System.Windows.Thickness(1)
    $destBox.Padding = New-Object System.Windows.Thickness(7, 4, 7, 4)
    $destBox.FontSize = 11.5
    $destBox.FontFamily = New-Object System.Windows.Media.FontFamily("Consolas")
    [System.Windows.Controls.Grid]::SetColumn($destBox, 0)
    $null = $destGrid.Children.Add($destBox)

    $browseBtn = New-Object System.Windows.Controls.Button
    $browseBtn.Content = "Browse..."
    $browseBtn.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#334155")
    $browseBtn.Foreground = [System.Windows.Media.Brushes]::White
    $browseBtn.BorderThickness = New-Object System.Windows.Thickness(0)
    $browseBtn.Padding = New-Object System.Windows.Thickness(8, 4, 8, 4)
    $browseBtn.Margin = New-Object System.Windows.Thickness(5, 0, 0, 0)
    $browseBtn.FontSize = 11
    $browseBtn.Cursor = "Hand"
    [System.Windows.Controls.Grid]::SetColumn($browseBtn, 1)
    $browseBtn.Add_Click({
        $fbd = New-Object System.Windows.Forms.FolderBrowserDialog
        $fbd.Description = "Choose destination folder"
        if (Test-Path -LiteralPath $destBox.Text) { $fbd.SelectedPath = $destBox.Text }
        if ($fbd.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
            $destBox.Text = $fbd.SelectedPath
        }
    }.GetNewClosure())
    $null = $destGrid.Children.Add($browseBtn)
    $null = $panel.Children.Add($destGrid)

    $btnRow = New-Object System.Windows.Controls.StackPanel
    $btnRow.Orientation = "Horizontal"
    $btnRow.HorizontalAlignment = "Right"

    $dlBtn = New-Object System.Windows.Controls.Button
    $dlBtn.Content = "Download / Clone"
    $dlBtn.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#059669")
    $dlBtn.Foreground = [System.Windows.Media.Brushes]::White
    $dlBtn.BorderThickness = New-Object System.Windows.Thickness(0)
    $dlBtn.Padding = New-Object System.Windows.Thickness(10, 5, 10, 5)
    $dlBtn.Margin = New-Object System.Windows.Thickness(0, 0, 6, 0)
    $dlBtn.FontSize = 11.5
    $dlBtn.Cursor = "Hand"

    $openDirBtn = New-Object System.Windows.Controls.Button
    $openDirBtn.Content = "Open Folder"
    $openDirBtn.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#3F3F46")
    $openDirBtn.Foreground = [System.Windows.Media.Brushes]::White
    $openDirBtn.BorderThickness = New-Object System.Windows.Thickness(0)
    $openDirBtn.Padding = New-Object System.Windows.Thickness(10, 5, 10, 5)
    $openDirBtn.FontSize = 11.5
    $openDirBtn.Cursor = "Hand"
    $openDirBtn.Add_Click({
        $d = $destBox.Text.Trim()
        if (Test-Path -LiteralPath $d) { Start-Process "explorer.exe" -ArgumentList $d }
    }.GetNewClosure())

    $startDownload = {
        $u = $urlBox.Text.Trim()
        $d = $destBox.Text.Trim()
        if ([string]::IsNullOrWhiteSpace($u) -or [string]::IsNullOrWhiteSpace($d)) { return }
        $dlBtn.IsEnabled = $false
        $lbl.Text = "Downloading..."
        $StatusText.Text = "  -  Downloading..."
        Set-HologramMood -PoseFile "pose4.png" -SpeechText "Downloading project..." -LockMood $true

        $ps = [PowerShell]::Create()
        $null = $ps.AddScript({
            param($Url, $Dest)
            $ErrorActionPreference = "Continue"
            try {
                if (-not (Test-Path -LiteralPath $Dest)) {
                    $null = New-Item -ItemType Directory -Path $Dest -Force
                }
                if ($Url -match '^search:(.+)$') {
                    $q = [Uri]::EscapeDataString($Matches[1].Trim())
                    $wcSearch = New-Object System.Net.WebClient
                    $wcSearch.Headers.Add("User-Agent", "Alisha-Assistant")
                    $apiRes = $wcSearch.DownloadString("https://api.github.com/search/repositories?q=$q&sort=stars&order=desc&per_page=1") | ConvertFrom-Json
                    if ($apiRes.items -and $apiRes.items.Count -gt 0) {
                        $Url = $apiRes.items[0].clone_url
                    } else {
                        return @{ ok = $false; msg = "No GitHub repository found for '$($Matches[1].Trim())'." }
                    }
                }
                $isGitRepo = ($Url -match '\.git$') -or ($Url -match '^https?://(github\.com|gitlab\.com|bitbucket\.org)/[^/]+/[^/]+/?$' -and $Url -notmatch '\.(zip|tar\.gz|exe|msi|pdf|png|jpg)$')
                $gitCmd = Get-Command git -ErrorAction SilentlyContinue
                if ($isGitRepo -and $gitCmd) {
                    $out = cmd.exe /c "git -C `"$Dest`" clone `"$Url`" 2>&1"
                    if ($LASTEXITCODE -eq 0) {
                        return @{ ok = $true; msg = "Cloned repo into $Dest" }
                    } else {
                        return @{ ok = $false; msg = (($out | Out-String).Trim()) }
                    }
                } else {
                    $dlUrl = $Url
                    $fileName = [System.IO.Path]::GetFileName(([Uri]$Url).AbsolutePath)
                    if ($isGitRepo) {
                        $cleanUrl = $Url.TrimEnd('/')
                        $dlUrl = "$cleanUrl/archive/refs/heads/main.zip"
                        $fileName = ([Uri]$cleanUrl).Segments[-1].TrimEnd('/') + ".zip"
                    }
                    if ([string]::IsNullOrWhiteSpace($fileName)) { $fileName = "download_" + (Get-Date).ToString("yyyyMMdd_HHmmss") }
                    $outFile = Join-Path $Dest $fileName
                    $wc = New-Object System.Net.WebClient
                    $wc.Headers.Add("User-Agent", "Mozilla/5.0")
                    $wc.DownloadFile($dlUrl, $outFile)
                    return @{ ok = $true; msg = "Saved: $outFile" }
                }
            } catch {
                return @{ ok = $false; msg = $_.Exception.Message }
            }
        }).AddArgument($u).AddArgument($d)

        $h = $ps.BeginInvoke()
        $t = New-Object System.Windows.Threading.DispatcherTimer
        $t.Interval = [TimeSpan]::FromMilliseconds(150)
        $t.Tag = @{ ps = $ps; handle = $h; lbl = $lbl; card = $card; dlBtn = $dlBtn }
        $t.Add_Tick({
            param($sender, $args)
            $st = $sender.Tag
            try {
                if ($st.handle.IsCompleted) {
                    $sender.Stop()
                    try {
                        $res = $st.ps.EndInvoke($st.handle) | Select-Object -Last 1
                        if ($res -and $res.ok) {
                            $st.lbl.Text = $res.msg
                            $st.lbl.Foreground = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#4ADE80")
                            $st.card.BorderBrush = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#16A34A")
                            $StatusText.Text = "  -  Download complete!"
                            Set-HologramMood -PoseFile "pose3.png" -SpeechText "Download complete in Downloads!" -LockMood $true
                        } else {
                            $errTxt = if ($res -and $res.msg) { $res.msg } else { "Download failed." }
                            $st.lbl.Text = "Failed: " + $errTxt
                            $st.lbl.Foreground = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#F87171")
                            $StatusText.Text = "  -  Download error"
                            $st.dlBtn.IsEnabled = $true
                        }
                    } finally {
                        $st.ps.Dispose()
                    }
                }
            } catch {
                $sender.Stop()
                $st.lbl.Text = "Error: " + $_.Exception.Message
                $st.dlBtn.IsEnabled = $true
            }
        })
        $t.Start()
    }.GetNewClosure()

    $dlBtn.Add_Click($startDownload)

    $null = $btnRow.Children.Add($dlBtn)
    $null = $btnRow.Children.Add($openDirBtn)
    $null = $panel.Children.Add($btnRow)

    $card.Child = $panel
    $null = $MessagesStack.Children.Add($card)
    $ChatScroll.ScrollToEnd()

    # Auto-start download immediately into Downloads (or chosen folder)
    & $startDownload
}

function Add-FileConvertCard {
    param([string]$RawSpec)

    $parts = $RawSpec -split '\|', 2
    $srcPath = $parts[0].Trim()
    $targetExt = "pdf"
    if ($parts.Count -gt 1 -and $parts[1] -match 'to\s*=\s*([a-zA-Z0-9]+)') {
        $targetExt = $Matches[1].Trim().ToLower()
    }

    $card = New-Object System.Windows.Controls.Border
    $card.CornerRadius = New-Object System.Windows.CornerRadius(10)
    $card.Padding = New-Object System.Windows.Thickness(10)
    $card.Margin = New-Object System.Windows.Thickness(0, 0, 0, 8)
    $card.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#1E293B")
    $card.BorderBrush = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#8B5CF6")
    $card.BorderThickness = New-Object System.Windows.Thickness(1)

    $panel = New-Object System.Windows.Controls.StackPanel

    $lbl = New-Object System.Windows.Controls.TextBlock
    $lbl.Text = "File Converter -> ." + $targetExt.ToUpper()
    $lbl.Foreground = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#C4B5FD")
    $lbl.FontSize = 11.5
    $lbl.FontWeight = "SemiBold"
    $lbl.Margin = New-Object System.Windows.Thickness(0, 0, 0, 6)
    $null = $panel.Children.Add($lbl)

    $srcBox = New-Object System.Windows.Controls.TextBox
    $srcBox.Text = $srcPath
    $srcBox.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#0F172A")
    $srcBox.Foreground = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#E2E8F0")
    $srcBox.BorderBrush = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#334155")
    $srcBox.BorderThickness = New-Object System.Windows.Thickness(1)
    $srcBox.Padding = New-Object System.Windows.Thickness(8, 5, 8, 5)
    $srcBox.FontSize = 11.5
    $srcBox.FontFamily = New-Object System.Windows.Media.FontFamily("Consolas")
    $srcBox.Margin = New-Object System.Windows.Thickness(0, 0, 0, 8)
    $null = $panel.Children.Add($srcBox)

    $btnRow = New-Object System.Windows.Controls.StackPanel
    $btnRow.Orientation = "Horizontal"
    $btnRow.HorizontalAlignment = "Right"

    $convBtn = New-Object System.Windows.Controls.Button
    $convBtn.Content = "Convert & Download"
    $convBtn.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#7C3AED")
    $convBtn.Foreground = [System.Windows.Media.Brushes]::White
    $convBtn.BorderThickness = New-Object System.Windows.Thickness(0)
    $convBtn.Padding = New-Object System.Windows.Thickness(10, 5, 10, 5)
    $convBtn.Margin = New-Object System.Windows.Thickness(0, 0, 6, 0)
    $convBtn.FontSize = 11.5
    $convBtn.Cursor = "Hand"

    $openDlBtn = New-Object System.Windows.Controls.Button
    $openDlBtn.Content = "Open Downloads"
    $openDlBtn.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#3F3F46")
    $openDlBtn.Foreground = [System.Windows.Media.Brushes]::White
    $openDlBtn.BorderThickness = New-Object System.Windows.Thickness(0)
    $openDlBtn.Padding = New-Object System.Windows.Thickness(10, 5, 10, 5)
    $openDlBtn.FontSize = 11.5
    $openDlBtn.Cursor = "Hand"
    $openDlBtn.Add_Click({
        Start-Process "explorer.exe" -ArgumentList (Join-Path $env:USERPROFILE "Downloads")
    }.GetNewClosure())

    $convBtn.Add_Click({
        $convBtn.IsEnabled = $false
        $StatusText.Text = "  -  Converting..."
        $res = Convert-AnyFile -SourcePath $srcBox.Text -TargetExt $targetExt
        if ($res.ok) {
            $lbl.Text = "Downloaded: " + $res.outPath
            $lbl.Foreground = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#4ADE80")
            $card.BorderBrush = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#16A34A")
            $StatusText.Text = "  -  Converted & saved!"
        } else {
            $lbl.Text = "Convert failed: " + $res.error
            $lbl.Foreground = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#F87171")
            $StatusText.Text = "  -  Convert error"
            $convBtn.IsEnabled = $true
        }
    }.GetNewClosure())

    $null = $btnRow.Children.Add($convBtn)
    $null = $btnRow.Children.Add($openDlBtn)
    $null = $panel.Children.Add($btnRow)

    $card.Child = $panel
    $null = $MessagesStack.Children.Add($card)
    if ($null -ne $autoPickedItem) {
        Add-MediaPlayerCard -Title $autoPickedItem.Title -Channel $autoPickedItem.Channel -VideoId $autoPickedItem.Id
    }
    $ChatScroll.ScrollToEnd()
}

# --- File Add / Update Permission Helper ---
function Add-FileWriteApprovalCard {
    param([string]$FilePath, [string]$FileContent)

    $exists = Test-Path -LiteralPath $FilePath
    $actionLabel = if ($exists) { "Permission Required - Update Existing File:" } else { "Permission Required - Create New File:" }

    $card = New-Object System.Windows.Controls.Border
    $card.CornerRadius = New-Object System.Windows.CornerRadius(10)
    $card.Padding = New-Object System.Windows.Thickness(10)
    $card.Margin = New-Object System.Windows.Thickness(0, 0, 0, 8)
    $card.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#1E293B")
    $card.BorderBrush = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#3B82F6")
    $card.BorderThickness = New-Object System.Windows.Thickness(1)

    $panel = New-Object System.Windows.Controls.StackPanel

    $lbl = New-Object System.Windows.Controls.TextBlock
    $lbl.Text = $actionLabel
    $lbl.Foreground = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#60A5FA")
    $lbl.FontSize = 11.5
    $lbl.FontWeight = "SemiBold"
    $lbl.TextWrapping = "Wrap"
    $lbl.Margin = New-Object System.Windows.Thickness(0, 0, 0, 6)
    $null = $panel.Children.Add($lbl)

    $pathBox = New-Object System.Windows.Controls.TextBox
    $pathBox.Text = $FilePath
    $pathBox.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#0F172A")
    $pathBox.Foreground = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#E2E8F0")
    $pathBox.BorderBrush = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#334155")
    $pathBox.BorderThickness = New-Object System.Windows.Thickness(1)
    $pathBox.Padding = New-Object System.Windows.Thickness(8, 5, 8, 5)
    $pathBox.FontSize = 11.5
    $pathBox.FontFamily = New-Object System.Windows.Media.FontFamily("Consolas")
    $pathBox.Margin = New-Object System.Windows.Thickness(0, 0, 0, 6)
    $null = $panel.Children.Add($pathBox)

    $contentBox = New-Object System.Windows.Controls.TextBox
    $contentBox.Text = $FileContent
    $contentBox.TextWrapping = "NoWrap"
    $contentBox.AcceptsReturn = $true
    $contentBox.VerticalScrollBarVisibility = "Auto"
    $contentBox.HorizontalScrollBarVisibility = "Auto"
    $contentBox.MaxHeight = 160
    $contentBox.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#0F172A")
    $contentBox.Foreground = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#F8FAFC")
    $contentBox.BorderBrush = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#334155")
    $contentBox.BorderThickness = New-Object System.Windows.Thickness(1)
    $contentBox.Padding = New-Object System.Windows.Thickness(8, 6, 8, 6)
    $contentBox.FontSize = 11.5
    $contentBox.FontFamily = New-Object System.Windows.Media.FontFamily("Consolas")
    $contentBox.Margin = New-Object System.Windows.Thickness(0, 0, 0, 8)
    $null = $panel.Children.Add($contentBox)

    $btnRow = New-Object System.Windows.Controls.StackPanel
    $btnRow.Orientation = "Horizontal"
    $btnRow.HorizontalAlignment = "Right"

    $saveBtn = New-Object System.Windows.Controls.Button
    $saveBtn.Content = "Approve & Save"
    $saveBtn.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#16A34A")
    $saveBtn.Foreground = [System.Windows.Media.Brushes]::White
    $saveBtn.BorderThickness = New-Object System.Windows.Thickness(0)
    $saveBtn.Padding = New-Object System.Windows.Thickness(10, 5, 10, 5)
    $saveBtn.Margin = New-Object System.Windows.Thickness(0, 0, 6, 0)
    $saveBtn.FontSize = 11.5
    $saveBtn.Cursor = "Hand"

    $cancelBtn = New-Object System.Windows.Controls.Button
    $cancelBtn.Content = "Cancel"
    $cancelBtn.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#3F3F46")
    $cancelBtn.Foreground = [System.Windows.Media.Brushes]::White
    $cancelBtn.BorderThickness = New-Object System.Windows.Thickness(0)
    $cancelBtn.Padding = New-Object System.Windows.Thickness(10, 5, 10, 5)
    $cancelBtn.FontSize = 11.5
    $cancelBtn.Cursor = "Hand"

    $saveBtn.Add_Click({
        $targetPath = $pathBox.Text.Trim()
        $textToWrite = $contentBox.Text
        if ([string]::IsNullOrWhiteSpace($targetPath)) { return }
        $saveBtn.IsEnabled = $false
        $cancelBtn.IsEnabled = $false
        $pathBox.IsReadOnly = $true
        $contentBox.IsReadOnly = $true

        try {
            $parentDir = [System.IO.Path]::GetDirectoryName($targetPath)
            if (-not [string]::IsNullOrWhiteSpace($parentDir) -and -not (Test-Path -LiteralPath $parentDir)) {
                $null = New-Item -ItemType Directory -Path $parentDir -Force
            }
            [System.IO.File]::WriteAllText($targetPath, $textToWrite, [System.Text.UTF8Encoding]::new($false))
            $lbl.Text = "Saved: " + $targetPath
            $lbl.Foreground = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#4ADE80")
            $card.BorderBrush = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#16A34A")
            $StatusText.Text = "  -  File saved!"
        } catch {
            $lbl.Text = "Save failed: " + $_.Exception.Message
            $lbl.Foreground = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#F87171")
            $StatusText.Text = "  -  File error"
        }
    }.GetNewClosure())

    $cancelBtn.Add_Click({
        $saveBtn.IsEnabled = $false
        $cancelBtn.IsEnabled = $false
        $pathBox.IsReadOnly = $true
        $contentBox.IsReadOnly = $true
        $lbl.Text = "Cancelled (file not modified)"
        $lbl.Foreground = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#94A3B8")
        $card.BorderBrush = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#475569")
        $StatusText.Text = "  -  Cancelled"
    }.GetNewClosure())

    $null = $btnRow.Children.Add($saveBtn)
    $null = $btnRow.Children.Add($cancelBtn)
    $null = $panel.Children.Add($btnRow)

    $card.Child = $panel
    $null = $MessagesStack.Children.Add($card)
    if ($null -ne $autoPickedItem) {
        Add-MediaPlayerCard -Title $autoPickedItem.Title -Channel $autoPickedItem.Channel -VideoId $autoPickedItem.Id
    }
    $ChatScroll.ScrollToEnd()
}

Add-ChatMessage -Sender $script:AgentName -Text "Hi! I'm $($script:AgentName). Ask me to open/close apps, play YouTube, draft Telegram replies, create/update files, or help with coding - by text or voice." -IsUser $false
if ($null -ne $MessagesStack -and $MessagesStack.Children.Count -gt 0) {
    $MessagesStack.Children[0].Tag = "WELCOME_BUBBLE"
}

# --- Hologram Idle & Human-like Animation Timers ---
$script:HoloTick = 0
$script:HoloPhrases = @(
    "How can I help you?",
    "Need help coding?",
    "Want me to open an app?",
    "Say 'play a song' anytime!",
    "I'm here if you need me."
)
$script:HoloPhraseIdx = 0
$script:HoloActivities = @(
    @{ pose = "D:\html\floating-assistant\poses\pose6.png"; text = "Hi! How can I help you?" },
    @{ pose = "D:\html\floating-assistant\poses\pose0.png"; text = "Ready whenever you are!" },
    @{ pose = "D:\html\floating-assistant\poses\pose1.png"; text = "Want me to open an app?" },
    @{ pose = "D:\html\floating-assistant\poses\pose4.png"; text = "Need help coding?" },
    @{ pose = "D:\html\floating-assistant\poses\pose3.png"; text = "Say 'play a song' anytime!" },
    @{ pose = "D:\html\floating-assistant\poses\pose2.png"; text = "I'm here if you need me!" },
    @{ pose = "D:\html\floating-assistant\poses\pose5.png"; text = "Resting... click to wake me!" }
)
$script:HoloActivityIdx = 0
$script:HoloBitmapCache = @{}
foreach ($act in $script:HoloActivities) {
    if (Test-Path $act.pose) {
        $bmp = New-Object System.Windows.Media.Imaging.BitmapImage
        $bmp.BeginInit()
        $bmp.UriSource = [Uri]::new($act.pose)
        $bmp.CacheOption = [System.Windows.Media.Imaging.BitmapCacheOption]::OnLoad
        $bmp.EndInit()
        $script:HoloBitmapCache[$act.pose] = $bmp
    }
}

$script:CustomHoloBitmap = $null
$script:CustomHoloBitmaps = @()
$script:CustomHoloIdx = 0
function Set-HologramMood {
    param([string]$PoseFile, [string]$SpeechText, [bool]$LockMood = $true, [bool]$Dancing = $false)
    if ($null -ne $script:CustomHoloBitmaps -and $script:CustomHoloBitmaps.Count -gt 0) {
        $i = [Math]::Abs($script:CustomHoloIdx) % $script:CustomHoloBitmaps.Count
        $HoloImage.Source = $script:CustomHoloBitmaps[$i]
    } elseif ($null -ne $script:CustomHoloBitmap) {
        $HoloImage.Source = $script:CustomHoloBitmap
    } else {
        $fullPath = "D:\html\floating-assistant\poses\" + $PoseFile
        if ($script:HoloBitmapCache.ContainsKey($fullPath)) {
            $HoloImage.Source = $script:HoloBitmapCache[$fullPath]
        }
    }
    if (-not [string]::IsNullOrWhiteSpace($SpeechText)) {
        $HoloSpeechText.Text = $SpeechText
    }
    $script:HoloLockedMood = $LockMood
    $script:HoloIsDancing = $Dancing
}

$script:HoloLockedMood = $false
$script:HoloIsDancing = $false
$script:HologramAnimTimer = New-Object System.Windows.Threading.DispatcherTimer
$script:HologramAnimTimer.Interval = [TimeSpan]::FromMilliseconds(85)
$script:HologramAnimTimer.Add_Tick({
    if ($null -ne $HologramPanel -and $HologramPanel.Visibility -ne "Visible") { return }
    $script:HoloTick++
    $t = $script:HoloTick * 0.14

    # Calm, natural floating & breathing
    $HoloFloatTransform.Y = [Math]::Sin($t) * 5.5
    $HoloDriftTransform.X = [Math]::Sin($t * 0.55) * 3.0
    $HoloSwayTransform.Angle = [Math]::Sin($t * 0.9) * 3.0

    # Natural breathing scale pulse
    $breath = 1.0 + ([Math]::Sin($t * 1.4) * 0.02)
    $HoloScaleTransform.ScaleX = $breath
    $HoloScaleTransform.ScaleY = $breath

    # Subtle holographic shimmer
    $HoloBodyCanvas.Opacity = 0.88 + ([Math]::Sin($t * 2.8) * 0.08)

    if ($script:HoloLockedMood) {
        return
    }

    # Cycle through custom 1-3 hologram photos (or default 7 Alisha poses) every ~3.5 seconds when idle
    if (($script:HoloTick % 78) -eq 0) {
        $script:HoloActivityIdx = ($script:HoloActivityIdx + 1) % $script:HoloActivities.Count
        $act = $script:HoloActivities[$script:HoloActivityIdx]
        $HoloSpeechText.Text = $act.text
        if ($null -ne $script:CustomHoloBitmaps -and $script:CustomHoloBitmaps.Count -gt 0) {
            $script:CustomHoloIdx = ($script:CustomHoloIdx + 1) % $script:CustomHoloBitmaps.Count
            $HoloImage.Source = $script:CustomHoloBitmaps[$script:CustomHoloIdx]
        } elseif ($null -ne $script:CustomHoloBitmap) {
            $HoloImage.Source = $script:CustomHoloBitmap
        } elseif ($script:HoloBitmapCache.ContainsKey($act.pose)) {
            $HoloImage.Source = $script:HoloBitmapCache[$act.pose]
        }
    }
})

$HologramPanel.Add_MouseEnter({
    $HoloScaleTransform.ScaleX = 1.03
    $HoloScaleTransform.ScaleY = 1.03
})
$HologramPanel.Add_MouseLeave({
    $HoloScaleTransform.ScaleX = 1.0
    $HoloScaleTransform.ScaleY = 1.0
})

function Invoke-AnchoredLayoutChange {
    param([scriptblock]$Action)
    $anchorR = $window.Left + $(if ($window.ActualWidth -gt 0) { $window.ActualWidth } else { 0 })
    $anchorB = $window.Top  + $(if ($window.ActualHeight -gt 0) { $window.ActualHeight } else { 0 })
    & $Action
    $window.UpdateLayout()
    if ($anchorR -gt 0 -and $anchorB -gt 0) {
        $window.Left = $anchorR - $window.ActualWidth
        $window.Top  = $anchorB - $window.ActualHeight
    }
    Clamp-WindowToScreen
}

$script:HologramIdleTimer = New-Object System.Windows.Threading.DispatcherTimer
$script:HologramIdleTimer.Interval = [TimeSpan]::FromSeconds(10)
$script:HologramIdleTimer.Add_Tick({
    $script:HologramIdleTimer.Stop()
    if (-not $script:HologramDisabledByUser -and $ChatPanel.Visibility -eq "Collapsed" -and $HologramPanel.Visibility -eq "Collapsed") {
        Invoke-AnchoredLayoutChange {
            $HologramPanel.Visibility = "Visible"
        }
        $script:HologramAnimTimer.Start()
    }
})

function Hide-Hologram {
    $script:HologramAnimTimer.Stop()
    if ($HologramPanel.Visibility -eq "Visible") {
        Invoke-AnchoredLayoutChange {
            $HologramPanel.Visibility = "Collapsed"
        }
    }
}

$HologramPanel.Add_MouseLeftButtonUp({
    if ($ChatPanel.Visibility -eq "Collapsed") {
        Toggle-ChatPanel
    }
})

# Start 10-second idle timer on launch
$script:HologramIdleTimer.Start()

function Update-VideoOverlayPosition {
    if ($null -ne $script:VideoOverlayWin -and $script:VideoOverlayWin.IsVisible -and (-not $script:VideoFullScreen) -and $FloatMediaCard.Visibility -eq "Visible") {
        try {
            $ptScreen = $FloatMediaThumbBorder.PointToScreen([System.Windows.Point]::new(0, 0))
            $srcInfo = [System.Windows.PresentationSource]::FromVisual($window)
            $dpiX = if ($srcInfo) { $srcInfo.CompositionTarget.TransformFromDevice.M11 } else { 1.0 }
            $dpiY = if ($srcInfo) { $srcInfo.CompositionTarget.TransformFromDevice.M22 } else { 1.0 }
            $newL = $ptScreen.X * $dpiX
            $newT = $ptScreen.Y * $dpiY
            if ([Math]::Abs($script:VideoOverlayWin.Left - $newL) -gt 0.5) { $script:VideoOverlayWin.Left = $newL }
            if ([Math]::Abs($script:VideoOverlayWin.Top  - $newT) -gt 0.5) { $script:VideoOverlayWin.Top  = $newT }
        } catch {}
    }
}

function Clamp-WindowToScreen {
    $wa = [System.Windows.SystemParameters]::WorkArea
    $w = if ($window.ActualWidth -gt 0) { $window.ActualWidth } else { 80 }
    $h = if ($window.ActualHeight -gt 0) { $window.ActualHeight } else { 80 }
    if ($window.Left + $w -gt $wa.Right) { $window.Left = $wa.Right - $w - 4 }
    if ($window.Left -lt $wa.Left) { $window.Left = $wa.Left + 4 }
    if ($window.Top + $h -gt $wa.Bottom) { $window.Top = $wa.Bottom - $h - 4 }
    if ($window.Top -lt $wa.Top) { $window.Top = $wa.Top + 4 }
    Update-VideoOverlayPosition
}

$window.Add_SizeChanged({ Clamp-WindowToScreen })
$window.Add_LocationChanged({ Update-VideoOverlayPosition })
$window.Add_LayoutUpdated({ Update-VideoOverlayPosition })

# --- Chat Panel Resize Logic (Persisted to chat-size.json) ---
$script:ChatSizeFile = "D:\html\floating-assistant\chat-size.json"
$script:MinChatW = 360
$script:MinChatH = 320
if (Test-Path -LiteralPath $script:ChatSizeFile) {
    try {
        $savedSz = Get-Content -LiteralPath $script:ChatSizeFile -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($savedSz.Width -ge $script:MinChatW) { $ChatPanel.Width = [double]$savedSz.Width }
        if ($savedSz.Height -ge $script:MinChatH) { $ChatPanel.Height = [double]$savedSz.Height }
    } catch {}
}

function Save-ChatPanelSize {
    try {
        $obj = @{ Width = [Math]::Round($ChatPanel.Width); Height = [Math]::Round($ChatPanel.Height) } | ConvertTo-Json
        [System.IO.File]::WriteAllText($script:ChatSizeFile, $obj, [System.Text.UTF8Encoding]::new($false))
    } catch {}
}

function Apply-ChatResizeDelta {
    param([string]$Mode, [double]$Dx, [double]$Dy)
    $wa = [System.Windows.SystemParameters]::WorkArea
    $maxW = [Math]::Max($script:MinChatW, $wa.Width - 28)
    $maxH = [Math]::Max($script:MinChatH, $wa.Height - 96)

    $newW = $ChatPanel.Width
    $newH = $ChatPanel.Height
    $newLeft = $window.Left
    $newTop  = $window.Top

    if ($Mode -eq "L" -or $Mode -eq "TL") {
        $targetW = [Math]::Max($script:MinChatW, [Math]::Min($maxW, $script:ResizeStartW - $Dx))
        $appliedDx = $script:ResizeStartW - $targetW
        $newW = $targetW
        $newLeft = $script:ResizeStartLeft + $appliedDx
    } elseif ($Mode -eq "R" -or $Mode -eq "TR") {
        $newW = [Math]::Max($script:MinChatW, [Math]::Min($maxW, $script:ResizeStartW + $Dx))
    }

    if ($Mode -eq "T" -or $Mode -eq "TL" -or $Mode -eq "TR") {
        $targetH = [Math]::Max($script:MinChatH, [Math]::Min($maxH, $script:ResizeStartH - $Dy))
        $appliedDy = $script:ResizeStartH - $targetH
        $newH = $targetH
        $newTop = $script:ResizeStartTop + $appliedDy
    }

    $ChatPanel.Width  = $newW
    $ChatPanel.Height = $newH
    $window.Left = [Math]::Max($wa.Left + 4, $newLeft)
    $window.Top  = [Math]::Max($wa.Top + 4, $newTop)
}

function Start-ChatResizeDrag {
    param([string]$Mode)
    $script:ResizeMode = $Mode
    $script:ResizeMouseStart = [System.Windows.Forms.Control]::MousePosition
    $script:ResizeStartW = $ChatPanel.Width
    $script:ResizeStartH = $ChatPanel.Height
    $script:ResizeStartLeft = $window.Left
    $script:ResizeStartTop  = $window.Top
    $srcInfo = [System.Windows.PresentationSource]::FromVisual($window)
    $script:ResizeDpiX = if ($srcInfo) { $srcInfo.CompositionTarget.TransformFromDevice.M11 } else { 1.0 }
    $script:ResizeDpiY = if ($srcInfo) { $srcInfo.CompositionTarget.TransformFromDevice.M22 } else { 1.0 }
}

$script:ResizeMode = ""
$ResizeTop.Add_DragStarted({ Start-ChatResizeDrag -Mode "T" })
$ResizeLeft.Add_DragStarted({ Start-ChatResizeDrag -Mode "L" })
$ResizeRight.Add_DragStarted({ Start-ChatResizeDrag -Mode "R" })
$ResizeTopRight.Add_DragStarted({ Start-ChatResizeDrag -Mode "TR" })

foreach ($rt in @($ResizeTop, $ResizeLeft, $ResizeRight, $ResizeTopRight)) {
    $rt.Add_DragDelta({
        if (-not [string]::IsNullOrEmpty($script:ResizeMode) -and $null -ne $script:ResizeMouseStart) {
            $cur = [System.Windows.Forms.Control]::MousePosition
            $dx = ($cur.X - $script:ResizeMouseStart.X) * $script:ResizeDpiX
            $dy = ($cur.Y - $script:ResizeMouseStart.Y) * $script:ResizeDpiY
            Apply-ChatResizeDelta -Mode $script:ResizeMode -Dx $dx -Dy $dy
        }
    })
    $rt.Add_DragCompleted({
        $script:ResizeMode = ""
        Save-ChatPanelSize
    })
}

# Top-Left corner grip (drag to resize both axes, double-click to reset to 420x470)
$ResizeTopLeft.Add_MouseLeftButtonDown({
    param($s, $e)
    if ($e.ClickCount -eq 2) {
        $ChatPanel.Width = 420
        $ChatPanel.Height = 470
        Save-ChatPanelSize
        Clamp-WindowToScreen
        $e.Handled = $true
        return
    }
    Start-ChatResizeDrag -Mode "TL"
    $ResizeTopLeft.CaptureMouse() | Out-Null
    $e.Handled = $true
})
$ResizeTopLeft.Add_MouseMove({
    if ($script:ResizeMode -eq "TL" -and $null -ne $script:ResizeMouseStart) {
        $cur = [System.Windows.Forms.Control]::MousePosition
        $dx = ($cur.X - $script:ResizeMouseStart.X) * $script:ResizeDpiX
        $dy = ($cur.Y - $script:ResizeMouseStart.Y) * $script:ResizeDpiY
        Apply-ChatResizeDelta -Mode "TL" -Dx $dx -Dy $dy
    }
})
$ResizeTopLeft.Add_MouseLeftButtonUp({
    if ($script:ResizeMode -eq "TL") {
        $script:ResizeMode = ""
        $ResizeTopLeft.ReleaseMouseCapture()
        Save-ChatPanelSize
    }
})

# Toggle panel visibility while keeping the floating circle icon pixel-anchored in place
function Toggle-ChatPanel {
    if ($ChatPanel.Visibility -eq "Collapsed") {
        $script:HologramIdleTimer.Stop()
        $script:HologramAnimTimer.Stop()
        Clear-LiveVideoThumb
        Invoke-AnchoredLayoutChange {
            $HologramPanel.Visibility = "Collapsed"
            $FloatMediaCard.Visibility = "Collapsed"
            $ChatPanel.Visibility = "Visible"
        }
        $InputBox.Focus()
    } else {
        Invoke-AnchoredLayoutChange {
            $ChatPanel.Visibility = "Collapsed"
            if ($script:HasPlayedMedia) {
                $FloatMediaCard.Visibility = "Visible"
            }
        }
        $script:HologramIdleTimer.Stop()
        $script:HologramIdleTimer.Start()
    }
}

# --- Drag vs Click Handling on Floating Bubble (Screen-space, zero edge jitter) ---
$script:IsDragging = $false
$script:DragMouseStart = $null
$script:DragWinStartLeft = 0
$script:DragWinStartTop = 0
$script:DragDpiX = 1.0
$script:DragDpiY = 1.0
$script:Moved = $false

$FloatingBubble.Add_MouseLeftButtonDown({
    param($s, $e)
    $script:IsDragging = $true
    $script:Moved = $false
    $script:DragMouseStart = [System.Windows.Forms.Control]::MousePosition
    $script:DragWinStartLeft = $window.Left
    $script:DragWinStartTop  = $window.Top
    $srcInfo = [System.Windows.PresentationSource]::FromVisual($window)
    $script:DragDpiX = if ($srcInfo) { $srcInfo.CompositionTarget.TransformFromDevice.M11 } else { 1.0 }
    $script:DragDpiY = if ($srcInfo) { $srcInfo.CompositionTarget.TransformFromDevice.M22 } else { 1.0 }
    $FloatingBubble.CaptureMouse() | Out-Null
})

$FloatingBubble.Add_MouseMove({
    param($s, $e)
    if ($script:IsDragging -and $null -ne $script:DragMouseStart) {
        $cur = [System.Windows.Forms.Control]::MousePosition
        $dx = ($cur.X - $script:DragMouseStart.X) * $script:DragDpiX
        $dy = ($cur.Y - $script:DragMouseStart.Y) * $script:DragDpiY
        if ([Math]::Abs($dx) -gt 4 -or [Math]::Abs($dy) -gt 4) {
            $script:Moved = $true
        }
        if ($script:Moved) {
            $wa = [System.Windows.SystemParameters]::WorkArea
            $w = if ($window.ActualWidth -gt 0) { $window.ActualWidth } else { 80 }
            $h = if ($window.ActualHeight -gt 0) { $window.ActualHeight } else { 80 }
            $newL = [Math]::Max($wa.Left + 4, [Math]::Min($wa.Right - $w - 4, $script:DragWinStartLeft + $dx))
            $newT = [Math]::Max($wa.Top + 4, [Math]::Min($wa.Bottom - $h - 4, $script:DragWinStartTop + $dy))
            $window.Left = $newL
            $window.Top  = $newT
        }
    }
})

$FloatingBubble.Add_MouseLeftButtonUp({
    param($s, $e)
    if ($script:IsDragging) {
        $script:IsDragging = $false
        $FloatingBubble.ReleaseMouseCapture()
        if (-not $script:Moved) {
            Toggle-ChatPanel
        }
    }
})

$ClosePanelBtn.Add_Click({ Toggle-ChatPanel })
$script:HologramDisabledByUser = $false
$MenuToggle.Add_Click({ Toggle-ChatPanel })
$MenuHologram.Add_Click({
    if ($HologramPanel.Visibility -eq "Visible") {
        $script:HologramDisabledByUser = $true
        $script:HologramIdleTimer.Stop()
        Hide-Hologram
    } else {
        $script:HologramDisabledByUser = $false
        if ($ChatPanel.Visibility -eq "Collapsed") {
            $script:HologramIdleTimer.Stop()
            $HologramPanel.Visibility = "Visible"
            Clamp-WindowToScreen
            $script:HologramAnimTimer.Start()
        }
    }
})
$MenuDuplicate.Add_Click({
    $psArgs = "-NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File `"D:\html\floating-assistant\assistant.ps1`" -Duplicate"
    Start-Process "powershell.exe" -ArgumentList $psArgs -WindowStyle Hidden
})
$MenuDocs.Add_Click({
    if ($ChatPanel.Visibility -eq "Collapsed") { Toggle-ChatPanel }
    Add-ProjectDocsCard
})
$DocsBtn.Add_Click({
    Add-ProjectDocsCard
})
function Toggle-SettingsView {
    if ($SettingsOverlay.Visibility -eq "Collapsed") {
        $AgentOverlay.Visibility = "Collapsed"
        if ($SettingsStack.Children.Count -eq 0) {
            Add-SettingsCard
        }
        $SettingsOverlay.Visibility = "Visible"
    } else {
        $SettingsOverlay.Visibility = "Collapsed"
    }
}
$SettingsBtn.Add_Click({ Toggle-SettingsView })
$SettingsBackBtn.Add_Click({ $SettingsOverlay.Visibility = "Collapsed" })
$MenuSettings.Add_Click({
    if ($ChatPanel.Visibility -eq "Collapsed") { Toggle-ChatPanel }
    $AgentOverlay.Visibility = "Collapsed"
    if ($SettingsStack.Children.Count -eq 0) { Add-SettingsCard }
    $SettingsOverlay.Visibility = "Visible"
})

# --- 24/7 Autonomous Agent Role & Auto-Task Engine (Persisted to agent-config.json) ---
$script:AgentConfigFile = "D:\html\floating-assistant\agent-config.json"
$script:AgentLogFile    = "D:\html\floating-assistant\agent-log.txt"
$script:AgentBusy       = $false
$script:AgentRunCount   = 0
$script:AgentLastRun    = "Never"
$script:AgentLogBoxRef  = $null
$script:AgentToggleBtnRef = $null

$script:AgentConfig = @{
    Enabled      = $false
    Role         = "Autonomous Software Developer & Project Monitor"
    Tasks        = "Monitor project files, summarize changes, flag potential bugs, and keep notes updated."
    TargetFolder = "D:\html\floating-assistant"
    IntervalMin  = 15
}
if ((-not $script:IsDuplicate) -and (Test-Path -LiteralPath $script:AgentConfigFile)) {
    try {
        $lc = Get-Content -LiteralPath $script:AgentConfigFile -Raw -Encoding UTF8 | ConvertFrom-Json
        foreach ($k in @("Enabled","Role","Tasks","TargetFolder","IntervalMin")) {
            if ($null -ne $lc.PSObject.Properties[$k]) {
                $script:AgentConfig[$k] = $lc.$k
            }
        }
    } catch {}
}

function Save-AgentConfig {
    if ($script:IsDuplicate) { return }
    try {
        $j = $script:AgentConfig | ConvertTo-Json -Depth 3
        [System.IO.File]::WriteAllText($script:AgentConfigFile, $j, [System.Text.UTF8Encoding]::new($false))
    } catch {}
}

function Append-AgentLog {
    param([string]$EntryText)
    $stamp = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
    $line = "[$stamp] $EntryText`r`n"
    try {
        [System.IO.File]::AppendAllText($script:AgentLogFile, $line, [System.Text.UTF8Encoding]::new($false))
    } catch {}
    if ($null -ne $script:AgentLogBoxRef) {
        try {
            $script:AgentLogBoxRef.AppendText($line + "`r`n")
            $script:AgentLogBoxRef.ScrollToEnd()
        } catch {}
    }
}

$script:AgentRunState = @{ count = 0; busy = $false; last = "Never"; lastSeenTicks = [long]0; lastSelfWriteTicks = [long]0; watchedPath = "" }

function Update-AgentStatusUi {
    $runCnt = [int]$script:AgentRunState["count"]
    $bcLoc = [System.Windows.Media.BrushConverter]::new()
    if ([bool]$script:AgentConfig["Enabled"]) {
        $modeLbl = if ([int]$script:AgentConfig["IntervalMin"] -eq 0) { "FOREVER" } else { "RUNNING" }
        $AgentBadgeText.Text = ("  -  $modeLbl (Runs: " + $runCnt + ")")
        $AgentBadgeText.Foreground = $bcLoc.ConvertFromString("#4ADE80")
        if ($null -ne $script:AgentToggleBtnRef) {
            $script:AgentToggleBtnRef.Content = "Stop Auto"
            $script:AgentToggleBtnRef.Background = $bcLoc.ConvertFromString("#2B161A")
            $script:AgentToggleBtnRef.Foreground = $bcLoc.ConvertFromString("#FCA5A5")
            $script:AgentToggleBtnRef.BorderBrush = $bcLoc.ConvertFromString("#7F1D1D")
        }
    } else {
        $AgentBadgeText.Text = ("  -  STOPPED (Runs: " + $runCnt + ")")
        $AgentBadgeText.Foreground = $bcLoc.ConvertFromString("#A1A1AA")
        if ($null -ne $script:AgentToggleBtnRef) {
            $script:AgentToggleBtnRef.Content = "Start Auto"
            $script:AgentToggleBtnRef.Background = $bcLoc.ConvertFromString("#132A24")
            $script:AgentToggleBtnRef.Foreground = $bcLoc.ConvertFromString("#6EE7B7")
            $script:AgentToggleBtnRef.BorderBrush = $bcLoc.ConvertFromString("#065F46")
        }
    }
}

$script:AgentTimer = New-Object System.Windows.Threading.DispatcherTimer
$script:AgentTimer.Interval = [TimeSpan]::FromMinutes([Math]::Max(1, [int]$script:AgentConfig["IntervalMin"]))

# --- Multi-Agent Team Store (Starts EMPTY - only shows sub-agents YOU create!) ---
$script:AgentsTeamFile = "D:\html\floating-assistant\agents-team.json"
$script:LiveAgentsFile = "D:\html\floating-assistant\live-agents.json"
$script:AgentsTeam = [System.Collections.ArrayList]::new()
if ((-not $script:IsDuplicate) -and (Test-Path -LiteralPath $script:AgentsTeamFile)) {
    try {
        $rawTeam = Get-Content -LiteralPath $script:AgentsTeamFile -Raw -Encoding UTF8 | ConvertFrom-Json
        foreach ($item in @($rawTeam)) {
            if ($null -ne $item -and (-not [string]::IsNullOrWhiteSpace([string]$item.Name))) {
                $null = $script:AgentsTeam.Add(@{
                    Name  = [string]$item.Name
                    Role  = [string]$item.Role
                    Tasks = [string]$item.Tasks
                })
            }
        }
    } catch {}
}
$script:ActiveAgentIdx = 0
$script:PendingDraftText = ""
$script:PendingDraftAgent = ""
$script:PendingPreviewBoxRef = $null
$script:PendingStatusLblRef = $null

function Save-LiveAgentsRegistry {
    try {
        $reg = [ordered]@{}
        if (Test-Path -LiteralPath $script:LiveAgentsFile) {
            try {
                $existing = Get-Content -LiteralPath $script:LiveAgentsFile -Raw -Encoding UTF8 | ConvertFrom-Json
                foreach ($prop in $existing.PSObject.Properties) {
                    $pIdNum = 0
                    if ([int]::TryParse($prop.Name, [ref]$pIdNum)) {
                        if (Get-Process -Id $pIdNum -ErrorAction SilentlyContinue) {
                            $reg[$prop.Name] = @($prop.Value)
                        }
                    }
                }
            } catch {}
        }
        $myList = @($script:AgentsTeam | ForEach-Object {
            @{ Name = [string]$_["Name"]; Role = [string]$_["Role"]; Tasks = [string]$_["Tasks"]; Owner = [string]$script:AgentName }
        })
        $reg["$PID"] = $myList
        [System.IO.File]::WriteAllText($script:LiveAgentsFile, (ConvertTo-Json -InputObject $reg -Depth 5), [System.Text.UTF8Encoding]::new($false))
    } catch {}
}

function Save-AgentsTeam {
    if (-not $script:IsDuplicate) {
        try {
            $arr = @($script:AgentsTeam | ForEach-Object { @{ Name = $_["Name"]; Role = $_["Role"]; Tasks = $_["Tasks"] } })
            [System.IO.File]::WriteAllText($script:AgentsTeamFile, (ConvertTo-Json -InputObject $arr -Depth 4), [System.Text.UTF8Encoding]::new($false))
        } catch {}
    }
    Save-LiveAgentsRegistry
    if ($null -ne $ChatAgentCombo) { Sync-ChatAgentCombo }
}

function Sync-ChatAgentCombo {
    if ($null -eq $ChatAgentCombo -or $null -eq $ChatAgentCombo.Items) { return }
    $prevSel = if ($null -ne $ChatAgentCombo.SelectedItem) { [string]$ChatAgentCombo.SelectedItem } else { "" }
    $items = [System.Collections.ArrayList]::new()
    $chatLabel = if (-not [string]::IsNullOrWhiteSpace([string]$script:AgentName)) { "$($script:AgentName) (Chat)" } else { "Alisha (Chat)" }
    $null = $items.Add($chatLabel)
    $seenNames = @{}

    # 1. Local sub-agents: ONLY show in Chat dropdown when Start Auto is ON (Enabled)
    if ($null -ne $script:AgentConfig -and [bool]$script:AgentConfig["Enabled"] -and $null -ne $script:AgentsTeam) {
        foreach ($ag in $script:AgentsTeam) {
            $nm = [string]$ag["Name"]
            if (-not [string]::IsNullOrWhiteSpace($nm) -and (-not $seenNames.ContainsKey($nm.ToLower()))) {
                $seenNames[$nm.ToLower()] = $true
                $null = $items.Add($nm)
            }
        }
    }

    # 2. Live sub-agents from duplicate windows (e.g. Alisha #2 -> shows in Alisha's chat!)
    if (Test-Path -LiteralPath $script:LiveAgentsFile) {
        try {
            $regObj = Get-Content -LiteralPath $script:LiveAgentsFile -Raw -Encoding UTF8 | ConvertFrom-Json
            foreach ($prop in $regObj.PSObject.Properties) {
                $pIdNum = 0
                if ([int]::TryParse($prop.Name, [ref]$pIdNum) -and (Get-Process -Id $pIdNum -ErrorAction SilentlyContinue)) {
                    foreach ($ra in @($prop.Value)) {
                        $rnm = [string]$ra.Name
                        if (-not [string]::IsNullOrWhiteSpace($rnm) -and (-not $seenNames.ContainsKey($rnm.ToLower()))) {
                            $seenNames[$rnm.ToLower()] = $true
                            $null = $items.Add($rnm)
                        }
                    }
                }
            }
        } catch {}
    }

    # Only rebuild ComboBox if contents actually changed (prevents dropdown flicker!)
    $same = ($ChatAgentCombo.Items.Count -eq $items.Count)
    if ($same) {
        for ($i = 0; $i -lt $items.Count; $i++) {
            if ([string]$ChatAgentCombo.Items[$i] -ne [string]$items[$i]) { $same = $false; break }
        }
    }
    if (-not $same) {
        $ChatAgentCombo.Items.Clear()
        foreach ($it in $items) { $null = $ChatAgentCombo.Items.Add($it) }
        $restoreIdx = 0
        for ($i = 0; $i -lt $ChatAgentCombo.Items.Count; $i++) {
            if ([string]$ChatAgentCombo.Items[$i] -eq $prevSel) { $restoreIdx = $i; break }
        }
        $ChatAgentCombo.SelectedIndex = $restoreIdx
    }

    $hasSubs = ($items.Count -gt 1)
    $ChatNextAgentBtn.Visibility = if ($hasSubs) { "Visible" } else { "Collapsed" }
    $ChatApproveBtn.Visibility   = if ($hasSubs) { "Visible" } else { "Collapsed" }
}
Sync-ChatAgentCombo

# Lightweight event-guarded sync: skips disk/JSON/Get-Process work unless live-agents.json changed!
$script:LastLiveAgentsTicks = -1L
$script:LiveAgentsSyncTimer = New-Object System.Windows.Threading.DispatcherTimer
$script:LiveAgentsSyncTimer.Interval = [TimeSpan]::FromSeconds(6)
$script:LiveAgentsSyncTimer.Add_Tick({
    if (-not (Test-Path -LiteralPath $script:LiveAgentsFile)) { return }
    try {
        $curT = (Get-Item -LiteralPath $script:LiveAgentsFile -Force).LastWriteTimeUtc.Ticks
        if ($curT -ne $script:LastLiveAgentsTicks) {
            $script:LastLiveAgentsTicks = $curT
            Sync-ChatAgentCombo
        }
    } catch {}
})
$script:LiveAgentsSyncTimer.Start()

$ChatManageAgentBtn.Add_Click({ Toggle-AgentView })
$HideSubAgentBtn.Add_Click({
    $SubAgentBarGrid.Visibility = "Collapsed"
    $ShowSubAgentBtn.Visibility = "Visible"
})
$ShowSubAgentBtn.Add_Click({
    $SubAgentBarGrid.Visibility = "Visible"
    $ShowSubAgentBtn.Visibility = "Collapsed"
})
$ChatNextAgentBtn.Add_Click({
    if ($script:AgentsTeam.Count -eq 0) { return }
    $nextIdx = ([Math]::Max(0, $script:ActiveAgentIdx) + 1) % $script:AgentsTeam.Count
    $script:ActiveAgentIdx = $nextIdx
    if (($nextIdx + 1) -lt $ChatAgentCombo.Items.Count) { $ChatAgentCombo.SelectedIndex = $nextIdx + 1 }
    $nextName = [string]$script:AgentsTeam[$nextIdx]["Name"]
    Add-ChatMessage -Sender "You" -Text ("Pass latest draft to " + $nextName) -IsUser $true
    Invoke-AgentTaskCycle -OverrideInput $script:PendingDraftText
})
$ChatApproveBtn.Add_Click({
    $tp = ([string]$script:AgentConfig["TargetFolder"]).Trim().Trim('"')
    $finalTxt = [string]$script:PendingDraftText
    if ([string]::IsNullOrWhiteSpace($tp)) { $StatusText.Text = "  -  Set a target file in Manage first"; return }
    if ([string]::IsNullOrWhiteSpace($finalTxt)) { $StatusText.Text = "  -  No draft waiting yet"; return }
    try {
        $parentD = [System.IO.Path]::GetDirectoryName($tp)
        if (-not [string]::IsNullOrWhiteSpace($parentD) -and (-not (Test-Path -LiteralPath $parentD))) {
            $null = New-Item -ItemType Directory -Path $parentD -Force
        }
        [System.IO.File]::WriteAllText($tp, $finalTxt.Trim() + "`r`n", [System.Text.UTF8Encoding]::new($false))
        $ticks = (Get-Item -LiteralPath $tp -Force).LastWriteTimeUtc.Ticks
        $script:AgentRunState["lastSelfWriteTicks"] = $ticks
        $script:AgentRunState["lastSeenTicks"] = $ticks
        $script:AgentRunState["watchedPath"] = $tp
        Add-ChatMessage -Sender "Alisha" -Text ("Approved & cleanly updated: ``$tp`` (zero duplicates!)") -IsUser $false
        $StatusText.Text = "  -  Saved cleanly!"
    } catch {
        Add-ChatMessage -Sender "Alisha" -Text ("Save error: " + $_.Exception.Message) -IsUser $false
    }
})

function Invoke-AgentTaskCycle {
    param([string]$OverrideInput = "", [string]$BridgeNote = "")
    $aState = $script:AgentRunState
    if ([bool]$aState["busy"]) { return }
    $aState["busy"] = $true

    $selIdx = [Math]::Max(0, [Math]::Min($script:AgentsTeam.Count - 1, [int]$script:ActiveAgentIdx))
    $curAgent = $script:AgentsTeam[$selIdx]
    $aName   = [string]$curAgent["Name"]
    $aRole   = [string]$curAgent["Role"]
    $aTasks  = [string]$curAgent["Tasks"]
    $aTarget = ([string]$script:AgentConfig["TargetFolder"]).Trim().Trim('"')
    $aUrl    = if (-not [string]::IsNullOrWhiteSpace($script:OllamaUrl)) { [string]$script:OllamaUrl } else { "http://localhost:11434/api/chat" }
    $aModel  = if (-not [string]::IsNullOrWhiteSpace($script:ModelName)) { [string]$script:ModelName } else { "qwen3.5:4b" }

    $StatusText.Text = "  -  $aName working..."
    if ($null -ne $script:PendingStatusLblRef) {
        $script:PendingStatusLblRef.Text = "$aName is preparing the updated draft (waiting for your confirmation)..."
        $script:PendingStatusLblRef.Foreground = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#FBBF24")
    }

    # --- Adaptive OCR Inbox Watcher (auto-learns unknown PDFs inside <TargetFolder>\unknown_forms\) ---
    $ocrInboxDir = if (-not [string]::IsNullOrWhiteSpace($aTarget) -and (Test-Path -LiteralPath $aTarget -PathType Container)) { Join-Path $aTarget "unknown_forms" } else { "" }
    $isOcrProject = (-not [string]::IsNullOrWhiteSpace($aTarget)) -and (Test-Path -LiteralPath $aTarget -PathType Container) -and ((Test-Path -LiteralPath (Join-Path $aTarget "forms-registry.json")) -or (Test-Path -LiteralPath $ocrInboxDir))
    if ($isOcrProject) {
        if (-not (Test-Path -LiteralPath $ocrInboxDir)) {
            try { $null = New-Item -ItemType Directory -Path $ocrInboxDir -Force } catch {}
        }
        $ocrIgnored = @("pending.json", "last_update.json", "agent_status.json")
        $waitingPdfs = @(Get-ChildItem -LiteralPath $ocrInboxDir -File -ErrorAction SilentlyContinue | Where-Object { $ocrIgnored -notcontains $_.Name.ToLower() } | Sort-Object LastWriteTime)
        $learnerScript = Join-Path $PSScriptRoot "pdf_form_learner.py"
        if ($waitingPdfs.Count -gt 0 -and (Test-Path -LiteralPath $learnerScript)) {
            $processedDir = Join-Path $ocrInboxDir "processed"
            if (-not (Test-Path -LiteralPath $processedDir)) {
                try { $null = New-Item -ItemType Directory -Path $processedDir -Force } catch {}
            }
            $learnedCount = 0
            $agentStatusPath = Join-Path $ocrInboxDir "agent_status.json"
            foreach ($wp in $waitingPdfs) {
                try {
                    # Step 1: Broadcast scanning status to BOTH Alisha Agent UI and Web OCR UI
                    $msg1 = "$aName detected '$($wp.Name)' - reading PDF format..."
                    $StatusText.Text = "  -  $msg1"
                    if ($null -ne $script:PendingStatusLblRef) {
                        $script:PendingStatusLblRef.Text = $msg1
                        $script:PendingStatusLblRef.Foreground = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#38BDF8")
                    }
                    $st1 = @{
                        state     = "scanning"
                        agentName = $aName
                        file      = $wp.Name
                        message   = $msg1
                        updatedAt = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
                    } | ConvertTo-Json -Depth 3
                    [System.IO.File]::WriteAllText($agentStatusPath, $st1, [System.Text.UTF8Encoding]::new($false))
                    try { [System.Windows.Threading.Dispatcher]::CurrentDispatcher.Invoke([action]{}, [System.Windows.Threading.DispatcherPriority]::Render) } catch {}

                    # Step 2: Broadcast AI analyzing / updating status before running learner & writing registry
                    $msg2 = "$aName is using AI to analyze '$($wp.Name)', generate parser rules & update forms-registry.json..."
                    $StatusText.Text = "  -  $msg2"
                    if ($null -ne $script:PendingStatusLblRef) {
                        $script:PendingStatusLblRef.Text = $msg2
                        $script:PendingStatusLblRef.Foreground = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#FBBF24")
                    }
                    $st2 = @{
                        state     = "updating"
                        agentName = $aName
                        file      = $wp.Name
                        message   = $msg2
                        updatedAt = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
                    } | ConvertTo-Json -Depth 3
                    [System.IO.File]::WriteAllText($agentStatusPath, $st2, [System.Text.UTF8Encoding]::new($false))
                    try { [System.Windows.Threading.Dispatcher]::CurrentDispatcher.Invoke([action]{}, [System.Windows.Threading.DispatcherPriority]::Render) } catch {}

                    $lrRaw = & python $learnerScript learn --project $aTarget --pdf $wp.FullName --ollama $aUrl --model $aModel 2>&1 | Out-String
                    $lr = $lrRaw | ConvertFrom-Json
                    if ($lr.ok) {
                        $learnedCount++
                        # Notify the OCR Web UI via last_update.json
                        $updPayload = @{
                            status    = "updated"
                            agentName = $aName
                            file      = [string]$lr.file
                            formId    = [string]$lr.formId
                            formName  = [string]$lr.formName
                            columns   = @($lr.columns)
                            rowCount  = [int]$lr.rowCount
                            updatedAt = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
                            message   = "System updated by $aName! Please upload $($lr.file) again (or click Re-Scan Now) to view all data."
                        } | ConvertTo-Json -Depth 5
                        $lastUpdPath = Join-Path $ocrInboxDir "last_update.json"
                        [System.IO.File]::WriteAllText($lastUpdPath, $updPayload, [System.Text.UTF8Encoding]::new($false))

                        # Move processed PDF out of inbox so it is not re-processed
                        $destMoved = Join-Path $processedDir $wp.Name
                        Move-Item -LiteralPath $wp.FullName -Destination $destMoved -Force

                        # Post update summary + extracted rows right into chat
                        $sb = New-Object System.Text.StringBuilder
                        $verb = if ($lr.addedNewForm) { "Auto-Learned New Form & Updated OCR System!" } else { "Form Already Known - Extracted All Data" }
                        [void]$sb.AppendLine("**$verb**")
                        [void]$sb.AppendLine("- **Project:** ``$aTarget``")
                        [void]$sb.AppendLine("- **File:** ``" + $lr.file + "`` (moved to ``unknown_forms\processed\``)")
                        [void]$sb.AppendLine("- **Form Name:** " + $lr.formName + " (``" + $lr.formId + "``)")
                        if (-not [string]::IsNullOrWhiteSpace($lr.backupPath)) {
                            [void]$sb.AppendLine("- **Registry Backup:** ``" + $lr.backupPath + "``")
                        }
                        [void]$sb.AppendLine("- **Saved CSV:** ``" + $lr.csvOut + "``")
                        [void]$sb.AppendLine("- **UI Notification:** Sent to ``ocr_viewer.html`` (user can re-upload or click **Re-Scan Now**)")
                        if ($lr.columns -and $lr.columns.Count -gt 0) {
                            [void]$sb.AppendLine("")
                            [void]$sb.AppendLine("| " + ($lr.columns -join " | ") + " |")
                            [void]$sb.AppendLine("| " + (($lr.columns | ForEach-Object { "---" }) -join " | ") + " |")
                            foreach ($rowArr in $lr.rows) {
                                $cells = @($rowArr | ForEach-Object { [string]$_ })
                                [void]$sb.AppendLine("| " + ($cells -join " | ") + " |")
                            }
                        }
                        Add-ChatMessage -Sender $aName -Text $sb.ToString() -IsUser $false
                        $aState["runs"] = [int]$aState["runs"] + 1
                    } else {
                        Add-ChatMessage -Sender $aName -Text ("Could not learn ``" + $wp.Name + "``: " + $lr.error) -IsUser $false
                    }
                } catch {
                    Add-ChatMessage -Sender $aName -Text ("Form watcher error on ``" + $wp.Name + "``: " + $_.Exception.Message) -IsUser $false
                }
            }
            # Clear pending.json & agent_status.json after processing so green UI banner takes over
            $pendFile = Join-Path $ocrInboxDir "pending.json"
            if (Test-Path -LiteralPath $pendFile) {
                try { Remove-Item -LiteralPath $pendFile -Force } catch {}
            }
            if (Test-Path -LiteralPath $agentStatusPath) {
                try { Remove-Item -LiteralPath $agentStatusPath -Force } catch {}
            }
            $StatusText.Text = "  -  $aName updated $learnedCount form(s)!"
            Set-HologramMood -PoseFile "pose3.png" -SpeechText "OCR form updated!" -LockMood $true
            $aState["busy"] = $false
            if ($null -ne $script:PendingStatusLblRef) {
                $script:PendingStatusLblRef.Text = "$aName updated OCR system ($learnedCount new form(s)). UI notified!"
                $script:PendingStatusLblRef.Foreground = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#34D399")
            }
            return
        } elseif ($aTasks -match '(?i)\b(form|forms|ocr|unknown|format|watch)\b') {
            $StatusText.Text = "  -  $aName watching unknown_forms\ (no new PDFs)"
            if ($null -ne $script:PendingStatusLblRef) {
                $script:PendingStatusLblRef.Text = "Watching $ocrInboxDir - waiting for unknown PDF uploads..."
                $script:PendingStatusLblRef.Foreground = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#94A3B8")
            }
            $aState["busy"] = $false
            return
        }
    }

    # Source text: passed draft (from previous agent) OR existing file contents
    $sourceText = ""
    if (-not [string]::IsNullOrWhiteSpace($OverrideInput)) {
        $sourceText = $OverrideInput.Trim()
    } elseif (-not [string]::IsNullOrWhiteSpace($aTarget) -and (Test-Path -LiteralPath $aTarget -PathType Leaf)) {
        try {
            $sourceText = [System.IO.File]::ReadAllText($aTarget, [System.Text.Encoding]::UTF8).Trim()
            if ($sourceText.Length -gt 8000) { $sourceText = $sourceText.Substring(0, 8000) }
        } catch {}
    }

    $ctxBlock = ""
    if (-not [string]::IsNullOrWhiteSpace($sourceText)) {
        $ctxBlock = "`n`n[CURRENT TEXT TO UPDATE / FIX]`n$sourceText`n[/CURRENT TEXT]"
    } elseif (-not [string]::IsNullOrWhiteSpace($aTarget) -and (Test-Path -LiteralPath $aTarget -PathType Container)) {
        try {
            $pc = Get-ProjectDeepContext -FolderPath $aTarget -MaxFiles 200 -MaxCodeChars 4000
            if ($pc.Ok) { $ctxBlock = "`n`n[TARGET_PROJECT_DATA]`n" + $pc.AiContext + "`n[/TARGET_PROJECT_DATA]" }
        } catch {}
    }

    $bridgeBlock = if (-not [string]::IsNullOrWhiteSpace($BridgeNote)) { "`n`n[USER / AGENT 3 INSTRUCTION]`n$BridgeNote`n[/USER / AGENT 3 INSTRUCTION]" } else { "" }

    $sysMsg = "You are '$aName'. Your role is: $aRole.`nYour task: $aTasks`nCRITICAL RULES:`n- Return ONLY the single clean, updated final document/text (NO duplicate copies, NO '=== Agent Run ===' headers, NO '**Task Status**' meta lines).`n- If correcting existing text, remove random gibberish/typos and fix grammar while preserving the real content.`n- If the user (Agent 3) gave an instruction, follow it precisely."
    $usrMsg = "Please perform your task and return the clean updated version.$bridgeBlock$ctxBlock"

    $rs = [runspacefactory]::CreateRunspace()
    $rs.ApartmentState = "STA"
    $rs.Open()
    $rs.SessionStateProxy.SetVariable("__aUrl", $aUrl)
    $rs.SessionStateProxy.SetVariable("__aModel", $aModel)
    $rs.SessionStateProxy.SetVariable("__aSys", $sysMsg)
    $rs.SessionStateProxy.SetVariable("__aUsr", $usrMsg)

    $ps = [PowerShell]::Create()
    $ps.Runspace = $rs
    $null = $ps.AddScript(@'
        try {
            if ([string]::IsNullOrWhiteSpace($__aUrl)) { $__aUrl = "http://localhost:11434/api/chat" }
            $body = @{
                model    = $__aModel
                stream   = $false
                think    = $false
                options  = @{ num_ctx = 16384 }
                messages = @(
                    @{ role = "system"; content = $__aSys },
                    @{ role = "user";   content = $__aUsr }
                )
            } | ConvertTo-Json -Depth 6
            $bytes = [System.Text.Encoding]::UTF8.GetBytes($body)
            $req = [System.Net.WebRequest]::Create($__aUrl)
            $req.Method = "POST"
            $req.ContentType = "application/json; charset=utf-8"
            $req.Timeout = 120000
            $st = $req.GetRequestStream(); $st.Write($bytes, 0, $bytes.Length); $st.Close()
            $resp = $req.GetResponse()
            $rd = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
            $raw = $rd.ReadToEnd(); $rd.Close(); $resp.Close()
            $obj = $raw | ConvertFrom-Json
            return @{ ok = $true; content = [string]$obj.message.content }
        } catch {
            return @{ ok = $false; error = $_.Exception.Message }
        }
'@)
    $h = $ps.BeginInvoke()
    $poll = New-Object System.Windows.Threading.DispatcherTimer
    $poll.Interval = [TimeSpan]::FromMilliseconds(250)
    $poll.Add_Tick({
        if ($h.IsCompleted) {
            $poll.Stop()
            try {
                $res = $ps.EndInvoke($h) | Select-Object -Last 1
                $aState["count"] = [int]$aState["count"] + 1
                $aState["last"] = (Get-Date).ToString("HH:mm:ss")
                $rNum = [int]$aState["count"]

                if ($res.ok) {
                    $cleanOut = $res.content.Trim()
                    $script:PendingDraftText = $cleanOut
                    $script:PendingDraftAgent = $aName
                    $savedNote = ""
                    # Auto-update target file cleanly (single clean version - zero duplicates!)
                    if (-not [string]::IsNullOrWhiteSpace($aTarget) -and ($aTarget -match '\.[A-Za-z0-9]{1,8}$' -or (Test-Path -LiteralPath $aTarget -PathType Leaf))) {
                        try {
                            $parentD = [System.IO.Path]::GetDirectoryName($aTarget)
                            if (-not [string]::IsNullOrWhiteSpace($parentD) -and (-not (Test-Path -LiteralPath $parentD))) {
                                $null = New-Item -ItemType Directory -Path $parentD -Force
                            }
                            [System.IO.File]::WriteAllText($aTarget, $cleanOut + "`r`n", [System.Text.UTF8Encoding]::new($false))
                            $ticks = (Get-Item -LiteralPath $aTarget -Force).LastWriteTimeUtc.Ticks
                            $aState["lastSelfWriteTicks"] = $ticks
                            $aState["lastSeenTicks"] = $ticks
                            $aState["watchedPath"] = $aTarget
                            $savedNote = " -> Updated $aTarget"
                        } catch {
                            $savedNote = " -> Write error: " + $_.Exception.Message
                        }
                    }
                    Add-ChatMessage -Sender $aName -Text $cleanOut -IsUser $false
                    Append-AgentLog -EntryText ("Run #$rNum [$aName]$savedNote")
                    $StatusText.Text = "  -  $aName done!" + $(if ($savedNote -like "*Updated*") { " File updated." } else { "" })
                    if ($AgentOverlay.Visibility -ne "Visible") {
                        Set-HologramMood -PoseFile "pose3.png" -SpeechText "$aName finished!" -LockMood $true
                    }
                } else {
                    if ($null -ne $script:PendingStatusLblRef) {
                        $script:PendingStatusLblRef.Text = "Error: " + $res.error
                        $script:PendingStatusLblRef.Foreground = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#F87171")
                    }
                    Append-AgentLog -EntryText ("Run #$rNum [$aName] ERROR: " + $res.error)
                    $StatusText.Text = "  -  Agent error"
                }
                Update-AgentStatusUi
            } finally {
                $ps.Dispose()
                $rs.Close()
                $rs.Dispose()
                $aState["busy"] = $false
            }
        }
    }.GetNewClosure())
    $poll.Start()
}

$script:AgentTimer.Add_Tick({
    if ([bool]$script:AgentConfig["Enabled"]) {
        Invoke-AgentTaskCycle
    } else {
        $script:AgentTimer.Stop()
    }
})

# Lightweight 2-second file-save watcher: triggers Agent immediately when YOU edit & save the target file
# (Ignores its own writes so it never causes an infinite loop!)
$script:AgentFileWatchTimer = New-Object System.Windows.Threading.DispatcherTimer
$script:AgentFileWatchTimer.Interval = [TimeSpan]::FromSeconds(2)
$script:AgentFileWatchTimer.Add_Tick({
    if (-not [bool]$script:AgentConfig["Enabled"]) { return }
    $st = $script:AgentRunState
    if ([bool]$st["busy"]) { return }
    $tp = ([string]$script:AgentConfig["TargetFolder"]).Trim().Trim('"')
    if ([string]::IsNullOrWhiteSpace($tp)) { return }
    # Real-time 2-second watcher for OCR unknown_forms\ folder (works regardless of Auto-run interval!)
    if (Test-Path -LiteralPath $tp -PathType Container) {
        $inboxDir = Join-Path $tp "unknown_forms"
        if (Test-Path -LiteralPath $inboxDir -PathType Container) {
            $ocrIgn = @("pending.json", "last_update.json", "agent_status.json")
            $hasNewFile = @(Get-ChildItem -LiteralPath $inboxDir -File -ErrorAction SilentlyContinue | Where-Object { $ocrIgn -notcontains $_.Name.ToLower() }).Count -gt 0
            if ($hasNewFile) {
                Invoke-AgentTaskCycle
            }
        }
        return
    }
    if (-not (Test-Path -LiteralPath $tp -PathType Leaf)) { return }
    try {
        $curTicks = (Get-Item -LiteralPath $tp -Force).LastWriteTimeUtc.Ticks
        if ($st["watchedPath"] -ne $tp) {
            $st["watchedPath"] = $tp
            $st["lastSeenTicks"] = $curTicks
            return
        }
        if ($curTicks -gt [long]$st["lastSeenTicks"] -and $curTicks -ne [long]$st["lastSelfWriteTicks"]) {
            $st["lastSeenTicks"] = $curTicks
            $StatusText.Text = "  -  Detected save in $([System.IO.Path]::GetFileName($tp)) - checking..."
            Append-AgentLog -EntryText ("Detected edit in $tp - auto-checking now...")
            Invoke-AgentTaskCycle
        }
    } catch {}
})
$script:AgentFileWatchTimer.Start()

function Sync-AssistantIdentity {
    param([string]$NewName = "")
    $clean = if ($null -ne $NewName) { ([string]$NewName).Trim() } else { "" }
    if ([string]::IsNullOrWhiteSpace($clean)) { $clean = "Alisha" }
    $script:AgentName = $clean
    if ($null -ne $window) { $window.Title = $clean }
    if ($null -ne $HeaderTitleText) { $HeaderTitleText.Text = $clean }
    if ($null -ne $AgentHeaderTitle) { $AgentHeaderTitle.Text = "24h Auto Agent  [$clean]" }
    if ($null -ne $FloatingBubble) { $FloatingBubble.ToolTip = "$clean - Click to open - Drag to move - Right-click for menu" }
    if ($null -ne $HologramPanel) { $HologramPanel.ToolTip = "$clean Hologram - Click to open chat" }
    if ($null -ne $MenuToggle) { $MenuToggle.Header = "Open / Hide $clean" }
    if ($null -ne $MenuDuplicate) { $MenuDuplicate.Header = "Duplicate $clean" }
    if ($null -ne $MenuExit) { $MenuExit.Header = "Exit $clean" }
    if ($null -ne $ChatAgentCombo) { $ChatAgentCombo.ToolTip = "Choose who receives your next message ($clean Chat or any Sub-Agent)" }

    # Update AI system prompt & history[0] so the model knows its new name immediately
    try {
        if (-not [string]::IsNullOrWhiteSpace([string]$script:SystemPromptTemplate)) {
            $script:SystemPrompt = $script:SystemPromptTemplate -replace '^You are Alisha,', "You are $clean,"
            if ($null -ne $script:History -and $script:History.Count -gt 0 -and $null -ne $script:History[0] -and $script:History[0]["role"] -eq "system") {
                $script:History[0]["content"] = $script:SystemPrompt
            }
        }
    } catch {}

    # Update the welcome greeting bubble in chat immediately if still present (works with RichTextBox!)
    try {
        if ($null -ne $MessagesStack -and $null -ne $MessagesStack.Children -and $MessagesStack.Children.Count -gt 0) {
            $firstBorder = $MessagesStack.Children[0]
            if ($firstBorder -is [System.Windows.Controls.Border] -and [string]$firstBorder.Tag -eq "WELCOME_BUBBLE") {
                $prevCount = $MessagesStack.Children.Count
                $MessagesStack.Children.RemoveAt(0)
                Add-ChatMessage -Sender $clean -Text "Hi! I'm $clean. Ask me to open/close apps, play YouTube, draft Telegram replies, create/update files, or help with coding - by text or voice." -IsUser $false
                $newIdx = $MessagesStack.Children.Count - 1
                $newEl = $MessagesStack.Children[$newIdx]
                $newEl.Tag = "WELCOME_BUBBLE"
                if ($prevCount -gt 1 -and $newIdx -gt 0) {
                    $MessagesStack.Children.RemoveAt($newIdx)
                    $MessagesStack.Children.Insert(0, $newEl)
                }
            }
        }
    } catch {}

    if ($null -ne $ChatAgentCombo) { Sync-ChatAgentCombo }
}

function Set-AgentDisplayName {
    param([string]$NewName)
    $clean = $NewName.Trim()
    if ([string]::IsNullOrWhiteSpace($clean)) { return }
    Sync-AssistantIdentity -NewName $clean
    if ($null -ne $script:AgentConfig) {
        $script:AgentConfig["Name"] = $clean
        Save-AgentConfig
    }
}

# Apply initial instance name (Alisha, Alisha #2, Alisha #3, ...)
$window.Title = $script:AgentName
$HeaderTitleText.Text = $script:AgentName
$AgentHeaderTitle.Text = "24h Auto Agent  [$($script:AgentName)]"
$FloatingBubble.ToolTip = "$($script:AgentName) - Click to open - Drag to move - Right-click for menu"

function Build-AgentPanelUi {
    $AgentStack.Children.Clear()
    $acfg = $script:AgentConfig
    $team = $script:AgentsTeam
    $aStateRef = $script:AgentRunState
    $aTimer = $script:AgentTimer
    $bc = [System.Windows.Media.BrushConverter]::new()

    # Modern Dark ComboBox Template (applied to both Select Sub-Agent & Auto-run)
    $darkComboXaml = @'
<ControlTemplate xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml" TargetType="ComboBox">
  <Grid>
    <ToggleButton Focusable="False" ClickMode="Press" IsChecked="{Binding IsDropDownOpen, Mode=TwoWay, RelativeSource={RelativeSource TemplatedParent}}">
      <ToggleButton.Template>
        <ControlTemplate TargetType="ToggleButton">
          <Border Background="#23232C" BorderBrush="#3F3F4A" BorderThickness="1" CornerRadius="6" Padding="8,0,6,0">
            <Grid>
              <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
              <TextBlock Grid.Column="1" Text="v" Foreground="#94A3B8" FontSize="9" VerticalAlignment="Center" Margin="6,0,2,0"/>
            </Grid>
          </Border>
        </ControlTemplate>
      </ToggleButton.Template>
    </ToggleButton>
    <ContentPresenter IsHitTestVisible="False" Content="{TemplateBinding SelectionBoxItem}" ContentTemplate="{TemplateBinding SelectionBoxItemTemplate}" Margin="9,0,22,0" VerticalAlignment="Center" HorizontalAlignment="Left" TextElement.Foreground="#F1F5F9" TextElement.FontSize="10.5"/>
    <Popup Placement="Bottom" IsOpen="{TemplateBinding IsDropDownOpen}" AllowsTransparency="True" Focusable="False" PopupAnimation="Slide">
      <Border Background="#1E1E26" BorderBrush="#3F3F4A" BorderThickness="1" CornerRadius="7" Margin="0,2,0,0" Padding="2" MinWidth="{Binding ActualWidth, RelativeSource={RelativeSource TemplatedParent}}">
        <ScrollViewer MaxHeight="180" SnapsToDevicePixels="True"><ItemsPresenter KeyboardNavigation.DirectionalNavigation="Contained"/></ScrollViewer>
      </Border>
    </Popup>
  </Grid>
</ControlTemplate>
'@
    $darkComboTpl = [System.Windows.Markup.XamlReader]::Parse($darkComboXaml)
    $setDarkPill = {
        param($btn, [string]$bg, [string]$fg, [string]$bd)
        $btn.Background = $bc.ConvertFromString($bg)
        $btn.Foreground = $bc.ConvertFromString($fg)
        $btn.BorderBrush = $bc.ConvertFromString($bd)
        $btn.BorderThickness = New-Object System.Windows.Thickness(1)
        $btn.Cursor = "Hand"
    }

    # Card 1: Shared Target File / Folder
    $targetCard = New-Object System.Windows.Controls.Border
    $targetCard.Background = $bc.ConvertFromString("#1A1A21")
    $targetCard.BorderBrush = $bc.ConvertFromString("#2E2E3A")
    $targetCard.BorderThickness = New-Object System.Windows.Thickness(1)
    $targetCard.CornerRadius = New-Object System.Windows.CornerRadius(10)
    $targetCard.Padding = New-Object System.Windows.Thickness(11, 9, 11, 9)
    $targetCard.Margin = New-Object System.Windows.Thickness(0, 0, 0, 8)
    $tCardPanel = New-Object System.Windows.Controls.StackPanel

    $fLbl = New-Object System.Windows.Controls.TextBlock
    $fLbl.Text = "Target File / Project Folder"
    $fLbl.Foreground = $bc.ConvertFromString("#94A3B8"); $fLbl.FontSize = 10.5; $fLbl.FontWeight = "SemiBold"
    $null = $tCardPanel.Children.Add($fLbl)
    $fGrid = New-Object System.Windows.Controls.Grid
    $fGrid.Margin = New-Object System.Windows.Thickness(0, 5, 0, 0)
    $fc1 = New-Object System.Windows.Controls.ColumnDefinition; $fc1.Width = New-Object System.Windows.GridLength(1, [System.Windows.GridUnitType]::Star)
    $fc2 = New-Object System.Windows.Controls.ColumnDefinition; $fc2.Width = [System.Windows.GridLength]::Auto
    $null = $fGrid.ColumnDefinitions.Add($fc1); $null = $fGrid.ColumnDefinitions.Add($fc2)

    $folderBox = New-Object System.Windows.Controls.TextBox
    $folderBox.Text = [string]$acfg["TargetFolder"]
    $folderBox.Background = $bc.ConvertFromString("#23232C"); $folderBox.Foreground = $bc.ConvertFromString("#F1F5F9")
    $folderBox.BorderBrush = $bc.ConvertFromString("#3F3F4A"); $folderBox.BorderThickness = New-Object System.Windows.Thickness(1)
    $folderBox.Padding = New-Object System.Windows.Thickness(8, 5, 8, 5); $folderBox.FontSize = 11
    [System.Windows.Controls.Grid]::SetColumn($folderBox, 0)
    $null = $fGrid.Children.Add($folderBox)

    $fbBtn = New-Object System.Windows.Controls.Button
    $fbBtn.Content = "Browse"
    & $setDarkPill $fbBtn "#26262E" "#E2E8F0" "#3F3F4A"
    $fbBtn.Padding = New-Object System.Windows.Thickness(10, 4, 10, 4); $fbBtn.Margin = New-Object System.Windows.Thickness(6, 0, 0, 0)
    $fbBtn.FontSize = 10.5; $fbBtn.FontWeight = "Medium"
    [System.Windows.Controls.Grid]::SetColumn($fbBtn, 1)
    $fbBtn.Add_Click({
        $ofd = New-Object Microsoft.Win32.OpenFileDialog
        $ofd.Title = "Select target file for your agents"
        $ofd.CheckFileExists = $false
        if ($ofd.ShowDialog() -eq $true) {
            $folderBox.Text = $ofd.FileName
            $acfg["TargetFolder"] = $ofd.FileName
            Save-AgentConfig
        }
    }.GetNewClosure())
    $null = $fGrid.Children.Add($fbBtn)
    $null = $tCardPanel.Children.Add($fGrid)
    $targetCard.Child = $tCardPanel
    $null = $AgentStack.Children.Add($targetCard)

    # Card 2: Sub-Agent Editor
    $editorCard = New-Object System.Windows.Controls.Border
    $editorCard.Background = $bc.ConvertFromString("#1A1A21")
    $editorCard.BorderBrush = $bc.ConvertFromString("#2E2E3A")
    $editorCard.BorderThickness = New-Object System.Windows.Thickness(1)
    $editorCard.CornerRadius = New-Object System.Windows.CornerRadius(10)
    $editorCard.Padding = New-Object System.Windows.Thickness(11, 9, 11, 10)
    $editorCard.Margin = New-Object System.Windows.Thickness(0, 0, 0, 8)
    $ePanel = New-Object System.Windows.Controls.StackPanel

    $selLbl = New-Object System.Windows.Controls.TextBlock
    $selLbl.Text = "Select Sub-Agent"
    $selLbl.Foreground = $bc.ConvertFromString("#FBBF24"); $selLbl.FontSize = 10.5; $selLbl.FontWeight = "SemiBold"
    $null = $ePanel.Children.Add($selLbl)

    $selGrid = New-Object System.Windows.Controls.Grid
    $selGrid.Margin = New-Object System.Windows.Thickness(0, 5, 0, 9)
    $sc1 = New-Object System.Windows.Controls.ColumnDefinition; $sc1.Width = New-Object System.Windows.GridLength(1, [System.Windows.GridUnitType]::Star)
    $sc2 = New-Object System.Windows.Controls.ColumnDefinition; $sc2.Width = [System.Windows.GridLength]::Auto
    $sc3 = New-Object System.Windows.Controls.ColumnDefinition; $sc3.Width = [System.Windows.GridLength]::Auto
    $null = $selGrid.ColumnDefinitions.Add($sc1); $null = $selGrid.ColumnDefinitions.Add($sc2); $null = $selGrid.ColumnDefinitions.Add($sc3)

    $agentCombo = New-Object System.Windows.Controls.ComboBox
    $agentCombo.Height = 26; $agentCombo.FontSize = 11
    $agentCombo.Template = $darkComboTpl
    foreach ($ag in $team) { $null = $agentCombo.Items.Add([string]$ag["Name"]) }
    $agentCombo.SelectedIndex = [Math]::Max(0, [Math]::Min($team.Count - 1, [int]$script:ActiveAgentIdx))
    [System.Windows.Controls.Grid]::SetColumn($agentCombo, 0)
    $null = $selGrid.Children.Add($agentCombo)

    $addAgBtn = New-Object System.Windows.Controls.Button
    $addAgBtn.Content = "+ Add"
    & $setDarkPill $addAgBtn "#132A24" "#6EE7B7" "#065F46"
    $addAgBtn.Padding = New-Object System.Windows.Thickness(10, 3, 10, 3); $addAgBtn.Margin = New-Object System.Windows.Thickness(6, 0, 0, 0)
    $addAgBtn.Height = 26; $addAgBtn.FontSize = 10.5; $addAgBtn.FontWeight = "SemiBold"
    [System.Windows.Controls.Grid]::SetColumn($addAgBtn, 1)
    $null = $selGrid.Children.Add($addAgBtn)

    $delAgBtn = New-Object System.Windows.Controls.Button
    $delAgBtn.Content = "Delete"
    & $setDarkPill $delAgBtn "#2B161A" "#FCA5A5" "#7F1D1D"
    $delAgBtn.Padding = New-Object System.Windows.Thickness(10, 3, 10, 3); $delAgBtn.Margin = New-Object System.Windows.Thickness(5, 0, 0, 0)
    $delAgBtn.Height = 26; $delAgBtn.FontSize = 10.5; $delAgBtn.FontWeight = "Medium"
    [System.Windows.Controls.Grid]::SetColumn($delAgBtn, 2)
    $null = $selGrid.Children.Add($delAgBtn)
    $null = $ePanel.Children.Add($selGrid)

    # 3. Selected Agent Name / Role / Task
    $curAg = if ($team.Count -gt 0 -and $agentCombo.SelectedIndex -ge 0) {
        $team[$agentCombo.SelectedIndex]
    } else {
        @{ Name = ""; Role = ""; Tasks = "" }
    }

    $nLbl = New-Object System.Windows.Controls.TextBlock
    $nLbl.Text = "Agent Name"
    $nLbl.Foreground = $bc.ConvertFromString("#94A3B8"); $nLbl.FontSize = 10
    $null = $ePanel.Children.Add($nLbl)
    $nameBox = New-Object System.Windows.Controls.TextBox
    $nameBox.Text = [string]$curAg["Name"]
    $nameBox.Background = $bc.ConvertFromString("#23232C"); $nameBox.Foreground = $bc.ConvertFromString("#F1F5F9")
    $nameBox.BorderBrush = $bc.ConvertFromString("#3F3F4A"); $nameBox.BorderThickness = New-Object System.Windows.Thickness(1)
    $nameBox.Padding = New-Object System.Windows.Thickness(8, 5, 8, 5); $nameBox.Margin = New-Object System.Windows.Thickness(0, 2, 0, 7); $nameBox.FontSize = 11
    $null = $ePanel.Children.Add($nameBox)

    $rLbl = New-Object System.Windows.Controls.TextBlock
    $rLbl.Text = "Agent Role"
    $rLbl.Foreground = $bc.ConvertFromString("#94A3B8"); $rLbl.FontSize = 10
    $null = $ePanel.Children.Add($rLbl)
    $roleBox = New-Object System.Windows.Controls.TextBox
    $roleBox.Text = [string]$curAg["Role"]
    $roleBox.Background = $bc.ConvertFromString("#23232C"); $roleBox.Foreground = $bc.ConvertFromString("#F1F5F9")
    $roleBox.BorderBrush = $bc.ConvertFromString("#3F3F4A"); $roleBox.BorderThickness = New-Object System.Windows.Thickness(1)
    $roleBox.Padding = New-Object System.Windows.Thickness(8, 5, 8, 5); $roleBox.Margin = New-Object System.Windows.Thickness(0, 2, 0, 7); $roleBox.FontSize = 11
    $null = $ePanel.Children.Add($roleBox)

    $tLbl = New-Object System.Windows.Controls.TextBlock
    $tLbl.Text = "Agent Task / Rules"
    $tLbl.Foreground = $bc.ConvertFromString("#94A3B8"); $tLbl.FontSize = 10
    $null = $ePanel.Children.Add($tLbl)
    $taskBox = New-Object System.Windows.Controls.TextBox
    $taskBox.Text = [string]$curAg["Tasks"]
    $taskBox.AcceptsReturn = $true; $taskBox.TextWrapping = "Wrap"; $taskBox.Height = 52; $taskBox.VerticalScrollBarVisibility = "Auto"
    $taskBox.Background = $bc.ConvertFromString("#23232C"); $taskBox.Foreground = $bc.ConvertFromString("#F1F5F9")
    $taskBox.BorderBrush = $bc.ConvertFromString("#3F3F4A"); $taskBox.BorderThickness = New-Object System.Windows.Thickness(1)
    $taskBox.Padding = New-Object System.Windows.Thickness(8, 5, 8, 5); $taskBox.Margin = New-Object System.Windows.Thickness(0, 2, 0, 2); $taskBox.FontSize = 11
    $null = $ePanel.Children.Add($taskBox)
    $editorCard.Child = $ePanel
    $null = $AgentStack.Children.Add($editorCard)

    # Helper closures for switching / saving agent
    $syncAgentFields = {
        $ix = $agentCombo.SelectedIndex
        if ($ix -ge 0 -and $ix -lt $team.Count) {
            $script:ActiveAgentIdx = $ix
            $nameBox.Text = [string]$team[$ix]["Name"]
            $roleBox.Text = [string]$team[$ix]["Role"]
            $taskBox.Text = [string]$team[$ix]["Tasks"]
        }
    }.GetNewClosure()
    $saveCurrentAgent = {
        $newNm = $nameBox.Text.Trim()
        if ([string]::IsNullOrWhiteSpace($newNm)) { $newNm = "Agent " + ($team.Count + 1) }
        if ($team.Count -eq 0) {
            $created = @{ Name = $newNm; Role = $roleBox.Text.Trim(); Tasks = $taskBox.Text.Trim() }
            $null = $team.Add($created)
            $null = $agentCombo.Items.Add($newNm)
            $agentCombo.SelectedIndex = 0
        } else {
            $ix = [Math]::Max(0, [Math]::Min($team.Count - 1, $agentCombo.SelectedIndex))
            $team[$ix]["Name"] = $newNm
            $team[$ix]["Role"] = $roleBox.Text.Trim()
            $team[$ix]["Tasks"] = $taskBox.Text.Trim()
            if ($agentCombo.Items[$ix] -ne $newNm) {
                $agentCombo.Items[$ix] = $newNm
            }
        }
        $acfg["TargetFolder"] = $folderBox.Text.Trim()
        Save-AgentsTeam
        Save-AgentConfig
    }.GetNewClosure()

    $agentCombo.Add_SelectionChanged({ & $syncAgentFields }.GetNewClosure())
    $addAgBtn.Add_Click({
        $newNum = $team.Count + 1
        $newItem = @{ Name = "Agent $newNum"; Role = "Custom Assistant"; Tasks = "Follow the user's instruction and return the clean updated text." }
        $null = $team.Add($newItem)
        $null = $agentCombo.Items.Add($newItem.Name)
        $agentCombo.SelectedIndex = $team.Count - 1
        Save-AgentsTeam
    }.GetNewClosure())
    $delAgBtn.Add_Click({
        if ($team.Count -le 1) { $StatusText.Text = "  -  Keep at least 1 agent"; return }
        $ix = $agentCombo.SelectedIndex
        if ($ix -ge 0) {
            $team.RemoveAt($ix)
            $agentCombo.Items.RemoveAt($ix)
            $agentCombo.SelectedIndex = [Math]::Max(0, $ix - 1)
            Save-AgentsTeam
        }
    }.GetNewClosure())

    # Card 3: Auto-Run Schedule & Action Controls
    $schedCard = New-Object System.Windows.Controls.Border
    $schedCard.Background = $bc.ConvertFromString("#1A1A21")
    $schedCard.BorderBrush = $bc.ConvertFromString("#2E2E3A")
    $schedCard.BorderThickness = New-Object System.Windows.Thickness(1)
    $schedCard.CornerRadius = New-Object System.Windows.CornerRadius(10)
    $schedCard.Padding = New-Object System.Windows.Thickness(11, 9, 11, 9)
    $schedCard.Margin = New-Object System.Windows.Thickness(0, 0, 0, 6)
    $sPanel = New-Object System.Windows.Controls.StackPanel

    $autoRow = New-Object System.Windows.Controls.StackPanel
    $autoRow.Orientation = "Horizontal"
    $autoRow.Margin = New-Object System.Windows.Thickness(0, 0, 0, 8)

    $aLbl = New-Object System.Windows.Controls.TextBlock
    $aLbl.Text = "Auto-run:"
    $aLbl.Foreground = $bc.ConvertFromString("#94A3B8"); $aLbl.FontSize = 10.5
    $aLbl.VerticalAlignment = "Center"; $aLbl.Margin = New-Object System.Windows.Thickness(0, 0, 7, 0)
    $null = $autoRow.Children.Add($aLbl)

    $intCombo = New-Object System.Windows.Controls.ComboBox
    $intCombo.Width = 108; $intCombo.Height = 25; $intCombo.FontSize = 10.5
    $intCombo.Template = $darkComboTpl
    $intOpts = @(1, 5, 15, 30, 60, 360, 1440, 0)
    $selIntIdx = 2
    for ($ix = 0; $ix -lt $intOpts.Count; $ix++) {
        $mv = $intOpts[$ix]
        $ml = if ($mv -eq 0) { "Forever" } elseif ($mv -lt 60) { "$mv min" } elseif ($mv -eq 60) { "1 hour" } elseif ($mv -eq 360) { "6 hours" } else { "24 hours" }
        $null = $intCombo.Items.Add($ml)
        if ($mv -eq [int]$acfg["IntervalMin"]) { $selIntIdx = $ix }
    }
    $intCombo.SelectedIndex = $selIntIdx
    $null = $autoRow.Children.Add($intCombo)

    $autoTogBtn = New-Object System.Windows.Controls.Button
    $autoTogBtn.Content = if ([bool]$acfg["Enabled"]) { "Stop Auto" } else { "Start Auto" }
    if ([bool]$acfg["Enabled"]) {
        & $setDarkPill $autoTogBtn "#2B161A" "#FCA5A5" "#7F1D1D"
    } else {
        & $setDarkPill $autoTogBtn "#132A24" "#6EE7B7" "#065F46"
    }
    $autoTogBtn.Padding = New-Object System.Windows.Thickness(11, 3, 11, 3); $autoTogBtn.Margin = New-Object System.Windows.Thickness(7, 0, 0, 0)
    $autoTogBtn.Height = 25; $autoTogBtn.FontSize = 10.5; $autoTogBtn.FontWeight = "SemiBold"
    $script:AgentToggleBtnRef = $autoTogBtn
    $autoTogBtn.Add_Click({
        & $saveCurrentAgent
        $chosenMin = [int]$intOpts[[Math]::Max(0, $intCombo.SelectedIndex)]
        $acfg["IntervalMin"] = $chosenMin
        $acfg["Enabled"] = (-not [bool]$acfg["Enabled"])
        Save-AgentConfig
        if ([bool]$acfg["Enabled"]) {
            $aTimer.Interval = if ($chosenMin -eq 0) { [TimeSpan]::FromSeconds(3) } else { [TimeSpan]::FromMinutes($chosenMin) }
            $aTimer.Start()
            $autoTogBtn.Content = "Stop Auto"
            $autoTogBtn.Background = $bc.ConvertFromString("#2B161A")
            $autoTogBtn.Foreground = $bc.ConvertFromString("#FCA5A5")
            $autoTogBtn.BorderBrush = $bc.ConvertFromString("#7F1D1D")
            Sync-ChatAgentCombo
            Invoke-AgentTaskCycle
        } else {
            $aTimer.Stop()
            $autoTogBtn.Content = "Start Auto"
            $autoTogBtn.Background = $bc.ConvertFromString("#132A24")
            $autoTogBtn.Foreground = $bc.ConvertFromString("#6EE7B7")
            $autoTogBtn.BorderBrush = $bc.ConvertFromString("#065F46")
            Sync-ChatAgentCombo
        }
        Update-AgentStatusUi
    }.GetNewClosure())
    $null = $autoRow.Children.Add($autoTogBtn)
    $null = $sPanel.Children.Add($autoRow)

    $btnRow = New-Object System.Windows.Controls.WrapPanel

    $runBtn = New-Object System.Windows.Controls.Button
    $runBtn.Content = "Run Selected Agent"
    & $setDarkPill $runBtn "#142636" "#7DD3FC" "#075985"
    $runBtn.Padding = New-Object System.Windows.Thickness(11, 4, 11, 4); $runBtn.Margin = New-Object System.Windows.Thickness(0, 0, 6, 2)
    $runBtn.Height = 26; $runBtn.FontSize = 10.5; $runBtn.FontWeight = "SemiBold"
    $runBtn.Add_Click({
        & $saveCurrentAgent
        $selIx = [Math]::Max(0, $agentCombo.SelectedIndex)
        $script:ActiveAgentIdx = $selIx
        Invoke-AgentTaskCycle
    }.GetNewClosure())
    $null = $btnRow.Children.Add($runBtn)

    $passBtn = New-Object System.Windows.Controls.Button
    $passBtn.Content = "Pass Draft to Next Agent"
    & $setDarkPill $passBtn "#231D33" "#C4B5FD" "#4C1D95"
    $passBtn.Padding = New-Object System.Windows.Thickness(11, 4, 11, 4); $passBtn.Margin = New-Object System.Windows.Thickness(0, 0, 6, 2)
    $passBtn.Height = 26; $passBtn.FontSize = 10.5; $passBtn.FontWeight = "Medium"
    $passBtn.Add_Click({
        & $saveCurrentAgent
        if ($team.Count -gt 1) {
            $nextIdx = ($agentCombo.SelectedIndex + 1) % $team.Count
            $agentCombo.SelectedIndex = $nextIdx
            $script:ActiveAgentIdx = $nextIdx
        }
        $prevDraft = $script:PendingDraftText
        Invoke-AgentTaskCycle -OverrideInput $prevDraft
    }.GetNewClosure())
    $null = $btnRow.Children.Add($passBtn)
    $null = $sPanel.Children.Add($btnRow)
    $schedCard.Child = $sPanel
    $null = $AgentStack.Children.Add($schedCard)

    # Compact Help & Support link row pointing to the live Alisha website
    $agHelpRow = New-Object System.Windows.Controls.StackPanel
    $agHelpRow.Orientation = "Horizontal"
    $agHelpRow.Margin = New-Object System.Windows.Thickness(2, 2, 0, 0)
    $agHelpBtn = New-Object System.Windows.Controls.Button
    $agHelpBtn.Content = "Support & Setup Guide (Website)"
    & $setDarkPill $agHelpBtn "#142636" "#7DD3FC" "#075985"
    $agHelpBtn.Padding = New-Object System.Windows.Thickness(10, 3, 10, 3)
    $agHelpBtn.Height = 24; $agHelpBtn.FontSize = 10
    $agHelpBtn.Add_Click({ Start-Process "https://alisha-hazel-rho.vercel.app/#support" })
    $null = $agHelpRow.Children.Add($agHelpBtn)
    $null = $AgentStack.Children.Add($agHelpRow)

    Update-AgentStatusUi
}
function Toggle-AgentView {
    if ($AgentOverlay.Visibility -eq "Collapsed") {
        $SettingsOverlay.Visibility = "Collapsed"
        if ($AgentStack.Children.Count -eq 0) { Build-AgentPanelUi }
        Update-AgentStatusUi
        $AgentOverlay.Visibility = "Visible"
    } else {
        $AgentOverlay.Visibility = "Collapsed"
    }
}
$AgentBtn.Add_Click({ Toggle-AgentView })
$AgentBackBtn.Add_Click({ $AgentOverlay.Visibility = "Collapsed" })
$MenuAgent.Add_Click({
    if ($ChatPanel.Visibility -eq "Collapsed") { Toggle-ChatPanel }
    $SettingsOverlay.Visibility = "Collapsed"
    if ($AgentStack.Children.Count -eq 0) { Build-AgentPanelUi }
    Update-AgentStatusUi
    $AgentOverlay.Visibility = "Visible"
})

# Auto-resume 24h Agent on startup only for the primary instance (never duplicates)
if ((-not $script:IsDuplicate) -and [bool]$script:AgentConfig["Enabled"]) {
    $initMin = [int]$script:AgentConfig["IntervalMin"]
    $script:AgentTimer.Interval = if ($initMin -eq 0) { [TimeSpan]::FromSeconds(3) } else { [TimeSpan]::FromMinutes([Math]::Max(1, $initMin)) }
    $script:AgentTimer.Start()
    Update-AgentStatusUi
}

# --- Customize Settings & Live Theme Engine (Persisted to settings.json) ---
$script:SettingsFile = "D:\html\floating-assistant\settings.json"
$script:DefaultSettings = [ordered]@{
    BorderColor     = "#3F3F46"
    BgColor         = "#18181B"
    HeaderColor     = "#27272A"
    InputBarColor   = "#202024"
    BubbleColor     = "#3B82F6"
    BorderThickness = 1.0
    CornerRadius    = 16
    Opacity         = 0.95
    FontSize        = 12.5
    Topmost         = $true
    ShowHologram    = $true
    AiProvider      = "local"
    OllamaUrl       = "http://localhost:11434/api/chat"
    LocalModel      = "qwen3.5:4b"
    ApiBaseUrl      = "https://api.openai.com/v1/chat/completions"
    ApiModel        = "gpt-4o-mini"
    ApiKey          = ""
    AutoClearCacheDays   = 0
    LastCacheClear       = ""
    DownloadGuardEnabled = $true
    AssistantName        = "Alisha"
    HologramImagePath    = ""
    HologramRemoveBg     = $false
    HologramNoBgPath     = ""
    HologramImagePaths   = @("", "", "")
    HologramNoBgPaths    = @("", "", "")
    HologramSticker      = ""
    HologramStickerColor = "#FFFFFF"
    HologramStickerX     = @(0.72, 0.72, 0.72)
    HologramStickerY     = @(0.12, 0.12, 0.12)
}

$script:AppSettings = @{}
foreach ($k in $script:DefaultSettings.Keys) { $script:AppSettings[$k] = $script:DefaultSettings[$k] }
if (Test-Path -LiteralPath $script:SettingsFile) {
    try {
        $loaded = Get-Content -LiteralPath $script:SettingsFile -Raw -Encoding UTF8 | ConvertFrom-Json
        foreach ($k in $script:DefaultSettings.Keys) {
            if ($null -ne $loaded.PSObject.Properties[$k]) {
                $script:AppSettings[$k] = $loaded.$k
            }
        }
    } catch {}
}

function Save-AlishaSettings {
    try {
        $json = $script:AppSettings | ConvertTo-Json -Depth 3
        [System.IO.File]::WriteAllText($script:SettingsFile, $json, [System.Text.UTF8Encoding]::new($false))
    } catch {}
}

function Apply-AlishaSettings {
    $bc = [System.Windows.Media.BrushConverter]::new()
    try {
        $alpha = [byte][Math]::Max(175, [Math]::Min(255, [int]([double]$script:AppSettings.Opacity * 255)))
        $baseCol = [System.Windows.Media.ColorConverter]::ConvertFromString([string]$script:AppSettings.BgColor)
        $ChatPanel.Background = New-Object System.Windows.Media.SolidColorBrush([System.Windows.Media.Color]::FromArgb($alpha, $baseCol.R, $baseCol.G, $baseCol.B))
    } catch {}
    try {
        $hdrCol = $bc.ConvertFromString([string]$script:AppSettings.HeaderColor)
        $ChatHeaderBorder.Background = $hdrCol
    } catch {}
    try {
        $inpCol = $bc.ConvertFromString([string]$script:AppSettings.InputBarColor)
        $ChatInputBorder.Background = $inpCol
    } catch {}
    try {
        $bBrush = $bc.ConvertFromString([string]$script:AppSettings.BorderColor)
        $ChatPanel.BorderBrush = $bBrush
        $ChatInputBorder.BorderBrush = $bBrush
        $QuickBar.BorderBrush = $bBrush
    } catch {}
    try {
        $FloatingBubble.BorderBrush = $bc.ConvertFromString([string]$script:AppSettings.BubbleColor)
    } catch {}

    $bt = [Math]::Max(0, [Math]::Min(4, [double]$script:AppSettings.BorderThickness))
    $ChatPanel.BorderThickness = New-Object System.Windows.Thickness($bt)

    $cr = [Math]::Max(6, [Math]::Min(24, [int]$script:AppSettings.CornerRadius))
    $ChatPanel.CornerRadius = New-Object System.Windows.CornerRadius($cr)
    $ChatHeaderBorder.CornerRadius = New-Object System.Windows.CornerRadius($cr, $cr, 0, 0)
    $ChatInputBorder.CornerRadius = New-Object System.Windows.CornerRadius(0, 0, $cr, $cr)

    $fs = [Math]::Max(11, [Math]::Min(16, [double]$script:AppSettings.FontSize))
    $InputBox.FontSize = $fs

    $window.Topmost = [bool]$script:AppSettings.Topmost
    $script:HologramDisabledByUser = (-not [bool]$script:AppSettings.ShowHologram)

    # Sync custom assistant display name & system identity (non-duplicates follow settings.json)
    if (-not $script:IsDuplicate) {
        $customNm = ([string]$script:AppSettings["AssistantName"]).Trim()
        if ([string]::IsNullOrWhiteSpace($customNm)) { $customNm = "Alisha" }
        Sync-AssistantIdentity -NewName $customNm
    }

    # Sync live AI provider settings
    if (-not [string]::IsNullOrWhiteSpace([string]$script:AppSettings["OllamaUrl"])) {
        $script:OllamaUrl = [string]$script:AppSettings["OllamaUrl"]
    }
    if (-not [string]::IsNullOrWhiteSpace([string]$script:AppSettings["LocalModel"])) {
        $script:ModelName = [string]$script:AppSettings["LocalModel"]
    }
    if ($script:HologramDisabledByUser -and $HologramPanel.Visibility -eq "Visible") {
        Hide-Hologram
    }

    # Sync custom hologram pictures (supports up to 3 photos cycling automatically!)
    try {
        $origArr = @("", "", "")
        $nobgArr = @("", "", "")
        if ($null -ne $script:AppSettings["HologramImagePaths"]) {
            $rawOrig = @($script:AppSettings["HologramImagePaths"])
            for ($si = 0; $si -lt 3; $si++) {
                if ($si -lt $rawOrig.Count -and $null -ne $rawOrig[$si]) { $origArr[$si] = ([string]$rawOrig[$si]).Trim() }
            }
        }
        if ($null -ne $script:AppSettings["HologramNoBgPaths"]) {
            $rawNobg = @($script:AppSettings["HologramNoBgPaths"])
            for ($si = 0; $si -lt 3; $si++) {
                if ($si -lt $rawNobg.Count -and $null -ne $rawNobg[$si]) { $nobgArr[$si] = ([string]$rawNobg[$si]).Trim() }
            }
        }
        # Migrate legacy single-image settings into Slot 1 automatically
        if ([string]::IsNullOrWhiteSpace($origArr[0]) -and (-not [string]::IsNullOrWhiteSpace([string]$script:AppSettings["HologramImagePath"]))) {
            $origArr[0] = ([string]$script:AppSettings["HologramImagePath"]).Trim()
        }
        if ([string]::IsNullOrWhiteSpace($nobgArr[0]) -and (-not [string]::IsNullOrWhiteSpace([string]$script:AppSettings["HologramNoBgPath"]))) {
            $nobgArr[0] = ([string]$script:AppSettings["HologramNoBgPath"]).Trim()
        }
        $script:AppSettings["HologramImagePaths"] = $origArr
        $script:AppSettings["HologramNoBgPaths"]  = $nobgArr

        $useNobg = [bool]$script:AppSettings["HologramRemoveBg"]
        $loadedList = [System.Collections.ArrayList]::new()
        for ($si = 0; $si -lt 3; $si++) {
            $hp = if ($useNobg -and (-not [string]::IsNullOrWhiteSpace($nobgArr[$si])) -and (Test-Path -LiteralPath $nobgArr[$si] -PathType Leaf)) {
                $nobgArr[$si]
            } else {
                $origArr[$si]
            }
            if (-not [string]::IsNullOrWhiteSpace($hp) -and (Test-Path -LiteralPath $hp -PathType Leaf)) {
                $cb = New-Object System.Windows.Media.Imaging.BitmapImage
                $cb.BeginInit()
                $cb.CacheOption = [System.Windows.Media.Imaging.BitmapCacheOption]::OnLoad
                $cb.UriSource = New-Object System.Uri($hp)
                $cb.EndInit()
                $cb.Freeze()
                $null = $loadedList.Add($cb)
            }
        }
        if ($loadedList.Count -gt 0) {
            $script:CustomHoloBitmaps = @($loadedList.ToArray())
            $script:CustomHoloIdx = $script:CustomHoloIdx % $script:CustomHoloBitmaps.Count
            $script:CustomHoloBitmap = $script:CustomHoloBitmaps[$script:CustomHoloIdx]
            if ($null -ne $HoloImage) { $HoloImage.Source = $script:CustomHoloBitmap }
        } else {
            $script:CustomHoloBitmaps = @()
            $script:CustomHoloBitmap = $null
            if ($null -ne $HoloImage -and $null -ne $script:HoloActivities -and $script:HoloActivities.Count -gt 0) {
                $defPose = $script:HoloActivities[0].pose
                if ($script:HoloBitmapCache.ContainsKey($defPose)) {
                    $HoloImage.Source = $script:HoloBitmapCache[$defPose]
                }
            }
        }
    } catch {
        $script:CustomHoloBitmaps = @()
        $script:CustomHoloBitmap = $null
    }

    # Sync custom hologram sticker / emoji overlay
    try {
        if ($null -ne $HoloStickerBadge) {
            $stk = ([string]$script:AppSettings["HologramSticker"]).Trim()
            if ([string]::IsNullOrWhiteSpace($stk)) {
                $HoloStickerBadge.Text = ""
                $HoloStickerBadge.Visibility = "Collapsed"
            } else {
                $HoloStickerBadge.Text = $stk
                $stkCol = ([string]$script:AppSettings["HologramStickerColor"]).Trim()
                if (-not [string]::IsNullOrWhiteSpace($stkCol)) {
                    try { $HoloStickerBadge.Foreground = $bc.ConvertFromString($stkCol) } catch {}
                }
                $HoloStickerBadge.Visibility = "Visible"
            }
        }
    } catch {}
}

# Apply saved settings immediately on startup
Apply-AlishaSettings

function Add-SettingsCard {
    $cfg = $script:AppSettings
    $defCfg = $script:DefaultSettings
    $bc = [System.Windows.Media.BrushConverter]::new()

    # --- 0. Assistant Name Card ---
    $nameCard = New-Object System.Windows.Controls.Border
    $nameCard.CornerRadius = New-Object System.Windows.CornerRadius(12)
    $nameCard.Padding = New-Object System.Windows.Thickness(12, 10, 12, 12)
    $nameCard.Margin = New-Object System.Windows.Thickness(0, 0, 0, 10)
    $nameCard.Background = $bc.ConvertFromString("#1A1A21")
    $nameCard.BorderBrush = $bc.ConvertFromString("#2E2E3A")
    $nameCard.BorderThickness = New-Object System.Windows.Thickness(1)
    $nameCard.HorizontalAlignment = "Stretch"

    $nmPanel = New-Object System.Windows.Controls.StackPanel
    $nmTitle = New-Object System.Windows.Controls.TextBlock
    $nmTitle.Text = "Assistant Name"
    $nmTitle.Foreground = $bc.ConvertFromString("#F8FAFC")
    $nmTitle.FontSize = 12.5
    $nmTitle.FontWeight = "SemiBold"
    $nmTitle.Margin = New-Object System.Windows.Thickness(0, 0, 0, 4)
    $null = $nmPanel.Children.Add($nmTitle)

    $nmHint = New-Object System.Windows.Controls.TextBlock
    $nmHint.Text = "Customize the name shown in the header, chat dropdown, agent panel, and tooltip."
    $nmHint.Foreground = $bc.ConvertFromString("#94A3B8")
    $nmHint.FontSize = 10
    $nmHint.TextWrapping = "Wrap"
    $nmHint.Margin = New-Object System.Windows.Thickness(0, 0, 0, 7)
    $null = $nmPanel.Children.Add($nmHint)

    $nmGrid = New-Object System.Windows.Controls.Grid
    $nc1 = New-Object System.Windows.Controls.ColumnDefinition; $nc1.Width = New-Object System.Windows.GridLength(1, [System.Windows.GridUnitType]::Star)
    $nc2 = New-Object System.Windows.Controls.ColumnDefinition; $nc2.Width = [System.Windows.GridLength]::Auto
    $nc3 = New-Object System.Windows.Controls.ColumnDefinition; $nc3.Width = [System.Windows.GridLength]::Auto
    $null = $nmGrid.ColumnDefinitions.Add($nc1); $null = $nmGrid.ColumnDefinitions.Add($nc2); $null = $nmGrid.ColumnDefinitions.Add($nc3)

    $nmBox = New-Object System.Windows.Controls.TextBox
    $nmBox.Text = if (-not [string]::IsNullOrWhiteSpace([string]$script:AgentName)) { [string]$script:AgentName } else { [string]$cfg["AssistantName"] }
    $nmBox.Background = $bc.ConvertFromString("#23232C")
    $nmBox.Foreground = $bc.ConvertFromString("#F1F5F9")
    $nmBox.BorderBrush = $bc.ConvertFromString("#3F3F4A")
    $nmBox.BorderThickness = New-Object System.Windows.Thickness(1)
    $nmBox.Padding = New-Object System.Windows.Thickness(8, 5, 8, 5)
    $nmBox.FontSize = 11
    [System.Windows.Controls.Grid]::SetColumn($nmBox, 0)
    $null = $nmGrid.Children.Add($nmBox)

    $nmSaveBtn = New-Object System.Windows.Controls.Button
    $nmSaveBtn.Content = "Save Name"
    $nmSaveBtn.Background = $bc.ConvertFromString("#132A24")
    $nmSaveBtn.Foreground = $bc.ConvertFromString("#6EE7B7")
    $nmSaveBtn.BorderBrush = $bc.ConvertFromString("#065F46")
    $nmSaveBtn.BorderThickness = New-Object System.Windows.Thickness(1)
    $nmSaveBtn.Padding = New-Object System.Windows.Thickness(10, 4, 10, 4)
    $nmSaveBtn.Margin = New-Object System.Windows.Thickness(6, 0, 0, 0)
    $nmSaveBtn.FontSize = 10.5; $nmSaveBtn.FontWeight = "SemiBold"; $nmSaveBtn.Cursor = "Hand"
    [System.Windows.Controls.Grid]::SetColumn($nmSaveBtn, 1)
    $null = $nmGrid.Children.Add($nmSaveBtn)

    $nmResetBtn = New-Object System.Windows.Controls.Button
    $nmResetBtn.Content = "Reset"
    $nmResetBtn.Background = $bc.ConvertFromString("#26262E")
    $nmResetBtn.Foreground = $bc.ConvertFromString("#E2E8F0")
    $nmResetBtn.BorderBrush = $bc.ConvertFromString("#3F3F4A")
    $nmResetBtn.BorderThickness = New-Object System.Windows.Thickness(1)
    $nmResetBtn.Padding = New-Object System.Windows.Thickness(9, 4, 9, 4)
    $nmResetBtn.Margin = New-Object System.Windows.Thickness(5, 0, 0, 0)
    $nmResetBtn.FontSize = 10.5; $nmResetBtn.Cursor = "Hand"
    [System.Windows.Controls.Grid]::SetColumn($nmResetBtn, 2)
    $null = $nmGrid.Children.Add($nmResetBtn)
    $null = $nmPanel.Children.Add($nmGrid)

    $nmStatusLbl = New-Object System.Windows.Controls.TextBlock
    $nmStatusLbl.Foreground = $bc.ConvertFromString("#34D399")
    $nmStatusLbl.FontSize = 10
    $nmStatusLbl.Margin = New-Object System.Windows.Thickness(0, 5, 0, 0)
    $null = $nmPanel.Children.Add($nmStatusLbl)

    $isDupLoc = [bool]$script:IsDuplicate
    $nmSaveBtn.Add_Click({
        $newNm = $nmBox.Text.Trim()
        if ([string]::IsNullOrWhiteSpace($newNm)) {
            $nmStatusLbl.Foreground = $bc.ConvertFromString("#F87171")
            $nmStatusLbl.Text = "Please enter a name (cannot be empty)."
            $nmBox.BorderBrush = $bc.ConvertFromString("#EF4444")
            return
        }
        $nmBox.BorderBrush = $bc.ConvertFromString("#10B981")
        Set-AgentDisplayName -NewName $newNm
        if (-not $isDupLoc) {
            $cfg["AssistantName"] = $newNm
            Save-AlishaSettings
        }
        if ($null -ne $ChatAgentCombo) { Sync-ChatAgentCombo }
        $nmStatusLbl.Foreground = $bc.ConvertFromString("#34D399")
        $nmStatusLbl.Text = "Saved! Assistant renamed to '$newNm'."
        $StatusText.Text = "  -  Renamed to $newNm"
    }.GetNewClosure())

    $nmResetBtn.Add_Click({
        $nmBox.Text = "Alisha"
        $nmBox.BorderBrush = $bc.ConvertFromString("#3F3F4A")
        Set-AgentDisplayName -NewName "Alisha"
        if (-not $isDupLoc) {
            $cfg["AssistantName"] = "Alisha"
            Save-AlishaSettings
        }
        if ($null -ne $ChatAgentCombo) { Sync-ChatAgentCombo }
        $nmStatusLbl.Foreground = $bc.ConvertFromString("#7DD3FC")
        $nmStatusLbl.Text = "Reset to default name: Alisha."
        $StatusText.Text = "  -  Renamed to Alisha"
    }.GetNewClosure())

    $nameCard.Child = $nmPanel
    $null = $SettingsStack.Children.Add($nameCard)

    # --- 0b. Custom Hologram Picture Card ---
    $holoCard = New-Object System.Windows.Controls.Border
    $holoCard.CornerRadius = New-Object System.Windows.CornerRadius(12)
    $holoCard.Padding = New-Object System.Windows.Thickness(12, 10, 12, 12)
    $holoCard.Margin = New-Object System.Windows.Thickness(0, 0, 0, 10)
    $holoCard.Background = $bc.ConvertFromString("#1A1A21")
    $holoCard.BorderBrush = $bc.ConvertFromString("#2E2E3A")
    $holoCard.BorderThickness = New-Object System.Windows.Thickness(1)
    $holoCard.HorizontalAlignment = "Stretch"

    $hcPanel = New-Object System.Windows.Controls.StackPanel
    $hcTitle = New-Object System.Windows.Controls.TextBlock
    $hcTitle.Text = "Hologram Pictures (up to 3 photos)"
    $hcTitle.Foreground = $bc.ConvertFromString("#F8FAFC")
    $hcTitle.FontSize = 12.5
    $hcTitle.FontWeight = "SemiBold"
    $hcTitle.Margin = New-Object System.Windows.Thickness(0, 0, 0, 3)
    $null = $hcPanel.Children.Add($hcTitle)

    $hcDesc = New-Object System.Windows.Controls.TextBlock
    $hcDesc.Text = "Add 1 to 3 custom photos. The hologram cycles between them automatically!"
    $hcDesc.Foreground = $bc.ConvertFromString("#94A3B8")
    $hcDesc.FontSize = 10
    $hcDesc.TextWrapping = "Wrap"
    $hcDesc.Margin = New-Object System.Windows.Thickness(0, 0, 0, 8)
    $null = $hcPanel.Children.Add($hcDesc)

    # Ensure 3-element arrays exist
    if ($null -eq $cfg["HologramImagePaths"] -or @($cfg["HologramImagePaths"]).Count -lt 3) {
        $tmpO = @("", "", "")
        $rawO = @($cfg["HologramImagePaths"])
        for ($k = 0; $k -lt 3; $k++) { if ($k -lt $rawO.Count -and $null -ne $rawO[$k]) { $tmpO[$k] = [string]$rawO[$k] } }
        $cfg["HologramImagePaths"] = $tmpO
    }
    if ($null -eq $cfg["HologramNoBgPaths"] -or @($cfg["HologramNoBgPaths"]).Count -lt 3) {
        $tmpN = @("", "", "")
        $rawN = @($cfg["HologramNoBgPaths"])
        for ($k = 0; $k -lt 3; $k++) { if ($k -lt $rawN.Count -and $null -ne $rawN[$k]) { $tmpN[$k] = [string]$rawN[$k] } }
        $cfg["HologramNoBgPaths"] = $tmpN
    }

    $hcRemoveBgChk = New-Object System.Windows.Controls.CheckBox
    $hcRemoveBgChk.Content = "Auto-remove background (transparent PNG)"
    $hcRemoveBgChk.Foreground = $bc.ConvertFromString("#E4E4E7")
    $hcRemoveBgChk.FontSize = 10
    $hcRemoveBgChk.IsChecked = [bool]$cfg["HologramRemoveBg"]
    $hcRemoveBgChk.Margin = New-Object System.Windows.Thickness(0, 8, 0, 6)

    $slotsGrid = New-Object System.Windows.Controls.Primitives.UniformGrid
    $slotsGrid.Columns = 3
    $slotThumbImgs = @($null, $null, $null)
    $slotLabels = @($null, $null, $null)

    $refreshSlotThumb = {
        param([int]$slotIdx, $thumbImgEl, $lblEl)
        $origP = ([string]$cfg["HologramImagePaths"][$slotIdx]).Trim()
        $nobgP = ([string]$cfg["HologramNoBgPaths"][$slotIdx]).Trim()
        $useNb = [bool]$cfg["HologramRemoveBg"]
        $showP = if ($useNb -and (-not [string]::IsNullOrWhiteSpace($nobgP)) -and (Test-Path -LiteralPath $nobgP -PathType Leaf)) {
            $nobgP
        } else {
            $origP
        }
        if (-not [string]::IsNullOrWhiteSpace($showP) -and (Test-Path -LiteralPath $showP -PathType Leaf)) {
            try {
                $bi = New-Object System.Windows.Media.Imaging.BitmapImage
                $bi.BeginInit()
                $bi.CacheOption = [System.Windows.Media.Imaging.BitmapCacheOption]::OnLoad
                $bi.UriSource = New-Object System.Uri($showP)
                $bi.EndInit()
                $bi.Freeze()
                $thumbImgEl.Source = $bi
                $lblEl.Text = "Photo $($slotIdx + 1)"
                $lblEl.Foreground = $bc.ConvertFromString("#6EE7B7")
            } catch {
                $thumbImgEl.Source = $null
                $lblEl.Text = "Empty"
                $lblEl.Foreground = $bc.ConvertFromString("#64748B")
            }
        } else {
            $thumbImgEl.Source = $null
            $lblEl.Text = "Slot $($slotIdx + 1)"
            $lblEl.Foreground = $bc.ConvertFromString("#64748B")
        }
    }.GetNewClosure()

    $runSlotBgRemove = {
        param([int]$slotIdx, [string]$srcImg, $thumbImgEl, $lblEl)
        if ([string]::IsNullOrWhiteSpace($srcImg) -or (-not (Test-Path -LiteralPath $srcImg -PathType Leaf))) { return }
        $hcDesc.Foreground = $bc.ConvertFromString("#7DD3FC")
        $hcDesc.Text = "AI removing background for Photo $($slotIdx + 1)..."
        $outPng = "D:\html\floating-assistant\custom-hologram-nobg-$($slotIdx + 1).png"
        $venvPy = "D:\html\floating-assistant\.rembg-venv\Scripts\python.exe"
        $rembgScript = "D:\html\floating-assistant\remove_bg.py"

        $rsBg = [runspacefactory]::CreateRunspace()
        $rsBg.Open()
        $rsBg.SessionStateProxy.SetVariable("__srcImg", $srcImg)
        $rsBg.SessionStateProxy.SetVariable("__outPng", $outPng)
        $rsBg.SessionStateProxy.SetVariable("__venvPy", $venvPy)
        $rsBg.SessionStateProxy.SetVariable("__rembgScript", $rembgScript)
        $psBg = [PowerShell]::Create()
        $psBg.Runspace = $rsBg
        $null = $psBg.AddScript({
            try {
                if ((Test-Path -LiteralPath $__venvPy) -and (Test-Path -LiteralPath $__rembgScript)) {
                    $pyOut = & $__venvPy $__rembgScript $__srcImg $__outPng 2>&1 | Out-String
                    if ($LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath $__outPng)) {
                        return @{ ok = $true; outPath = $__outPng; engine = "AI rembg" }
                    }
                }
                Add-Type -AssemblyName System.Drawing
                $cs = @'
using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;

public static class AlishaBgRemover {
    public static bool Process(string srcPath, string dstPath, int tol) {
        using (Bitmap src = new Bitmap(srcPath)) {
            int w = src.Width, h = src.Height;
            Bitmap work = new Bitmap(w, h, PixelFormat.Format32bppArgb);
            using (Graphics g = Graphics.FromImage(work)) { g.DrawImage(src, 0, 0, w, h); }
            Rectangle rect = new Rectangle(0, 0, w, h);
            BitmapData data = work.LockBits(rect, ImageLockMode.ReadWrite, PixelFormat.Format32bppArgb);
            byte[] px = new byte[w * h * 4];
            Marshal.Copy(data.Scan0, px, 0, px.Length);

            int[] xs = { 0, w - 1, 0, w - 1 };
            int[] ys = { 0, 0, h - 1, h - 1 };
            double sr = 0, sg = 0, sb = 0; int sc = 0;
            for (int k = 0; k < 4; k++) {
                int o = (ys[k] * w + xs[k]) * 4;
                if (px[o + 3] > 20) { sb += px[o]; sg += px[o + 1]; sr += px[o + 2]; sc++; }
            }
            int br = sc > 0 ? (int)(sr / sc) : 0;
            int bg = sc > 0 ? (int)(sg / sc) : 0;
            int bb = sc > 0 ? (int)(sb / sc) : 0;
            int tolSq = tol * tol;

            bool[] vis = new bool[w * h];
            Queue<int> q = new Queue<int>();
            Func<int, bool> isBg = (idx) => {
                int o = idx * 4;
                if (px[o + 3] < 25) return true;
                int dr = px[o + 2] - br, dg = px[o + 1] - bg, db = px[o] - bb;
                return (dr * dr + dg * dg + db * db) <= tolSq;
            };

            for (int x = 0; x < w; x++) {
                int i1 = x, i2 = (h - 1) * w + x;
                if (!vis[i1] && isBg(i1)) { vis[i1] = true; q.Enqueue(i1); }
                if (!vis[i2] && isBg(i2)) { vis[i2] = true; q.Enqueue(i2); }
            }
            for (int y = 0; y < h; y++) {
                int i1 = y * w, i2 = y * w + (w - 1);
                if (!vis[i1] && isBg(i1)) { vis[i1] = true; q.Enqueue(i1); }
                if (!vis[i2] && isBg(i2)) { vis[i2] = true; q.Enqueue(i2); }
            }

            while (q.Count > 0) {
                int i = q.Dequeue();
                int x = i % w, y = i / w;
                if (x > 0)     { int n = i - 1; if (!vis[n] && isBg(n)) { vis[n] = true; q.Enqueue(n); } }
                if (x < w - 1) { int n = i + 1; if (!vis[n] && isBg(n)) { vis[n] = true; q.Enqueue(n); } }
                if (y > 0)     { int n = i - w; if (!vis[n] && isBg(n)) { vis[n] = true; q.Enqueue(n); } }
                if (y < h - 1) { int n = i + w; if (!vis[n] && isBg(n)) { vis[n] = true; q.Enqueue(n); } }
            }

            int minX = w, minY = h, maxX = 0, maxY = 0;
            for (int i = 0; i < w * h; i++) {
                int o = i * 4;
                if (vis[i]) { px[o + 3] = 0; }
                else if (px[o + 3] > 20) {
                    int x = i % w, y = i / w;
                    if (x < minX) minX = x; if (x > maxX) maxX = x;
                    if (y < minY) minY = y; if (y > maxY) maxY = y;
                }
            }
            Marshal.Copy(px, 0, data.Scan0, px.Length);
            work.UnlockBits(data);

            int pad = 10;
            int cx = Math.Max(0, minX - pad), cy = Math.Max(0, minY - pad);
            int cw = Math.Min(w - cx, (maxX - minX + 1) + pad * 2);
            int ch = Math.Min(h - cy, (maxY - minY + 1) + pad * 2);
            if (cw > 10 && ch > 10 && maxX >= minX) {
                using (Bitmap cropped = work.Clone(new Rectangle(cx, cy, cw, ch), PixelFormat.Format32bppArgb)) {
                    cropped.Save(dstPath, ImageFormat.Png);
                }
            } else {
                work.Save(dstPath, ImageFormat.Png);
            }
            work.Dispose();
            return true;
        }
    }
}
'@
                if (-not ([System.Management.Automation.PSTypeName]'AlishaBgRemover').Type) {
                    Add-Type -TypeDefinition $cs -ReferencedAssemblies System.Drawing
                }
                $mi = ([AlishaBgRemover]).GetMethod("Process")
                $okBg = $mi.Invoke($null, @([string]$__srcImg, [string]$__outPng, [int]58))
                return @{ ok = [bool]$okBg; outPath = $__outPng; engine = "Basic" }
            } catch {
                return @{ ok = $false; error = $_.Exception.Message }
            }
        })
        $arBg = $psBg.BeginInvoke()
        $pollBg = New-Object System.Windows.Threading.DispatcherTimer
        $pollBg.Interval = [TimeSpan]::FromMilliseconds(150)
        $pollBg.Tag = @{
            ps = $psBg; rs = $rsBg; ar = $arBg; idx = $slotIdx
            cfg = $cfg; bc = $bc; desc = $hcDesc
            thumb = $thumbImgEl; lbl = $lblEl; status = $StatusText
        }
        $pollBg.Add_Tick({
            param($sender, $ev)
            $ctx = $sender.Tag
            if (-not $ctx.ar.IsCompleted) { return }
            $sender.Stop()
            $res = $null
            try { $res = $ctx.ps.EndInvoke($ctx.ar) } catch {}
            try { $ctx.ps.Dispose(); $ctx.rs.Close(); $ctx.rs.Dispose() } catch {}
            if ($null -ne $res -and [bool]$res.ok) {
                $nbArr = @($ctx.cfg["HologramNoBgPaths"])
                $nbArr[$ctx.idx] = [string]$res.outPath
                $ctx.cfg["HologramNoBgPaths"] = $nbArr
                $ctx.cfg["HologramRemoveBg"] = $true
                Apply-AlishaSettings
                Save-AlishaSettings
                try {
                    $bi = New-Object System.Windows.Media.Imaging.BitmapImage
                    $bi.BeginInit()
                    $bi.CacheOption = [System.Windows.Media.Imaging.BitmapCacheOption]::OnLoad
                    $bi.UriSource = New-Object System.Uri([string]$res.outPath)
                    $bi.EndInit()
                    $bi.Freeze()
                    $ctx.thumb.Source = $bi
                    $ctx.lbl.Text = "Photo $($ctx.idx + 1)"
                    $ctx.lbl.Foreground = $ctx.bc.ConvertFromString("#6EE7B7")
                } catch {}
                $ctx.desc.Foreground = $ctx.bc.ConvertFromString("#34D399")
                $ctx.desc.Text = "Photo $($ctx.idx + 1): Background removed (transparent PNG)!"
                if ($null -ne $ctx.status) { $ctx.status.Text = "  -  Photo $($ctx.idx + 1) BG removed!" }
            } else {
                $ctx.desc.Foreground = $ctx.bc.ConvertFromString("#F87171")
                $ctx.desc.Text = "Photo $($ctx.idx + 1) BG remove failed: " + $(if ($res) { $res.error } else { "Unknown error" })
            }
        })
        $pollBg.Start()
    }.GetNewClosure()

    # Compact horizontal strip: shows ONLY added photos (52x52) + sleek "+ Add" button (max 3)
    $thumbStrip = New-Object System.Windows.Controls.WrapPanel
    $thumbStrip.Margin = New-Object System.Windows.Thickness(0, 0, 0, 6)
    $null = $hcPanel.Children.Add($thumbStrip)

    $initSx = @(0.72, 0.72, 0.72)
    $initSy = @(0.12, 0.12, 0.12)
    if ($null -ne $cfg["HologramStickerX"]) {
        $rx = @($cfg["HologramStickerX"])
        for ($k = 0; $k -lt 3; $k++) { if ($k -lt $rx.Count) { $initSx[$k] = [double]$rx[$k] } }
    }
    if ($null -ne $cfg["HologramStickerY"]) {
        $ry = @($cfg["HologramStickerY"])
        for ($k = 0; $k -lt 3; $k++) { if ($k -lt $ry.Count) { $initSy[$k] = [double]$ry[$k] } }
    }
    $cfg["HologramStickerX"] = $initSx
    $cfg["HologramStickerY"] = $initSy

    $holoUiState = @{
        rebuild = $null
        selectedIdx = -1
        editorBox = $null
        editorLbl = $null
        editorPreview = $null
        dragEmoji = $null
        dragCanvas = $null
        dragXs = $initSx
        dragYs = $initSy
        isDragging = $false
        previewW = 132
        previewH = 132
        sizeCombo = $null
        stkBox = $null
    }
    $rebuildHoloStrip = {
        $thumbStrip.Children.Clear()
        $origArr = @($cfg["HologramImagePaths"])
        $nobgArr = @($cfg["HologramNoBgPaths"])
        $useNb = [bool]$cfg["HologramRemoveBg"]
        $usedCount = 0

        for ($sIdx = 0; $sIdx -lt 3; $sIdx++) {
            $op = if ($sIdx -lt $origArr.Count) { ([string]$origArr[$sIdx]).Trim() } else { "" }
            $np = if ($sIdx -lt $nobgArr.Count) { ([string]$nobgArr[$sIdx]).Trim() } else { "" }
            if ([string]::IsNullOrWhiteSpace($op)) { continue }
            $usedCount++
            $showP = if ($useNb -and (-not [string]::IsNullOrWhiteSpace($np)) -and (Test-Path -LiteralPath $np -PathType Leaf)) { $np } else { $op }

            $tile = New-Object System.Windows.Controls.Grid
            $tile.Width = 54; $tile.Height = 54
            $tile.Margin = New-Object System.Windows.Thickness(0, 0, 7, 4)

            $tileBd = New-Object System.Windows.Controls.Border
            $tileBd.CornerRadius = New-Object System.Windows.CornerRadius(9)
            $tileBd.Background = $bc.ConvertFromString("#0F172A")
            $isSelectedTile = ($holoUiState.selectedIdx -eq $sIdx)
            $tileBd.BorderBrush = $bc.ConvertFromString($(if ($isSelectedTile) { "#10B981" } else { "#38BDF8" }))
            $tileBd.BorderThickness = New-Object System.Windows.Thickness($(if ($isSelectedTile) { 2 } else { 1 }))
            $tileBd.Cursor = "Hand"
            $tileBd.ToolTip = "Tap to stamp a sticker/emoji onto Photo $($sIdx + 1)"
            $tileImg = New-Object System.Windows.Controls.Image
            $tileImg.Stretch = [System.Windows.Media.Stretch]::Uniform
            if (Test-Path -LiteralPath $showP -PathType Leaf) {
                try {
                    $bi = New-Object System.Windows.Media.Imaging.BitmapImage
                    $bi.BeginInit()
                    $bi.CacheOption = [System.Windows.Media.Imaging.BitmapCacheOption]::OnLoad
                    $bi.UriSource = New-Object System.Uri($showP)
                    $bi.EndInit()
                    $bi.Freeze()
                    $tileImg.Source = $bi
                } catch {}
            }
            $tileBd.Child = $tileImg
            $tileBd.Tag = @{ idx = $sIdx; path = $showP; ui = $holoUiState; bc = $bc }
            $tileBd.Add_MouseLeftButtonUp({
                param($sender, $ev)
                $ctx = $sender.Tag
                $ctx.ui.selectedIdx = [int]$ctx.idx
                if ($null -ne $ctx.ui.editorBox) {
                    $ctx.ui.editorBox.Visibility = "Visible"
                    $ctx.ui.editorLbl.Text = "Photo $($ctx.idx + 1): Drag emoji anywhere, then click Stamp!"
                    try {
                        if (Test-Path -LiteralPath $ctx.path -PathType Leaf) {
                            $pbi = New-Object System.Windows.Media.Imaging.BitmapImage
                            $pbi.BeginInit()
                            $pbi.CacheOption = [System.Windows.Media.Imaging.BitmapCacheOption]::OnLoad
                            $pbi.UriSource = New-Object System.Uri($ctx.path)
                            $pbi.EndInit()
                            $pbi.Freeze()
                            $ctx.ui.editorPreview.Source = $pbi
                        }
                    } catch {}
                    if ($null -ne $ctx.ui.dragEmoji -and $null -ne $ctx.ui.stkBox) {
                        $ctx.ui.dragEmoji.Text = ([string]$ctx.ui.stkBox.Text).Trim()
                        $si = [int]$ctx.idx
                        $sx = [double]$ctx.ui.dragXs[$si]
                        $sy = [double]$ctx.ui.dragYs[$si]
                        [System.Windows.Controls.Canvas]::SetLeft($ctx.ui.dragEmoji, $sx * [double]$ctx.ui.previewW)
                        [System.Windows.Controls.Canvas]::SetTop($ctx.ui.dragEmoji, $sy * [double]$ctx.ui.previewH)
                    }
                }
                if ($null -ne $ctx.ui.rebuild) { & $ctx.ui.rebuild }
            })
            $null = $tile.Children.Add($tileBd)

            $xBtn = New-Object System.Windows.Controls.Button
            $xBtn.Content = "x"
            $xBtn.ToolTip = "Remove photo"
            $xBtn.Width = 17; $xBtn.Height = 17
            $xBtn.FontSize = 9.5; $xBtn.FontWeight = "Bold"
            $xBtn.Padding = New-Object System.Windows.Thickness(0, -1, 0, 0)
            $xBtn.HorizontalAlignment = "Right"; $xBtn.VerticalAlignment = "Top"
            $xBtn.Margin = New-Object System.Windows.Thickness(0, -3, -3, 0)
            $xBtn.Background = $bc.ConvertFromString("#7F1D1D")
            $xBtn.Foreground = $bc.ConvertFromString("#FECACA")
            $xBtn.BorderBrush = $bc.ConvertFromString("#EF4444")
            $xBtn.BorderThickness = New-Object System.Windows.Thickness(1)
            $xBtn.Cursor = "Hand"
            $xBtn.Tag = @{
                idx = $sIdx; cfg = $cfg; bc = $bc; desc = $hcDesc
                ui = $holoUiState
            }
            $xBtn.Add_Click({
                param($sender, $ev)
                $ctx = $sender.Tag
                $slotNum = [int]$ctx.idx + 1
                # Safely delete ONLY generated custom PNGs for this slot (NEVER touches default Alisha poses!)
                foreach ($genFile in @("custom-hologram-nobg-$slotNum.png", "custom-hologram-stamped-$slotNum.png")) {
                    $gp = Join-Path "D:\html\floating-assistant" $genFile
                    if (Test-Path -LiteralPath $gp -PathType Leaf) {
                        try { Remove-Item -LiteralPath $gp -Force -ErrorAction SilentlyContinue } catch {}
                    }
                }
                if ($ctx.idx -eq 0 -and (Test-Path -LiteralPath "D:\html\floating-assistant\custom-hologram-nobg.png")) {
                    try { Remove-Item -LiteralPath "D:\html\floating-assistant\custom-hologram-nobg.png" -Force -ErrorAction SilentlyContinue } catch {}
                }
                $oA = @($ctx.cfg["HologramImagePaths"]); $oA[$ctx.idx] = ""; $ctx.cfg["HologramImagePaths"] = $oA
                $nA = @($ctx.cfg["HologramNoBgPaths"]); $nA[$ctx.idx] = ""; $ctx.cfg["HologramNoBgPaths"] = $nA
                if ($ctx.idx -eq 0) { $ctx.cfg["HologramImagePath"] = ""; $ctx.cfg["HologramNoBgPath"] = "" }
                if ($ctx.ui.selectedIdx -eq $ctx.idx) {
                    $ctx.ui.selectedIdx = -1
                    if ($null -ne $ctx.ui.editorBox) { $ctx.ui.editorBox.Visibility = "Collapsed" }
                }
                Apply-AlishaSettings; Save-AlishaSettings
                if ($null -ne $ctx.ui.rebuild) { & $ctx.ui.rebuild }
                $ctx.desc.Foreground = $ctx.bc.ConvertFromString("#94A3B8")
                $ctx.desc.Text = "Removed old custom photo (default Alisha kept safe)."
            })
            $null = $tile.Children.Add($xBtn)

            # Save refs for async BG remover updates
            $slotThumbImgs[$sIdx] = $tileImg
            $slotLabels[$sIdx] = $hcDesc
            $null = $thumbStrip.Children.Add($tile)
        }

        if ($usedCount -lt 3) {
            $addBtn = New-Object System.Windows.Controls.Button
            $addBtn.Content = "+ Add"
            $addBtn.Width = 54; $addBtn.Height = 54
            $addBtn.Margin = New-Object System.Windows.Thickness(0, 0, 7, 4)
            $addBtn.Background = $bc.ConvertFromString("#142636")
            $addBtn.Foreground = $bc.ConvertFromString("#7DD3FC")
            $addBtn.BorderBrush = $bc.ConvertFromString("#075985")
            $addBtn.BorderThickness = New-Object System.Windows.Thickness(1)
            $addBtn.FontSize = 10.5; $addBtn.FontWeight = "SemiBold"; $addBtn.Cursor = "Hand"
            $addBtn.ToolTip = "Add hologram photo ($usedCount/3 used)"
            $addBtn.Tag = @{
                cfg = $cfg; bc = $bc; desc = $hcDesc; chk = $hcRemoveBgChk
                ui = $holoUiState; runBg = $runSlotBgRemove
                thumbs = $slotThumbImgs; labels = $slotLabels; status = $StatusText
            }
            $addBtn.Add_Click({
                param($sender, $ev)
                $ctx = $sender.Tag
                $oA = @($ctx.cfg["HologramImagePaths"])
                $freeIdx = -1
                for ($fi = 0; $fi -lt 3; $fi++) {
                    if ([string]::IsNullOrWhiteSpace([string]$oA[$fi])) { $freeIdx = $fi; break }
                }
                if ($freeIdx -lt 0) { return }
                $ofd = New-Object Microsoft.Win32.OpenFileDialog
                $ofd.Title = "Add hologram photo"
                $ofd.Filter = "Images (*.png;*.jpg;*.jpeg;*.webp;*.bmp;*.gif)|*.png;*.jpg;*.jpeg;*.webp;*.bmp;*.gif|All files (*.*)|*.*"
                if ($ofd.ShowDialog() -eq $true) {
                    $picked = $ofd.FileName
                    $slotNum = $freeIdx + 1
                    # Safely replace & delete any old generated PNG in this slot (default Alisha poses untouched!)
                    foreach ($genFile in @("custom-hologram-nobg-$slotNum.png", "custom-hologram-stamped-$slotNum.png")) {
                        $gp = Join-Path "D:\html\floating-assistant" $genFile
                        if (Test-Path -LiteralPath $gp -PathType Leaf) {
                            try { Remove-Item -LiteralPath $gp -Force -ErrorAction SilentlyContinue } catch {}
                        }
                    }
                    $oA[$freeIdx] = $picked; $ctx.cfg["HologramImagePaths"] = $oA
                    $nA = @($ctx.cfg["HologramNoBgPaths"]); $nA[$freeIdx] = ""; $ctx.cfg["HologramNoBgPaths"] = $nA
                    if ([bool]$ctx.chk.IsChecked) {
                        $ctx.cfg["HologramRemoveBg"] = $true
                        Save-AlishaSettings
                        if ($null -ne $ctx.ui.rebuild) { & $ctx.ui.rebuild }
                        & $ctx.runBg $freeIdx $picked $ctx.thumbs[$freeIdx] $ctx.labels[$freeIdx]
                    } else {
                        Apply-AlishaSettings; Save-AlishaSettings
                        if ($null -ne $ctx.ui.rebuild) { & $ctx.ui.rebuild }
                        $ctx.desc.Foreground = $ctx.bc.ConvertFromString("#34D399")
                        $ctx.desc.Text = "Added: " + [System.IO.Path]::GetFileName($picked)
                        if ($null -ne $ctx.status) { $ctx.status.Text = "  -  Hologram photo added!" }
                    }
                }
            })
            $null = $thumbStrip.Children.Add($addBtn)
        }
    }.GetNewClosure()
    $holoUiState.rebuild = $rebuildHoloStrip
    & $rebuildHoloStrip

    # Controls row: Auto-remove BG checkbox + compact Reset button
    $hcCtrlRow = New-Object System.Windows.Controls.WrapPanel
    $hcCtrlRow.Margin = New-Object System.Windows.Thickness(0, 2, 0, 8)
    $hcRemoveBgChk.Margin = New-Object System.Windows.Thickness(0, 3, 12, 2)
    $null = $hcCtrlRow.Children.Add($hcRemoveBgChk)

    $hcRemoveBgChk.Add_Click({
        $wantNobg = [bool]$hcRemoveBgChk.IsChecked
        $cfg["HologramRemoveBg"] = $wantNobg
        if ($wantNobg) {
            $started = 0
            for ($k = 0; $k -lt 3; $k++) {
                $op = ([string]$cfg["HologramImagePaths"][$k]).Trim()
                $np = ([string]$cfg["HologramNoBgPaths"][$k]).Trim()
                if (-not [string]::IsNullOrWhiteSpace($op) -and (Test-Path -LiteralPath $op -PathType Leaf)) {
                    if ([string]::IsNullOrWhiteSpace($np) -or (-not (Test-Path -LiteralPath $np -PathType Leaf))) {
                        & $runSlotBgRemove $k $op $slotThumbImgs[$k] $slotLabels[$k]
                        $started++
                    }
                }
            }
            Apply-AlishaSettings; Save-AlishaSettings
            & $rebuildHoloStrip
            if ($started -eq 0) {
                $hcDesc.Foreground = $bc.ConvertFromString("#34D399")
                $hcDesc.Text = "Using transparent PNGs!"
            }
        } else {
            Apply-AlishaSettings; Save-AlishaSettings
            & $rebuildHoloStrip
            $hcDesc.Foreground = $bc.ConvertFromString("#94A3B8")
            $hcDesc.Text = "Keeping original photos."
        }
    }.GetNewClosure())

    $hcResetBtn = New-Object System.Windows.Controls.Button
    $hcResetBtn.Content = "Reset Default"
    $hcResetBtn.Background = $bc.ConvertFromString("#26262E")
    $hcResetBtn.Foreground = $bc.ConvertFromString("#E2E8F0")
    $hcResetBtn.BorderBrush = $bc.ConvertFromString("#3F3F4A")
    $hcResetBtn.BorderThickness = New-Object System.Windows.Thickness(1)
    $hcResetBtn.Padding = New-Object System.Windows.Thickness(9, 2, 9, 2)
    $hcResetBtn.FontSize = 10; $hcResetBtn.Cursor = "Hand"
    $hcResetBtn.Add_Click({
        # Safely delete ONLY generated custom PNGs (NEVER deletes default Alisha poses\ or assets!)
        Get-ChildItem -LiteralPath "D:\html\floating-assistant" -Filter "custom-hologram-*.png" -File -ErrorAction SilentlyContinue | ForEach-Object {
            try { Remove-Item -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue } catch {}
        }
        $cfg["HologramImagePath"]  = ""
        $cfg["HologramNoBgPath"]   = ""
        $cfg["HologramImagePaths"] = @("", "", "")
        $cfg["HologramNoBgPaths"]  = @("", "", "")
        $cfg["HologramRemoveBg"]   = $false
        $cfg["HologramSticker"]    = ""
        $hcRemoveBgChk.IsChecked = $false
        if ($null -ne $holoUiState.stkBox) { $holoUiState.stkBox.Text = "" }
        if ($null -ne $holoUiState.editorBox) { $holoUiState.editorBox.Visibility = "Collapsed" }
        $holoUiState.selectedIdx = -1
        Apply-AlishaSettings; Save-AlishaSettings
        & $rebuildHoloStrip
        $hcDesc.Foreground = $bc.ConvertFromString("#94A3B8")
        $hcDesc.Text = "Reset! Custom photos removed; default Alisha poses restored."
    }.GetNewClosure())
    $null = $hcCtrlRow.Children.Add($hcResetBtn)
    $null = $hcPanel.Children.Add($hcCtrlRow)

    # Compact Sticker / Emoji Badge Customizer (floating badge on hologram corner!)
    $stkTitle = New-Object System.Windows.Controls.TextBlock
    $stkTitle.Text = "Sticker / Emoji Badge (floating on hologram)"
    $stkTitle.Foreground = $bc.ConvertFromString("#94A3B8")
    $stkTitle.FontSize = 10; $stkTitle.FontWeight = "SemiBold"
    $stkTitle.Margin = New-Object System.Windows.Thickness(0, 2, 0, 4)
    $null = $hcPanel.Children.Add($stkTitle)

    $stkBox = New-Object System.Windows.Controls.TextBox
    $stkBox.Text = [string]$cfg["HologramSticker"]
    $stkBox.Width = 46; $stkBox.Height = 26
    $stkBox.FontSize = 12; $stkBox.TextAlignment = "Center"
    $stkBox.FontFamily = New-Object System.Windows.Media.FontFamily("Segoe UI Emoji")
    $stkBox.Background = $bc.ConvertFromString("#23232C")
    $stkBox.Foreground = $bc.ConvertFromString("#F8FAFC")
    $stkBox.BorderBrush = $bc.ConvertFromString("#3F3F4A")
    $stkBox.BorderThickness = New-Object System.Windows.Thickness(1)
    $stkBox.Margin = New-Object System.Windows.Thickness(2, 0, 4, 3)
    $stkBox.ToolTip = "Type or paste any custom emoji / short sticker"

    $stkRow = New-Object System.Windows.Controls.WrapPanel
    $stkRow.Margin = New-Object System.Windows.Thickness(0, 0, 0, 4)
    $stkCodes = @(0x2728, 0x2B50, 0x2764, 0x1F451, 0x1F525, 0x26A1, 0x1F3B5, 0x1F431, 0x1F680, 0x2615)
    foreach ($cp in $stkCodes) {
        $emo = [char]::ConvertFromUtf32($cp)
        $eb = New-Object System.Windows.Controls.Button
        $eb.Content = $emo
        $eb.Width = 28; $eb.Height = 26
        $eb.FontSize = 13
        $eb.FontFamily = New-Object System.Windows.Media.FontFamily("Segoe UI Emoji")
        $eb.Padding = New-Object System.Windows.Thickness(0)
        $eb.Margin = New-Object System.Windows.Thickness(0, 0, 4, 3)
        $eb.Background = $bc.ConvertFromString("#23232C")
        $eb.Foreground = $bc.ConvertFromString("#F8FAFC")
        $eb.BorderBrush = $bc.ConvertFromString("#3F3F4A")
        $eb.BorderThickness = New-Object System.Windows.Thickness(1)
        $eb.Cursor = "Hand"
        $capEmo = $emo
        $eb.Add_Click({
            $cfg["HologramSticker"] = $capEmo
            $stkBox.Text = $capEmo
            if ($null -ne $holoUiState.dragEmoji) { $holoUiState.dragEmoji.Text = $capEmo }
            Apply-AlishaSettings; Save-AlishaSettings
            $StatusText.Text = "  -  Sticker added: $capEmo"
        }.GetNewClosure())
        $null = $stkRow.Children.Add($eb)
    }

    $null = $stkRow.Children.Add($stkBox)

    $stkSetBtn = New-Object System.Windows.Controls.Button
    $stkSetBtn.Content = "Set"
    $stkSetBtn.Height = 26; $stkSetBtn.Padding = New-Object System.Windows.Thickness(8, 0, 8, 0)
    $stkSetBtn.Margin = New-Object System.Windows.Thickness(0, 0, 4, 3)
    $stkSetBtn.Background = $bc.ConvertFromString("#132A24")
    $stkSetBtn.Foreground = $bc.ConvertFromString("#6EE7B7")
    $stkSetBtn.BorderBrush = $bc.ConvertFromString("#065F46")
    $stkSetBtn.BorderThickness = New-Object System.Windows.Thickness(1)
    $stkSetBtn.FontSize = 10; $stkSetBtn.Cursor = "Hand"
    $stkSetBtn.Add_Click({
        $cfg["HologramSticker"] = $stkBox.Text.Trim()
        Apply-AlishaSettings; Save-AlishaSettings
    }.GetNewClosure())
    $null = $stkRow.Children.Add($stkSetBtn)

    $stkClrBtn = New-Object System.Windows.Controls.Button
    $stkClrBtn.Content = "None"
    $stkClrBtn.Height = 26; $stkClrBtn.Padding = New-Object System.Windows.Thickness(8, 0, 8, 0)
    $stkClrBtn.Margin = New-Object System.Windows.Thickness(0, 0, 0, 3)
    $stkClrBtn.Background = $bc.ConvertFromString("#26262E")
    $stkClrBtn.Foreground = $bc.ConvertFromString("#94A3B8")
    $stkClrBtn.BorderBrush = $bc.ConvertFromString("#3F3F4A")
    $stkClrBtn.BorderThickness = New-Object System.Windows.Thickness(1)
    $stkClrBtn.FontSize = 10; $stkClrBtn.Cursor = "Hand"
    $stkClrBtn.Add_Click({
        $cfg["HologramSticker"] = ""
        if ($null -ne $holoUiState.stkBox) { $holoUiState.stkBox.Text = "" }
        Apply-AlishaSettings; Save-AlishaSettings
    }.GetNewClosure())
    $null = $stkRow.Children.Add($stkClrBtn)
    $null = $hcPanel.Children.Add($stkRow)

    # --- Inline Tap-to-Edit Sticker Stamper (appears when you click any thumbnail above!) ---
    $editBox = New-Object System.Windows.Controls.Border
    $editBox.Visibility = "Collapsed"
    $editBox.Background = $bc.ConvertFromString("#23232C")
    $editBox.BorderBrush = $bc.ConvertFromString("#10B981")
    $editBox.BorderThickness = New-Object System.Windows.Thickness(1)
    $editBox.CornerRadius = New-Object System.Windows.CornerRadius(9)
    $editBox.Padding = New-Object System.Windows.Thickness(9, 8, 9, 8)
    $editBox.Margin = New-Object System.Windows.Thickness(0, 6, 0, 2)

    $edStack = New-Object System.Windows.Controls.StackPanel
    $edHdr = New-Object System.Windows.Controls.Grid
    $ehc1 = New-Object System.Windows.Controls.ColumnDefinition; $ehc1.Width = New-Object System.Windows.GridLength(1, [System.Windows.GridUnitType]::Star)
    $ehc2 = New-Object System.Windows.Controls.ColumnDefinition; $ehc2.Width = [System.Windows.GridLength]::Auto
    $null = $edHdr.ColumnDefinitions.Add($ehc1); $null = $edHdr.ColumnDefinitions.Add($ehc2)

    $edLbl = New-Object System.Windows.Controls.TextBlock
    $edLbl.Text = "Edit Photo: Stamp Sticker / Emoji"
    $edLbl.Foreground = $bc.ConvertFromString("#6EE7B7")
    $edLbl.FontSize = 10; $edLbl.FontWeight = "SemiBold"
    $edLbl.VerticalAlignment = "Center"
    [System.Windows.Controls.Grid]::SetColumn($edLbl, 0)
    $null = $edHdr.Children.Add($edLbl)

    $edCloseBtn = New-Object System.Windows.Controls.Button
    $edCloseBtn.Content = "x"
    $edCloseBtn.Width = 20; $edCloseBtn.Height = 20
    $edCloseBtn.Padding = New-Object System.Windows.Thickness(0, -1, 0, 0)
    $edCloseBtn.Background = $bc.ConvertFromString("#26262E")
    $edCloseBtn.Foreground = $bc.ConvertFromString("#94A3B8")
    $edCloseBtn.BorderThickness = New-Object System.Windows.Thickness(0)
    $edCloseBtn.Cursor = "Hand"
    [System.Windows.Controls.Grid]::SetColumn($edCloseBtn, 1)
    $null = $edHdr.Children.Add($edCloseBtn)
    $null = $edStack.Children.Add($edHdr)

    $edBody = New-Object System.Windows.Controls.Grid
    $edBody.Margin = New-Object System.Windows.Thickness(0, 6, 0, 0)
    $ebc1 = New-Object System.Windows.Controls.ColumnDefinition; $ebc1.Width = [System.Windows.GridLength]::Auto
    $ebc2 = New-Object System.Windows.Controls.ColumnDefinition; $ebc2.Width = New-Object System.Windows.GridLength(1, [System.Windows.GridUnitType]::Star)
    $null = $edBody.ColumnDefinitions.Add($ebc1); $null = $edBody.ColumnDefinitions.Add($ebc2)

    $edPrevBd = New-Object System.Windows.Controls.Border
    $edPrevBd.Width = 132; $edPrevBd.Height = 132
    $edPrevBd.Background = $bc.ConvertFromString("#0F172A")
    $edPrevBd.BorderBrush = $bc.ConvertFromString("#38BDF8")
    $edPrevBd.BorderThickness = New-Object System.Windows.Thickness(1)
    $edPrevBd.CornerRadius = New-Object System.Windows.CornerRadius(9)
    $edPrevBd.Margin = New-Object System.Windows.Thickness(0, 0, 10, 0)
    $edPrevBd.ClipToBounds = $true

    $edDragCanvas = New-Object System.Windows.Controls.Canvas
    $edDragCanvas.Width = 132; $edDragCanvas.Height = 132
    $edDragCanvas.Background = [System.Windows.Media.Brushes]::Transparent
    $edDragCanvas.Cursor = "SizeAll"

    $edPrevImg = New-Object System.Windows.Controls.Image
    $edPrevImg.Width = 132; $edPrevImg.Height = 132
    $edPrevImg.Stretch = [System.Windows.Media.Stretch]::Fill
    $null = $edDragCanvas.Children.Add($edPrevImg)

    $edDragEmoji = New-Object System.Windows.Controls.TextBlock
    $edDragEmoji.Text = [string]$cfg["HologramSticker"]
    $edDragEmoji.FontFamily = New-Object System.Windows.Media.FontFamily("Segoe UI Emoji")
    $edDragEmoji.FontSize = 26
    $initStkCol = if (-not [string]::IsNullOrWhiteSpace([string]$cfg["HologramStickerColor"])) { [string]$cfg["HologramStickerColor"] } else { "#FFFFFF" }
    try { $edDragEmoji.Foreground = $bc.ConvertFromString($initStkCol) } catch {}
    $edDragEmoji.Cursor = "SizeAll"
    [System.Windows.Controls.Canvas]::SetLeft($edDragEmoji, [double]($holoUiState.dragXs[0] * 132))
    [System.Windows.Controls.Canvas]::SetTop($edDragEmoji, [double]($holoUiState.dragYs[0] * 132))
    $null = $edDragCanvas.Children.Add($edDragEmoji)

    $edPrevBd.Child = $edDragCanvas
    [System.Windows.Controls.Grid]::SetColumn($edPrevBd, 0)
    $null = $edBody.Children.Add($edPrevBd)

    $edDragCanvas.Tag = @{ ui = $holoUiState; emojiEl = $edDragEmoji; canvas = $edDragCanvas; cfg = $cfg }
    $edDragCanvas.Add_MouseLeftButtonDown({
        param($sender, $ev)
        $ctx = $sender.Tag
        $si = [int]$ctx.ui.selectedIdx
        if ($si -lt 0 -or $si -gt 2) { return }
        $ctx.ui.isDragging = $true
        $null = $sender.CaptureMouse()
        $pt = $ev.GetPosition($sender)
        $fs = $ctx.emojiEl.FontSize
        $lx = [Math]::Max(0, [Math]::Min($ctx.ui.previewW - $fs, $pt.X - ($fs * 0.5)))
        $ly = [Math]::Max(0, [Math]::Min($ctx.ui.previewH - $fs, $pt.Y - ($fs * 0.5)))
        [System.Windows.Controls.Canvas]::SetLeft($ctx.emojiEl, $lx)
        [System.Windows.Controls.Canvas]::SetTop($ctx.emojiEl, $ly)
        $ctx.ui.dragXs[$si] = $lx / [double]$ctx.ui.previewW
        $ctx.ui.dragYs[$si] = $ly / [double]$ctx.ui.previewH
    })
    $edDragCanvas.Add_MouseMove({
        param($sender, $ev)
        $ctx = $sender.Tag
        if (-not [bool]$ctx.ui.isDragging) { return }
        $si = [int]$ctx.ui.selectedIdx
        if ($si -lt 0 -or $si -gt 2) { return }
        $pt = $ev.GetPosition($sender)
        $fs = $ctx.emojiEl.FontSize
        $lx = [Math]::Max(0, [Math]::Min($ctx.ui.previewW - $fs, $pt.X - ($fs * 0.5)))
        $ly = [Math]::Max(0, [Math]::Min($ctx.ui.previewH - $fs, $pt.Y - ($fs * 0.5)))
        [System.Windows.Controls.Canvas]::SetLeft($ctx.emojiEl, $lx)
        [System.Windows.Controls.Canvas]::SetTop($ctx.emojiEl, $ly)
        $ctx.ui.dragXs[$si] = $lx / [double]$ctx.ui.previewW
        $ctx.ui.dragYs[$si] = $ly / [double]$ctx.ui.previewH
    })
    $edDragCanvas.Add_MouseLeftButtonUp({
        param($sender, $ev)
        $ctx = $sender.Tag
        $ctx.ui.isDragging = $false
        $sender.ReleaseMouseCapture()
        $ctx.cfg["HologramStickerX"] = @($ctx.ui.dragXs)
        $ctx.cfg["HologramStickerY"] = @($ctx.ui.dragYs)
        Save-AlishaSettings
    })

    $edCtrl = New-Object System.Windows.Controls.StackPanel
    [System.Windows.Controls.Grid]::SetColumn($edCtrl, 1)

    $edOptsRow = New-Object System.Windows.Controls.WrapPanel
    $edOptsRow.Margin = New-Object System.Windows.Thickness(0, 0, 0, 6)

    $stampComboXaml = @'
<ControlTemplate xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml" TargetType="ComboBox">
  <Grid>
    <ToggleButton Focusable="False" ClickMode="Press" IsChecked="{Binding IsDropDownOpen, Mode=TwoWay, RelativeSource={RelativeSource TemplatedParent}}">
      <ToggleButton.Template>
        <ControlTemplate TargetType="ToggleButton">
          <Border Background="#1A1A21" BorderBrush="#3F3F4A" BorderThickness="1" CornerRadius="6" Padding="7,0,5,0">
            <Grid>
              <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
              <TextBlock Grid.Column="1" Text="v" Foreground="#94A3B8" FontSize="8.5" VerticalAlignment="Center" Margin="5,0,2,0"/>
            </Grid>
          </Border>
        </ControlTemplate>
      </ToggleButton.Template>
    </ToggleButton>
    <ContentPresenter IsHitTestVisible="False" Content="{TemplateBinding SelectionBoxItem}" ContentTemplate="{TemplateBinding SelectionBoxItemTemplate}" Margin="8,0,20,0" VerticalAlignment="Center" HorizontalAlignment="Left" TextElement.Foreground="#F1F5F9" TextElement.FontSize="10"/>
    <Popup Placement="Bottom" IsOpen="{TemplateBinding IsDropDownOpen}" AllowsTransparency="True" Focusable="False" PopupAnimation="Slide">
      <Border Background="#1E1E26" BorderBrush="#3F3F4A" BorderThickness="1" CornerRadius="7" Margin="0,2,0,0" Padding="2" MinWidth="{Binding ActualWidth, RelativeSource={RelativeSource TemplatedParent}}">
        <ScrollViewer MaxHeight="160" SnapsToDevicePixels="True"><ItemsPresenter KeyboardNavigation.DirectionalNavigation="Contained"/></ScrollViewer>
      </Border>
    </Popup>
  </Grid>
</ControlTemplate>
'@
    $stampComboTpl = [System.Windows.Markup.XamlReader]::Parse($stampComboXaml)

    $posCombo = New-Object System.Windows.Controls.ComboBox
    $posCombo.Width = 98; $posCombo.Height = 23; $posCombo.FontSize = 10
    $posCombo.Margin = New-Object System.Windows.Thickness(0, 0, 6, 0)
    $posCombo.Template = $stampComboTpl
    foreach ($pv in @("Top-Right", "Top-Left", "Top-Center", "Bottom-Right", "Bottom-Left")) { $null = $posCombo.Items.Add($pv) }
    $posCombo.SelectedIndex = 0
    $null = $edOptsRow.Children.Add($posCombo)

    $sizeCombo = New-Object System.Windows.Controls.ComboBox
    $sizeCombo.Width = 74; $sizeCombo.Height = 23; $sizeCombo.FontSize = 10
    $sizeCombo.Template = $stampComboTpl
    foreach ($sv in @("Small", "Medium", "Large")) { $null = $sizeCombo.Items.Add($sv) }
    $sizeCombo.SelectedIndex = 1
    $null = $edOptsRow.Children.Add($sizeCombo)
    $null = $edCtrl.Children.Add($edOptsRow)

    # Sticker / Emoji color swatches row
    $edColLbl = New-Object System.Windows.Controls.TextBlock
    $edColLbl.Text = "Sticker Color"
    $edColLbl.Foreground = $bc.ConvertFromString("#94A3B8")
    $edColLbl.FontSize = 9.5
    $edColLbl.Margin = New-Object System.Windows.Thickness(0, 0, 0, 3)
    $null = $edCtrl.Children.Add($edColLbl)

    $edColRow = New-Object System.Windows.Controls.WrapPanel
    $edColRow.Margin = New-Object System.Windows.Thickness(0, 0, 0, 6)
    $stkSwatches = @("#FFFFFF", "#38BDF8", "#FBBF24", "#FB7185", "#34D399", "#A78BFA", "#F97316", "#EF4444")
    foreach ($hex in $stkSwatches) {
        $sw = New-Object System.Windows.Controls.Button
        $sw.Width = 19; $sw.Height = 19
        $sw.Margin = New-Object System.Windows.Thickness(0, 0, 4, 2)
        $sw.Padding = New-Object System.Windows.Thickness(0)
        $sw.Background = $bc.ConvertFromString($hex)
        $sw.BorderBrush = $bc.ConvertFromString("#3F3F4A")
        $sw.BorderThickness = New-Object System.Windows.Thickness(1)
        $sw.Cursor = "Hand"
        $sw.ToolTip = $hex
        $sw.Tag = @{ hex = $hex; cfg = $cfg; bc = $bc; emojiEl = $edDragEmoji; desc = $hcDesc }
        $sw.Add_Click({
            param($sender, $ev)
            $ctx = $sender.Tag
            $ctx.cfg["HologramStickerColor"] = $ctx.hex
            try { $ctx.emojiEl.Foreground = $ctx.bc.ConvertFromString($ctx.hex) } catch {}
            Apply-AlishaSettings; Save-AlishaSettings
            $ctx.desc.Foreground = $ctx.bc.ConvertFromString("#7DD3FC")
            $ctx.desc.Text = "Sticker color set to $($ctx.hex)."
        })
        $null = $edColRow.Children.Add($sw)
    }
    $null = $edCtrl.Children.Add($edColRow)

    $stampBtn = New-Object System.Windows.Controls.Button
    $stampBtn.Content = "Stamp Selected Emoji onto Image"
    $stampBtn.HorizontalAlignment = "Left"
    $stampBtn.Background = $bc.ConvertFromString("#132A24")
    $stampBtn.Foreground = $bc.ConvertFromString("#6EE7B7")
    $stampBtn.BorderBrush = $bc.ConvertFromString("#065F46")
    $stampBtn.BorderThickness = New-Object System.Windows.Thickness(1)
    $stampBtn.Padding = New-Object System.Windows.Thickness(9, 3, 9, 3)
    $stampBtn.FontSize = 10; $stampBtn.FontWeight = "SemiBold"; $stampBtn.Cursor = "Hand"
    $null = $edCtrl.Children.Add($stampBtn)

    $null = $edBody.Children.Add($edCtrl)
    $null = $edStack.Children.Add($edBody)
    $editBox.Child = $edStack
    $null = $hcPanel.Children.Add($editBox)

    $holoUiState.editorBox = $editBox
    $holoUiState.editorLbl = $edLbl
    $holoUiState.editorPreview = $edPrevImg
    $holoUiState.dragEmoji = $edDragEmoji
    $holoUiState.dragCanvas = $edDragCanvas
    $holoUiState.sizeCombo = $sizeCombo
    $holoUiState.stkBox = $stkBox

    $posCombo.Tag = @{ ui = $holoUiState; emojiEl = $edDragEmoji; cfg = $cfg }
    $posCombo.Add_SelectionChanged({
        param($sender, $ev)
        $ctx = $sender.Tag
        $si = [int]$ctx.ui.selectedIdx
        if ($si -lt 0 -or $si -gt 2) { return }
        $pc = if ($sender.SelectedItem) { [string]$sender.SelectedItem } else { "Top-Right" }
        $fs = $ctx.emojiEl.FontSize
        switch ($pc) {
            "Top-Left"     { $lx = 6; $ly = 6 }
            "Top-Center"   { $lx = [Math]::Max(0, (132 - $fs) / 2); $ly = 6 }
            "Bottom-Right" { $lx = [Math]::Max(0, 132 - $fs - 6); $ly = [Math]::Max(0, 132 - $fs - 6) }
            "Bottom-Left"  { $lx = 6; $ly = [Math]::Max(0, 132 - $fs - 6) }
            default        { $lx = [Math]::Max(0, 132 - $fs - 6); $ly = 6 }
        }
        [System.Windows.Controls.Canvas]::SetLeft($ctx.emojiEl, $lx)
        [System.Windows.Controls.Canvas]::SetTop($ctx.emojiEl, $ly)
        $ctx.ui.dragXs[$si] = $lx / 132.0
        $ctx.ui.dragYs[$si] = $ly / 132.0
        $ctx.cfg["HologramStickerX"] = @($ctx.ui.dragXs)
        $ctx.cfg["HologramStickerY"] = @($ctx.ui.dragYs)
        Save-AlishaSettings
    })

    $sizeCombo.Tag = @{ ui = $holoUiState; emojiEl = $edDragEmoji }
    $sizeCombo.Add_SelectionChanged({
        param($sender, $ev)
        $ctx = $sender.Tag
        $sc = if ($sender.SelectedItem) { [string]$sender.SelectedItem } else { "Medium" }
        $ctx.emojiEl.FontSize = switch ($sc) {
            "Small" { 18 }
            "Large" { 38 }
            default { 26 }
        }
    })

    $stkBox.Tag = @{ ui = $holoUiState; emojiEl = $edDragEmoji }
    $stkBox.Add_TextChanged({
        param($sender, $ev)
        $ctx = $sender.Tag
        $ctx.emojiEl.Text = ([string]$sender.Text).Trim()
    })

    $edCloseBtn.Tag = @{ ui = $holoUiState }
    $edCloseBtn.Add_Click({
        param($sender, $ev)
        $ctx = $sender.Tag
        $ctx.ui.selectedIdx = -1
        $ctx.ui.editorBox.Visibility = "Collapsed"
        if ($null -ne $ctx.ui.rebuild) { & $ctx.ui.rebuild }
    })

    $stampBtn.Tag = @{
        cfg = $cfg; bc = $bc; ui = $holoUiState; desc = $hcDesc
        stkBox = $stkBox; posCombo = $posCombo; sizeCombo = $sizeCombo
        preview = $edPrevImg; status = $StatusText
    }
    $stampBtn.Add_Click({
        param($sender, $ev)
        $ctx = $sender.Tag
        $idx = [int]$ctx.ui.selectedIdx
        if ($idx -lt 0 -or $idx -gt 2) { return }
        $emoji = ([string]$ctx.stkBox.Text).Trim()
        if ([string]::IsNullOrWhiteSpace($emoji)) {
            $ctx.desc.Foreground = $ctx.bc.ConvertFromString("#FBBF24")
            $ctx.desc.Text = "Pick or type an emoji/sticker above first!"
            return
        }
        $oArr = @($ctx.cfg["HologramImagePaths"])
        $nArr = @($ctx.cfg["HologramNoBgPaths"])
        $useNb = [bool]$ctx.cfg["HologramRemoveBg"]
        $srcPath = if ($useNb -and (-not [string]::IsNullOrWhiteSpace([string]$nArr[$idx])) -and (Test-Path -LiteralPath ([string]$nArr[$idx]) -PathType Leaf)) {
            [string]$nArr[$idx]
        } else {
            [string]$oArr[$idx]
        }
        if ([string]::IsNullOrWhiteSpace($srcPath) -or (-not (Test-Path -LiteralPath $srcPath -PathType Leaf))) { return }

        try {
            $bi = New-Object System.Windows.Media.Imaging.BitmapImage
            $bi.BeginInit()
            $bi.CacheOption = [System.Windows.Media.Imaging.BitmapCacheOption]::OnLoad
            $bi.UriSource = New-Object System.Uri($srcPath)
            $bi.EndInit()
            $bi.Freeze()

            $w = [int]$bi.PixelWidth
            $h = [int]$bi.PixelHeight
            $posChoice = if ($ctx.posCombo.SelectedItem) { [string]$ctx.posCombo.SelectedItem } else { "Top-Right" }
            $szChoice  = if ($ctx.sizeCombo.SelectedItem) { [string]$ctx.sizeCombo.SelectedItem } else { "Medium" }
            $minDim = [Math]::Min($w, $h)
            $fontPx = switch ($szChoice) {
                "Small" { [Math]::Max(20, [int]($minDim * 0.14)) }
                "Large" { [Math]::Max(34, [int]($minDim * 0.30)) }
                default { [Math]::Max(26, [int]($minDim * 0.21)) }
            }

            $canvas = New-Object System.Windows.Controls.Canvas
            $canvas.Width = $w; $canvas.Height = $h
            $bgImg = New-Object System.Windows.Controls.Image
            $bgImg.Source = $bi; $bgImg.Width = $w; $bgImg.Height = $h; $bgImg.Stretch = [System.Windows.Media.Stretch]::Fill
            $null = $canvas.Children.Add($bgImg)

            $tb = New-Object System.Windows.Controls.TextBlock
            $tb.Text = $emoji
            $tb.FontFamily = New-Object System.Windows.Media.FontFamily("Segoe UI Emoji")
            $tb.FontSize = $fontPx
            $stampCol = if (-not [string]::IsNullOrWhiteSpace([string]$ctx.cfg["HologramStickerColor"])) { [string]$ctx.cfg["HologramStickerColor"] } else { "#FFFFFF" }
            try { $tb.Foreground = $ctx.bc.ConvertFromString($stampCol) } catch {}
            $pxX = [Math]::Max(0, [Math]::Min($w - $fontPx, [int]([double]$ctx.ui.dragXs[$idx] * $w)))
            $pxY = [Math]::Max(0, [Math]::Min($h - $fontPx, [int]([double]$ctx.ui.dragYs[$idx] * $h)))
            [System.Windows.Controls.Canvas]::SetLeft($tb, $pxX)
            [System.Windows.Controls.Canvas]::SetTop($tb, $pxY)
            $null = $canvas.Children.Add($tb)

            $sz = New-Object System.Windows.Size($w, $h)
            $canvas.Measure($sz)
            $canvas.Arrange((New-Object System.Windows.Rect(0, 0, $w, $h)))
            $canvas.UpdateLayout()

            $rtb = New-Object System.Windows.Media.Imaging.RenderTargetBitmap($w, $h, 96, 96, [System.Windows.Media.PixelFormats]::Pbgra32)
            $rtb.Render($canvas)

            $enc = New-Object System.Windows.Media.Imaging.PngBitmapEncoder
            $enc.Frames.Add([System.Windows.Media.Imaging.BitmapFrame]::Create($rtb))
            $outStamp = "D:\html\floating-assistant\custom-hologram-stamped-$($idx + 1).png"
            $fs = [System.IO.File]::Open($outStamp, [System.IO.FileMode]::Create)
            $enc.Save($fs)
            $fs.Close()

            $nArr[$idx] = $outStamp
            $ctx.cfg["HologramNoBgPaths"] = $nArr
            $ctx.cfg["HologramRemoveBg"] = $true
            # Clear the floating top-right badge so ONLY the exact stamped position shows on the hologram!
            $ctx.cfg["HologramSticker"] = ""
            Apply-AlishaSettings; Save-AlishaSettings

            $pbi = New-Object System.Windows.Media.Imaging.BitmapImage
            $pbi.BeginInit()
            $pbi.CacheOption = [System.Windows.Media.Imaging.BitmapCacheOption]::OnLoad
            $pbi.UriSource = New-Object System.Uri($outStamp)
            $pbi.EndInit()
            $pbi.Freeze()
            $ctx.preview.Source = $pbi
            if ($null -ne $ctx.ui.rebuild) { & $ctx.ui.rebuild }

            $ctx.desc.Foreground = $ctx.bc.ConvertFromString("#34D399")
            $ctx.desc.Text = "Stamped $emoji onto Photo $($idx + 1) ($posChoice, $szChoice)!"
            if ($null -ne $ctx.status) { $ctx.status.Text = "  -  Sticker stamped onto Photo $($idx + 1)!" }
        } catch {
            $ctx.desc.Foreground = $ctx.bc.ConvertFromString("#F87171")
            $ctx.desc.Text = "Stamp error: " + $_.Exception.Message
        }
    })

    $holoCard.Child = $hcPanel
    $null = $SettingsStack.Children.Add($holoCard)

    $card = New-Object System.Windows.Controls.Border
    $card.CornerRadius = New-Object System.Windows.CornerRadius(12)
    $card.Padding = New-Object System.Windows.Thickness(12)
    $card.Margin = New-Object System.Windows.Thickness(0, 0, 0, 10)
    $card.Background = $bc.ConvertFromString("#1E1E24")
    $card.BorderBrush = $bc.ConvertFromString([string]$cfg["BorderColor"])
    $card.BorderThickness = New-Object System.Windows.Thickness(1)
    $card.HorizontalAlignment = "Stretch"

    $panel = New-Object System.Windows.Controls.StackPanel

    $title = New-Object System.Windows.Controls.TextBlock
    $title.Text = "Appearance & Form Settings"
    $title.Foreground = $bc.ConvertFromString("#F4F4F5")
    $title.FontSize = 13
    $title.FontWeight = "SemiBold"
    $title.Margin = New-Object System.Windows.Thickness(0, 0, 0, 8)
    $null = $panel.Children.Add($title)

    # 1. Theme Presets
    $tLbl = New-Object System.Windows.Controls.TextBlock
    $tLbl.Text = "Theme Presets"
    $tLbl.Foreground = $bc.ConvertFromString("#A1A1AA")
    $tLbl.FontSize = 10.5
    $tLbl.Margin = New-Object System.Windows.Thickness(0, 0, 0, 4)
    $null = $panel.Children.Add($tLbl)

    $presetWrap = New-Object System.Windows.Controls.WrapPanel
    $presetWrap.Margin = New-Object System.Windows.Thickness(0, 0, 0, 8)
    $presets = @(
        @{ name="Obsidian"; bg="#18181B"; hdr="#27272A"; inp="#202024"; brd="#3F3F46"; bub="#3B82F6" },
        @{ name="Midnight"; bg="#0F172A"; hdr="#1E293B"; inp="#172033"; brd="#38BDF8"; bub="#38BDF8" },
        @{ name="Emerald";  bg="#0C1F1A"; hdr="#123129"; inp="#0F2922"; brd="#10B981"; bub="#10B981" },
        @{ name="Purple";   bg="#1A1429"; hdr="#2A1F42"; inp="#211834"; brd="#8B5CF6"; bub="#A78BFA" },
        @{ name="Rose";     bg="#23141B"; hdr="#351C28"; inp="#2B1720"; brd="#F43F5E"; bub="#FB7185" },
        @{ name="Gold";     bg="#1F1A12"; hdr="#2E2618"; inp="#262015"; brd="#F59E0B"; bub="#FBBF24" }
    )
    $hexBox = New-Object System.Windows.Controls.TextBox
    foreach ($pr in $presets) {
        $pBtn = New-Object System.Windows.Controls.Button
        $pBtn.Content = $pr.name
        $pBtn.Background = $bc.ConvertFromString($pr.hdr)
        $pBtn.Foreground = $bc.ConvertFromString("#F4F4F5")
        $pBtn.BorderBrush = $bc.ConvertFromString($pr.brd)
        $pBtn.BorderThickness = New-Object System.Windows.Thickness(1)
        $pBtn.Padding = New-Object System.Windows.Thickness(8, 3, 8, 3)
        $pBtn.Margin = New-Object System.Windows.Thickness(0, 0, 5, 4)
        $pBtn.FontSize = 10.5
        $pBtn.Cursor = "Hand"
        $pCopy = $pr
        $pBtn.Add_Click({
            $cfg["BgColor"] = $pCopy.bg
            $cfg["HeaderColor"] = $pCopy.hdr
            $cfg["InputBarColor"] = $pCopy.inp
            $cfg["BorderColor"] = $pCopy.brd
            $cfg["BubbleColor"] = $pCopy.bub
            $hexBox.Text = $pCopy.brd
            $card.BorderBrush = $bc.ConvertFromString($pCopy.brd)
            Apply-AlishaSettings
            Save-AlishaSettings
        }.GetNewClosure())
        $null = $presetWrap.Children.Add($pBtn)
    }
    $null = $panel.Children.Add($presetWrap)

    # 2. Border Color Swatches + Custom Hex Input
    $cLbl = New-Object System.Windows.Controls.TextBlock
    $cLbl.Text = "Border Color (Swatches or Hex #RRGGBB)"
    $cLbl.Foreground = $bc.ConvertFromString("#A1A1AA")
    $cLbl.FontSize = 10.5
    $cLbl.Margin = New-Object System.Windows.Thickness(0, 0, 0, 4)
    $null = $panel.Children.Add($cLbl)

    $swatchRow = New-Object System.Windows.Controls.WrapPanel
    $swatchRow.Margin = New-Object System.Windows.Thickness(0, 0, 0, 6)
    foreach ($hex in @("#38BDF8","#3B82F6","#8B5CF6","#EC4899","#F43F5E","#10B981","#F59E0B","#E4E4E7","#3F3F46")) {
        $sw = New-Object System.Windows.Controls.Button
        $sw.Width = 22; $sw.Height = 22
        $sw.Background = $bc.ConvertFromString($hex)
        $sw.BorderBrush = $bc.ConvertFromString("#18181B")
        $sw.BorderThickness = New-Object System.Windows.Thickness(1.5)
        $sw.Margin = New-Object System.Windows.Thickness(0, 0, 5, 4)
        $sw.ToolTip = $hex
        $sw.Cursor = "Hand"
        $hVal = $hex
        $sw.Add_Click({
            $cfg["BorderColor"] = $hVal
            $cfg["BubbleColor"] = $hVal
            $hexBox.Text = $hVal
            $card.BorderBrush = $bc.ConvertFromString($hVal)
            Apply-AlishaSettings
            Save-AlishaSettings
        }.GetNewClosure())
        $null = $swatchRow.Children.Add($sw)
    }
    $null = $panel.Children.Add($swatchRow)

    $hexRow = New-Object System.Windows.Controls.StackPanel
    $hexRow.Orientation = "Horizontal"
    $hexRow.Margin = New-Object System.Windows.Thickness(0, 0, 0, 8)
    $hexBox.Text = [string]$script:AppSettings.BorderColor
    $hexBox.Width = 100
    $hexBox.Background = $bc.ConvertFromString("#0F172A")
    $hexBox.Foreground = $bc.ConvertFromString("#F8FAFC")
    $hexBox.BorderBrush = $bc.ConvertFromString("#3F3F46")
    $hexBox.BorderThickness = New-Object System.Windows.Thickness(1)
    $hexBox.Padding = New-Object System.Windows.Thickness(6, 3, 6, 3)
    $hexBox.FontSize = 11
    $null = $hexRow.Children.Add($hexBox)

    $applyHexBtn = New-Object System.Windows.Controls.Button
    $applyHexBtn.Content = "Apply Color"
    $applyHexBtn.Background = $bc.ConvertFromString("#2563EB")
    $applyHexBtn.Foreground = [System.Windows.Media.Brushes]::White
    $applyHexBtn.BorderThickness = New-Object System.Windows.Thickness(0)
    $applyHexBtn.Padding = New-Object System.Windows.Thickness(8, 4, 8, 4)
    $applyHexBtn.Margin = New-Object System.Windows.Thickness(6, 0, 0, 0)
    $applyHexBtn.FontSize = 10.5
    $applyHexBtn.Cursor = "Hand"
    $applyHexBtn.Add_Click({
        $hv = $hexBox.Text.Trim()
        if ($hv -notmatch '^#[0-9A-Fa-f]{6}$') {
            $StatusText.Text = "  -  Use hex format like #38BDF8"
            return
        }
        $cfg["BorderColor"] = $hv
        $cfg["BubbleColor"] = $hv
        $card.BorderBrush = $bc.ConvertFromString($hv)
        Apply-AlishaSettings
        Save-AlishaSettings
        $StatusText.Text = "  -  Border color updated!"
    }.GetNewClosure())
    $null = $hexRow.Children.Add($applyHexBtn)
    $null = $panel.Children.Add($hexRow)

    # 3. Sliders (Border Thickness, Corner Radius, Opacity, Font Size)
    $btLbl = New-Object System.Windows.Controls.TextBlock
    $btLbl.Text = ("Border Thickness: " + [Math]::Round([double]$script:AppSettings.BorderThickness, 1) + " px")
    $btLbl.Foreground = $bc.ConvertFromString("#CBD5E1"); $btLbl.FontSize = 10.5
    $null = $panel.Children.Add($btLbl)
    $btSlider = New-Object System.Windows.Controls.Slider
    $btSlider.Minimum = 0; $btSlider.Maximum = 4; $btSlider.Value = [double]$script:AppSettings.BorderThickness
    $btSlider.TickFrequency = 0.5; $btSlider.IsSnapToTickEnabled = $true
    $btSlider.Margin = New-Object System.Windows.Thickness(0, 2, 0, 6)
    $btSlider.Add_ValueChanged({
        $cfg["BorderThickness"] = [double]$btSlider.Value
        $btLbl.Text = ("Border Thickness: " + [Math]::Round($btSlider.Value, 1) + " px")
        Apply-AlishaSettings; Save-AlishaSettings
    }.GetNewClosure())
    $null = $panel.Children.Add($btSlider)

    $crLbl = New-Object System.Windows.Controls.TextBlock
    $crLbl.Text = ("Corner Radius: " + [int]$script:AppSettings.CornerRadius + " px")
    $crLbl.Foreground = $bc.ConvertFromString("#CBD5E1"); $crLbl.FontSize = 10.5
    $null = $panel.Children.Add($crLbl)
    $crSlider = New-Object System.Windows.Controls.Slider
    $crSlider.Minimum = 6; $crSlider.Maximum = 24; $crSlider.Value = [int]$script:AppSettings.CornerRadius
    $crSlider.TickFrequency = 1; $crSlider.IsSnapToTickEnabled = $true
    $crSlider.Margin = New-Object System.Windows.Thickness(0, 2, 0, 6)
    $crSlider.Add_ValueChanged({
        $cfg["CornerRadius"] = [int]$crSlider.Value
        $crLbl.Text = ("Corner Radius: " + [int]$crSlider.Value + " px")
        Apply-AlishaSettings; Save-AlishaSettings
    }.GetNewClosure())
    $null = $panel.Children.Add($crSlider)

    $opLbl = New-Object System.Windows.Controls.TextBlock
    $opLbl.Text = ("Panel Opacity: " + [int]([double]$script:AppSettings.Opacity * 100) + "%")
    $opLbl.Foreground = $bc.ConvertFromString("#CBD5E1"); $opLbl.FontSize = 10.5
    $null = $panel.Children.Add($opLbl)
    $opSlider = New-Object System.Windows.Controls.Slider
    $opSlider.Minimum = 0.70; $opSlider.Maximum = 1.00; $opSlider.Value = [double]$script:AppSettings.Opacity
    $opSlider.TickFrequency = 0.05; $opSlider.IsSnapToTickEnabled = $true
    $opSlider.Margin = New-Object System.Windows.Thickness(0, 2, 0, 6)
    $opSlider.Add_ValueChanged({
        $cfg["Opacity"] = [Math]::Round([double]$opSlider.Value, 2)
        $opLbl.Text = ("Panel Opacity: " + [int]($opSlider.Value * 100) + "%")
        Apply-AlishaSettings; Save-AlishaSettings
    }.GetNewClosure())
    $null = $panel.Children.Add($opSlider)

    $fsLbl = New-Object System.Windows.Controls.TextBlock
    $fsLbl.Text = ("Input Font Size: " + [Math]::Round([double]$script:AppSettings.FontSize, 1) + " px")
    $fsLbl.Foreground = $bc.ConvertFromString("#CBD5E1"); $fsLbl.FontSize = 10.5
    $null = $panel.Children.Add($fsLbl)
    $fsSlider = New-Object System.Windows.Controls.Slider
    $fsSlider.Minimum = 11; $fsSlider.Maximum = 16; $fsSlider.Value = [double]$script:AppSettings.FontSize
    $fsSlider.TickFrequency = 0.5; $fsSlider.IsSnapToTickEnabled = $true
    $fsSlider.Margin = New-Object System.Windows.Thickness(0, 2, 0, 8)
    $fsSlider.Add_ValueChanged({
        $cfg["FontSize"] = [double]$fsSlider.Value
        $fsLbl.Text = ("Input Font Size: " + [Math]::Round($fsSlider.Value, 1) + " px")
        Apply-AlishaSettings; Save-AlishaSettings
    }.GetNewClosure())
    $null = $panel.Children.Add($fsSlider)

    # 4. Toggles
    $togRow = New-Object System.Windows.Controls.StackPanel
    $togRow.Orientation = "Horizontal"
    $togRow.Margin = New-Object System.Windows.Thickness(0, 0, 0, 8)

    $topChk = New-Object System.Windows.Controls.CheckBox
    $topChk.Content = "Always On Top"
    $topChk.Foreground = $bc.ConvertFromString("#E4E4E7")
    $topChk.IsChecked = [bool]$script:AppSettings.Topmost
    $topChk.Margin = New-Object System.Windows.Thickness(0, 0, 14, 0)
    $topChk.Add_Click({
        $cfg["Topmost"] = [bool]$topChk.IsChecked
        Apply-AlishaSettings; Save-AlishaSettings
    }.GetNewClosure())
    $null = $togRow.Children.Add($topChk)

    $holoChk = New-Object System.Windows.Controls.CheckBox
    $holoChk.Content = "Show Hologram"
    $holoChk.Foreground = $bc.ConvertFromString("#E4E4E7")
    $holoChk.IsChecked = [bool]$cfg["ShowHologram"]
    $holoChk.Add_Click({
        $cfg["ShowHologram"] = [bool]$holoChk.IsChecked
        Apply-AlishaSettings; Save-AlishaSettings
    }.GetNewClosure())
    $null = $togRow.Children.Add($holoChk)
    $null = $panel.Children.Add($togRow)

    # 5. Reset Button
    $resetBtn = New-Object System.Windows.Controls.Button
    $resetBtn.Content = "Reset Default Style"
    $resetBtn.HorizontalAlignment = "Left"
    $resetBtn.Background = $bc.ConvertFromString("#334155")
    $resetBtn.Foreground = [System.Windows.Media.Brushes]::White
    $resetBtn.BorderThickness = New-Object System.Windows.Thickness(0)
    $resetBtn.Padding = New-Object System.Windows.Thickness(9, 4, 9, 4)
    $resetBtn.FontSize = 10.5
    $resetBtn.Cursor = "Hand"
    $resetBtn.Add_Click({
        foreach ($k in $defCfg.Keys) { $cfg[$k] = $defCfg[$k] }
        $hexBox.Text = [string]$cfg["BorderColor"]
        $btSlider.Value = [double]$cfg["BorderThickness"]
        $crSlider.Value = [int]$cfg["CornerRadius"]
        $opSlider.Value = [double]$cfg["Opacity"]
        $fsSlider.Value = [double]$cfg["FontSize"]
        $topChk.IsChecked = [bool]$cfg["Topmost"]
        $holoChk.IsChecked = [bool]$cfg["ShowHologram"]
        $card.BorderBrush = $bc.ConvertFromString([string]$cfg["BorderColor"])
        Apply-AlishaSettings; Save-AlishaSettings
        $StatusText.Text = "  -  Reset to default!"
    }.GetNewClosure())
    $null = $panel.Children.Add($resetBtn)

    $card.Child = $panel
    $null = $SettingsStack.Children.Add($card)

    # --- 6. AI Model & Provider Card (Local Ollama vs Cloud API Key) ---
    $aiCard = New-Object System.Windows.Controls.Border
    $aiCard.Background = $bc.ConvertFromString("#1A1A21")
    $aiCard.BorderBrush = $bc.ConvertFromString("#2E2E3A")
    $aiCard.BorderThickness = New-Object System.Windows.Thickness(1)
    $aiCard.CornerRadius = New-Object System.Windows.CornerRadius(10)
    $aiCard.Padding = New-Object System.Windows.Thickness(12, 10, 12, 12)
    $aiCard.Margin = New-Object System.Windows.Thickness(0, 10, 0, 4)

    $aiPanel = New-Object System.Windows.Controls.StackPanel
    $aiTitle = New-Object System.Windows.Controls.TextBlock
    $aiTitle.Text = "AI Model & Provider (Local / API Key)"
    $aiTitle.Foreground = $bc.ConvertFromString("#F8FAFC")
    $aiTitle.FontSize = 12.5
    $aiTitle.FontWeight = "SemiBold"
    $aiTitle.Margin = New-Object System.Windows.Thickness(0, 0, 0, 6)
    $null = $aiPanel.Children.Add($aiTitle)

    $aiModeRow = New-Object System.Windows.Controls.StackPanel
    $aiModeRow.Orientation = "Horizontal"
    $aiModeRow.Margin = New-Object System.Windows.Thickness(0, 0, 0, 8)

    $btnLocal = New-Object System.Windows.Controls.Button
    $btnLocal.Content = "Local (Ollama)"
    $btnLocal.Padding = New-Object System.Windows.Thickness(10, 4, 10, 4)
    $btnLocal.Margin = New-Object System.Windows.Thickness(0, 0, 6, 0)
    $btnLocal.FontSize = 10.5
    $btnLocal.FontWeight = "SemiBold"
    $btnLocal.BorderThickness = New-Object System.Windows.Thickness(1)
    $btnLocal.Cursor = "Hand"

    $btnApi = New-Object System.Windows.Controls.Button
    $btnApi.Content = "Cloud API Key"
    $btnApi.Padding = New-Object System.Windows.Thickness(10, 4, 10, 4)
    $btnApi.FontSize = 10.5
    $btnApi.FontWeight = "SemiBold"
    $btnApi.BorderThickness = New-Object System.Windows.Thickness(1)
    $btnApi.Cursor = "Hand"

    $null = $aiModeRow.Children.Add($btnLocal)
    $null = $aiModeRow.Children.Add($btnApi)
    $null = $aiPanel.Children.Add($aiModeRow)

    # Shared dark ComboBox template for Local Model picker
    $aiComboXaml = @'
<ControlTemplate xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml" TargetType="ComboBox">
  <Grid>
    <ToggleButton Focusable="False" ClickMode="Press" IsChecked="{Binding IsDropDownOpen, Mode=TwoWay, RelativeSource={RelativeSource TemplatedParent}}">
      <ToggleButton.Template>
        <ControlTemplate TargetType="ToggleButton">
          <Border Background="#23232C" BorderBrush="#3F3F4A" BorderThickness="1" CornerRadius="6" Padding="8,0,6,0">
            <Grid>
              <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
              <TextBlock Grid.Column="1" Text="v" Foreground="#94A3B8" FontSize="9" VerticalAlignment="Center" Margin="6,0,2,0"/>
            </Grid>
          </Border>
        </ControlTemplate>
      </ToggleButton.Template>
    </ToggleButton>
    <ContentPresenter IsHitTestVisible="False" Content="{TemplateBinding SelectionBoxItem}" ContentTemplate="{TemplateBinding SelectionBoxItemTemplate}" Margin="9,0,22,0" VerticalAlignment="Center" HorizontalAlignment="Left" TextElement.Foreground="#F1F5F9" TextElement.FontSize="10.5"/>
    <Popup Placement="Bottom" IsOpen="{TemplateBinding IsDropDownOpen}" AllowsTransparency="True" Focusable="False" PopupAnimation="Slide">
      <Border Background="#1E1E26" BorderBrush="#3F3F4A" BorderThickness="1" CornerRadius="7" Margin="0,2,0,0" Padding="2" MinWidth="{Binding ActualWidth, RelativeSource={RelativeSource TemplatedParent}}">
        <ScrollViewer MaxHeight="180" SnapsToDevicePixels="True"><ItemsPresenter KeyboardNavigation.DirectionalNavigation="Contained"/></ScrollViewer>
      </Border>
    </Popup>
  </Grid>
</ControlTemplate>
'@
    $aiComboTpl = [System.Windows.Markup.XamlReader]::Parse($aiComboXaml)

    # Local Ollama section: Auto-detects all installed models (1, 2, 3, ...) in a dark dropdown
    $localBox = New-Object System.Windows.Controls.StackPanel
    $lblLocalMod = New-Object System.Windows.Controls.TextBlock
    $lblLocalMod.Text = "Select Installed Local Model (Ollama)"
    $lblLocalMod.Foreground = $bc.ConvertFromString("#94A3B8")
    $lblLocalMod.FontSize = 10
    $null = $localBox.Children.Add($lblLocalMod)

    $localPickRow = New-Object System.Windows.Controls.Grid
    $localPickRow.Margin = New-Object System.Windows.Thickness(0, 3, 0, 8)
    $lc1 = New-Object System.Windows.Controls.ColumnDefinition; $lc1.Width = New-Object System.Windows.GridLength(1, [System.Windows.GridUnitType]::Star)
    $lc2 = New-Object System.Windows.Controls.ColumnDefinition; $lc2.Width = [System.Windows.GridLength]::Auto
    $null = $localPickRow.ColumnDefinitions.Add($lc1); $null = $localPickRow.ColumnDefinitions.Add($lc2)

    $localModelCombo = New-Object System.Windows.Controls.ComboBox
    $localModelCombo.Height = 26; $localModelCombo.FontSize = 11
    $localModelCombo.Template = $aiComboTpl
    [System.Windows.Controls.Grid]::SetColumn($localModelCombo, 0)
    $null = $localPickRow.Children.Add($localModelCombo)

    $refModelsBtn = New-Object System.Windows.Controls.Button
    $refModelsBtn.Content = "Refresh"
    $refModelsBtn.Background = $bc.ConvertFromString("#26262E")
    $refModelsBtn.Foreground = $bc.ConvertFromString("#E2E8F0")
    $refModelsBtn.BorderBrush = $bc.ConvertFromString("#3F3F4A")
    $refModelsBtn.BorderThickness = New-Object System.Windows.Thickness(1)
    $refModelsBtn.Padding = New-Object System.Windows.Thickness(9, 3, 9, 3)
    $refModelsBtn.Margin = New-Object System.Windows.Thickness(6, 0, 0, 0)
    $refModelsBtn.Height = 26; $refModelsBtn.FontSize = 10.5; $refModelsBtn.Cursor = "Hand"
    [System.Windows.Controls.Grid]::SetColumn($refModelsBtn, 1)
    $null = $localPickRow.Children.Add($refModelsBtn)
    $null = $localBox.Children.Add($localPickRow)

    $aiStatusLbl = New-Object System.Windows.Controls.TextBlock
    $aiStatusLbl.Foreground = $bc.ConvertFromString("#34D399")
    $aiStatusLbl.FontSize = 10
    $aiStatusLbl.TextWrapping = "Wrap"
    $aiStatusLbl.Margin = New-Object System.Windows.Thickness(0, 4, 0, 2)

    $loadLocalModels = {
        param([bool]$showStatus = $false)
        # Show current saved model immediately (0ms UI freeze!)
        $curDef = if (-not [string]::IsNullOrWhiteSpace([string]$cfg["LocalModel"])) { [string]$cfg["LocalModel"] } else { "qwen3.5:4b" }
        if ($localModelCombo.Items.Count -eq 0) {
            $null = $localModelCombo.Items.Add($curDef)
            $localModelCombo.SelectedIndex = 0
        }
        if ($showStatus) {
            $aiStatusLbl.Foreground = $bc.ConvertFromString("#7DD3FC")
            $aiStatusLbl.Text = "Checking local Ollama models..."
        }
        # Fetch asynchronously using 127.0.0.1 (avoids PS 5.1 IPv6 localhost 2s hang!)
        $rsMod = [runspacefactory]::CreateRunspace()
        $rsMod.Open()
        $psMod = [PowerShell]::Create()
        $psMod.Runspace = $rsMod
        $null = $psMod.AddScript({
            $out = @()
            try {
                $req = [System.Net.WebRequest]::Create("http://127.0.0.1:11434/api/tags")
                $req.Timeout = 1500
                $resp = $req.GetResponse()
                $sr = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
                $raw = $sr.ReadToEnd()
                $sr.Close(); $resp.Close()
                $obj = $raw | ConvertFrom-Json
                if ($null -ne $obj.models) {
                    $out = @($obj.models | ForEach-Object { [string]$_.name } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
                }
            } catch {}
            return $out
        })
        $arMod = $psMod.BeginInvoke()
        $pollMod = New-Object System.Windows.Threading.DispatcherTimer
        $pollMod.Interval = [TimeSpan]::FromMilliseconds(120)
        $pollMod.Tag = @{
            ps = $psMod; rs = $rsMod; ar = $arMod
            combo = $localModelCombo; cfg = $cfg; bc = $bc
            lbl = $aiStatusLbl; showStatus = $showStatus; curDef = $curDef
        }
        $pollMod.Add_Tick({
            param($sender, $ev)
            $ctx = $sender.Tag
            if (-not $ctx.ar.IsCompleted) { return }
            $sender.Stop()
            $found = @()
            try { $found = @($ctx.ps.EndInvoke($ctx.ar)) } catch {}
            try { $ctx.ps.Dispose(); $ctx.rs.Close(); $ctx.rs.Dispose() } catch {}
            if ($found.Count -gt 0 -and $null -ne $ctx.combo) {
                $ctx.combo.Items.Clear()
                $selIdx = 0
                for ($mi = 0; $mi -lt $found.Count; $mi++) {
                    $null = $ctx.combo.Items.Add($found[$mi])
                    if ($found[$mi] -eq [string]$ctx.cfg["LocalModel"]) { $selIdx = $mi }
                }
                $ctx.combo.SelectedIndex = $selIdx
                if ($ctx.showStatus -and $null -ne $ctx.lbl) {
                    $ctx.lbl.Foreground = $ctx.bc.ConvertFromString("#34D399")
                    $ctx.lbl.Text = "Found $($found.Count) local model(s)."
                }
            } elseif ($ctx.showStatus -and $null -ne $ctx.lbl) {
                $ctx.lbl.Foreground = $ctx.bc.ConvertFromString("#FBBF24")
                $ctx.lbl.Text = "Ollama not running - showing saved model ($($ctx.curDef))."
            }
        })
        $pollMod.Start()
    }.GetNewClosure()
    & $loadLocalModels $false
    $refModelsBtn.Add_Click({
        & $loadLocalModels $true
    }.GetNewClosure())
    $null = $aiPanel.Children.Add($localBox)

    # Cloud API Key section: ONLY ONE input field + Provider Pills + STRICT Real API Key Validation
    $apiBox = New-Object System.Windows.Controls.StackPanel
    $lblPickProv = New-Object System.Windows.Controls.TextBlock
    $lblPickProv.Text = "Select AI Provider (optional - auto-detected from API key)"
    $lblPickProv.Foreground = $bc.ConvertFromString("#94A3B8")
    $lblPickProv.FontSize = 10
    $lblPickProv.Margin = New-Object System.Windows.Thickness(0, 0, 0, 4)
    $null = $apiBox.Children.Add($lblPickProv)

    $presetRow = New-Object System.Windows.Controls.WrapPanel
    $presetRow.Margin = New-Object System.Windows.Thickness(0, 0, 0, 7)

    $presets = @(
        @{ Label = "OpenAI";     Url = "https://api.openai.com/v1/chat/completions";                                Model = "gpt-4o-mini";             Prefix = "sk-";    MinLen = 20; Hint = "sk-..." },
        @{ Label = "Gemini";     Url = "https://generativelanguage.googleapis.com/v1beta/openai/chat/completions"; Model = "gemini-2.5-flash";        Prefix = "AIza";   MinLen = 30; Hint = "AIza..." },
        @{ Label = "Groq";       Url = "https://api.groq.com/openai/v1/chat/completions";                           Model = "llama-3.3-70b-versatile"; Prefix = "gsk_";   MinLen = 24; Hint = "gsk_..." },
        @{ Label = "OpenRouter"; Url = "https://openrouter.ai/api/v1/chat/completions";                             Model = "openai/gpt-4o-mini";      Prefix = "sk-or-"; MinLen = 24; Hint = "sk-or-..." },
        @{ Label = "DeepSeek";   Url = "https://api.deepseek.com/v1/chat/completions";                              Model = "deepseek-chat";           Prefix = "sk-";    MinLen = 20; Hint = "sk-..." }
    )

    $selectedProvState = @{ Name = "OpenAI"; Url = $presets[0].Url; Model = $presets[0].Model; Prefix = $presets[0].Prefix; MinLen = $presets[0].MinLen; Hint = $presets[0].Hint }
    foreach ($pr in $presets) {
        if ($pr.Url -eq [string]$cfg["ApiBaseUrl"]) {
            $selectedProvState.Name = $pr.Label; $selectedProvState.Url = $pr.Url; $selectedProvState.Model = $pr.Model
            $selectedProvState.Prefix = $pr.Prefix; $selectedProvState.MinLen = $pr.MinLen; $selectedProvState.Hint = $pr.Hint
        }
    }

    $lblApiKey = New-Object System.Windows.Controls.TextBlock
    $lblApiKey.Text = "API Key (paste any real OpenAI / Gemini / Groq / OpenRouter / DeepSeek key)"
    $lblApiKey.Foreground = $bc.ConvertFromString("#94A3B8")
    $lblApiKey.FontSize = 10

    $pbApiKey = New-Object System.Windows.Controls.PasswordBox
    $pbApiKey.Password = [string]$cfg["ApiKey"]
    $pbApiKey.Background = $bc.ConvertFromString("#23232C")
    $pbApiKey.Foreground = $bc.ConvertFromString("#F1F5F9")
    $pbApiKey.BorderBrush = $bc.ConvertFromString("#3F3F4A")
    $pbApiKey.BorderThickness = New-Object System.Windows.Thickness(1)
    $pbApiKey.Padding = New-Object System.Windows.Thickness(8, 5, 8, 5)
    $pbApiKey.Margin = New-Object System.Windows.Thickness(0, 3, 0, 8)
    $pbApiKey.FontSize = 11

    $provButtons = [System.Collections.ArrayList]::new()
    $refreshProvBtns = {
        foreach ($entry in $provButtons) {
            if ($entry.Label -eq $selectedProvState.Name) {
                $entry.Btn.Background = $bc.ConvertFromString("#142636")
                $entry.Btn.Foreground = $bc.ConvertFromString("#7DD3FC")
                $entry.Btn.BorderBrush = $bc.ConvertFromString("#0284C7")
            } else {
                $entry.Btn.Background = $bc.ConvertFromString("#23232C")
                $entry.Btn.Foreground = $bc.ConvertFromString("#94A3B8")
                $entry.Btn.BorderBrush = $bc.ConvertFromString("#3F3F4A")
            }
        }
        $lblApiKey.Text = "API Key (paste any real OpenAI / Gemini / Groq / OpenRouter / DeepSeek key)"
    }.GetNewClosure()

    foreach ($pr in $presets) {
        $pBtn = New-Object System.Windows.Controls.Button
        $pBtn.Content = $pr.Label
        $pBtn.BorderThickness = New-Object System.Windows.Thickness(1)
        $pBtn.Padding = New-Object System.Windows.Thickness(9, 3, 9, 3)
        $pBtn.Margin = New-Object System.Windows.Thickness(0, 0, 5, 4)
        $pBtn.FontSize = 10
        $pBtn.FontWeight = "SemiBold"
        $pBtn.Cursor = "Hand"
        $null = $provButtons.Add(@{ Label = $pr.Label; Btn = $pBtn })
        $pInfo = $pr
        $pBtn.Add_Click({
            $selectedProvState.Name   = $pInfo.Label
            $selectedProvState.Url    = $pInfo.Url
            $selectedProvState.Model  = $pInfo.Model
            $selectedProvState.Prefix = $pInfo.Prefix
            $selectedProvState.MinLen = $pInfo.MinLen
            $selectedProvState.Hint   = $pInfo.Hint
            & $refreshProvBtns
        }.GetNewClosure())
        $null = $presetRow.Children.Add($pBtn)
    }
    & $refreshProvBtns

    $null = $apiBox.Children.Add($presetRow)
    $null = $apiBox.Children.Add($lblApiKey)
    $null = $apiBox.Children.Add($pbApiKey)
    $null = $aiPanel.Children.Add($apiBox)

    $uiAiMode = @{ Value = if ([string]$cfg["AiProvider"] -eq "api") { "api" } else { "local" } }
    $updateAiModeVisual = {
        param([string]$mode)
        $uiAiMode.Value = $mode
        if ($mode -eq "api") {
            $localBox.Visibility = "Collapsed"
            $apiBox.Visibility = "Visible"
            $btnApi.Background = $bc.ConvertFromString("#142636")
            $btnApi.Foreground = $bc.ConvertFromString("#7DD3FC")
            $btnApi.BorderBrush = $bc.ConvertFromString("#0284C7")
            $btnLocal.Background = $bc.ConvertFromString("#23232C")
            $btnLocal.Foreground = $bc.ConvertFromString("#94A3B8")
            $btnLocal.BorderBrush = $bc.ConvertFromString("#3F3F4A")
        } else {
            $localBox.Visibility = "Visible"
            $apiBox.Visibility = "Collapsed"
            $btnLocal.Background = $bc.ConvertFromString("#132A24")
            $btnLocal.Foreground = $bc.ConvertFromString("#6EE7B7")
            $btnLocal.BorderBrush = $bc.ConvertFromString("#059669")
            $btnApi.Background = $bc.ConvertFromString("#23232C")
            $btnApi.Foreground = $bc.ConvertFromString("#94A3B8")
            $btnApi.BorderBrush = $bc.ConvertFromString("#3F3F4A")
        }
    }.GetNewClosure()

    & $updateAiModeVisual $uiAiMode.Value

    $btnLocal.Add_Click({
        $aiStatusLbl.Text = ""
        & $updateAiModeVisual "local"
    }.GetNewClosure())
    $btnApi.Add_Click({
        $aiStatusLbl.Text = ""
        & $updateAiModeVisual "api"
    }.GetNewClosure())

    $saveAiBtn = New-Object System.Windows.Controls.Button
    $saveAiBtn.Content = "Save AI Settings"
    $saveAiBtn.HorizontalAlignment = "Left"
    $saveAiBtn.Background = $bc.ConvertFromString("#132A24")
    $saveAiBtn.Foreground = $bc.ConvertFromString("#6EE7B7")
    $saveAiBtn.BorderBrush = $bc.ConvertFromString("#065F46")
    $saveAiBtn.BorderThickness = New-Object System.Windows.Thickness(1)
    $saveAiBtn.Padding = New-Object System.Windows.Thickness(11, 4, 11, 4)
    $saveAiBtn.FontSize = 10.5
    $saveAiBtn.FontWeight = "SemiBold"
    $saveAiBtn.Cursor = "Hand"
    $saveAiBtn.Add_Click({
        if ($uiAiMode.Value -eq "api") {
            $rawKey = $pbApiKey.Password.Trim()
            # STRICT API KEY VALIDATION: reject empty, whitespace, or placeholder/fake keys
            if ([string]::IsNullOrWhiteSpace($rawKey)) {
                $aiStatusLbl.Foreground = $bc.ConvertFromString("#F87171")
                $aiStatusLbl.Text = "Blocked: Please enter a real API key."
                $pbApiKey.BorderBrush = $bc.ConvertFromString("#EF4444")
                return
            }
            if ($rawKey -match '\s') {
                $aiStatusLbl.Foreground = $bc.ConvertFromString("#F87171")
                $aiStatusLbl.Text = "Blocked: API key cannot contain spaces."
                $pbApiKey.BorderBrush = $bc.ConvertFromString("#EF4444")
                return
            }
            if ($rawKey -match '(?i)(test|fake|demo|sample|placeholder|your[_-]?key|123456|abcdef)') {
                $aiStatusLbl.Foreground = $bc.ConvertFromString("#F87171")
                $aiStatusLbl.Text = "Blocked: Placeholder/fake API key detected. Use a real key from an AI provider."
                $pbApiKey.BorderBrush = $bc.ConvertFromString("#EF4444")
                return
            }

            # AUTO-DETECT provider from key prefix if user didn't pick one (checks sk-or- before sk-!)
            $detected = $null
            if ($rawKey.StartsWith("sk-or-") -and $rawKey.Length -ge 24) {
                $detected = $presets[3] # OpenRouter
            } elseif ($rawKey.StartsWith("AIza") -and $rawKey.Length -ge 30) {
                $detected = $presets[1] # Gemini
            } elseif ($rawKey.StartsWith("gsk_") -and $rawKey.Length -ge 24) {
                $detected = $presets[2] # Groq
            } elseif ($rawKey.StartsWith("sk-") -and $rawKey.Length -ge 20) {
                $detected = if ($selectedProvState.Name -eq "DeepSeek") { $presets[4] } else { $presets[0] } # OpenAI or DeepSeek
            }

            if ($null -eq $detected) {
                $aiStatusLbl.Foreground = $bc.ConvertFromString("#F87171")
                $aiStatusLbl.Text = "Blocked: Unrecognized API key format. Use a real key starting with sk-, sk-or-, AIza, or gsk_."
                $pbApiKey.BorderBrush = $bc.ConvertFromString("#EF4444")
                return
            }

            $selectedProvState.Name   = $detected.Label
            $selectedProvState.Url    = $detected.Url
            $selectedProvState.Model  = $detected.Model
            $selectedProvState.Prefix = $detected.Prefix
            $selectedProvState.MinLen = $detected.MinLen
            $selectedProvState.Hint   = $detected.Hint
            & $refreshProvBtns

            $pbApiKey.BorderBrush = $bc.ConvertFromString("#10B981")
            $cfg["AiProvider"] = "api"
            $cfg["ApiBaseUrl"] = $detected.Url
            $cfg["ApiModel"]   = $detected.Model
            $cfg["ApiKey"]     = $rawKey
            Apply-AlishaSettings; Save-AlishaSettings
            $aiStatusLbl.Foreground = $bc.ConvertFromString("#34D399")
            $aiStatusLbl.Text = "Auto-detected & saved! Active: $($detected.Label) ($($detected.Model))"
            $StatusText.Text = "  -  AI switched to $($detected.Label)"
        } else {
            $pickedMod = if ($localModelCombo.SelectedItem) { [string]$localModelCombo.SelectedItem } else { "qwen3.5:4b" }
            $cfg["AiProvider"] = "local"
            $cfg["OllamaUrl"]  = "http://localhost:11434/api/chat"
            $cfg["LocalModel"] = $pickedMod
            Apply-AlishaSettings; Save-AlishaSettings
            $aiStatusLbl.Foreground = $bc.ConvertFromString("#34D399")
            $aiStatusLbl.Text = "Saved! Active: Local Ollama ($pickedMod)"
            $StatusText.Text = "  -  AI switched to $pickedMod"
        }
    }.GetNewClosure())
    $null = $aiPanel.Children.Add($saveAiBtn)
    $null = $aiPanel.Children.Add($aiStatusLbl)

    $aiCard.Child = $aiPanel
    $null = $SettingsStack.Children.Add($aiCard)

    # --- 7. Storage & Cache Cleaner Card ---
    $stCard = New-Object System.Windows.Controls.Border
    $stCard.Background = $bc.ConvertFromString("#1A1A21")
    $stCard.BorderBrush = $bc.ConvertFromString("#2E2E3A")
    $stCard.BorderThickness = New-Object System.Windows.Thickness(1)
    $stCard.CornerRadius = New-Object System.Windows.CornerRadius(10)
    $stCard.Padding = New-Object System.Windows.Thickness(12, 10, 12, 12)
    $stCard.Margin = New-Object System.Windows.Thickness(0, 10, 0, 4)

    $stPanel = New-Object System.Windows.Controls.StackPanel
    $stTitle = New-Object System.Windows.Controls.TextBlock
    $stTitle.Text = "Storage & Cache Cleaner"
    $stTitle.Foreground = $bc.ConvertFromString("#F8FAFC")
    $stTitle.FontSize = 12.5
    $stTitle.FontWeight = "SemiBold"
    $stTitle.Margin = New-Object System.Windows.Thickness(0, 0, 0, 5)
    $null = $stPanel.Children.Add($stTitle)

    $stInfoLbl = New-Object System.Windows.Controls.TextBlock
    $stInfoLbl.Foreground = $bc.ConvertFromString("#94A3B8")
    $stInfoLbl.FontSize = 10.5
    $stInfoLbl.TextWrapping = "Wrap"
    $stInfoLbl.Margin = New-Object System.Windows.Thickness(0, 0, 0, 8)
    $null = $stPanel.Children.Add($stInfoLbl)

    $stBtnRow = New-Object System.Windows.Controls.WrapPanel
    $stRefreshBtn = New-Object System.Windows.Controls.Button
    $stRefreshBtn.Content = "Refresh Size"
    $stRefreshBtn.Background = $bc.ConvertFromString("#26262E")
    $stRefreshBtn.Foreground = $bc.ConvertFromString("#E2E8F0")
    $stRefreshBtn.BorderBrush = $bc.ConvertFromString("#3F3F4A")
    $stRefreshBtn.BorderThickness = New-Object System.Windows.Thickness(1)
    $stRefreshBtn.Padding = New-Object System.Windows.Thickness(10, 4, 10, 4)
    $stRefreshBtn.Margin = New-Object System.Windows.Thickness(0, 0, 6, 4)
    $stRefreshBtn.FontSize = 10.5
    $stRefreshBtn.Cursor = "Hand"

    $stClearBtn = New-Object System.Windows.Controls.Button
    $stClearBtn.Content = "Clear Cache & Logs"
    $stClearBtn.Background = $bc.ConvertFromString("#2B161A")
    $stClearBtn.Foreground = $bc.ConvertFromString("#FCA5A5")
    $stClearBtn.BorderBrush = $bc.ConvertFromString("#7F1D1D")
    $stClearBtn.BorderThickness = New-Object System.Windows.Thickness(1)
    $stClearBtn.Padding = New-Object System.Windows.Thickness(10, 4, 10, 4)
    $stClearBtn.Margin = New-Object System.Windows.Thickness(0, 0, 6, 4)
    $stClearBtn.FontSize = 10.5
    $stClearBtn.FontWeight = "SemiBold"
    $stClearBtn.Cursor = "Hand"

    $stMsgLbl = New-Object System.Windows.Controls.TextBlock
    $stMsgLbl.Foreground = $bc.ConvertFromString("#34D399")
    $stMsgLbl.FontSize = 10
    $stMsgLbl.TextWrapping = "Wrap"
    $stMsgLbl.Margin = New-Object System.Windows.Thickness(0, 4, 0, 0)

    $baseDirLoc = "D:\html\floating-assistant"
    $histRef = $script:History
    $msgsStackRef = $MessagesStack
    $calcStorage = {
        $totalBytes = 0L
        $cacheBytes = 0L
        $logBytes = 0L
        try {
            $allItems = Get-ChildItem -LiteralPath $baseDirLoc -Recurse -File -ErrorAction SilentlyContinue
            foreach ($fi in $allItems) {
                $totalBytes += $fi.Length
                if ($fi.Name -match '(?i)(agent-log\.txt|live-agents\.json|\.tmp$|\.bak$|\.log$)') {
                    $logBytes += $fi.Length
                }
            }
            $pycache = Join-Path $baseDirLoc "__pycache__"
            if (Test-Path -LiteralPath $pycache) {
                foreach ($fi in (Get-ChildItem -LiteralPath $pycache -Recurse -File -ErrorAction SilentlyContinue)) {
                    $cacheBytes += $fi.Length
                }
            }
            $ocrProc = "D:\html\ocr\unknown_forms\processed"
            if (Test-Path -LiteralPath $ocrProc) {
                foreach ($fi in (Get-ChildItem -LiteralPath $ocrProc -File -ErrorAction SilentlyContinue)) {
                    $cacheBytes += $fi.Length
                }
            }
        } catch {}
        $fmtSize = { param([long]$b) if ($b -ge 1MB) { "{0:N2} MB" -f ($b / 1MB) } else { "{0:N1} KB" -f ($b / 1KB) } }
        $stInfoLbl.Text = "Assistant folder: $(& $fmtSize $totalBytes)`nLogs & temp cache: $(& $fmtSize ($logBytes + $cacheBytes))  |  Chat memory: $($histRef.Count) message(s)`n(Keeps settings.json, agents & contacts safe!)"
    }.GetNewClosure()

    & $calcStorage

    $stRefreshBtn.Add_Click({
        & $calcStorage
        $stMsgLbl.Foreground = $bc.ConvertFromString("#7DD3FC")
        $stMsgLbl.Text = "Storage size updated."
    }.GetNewClosure())

    $stClearBtn.Add_Click({
        $freed = 0L
        try {
            $logPath = Join-Path $baseDirLoc "agent-log.txt"
            if (Test-Path -LiteralPath $logPath) {
                $freed += (Get-Item -LiteralPath $logPath).Length
                [System.IO.File]::WriteAllText($logPath, "", [System.Text.UTF8Encoding]::new($false))
            }
            $livePath = Join-Path $baseDirLoc "live-agents.json"
            if (Test-Path -LiteralPath $livePath) {
                $freed += (Get-Item -LiteralPath $livePath).Length
                [System.IO.File]::WriteAllText($livePath, "{}", [System.Text.UTF8Encoding]::new($false))
            }
            $pycache = Join-Path $baseDirLoc "__pycache__"
            if (Test-Path -LiteralPath $pycache) {
                foreach ($fi in (Get-ChildItem -LiteralPath $pycache -Recurse -File -ErrorAction SilentlyContinue)) {
                    $freed += $fi.Length
                    Remove-Item -LiteralPath $fi.FullName -Force -ErrorAction SilentlyContinue
                }
            }
            $ocrProc = "D:\html\ocr\unknown_forms\processed"
            if (Test-Path -LiteralPath $ocrProc) {
                foreach ($fi in (Get-ChildItem -LiteralPath $ocrProc -File -ErrorAction SilentlyContinue)) {
                    $freed += $fi.Length
                    Remove-Item -LiteralPath $fi.FullName -Force -ErrorAction SilentlyContinue
                }
            }
            $clearedMsgs = $histRef.Count
            $histRef.Clear()
            $msgsStackRef.Children.Clear()
            [System.GC]::Collect()
            & $calcStorage
            $freedTxt = if ($freed -ge 1MB) { "{0:N2} MB" -f ($freed / 1MB) } else { "{0:N1} KB" -f ($freed / 1KB) }
            $stMsgLbl.Foreground = $bc.ConvertFromString("#34D399")
            $stMsgLbl.Text = "Cleaned $freedTxt cache/logs & cleared $clearedMsgs chat message(s)!"
            $StatusText.Text = "  -  Cache cleared ($freedTxt freed)"
        } catch {
            $stMsgLbl.Foreground = $bc.ConvertFromString("#F87171")
            $stMsgLbl.Text = "Clear error: " + $_.Exception.Message
        }
    }.GetNewClosure())

    $null = $stBtnRow.Children.Add($stRefreshBtn)
    $null = $stBtnRow.Children.Add($stClearBtn)
    $null = $stPanel.Children.Add($stBtnRow)

    # Auto-clear schedule row (Off / 1 week / 1 month)
    $acRow = New-Object System.Windows.Controls.StackPanel
    $acRow.Orientation = "Horizontal"
    $acRow.Margin = New-Object System.Windows.Thickness(0, 6, 0, 2)

    $acLbl = New-Object System.Windows.Controls.TextBlock
    $acLbl.Text = "Auto-clear:"
    $acLbl.Foreground = $bc.ConvertFromString("#94A3B8")
    $acLbl.FontSize = 10.5
    $acLbl.VerticalAlignment = "Center"
    $acLbl.Margin = New-Object System.Windows.Thickness(0, 0, 8, 0)
    $null = $acRow.Children.Add($acLbl)

    $acCombo = New-Object System.Windows.Controls.ComboBox
    $acCombo.Width = 140; $acCombo.Height = 25; $acCombo.FontSize = 10.5
    $acCombo.Template = $aiComboTpl
    $acOpts = @(0, 7, 30)
    $acLabels = @("Off (Manual)", "Every 1 week", "Every 1 month")
    $acSel = 0
    for ($ai = 0; $ai -lt $acOpts.Count; $ai++) {
        $null = $acCombo.Items.Add($acLabels[$ai])
        if ($acOpts[$ai] -eq [int]$cfg["AutoClearCacheDays"]) { $acSel = $ai }
    }
    $acCombo.SelectedIndex = $acSel
    $acCombo.Add_SelectionChanged({
        $days = [int]$acOpts[[Math]::Max(0, $acCombo.SelectedIndex)]
        $cfg["AutoClearCacheDays"] = $days
        if ($days -gt 0 -and [string]::IsNullOrWhiteSpace([string]$cfg["LastCacheClear"])) {
            $cfg["LastCacheClear"] = (Get-Date).ToString("yyyy-MM-dd")
        }
        Save-AlishaSettings
        $stMsgLbl.Foreground = $bc.ConvertFromString("#7DD3FC")
        $stMsgLbl.Text = if ($days -eq 0) { "Auto-clear turned off (manual only)." } elseif ($days -eq 7) { "Auto-clear scheduled: every 1 week." } else { "Auto-clear scheduled: every 1 month." }
    }.GetNewClosure())
    $null = $acRow.Children.Add($acCombo)
    $null = $stPanel.Children.Add($acRow)

    $null = $stPanel.Children.Add($stMsgLbl)
    $stCard.Child = $stPanel
    $null = $SettingsStack.Children.Add($stCard)

    # --- 8. Support & Help Website Card ---
    $helpCard = New-Object System.Windows.Controls.Border
    $helpCard.Background = $bc.ConvertFromString("#1A1A21")
    $helpCard.BorderBrush = $bc.ConvertFromString("#2E2E3A")
    $helpCard.BorderThickness = New-Object System.Windows.Thickness(1)
    $helpCard.CornerRadius = New-Object System.Windows.CornerRadius(10)
    $helpCard.Padding = New-Object System.Windows.Thickness(12, 10, 12, 12)
    $helpCard.Margin = New-Object System.Windows.Thickness(0, 10, 0, 4)

    $helpPanel = New-Object System.Windows.Controls.StackPanel
    $helpTitle = New-Object System.Windows.Controls.TextBlock
    $helpTitle.Text = "Support & Help Center"
    $helpTitle.Foreground = $bc.ConvertFromString("#F8FAFC")
    $helpTitle.FontSize = 12.5
    $helpTitle.FontWeight = "SemiBold"
    $helpTitle.Margin = New-Object System.Windows.Thickness(0, 0, 0, 4)
    $null = $helpPanel.Children.Add($helpTitle)

    $helpDesc = New-Object System.Windows.Controls.TextBlock
    $helpDesc.Text = "Get setup guides, AI model & API key help, SmartScreen tips, FAQ, and updates on the official Alisha website:`nhttps://alisha-hazel-rho.vercel.app/"
    $helpDesc.Foreground = $bc.ConvertFromString("#94A3B8")
    $helpDesc.FontSize = 10.5
    $helpDesc.TextWrapping = "Wrap"
    $helpDesc.Margin = New-Object System.Windows.Thickness(0, 0, 0, 8)
    $null = $helpPanel.Children.Add($helpDesc)

    $helpBtnRow = New-Object System.Windows.Controls.WrapPanel
    $siteUrl = "https://alisha-hazel-rho.vercel.app/"

    $openSiteBtn = New-Object System.Windows.Controls.Button
    $openSiteBtn.Content = "Open Website"
    $openSiteBtn.Background = $bc.ConvertFromString("#142636")
    $openSiteBtn.Foreground = $bc.ConvertFromString("#7DD3FC")
    $openSiteBtn.BorderBrush = $bc.ConvertFromString("#075985")
    $openSiteBtn.BorderThickness = New-Object System.Windows.Thickness(1)
    $openSiteBtn.Padding = New-Object System.Windows.Thickness(10, 4, 10, 4)
    $openSiteBtn.Margin = New-Object System.Windows.Thickness(0, 0, 6, 4)
    $openSiteBtn.FontSize = 10.5; $openSiteBtn.FontWeight = "SemiBold"; $openSiteBtn.Cursor = "Hand"
    $openSiteBtn.Add_Click({ Start-Process $siteUrl }.GetNewClosure())

    $openFaqBtn = New-Object System.Windows.Controls.Button
    $openFaqBtn.Content = "Help & FAQ"
    $openFaqBtn.Background = $bc.ConvertFromString("#231D33")
    $openFaqBtn.Foreground = $bc.ConvertFromString("#C4B5FD")
    $openFaqBtn.BorderBrush = $bc.ConvertFromString("#4C1D95")
    $openFaqBtn.BorderThickness = New-Object System.Windows.Thickness(1)
    $openFaqBtn.Padding = New-Object System.Windows.Thickness(10, 4, 10, 4)
    $openFaqBtn.Margin = New-Object System.Windows.Thickness(0, 0, 6, 4)
    $openFaqBtn.FontSize = 10.5; $openFaqBtn.FontWeight = "SemiBold"; $openFaqBtn.Cursor = "Hand"
    $openFaqBtn.Add_Click({ Start-Process ($siteUrl + "#support") }.GetNewClosure())

    $copySiteBtn = New-Object System.Windows.Controls.Button
    $copySiteBtn.Content = "Copy Link"
    $copySiteBtn.Background = $bc.ConvertFromString("#26262E")
    $copySiteBtn.Foreground = $bc.ConvertFromString("#E2E8F0")
    $copySiteBtn.BorderBrush = $bc.ConvertFromString("#3F3F4A")
    $copySiteBtn.BorderThickness = New-Object System.Windows.Thickness(1)
    $copySiteBtn.Padding = New-Object System.Windows.Thickness(10, 4, 10, 4)
    $copySiteBtn.Margin = New-Object System.Windows.Thickness(0, 0, 6, 4)
    $copySiteBtn.FontSize = 10.5; $copySiteBtn.Cursor = "Hand"

    $helpStatusLbl = New-Object System.Windows.Controls.TextBlock
    $helpStatusLbl.Foreground = $bc.ConvertFromString("#34D399")
    $helpStatusLbl.FontSize = 10
    $helpStatusLbl.Margin = New-Object System.Windows.Thickness(0, 2, 0, 0)

    $copySiteBtn.Add_Click({
        try {
            [System.Windows.Clipboard]::SetText($siteUrl)
            $helpStatusLbl.Text = "Copied: $siteUrl"
            $StatusText.Text = "  -  Support link copied!"
        } catch {}
    }.GetNewClosure())

    $null = $helpBtnRow.Children.Add($openSiteBtn)
    $null = $helpBtnRow.Children.Add($openFaqBtn)
    $null = $helpBtnRow.Children.Add($copySiteBtn)
    $null = $helpPanel.Children.Add($helpBtnRow)
    $null = $helpPanel.Children.Add($helpStatusLbl)
    $helpCard.Child = $helpPanel
    $null = $SettingsStack.Children.Add($helpCard)

    # --- 9. Download Safety Guard (Windows Defender Antivirus / Trojan Alert) ---
    $secCard = New-Object System.Windows.Controls.Border
    $secCard.Background = $bc.ConvertFromString("#1A1A21")
    $secCard.BorderBrush = $bc.ConvertFromString("#2E2E3A")
    $secCard.BorderThickness = New-Object System.Windows.Thickness(1)
    $secCard.CornerRadius = New-Object System.Windows.CornerRadius(10)
    $secCard.Padding = New-Object System.Windows.Thickness(12, 10, 12, 12)
    $secCard.Margin = New-Object System.Windows.Thickness(0, 10, 0, 4)

    $secPanel = New-Object System.Windows.Controls.StackPanel
    $secTitle = New-Object System.Windows.Controls.TextBlock
    $secTitle.Text = "Download Safety Guard (Antivirus)"
    $secTitle.Foreground = $bc.ConvertFromString("#F8FAFC")
    $secTitle.FontSize = 12.5
    $secTitle.FontWeight = "SemiBold"
    $secTitle.Margin = New-Object System.Windows.Thickness(0, 0, 0, 4)
    $null = $secPanel.Children.Add($secTitle)

    $secDesc = New-Object System.Windows.Controls.TextBlock
    $secDesc.Text = "Watches your Downloads folder using Windows Defender and blocks suspicious double-extension files (e.g. .pdf.exe). Alerts you immediately if a virus, trojan, or malware is found."
    $secDesc.Foreground = $bc.ConvertFromString("#94A3B8")
    $secDesc.FontSize = 10.5
    $secDesc.TextWrapping = "Wrap"
    $secDesc.Margin = New-Object System.Windows.Thickness(0, 0, 0, 8)
    $null = $secPanel.Children.Add($secDesc)

    $secChk = New-Object System.Windows.Controls.CheckBox
    $secChk.Content = "Auto-scan new downloads for viruses & trojans"
    $secChk.Foreground = $bc.ConvertFromString("#E4E4E7")
    $secChk.FontSize = 10.5
    $secChk.IsChecked = [bool]$cfg["DownloadGuardEnabled"]
    $secChk.Margin = New-Object System.Windows.Thickness(0, 0, 0, 8)
    $secChk.Add_Click({
        $cfg["DownloadGuardEnabled"] = [bool]$secChk.IsChecked
        Save-AlishaSettings
        $StatusText.Text = if ([bool]$cfg["DownloadGuardEnabled"]) { "  -  Download Guard ON" } else { "  -  Download Guard OFF" }
    }.GetNewClosure())
    $null = $secPanel.Children.Add($secChk)

    $secStatusLbl = New-Object System.Windows.Controls.TextBlock
    $secStatusLbl.Foreground = $bc.ConvertFromString("#34D399")
    $secStatusLbl.FontSize = 10
    $secStatusLbl.TextWrapping = "Wrap"
    $secStatusLbl.Margin = New-Object System.Windows.Thickness(0, 5, 0, 0)

    $scanDlBtn = New-Object System.Windows.Controls.Button
    $scanDlBtn.Content = "Scan Downloads Now"
    $scanDlBtn.HorizontalAlignment = "Left"
    $scanDlBtn.Background = $bc.ConvertFromString("#132A24")
    $scanDlBtn.Foreground = $bc.ConvertFromString("#6EE7B7")
    $scanDlBtn.BorderBrush = $bc.ConvertFromString("#065F46")
    $scanDlBtn.BorderThickness = New-Object System.Windows.Thickness(1)
    $scanDlBtn.Padding = New-Object System.Windows.Thickness(10, 4, 10, 4)
    $scanDlBtn.FontSize = 10.5; $scanDlBtn.FontWeight = "SemiBold"; $scanDlBtn.Cursor = "Hand"
    $scanDlBtn.Add_Click({
        $dlDir = Join-Path ([Environment]::GetFolderPath("UserProfile")) "Downloads"
        if (-not (Test-Path -LiteralPath $dlDir)) {
            $secStatusLbl.Foreground = $bc.ConvertFromString("#FBBF24")
            $secStatusLbl.Text = "Downloads folder not found."
            return
        }
        $secStatusLbl.Foreground = $bc.ConvertFromString("#7DD3FC")
        $secStatusLbl.Text = "Scanning Downloads folder with Windows Defender..."
        Invoke-DownloadSafetyScan -TargetPath $dlDir -IsFolder $true -StatusLabel $secStatusLbl
    }.GetNewClosure())
    $null = $secPanel.Children.Add($scanDlBtn)
    $null = $secPanel.Children.Add($secStatusLbl)
    $secCard.Child = $secPanel
    $null = $SettingsStack.Children.Add($secCard)
}

# One-time silent auto-clear check on startup (zero background loop!)
try {
    $acDays = [int]$script:AppSettings["AutoClearCacheDays"]
    if ($acDays -gt 0) {
        $lastStr = [string]$script:AppSettings["LastCacheClear"]
        $due = $false
        if ([string]::IsNullOrWhiteSpace($lastStr)) {
            $script:AppSettings["LastCacheClear"] = (Get-Date).ToString("yyyy-MM-dd")
            Save-AlishaSettings
        } else {
            $lastDt = [datetime]::ParseExact($lastStr, "yyyy-MM-dd", $null)
            if (((Get-Date) - $lastDt).TotalDays -ge $acDays) { $due = $true }
        }
        if ($due) {
            $logP = "D:\html\floating-assistant\agent-log.txt"
            if (Test-Path -LiteralPath $logP) { [System.IO.File]::WriteAllText($logP, "", [System.Text.UTF8Encoding]::new($false)) }
            $liveP = "D:\html\floating-assistant\live-agents.json"
            if (Test-Path -LiteralPath $liveP) { [System.IO.File]::WriteAllText($liveP, "{}", [System.Text.UTF8Encoding]::new($false)) }
            $pcP = "D:\html\floating-assistant\__pycache__"
            if (Test-Path -LiteralPath $pcP) { Remove-Item -LiteralPath $pcP -Recurse -Force -ErrorAction SilentlyContinue }
            $ocrP = "D:\html\ocr\unknown_forms\processed"
            if (Test-Path -LiteralPath $ocrP) { Get-ChildItem -LiteralPath $ocrP -File -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue }
            $script:AppSettings["LastCacheClear"] = (Get-Date).ToString("yyyy-MM-dd")
            Save-AlishaSettings
        }
    }
} catch {}
# --- Download Safety Guard Engine (Event-driven FileSystemWatcher + Windows Defender) ---
function Invoke-DownloadSafetyScan {
    param(
        [string]$TargetPath,
        [bool]$IsFolder = $false,
        $StatusLabel = $null
    )
    if ([string]::IsNullOrWhiteSpace($TargetPath) -or (-not (Test-Path -LiteralPath $TargetPath))) { return }

    # Instant double-extension check (e.g. invoice.pdf.exe, photo.jpg.scr)
    $suspicious = $false
    $suspReason = ""
    if (-not $IsFolder) {
        $fName = [System.IO.Path]::GetFileName($TargetPath)
        if ($fName -match '(?i)\.(pdf|docx?|xlsx?|pptx?|jpg|jpeg|png|gif|mp4|mp3|zip|rar|txt)\.(exe|scr|bat|cmd|vbs|vbe|js|jse|ps1|hta|pif|com|msi)$') {
            $suspicious = $true
            $suspReason = "Suspicious disguised executable (double extension): $fName"
        }
    }

    $mpExe = "C:\Program Files\Windows Defender\MpCmdRun.exe"
    $rsSec = [runspacefactory]::CreateRunspace()
    $rsSec.Open()
    $rsSec.SessionStateProxy.SetVariable("__target", $TargetPath)
    $rsSec.SessionStateProxy.SetVariable("__mpExe", $mpExe)
    $rsSec.SessionStateProxy.SetVariable("__susp", $suspicious)
    $rsSec.SessionStateProxy.SetVariable("__suspReason", $suspReason)
    $psSec = [PowerShell]::Create()
    $psSec.Runspace = $rsSec
    $null = $psSec.AddScript({
        $threatFound = $__susp
        $detail = $__suspReason
        if (Test-Path -LiteralPath $__mpExe) {
            try {
                $out = & $__mpExe -Scan -ScanType 3 -File $__target 2>&1 | Out-String
                $code = $LASTEXITCODE
                if ($code -eq 2 -or ($out -match '(?i)(threat|trojan|malware|virus|found\s+[1-9]\d*\s+threat)')) {
                    $threatFound = $true
                    $firstLine = ($out -split "`r?`n" | Where-Object { $_ -match '(?i)(threat|trojan|malware|virus|found)' } | Select-Object -First 3) -join " | "
                    if ([string]::IsNullOrWhiteSpace($firstLine)) { $firstLine = "Windows Defender flagged this file (exit code $code)." }
                    $detail = if ([string]::IsNullOrWhiteSpace($detail)) { $firstLine } else { "$detail`n$firstLine" }
                }
            } catch {}
        }
        return @{ threat = $threatFound; detail = $detail; path = $__target }
    })
    $arSec = $psSec.BeginInvoke()
    $pollSec = New-Object System.Windows.Threading.DispatcherTimer
    $pollSec.Interval = [TimeSpan]::FromMilliseconds(300)
    $pollSec.Add_Tick({
        if (-not $arSec.IsCompleted) { return }
        $pollSec.Stop()
        $res = $null
        try { $res = $psSec.EndInvoke($arSec) } catch {}
        try { $psSec.Dispose(); $rsSec.Close(); $rsSec.Dispose() } catch {}
        if ($null -eq $res) { return }

        $bcLoc = [System.Windows.Media.BrushConverter]::new()
        $tPath = [string]$res.path
        $tName = [System.IO.Path]::GetFileName($tPath)
        if ([bool]$res.threat) {
            if ($null -ne $StatusLabel) {
                $StatusLabel.Foreground = $bcLoc.ConvertFromString("#F87171")
                $StatusLabel.Text = "THREAT DETECTED in $tName! DO NOT open or run it."
            }
            $alertMsg = "**SECURITY ALERT - DO NOT OPEN OR RUN!**`n- **File:** ``$tPath```n- **Detection:** " + [string]$res.detail + "`n`nWindows Defender / Safety Guard flagged this download as potentially harmful (virus/trojan/malware)."
            Add-ChatMessage -Sender "Alisha Security" -Text $alertMsg -IsUser $false
            $StatusText.Text = "  -  SECURITY ALERT: $tName!"
            if ($ChatPanel.Visibility -ne "Visible") {
                try { $ChatPanel.Visibility = "Visible" } catch {}
            }
            $ans = [System.Windows.MessageBox]::Show(
                "Alisha Security Alert!`n`nThreat / suspicious file detected:`n$tName`n`n$($res.detail)`n`nDO NOT open or run this file!`nDo you want to DELETE it right now?",
                "Alisha - Malware / Trojan Alert",
                [System.Windows.MessageBoxButton]::YesNo,
                [System.Windows.MessageBoxImage]::Warning
            )
            if ($ans -eq [System.Windows.MessageBoxResult]::Yes -and (-not $IsFolder) -and (Test-Path -LiteralPath $tPath)) {
                try {
                    Remove-Item -LiteralPath $tPath -Force -ErrorAction Stop
                    Add-ChatMessage -Sender "Alisha Security" -Text ("Deleted dangerous file safely: ``$tName``") -IsUser $false
                } catch {
                    Add-ChatMessage -Sender "Alisha Security" -Text ("Could not delete ``$tName``: " + $_.Exception.Message) -IsUser $false
                }
            }
        } else {
            if ($null -ne $StatusLabel) {
                $StatusLabel.Foreground = $bcLoc.ConvertFromString("#34D399")
                $StatusLabel.Text = "Safe! No virus or trojan detected in $tName."
            }
            $StatusText.Text = "  -  Scan clean: $tName"
        }
    }.GetNewClosure())
    $pollSec.Start()
}

# Zero-CPU event-driven Downloads folder watcher (ignores partial .crdownload / .part / .tmp files)
$script:DlPendingFile = ""
$script:DlScanDebounce = New-Object System.Windows.Threading.DispatcherTimer
$script:DlScanDebounce.Interval = [TimeSpan]::FromMilliseconds(1800)
$script:DlScanDebounce.Add_Tick({
    $script:DlScanDebounce.Stop()
    if (-not [bool]$script:AppSettings["DownloadGuardEnabled"]) { return }
    $fp = [string]$script:DlPendingFile
    if (-not [string]::IsNullOrWhiteSpace($fp) -and (Test-Path -LiteralPath $fp -PathType Leaf)) {
        Invoke-DownloadSafetyScan -TargetPath $fp -IsFolder $false
    }
})

try {
    $dlWatchPath = Join-Path ([Environment]::GetFolderPath("UserProfile")) "Downloads"
    if (Test-Path -LiteralPath $dlWatchPath -PathType Container) {
        $script:DlWatcher = New-Object System.IO.FileSystemWatcher
        $script:DlWatcher.Path = $dlWatchPath
        $script:DlWatcher.Filter = "*.*"
        $script:DlWatcher.IncludeSubdirectories = $false
        $script:DlWatcher.NotifyFilter = [System.IO.NotifyFilters]::FileName -bor [System.IO.NotifyFilters]::LastWrite
        $onDlEvent = {
            param($s, $e)
            $fp = [string]$e.FullPath
            if ($fp -match '(?i)\.(crdownload|part|tmp|opdownload)$') { return }
            $script:DlPendingFile = $fp
            $window.Dispatcher.Invoke([action]{
                $script:DlScanDebounce.Stop()
                $script:DlScanDebounce.Start()
            })
        }
        $null = Register-ObjectEvent -InputObject $script:DlWatcher -EventName "Created" -Action $onDlEvent
        $null = Register-ObjectEvent -InputObject $script:DlWatcher -EventName "Renamed" -Action $onDlEvent
        $script:DlWatcher.EnableRaisingEvents = $true
    }
} catch {}

$MenuUsb.Add_Click({
    Invoke-UsbScanAsync -DeepRead $true -AskAiSummary $false -OpenChat $true
})
$UsbScanBtn.Add_Click({
    Invoke-UsbScanAsync -DeepRead $true -AskAiSummary $false -OpenChat $true
})
$MenuExit.Add_Click({ $window.Close() })

$ClearBtn.Add_Click({
    $MessagesStack.Children.Clear()
    $script:History.Clear()
    $null = $script:History.Add(@{ role = "system"; content = $script:SystemPrompt })
    Add-ChatMessage -Sender "Qwen" -Text "Chat cleared. Ready for your next command." -IsUser $false
})

$TgReplyBtn.Add_Click({
    $clip = ""
    try {
        if ([System.Windows.Clipboard]::ContainsText()) {
            $clip = [System.Windows.Clipboard]::GetText().Trim()
        }
    } catch {}
    if ([string]::IsNullOrWhiteSpace($clip)) {
        Add-ChatMessage -Sender "System" -Text "Copy a Telegram message first (Ctrl+C), then click TG Reply - or type 'reply in telegram: ...' below." -IsUser $false
    } else {
        Send-UserCommand -UserText ("Draft a short, natural Telegram reply to this message: " + $clip)
    }
})

$CopyBtn.Add_Click({
    if ([string]::IsNullOrWhiteSpace($script:LastResponseText)) { return }
    # Extract first fenced code block if present, otherwise copy full reply
    if ($script:LastResponseText -match '```[^\r\n]*\r?\n([\s\S]*?)```') {
        [System.Windows.Clipboard]::SetText($Matches[1].Trim())
        $StatusText.Text = "  -  Code copied!"
    } else {
        [System.Windows.Clipboard]::SetText($script:LastResponseText)
        $StatusText.Text = "  -  Reply copied!"
    }
})

# --- Async Ollama Query ---
$script:ActiveRunspace = $null
$script:PollTimer = New-Object System.Windows.Threading.DispatcherTimer
$script:PollTimer.Interval = [TimeSpan]::FromMilliseconds(120)

# --- Unlimited File & Image Attachment Helper ---
$script:AttachedFiles = [System.Collections.ArrayList]::new()

function Select-FilesToAttach {
    $dlg = New-Object Microsoft.Win32.OpenFileDialog
    $dlg.Title = "Select file(s) or image(s) for Alisha"
    $dlg.Multiselect = $true
    $dlg.Filter = "All Files (*.*)|*.*|Images (*.png;*.jpg;*.jpeg;*.bmp;*.gif;*.webp)|*.png;*.jpg;*.jpeg;*.bmp;*.gif;*.webp"
    if ($dlg.ShowDialog($window) -eq $true) {
        foreach ($f in $dlg.FileNames) {
            if (-not $script:AttachedFiles.Contains($f)) {
                $null = $script:AttachedFiles.Add($f)
            }
        }
        $cnt = $script:AttachedFiles.Count
        $names = ($script:AttachedFiles | ForEach-Object { [System.IO.Path]::GetFileName($_) }) -join ", "
        $StatusText.Text = "  -  Attached ($cnt): $names"
        if ($ChatPanel.Visibility -eq "Collapsed") {
            Set-HologramMood -PoseFile "pose4.png" -SpeechText ("Attached " + $cnt + " file(s): " + $names) -LockMood $true
        }
    }
}

$AttachBtn.Add_Click({ Select-FilesToAttach })
$QuickAttachBtn.Add_Click({ Select-FilesToAttach })

function Add-AttachedPaths {
    param([string[]]$Paths)
    foreach ($f in $Paths) {
        if ((Test-Path -LiteralPath $f) -and (-not $script:AttachedFiles.Contains($f))) {
            $null = $script:AttachedFiles.Add($f)
        }
    }
    if ($script:AttachedFiles.Count -gt 0) {
        $cnt = $script:AttachedFiles.Count
        $names = ($script:AttachedFiles | ForEach-Object { [System.IO.Path]::GetFileName($_) }) -join ", "
        $StatusText.Text = "  -  Attached ($cnt): $names"
        if ($ChatPanel.Visibility -eq "Collapsed") {
            Set-HologramMood -PoseFile "pose4.png" -SpeechText ("Attached " + $cnt + " file(s): " + $names) -LockMood $true
        }
    }
}

# Drag & Drop files/images directly onto Alisha (QuickBar, ChatPanel, or Hologram)
foreach ($dropTarget in @($QuickBar, $ChatPanel, $HologramPanel, $FloatingBubble)) {
    $dropTarget.AllowDrop = $true
    $dropTarget.Add_Drop({
        param($s, $e)
        if ($e.Data.GetDataPresent([System.Windows.DataFormats]::FileDrop)) {
            $dropped = $e.Data.GetData([System.Windows.DataFormats]::FileDrop)
            Add-AttachedPaths -Paths $dropped
        }
    })
}

# Ctrl+V paste support for copied files or screenshots
function Handle-PasteAttach {
    param($KeyEventArgs)
    if (($KeyEventArgs.Key -eq "V") -and (([System.Windows.Input.Keyboard]::Modifiers -band [System.Windows.Input.ModifierKeys]::Control) -ne 0)) {
        if ([System.Windows.Clipboard]::ContainsFileDropList()) {
            $files = [System.Windows.Clipboard]::GetFileDropList()
            $arr = @()
            foreach ($f in $files) { $arr += $f }
            Add-AttachedPaths -Paths $arr
            $KeyEventArgs.Handled = $true
        } elseif ([System.Windows.Clipboard]::ContainsImage()) {
            $img = [System.Windows.Clipboard]::GetImage()
            if ($null -ne $img) {
                $tmpPng = Join-Path $env:TEMP ("alisha_clip_" + (Get-Date).ToString("yyyyMMdd_HHmmss") + ".png")
                $enc = New-Object System.Windows.Media.Imaging.PngBitmapEncoder
                $enc.Frames.Add([System.Windows.Media.Imaging.BitmapFrame]::Create($img))
                $fs = [System.IO.File]::Create($tmpPng)
                $enc.Save($fs)
                $fs.Close()
                Add-AttachedPaths -Paths @($tmpPng)
                $KeyEventArgs.Handled = $true
            }
        }
    }
}

function Send-UserCommand {
    param([string]$UserText)
    if ([string]::IsNullOrWhiteSpace($UserText) -and $script:AttachedFiles.Count -eq 0) { return }
    if ($script:ActiveRunspace -ne $null) { return }

    # If user picked a Sub-Agent right in the main chat bar, route directly to that sub-agent!
    if ($null -ne $ChatAgentCombo -and $ChatAgentCombo.SelectedIndex -gt 0 -and (-not [string]::IsNullOrWhiteSpace($UserText))) {
        $subIdx = $ChatAgentCombo.SelectedIndex - 1
        if ($subIdx -ge 0 -and $subIdx -lt $script:AgentsTeam.Count) {
            $script:ActiveAgentIdx = $subIdx
            $subName = [string]$script:AgentsTeam[$subIdx]["Name"]
            Add-ChatMessage -Sender "You" -Text ("[@$subName] " + $UserText) -IsUser $true
            Invoke-AgentTaskCycle -BridgeNote $UserText
            return
        }
    }

    $displayPrompt = if ([string]::IsNullOrWhiteSpace($UserText)) { "Analyze attached file(s)" } else { $UserText }
    $fullPrompt = $displayPrompt
    $imageB64List = @()

    if ($script:AttachedFiles.Count -gt 0) {
        $attachNames = @()
        $imgExts = @(".png", ".jpg", ".jpeg", ".bmp", ".gif", ".webp")
        $textExts = @(".txt", ".md", ".html", ".htm", ".css", ".js", ".ts", ".json", ".csv", ".xml", ".py", ".ps1", ".bat", ".vbs", ".sql", ".java", ".cs", ".cpp", ".c", ".yaml", ".yml", ".ini", ".log")

        foreach ($fPath in $script:AttachedFiles) {
            if (-not (Test-Path -LiteralPath $fPath)) { continue }
            $attachNames += [System.IO.Path]::GetFileName($fPath)
            $ext = [System.IO.Path]::GetExtension($fPath).ToLower()
            if ($imgExts -contains $ext) {
                try {
                    $bytes = [System.IO.File]::ReadAllBytes($fPath)
                    $imageB64List += [Convert]::ToBase64String($bytes)
                    $fullPrompt += "`n[Attached Image Path: $fPath]"
                } catch {}
            } elseif ($textExts -contains $ext) {
                try {
                    $rawTxt = Get-Content -LiteralPath $fPath -Raw -Encoding UTF8
                    if ($rawTxt.Length -gt 12000) { $rawTxt = $rawTxt.Substring(0, 12000) + "`n...(truncated)" }
                    $fullPrompt += "`n[Attached File: $fPath]`n``````n$rawTxt`n``````"
                } catch {
                    $fullPrompt += "`n[Attached File Path: $fPath]"
                }
            } else {
                $fullPrompt += "`n[Attached File Path: $fPath]"
            }
        }
        $displayPrompt += "`n[Attached: " + ($attachNames -join ", ") + "]"
        $script:AttachedFiles.Clear()
    } else {
        # Auto-read any local text/code file path mentioned directly in the prompt
        $pathMatches = [regex]::Matches($UserText, '([A-Za-z]:\\[^\r\n"<>|]+?\.[A-Za-z0-9]{1,8})')
        $autoTextExts = @(".txt", ".md", ".html", ".htm", ".css", ".js", ".ts", ".json", ".csv", ".xml", ".py", ".ps1", ".bat", ".vbs", ".sql", ".java", ".cs", ".cpp", ".c", ".yaml", ".yml", ".ini")
        foreach ($pm in $pathMatches) {
            $fp = $pm.Groups[1].Value.Trim()
            $ext = [System.IO.Path]::GetExtension($fp).ToLower()
            if (($autoTextExts -contains $ext) -and (Test-Path -LiteralPath $fp)) {
                try {
                    $rawTxt = Get-Content -LiteralPath $fp -Raw -Encoding UTF8
                    if ($rawTxt.Length -gt 12000) { $rawTxt = $rawTxt.Substring(0, 12000) + "`n...(truncated)" }
                    $fullPrompt += "`n[File Content of $fp]`n``````n$rawTxt`n``````"
                } catch {}
            }
        }
    }

    # Exclude Wi-Fi / LAN / remote IP requests so they NEVER accidentally trigger the USB copier
    $isNetworkOrIp = ($UserText -match '\b(?:\d{1,3}\.){3}\d{1,3}\b') -or ($UserText -match '(?i)\b(wi-?fi|network|lan|router|ip\s*address|remote|mac\s*address|wireless)\b')

    # Direct deterministic router for USB / phone photo & data copy commands
    # so Alisha executes immediately without relying on a 4B LLM picking the right tag
    $isCopyAction = ($UserText -match '(?i)\b(get|copy|pull|transfer|move|save|backup|back\s*up|extract|download|import)\b')
    $isPhotoOrData = ($UserText -match '(?i)\b(photo|photos|pic|pics|picture|pictures|image|images|all\s+data|usb\s+data|phone\s+data|all\s+files)\b')
    $isUsbContext = ($UserText -match '(?i)\b(usb|iphone|ipad|android|phone|dcim|flash\s*drive|pen\s*drive|external)\b') -or ($UserText -match '(?i)\b(photo|photos|all\s+photo)\b')

    if ((-not $isNetworkOrIp) -and $isCopyAction -and $isPhotoOrData -and $isUsbContext -and ($script:AttachedFiles.Count -eq 0)) {
        $photosOnlyReq = ($UserText -match '(?i)\b(photo|photos|pic|pics|picture|pictures|image|images)\b') -and ($UserText -notmatch '(?i)\b(all\s+data|everything|video|videos)\b')
        $destPath = ""
        if ($UserText -match '([A-Za-z]:\\[^\r\n"<>|]+)') {
            $destPath = $Matches[1].Trim().TrimEnd('.', ',', ' ')
        } elseif ($UserText -match '(?i)\bfolder\s+(?:name[d]?\s+)?([A-Za-z0-9_\-]+)\b') {
            $folderName = $Matches[1].Trim()
            if ($folderName -notin @("to","in","on","from","for","and","the","my","that","this")) {
                $destPath = Join-Path ([Environment]::GetFolderPath("Desktop")) $folderName
            }
        } elseif ($UserText -match '(?i)\bto\s+([A-Za-z0-9_\-]+)\s+folder\b') {
            $destPath = Join-Path ([Environment]::GetFolderPath("Desktop")) $Matches[1].Trim()
        }
        if ([string]::IsNullOrWhiteSpace($destPath)) {
            $defaultSub = if ($photosOnlyReq) { "photo" } else { "Alisha_USB_Data" }
            $destPath = Join-Path ([Environment]::GetFolderPath("Desktop")) $defaultSub
        }

        if (-not (Test-Path -LiteralPath $destPath)) {
            try { $null = New-Item -ItemType Directory -Path $destPath -Force } catch {}
        }

        Add-ChatMessage -Sender "You" -Text $displayPrompt -IsUser $true
        $whatLabel = if ($photosOnlyReq) { "all photos" } else { "all data/files" }
        Add-ChatMessage -Sender "Alisha" -Text ("Got it! Folder ready at:`n" + $destPath + "`n`nScanning connected USB/phone and copying " + $whatLabel + " now... Watch the top status bar for live progress.") -IsUser $false
        Invoke-UsbExportAsync -Kind "ALL" -Target "all" -DeviceTitle "Connected_Device" -CustomDest $destPath -PhotosOnly $photosOnlyReq
        return
    }

    $needsUsbContext = (-not $isNetworkOrIp) -and ($UserText -match '(?i)\b(usb|flash\s*drive|pen\s*drive|thumb\s*drive|pendrive|removable\s*drive|external\s*(drive|disk|hdd|ssd)|mtp|adb|plugged\s*(in|into|device)|plug\s*(in|into|with)|connected\s*(phone|iphone|android|device))\b')

    # Smart Project Coding / Report / Docs auto-catch router
    # Uses any folder path in the prompt, OR auto-catches D:\html\floating-assistant
    $dirPathMatch = [regex]::Match($UserText, '([A-Za-z]:\\[^\r\n"<>|]+)')
    $explicitDir = ""
    if ($dirPathMatch.Success) {
        $cand = $dirPathMatch.Groups[1].Value.Trim().TrimEnd('.', ',', ' ')
        if (Test-Path -LiteralPath $cand -PathType Container) {
            $explicitDir = $cand
        }
    }

    $isReportReq = ($UserText -match '(?i)\b(report|audit\s+report|project\s+report|summary\s+report)\b')
    $isDocsReq   = ($UserText -match '(?i)\b(doc|docs|document|documentation|readme)\b')
    $isGenAction = ($UserText -match '(?i)\b(make|create|generate|write|build|export|do)\b')
    $isCodeQ     = ($UserText -match '(?i)\b(code|coding|function|script|project|architecture|bug|review|analyze|explain|read\s+all\s+data|floating-assistant|assistant\.ps1)\b')

    # Adaptive OCR / Unknown Form Learner Router
    # When user gives a folder (e.g. D:\html\ocr) and asks to learn/fix/update an unknown form format,
    # Alisha runs pdf_form_learner.py to update forms-registry.json (with backup) and displays ALL extracted data!
    $isFormLearnReq = ($UserText -match '(?i)\b(learn|adapt|fix|update|register|add|scan|read|check|control|manage)\b') -and ($UserText -match '(?i)\b(form|forms|format|ocr|unknown\s+form|don.?t\s+match|doesn.?t\s+match|registry)\b')
    $isPdfMention   = ($UserText -match '(?i)\.pdf\b')
    $hasOcrRegistry = (-not [string]::IsNullOrWhiteSpace($explicitDir)) -and ((Test-Path -LiteralPath (Join-Path $explicitDir "forms-registry.json")) -or (Test-Path -LiteralPath (Join-Path $explicitDir "ocr_viewer.html")))

    if ((-not $isNetworkOrIp) -and (-not $needsUsbContext) -and ($isFormLearnReq -or ($hasOcrRegistry -and $isPdfMention))) {
        $ocrProjDir = if (-not [string]::IsNullOrWhiteSpace($explicitDir)) { $explicitDir } else { "D:\html\ocr" }
        $learnerScript = Join-Path $PSScriptRoot "pdf_form_learner.py"
        if ((Test-Path -LiteralPath $learnerScript) -and (Test-Path -LiteralPath $ocrProjDir -PathType Container)) {
            Add-ChatMessage -Sender "You" -Text $displayPrompt -IsUser $true
            $StatusText.Text = "  -  Inspecting OCR project & form format..."

            # Optional explicit PDF filename or full path
            $pdfArg = ""
            $fullPdfMatch = [regex]::Match($UserText, '([A-Za-z]:\\[^\r\n"<>|]+?\.pdf)', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
            if ($fullPdfMatch.Success) {
                $candPdf = $fullPdfMatch.Groups[1].Value.Trim()
                if (Test-Path -LiteralPath $candPdf) { $pdfArg = $candPdf }
            }
            if ([string]::IsNullOrWhiteSpace($pdfArg)) {
                $namePdfMatch = [regex]::Match($UserText, '\b([A-Za-z0-9_\-]+\.pdf)\b', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
                if ($namePdfMatch.Success) {
                    $candLocal = Join-Path $ocrProjDir $namePdfMatch.Groups[1].Value.Trim()
                    if (Test-Path -LiteralPath $candLocal) { $pdfArg = $candLocal }
                }
            }

            try {
                # First check status of the OCR project
                $stJsonRaw = & python $learnerScript status --project $ocrProjDir 2>&1 | Out-String
                $stObj = $stJsonRaw | ConvertFrom-Json

                $shouldLearn = (-not [string]::IsNullOrWhiteSpace($pdfArg)) -or ($stObj.unknownPdfs -and $stObj.unknownPdfs.Count -gt 0) -or ($UserText -match '(?i)\b(learn|fix|update|add|register)\b')
                if ($shouldLearn -and ((-not [string]::IsNullOrWhiteSpace($pdfArg)) -or ($stObj.unknownPdfs -and $stObj.unknownPdfs.Count -gt 0))) {
                    $cmdArgs = @($learnerScript, "learn", "--project", $ocrProjDir)
                    if (-not [string]::IsNullOrWhiteSpace($pdfArg)) {
                        $cmdArgs += @("--pdf", $pdfArg)
                    }
                    $lrRaw = & python @cmdArgs 2>&1 | Out-String
                    $lr = $lrRaw | ConvertFrom-Json

                    if ($lr.ok) {
                        $sb = New-Object System.Text.StringBuilder
                        if ($lr.addedNewForm) {
                            [void]$sb.AppendLine("**Adaptive OCR Updated!** New form learned and added to project:")
                        } else {
                            [void]$sb.AppendLine("**Form Already Registered** - Extracted all data cleanly:")
                        }
                        [void]$sb.AppendLine("- **Project:** ``$ocrProjDir``")
                        [void]$sb.AppendLine("- **File:** ``" + $lr.file + "``")
                        [void]$sb.AppendLine("- **Form Name:** " + $lr.formName + " (``" + $lr.formId + "``)")
                        [void]$sb.AppendLine("- **Registry:** ``" + $lr.registryPath + "`` (Total forms: " + $lr.totalRegisteredForms + ")")
                        if (-not [string]::IsNullOrWhiteSpace($lr.backupPath)) {
                            [void]$sb.AppendLine("- **Backup:** ``" + $lr.backupPath + "``")
                        }
                        [void]$sb.AppendLine("- **Saved CSV:** ``" + $lr.csvOut + "``")
                        [void]$sb.AppendLine("- **Saved JSON:** ``" + $lr.jsonOut + "``")
                        [void]$sb.AppendLine("")
                        if ($lr.columns -and $lr.columns.Count -gt 0) {
                            [void]$sb.AppendLine("**Detected Columns (" + $lr.columns.Count + "):** " + ($lr.columns -join " | "))
                        }
                        [void]$sb.AppendLine("**Extracted Data (" + $lr.rowCount + " rows):**")
                        if ($lr.columns -and $lr.columns.Count -gt 0) {
                            [void]$sb.AppendLine("| " + ($lr.columns -join " | ") + " |")
                            [void]$sb.AppendLine("| " + (($lr.columns | ForEach-Object { "---" }) -join " | ") + " |")
                        }
                        foreach ($rowArr in $lr.rows) {
                            $cells = @($rowArr | ForEach-Object { [string]$_ })
                            [void]$sb.AppendLine("| " + ($cells -join " | ") + " |")
                        }
                        [void]$sb.AppendLine("")
                        [void]$sb.AppendLine("You can now upload ``" + $lr.file + "`` in ``ocr_viewer.html`` and it will recognize this form automatically!")
                        Add-ChatMessage -Sender "Alisha" -Text $sb.ToString() -IsUser $false
                        Set-HologramMood -PoseFile "pose3.png" -SpeechText "Form learned & data ready!" -LockMood $true
                    } else {
                        Add-ChatMessage -Sender "Alisha" -Text ("Adaptive Form Learner error: " + $lr.error) -IsUser $false
                    }
                } else {
                    $sb = New-Object System.Text.StringBuilder
                    [void]$sb.AppendLine("**OCR Project Status:** ``$ocrProjDir``")
                    [void]$sb.AppendLine("- **Registered Forms (" + $stObj.registeredForms.Count + "):**")
                    foreach ($rf in $stObj.registeredForms) {
                        [void]$sb.AppendLine("  - " + $rf.name + " (``" + $rf.id + "``)")
                    }
                    $kCount = if ($stObj.knownPdfs) { $stObj.knownPdfs.Count } else { 0 }
                    [void]$sb.AppendLine("- **Known PDFs in folder:** $kCount")
                    [void]$sb.AppendLine("- **Unknown PDFs in folder:** 0")
                    [void]$sb.AppendLine("")
                    [void]$sb.AppendLine("Drop any new/unknown PDF into ``$ocrProjDir`` and tell me ``learn unknown form in $ocrProjDir`` - I will inspect it, update ``forms-registry.json`` automatically (with backup), and extract all data for you!")
                    Add-ChatMessage -Sender "Alisha" -Text $sb.ToString() -IsUser $false
                }
            } catch {
                Add-ChatMessage -Sender "Alisha" -Text ("Could not run Adaptive Form Learner: " + $_.Exception.Message) -IsUser $false
            }
            $StatusText.Text = "  -  Ready"
            return
        }
    }

    if ((-not $isNetworkOrIp) -and (-not $needsUsbContext) -and ($isReportReq -or $isDocsReq) -and $isGenAction) {
        if (-not [string]::IsNullOrWhiteSpace($explicitDir)) {
            $targetProj = $explicitDir
            $srcInfo = "User-provided location"
        } else {
            $detScreen = Get-ActiveScreenProjectPath
            $targetProj = $detScreen.Path
            $srcInfo = $detScreen.Source
        }
        $docMode = if ($isDocsReq -and (-not $isReportReq)) { "Docs" } else { "Report" }
        Add-ChatMessage -Sender "You" -Text $displayPrompt -IsUser $true
        $StatusText.Text = "  -  Generating $docMode..."
        $genRes = New-ProjectMarkdownReport -FolderPath $targetProj -Mode $docMode
        if ($genRes.Ok) {
            Add-ChatMessage -Sender "Alisha" -Text ("Generated $docMode from $srcInfo : ``$targetProj```nFile: " + $genRes.OutFile + "`nStats: " + $genRes.FileCount + " file(s), " + $genRes.Lines + " lines, " + $genRes.Symbols + " functions/classes.") -IsUser $false
            Set-HologramMood -PoseFile "pose3.png" -SpeechText "$docMode ready!" -LockMood $true
            $StatusText.Text = "  -  Ready"
            Start-Process $genRes.OutFile
        } else {
            Add-ChatMessage -Sender "Alisha" -Text ("Could not generate $docMode : " + $genRes.Error) -IsUser $false
            $StatusText.Text = "  -  Ready"
        }
        Add-ProjectDocsCard -InitialPath $targetProj -SourceLabel $srcInfo
        return
    }

    if ((-not $isNetworkOrIp) -and (-not $needsUsbContext) -and ($isCodeQ -or (-not [string]::IsNullOrWhiteSpace($explicitDir))) -and ($script:AttachedFiles.Count -eq 0)) {
        if (-not [string]::IsNullOrWhiteSpace($explicitDir)) {
            $targetProj = $explicitDir
            $srcInfo = "User-provided location"
        } else {
            $detScreen = Get-ActiveScreenProjectPath
            $targetProj = $detScreen.Path
            $srcInfo = $detScreen.Source
        }
        if (Test-Path -LiteralPath $targetProj -PathType Container) {
            $projCtx = Get-ProjectDeepContext -FolderPath $targetProj -MaxFiles 300 -MaxCodeChars 4500
            if ($projCtx.Ok) {
                $fullPrompt += "`n`n[LIVE_PROJECT_DATA source='$srcInfo']`n" + $projCtx.AiContext + "`n[/LIVE_PROJECT_DATA]"
            }
        }
    }

    Add-ChatMessage -Sender "You" -Text $displayPrompt -IsUser $true
    $msgObj = @{ role = "user"; content = $fullPrompt }
    if ($imageB64List.Count -gt 0) {
        $msgObj["images"] = @($imageB64List)
    }
    $histIndex = $script:History.Add($msgObj)
    if ($needsUsbContext) {
        $StatusText.Text = "  -  Reading USB device data..."
        Set-HologramMood -PoseFile "pose4.png" -SpeechText "Reading connected USB data..." -LockMood $true -Dancing $false
    } else {
        $StatusText.Text = "  -  Thinking..."
        Set-HologramMood -PoseFile "pose4.png" -SpeechText "Thinking..." -LockMood $true -Dancing $false
    }
    $SendBtn.IsEnabled = $false

    $historySnapshot = @($script:History.ToArray())

    $rs = [runspacefactory]::CreateRunspace()
    $rs.ApartmentState = "STA"
    $rs.Open()
    $rs.SessionStateProxy.SetVariable("__aiProvider", [string]$script:AppSettings["AiProvider"])
    $rs.SessionStateProxy.SetVariable("__ollamaUrl", $script:OllamaUrl)
    $rs.SessionStateProxy.SetVariable("__modelName", $script:ModelName)
    $rs.SessionStateProxy.SetVariable("__apiBaseUrl", [string]$script:AppSettings["ApiBaseUrl"])
    $rs.SessionStateProxy.SetVariable("__apiModel", [string]$script:AppSettings["ApiModel"])
    $rs.SessionStateProxy.SetVariable("__apiKey", [string]$script:AppSettings["ApiKey"])
    $rs.SessionStateProxy.SetVariable("__messagesArr", $historySnapshot)
    $rs.SessionStateProxy.SetVariable("__readUsbNow", $needsUsbContext)

    $ps = [PowerShell]::Create()
    $ps.Runspace = $rs
    $null = $ps.AddScript($script:UsbCoreScript + "`n" + @'
        $usbScan = $null
        try {
            $msgs = [System.Collections.ArrayList]::new()
            foreach ($m in $__messagesArr) {
                $copy = @{}
                foreach ($k in $m.Keys) { $copy[$k] = $m[$k] }
                $null = $msgs.Add($copy)
            }
            if ($__readUsbNow -and $msgs.Count -gt 0) {
                $usbScan = Get-ConnectedUsbDevicesData -DeepRead $true -TargetFilter "all"
                if ($null -ne $usbScan -and (-not [string]::IsNullOrWhiteSpace($usbScan.AiContextText))) {
                    $lastIdx = $msgs.Count - 1
                    $msgs[$lastIdx]["content"] = ([string]$msgs[$lastIdx]["content"]) + "`n`n[LIVE_USB_DATA]`n" + $usbScan.AiContextText + "`n[/LIVE_USB_DATA]"
                }
            }

            if ($__aiProvider -eq "api") {
                if ([string]::IsNullOrWhiteSpace($__apiKey)) {
                    return @{ ok = $false; error = "Cloud API Key is empty! Open Settings -> AI Model & Provider to enter your API key."; usbScan = $usbScan }
                }
                if ([string]::IsNullOrWhiteSpace($__apiBaseUrl)) {
                    $__apiBaseUrl = "https://api.openai.com/v1/chat/completions"
                }
                $apiMsgs = @()
                foreach ($mm in $msgs) {
                    $apiMsgs += @{ role = [string]$mm["role"]; content = [string]$mm["content"] }
                }
                $JsonBody = @{
                    model    = $__apiModel
                    stream   = $false
                    messages = $apiMsgs
                } | ConvertTo-Json -Depth 6
                $bytes = [System.Text.Encoding]::UTF8.GetBytes($JsonBody)
                $req = [System.Net.WebRequest]::Create($__apiBaseUrl)
                $req.Method = "POST"
                $req.ContentType = "application/json; charset=utf-8"
                $req.Headers.Add("Authorization", "Bearer $__apiKey")
                $req.Timeout = 120000
                $stream = $req.GetRequestStream()
                $stream.Write($bytes, 0, $bytes.Length)
                $stream.Close()

                $resp = $req.GetResponse()
                $reader = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
                $raw = $reader.ReadToEnd()
                $reader.Close()
                $resp.Close()

                $obj = $raw | ConvertFrom-Json
                return @{ ok = $true; content = [string]$obj.choices[0].message.content; usbScan = $usbScan }
            }

            $JsonBody = @{
                model    = $__modelName
                stream   = $false
                think    = $false
                options  = @{ num_ctx = 16384 }
                messages = @($msgs.ToArray())
            } | ConvertTo-Json -Depth 6

            $bytes = [System.Text.Encoding]::UTF8.GetBytes($JsonBody)
            $req = [System.Net.WebRequest]::Create($__ollamaUrl)
            $req.Method = "POST"
            $req.ContentType = "application/json; charset=utf-8"
            $req.Timeout = 120000
            $stream = $req.GetRequestStream()
            $stream.Write($bytes, 0, $bytes.Length)
            $stream.Close()

            $resp = $req.GetResponse()
            $reader = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
            $raw = $reader.ReadToEnd()
            $reader.Close()
            $resp.Close()

            $obj = $raw | ConvertFrom-Json
            return @{ ok = $true; content = $obj.message.content; usbScan = $usbScan }
        } catch [System.Net.WebException] {
            $errBody = $_.Exception.Message
            if ($null -ne $_.Exception.Response) {
                try {
                    $esr = New-Object System.IO.StreamReader($_.Exception.Response.GetResponseStream())
                    $rawErr = $esr.ReadToEnd()
                    $esr.Close()
                    if (-not [string]::IsNullOrWhiteSpace($rawErr)) { $errBody = $rawErr }
                } catch {}
            }
            return @{ ok = $false; error = $errBody; usbScan = $usbScan }
        } catch {
            return @{ ok = $false; error = $_.Exception.Message; usbScan = $usbScan }
        }
'@)

    $handle = $ps.BeginInvoke()
    $script:ActiveRunspace = @{ ps = $ps; rs = $rs; handle = $handle; histIndex = $histIndex }
    $script:PollTimer.Start()
}

$script:PollTimer.Add_Tick({
    if ($script:ActiveRunspace -eq $null) {
        $script:PollTimer.Stop()
        return
    }
    if ($script:ActiveRunspace.handle.IsCompleted) {
        $script:PollTimer.Stop()
        $ps = $script:ActiveRunspace.ps
        $rs = $script:ActiveRunspace.rs
        $handle = $script:ActiveRunspace.handle
        $histIdx = $script:ActiveRunspace.histIndex
        $script:ActiveRunspace = $null

        try {
            $result = $ps.EndInvoke($handle) | Select-Object -Last 1
            $preUsbScan = if ($null -ne $result) { $result.usbScan } else { $null }
            if ($null -ne $preUsbScan -and $preUsbScan.Ok) {
                $script:KnownUsbSignatures = @($preUsbScan.Devices | ForEach-Object { $_.Id })
                if ($histIdx -ge 0 -and $histIdx -lt $script:History.Count -and (-not [string]::IsNullOrWhiteSpace($preUsbScan.AiContextText))) {
                    $script:History[$histIdx]["content"] = ([string]$script:History[$histIdx]["content"]) + "`n`n[LIVE_USB_DATA]`n" + $preUsbScan.AiContextText + "`n[/LIVE_USB_DATA]"
                }
            }

            if ($result.ok) {
                $reply = [string]$result.content
                $script:LastResponseText = $reply
                $null = $script:History.Add(@{ role = "assistant"; content = $reply })

                # Check for action tags
                $tagRegex = '\[(OPEN_APP|CLOSE_APP|CLOSE_ALL_APPS|SYSTEM_POWER|OPEN_URL|PLAY_YOUTUBE|AUTO_PLAY_YOUTUBE|MEDIA_CTRL|TELEGRAM_DRAFT|AUTO_REPLY|WRITE_FILE|CONVERT_FILE|GEN_IMAGE|GEN_VIDEO|GET_WIFI_PASSWORD|SCAN_WIFI_DEVICES|SCAN_FOLDER|GEN_PROJECT_REPORT|GEN_PROJECT_DOCS|SCAN_USB|READ_USB_DATA|COPY_USB_DATA|DOWNLOAD_PROJECT):\s*([^\]]+)\]'
                $tagMatches = [regex]::Matches($reply, $tagRegex)
                $usbAsyncTriggered = $false

                if ($tagMatches.Count -gt 0) {
                    $displayReply = $reply -replace '\[FILE_CONTENT\][\s\S]*?\[/FILE_CONTENT\]\s*', ''
                    $displayReply = ($displayReply -replace ($tagRegex + '\s*'), '').Trim()
                    $hasUrlOrPlay = $false
                    foreach ($m in $tagMatches) {
                        $t = $m.Groups[1].Value
                        if ($t -eq "OPEN_URL" -or $t -eq "PLAY_YOUTUBE" -or $t -eq "AUTO_PLAY_YOUTUBE") { $hasUrlOrPlay = $true }
                    }

                    $pendingBrowser = ""
                    $draftList = @()
                    $fileWriteList = @()
                    $fileConvertList = @()
                    $downloadList = @()
                    $mediaGenList = @()
                    $ytPickerList = @()
                    $usbCopyTargets = @()
                    $notes = @()
                    $reqCloseAll = $false
                    $reqPowerAction = ""

                    foreach ($m in $tagMatches) {
                        $tagType = $m.Groups[1].Value
                        $tagVal  = $m.Groups[2].Value.Trim()

                        if ($tagType -eq "OPEN_APP") {
                            $low = $tagVal.ToLower()
                            if ($hasUrlOrPlay -and ($low -eq "chrome" -or $low -eq "google chrome" -or $low -eq "edge" -or $low -eq "microsoft edge")) {
                                $pendingBrowser = $low
                            } else {
                                if (-not (Start-RequestedApp -AppName $tagVal)) {
                                    $notes += "(Could not find '$tagVal' automatically.)"
                                } else {
                                    Set-HologramMood -PoseFile "pose1.png" -SpeechText ("Opening " + $tagVal + "!")
                                }
                            }
                        } elseif ($tagType -eq "CLOSE_APP") {
                            if (-not (Stop-RequestedApp -AppName $tagVal)) {
                                $notes += "(Could not find running app '$tagVal' to close.)"
                            } else {
                                Set-HologramMood -PoseFile "pose5.png" -SpeechText ("Closed " + $tagVal + ".")
                            }
                        } elseif ($tagType -eq "CLOSE_ALL_APPS") {
                            $reqCloseAll = $true
                            Set-HologramMood -PoseFile "pose5.png" -SpeechText "Confirm to close & power off"
                        } elseif ($tagType -eq "SYSTEM_POWER") {
                            $reqPowerAction = $tagVal
                            Set-HologramMood -PoseFile "pose5.png" -SpeechText "Waiting for your approval..."
                        } elseif ($tagType -eq "OPEN_URL") {
                            if (-not (Start-RequestedUrl -RawSpec $tagVal -PreferredBrowser $pendingBrowser)) {
                                $notes += "(Could not open URL '$tagVal'.)"
                            } else {
                                Set-HologramMood -PoseFile "pose1.png" -SpeechText "Opening page!"
                            }
                            $pendingBrowser = ""
                        } elseif ($tagType -eq "PLAY_YOUTUBE" -or $tagType -eq "AUTO_PLAY_YOUTUBE") {
                            $browserToUse = if (-not [string]::IsNullOrWhiteSpace($pendingBrowser)) { $pendingBrowser } else { "chrome" }
                            $lastUserMsg = ""
                            for ($i = $script:History.Count - 1; $i -ge 0; $i--) {
                                if ($script:History[$i].role -eq "user") { $lastUserMsg = [string]$script:History[$i].content; break }
                            }
                            $isAuto = ($tagType -eq "AUTO_PLAY_YOUTUBE") -or ($lastUserMsg -match '(?i)\b(auto\s*play|autoplay|random)\b')
                            $ytPickerList += @{ query = $tagVal; browser = $browserToUse; auto = $isAuto }
                            Set-HologramMood -PoseFile "pose3.png" -SpeechText "Yay! Playing music!" -LockMood $true -Dancing $true
                            $pendingBrowser = ""
                        } elseif ($tagType -eq "MEDIA_CTRL") {
                            Invoke-MediaControl -Action $tagVal
                            Set-HologramMood -PoseFile "pose3.png" -SpeechText ("Media: " + $tagVal) -LockMood $true
                        } elseif ($tagType -eq "TELEGRAM_DRAFT") {
                            $draftList += $tagVal
                            Set-HologramMood -PoseFile "pose2.png" -SpeechText "Drafted Telegram reply!"
                        } elseif ($tagType -eq "AUTO_REPLY") {
                            $arApp = "telegram"; $arTo = ""; $arMsg = ""
                            foreach ($seg in ($tagVal -split '\|')) {
                                if ($seg -match '^\s*app\s*=\s*(.+)$') { $arApp = $Matches[1].Trim() }
                                elseif ($seg -match '^\s*to\s*=\s*(.+)$') { $arTo = $Matches[1].Trim() }
                                elseif ($seg -match '^\s*msg\s*=\s*(.+)$') { $arMsg = $Matches[1].Trim() }
                            }
                            if (-not [string]::IsNullOrWhiteSpace($arMsg)) {
                                $res = Send-AutoReplyToApp -AppName $arApp -Recipient $arTo -MessageText $arMsg
                                if ($res.ok) {
                                    Set-HologramMood -PoseFile "pose3.png" -SpeechText ("Sent to " + $arTo + "!")
                                } else {
                                    $notes += "(" + $res.reason + ")"
                                    Set-HologramMood -PoseFile "pose5.png" -SpeechText $res.reason
                                }
                            }
                        } elseif ($tagType -eq "WRITE_FILE") {
                            $fileBody = ""
                            if ($reply -match '\[FILE_CONTENT\]\r?\n?([\s\S]*?)\r?\n?\[/FILE_CONTENT\]') {
                                $fileBody = $Matches[1]
                            } elseif ($reply -match '```[^\r\n]*\r?\n([\s\S]*?)```') {
                                $fileBody = $Matches[1].TrimEnd()
                            }
                            $fileWriteList += @{ path = $tagVal; content = $fileBody }
                            Set-HologramMood -PoseFile "pose4.png" -SpeechText "Ready to save file!"
                        } elseif ($tagType -eq "CONVERT_FILE") {
                            $fileConvertList += $tagVal
                            Set-HologramMood -PoseFile "pose4.png" -SpeechText "Ready to convert file!"
                        } elseif ($tagType -eq "SCAN_FOLDER") {
                            $folderOut = Get-LocalFolderScan -FolderPath $tagVal
                            $notes += $folderOut
                            Set-HologramMood -PoseFile "pose4.png" -SpeechText $folderOut
                        } elseif ($tagType -eq "GEN_PROJECT_REPORT" -or $tagType -eq "GEN_PROJECT_DOCS") {
                            $mMode = if ($tagType -eq "GEN_PROJECT_DOCS") { "Docs" } else { "Report" }
                            $mPath = if ([string]::IsNullOrWhiteSpace($tagVal) -or $tagVal -eq "default") { $script:DefaultProjectPath } else { $tagVal }
                            $mRes = New-ProjectMarkdownReport -FolderPath $mPath -Mode $mMode
                            if ($mRes.Ok) {
                                $notes += ("Generated $mMode : " + $mRes.OutFile + " (" + $mRes.FileCount + " files, " + $mRes.Lines + " lines)")
                                Start-Process $mRes.OutFile
                            } else {
                                $notes += ("($mMode failed: " + $mRes.Error + ")")
                            }
                            Set-HologramMood -PoseFile "pose3.png" -SpeechText "$mMode ready!"
                        } elseif ($tagType -eq "SCAN_USB" -or $tagType -eq "READ_USB_DATA") {
                            if ($null -eq $preUsbScan -and (-not $usbAsyncTriggered)) {
                                $usbAsyncTriggered = $true
                                Invoke-UsbScanAsync -DeepRead $true -TargetFilter $tagVal -AskAiSummary $false -OpenChat $false
                            }
                            Set-HologramMood -PoseFile "pose1.png" -SpeechText "USB data loaded!"
                        } elseif ($tagType -eq "COPY_USB_DATA") {
                            $usbCopyTargets += $tagVal
                            Set-HologramMood -PoseFile "pose4.png" -SpeechText "Copying USB data to your PC..."
                        } elseif ($tagType -eq "DOWNLOAD_PROJECT") {
                            $downloadList += $tagVal
                            Set-HologramMood -PoseFile "pose4.png" -SpeechText "Ready to download project!"
                        } elseif ($tagType -eq "GEN_IMAGE") {
                            $mediaGenList += @{ type = "image"; prompt = $tagVal }
                            Set-HologramMood -PoseFile "pose3.png" -SpeechText "Image ready in Downloads!"
                        } elseif ($tagType -eq "GEN_VIDEO") {
                            $mediaGenList += @{ type = "video"; prompt = $tagVal }
                            Set-HologramMood -PoseFile "pose3.png" -SpeechText "Video ready in Downloads!"
                        } elseif ($tagType -eq "GET_WIFI_PASSWORD") {
                            $wifiInfo = Get-CurrentWifiPassword
                            $notes += $wifiInfo
                            Set-HologramMood -PoseFile "pose4.png" -SpeechText $wifiInfo
                        } elseif ($tagType -eq "SCAN_WIFI_DEVICES") {
                            Set-HologramMood -PoseFile "pose4.png" -SpeechText "Scanning Wi-Fi devices..." -LockMood $true
                            $StatusText.Text = "  -  Scanning Wi-Fi..."
                            $scanPs = [PowerShell]::Create()
                            $null = $scanPs.AddScript("function Get-DeviceVendorHint { " + ${function:Get-DeviceVendorHint}.ToString() + " }`n" + ${function:Get-ConnectedWifiDevices}.ToString())
                            $scanHandle = $scanPs.BeginInvoke()
                            $scanTimer = New-Object System.Windows.Threading.DispatcherTimer
                            $scanTimer.Interval = [TimeSpan]::FromMilliseconds(150)
                            $scanTimer.Add_Tick({
                                if ($scanHandle.IsCompleted) {
                                    $scanTimer.Stop()
                                    try {
                                        $scanRes = $scanPs.EndInvoke($scanHandle) | Select-Object -Last 1
                                        Add-WifiDevicesCard -ScanResult $scanRes
                                        $summary = if ($scanRes.Ok) {
                                            "Found " + $scanRes.Devices.Count + " device(s) on " + $scanRes.Ssid + "!"
                                        } else {
                                            "Wi-Fi scan failed."
                                        }
                                        if ($ChatPanel.Visibility -eq "Collapsed") {
                                            if ($HologramPanel.Visibility -eq "Collapsed") {
                                                $script:HologramIdleTimer.Stop()
                                                $HologramPanel.Visibility = "Visible"
                                                $window.UpdateLayout()
                                                $wa = [System.Windows.SystemParameters]::WorkArea
                                                if ($window.Top - 235 -ge $wa.Top) { $window.Top = $window.Top - 235 } else { $window.Top = $wa.Top + 10 }
                                                $script:HologramAnimTimer.Start()
                                            }
                                            $HoloSpeechText.Text = $summary
                                            $script:HoloLockedMood = $true
                                        }
                                        $StatusText.Text = "  -  Ready"
                                    } finally {
                                        $scanPs.Dispose()
                                    }
                                }
                            }.GetNewClosure())
                            $scanTimer.Start()
                        }
                    }

                    if ($notes.Count -gt 0) {
                        $displayReply = ($displayReply + "`n" + ($notes -join "`n")).Trim()
                    }
                    if (-not [string]::IsNullOrWhiteSpace($displayReply)) {
                        Add-ChatMessage -Sender "Alisha" -Text $displayReply -IsUser $false
                        if ($ChatPanel.Visibility -eq "Collapsed") {
                            if ($HologramPanel.Visibility -eq "Collapsed") {
                                $script:HologramIdleTimer.Stop()
                                $HologramPanel.Visibility = "Visible"
                                $window.UpdateLayout()
                                $wa = [System.Windows.SystemParameters]::WorkArea
                                if ($window.Top - 235 -ge $wa.Top) { $window.Top = $window.Top - 235 } else { $window.Top = $wa.Top + 10 }
                                $script:HologramAnimTimer.Start()
                            }
                            $HoloSpeechText.Text = $displayReply
                            $script:HoloLockedMood = $true
                        }
                    }
                    if ($null -ne $preUsbScan) {
                        Add-UsbDevicesCard -ScanResult $preUsbScan
                    }
                    foreach ($uct in $usbCopyTargets) {
                        $uTarget = "all"
                        $uDest = ""
                        $uPhotos = $false
                        foreach ($seg in ($uct -split '\|')) {
                            $sv = $seg.Trim()
                            if ($sv -match '^dest\s*=\s*(.+)$') { $uDest = $Matches[1].Trim() }
                            elseif ($sv -match '^photos\s*=\s*(true|1|yes)$') { $uPhotos = $true }
                            elseif (-not [string]::IsNullOrWhiteSpace($sv)) { $uTarget = $sv }
                        }
                        $uKind = if ($uTarget -match '^[A-Za-z]:\\?$') { "Storage" } else { "ALL" }
                        Invoke-UsbExportAsync -Kind $uKind -Target $uTarget -DeviceTitle "USB_Device" -CustomDest $uDest -PhotosOnly $uPhotos
                    }
                    foreach ($yt in $ytPickerList) {
                        Add-YouTubePickerCard -Query $yt.query -PreferredBrowser $yt.browser -AutoPlayRandom $yt.auto
                    }
                    foreach ($d in $draftList) {
                        Add-TelegramApprovalCard -DraftText $d
                    }
                    foreach ($fw in $fileWriteList) {
                        Add-FileWriteApprovalCard -FilePath $fw.path -FileContent $fw.content
                    }
                    foreach ($fc in $fileConvertList) {
                        Add-FileConvertCard -RawSpec $fc
                    }
                    foreach ($dl in $downloadList) {
                        Add-DownloadProjectCard -RawSpec $dl
                    }
                    foreach ($mg in $mediaGenList) {
                        Add-GeneratedMediaCard -MediaType $mg.type -PromptText $mg.prompt
                    }
                    if ($reqCloseAll -or -not [string]::IsNullOrWhiteSpace($reqPowerAction)) {
                        Add-SystemPowerApprovalCard -CloseAllApps $reqCloseAll -PowerAction $reqPowerAction
                    }
                } else {
                    Add-ChatMessage -Sender "Alisha" -Text $reply -IsUser $false
                    if ($null -ne $preUsbScan) {
                        Add-UsbDevicesCard -ScanResult $preUsbScan
                    }
                    if ($ChatPanel.Visibility -eq "Collapsed") {
                        if ($HologramPanel.Visibility -eq "Collapsed") {
                            $script:HologramIdleTimer.Stop()
                            $HologramPanel.Visibility = "Visible"
                            $window.UpdateLayout()
                            $wa = [System.Windows.SystemParameters]::WorkArea
                            if ($window.Top - 235 -ge $wa.Top) { $window.Top = $window.Top - 235 } else { $window.Top = $wa.Top + 10 }
                            $script:HologramAnimTimer.Start()
                        }
                        $HoloSpeechText.Text = $reply
                        $script:HoloLockedMood = $true
                    }
                }
                $StatusText.Text = "  -  Ready"
            } else {
                Add-ChatMessage -Sender "Error" -Text ("Ollama error: " + $result.error + "`nMake sure Ollama is running (`ollama serve`).") -IsUser $false
                if ($null -ne $preUsbScan) {
                    Add-UsbDevicesCard -ScanResult $preUsbScan
                }
                $StatusText.Text = "  -  Error"
            }
        } finally {
            $ps.Dispose()
            if ($null -ne $rs) {
                try { $rs.Close(); $rs.Dispose() } catch {}
            }
            $SendBtn.IsEnabled = $true
        }
    }
})

$script:TelegramContactsFile = "D:\html\floating-assistant\telegram-contacts.json"

function Update-TelegramPersonalContacts {
    $contacts = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)

    if (Test-Path -LiteralPath $script:TelegramContactsFile) {
        try {
            $saved = Get-Content -LiteralPath $script:TelegramContactsFile -Raw -Encoding UTF8 | ConvertFrom-Json
            foreach ($s in $saved) {
                if (-not [string]::IsNullOrWhiteSpace($s)) { $null = $contacts.Add($s.Trim()) }
            }
        } catch {}
    }

    try {
        $tg = Get-Process -Name "Telegram" -ErrorAction SilentlyContinue |
              Where-Object { $_.MainWindowHandle -ne [IntPtr]::Zero } |
              Select-Object -First 1
        if ($null -ne $tg) {
            $root = [System.Windows.Automation.AutomationElement]::FromHandle($tg.MainWindowHandle)
            $winLeft = $root.Current.BoundingRectangle.Left
            $listItems = $root.FindAll(
                [System.Windows.Automation.TreeScope]::Descendants,
                (New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::ControlTypeProperty, [System.Windows.Automation.ControlType]::ListItem))
            )
            foreach ($li in $listItems) {
                $rect = $li.Current.BoundingRectangle
                $relX = $rect.Left - $winLeft
                if ($relX -gt 55 -and $relX -lt 130 -and $rect.Width -gt 150) {
                    $firstLine = ($li.Current.Name -split "`r?`n")[0].Trim()
                    if ([string]::IsNullOrWhiteSpace($firstLine)) { continue }
                    if ($firstLine -match '^(Group|Channel|Bot|Saved Messages),\s*') { continue }
                    $personName = ($firstLine -split ',', 2)[0].Trim()
                    if (-not [string]::IsNullOrWhiteSpace($personName)) {
                        $null = $contacts.Add($personName)
                    }
                }
            }
        }
    } catch {}

    $sorted = @($contacts | Sort-Object)
    if ($sorted.Count -gt 0) {
        try {
            $json = ConvertTo-Json -InputObject $sorted
            [System.IO.File]::WriteAllText($script:TelegramContactsFile, $json, [System.Text.UTF8Encoding]::new($false))
        } catch {}
    }

    $prevText = $AutoNameBox.Text
    $AutoNameBox.Items.Clear()
    foreach ($c in $sorted) {
        $null = $AutoNameBox.Items.Add($c)
    }
    if (-not [string]::IsNullOrWhiteSpace($prevText)) {
        $AutoNameBox.Text = $prevText
    }
    return $sorted.Count
}

$RefreshContactsBtn.Add_Click({
    $cnt = Update-TelegramPersonalContacts
    $StatusText.Text = "  -  Loaded $cnt personal contact(s)"
    Set-HologramMood -PoseFile "pose2.png" -SpeechText ("Found " + $cnt + " personal contact(s)!") -LockMood $true
})

$script:HasPlayedMedia = $false
$script:LastSyncedTitle = ""
$script:WinRtAwait = ([System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object { $_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1 -and $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1' })[0]

function Await-WinRt {
    param($WinRtOp, [Type]$ResultType)
    $m = $script:WinRtAwait.MakeGenericMethod($ResultType)
    $t = $m.Invoke($null, @($WinRtOp))
    $t.Wait(-1) | Out-Null
    return $t.Result
}

function Sync-SystemMediaCard {
    try {
        $mgr = Await-WinRt ([Windows.Media.Control.GlobalSystemMediaTransportControlsSessionManager]::RequestAsync()) ([Windows.Media.Control.GlobalSystemMediaTransportControlsSessionManager])
        if ($null -eq $mgr) { return }
        $sess = $mgr.GetCurrentSession()
        if ($null -eq $sess) { return }
        $props = Await-WinRt ($sess.TryGetMediaPropertiesAsync()) ([Windows.Media.Control.GlobalSystemMediaTransportControlsSessionMediaProperties])
        if ($null -eq $props -or [string]::IsNullOrWhiteSpace($props.Title)) { return }

        $title = $props.Title.Trim()

        # Update live timeline progress bar & timestamps (interpolated from LastUpdatedTime when Playing, just like Chrome)
        try {
            $tl = $sess.GetTimelineProperties()
            $pb = $sess.GetPlaybackInfo()
            if ($null -ne $tl -and $tl.EndTime.TotalSeconds -gt 0) {
                $isPlaying = ($null -ne $pb -and $pb.PlaybackStatus -eq [Windows.Media.Control.GlobalSystemMediaTransportControlsSessionPlaybackStatus]::Playing)
                $extra = if ($isPlaying -and $tl.LastUpdatedTime.Year -gt 2000) {
                    [Math]::Max(0, ([DateTimeOffset]::UtcNow - $tl.LastUpdatedTime).TotalSeconds)
                } else { 0 }
                $posSec = [Math]::Max(0, [Math]::Min(($tl.Position.TotalSeconds + $extra), $tl.EndTime.TotalSeconds))
                $endSec = $tl.EndTime.TotalSeconds
                $ratio = $posSec / $endSec
                $barW = [int](218 * $ratio)
                $FloatMediaProgress.Width = $barW
                $dotMargin = [Math]::Max(0, $barW - 4)
                $FloatMediaDot.Margin = New-Object System.Windows.Thickness($dotMargin, 0, 0, 0)
                $FloatTimeCur.Text = ([TimeSpan]::FromSeconds([int]$posSec)).ToString("m\:ss")
                $FloatTimeEnd.Text = ([TimeSpan]::FromSeconds([int]$endSec)).ToString("m\:ss")
            }
        } catch {}

        if ($title -eq $script:LastSyncedTitle -and $null -ne $FloatMediaThumb.Source) { return }
        $script:LastSyncedTitle = $title

        $FloatMediaTitle.Text = $title
        $FloatMediaChannel.Text = if ([string]::IsNullOrWhiteSpace($props.Artist)) { "Playing in Windows" } else { $props.Artist.Trim() }

        $thumbLoaded = $false
        if ($null -ne $props.Thumbnail) {
            try {
                $stream = Await-WinRt ($props.Thumbnail.OpenReadAsync()) ([Windows.Storage.Streams.IRandomAccessStreamWithContentType])
                $netStream = [System.IO.WindowsRuntimeStreamExtensions]::AsStreamForRead($stream)
                $ms = New-Object System.IO.MemoryStream
                $netStream.CopyTo($ms)
                $netStream.Dispose()
                $stream.Dispose()
                if ($ms.Length -gt 0) {
                    $ms.Position = 0
                    $frame = [System.Windows.Media.Imaging.BitmapFrame]::Create($ms, [System.Windows.Media.Imaging.BitmapCreateOptions]::None, [System.Windows.Media.Imaging.BitmapCacheOption]::OnLoad)
                    $frame.Freeze()
                    $FloatMediaThumb.Source = $frame
                    $thumbLoaded = $true
                }
                $ms.Dispose()
            } catch {}
        }
        if (-not $thumbLoaded) {
            try {
                $yt = Get-YouTubeSearchResults -Query $title
                if ($yt.items -and $yt.items.Count -gt 0) {
                    $vidId = $yt.items[0].Id
                    $b = New-Object System.Windows.Media.Imaging.BitmapImage
                    $b.BeginInit()
                    $b.UriSource = [Uri]::new("https://i.ytimg.com/vi/$vidId/mqdefault.jpg")
                    $b.CacheOption = [System.Windows.Media.Imaging.BitmapCacheOption]::OnLoad
                    $b.EndInit()
                    $FloatMediaThumb.Source = $b
                }
            } catch {}
        }
    } catch {}
}

$script:DwmThumbHandle = [IntPtr]::Zero
$script:DwmSrcHwnd = [IntPtr]::Zero
$script:VideoOverlayWin = $null
$script:LiveVideoEnabled = $true
$script:VideoFullScreen = $false

function Clear-LiveVideoThumb {
    if ($script:DwmThumbHandle -ne [IntPtr]::Zero) {
        try { [DwmThumbHelper]::DwmUnregisterThumbnail($script:DwmThumbHandle) | Out-Null } catch {}
        $script:DwmThumbHandle = [IntPtr]::Zero
        $script:DwmSrcHwnd = [IntPtr]::Zero
    }
    if ($null -ne $script:VideoOverlayWin) {
        try { $script:VideoOverlayWin.Hide() } catch {}
    }
    $script:VideoFullScreen = $false
}

function Sync-LiveVideoThumb {
    if (-not $script:LiveVideoEnabled -or $FloatMediaCard.Visibility -ne "Visible") {
        Clear-LiveVideoThumb
        return
    }
    try {
        # Prefer Chrome Picture-in-Picture window; otherwise mirror Chrome YouTube window
        $isPip = $true
        $srcProc = Get-Process -Name "chrome" -ErrorAction SilentlyContinue |
                   Where-Object { $_.MainWindowHandle -ne [IntPtr]::Zero -and $_.MainWindowTitle -match 'Picture.in.picture' } |
                   Select-Object -First 1
        if ($null -eq $srcProc) {
            $isPip = $false
            $srcProc = Get-Process -Name "chrome" -ErrorAction SilentlyContinue |
                       Where-Object { $_.MainWindowHandle -ne [IntPtr]::Zero -and $_.MainWindowTitle -match 'YouTube' -and (-not [Win32WindowHelper]::IsIconic($_.MainWindowHandle)) } |
                       Select-Object -First 1
        }
        if ($null -eq $srcProc) {
            Clear-LiveVideoThumb
            return
        }

        if ($null -eq $script:VideoOverlayWin) {
            $script:VideoOverlayWin = New-Object System.Windows.Window
            $script:VideoOverlayWin.WindowStyle = "None"
            $script:VideoOverlayWin.AllowsTransparency = $false
            $script:VideoOverlayWin.Topmost = $true
            $script:VideoOverlayWin.ShowInTaskbar = $false
            $script:VideoOverlayWin.ResizeMode = "NoResize"
            $script:VideoOverlayWin.Background = [System.Windows.Media.Brushes]::Black
            $script:VideoOverlayWin.Cursor = "Hand"
            $script:VideoOverlayWin.Add_MouseLeftButtonUp({
                $script:VideoFullScreen = -not $script:VideoFullScreen
                Sync-LiveVideoThumb
            })
            $script:VideoOverlayWin.Add_KeyDown({
                param($s, $e)
                if ($e.Key -eq "Escape" -and $script:VideoFullScreen) {
                    $script:VideoFullScreen = $false
                    Sync-LiveVideoThumb
                }
            })
        }

        if ($script:VideoFullScreen) {
            $script:VideoOverlayWin.Left = 0
            $script:VideoOverlayWin.Top  = 0
            $script:VideoOverlayWin.Width  = [System.Windows.SystemParameters]::PrimaryScreenWidth
            $script:VideoOverlayWin.Height = [System.Windows.SystemParameters]::PrimaryScreenHeight
        } else {
            $ptScreen = $FloatMediaThumbBorder.PointToScreen([System.Windows.Point]::new(0, 0))
            $srcInfo = [System.Windows.PresentationSource]::FromVisual($window)
            $dpiX = if ($srcInfo) { $srcInfo.CompositionTarget.TransformFromDevice.M11 } else { 1.0 }
            $dpiY = if ($srcInfo) { $srcInfo.CompositionTarget.TransformFromDevice.M22 } else { 1.0 }

            $script:VideoOverlayWin.Left = $ptScreen.X * $dpiX
            $script:VideoOverlayWin.Top  = $ptScreen.Y * $dpiY
            $script:VideoOverlayWin.Width  = $FloatMediaThumbBorder.ActualWidth
            $script:VideoOverlayWin.Height = $FloatMediaThumbBorder.ActualHeight
        }

        if (-not $script:VideoOverlayWin.IsVisible) {
            $script:VideoOverlayWin.Show()
        }
        if ($script:VideoFullScreen) { $script:VideoOverlayWin.Focus() | Out-Null }

        $destSource = [System.Windows.PresentationSource]::FromVisual($script:VideoOverlayWin)
        if ($null -eq $destSource) { return }
        $destHwnd = $destSource.Handle

        if ($script:DwmSrcHwnd -ne $srcProc.MainWindowHandle) {
            if ($script:DwmThumbHandle -ne [IntPtr]::Zero) {
                try { [DwmThumbHelper]::DwmUnregisterThumbnail($script:DwmThumbHandle) | Out-Null } catch {}
                $script:DwmThumbHandle = [IntPtr]::Zero
            }
            $th = [IntPtr]::Zero
            $hr = [DwmThumbHelper]::DwmRegisterThumbnail($destHwnd, $srcProc.MainWindowHandle, [ref]$th)
            if ($hr -eq 0 -and $th -ne [IntPtr]::Zero) {
                $script:DwmThumbHandle = $th
                $script:DwmSrcHwnd = $srcProc.MainWindowHandle
            }
        }
        if ($script:DwmThumbHandle -ne [IntPtr]::Zero) {
            $dpi = $destSource.CompositionTarget.TransformToDevice
            $wPx = [int]($script:VideoOverlayWin.Width * $dpi.M11)
            $hPx = [int]($script:VideoOverlayWin.Height * $dpi.M22)

            $props = New-Object DwmThumbHelper+DWM_THUMBNAIL_PROPERTIES
            $props.dwFlags = 0x1 -bor 0x4 -bor 0x8 -bor 0x10
            $props.rcDestination = New-Object DwmThumbHelper+RECT
            $props.rcDestination.Left = 0; $props.rcDestination.Top = 0
            $props.rcDestination.Right = $wPx; $props.rcDestination.Bottom = $hPx
            if (-not $isPip) {
                $srcRect = New-Object DwmThumbHelper+RECT
                [DwmThumbHelper]::GetWindowRect($srcProc.MainWindowHandle, [ref]$srcRect) | Out-Null
                $sw = [Math]::Max(800, $srcRect.Right - $srcRect.Left)
                $sh = [Math]::Max(600, $srcRect.Bottom - $srcRect.Top)
                $props.dwFlags = $props.dwFlags -bor 0x2
                $props.rcSource = New-Object DwmThumbHelper+RECT
                $props.rcSource.Left   = [int]($sw * 0.102)
                $props.rcSource.Top    = [int]($sh * 0.215)
                $props.rcSource.Right  = [int]($sw * 0.602)
                $props.rcSource.Bottom = [int]($sh * 0.890)
            }
            $props.opacity = 255
            $props.fVisible = $true
            $props.fSourceClientAreaOnly = $true
            [DwmThumbHelper]::DwmUpdateThumbnailProperties($script:DwmThumbHandle, [ref]$props) | Out-Null
        }
    } catch {}
}

$FloatFullScrBtn.Add_Click({
    $script:LiveVideoEnabled = $true
    $script:VideoFullScreen = -not $script:VideoFullScreen
    Sync-LiveVideoThumb
})

$FloatLiveVdoBtn.Add_Click({
    $script:LiveVideoEnabled = -not $script:LiveVideoEnabled
    if ($script:LiveVideoEnabled) {
        $FloatLiveVdoBtn.Foreground = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#38BDF8")
        # If Chrome is minimized, restore it without stealing focus so DWM streams live 60fps video
        $ch = Get-Process -Name "chrome" -ErrorAction SilentlyContinue |
              Where-Object { $_.MainWindowHandle -ne [IntPtr]::Zero -and $_.MainWindowTitle -match 'YouTube' } |
              Select-Object -First 1
        if ($null -ne $ch -and [Win32WindowHelper]::IsIconic($ch.MainWindowHandle)) {
            [Win32WindowHelper]::ShowWindow($ch.MainWindowHandle, 4) | Out-Null
            Start-Sleep -Milliseconds 150
        }
        Sync-LiveVideoThumb
    } else {
        $FloatLiveVdoBtn.Foreground = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#71717A")
        Clear-LiveVideoThumb
    }
})

$script:MediaThumbCleared = $true
$script:MediaSyncTimer = New-Object System.Windows.Threading.DispatcherTimer
$script:MediaSyncTimer.Interval = [TimeSpan]::FromMilliseconds(2000)
$script:MediaSyncTimer.Add_Tick({
    if ($FloatMediaCard.Visibility -eq "Visible") {
        $script:MediaThumbCleared = $false
        Sync-SystemMediaCard
        Sync-LiveVideoThumb
    } elseif (-not $script:MediaThumbCleared) {
        $script:MediaThumbCleared = $true
        Clear-LiveVideoThumb
    }
})
$script:MediaSyncTimer.Start()

$FloatingMediaToggleBtn.Add_MouseLeftButtonUp({
    if ($FloatMediaCard.Visibility -eq "Collapsed") {
        $QuickBar.Visibility = "Collapsed"
        $AutoReplyPanel.Visibility = "Collapsed"
        $FloatMediaCard.Visibility = "Visible"
        Sync-SystemMediaCard
        $window.UpdateLayout()
        $wa = [System.Windows.SystemParameters]::WorkArea
        if ($window.Left + $window.ActualWidth -gt $wa.Right) {
            $window.Left = [Math]::Max($wa.Left, $wa.Right - $window.ActualWidth - 8)
        }
    } else {
        Clear-LiveVideoThumb
        $FloatMediaCard.Visibility = "Collapsed"
    }
})
$FloatMediaCloseBtn.Add_Click({
    Clear-LiveVideoThumb
    $FloatMediaCard.Visibility = "Collapsed"
})
$FloatPlayBtn.Add_Click({ Invoke-MediaControl -Action "playpause" })
$FloatVolDnBtn.Add_Click({ Invoke-MediaControl -Action "voldown"; Invoke-MediaControl -Action "voldown" })
$FloatVolUpBtn.Add_Click({ Invoke-MediaControl -Action "volup"; Invoke-MediaControl -Action "volup" })
$FloatMuteBtn.Add_Click({ Invoke-MediaControl -Action "mute" })
$FloatPrevBtn.Add_Click({
    if ($script:YouTubePlaylist.Count -gt 1) {
        $script:YouTubePlaylistIdx = ($script:YouTubePlaylistIdx - 1 + $script:YouTubePlaylist.Count) % $script:YouTubePlaylist.Count
        $nxt = $script:YouTubePlaylist[$script:YouTubePlaylistIdx]
        $FloatMediaTitle.Text = $nxt.Title
        $FloatMediaChannel.Text = if ([string]::IsNullOrWhiteSpace($nxt.Channel)) { "YouTube" } else { $nxt.Channel }
        try {
            $fb = New-Object System.Windows.Media.Imaging.BitmapImage; $fb.BeginInit()
            $fb.UriSource = [Uri]::new("https://i.ytimg.com/vi/$($nxt.Id)/mqdefault.jpg")
            $fb.CacheOption = [System.Windows.Media.BitmapCacheOption]::OnLoad; $fb.EndInit()
            $FloatMediaThumb.Source = $fb
        } catch {}
        $null = Start-RequestedUrl -RawSpec ("https://www.youtube.com/watch?v=" + $nxt.Id) -PreferredBrowser $script:YouTubeBrowser
    } else {
        Invoke-MediaControl -Action "prev"
    }
})
$FloatNextBtn.Add_Click({
    if ($script:YouTubePlaylist.Count -gt 1) {
        $script:YouTubePlaylistIdx = ($script:YouTubePlaylistIdx + 1) % $script:YouTubePlaylist.Count
        $nxt = $script:YouTubePlaylist[$script:YouTubePlaylistIdx]
        $FloatMediaTitle.Text = $nxt.Title
        $FloatMediaChannel.Text = if ([string]::IsNullOrWhiteSpace($nxt.Channel)) { "YouTube" } else { $nxt.Channel }
        try {
            $fb = New-Object System.Windows.Media.Imaging.BitmapImage; $fb.BeginInit()
            $fb.UriSource = [Uri]::new("https://i.ytimg.com/vi/$($nxt.Id)/mqdefault.jpg")
            $fb.CacheOption = [System.Windows.Media.BitmapCacheOption]::OnLoad; $fb.EndInit()
            $FloatMediaThumb.Source = $fb
        } catch {}
        $null = Start-RequestedUrl -RawSpec ("https://www.youtube.com/watch?v=" + $nxt.Id) -PreferredBrowser $script:YouTubeBrowser
    } else {
        Invoke-MediaControl -Action "next"
    }
})

$AutoReplyToggleBtn.Add_MouseLeftButtonUp({
    if ($AutoReplyPanel.Visibility -eq "Collapsed") {
        $QuickBar.Visibility = "Collapsed"
        $AutoReplyPanel.Visibility = "Visible"
        $null = Update-TelegramPersonalContacts
        $window.UpdateLayout()
        $wa = [System.Windows.SystemParameters]::WorkArea
        if ($window.Left + $window.ActualWidth -gt $wa.Right) {
            $window.Left = [Math]::Max($wa.Left, $wa.Right - $window.ActualWidth - 8)
        }
        Set-HologramMood -PoseFile "pose2.png" -SpeechText "Select a contact & type message!" -LockMood $true
        $AutoNameBox.Focus()
    } else {
        $AutoReplyPanel.Visibility = "Collapsed"
        $script:HoloLockedMood = $false
    }
})

$AutoSendBtn.Add_Click({
    $appChoice = ($AutoAppCombo.SelectedItem.Content).ToString()
    $toName = $AutoNameBox.Text.Trim()
    $msgTxt = $AutoMsgBox.Text.Trim()
    if ([string]::IsNullOrWhiteSpace($msgTxt)) { return }

    if (-not [string]::IsNullOrWhiteSpace($toName) -and -not $AutoNameBox.Items.Contains($toName)) {
        $null = $AutoNameBox.Items.Add($toName)
        $allNames = @($AutoNameBox.Items | ForEach-Object { $_.ToString() } | Sort-Object -Unique)
        try {
            [System.IO.File]::WriteAllText($script:TelegramContactsFile, (ConvertTo-Json -InputObject $allNames), [System.Text.UTF8Encoding]::new($false))
        } catch {}
    }

    $res = Send-AutoReplyToApp -AppName $appChoice -Recipient $toName -MessageText $msgTxt
    if ($res.ok) {
        $AutoMsgBox.Clear()
        $targetLbl = if ([string]::IsNullOrWhiteSpace($toName)) { $appChoice } else { "$toName ($appChoice)" }
        $StatusText.Text = "  -  Auto-sent to $targetLbl!"
        Set-HologramMood -PoseFile "pose3.png" -SpeechText ("Sent to " + $targetLbl + "!") -LockMood $true
        Add-ChatMessage -Sender "Alisha" -Text ("Auto-sent to " + $targetLbl + ": " + $msgTxt) -IsUser $false
    } else {
        $StatusText.Text = "  -  " + $res.reason
        Set-HologramMood -PoseFile "pose5.png" -SpeechText $res.reason -LockMood $true
    }
})

$AutoMsgBox.Add_KeyDown({
    param($s, $e)
    if ($e.Key -eq "Return") {
        $e.Handled = $true
        $AutoSendBtn.RaiseEvent((New-Object System.Windows.RoutedEventArgs([System.Windows.Controls.Primitives.ButtonBase]::ClickEvent)))
    }
})

$QuickBarToggleBtn.Add_MouseLeftButtonUp({
    if ($QuickBar.Visibility -eq "Collapsed") {
        $QuickBar.Visibility = "Visible"
        $window.UpdateLayout()
        $wa = [System.Windows.SystemParameters]::WorkArea
        if ($window.Left + $window.ActualWidth -gt $wa.Right) {
            $window.Left = [Math]::Max($wa.Left, $wa.Right - $window.ActualWidth - 8)
        }
        Set-HologramMood -PoseFile "pose1.png" -SpeechText "Yes? Type your command!" -LockMood $true
        $QuickInputBox.Focus()
    } else {
        $QuickBar.Visibility = "Collapsed"
        $script:HoloLockedMood = $false
        $script:HoloIsDancing = $false
    }
})

$QuickInputBox.Add_GotFocus({
    Set-HologramMood -PoseFile "pose1.png" -SpeechText "Ready for your command!" -LockMood $true
})

$QuickSendBtn.Add_Click({
    $txt = $QuickInputBox.Text.Trim()
    $QuickInputBox.Clear()
    if (-not [string]::IsNullOrWhiteSpace($txt)) {
        $HoloSpeechText.Text = "Thinking..."
        Send-UserCommand -UserText $txt
    }
})

$QuickInputBox.Add_KeyDown({
    param($s, $e)
    Handle-PasteAttach -KeyEventArgs $e
    if ($e.Handled) { return }
    if ($e.Key -eq "Return") {
        $e.Handled = $true
        $txt = $QuickInputBox.Text.Trim()
        $QuickInputBox.Clear()
        if (-not [string]::IsNullOrWhiteSpace($txt)) {
            $HoloSpeechText.Text = "Thinking..."
            Send-UserCommand -UserText $txt
        }
    }
})

$QuickMicBtn.Add_Click({ Start-VoiceCommand })

$SendBtn.Add_Click({
    $txt = $InputBox.Text.Trim()
    $InputBox.Clear()
    Send-UserCommand -UserText $txt
})

$InputBox.Add_KeyDown({
    param($s, $e)
    Handle-PasteAttach -KeyEventArgs $e
    if ($e.Handled) { return }
    if ($e.Key -eq "Return") {
        $e.Handled = $true
        $txt = $InputBox.Text.Trim()
        $InputBox.Clear()
        Send-UserCommand -UserText $txt
    }
})

# --- Voice Recognition (Windows System.Speech) ---
$script:Recognizer = $null
$script:IsListening = $false

function Start-VoiceCommand {
    if ($ChatPanel.Visibility -eq "Collapsed") {
        Toggle-ChatPanel
    }
    if ($script:IsListening) {
        if ($script:Recognizer -ne $null) {
            $script:Recognizer.RecognizeAsyncCancel()
        }
        $script:IsListening = $false
        $MicBtn.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#27272A")
        $StatusText.Text = "  -  Ready"
        return
    }

    try {
        if ($script:Recognizer -eq $null) {
            $script:Recognizer = New-Object System.Speech.Recognition.SpeechRecognitionEngine
            $script:Recognizer.SetInputToDefaultAudioDevice()
            $script:Recognizer.LoadGrammar((New-Object System.Speech.Recognition.DictationGrammar))

            $script:Recognizer.Add_SpeechRecognized({
                param($s, $e)
                $heard = $e.Result.Text
                $window.Dispatcher.Invoke([Action]{
                    $script:IsListening = $false
                    $MicBtn.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#27272A")
                    if (-not [string]::IsNullOrWhiteSpace($heard)) {
                        Send-UserCommand -UserText $heard
                    } else {
                        $StatusText.Text = "  -  Didn't catch that"
                    }
                })
            })

            $script:Recognizer.Add_RecognizeCompleted({
                param($s, $e)
                $window.Dispatcher.Invoke([Action]{
                    if ($script:IsListening) {
                        $script:IsListening = $false
                        $MicBtn.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#27272A")
                        if ($StatusText.Text -eq "  -  Listening...") {
                            $StatusText.Text = "  -  Ready"
                        }
                    }
                })
            })
        }

        $script:IsListening = $true
        $MicBtn.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#DC2626")
        $StatusText.Text = "  -  Listening..."
        $script:Recognizer.RecognizeAsync([System.Speech.Recognition.RecognizeMode]::Single)
    } catch {
        $script:IsListening = $false
        $MicBtn.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString("#27272A")
        $StatusText.Text = "  -  Mic unavailable"
        Add-ChatMessage -Sender "System" -Text ("Voice input error: " + $_.Exception.Message) -IsUser $false
    }
}

$MicBtn.Add_Click({ Start-VoiceCommand })
$MenuVoice.Add_Click({ Start-VoiceCommand })

# --- Zero-CPU Real-Time USB Plug-In Detection (WM_DEVICECHANGE) ---
$script:KnownUsbSignatures = $null
$script:UsbWatcherBusy = $false

function Start-UsbHotplugCheck {
    param([bool]$InitialBaseline = $false)
    if ($script:UsbWatcherBusy) { return }
    $script:UsbWatcherBusy = $true

    $rs = [runspacefactory]::CreateRunspace()
    $rs.ApartmentState = "STA"
    $rs.Open()

    $ps = [PowerShell]::Create()
    $ps.Runspace = $rs
    $null = $ps.AddScript($script:UsbCoreScript + "`nGet-ConnectedUsbDevicesData -DeepRead `$false -TargetFilter 'all'")
    $h = $ps.BeginInvoke()

    $t = New-Object System.Windows.Threading.DispatcherTimer
    $t.Interval = [TimeSpan]::FromMilliseconds(180)
    $t.Add_Tick({
        if ($h.IsCompleted) {
            $t.Stop()
            try {
                $res = $ps.EndInvoke($h) | Select-Object -Last 1
                if ($null -ne $res -and $res.Ok) {
                    $curIds = @($res.Devices | ForEach-Object { $_.Id })
                    if ($InitialBaseline -or $null -eq $script:KnownUsbSignatures) {
                        $script:KnownUsbSignatures = $curIds
                    } else {
                        $addedDevs = @($res.Devices | Where-Object { $script:KnownUsbSignatures -notcontains $_.Id })
                        $script:KnownUsbSignatures = $curIds
                        if ($addedDevs.Count -gt 0) {
                            $firstDev = $addedDevs[0]
                            $alertTxt = "USB plugged in: " + $firstDev.Title + "! Click 'USB Data' or ask me to read all data."
                            $StatusText.Text = "  -  USB Connected: " + $firstDev.Title
                            if ($ChatPanel.Visibility -eq "Visible") {
                                Add-UsbDevicesCard -ScanResult ([PSCustomObject]@{ Ok = $true; Devices = $addedDevs })
                            } else {
                                if (-not $script:HologramDisabledByUser -and $HologramPanel.Visibility -eq "Collapsed") {
                                    $script:HologramIdleTimer.Stop()
                                    $HologramPanel.Visibility = "Visible"
                                    $window.UpdateLayout()
                                    Clamp-WindowToScreen
                                    $script:HologramAnimTimer.Start()
                                }
                                Set-HologramMood -PoseFile "pose1.png" -SpeechText $alertTxt -LockMood $true
                            }
                        }
                    }
                }
            } finally {
                $ps.Dispose()
                try { $rs.Close(); $rs.Dispose() } catch {}
                $script:UsbWatcherBusy = $false
            }
        }
    }.GetNewClosure())
    $t.Start()
}

$script:UsbArrivalDebounce = New-Object System.Windows.Threading.DispatcherTimer
$script:UsbArrivalDebounce.Interval = [TimeSpan]::FromMilliseconds(1800)
$script:UsbArrivalDebounce.Add_Tick({
    $script:UsbArrivalDebounce.Stop()
    Start-UsbHotplugCheck -InitialBaseline $false
})

$window.Add_SourceInitialized({
    Start-UsbHotplugCheck -InitialBaseline $true
    try {
        $hwnd = (New-Object System.Windows.Interop.WindowInteropHelper($window)).Handle
        $src = [System.Windows.Interop.HwndSource]::FromHwnd($hwnd)
        if ($null -ne $src) {
            $src.AddHook([System.Windows.Interop.HwndSourceHook]{
                param([IntPtr]$hwnd, [int]$msg, [IntPtr]$wParam, [IntPtr]$lParam, [ref]$handled)
                if ($msg -eq 0x0219) { # WM_DEVICECHANGE
                    $wp = $wParam.ToInt64()
                    # DBT_DEVICEARRIVAL (0x8000), DBT_DEVICEREMOVECOMPLETE (0x8004), DBT_DEVNODES_CHANGED (0x0007)
                    if ($wp -eq 0x8000 -or $wp -eq 0x8004 -or $wp -eq 0x0007) {
                        $script:UsbArrivalDebounce.Stop()
                        $script:UsbArrivalDebounce.Start()
                    }
                }
                return [IntPtr]::Zero
            })
        }
    } catch {}
})

$window.Add_Closed({
    if ($script:Recognizer -ne $null) {
        $script:Recognizer.Dispose()
    }
})

$null = $window.ShowDialog()
