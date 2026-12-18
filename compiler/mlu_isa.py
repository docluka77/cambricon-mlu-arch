"""Exact 128-bit Cambricon BANG ISA Encoder, Decoder, Disassembler, and
Static Dependency / Hazard Analyzer matching rtl/mlu_pkg.sv bit-for-bit.
"""
from dataclasses import dataclass
from enum import IntEnum
from typing import List, Optional, Tuple


class MemSpace(IntEnum):
    NRAM  = 0b000
    WRAM  = 0b001
    SRAM  = 0b010
    LDRAM = 0b011
    GDRAM = 0b100
    MLULK = 0b101
    FLASH = 0b110
    MMIO  = 0b111


class Prec(IntEnum):
    INT4     = 0b000
    INT8     = 0b001
    FP8_E4M3 = 0b010
    FP8_E5M2 = 0b011
    FP16     = 0b100
    BF16     = 0b101
    TF32     = 0b110
    FP32     = 0b111


class SparseMode(IntEnum):
    DENSE     = 0b00
    S_2_OF_4  = 0b01
    BLOCK_4X4 = 0b10
    INDEXED   = 0b11


class Engine(IntEnum):
    ICU_CTRL = 0b000
    TFU_MAT  = 0b001
    VFU_VEC  = 0b010
    MFU_DMA  = 0b011
    MPU_COL  = 0b100
    LLM_KV   = 0b101


class Opcode(IntEnum):
    # Control & Sync
    OP_NOP             = 0x00
    OP_SYNC_IPU        = 0x01
    OP_SYNC_CLUSTER    = 0x02
    OP_PWR_GATE_CFG    = 0x03
    OP_LOOP_BEGIN      = 0x04
    OP_LOOP_END        = 0x05
    OP_SET_CFG         = 0x06
    OP_HALT            = 0x07
    # TFU Matrix
    OP_BANG_MATMUL     = 0x10
    OP_BANG_CONV2D     = 0x11
    OP_BANG_SPARSE_MM  = 0x12
    OP_BANG_QUANT_MM   = 0x13
    OP_BANG_GEMM_TILE  = 0x14
    # VFU Vector / SFU
    OP_BANG_VADD       = 0x20
    OP_BANG_VMUL       = 0x21
    OP_BANG_SOFTMAX    = 0x22
    OP_BANG_ROPE       = 0x23
    OP_BANG_RMSNORM    = 0x24
    OP_BANG_SWIGLU     = 0x25
    OP_BANG_QUANT_STAT = 0x26
    OP_BANG_VSUB       = 0x27
    OP_BANG_VRELU      = 0x28
    OP_BANG_VMAX       = 0x29
    OP_BANG_VREQUANT   = 0x2A
    OP_BANG_VCONV_Q2I8 = 0x2B
    OP_BANG_VCONV_I82Q = 0x2C
    # MFU DMA
    OP_BANG_MEMCPY_1D  = 0x30
    OP_BANG_MEMCPY_2D  = 0x31
    OP_BANG_GATHER     = 0x32
    OP_BANG_SCATTER    = 0x33
    OP_BANG_DECOMP_DMA = 0x34
    OP_BANG_TRANSPOSE  = 0x35
    # MPU Collective & LLM
    OP_MPU_BCAST_SRAM  = 0x38
    OP_MPU_ALLREDUCE   = 0x39
    OP_LLM_KV_PACK     = 0x3A
    OP_LLM_SPEC_VERIFY = 0x3B


class CollOp(IntEnum):
    BROADCAST      = 0
    REDUCE         = 1
    REDUCE_SCATTER = 2
    ALLGATHER      = 3
    ALLREDUCE      = 4
    ALLTOALL       = 5
    BARRIER        = 6


class RedFunc(IntEnum):
    SUM = 0
    MAX = 1
    MIN = 2


