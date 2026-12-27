# Cambricon MLU590 / MLU690 架构复现

[English](README.en.md) · [Phase 4A 实测](docs/PHASE4A.md) · [架构图解](docs/ARCHITECTURE.md) · [六页图册 PDF](docs/figures/architecture.pdf) · [可编辑图源](docs/figures/architecture.drawio) · [验证记录](results/master_audit_summary.json)

这个项目用 **SystemVerilog 和 Python** 研究寒武纪思元系列可编程 AI 加速器。你可以从一条 128 位指令出发，沿着记分牌、片上存储和计算单元追到写回，也可以用四个输入值逐步复算两种 AllReduce。

![单簇顶层含四颗 IPU 与一颗 MPU。每颗 IPU 通过仲裁器访问全局内存，通过 MPU 访问共享 SRAM。右图放大张量和向量通路。](docs/figures/chip.svg)

**图 1　从芯片到计算核。** 左图是 [芯片顶层](rtl/mlu_chip_top.sv) 的默认实例，右图选取 [IPU](rtl/mlu_ipu_core.sv) 的两条计算通路。橙色向上箭头表示 MPU 广播，右侧橙色双向箭头表示张量读写。方格示意并行结构，实际容量见[存储表](docs/ARCHITECTURE.md#memory)。

> **复现范围**　本项目由社区独立实现。`MLUarch05` 和 `MLUarch06` 是研究目标。下文的指令编码、存储规模与时序行为均以仓库代码为准，尚未验证原厂二进制兼容性、逐周期一致性或商用芯片性能。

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
- [公开参考资料与插图说明](docs/ARCHITECTURE.md#references) · [前一版主页](https://github.com/docluka77/cambricon-mlu-arch/blob/da2808bcedd3018f58edff1403f7a40e40a571cb/README.md) · [Apache License 2.0](LICENSE)
