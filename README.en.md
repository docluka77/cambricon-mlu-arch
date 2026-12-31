# Cambricon MLU590 / MLU690 architecture study

[中文主页](README.md) · [MTP cluster](docs/MTP_CLUSTER.md) · [Host and AXI](docs/HOST_AXI.md) · [Links and replay](docs/LINK_RECOVERY.md) · [Vector functions](docs/VECTOR_FUNCTIONS.md) · [Tensor arithmetic](docs/TENSOR_ARITHMETIC.md) · [Decoder inference](docs/DECODER_INFERENCE.md) · [Issue and writeback](docs/ISSUE_WRITEBACK.md) · [Memory and layout](docs/MEMORY_PHYSICAL.md) · [Verification atlas](docs/VERIFICATION.md) · [Models and recovery](docs/MODEL_EXECUTION.md) · [Phase 4A](docs/PHASE4A.md) · [Illustrated guide in Chinese](docs/ARCHITECTURE.md) · [Six figures in PDF](docs/figures/architecture.pdf) · [Editable draw.io source](docs/figures/architecture.drawio) · [Verification records](results/master_audit_summary.json)

Follow a 128-bit instruction from a Python reference model to a SystemVerilog scoreboard, banked memories and tensor writeback. A separate four-rank design lets you trace two AllReduce schedules and inspect how link replay stalls progress.

![One cluster with four IPUs and an MPU. An enlarged IPU shows how NRAM and WRAM feed tensor and vector operations.](docs/figures/chip.svg)

**Figure 1.** The [chip top](rtl/mlu_chip_top.sv) instantiates one [cluster](rtl/mlu_mtp_cluster.sv). Its four IPUs access a shared SRAM through the MPU and global memory through a separate arbiter. The inset shows two [IPU](rtl/mlu_ipu_core.sv) datapaths. Orange marks the MPU broadcast and the tensor interface.

> This independent project studies `MLUarch05` and `MLUarch06`. The instruction encoding, storage dimensions and cycle behavior describe this repository. Compatibility with vendor binaries and timing on commercial silicon remain unverified.

## MTP cluster and shared SRAM

**Why do four IPUs sometimes need 48 more cycles for the same 16 dot products?** The R14 cluster experiment fixes the work at 512 INT8 MACs. One IPU takes 467 cycles. Four IPUs finish in **134 cycles for a 3.485× speedup** when inputs occupy B0–B3 and outputs occupy B4–B7. Packing inputs in B0 and outputs in B4 takes 182 cycles. Both layouts spend 22 cycles loading weights. The difference is 12 cycles in each of four waves.

![Four workers calculate 16 dots. The first four results are ready at t41 and stored at t46.](docs/figures/mtp/overview.svg)

**Who issues the instructions?** The original and extended UVM tests use the command processor to exercise Union Task dispatch and barriers. The fixed-work experiment drives the four instruction ports directly to supply distinct addresses. Timing starts with private weight loading and ends with the final barrier acknowledgement.

<details>
<summary>Inspect the MTP cluster, partial issue and barrier timing</summary>

![A command processor feeds four IPU instruction ports and a separate MPU with eight SRAM banks.](docs/figures/mtp/topology.svg)

![At PC 92 the four ports accept the same instruction on successive edges C722 through C725.](docs/figures/mtp/dispatch.svg)

PC 92 reaches the four IPUs at C722–C725. PC 93 waits for the selected local queues to drain. All requests are present at C730, ACK arrives at C731 and four new retirements are visible at C732.

![At PC 93 the sync mask grows from 0001 to 1111. ACK arrives at C731 and four retirements are visible at C732.](docs/figures/mtp/barrier.svg)

![All 28 cycles of the first striped wave, including memory grants, TFU inputs, results and barrier.](docs/figures/mtp/beat.svg)

</details>

**The last arrival sets the pace.** With 16 reads per IPU and one shared bank, IPU0 reaches the barrier at t50 and IPU3 at t98. Four banks bring every IPU to the barrier at t50. The run drops from 100 to 52 cycles.

![One hundred cycles of grants, stalls and barrier arrivals plus the grant order with one, two or four banks.](docs/figures/mtp/arbitration.svg)

<details>
<summary>Inspect bank mapping, external priority and the overlap between broadcast and synchronization</summary>

![Two placements of the same tiles, packed in B0 and B4 or striped across the eight banks.](docs/figures/mtp/banks.svg)

![Per-core arrival times, common ACK and useful bandwidth for four 64-word read workloads.](docs/figures/mtp/service.svg)

![The MPU assembles four 64-bit words and replicates the 256-bit value to all four NRAMs.](docs/figures/mtp/broadcast.svg)

Mask `0101` waits for IPU0 and IPU2. The ACK reaches all four ports at t2. The MPU finishes at t7. All 192 words read back from the four NRAMs match across the two broadcasts.

![The barrier for mask 0101 acknowledges at t2 while the six-beat broadcast finishes at t7.](docs/figures/mtp/fanout.svg)

</details>

**A shared destination can hide a missing store.** In the original UVM test the final values match, but eight intended writes produce seven grants. Distinct destinations and sentinel values expose the missing second word from IPU3. This stress case is excluded from the speedup comparison.

<details>
<summary>Inspect the retry slot, the missing word and an eleven-point phase sweep</summary>

![IPU3 retains 0x086 in its retry slot and the sentinel remains at 0x087.](docs/figures/mtp/retry.svg)

![With the other ports fixed, offsets 0–3 leave one mismatch. All eight words match at offsets 4–10.](docs/figures/mtp/phase.svg)

</details>

**All six scaling runs check every output.** Each run compares 16 TFU results and the corresponding SRAM readbacks. At four IPUs the striped layout reaches 87.13% parallel efficiency and the packed layout reaches 64.15%.

![The same 512 MACs take 467 cycles with one IPU and 134 or 182 cycles with four.](docs/figures/mtp/scaling.svg)

<details>
<summary>Inspect utilization, result checks, placement and 13 control-power estimates</summary>

![TFU and MFU busy fractions, granted accesses and denied port cycles for the two layouts.](docs/figures/mtp/occupancy.svg)

![All sixteen dot products with result cycles, SRAM addresses and a worked arithmetic check.](docs/figures/mtp/results.svg)

![All 2,801 placed control instances and timing slack at three corners.](docs/figures/mtp/placement.svg)

![Estimated arbitration and synchronization power and energy from 13 post-CTS activity windows.](docs/figures/mtp/energy.svg)

Post-CTS activity on ASAP7 covers SRAM arbitration, row selection, response tracking and the barrier. This logic consumes an estimated 20.4520 pJ over 134 cycles in the striped four-IPU run. Compute engines, data paths and memory arrays are outside this estimate.

</details>

[Full traces and experiment details](docs/MTP_CLUSTER.md) · [17-page vector atlas](docs/figures/mtp/mtp.pdf) · [Six editable diagrams](docs/figures/mtp/mtp.drawio)

