# Investigator

Check your laptop specs when you are buying a second hand laptop. Investigator is a portable Windows app that checks a laptop before you buy or sell it: hardware **health** (pass / warn / fail) and, if you want, whether it meets the **specs you need** (targets for study, creator, gamer and more). Nothing is installed. Runs on Windows 10 and 11.

![Investigator start screen](docs/app-start-screen.png)

## Download

**[Download Investigator-v2.2.0.zip](https://github.com/Nurislom255/Investigator/raw/main/download/Investigator-v2.2.0.zip)** (no GitHub account needed)

1. Right-click the zip > **Properties** > tick **Unblock** > OK.
2. Unzip it (to the desktop or a USB stick). Do not run it from inside the zip.
3. Plug in the laptop's charger, then double-click `Investigator.exe` and click **Yes** on the admin prompt.
   If Windows says "Windows protected your PC", click **More info > Run anyway** (the app is not code-signed).

Full instructions are in [README.txt](README.txt), which also ships inside the zip.

## What it checks

Graphics (real load, clocks, power limit, fake-GPU detection), processor (sustained clocks, throttling, per-core), memory bandwidth, SSD wear and speed, battery wear, display, security (Secure Boot, TPM, BIOS lock), plus in-app hands-on tests (screen, keyboard, touchpad, webcam, mic, speakers, USB) and a buyer's checklist. Results can be saved or exported as a single HTML file that opens in any browser.

## Source layout

| Path | What it is |
|---|---|
| `host/Investigator.cs` | Window host (C# WinForms + WebView2) |
| `app/ui.html` | The whole UI and the results page |
| `app/Investigator.ps1` | Test engine (PowerShell) |
| `lqc-helper.c` | Native helper for CPU, memory, GPU, disk, battery and display tests |
| `Start-Investigator.cmd` | Console fallback if the window cannot open |
| `test-mocks/` | Simulated laptop profiles used to test the engine and UI without real hardware |

## Building

- Host: `mcs -target:winexe -platform:x64 -win32icon:host/icon.ico` with references to `System.Windows.Forms`, `System.Drawing`, `System.Web.Extensions` and the WebView2 DLLs (`Microsoft.Web.WebView2.Core.dll`, `Microsoft.Web.WebView2.WinForms.dll`, `WebView2Loader.dll`) placed in `app/bin`.
- Helper: `x86_64-w64-mingw32-gcc -O2 -s lqc-helper.c -o app/lqc-helper.exe -lsetupapi -ld3d11 -ldxgi -lshell32`.

## License

MIT, see [LICENSE](LICENSE).
