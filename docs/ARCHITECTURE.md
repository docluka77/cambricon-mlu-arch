# 从一条指令到四路归约

[返回主页](../README.md) · [英文概览](../README.en.md) · [PDF 图册](figures/architecture.pdf) · [draw.io 源文件](figures/architecture.drawio)

图 1 至图 5 对应 `main` 的 [RTL 基线](https://github.com/docluka77/cambricon-mlu-arch/tree/da2808bcedd3018f58edff1403f7a40e40a571cb/rtl)。图 6 单独说明开发快照。图中的数值例子可以手算，归档实验另列在[验证记录](#verification)中。

[芯片层次](#cluster)　/　[发射](#issue)　/　[张量计算](#tensor)　/　[存储](#memory)　/　[多芯片](#collective)　/　[编译与 CDC](#development)

**沿着图 3 继续看计算核。** [Phase 4A 图解与实测](PHASE4A.md) 单独记录开发工作树中的 TFU、VFU 深流水、详细布线和三个单元角的时序。图 1 至图 5 仍按 `main` 的实现解读。

## Cluster

[四核 MTP 执行轨迹](MTP_CLUSTER.md#dispatch)沿着一条命令追到四个 IPU 的接收时刻，再看[同步请求与确认](MTP_CLUSTER.md#barrier)。[固定工作量实验](MTP_CLUSTER.md#scaling)使用独立指令端口给各核分配不同地址。

![单簇顶层、共享端口与单核的张量和向量计算接口](figures/chip.svg)

**图 1　从 `mlu_chip_top` 放大到 `mlu_ipu_core`。** 蓝色框表示计算或路由逻辑，青色框表示存储接口，虚线箭头表示指令控制。实线箭头表示接口的数据方向，方格用于提示并行性。图中不表示物理位置、布线长度或时钟周期。

从 [`mlu_chip_top`](../rtl/mlu_chip_top.sv) 进入 [`mlu_mtp_cluster`](../rtl/mlu_mtp_cluster.sv)，可以沿三组信号检查实现。

| 要追踪的动作 | 从哪里开始 | 接着看什么 |
|---|---|---|
| 从全局存储取数据 | [MFU](../rtl/mlu_mfu_dma_engine.sv) 发起读请求 | IPU 根据地址空间选择 `gdram_req_*`。簇级仲裁器按核编号扫描四路请求，选择首个有效请求送到 64 位端口 |
| 将共享数据广播给 IPU | [MPU](../rtl/mlu_mpu_core.sv) 接受独立的 `mpu_cmd_inst_i` | [共享 SRAM](../rtl/mlu_mpu_shared_sram.sv) 产生 256 位广播。被选中的 IPU 将四个 64 位字送向 NRAM，低 64 位也进入 WRAM 写路径 |
| 等待参与核到齐 | [ICU](../rtl/mlu_bang_icu.sv) 处理 `OP_SYNC_CLUSTER` | 本核队列排空后拉起请求。`union_task_mask_i` 为零时全部核参与。簇等待掩码内的请求到齐，随后发出应答脉冲 |

全局存储与共享 SRAM 有不同的访问路径。图 1 的 4:1 表示请求选择关系。若要验证多路同时读的返回归属，还须检查 `gdram_rd_pend_q` 和响应扇出，单看仲裁器不能证明并发读的正确性。

在芯片顶层，[路由器](../rtl/mlu_link_noc_router.sv) 的 0 号口连接簇，4 号口连接 [PCS](../rtl/mlu_c2c_serdes_pcs.sv)。1 至 3 号输入在这个顶层被置为无效。图 5 描述的是另一个顶层。

## Issue

> 下图对应 `main` 的 1 KiB 地址比较。开发分支把粒度改为 64 B。参见[从指令到写回](ISSUE_WRITEBACK.md)、[两个 16 拍窗口](ISSUE_WRITEBACK.md#edges)和[六模型逐拍统计](ISSUE_WRITEBACK.md#cycles)。

![128 位编码的字段与范围、8 个记分牌槽位、5 个发射目标及一条等待 DMA 的指令](figures/issue.svg)

**图 2　怎样读出一条指令的依赖。** 上方按位宽绘制，两行分别表示完整指令与高 32 位。`Sp.` 是稀疏模式，`Src` 和 `Dst` 是地址空间。下方示例假定当前只有一条 MFU 指令占用槽位。

在仓库根目录执行以下代码，直接核对 [Python 打包器](../arch_model/cambricon_mlu_golden.py) 和 [RTL 字段](../rtl/mlu_pkg.sv)。

```bash
python3 - <<'PY'
from arch_model.cambricon_mlu_golden import BangInst128

word = 0x4c900409_00000800_00000400_00000006
inst = BangInst128.unpack(word)
assert inst.pack() == word
print(inst.opcode.name, inst.engine.name, inst.prec.name)
print(f"mask={inst.dep_mask:04b} tag={inst.tag_id} beats={inst.len_or_dims}")
PY
```

它解码为 `OP_BANG_QUANT_MM`、`ENG_TFU_MAT` 和 `PREC_INT8`，掩码为 `0100`，标签为 9，长度为 6。目的地址为 `0x800`，第一源地址为 `0x400`。此例验证打包与解码，实际数据行选择还要查看 [IPU](../rtl/mlu_ipu_core.sv) 中的 `tfu_row_cnt_q`。

**为什么还没有发射？** [ICU](../rtl/mlu_bang_icu.sv) 为非控制指令检查空槽、标签冲突和存储相关性。NRAM、WRAM、共享 SRAM 的主地址比较使用 `[31:10]`，粒度为 1 KiB。TFU 的隐式权重读另用 `src1_or_strd[15:10]` 检查。

| `dep_mask` 位 | 对应的忙队列 | 图中简称 |
|---|---|---|
| 0 | 张量 | TFU |
| 1 | 向量与特殊函数 | VFU |
| 2 | 搬运 | MFU |
| 3 | 集合操作或 KV，任一忙即阻塞 | COL、KV |

图 2c 的指令把掩码位 2 设为 1。只要 MFU 的标签 7 还在记分牌中，标签 9 就要等待。完成信号须同时匹配原引擎和原标签，时钟沿才会清除该槽。下一拍若其余检查通过且目标就绪，指令才会握手。控制指令走独立路径。

`COL` 在核内接的是本地应答逻辑。簇 MPU 另有命令接口。`KV` 连接 [Flash-KV 模块](../rtl/mlu_cambricon_llm_flash_kv.sv)，这里的 `kv_rd_en_i` 固定为零。单独检验打包单元无法证明完整的解码器已通过此端口回读历史 KV。

## Tensor

[VFU 七级数据通路](VECTOR_FUNCTIONS.md#pipeline)展示两组乘法器如何在 Softmax、RMSNorm、RoPE 与 SwiGLU 之间复用。结合[倒数查表与试商修正](VECTOR_FUNCTIONS.md#softmax)，可从输入字复算一次八路写回。

开发快照的[多精度 TFU 图解](TENSOR_ARITHMETIC.md#array)逐位拆解两种整数乘法和三种浮点对齐，再用[三组相同输出的门级活动](TENSOR_ARITHMETIC.md#power)比较位图跳过与权重清零。

![两个索引选出激活字节，INT8 点积更新累加器，256 位端口同时装载原始结果和量化值](figures/tensor.svg)

**图 3　沿 [TFU](../rtl/mlu_tfu_fractal_mac.sv) 追一次写回。** 四个面板分别说明字节选择、点积、累加与输出布局。图 2 的指令选择稠密模式，会跳过图 3a 的索引选择。图 3a 单独演示切换到 `SPARSE_2_OF_4` 或 `SPARSE_INDEXED` 的效果。

1. **选择激活。** 每组四个字节用两对索引位选取数据。示例中第一个索引为 1，第二个为 3，故 `[5, 7, 2, 9]` 选出 `[7, 9]`。RTL 将八组选择结果组成 16 个字节，再复制到高半区。图中按选择顺序展示索引。
2. **计算一个有效拍。** NRAM 提供 256 位激活，WRAM 提供 256 位权重与 32 位稀疏元数据。INT8 分支将 32 个有符号乘积归约为一个和。图中将每四个乘积画成一组，连线只表达求和关系。4×4 块稀疏模式还有单独的全零跳过判断。
3. **更新累加器。** 未跳过的拍总是累加到 `A0`。若 `beat_idx_q[2:0]` 非零，还会更新相应的 `Ai`。从零开始计数，索引为 5 的第六拍同时更新 `A0` 和 `A5`。索引为 0 时只更新一次。
4. **量化与布局。** `OP_BANG_QUANT_MM` 使用 Q8.8 比例，按最近偶数舍入，加有符号零点并饱和至 [−128, 127]。低 64 位存放八个 INT8 结果，最低字节为 `q0`。高 192 位保留 `A0` 到 `A5`。普通写回使用八个 32 位累加器。

例如六个有效拍的点积依次为 `1, 2, 3, 4, 5, 6` 时，累加器从低到高为 `[21, 2, 3, 4, 5, 6, 0, 0]`。比例取 `0x0100`、零点为 0 时，输出低 64 位为 `0x0000060504030215`。可对照[张量测试环境](../uvm_tb/uvm_tfu_sparse_quant/mlu_tfu_sparse_quant_uvm_pkg.sv)与[形式化约束](../formal/prove_tfu.ys)。

**精度边界。** 枚举包含八种精度。当前 TFU 的默认 32 位分支取每组的高 16 位做 BF16 路径解码，低半区的项乘以零。该实现不能据此声称完整 IEEE FP32 精度。[VFU / SFU](../rtl/mlu_vfu_sfu_pipe.sv) 独立处理八路 16 位向量，可从 `vec_a_i`、`vec_b_i` 和 `vec_out_o` 追踪。

## Memory

开发分支的[存储与物理实现图册](MEMORY_PHYSICAL.md)跟踪[九条 DMA 指令](MEMORY_PHYSICAL.md#trace)，再把下表中的每个 bank 对应到[IPU 和整片宏坐标](MEMORY_PHYSICAL.md#floorplan)。默认 RTL 的容量和缩减深度的物理实验分别列出。

![相隔八个字的八个请求，未经变换时争用 bank 0，启用行号异或后分别命中八个 bank，右侧给出仍会冲突的反例](figures/banks.svg)

**图 4　从字地址到物理 bank。** 两个矩阵的纵轴是字地址，横轴是 bank 编号，格内数字是发起请求的 lane 编号。图 4b 在独立模块中关闭异或作对照，图 4c 对应 IPU 把 `swizzle_en_i` 接高时的行为。

[NRAM](../rtl/mlu_nram_banked_scratchpad.sv) 使用 64 位字寻址。若字地址为 `w`，原始 bank 为 `w & 7`，行号为 `w >> 3`。启用异或时，物理 bank 为 `(w & 7) ^ ((w >> 3) & 7)`。主页示例中的 Python 模型接收**字节地址**，需把字地址乘 8。

- 同拍将字地址 `0, 8, …, 56` 分给八条 lane，原始 bank 全为 0。异或后八个 bank 各得到一个请求。
- 字地址 0 和 9 的行号低位分别为 0 和 1，原始 bank 分别为 0 和 1，异或结果都为 0。仲裁循环中先遇到的有效 lane 获准，另一条当拍没有 grant，`conflict_stall_o` 置位。
- 转置是独立的字节重排。写入时 `transpose_en_i` 选择行列互换。它与 bank 地址变换解决不同问题。

### 默认实例的存储容量

下表按数据位计算，排除 ECC、稀疏元数据和修复开销。1 KiB 等于 1,024 字节。依据是 [IPU 实参](../rtl/mlu_ipu_core.sv) 与 [MPU 实参](../rtl/mlu_mpu_core.sv)。

| 存储 | 所属范围 | 组织方式 | 可计入的数据容量 |
|---|---|---|---:|
| [NRAM](../rtl/mlu_nram_banked_scratchpad.sv) | 每 IPU | 8 bank × 128 行 × 64 位 | 8 KiB |
| [WRAM](../rtl/mlu_wram_weight_buffer.sv) | 每 IPU | 2 组 × 4 bank × 128 行 × 64 位 | 共 8 KiB，每组 4 KiB |
| [共享 SRAM](../rtl/mlu_mpu_shared_sram.sv) | 每簇 | 8 bank × 256 行 × 64 位 | 16 KiB |

WRAM 的活动组供 TFU 读，另一组接收 DMA 写，`ping_pong_sel_i` 决定角色。存储保护可从 [72 位 SECDED 编解码器](../sram_ip/mlu_sram_secded_ecc.sv) 追到[单端口宏封装](../sram_ip/mlu_sram_sp_macro.sv)。归档综合改过 `SYNTH_SRAM_DEPTH`，其网表和上表默认配置需要分别解读。

## Collective

从[片上路由器与双虚通道](LINK_RECOVERY.md#router)出发，沿着[一个包体字的逐跳轨迹](LINK_RECOVERY.md#packet)可以核对两次编码、一次切链和最终消费。

![环形与蝶形 AllReduce 的逐步寄存器值，以及单播链路上的重放路径](figures/collective.svg)

**图 5　[四路节点](../rtl/mlu_4chip_oam_node.sv) 的两条路径。** 上排数值是 `ar_acc_q` 的手算快照。四路 `local_grad_i` 在起始沿同时初始化累加器与 `ar_pipe_q`。每个输入和累加器宽度都是 64 位。

| 模式 | 一次有效推进做什么 | 第 0 路的值 |
|---|---|---|
| Ring | 从前一秩取得旋转中的原始加数，累加后继续轮转 | 1 → 9 → 13 → 15 |
| Butterfly | 第一步和 `rank XOR 1` 的伙伴相加，第二步和 `rank XOR 2` 的伙伴交换部分和 | 1 → 3 → 15 |

`ar_link_stall` 由任意链路注错或任意 PCS 发送端未就绪触发。遇到暂停时，实际经过的时钟周期会增加。图 5c 只画单播的顺时针路径，`i + 1` 对 4 取模。各切片的 PCS 发送输出回接本切片接收端，符合转发条件的接收数据再送到下一路的端口 4。反向与对角连线在图中省略。

[PCS](../rtl/mlu_c2c_serdes_pcs.sv) 给 128 位 flit 写入 5 位序号和 CRC-16。接收端同时检查校验和与期望序号。该节点把 NACK 和重试序号回接到重放入口，默认缓存深度为 8。这里直接实例化的是路由器与 PCS 切片，归约值来自寄存器更新。验证四路求和正确与证明四颗完整芯片上的端到端通信，还隔着数据注入、传输和交付三个环节。

[四路 UVM 测试](../uvm_tb/uvm_4chip_allreduce/mlu_4chip_allreduce_uvm_pkg.sv) · [节点形式化脚本](../formal/prove_4chip_oam_node.ys) · [链路形式化脚本](../formal/prove_mlu_link.ys)

## Development

[Arm 主机与 AXI 总线](HOST_AXI.md#program)展示单时钟桥的编程和写回过程。沿着[八次单拍读](HOST_AXI.md#transfers)和[写后读等待](HOST_AXI.md#ordering)，可以核对主机指令与外部事务的对应关系。

[四芯片 Decoder 推理](DECODER_INFERENCE.md)展示两层 RMSNorm、RoPE、因果注意力和 SwiGLU 的逐层数据，以及换页前后保持的 KV 内容。

[从 FX 编译到四芯片执行](MODEL_EXECUTION.md) 展开下图的编译路径，并用真实转储跟踪四芯片 Transformer。图 5 对应 `main` 中的独立四路节点。开发分支的模型实验使用 [可编程四芯片系统](https://github.com/docluka77/cambricon-mlu-arch/blob/70f711c300210c177a104e925f57156d987294d9/rtl/mlu_programmable_soc.sv) 内的 [集合通信环](MODEL_EXECUTION.md#ring)。

![开发快照的 FX 编译步骤与 AXI4-Lite、核心、AXI4 主端三时钟域之间的四个异步 FIFO](figures/development.svg)

**图 6　开发分支公开提交 [`70f711c`](https://github.com/docluka77/cambricon-mlu-arch/tree/70f711c300210c177a104e925f57156d987294d9)。** 图 6a 展示编译器的结果，图 6b 展示独立的硬件接口。两图不表示所有模型仿真都经过 AXI 主机接口。

[FX 前端](https://github.com/docluka77/cambricon-mlu-arch/blob/70f711c300210c177a104e925f57156d987294d9/compiler/mlu_fx_frontend.py) 追踪支持的 PyTorch 模块，按模式融合算子，生成程序包与数值参考。追踪 `silu(gate) * up` 时，乘法节点才具备两个输入。对二元向量指令，前端保留 NRAM 第 0 行以避免和默认第二源地址编码相撞。[模型运行入口](https://github.com/docluka77/cambricon-mlu-arch/blob/70f711c300210c177a104e925f57156d987294d9/scripts/run_all_models_and_fx_vcs.sh) 分别运行三项基础单芯片用例、三项 FX 用例和同一四芯片 Transformer 的两种链路条件。

在[三时钟域顶层](https://github.com/docluka77/cambricon-mlu-arch/blob/70f711c300210c177a104e925f57156d987294d9/rtl/mlu_multidomain_soc_top.sv)，图中每组小格是一个[异步 FIFO](https://github.com/docluka77/cambricon-mlu-arch/blob/70f711c300210c177a104e925f57156d987294d9/rtl/mlu_async_fifo_cdc.sv)。格数代表深度，位宽对应单条记录。

| 方向 | 宽度 × 深度 | 内容 |
|---|---:|---|
| Host → Core | 49 × 8 | 1 位写标志、16 位 MMIO 地址、32 位写数据 |
| Core → Host | 32 × 8 | MMIO 响应 |
| Core → HBM | 97 × 16 | 1 位写标志、32 位地址、64 位写数据 |
| HBM → Core | 64 × 16 | 读返回数据 |

另有六个状态位经过两级同步返回 Host。双触发器逐位同步不保证多位状态的原子快照。域间 FIFO 的核心端使用 `core_clk_i`，[命令处理器](https://github.com/docluka77/cambricon-mlu-arch/blob/70f711c300210c177a104e925f57156d987294d9/rtl/mlu_cmd_processor.sv) 和芯片实例使用门控后的 `core_gclk`。异步 FIFO 的属性检查与整片 CDC/RDC 签核需要分别评估。

## Verification

开发分支的[验证图册](VERIFICATION.md)给出了[异步 FIFO 与复位](VERIFICATION.md#cdc)、[电源状态](VERIFICATION.md#power)、[扫描链](VERIFICATION.md#scan)、[ECC 与布线](VERIFICATION.md#ecc)和[属性与等价检查](VERIFICATION.md#equivalence)。下表对应 `main` 的实现。

验证对象不同，建议先确定要检查的边界，再选择入口。

| 目标 | 入口 | 查阅范围 |
|---|---|---|
| 参考模型与向量 | `make golden` | [测试代码](../arch_model/test_cambricon_golden.py)与[导出向量](../arch_model/vectors/golden_vectors.json)。历史 JSON 键名含 `24`，实际参考枚举有 25 个值 |
| 编译与仿真 | `make lint`、[各 UVM 目录](../uvm_tb/) | [审计 JSON](../results/master_audit_summary.json)记录了各顶层的 lint 状态以及 UVM 的 error 和 fatal 计数。[覆盖统计](../results/COVERAGE_CLOSURE_REPORT.md)有自己的分母 |
| 属性检查 | `make formal` | [存储与控制](../formal/STAGE9_FORMAL_SUMMARY.md)和[计算与链路](../formal/STAGE10_FORMAL_SUMMARY.md)之外，另有[四路节点](../formal/prove_4chip_oam_node.ys)与 [KV](../formal/prove_cambricon_llm_kv.ys)。检查各脚本的证明深度 |
| 综合前后 | `make gate-equiv`、`make gls` | [网表等价](../formal/STAGE15_GATE_EQUIV_SUMMARY.md)与[门级动态比对](../results/gls_asap7_verification_summary.json)分别记录 |
| 面积与性能 | [综合表](../synth/PPA_SUMMARY.md)、[工作负载报告](BENCHMARK_SIMULATION_PARITY_REPORT.md) | 区分标准单元映射、仿真计数和外推。架构参数不能替代带寄生的布局布线结果 |

**复现前先读[构建规则](../Makefile)。** 历史 UVM 脚本指定了原实验环境的 Verilator 和 UVM 目录。`make uvm` 按套件名拼接脚本名，其中三项实际使用短文件名。对应入口为 [VFU](../uvm_tb/uvm_vfu_llm_ops/run_uvm_vfu.sh)、[MFU](../uvm_tb/uvm_mfu_dma_decomp/run_uvm_mfu.sh) 和 [NoC](../uvm_tb/uvm_mlu_link_noc/run_uvm_link_noc.sh)。复现实验时逐项核对运行输出和退出状态。

## References

图 1 至图 6 均按项目源代码重新绘制。沿着下面的材料可以对照公开编程抽象、架构研究与本项目的实现选择。

- 寒武纪 [BANG C 算子开发指南](https://github.com/Cambricon/mlu-ops/blob/master/docs/BANG-C-OPS-Develop-Guide.md) 中的图 3.1 给出分层硬件抽象。[矩阵乘实验](https://developer.cambricon.com/index/curriculum/expdetails/id/8.html) 展示如何借助簇内共享存储组织数据搬运。本文的 bank 数和端口位宽取自本仓库。
- [DianNao，ASPLOS 2014](https://www.comp.nus.edu.sg/~hebs/course/cs6284/papers/chen-asplos2014.pdf) 把数据复用与局部缓冲放在同一分析中。图 3 和图 4 分别追踪计算数据与存储地址。
- [Eyeriss，ISCA 2016，图 1](https://eems.mit.edu/wp-content/uploads/2016/04/eyeriss_isca_2016.pdf#page=2) 从系统层次解释数据流。[Eyeriss，IEEE JSSC 2017，图 10–12](https://eems.mit.edu/wp-content/uploads/2016/11/eyeriss_jssc_2017.pdf#page=8) 将互连与处理单元拆开，并用强调色追踪特定通路。本文借鉴这种分图方式，图中连接均回到各自版本的 RTL。

用 diagrams.net 打开[六页可编辑源文件](figures/architecture.drawio)，可以单独修改模块、字段和连线。仓库主页使用独立 [SVG](figures/)，[PDF 图册](figures/architecture.pdf) 按图号排列。
