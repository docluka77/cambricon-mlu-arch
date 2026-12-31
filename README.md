# Cambricon MLU590 / MLU690 架构复现

[English](README.en.md) · [四核协同](docs/MTP_CLUSTER.md) · [主机与 AXI](docs/HOST_AXI.md) · [互连与重传](docs/LINK_RECOVERY.md) · [向量与特殊函数](docs/VECTOR_FUNCTIONS.md) · [多精度计算](docs/TENSOR_ARITHMETIC.md) · [Decoder 推理](docs/DECODER_INFERENCE.md) · [指令与写回](docs/ISSUE_WRITEBACK.md) · [存储与物理实现](docs/MEMORY_PHYSICAL.md) · [验证图解](docs/VERIFICATION.md) · [模型与容错](docs/MODEL_EXECUTION.md) · [Phase 4A 实测](docs/PHASE4A.md) · [架构图解](docs/ARCHITECTURE.md) · [六页图册 PDF](docs/figures/architecture.pdf) · [可编辑图源](docs/figures/architecture.drawio) · [验证记录](results/master_audit_summary.json)

这个项目用 **SystemVerilog 和 Python** 研究寒武纪思元系列可编程 AI 加速器。你可以从一条 128 位指令出发，沿着记分牌、片上存储和计算单元追到写回，也可以用四个输入值逐步复算两种 AllReduce。

![单簇顶层含四颗 IPU 与一颗 MPU。每颗 IPU 通过仲裁器访问全局内存，通过 MPU 访问共享 SRAM。右图放大张量和向量通路。](docs/figures/chip.svg)

