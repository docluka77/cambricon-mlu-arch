# 第三方资料与版权说明 / Third-party notices

## 架构与图表

[公开资料与插图说明](docs/ARCHITECTURE.md#references)列出了寒武纪 BANG C 开发资料、公开架构资料与图示依据。[文献与专利核查记录](docs/LITERATURE_PATENT_BENCHMARK_AUDIT.md)记录了研究采用的公开证据。厂商文档、产品名称、原图及专利权归各自权利人。

本仓库的指令编码、RTL 和实验数据描述独立研究实现。引用实验结果时，请注明提交版本、测试配置与使用的工艺库。厂商芯片的规格应引用原始资料。

## 单元库及工具

- [ASAP7 门级仿真模型](uvm_tb/gls_asap7_sim/asap7_cells_sim.v)包含生成的单元行为描述。[形式验证用 DFF](formal/asap7_ff_noninv.v)及[门级仿真报告](docs/GLS_ASAP7_NETLIST_VERIFICATION.md)说明了相关验证范围。
- [SKY130 HD](https://github.com/google/skywater-pdk-libs-sky130_fd_sc_hd) 映射网表引用相应库的单元。单元定义、模型和工艺视图请按实际使用版本的上游许可处理。
- Yosys、Verilator、OpenROAD、UVM 及商业 EDA 工具由各自项目或厂商提供。使用脚本、报告或网表不授予外部工具、工艺库或厂商 IP 的许可。

The [Apache-2.0 license](LICENSE) covers the project's original work. Vendor
references, third-party figures, external libraries and tool installations
retain their own terms. The generated simulation models use ASAP7 cell
definitions. The notices below document the upstream platform and cell
library. Match any additional views to their actual distribution.

## ASAP7 upstream notices

The following BSD notices are reproduced for the ASAP7 platform and 7.5-track cell library. They apply to the corresponding upstream materials.

### [asap7](https://github.com/The-OpenROAD-Project/asap7/blob/main/LICENSE)

```text
BSD 3-Clause License

Copyright 2020 Lawrence T. Clark, Vinay Vashishtha, or Arizona State
University

Redistribution and use in source and binary forms, with or without
modification, are permitted provided that the following conditions are met:

1. Redistributions of source code must retain the above copyright notice,
this list of conditions and the following disclaimer.

2. Redistributions in binary form must reproduce the above copyright
notice, this list of conditions and the following disclaimer in the
documentation and/or other materials provided with the distribution.

3. Neither the name of the copyright holder nor the names of its
contributors may be used to endorse or promote products derived from this
software without specific prior written permission.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS"
AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE
ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE
LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR
CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF
SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS
INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN
CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE)
ARISING IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE
POSSIBILITY OF SUCH DAMAGE.
```

### [asap7sc7p5t_28](https://github.com/The-OpenROAD-Project/asap7sc7p5t_28/blob/main/LICENSE)

```text
BSD 3-Clause License

Copyright 2022 Lawrence T. Clark, Vinay Vashishtha, or Arizona State
University

Redistribution and use in source and binary forms, with or without
modification, are permitted provided that the following conditions are met:

1. Redistributions of source code must retain the above copyright notice,
this list of conditions and the following disclaimer.

2. Redistributions in binary form must reproduce the above copyright
notice, this list of conditions and the following disclaimer in the
documentation and/or other materials provided with the distribution.

3. Neither the name of the copyright holder nor the names of its
contributors may be used to endorse or promote products derived from this
software without specific prior written permission.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS"
AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE
ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE
LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR
CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF
SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS
INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN
CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE)
ARISING IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE
POSSIBILITY OF SUCH DAMAGE.
```