## Arm host and AXI buses

**How many addresses does a 64-byte DMA instruction issue?** At PC 4, the single-clock SoC in the R14 development snapshot transfers eight consecutive words starting at `0x0200`. VCS records **eight AR handshakes and eight RLAST transfers**. The bridge issues a separate 64-bit INCR transaction for each word with `AxLEN = 0`. The first word, `0xCAFE000000000001`, arrives at C280 and returns to memory at C372 with all 64 bits intact.

![The dot product and the copied 64-bit word reach memory with opposite AW and W arrival orders.](docs/figures/axi/journey.svg)

The same run writes the 32-element INT8 dot product **384** to `0x0400`. Data transfers at C367 and the address at C368. The next write reverses the order with its address at C371 and data at C372. The B responses follow at C369 and C373.

<details>
<summary>Follow the Arm-facing AXI4-Lite port through CSRs, IMEM, the doorbell and response stalls</summary>

![The Arm-facing AXI4-Lite interface and HBM-facing AXI4 master with the mapped logic outlined.](docs/figures/axi/bridge.svg)

The UVM driver loads 15 BANG instructions with 60 writes and submits `0x000F0000` at `0x000C`. An independent readback verifies all 60 words through each of two address windows.

![Four 32-bit words at PC 0, their addresses in both windows and the assembled 128-bit instruction.](docs/figures/axi/imem.svg)

![Separate address and data slots feed a write-priority MMIO port.](docs/figures/axi/join.svg)

![Twelve cycles of simultaneous requests, response backpressure and independent channel transfers.](docs/figures/axi/lite.svg)

</details>

<details>
<summary>Inspect eight single-beat reads, the four-entry FIFO and both write orders</summary>

![Eight addressed reads with eight RLAST handshakes for one 64-byte DMA transfer.](docs/figures/axi/beats.svg)

![Four queued writes, independent AW and W completion flags and a shared read fence.](docs/figures/axi/fifo.svg)

![Nine edges from seed 7702 show W first at C367 and AW first at C371.](docs/figures/axi/write.svg)

</details>

**When can the pending read proceed?** In a directed replay, the final queue entry leaves at t8 and the last B arrives at t12. The bridge observes the clear condition at t13, asserts ARVALID at t14, transfers AR at t16 and receives R at t19. Changing the read address to a different line leaves these times unchanged.

![A read requested at t4 waits for the final B at t12, AR at t16 and R at t19.](docs/figures/axi/raw.svg)

<details>
<summary>Inspect two cases at the limits of the ordering mechanism</summary>

![A full FIFO misses a fifth offer and the three-bit pending count wraps after eight unacknowledged writes.](docs/figures/axi/limits.svg)

The chip write input has no ready signal. A full queue misses a fifth offer even with a simultaneous pop. Eight writes without a response wrap the three-bit count, allowing AR before the first B. These directed tests exceed the traffic seen in the original SoC runs, where both counts peaked at one.

</details>

**Where did the 46 extra cycles go?** Both runs complete 16 reads, two writes and 32 MACs. Fourteen addresses wait an extra cycle and 16 read responses take two extra cycles each. The command processor counter rises from **121 to 167 cycles**.

![The 46 extra processor cycles break down into 14 AR waits and 32 cycles of added read latency.](docs/figures/axi/delay.svg)

<details>
<summary>Compare bandwidth and latency across 512 individual requests</summary>

![Throughput and duration of eight 512-byte replays, including the 775.76 MB/s write stream.](docs/figures/axi/rate.svg)

![Individual completion latencies for 512 requests and the mean, P95 and range per stream.](docs/figures/axi/latency.svg)

At 100 MHz each test transfers 512 bytes. Sustained writes reach 775.76 MB/s, falling to 517.17 MB/s under staggered throttling. Serialized reads with two cycles from AR to R deliver 200.00 MB/s.

</details>

<details>
<summary>Inspect placement, three timing corners and 13 activity windows</summary>

![DEF origins for 4,550 placed instances with max-delay and register timing slack at three corners.](docs/figures/axi/placement.svg)

![Average power and integrated energy in 13 activity windows covering loading, program execution and directed streams.](docs/figures/axi/energy.svg)

Only the AXI, MMIO and request handling logic is placed on ASAP7. From the doorbell to the first returned halted status, estimated TT energy rises from 68.0359 to 92.1269 pJ. The estimates exclude the host CPU, compute logic, HBM controller and PHY.

</details>

[Transaction traces and measurement details](docs/HOST_AXI.md) · [15-page vector atlas](docs/figures/axi/axi.pdf) · [Six editable diagrams](docs/figures/axi/axi.drawio)

## NoC, C2C and link recovery

**Why does one payload carry three CRC values?** In the R14 four-chip VCS/UVM trace, chip 1 injects the second body flit at C7. A bit flip triggers rejection at C8. The first replay at C9 coincides with an outage. After retraining, the retained word leaves with sequence zero at C35, crosses the next link at C37 and reaches chip 3 at C42. The payload stays `01A5010300000002`. The destination accepts it once.

![A body flit travels from chip 1 to chip 3. Its low 96 bits survive rejection at C8, retransmission at C35 and consumption at C42.](docs/figures/link/journey.svg)

**Follow the physical route.** The forward ring uses a digital PCS and a receive FIFO per hop. Reverse and diagonal routes use direct FIFOs. The multi-credit experiments exercise a separate reliable link. The OAM tests retain one outstanding unicast per hop.

![The four-router ring and one forward hop through packet selection, PCS and a two-entry receive FIFO.](docs/figures/link/topology.svg)

<details>
<summary>Five-port routing, dual VCs, wormhole locking, round-robin arbitration and reduction</summary>

![Five dual-VC inputs, rotating priority, packet ownership and a five-input 64-bit reduction.](docs/figures/link/router.svg)

![A VC0 packet retains ownership through a two-cycle stall. VC1 transfers at C6. Three equal input loads expose contention.](docs/figures/link/grants.svg)

Five inputs each send 64 flits. Distinct outputs drain in 65 clocks and a shared output takes 321. With reduction enabled, 320 input words produce 64 sums in 65 clocks.

</details>

<details>
<summary>128-bit C2C frames, CRC-16 and Go-Back-N replay at a full buffer</summary>

![The 128-bit frame, physical sequence, CRC, address and data fields show why flipping bit zero generates a NACK.](docs/figures/link/frame.svg)

![A write to slot zero preserves the overwritten entry. Nine encoded words replay from the saved register and eight slots.](docs/figures/link/history.svg)

Sequences 8 and 0 map to slot 0. A request for sequence 0 as sequence 8 arrives saves the overwritten word in a separate register. All nine encoded words replay in order.

</details>

**When does a credit return?** The four-stream link tracks a 5-bit physical sequence and a 4-bit logical delivery sequence. An accepted word can still occupy a sender slot. After the local reset at C15, two duplicates restore feedback. The first slot retires at C18.

