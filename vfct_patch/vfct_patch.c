// SPDX-License-Identifier: MIT OR GPL-2.0
/*
 * vfct_patch - enable the overdrive caps of the Apple Radeon Pro W5700X
 *              (MPX module, PCI 1002:7310, subsystem 106b:0212) at boot.
 *
 * Copyright (c) 2026 OneWeb Kft.
 *
 * On the Mac Pro 7,1 the GPU's VBIOS reaches amdgpu through the ACPI VFCT
 * table (amdgpu_acpi_vfct_bios). Apple's VBIOS (113-D186A2XT-019) ships the
 * smu11 powerplay table with overdrive_table.cap[0] (GFXCLK_LIMITS) and
 * cap[1] (GFXCLK_CURVE) set to 0, so `pp_od_clk_voltage` stays empty and the
 * card cannot be tuned, even with the overdrive bit in amdgpu.ppfeaturemask.
 *
 * This module runs from the initramfs, before amdgpu probes, finds the
 * powerplay table inside the in-memory VFCT copy and sets both caps to 1.
 * amdgpu then reads the patched table at init, the overdrive interface is
 * populated, and no runtime pp_table upload is needed.
 *
 * The module changes nothing persistent: the VFCT copy lives in RAM and is
 * rebuilt by the firmware on every boot. If the table is not found, or the
 * caps are already set, it does nothing.
 */
#include <linux/module.h>
#include <linux/kernel.h>
#include <linux/init.h>
#include <linux/acpi.h>
#include <linux/string.h>

/*
 * First 16 bytes of the W5700X MPX powerplay table: ATOM common header
 * (size 0x068a = 1674, format 12, content 0), table_revision 1, table_size
 * 0x01e2, golden_pp_id 0x08d4, golden_revision 0x3a7f, format_id 0x7d.
 */
static const u8 ppt_needle[16] = {
	0x8a, 0x06, 0x0c, 0x00, 0x01, 0xe2, 0x01, 0xd4,
	0x08, 0x00, 0x00, 0x7f, 0x3a, 0x00, 0x00, 0x7d
};
#define PPT_SIZE 1674
/* Offset of overdrive_table.cap[0] inside the powerplay table. */
#define CAP_OFF 194

static int __init vfct_patch_init(void)
{
	struct acpi_table_header *hdr = NULL;
	u8 *p, *end, *hit = NULL;

	if (ACPI_FAILURE(acpi_get_table("VFCT", 1, &hdr)) || !hdr) {
		pr_info("vfct_patch: no VFCT table, nothing to do\n");
		return -ENODEV;
	}

	end = (u8 *)hdr + hdr->length;
	for (p = (u8 *)hdr + sizeof(*hdr); p + PPT_SIZE <= end; p++) {
		if (memcmp(p, ppt_needle, sizeof(ppt_needle)) == 0) {
			hit = p;
			break;
		}
	}
	if (!hit) {
		pr_info("vfct_patch: W5700X MPX powerplay table not found in VFCT\n");
		acpi_put_table(hdr);
		return -ENODEV;
	}

	pr_info("vfct_patch: pptable at VFCT offset %td, caps bytes %02x %02x\n",
		hit - (u8 *)hdr, hit[CAP_OFF], hit[CAP_OFF + 1]);

	if (hit[CAP_OFF] || hit[CAP_OFF + 1]) {
		pr_info("vfct_patch: caps already set, nothing to do\n");
	} else {
		hit[CAP_OFF] = 0x01;
		hit[CAP_OFF + 1] = 0x01;
		pr_info("vfct_patch: OD caps enabled (GFXCLK limits + curve)\n");
	}

	acpi_put_table(hdr);
	return 0;
}

static void __exit vfct_patch_exit(void)
{
}

module_init(vfct_patch_init);
module_exit(vfct_patch_exit);

MODULE_AUTHOR("OneWeb Kft.");
MODULE_DESCRIPTION("Enable Apple W5700X MPX overdrive caps in the ACPI VFCT powerplay table");
MODULE_LICENSE("Dual MIT/GPL");
MODULE_VERSION("1.0");
