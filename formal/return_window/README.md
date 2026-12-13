# Four-destination reduction recovery

## Scope of the reconstruction

| Public evidence | Repository implementation and boundary |
|---|---|
| [Cambricon ISCA 2016](https://researchportal.hkust.edu.hk/en/publications/cambricon-an-instruction-set-architecture-for-neural-networks/) and the [BANG C guide](https://github.com/Cambricon/mlu-ops/blob/master/docs/BANG-C-OPS-Develop-Guide.md) describe the programming model at different points in its development. | The Digits driver uses explicit DMA, WRAM, NRAM and a matrix instruction per shard. Instruction timing and encoding here belong to the replica. |
| [MLU370-X8 announcement](https://www.cambricon.com/index.php?a=show&c=index&catid=127&id=48&m=content) identifies two chips, four chiplets and MLU-Link. | The four independent simulation tops are peers. The number of chips, physical ring and diagonal links in mlu_4chip_oam_node are design choices. X8 figures cannot validate 590 or 690 pin rates. |
| [CN110968532B](https://patents.google.com/patent/CN110968532B/zh), [WO2022143917A1](https://patents.google.com/patent/WO2022143917A1/zh) and [WO2021213075A1](https://patents.google.com/patent/WO2021213075A1/en) cover communication interfaces and transport between processing elements. | mlu_sram_score_tx, mlu_link_noc_router and mlu_c2c_serdes_pcs provide a partial transport model. Public documents do not establish the chosen receipt layout, PCS timing or retry depth. |
| [WO2024119869A1](https://patents.google.com/patent/WO2024119869A1/zh) describes inter-chip tasks with queues of communication primitives. [CN118260238A](https://patents.google.com/patent/CN118260238A/zh) considers physical and logical topology, algorithm choice and hierarchical AllReduce. | The tested primitive is a rooted four-way signed sum and a reliable broadcast. There is one fixed root and no cost-based algorithm selection. The return transport is a synchronous model attached to the live score join in digits_four. It has no second PCS hop. |
| [CN115208768B](https://patents.google.com/patent/CN115208768B/zh) discusses topology-aware pairing for Dragonfly. | This is a Sun Yat-sen University filing. It is an alternative for comparison and provides no evidence of Cambricon silicon behavior. |

## Protocol

The existing score join retires tagged signed 34-bit sums, including
the missing and canceled masks. With +WINDOW, each accepted result
enters an eight-entry sender window. Each tag can have four receipts
outstanding. The sender visits one entry every clock. Unconfirmed
destinations retry independently on a later visit. Each destination
accepts once into an output register and holds its data until consumed.
Duplicates regenerate a receipt without overwriting that register.
Confirmation requires an exact 32-bit tag, destination and prior receive.
The receiver and sender share a clock and a reset domain. A receipt
confirms storage at the destination, before local client consumption.
The input tag must remain unique for the full lifetime of stale copies.
No unilateral reset, arbitrary payload corruption or permanent outage
liveness guarantee is assumed. Permanent loss eventually stalls admission.
Results can arrive out of order and are matched by tag.

## Evidence

Run the following from the repository root with new output paths.

```sh
python3 -B uvm_tb/vcs/run.py digits_four --out results --jobs 1
bash formal/return_window/run.sh proof
```

The three window runs compare every tagged return against an independent
signed sum and status at all four destinations. All reached eight live
transactions and 360 unique deliveries per run. The receipt path uses
delayed last-in-first-out service, injected obsolete tags and ACK loss.
The reorder counter records a newer ACK chosen over a different older
one. The stale counter includes both obsolete and redundant receipts.

| Seed | Forward losses | ACK losses | Duplicate copies suppressed | Out-of-order selections | Expected error results |
|---|---:|---:|---:|---:|---:|
| 8810 | 298 | 123 | 305 | 141 | 0 |
| 8811 | 210 | 101 | 196 | 77 | 17 |
| 8812 | 300 | 122 | 303 | 142 | 0 |

The status-bearing results in 8811 include the existing upstream outage,
deadline and cancellation cases. See [the machine-readable receipt](results.json).
The 12-step formal check uses two destinations and two distinct tags
with identical low halves. Properties include no duplicate consumption,
payload stability during backpressure, stale ACK filtering and safe
release. Covers include both slots active during replay and eventual
drain. These covers are existential.

In a separate VCS build, replacing the issue qualifier with issue=arrived
allowed already delivered data to enter again. Seed 8810 stopped with
WINDOW_DUP at 5,115,000 ps. The original design passed the same seed.