![A full window times out at C14. After reset, two duplicates regenerate feedback. Retirement starts at C18.](docs/figures/link/timeout.svg)

<details>
<summary>Credit accounting, per-stream backpressure, useful bandwidth and tail latency at three window depths</summary>

![Per-stream room, age-aware arbitration, owner window, cumulative feedback and logical duplicate filtering.](docs/figures/link/credit.svg)

![Admission during a per-stream stall compared with an outage of the entire link.](docs/figures/link/availability.svg)

![Useful bytes per clock across six schedules and three credit depths for four streams.](docs/figures/link/windows.svg)

![Mean and P95 clocks from admission to delivery and retirement under six schedules.](docs/figures/link/latency.svg)

Each run drains 256 new words with seven retained data bytes per word. Increasing the window from two to four slots reduces the clean run from 385 to 258 clocks. Throughput includes fill and drain. Latency starts at admission.

</details>

**The destination can finish before the sender knows.** In seed 861, the destination consumes the word at C31 and the sender sees the ACK at C38. Four duplicates are suppressed. Across eight outage tests, **768 packets and 3,072 flits** pass checks for ordering, framing and duplicate delivery.

![Two one-cycle cuts show CRC rejection before delivery and four suppressed duplicates after acknowledgement loss.](docs/figures/link/cut.svg)

<details>
<summary>Isolation and retraining, eight fault schedules, shard deadlines and the four-chip Transformer</summary>

![Guard states, retained retry slot and delivery phases that survive local PCS reset.](docs/figures/link/guard.svg)

![Outage duration, time to acknowledgement and flit latency statistics in eight four-chip fault tests.](docs/figures/link/cuts.svg)

![Four score shards under receipt loss, first-copy loss and permanent loss, including the explicit missing-source mask.](docs/figures/link/receipt.svg)

![Four-chip Transformer cycle counts, received flits, reset ticks and dump comparisons with and without injected faults.](docs/figures/link/model.svg)

The archived Transformer runs take 11,607 and 11,919 active clocks, a 2.69% increase. All four memory dumps match byte for byte. The reset counter sums asserted signals across four links and clock cycles.

</details>

**Placement and power.** All three ASAP7 RVT blocks have positive TT setup and hold slack at 5 ns. The reliable link has **−6.975 ps SS setup slack**. The plots use DEF coordinates and estimated placement parasitics after clock tree synthesis.

![Placed DEF origins at a common scale with flip-flops and clock buffers highlighted. Three-corner slack includes the SS violation.](docs/figures/link/layout.svg)

<details>
<summary>Eleven gate activity traces, average power and energy per accepted output</summary>

![Power, duration and estimated energy per accepted output for eleven post-CTS gate activity traces.](docs/figures/link/energy.svg)

A periodic outage extends the four-slot run from 258 to 323 clocks. Average power falls from 2.1294 to 1.9503 mW while energy rises from 10.7300 to 12.3035 pJ per output. These estimates cover digital logic only and exclude analog transceivers and board channels.

</details>

