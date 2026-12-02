# INT8 digits classifier

This suite runs a frozen binary 0/1 classifier through the chip's host SRAM and IPU 0 instruction ports. DMA loads activations into NRAM and weights into the shadow WRAM. After the buffer swap the TFU computes an eight-feature signed INT8 dot product plus the bias, and a second DMA makes the signed 32-bit score readable at the host port. A separate three-beat dot product checks row sequencing. Neither test deposits values into private RAM.

The inputs derive from scikit-learn's bundled [UCI Optical Recognition of Handwritten Digits](https://archive.ics.uci.edu/dataset/80/optical+recognition+of+handwritten+digits) data, by E. Alpaydin and C. Kaynak. The original data is licensed under [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/); cases.txt contains derived column features and labels. Column sums from each 8x8 image are clipped to 127. A stratified split (random state 1701) assigns 270 images to training and 90 to evaluation. A binary logistic regression was fitted only on training features divided by 64, using liblinear with the default regularization and an intercept. Coefficients were rescaled so the maximum absolute quantized weight is 100 and rounded to signed integers. The archived inputs and expected integer scores allow replay with only the simulator and Python standard library.

The first line of cases.txt contains the packed weights (feature 0 in the low byte) and signed bias. Further lines contain the original dataset index, packed features, CPU score and label. The CPU score is the signed dot product plus the bias. The decision threshold is zero.

Run from the repository root with VCS configured.

```sh
python3 -B uvm_tb/vcs/run.py digits_int8 --out build/digits_vcs
```

## Host-visible BANG vector instructions

The `chip_vectors_test` cases load two 128-bit operands into four consecutive 64-bit NRAM words at the instruction's byte-addressed `src0_addr`. Operand A occupies the first two words and B the next two. The test issues a single-vector instruction, copies the two result words from `dst_addr` back to shared SRAM, and checks both through the host read port. The destination is prefilled with the complement of the expected value. Separate cases use row-aligned addresses and varying eight-byte bank offsets, including transfers across row boundaries. The 32 instructions cover all seven VFU opcodes, both quantization precisions and a four-block Softmax continuation. A one-bit change in the expected host result qualifies the checker.
