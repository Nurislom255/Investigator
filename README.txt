INVESTIGATOR  v2.2.0
Checks a laptop before you buy or sell it: health (pass / warn / fail) and,
if you want, whether it meets the specs you need.
Portable: nothing is installed. Runs on Windows 10 and 11.

HOW TO USE
1. Unzip this folder onto a USB stick (or the laptop's desktop). Do not run it
   from inside the zip. If you downloaded the zip: right-click it > Properties >
   tick "Unblock" > OK, before unzipping.
2. Plug in the laptop's own charger. Turn on Performance / Turbo mode in the maker's
   app (Omen Gaming Hub, Lenovo Vantage, Armoury Crate, MSI Center).
3. Double-click Investigator.exe and click Yes on the admin prompt.
   If you cannot (no administrator password), it can still run: SSD wear, Secure Boot
   and TPM then show as "not readable".
   If Windows shows "Windows protected your PC": click More info > Run anyway.
4. Pick what the laptop is for (study, teacher, creator, three gamer levels, or just
   health). This fills in target numbers, which you can change. Pick a test length
   and press Start. Tabs appear while it tests, with live charts.
5. The results open in the same window: Overview, Graphics, Processor, Memory,
   Storage, Battery, Display, Security, Hands-on tests, Checklist, Targets.
   Do the hands-on tests (screen, keyboard, touchpad, webcam, mic, speakers, USB)
   and the checklist there. You can change the targets at any time.
6. Press Save to keep your answers (saved in the Results folder). Export copy
   saves a file you can send to someone; it opens in any browser or in Investigator.

Investigator.exe needs the Microsoft Edge WebView2 Runtime, which Windows 11
already has. If the window cannot open, it offers Start-Investigator.cmd instead,
which runs the same checks in a console and opens the results in the browser.

WORKS WITH
- Graphics: NVIDIA GeForce GTX 16, RTX 20 (incl. SUPER), 30, 40 and 50 laptop GPUs (checked
  against the chip's hardware ID), AMD Radeon RX 5000M-7000M/S, Intel Arc A-series, and strong
  built-in graphics (Radeon 780M/890M/8060S). AMD and Intel cards are read the way Task Manager
  reads them (load, clock, temperature); their power limit in watts is not available.
- Processors: Intel 10th-14th gen, Core Ultra 100/200/300, Ryzen 4000-9000, Ryzen 200, Ryzen AI
  300 and Ryzen AI Max.
- Makers: Lenovo (Legion/LOQ mode is read), ASUS ROG/TUF (Armoury Crate mode, GPU Eco and MUX are
  read), MSI, HP Omen/Victus, Acer, Dell/Alienware, Gigabyte, Razer and white-label laptops.
- Several NVMe drives, Intel RAID, high refresh panels (also with NVIDIA DSR turned on), MUX switch
  and Advanced Optimus (shows which GPU drives the screen).

HEALTH AND TARGETS ARE SEPARATE
- Health score: is anything worn, broken, overheating or locked? Same for everyone.
- Targets met: does it have the specs you need? A 256 GB SSD is "below target"
  for a gamer, not a fault.

LIMITS
- The CPU's own temperature sensor needs a kernel driver, which this app does not
  install. Cooling is judged by whether the CPU slows down. Type the temperature
  from the maker's app into the Processor tab.
- The graphics stress test checks the GPU really reached full load. If not, the
  graphics results are marked failed instead of showing misleading numbers.
- M.2 slot count is only shown when the BIOS lists it.
- Charger wattage is not reported by Windows; read the label on the brick.
- Antivirus may flag lqc-helper.exe because it is new and unsigned. Its source
  code is in the source folder.

FILES
Investigator.exe            start here
Start-Investigator.cmd      console version (same checks)
app\Investigator.ps1         the checks (PowerShell, readable)
app\lqc-helper.exe           stress tests, SSD and battery data (C, source included)
app\ui.html                  the app screens and the results page
app\bin\                     WebView2 libraries from Microsoft
source\                      source code
Results\                     your saved results

IF INVESTIGATOR.EXE DOES NOT OPEN
1. Extract the zip first (right-click > Extract All). Do not run it from inside the zip.
2. If a blue "Windows protected your PC" box appears, click "More info" then "Run anyway".
3. Click Yes on the administrator prompt.
4. If it shows an error, send the file %TEMP%\Investigator-error.txt.
5. Fallback: run Start-Investigator.cmd (console version, same tests).
6. If a check says lqc-helper.exe is missing, antivirus removed it: restore it from
   quarantine (or unzip again) and run again.
