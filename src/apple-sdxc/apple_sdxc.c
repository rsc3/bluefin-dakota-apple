// SPDX-License-Identifier: GPL-2.0
/*
 * Apple Internal USB 3.0 SDXC Card Reader (05ac:8406) ACPI Power/Reset Driver
 *
 * On MacBookAir7,2 (and related Broadwell/Haswell Macs), the APPLE Xhci SSDT
 * defines SPWR, SRST, and SPWC under \_SB_.PCI0.XHC1 (controlling the SD card
 * reader on port SSP3 / usb2-port3):
 *   - \_SB_.PCI0.XHC1.SPWR(1)  -> Power ON  (GD44=1 -> SD_PWR_EN pulled HIGH, SDPC++)
 *   - \_SB_.PCI0.XHC1.SPWR(0)  -> Power OFF (GD44=0, GP44=0 -> SD_PWR_EN driven LOW)
 *   - \_SB_.PCI0.XHC1.SRST(1)  -> Assert Reset   (GD24=0, GP24=0 -> SD_RESET_L driven LOW)
 *   - \_SB_.PCI0.XHC1.SRST(0)  -> Deassert Reset (GD24=1 -> SD_RESET_L pulled HIGH to PP3V3_SD)
 *
 * Across S3 suspend/resume, the power rail is turned off and Linux never
 * re-evaluates SPWR(1)/SRST(0), causing usb 2-3 (05ac:8406) to disconnect
 * until a cold reboot.
 */

#include <linux/module.h>
#include <linux/kernel.h>
#include <linux/init.h>
#include <linux/acpi.h>
#include <linux/delay.h>
#include <linux/io.h>
#include <linux/pci.h>
#include <linux/suspend.h>

#define LPT_GPIO_BASE		0x0800
#define LPT_GPIO_CFG0(n)	(LPT_GPIO_BASE + 0x100 + ((n) * 8))
#define LPT_GPIO_CFG1(n)	(LPT_GPIO_BASE + 0x104 + ((n) * 8))

/* Wildcat Point-LP xHCI (8086:9cb1) MMIO offsets from SSDT6 */
#define XHCI_PORTSC_HS(n)	(0x480 + ((n) * 0x10))
#define XHCI_PORTSC_PSC1	0x530
#define XHCI_PORTSC_PSC2	0x540
#define XHCI_PORTSC_PSC3	0x550 /* SSP3 / usb2-port3 (05ac:8406) */
#define XHCI_PORTSC_PSC4	0x560
#define XHCI_MCA1_AX15_REG	0x8070
#define XHCI_MCA1_CLK2_REG	0x80e0

#define PORTSC_CCS		BIT(0)
#define PORTSC_PED		BIT(1)
#define PORTSC_PP		BIT(9)
#define PORTSC_WPR		BIT(31)
#define PORTSC_CHANGE_BITS	0x00fe0000U

static const char * const spwr_paths[] = {
	"\\_SB_.PCI0.XHC1.SPWR",
	"\\_SB_.PCI0.XHC1.RHUB.SSP3.SPWR",
};

static const char * const srst_paths[] = {
	"\\_SB_.PCI0.XHC1.SRST",
	"\\_SB_.PCI0.XHC1.RHUB.SSP3.SRST",
};

static int apple_sdxc_eval_int(const char * const paths[], size_t npaths, u64 val)
{
	acpi_status status = AE_NOT_FOUND;
	union acpi_object arg;
	struct acpi_object_list args;
	size_t i;

	arg.type = ACPI_TYPE_INTEGER;
	arg.integer.value = val;
	args.count = 1;
	args.pointer = &arg;

	for (i = 0; i < npaths; i++) {
		status = acpi_evaluate_object(NULL, (acpi_string)paths[i], &args, NULL);
		if (ACPI_SUCCESS(status)) {
			pr_info("apple_sdxc: evaluated %s(%llu) -> OK\n", paths[i], val);
			return 0;
		}
	}

	pr_warn("apple_sdxc: failed to evaluate %s(%llu): %s\n",
		paths[0], val, acpi_format_exception(status));
	return -ENODEV;
}

