# RX580-2048SP-macOS (`Polaris6FDFFix.kext`)

[English README](README.md)

基于 **Lilu** 的 macOS 内核扩展，用于在**不刷 RX 570 VBIOS、完整保留原厂 VBIOS** 的前提下，原生驱动 **AMD Radeon RX 580 2048SP (`1002:6FDF`)**（完整 Metal 2 硬件加速与正常显示输出）。

## 修复原理

原厂 VBIOS 的 RX 580 2048SP（`0x6FDF`）在 macOS 下有三个障碍：

1. **缺少 PCI ID 匹配**：macOS 原生 AMD 驱动只匹配 `0x67DF`，没有为 `0x6FDF1002` 注册 IOKit 驱动人格。
2. **芯片修正值无法识别（`emulRev = 0xff`）**：`ASIC_INFO__BAFFIN::populateDeviceInfo()` 对 `0x6fdf` 返回 `emulRev = 0xff`，导致渲染引擎与显存管线初始化异常。
3. **进桌面黑屏与 `LB stuck`**：原厂 `0x6FDF` VBIOS 在点亮前会将 CRTC 对应的 legacy VGA 控制位（`D1VGA_CONTROL`–`D6VGA_CONTROL` 的 `bit 0`）置位，致使显示行缓冲卡死并不断报 `VBLANK interrupt has not been generated in time!` / `Recover Display: LB stuck`。

`Polaris6FDFFix.kext`（`v2.0.0`）在运行时一次解决以上问题：
- 在 `Info.plist` 中为 `0x6FDF1002` 注入经验证的 `AMD9500Controller`、`AMDRadeonX4000HWServices`、`AMDRadeonX4000` 匹配项。
- Hook `ASIC_INFO__BAFFIN::populateDeviceInfo()`，仅当 `family == 0x82 && devId == 0x6fdf` 时将 `emulRev = 0xff` 修正为 Polaris 20 XL 对应的 `0x50`。
- Hook `BaffinTimingGenerator::enableCrtc(bool, bool)`（先通过 IOKit `OSMetaClass` 元类名称与内核态指针范围校验确认对象合法），在启用显示控制器前后清零全部 6 路管线的 `D1VGA_CONTROL`–`D6VGA_CONTROL`（`0x330, 0x338, 0x3e0, 0x3e4, 0x3e8, 0x3ec`），覆盖 HDMI / DP / DVI 全部输出端口。

## 兼容范围与安全性

- **支持显卡**：保留原厂 VBIOS 的 RX 580 2048SP（`1002:6FDF`）。对 `67DF` 等其他原生免驱卡零干预、无副作用。
- **macOS 支持**：配置兼容 **macOS Catalina 10.15 – Tahoe 26**（含 `AllowNormal | AllowInstallerRecovery` 恢复/安装环境），编译目标 `x86_64`（`macos11.0`）。
- **实测环境**：macOS Sequoia `15.8.3`（`24H241`），配合 `Lilu >= 1.6.0` 与 `WhateverGreen`。
- **接口说明**：已在 HDMI 接口实测点亮；DisplayPort（`@0/@1/@2`）与 DVI（`@4`）均随原厂端口表正常枚举并同受 6 路 VGA 清零保护。

## OpenCore 安装方法

1. 从 Releases 下载 `Polaris6FDFFix.kext`（或自行从源码编译）。
2. 将 `Lilu.kext`、`WhateverGreen.kext` 与 `Polaris6FDFFix.kext` 放入 `EFI/OC/Kexts/`。
3. 在 `config.plist -> Kernel -> Add` 中确保 `Polaris6FDFFix.kext` 排在 `Lilu.kext` **之后**。
4. 若此前启用过其他 `6FDF` injector，请先禁用，避免 IOKit 匹配项冲突。

### 可选启动参数（boot-args）

- `-polaris6fdfoff`：临时禁用本驱动
- `-polaris6fdfdbg`：开启 Lilu 调试日志
- `-polaris6fdfbeta`：在未测试的新大版本内核上强制加载

## 实测性能与 60 秒烤机结果（macOS 15.8.3，原厂 VBIOS）

基于 RX 580 2048SP 8 GB（核心上限 `1284 MHz` / 显存 `1750 MHz`，2560×1600@60Hz 显示输出开启）：

| 测试项目 | 实测表现 |
| :--- | :--- |
| **FP32 单精度计算（`gpu_bench`）** | 平均 `3.104 TFLOPS` / 峰值 `3.109 TFLOPS` |
| **VRAM 显存内带宽（Blit / Shader）** | `172.15 GB/s` / `167.06 GB/s`（校验 `0` 错误） |
| **PCIe 3.0 x16 带宽（H2D / D2H）** | `13.73 GB/s` / `12.64 GB/s`（校验 `0` 错误） |
| **5.00 GiB 跨 4 GiB 显存完整性校验** | `0.084 s` 完成，`0` 错误（20 × 256 MiB 同时驻留） |
| **60 秒计算 + 显存联合满载烤机** | `1537` 轮、`2.640 TFLOPS` 稳态无降频、校验 `1537.0 GiB` 数据 **`0` 错误** |
| **满载遥测数据** | `SCLK 1284 MHz` / `MCLK 1750 MHz` 全程锁满、最高 `70°C`、峰值 `233 W`、风扇 `46%`、`recoveryCount=0` |

## 源码编译与测试工具

在装有 Xcode Command Line Tools 的 macOS 上执行：

```bash
git clone https://github.com/acidanthera/Lilu.git ../Lilu
git clone https://github.com/acidanthera/MacKernelSDK.git ../MacKernelSDK
make -B
make tools
```

- 驱动输出：`build/Polaris6FDFFix.kext`
- 附带测试工具（`tools/gpu_probe.m`、`tools/gpu_bench.mm`）：
  - `./build/gpu_probe --blit`：Metal 显存写入回读快速自检
  - `./build/gpu_bench --stress-seconds 60`：算力、带宽、5 GiB 显存校验与 60 秒持续压力测试

## 致谢与协议

- 基于 [Acidanthera Lilu](https://github.com/acidanthera/Lilu) 与 `MacKernelSDK` 构建。
- 采用 BSD 3-Clause 协议开源，详见 [LICENSE](LICENSE)。
