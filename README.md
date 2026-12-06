# RX580-2048SP-macOS (`Polaris6FDFFix.kext`)

[中文说明](README_CN.md)

Native macOS Lilu kernel extension enabling **AMD Radeon RX 580 2048SP (`1002:6FDF`)** graphics cards **with their stock VBIOS intact** — no cross-flashing to an RX 570 VBIOS required.

## What This Fixes

Stock-VBIOS RX 580 2048SP cards (`0x6FDF`) suffer from three blockers in macOS:

1. **Missing PCI ID Matching**: macOS AMD kexts match `0x67DF` (Polaris 10 / 20 XT & XL) and lack IOKit personalities for `0x6FDF1002`.
2. **Unrecognized Revision (`emulRev = 0xff`)**: `ASIC_INFO__BAFFIN::populateDeviceInfo()` returns `emulRev = 0xff` for `0x6fdf`, preventing proper engine/memory initialization and Metal acceleration.
3. **Black Screen & `LB stuck` on Display Enable**: Stock `0x6FDF` VBIOS leaves legacy VGA control bits (`D1VGA_CONTROL`–`D6VGA_CONTROL`, `bit 0`) enabled when macOS initializes display pipes, freezing the line buffer and spamming `VBLANK interrupt has not been generated in time!` / `Recover Display: LB stuck`.

`Polaris6FDFFix.kext` (`v2.0.0`) resolves all three at runtime:
- Supplies verified `0x6FDF1002` IOKit personalities (`AMD9500Controller`, `AMDRadeonX4000HWServices`, `AMDRadeonX4000`).
- Hooks `ASIC_INFO__BAFFIN::populateDeviceInfo()` to set `emulRev = 0x50` (Polaris 20 XL) only when `family == 0x82 && devId == 0x6fdf`.
- Hooks `BaffinTimingGenerator::enableCrtc(bool, bool)` (after validating `BaffinTimingGenerator` and `BaffinRegisterService` `OSMetaClass` & kernel pointers) to clear `D1VGA_CONTROL`–`D6VGA_CONTROL` (`0x330, 0x338, 0x3e0, 0x3e4, 0x3e8, 0x3ec`) before and after enabling any CRTC.

## Compatibility & Safety

- **GPU**: Stock-VBIOS AMD Radeon RX 580 2048SP (`1002:6FDF`). Native `67DF` cards are completely untouched.
- **macOS Versions**: Configured for **macOS Catalina 10.15 – Tahoe 26** (`AllowNormal | AllowInstallerRecovery`), built for `x86_64` (`macos11.0` deployment target).
- **Verified On**: macOS Sequoia `15.8.3` (`24H241`) with `Lilu >= 1.6.0` and `WhateverGreen`.
- **Display Outputs**: Physically verified on HDMI; DisplayPort (`@0/@1/@2`) and DVI (`@4`) connectors are enumerated from the stock VBIOS table and covered by the all-pipe `D1..D6VGA_CONTROL` fix.

## Installation (OpenCore)

1. Download `Polaris6FDFFix.kext` from Releases (or build from source).
2. Place `Lilu.kext`, `WhateverGreen.kext`, and `Polaris6FDFFix.kext` in `EFI/OC/Kexts/`.
3. Add `Polaris6FDFFix.kext` to `config.plist -> Kernel -> Add` **after** `Lilu.kext` (`MinKernel`/`MaxKernel` optional).
4. Disable any previously used `6FDF` injector kext to prevent duplicate IOKit personalities.

### Boot Arguments

- `-polaris6fdfoff` — Disable `Polaris6FDFFix`
- `-polaris6fdfdbg` — Enable Lilu debug logging
- `-polaris6fdfbeta` — Allow loading on newer untested Darwin major versions

## Verified Benchmarks & Stress Test (macOS 15.8.3, Stock 6FDF VBIOS)

Tested on an RX 580 2048SP 8 GB (`1284 MHz` core / `1750 MHz` memory, 2560x1600@60Hz display active):

| Metric | Measured Result |
| :--- | :--- |
| **FP32 Compute (`gpu_bench`)** | `3.104 TFLOPS` avg / `3.109 TFLOPS` peak |
| **VRAM Bandwidth (Blit / Shader)** | `172.15 GB/s` / `167.06 GB/s` (`0` verify errors) |
| **PCIe 3.0 x16 Bandwidth (H2D / D2H)** | `13.73 GB/s` / `12.64 GB/s` (`0` errors) |
| **5.00 GiB VRAM Integrity (20 × 256 MiB)** | Passed in `0.084 s` (`0` errors across >4 GiB boundary) |
| **60s Combined Compute + VRAM Stress** | `1537` iters, `2.640 TFLOPS`, `1537.0 GiB` verified, **`0` errors** |
| **Load Telemetry (SCLK / MCLK / Temp / Fan)** | `1284 MHz` / `1750 MHz` locked, `70°C` peak, `233 W` peak, `46%` fan, `recoveryCount=0` |

## Building from Source

Requires macOS with Xcode Command Line Tools (`clang` / `xcrun`):

```bash
git clone https://github.com/acidanthera/Lilu.git ../Lilu
git clone https://github.com/acidanthera/MacKernelSDK.git ../MacKernelSDK
make -B
make tools
```

- Kext output: `build/Polaris6FDFFix.kext`
- Verification tools (`tools/gpu_probe.m`, `tools/gpu_bench.mm`):
  - `./build/gpu_probe --blit` — Quick Metal buffer write/readback smoke test
  - `./build/gpu_bench --stress-seconds 60` — Compute, VRAM/PCIe bandwidth, 5 GiB VRAM integrity, and 60s stress test

## Credits & License

- Built on [Acidanthera Lilu](https://github.com/acidanthera/Lilu) and `MacKernelSDK`.
- Licensed under the BSD 3-Clause License — see [LICENSE](LICENSE).
