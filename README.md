# z486_MiSTer — eXoWin3x S3 Hardware-Accelerated Core (`exodos-win3x-s3accel`)

A specialized **Windows 3.1 / eXoWin3x** MiSTer FPGA core branch implementing **S3 Vision864 / Trio64 8514/A 2D hardware acceleration**, a **64×64 hardware mouse cursor (HGC)**, **OSD-selectable VGA card + BIOS ROM loading**, and **eXoDOS/eXoWin3x-native Sound Blaster 16 defaults** — engineered so converted **eXoWin3x** games run natively on MiSTer FPGA **without swapping Windows 3.1 drivers or rewriting base video/audio configurations**.

> [!NOTE]
> **Fork Lineage & Credits**
> - **Forked from:** [janisc/z486_MiSTer](https://github.com/janisc/z486_MiSTer) (`native-vga` branch, Release 20 @ `e264c28`) — native VGA raster scanout, SVGA 8/15/16/24bpp linebuffer, HDMI scaler filter restoration, and DOS test suite.
> - **Upstream MiSTer Core:** [nand2mario/z486_MiSTer](https://github.com/nand2mario/z486_MiSTer)
> - **CPU Submodule (`src/z486`):** Forked from [nand2mario/z486](https://github.com/nand2mario/z486) at **[flynnsbit/z486](https://github.com/flynnsbit/z486/tree/exodos-s3-mmio)** (`exodos-s3-mmio` @ `aeb4d6d`), adding uncached device-page mapping for the S3 linear framebuffer & MMIO aperture.
> - **Sibling branches in this fork (`flynnsbit/z486_MiSTer`):**
>   - [`exodos-sb16-gus`](https://github.com/flynnsbit/z486_MiSTer/tree/exodos-sb16-gus) — Coexisting eXoDOS SB16 (`220/I7/D1/H5`) + Gravis UltraSound (`240/D3/I5`) for DOS packs.
>   - [`exodos-s3-vbios`](https://github.com/flynnsbit/z486_MiSTer/tree/exodos-s3-vbios) — Adds OSD Video Card + VGA BIOS ROM selector on top of `exodos-sb16-gus`.
>   - **`exodos-win3x-s3accel`** *(this branch)* — Dedicated Windows 3.1 / eXoWin3x core trading GUS & 15 kHz TV downscaling for full S3 Vision864/Trio64 2D hardware acceleration & HGC on Cyclone V.

---

## Why This Core Exists: Exact 1:1 Hardware Parity with eXoWin3x (DOSBox)

The **eXoWin3x** preservation collection pre-configures hundreds of Windows 3.1 games around a single, consistent virtual PC specification in DOSBox (`machine=svga_s3`):

- **Video:** S3 Trio64 / Vision864 SVGA with Windows 3.1 driver **`S3VSND.DRV` + `VDDS3VSN.386`** and **`fastmmio=on`** (8-bit 256-color, 16-bit HiColor, and 32-bit TrueColor at `640×480`, `800×600`, and `1024×768`), relying on **8514/A 2D BitBlt / RectFill / Line / PixTrans acceleration** and the **S3 64×64 hardware cursor**.
- **Audio:** Sound Blaster 16 at **`A220 I7 D1 H5 P330 T6`** (`SB16SND.DRV` + `SB16FM.DRV` OPL3 FM + MPU-401).

On stock `ao486` or generic ET4000/VBE cores, running eXoWin3x packs forces invasive workarounds:
1. **Driver surgery:** Replacing `S3VSND.DRV` / `VDDS3VSN.386` with generic `VBESVGA.DRV` / `VDDVBE.386` across `SYSTEM.INI` and per-game overrides, losing 2D hardware blitting and hardware cursor rendering.
2. **Broken `fastmmio=on` & color depths:** Per-game `[DISPLAY]` settings (`color-format=16|24|32`, `screen-size=640|800|1024`, `fastmmio=on`) fail or fall back to unaccelerated software draws.
3. **WinG recalibration & IRQ mismatches:** Swapping video drivers invalidates pre-calibrated `WIN.INI [WinG]` profiles (triggering 2-minute red-swirl benchmarks), while stock AO486's IRQ 5 reset default conflicts with eXoWin3x's IRQ 7 SB16 driver settings.

**The goal of `exodos-win3x-s3accel` is zero-translation hardware fidelity:** match the exact S3 + SB16 hardware that eXoWin3x was built for, so converting and copying eXoWin3x titles to a MiSTer VHD works **directly with their stock Windows 3.1 `S3VSND.DRV` + `VDDS3VSN.386` + `SB16SND.DRV` drivers and base `.INI` configs untouched**.

### Hardware & Software Alignment Matrix

| Subsystem | eXoWin3x DOSBox Reference | `z486_MiSTer` (`exodos-win3x-s3accel`) |
|---|---|---|
| **Graphics Chipset** | `machine=svga_s3` (S3 Trio64 / Vision864) | OSD-selectable **S3 Vision864** / **S3 Trio64** (+ ET4000AX / Standard VGA) with authentic CRTC `CR2D..CR6F` & Sequencer `SR08..SR1F` |
| **VGA BIOS** | S3 Vision864 / Trio64 BIOS | Direct-DDR `boot1` ROM loader (`0x30100000`) tested with PCem S3 Vision864 / Trio64 ROMs |
| **2D Acceleration** | 8514/A ports + S3 MMIO (`fastmmio=on`) | Full RTL **`s3_accel.sv`**: 8514/A I/O (`0x42E8..0xFEE8`) + MMIO (`0xA0000..0xAFFFF`, packed `0x8100..0x814E`, `PIX_TRANS`) mastering HPS DDR3 directly |
| **Hardware Cursor** | S3 64×64 2bpp HGC (`CR45..CR4F`) | Native scanline-double-buffered 64×64 2bpp HGC overlay in `svga_linebuf.sv` |
| **Color Depths & Modes** | 8 / 15 / 16 / 24 / 32bpp up to 1024×768 | Native 8 / 15 / 16 / 24 / 32bpp (`XRGB8888`) scanout up to 1024×768 |
| **Windows 3.1 Video Driver** | `S3VSND.DRV` + `VDDS3VSN.386` (`fastmmio=on`) | **Unchanged** — boots directly with stock `S3VSND.DRV` + `VDDS3VSN.386` |
| **Sound Card & IRQ** | SB16 `A220 I7 D1 H5 P330 T6` + OPL3 | SB16 reset default aligned to **IRQ 7** (`220/I7/D1/H5/P330/T6`) + OPL3 FM (`SB16SND.DRV` / `SB16FM.DRV`) |
| **CD-ROM Mounting** | DOSBox `imgmount d ...` | Native MiSTer `IMGSET` ATA `0xFA` mounting external BIN/CUE/ISO under `/cd/<game>/` |

---

## Detailed Core Changes (Diff vs. `janisc/z486_MiSTer@e264c28`)

Every RTL modification on this branch since upstream Release 20 (`e264c28`):

### 1. S3 Vision864 / Trio64 8514/A 2D Hardware Accelerator (`src/soc/s3_accel.sv`)
- Implements classic **8514/A I/O ports (`0x42E8..0xFEE8`)** alongside **S3 MMIO (`0xA0000..0xAFFFF`)**, **packed MMIO (`0x8100..0x814E`)**, and **`PIX_TRANS` (`0x0000..0x7FFF` / `0xE2E8`)** executing directly against the HPS DDR3 SVGA framebuffer (`0x3F80_0000`).
- **512-entry × 52-bit M10K write command/data FIFO** decoupling bursty Windows 3.1 GDI / `fastmmio=on` writes from DDR3 arbiter latency.
- **Parallel QWORD fast-fill engine** (`7e5c7d7`): replaced the serial QWORD fill loop with parallel min/mask calculation for 85 MHz timing closure.
- **Cyclone V area optimization (~850 ALMs saved)** (`b48eda1`, `a6a5ce1`): 4-LUT ROP unit, combinational `ddr_din` byte/word replication, single shared `calc_byte_addr` datapath, and trimmed write-only shadow registers.

### 2. S3 Extended Registers, 64×64 Hardware Cursor (HGC), & 32bpp Scanout (`src/soc/vga.v`, `src/soc/svga_linebuf.sv`, `src/memory/main_memory.sv`, `src/iobus_adapter.sv`, `src/system.sv`)
- Added **S3 Extended CRTC (`CR2D..CR6F`)** with proper `CR38` (`0x48`) / `CR39` (`0xA5`) register lock semantics and compact MLAB backing, plus **S3 Extended Sequencer (`SR08..SR1F`)** lock/storage.
- Added **S3 64×64 2bpp Hardware Cursor (`CR45..CR4F`)** composited directly in `svga_linebuf.sv` using a double-buffered 128-bit scanline fetch.
- Extended native SVGA scanout in `svga_linebuf.sv` to support **32bpp `XRGB8888`** alongside 8/15/16/24bpp.
- Wired `s3_mmio_rgn` (`0x000A_0000..0x000A_FFFF` and S3 new-MMIO aperture above `vga_lfb_base`) and dynamic linear framebuffer decode (`vga_lfb_en`, `vga_lfb_base`) in `src/memory/main_memory.sv`.

### 3. OSD-Selectable Video Card & Direct-DDR VGA BIOS Loader (`4e49cf3`)
- Added OSD hardware menu options in `z486_mister.sv`:
  - **`Video Card` (`status[116:115]`):** `ET4000AX` | `S3 Trio64` | `S3 Vision864` | `Standard VGA`
  - **`VGA BIOS (boot1)` (`FC5`, `30100000`):** Direct-DDR loader for `.ROM` / `.BIN` / `.VBI` VGA BIOS images (tested with ROMs from [PCem-ROMs](https://github.com/BaRRaKudaRain/PCem-ROMs)).

### 4. Uncached S3 LFB / MMIO CPU Device-Page Fix (`flynnsbit/z486@aeb4d6d`, pinned in `1e2701d`)
- Updated `is_device_page(pfn)` in `src/z486/z486_pkg.sv` to include the upper 1 GB physical address range (`&pfn[19:18]`, `0xC0000000–0xFFFFFFFF`):
  ```systemverilog
  function automatic logic is_device_page(input logic [19:0] pfn);
      is_device_page = (pfn[19:5] == 15'h5) || (pfn[19:10] == 10'h03E) || (&pfn[19:18]);
  endfunction
  ```
- Ensures the z486 L1 data cache never caches S3 linear framebuffer (`0xE0000000` / `0xF0000000` / `0xC0000000`) or S3 MMIO register accesses.

### 5. eXoDOS / eXoWin3x Sound Blaster 16 Default IRQ (`9c5198e`)
- Changed reset default in `src/soc/sound/sound.v` from IRQ 5 to **IRQ 7** (`{sbp, irq_10_en, irq_7_en} <= 3'b001`), matching DOSBox and eXoWin3x's default `SET BLASTER=A220 I7 D1 H5 P330 T6` out of the box.

### 6. Cyclone V DE10-Nano Fit Budget & Intentional Trade-offs (`c2346cf`, `dc3d24f`, `a6a5ce1`)
The DE10-Nano's Cyclone V (`5CSEBA6U23I7`) has 41,910 ALMs. To fit the full 6-stage z486 CPU + x87 FPU + SB16/OPL3 + native SVGA + full S3 8514/A 2D accelerator + 64×64 HGC cleanly:
- **Gravis UltraSound disabled (`ENABLE_GUS = 1'b0`)** — Windows 3.1 / eXoWin3x uses SB16 + OPL3/MIDI rather than GUS. *(Use the `exodos-sb16-gus` branch for GUS DOS games.)*
- **15 kHz TV downscaler omitted** (`dc3d24f`) — Windows 3.1 SVGA (`640×480`–`1024×768`) targets HDMI and 31 kHz+ VGA monitors/scalers rather than 240p CRT TVs.

| Quartus Prime 17.0.2 Fit Metric (`5CSEBA6U23I7`) | Usage |
|---|---|
| **Logic utilization (ALMs)** | **41,271 / 41,910 (98%)** |
| **M10K RAM Blocks** | **515 / 553 (93%)** |
| **Block Memory Bits** | 3,776,297 / 5,662,720 (67%) |
| **DSP Blocks** | 62 / 112 (55%) |
| **Registers** | 36,060 |
| **PLLs** | 4 / 6 (67%) |

---

## Companion Research & Verified eXoWin3x Top 100 Showcase

Alongside this FPGA core, we built and visually verified a **100-game eXoWin3x Top 100 MiSTer Pack** (`eXoWin3x_Top100.vhd`, `4.0 GB` FAT32 MS-DOS 7.1 + `33.87 GB` across 70 external CD-ROMs) using **[ExoDOSConverter/scripts/win3x_pack_builder.py](https://github.com/flynnsbit/ExoDOSConverter/blob/master/scripts/win3x_pack_builder.py)** and **[ao486-sandbox](https://github.com/flynnsbit/ao486-sandbox)**.

- **Verification Score:** **100 / 100 games visually verified live in Windows 3.1** across 9 iterative build/test rounds (plus `S3VSND.DRV` / `fastmmio=on` spot-check in DOSBox Staging `machine=svga_s3`).
- **Full 100-game report, gallery, and all 100 screenshots:** [ao486-sandbox/research/exowin3x_top100_evidence_report.md](https://github.com/flynnsbit/ao486-sandbox/blob/main/research/exowin3x_top100_evidence_report.md)

### Example Verified eXoWin3x Titles (640×480, 800×600, 1024×768, & 16-bit HiColor)

| *Myst* (1993) — 640×480 CD-ROM | *Sid Meier's Civilization II* (1996) — 800×600 CD-ROM |
|---|---|
| ![Myst 640x480](docs/exowin3x/myst_640x480.png) | ![Civilization II 800x600](docs/exowin3x/civ2_800x600.png) |
| *SimCity 2000: CD Collection* (1996) — 1024×768 CD-ROM | *The Dark Eye* (1995) — 16-bit HiColor CD-ROM |
| ![SimCity 2000 1024x768](docs/exowin3x/simcity2000_1024x768.png) | ![The Dark Eye 16bpp](docs/exowin3x/dark_eye_16bpp.png) |

#### 20-Game Visual Verification Contact Sheet (Games #001–#020)
![eXoWin3x Top 100 Contact Sheet 1](docs/exowin3x/exowin3x_contact_sheet_1.png)

### Key Windows 3.1 / MS-DOS 7.1 Findings Engineered During Pack Validation
Building a single unified `C:\WINDOWS` VHD for 100 eXoWin3x games uncovered 8 systemic compatibility bugs (all backported into `ExoDOSConverter/scripts/win3x_pack_builder.py`):
1. **MS-DOS 7.1 `W3XSTART` `IO.SYS` 3-byte patch:** Required to boot Windows 3.1 Enhanced Mode (`WIN /3`) cleanly on FAT32 MS-DOS 7.1.
2. **MS-DOS 7.1 `COPY /Y ... C:\WINDOWS` trailing-backslash bug:** Dropping the trailing `\` prevents silent failure when staging per-game `WIN.INI` / `WAVEMIX.INI` / game `.INI` files.
3. **`RUNEXIT.EXE` CWD preservation:** Placing `RUNEXIT.EXE` in `C:\WINDOWS\` and invoking `WIN.COM /3 RUNEXIT <exe>` (without a drive prefix) preserves the DOS working directory for 15+ CWD-relative games (*Outpost*, *Out of This World*, *YDKJ 1–3*, *EarthSiege 2*, *SimEarth*, *SimLife*).
4. **Pre-calibrated `[WinG]` profiles:** Shipping calibrated `WIN.INI [WinG]` entries for `S3VSND.DRV` (8/16/32bpp) and `VBESVGA.DRV` (8/16/24bpp) across `640×480`–`1024×768` eliminates the 2-minute WinG benchmark on 26+ WinG titles.
5. **Hybrid Mac/PC ISO9660 CDs (`MSCDEX.EXE`):** Automatically swaps `SHSUCDX.COM /u` → `MSCDEX.EXE /D:IDE-CD /L:D` for CDs with ISO9660 Associated Files (`FLAGS & 4`: *YDKJ Vol. 2 & 3*, *AweSome Animated Monster Maker*).
6. **Win32s 1.30c + OLE 2.03 alignment:** Upgraded 7 unified `C:\WINDOWS\SYSTEM` OLE2 DLLs to `2.3.130.168` + `Paging=On` in `SYSTEM.INI` (*Creatures*).
7. **True 16-bit FreeDOS `CHOICE.EXE`:** Replaced `JChoice` for all 12 multi-option menu games.
8. **Per-game fixes:** `WarHammerFB` `REG.DAT` keys via `REGEDIT.EXE`, Sierra `SIERRAW.EXE -o ...RESOURCE.WIN` (*KQ7*, *SQ6*), `GADGET` QuickTime 1.1 DLL deduplication, and stripping external Roland `rdmpu401.drv` popups.

---

## Quick Start on MiSTer FPGA

1. Copy the compiled core (`z486nv_win3x_s3accel_<date>.rbf`) to `/media/fat/_Computer/`.
2. Place your S3 Vision864 VGA BIOS ROM (e.g. from PCem-ROMs) in `/media/fat/games/Z486/`.
3. Launch the core on MiSTer and open the **OSD → Hardware** menu:
   - Set **Video Card** → **`S3 Vision864`** (or `S3 Trio64` to match your chosen VBIOS).
   - Load your S3 ROM under **`VGA BIOS (boot1)`** (if not named `boot1.rom` by default).
   - Mount **`eXoWin3x_Top100.vhd`** as **IDE 0-0**.
4. Save OSD settings and reset. The pack boots straight into MyMenu and launches Windows 3.1 titles with native **`S3VSND.DRV` + `VDDS3VSN.386` + `fastmmio=on`** and **SB16 (`A220 I7 D1 H5`)**.
   - *(Tip: `C:\SETVIDEO.BAT S3` / `C:\SETVIDEO.BAT VBE` is included on the VHD if you ever want to test the same VHD on a non-S3 core or QEMU.)*

---

## Building From Source

Clone this branch with its `src/z486` submodule (`flynnsbit/z486@exodos-s3-mmio`):

```bash
git clone --recurse-submodules -b exodos-win3x-s3accel https://github.com/flynnsbit/z486_MiSTer.git
cd z486_MiSTer
```

Build with **Quartus Prime 17.0.2 Lite** (for example via the MiSTer Quartus Docker image `ghcr.io/raetro/quartus:mister`):

```bash
docker run --rm -v "$PWD:/build" -w /build ghcr.io/raetro/quartus:mister \
  quartus_sh --flow compile z486_mister
```

The resulting bitstream is written to `output_files/z486_mister.rbf`.

---

## Upstream Documentation

All original documentation from `janisc/z486_MiSTer` (native VGA output, display/scaler behavior, dot clock, testing, and changelog) remains intact in:
- [docs/README.md](docs/README.md) · [docs/HOW_IT_WORKS.md](docs/HOW_IT_WORKS.md) · [docs/DISPLAYS.md](docs/DISPLAYS.md) · [docs/TESTING.md](docs/TESTING.md) · [CHANGELOG.md](CHANGELOG.md)
