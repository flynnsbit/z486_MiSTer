# eXoDOS & eXoWin3x Direct-`.zip` for MiSTer FPGA (`z486_MiSTer`)

Run **unmodified eXoDOS v6 (MS-DOS) and eXoWin3x (Windows 3.1) `.zip` game archives** directly on MiSTer FPGA — straight from your SD card, USB drive, or NAS — with **zero PC conversion** and **zero modifications to your `.zip` files**.

Verified directly on real MiSTer Cyclone V silicon (**`v20261230` — 8-stage `z486` + 64-bit HPS DDR3, zero SDRAM required**):
- **New in `v20261230` (upstreamed from `nand2mario/z486_MiSTer@20261228`):** 8-stage macro-fusion `z486` pipeline + 64-byte VIPT caches + 512-entry M10K BTB + compact single-ALU x87 FPU + **64-bit HPS DDR3 guest RAM** (removes the SDRAM daughterboard requirement completely!). Both `eXoDOS_20261230.rbf` (96% ALMs, `58.59 MHz` Slow 100C) and `eXoWin3x_20261230.rbf` (98% ALMs, `56.92 MHz` Slow 100C) close with **`0.000` Hold / Recovery / Removal / MPW TNS across all 4 corners and all 9 clock domains**, and passed live real-FPGA verification across *DOOM* (GUS), *Quake* (30.6 MB DDR3 + compact x87 + CD-DA), *Pacific Strike* (Origin `JEMM`), *Comanche 3* (`X-32VM` + SVGA), *Chip's Challenge* (S3 Vision864), *Comix Zone* (WinG + CD-ROM), *Full Tilt! 2 Pinball* (256-color S3 + CD-ROM), *Sid Meier's Civilization* (1024×768 S3 Trio64), and `eXoWin3x_Top100.vhd`.
- **Full Collection Real-FPGA Baselines (`v20261224` Galleries):** **eXoDOS Favorites Top 360** `353 / 360` (`98.1%`, `353 / 358` = `98.6%` excluding 2 upstream archive defects; `17 / 17` multi-CD incl. live `Ctrl+F4` lazy Disc 2 swap; `3 / 3` ZIP64 `>= 4 GB`) and **eXoWin3x Top 100** `100 / 100` (`100%`) with stock Windows 3.1 `S3VSND.DRV` / `S3TRIO.DRV` (`fastmmio=on`), 64×64 hardware cursor, and SB16 audio.