[Trace and methods in Chinese](docs/LINK_RECOVERY.md) · [18-page vector PDF](docs/figures/link/link.pdf) · [Eight editable diagrams](docs/figures/link/link.drawio) · [Evidence and scope](docs/LINK_RECOVERY.md#evidence)

## VFU and SFU execution in seven stages

**Why does a single live attention score return `0x00F9`?** At C1256, IPU0 on rank zero reads one score of −109 and seven masked scores of −32000 in the four-chip R14 decoder trace. After subtracting the maximum, the live entry contributes 256 to the denominator. The exponential approximation assigns each masked entry a minimum code of one. At C1264 the monitor reads **⌊65536 / 263⌋ = 249**, or 0.97265625. All seven masked outputs truncate to zero.

![One live logit and seven masked lanes produce a denominator of 263 and an output code of 249. The lower panel lists all eight attention rows.](docs/figures/vector/mask.svg)

**Two multiplier banks serve four operations.** Four stages prepare reductions, piecewise linear functions and scalar lookups. Three stages form products, shift or correct the result and write it back. The second bank checks the trial quotient for Softmax, forms cross products for RoPE and multiplies the SiLU intermediate by the up projection for SwiGLU.

![Three 128-bit inputs feed scalar reductions, lookup tables and two banks of eight multipliers. The table maps four operations to the banks.](docs/figures/vector/datapath.svg)

<details>
<summary>Inspect the handshake, four-chip issue times and Softmax corrections</summary>

![Two Softmax commands with acceptance at C0 and C8. The first result becomes valid after C7. Intermediate codes follow lane zero.](docs/figures/vector/timing.svg)

The unit accepts a command at C0, asserts output valid after C7 and can accept another command at C8. At 1 GHz the upper bound is 125 million eight-lane vectors per second. The IPU monitor samples at rising edges and records an eight-cycle gap between input and output for all 208 replayed commands.

![Ninety-six commands across two layers and four positions on rank zero. Each row uses cycles from the start of that layer.](docs/figures/vector/decoder.svg)

Each row starts at a layer boundary. The two layers execute 96 special-function commands across four positions. The next three figures use separate unit tests to exercise the running denominator and integer quotient.

![Three Softmax updates. The second maximum rises to 768, rescaling the previous denominator from 570 to 77.](docs/figures/vector/online.svg)

![High and low table addresses for a denominator of 570 and two observed quotient corrections in opposite directions.](docs/figures/vector/reciprocal.svg)

Of 4,096 random lanes, four trial quotients fell by one and two rose by one. With equal scores across blocks, the probability in each lane falls below one code at block 33.

![The running sum grows over 35 equal vectors. Each lane falls from one code at block 32 to zero at block 33.](docs/figures/vector/boundary.svg)

</details>

<details>
<summary>Recompute RMSNorm, RoPE, SiLU and SwiGLU and follow two fused torch.fx commands</summary>

![Four square sums produce a shared gain of 88,402 in the first RMSNorm. All eight outputs and the full result word are shown.](docs/figures/vector/norm.svg)

![Four RoPE pairs sampled at C8856 with the first pair expanded into four products across both banks.](docs/figures/vector/rotation.svg)

RMSNorm interpolates one gain for eight lanes. RoPE reads four cosine and sine pairs from the IPU and rotates each adjacent pair separately.

![Eight gates around the sigmoid breakpoints. Two arithmetic shifts produce FF17 on lane five.](docs/figures/vector/gating.svg)

![The multiply node in torch.fx emits two SwiGLU commands. Lane inputs and outputs are shown for the first command.](docs/figures/vector/fx.svg)

The single-chip VCS/UVM replay of `fx_swiglu_ffn` took 957 active cycles. Each fused command returned eight lanes. All 2,048 lines of the GDRAM dump matched the frozen run.

</details>

**Integer agreement and approximation error.** All 21,394 full 128-bit VCS results matched the integer reference. The figure below compares 65,536 input codes per function against real exponential and sigmoid values, zooming in on the breakpoints.

![Piecewise exponential and sigmoid against their real functions. Signed error plots mark a worst case from each full input sweep.](docs/figures/vector/pwl.svg)

<details>
<summary>Inspect both interpolation tables and seven comparisons with PyTorch FP64</summary>

![Maximum relative error in each of 64 reciprocal intervals and 48 inverse square root intervals, before restoring the exponent.](docs/figures/vector/tables.svg)

![Root mean square error against PyTorch FP64 for seven paths. Two references for the same rotations isolate the effect of coefficient precision.](docs/figures/vector/accuracy.svg)

Each row covers 4,096 outputs. One code equals 1/256. RoPE has an RMSE of 1.070793 codes with ideal angles and 0.572051 with the coefficients sampled at the port. SwiGLU reaches 11.413885 codes on the same inputs.

</details>

**Gate activity from decoder operands.** A back-to-back replay of the 96 special-function commands on the A399 routed VFU matched every result in the four-chip trace. With idle cycles and other instructions removed, the 768 ns window averages an estimated **23.507 mW**, or **188.057 pJ** per vector. The estimate covers this unit alone, using zero-delay gate activity and extracted parasitics at ASAP7 TT and 1 GHz.

![Internal, switching and leakage estimates for seven streams, followed by 96 decoder commands replayed without gaps in 768 ns.](docs/figures/vector/power.svg)

[Arithmetic and measurement notes in Chinese](docs/VECTOR_FUNCTIONS.md) · [15-page vector PDF](docs/figures/vector/vector.pdf) · [Eight editable drawings](docs/figures/vector/vector.drawio) · [Development snapshot and scope](docs/VECTOR_FUNCTIONS.md#evidence)

## Mixed precision in the TFU

**Where does the next layer get the byte 34?** At C226 in the R14 development snapshot, 64 signed INT4 products sum to **107**. Adding 30, applying ReLU and rounding a two-bit shift gives **34**. At C520 the INT8 layer reads that byte and multiplies it by −3, contributing **−102** to the first score.

![Measured INT4 to INT8 instruction trace. Channel 1 goes from 107 to 34.](docs/figures/arithmetic/mixed.svg)

The second INT4 tile accepts its command at C318 and its first operand pair at C321. The single-chip replay takes 546 active command-processor cycles. All **40 checkpoint values** agree with the integer reference. The eight scores also match the PyTorch integer model.

![A map of 1,024 signed products reconstructed from sixteen pairs of bus values, with cycle and sum per row.](docs/figures/arithmetic/products.svg)

Each row reconstructs one dot product from the operand buses. Blue denotes negative products and brown denotes positive ones. The right margin shows the measured INT32 result. [Recompute C226 from the two bus words](docs/TENSOR_ARITHMETIC.md#model).

![Five formats share a 32-lane Booth bank. INT4 also multiplies the upper nibbles.](docs/figures/arithmetic/fabric.svg)

One command selects a single format. The upper-nibble multipliers double the count to 64 products per beat for INT4. INT8 and the two FP8 formats use 32 slots each, BF16 uses 16.

<details>
<summary>Inspect individual bits, a four-channel tile and every model checkpoint</summary>

![One byte pair yields two integer results. Three encodings produce the same scaled floating product.](docs/figures/arithmetic/bits.svg)

![Eight beats update four outputs. The next tile carries the partial sums forward.](docs/figures/arithmetic/tile.svg)

![Sixteen dot products, biases and activations followed by eight integer scores.](docs/figures/arithmetic/channels.svg)

In the [unit trace](docs/TENSOR_ARITHMETIC.md#array), C0 accepts the command. The final update makes the result valid after C10. A receiver samples it on the next edge. The model counts 1,280 MACs including 128 padded slots in the second layer.

</details>

<details>
<summary>Trace Cambricon-S/X selection, repeated indices and block skips</summary>

![Two groups of selectors and the six nonzero weights in the lower and upper halves.](docs/figures/arithmetic/gather.svg)

![Four skipped commits, the single-beat shortcut and a trailing skip after two bubbles.](docs/figures/arithmetic/skip.svg)

The [sparse replay](docs/TENSOR_ARITHMETIC.md#sparsity) gives 48 for both 2:4 and indexed addressing. Four suppressed commits in eight beats still take ten cycles. A single skipped beat on an empty pipeline can return after C1.

</details>

<details>
<summary>Compare Cambricon-Q statistics, tensor quantization and vector requantization</summary>

![Eight accumulators share one multiplier and pack eight bytes after rounding ties to even.](docs/figures/arithmetic/quant.svg)

![The same eight lanes give scale codes 128 and 7 in the INT4 and INT8 modes.](docs/figures/arithmetic/scale.svg)

![Four-lane requantization splits a product and a shift, then clips to three widths.](docs/figures/arithmetic/requant.svg)

Halving 5 and −7 gives 2 and −4 on the tensor path. The vector path adds a positive rounding bias before an arithmetic shift, producing 3 and −3. [Inspect both rules and all output fields](docs/TENSOR_ARITHMETIC.md#quantization).

</details>

<details>
<summary>Compare 5,120 paired dot products and follow a BF16 rounding error</summary>

![Encoding and output RMSE plus the signed error distribution for each format.](docs/figures/arithmetic/accuracy.svg)

![A 64-term BF16 dot product shows the accumulated effect of shifting every product.](docs/figures/arithmetic/rounding.svg)

All five modes match their bit-level references. For these 1,024 length-64 dot products per format, BF16 input encoding alone gives an RMSE of 0.006200. The scaled RTL output gives 0.491134 after per-product alignment and truncation. [Inputs, units and signed errors](docs/TENSOR_ARITHMETIC.md#error).

</details>

![Three matching-output sparsity controls and a comparison of power and energy with the shared quantizer.](docs/figures/arithmetic/activity.svg)

**Halving the MAC count leaves the command interval at 68 clocks.** Three INT8 runs produce identical outputs. Masking alternate beats gives an estimated 56.420 mW. Driving those weights to zero gives 50.771 mW. Dense mode with the same zeroed weights gives 50.337 mW.

<details>
<summary>Compare internal, switching and leakage power with energy per MAC</summary>

![Internal, switching and leakage estimates with energy per command and per counted MAC.](docs/figures/arithmetic/energy.svg)

Each command consumes 64 input beats. INT4 counts 4,096 MACs and BF16 counts 1,024. Each window covers four commands after one warm-up.

</details>

**Measurement scope.** The R14 RTL and A396 routed TFU come from the development worktree. OpenSTA used extracted SPEF and 12 zero-delay VCS gate traces at ASAP7 TT and 1 GHz. These are block-level power estimates. The full development snapshot remains outside the public branches.

[Arithmetic and evidence](docs/TENSOR_ARITHMETIC.md) · [Power methodology](docs/TENSOR_ARITHMETIC.md#power) · [15-page PDF](docs/figures/arithmetic/arithmetic.pdf) · [Six editable figures](docs/figures/arithmetic/arithmetic.drawio)

## Four-chip inference from prefill to decode

**Does the first key survive an instruction page change?** Rank 0 stores `0005ff4a1ab90366` in layer 0 slot K0 at C1107. At C25553, after two feedback decisions and an IMEM reload, the same 64 bits come back.

[Inference guide (Chinese)](docs/DECODER_INFERENCE.md) · [Layer measurements](docs/DECODER_INFERENCE.md#layers) · [Dispatch trace](docs/DECODER_INFERENCE.md#timeline) · [13-page PDF](docs/figures/decoder/decoder.pdf) · [Six editable diagrams](docs/figures/decoder/decoder.drawio)

![Each rank owns one attention head and eight FFN channels. Two known positions lead to decisions 30, 8 and 27.](docs/figures/decoder/system.svg)

The frozen R14 decoder has two layers, 32 hidden channels and four heads of width eight. Its original single-seed run generates `6 → 30 → 8 → 27`. In a separate replay, the seed and embedding 6 enter prefill together, followed by two single-position decode dispatches. All four final GDRAM dumps match the original run byte for byte.

![One cumulative CP clock axis shows eight layer intervals, sixteen collective waits and the three host dispatches.](docs/figures/decoder/timeline.svg)

**Prefill takes 16,015 cycles. The next two decode steps take 8,383 and 8,633.** These are active cycles on the rank 0 command processor. Host loading, selection and page replacement fall outside this counter. Each short rust mark denotes a collective wait.

<details>
<summary><strong>Follow a head through RMSNorm, RoPE, causal attention and SwiGLU</strong></summary>

![Two pre-normalized residual branches and two rank sums per layer.](docs/figures/decoder/block.svg)

![Measured eight-channel normalization and four rotary pairs.](docs/figures/decoder/norm.svg)

![The two causal attention matrices and the logits and context of the last query.](docs/figures/decoder/attention.svg)

![Gate and up inputs to SwiGLU, followed by the down projection and second sum.](docs/figures/decoder/ffn.svg)

</details>

<details>
<summary><strong>Inspect INT4 and FP8 Flash-KV entries, slot reuse and the four-rank sums</strong></summary>

![A packed INT4 key with its header and an eight-byte FP8 E4M3 key.](docs/figures/decoder/cache.svg)

![Reads and writes to sixteen persistent slots through both decode steps.](docs/figures/decoder/reuse.svg)

![Four partial SRAM words contribute to the first two INT32 sums.](docs/figures/decoder/collective.svg)

Each rank performs 16 KV stores and 40 loads. Both formats encode eight Q8.8 values in one 64-bit local slot. These measurements cover on-chip storage and PCS communication. External flash latency is outside the experiment.

</details>

### The margin behind the final token

At position 3, IDs 27 and 8 score 396 and 384 in raw Q8.8, a gap of **0.046875**. Both the RTL and independent PyTorch FP32 rollout select 27 for this seed. Each black outline marks the largest absolute error in that row.

![Signed errors for all 256 layer output channels. The largest absolute error occurs at channel 28 in the final row.](docs/figures/decoder/accuracy.svg)

<details>
<summary><strong>Intermediate errors, five cache configurations and fault overhead</strong></summary>

![RMSE for eight intermediate tensors at every layer and position.](docs/figures/decoder/stages.svg)

![Five R14 KV format pairs in the original four-dispatch runs.](docs/figures/decoder/formats.svg)

![Extra cycles during link faults and the first four collective chunks.](docs/figures/decoder/latency.svg)

</details>

The continuous run matches **6,400 / 6,400** fixed-point values in each link mode. Faults increase the count from 33,031 to 33,584 cycles. All 553 extra cycles appear in the collective wait state. See [protocols and evidence](docs/DECODER_INFERENCE.md#evidence) and [other seeds with FP32 disagreements](docs/MODEL_EXECUTION.md#decoder).

## From a 128-bit BANG word to writeback

**Why does the copy wait until cycle 223 if the TFU writes at cycle 222?** In the R14 replay of `fx_swiglu_ffn`, the ICU accepts `GEMM_TILE` at C211. The next instruction copies its result from NRAM to GDRAM. Both the explicit TFU dependency and a read of the pending destination at `0x0080` see the old slot at C222. The slot is clear at C223.

[Issue and writeback guide (Chinese)](docs/ISSUE_WRITEBACK.md) · [All 68 instructions](docs/ISSUE_WRITEBACK.md#trace) · [11-page PDF](docs/figures/issue/issue.pdf) · [Six editable diagrams](docs/figures/issue/issue.drawio) · [Evidence](docs/ISSUE_WRITEBACK.md#evidence)

![Word at PC 6 with a magnified header and three interpretations of the low bits.](docs/figures/issue/encoding.svg)

![Two 16-cycle windows show a dependent copy after a tensor result and independent requantization at vector completion.](docs/figures/issue/edges.svg)

**An independent operation can enter on the completion edge.** The vector result appears at C263. Both writes win at C264. At C265, tag 9 returns and tag 10 enters a different slot. C0 marks the first fetch. Numbers after T, V and M are tags.

<details>
<summary><strong>Command routing and the eight scoreboard slots</strong></summary>

![Command descriptors, IMEM, pending core masks, branch handling and drain states.](docs/figures/issue/command.svg)

![A single issue port, five queue indices and two slots used on successive samples.](docs/figures/issue/scoreboard.svg)

![Measured RAW, WAW and WAR examples in SwiGLU and ResMLP.](docs/figures/issue/hazards.svg)

The [public development ICU](https://github.com/docluka77/cambricon-mlu-arch/blob/70f711c300210c177a104e925f57156d987294d9/rtl/mlu_bang_icu.sv#L130-L189) and R14 compare **64-byte** regions. The [existing main example](docs/ARCHITECTURE.md#issue) compares **1 KiB** regions.

</details>

<details>
<summary><strong>Gate projection, overlapping DMA, writeback and bank grants</strong></summary>

![PC 6 through 16 with first issue, wait and done cycles.](docs/figures/issue/trace.svg)

![Tensor, vector and DMA requests, arbitration and tag returns.](docs/figures/issue/writeback.svg)

![Twelve cycles with VFU and MFU work in flight. Two vector results reach GDRAM unchanged.](docs/figures/issue/swiglu.svg)

![An operand retry in the model and simultaneous writes to three banks in a separate experiment.](docs/figures/issue/ports.svg)

</details>

### Where the cycles go

Across six single-chip replays, **6,026 cycles** split into 372 accepts, 1,302 cycles without an IPU request and 4,352 with a request held. Of the latter, **2,526** were copies waiting only for MFU readiness. The 768 cycles with both explicit and address dependencies count once.

![Six cycle counts and four mutually exclusive explanations for stalled requests.](docs/figures/issue/cycles.svg)

<details>
<summary><strong>Two dependency bits and eleven cycles with three queues live</strong></summary>

![A controlled 15-word program takes 324 or 300 cycles depending on two wait bits.](docs/figures/issue/overlap.svg)

In a [separate directed experiment](docs/ISSUE_WRITEBACK.md#experiment), changing two dependency bits on independent operations reduced the total from **324 to 300 cycles**. All 14 output words matched. The six unmodified models had 102 cycles with two queues live and none with three.

</details>

These VCS/UVM traces use the **frozen R14 development snapshot**. All six memory dumps match their archives byte for byte. All 448 values across 25 checkpoints match the fixed-point references.

## From 32 weights in HBM to 144 SRAM macros

**Why read four consecutive words but write them 1,024 bytes apart?** Each WRAM bank spans 128 eight-byte words. The four addresses select four banks at row zero, so the TFU can read all 32 INT8 weights together.

[Memory and physical design](docs/MEMORY_PHYSICAL.md) · [11-page PDF](docs/figures/memory/memory.pdf) · [Four editable diagrams](docs/figures/memory/memory.drawio) · [Verification](#from-an-asynchronous-request-to-gate-equivalence) · [First run](#first-run)

> The [public development snapshot](https://github.com/docluka77/cambricon-mlu-arch/tree/70f711c300210c177a104e925f57156d987294d9) documents the interfaces. R14 identifies a later regression. B-series experiments measure individual implementation stages. The later engineering changes remain outside `main`.

![Two DMA engines feed local memories. Four IPUs share the MPU SRAM and reach HBM through the global port and SoC bridge.](docs/figures/memory/hierarchy.svg)

Default data capacity is **80 KiB per cluster**. Each IPU owns 8 KiB of NRAM and two 4 KiB WRAM buffers. Four IPUs share another 16 KiB through the MPU. I/O DMA handles transfers involving global memory. Move DMA handles on-chip copies.

<details>
<summary>Inspect bank selection, broadcast and the six DMA modes</summary>

![NRAM uses an XOR bank selector. The other memories use high address bits. A broadcast feeds both local memories.](docs/figures/memory/banks.svg)

![The MFU can consume an immediate response or wait for it. A two-dimensional transfer uses independent source and destination row pitches.](docs/figures/memory/dma.svg)

[Address equations](docs/MEMORY_PHYSICAL.md#dma) distinguish a 2D pitch from indexed movement, transposition and byte expansion.

</details>

![Nine copy instructions in a 16-instruction test account for 12 external reads, four local transfers and three external writes.](docs/figures/memory/trace.svg)

The [VCS test](docs/MEMORY_PHYSICAL.md#trace) moves **19 words**. The TFU computes `32 × 5 × 6 = 960`. Two more writes return eight vector sums ranging from 11 to 88.

<details>
<summary>See the standalone MFU after detailed routing</summary>

![MFU DEF signal centerlines and three-corner estimates from extracted parasitics.](docs/figures/memory/mfu.svg)

The [MFU block](docs/MEMORY_PHYSICAL.md#mfu) finished detailed routing with zero reported violations. Setup slack of −866.09 ps at a 667 ps target gives a TT estimate of 652 MHz.

</details>

### From an IPU to the chip floorplan

![Two rows of macros in the standalone IPU and six occupied rows in the chip. Filled and open shapes form high and low halves of a bank.](docs/figures/memory/floorplan.svg)

**Four IPUs contribute 128 macros and the shared memory adds 16.** Each logical bank stores a 72-bit codeword across two macros. SRAM accounts for 71.1% of mapped chip area. B139 restricts the addressable depth to 16 rows per bank.

<details>
<summary>Inspect supply routing, placement, clock tree and power estimates</summary>

![VDD and VSS geometry at the first NRAM macro, with centerline connectivity checks on both floorplans.](docs/figures/memory/grid.svg)

![Mapped area by hierarchy and IPU measurements at 1,500 ps across placement, clock tree synthesis and global routing.](docs/figures/memory/stages.svg)

The [TT global route](docs/MEMORY_PHYSICAL.md#ppa) reports 162,943 µm², −3,331.713 ps setup slack and a vectorless power estimate of 2.014478 W.

</details>

![The Z3 IPU route projected into 10-micrometre bins alongside layer resource use.](docs/figures/memory/route.svg)

A separate IPU experiment, Z3, routes 374,655 nets with zero reported overflow. TT setup slack is −3,118.7603 ps. The full-chip B139 evidence stops at floorplanning and supply connectivity.

<details>
<summary>Compare clock and reset routes and trace the critical WRAM path</summary>

![Clock and reset routes in the same IPU coordinate system.](docs/figures/memory/trees.svg)

![The SS path from the WRAM buffer selector reaches a TFU register at 6.257 ns.](docs/figures/memory/timing.svg)

[Timing reports](docs/MEMORY_PHYSICAL.md#timing) show positive recovery and removal slack across three corners. Setup and hold violations remain.

</details>

## From an asynchronous request to gate equivalence

**Would the checker catch a wrong answer?** Both backpressured runs returned 960. A third run changed only the expected dot product to 777. The UVM scoreboard raised one `CDC_GEMM` error.

[Development evidence in Chinese](docs/VERIFICATION.md) · [Nine-page PDF](docs/figures/verification/verification.pdf) · [Five editable diagrams](docs/figures/verification/verification.drawio) · [Model execution](#from-pytorch-to-four-chips) · [First run](#first-run)

> The figures distinguish [development commit `70f711c`](https://github.com/docluka77/cambricon-mlu-arch/tree/70f711c300210c177a104e925f57156d987294d9) from the later R14 regression snapshot and individual B-series experiments. The later engineering changes remain outside `main`. See [checks on main](#what-the-published-checks-cover) for the shipped code.

![Four queues carry requests and responses between three clocks. Reset bypass and clock gating have separate test controls.](docs/figures/verification/cdc.svg)

Host, core and HBM periods changed from 3.7 / 1.0 / 2.3 ns to 1.1 / 4.3 / 1.7 ns. Both tests recorded 12 reads, three writes, 32 MACs and zero GDRAM request drops. The six status bits synchronize independently.

<details>
<summary>Inspect the pointer crossings, reset witnesses and 66 VCS cases</summary>

![Two Gray pointers cross in opposite directions. Solver steps identify the first witnesses under two reset models.](docs/figures/verification/fifo.svg)

![The 17 VCS suites include 54 normal passes and 12 expected failures. Two SRAM macro tests run separately.](docs/figures/verification/regression.svg)

The [bounded FIFO checks](docs/VERIFICATION.md#cdc) use four 8-bit words. The first read after a reset flush appears at solver step 23 with local release.

</details>

### Power, scan and memory

![The five UPF states expose more source-off to sink-on connections in standby than in deep sleep because the MPU stays powered in standby.](docs/figures/verification/power.svg)

**Standby exposes 3,375 driver–load pairs. Deep sleep exposes 1,251.** The MPU powers down in deep sleep, removing 2,440 IPU-to-MPU pairs from that count. The UPF structure passed its audit. Both DC checks still flagged 3,691 driver–load pairs without isolation and 2,884 retention targets without mapping.

<details>
<summary>Inspect the 723-stage ICU scan chain and the Hsiao parity matrix</summary>

![The isolated wrapper includes 721 ICU bits and two reset stages. One gate latch stays outside the chain.](docs/figures/verification/scan.svg)

TestMAX reports **99.91% stuck-at test coverage** for the isolated ICU wrapper. Each mode independently replayed 926 patterns through VCS. Chip-wide scan coverage remains unmeasured.

![Each of eight Hsiao equations combines 26 data bits with one check bit. Only a correctable error triggers a scrub write.](docs/figures/verification/ecc.svg)

The matrix audit enumerates all 72 single-bit and 2,556 double-bit masks. Separate VCS simulations exercised read/write, SEC, DED and March C− on ASAP7 and SG13G2 macro models.

</details>

![The enlarged asynchronous FIFO and two same-scale SRAM layouts show actual signal segments reconstructed from three routed DEF files.](docs/figures/verification/routes.svg)

The three routed blocks contain **107,410 signal segments** and each finished with zero detailed routing violations. The revised ECC SRAM reached a TT estimate of 775 MHz, up from 377 MHz. Via count fell by 35.0% while estimated TT power at the same period rose from 10.6 to 20.4 mW.

<details>
<summary>Compare SS, TT and FF estimates and read the original slacks</summary>

![Setup slack at 667 ps gives 1,192 MHz for the FIFO and 775 MHz for the revised SRAM at TT.](docs/figures/verification/corners.svg)

All nine [setup slacks](docs/VERIFICATION.md#physical) are negative at 667 ps. Frequencies are derived from the post-route reports.

</details>

![The 39 core SBY tasks and the 16 Formality block reports answer different questions. Three strict replacements added 186 passing pairs.](docs/figures/verification/equivalence.svg)

[Formality](docs/VERIFICATION.md#equivalence) compared **30,582 passing pairs** after replacing three original reports with stricter results. This excludes 100 unpaired reference bits and 152 reference-only unread objects.

## From PyTorch to four chips

**Did live link faults change the output?** The single-layer Transformer needed 312 additional rank 0 cycles (+2.69%). All four GDRAM dumps matched their clean counterparts byte for byte. The later two-layer decoder also matched across all **32 clean and fault-injected pairs**.

[Results and methods in Chinese](docs/MODEL_EXECUTION.md) · [Nine figures in English (PDF)](docs/figures/models/execution.pdf) · [Editable diagrams](docs/figures/models/execution.drawio) · [Run the main branch](#first-run)

> [Development commit `70f711c`](https://github.com/docluka77/cambricon-mlu-arch/tree/70f711c300210c177a104e925f57156d987294d9) contains six single-chip programs and one four-chip layer run in two modes. The later autoregressive results use a separate unmerged development snapshot. Both experiments used VCS RTL simulation.

![FX graph lowering and fusion at the multiply node. The instruction at PC 48 reads NRAM rows 9 and 11 and writes row 13.](docs/figures/models/fx.svg)

**Single-chip FX.** The [frontend](https://github.com/docluka77/cambricon-mlu-arch/blob/70f711c300210c177a104e925f57156d987294d9/compiler/mlu_fx_frontend.py) defers SiLU until both projections are available. Seven FX nodes lower to five IR nodes and 68 instructions for the SwiGLU example. [View the single-chip cycles and logits.](docs/figures/models/single.svg)

![Four ranks run a single Transformer layer with one attention head each. Projections feed two 128-element AllReduces.](docs/figures/models/transformer.svg)

**Four-chip Transformer.** The [dedicated compiler](https://github.com/docluka77/cambricon-mlu-arch/blob/70f711c300210c177a104e925f57156d987294d9/compiler/mlu_transformer_compiler.py) partitions four tokens of width 32 across four ranks. The two sums occur at PCs 537 and 887. Across all eight runs, **6,848 of 6,848 lanes** matched the fixed-point reference. [Inspect the attention matrices and final tensor.](docs/figures/models/tensors.svg)

![Six ring rounds. For token 0 and channel 0, the running sum reaches 10 before AllGather.](docs/figures/models/ring.svg)

**CNCL-style ring.** The first projected channel gives `−64 + 34 − 11 + 51 = 10` in ring order. Two AllReduces deliver 1,536 fresh flits. The [reliable link](https://github.com/docluka77/cambricon-mlu-arch/blob/70f711c300210c177a104e925f57156d987294d9/rtl/mlu_reliable_pcs_link.sv) retains its logical sequence state across a local PCS reset.

![Separate logical and physical sequence spaces prevent a replayed duplicate from updating the sum twice.](docs/figures/models/recovery.svg)

![The injection schedule repeats every 47 cycles. The measured layer takes 11,607 clean cycles and 11,919 with faults.](docs/figures/models/faults.svg)

**Fault injection.** The injected run recorded 6 active-link corruptions, 70 retries and 769 asserted reset samples across links, including watchdog requests. Each run completed 71,680 MACs. [Counter definitions](docs/MODEL_EXECUTION.md#recovery)

<details>
<summary>Unmerged development snapshot · Two-layer causal decoder and 32 paired trials</summary>

![C77 images and C79 RTL dispatch two layers four times. The host feeds back greedy IDs and replaces IMEM before the last step.](docs/figures/models/decoder.svg)

![All paired runs match. Exact four-step agreement with independent FP32 is 6/8, 6/8, 4/8 and 7/8 across configurations.](docs/figures/models/paired.svg)

The C86 comparison covered 883,712 GDRAM words and 128 generated IDs. Clean and injected RTL agreed throughout. The four-step FP32 comparison used a separate greedy feedback loop. Eight seeds per configuration give a small diagnostic sample.

</details>

## Phase 4A · Development measurements

**Both compute blocks met the 1 GHz constraint at SS, TT and FF after routing.** SS setup slack reached **+3.846 ps** on TFU and **+5.557 ps** on VFU. The narrowest hold margin was **+1.302 ps** on TFU at FF.

> These block-level ASAP7 results come from an unmerged `…/oam-flow-control` working tree based on [`70f711c`](https://github.com/docluka77/cambricon-mlu-arch/tree/70f711c300210c177a104e925f57156d987294d9). The public commit is the control revision. The measured RTL changes are absent from both that commit and `main`.

[Measurements and methods (Chinese)](docs/PHASE4A.md) · [Eight figures in English (PDF)](docs/figures/phase4a/phase4a.pdf) · [Editable pipelines](docs/figures/phase4a/pipelines.drawio) · [Run the main branch](#first-run)

![Final DEF signal and clock centerlines on TFU and VFU, with separate 20 micrometre scale bars.](docs/figures/phase4a/routed.png)

**Detailed routes.** Line widths are enlarged. Supply grids, pins and via shapes are omitted. The [TFU placement](docs/figures/phase4a/tfu-layout.png) and [VFU placement](docs/figures/phase4a/vfu-layout.png) show individual cell footprints and a 14 × 14 µm routing window per block.

![Three TFU MAC stages feed a shared two-stage quantizer. Eight lanes take nine quantization cycles.](docs/figures/phase4a/tfu.svg)

**TFU.** Once the MAC drains, `QUANT_MM` rotates eight lanes through one multiplier. The pack stage emits the first byte in cycle two and the last in cycle nine.

![Seven VFU steps. VREQUANT splits a 48-bit arithmetic shift between the S2B and S2C stages.](docs/figures/phase4a/vfu.svg)

**VFU.** S2B combines two products, adds the rounding bias and shifts by whole bytes. S2C handles the remaining bits and saturation. The command port accepts work only in `IDLE`.

![Minimum setup and hold slack at SS, TT and FF with extracted parasitics and propagated clocks.](docs/figures/phase4a/corners.svg)

**Timing.** Each routed block uses one SPEF across three cell corners. Buffer changes eliminated 214 failing TFU endpoints and 365 failing VFU endpoints at SS. [Compare the 400 worst endpoints in each run.](docs/figures/phase4a/tail.svg)

![Matched RTL comparison at TT without wire RC, followed by a separate fixed-RTL comparison at SS after routing.](docs/figures/phase4a/ppa.svg)

**PPA.** In the controlled RVT comparison after clock tree synthesis, cell area fell 40.6% on TFU and 24.9% on VFU. Estimated power rose 7.5% on TFU and fell 77.0% on VFU. The top panel excludes wire RC. The bottom panel holds RTL fixed and includes extracted parasitics. Both use default switching activity. [Full results](docs/PHASE4A.md#ppa)

## First run

Run `make golden` from the repository root with Python 3 and NumPy. The [test](arch_model/test_cambricon_golden.py) checks 25 opcodes, instruction packing, CRC-16 and all 2,556 pairs of flipped bits in a 72-bit codeword. It rewrites [the reference vectors](arch_model/vectors/golden_vectors.json).

Try the NRAM address mapping directly. The Python interface takes byte addresses.

```bash
python3 - <<'PY'
from arch_model.cambricon_mlu_golden import CambriconMluGoldenModel as MLU

print([MLU.nram_bank_index(64 * i) for i in range(8)])
print([MLU.nram_bank_index(addr) for addr in (0, 72)])
PY
```

The first line prints `[0, 1, 2, 3, 4, 5, 6, 7]`. The second prints `[0, 0]`. XOR distributes a 64-byte stride across banks but still maps some different addresses to the same bank.

## Read the hardware

| Figure | What to follow | RTL |
|---|---|---|
| [1 · Cluster](docs/figures/chip.svg) | Four IPUs share an MPU, a barrier and a global-memory port | [Cluster](rtl/mlu_mtp_cluster.sv) · [MPU](rtl/mlu_mpu_core.sv) |
| [2 · Issue](docs/figures/issue.svg) | An eight-slot scoreboard can stall a tensor instruction while DMA is active | [Instruction fields](rtl/mlu_pkg.sv) · [ICU](rtl/mlu_bang_icu.sv) |
| [3 · Tensor unit](docs/figures/tensor.svg) | Two indices select activation bytes. A quantized result contains six raw accumulators and eight signed bytes | [TFU](rtl/mlu_tfu_fractal_mac.sv) · [Weight buffer](rtl/mlu_wram_weight_buffer.sv) |
| [4 · NRAM](docs/figures/banks.svg) | The low three row bits change the physical bank selection | [Scratchpad](rtl/mlu_nram_banked_scratchpad.sv) · [SECDED](sram_ip/mlu_sram_secded_ecc.sv) |
| [5 · AllReduce](docs/figures/collective.svg) | A four-rank state machine shares stall signals with the link layer | [Node](rtl/mlu_4chip_oam_node.sv) · [PCS](rtl/mlu_c2c_serdes_pcs.sv) |
| [6 · Development snapshot](docs/figures/development.svg) | FX lowering and three clock domains at `70f711c` | [FX frontend](https://github.com/docluka77/cambricon-mlu-arch/blob/70f711c300210c177a104e925f57156d987294d9/compiler/mlu_fx_frontend.py) · [SoC](https://github.com/docluka77/cambricon-mlu-arch/blob/70f711c300210c177a104e925f57156d987294d9/rtl/mlu_multidomain_soc_top.sv) |

## Four ranks, two schedules

![Starting at 1, 2, 4 and 8, all ranks reach 15 in three ring steps or two butterfly steps. The unicast path has separate replay feedback.](docs/figures/collective.svg)

**Figure 5.** Rank 0 adds 8, 4 and 2 in ring mode. In butterfly mode it first forms 3 and then adds its partner’s 12. A step counts one update of the reduction registers. Injected errors and PCS backpressure can add clock cycles. The unicast data path appears separately in panel c.

## What the published checks cover

The [audit summary](results/master_audit_summary.json) records 18 lint targets, 10 UVM suites and 10 property suites. The [coverage report](results/COVERAGE_CLOSURE_REPORT.md) counts 463 of 470 unique executable lines and 150 of 150 functional bins. The [mutation campaign](formal/mutation_testing/MUTATION_REPORT.md) detected 20 injected defects.

[Equivalence checks](formal/STAGE15_GATE_EQUIV_SUMMARY.md) cover 12 modules with individual assumptions and bounds. [Dynamic gate simulation](docs/GLS_ASAP7_NETLIST_VERIFICATION.md) covers eight blocks, with zero mismatches in 39,695 comparisons over 5,000 cycles. The [ASAP7 and SKY130 synthesis experiments](synth/PPA_SUMMARY.md) use reduced memory depths. They do not establish full-chip timing or silicon performance.

Run `make lint` with Verilator. Check the [Makefile](Makefile) and the suite scripts before launching larger experiments. Several archived launchers require site-specific tool paths and some UVM filenames differ from the aggregate target.

The [published development snapshot](https://github.com/docluka77/cambricon-mlu-arch/tree/70f711c300210c177a104e925f57156d987294d9) includes PyTorch FX, AXI, asynchronous FIFOs and [additional model runs](https://github.com/docluka77/cambricon-mlu-arch/blob/70f711c300210c177a104e925f57156d987294d9/scripts/run_all_models_and_fx_vcs.sh). Its build targets and results are separate from `main`.

[Sources and figure notes](docs/ARCHITECTURE.md#references)

## Citing this implementation

Use [CITATION.cff](CITATION.cff) for this implementation. When reporting measurements, include the commit, workload and process corner. See [third-party notices](THIRD_PARTY_NOTICES.md) for architecture references, cell models and process libraries.

## Copyright and license

Copyright 2026 docluka77 & Contributors

The project's original code and documentation are licensed under the [Apache License 2.0](LICENSE). Cited papers, vendor materials, third-party figures and external tools remain subject to their respective terms.
