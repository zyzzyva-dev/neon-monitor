# Neon Monitor

**A neon-style system monitor for Windows 10/11: a desktop widget that needs no installation.**

[Русская версия](README.md) · Status: **beta (v0.9.1)**

One file, `NeonMonitor.bat`. Double-click it and a widget with CPU, memory, GPU, disk and network readings appears on your desktop. It uses only what Windows already has (PowerShell 5.1 and WPF): no installer, no third-party libraries, no background services.

> **Honest status.** Most of the code was written and checked without running Windows (static checks), plus hands-on testing by the author on a single PC (Windows 11, Ryzen 5 7500F, GeForce RTX 2060 Super). Other hardware may behave differently. If something breaks, please attach `error.log` (see [Reporting problems](#reporting-problems)). The interface is in Russian.


https://github.com/user-attachments/assets/46b321e9-cc33-4d23-8f25-59ad77727f75


<img width="211" height="860" alt="widget" src="https://github.com/user-attachments/assets/f03636a7-6d7d-4552-8cb1-939ccf5071e7" />
<img width="285" height="41" alt="compact" src="https://github.com/user-attachments/assets/e6806bae-ad25-4791-8ef4-7e1610528e63" />
![Uploading widget.png…]()




## Features

- **Widget blocks:** CPU (load, clock, temperature), CPU graph, per-thread load, RAM, GPU, disks, disk activity, network (speed, daily traffic, IP), ping and packet loss, connection quality, disk health, top programs by memory and CPU, system info, uptime and battery. Every block can be hidden and reordered.
- Lives on the desktop (not above other windows) or stays on top; compact mode on double-click; themes `neon`, `matrix`, `sunset`, `ice` plus a custom colour; opacity, size, custom title.
- Alerts for high CPU/RAM/GPU load and low disk space; reminders (e.g. a 20-minute eye-rest cycle); shutdown timer; quick actions.
- Desktop decoration: falling snow (settles on windows, shakes off when you shake a window) or leaves.
- **Internet menu:** "where is the problem" diagnostics, speed test, picking a fast DNS and restoring the default, DNS cache flush, network reset.
- **PC diagnostics menu:** "why is my PC slow", disk health (S.M.A.R.T., temperature, wear), "who is using the internet", "who is on my Wi-Fi", one-click CPU temperature sensor.
- **Separate tools** (next to the widget): `NeonEditor.bat` (appearance and settings editor) and `NeonTools.bat` (temp-file cleanup and startup manager).

## Install

1. Download `NeonMonitor-v0.9.1.zip` from [Releases](../../releases) and unpack it.
2. Keep `NeonMonitor.bat`, `NeonEditor.bat` and `NeonTools.bat` in one folder.
3. Double-click `NeonMonitor.bat`. Administrator rights are not needed for normal use.

The file is unsigned, so SmartScreen may warn: "More info" → "Run anyway" (or right-click → Properties → Unblock). All code is readable in `src/`. Checksums are in `SHA256SUMS.txt` on the release page.

## CPU temperature

Windows does not expose CPU temperature to ordinary programs; every monitor reads it through a driver. The widget can set this up for you: **menu → Diagnostics → "Включить датчик температуры..."** (Enable the temperature sensor). After you confirm, it:

- downloads [LibreHardwareMonitor](https://github.com/LibreHardwareMonitor/LibreHardwareMonitor/releases) from its official GitHub page into `C:\Program Files\NeonMonitor\sensor`;
- installs the [PawnIO](https://github.com/namazso/PawnIO.Setup/releases) driver if it is missing (only if the installer has a valid digital signature);
- runs the sensor minimised in the tray together with the widget; the widget reads its data locally at `127.0.0.1:8085`.

Requires the "administrator rights" mode (below). Remove it with "Убрать датчик температуры...". PawnIO stays installed; remove it in Windows Settings → Apps. Tested on one PC only.

## Administrator mode

Menu "Права администратора" → "Дать права администратора навсегда...": copies the three files to `C:\Program Files\NeonMonitor` (locked against writes by normal programs) and creates a scheduled task `NeonMonitorAdmin` that starts the widget elevated at logon. Undo with "Убрать права администратора...". After updating the widget, choose "Обновить копию и права администратора..." once, otherwise the old copy keeps starting.

## What it does to your system

- Data lives in `%APPDATA%\NeonMonitor`. The code does not send data anywhere; network access is: ping to `1.1.1.1` / `77.88.8.8` (while the ping or connection-quality block is shown), the speed test (only on request), GitHub (only when installing the sensor), and a ping/ARP scan of your own subnet (only on request).
- Changes made only after confirmation: Startup shortcut, scheduled task and `Program Files` copy, adapter DNS servers, `netsh winsock reset` / `netsh int ip reset`, shutdown timer and power actions, sensor and driver.

## Reporting problems

Open an [issue](../../issues/new/choose) with your Windows version, CPU/GPU model, what you did, and `%APPDATA%\NeonMonitor\error.log` (menu "Быстрые действия" → "Журнал ошибок виджета"). For temperature problems also paste the text of "Датчик температуры процессора" (Ctrl+C works in that window).

## Building from source

```
python tools/build.py     # builds dist/*.bat (CRLF)
python tools/check.py     # static checks, no Windows needed
```

See [docs/architecture.md](docs/architecture.md). The checks do not replace running the result on Windows.

## Credits and licences

LibreHardwareMonitor and PawnIO are not part of this repository and are not redistributed: the widget downloads them from their official pages after your consent, and they have their own licences. The project was built with Claude (Anthropic) in a chat dialogue.

Licence: [MIT](LICENSE).