> [!NOTE]
> **Latest Release & Active Branches**
> - **Latest Release (`v20261230` — 8-stage DDR3):** https://github.com/flynnsbit/z486_MiSTer/releases/tag/v20261230
> - **`eXoDOS` Core Branch (default / this README):** [flynnsbit/z486_MiSTer (`exodos-native`)](https://github.com/flynnsbit/z486_MiSTer/tree/exodos-native) / [`exodos-20261228`](https://github.com/flynnsbit/z486_MiSTer/tree/exodos-20261228)
> - **`eXoWin3x` S3-Accel Core Branch:** [flynnsbit/z486_MiSTer (`exowin3x-20261228`)](https://github.com/flynnsbit/z486_MiSTer/tree/exowin3x-20261228) *(legacy 6-stage SDRAM branch: [`exodos-win3x-s3accel`](https://github.com/flynnsbit/z486_MiSTer/tree/exodos-win3x-s3accel))*
> - **`z486` 8-Stage CPU Submodule Branch:** [flynnsbit/z486 (`exodos-20261228`)](https://github.com/flynnsbit/z486/tree/exodos-20261228)
> - **Unified `MiSTer_exo` Main Branch:** [flynnsbit/Main_MiSTer (`exowin3x-zip-loader`)](https://github.com/flynnsbit/Main_MiSTer/tree/exowin3x-zip-loader)
> - *Forked from [janisc/z486_MiSTer](https://github.com/janisc/z486_MiSTer) (`native-vga`), [nand2mario/z486_MiSTer](https://github.com/nand2mario/z486_MiSTer) (`20261228`), [nand2mario/z486](https://github.com/nand2mario/z486) (`20261228`), and [MiSTer-devel/Main_MiSTer](https://github.com/MiSTer-devel/Main_MiSTer).*

---

## Why This Fork? (Unique Features)

Features unique to these `eXoDOS` / `eXoWin3x` cores that don't exist together in any other MiSTer x86 core or branch:

- **Native Direct-`.zip` eXoDOS & eXoWin3x Loader (`MiSTer_exo`):** Launch untouched eXoDOS v6 and eXoWin3x `.zip` archives straight from SD, USB, or NAS with zero PC conversion — auto-parses `dosbox.conf`, builds persistent per-game `c.vhd` containers, live-swaps Multi-CDs via `Ctrl+F4`, and includes open-source DOSBox-parity `Z:\` tools (`MOUNT`, `IMGMOUNT`, `CYCLES`, `CONFIG`, `MIXER`, `R200FIX`).
- **FPGA S3 Vision864 / Trio64 8514/A 2D Hardware Accelerator + 64×64 Hardware Cursor (`s3_accel.sv`):** Full hardware-accelerated Windows 3.1 (`S3VSND.DRV` / `S3TRIO.DRV`, `fastmmio=on`) up to `1024×768`, plus OSD-selectable multi-card VBIOS switching (`ET4000AX` / `S3 Trio64` / `S3 Vision864` / `VGA`) and S3 Mode 13h / interlaced VBE fixes.
- **Hardware Pause in OSD (`status[101]`):** Clean instruction-boundary CPU freeze, PIT freeze, and audio mute while the MiSTer OSD is open (keeping video and IDE live so switching games or discs never corrupts open filesystems).
- **8-Stage DDR3 `z486` + 31 kHz Native VGA CRT + DDR3 GUS / S3 (No SDRAM Needed):** Combines upstream `20261228`'s 8-stage DDR3 core with `janisc`'s 31 kHz native VGA/SVGA dot-clock output (real refresh rates & sync polarities up to `1024×768`; 15 kHz TV downscaler omitted for ALM headroom) and either DDR3-backed GUS (`eXoDOS`) or S3 2D acceleration (`eXoWin3x`) with **zero SDRAM daughterboard required**.
- **Exclusive CPU & Audio Compatibility Fixes:** Origin `JEMM` V86 expand-down `TSS.SS0` fix (*Wing Commander III/IV*, *Privateer*, *Pacific Strike*), SB16 DSP `0x22A` destructive-read fix, GUS GF1 IRQ-clear fix, and 7 OPL3 RTL fixes.

---

## What Changed to Make Unmodified eXo `.zip`s Run Natively

### 1. Direct-`.zip` Container Loader (`MiSTer_exo` — unified `Main_MiSTer`)
- **One side-by-side binary (`/media/fat/MiSTer_exo`):** Scoped via `MiSTer.ini` to `[eXoDOS]`, `[eXoWin3x]`, and `[Z486]`, leaving stock `/media/fat/MiSTer` untouched.
- **Automatic `dosbox.conf` parsing:** Inspects each untouched `.zip` and `!dos/<ShortDir>/dosbox.conf` (or `!win3x/<ShortDir>/dosbox.conf`) at launch to auto-configure Video Card (`ET4000AX` / `S3 Trio64` / `S3 Vision864` / `VGA`), RAM size, CPU speed/cycles, SB16/GUS/MIDI mode, and Boot Order.
- **Isolated persistent `c.vhd` containers:** Builds a per-game FAT16 (`<= 512 MB`) or FAT32 `c.vhd` (plus on-the-fly FAT12 floppies & ISO9660 CDs) inside an LRU-managed local cache so in-game saves & settings persist across launches. Immediately holds core reset during ZIP extraction and resets the PS/2 controller cleanly on warm switches.
- **Lazy Multi-CD + Live `Ctrl+F4` Disc Swapping:** Extracts Disc 1 immediately and defers Disc 2+ until you press **`Ctrl+F4`** (or invoke guest `IMGMOUNT`), extracting and hot-swapping discs live on `IDE 1-0` (with ATAPI `MODE SENSE (10)` SFF-8020i and single-track lead-out fixes in `ide_cdrom.cpp`).
- **DOSBox Compatibility Automation (`EXODOS_ENGINE_VER 9` / `EXOWIN_ENGINE_VER 5`):**
  - Auto-skips `EMM386.EXE` for Origin `JEMM.OVL` and `DOS4GVM` virtual-memory games (matching DOSBox plain XMS) and guards `MSCDEX /E` behind `use_ems`.
  - Matches real-mode Sierra `SNDBLAST.DRV` titles with `cycles=auto` to `15 MHz` (`5000` cycles).
  - Auto-detects Windows 3.1 `S3TRIO.DRV` vs `S3VSND.DRV`, applies an in-memory 2-byte `RUNEXIT.EXE` fix, handles hybrid Mac/PC CDs, and mirrors VBIOS to dual DDR3 addresses (`0x300C0000` + `0x30100000`).

### 2. New FPGA Hardware & RTL Upgrades (`z486_MiSTer` + `z486`)
Because Cyclone V (`41,910` ALMs) cannot fit both Gravis UltraSound and S3 2D acceleration simultaneously, the release ships **two dedicated `85.0 / 42.5 MHz` split-clock cores** (both running guest RAM on **64-bit HPS DDR3 with zero SDRAM daughterboard required**, and both closed at **`0.000` Hold / Recovery / Removal / MPW TNS across all 4 corners and all 9 clock domains**):

- **`eXoDOS` Core ([`exodos-20261228`](https://github.com/flynnsbit/z486_MiSTer/tree/exodos-20261228) / [`exodos-native`](https://github.com/flynnsbit/z486_MiSTer/tree/exodos-native)):**
  - 85 MHz 8-stage `z486` (macro-fusion, 16 KB 64B VIPT L1I/L1D caches, 512-entry M10K BTB, compact single-ALU x87 FPU, BRAM PM ROM, CPUID) backed by 64-bit HPS DDR3 (`ddr3_guest_backend.sv`, up to 128 MB, zero SDRAM required).
  - Full `ascal` polyphase scaling + OSD-selectable **S3 Trio64 / ET4000AX / S3 Vision864 / VGA** with direct DDR3 VBIOS loader.
  - Coexisting **Sound Blaster 16 (`A220 I7 D1 H5 P330 T6`) + Gravis UltraSound (`ULTRASND=240,3,3,5,5`) + OPL3 + MPU-401 / MT32-Pi + Redbook CD-Audio** (HDMI, analog, and TOSLINK audio native in FPGA).
- **`eXoWin3x` Core ([`exowin3x-20261228`](https://github.com/flynnsbit/z486_MiSTer/tree/exowin3x-20261228)):**
  - Dedicated Windows 3.1 core trading GUS & polyphase filters (`MISTER_NEAREST_ONLY=1`) for full **S3 Vision864 / Trio64 8514/A 2D hardware acceleration (`s3_accel.sv`)** (I/O + MMIO + `PIX_TRANS` + 512-entry M10K FIFO + parallel QWORD fills) and **64×64 2bpp hardware cursor** up to `1024×768` (8/15/16/24/32bpp) + SB16 + 64-bit HPS DDR3 guest RAM.
- **Hardware Pause in OSD (`status[101]`, default On):**
  - Clean instruction-boundary CPU freeze (`cpu_throttle.sv` `EX_IDLE` hold), PIT freeze, and audio mute whenever the MiSTer OSD (`Win+F12` / `F12`) is open, keeping VGA scanout and `hps_io`/IDE live so switching games/drives never corrupts open filesystems.
- **Key RTL & CPU Fixes:**
  - **64-bit HPS DDR3 Guest RAM (`ddr3_guest_backend.sv`):** Maps up to 128 MB of guest physical RAM at `0x2800_0000..0x2FFF_FFFF` (cleanly separated from `ascal`, SHMEM, GUS, and SVGA VRAM) with a 4-entry 64-bit write-combining FIFO and split-burst critical-word-first 64B cache-line fills.
  - **SB16 DSP `0x22A` destructive-read fix (`iobus_adapter.sv`):** Latches `io_readdata` on cycle `T+2` before `opl_wait` ISA pacing countdown so DSP version `04.05` and read streams are never corrupted.
  - **GUS GF1 `chan_cmp_l2` IRQ-clear fix (`gf1.v`):** Eliminates wave/ramp IRQ clear shoot-through in DOOM/DMX GUS drivers.
  - **S3 & VGA video fixes (`vga.v`, `svga_linebuf.sv`, `main_memory.sv`):** S3 Mode 13h ET4000 `0x3CD`/`0x3CB`/`ATC 16h–17h` register gating (*Alien Carnage*), `CR42[5]` interlaced VBE `1024×768` progressive deinterlacing (*Afterlife*), 1px right-edge (`dotdiv` phase) & top-row (`CR16=0`) blanking fixes, and uncached `>= 128 MB` S3 LFB/MMIO + `>= 4 MB` VRAM sizing fixes.
  - **7 OPL3 RTL fixes:** Bank 1 4-op `connection_sel[5]`, timer `irq_rst`/`start_timer`, vibrato rate & signed phase, pipelined AM tremolo, and `NEW=0` +6 dB gain fix.
  - **`z486` 8-stage CPU fixes (`flynnsbit/z486@77272c9`):** V86 → Ring-0 expand-down `TSS.SS0` stack check fix in `pseq_ss_tss` (Origin `JEMM`: *Wing Commander III/IV*, *Privateer*, *Pacific Strike*), upstream 16-bit stack `POP [ESP+disp]` EA hazard fix (`pop16_sp_haz`, `X-32VM`: *Comanche 3*, *Ishar 3*, *Noctropolis*, *Pirates! Gold*), and S3 8514/A I/O port store-drain exemption.

### 3. Open-Source DOSBox-Parity Guest Utilities (`exo_oss_tools.zip` → `Z:\`)
Native open-source guest utilities built into `Z:\` allow untouched eXoDOS / eXoWin3x `run.bat` scripts to talk directly to the MiSTer core just like DOSBox:
- **`MOUNT` & `IMGMOUNT`:** Mount, unmount, and hot-swap CD-ROM (`BIN/CUE/ISO`) and floppy images via `IDE` / `SUBST`, honoring custom drive letters (`D:`–`Y:`).
- **`CYCLES`, `CONFIG`, `MIXER`, `VER`, `BOOT`, `LOADFIX`, `CHOICE`, `EXOSH`:** Native drop-ins for DOSBox batch commands (CPU speed throttling, MT-32 / SC-55 MIDI routing, DOS version reporting, booter disks, low-memory adjustment).
- **`R200FIX.COM`:** Runtime Borland Turbo Pascal 7 CRT `Runtime Error 200` + Microsoft EXEPACK guard (with LZEXE/PKLITE exclusion), paired with FreeDOS `CTMOUSE /P /R2`, `XCDROM.SYS` (3.7 KB open-source ATAPI CD driver), `SHSUCDX`, `SOFTMPU`, and `SBCTL.EXE`.

---

## Install on MiSTer FPGA

> [!IMPORTANT]
> **100% Open-Source Releases:** This repository, its GitHub Releases, and its `downloader.ini` databases distribute **only open-source binaries** (`.rbf` cores, `MiSTer_exo`, LGPL Bochs `boot0.rom`, and `exo_oss_tools.zip`). Commercial VGA BIOS ROMs, Gravis UltraSound drivers/patches, and Microsoft MS-DOS 7.1 system files are **not redistributed** — generate them locally in one command from your own eXoDOS folder and MS-DOS 7.1 media in **Step 2** below.

### Step 1: Install the Open-Source Cores & `MiSTer_exo` via `downloader.ini` (Recommended)

1. Add the unified **`[flynnsbit/exodos]`** database to `/media/fat/downloader.ini`:
   ```ini
   [flynnsbit/exodos]
   db_url = https://raw.githubusercontent.com/flynnsbit/z486_MiSTer/exodos-native/downloader/exodos.json.zip
   ```
   *(If you only want eXoWin3x, use `[flynnsbit/exowin3x]` with `https://raw.githubusercontent.com/flynnsbit/z486_MiSTer/exodos-win3x-s3accel/downloader/exowin3x.json.zip`.)*

2. Run **Scripts → `downloader`** (or `update_all`) on your MiSTer. This installs the open-source core files (no SDRAM daughterboard required):
   - `/media/fat/_Computer/eXoDOS_20261230.rbf` — eXoDOS 8-stage DDR3 FPGA core (S3 Trio64/ET4000AX + SB16 + GUS + OSD Pause)
   - `/media/fat/_Computer/eXoWin3x_20261230.rbf` — eXoWin3x 8-stage DDR3 FPGA core (S3 Vision864/Trio64 2D Accel + HGC + SB16 + OSD Pause)
   - `/media/fat/MiSTer_exo` — unified Direct-`.zip` Main binary *(leaves stock `/media/fat/MiSTer` untouched)*
   - `/media/fat/games/Z486/boot0.rom` — LGPL Bochs system BIOS *(existing file preserved)*
   - `/media/fat/games/Z486/exo_oss_tools.zip` — open-source `Z:\` tools, FreeDOS MBR, `vbr_fat16.bin`, and open-source DOS drivers

*(Prefer manual install? Download the open-source assets directly from [**Releases (`v20261230`)**](https://github.com/flynnsbit/z486_MiSTer/releases/latest) into the same paths under `/media/fat/`.)*

### Step 2: Generate Your Local VGA ROMs & Base Containers (`scripts/build_exo_assets.py`)

Run the included zero-dependency Python 3 script ([`scripts/build_exo_assets.py`](scripts/build_exo_assets.py) — Python 3.8+ standard library only; works on Windows, macOS, and Linux) against your own local **eXoDOS v6** directory and **MS-DOS 7.1** source:

```bash
python3 scripts/build_exo_assets.py \
  --exodos "/path/to/eXoDOS" \
  --dos-source "/path/to/win95_osr2_or_win98se_or_dos98.vhd" \
  --out ./mister_z486_assets
```

**Accepted `--dos-source` inputs** (any one of):
- A Windows 95 OSR2 (`4.00.1111`) or Windows 98 SE floppy/CD folder (`Boot.img` + `Disk*.img`, or a `WIN95/` / `WIN98/` `.CAB` directory),
- An existing MiSTer MS-DOS 7.1 / Win98 `.vhd` (e.g., `BOOT-DOS98.vhd`),
- A standalone `Boot.img` floppy *(omit `EMM386.EXE`/`SETVER.EXE` with a warning)*, or a plain folder of MS-DOS 7.1 files.

**What the builder generates into `./mister_z486_assets/`** (copy all 5 files to `/media/fat/games/Z486/` on your MiSTer SD card):

| Generated File | Source Used Locally | Notes |
|---|---|---|
| `boot1.rom` | `<eXoDOS>/eXo/emulators/86Box/Roms/video/et4000w32/boot1.rom` | ET4000AX V8.00N VGA BIOS (`32 KB`, MD5 `4167d7806d036df1ec3aaea836f5c5df`) |
| `s3-vision864.rom` | `<eXoDOS>/eXo/emulators/86Box/Roms/video/s3/bahamas64.bin` | Phoenix S3 Vision864 VGA BIOS (`32 KB`, MD5 `d7bc6e0584c7466407c399b495dab25c`) |
| `s3-trio64.rom` | `<eXoDOS>/eXo/emulators/86Box/Roms/video/s3/86c764x1.bin` | Phoenix S3 Trio64 VGA BIOS (`32 KB`, MD5 `77a0129e238cee7d2ec3bc92285b8c12`) |
| `exodos_base.zip` | `--dos-source` + `exo_oss_tools.zip` + `<eXoDOS>` GUS bank | MS-DOS 7.1 + FAT32 VBR0/VBR2 + `Z:\` tools + 3.7 KB open-source `XCDROM.SYS` + GUS drivers & 190 `.PAT` patches |
| `exowin3x_base.zip` | `--dos-source` + `exo_oss_tools.zip` | W3XSTART-patched MS-DOS 7.1 + open-source drivers for Windows 3.1 on FAT32 |

> [!TIP]
> - Run with `--exodos` alone (omitting `--dos-source`) to extract just the 3 VGA BIOS ROMs from your eXoDOS folder.
> - Pass `--oss-tools /path/to/exo_oss_tools.zip` to run completely offline (otherwise the script fetches `exo_oss_tools.zip` from `v20261230` automatically).

### Step 3: Scope `MiSTer_exo` in `/media/fat/MiSTer.ini`

Add these sections to `/media/fat/MiSTer.ini` so only `eXoDOS`, `eXoWin3x`, and `Z486` use `MiSTer_exo`:
```ini
[eXoDOS]
main=MiSTer_exo
exodos_cache_gb=32
exodos_cache_dir=cache/exodos
exowin_cache_gb=32
exowin_cache_dir=cache/exowin3x

[eXoWin3x]
main=MiSTer_exo
exodos_cache_gb=32
exodos_cache_dir=cache/exodos
exowin_cache_gb=32
exowin_cache_dir=cache/exowin3x

[Z486]
main=MiSTer_exo
exodos_cache_gb=32
exodos_cache_dir=cache/exodos
exowin_cache_gb=32
exowin_cache_dir=cache/exowin3x
```

---

## How to Load eXoDOS & eXoWin3x Games Directly from `.zip` Files

### 1. Place Your Unmodified `.zip` Files (SD Card, USB, or NAS/CIFS)

Copy or CIFS-mount your untouched **eXoDOS v6** (`eXo/eXoDOS/`) and/or **eXoWin3x** (`eXo/eXoWin3x/`) directories under `/media/fat/games/Z486/` (or anywhere accessible to MiSTer):

```text
/media/fat/games/Z486/
├── boot0.rom                  # LGPL Bochs BIOS (installed in Step 1)
├── boot1.rom                  # ET4000AX VGA BIOS (generated in Step 2)
├── s3-trio64.rom              # S3 Trio64 VGA BIOS (generated in Step 2)
├── s3-vision864.rom           # S3 Vision864 VGA BIOS (generated in Step 2)
├── exodos_base.zip            # eXoDOS base container (generated in Step 2)
├── exowin3x_base.zip          # eXoWin3x base container (generated in Step 2)
├── eXoDOS/
│   ├── !dos/                  # Recommended: eXoDOS v6 dosbox.conf metadata tree
│   ├── DOOM (1993).zip
│   ├── Circle of Blood (1996).zip
│   └── Afterlife (1996).zip
└── eXoWin3x/
    ├── !win3x/                # Recommended: eXoWin3x dosbox.conf metadata tree
    ├── Chip's Challenge (1991).zip
    ├── Comix Zone (1995).zip
    └── SimCity 2000 - CD Collection (1993).zip
```

> [!TIP]
> **NAS / CIFS Streaming:** You don't need to store hundreds of gigabytes on your MiSTer SD card. Mount your NAS share read-only at `/media/fat/games/Z486/eXoDOS` — `MiSTer_exo` extracts only the active game's `c.vhd` + Disc 1 into `/media/fat/cache/exodos/` on your local SD card and manages space automatically via the LRU cache budget (`exodos_cache_gb=32`).

### 2. Launch Any Game `.zip`

1. Launch **Computer → `eXoDOS`** (MS-DOS) or **Computer → `eXoWin3x`** (Windows 3.1).
2. Open the MiSTer OSD (**`Win+F12`** / **`F12`**) → **IDE 0-0** *(Hardware Pause automatically freezes the CPU, PIT, and audio while the OSD is open)*.
3. Browse to `eXoDOS/` or `eXoWin3x/` and select any **`.zip`** archive.
4. On first launch, an OSD progress bar builds an isolated persistent `c.vhd` + extracts Disc 1 (if CD-ROM) into `/media/fat/cache/`, auto-configures FPGA hardware from `dosbox.conf`, mounts **IDE 0-0 / IDE 1-0 / FDD 0**, and boots straight into the game.
5. **Subsequent launches are instant** and preserve all saves and high scores.
6. **Multi-CD / Multi-Floppy Swapping:** Press **`Ctrl+F4`** during gameplay to lazily extract and hot-swap to the next CD on `IDE 1-0` (or pick a disc manually in OSD → **IDE 1-0**). Use **`Shift+Ctrl+F4`** for multi-floppy swapping.

### `MiSTer.ini` Options

| Option | Default | Description |
|---|---|---|
| `main` | `MiSTer` | Set `main=MiSTer_exo` under `[eXoDOS]` / `[eXoWin3x]` / `[Z486]` to enable Direct-`.zip` loading |
| `exodos_cache_gb` | `32` | LRU cache budget in GiB for extracted eXoDOS games & CDs |
| `exodos_cache_dir` | `cache/exodos` | Relative (under `/media/fat/`) or absolute cache directory for eXoDOS |
| `exowin_cache_gb` | `32` | LRU cache budget in GiB for extracted eXoWin3x games & CDs |
| `exowin_cache_dir` | `cache/exowin3x` | Relative (under `/media/fat/`) or absolute cache directory for eXoWin3x |
| `exodos_base_zip` / `exowin_base_zip` | *(auto)* | Optional explicit paths to base container `.zip` files |

---

## Real MiSTer FPGA Verification Galleries

> **Browse Full Contact-Sheet Galleries** *(hosted on release assets so `git clone` stays tiny)*:
> - [**Full Verification Gallery Hub (`docs/GALLERY.md`)**](docs/GALLERY.md)
> - [**eXoDOS Top 360 Real-FPGA Gallery — All 12 Sheets (`353 / 360`)**](docs/GALLERY_EXODOS.md)
> - [**eXoWin3x Full Gallery — Real-FPGA Top 100 (4 Sheets) + Full 1,138-Game Sweep (12 Sheets)**](docs/GALLERY_EXOWIN3X.md)

### eXoDOS Favorites Top 360 (`353 / 360` = `98.1%` Real-Silicon Verified)

![eXoDOS Real MiSTer FPGA Hardware Gallery](docs/exodos/exodos_gallery_sheet4_mister_fpga_hw.png)

### eXoWin3x Top 100 (`100 / 100` Real-Silicon Verified — Direct `.zip`)

| *Chip's Challenge* (1991) | *Full Tilt! Pinball* (1996) — CD-Audio |
|---|---|
| ![Chip's Challenge Direct ZIP](docs/exowin3x/chips_challenge_zip.png) | ![Full Tilt Pinball Direct ZIP](docs/exowin3x/full_tilt_pinball_zip.png) |
| *Comix Zone* (1995) — WinG | *SimCity 2000: CD Collection* (1993) — `1024×768` |
| ![Comix Zone Direct ZIP](docs/exowin3x/comix_zone_zip.png) | ![SimCity 2000 1024x768](docs/exowin3x/simcity2000_1024x768.png) |

![eXoWin3x Top 100 Contact Sheet](docs/exowin3x/exowin3x_contact_sheet_1.png)