@dataclass
class MluInst:
    opcode: int
    engine: int
    prec: int = Prec.INT8
    sparse_mode: int = SparseMode.DENSE
    src_space: int = MemSpace.NRAM
    dst_space: int = MemSpace.NRAM
    dep_mask: int = 0
    tag_id: int = 0
    dst_addr: int = 0
    src0_addr: int = 0
    src1_or_strd: int = 0
    len_or_dims: int = 0
    comment: str = ""

    def encode(self) -> int:
        w = 0
        w |= (int(self.opcode) & 0x3F) << 122
        w |= (int(self.engine) & 0x07) << 119
        w |= (int(self.prec) & 0x07) << 116
        w |= (int(self.sparse_mode) & 0x03) << 114
        w |= (int(self.src_space) & 0x07) << 111
        w |= (int(self.dst_space) & 0x07) << 108
        w |= (int(self.dep_mask) & 0x0F) << 104
        w |= (int(self.tag_id) & 0xFF) << 96
        w |= (int(self.dst_addr) & 0xFFFFFFFF) << 64
        w |= (int(self.src0_addr) & 0xFFFFFFFF) << 32
        w |= (int(self.src1_or_strd) & 0xFFFF) << 16
        w |= (int(self.len_or_dims) & 0xFFFF)
        return w

    @classmethod
    def decode(cls, word: int) -> "MluInst":
        return cls(
            opcode=(word >> 122) & 0x3F,
            engine=(word >> 119) & 0x07,
            prec=(word >> 116) & 0x07,
            sparse_mode=(word >> 114) & 0x03,
            src_space=(word >> 111) & 0x07,
            dst_space=(word >> 108) & 0x07,
            dep_mask=(word >> 104) & 0x0F,
            tag_id=(word >> 96) & 0xFF,
            dst_addr=(word >> 64) & 0xFFFFFFFF,
            src0_addr=(word >> 32) & 0xFFFFFFFF,
            src1_or_strd=(word >> 16) & 0xFFFF,
            len_or_dims=word & 0xFFFF,
        )

    def to_hex128(self) -> str:
        return f"{self.encode():032x}"

    def disasm(self) -> str:
        try:
            op_name = Opcode(self.opcode).name
        except ValueError:
            op_name = f"ILLEGAL(0x{self.opcode:02x})"
        c = f"  // {self.comment}" if self.comment else ""
        return (
            f"{op_name:<20s} eng={self.engine} prec={self.prec} "
            f"src={self.src_space}:0x{self.src0_addr:04x} "
            f"dst={self.dst_space}:0x{self.dst_addr:04x} "
            f"s1=0x{self.src1_or_strd:04x} len=0x{self.len_or_dims:04x} "
            f"dep=0x{self.dep_mask:x} tag={self.tag_id}{c}"
        )


def _engine_dep_bit(eng: int) -> int:
    if eng == Engine.TFU_MAT:
        return 0x1
    if eng == Engine.VFU_VEC:
        return 0x2
    if eng == Engine.MFU_DMA:
        return 0x4
    if eng in (Engine.MPU_COL, Engine.LLM_KV):
        return 0x8
    return 0x0


