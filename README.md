# mac-pro-w5700x-linux

Run the **Apple Radeon Pro W5700X MPX module** at its real clocks under Linux on the
**Mac Pro 7,1 (2019)**.

Out of the box, Linux leaves this card stuck at about **300 MHz**: it computes, but slowly
(about 8 tokens/s generation on a 7B LLM). With this setup the card runs with a 1800 MHz
ceiling and stays stable. On the machine we tested, generation goes from 8 to 42–43 tokens/s
and prompt processing from about 45 to 478 tokens/s.

There are two separate problems, and you need both fixes:

| # | Problem | Fix in this repo |
|---|---|---|
| 1 | Apple's VBIOS turns off the overdrive (clock tuning) capability bits, so the driver offers no way to set clocks. | `vfct_patch`: a tiny kernel module that sets the two bits in the in-memory VBIOS copy at boot, before `amdgpu` reads it. |
| 2 | With memory-clock DPM enabled, the card's power-management firmware (SMU) stops answering the first time the driver moves a table to or from system memory after boot. Every clock change, every sensor read and every table upload then fails or times out. | Kernel parameter `amdgpu.ppfeaturemask=0xfff5fffd`: overdrive on, memory-clock DPM off. |

Problem 2 is the one that took the time to find. Problem 1 is known from
[t2linux/kernel#29](https://github.com/t2linux/kernel/issues/29). The full story of the
investigation is in [docs/INVESTIGATION.md](docs/INVESTIGATION.md).

> **Use at your own risk.** This changes GPU clocks and voltages. The defaults are conservative
> and have been stable on the hardware we tested, but every card is different. This is not
> affiliated with Apple or AMD. MIT licensed, no warranty.

---

## Does this apply to you?

Check all of these:

```bash
lspci -nn | grep -i 7310              # ... Navi 10 [Radeon Pro W5700X] [1002:7310]
cat /sys/bus/pci/devices/*/subsystem_device | grep -x 0x0212   # Apple MPX module
dmesg | grep -E 'ATOM BIOS|Fetched VBIOS'
#   Fetched VBIOS from VFCT
#   ATOM BIOS: 113-D186A2XT-019 ...
```

Symptoms you will typically see before the fix:

- `cat /sys/class/drm/cardN/device/pp_od_clk_voltage` shows only `OD_RANGE:` (empty overdrive).
- After some seconds of uptime, dmesg fills with
  `amdgpu ...: SMU: No response msg_reg: 12 resp_reg: 0` and
  `Failed to export SMU metrics table!`
- `pp_dpm_sclk` returns `Timer expired`, `gpu_metrics` is empty, hwmon sensors fail.
- Uploading a patched `pp_table` fails with `dd: error writing 'pp_table': Timer expired`.

## Tested on

| Item | Version |
|---|---|
| Machine | Mac Pro 7,1 (2019), Xeon W-3245, both MPX bays tested |
| GPU | Radeon Pro W5700X MPX, 1002:7310 / 106b:0212, 16 GB, gfx1010 |
| VBIOS | 113-D186A2XT-019 (2020-02-11) |
| SMU firmware | 42.65.0 |
| OS | Ubuntu 24.04.5 and Ubuntu 26.04.1 |
| Kernels | t2linux `7.3.3-2-t2-noble`, `7.3.8-1-t2-noble`, `7.3.8-1-t2-resolute` |
| Userspace | Mesa RADV (Vulkan), ROCm 10.2 (`amdrocm*-gfx1010`), llama.cpp |

Other distributions should work if they use `initramfs-tools` (Debian family). On dracut or
mkinitcpio systems the module itself works, but you need to load it early in your own initramfs.

---

## Install

### 1. Kernel parameter

Add this to `GRUB_CMDLINE_LINUX_DEFAULT` in `/etc/default/grub`:

```
amdgpu.ppfeaturemask=0xfff5fffd
```

Optional, for long compute jobs (one LLM prompt can exceed the default 2 s compute timeout):

```
amdgpu.lockup_timeout=2000,60000,2000,2000
```

Then:

```bash
sudo update-grub
```

What the mask means: it is the driver default `0xfff7bfff` with these changes:

| Bit | Name | Default | Here | Why |
|---|---|---|---|---|
| `0x4000` | `PP_OVERDRIVE_MASK` | off | **on** | exposes `pp_od_clk_voltage` |
| `0x2` | `PP_MCLK_DPM_MASK` | on | **off** | memory-clock DPM; keeping it on causes the SMU hang |
| `0x20000` | `PP_STUTTER_MODE` | on | **off** | display stutter mode; disabled together with MCLK DPM in our tested mask |

We confirmed that `0xfff7fffd` (MCLK DPM off, stutter mode on) also boots with zero SMU
errors on our card, so `PP_MCLK_DPM_MASK` is the bit that matters. The repo uses
`0xfff5fffd`, which has had the most runtime.

### 2. Install the module, boot hook and apply script

```bash
sudo apt install dkms linux-headers-$(uname -r)   # if not already present
git clone https://github.com/overlordhu/mac-pro-w5700x-linux.git
cd mac-pro-w5700x-linux
sudo ./install.sh check      # pre-flight, changes nothing
sudo ./install.sh install
sudo reboot
```

`install.sh install` does this:

- copies `vfct_patch` to `/usr/src/vfct_patch-1.0` and builds it with **DKMS** for every
  installed kernel that has headers. DKMS rebuilds it automatically for future kernels.
- installs the initramfs hook and an `init-top` script so the module loads **before** `amdgpu`
- installs `/usr/local/sbin/w5700x-od` and the udev rule `99-w5700x-od.rules`, which apply
  the clock ceiling and voltage curve as soon as `amdgpu` binds the card
- installs `/etc/default/w5700x-od` (only if it does not exist yet)
- installs the helper tools `w5700x-status`, `smu-probe` and `smu-trace`
- rebuilds all initramfs images

It does **not** edit GRUB for you. Step 1 stays a deliberate manual step.

### 3. Verify

```bash
sudo w5700x-status
```

Expected:

```
cmdline mask:  amdgpu.ppfeaturemask=0xfff5fffd
vfct_patch:    vfct_patch: OD caps enabled (GFXCLK limits + curve)
SMU errors:    0
last apply:   ... COMMIT OK up=42.50s ceiling 1800 MHz curve 300 750 1400 825 1800 975
--- pp_od_clk_voltage
OD_SCLK:
0: 300Mhz
1: 1800Mhz
OD_VDDC_CURVE:
0: 300MHz 750mV
1: 1400MHz 825mV
2: 1800MHz 975mV
```

Then measure it. In this mode `pp_dpm_sclk` keeps showing 300 MHz and `freq1_input` is
meaningless, so a benchmark is the only reliable check:

```bash
llama-bench -m <model>.gguf -ngl 999 -p 512 -n 128
```

---

## Configuration

`/etc/default/w5700x-od`:

```bash
TOP_MHZ=1800                       # GFX clock ceiling
CURVE="300 750 1400 825 1800 975"  # three "MHz mV" points, ascending
```

Changes apply at the next boot. To experiment live, as root:

```bash
D=/sys/class/drm/card1/device      # your card; see w5700x-status
echo "vc 2 1800 950" > $D/pp_od_clk_voltage
echo c > $D/pp_od_clk_voltage
```

Raise voltage before raising a clock, and lower the clock before lowering voltage.
The default curve is deliberately conservative.

## Getting out of trouble

- **One boot without it:** press `e` in the GRUB menu and add `w5700x_od=off` to the `linux`
  line. Both the `vfct_patch` loader and the apply script skip that boot.
  `boot/grub-escape-entry.example` shows a permanent menu entry for the same thing, usable
  with `grub-reboot`.
- **Remove everything:** `sudo ./install.sh uninstall`, then remove the
  `amdgpu.ppfeaturemask` parameter and run `update-grub`.
- Do not run LACT, CoreCtrl or similar tools at the same time; they write the same
  overdrive interface.

## Tools

| Tool | What it does |
|---|---|
| `w5700x-status` | One-screen health check: mask, module, SMU errors, last apply, OD state, power and temperatures. |
| `smu-probe [s]` | Read-only. Polls plain SMU messages (`pp_features`) and SMU table transfers (`gpu_metrics`) and reports the first failure. Shows whether your card has problem 2. |
| `smu-trace [s]` | Logs every message `amdgpu` sends to the SMU, with the kernel stack (kprobe). This is how we found which messages fail. |

## Benchmarks

Qwen2.5-7B-Instruct Q4_K_M, llama.cpp `llama-bench -ngl 999 -p 512 -n 128`, Ubuntu 26.04.1,
kernel 7.3.8-1-t2-resolute:

| Configuration | pp512 (t/s) | tg128 (t/s) |
|---|---|---|
| Stock (300 MHz, SMU hung) | ~45 | 8.0 |
| This repo, Vulkan (RADV) | 478 | 42.5 |
| This repo, ROCm 10.2 (HIP) | 228 | 40.5 |

Long generations (1500 tokens) held 39–40 t/s. Peak board power was about 126 W, with a
junction temperature of 57 °C or less.

## Known limitations

- Memory clock DPM is off, so the memory clock does not scale down at idle. Idle board power
  on our card was about 24 W.
- `pp_dpm_sclk` and `hwmon` `freq1_input` do not show the real GFX clock in this mode.
- Tested on one card in both MPX bays. Reports from other units are welcome via issues.
- No automatic re-apply after a GPU reset. A reboot re-applies.

## Credits

- **EvanMcM** and **Dustin-rpg** in [t2linux/kernel#29](https://github.com/t2linux/kernel/issues/29)
  for identifying the zeroed overdrive caps at powerplay-table offset 194/195 and the
  `pp_table` upload approach.
- The [t2linux](https://t2linux.org/) project for kernels and packages for T2 Macs.
- The `amdgpu` / `swsmu` developers.

## License

MIT, Copyright (c) 2026 OneWeb Kft. The kernel module is declared `Dual MIT/GPL` so it loads
into GPL kernels without restrictions. See [LICENSE](LICENSE).

Written up in more depth on the OneWeb knowledge base:
<https://oneweb.hu/en/knowledge-base/mac-pro-w5700x-linux-full-clocks>
