# 从一次跨时钟读写看验证如何分工

[主页](../README.md) · [九页 PDF](figures/verification/verification.pdf) · [可编辑图源](figures/verification/verification.drawio) · [CDC 与复位](#cdc) · [UPF](#power) · [扫描链](#scan) · [ECC](#ecc) · [布线与时序](#physical) · [UVM](#simulation) · [Formal 与 Formality](#equivalence) · [数据索引](#evidence)

把 HBM 返回的一个字交给 Core，需要同时满足几项条件。读指针不能追过写指针，复位后不能读出旧数据，掉电的源域不能把未知值送进仍有电的逻辑，存储的单错还要在合适的时机写回。下文用开发分支的测试和实现报告，逐项说明哪些条件查过了，哪些仍需物理实现或专门工具验证。

| 证据 | 可回答的问题 | 仍需单独检查 |
|---|---|---|
| [公开提交 `70f711c`](https://github.com/docluka77/cambricon-mlu-arch/tree/70f711c300210c177a104e925f57156d987294d9) 与 [Phase 3 报告](https://github.com/docluka77/cambricon-mlu-arch/blob/70f711c300210c177a104e925f57156d987294d9/docs/CAMBRICON_FULLSTACK_PPA_VERIFICATION_REPORT.md) | 可公开查阅的 RTL、UPF、测试入口和独立模块物理数据 | 与原厂实现的对应关系、整片时序 |
| R14 冻结回归 | 588 项输入清单对应的 lint、仿真、负例、有限深度检查及覆盖轨迹 | 未枚举的交互和模拟电气行为 |
| 开发分支 B 系列实现报告 | 五组跨域配置、16 个等价验证模块、隔离保持诊断和独立 ICU 扫描壳 | 商业 CDC/RDC、实际低功耗单元映射和全芯片扫描 |

R14 与 B 系列是后续冻结实验的编号。本文只发布图稿与核对后的数据。`main` 自带的[审计摘要](../results/master_audit_summary.json)对应另一版本。图中的器件与频率均属于本项目的设计和工艺模型。

## CDC

![三域 SoC 的四条异步队列、状态同步器和复位、门钟测试信号。](figures/verification/cdc.svg)

**图 1　从 Host 发一笔写。** [多时钟顶层](https://github.com/docluka77/cambricon-mlu-arch/blob/70f711c300210c177a104e925f57156d987294d9/rtl/mlu_multidomain_soc_top.sv)先收齐 AXI4-Lite 写地址与写数据，再把写标记、16 位地址和 32 位数据拼成 49 位请求。Core 只有在返回 FIFO 有空位时才接收请求。读操作使用返回的 32 位字，写操作把同一返回通路用作应答。向 HBM 的请求则包含写标记、32 位地址和 64 位数据。反向的 64 位队列传读数据。

IRQ、忙、停机、异常、SEC 和 DED 经过[独立的两级同步](https://github.com/docluka77/cambricon-mlu-arch/blob/70f711c300210c177a104e925f57156d987294d9/rtl/mlu_cdc_sync.sv)。若多个状态一起改变，Host 可能分不同拍看到变化。需要保序的数据经过 FIFO，不能从状态线恢复一份原子的六位快照。

三路[复位同步器](https://github.com/docluka77/cambricon-mlu-arch/blob/70f711c300210c177a104e925f57156d987294d9/rtl/mlu_reset_sync.sv)都接原始低有效复位。异步拉低后，每域等待两个本地上升沿再释放。扫描模式直接传递外部复位。[门控单元](https://github.com/docluka77/cambricon-mlu-arch/blob/70f711c300210c177a104e925f57156d987294d9/rtl/mlu_icg_cell.sv)在低电平期间锁存唤醒与测试使能的或值，时钟为高时保持。命令处理器与芯片实例使用门控时钟，FIFO 的 Core 端使用原始时钟。

![Gray 指针的空满判断与两种复位模型的第一条 cover 轨迹。](figures/verification/fifo.svg)

**图 2　一次读为什么必须等。** [异步 FIFO](https://github.com/docluka77/cambricon-mlu-arch/blob/70f711c300210c177a104e925f57156d987294d9/rtl/mlu_async_fifo_cdc.sv)用二进制指针选存储行，用 Gray 指针向对端报告进度。读端比较下一读指针与同步过来的写指针。写端把同步后的读指针最高两位取反，再与下一写指针比较。首字直接出现在读口，只有 `rvalid_o` 有效时才能用它。同步延迟可能推迟解除空、满状态。

[公开检查器](https://github.com/docluka77/cambricon-mlu-arch/blob/70f711c300210c177a104e925f57156d987294d9/formal/cdc_async_fifo/check.sv)和[运行入口](https://github.com/docluka77/cambricon-mlu-arch/blob/70f711c300210c177a104e925f57156d987294d9/formal/cdc_async_fifo/run.sh)给出共享复位基线。R14 的检查器增加本地释放变体。两者都用 **8 位 × 4 字**、`multiclock on` 与 Bitwuzla 检查占用不超过深度、可读时队列非空且队首数据与参考存储一致。

| R14 复位模型 | BMC 深度 | Cover 深度 | 读出 `0xA5` | 写满 | 读指针累计到 5 |
|---|---:|---:|---:|---:|---:|
| 共享复位 | 16 | 24 | 7 | 8 | 23 |
| 各域独立释放 | 28 | 36 | 11 | 12 | 27 |

后三列是从 0 开始的求解器步号。独立释放另有三条见证，读端先解除复位在第 4 步，写端已满而读端仍处于复位在第 12 步，清空旧数据后再次发生读握手在第 23 步。这些见证回答状态能否到达，不能延伸 BMC 的证明范围。

### 把抽象 FIFO 对回五种网表

开发分支结构检查沿顶层的 106 组接收端回溯到时钟来源。四个 FIFO 各自交换两个指针，深度为 8 的每个指针有 4 位，深度为 16 的有 5 位。合计 `2 × (4 + 4 + 5 + 5) = 36` 个 Gray 位，加上 6 个状态位，各过两级，共 84 个同步寄存位。

| B135 配置 | I/O 位 | 存储位 | 同步位 | 寄存位合计 | 输出位 | 通过对数 | 最差建立裕量 ns |
|---|---:|---:|---:|---:|---:|---:|---:|
| 状态 6 位 | 13 | 0 | 12 | 12 | 6 | 18 | -0.26 |
| MMIO 请求 49 × 8 | 106 | 392 | 16 | 426 | 53 | 479 | -5.85 |
| MMIO 返回 32 × 8 | 72 | 256 | 16 | 290 | 36 | 326 | -5.48 |
| GDRAM 请求 97 × 16 | 202 | 1552 | 20 | 1594 | 101 | 1,695 | -6.45 |
| GDRAM 读回 64 × 16 | 136 | 1024 | 20 | 1066 | 68 | 1,134 | -5.88 |
| 合计 | 529 | 3,224 | 84 | 3,388 | 264 | 3,652 | — |

寄存位合计包含存储、同步与另外 80 位本地状态。Formality 的通过对数等于寄存位加输出位。此处五种配置独立核对，不累加到[后文 16 个模块](#equivalence)。LSI10K 综合约束为 2 ns，状态同步器使用实际端口 `dst_clk_i`。五项裕量均为负值。这组结构追踪与等价检查没有测量亚稳态平均故障间隔，也没有完成商业 CDC/RDC 签核。

## Power

![五种声明电源状态、各状态可能暴露的跨域负载以及尚未落实的隔离与保持策略。](figures/verification/power.svg)

**图 3　待机为什么比深睡暴露更多连接。** [UPF 2.1](https://github.com/docluka77/cambricon-mlu-arch/blob/70f711c300210c177a104e925f57156d987294d9/power/mlu_chip_top.upf)声明常开域 AON、四个 IPU、MPU 和 NoC/SerDes 域。六个开关域各有一条输出钳零策略。旧版 IPU 由 `sram_dslp[0]` 高电平触发断电与隔离，`sram_slp[0]` 高电平保存、低电平恢复。MPU 和 NoC 的开关与隔离则跟随 `rst_ni`。[结构审计](https://github.com/docluka77/cambricon-mlu-arch/blob/70f711c300210c177a104e925f57156d987294d9/scripts/verify_upf_intent.py)验证声明。控制信号源自可能掉电的 IPU，仍需检查供电、排空与恢复次序。

按五态表逐行判断“源断电且目的仍上电”。同一连接能出现在多行，按行相加会重复计数。表格描述静态电源组合，未证明控制器能够安全进入每一态。

| 电源状态 | IPU → AON | IPU → MPU | MPU → AON | NoC → AON | 当态合计 |
|---|---:|---:|---:|---:|---:|
| `ACTIVE_FULL` | 0 | 0 | 0 | 0 | 0 |
| `ACTIVE_HALF_2IPU` | 466 | 1,220 | 0 | 0 | 1,686 |
| `ACTIVE_SINGLE_IPU` | 699 | 1,830 | 0 | 0 | 2,529 |
| `CLUSTER_STANDBY` | 935 | 2,440 | 0 | 0 | 3,375 |
| `DEEP_SLEEP_AON` | 935 | 0 | 79 | 237 | 1,251 |

开发分支 B143 分别检查原控制和常开控制方案。DC X-2025.06-SP4 使用 `SYNTH_SRAM_DEPTH=16`，展开、链接并加载 UPF 后执行多电压检查，止于全芯片编译之前。两次检查都报告以下缺口。

- **隔离。** B311 逐项拆开 `MV-514`，得到 3,691 对驱动与负载、1,548 个不同网名、1,543 个不同驱动引脚。单颗 IPU 到 MPU 的 77 个信号位包含 valid、写使能、11 位地址和 64 位数据，分别对应 3、9、86、512 对连接。故每核为 610 对，四核为 2,440 对。该数不能用作需插入的隔离单元数。
- **保持。** `MV-280` 与 `UPF-562` 指向同一批 2,884 位。四条策略各选中 721 个 ICU 状态位。`MV-157` 指出缺少保持单元映射约束。两类诊断不能重复累计，目标也不包括 SRAM 数据阵列。

## Scan

![独立 ICU 壳的 723 个扫描位置、卡死故障分母与串行回放结果。](figures/verification/scan.svg)

**图 4　把保持名单逐位对上扫描链。** B143 的独立 ICU 测试壳在 LSI10K 上有 724 个时序单元，扫描规则检查得到 0 个违规。沿网表逐级追踪能串起 723 级。位置 0–719 和 722 属于 [ICU](https://github.com/docluka77/cambricon-mlu-arch/blob/70f711c300210c177a104e925f57156d987294d9/rtl/mlu_bang_icu.sv)，包含记分牌 648 位、计数器 64 位和配置及控制 9 位。位置 720 与 721 是复位同步器。剩余 1 个低电平门控锁存器未入链。链位置只在该测试壳中有意义。

**卡死故障的分母。** B172 的 TestMAX X-2025.06-SP4 每种模式均报告 31,796 个未折叠故障。31,766 个检出，1 个不可检测，29 个归类为 ATPG untestable。测试覆盖率为 `31,766 ÷ (31,796 − 1) = 99.91%`。29 项仍在分母内。

| 每种模式独立核算 | 计算方式 | VCS 零延迟回放 |
|---|---|---:|
| 时钟周期 | (926 + 1) × 724 + 926 + 2 | 672,076 |
| 扫描卸载位 | 926 × 723 | 669,498 |
| 功能输出位 | 926 × 219 | 202,794 |

B304 将 926 个 STIL 向量与串行输入、卸载和输出逐位核对。两模式回放相同命令，不叠加覆盖率。分别翻转一个输出期望位和一个扫描期望位，均在向量 0 被检出。测试壳扫描时旁路功能门钟，多时钟顶层使用 `dft_test_en_i` 开门，两者时钟路径不同。

## ECC

![按 RTL 位序提取的 8 × 72 Hsiao 校验矩阵和读、锁存、写回的状态转换。](figures/verification/ecc.svg)

**图 5　从一个错误位追到写回。** [编码器](https://github.com/docluka77/cambricon-mlu-arch/blob/70f711c300210c177a104e925f57156d987294d9/sram_ip/mlu_sram_secded_ecc.sv)把 64 位数据放在低位，8 位校验放在高位。图中从左到右是位 0 到 71。前 56 列各有三个 1，随后 8 列各有五个 1，最后是 8 阶单位阵。每个编码方程从 26 个数据位用五级平衡异或树生成校验位。读回时再异或相应的校验位，得到综合征。

| 翻转位置 | 综合征 | 数据与巡检动作 |
|---|---|---|
| 数据位 0 | `0x07` | 单错，匹配第 0 列，翻回数据位 |
| 校验位 64 | `0x01` | 单错，数据本身不变，重新编码可修复校验位 |
| 数据位 0、1 | `0x07 XOR 0x0B = 0x0C` | 非零偶权，报告双错，巡检跳过写回 |

本次图稿复算将 `HSIAO_H_MAT` 按低字节在先解出 64 列，再逐行比对 RTL 异或表达式的输入索引。补上校验列后，72 个单错综合征互异且为奇权。枚举全部 `72 × 71 ÷ 2 = 2,556` 个双错掩码得到 127 种非零偶权综合征。可检测双错，不承诺定位双错或识别所有三位以上错误。此处是矩阵复算，未另跑 2,628 次 RTL 仿真。

[单口 SRAM 包装器](https://github.com/docluka77/cambricon-mlu-arch/blob/70f711c300210c177a104e925f57156d987294d9/sram_ip/mlu_sram_sp_macro.sv)优先服务 BIST，再服务功能请求，空闲且电源就绪才执行巡检。读出并锁存纠正结果后，只有 SEC 进入写回。无错或 DED 直接推进指针。每个 72 位字拆成两半，分别使用两颗 `fakeram7_2048x39` 的低 36 位，另三位写零。宏名表示物理端口规格，逻辑寻址范围由包装器参数决定。

R14 中 ASAP7 双宏模型与 IHP SG13G2 宏模型分别通过 64 字读写、SEC、DED 和 March C− BIST。这两次 VCS 宏仿真独立于下文 17 套回归。Formality 的 1,556 对来自 `FULL_WORD_WRITE_ONLY=1` 包装器，不能据此推断外部存储宏内部的实现等价。

## Physical

![独立 FIFO、旧版 SRAM 和新版 SRAM 的三组详细布线，后两者使用同一比例与真实宏位置。](figures/verification/routes.svg)

**图 6　线条来自哪里。** 从 Phase 3 的三份 routed DEF 读取 `NETS` 中 M1–M8 的非零线段，按每微米 1,000 个数据库单位还原坐标并翻转显示纵轴。蓝、青、橙分别表示 M1–M2、M3–M4、M5–M8。两幅 SRAM 用相同比例，FIFO 单独放大。宏外形取自 LEF 的 20.330 × 166.600 µm 矩形，位置来自 DEF 的 FIXED 坐标。图只画信号线中心线，线宽为显示而调整，不画过孔、特殊电源网或完整掩模层。

| 独立版图 | DEF 线段 | 线长复算 µm | 报告线长 µm | 过孔 | 设计面积 µm² | SPEF 字节 | 最终布线 DRC |
|---|---:|---:|---:|---:|---:|---:|---:|
| FIFO 64 × 16 | 36,311 | 21,777.552 | 21,777 | 50,298 | 829 | 6,138,039 | 0 |
| SRAM 原版 | 42,626 | 48,814.693 | 48,814 | 55,694 | 7,744 | 7,377,654 | 0 |
| SRAM 改版 | 28,473 | 42,419.252 | 42,419 | 36,182 | 7,378 | 4,998,044 | 0 |

`DIEAREA` 是图中外框，设计面积取自 OpenROAD 的 `Design area`。两版 SRAM 的外框同为 115 × 190 µm，面积下降来自框内实现。两版 SRAM 都定义 `USE_ASAP7_FAKERAM` 且 `FULL_WORD_WRITE_ONLY=1`。两版差异包括校验树与巡检流水，未对单一改动做消融实验。

![三角布线后估频与两版 SRAM 的面积、过孔和 TT 功耗代价。](figures/verification/corners.svg)

**图 7　从裕量还原估频。** 各块经 OpenRCX 提取寄生并在 OpenSTA 回读 SPEF。FIFO 两个时钟都设为 667 ps，分属异步时钟组。对每个角取报告的最差建立裕量，按 `T估 = 667 ps − 建立裕量`，再算 `f估(MHz) = 1,000,000 / T估(ps)`。新版 SRAM 在 TT 为 `667 − (−623.11) = 1,290.11 ps`，折算约 775 MHz。

| 模块 | 角 | 建立裕量 ps | 保持裕量 ps | 估算周期 ps | 估频 MHz | 功耗估计 mW |
|---|---|---:|---:|---:|---:|---:|
| FIFO | SS | -404.68 | 42.88 | 1,071.68 | 933 | 9.05 |
| FIFO | TT | -172.15 | 22.07 | 839.15 | 1,192 | 11.50 |
| FIFO | FF | -46.02 | 6.18 | 713.02 | 1,402 | 15.10 |
| SRAM 原版 | SS | -3,222.08 | 68.75 | 3,889.08 | 257 | 10.20 |
| SRAM 原版 | TT | -1,986.27 | 43.15 | 2,653.27 | 377 | 10.60 |
| SRAM 原版 | FF | -1,312.29 | 20.87 | 1,979.29 | 505 | 11.30 |
| SRAM 改版 | SS | -1,201.82 | 68.74 | 1,868.82 | 535 | 18.00 |
| SRAM 改版 | TT | -623.11 | 38.88 | 1,290.11 | 775 | 20.40 |
| SRAM 改版 | FF | -329.19 | 18.40 | 996.19 | 1,004 | 23.70 |

九项建立裕量全为负，保持裕量均为正。0 条详细布线 DRC 仅指 OpenROAD 最终报告。这些数字不能证明在 667 ps 下收敛。功耗来自既有时钟约束下的工具总功耗报告，未按估算最高频率重新测量，也不能据此推出模型能耗或实硅频率。

## Simulation

![每个方块对应回归中的一个用例，CDC 三组种子的结果在右侧列出。](figures/verification/regression.svg)

**图 8　UVM 的负例如何计数。** R14 的 VCS X-2025.06-SP1 核心结果表含 17 套、66 条记录，其中 54 条 `PASS`、12 条 `EXPECTED_FAIL`。预期失败必须检出指定错误。以 [CDC 种子表](https://github.com/docluka77/cambricon-mlu-arch/blob/70f711c300210c177a104e925f57156d987294d9/uvm_tb/vcs/cdc_multiclock_soc/tests.tsv)与 [UVM 1.2 检查器](https://github.com/docluka77/cambricon-mlu-arch/blob/70f711c300210c177a104e925f57156d987294d9/uvm_tb/vcs/cdc_multiclock_soc/tb.sv)为例，三次都施加 HBM 背压。

| 种子 | Host / Core / HBM 周期 ns | 性能计数周期 | AXI 读 / 写 | MAC | 请求丢弃 | 期望 / 实际点积 | UVM 错误 / 致命 |
|---|---|---:|---:|---:|---:|---|---:|
| 92001 | 3.7 / 1.0 / 2.3 | 364 | 12 / 3 | 32 | 0 | 960 / 960 | 0 / 0 |
| 92002 | 1.1 / 4.3 / 1.7 | 146 | 12 / 3 | 32 | 0 | 960 / 960 | 0 / 0 |
| 92003 | 3.7 / 1.0 / 2.3 | 364 | 12 / 3 | 32 | 0 | 777 / 960 | 1 / 0 |

最后一行启用 `+CORRUPT_EXP=1`，记分板按预期报出 `CDC_GEMM`。只搜索结束信息会漏掉这条错误。`cdc_req_drops_o` 在 GDRAM 请求有效而 FIFO 不就绪时计数，不能替代每个跨域接口的完整性证明。两个正常用例的 Core 周期不同，364 与 146 不能直接相除作为加速比。

## Equivalence

![上部为 SymbiYosys 核心任务分布，下部为 Formality 逐模块通过数和三项严格复查增量。](figures/verification/equivalence.svg)

**图 9　同一设计上的三种问题。** 仿真检查给定输入得到什么，属性检查判断一组假设下的行为，Formality 比较参考设计和综合网表。用例、求解任务和网表比对点不能合并成单一通过率。

### Formal 的统计单位

R14 的 39 条核心 SBY 成功记录由 AXI4 桥 2 条、异步 FIFO 2 条、流水 TFU 15 条和深流水 VFU 20 条组成，其中既有有界检查，也有可达性任务。另核到 8 次直接求解通过、2 个进位保留加法器组合检查通过。追加任务包括本地复位的 BMC 与 Cover，以及序列安全、可达和归纳检查，共 5 条。

多芯片回归另有 11 套通过，分别为 `dma_pair`、`dma_ring`、`exactly_once`、`link_guard`、`oam_recovery`、`packet_retry`、`pcs_ring`、`pcs_window`、`return_window`、`score_join`、`score_tx`。[公开报告](https://github.com/docluka77/cambricon-mlu-arch/blob/70f711c300210c177a104e925f57156d987294d9/docs/CAMBRICON_FULLSTACK_PPA_VERIFICATION_REPORT.md)用 8 加 11 共 19 **套**来统计旧版。仅凭套数与任务数无法计算覆盖率增幅。

### Formality 的逐项账目

开发分支 B137 用 DC X-2025.06-SP4 和 Formality X-2025.06 在核对时钟端口后重新比对 16 个模块。B142 在同一批门级网表上严格重验三个模块。下表以严格结果替换对应行，其余沿用原值。所选报告没有失败、中止或未验证的比较点。

| 模块 | B137 通过 | B142 增量 | 最终计入 |
|---|---:|---:|---:|
| `mlu_cmd_processor` | 9,821 | — | 9,821 |
| `mlu_vfu_sfu_pipe` | 4,088 | — | 4,088 |
| `mlu_reliable_pcs_link` | 2,762 | +180 | 2,942 |
| `mlu_tfu_fractal_mac` | 2,860 | +3 | 2,863 |
| `mlu_link_noc_router` | 2,133 | — | 2,133 |
| `mlu_cambricon_llm_flash_kv` | 1,616 | +3 | 1,619 |
| `mlu_c2c_serdes_pcs` | 1,560 | — | 1,560 |
| `mlu_sram_sp_macro` | 1,556 | — | 1,556 |
| `mlu_async_fifo_cdc` | 1,134 | — | 1,134 |
| `mlu_tx_lifecycle_tracker` | 1,050 | — | 1,050 |
| `mlu_bang_icu` | 940 | — | 940 |
| `mlu_mfu_dma_engine` | 576 | — | 576 |
| `mlu_pmu_clock_gate` | 292 | — | 292 |
| `mlu_cdc_sync` | 3 | — | 3 |
| `mlu_reset_sync` | 3 | — | 3 |
| `mlu_icg_cell` | 2 | — | 2 |
| **合计** | **30,396** | **+186** | **30,582** |

- TFU 与 Flash-KV 各补 3 对常量。Reliable PCS 增加 32 对常量和 148 对已配对但此前未读的状态。三份报告保留原先已通过的对。
- 另有 100 个未配对参考位，分别为命令处理器 28、DMA 3、TFU 56、VFU 13。开发分支另做复位、归纳和活动性检查。
- 另有 152 个仅参考侧存在的未读对象，包括 TFU 的 8 个索引位、命令处理器的 80 个高位和路由器的 64 个局部累加位。它们与上述新增的 148 对不同，不计入总数。

## Evidence

[公开 Makefile](https://github.com/docluka77/cambricon-mlu-arch/blob/70f711c300210c177a104e925f57156d987294d9/Makefile)列出 `make lint`、`make upf-audit`、`make vcs`、`make sby-formal` 和 `make dc-fm`。这些入口对应公开版本。后续冻结快照、商业工具、工艺库、完整报告与 DEF 未随本次文档发布。仅检出 `main` 无法直接重跑全部数据。

下表给出保留证据的 SHA-256 前 16 位，方便持有同一归档的人核对。R14 的 588 个输入均按清单复核。三域封装、异步 FIFO、同步器、复位、ICG、CDC 测试台与两份 SRAM RTL 在 R14 与公开提交中逐字节一致。扩展复位检查器使用 R14 版本。

| 对象 | 版本与用途 | 摘要前缀 |
|---|---|---|
| 开发分支证据索引 | B135、B137、B142 与各阶段计数核对 | `72a8ad317fb0b57d` |
| R14 输入清单 | 39 个 lint 目标零告警，UPF 结构审计通过 | `34b3b252daf032d7` |
| R14 核心 VCS 表、SBY 记录 | 图 2、图 8、图 9 | `1ca855ce8f8ea3ba`、`2b28b1f8b40aee88` |
| B311 隔离表、保持表 | 图 3、图 4 | `6ac6b24f3f37f7ea`、`7b6ee1213a8dabb5` |
| B304 测试壳审计 | 图 4 | `fb024da7fa8cc72e` |
| Phase 3 布线 DEF | 图 6 左、中、右 | `9b3e023c6995c284`、`723e57cfc2677ab7`、`55e4dfed9db78ba5` |

本次文档工作重新读取归档、校对计数、复算矩阵和时序并重绘图表，未启动新一轮 EDA。继续阅读[计算流水线与布局](PHASE4A.md)、[模型执行和链路恢复](MODEL_EXECUTION.md)或[主分支复现实验](ARCHITECTURE.md#verification)。
