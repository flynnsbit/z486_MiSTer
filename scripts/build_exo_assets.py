#!/usr/bin/env python3
"""Build MiSTer eXoDOS & eXoWin3x local assets (VGA ROMs + base containers)
from your own local eXoDOS v6 collection and MS-DOS 7.1 media.

Why this script exists:
  The public flynnsbit/z486_MiSTer release & downloader DB only distribute
  100% open-source files (.rbf cores, MiSTer_exo, LGPL Bochs boot0.rom, and
  exo_oss_tools.zip). Commercial VGA BIOS ROMs, Gravis UltraSound drivers/
  patches, and Microsoft MS-DOS 7.1 binaries are NOT redistributed on GitHub.

What this script generates into --out (copy directly to /media/fat/games/Z486/):
  1. From your local --exodos folder:
     - boot1.rom         (ET4000AX V8.00N VGA BIOS from 86Box ROMs)
     - s3-vision864.rom  (Phoenix S3 Vision864 VGA BIOS from 86Box ROMs)
     - s3-trio64.rom     (Phoenix S3 Trio64 VGA BIOS from 86Box ROMs)
     - _gus/ULTRASND/    (GUS drivers + 190+ .PAT patches from eXoDOS GUS zips)
  2. From your own MS-DOS 7.1 --dos-source (any of: Win95 OSR2 / Win98SE
     Boot.img or install folder, an existing MiSTer MS-DOS 7.1 / DOS98 .vhd,
     or a plain folder of DOS 7.1 files) + open-source exo_oss_tools.zip:
     - exodos_base.zip   (MS-DOS 7.1 + Z:\\ DOSBox tools + GUS patches)
     - exowin3x_base.zip (MS-DOS 7.1 W3XSTART-patched base for Windows 3.1)

Zero external Python packages required (Python 3.8+ standard library only).
"""
from __future__ import annotations

import argparse
import hashlib
import io
import os
import shutil
import struct
import subprocess
import sys
import tempfile
import urllib.request
import zipfile
import zlib
from pathlib import Path
from typing import Dict, Iterable, List, Optional, Tuple

DEFAULT_OSS_TOOLS_URL = (
    "https://github.com/flynnsbit/z486_MiSTer/releases/download/v20261230/exo_oss_tools.zip"
)

# Verified W3XSTART patch for MS-DOS 7.1 (Win95 OSR2 / Win98SE) IO.SYS so
# Windows 3.1 WIN.COM /3 boots cleanly on FAT32 containers.
_IOSYS_W3X_ORIG = b"\x81\xff\x00\x04\x73\x06"
_IOSYS_W3X_PATCH = b"\x81\xff\x00\x03\x73\x06"

# Clean conflict-free GUS defaults (SB16=A220 I7 D1 H5, GUS=240 D3 I5)
ULTRASND_INI = (
    "[General]\r\n"
    "PatchDir=C:\\ULTRASND\\MIDI\\\r\n"
    "[Sound]\r\n"
    "BasePort=240\r\n"
    "PlayDMA=3\r\n"
    "RecordDMA=3\r\n"
    "GF1IRQ=5\r\n"
    "MIDIIRQ=5\r\n"
).encode("ascii")

ULTRAMIX_INI = (
    "[Output Levels]\r\n"
    "MIDI_Left=90\r\n"
    "MIDI_Right=90\r\n"
    "MIDI=90\r\n"
    "Wave_Left=100\r\n"
    "Wave_Right=100\r\n"
    "Master=100\r\n\r\n"
    "[Program State]\r\n"
    "Always_On_Top=NO\r\n"
    "Lock_LR=YES\r\n"
).encode("ascii")

# Windows 95/98 IO.SYS requires MSDOS.SYS > 1024 bytes.
MSDOS_SYS_BYTES = (
    "[Options]\r\n"
    "BootGUI=0\r\n"
    "Logo=0\r\n"
    "BootMulti=0\r\n"
    + (";" + "x" * 64 + "\r\n") * 19
).encode("ascii")


def md5_hex(data: bytes) -> str:
    return hashlib.md5(data).hexdigest()


def patch_iosys_w3xstart(data: bytes) -> Tuple[bytes, bool]:
    """Apply the verified W3XSTART patch to MS-DOS 7.1 IO.SYS."""
    buf = bytearray(data)
    idx = buf.find(_IOSYS_W3X_ORIG)
    if idx >= 0:
        buf[idx : idx + len(_IOSYS_W3X_ORIG)] = _IOSYS_W3X_PATCH
        # Win95 OSR2 second W3XSTART check (+22 bytes from 81 ff = +19 from 04)
        if idx + 24 <= len(buf) and buf[idx + 22 : idx + 24] == b"\x74\xee":
            buf[idx + 22 : idx + 24] = b"\x90\x90"
        return bytes(buf), True
    if _IOSYS_W3X_PATCH in buf:
        return bytes(buf), True
    return data, False


def build_blank_fdd_img() -> bytes:
    """Create a clean, empty 1.44 MB FAT12 floppy image in memory."""
    size = 1474560
    img = bytearray(size)
    # Minimal standard 1.44 MB FAT12 BPB
    img[0:3] = b"\xeb\x3c\x90"
    img[3:11] = b"MSDOS5.0"
    struct.pack_into("<HBHBHHBHHHII", img, 11,
                     512, 1, 1, 2, 224, 2880, 0xF0, 9, 18, 2, 0, 0)
    img[36] = 0x00
    img[38] = 0x29
    struct.pack_into("<I", img, 39, 0x12345678)
    img[43:54] = b"BLANK      "
    img[54:62] = b"FAT12   "
    img[510:512] = b"\x55\xaa"
    # FAT1 (sector 1) and FAT2 (sector 10) media descriptor bytes
    img[512 : 512 + 3] = b"\xf0\xff\xff"
    img[512 * 10 : 512 * 10 + 3] = b"\xf0\xff\xff"
    return bytes(img)