**图 1　从芯片到计算核。** 左图是 [芯片顶层](rtl/mlu_chip_top.sv) 的默认实例，右图选取 [IPU](rtl/mlu_ipu_core.sv) 的两条计算通路。橙色向上箭头表示 MPU 广播，右侧橙色双向箭头表示张量读写。方格示意并行结构，实际容量见[存储表](docs/ARCHITECTURE.md#memory)。

> **复现范围**　本项目由社区独立实现。`MLUarch05` 和 `MLUarch06` 是研究目标。下文的指令编码、存储规模与时序行为均以仓库代码为准，尚未验证原厂二进制兼容性、逐周期一致性或商用芯片性能。

## MTP 四核协同与共享 SRAM

**同样的 16 个点积，四核为什么有时要多等 48 拍？** 开发分支 R14 的 VCS 簇级实验固定 512 次 INT8 MAC。单核用 467 拍。四核把输入分散到 B0–B3、输出分散到 B4–B7，用 **134 拍，加速 3.485 倍**。输入集中在 B0、输出集中在 B4 时，用 182 拍。两种布局都用 22 拍装载权重，差异出在后续四组任务，每组相差 12 拍。

![同一组 16 个点积按四核划分，首组在 t41 得到 320、432、544 和 656，t46 写入四个 Bank。](docs/figures/mtp/overview.svg)

**谁在发指令？** 原始 UVM 和扩展用例通过命令处理器验证 Union Task 发射与同步。上面的等工作量实验直接驱动四个指令端口，为每个核提供不同的数据地址。计时从装载私有权重开始，到最后一次 Barrier 确认为止。

<details>
<summary>查看 MTP Cluster、Union Task 分批发射与逐拍 Barrier</summary>

![命令处理器、四个 IPU 的独立指令端口与私有存储、一个 MPU 和八个共享 SRAM Bank。](docs/figures/mtp/topology.svg)

![PC 92 向四个核分批发射，C722 到 C725 逐个握手，已接收的核不再重复接收。](docs/figures/mtp/dispatch.svg)

PC 92 在 C722–C725 分四拍发给四个核。PC 93 等待所有选中核的本地队列排空。C730 请求到齐，C731 确认，C732 可见新增四次退休。

![PC 93 的请求从 0001 累积至 1111，C731 收到确认，C732 观察到新增四次退休。](docs/figures/mtp/barrier.svg)

![分散放置时第一组四核指令的 28 拍轨迹，包含读授权、TFU 发射、写入和同步。](docs/figures/mtp/beat.svg)

</details>

**最后一个核决定了等待时间。** 单独让四核各读 16 个字，同一 Bank 下 IPU0 在 t50 到达 Barrier，IPU3 到 t98 才到达。把请求分散至四个 Bank，四核都在 t50 到达。整轮由 100 拍缩至 52 拍。

![单 Bank 争用的 100 拍授权和等待栅格，以及 1、2、4 个 Bank 的逐拍授权对比。](docs/figures/mtp/arbitration.svg)

<details>
<summary>查看地址映射、外部访问优先级、MPU 广播与同步重叠</summary>

![相同数据的两种放置方法，集中使用 B0 和 B4，或在八个 Bank 中按任务编号分散。](docs/figures/mtp/banks.svg)

![64 个读请求在四种工况下的各核到达时刻、等待和有效带宽。](docs/figures/mtp/service.svg)

![MPU 从四个 Bank 拼出 256 位，送至四核 NRAM 的低四个 Bank。](docs/figures/mtp/broadcast.svg)

掩码 `0101` 只等待 IPU0 和 IPU2。t2 的确认脉冲送到四个端口，MPU 到 t7 才报告完成。两轮广播从四核 NRAM 共读回 192 个字，全部吻合。

![掩码 0101 的 Barrier 在 t2 确认，MPU 的六拍广播到 t7 才完成。](docs/figures/mtp/fanout.svg)

</details>

**一次同址读回可能掩盖少写的字。** 原始 UVM 用例最终读值正确，但四核的八个写入意图只产生七次授权。独立实验给每个字安排不同地址并预置哨兵值，复现了 IPU3 第二个字未落入 SRAM 的情况。这个压力用例单独列出，不计入加速比。

<details>
<summary>查看重试槽、缺失字和 11 个启动偏移的对照</summary>

![IPU3 重试槽仍持有 0x086 时，新字 0x087 未进入端口，最终读回预置值。](docs/figures/mtp/retry.svg)

![单独改变 IPU3 的发射偏移。0 至 3 拍读对 7 个字，4 至 10 拍读对 8 个字。](docs/figures/mtp/phase.svg)

</details>

**六轮性能对照都核过输出。** 每轮 16 个结果在 TFU 输出端及共享 SRAM 读回端分别检查。四核分散布局的并行效率为 87.13%，集中布局为 64.15%。

![固定 512 次 MAC，单核 467 拍，四核分散 134 拍，四核集中 182 拍。](docs/figures/mtp/scaling.svg)

<details>
<summary>查看引擎利用率、96 个结果的核对、控制逻辑布局和 13 组功耗估计</summary>

![六组实验的 TFU 和 MFU 忙碌比例，以及有效授权与未获授权的端口拍数。](docs/figures/mtp/occupancy.svg)

![16 个点积的写回字地址、TFU 结果和逐项复算方法。](docs/figures/mtp/results.svg)

![仲裁与同步控制逻辑的 2801 个 DEF 位置及 SS、TT、FF 的时序裕量。](docs/figures/mtp/placement.svg)

![13 个时钟树网表活动窗口中的仲裁与同步控制逻辑平均功耗和能耗。](docs/figures/mtp/energy.svg)

ASAP7 时钟树综合后的门级活动覆盖共享 SRAM 仲裁、行地址选择、响应跟踪和 Barrier。四核分散布局的这部分逻辑在 134 拍内估算消耗 20.4520 pJ。计算阵列、数据通路与存储阵列均在估算范围之外。

</details>

[完整实验与逐拍数据](docs/MTP_CLUSTER.md) · [17 页矢量图册](docs/figures/mtp/mtp.pdf) · [6 页可编辑图源](docs/figures/mtp/mtp.drawio)

## Arm 主机与 AXI 总线

**一条 64 字节的 DMA 指令会在总线上发几次地址？** 开发分支 R14 的单时钟 SoC 在 PC 4 从 `0x0200` 搬运 8 个连续字。VCS 记录了 **8 次 AR 握手和 8 次 RLAST**。桥把每个 64 位字单独发成一笔 INCR 事务，`AxLEN = 0`。首字 `0xCAFE000000000001` 在 C280 到达，C372 经另一条 DMA 指令写回，64 位全部吻合。

![同一程序写回点积 384 和原样搬运的 64 位数据。两笔写的地址与数据握手顺序相反。](docs/figures/axi/journey.svg)

同一次执行还把 32 对 INT8 数的点积 **384** 写到 `0x0400`。这笔写在 C367 先交数据，C368 再交地址。紧接着的搬运写在 C371 先交地址，C372 再交数据。两笔写分别在 C369 和 C373 收到 B 响应。

<details>
<summary>从 Arm 侧的 AXI4-Lite 写入开始，查看 CSR、IMEM、门铃与读写背压</summary>

![Arm 侧 AXI4-Lite 与 HBM 侧 AXI4 主接口的信号方向，虚线框圈出独立映射的总线逻辑。](docs/figures/axi/bridge.svg)

接口由 UVM 主机驱动。程序经 60 笔 32 位写装入 15 条 BANG 指令，再向 `0x000C` 写入 `0x000F0000`。单独的读回实验在两个窗口各检查 60 个字，全部一致。

![PC 0 的四个 32 位字、两个窗口地址、AW 与 W 接受时刻及拼接顺序。](docs/figures/axi/imem.svg)

![独立地址槽和数据槽汇合为一次 MMIO 写。读请求与完整写同拍竞争时写优先。](docs/figures/axi/join.svg)

![12 拍 AXI4-Lite 定向测试，显示等待中的 B、R 以及被延后的 W 和 AR。](docs/figures/axi/lite.svg)

</details>

<details>
<summary>逐拍查看 8 次单拍读、四项写 FIFO 和两笔相反顺序的写回</summary>

![PC 4 的 8 个连续 64 位字对应 8 次 AR 和 8 次带 RLAST 的 R 握手。](docs/figures/axi/beats.svg)

![四项写队列、独立 AW 和 W 完成标志、待确认计数与读放行条件。](docs/figures/axi/fifo.svg)

![种子 7702 的最后九拍写回观测，C367 数据先到，C371 地址先到。](docs/figures/axi/write.svg)

</details>

**读什么时候能越过写队列？** 定向重放中，最后一项写在 t8 出队，最后一笔 B 在 t12 返回。桥在 t13 判定可以读，t14 拉高 ARVALID，等到 t16 完成地址握手，t19 收到数据。把读地址改到另一行，等待时间相同。

![四笔写后的读请求在 t4 发出，最后一次写响应在 t12，t16 读地址被接受，t19 收数。](docs/figures/axi/raw.svg)

<details>
<summary>查看保序成立的条件与两个触及容量上限的案例</summary>

![两组边界输入分别触发满队列漏收第五笔请求与八笔未确认写入后的三位计数回绕。](docs/figures/axi/limits.svg)

芯片写请求端没有 ready 回传。队列已满时，即使同拍弹出队首，第五笔请求仍未进入队列。连续 8 笔写均未收到响应时，三位待确认计数回绕，读地址在第一笔 B 之前被接受。这两种情况来自独立压力测试。原始 SoC 程序的两项计数峰值均为 1。

</details>

**背压增加的 46 拍去了哪里？** 两轮都完成了 16 读、2 写和 32 次 MAC。启用背压后，14 个地址各多等 1 拍，16 笔读响应各多等 2 拍。命令处理器从 **121 拍增加到 167 拍**。

![逐笔比较 16 次读，背压多出 14 拍地址等待和 32 拍响应等待。](docs/figures/axi/delay.svg)

<details>
<summary>比较 512 笔独立请求的带宽、延迟和 P95</summary>

![八组 512 字节独立负载的有效带宽和完成周期，最快连续写达到 775.76 MB/s。](docs/figures/axi/rate.svg)

![八行各 64 个事务的完成延迟及均值、P95 和范围。](docs/figures/axi/latency.svg)

100 MHz 下，每组传输 512 字节。从首笔请求计到末次响应，连续写为 775.76 MB/s，地址与数据错开限流时为 517.17 MB/s。读测试每次只发一笔，AR 至 R 为 2 拍时得到 200.00 MB/s。

</details>

<details>
<summary>查看真实布局、三角时序及 13 个活动窗口的功耗和能耗</summary>

![ASAP7 时钟树综合后 4550 个实例的实际 DEF 坐标，以及 SS、TT、FF 最大延迟与寄存器时序裕量。](docs/figures/axi/placement.svg)

![13 个 VCD 窗口的总线逻辑平均功耗和积分能耗，区分程序加载、计算阶段与独立负载。](docs/figures/axi/energy.svg)

只提取桥内 AXI、MMIO 和请求队列逻辑进行 ASAP7 布局与时钟树综合。以门铃写到主机首次读回停机状态为界，TT 估算能耗由 68.0359 增至 92.1269 pJ。该范围不含 Arm CPU、计算核、HBM 控制器或 PHY。

</details>

[完整总线轨迹与实验条件](docs/HOST_AXI.md) · [15 页矢量图册](docs/figures/axi/axi.pdf) · [6 页可编辑图源](docs/figures/axi/axi.drawio)

## NoC、C2C 与链路恢复

**同一个数据字，为什么在链路上有三种 CRC？** 在开发分支 R14 的四芯片 VCS/UVM 测试里，芯片 1 在 C7 送入包体的第二个字。C8，接收端检测到位翻转。C9，第一次重发碰上断链。链路重训后，保留的数据在 C35 换用序号 0 发出，C37 进入下一跳，C42 由芯片 3 接收。沿途载荷始终是 `01A5010300000002`，目的端只交付一次。

![种子 856 的第二个包体字从芯片 1 到芯片 3。C8 拒收、C35 重发成功，C42 交付，低 96 位不变。](docs/figures/link/journey.svg)

**先看包走哪条路。** 前向环通过数字 PCS 和接收 FIFO 串起四个路由器。反向和对角路径另有直连 FIFO。下面的多信用窗口实验使用独立的可靠链路实例，OAM 切链实验使用逐跳保留槽。

![四个路由器的前向环、接收 FIFO 和两条实际经过的 PCS 链路。](docs/figures/link/topology.svg)

<details>
<summary>五端口 NoC 的双虚通道、包锁、轮询仲裁与 64 位归约</summary>

![五个双虚通道输入、旋转优先选择、包锁及同时参与归约的五个 64 位数据。](docs/figures/link/router.svg)

![两拍背压下 VC0 保持包锁，VC1 等到 C6。三种流量各送入 320 字，比较排空周期。](docs/figures/link/grants.svg)

五个入口各发 64 个字。分散到五个出口用 65 拍，争用同一出口用 321 拍。打开归约后，320 个输入合成 64 个输出，耗时 65 拍。

</details>

<details>
<summary>128 位 C2C 帧、CRC-16 校验和满缓冲区的 Go-Back-N 重放</summary>

![拆开 128 位帧头、物理序号、CRC、地址与载荷，说明第零位翻转如何触发 NACK。](docs/figures/link/frame.svg)

![深度八的 PCS 缓冲已满，序号 8 写入时保留序号 0，随后九个编码字逐一重放。](docs/figures/link/history.svg)

序号 8 与序号 0 共用槽 0。同拍收到对序号 0 的重传请求时，独立寄存器先保留被覆盖的字。下一拍开始重放，九个编码字逐位匹配。

</details>

**信用何时归还？** 四流链路分开维护 5 位 PCS 物理序号和 4 位逻辑交付序号。接收端已经接收的数据，仍可能占用发送端窗口。下图中，C15 局部复位之后的两个副本只用于恢复确认，C18 才释放第一个槽。

![确认被抹去后窗口占满，C14 超时，C15 重置，C16 与 C17 检出重复，C18 开始退役。](docs/figures/link/timeout.svg)

<details>
<summary>信用窗口、逐流背压，以及 2、4、8 个槽的有效带宽与尾延迟</summary>

![四流可靠链路的逐流空间、年龄仲裁、所有者窗口、累计确认及逻辑序号去重。](docs/figures/link/credit.svg)

![单流无空间和整条链路中断时的准入差异，逐时钟展示首次发送、重试与有效接收。](docs/figures/link/availability.svg)

![四流、三种窗口深度、六种工况共 18 次实验的有效数据字节每拍。](docs/figures/link/windows.svg)

![窗口深度为四时，按六种工况分别绘制首次交付和所有者退役的均值与 P95。](docs/figures/link/latency.svg)

每轮送入 256 个新字，每字保留 7 个数据字节。无故障时，窗口从 2 增至 4，排空时间从 385 拍缩至 258 拍。吞吐包含启动和排空，延迟从实际准入开始计。

</details>

**确认丢失时，源端和目的端看到的完成时间不同。** 种子 861 中，目的端在 C31 消费了这个字，源端到 C38 才收到确认。接收端过滤了 4 次重复副本。8 组切链实验共交付 **768 个包、3,072 个字**，全部通过顺序、去重及包边界检查。

![对照两次单拍切链的逐周期记录，区分 CRC 拒收和确认丢失后的重复过滤。](docs/figures/link/cut.svg)

<details>
<summary>OAM 隔离与重训、八组故障统计、分片超时和四芯片 Transformer</summary>

![链路保护器的正常、复位和训练三态，以及独立保留槽与收发相位。](docs/figures/link/guard.svg)

![八组四芯片故障注入的切链时长、恢复周期及每组 384 个字的延迟分布。](docs/figures/link/cuts.svg)

![四个源分片在丢回执、丢首份数据及永久缺失时的重试与显式缺失输出。](docs/figures/link/receipt.svg)

![四芯片 Transformer 在洁净与故障运行中的周期、交付计数、复位计数和转储对照。](docs/figures/link/model.svg)

四芯片 Transformer 冻结运行从 11,607 增至 11,919 个活动周期，增加 2.69%。四份内存转储逐字节一致。复位计数 769 是四条链路的复位信号按周期累加值。

</details>

**物理实现与功耗。** 三个模块分别完成 ASAP7 RVT 布局和时钟树综合。5 ns 约束下，TT 建立、保持裕量均为正，可靠链路 SS 建立裕量为 **−6.975 ps**。图中使用实际 DEF 坐标和布局估算寄生。

![三个真实 DEF 的单元放置坐标，同尺度标出触发器和时钟缓冲，并列三角时序裕量。](docs/figures/link/layout.svg)

<details>
<summary>展开 11 组门级活动、功耗及每个有效输出的能耗对比</summary>

![十一组时钟树综合后 VCD 活动的平均功耗、测量时长与每个输出字的能量估计。](docs/figures/link/energy.svg)

四槽可靠链路在无故障和周期性断链下分别用 258 拍与 323 拍。即使平均功耗从 2.1294 降至 1.9503 mW，每个有效输出的估计能耗仍从 10.7300 升至 12.3035 pJ。测量覆盖数字逻辑，未包含模拟收发器及板级通道。

</details>

[逐包轨迹与实验条件](docs/LINK_RECOVERY.md) · [18 页矢量图册](docs/figures/link/link.pdf) · [8 页可编辑图源](docs/figures/link/link.drawio) · [证据与限制](docs/LINK_RECOVERY.md#evidence)

## VFU 与 SFU 七级流水

**第一行注意力只有一个有效位置，为什么 Softmax 写回 `0x00F9`？** 在开发分支 R14 的四芯片 Decoder 轨迹里，rank 0 的 IPU0 在 C1256 读到一个分数 −109 和七个掩码 −32000。减去最大值后，有效项的指数码为 256，七个掩码仍各贡献 1。分母为 263，C1264 读到的结果是 **⌊65536 / 263⌋ = 249**，即 0.97265625。其余七路都截为零。

![首行一个有效分数和七个掩码，指数和为 263，输出首通道为 249。下栏列出八次注意力调用的概率码。](docs/figures/vector/mask.svg)

**七级流水如何用两组乘法器算完一行？** 前四级做归约、分段线性近似和标量查表，后三段产生乘积、校正或移位并写回。Softmax 用第二组乘法器验算试商，RoPE 用它做交叉乘积，SwiGLU 用它把 SiLU 中间值乘以另一支投影。

![VFU 三个 128 位输入端口、标量归约与查表通路，以及四种指令在两组八路乘法器上的分工。](docs/figures/vector/datapath.svg)

<details>
<summary>沿时钟边沿看七级状态、四芯片发射轨迹和 Softmax 余数修正</summary>

![两条 Softmax 的逐沿握手，C0 接收，C7 后结果有效，C8 再次接收。下方列出第一条指令的中间码。](docs/figures/vector/timing.svg)

**单元端口**在 C0 接收，C7 上升沿之后输出有效，C8 可接收下一条。按 1 GHz 连续发射，理论上限是每秒 1.25 亿个八路向量。**IPU 监视器**在上升沿取样，208 条回放指令的输入、输出记录都相隔 8 拍。

![四芯片回放中 rank 0 的八次过层，每行按所在层的局部周期标出 12 条特殊函数指令。](docs/figures/vector/decoder.svg)

两层、四个位置共 96 条特殊函数指令。上图每条横轴从各层起点算起。下面切换到单元定向测试，专门观察跨向量保留状态时的分母。

![三条连续 Softmax 更新分母。第二条的最大值升至 768，旧和从 570 折算成 77。](docs/figures/vector/online.svg)

![分母 570 的高低表地址、倒数估计和两次余数修正实录。](docs/figures/vector/reciprocal.svg)

4,096 个随机通道中有 6 个试商发生修正，其中 4 个减一，2 个加一。若连续送入相同分数，第 33 块开始每路都不足一个输出码。

![35 个等值向量的累计分母单调增长。第 32 块每路为 1，第 33 块每路为 0。](docs/figures/vector/boundary.svg)

</details>

<details>
<summary>逐通道复算 RMSNorm、RoPE、SiLU 与 SwiGLU，追踪 torch.fx 的两条融合指令</summary>

![首条 RMSNorm 从四对平方和得到共享增益 88402，列出全部八个输出码和返回字。](docs/figures/vector/norm.svg)

![C8856 读入的四对 RoPE 操作数、系数和结果，第一对的四次乘法分别落在两组乘法器。](docs/figures/vector/rotation.svg)

**系数来源。** RMSNorm 在单元内插值，一份增益供八路共用。RoPE 从端口读入四对余弦、正弦码，各对分别旋转。

![八个门控值在断点两侧的 Sigmoid、SiLU 和 SwiGLU 结果，通道 5 写回负数 FF17。](docs/figures/vector/gating.svg)

![从 torch.fx 的乘法节点追踪到两条 SwiGLU，展示第一条的逐通道操作数和输出。](docs/figures/vector/fx.svg)

`fx_swiglu_ffn` 在单芯片 VCS/UVM 回放中运行 957 个活动周期。两条融合指令各写回八路，2,048 行 GDRAM 转储与冻结结果完全一致。

</details>

**逐位一致和函数精度分开检验。** VCS 的 21,394 个 128 位结果与整数参考逐位相同。下图把指数和 Sigmoid 各 65,536 个输入码与实函数比较，展示断点附近的误差。

![指数和 Sigmoid 的分段直线、实函数与带符号误差，分别标出全输入域内的最大绝对误差点。](docs/figures/vector/pwl.svg)

<details>
<summary>查看倒数与平方根倒数的逐段误差，以及七条路径相对 PyTorch FP64 的误差</summary>

![倒数 64 段、平方根倒数 48 段，逐段显示归一化表值的最大相对误差。](docs/figures/vector/tables.svg)

![七种计算相对 PyTorch 双精度的均方根误差。下栏对同一组旋转分别使用理想角度和量化端口系数。](docs/figures/vector/accuracy.svg)

每行 4,096 个输出。以 1/256 为一个码，RoPE 相对理想角度的均方根误差为 1.070793 码，使用实际端口系数作参考时为 0.572051 码。同一组输入上，SwiGLU 的均方根误差为 11.413885 码。

</details>

**从模型轨迹到门级功耗。** 在 A399 布线后 VFU 上按原序连续回放 96 条特殊函数指令，全部输出与四芯片轨迹一致。去掉空闲和其余指令后，768 ns 窗口内的平均功耗估计为 **23.507 mW**，每条向量指令 **188.057 pJ**。估计使用 ASAP7 TT、1 GHz 下的零延迟门级活动和提取寄生，仅覆盖该单元。

![七种单指令流的内部功耗、开关功耗和漏电估计，以及 Decoder 96 条指令在 768 纳秒连续回放中的发射顺序与能耗。](docs/figures/vector/power.svg)

[逐位复算与测量条件](docs/VECTOR_FUNCTIONS.md) · [15 页矢量图册](docs/figures/vector/vector.pdf) · [8 页可编辑图源](docs/figures/vector/vector.drawio) · [开发快照与证据范围](docs/VECTOR_FUNCTIONS.md#evidence)

## 多精度 TFU 与量化推理

**一个 INT4 点积怎样成为下一层的 INT8 输入？** 在开发分支 R14 的单芯片 `quant_int4` 重放中，C226 读入的 64 对半字节相乘求和得到 **107**。VFU 加偏置 30，做 ReLU 和带舍入的右移，输出 **34**。C520 的第二层读到这个字节，乘以 −3，给第一个输出贡献 **−102**。

![INT4 到 INT8 的真实指令轨迹，追踪通道 1 怎样从 107 变成 34。](docs/figures/arithmetic/mixed.svg)

**图中周期取自命令处理器。** 第二个 INT4 分块在 C318 接受指令，C321 收到首拍数据。两层共用 546 个活动周期，GDRAM 的 **40 / 40** 个检查值匹配，最后八个分数与 PyTorch 整数计算一致。

![由十六对端口操作数重建的 1,024 个 INT4 乘积，按通道列出对应采样周期。](docs/figures/arithmetic/products.svg)

**每一行来自一次真实的输入握手。** 蓝色代表负乘积，棕色代表正乘积。右侧列出对应的 32 位结果。[从原始字节复算 C226](docs/TENSOR_ARITHMETIC.md#model) 可以检查两个字节中高低半字节的顺序。

![五种格式如何共享 32 路 Booth 乘法器，INT4 另用高半字节阵列。](docs/figures/arithmetic/fabric.svg)

**同一组 32 路乘法器。** INT4 同时利用高半字节小乘法器，每拍计 64 项。INT8 和两种 FP8 每拍计 32 项，BF16 计 16 项。格式随指令切换。

<details>
<summary>展开逐位计算、四通道分块时序与全部 40 个检查值</summary>

![D6 和 2B 在两种整数格式中的乘积，以及三种浮点编码的等值计算。](docs/figures/arithmetic/bits.svg)

![八拍分成四个输出通道，后一条命令保留累加值。](docs/figures/arithmetic/tile.svg)

![两层模型的 16 个点积、偏置、激活和 8 个整数分数。](docs/figures/arithmetic/channels.svg)

[分块累积](docs/TENSOR_ARITHMETIC.md#array)从单元接受命令的边沿 C0 起算。C10 更新结果，下一上升沿才能在端口采到它。模型中第二层的 32 个槽只有 16 个有效，另 16 个填零。全程计数 1,280 MAC，其中 128 项来自填充。

</details>

<details>
<summary>展开 Cambricon-S/X 的 2:4 取数、索引复用和块跳过</summary>

![两组四选二的索引位和上下半区六个非零权重的贡献。](docs/figures/arithmetic/gather.svg)

![位图跳过四拍时的累加值，以及单拍旁路与末拍气泡的差异。](docs/figures/arithmetic/skip.svg)

[稀疏对照](docs/TENSOR_ARITHMETIC.md#sparsity)中，2:4 和索引模式从相同的激活组得到 48。块模式可屏蔽提交。八拍中跳过四拍仍在 C10 完成，孤立的全零拍可在 C1 返回。

</details>

<details>
<summary>展开 Cambricon-Q 动态统计、共享量化器和 VREQUANT 重量化</summary>

![八个累加器轮流使用共享乘法器，最近偶数舍入后打包到低 64 位。](docs/figures/arithmetic/quant.svg)

![相同的八个输入在 INT4 与 INT8 下得出比例码 128 和 7。](docs/figures/arithmetic/scale.svg)

![四路重量化中的高低半乘法、分段移位和三档饱和。](docs/figures/arithmetic/requant.svg)

**两种舍入会给出不同的字节。** 取 5 和 −7 同时缩小一半，张量路径按最近偶数得到 2 和 −4，向量路径先加正偏置再算术右移，得到 3 和 −3。[核对配置、移位和输出位域](docs/TENSOR_ARITHMETIC.md#quantization)

</details>

<details>
<summary>展开 5,120 个配对点积的精度误差和 BF16 逐项截位</summary>

![五种格式的输入编码误差、硬件输出误差和有符号误差区间。](docs/figures/arithmetic/accuracy.svg)

![同一个 BF16 点积逐项移位后，误差如何随 64 项累积。](docs/figures/arithmetic/rounding.svg)

五种格式各运行 1,024 个 64 项点积，全部符合位级参考。在本组输入下，BF16 只计输入编码的 RMSE 为 0.006200，经过每项乘积的对齐与算术移位，输出 RMSE 为 0.491134。[查看样本、比例与有符号误差](docs/TENSOR_ARITHMETIC.md#error)

</details>

![相同输出的三种零跳过对照，以及增加共享量化器前后的功耗和能量。](docs/figures/arithmetic/activity.svg)

**MAC 计数减半，周期没有缩短。** 三组 INT8 结果逐位相同，每条指令都占 68 拍。仅用位图屏蔽时，门级活动对应的平均功耗估计为 **56.420 mW**。把被跳过的权重实际清零，估计降至 **50.771 mW**。同样的零权重交给稠密模式，估计为 **50.337 mW**。

<details>
<summary>展开 INT4、INT8、E4M3、E5M2 和 BF16 的功耗组成及每 MAC 能量</summary>

![五种精度的单元内部、网络开关和漏电功耗估计，以及每命令和每 MAC 能耗。](docs/figures/arithmetic/energy.svg)

固定每条命令 64 个数据拍，INT4 和 BF16 分别计 4,096 和 1,024 个 MAC。每个数字来自一组预热后的四条指令，不能据此推算整片能效。

</details>

**数据范围。** 开发工作树 R14 的 RTL 与 A396 单元级网表。12 组 VCS 零延迟门级活动配合布线后 SPEF，由 OpenSTA 在 ASAP7 TT、1 GHz 下估算功耗。公开分支尚未包含完整快照，这些数字不代表商用硅片。

[逐位计算和测量依据](docs/TENSOR_ARITHMETIC.md) · [功耗与计数口径](docs/TENSOR_ARITHMETIC.md#power) · [15 页 PDF](docs/figures/arithmetic/arithmetic.pdf) · [6 张可编辑图](docs/figures/arithmetic/arithmetic.drawio)

## 四芯片自回归推理，从 Prefill 到 Decode

**第一个位置写下的 Key，换过指令页之后还能读到吗？** 在开发分支 R14 的四芯片重放中，rank 0 于 C1107 把 `0005ff4a1ab90366` 写进第 0 层的 K0 槽。经过两次主机反馈和一次 IMEM 换页，C25553 又从同一槽读到完全相同的 64 位值。

[推理专题](docs/DECODER_INFERENCE.md) · [逐层数据](docs/DECODER_INFERENCE.md#layers) · [指令和周期轨迹](docs/DECODER_INFERENCE.md#timeline) · [13 页矢量图册](docs/figures/decoder/decoder.pdf) · [6 张可编辑架构图](docs/figures/decoder/decoder.drawio)

![四芯片各负责一个注意力头和八路 FFN。已知两个位置后，主机依次读出 30、8、27。](docs/figures/decoder/system.svg)

这个两层 Decoder 的隐藏宽度为 32，每层有四个 8 维头。原始四步程序从一个向量开始，生成 `6 → 30 → 8 → 27`。本次另用同一组权重，把初始向量和 ID 6 的嵌入一起交给 Prefill，随后连续执行两次 Decode。四片最终 GDRAM 转储与原程序逐字节一致。

![两位置预填充和后续两次解码的连续执行轨迹。八个层区间按周期绘制，标出十六次归约等待与指令换页。](docs/figures/decoder/timeline.svg)

**Prefill 用了 16,015 拍，两次 Decode 分别用了 8,383 和 8,633 拍。** 这是 rank 0 命令处理器的活动周期。主机装载、选词与换页时间另计。图中每条赭色短线对应一次 AllReduce 等待。

<details>
<summary><strong>沿一个注意力头看 RMSNorm、RoPE、因果 Attention 和 SwiGLU</strong></summary>

![两个残差分支以及每层注意力、FFN 两处跨片归约。](docs/figures/decoder/block.svg)

![真实八通道归一化输入、平方和、倒平方根增益以及第 3 个位置的四组旋转系数。](docs/figures/decoder/norm.svg)

![两层因果注意力矩阵和最后一次 Softmax 的输入、输出及加权上下文。](docs/figures/decoder/attention.svg)

![SwiGLU 两组八路投影值、激活输出、下投影和第二次归约。](docs/figures/decoder/ffn.svg)

</details>

<details>
<summary><strong>解开 INT4 和 FP8 Flash-KV 的实际数据字，检查跨步复用与四片归约</strong></summary>

![同一位置的两条 Key。INT4 在 64 位槽中同时保存偏移码、最小值和移位量，FP8 保存八个 E4M3 字节。](docs/figures/decoder/cache.svg)

![16 个本地槽的读写矩阵，展示每个位置追加的键值和由短变长的历史读取。](docs/figures/decoder/reuse.svg)

![四片实际 SRAM 局部和、两个 INT32 通道的算式及四次分块读回时刻。](docs/figures/decoder/collective.svg)

每片执行 16 次 KV 写入和 40 次读取。两种格式都把八个 Q8.8 数压进一个 64 位本地槽。这里测到的是片上缓存与 PCS 通信，未测外部闪存延迟。

</details>

### 最后一个 ID 由多大分差决定

第 3 个位置上，ID 27 和 ID 8 的原始分数是 396 和 384，相差 **0.046875**。定点 RTL 和独立 PyTorch FP32 在这个种子上都选中 27。热图展示两层四个位置的 256 个通道误差，每行黑框标出偏差最大的通道。

![八组层输出的 RTL 与 FP32 有符号误差。最大绝对误差出现在最后一行的通道 28。](docs/figures/decoder/accuracy.svg)

<details>
<summary><strong>查看分阶段误差、五种 KV 格式组合和故障注入的周期开销</strong></summary>

![八个阶段在四个位置和两个层次上的均方根误差。](docs/figures/decoder/stages.svg)

![R14 原始四步程序的五种缓存配置，正常和故障模式各跑一次。](docs/figures/decoder/formats.svg)

![连续推理的故障额外开销分布及首次归约的四个分块时序。](docs/figures/decoder/latency.svg)

</details>

连续推理中，正常和故障两次各通过 **6,400 / 6,400** 个定点数值检查。故障使总周期从 33,031 增至 33,584，增加的 553 拍均出现在集合通信等待状态。[验证条件与版本说明](docs/DECODER_INFERENCE.md#evidence)列出了原四步程序与本次三次派发的差异。[其他种子](docs/MODEL_EXECUTION.md#decoder)也出现过定点和 FP32 选词分歧。

## 从 128 位 BANG 指令到写回

**TFU 在第 222 拍写完，为什么下一条拷贝要等到第 223 拍？** 开发分支 R14 的 `fx_swiglu_ffn` 在第 211 拍发射 `GEMM_TILE`。下一条指令要把结果从 NRAM 搬到 GDRAM。它同时等着 TFU 的队列清空和地址 `0x0080` 的写入完成。第 222 拍的发射逻辑仍看到旧槽位，这两项条件到下一拍才同时解除。

[指令与写回详解](docs/ISSUE_WRITEBACK.md) · [全部 68 条指令](docs/ISSUE_WRITEBACK.md#trace) · [11 页矢量图册](docs/figures/issue/issue.pdf) · [6 张可编辑架构图](docs/figures/issue/issue.drawio) · [采样和版本](docs/ISSUE_WRITEBACK.md#evidence)

![PC 6 的 128 位指令，展开高 32 位的八个字段，再对照 GEMM、DMA 与 SwiGLU 的操作数。](docs/figures/issue/encoding.svg)

![两个 16 拍窗口。TFU 的完成和写回同拍，VFU 在输出、写回、完成三拍间依次交接。](docs/figures/issue/edges.svg)

**同拍也能接下一条。** 下半图中，VFU 在 C263 给出结果，C264 的两个写请求都获准。到 C265，标签 9 返回，独立的标签 10 同拍占用另一个槽。图中 C0 是首次取指，T、V、M 后的数字是标签。

<details>
<summary><strong>从命令队列追到 IPU，查看 8 个槽位怎样处理 RAW、WAW 和 WAR</strong></summary>

![写入命令描述符、IMEM 取指、只重试尚未接收的核、控制流和 HALT 排空。](docs/figures/issue/command.svg)

![ICU 单发射门控和完成回路，标签 9 与 10 在相邻两拍占用不同槽位。](docs/figures/issue/scoreboard.svg)

![三个来自 SwiGLU 和 ResMLP 的地址相关实例。新旧写地址虽相差八字节，仍可能属于同一块。](docs/figures/issue/hazards.svg)

R14 和[开发分支公开版的 ICU](https://github.com/docluka77/cambricon-mlu-arch/blob/70f711c300210c177a104e925f57156d987294d9/rtl/mlu_bang_icu.sv#L130-L189) 按 **64 B** 比较片上主地址。`main` 的[原有实例](docs/ARCHITECTURE.md#issue) 按 **1 KiB** 比较。这里只更新图文，两个版本各自的 RTL 保持原样。

</details>

<details>
<summary><strong>沿门投影追到 SwiGLU 的两个输出字，查看三条写回路径和 NRAM 端口仲裁</strong></summary>

![门投影 PC 6 至 16 的等待、发射和完成时刻。PC 15 在上一条 DMA 返回前发射。](docs/figures/issue/trace.svg)

![TFU、VFU、MFU 如何发起 NRAM 写请求、获得授权并返回标签。](docs/figures/issue/writeback.svg)

![VFU 与 MFU 并行在途 12 拍。C758 写入 NRAM 的两个字和随后从 GDRAM 读回的结果一致。](docs/figures/issue/swiglu.svg)

![两次实测的 bank 仲裁。模型在 C252 请求四个字，两个字在 C253 重试。定向实验在 C247 同时写入三个 bank。](docs/figures/issue/ports.svg)

</details>

### 哪些等待占用了周期

六个单芯片模型共运行 **6,026 拍**。其中 372 拍接收指令，1,302 拍没有向 IPU 提交请求，4,352 拍有请求但未获接收。单看最后一类，有 **2,526 拍**是拷贝指令只等 MFU 就绪。显式依赖和地址比较同时命中的 768 拍另列一次。

![六个模型的真实周期分布、队列重叠和四种互斥的等待原因。](docs/figures/issue/cycles.svg)

<details>
<summary><strong>只改两个依赖位的对照实验，三条队列同时在途 11 拍</strong></summary>

![同一段 15 条指令的定向程序。去掉两次等待后，周期数从 324 减到 300，三路写入中有两路在 C247 同拍获准。](docs/figures/issue/overlap.svg)

[这段定向程序](docs/ISSUE_WRITEBACK.md#experiment)把三个互不依赖的操作排在一起。总周期从 **324 降到 300**，14 个输出字逐位相同。六个模型本身共有 102 拍双队列在途，未观察到三队列同时在途。

</details>

以上记录来自开发分支 **R14 冻结快照**的 VCS/UVM 重放。六份输出转储与原记录逐字节相同，25 个检查点的 448 个数值与定点参考逐位一致。下文给出存储路径和物理实现数据。

## 从 HBM 的 32 个权重到片上的 144 颗宏

**为什么读权重时地址连续，写入时却要相隔 1,024 字节？** 在三时钟域的 VCS 用例中，程序把 32 个 INT8 权重从 HBM 搬到共享 SRAM，再用四条指令写进 WRAM。每次跨过 128 个 64 位字，刚好换一个 bank。TFU 随后能在同一行并行读齐四个字。

[存储与物理实现详解](docs/MEMORY_PHYSICAL.md) · [11 页图册](docs/figures/memory/memory.pdf) · [4 张可编辑架构图](docs/figures/memory/memory.drawio) · [验证体系](#从跨时钟请求到门级验证) · [运行 main 示例](#先运行一次)

> **开发分支实测。** 存储接口可对照[公开版本 `70f711c`](https://github.com/docluka77/cambricon-mlu-arch/tree/70f711c300210c177a104e925f57156d987294d9)。R14 是后续回归快照，B 系列为独立物理实验。这里只发布文档与图稿。下文区分默认 RTL、缩减深度的综合配置，以及各阶段工具的估计值。

![每个 IPU 的 I/O DMA 和 Move DMA 共用本地存储端口，四核经 MPU 访问共享 SRAM，并经 SoC 桥接外部 HBM。](docs/figures/memory/hierarchy.svg)

**一个四核簇的默认数据容量为 80 KiB。** 每核有 8 KiB NRAM 和两组各 4 KiB 的 WRAM，四核共享 16 KiB SRAM。I/O DMA 处理涉及 GDRAM 的指令，Move DMA 负责片内搬运。外部 HBM 不计入片上容量。

<details>
<summary>展开三种 bank 地址、MPU 广播和 MFU 的六种搬运模式</summary>

![NRAM 用行号低位异或，WRAM 和共享 SRAM 用高位选 bank。一次广播读取四个 64 位字并写到两种本地存储。](docs/figures/memory/banks.svg)

[广播例子](docs/MEMORY_PHYSICAL.md#banks)从共享 SRAM 的 bank 4–7 读同一行，NRAM 的四个目标 bank 依次是 5、4、7、6。WRAM 的非活动组同时接收最低的 64 位。

![DMA 空闲、发读、等响应、发写四态控制，以及读写行距不同的二维拷贝。](docs/figures/memory/dma.svg)

[MFU 的地址生成](docs/MEMORY_PHYSICAL.md#dma)逐项列出一维、二维、Gather、Scatter、转置与位图解压。二维例子的源行距为 40 字节，目的行距为 32 字节。

</details>

### 9 条搬运指令如何供给 TFU 和 VFU

![16 条指令中 9 条属于 DMA。4 条片内命令把共享 SRAM 的 4 个连续字放入 WRAM 的 4 个 bank，点积写回 HBM 的 0x400。](docs/figures/memory/trace.svg)

[逐条对照指令与 VCS 输出](docs/MEMORY_PHYSICAL.md#trace)，9 条 DMA 指令共搬运 **19 个 64 位字**，其中 12 个从外存读出，4 个在片内转移，3 个写回外存。32 次乘加得到 `32 × 5 × 6 = 960`，另外两次写回保存向量和 `11, 22, …, 88`。

<details>
<summary>展开 MFU 独立模块的真实详细布线、寄生提取和三角时序</summary>

![从 routed DEF 提取的 49,359 条 MFU 信号线段。SS、TT、FF 的折算频率为 495、652、795 MHz。](docs/figures/memory/mfu.svg)

[独立 MFU](docs/MEMORY_PHYSICAL.md#mfu)最终详细布线 DRC 为 0，SPEF 为 8.66 MB。TT 在 667 ps 约束下的建立裕量为 −866.09 ps，折算约 652 MHz。

</details>

### 从独立 IPU 到整片宏布局

![B139 的整片 144 颗宏分六行放置，独立 IPU 的 32 颗宏分上下两排放置。实心与空心分别标出每个 bank 的高低半字。](docs/figures/memory/floorplan.svg)

**每个 bank 用两颗宏存放一个 72 位 ECC 码字。** 四颗 IPU 各有 32 颗宏，MPU 的共享 SRAM 另有 16 颗。整片重新排布全部 144 颗宏，占映射面积的 **71.1%**。这次综合把每个 bank 的寻址深度缩到 16 行，不能从宏数量反推默认数据容量。

<details>
<summary>展开整片电源网、IPU 放置、时钟树与全局布线的面积、时序及功耗</summary>

![同一 36 微米方窗内的 VDD 和 VSS 走线，以及 IPU 与整片电源网的线段、过孔和连通性统计。](docs/figures/memory/grid.svg)

[电源网检查](docs/MEMORY_PHYSICAL.md#grid)中，两个层级的 VDD 和 VSS 各自只有一个连通分量，未发现单侧或孤立过孔。压降与电迁移仍待验证。

![IPU 和整片的宏与标准单元面积组成，以及 1500 ps 约束下 IPU 的三个物理实现阶段。](docs/figures/memory/stages.svg)

[同一版 IPU 的 TT 对照](docs/MEMORY_PHYSICAL.md#ppa)保留了负裕量。全局布线后工具报告面积 162,943 µm²，建立裕量 −3,331.713 ps，无向量功耗估计 2.014478 W。

</details>

### IPU 信号线集中在哪里

![Z3 版 IPU 以 10 微米网格投影 374,655 条网络的全局走线，并列出 M1 至 M9 的资源占用。](docs/figures/memory/route.svg)

**深色表示网格内的线更长。** 此次 IPU 全局布线的九层溢出均为 0，TT 建立裕量仍为 −3,118.7603 ps。整片 B139 的结果止于宏布局与电源网，尚无该版整片详细布线或提取后时序。

<details>
<summary>展开同一坐标下的时钟网、复位网和 SS 下的 WRAM 到 TFU 关键路径</summary>

![Z3 同一 IPU 版图上的 1,462 条时钟网和 2,114 条复位网。](docs/figures/memory/trees.svg)

![三角复位与功能裕量，以及 SS 从 WRAM 双缓冲选择到 TFU 寄存器的逐段延迟。](docs/figures/memory/timing.svg)

[关键路径拆解](docs/MEMORY_PHYSICAL.md#timing)显示，SS 数据到达时间为 6.257 ns，其中最后一段通向 TFU 寄存器的逻辑用了 2.652 ns。三角的复位恢复、撤除检查均有正裕量，功能建立与保持仍有违例。

</details>

## 从跨时钟请求到门级验证

**点积应该等于 960。如果把期望值改成 777，验证环境能发现吗？** 在三时钟域 SoC 上，两组带背压的正常用例都返回 960。第三组只改记分板的期望值，UVM 报出一次 `CDC_GEMM` 错误。这个负例检验了记分板能否识别错误答案。

[开发分支实测详解](docs/VERIFICATION.md) · [九页矢量图册](docs/figures/verification/verification.pdf) · [五张可编辑图](docs/figures/verification/verification.drawio) · [四芯片执行](#从-pytorch-到四芯片执行) · [运行 main 示例](#先运行一次)

> 图中数据来自开发分支的[公开版本 `70f711c`](https://github.com/docluka77/cambricon-mlu-arch/tree/70f711c300210c177a104e925f57156d987294d9) 和后续冻结实验。R14 是回归快照，B 系列编号标识独立的实现与验证实验。后续工程代码未合入 `main`。本分支随代码发布的结果见[验证记录](#验证记录)。

![Host 经两条异步 FIFO 连接 Core，Core 再经两条异步 FIFO 访问 HBM。三域独立释放复位，扫描复位旁路与时钟门控各有控制信号。](docs/figures/verification/cdc.svg)

**时钟与复位。** Host / Core / HBM 周期从 3.7 / 1.0 / 2.3 ns 换到 1.1 / 4.3 / 1.7 ns，两次都完成 12 读、3 写和 32 次 MAC，GDRAM 请求丢弃计数均为 0。六位状态逐位同步，队列负责需要保序的数据。

<details>
<summary>展开 FIFO 指针与复位证明，以及 17 套 VCS 的 66 个用例</summary>

![异步 FIFO 的两个 Gray 指针分别跨入对侧时钟域。共享复位和本地释放两种模型的安全检查深度分别是 16 与 28 步。](docs/figures/verification/fifo.svg)

[CDC 逐步核对](docs/VERIFICATION.md#cdc)用 8 位、深度 4 的缩小实例检查队列顺序。独立释放复位时，求解器在第 23 步找到了清空后再次读出的轨迹。

![17 套 VCS 回归的 54 个正常通过用例和 12 个预期失败用例，右侧为三组 CDC 种子。](docs/figures/verification/regression.svg)

每格代表一个用例。两种工艺的硬 SRAM 宏仿真和[模型回归](docs/MODEL_EXECUTION.md)另计。

</details>

### 断电时哪些输出需要隔离

**四核待机时，需要检查的跨域连接比深睡时多。** 待机时 MPU 仍有电，四颗 IPU 到 MPU 的 2,440 对驱动与负载需要检查。进入深睡，MPU 也掉电，这一组不再满足“源关、目的开”的条件。

![UPF 七域五态供电表。待机有 3,375 对连接源关而目的开，深睡有 1,251 对。两次 DC 检查均留下隔离与保持映射缺口。](docs/figures/verification/power.svg)

[UPF 2.1 结构审计](docs/VERIFICATION.md#power)通过。DC 的两次多电压检查仍报出 **3,691 对未隔离连接、2,884 个未映射保持位**。独立 ICU 扫描壳的 TestMAX 卡死故障测试覆盖率为 **99.91%**，全芯片扫描覆盖率尚未测定。

<details>
<summary>展开 DFT 扫描链、926 个向量的串行回放与 SRAM 的 8 × 72 校验矩阵</summary>

![721 个 ICU 位和 2 个复位同步器构成 723 级扫描链。每种模式回放 672,076 周期。](docs/figures/verification/scan.svg)

[扫描链逐位核对](docs/VERIFICATION.md#scan)把保持目标对应到链位置，区分未入链的门控锁存器。每种模式独立回放 669,498 个卸载位和 202,794 个输出位。

![RTL 中的 Hsiao 列、八条五级异或树和后台巡检状态转换。仅单错触发纠正写回。](docs/figures/verification/ecc.svg)

[ECC 矩阵复算](docs/VERIFICATION.md#ecc)覆盖 72 个单错位置和 2,556 种双错组合。ASAP7 与 IHP SG13G2 的宏模型另经 VCS 验证读写、单错纠正、双错检测与 March C− 自测。

</details>

### 从真实布线看 ECC 改动

![从三份 OpenROAD DEF 重绘的信号走线。左为独立双时钟 FIFO，中、右为相同比例的旧版和新版双宏 SRAM。](docs/figures/verification/routes.svg)

**ASAP7 模块级布线。** 三份 DEF 共提取 107,410 条非零信号线段，最终详细布线 DRC 均为 0。五级异或树与分拍巡检等改动使 SRAM 的 TT 估频从 **377 升至 775 MHz**，过孔减少 **35.0%**。同一时钟约束下，TT 功耗估计从 10.6 增至 20.4 mW。

<details>
<summary>展开 FIFO 与两版 SRAM 的 SS、TT、FF 时序和功耗对照</summary>

![按 667 ps 约束和布线后建立裕量折算频率。FIFO 的 TT 估频为 1,192 MHz，优化后 SRAM 为 775 MHz。](docs/figures/verification/corners.svg)

[原始裕量与换算方法](docs/VERIFICATION.md#physical)列出九组建立与保持裕量。三版设计在 667 ps 下均有建立违例，图中频率由裕量折算。

</details>

### 属性证明与门级等价

![R14 的 39 项核心 SBY 任务按模块分布。16 个模块的 Formality 比对用三份严格重验报告替换原结果，合计 30,582 对。](docs/figures/verification/equivalence.svg)

[Formality 逐模块核算](docs/VERIFICATION.md#equivalence)显示，同一批网表的三份严格复查报告增加 38 对常量与 148 对此前未读的状态。16 个模块共通过 **30,582 对**。另有 100 个未配对参考位和 152 个仅参考侧存在的未读对象，均未计入。

## 从 PyTorch 到四芯片执行

**如果在 Transformer 运行时反复切断链路，四颗芯片还会得到相同的结果吗？** 开发分支的单层实验中，注入故障后多用了 312 个周期（+2.69%）。四颗芯片各自的 GDRAM 转储与正常运行逐字节一致。后续两层自回归实验的 **32 组配对**也全部一致。

[完整实验与逐项数据](docs/MODEL_EXECUTION.md) · [九页 PDF](docs/figures/models/execution.pdf) · [五张可编辑架构图](docs/figures/models/execution.drawio) · [运行 main 示例](#先运行一次)

> **开发分支实测**　[公开提交 `70f711c`](https://github.com/docluka77/cambricon-mlu-arch/tree/70f711c300210c177a104e925f57156d987294d9) 的 8 次运行包括 6 个单芯片程序，以及同一四芯片 Transformer 的正常和注故障两次运行。后文单列的两层 Decoder 来自尚未合入的开发快照。两组都使用 VCS RTL 仿真。

### 两条编译路径

![FX 前端跟踪 PyTorch 模块，融合算子并完成量化与分配。图中展开了门控前馈网络的两条分支及第 48 号指令。](docs/figures/models/fx.svg)

**单芯片 · `torch.fx`。** [FX 前端](https://github.com/docluka77/cambricon-mlu-arch/blob/70f711c300210c177a104e925f57156d987294d9/compiler/mlu_fx_frontend.py) 将 SwiGLU 前馈网络的 7 个 FX 节点降为 5 个中间表示节点，生成 68 条指令。两路投影都就绪后，编译器在 `mul` 处发射融合算子。图中可按 PC 48 的地址追到 NRAM 的第 9、11 和 13 行。

<details>
<summary>展开查看 6 个单芯片模型的周期、检查点和 FX 输出分数</summary>

![六项单芯片运行的周期与输出检查数量。残差 MLP、卷积池化和 SwiGLU 的八维输出分别与 FP32 对照。](docs/figures/models/single.svg)

三个 FX 样例的输出余弦相似度分别为 0.99999、0.99994 和 0.99969。六个程序共核对 448 个定点通道。

</details>

![四个 rank 各处理一个宽度为 8 的注意力头。输出投影和 FFN 下投影各触发一次 128 元素的 AllReduce。](docs/figures/models/transformer.svg)

**四芯片 · 单层 Transformer。** [专用编译器](https://github.com/docluka77/cambricon-mlu-arch/blob/70f711c300210c177a104e925f57156d987294d9/compiler/mlu_transformer_compiler.py) 将 4 个 token、32 个通道分到 4 个 rank。各 rank 执行 1,049 条指令，分别在 PC 537 和 887 归约注意力输出和前馈网络的部分和。每次运行核对 4 × 800 个通道。加上单芯片程序，共 **6,848 / 6,848 个通道与定点参考逐位一致**。

<details>
<summary>展开查看 RTL 实际算出的四个注意力矩阵和 4 × 32 最终输出</summary>

![从 GDRAM 解出的四组注意力概率各不相同。归约和残差计算结束时，四颗芯片得到相同的最终张量。](docs/figures/models/tensors.svg)

热图直接使用 GDRAM 的 Q8.8 整数。第一个 rank 的首行有效值为 87、58、46、62，另外四个填充通道均为零。

</details>

### CNCL AllReduce 与 PCS 恢复

![四个 rank 经三轮 ReduceScatter 和三轮 AllGather 处理八个元素。橙色通路跟踪第一个分块。](docs/figures/models/ring.svg)

**沿第一个通道走一圈。** 从权重和 RTL 中间值重算的四个局部贡献按环序相加，得到 `−64 + 34 − 11 + 51 = 10`。随后三轮把 10 分发到所有 rank。两次归约共交付 **1,536 个有效 flit**，与 [RTL 计数器](https://github.com/docluka77/cambricon-mlu-arch/blob/70f711c300210c177a104e925f57156d987294d9/rtl/mlu_programmable_soc.sv) 一致。

![链路用五位物理序号和四位逻辑序号处理重放。确认丢失后发生局部复位时，接收端吸收重复分组，避免再次累加。](docs/figures/models/recovery.svg)

**确认丢失时怎样避免重复相加？** [可靠链路](https://github.com/docluka77/cambricon-mlu-arch/blob/70f711c300210c177a104e925f57156d987294d9/rtl/mlu_reliable_pcs_link.sv) 在 PCS 局部复位时保留发送窗口和接收端期望的逻辑序号。重放帧可以有新的物理序号，接收端只把首次按序到达且有空间接收的数据交给归约器。

![每 47 拍安排翻转、反馈丢失、断链与局部复位。正常运行 11,607 周期，故障运行 11,919 周期。](docs/figures/models/faults.svg)

**故障注入实测。** 两次运行各完成 71,680 次 MAC。故障运行记录 6 次有效传输上的翻转注入、70 次重传和 769 个链路复位指示。复位计数合并了外部请求与看门狗重同步。[查看注入时刻、计数口径与转储校验](docs/MODEL_EXECUTION.md#recovery)

### 两层自回归 Decoder · 未合入快照

![两个因果层跨四个 rank 执行，缓存跨步保留。主机读回分数、选择下一个 ID，并在第 4 步前切换指令页。](docs/figures/models/decoder.svg)

**C77 编译镜像 · C79 四芯片运行 · C86 配对复核。** 后续 FX 前端校验两层因果图。主机每步读取 32 个分数，选择 ID，再反馈对应嵌入。8 个种子、4 种配置各跑正常和注故障两次。两种模式的 **883,712 个 GDRAM 字、128 个生成 ID** 均逐项相同。

<details>
<summary>展开查看 32 组配对，以及定点生成与独立 FP32 生成出现分歧的种子</summary>

![四组配置的故障配对结果均为 8/8，与独立 FP32 生成序列完全一致的数量依次为 6、6、4、7。](docs/figures/models/paired.svg)

种子 4911 的组合配置中，正常和注故障的 RTL 均生成 `0, 22, 1, 21`，独立 FP32 生成 `0, 22, 12, 12`。传输恢复和数值精度分别评估。[逐组对照与适用范围](docs/MODEL_EXECUTION.md#decoder)

</details>

## Phase 4A · 开发分支实测

**TFU 和 VFU 在 1 GHz 下通过了 SS、TT、FF 三个单元角的布线后时序检查。** 最紧的建立时间出现在 SS，两个模块分别余 **3.846 ps** 和 **5.557 ps**。保持时间最紧的是 FF 下的 TFU，仅余 **1.302 ps**。

> 这组 ASAP7 结果来自开发分支 `…/oam-flow-control` 基于 [`70f711c`](https://github.com/docluka77/cambricon-mlu-arch/tree/70f711c300210c177a104e925f57156d987294d9) 的未合入工作树。公开基点用于对照。这份快照的 RTL 改动尚未合入 `main`，本文仅报告两个独立模块的结果。

[实测报告与数据表](docs/PHASE4A.md) · [八页图册 PDF](docs/figures/phase4a/phase4a.pdf) · [可编辑流水线图](docs/figures/phase4a/pipelines.drawio) · [运行 main 参考模型](#先运行一次)

![从最终 DEF 提取的 TFU 和 VFU 信号及时钟布线。两图各有 20 微米标尺，蓝、青、金色区分三组金属层。](docs/figures/phase4a/routed.png)

**布线全景。** 左右图分别来自 TFU A396 和 VFU A399 的详细布线。两图使用独立标尺。图中加粗了走线中心线，省略供电网、引脚与通孔形状。下方的线长和通孔数来自对应设计。

<details>
<summary>展开查看两块的单元布局和 14 × 14 µm 局部走线</summary>

![TFU 实例布局和右侧局部布线，红色标记 325 个新增缓冲器。](docs/figures/phase4a/tfu-layout.png)

![VFU 实例布局和右侧局部布线，红色标记 1,003 个新增缓冲器。](docs/figures/phase4a/vfu-layout.png)

左图白框对应右图窗口。红色标记放大了新增缓冲器的位置，面积统计按实际单元计算。

</details>

### 两条计算通路怎样拆分

![TFU 三级乘累加与两级共享量化器。8 个累加值依次进入 Q1，Q2 在第 2 至 9 拍写出结果。](docs/figures/phase4a/tfu.svg)

**TFU。** 三级乘累加排空后，`QUANT_MM` 让 8 路结果轮流使用一个乘法器。第 2 拍处理第 2 个输入的同时写出第 1 个字节，第 9 拍写出最后一个字节。这是共享量化器的时间开销。

![VFU 七个寄存步骤，重点展示 VREQUANT 如何把 48 位重组、舍入、按字节粗移和剩余位细移分开。](docs/figures/phase4a/vfu.svg)

**VFU。** `VREQUANT` 在 S2A 拆分乘法，S2B 重组乘积、加入舍入偏置并按整字节右移，S2C 再移剩余位并饱和。七个步骤描述一条指令的执行过程，端口仅在 `IDLE` 接收新指令。

### 三角时序和优化代价

![TFU 和 VFU 在 SS、TT、FF 各角的最小 setup 和 hold 裕量。SS 限制 setup，FF 限制 hold。](docs/figures/phase4a/corners.svg)

**布线后时序。** 每个模块使用一份提取的 SPEF 切换三个单元库角。时钟与信号缓冲修复后，SS 建立时间违规端点从 TFU 的 214 个和 VFU 的 365 个降至 0。[查看最差 400 个端点的分布](docs/PHASE4A.md#timing)

<details>
<summary>展开查看 SS 下建立时间违规端点如何收敛</summary>

![SS 下最差 400 个端点各自按裕量排序，修复后两块曲线均回到零线上方。](docs/figures/phase4a/tail.svg)

红色虚线为修复前，青色实线为修复后。每条曲线单独排序，同一横坐标表示相同名次。

</details>

![上图比较同一 TT 流程下两版 RTL 的频率估计、单元面积和估算功耗。下图给出固定 RTL 的 SS 布线修复前后数据。](docs/figures/phase4a/ppa.svg)

**读图时分两组看。** 上图固定 RVT 库和 TT 条件，时钟树综合后尚未计入线网 RC。TFU、VFU 的单元面积分别减少 **40.6%** 和 **24.9%**，估算功耗分别上升 **7.5%** 和下降 **77.0%**。下图固定 RTL，比较混合阈值库下提取寄生后的物理修复。两组均使用默认翻转活动。[对照条件与逐角数据](docs/PHASE4A.md#ppa)

## 先运行一次

在仓库根目录运行以下命令。参考模型需要 Python 3 和 NumPy，无需商业仿真器。

```bash
make golden
```

预期看到 `Verified all 25 BANG ISA opcodes`。测试会重写 [golden_vectors.json](arch_model/vectors/golden_vectors.json)，同时检查指令打包、CRC-16 和 SECDED 双比特错误的 2,556 种组合。[测试入口](arch_model/test_cambricon_golden.py) 保留了历史函数名，实际数量取自枚举。

想直接检验图 4 的访存规律，可以向 [Python 模型](arch_model/cambricon_mlu_golden.py) 传入间隔 64 字节的地址。

```bash
python3 - <<'PY'
from arch_model.cambricon_mlu_golden import CambriconMluGoldenModel as MLU

print([MLU.nram_bank_index(64 * i) for i in range(8)])
print([MLU.nram_bank_index(addr) for addr in (0, 72)])
PY
```

第一行输出 `[0, 1, 2, 3, 4, 5, 6, 7]`，八次请求分散到不同 bank。第二行输出 `[0, 0]`，说明行号异或仍可能发生冲突。

## 沿着 RTL 读架构

| 问题 | 图解 | 实现入口 |
|---|---|---|
| 哪些资源由四颗核共享？ | [图 1 · MTP 与 MPU](docs/ARCHITECTURE.md#cluster) | [簇互连](rtl/mlu_mtp_cluster.sv) · [共享 SRAM](rtl/mlu_mpu_shared_sram.sv) |
| 有空闲槽，为何还在等 DMA？ | [图 2 · 依赖与发射](docs/ARCHITECTURE.md#issue) | [指令格式](rtl/mlu_pkg.sv) · [ICU 记分牌](rtl/mlu_bang_icu.sv) |
| 稀疏乘加如何写回 256 位？ | [图 3 · TFU 数据通路](docs/ARCHITECTURE.md#tensor) | [张量计算](rtl/mlu_tfu_fractal_mac.sv) · [向量与特殊函数](rtl/mlu_vfu_sfu_pipe.sv) |
| 如何从字地址推导 bank 编号？ | [图 4 · NRAM 映射](docs/ARCHITECTURE.md#memory) | [NRAM](rtl/mlu_nram_banked_scratchpad.sv) · [WRAM](rtl/mlu_wram_weight_buffer.sv) · [ECC](sram_ip/mlu_sram_secded_ecc.sv) |
| 归约和链路重放怎样互相影响？ | [图 5 · 四路归约](docs/ARCHITECTURE.md#collective) | [四路节点](rtl/mlu_4chip_oam_node.sv) · [PCS](rtl/mlu_c2c_serdes_pcs.sv) |
| 如何编译 PyTorch 模型，怎样跨时钟域？ | [图 6 · 开发分支](docs/ARCHITECTURE.md#development) | [FX 前端](https://github.com/docluka77/cambricon-mlu-arch/blob/70f711c300210c177a104e925f57156d987294d9/compiler/mlu_fx_frontend.py) · [三时钟域 SoC](https://github.com/docluka77/cambricon-mlu-arch/blob/70f711c300210c177a104e925f57156d987294d9/rtl/mlu_multidomain_soc_top.sv) |

## 用四个数理解 AllReduce

![输入 1、2、4、8。环形归约三步得到 15，蝶形归约两步得到 15。下方独立展示单播与 NACK 重放。](docs/figures/collective.svg)

**图 5　同一组输入的两种归约顺序。** 看第 0 行。环形模式依次加上 8、4、2，蝶形模式先算出 3，再加上另一组的 12。图中的步数只统计状态机推进。链路报错或重放会暂停推进，单播 flit 和归约累加器有各自的数据通路。[查看状态更新与测试](docs/ARCHITECTURE.md#collective)

## 验证记录

以下数字来自 `main` 随代码发布的[审计摘要](results/master_audit_summary.json)。每一行对应不同的检查对象。

| 检查对象 | 仓库记录 | 如何解读 |
|---|---|---|
| RTL 与 UVM | 18 个 lint 顶层，10 套 UVM | [覆盖报告](results/COVERAGE_CLOSURE_REPORT.md) 中去重后的可执行行命中 463 / 470，功能覆盖命中 150 / 150 个 bin |
| 属性与变异测试 | 10 组属性检查，20 / 20 个注入缺陷被检出 | [存储与控制](formal/STAGE9_FORMAL_SUMMARY.md) · [计算与互连](formal/STAGE10_FORMAL_SUMMARY.md) · [变异记录](formal/mutation_testing/MUTATION_REPORT.md)。各证明的边界与假设不同 |
| 网表与 RTL | [12 个模块的等价检查](formal/STAGE15_GATE_EQUIV_SUMMARY.md) | [另有 8 个模块做动态门级仿真](docs/GLS_ASAP7_NETLIST_VERIFICATION.md)，5,000 周期内 39,695 次端口比对，0 次不一致 |
| 综合与估算 | [ASAP7 RVT 和 SKY130 HD](synth/PPA_SUMMARY.md) | 归档综合采用缩减的 SRAM 深度。面积与频率只适用于该配置，不能外推整片实测性能 |

安装 Verilator 后可运行 `make lint`。其余入口见 [Makefile](Makefile) 和[复现实验说明](docs/ARCHITECTURE.md#verification)。部分历史启动脚本依赖原实验环境，应先核对工具路径、库和测试入口。

## 版本与资料

- **`main`** 收录单簇芯片、独立四路节点、参考模型及验证归档。早期[架构规格](docs/CAMBRICON_MLU590_690_ARCH_SPEC.md)和[性能对照](docs/BENCHMARK_SIMULATION_PARITY_REPORT.md)中包含目标参数与模型估计。实例化规模请查 RTL。
- **[开发分支的公开快照 `70f711c`](https://github.com/docluka77/cambricon-mlu-arch/tree/70f711c300210c177a104e925f57156d987294d9)** 扩展了 FX 编译、AXI、异步 FIFO 与多芯片实验。[模型运行脚本](https://github.com/docluka77/cambricon-mlu-arch/blob/70f711c300210c177a104e925f57156d987294d9/scripts/run_all_models_and_fx_vcs.sh) 和 `make fx-models` 属于这个版本。
- [公开参考资料与插图说明](docs/ARCHITECTURE.md#references) · [前一版主页](https://github.com/docluka77/cambricon-mlu-arch/blob/da2808bcedd3018f58edff1403f7a40e40a571cb/README.md)

## 引用本实现

[引用信息](CITATION.cff)对应本项目的独立实现。引用实验结果时，请注明提交号、工作负载与工艺角。架构资料、仿真单元和工艺库的来源见[第三方声明](THIRD_PARTY_NOTICES.md)。

## 版权与许可

Copyright 2026 docluka77 & Contributors

本项目的原创代码与文档采用 [Apache License 2.0](LICENSE)。引用的论文、厂商资料、第三方插图和外部工具仍受各自条款约束。