class ProgramBuilder:
    """Structured BANG ISA emitter with static dependency analysis and verification."""

    def __init__(self, max_imem: int = 2048):
        self.insts: List[MluInst] = []
        self.max_imem = max_imem
        self._next_tag = 1

    def _alloc_tag(self) -> int:
        t = self._next_tag
        self._next_tag = 1 if self._next_tag >= 254 else (self._next_tag + 1)
        return t

    def emit(self, inst: MluInst) -> int:
        if inst.tag_id == 0 and inst.engine != Engine.ICU_CTRL:
            inst.tag_id = self._alloc_tag()
        idx = len(self.insts)
        if idx >= self.max_imem:
            raise OverflowError(f"Program exceeded IMEM_DEPTH={self.max_imem}")
        self.insts.append(inst)
        return idx

    # ---- Control & CSR helpers ----
    def nop(self, comment: str = "") -> int:
        return self.emit(MluInst(Opcode.OP_NOP, Engine.ICU_CTRL, comment=comment))

    def sync_ipu(self, dep_mask: int = 0xF, comment: str = "") -> int:
        return self.emit(MluInst(Opcode.OP_SYNC_IPU, Engine.ICU_CTRL, dep_mask=dep_mask, comment=comment))

    def sync_cluster(self, comment: str = "") -> int:
        return self.emit(MluInst(Opcode.OP_SYNC_CLUSTER, Engine.ICU_CTRL, dep_mask=0xF, comment=comment))

    def set_cfg(self, reg_id: int, val: int, src1: int = 0, length: int = 0, comment: str = "") -> int:
        return self.emit(MluInst(
            Opcode.OP_SET_CFG, Engine.ICU_CTRL,
            dst_addr=reg_id & 0xF, src0_addr=val & 0xFFFFFFFF,
            src1_or_strd=src1 & 0xFFFF, len_or_dims=length & 0xFFFF,
            comment=comment,
        ))

    def set_wram_pp(self, sel: int, comment: str = "") -> int:
        return self.set_cfg(0, sel & 1, comment=comment or f"wram_pp={sel & 1}")

    def set_vfu_lut_word(self, word_idx: int, val32: int, comment: str = "") -> int:
        assert 0 <= word_idx < 4
        return self.set_cfg(1 + word_idx, val32, comment=comment or f"vfu_lut[{word_idx}]=0x{val32:08x}")

    def set_vfu_lut_bcast(self, val32: int, comment: str = "") -> int:
        return self.set_cfg(6, val32, comment=comment or f"vfu_lut_bcast=0x{val32:08x}")

    def set_requant_cfg(self, mult: int, shift: int, relu: bool = False, comment: str = "") -> int:
        val = (mult & 0xFFFF) | ((shift & 0x1F) << 16) | ((1 if relu else 0) << 24)
        return self.set_vfu_lut_word(0, val, comment=comment or f"requant mult={mult} sh={shift} relu={int(relu)}")

    def set_core_mask(self, mask: int, comment: str = "") -> int:
        return self.set_cfg(7, mask & 0xF, comment=comment or f"core_mask=0x{mask:x}")

    def loop_begin(self, count: int, comment: str = "") -> int:
        return self.emit(MluInst(Opcode.OP_LOOP_BEGIN, Engine.ICU_CTRL, len_or_dims=count, comment=comment))

    def loop_end(self, comment: str = "") -> int:
        return self.emit(MluInst(Opcode.OP_LOOP_END, Engine.ICU_CTRL, comment=comment))

    def halt(self, comment: str = "HALT") -> int:
        return self.emit(MluInst(Opcode.OP_HALT, Engine.ICU_CTRL, dep_mask=0xF, comment=comment))

    # ---- DMA helpers ----
    def memcpy_1d(self, src_space: MemSpace, src_addr: int,
                  dst_space: MemSpace, dst_addr: int,
                  beats: int, dep_mask: int = 0, comment: str = "") -> int:
        assert (src_addr & 7) == 0 and (dst_addr & 7) == 0, "DMA addresses must be 8B aligned"
        assert beats >= 1
        return self.emit(MluInst(
            Opcode.OP_BANG_MEMCPY_1D, Engine.MFU_DMA,
            src_space=src_space, dst_space=dst_space,
            src0_addr=src_addr, dst_addr=dst_addr,
            len_or_dims=beats, dep_mask=dep_mask, comment=comment,
        ))

    def load_wram_rows(self, src_space: MemSpace, src_bank_addrs: List[int],
                       wram_start_row: int, num_rows: int,
                       dep_mask: int = 0, comment: str = "") -> None:
        """Load num_rows x 256-bit weight rows into WRAM shadow banks 0..3."""
        assert len(src_bank_addrs) == 4
        assert wram_start_row + num_rows <= 128
        for b in range(4):
            wram_byte_addr = (b * 1024) + (wram_start_row * 8)
            self.memcpy_1d(
                src_space, src_bank_addrs[b],
                MemSpace.WRAM, wram_byte_addr,
                num_rows,
                dep_mask=(dep_mask if b == 0 else 0),
                comment=f"{comment} wram_b{b}[{wram_start_row}:+{num_rows}]",
            )

    # ---- TFU Matrix helpers ----
    def gemm_tile(self, act_nram_row: int, wram_row: int, dst_nram_row: int,
                  num_oc: int, k_beats: int, prec: Prec = Prec.INT8,
                  acc_keep: bool = False, dep_mask: int = 0, comment: str = "") -> int:
        """Execute OP_BANG_GEMM_TILE: num_oc (1..8) output channels x k_beats (1..128)."""
        assert 1 <= num_oc <= 8
        assert 1 <= k_beats <= 128
        assert 0 <= act_nram_row < 128 and 0 <= dst_nram_row < 128 and 0 <= wram_row < 128
        src1 = (wram_row & 0x7F) | (0x8000 if acc_keep else 0)
        dims = ((num_oc & 0xFF) << 8) | (k_beats & 0xFF)
        return self.emit(MluInst(
            Opcode.OP_BANG_GEMM_TILE, Engine.TFU_MAT, prec=prec,
            src_space=MemSpace.NRAM, dst_space=MemSpace.NRAM,
            src0_addr=act_nram_row * 64,
            dst_addr=dst_nram_row * 64,
            src1_or_strd=src1, len_or_dims=dims,
            dep_mask=dep_mask, comment=comment,
        ))

    # ---- VFU Vector / SFU helpers ----
    def vfu_op(self, opcode: Opcode, src0_addr: int, dst_addr: int,
               src1_addr: int = 0, prec: Prec = Prec.INT8,
               cont_mode: bool = False, dep_mask: int = 0, comment: str = "") -> int:
        assert (src0_addr & 7) == 0 and (dst_addr & 7) == 0
        s1 = (src1_addr & 0xFFF8) | (1 if cont_mode else 0)
        return self.emit(MluInst(
            opcode, Engine.VFU_VEC, prec=prec,
            src_space=MemSpace.NRAM, dst_space=MemSpace.NRAM,
            src0_addr=src0_addr, dst_addr=dst_addr,
            src1_or_strd=s1, len_or_dims=8,
            dep_mask=dep_mask, comment=comment,
        ))

    # ---- Multi-Chip Hardware Collective helper ----
    def collective(self, coll_op: CollOp, sram_src_byte: int, sram_dst_byte: int,
                   num_elems: int, red_func: RedFunc = RedFunc.SUM,
                   root: int = 0, q88_mode: bool = False, comment: str = "") -> int:
        """Emit external 4-chip PCS collective instruction (MEM_SPACE_MLULK)."""
        assert (sram_src_byte & 7) == 0 and (sram_dst_byte & 7) == 0
        root_field = (root & 0x3) | (0x4 if q88_mode else 0x0)
        s1 = (int(coll_op) & 0x7) | ((int(red_func) & 0x3) << 3) | ((root_field & 0x7) << 5)
        return self.emit(MluInst(
            Opcode.OP_MPU_ALLREDUCE, Engine.MPU_COL,
            src_space=MemSpace.MLULK, dst_space=MemSpace.MLULK,
            src0_addr=sram_src_byte, dst_addr=sram_dst_byte,
            src1_or_strd=s1, len_or_dims=num_elems,
            dep_mask=0xF, comment=comment or f"COLL {coll_op.name} n={num_elems}",
        ))

    # ---- Static Dependency Analyzer & Conservative Interlock Pass ----
    def analyze_dependencies(self) -> Tuple[int, int]:
        """Static RAW/WAR/WAW analyzer over emitted instructions.
        Automatically fills dep_mask bits for cross-engine dependencies on NRAM/SRAM/WRAM
        and verifies round-trip 128-bit encode/decode integrity.
        Returns (num_deps_added, total_insts).
        """
        deps_added = 0
        # Track last writer engine per (space, 64B-line or full space)
        last_writer_eng: dict = {}
        last_reader_eng: dict = {}

        def _regions(inst: MluInst) -> Tuple[List[Tuple[int, int]], List[Tuple[int, int]]]:
            rds, wrs = [], []
            op = inst.opcode
            if op in (Opcode.OP_BANG_MEMCPY_1D, Opcode.OP_BANG_MEMCPY_2D,
                      Opcode.OP_BANG_GATHER, Opcode.OP_BANG_SCATTER,
                      Opcode.OP_BANG_DECOMP_DMA, Opcode.OP_BANG_TRANSPOSE):
                beats = max(1, inst.len_or_dims)
                for b in range(beats):
                    rds.append((inst.src_space, (inst.src0_addr + b * 8) >> 3))
                    wrs.append((inst.dst_space, (inst.dst_addr + b * 8) >> 3))
            elif op == Opcode.OP_BANG_GEMM_TILE:
                k_beats = max(1, inst.len_or_dims & 0xFF)
                base_row = (inst.src0_addr >> 6) & 0x7F
                for k in range(k_beats):
                    for w in range(4):
                        rds.append((MemSpace.NRAM, ((base_row + k) * 8) + w))
                dst_row = (inst.dst_addr >> 6) & 0x7F
                for w in range(4):
                    wrs.append((MemSpace.NRAM, (dst_row * 8) + w))
            elif inst.engine == Engine.VFU_VEC:
                s0 = inst.src0_addr >> 3
                s1 = (inst.src1_or_strd & 0xFFF8) >> 3
                d0 = inst.dst_addr >> 3
                rds.extend([(MemSpace.NRAM, s0), (MemSpace.NRAM, s0 + 1)])
                if s1 != 0:
                    rds.extend([(MemSpace.NRAM, s1), (MemSpace.NRAM, s1 + 1)])
                else:
                    rds.extend([(MemSpace.NRAM, s0 + 2), (MemSpace.NRAM, s0 + 3)])
                wrs.extend([(MemSpace.NRAM, d0), (MemSpace.NRAM, d0 + 1)])
            return rds, wrs

        for inst in self.insts:
            # Verify bit-exact encode/decode round-trip
            enc = inst.encode()
            dec = MluInst.decode(enc)
            assert dec.encode() == enc, f"ISA encode/decode mismatch on {inst.disasm()}"

            if inst.opcode in (Opcode.OP_SYNC_IPU, Opcode.OP_SYNC_CLUSTER,
                               Opcode.OP_SET_CFG, Opcode.OP_HALT) or (
                inst.opcode == Opcode.OP_MPU_ALLREDUCE and inst.src_space == MemSpace.MLULK
            ):
                last_writer_eng.clear()
                last_reader_eng.clear()
                continue

            if inst.engine == Engine.ICU_CTRL:
                continue

            rds, wrs = _regions(inst)
            needed_mask = 0
            # RAW: reading a location written by another engine
            for reg in rds:
                if reg in last_writer_eng and last_writer_eng[reg] != inst.engine:
                    needed_mask |= _engine_dep_bit(last_writer_eng[reg])
            # WAW & WAR: writing a location written or read by another engine
            for reg in wrs:
                if reg in last_writer_eng and last_writer_eng[reg] != inst.engine:
                    needed_mask |= _engine_dep_bit(last_writer_eng[reg])
                if reg in last_reader_eng and last_reader_eng[reg] != inst.engine:
                    needed_mask |= _engine_dep_bit(last_reader_eng[reg])

            if needed_mask & ~inst.dep_mask:
                inst.dep_mask |= needed_mask
                deps_added += 1

            for reg in rds:
                last_reader_eng[reg] = inst.engine
            for reg in wrs:
                last_writer_eng[reg] = inst.engine

        return deps_added, len(self.insts)

    def to_hex_lines(self) -> List[str]:
        return [inst.to_hex128() for inst in self.insts]

    def dump_disasm(self) -> str:
        return "\n".join(f"{i:04d}: {inst.disasm()}" for i, inst in enumerate(self.insts))