# ---------------------------------------------------------------------------
# Pure-Python FAT12 / FAT16 / FAT32 image reader (floppies & fixed VHDs)
# ---------------------------------------------------------------------------

class FatVolume:
    """Minimal read-only FAT12/FAT16/FAT32 reader for .img/.ima/.vhd files."""

    def __init__(self, path: Path, part_offset: int = 0):
        self.path = path
        self.part_offset = part_offset
        self.fh = open(path, "rb")
        self.fh.seek(part_offset)
        vbr = self.fh.read(512)
        if len(vbr) < 512 or vbr[510:512] != b"\x55\xaa":
            raise ValueError(f"Not a valid FAT boot sector at offset {part_offset} in {path}")
        self.bps = struct.unpack_from("<H", vbr, 11)[0]
        self.spc = vbr[13]
        self.reserved = struct.unpack_from("<H", vbr, 14)[0]
        self.num_fats = vbr[16]
        self.root_entries = struct.unpack_from("<H", vbr, 17)[0]
        tot16 = struct.unpack_from("<H", vbr, 19)[0]
        fat16 = struct.unpack_from("<H", vbr, 22)[0]
        tot32 = struct.unpack_from("<I", vbr, 32)[0]
        self.tot_sectors = tot16 if tot16 != 0 else tot32
        self.fat_sectors = fat16 if fat16 != 0 else struct.unpack_from("<I", vbr, 36)[0]
        self.root_dir_sectors = ((self.root_entries * 32) + (self.bps - 1)) // self.bps
        self.first_data_sector = self.reserved + self.num_fats * self.fat_sectors + self.root_dir_sectors
        data_sectors = self.tot_sectors - self.first_data_sector
        self.cluster_count = data_sectors // self.spc
        if self.cluster_count < 4085:
            self.fat_type = 12
        elif self.cluster_count < 65525:
            self.fat_type = 16
        else:
            self.fat_type = 32
        self.root_cluster = struct.unpack_from("<I", vbr, 44)[0] if self.fat_type == 32 else 0
        self.vbr0 = vbr
        self.fh.seek(part_offset + 2 * self.bps)
        self.vbr2 = self.fh.read(512) if self.fat_type == 32 else b""
        # Load FAT1 into memory (tiny for floppies & normal DOS VHDs)
        self.fh.seek(part_offset + self.reserved * self.bps)
        self.fat_bytes = self.fh.read(self.fat_sectors * self.bps)

    def close(self) -> None:
        self.fh.close()

    def __enter__(self) -> "FatVolume":
        return self

    def __exit__(self, *args) -> None:
        self.close()

    def _next_cluster(self, cl: int) -> Optional[int]:
        if self.fat_type == 12:
            off = cl + (cl // 2)
            val = struct.unpack_from("<H", self.fat_bytes, off)[0]
            nxt = (val >> 4) if (cl & 1) else (val & 0x0FFF)
            return None if nxt >= 0xFF8 or nxt < 2 else nxt
        if self.fat_type == 16:
            nxt = struct.unpack_from("<H", self.fat_bytes, cl * 2)[0]
            return None if nxt >= 0xFFF8 or nxt < 2 else nxt
        nxt = struct.unpack_from("<I", self.fat_bytes, cl * 4)[0] & 0x0FFFFFFF
        return None if nxt >= 0x0FFFFFF8 or nxt < 2 else nxt

    def _read_cluster_chain(self, start_cl: int, max_size: Optional[int] = None) -> bytes:
        if start_cl < 2:
            return b""
        out = bytearray()
        cl: Optional[int] = start_cl
        cl_bytes = self.spc * self.bps
        seen = 0
        while cl is not None and seen < 200000:
            sector = self.first_data_sector + (cl - 2) * self.spc
            self.fh.seek(self.part_offset + sector * self.bps)
            out.extend(self.fh.read(cl_bytes))
            if max_size is not None and len(out) >= max_size:
                return bytes(out[:max_size])
            cl = self._next_cluster(cl)
            seen += 1
        return bytes(out[:max_size] if max_size is not None else out)

    def _parse_dir(self, raw: bytes) -> List[Tuple[str, bool, int, int]]:
        entries: List[Tuple[str, bool, int, int]] = []
        for off in range(0, len(raw), 32):
            rec = raw[off : off + 32]
            if len(rec) < 32 or rec[0] == 0x00:
                break
            if rec[0] == 0xE5:
                continue
            attr = rec[11]
            if attr == 0x0F or (attr & 0x08):  # LFN or volume label
                continue
            name_part = rec[0:8].decode("latin1").rstrip(" ")
            ext_part = rec[8:11].decode("latin1").rstrip(" ")
            if name_part in (".", ".."):
                continue
            name = f"{name_part}.{ext_part}" if ext_part else name_part
            is_dir = bool(attr & 0x10)
            cl_hi = struct.unpack_from("<H", rec, 20)[0] if self.fat_type == 32 else 0
            cl_lo = struct.unpack_from("<H", rec, 26)[0]
            cl = (cl_hi << 16) | cl_lo
            fsize = struct.unpack_from("<I", rec, 28)[0]
            entries.append((name.upper(), is_dir, cl, fsize))
        return entries

    def list_dir(self, dir_path: str = "/") -> List[Tuple[str, bool, int, int]]:
        parts = [p.upper() for p in dir_path.strip("/\\").split("/") if p]
        if self.fat_type == 32:
            raw = self._read_cluster_chain(self.root_cluster)
        else:
            root_off = (self.reserved + self.num_fats * self.fat_sectors) * self.bps
            self.fh.seek(self.part_offset + root_off)
            raw = self.fh.read(self.root_dir_sectors * self.bps)
        entries = self._parse_dir(raw)
        for part in parts:
            hit = next((e for e in entries if e[0] == part and e[1]), None)
            if not hit:
                return []
            raw = self._read_cluster_chain(hit[2])
            entries = self._parse_dir(raw)
        return entries

    def read_file(self, file_path: str) -> Optional[bytes]:
        norm = file_path.strip("/\\")
        if "/" in norm:
            parent, fname = norm.rsplit("/", 1)
        else:
            parent, fname = "", norm
        fname_u = fname.upper()
        for name, is_dir, cl, fsize in self.list_dir(parent):
            if not is_dir and name == fname_u:
                return self._read_cluster_chain(cl, fsize)
        return None


def open_fat_image(path: Path) -> FatVolume:
    """Open either a raw FAT floppy/partition image or a partitioned MBR/VHD image."""
    with open(path, "rb") as fh:
        sec0 = fh.read(512)
    # Check if sector 0 is already a FAT VBR (floppies, unpartitioned images)
    if sec0[510:512] == b"\x55\xaa":
        bps = struct.unpack_from("<H", sec0, 11)[0]
        spc = sec0[13]
        fats = sec0[16]
        if bps in (512, 1024, 2048, 4096) and spc in (1, 2, 4, 8, 16, 32, 64, 128) and fats in (1, 2):
            return FatVolume(path, 0)
        # Otherwise parse MBR partition table
        for idx in range(4):
            pe = sec0[446 + idx * 16 : 462 + idx * 16]
            ptype = pe[4]
            lba = struct.unpack_from("<I", pe, 8)[0]
            if ptype in (0x01, 0x04, 0x06, 0x0B, 0x0C, 0x0E) and lba > 0:
                return FatVolume(path, lba * 512)
    raise ValueError(f"Could not locate a FAT12/16/32 filesystem inside {path}")


# ---------------------------------------------------------------------------
# Pure-Python Microsoft CAB reader (NONE & MSZIP — handles Boot.img ebd.cab)
# ---------------------------------------------------------------------------

def read_mszip_cab(cab_bytes: bytes) -> Dict[str, bytes]:
    """Extract all files from a single-volume NONE or MSZIP .CAB archive in pure Python."""
    if cab_bytes[:4] != b"MSCF":
        raise ValueError("Not a valid Microsoft CAB archive")
    (
        _sig, _r1, _cb, _r2, coff_files, _r3, _vmin, _vmaj,
        c_folders, c_files, flags, _set_id, _icab
    ) = struct.unpack_from("<4sIIIII2B5H", cab_bytes, 0)

    pos = 36
    reserve_data_hdr = 0
    if flags & 0x0004:  # RESERVE_PRESENT
        cb_cfhdr, cb_cffold, reserve_data_hdr = struct.unpack_from("<HBB", cab_bytes, pos)
        pos += 4 + cb_cfhdr
    else:
        cb_cffold = 0
    if flags & 0x0001:  # PREV_CABINET
        pos = cab_bytes.index(b"\x00", pos) + 1
        pos = cab_bytes.index(b"\x00", pos) + 1
    if flags & 0x0002:  # NEXT_CABINET
        pos = cab_bytes.index(b"\x00", pos) + 1
        pos = cab_bytes.index(b"\x00", pos) + 1

    folders = []
    for _ in range(c_folders):
        coff_data, c_cfdata, type_comp = struct.unpack_from("<IHH", cab_bytes, pos)
        pos += 8 + cb_cffold
        folders.append((coff_data, c_cfdata, type_comp & 0x000F))

    # Parse file entries
    pos = coff_files
    file_entries = []
    for _ in range(c_files):
        cb_file, uoff_start, i_folder, _date, _time, _attribs = struct.unpack_from("<IIHHHH", cab_bytes, pos)
        pos += 16
        end = cab_bytes.index(b"\x00", pos)
        fname = cab_bytes[pos:end].decode("latin1")
        pos = end + 1
        file_entries.append((fname, i_folder, uoff_start, cb_file))

    # Decompress each folder
    folder_streams: Dict[int, bytes] = {}
    for fi, (coff_data, c_cfdata, comp) in enumerate(folders):
        if comp not in (0, 1):
            continue  # Skip LZX/Quantum (handled by cabextract fallback if needed)
        dpos = coff_data
        stream = bytearray()
        prev_window = b""
        for _ in range(c_cfdata):
            _csum, cb_data, cb_uncomp = struct.unpack_from("<IHH", cab_bytes, dpos)
            dpos += 8 + reserve_data_hdr
            block = cab_bytes[dpos : dpos + cb_data]
            dpos += cb_data
            if comp == 0:
                chunk = block[:cb_uncomp]
            else:
                if block[:2] != b"CK":
                    raise ValueError("Invalid MSZIP block signature (expected CK)")
                decomp = zlib.decompressobj(-15, zdict=prev_window)
                chunk = decomp.decompress(block[2:]) + decomp.flush()
                prev_window = (prev_window + chunk)[-32768:]
            stream.extend(chunk[:cb_uncomp])
        folder_streams[fi] = bytes(stream)

    out: Dict[str, bytes] = {}
    for fname, fi, uoff, cb_file in file_entries:
        if fi in folder_streams:
            out[fname.upper()] = folder_streams[fi][uoff : uoff + cb_file]
    return out


def extract_vbrs_from_syscom(syscom: bytes) -> Tuple[Optional[bytes], Optional[bytes]]:
    """Extract the 512-byte FAT32 VBR0 and VBR2 boot sector templates from MS-DOS 7.1 SYS.COM."""
    vbr0: Optional[bytes] = None
    vbr2: Optional[bytes] = None
    # Locate MSWIN4.1 + FAT32 template ending with 0x55AA
    idx = 0
    while True:
        p = syscom.find(b"MSWIN4.1", idx)
        if p < 0:
            break
        start = p - 3
        if start >= 0 and start + 512 <= len(syscom):
            cand = syscom[start : start + 512]
            if cand[0x52:0x57] == b"FAT32" and cand[510:512] == b"\x55\xaa":
                vbr0 = cand
                # VBR2 is a 512-byte continuation sector ending in 0x55AA right after VBR0
                # (in Win95 OSR2 SYS.COM it sits +1024 bytes after VBR0, after the FSInfo template)
                for delta in (1024, 512, 1536):
                    s2 = start + delta
                    if s2 + 512 <= len(syscom):
                        c2 = syscom[s2 : s2 + 512]
                        if c2[510:512] == b"\x55\xaa" and c2[:4] != b"RRaA" and b"MSWIN" not in c2[:16]:
                            vbr2 = c2
                            break
                break
        idx = p + 1
    return vbr0, vbr2


# ---------------------------------------------------------------------------
# eXoDOS VGA BIOS ROM & Gravis UltraSound extractors
# ---------------------------------------------------------------------------

def normalize_exodos_root(raw: Path) -> Path:
    p = raw.expanduser().resolve()
    if (p / "eXo").is_dir():
        return p
    if p.name.lower() == "exo" and (p / "emulators").is_dir():
        return p.parent
    if p.name.lower() == "exodos" and p.parent.name.lower() == "exo":
        return p.parent.parent
    return p


def extract_vga_roms_from_exodos(exo_root: Path, out_dir: Path) -> Dict[str, Path]:
    """Copy ET4000AX, S3 Vision864, and S3 Trio64 VGA BIOS ROMs from eXoDOS 86Box ROMs."""
    vid_root = exo_root / "eXo" / "emulators" / "86Box" / "Roms" / "video"
    specs = [
        ("boot1.rom", [
            vid_root / "et4000w32" / "boot1.rom",
            vid_root / "et4000" / "ET4000.BIN",
        ]),
        ("s3-vision864.rom", [
            vid_root / "s3" / "bahamas64.bin",
        ]),
        ("s3-trio64.rom", [
            vid_root / "s3" / "86c764x1.bin",
            vid_root / "s3" / "s3_764.bin",
        ]),
    ]
    extracted: Dict[str, Path] = {}
    for out_name, candidates in specs:
        src = next((c for c in candidates if c.is_file()), None)
        if src is None:
            print(f"  [WARN] Could not find {out_name} under {vid_root}")
            continue
        dst = out_dir / out_name
        shutil.copy2(src, dst)
        data = dst.read_bytes()
        extracted[out_name] = dst
        print(f"  [ROM]  {out_name:18s} <- {src.relative_to(exo_root)} ({len(data)} B, md5={md5_hex(data)})")
    return extracted


_GUS_KEEP_ROOT = {
    "ULTRINIT.EXE", "ULTRAMID.EXE", "ULTRAMIX.EXE",
}
_GUS_KEEP_SUBDIRS = ("MIDI/", "ULTRAMID/")


def extract_gus_from_exodos(exo_root: Path, gus_dir_override: Optional[Path] = None) -> Dict[str, bytes]:
    """Extract clean _gus/ULTRASND/ drivers & .PAT bank from local eXoDOS or --gus-dir."""
    gus_files: Dict[str, bytes] = {}

    if gus_dir_override and gus_dir_override.is_dir():
        base = gus_dir_override / "ULTRASND" if (gus_dir_override / "ULTRASND").is_dir() else gus_dir_override
        for root, _, files in os.walk(base):
            for fn in files:
                fp = Path(root) / fn
                rel = fp.relative_to(base).as_posix()
                rel_u = rel.upper()
                if rel_u in _GUS_KEEP_ROOT or any(rel_u.startswith(p) for p in _GUS_KEEP_SUBDIRS):
                    gus_files[f"_gus/ULTRASND/{rel}"] = fp.read_bytes()
    else:
        games_dir = exo_root / "eXo" / "eXoDOS"
        preferred = [
            "DOOM (1993).zip",
            "Blood (1997).zip",
            "DOOM II - Hell on Earth (1994).zip",
            "Heretic - Shadow of the Serpent Riders (1996).zip",
            "Duke Nukem 3D - Atomic Edition (1996).zip",
        ]
        candidates = [games_dir / name for name in preferred if (games_dir / name).is_file()]
        if not candidates and games_dir.is_dir():
            candidates = sorted(games_dir.glob("*.zip"))[:100]

        for zp in candidates:
            try:
                with zipfile.ZipFile(zp) as zf:
                    names = zf.namelist()
                    marker = next(
                        (n for n in names if "/ultrasnd/ultrinit.exe" in n.lower()),
                        None,
                    )
                    if not marker:
                        continue
                    idx = marker.lower().index("/ultrasnd/")
                    prefix = marker[: idx + len("/ultrasnd/")]
                    pats = 0
                    for info in zf.infolist():
                        if info.is_dir():
                            continue
                        if not info.filename.lower().startswith(prefix.lower()):
                            continue
                        rel = info.filename[len(prefix):]
                        rel_u = rel.upper()
                        if rel_u in _GUS_KEEP_ROOT or any(rel_u.startswith(p) for p in _GUS_KEEP_SUBDIRS):
                            gus_files[f"_gus/ULTRASND/{rel}"] = zf.read(info)
                            if rel_u.endswith(".PAT"):
                                pats += 1
                    if pats >= 50:
                        print(f"  [GUS]  Extracted {len(gus_files)} files ({pats} .PAT patches) from {zp.name}")
                        break
                    gus_files.clear()
            except zipfile.BadZipFile:
                continue

    if gus_files:
        gus_files["_gus/ULTRASND/ULTRASND.INI"] = ULTRASND_INI
        gus_files["_gus/ULTRASND/ULTRAMIX.INI"] = ULTRAMIX_INI
    else:
        print("  [WARN] Could not locate ULTRASND/.PAT bank in eXoDOS (GUS will be omitted from exodos_base.zip)")
    return gus_files


# ---------------------------------------------------------------------------
# MS-DOS 7.1 OS extraction (--dos-source: Boot.img / Win95 dir / VHD / folder)
# ---------------------------------------------------------------------------

DOS71_ROOT_FILES = ("IO.SYS", "COMMAND.COM")
DOS71_BIN_FILES = (
    "HIMEM.SYS",
    "EMM386.EXE",
    "SETVER.EXE",
    "MSCDEX.EXE",
    "MEM.EXE",
    "ATTRIB.EXE",
    "XCOPY.EXE",
)


def _extract_from_cab_tools(cab_paths: List[Path], wanted: Iterable[str]) -> Dict[str, bytes]:
    """Extract missing files from multi-volume Win95/Win98 CABs using cabextract or Windows expand."""
    want_set = {w.upper() for w in wanted}
    found: Dict[str, bytes] = {}
    if not cab_paths or not want_set:
        return found

    # First try pure-Python MSZIP on individual CABs (fast, zero external tools)
    for cp in cab_paths:
        try:
            cab_map = read_mszip_cab(cp.read_bytes())
            for w in list(want_set):
                if w in cab_map and w not in found:
                    found[w] = cab_map[w]
                    want_set.discard(w)
        except Exception:
            pass
    if not want_set:
        return found

    # Fallback for spanned / LZX Win95/Win98 CAB sets: cabextract or Windows expand.exe
    cabextract = shutil.which("cabextract")
    if not cabextract:
        # Also check bundled eXoDOS Toolkit runtime on macOS if present
        mac_cab = "/Applications/eXoDOS Toolkit.app/Contents/Resources/runtime/bin/cabextract"
        if os.path.isfile(mac_cab):
            cabextract = mac_cab

    if cabextract:
        with tempfile.TemporaryDirectory(prefix="exo_cab_") as td:
            # cabextract auto-spans multi-volume sets when passed the first CAB in the same folder
            for cp in cab_paths:
                if not want_set:
                    break
                for w in list(want_set):
                    subprocess.run(
                        [cabextract, "-q", "-L", "-d", td, "-F", w, str(cp)],
                        stdout=subprocess.DEVNULL,
                        stderr=subprocess.DEVNULL,
                        check=False,
                    )
                    hit = Path(td) / w.lower()
                    if hit.is_file() and hit.stat().st_size > 0:
                        found[w] = hit.read_bytes()
                        want_set.discard(w)
    elif sys.platform == "win32":
        with tempfile.TemporaryDirectory(prefix="exo_exp_") as td:
            for cp in cab_paths:
                if not want_set:
                    break
                for w in list(want_set):
                    subprocess.run(
                        ["expand.exe", str(cp), f"-F:{w}", td],
                        stdout=subprocess.DEVNULL,
                        stderr=subprocess.DEVNULL,
                        check=False,
                    )
                    for cand in Path(td).iterdir():
                        if cand.name.upper() == w and cand.is_file():
                            found[w] = cand.read_bytes()
                            want_set.discard(w)
    return found


def load_dos71_source(source: Path) -> Tuple[Dict[str, bytes], Dict[str, bytes]]:
    """Load MS-DOS 7.1 binaries and FAT32 VBR0/VBR2 from a floppy, Win95/98 dir, VHD, or folder.

    Returns (dos_files_by_upper_name, boot_sectors_dict).
    """
    src = source.expanduser().resolve()
    files: Dict[str, bytes] = {}
    boot_secs: Dict[str, bytes] = {}

    def ingest_fat_image(img_path: Path) -> None:
        with open_fat_image(img_path) as vol:
            if vol.fat_type == 32 and vol.vbr0[510:512] == b"\x55\xaa" and vol.vbr2[510:512] == b"\x55\xaa":
                boot_secs.setdefault("_boot/vbr0.bin", vol.vbr0)
                boot_secs.setdefault("_boot/vbr2.bin", vol.vbr2)
            # Scan root + common DOS/Windows dirs
            for d in ("/", "/DOS", "/WINDOWS", "/WINDOWS/COMMAND", "/DRIVERS"):
                for name, is_dir, _cl, _sz in vol.list_dir(d):
                    if is_dir:
                        continue
                    rel = f"{d.rstrip('/')}/{name}" if d != "/" else name
                    if name in DOS71_ROOT_FILES or name in DOS71_BIN_FILES or name in ("VIDE-CDD.SYS", "OAKCDROM.SYS", "SYS.COM"):
                        if name not in files:
                            data = vol.read_file(rel)
                            if data:
                                files[name] = data
                    elif name == "EBD.CAB":
                        cab_bytes = vol.read_file(rel)
                        if cab_bytes:
                            cab_map = read_mszip_cab(cab_bytes)
                            for k, v in cab_map.items():
                                if k in DOS71_BIN_FILES or k in ("SYS.COM", "OAKCDROM.SYS"):
                                    files.setdefault(k, v)

    if src.is_file():
        if src.suffix.lower() in (".img", ".ima", ".vhd"):
            print(f"  [DOS]  Reading disk/floppy image: {src}")
            ingest_fat_image(src)
        else:
            raise ValueError(f"Unsupported --dos-source file type: {src}")
    elif src.is_dir():
        print(f"  [DOS]  Scanning directory: {src}")
        # 1) Plain files directly inside src or 1-2 subdirs
        for root, _, fnames in os.walk(src):
            depth = len(Path(root).relative_to(src).parts)
            if depth > 2:
                continue
            for fn in fnames:
                u = fn.upper()
                fp = Path(root) / fn
                if u in DOS71_ROOT_FILES or u in DOS71_BIN_FILES or u in ("VIDE-CDD.SYS", "OAKCDROM.SYS", "SYS.COM"):
                    files.setdefault(u, fp.read_bytes())
                elif u in ("VBR0.BIN", "VBR2.BIN") and fp.stat().st_size == 512:
                    boot_secs.setdefault(f"_boot/{u.lower()}", fp.read_bytes())

        # 2) Boot.img / Boot*.ima if present
        for name in ("Boot.img", "BOOT.IMG", "boot.ima", "BOOT.IMA"):
            bp = src / name
            if bp.is_file():
                print(f"  [DOS]  Reading boot floppy: {bp.name}")
                ingest_fat_image(bp)
                break

        # 3) If any MS-DOS 7.1 files or SYS.COM are still missing, scan Disk*.img or *.CAB inside src
        missing_dos = [
            b for b in (DOS71_ROOT_FILES + DOS71_BIN_FILES + ("SYS.COM",))
            if b not in files
        ]
        if missing_dos:
            with tempfile.TemporaryDirectory(prefix="exo_disks_") as td:
                td_p = Path(td)
                cab_paths: List[Path] = sorted(src.glob("*.[Cc][Aa][Bb]"))
                # Also check common CD subfolders (WIN95/, WIN98/)
                for sub in ("WIN95", "win95", "WIN98", "win98"):
                    sp = src / sub
                    if sp.is_dir():
                        cab_paths.extend(sorted(sp.glob("*.[Cc][Aa][Bb]")))
                # Extract CABs from Win95 OSR2 Disk*.img floppies if present
                disk_imgs = sorted(
                    p for p in src.iterdir()
                    if p.is_file() and p.name.lower().startswith("disk") and p.suffix.lower() in (".img", ".ima")
                )
                if disk_imgs:
                    print(f"  [DOS]  Extracting CABs from {len(disk_imgs)} floppy images for {missing_dos}...")
                    for dimg in disk_imgs:
                        try:
                            with open_fat_image(dimg) as vol:
                                for ename, is_dir, _cl, _sz in vol.list_dir("/"):
                                    if not is_dir and ename.endswith(".CAB"):
                                        data = vol.read_file(ename)
                                        if data:
                                            cp = td_p / ename
                                            cp.write_bytes(data)
                                            cab_paths.append(cp)
                        except Exception:
                            continue
                cab_paths = sorted(set(cab_paths))
                if cab_paths:
                    extracted = _extract_from_cab_tools(cab_paths, missing_dos)
                    for k, v in extracted.items():
                        files.setdefault(k, v)
    else:
        raise FileNotFoundError(f"--dos-source does not exist: {src}")

    # Extract FAT32 VBR0/VBR2 from SYS.COM if not already obtained from a FAT32 VHD
    if ("_boot/vbr0.bin" not in boot_secs or "_boot/vbr2.bin" not in boot_secs) and "SYS.COM" in files:
        v0, v2 = extract_vbrs_from_syscom(files["SYS.COM"])
        if v0:
            boot_secs.setdefault("_boot/vbr0.bin", v0)
        if v2:
            boot_secs.setdefault("_boot/vbr2.bin", v2)
        if v0 and v2:
            print("  [DOS]  Extracted FAT32 VBR0 + VBR2 boot templates from SYS.COM")

    return files, boot_secs


def resolve_oss_tools(explicit: Optional[Path], out_dir: Path, cache_dir: Path) -> Path:
    """Locate or download the 100% open-source exo_oss_tools.zip bundle."""
    candidates: List[Path] = []
    if explicit:
        candidates.append(explicit.expanduser().resolve())
    candidates.extend([
        Path.cwd() / "exo_oss_tools.zip",
        out_dir / "exo_oss_tools.zip",
        Path(__file__).resolve().parent.parent / "exo_oss_tools.zip",
        cache_dir / "exo_oss_tools.zip",
    ])
    for c in candidates:
        if c.is_file():
            print(f"  [OSS]  Using local exo_oss_tools.zip: {c}")
            return c
    dst = cache_dir / "exo_oss_tools.zip"
    dst.parent.mkdir(parents=True, exist_ok=True)
    print(f"  [OSS]  Downloading open-source exo_oss_tools.zip from GitHub Release...")
    urllib.request.urlretrieve(DEFAULT_OSS_TOOLS_URL, dst)
    print(f"  [OSS]  Saved {dst} ({dst.stat().st_size} B)")
    return dst


def build_base_zips(
    *,
    oss_tools_zip: Path,
    dos_files: Dict[str, bytes],
    boot_secs: Dict[str, bytes],
    gus_files: Dict[str, bytes],
    out_dir: Path,
) -> Tuple[Path, Path]:
    """Assemble exodos_base.zip and exowin3x_base.zip cleanly in out_dir."""
    for req in ("IO.SYS", "COMMAND.COM", "HIMEM.SYS"):
        if req not in dos_files:
            raise RuntimeError(f"Missing required MS-DOS 7.1 file in --dos-source: {req}")
    if "_boot/vbr0.bin" not in boot_secs or "_boot/vbr2.bin" not in boot_secs:
        raise RuntimeError(
            "Missing FAT32 boot sectors (_boot/vbr0.bin & vbr2.bin). Provide a Win95 OSR2 / Win98SE "
            "Boot.img (containing ebd.cab/SYS.COM) or an existing FAT32 MS-DOS 7.1 VHD."
        )

    io_sys_patched, patched_ok = patch_iosys_w3xstart(dos_files["IO.SYS"])
    print(f"  [DOS]  IO.SYS ({len(io_sys_patched)} B) W3XSTART patch: {'applied' if patched_ok else 'not matched (kept raw)'}")

    with zipfile.ZipFile(oss_tools_zip) as oz:
        oss_map = {
            info.filename: oz.read(info)
            for info in oz.infolist()
            if not info.is_dir() and info.filename != "LICENSES.txt"
        }

    # Choose ATAPI CD-ROM driver for DRIVERS/VIDE-CDD.SYS slot:
    # Prefer user's VIDE-CDD.SYS -> open-source 3.7 KB XCDROM.SYS (saves ~33 KB conventional RAM
    # over 41 KB OAKCDROM.SYS; verified with Quake CD-DA + Win3.1 Full Tilt Pinball & Comix Zone)
    # -> OAKCDROM.SYS fallback.
    if "VIDE-CDD.SYS" in dos_files:
        cd_drv_bytes, cd_drv_src = dos_files["VIDE-CDD.SYS"], "VIDE-CDD.SYS (--dos-source)"
    elif "DRIVERS/XCDROM.SYS" in oss_map:
        cd_drv_bytes, cd_drv_src = oss_map["DRIVERS/XCDROM.SYS"], "XCDROM.SYS (3.7 KB open-source)"
    elif "OAKCDROM.SYS" in dos_files:
        cd_drv_bytes, cd_drv_src = dos_files["OAKCDROM.SYS"], "OAKCDROM.SYS (--dos-source)"
    else:
        raise RuntimeError("No ATAPI CD-ROM driver found in exo_oss_tools.zip or --dos-source")
    print(f"  [DOS]  ATAPI CD-ROM driver -> DRIVERS/VIDE-CDD.SYS ({cd_drv_src}, {len(cd_drv_bytes)} B)")

    missing_optional = [k for k in DOS71_BIN_FILES if k not in dos_files]
    if missing_optional:
        print(
            f"  [WARN] Optional MS-DOS 7.1 tools not found in --dos-source: {missing_optional}\n"
            "         (Tip: pass a full Win95 OSR2/Win98SE install folder or an existing MiSTer DOS98 VHD\n"
            "          to include EMM386.EXE & SETVER.EXE for EMS-dependent eXoDOS titles.)"
        )

    # 1) Build exowin3x_base.zip
    win3x_zip = out_dir / "exowin3x_base.zip"
    with zipfile.ZipFile(win3x_zip, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=9) as wz:
        wz.writestr("_boot/mbr.bin", oss_map["_boot/mbr.bin"])
        wz.writestr("_boot/vbr0.bin", boot_secs["_boot/vbr0.bin"])
        wz.writestr("_boot/vbr2.bin", boot_secs["_boot/vbr2.bin"])
        wz.writestr("IO.SYS", io_sys_patched)
        wz.writestr("MSDOS.SYS", MSDOS_SYS_BYTES)
        wz.writestr("COMMAND.COM", dos_files["COMMAND.COM"])
        for k in DOS71_BIN_FILES:
            if k in dos_files:
                wz.writestr(f"DOS/{k}", dos_files[k])
        wz.writestr("DOS/CHOICE.EXE", oss_map["DOS/CHOICE.EXE"])
        wz.writestr("DOS/SUBST.EXE", oss_map["DOS/SUBST.EXE"])
        wz.writestr("DRIVERS/VIDE-CDD.SYS", cd_drv_bytes)
        for drv in ("DRIVERS/SHSUCDX.COM", "DRIVERS/SBCTL.EXE", "DRIVERS/IMGSET.EXE", "DRIVERS/CTMOUSE.EXE"):
            wz.writestr(drv, oss_map[drv])

    # 2) Build exodos_base.zip
    dos_zip = out_dir / "exodos_base.zip"
    blank_fdd = build_blank_fdd_img()
    with zipfile.ZipFile(dos_zip, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=9) as dz:
        dz.writestr("_boot/mbr.bin", oss_map["_boot/mbr.bin"])
        dz.writestr("_boot/vbr0.bin", boot_secs["_boot/vbr0.bin"])
        dz.writestr("_boot/vbr2.bin", boot_secs["_boot/vbr2.bin"])
        dz.writestr("_boot/vbr_fat16.bin", oss_map["_boot/vbr_fat16.bin"])
        dz.writestr("_boot/blank_fdd.img", blank_fdd)
        dz.writestr("IO.SYS", io_sys_patched)
        dz.writestr("MSDOS.SYS", MSDOS_SYS_BYTES)
        dz.writestr("COMMAND.COM", dos_files["COMMAND.COM"])
        for k in DOS71_BIN_FILES:
            if k in dos_files:
                dz.writestr(f"DOS/{k}", dos_files[k])
        dz.writestr("DOS/JCHOICE.EXE", oss_map["DOS/JCHOICE.EXE"])
        dz.writestr("DOS/SUBST.EXE", oss_map["DOS/SUBST.EXE"])
        dz.writestr("DRIVERS/VIDE-CDD.SYS", cd_drv_bytes)
        for name, data in sorted(oss_map.items()):
            if name.startswith("EXO_Z/") or name in (
                "DRIVERS/SHSUCDX.COM",
                "DRIVERS/SBCTL.EXE",
                "DRIVERS/IMGSET.EXE",
                "DRIVERS/CTMOUSE.EXE",
                "DRIVERS/SOFTMPU.EXE",
                "DRIVERS/CACHEON.COM",
                "DRIVERS/CACHEOFF.COM",
            ):
                dz.writestr(name, data)
        for gname, gdata in sorted(gus_files.items()):
            dz.writestr(gname, gdata)

    print(f"  [OUT]  exodos_base.zip   ({dos_zip.stat().st_size:,} B, md5={md5_hex(dos_zip.read_bytes())})")
    print(f"  [OUT]  exowin3x_base.zip ({win3x_zip.stat().st_size:,} B, md5={md5_hex(win3x_zip.read_bytes())})")
    return dos_zip, win3x_zip


def main(argv: Optional[List[str]] = None) -> int:
    ap = argparse.ArgumentParser(
        description="Generate MiSTer eXoDOS & eXoWin3x VGA ROMs and base containers from your own local files."
    )
    ap.add_argument(
        "--exodos",
        type=Path,
        required=True,
        help="Path to your local eXoDOS v6 folder (root, eXo/, or eXo/eXoDOS/). Extracts VGA BIOS ROMs & GUS patches.",
    )
    ap.add_argument(
        "--dos-source",
        type=Path,
        default=None,
        help=(
            "Path to your MS-DOS 7.1 source: Win95 OSR2/Win98SE Boot.img or install folder, "
            "an existing MiSTer MS-DOS 7.1 / DOS98 .vhd, or a folder of MS-DOS 7.1 files."
        ),
    )
    ap.add_argument(
        "--gus-dir",
        type=Path,
        default=None,
        help="Optional explicit path to a Gravis UltraSound ULTRASND folder (auto-extracted from eXoDOS by default).",
    )
    ap.add_argument(
        "--oss-tools",
        type=Path,
        default=None,
        help="Optional local path to exo_oss_tools.zip (auto-downloaded from GitHub Release if omitted).",
    )
    ap.add_argument(
        "--out",
        type=Path,
        default=Path("./mister_z486_assets"),
        help="Output folder (copy contents into /media/fat/games/Z486/ on your MiSTer SD card).",
    )
    args = ap.parse_args(argv)

    exo_root = normalize_exodos_root(args.exodos)
    out_dir = args.out.expanduser().resolve()
    out_dir.mkdir(parents=True, exist_ok=True)

    print(f"=== MiSTer eXoDOS / eXoWin3x Local Asset Builder ===")
    print(f"  eXoDOS root : {exo_root}")
    print(f"  Output dir  : {out_dir}")

    # 1) Always extract VGA BIOS ROMs from local eXoDOS
    roms = extract_vga_roms_from_exodos(exo_root, out_dir)
    if not roms:
        print("  [WARN] No VGA BIOS ROMs found under eXo/emulators/86Box/Roms/video/.")

    # 2) Build exodos_base.zip & exowin3x_base.zip if --dos-source was supplied
    if args.dos_source is None:
        print(
            "\nDone extracting VGA BIOS ROMs!\n"
            "To also build exodos_base.zip and exowin3x_base.zip, re-run with --dos-source pointing at:\n"
            "  - Your Win95 OSR2 / Win98SE floppy folder (Boot.img + Disk*.img) or CD folder, OR\n"
            "  - An existing MiSTer MS-DOS 7.1 / Win98 VHD (e.g. BOOT-DOS98.vhd).\n"
        )
        return 0

    gus_files = extract_gus_from_exodos(exo_root, args.gus_dir)
    dos_files, boot_secs = load_dos71_source(args.dos_source)
    oss_zip = resolve_oss_tools(args.oss_tools, out_dir, Path(tempfile.gettempdir()))
    build_base_zips(
        oss_tools_zip=oss_zip,
        dos_files=dos_files,
        boot_secs=boot_secs,
        gus_files=gus_files,
        out_dir=out_dir,
    )

    print("\n=== Ready to copy into /media/fat/games/Z486/ on your MiSTer SD card ===")
    for fn in ("boot1.rom", "s3-trio64.rom", "s3-vision864.rom", "exodos_base.zip", "exowin3x_base.zip"):
        fp = out_dir / fn
        if fp.is_file():
            print(f"  [OK] {fp}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