static void apple_sdxc_log_gpios(const char *tag)
{
	u32 own0 = inl(LPT_GPIO_BASE + 0x00);
	u32 own1 = inl(LPT_GPIO_BASE + 0x04);
	u32 gp24_0 = inl(LPT_GPIO_CFG0(24));
	u32 gp24_1 = inl(LPT_GPIO_CFG1(24));
	u32 gp43_0 = inl(LPT_GPIO_CFG0(43));
	u32 gp43_1 = inl(LPT_GPIO_CFG1(43));
	u32 gp44_0 = inl(LPT_GPIO_CFG0(44));
	u32 gp44_1 = inl(LPT_GPIO_CFG1(44));

	pr_info("apple_sdxc: [%s] GP_OWN=%08x/%08x GP24(RST)=%08x/%08x GP43(CD)=%08x/%08x GP44(PWR)=%08x/%08x\n",
		tag, own0, own1, gp24_0, gp24_1, gp43_0, gp43_1, gp44_0, gp44_1);
}

static void apple_sdxc_xhci_retrain(void)
{
	struct pci_dev *pdev;
	resource_size_t bar_start;
	void __iomem *bar;
	u32 d40 = 0, d44 = 0, ax15, clk2, psc1, psc2, psc3, psc4, hs4;

	pdev = pci_get_domain_bus_and_slot(0, 0, PCI_DEVFN(0x14, 0));
	if (!pdev) {
		pr_warn("apple_sdxc: xHCI 00:14.0 not found\n");
		return;
	}

	pci_read_config_dword(pdev, 0x40, &d40);
	pci_read_config_dword(pdev, 0x44, &d44);

	bar_start = pci_resource_start(pdev, 0);
	if (!bar_start) {
		pci_dev_put(pdev);
		return;
	}

	bar = ioremap(bar_start, 0x10000);
	if (!bar) {
		pci_dev_put(pdev);
		return;
	}

	ax15 = readl(bar + XHCI_MCA1_AX15_REG);
	clk2 = readl(bar + XHCI_MCA1_CLK2_REG);
	hs4  = readl(bar + XHCI_PORTSC_HS(3));
	psc1 = readl(bar + XHCI_PORTSC_PSC1);
	psc2 = readl(bar + XHCI_PORTSC_PSC2);
	psc3 = readl(bar + XHCI_PORTSC_PSC3);
	psc4 = readl(bar + XHCI_PORTSC_PSC4);

	pr_info("apple_sdxc: [xhci-pre] cfg40=%08x cfg44=%08x ax15=%08x clk2=%08x HS4=%08x PSC1=%08x PSC2=%08x PSC3=%08x PSC4=%08x\n",
		d40, d44, ax15, clk2, hs4, psc1, psc2, psc3, psc4);

	/* Apply Darwin XHC1._PS0 clock/aux settings from SSDT6 */
	writel(clk2 | BIT(31), bar + XHCI_MCA1_CLK2_REG);
	writel(ax15 | BIT(15), bar + XHCI_MCA1_AX15_REG);
	if (d40 & BIT(27))
		pci_write_config_dword(pdev, 0x40, d40 & ~BIT(27));
	if (d44 & (3U << 12))
		pci_write_config_dword(pdev, 0x44, d44 & ~(3U << 12));

	/* Ensure port power (PP) on PSC3 and wait for 05ac:8406 to boot */
	if (!(psc3 & PORTSC_PP)) {
		writel((psc3 & ~(PORTSC_PED | PORTSC_CHANGE_BITS)) | PORTSC_PP,
		       bar + XHCI_PORTSC_PSC3);
		msleep(50);
		psc3 = readl(bar + XHCI_PORTSC_PSC3);
	}

	/*
	 * If PSC3 is still in RxDetect (CCS=0) after power-on, issue a Warm Port
	 * Reset on PSC3 (usb2-port3) just like XHC1._PS0 in SSDT6.
	 */
	if (!(psc3 & PORTSC_CCS)) {
		writel((psc3 & ~(PORTSC_PED | PORTSC_CHANGE_BITS)) | PORTSC_PP | PORTSC_WPR,
		       bar + XHCI_PORTSC_PSC3);
		msleep(150);
	}

	psc3 = readl(bar + XHCI_PORTSC_PSC3);
	hs4  = readl(bar + XHCI_PORTSC_HS(3));
	pr_info("apple_sdxc: [xhci-post] HS4=%08x PSC3=%08x (CCS=%d PED=%d PLS=%u)\n",
		hs4, psc3, !!(psc3 & BIT(0)), !!(psc3 & BIT(1)), (psc3 >> 5) & 0xf);

	iounmap(bar);
	pci_dev_put(pdev);
}

