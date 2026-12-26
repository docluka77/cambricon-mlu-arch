# Cambricon MLU590 / MLU690 架构复现

[English](README.en.md) · [架构图解](docs/ARCHITECTURE.md) · [六页图册 PDF](docs/figures/architecture.pdf) · [可编辑图源](docs/figures/architecture.drawio) · [验证记录](results/master_audit_summary.json)

这个项目用 **SystemVerilog 和 Python** 研究寒武纪思元系列可编程 AI 加速器。你可以从一条 128 位指令出发，沿着记分牌、片上存储和计算单元追到写回，也可以用四个输入值逐步复算两种 AllReduce。

![单簇顶层含四颗 IPU 与一颗 MPU。每颗 IPU 通过仲裁器访问全局内存，通过 MPU 访问共享 SRAM。右图放大张量和向量通路。](docs/figures/chip.svg)

**图 1　从芯片到计算核。** 左图是 [芯片顶层](rtl/mlu_chip_top.sv) 的默认实例，右图选取 [IPU](rtl/mlu_ipu_core.sv) 的两条计算通路。橙色向上箭头表示 MPU 广播，右侧橙色双向箭头表示张量读写。方格示意并行结构，实际容量见[存储表](docs/ARCHITECTURE.md#memory)。

> **复现范围**　本项目由社区独立实现。`MLUarch05` 和 `MLUarch06` 是研究目标。下文的指令编码、存储规模与时序行为均以仓库代码为准，尚未验证原厂二进制兼容性、逐周期一致性或商用芯片性能。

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
