# eGPU Replug

**Turn your external GPU back on without reaching behind the desk.** A Windows 11 utility for Thunderbolt / USB4 enclosures that stay plugged in after you safely eject and power off the card.

[简体中文](README.zh-CN.md) · [Download ZIP](https://github.com/dyxiguajun/egpu-replug/archive/refs/heads/main.zip) · [Report a setup](https://github.com/dyxiguajun/egpu-replug/issues/new) · [MIT](LICENSE)

Windows can remember an ejected GPU but stop looking for it after its power returns. Replug asks Windows to look again. It targets the external PCIe path, **not a particular GPU model**. No installation, vendor utility or background service is needed.

## Quick start

1. **First use:** connect the enclosure normally and let Windows recognize your GPU at least once. Keep using the same cable path and host port. Download and extract the whole ZIP.
2. **Check:** double-click **`Check.cmd`**. It reads device state without administrator rights or hardware changes. Check that the right external GPU is listed. A working card should say `Started`.
3. **When you want the GPU back:** turn on the enclosure and card, save your work, close GPU apps and stop external drive I/O. Double-click **`Replug.cmd`**, accept the Windows elevation prompt and choose the GPU if asked.
4. Type **`ON`** for a hardware scan and, if necessary, one verified slot restart. Press Enter instead to cancel. If the GPU starts, you're done.
5. **Optional:** if the slot restart did not work, Replug may offer a USB4 device router. Type **`ROUTER` only if you can identify it as your dedicated GPU enclosure**. If unsure, press Enter. This is a model/topology match, not proof. Other devices or displays could disconnect.

> This is a **reconnect** tool, not an eject tool. Use Windows' safe removal feature before turning off power. Never cut power to an active card. Have a usable laptop screen or other independent display available.

## What it checks

| Windows state | Action |
| --- | --- |
| Started | No reset. Windows PnP reports a running device, not a successful CUDA/graphics workload. |
| Present, driver not ready | Wait for the driver. No reset for Code 43 or other active errors. |
| Ejected (Code 47) | Verify the only child is the ejected GPU. |
| Disconnected (typically Code 45) | Match Windows' historical record to the current, empty downstream slot. |
| Shared slot, unknown path or ambiguous hardware | Stop instead of guessing. |

Replug uses `pnputil.exe` XML, PCI display class and `DEVPKEY_PciDevice_IsTunneledDevice` to exclude internal GPUs. It checks parent IDs, PCI location paths, switch types and parent serial when recorded. The optional router step requires an isolated switch, one matching USB4 leaf, a consistent parent and separate confirmation. **It never requests a host controller, root port or upstream dock reset**, removes drivers, forces removal, or schedules a reboot. Hardware can still be disrupted. A software restart is not equivalent to physically replugging every enclosure.

## Compatibility and limits

- **Target:** recent Windows 11 with Windows PowerShell 5.1 and PnPUtil XML support (use Windows 11 24H2 or newer). The launchers set execution policy only for their own process. Review downloaded code before running it as administrator.
- **GPU brands:** no vendor allowlist. NVIDIA, AMD and Intel examples are covered by synthetic tests. The original setup used a Tesla P100; the generalized version was checked read-only on that hardware. Other hardware and firmware combinations need field reports.
- **No match?** Power on the enclosure and try the original port. Missing tunnel flags, a missing bridge, direct PCIe/OCuLink, a changed cable route or incomplete Windows history can prevent detection. Reconnect normally once if needed. No saved profiles are required.
- **Shared slot?** An active audio, USB or other function can block a reset. Close applications and safely eject the whole device where supported. Do not force-disable storage or host ports.
- **Still offline?** Some controllers require a physical reconnect or a Windows restart. If Windows requests a reboot, save work and restart at a convenient time.

## Command line and testing

From an extracted folder, using Windows PowerShell:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Replug.ps1          # read-only
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Replug.ps1 -Recover # interactive
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Offline.ps1 # no hardware calls
```

The program runs locally, writes no configuration and sends no telemetry. When opening an issue, include Windows build, GPU, enclosure, whether a dock sits between them, and which step stopped. **Redact instance IDs, hardware serials and user paths.** Please don't upload full device dumps.

Contributions are welcome. Include a synthetic regression test for changes to device selection or reset behavior. [MIT license](LICENSE).