static int apple_sdxc_power_on(const char *reason)
{
	u32 gp24, gp44;
	int ret;

	pr_info("apple_sdxc: powering on SD card reader (%s)\n", reason);

	apple_sdxc_log_gpios("pre");

	/* Ensure GPIO 24 and 44 are in GPIO mode (GPIO_USE_SEL = bit 0) */
	gp24 = inl(LPT_GPIO_CFG0(24));
	if (!(gp24 & BIT(0)))
		outl(gp24 | BIT(0), LPT_GPIO_CFG0(24));
	gp44 = inl(LPT_GPIO_CFG0(44));
	if (!(gp44 & BIT(0)))
		outl(gp44 | BIT(0), LPT_GPIO_CFG0(44));

	/* Assert reset (GD24=0, GP24=0 -> SD_RESET_L = 0V) before applying power */
	apple_sdxc_eval_int(srst_paths, ARRAY_SIZE(srst_paths), 1);
	msleep(20);

	/* Enable 3.3V power rail: SPWR(1) sets GD44=1 (SD_PWR_EN pulled HIGH to 3.3V) */
	ret = apple_sdxc_eval_int(spwr_paths, ARRAY_SIZE(spwr_paths), 1);
	if (ret)
		return ret;

	msleep(50);

	/* Deassert reset: SRST(0) sets GD24=1 (SD_RESET_L pulled HIGH to PP3V3_SD) */
	apple_sdxc_eval_int(srst_paths, ARRAY_SIZE(srst_paths), 0);
	msleep(150);

	apple_sdxc_log_gpios("post");

	/* Retrain xHCI SuperSpeed port PSC3 (usb2-port3) if needed */
	apple_sdxc_xhci_retrain();

	return 0;
}

static int apple_sdxc_pm_notify(struct notifier_block *nb,
				unsigned long mode, void *_unused)
{
	switch (mode) {
	case PM_POST_HIBERNATION:
	case PM_POST_SUSPEND:
	case PM_POST_RESTORE:
		apple_sdxc_power_on("resume");
		break;
	default:
		break;
	}
	return NOTIFY_DONE;
}

static struct notifier_block apple_sdxc_pm_nb = {
	.notifier_call = apple_sdxc_pm_notify,
};

static int __init apple_sdxc_init(void)
{
	int ret;

	ret = apple_sdxc_power_on("init");
	if (ret)
		return ret;

	register_pm_notifier(&apple_sdxc_pm_nb);
	return 0;
}

static void __exit apple_sdxc_exit(void)
{
	unregister_pm_notifier(&apple_sdxc_pm_nb);
}

module_init(apple_sdxc_init);
module_exit(apple_sdxc_exit);

MODULE_LICENSE("GPL");
MODULE_AUTHOR("Antigravity");
MODULE_DESCRIPTION("Apple MacBook USB 3.0 SDXC Card Reader (05ac:8406) ACPI Power/Reset Driver");
