"""Explicit Hierarchical Scratchpad & HBM Memory Allocator for Cambricon MLU.
Manages:
  - GDRAM / HBM:   8192 x 64-bit words = 64 KB (byte-addressed, 8B aligned)
  - Cluster SRAM:  2048 x 64-bit words = 16 KB (byte-addressed, 8B aligned)
  - IPU NRAM:       128 x 64B rows     =  8 KB (row-addressed 0..127, 64B aligned)
  - IPU WRAM:       2 x 4 x 128 x 64b  =  8 KB Ping-Pong weight buffer
"""
from dataclasses import dataclass
from typing import Dict, List, Tuple


@dataclass
class Allocation:
    name: str
    space: str
    addr: int      # Byte address (or row index for NRAM/WRAM)
    size: int      # Bytes (or rows for NRAM/WRAM)


class BumpPool:
    def __init__(self, space: str, capacity: int, align: int = 8):
        self.space = space
        self.capacity = capacity
        self.align = align
        self.cursor = 0
        self.allocs: Dict[str, Allocation] = {}

    def alloc(self, name: str, size: int, align: int = 0) -> int:
        a = align if align > 0 else self.align
        aligned = (self.cursor + a - 1) // a * a
        if aligned + size > self.capacity:
            raise MemoryError(
                f"{self.space} OOM allocating '{name}' ({size} units): "
                f"need {aligned + size} > capacity {self.capacity}"
            )
        self.allocs[name] = Allocation(name=name, space=self.space, addr=aligned, size=size)
        self.cursor = aligned + size
        return aligned

    def reset(self) -> None:
        self.cursor = 0
        self.allocs.clear()


class PingPongWram:
    """Tracks double-buffered WRAM active/shadow bank selection and row allocation."""

    def __init__(self, max_rows: int = 128):
        self.max_rows = max_rows
        self.active_sel = 0  # Matches reset value of wram_ping_pong_sel_o = 0

    def next_shadow_sel(self) -> int:
        return 1 - self.active_sel

    def flip(self) -> int:
        self.active_sel = 1 - self.active_sel
        return self.active_sel


class MemoryAllocator:
    """Unified Cambricon MLU hierarchical memory allocator & GDRAM image builder."""

    def __init__(self, gdram_words: int = 8192, sram_words: int = 2048,
                 nram_rows: int = 128, wram_rows: int = 128):
        self.gdram_words = gdram_words
        self.gdram_mem: List[int] = [0] * gdram_words
        self.gdram = BumpPool("GDRAM", gdram_words * 8, align=8)
        self.sram = BumpPool("SRAM", sram_words * 8, align=8)
        self.nram = BumpPool("NRAM_ROW", nram_rows, align=1)
        self.nram.cursor = 1  # Reserve row 0 so any allocated NRAM byte_addr >= 64 (non-zero VFU src1)
        self.wram = PingPongWram(wram_rows)

    def alloc_gdram_words(self, name: str, words: List[int], align_bytes: int = 8) -> int:
        byte_addr = self.gdram.alloc(name, len(words) * 8, align=align_bytes)
        base_w = byte_addr >> 3
        for i, w in enumerate(words):
            self.gdram_mem[base_w + i] = int(w) & 0xFFFFFFFFFFFFFFFF
        return byte_addr

    def reserve_gdram_words(self, name: str, num_words: int, align_bytes: int = 8) -> int:
        return self.gdram.alloc(name, num_words * 8, align=align_bytes)

    def alloc_sram_bytes(self, name: str, num_bytes: int, align_bytes: int = 8) -> int:
        return self.sram.alloc(name, num_bytes, align=align_bytes)

    def alloc_nram_rows(self, name: str, num_rows: int) -> int:
        """Returns starting NRAM row index (byte_addr = row * 64)."""
        return self.nram.alloc(name, num_rows, align=1)

    def pack_wram_matrix_to_gdram(self, name: str, rows_256b: List[Tuple[int, int, int, int]]) -> List[int]:
        """Stores a list of 256-bit weight rows (each as 4x 64-bit words for banks 0..3)
        into 4 contiguous GDRAM buffers (one per WRAM bank) so load_wram_rows can
        DMA each bank in a single 1D burst!
        Returns [bank0_gdram_addr, bank1_gdram_addr, bank2_gdram_addr, bank3_gdram_addr].
        """
        addrs = []
        for b in range(4):
            bank_words = [row[b] for row in rows_256b]
            addrs.append(self.alloc_gdram_words(f"{name}_b{b}", bank_words))
        return addrs

    def dump_gdram_hex(self) -> List[str]:
        used_words = (self.gdram.cursor + 7) // 8
        return [f"{self.gdram_mem[i]:016x}" for i in range(used_words)]

    def summary(self) -> Dict[str, int]:
        return {
            "gdram_bytes_used": self.gdram.cursor,
            "sram_bytes_used": self.sram.cursor,
            "nram_rows_used": self.nram.cursor,
        }
