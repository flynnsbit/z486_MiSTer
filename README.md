# eXoWin3x for MiSTer FPGA (`z486_MiSTer` — `exodos-win3x-s3accel`)

Run unmodified **eXoWin3x** Windows 3.1 game `.zip` archives directly on MiSTer FPGA — with native **S3 Vision864 / Trio64 8514/A 2D hardware acceleration**, a **64×64 hardware mouse cursor (HGC)**, **Sound Blaster 16 (`A220 I7 D1 H5 P330 T6`) + OPL3 FM**, and a **direct-`.zip` container loader** in [`Main_MiSTer` (`exowin3x-zip-loader`)](https://github.com/flynnsbit/Main_MiSTer/tree/exowin3x-zip-loader) that mounts stock eXoWin3x game `.zip` files straight from your SD card or NAS with **zero PC conversion and zero Windows driver changes**.

> [!NOTE]
> **Fork Lineage & Repositories**
> - **FPGA Core (this repo):** [flynnsbit/z486_MiSTer](https://github.com/flynnsbit/z486_MiSTer/tree/exodos-win3x-s3accel) — forked from [janisc/z486_MiSTer](https://github.com/janisc/z486_MiSTer) (`native-vga` Release 20 @ `e264c28`), upstream [nand2mario/z486_MiSTer](https://github.com/nand2mario/z486_MiSTer).
> - **CPU Submodule (`src/z486`):** [flynnsbit/z486](https://github.com/flynnsbit/z486/tree/exodos-s3-mmio) (`exodos-s3-mmio` @ `6ca7fd1`), forked from [nand2mario/z486](https://github.com/nand2mario/z486).
> - **Direct-`.zip` MiSTer Main Binary (`MiSTer_exowin3x`):** [flynnsbit/Main_MiSTer](https://github.com/flynnsbit/Main_MiSTer/tree/exowin3x-zip-loader) (`exowin3x-zip-loader` @ `f4e10b0`), forked from [MiSTer-devel/Main_MiSTer](https://github.com/MiSTer-devel/Main_MiSTer).
> - **Sibling branches in `flynnsbit/z486_MiSTer`:**
>   - [`exodos-sb16-gus`](https://github.com/flynnsbit/z486_MiSTer/tree/exodos-sb16-gus) — Coexisting eXoDOS SB16 (`220/I7/D1/H5`) + Gravis UltraSound (`240/D3/I5`) for DOS packs.
>   - [`exodos-s3-vbios`](https://github.com/flynnsbit/z486_MiSTer/tree/exodos-s3-vbios) — Adds OSD Video Card + VGA BIOS ROM selector on top of `exodos-sb16-gus`.
>   - **`exodos-win3x-s3accel`** *(this branch)* — Dedicated Windows 3.1 / eXoWin3x core trading GUS & 15 kHz TV downscaling for full S3 Vision864/Trio64 2D hardware acceleration & HGC on Cyclone V.

---

## Install on MiSTer FPGA

### Option 1: Automatic Install via `downloader.ini` (Recommended)

1. Add the following section to `/media/fat/downloader.ini`:
   ```ini
   [flynnsbit/exowin3x]
   db_url = https://raw.githubusercontent.com/flynnsbit/z486_MiSTer/exodos-win3x-s3accel/downloader/exowin3x.json.zip
   ```
2. Run **Scripts → `downloader`** (or `update_all`) on your MiSTer. This installs:
   - `/media/fat/_Computer/eXoWin3x_20261221.rbf` — S3-accelerated eXoWin3x FPGA core
   - `/media/fat/MiSTer_exowin3x` — dedicated `Main_MiSTer` binary with Direct-`.zip` loader *(your stock `/media/fat/MiSTer` binary is untouched)*
   - `/media/fat/games/Z486/exowin3x_base.zip` — MS-DOS 7.1 `W3XSTART` container base
   - `/media/fat/games/Z486/boot0.rom` — system BIOS ROM *(skipped if already present)*
   - `/media/fat/games/Z486/boot1.rom` & `s3-vision864.rom` — Phoenix S3 Vision864 VGA BIOS v1.03-08 *(existing `boot1.rom` is preserved; `s3-vision864.rom` is always installed)*
3. Enable `MiSTer_exowin3x` for this core in `/media/fat/MiSTer.ini` by appending:
   ```ini
   [eXoWin3x]
   main=MiSTer_exowin3x
   exowin_cache_gb=32
   exowin_cache_dir=cache/exowin3x

   [Z486]
   main=MiSTer_exowin3x
   exowin_cache_gb=32
   exowin_cache_dir=cache/exowin3x
   ```
   *(Putting `main=MiSTer_exowin3x` inside `[eXoWin3x]` and `[Z486]` scopes the custom Main binary strictly to this core so all other MiSTer cores continue using stock `/media/fat/MiSTer`.)*

### Option 2: Manual Install from GitHub Release

Download **`eXoWin3x_MiSTer_v20261221_manual_install.zip`** (or the individual files) from the [**Releases page**](https://github.com/flynnsbit/z486_MiSTer/releases/latest), extract to the root of your MiSTer SD card (`/media/fat/`), and add the `[eXoWin3x]` / `[Z486]` sections above to `/media/fat/MiSTer.ini`.

---

## How to Load eXoWin3x Games Directly from `.zip` Files

### 1. Copy Your eXoWin3x `.zip` Files (SD Card or NAS)

Copy any unmodified game `.zip` archives from your **eXoWin3x** collection (`eXo/eXoWin3x/*.zip`) to `/media/fat/games/Z486/eXoWin3x/` (or any folder on your SD card, USB drive, or CIFS/NAS share):

```text
/media/fat/games/Z486/
├── boot0.rom
├── boot1.rom                  # Phoenix S3 Vision864 VGA BIOS (or pick s3-vision864.rom in OSD)
├── s3-vision864.rom
├── exowin3x_base.zip          # Required container base
└── eXoWin3x/
    ├── !win3x/                # Optional (recommended): copy from eXo/eXoWin3x/!win3x/
    │   ├── ChCh3x/dosbox.conf
    │   ├── FTiltP/dosbox.conf
    │   └── SimC23x/dosbox.conf
    ├── Chip's Challenge (1991).zip
    ├── Comix Zone (1995).zip
    ├── Full Tilt! Pinball (1996).zip
    └── SimCity 2000 - CD Collection (1993).zip
```

> [!TIP]
> **About the optional `!win3x/` folder:** Including `eXo/eXoWin3x/!win3x/` alongside your `.zip` files lets `MiSTer_exowin3x` read each game's exact `dosbox.conf` (multi-CD disc ordering, floppy mounts, and custom launch commands). Even without `!win3x/`, the loader has a zero-config fallback that automatically detects `WINDOWS`, `RUN.BAT`, CD `.cue`/`.bin`/`.iso` images, and bootable HDD `.img` files inside the `.zip`.

### 2. First-Time Core OSD Setup

1. Launch **Computer → `eXoWin3x`** from the MiSTer menu.
2. Open the MiSTer OSD (**F12**) → **Hardware**:
   - **Video Card:** **`S3 Vision864`**
   - **VGA BIOS (boot1):** select **`s3-vision864.rom`** (if you already had a different `boot1.rom` such as ET4000 in `games/Z486/`).
3. Select **Save Settings** in the OSD.

### 3. Launch Any eXoWin3x `.zip` Game

1. Open the MiSTer OSD (**F12**) → **IDE 0-0**.
2. Browse to your `eXoWin3x/` folder and select any game **`.zip`** file.
3. On first launch, an OSD progress bar (`Preparing eXoWin3x`) builds an isolated, persistent FAT32 MS-DOS 7.1 `c.vhd` and extracts any CD-ROM images into `/media/fat/cache/exowin3x/<ShortName>/`, then automatically mounts:
   - **IDE 0-0:** `cache/exowin3x/<ShortName>/c.vhd` (isolated `C:\` with stock Windows 3.1 + `S3VSND.DRV` + `SB16SND.DRV`)
   - **IDE 1-0:** Disc 1 (`.cue`/`.iso`, if the title is a CD-ROM game)
   - **FDD 0:** Floppy image (if required by the game)
4. The core resets and boots straight into Windows 3.1 and launches the game automatically!
5. **Subsequent launches are instant** — the cached `c.vhd` preserves all in-game saves, high scores, and settings, while an LRU cache budget (`exowin_cache_gb=32`) automatically trims old CD caches when space runs low (while preserving small `c.vhd` saves).
6. **Multi-CD disc swapping:** Open OSD (**F12**) → **IDE 1-0** and select Disc 2 / Disc 3 from `/media/fat/cache/exowin3x/<ShortName>/cd/`.

### `MiSTer.ini` Direct-`.zip` Configuration Options

| Option | Default | Description |
|---|---|---|
| `main` | `MiSTer` | Set `main=MiSTer_exowin3x` under `[eXoWin3x]` / `[Z486]` to use the Direct-`.zip` Main binary only for this core |
| `exowin_cache_gb` | `32` | Maximum cache budget in GiB (`0`–`2048`) before LRU eviction of extracted CD images |
| `exowin_cache_dir` | `cache/exowin3x` | Relative (under `/media/fat/`) or absolute directory where per-game `c.vhd` and CD caches are stored |
| `exowin_base_zip` | *(auto)* | Optional explicit path to `exowin3x_base.zip` (auto-searched in `games/Z486/`, `games/eXoWin3x/`, `games/AO486/`) |

---

## Example Screenshots

### Direct-`.zip` Verified 10-Game Test Suite (Unmodified eXoWin3x `.zip` Archives)

All 10 titles below — spanning 640×480 to 1024×768, WinG, CD-Audio (`FTiltP`), multi-disc 1.1 GB CD-ROM (`MuppetTr`), and S3 `fastmmio=on` — were booted directly from stock eXoWin3x `.zip` files using `MiSTer_exowin3x` + `eXoWin3x_20261221.rbf`:

| *Chip's Challenge* (1991) — Direct `.zip` | *Full Tilt! Pinball* (1996) — CD-Audio Direct `.zip` |
|---|---|
| ![Chip's Challenge Direct ZIP](docs/exowin3x/chips_challenge_zip.png) | ![Full Tilt Pinball Direct ZIP](docs/exowin3x/full_tilt_pinball_zip.png) |
| *Comix Zone* (1995) — WinG Direct `.zip` | *Muppet Treasure Island* (1996) — Multi-CD Direct `.zip` |
| ![Comix Zone Direct ZIP](docs/exowin3x/comix_zone_zip.png) | ![Muppet Treasure Island Direct ZIP](docs/exowin3x/muppet_treasure_island_zip.png) |

#### 10-Game Direct-`.zip` Contact Sheet
![eXoWin3x Direct ZIP 10-Game Sheet](docs/exowin3x/exowin3x_zip10_sheet.png)

### Additional Verified eXoWin3x Resolutions & Color Depths (640×480, 800×600, 1024×768, 16-bit HiColor)

| *Myst* (1993) — 640×480 CD-ROM | *Sid Meier's Civilization II* (1996) — 800×600 CD-ROM |
|---|---|
| ![Myst 640x480](docs/exowin3x/myst_640x480.png) | ![Civilization II 800x600](docs/exowin3x/civ2_800x600.png) |
| *SimCity 2000: CD Collection* (1993) — 1024×768 CD-ROM | *The Dark Eye* (1995) — 16-bit HiColor CD-ROM |
| ![SimCity 2000 1024x768](docs/exowin3x/simcity2000_1024x768.png) | ![The Dark Eye 16bpp](docs/exowin3x/dark_eye_16bpp.png) |

#### 20-Game Visual Verification Contact Sheet (eXoWin3x Top 100 Showcase)
![eXoWin3x Top 100 Contact Sheet 1](docs/exowin3x/exowin3x_contact_sheet_1.png)

---

## Why This Core Exists: Exact 1:1 Hardware Parity with eXoWin3x

The **eXoWin3x** collection pre-configures over 1,100 Windows 3.1 titles around a single consistent virtual PC specification (`machine=svga_s3`):

- **Video:** S3 Vision864 / Trio64 SVGA with stock Windows 3.1 driver **`S3VSND.DRV` + `VDDS3VSN.386`** and **`fastmmio=on`** (8-bit 256-color, 15/16-bit HiColor, and 24/32-bit TrueColor at `640×480`, `800×600`, and `1024×768`), using **8514/A 2D BitBlt / RectFill / Line / PixTrans acceleration** and the **S3 64×64 hardware cursor**.
- **Audio:** Sound Blaster 16 at **`A220 I7 D1 H5 P330 T6`** (`SB16SND.DRV` + `SB16FM.DRV` OPL3 FM + MPU-401 + Redbook CD-Audio).

Matching this hardware 1:1 in FPGA RTL means eXoWin3x titles run with their **stock `S3VSND.DRV` + `VDDS3VSN.386` + `SB16SND.DRV` drivers and `.INI` configs completely untouched** — no driver swapping to generic VBE, no broken `fastmmio=on`, no 2-minute WinG recalibration loops, and no SB16 IRQ 5/7 conflicts.

### Hardware & Software Alignment Matrix

| Subsystem | eXoWin3x Reference | `z486_MiSTer` (`exodos-win3x-s3accel`) |
|---|---|---|
| **Graphics Chipset** | `machine=svga_s3` (S3 Vision864 / Trio64) | OSD-selectable **S3 Vision864** / **S3 Trio64** (+ ET4000AX / Standard VGA) with authentic CRTC `CR2D..CR6F` & Sequencer `SR08..SR1F` |
| **VGA BIOS** | S3 Vision864 / Trio64 BIOS | Direct-DDR `boot1` ROM loader (`0x30100000`) shipping Phoenix S3 Vision864 v1.03-08 |
| **2D Acceleration** | 8514/A ports + S3 MMIO (`fastmmio=on`) | Full RTL **`s3_accel.sv`**: 8514/A I/O (`0x42E8..0xFEE8`) + MMIO (`0xA0000..0xAFFFF`, packed `0x8100..0x814E`, `PIX_TRANS`) mastering HPS DDR3 directly |
| **Hardware Cursor** | S3 64×64 2bpp HGC (`CR45..CR4F`) | Native scanline-double-buffered 64×64 2bpp HGC overlay in `svga_linebuf.sv` |
| **Color Depths & Modes** | 8 / 15 / 16 / 24 / 32bpp up to 1024×768 | Native 8 / 15 / 16 / 24 / 32bpp (`XRGB8888`) scanout up to 1024×768 |
| **Windows 3.1 Video Driver** | `S3VSND.DRV` + `VDDS3VSN.386` (`fastmmio=on`) | **Unchanged** — boots directly with stock `S3VSND.DRV` + `VDDS3VSN.386` |
| **Sound Card & IRQ** | SB16 `A220 I7 D1 H5 P330 T6` + OPL3 | SB16 reset default aligned to **IRQ 7** (`220/I7/D1/H5/P330/T6`) + OPL3 FM (`SB16SND.DRV` / `SB16FM.DRV`) |
| **Game Loading** | eXoWin3x `.zip` + `dosbox.conf` | Direct `.zip` mount on **IDE 0-0** via `MiSTer_exowin3x` (`x86_exowin.cpp` + `fat32_vhd.cpp`) |

---

## Detailed Core Changes (Diff vs. `janisc/z486_MiSTer@e264c28`)

### 1. S3 Vision864 / Trio64 8514/A 2D Hardware Accelerator (`src/soc/s3_accel.sv`, `src/iobus_adapter.sv`)
- Full classic **8514/A I/O (`0x42E8..0xFEE8`)**, **S3 MMIO (`0xA0000..0xAFFFF`)**, **packed MMIO (`0x8100..0x814E`)**, and multi-unit 8/16/32-bit **`PIX_TRANS`** (`0x0000..0x7FFF` / `0xE2E8`) executing directly against the HPS DDR3 SVGA framebuffer (`0x3F80_0000`).
- **512-entry × 52-bit M10K write command/data FIFO** with purely registered `cpu_wait = enable && fifo_high` (0 combinational loops in TimeQuest STA), preventing FIFO stall/lockup during heavy 1024×768 window-resize bursts.
- **Parallel QWORD fast-fill engine** and Cyclone V area optimization (~850 ALMs saved via 4-LUT ROP unit, combinational `ddr_din` replication, and shared `calc_byte_addr` datapath).
- `iobus_adapter.sv` holds classic S3 8514/A I/O cycles while posted LFB writes drain (`vga_wr_pending`), preserving strict CPU-to-accelerator ordering.

### 2. S3 Extended Registers, 64×64 Hardware Cursor (HGC), & VRAM Probe Fidelity (`src/soc/vga.v`, `src/soc/svga_linebuf.sv`, `src/memory/main_memory.sv`, `src/system.sv`)
- Authentic **S3 Extended CRTC (`CR2D..CR6F`)** with `CR38`/`CR39` lock semantics, unconditionally unlocked **`CR6A`** bank register, and **S3 Extended Sequencer (`SR08..SR1F`)**.
- Proper **banked `0xA0000` DDR3 routing** during pre-SVGA initialization (`vga_fb_en` + `vga_chain4`) so `S3VSND.DRV`'s 4 MB VRAM sizing probe reads `0xFF` past 4 MB instead of aliasing onto 64 KB VGA BRAM — ensuring `S3VSND.DRV` configures 4 MB VRAM and places the **64×64 2bpp HGC cursor** cleanly at `0x3FFC00`.
- Native scanline-double-buffered 64×64 2bpp HGC overlay and 32bpp `XRGB8888` scanout in `svga_linebuf.sv`.
- Strict DDR3 arbitration (`start_ok = ~lf_owner & ~mm_active & ~ddram_busy`) between scanout line-fetcher, `s3_accel`, and `main_memory`.

### 3. Uncached CPU Device-Page Range for S3 VLB / PCI Linear Framebuffers (`flynnsbit/z486@6ca7fd1`)
- Updated `z486_pkg::is_device_page(pfn)` (`(pfn[19:5] == 15'h5) || (|pfn[19:15])`) and `l1_cache.sv` VIPT hit/fill checks (`~|vipt_resolve_phys_addr[31:27]`) so **every physical address at or above 128 MB (`0x0800_0000+`, above max SDRAM)** bypasses the L1 data cache and issues direct single-dword bus transactions.
- Fixes `S3VSND.DRV` VLB linear framebuffer reads at **`0x7300_0000`** (used by Windows 3.1 `SaveScreenBitmap` for menus and window popups) as well as ET4000 (`0x0F80_0000`) and PCI LFB/New-MMIO (`0xC000_0000–0xFFFF_FFFF`).

### 4. OSD-Selectable Video Card, VGA BIOS Loader, & SB16 IRQ 7 Default
- OSD Hardware options: **`Video Card`** (`ET4000AX` | `S3 Trio64` | `S3 Vision864` | `Standard VGA`) and **`VGA BIOS (boot1)`** Direct-DDR ROM loader.
- Sound Blaster 16 reset default aligned to **IRQ 7** (`A220 I7 D1 H5 P330 T6`) in `src/soc/sound/sound.v`.

### 5. Cyclone V DE10-Nano Fit Budget (`v20261221-exowin3x`)
To fit the full z486 CPU + x87 FPU + SB16/OPL3 + native SVGA + full S3 8514/A 2D accelerator + 64×64 HGC into the DE10-Nano's 41,910 ALMs, Gravis UltraSound (`ENABLE_GUS = 1'b0`) and the 15 kHz TV downscaler are omitted on this branch. *(Use [`exodos-sb16-gus`](https://github.com/flynnsbit/z486_MiSTer/tree/exodos-sb16-gus) for GUS DOS games.)*

| Quartus Prime 17.0.2 Fit Metric (`5CSEBA6U23I7`) | Usage |
|---|---|
| **Logic utilization (ALMs)** | **41,031 / 41,910 (98%)** |
| **Block Memory Bits** | **3,809,577 / 5,662,720 (67%)** *(519 / 553 M10Ks)* |
| **DSP Blocks** | **63 / 112 (56%)** |
| **Combinational Loops (TimeQuest STA)** | **0** |
| **Build Errors** | **0** |

---

## Building From Source

### FPGA Core (`eXoWin3x_20261221.rbf`)
```bash
git clone --recurse-submodules -b exodos-win3x-s3accel https://github.com/flynnsbit/z486_MiSTer.git
cd z486_MiSTer
docker run --rm -v "$PWD:/build" -w /build ghcr.io/raetro/quartus:mister \
  quartus_sh --flow compile z486_mister.qpf
```
The compiled bitstream is written to `output_files/z486_mister.rbf`.

### Direct-`.zip` Main Binary (`MiSTer_exowin3x`)
```bash
git clone -b exowin3x-zip-loader https://github.com/flynnsbit/Main_MiSTer.git
cd Main_MiSTer
make
cp MiSTer MiSTer_exowin3x
```

---

## Upstream Documentation

All original documentation from `janisc/z486_MiSTer` remains intact in:
- [docs/README.md](docs/README.md) · [docs/HOW_IT_WORKS.md](docs/HOW_IT_WORKS.md) · [docs/DISPLAYS.md](docs/DISPLAYS.md) · [docs/TESTING.md](docs/TESTING.md) · [CHANGELOG.md](CHANGELOG.md)
