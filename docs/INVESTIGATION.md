# How the W5700X SMU hang was found

A condensed log of the investigation behind this repository: what was tried, what each test
showed, and which assumptions turned out to be wrong. The long-form write-up is on the OneWeb
knowledge base: <https://oneweb.hu/en/knowledge-base/mac-pro-w5700x-linux-full-clocks>.

## Starting point

- Mac Pro 7,1, Ubuntu 24.04, t2linux kernel `7.3.3-2-t2-noble`, Radeon Pro W5700X MPX.
- The card computes (Vulkan/RADV and ROCm see gfx1010 with 40 CUs), but Qwen2.5-7B Q4 generates
  at **8.0 t/s**. `pp_dpm_sclk` shows 300 MHz.

## Step 1 - empty overdrive table (known issue)

`pp_od_clk_voltage` shows only `OD_RANGE:` even with the overdrive bit (`0x4000`) set in
`amdgpu.ppfeaturemask`. Dumping `pp_table` (1674 bytes) shows `overdrive_table.cap[0]` and
`cap[1]` at offsets 194/195 are `00 00`. The ranges are present (GFXCLK 300-2300 MHz,
750-1200 mV), but the capability bits are off. This matches t2linux/kernel#29.

## Step 2 - the documented fix fails

Writing a copy of the table with `01 01` at 194/195 to `pp_table`:

```
dd: error writing '/sys/class/drm/card1/device/pp_table': Timer expired
```

followed by `SMU: No response msg_reg: 13` in dmesg. The same failure occurred on every boot,
warm or cold (30 s unplugged), and with many kernel parameter combinations
(`pcie_ports=compat`, `pcie_aspm=off`, `iommu=pt`, `amdgpu.baco=0`, `lockup_timeout`). It
happened on kernels 6.8 and 7.3.3, and even when the upload was fired 39 s after boot,
within milliseconds of the interface appearing.

## Step 3 - patch the table before the driver reads it

On this machine `amdgpu` takes the VBIOS from the ACPI **VFCT** table. An ACPI table override
from the initrd does not work for VFCT (`ACPI OVERRIDE: Unknown signature`), so we wrote
`vfct_patch.ko`. It loads from the initramfs, finds the powerplay table in the in-memory VFCT
copy (at VFCT offset 52108 on our unit) and sets the two bytes. Result: the overdrive interface
is populated at init (`OD_RANGE: SCLK 300-2300MHz`) and no table upload is needed.

The `s`/`vc` writes are accepted, but the commit (`echo c`) still fails with `EINVAL` after
3.3 s, and the SMU stops responding from then on.

## Step 4 - false lead: "defective card"

At this point it looked like a per-unit SMU defect, because someone else reported success
with the same kernel, VBIOS and SMU firmware. Moving the MPX module to the other bay changed
nothing. **This conclusion was wrong**, as step 5 showed.

## Step 5 - clean baseline

We booted once with nothing of ours active (`w5700x_od=off`: no module, no writes). The SMU
initializes fine (`SMU is initialized successfully!` at 37.8 s). Then, **with no overdrive
involved at all**, the first metrics read fails:

```
[65.130190] amdgpu 0000:13:00.0: SMU: No response msg_reg: 12 resp_reg: 0
[65.130208] amdgpu 0000:13:00.0: Failed to export SMU metrics table!
```

The overdrive commit had never been the cause. It was simply the first thing to talk to the
SMU after init.

## Step 6 - trace the SMU messages

A kprobe on `smu_cmn_send_smc_msg_with_param` (see `tools/smu-trace`) together with the
message table in `smu_v11_0_ppsmc.h` identifies the two failing messages:

| msg | Meaning |
|---|---|
| `0x12` | `PPSMC_MSG_TransferTableSmu2Dram`: SMU copies a table (metrics) into system memory |
| `0x13` | `PPSMC_MSG_TransferTableDram2Smu`: SMU reads a table (overdrive, pp_table) from system memory |

A read-only probe (`tools/smu-probe`) showed that **plain** messages, such as reading the
enabled-feature mask via `pp_features`, keep working. The first **table transfer** after init
hangs: the probe ran 39.3-42.4 s fine, and the first transfer failed at 42.6 s.

## Step 7 - bisect the power features

One-shot boots via `grub-reboot`, each with exactly one change:

| Change | Result |
|---|---|
| deep sleep + ULV off (`0xfff5fef7`) | still hangs at 42.6 s |
| `iommu=pt intel_iommu=on pcie_ports=compat` | still hangs at 42.6 s |
| **memory-clock DPM off (`0xfff5fffd`)** | **0 SMU errors**, metrics OK, `DPM_UCLK disabled` |
| memory-clock DPM off, stutter mode on (`0xfff7fffd`) | 0 SMU errors (confirms MCLK DPM is the bit) |

With memory-clock DPM off, the overdrive commit succeeds as well (`COMMIT OK` at 39.4 s). The
card then runs at its full clock: 42.9 t/s generation (was 8.0).

Our interpretation, not proven at firmware level: on this board, a memory-clock (UCLK) switch
during the SMU's DMA to system memory leaves the transfer hanging.

## Step 8 - EvanMcM's method works too, once the hang is gone

With `0xfff5fffd` and no `vfct_patch`, the original approach from t2linux/kernel#29 (upload the
patched `pp_table` at runtime, then write `pp_od_clk_voltage`) also succeeds. The upload took
20 ms, with 0 SMU errors and the same benchmark. So the two fixes are interchangeable for
problem 1. Problem 2, the MCLK DPM hang, is what blocked both on our unit. This repo uses
`vfct_patch` because it needs no runtime table upload and no stock-table copy.

## Results

| | pp512 (t/s) | tg128 (t/s) |
|---|---|---|
| before | ~45 | 8.0 |
| after (Vulkan) | 478 | 42.5 |
| after (ROCm 10.2) | 228 | 40.5 |

Long generations held 39-40 t/s, peak power was about 126 W, and the junction temperature
stayed at or below 57 °C. The setup survived an in-place upgrade from Ubuntu 24.04 to 26.04 and
kernel changes (DKMS rebuilds the module).
