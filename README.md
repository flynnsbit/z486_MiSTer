# eXoDOS & eXoWin3x for MiSTer FPGA (`z486_MiSTer`)

Run unmodified **eXoDOS v6** (MS-DOS) and **eXoWin3x** (Windows 3.1) game `.zip` archives directly on MiSTer FPGA — straight from your SD card, USB drive, or NAS — with **zero PC conversion** and **zero modifications to your `.zip` archives**.

Powered by two purpose-built 85 MHz Cyclone V `z486` cores (`eXoDOS` and `eXoWin3x`) paired with a single unified **`MiSTer_exo`** Direct-`.zip` launcher ([`flynnsbit/Main_MiSTer@exowin3x-zip-loader`](https://github.com/flynnsbit/Main_MiSTer/tree/exowin3x-zip-loader)):

- **Real-Hardware Verified:**
  - **eXoDOS Favorites Top 360:** **`353 / 360` (`98.1%`)** verified directly on real MiSTer Cyclone V FPGA silicon (**`353 / 358` = `98.6%`** excluding 2 upstream eXoDOS v6 / 1983 DOS-binary issues) across `110.39 GB` of untouched `.zip` archives.
  - **eXoWin3x Top 100:** **`100 / 100` (`100%`)** verified directly on real MiSTer FPGA silicon with stock Windows 3.1 `S3VSND.DRV` + `VDDS3VSN.386` (`fastmmio=on`), 64×64 hardware cursor, and SB16 audio.
- **Two Dedicated Cores, One Unified Launcher:**
  - **`eXoDOS` ([`exodos-native`](https://github.com/flynnsbit/z486_MiSTer/tree/exodos-native)):** 85 MHz `z486` (16 KB L1I/L1D, GShare, pipelined x87 FPU) + OSD-selectable **S3 Trio64 / ET4000AX / S3 Vision864 / VGA** + coexisting **Sound Blaster 16 (`A220 I7 D1 H5`) + Gravis UltraSound (`240/D3/I5`) + OPL3 + MPU-401 / MT32-Pi + Redbook CD-Audio** + **Hardware Pause in OSD**.
  - **`eXoWin3x` ([`exodos-win3x-s3accel`](https://github.com/flynnsbit/z486_MiSTer/tree/exodos-win3x-s3accel)):** Dedicated Windows 3.1 core trading GUS & 15 kHz TV downscaling for full **S3 Vision864 / Trio64 8514/A 2D hardware acceleration (`s3_accel.sv`)** and **64×64 2bpp hardware cursor** up to `1024×768` (8/15/16/24/32bpp) + SB16 + Hardware Pause in OSD.
- **Direct-`.zip` Container Loader (`MiSTer_exo`):**
  - Reads each game's untouched `.zip` and `!dos/<ShortDir>/dosbox.conf` (or `!win3x/<ShortDir>/dosbox.conf`) and auto-configures Video Card, RAM size, CPU speed, GUS/SB16, MIDI synth mode, and Boot Order.
  - Builds an isolated persistent FAT16/FAT32 `c.vhd` (preserving in-game saves & configs) with native `Z:\` DOSBox-compatible tools (`MOUNT`, `IMGMOUNT`, `CONFIG`, `MIXER`, `CYCLES`, `VER`, `BOOT`, `LOADFIX`, `EXOSH`, `R200FIX`).
  - **Lazy Multi-CD Extraction + Live `Ctrl+F4` Disc Swapping:** Multi-CD games extract Disc 1 immediately and defer Disc 2+ until you press **`Ctrl+F4`** (or invoke guest `Z:\IMGMOUNT`), extracting and hot-swapping discs live on `IDE 1-0`.

> [!NOTE]
> **Fork Lineage & Repositories**
> - **FPGA Core (this repo):** [flynnsbit/z486_MiSTer](https://github.com/flynnsbit/z486_MiSTer) (`exodos-native` & `exodos-win3x-s3accel`), forked from [janisc/z486_MiSTer](https://github.com/janisc/z486_MiSTer) (`native-vga`) and upstream [nand2mario/z486_MiSTer](https://github.com/nand2mario/z486_MiSTer).
> - **CPU Submodule (`src/z486`):** [flynnsbit/z486](https://github.com/flynnsbit/z486/tree/exodos-s3-mmio) (`exodos-s3-mmio`), forked from [nand2mario/z486](https://github.com/nand2mario/z486).
> - **Unified Direct-`.zip` Main Binary (`MiSTer_exo`):** [flynnsbit/Main_MiSTer](https://github.com/flynnsbit/Main_MiSTer/tree/exowin3x-zip-loader) (`exowin3x-zip-loader`), forked from [MiSTer-devel/Main_MiSTer](https://github.com/MiSTer-devel/Main_MiSTer).

---

## Install on MiSTer FPGA

### Option 1: Automatic Install via `downloader.ini` (Recommended)

1. Add the unified **`[flynnsbit/exodos]`** database to `/media/fat/downloader.ini`:
   ```ini
   [flynnsbit/exodos]
   db_url = https://raw.githubusercontent.com/flynnsbit/z486_MiSTer/exodos-native/downloader/exodos.json.zip
   ```
   *(If you only want eXoWin3x, you can instead use `[flynnsbit/exowin3x]` pointing to `https://raw.githubusercontent.com/flynnsbit/z486_MiSTer/exodos-win3x-s3accel/downloader/exowin3x.json.zip`.)*

2. Run **Scripts → `downloader`** (or `update_all`) on your MiSTer. The unified DB installs:
   - `/media/fat/_Computer/eXoDOS_20261224.rbf` — eXoDOS FPGA core (S3 Trio64/ET4000AX + SB16 + GUS + OSD Pause)
   - `/media/fat/_Computer/eXoWin3x_20261224.rbf` — eXoWin3x FPGA core (S3 Vision864/Trio64 2D Accel + HGC + SB16 + OSD Pause)
   - `/media/fat/MiSTer_exo` — unified Direct-`.zip` Main binary *(leaves stock `/media/fat/MiSTer` untouched)*
   - `/media/fat/games/Z486/exodos_base.zip` — MS-DOS 7.1 + native `Z:\` DOSBox tools + GUS patches base container
   - `/media/fat/games/Z486/exowin3x_base.zip` — MS-DOS 7.1 `W3XSTART` Windows 3.1 base container
   - `/media/fat/games/Z486/s3-trio64.rom` & `s3-vision864.rom` — S3 Trio64 & Phoenix S3 Vision864 VGA BIOS ROMs
   - `/media/fat/games/Z486/boot0.rom` & `boot1.rom` — system BIOS & ET4000AX VGA BIOS *(existing files preserved)*

3. Scope `MiSTer_exo` strictly to these cores in `/media/fat/MiSTer.ini`:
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

### Option 2: Manual Install from GitHub Releases

Download the assets from the [**Releases page**](https://github.com/flynnsbit/z486_MiSTer/releases/latest), place them under `/media/fat/` matching the paths above, and add the `[eXoDOS]` / `[eXoWin3x]` / `[Z486]` sections to `/media/fat/MiSTer.ini`.

---

## How to Load eXoDOS & eXoWin3x Games Directly from `.zip` Files

### 1. Place Your Unmodified `.zip` Files (SD Card, USB, or NAS/CIFS)

Copy or CIFS-mount your untouched **eXoDOS v6** (`eXo/eXoDOS/`) and/or **eXoWin3x** (`eXo/eXoWin3x/`) directories under `/media/fat/games/Z486/` (or anywhere accessible to MiSTer):

```text
/media/fat/games/Z486/
├── boot0.rom
├── boot1.rom                  # ET4000AX VGA BIOS (auto-selected when Video Card = ET4000AX)
├── s3-trio64.rom              # Auto-selected for eXoDOS S3 Trio64 games
├── s3-vision864.rom           # Auto-selected for eXoWin3x S3 Vision864 games
├── exodos_base.zip
├── exowin3x_base.zip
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
> **NAS / CIFS Streaming:** You don't need to store hundreds of gigabytes on your MiSTer SD card. Mount your NAS eXoDOS share read-only at `/media/fat/games/Z486/eXoDOS` — `MiSTer_exo` extracts only the active game's `c.vhd` + Disc 1 into `/media/fat/cache/exodos/` on your local SD card and automatically manages space via an LRU cache budget (`exodos_cache_gb=32`).

### 2. Launch Any Game `.zip`

1. Launch **Computer → `eXoDOS`** (for MS-DOS games) or **Computer → `eXoWin3x`** (for Windows 3.1 games).
2. Open the MiSTer OSD (**F12**) → **IDE 0-0** *(Hardware Pause automatically freezes the CPU, PIT, and audio while the OSD is open)*.
3. Browse to your `eXoDOS/` or `eXoWin3x/` folder and select any **`.zip`** archive.
4. On first launch, an OSD progress bar builds an isolated persistent `c.vhd` + extracts Disc 1 (if CD-ROM) into `/media/fat/cache/`, auto-configures the FPGA hardware from `dosbox.conf`, mounts **IDE 0-0 / IDE 1-0 / FDD 0**, and boots straight into the game!
5. **Subsequent launches are instant** and keep all saves/high scores intact.
6. **Multi-CD Disc Swapping:** Press **`Ctrl+F4`** at any time during gameplay (identical to DOSBox) to lazily extract and hot-swap to the next CD in the queue (or open OSD → **IDE 1-0** to select a disc manually). Use **`Shift+Ctrl+F4`** for multi-floppy swapping.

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

### eXoDOS Favorites Top 360 (`353 / 360` = `98.1%` Real-Silicon Verified)

![eXoDOS Real MiSTer FPGA Hardware Gallery](docs/exodos/exodos_gallery_sheet4_mister_fpga_hw.png)

### eXoWin3x Top 100 (`100 / 100` Real-Silicon Verified — Direct `.zip`)

| *Chip's Challenge* (1991) | *Full Tilt! Pinball* (1996) — CD-Audio |
|---|---|
| ![Chip's Challenge Direct ZIP](docs/exowin3x/chips_challenge_zip.png) | ![Full Tilt Pinball Direct ZIP](docs/exowin3x/full_tilt_pinball_zip.png) |
| *Comix Zone* (1995) — WinG | *SimCity 2000: CD Collection* (1993) — `1024×768` |
| ![Comix Zone Direct ZIP](docs/exowin3x/comix_zone_zip.png) | ![SimCity 2000 1024x768](docs/exowin3x/simcity2000_1024x768.png) |

![eXoWin3x Top 100 Contact Sheet](docs/exowin3x/exowin3x_contact_sheet_1.png)

---

## Key Hardware & Core Improvements

### CPU (`flynnsbit/z486@2ae41f1`, based on `nand2mario/z486` 20261222)
- **16 KB L1I/L1D, GShare branch predictor, pipelined 64-bit x87 FPU, BRAM PM ROM, CPUID.**
- **16-bit Stack `POP [ESP+disp]` EA Hazard Fix (`497f7b1`):** Fixes X-32VM `#GP(0x0010)` crashes (*Beneath a Steel Sky*, *Comanche 3*, *Ishar 3*, *Noctropolis*, *Pirates! Gold*).
- **V86 → Ring-0 Expand-Down `TSS.SS0` Fix (`2ae41f1`):** Fixes `pseq_ss_tss` triple faults under Origin `JEMM.OVL` (*Wing Commander III*, *Wing Commander IV*, *Privateer*, *Pacific Strike*).
- **Uncached Device-Page Range (`6ca7fd1`):** Keeps physical addresses `>= 128 MB` (`0x0800_0000+`, including S3 VLB `0x7300_0000` and PCI LFB/MMIO) uncached for clean LFB reads.
- **Registered Instruction-Boundary `pause_req` (`e2cbfe5`):** Zero critical-path impact; freezes CPU cleanly on `EX_IDLE` boundaries when the MiSTer OSD is open.

### Video, Audio, & SoC (`flynnsbit/z486_MiSTer@96e21fa` / `03086f7`)
- **S3 Mode 13h ET4000 `0x3CD`/`0x3CB`/`ATC 16h–17h` Gating (`96e21fa`):** Prevents ET4000/VGAKIT chip probes from redirecting Mode 13h writes off-screen on S3 (*Alien Carnage*).
- **S3 `CR42[5]` Interlaced VBE Deinterlacing (`96e21fa`):** Converts `s3-trio64.rom` interlaced VBE `0x105` (`1024×768×8bpp`) CRTC timings cleanly into progressive `1024×768` scanout (*Afterlife*).
- **S3 Vision864 / Trio64 8514/A 2D Accelerator + 64×64 HGC (`s3_accel.sv`, `svga_linebuf.sv`):** Full 8514/A I/O + MMIO + `PIX_TRANS` + 512-entry M10K FIFO + parallel QWORD fills on `eXoWin3x`.
- **SB16 Destructive DSP `0x22A` Read-Capture Fix (`96e36e2`):** Latches `io_readdata` before `opl_wait` ISA pacing countdown so DSP version `04.05` and read streams are never corrupted.
- **GUS GF1 `chan_cmp_l2` IRQ Clear Fix (`f05d747`):** Eliminates wave/ramp IRQ clear shoot-through in DOOM/DMX GUS drivers.
- **Hardware Pause in OSD (`3e2fe37`, `status[101]` default On):** Freezes CPU + PIT and mutes audio cleanly whenever the MiSTer OSD is open while keeping VGA scanout and `hps_io`/IDE live.

### Direct-`.zip` Loader (`flynnsbit/Main_MiSTer@e59387e` — `EXODOS_ENGINE_VER 9`)
- Auto-detects `eXoDOS` vs `eXoWin3x` `.zip` archives, parses `dosbox.conf`, generates exact `CONFIG.SYS` / `AUTOEXEC.BAT`, and builds FAT16 (`<= 512 MB`) or FAT32 isolated VHDs + on-the-fly FAT12 floppies & ISO9660 CDs.
- Automatic compatibility parity with DOSBox: skips `EMM386.EXE` for Origin `JEMM.OVL` and `DOS4GVM` virtual-memory games (matching DOSBox plain XMS), uses `use_ems` for `MSCDEX /E`, sets real-mode Sierra `SNDBLAST.DRV` titles with `cycles=auto` to 15 MHz (`5000` cycles, matching DOSBox real-mode `cycles=auto`), and fixes ATAPI single-track lead-out numbering in `ide_cdrom.cpp`.
