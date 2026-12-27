/*
 * Copyright 2026, UNSW
 *
 * SPDX-License-Identifier: BSD-2-Clause
 */
#include <stddef.h>
#include <stdint.h>
#include <stdbool.h>
#include <microkit.h>
#include <libvmm/libvmm.h>
#include <libvmm/arch/x86_64/apic.h>
#include <libvmm/arch/x86_64/fault.h>
#include <libvmm/arch/x86_64/ioports.h>

/*
 * One guest with NUM_VCPUS vCPUs, each run by its own VMM. Every VMM is this
 * program: vmmN runs the vCPU with APIC ID N. vmm0 loads the guest, the tiny
 * test in guest.S or Linux, and starts its BSP once every VMM is ready; the others wait for the guest to start
 * their vCPU with INIT and Startup IPIs. All map the same guest RAM.
 * Interrupts between vCPUs go through a queue in shared memory for each pair
 * of VMMs, and a notification. vmm0 runs the guest's devices, and the other
 * VMMs forward their vCPUs' device accesses to it, one at a time each.
 */

#if defined(GUEST_linux)
#define GUEST_CMDLINE "earlyprintk=serial,0x3f8,115200 debug console=ttyS0,115200 earlycon=serial,0x3f8,115200 loglevel=8"
#define GUEST_CMDLINE_QEMU GUEST_CMDLINE " tsc=nowatchdog"

#define SERIAL_IRQ_CH    1
#define COM1_IOAPIC_CHIP 0
#define COM1_IOAPIC_PIN  4

extern char _guest_kernel_image[], _guest_kernel_image_end[];
extern char _guest_initrd_image[], _guest_initrd_image_end[];
extern char _guest_dsdt_aml[], _guest_dsdt_aml_end[];
#else
/* Where the tiny guest's paging structures, GDT and code go. */
#define GUEST_PML4_GPA 0x1000
#define GUEST_PDPT_GPA 0x2000
#define GUEST_PD0_GPA  0x3000 /* 0 to 1 GiB */
#define GUEST_PD3_GPA  0x4000 /* 3 to 4 GiB, for the local APIC */
#define GUEST_GDT_GPA  0x5000
#define GUEST_BSP_GPA  0x8000
#define GUEST_AP_GPA   0x9000

#define PTE_P  (1ull << 0)
#define PTE_RW (1ull << 1)
#define PTE_PS (1ull << 7)

extern char guest_bsp_start[], guest_bsp_end[];
extern char guest_ap_start[], guest_ap_end[];
#endif

#define COM1_IO_PORT_ID   0
#define COM1_IO_PORT_ADDR 0x3f8
#define COM1_IO_PORT_SIZE 8

#ifndef NUM_VCPUS
#define NUM_VCPUS 2
#endif

/* vmmN's channel to vmmM is PEER_CH_BASE + M. */
#define PEER_CH_BASE 10

#define IPI_QUEUE_LEN 32

struct ipi {
    uint8_t delivery_mode;
    uint8_t vector;
};

/* Written by one VMM, read by one other. */
struct ipi_queue {
    uint32_t head;
    uint32_t tail;
    struct ipi ipis[IPI_QUEUE_LEN];
};

#define DEVICE_VMM 0

enum forward_state {
    FORWARD_IDLE,
    FORWARD_REQUESTED,
    FORWARD_DONE,
};

/* A device access from one VMM's vCPU, which vmm0 handles. */
struct forward_slot {
    uint32_t state;
    struct fault_forward forward;
};

struct smp_shared {
    struct lapic_shared lapic;
    /* queues[from][to] */
    struct ipi_queue queues[NUM_VCPUS][NUM_VCPUS];
    struct forward_slot forwards[NUM_VCPUS];
};

uintptr_t guest_ram_vaddr;
uintptr_t smp_shared_vaddr;
seL4_BootInfoHeader *tsc_bootinfo_vaddr;

static size_t vcpu_index;
static bool bsp_started;

#if !defined(GUEST_linux)
static uint64_t set_up_bsp_paging(void);
#endif

static struct smp_shared *smp(void)
{
    return (struct smp_shared *)smp_shared_vaddr;
}

static bool send_ipi(size_t dest, uint8_t delivery_mode, uint8_t vector)
{
    if (dest >= NUM_VCPUS) {
        return false;
    }
    struct ipi_queue *queue = &smp()->queues[vcpu_index][dest];
    uint32_t tail = queue->tail;
    if (tail - __atomic_load_n(&queue->head, __ATOMIC_ACQUIRE) == IPI_QUEUE_LEN) {
        return false;
    }
    queue->ipis[tail % IPI_QUEUE_LEN] = (struct ipi) { delivery_mode, vector };
    __atomic_store_n(&queue->tail, tail + 1, __ATOMIC_RELEASE);
    microkit_notify(PEER_CH_BASE + dest);
    return true;
}

static void receive_ipis(size_t from)
{
    struct ipi_queue *queue = &smp()->queues[from][vcpu_index];
    uint32_t head = queue->head;
    while (head != __atomic_load_n(&queue->tail, __ATOMIC_ACQUIRE)) {
        struct ipi ipi = queue->ipis[head % IPI_QUEUE_LEN];
        head++;
        __atomic_store_n(&queue->head, head, __ATOMIC_RELEASE);
        if (!lapic_receive_ipi(ipi.delivery_mode, ipi.vector)) {
            LOG_VMM_ERR("failed to take an IPI from vCPU %lu, delivery mode 0x%x\n", from, ipi.delivery_mode);
        }
    }
}

static bool forward_to_device_vmm(const struct fault_forward *forward)
{
    struct forward_slot *slot = &smp()->forwards[vcpu_index];
    if (__atomic_load_n(&slot->state, __ATOMIC_ACQUIRE) != FORWARD_IDLE) {
        return false;
    }
    slot->forward = *forward;
    __atomic_store_n(&slot->state, FORWARD_REQUESTED, __ATOMIC_RELEASE);
    microkit_notify(PEER_CH_BASE + DEVICE_VMM);
    return true;
}

/* In vmm0: handles the device access vCPU `from` forwarded, if any. */
static void handle_forward(size_t from)
{
    struct forward_slot *slot = &smp()->forwards[from];
    if (__atomic_load_n(&slot->state, __ATOMIC_ACQUIRE) != FORWARD_REQUESTED) {
        return;
    }
    fault_handle_forwarded(&slot->forward);
    __atomic_store_n(&slot->state, FORWARD_DONE, __ATOMIC_RELEASE);
    microkit_notify(PEER_CH_BASE + from);
}

/* In the other VMMs: completes this vCPU's forwarded access once vmm0 is done. */
static void complete_forward(void)
{
    struct forward_slot *slot = &smp()->forwards[vcpu_index];
    if (__atomic_load_n(&slot->state, __ATOMIC_ACQUIRE) != FORWARD_DONE) {
        return;
    }
    struct fault_forward forward = slot->forward;
    __atomic_store_n(&slot->state, FORWARD_IDLE, __ATOMIC_RELEASE);
    fault_complete_forwarded(&forward);
}

static bool all_vcpus_present(void)
{
    for (size_t i = 0; i < NUM_VCPUS; i++) {
        if (!__atomic_load_n(&smp()->lapic.vcpus[i].present, __ATOMIC_ACQUIRE)) {
            return false;
        }
    }
    return true;
}

#if defined(GUEST_linux)
static void start_bsp(void)
{
    size_t kernel_size = _guest_kernel_image_end - _guest_kernel_image;
    size_t initrd_size = _guest_initrd_image_end - _guest_initrd_image;
    size_t dsdt_aml_size = _guest_dsdt_aml_end - _guest_dsdt_aml;
    /* The MADT lists a local APIC for each of the NUM_VCPUS vCPUs. */
    seL4_VCPUContext initial_regs;
    linux_x86_setup_ret_t linux_setup;
    if (!linux_setup_images((uintptr_t)_guest_kernel_image, kernel_size, (uintptr_t)_guest_initrd_image, initrd_size,
                            _guest_dsdt_aml, dsdt_aml_size, hypervisor_present() ? GUEST_CMDLINE_QEMU : GUEST_CMDLINE,
                            &initial_regs, &linux_setup)) {
        LOG_VMM_ERR("Failed to initialise guest images\n");
        return;
    }

    microkit_irq_ack(SERIAL_IRQ_CH);
    if (!virq_register_passthrough(X86_IOAPIC_IRQ_ROUTE(COM1_IOAPIC_CHIP, COM1_IOAPIC_PIN), SERIAL_IRQ_CH)) {
        LOG_VMM_ERR("Failed to passthrough COM1 IRQ\n");
        return;
    }

    bsp_started = guest_start_long_mode(linux_setup.kernel_entry_gpa, linux_setup.pml4_gpa, linux_setup.gdt_gpa,
                                        linux_setup.gdt_limit, &initial_regs);
}
#else
static void start_bsp(void)
{
    memcpy((void *)(guest_ram_vaddr + GUEST_BSP_GPA), guest_bsp_start, guest_bsp_end - guest_bsp_start);
    memcpy((void *)(guest_ram_vaddr + GUEST_AP_GPA), guest_ap_start, guest_ap_end - guest_ap_start);
    uint64_t gdt_limit = set_up_bsp_paging();

    seL4_VCPUContext regs = { 0 };
    bsp_started = guest_start_long_mode(GUEST_BSP_GPA, GUEST_PML4_GPA, GUEST_GDT_GPA, gdt_limit, &regs);
}

/* Identity maps the guest's first GiB and the GiB holding the local APIC
 * with 2 MiB pages, and gives it a flat GDT. */
static uint64_t set_up_bsp_paging(void)
{
    uint64_t *pml4 = (uint64_t *)(guest_ram_vaddr + GUEST_PML4_GPA);
    uint64_t *pdpt = (uint64_t *)(guest_ram_vaddr + GUEST_PDPT_GPA);
    uint64_t *pd0 = (uint64_t *)(guest_ram_vaddr + GUEST_PD0_GPA);
    uint64_t *pd3 = (uint64_t *)(guest_ram_vaddr + GUEST_PD3_GPA);
    memset(pml4, 0, 0x1000);
    memset(pdpt, 0, 0x1000);
    pml4[0] = GUEST_PDPT_GPA | PTE_P | PTE_RW;
    pdpt[0] = GUEST_PD0_GPA | PTE_P | PTE_RW;
    pdpt[3] = GUEST_PD3_GPA | PTE_P | PTE_RW;
    for (uint64_t i = 0; i < 512; i++) {
        pd0[i] = (i << 21) | PTE_P | PTE_RW | PTE_PS;
        pd3[i] = (0xc0000000ull + (i << 21)) | PTE_P | PTE_RW | PTE_PS;
    }

    uint64_t *gdt = (uint64_t *)(guest_ram_vaddr + GUEST_GDT_GPA);
    gdt[0] = 0;
    gdt[1] = 0x00af9a000000ffffull; /* 64-bit code, selector 8 */
    gdt[2] = 0x00cf92000000ffffull; /* data, selector 16 */
    gdt[3] = 0x00cf9a000000ffffull; /* 32-bit code, selector 24, for the AP */
    return 4 * sizeof(uint64_t) - 1;
}
#endif

void init(void)
{
    vcpu_index = microkit_name[3] - '0';
    bool bsp = vcpu_index == 0;
    LOG_VMM("starting \"%s\", APIC ID %lu\n", microkit_name, vcpu_index);

    arch_guest_init_t args = { .bsp = bsp, /* vmm0 runs the bootstrap processor */
                               .apic_id = vcpu_index,
                               .num_vcpus = NUM_VCPUS,
                               .host_tsc_hz = tsc_hz_from_bootinfo(tsc_bootinfo_vaddr),
                               .pci_init.mmio_aperature_size = 0, /* Disable the virtual PCI bus */
                               .num_guest_ram_regions = 1,
                               .guest_ram_regions = { (struct guest_ram_region) {
                                   .gpa_start = 0, .size = GUEST_RAM_SIZE, .vmm_vaddr = (void *)guest_ram_vaddr } } };
    if (!guest_init(args)) {
        LOG_VMM_ERR("Failed to initialise guest\n");
        return;
    }

    if (!lapic_smp_init(&smp()->lapic, vcpu_index, DEVICE_VMM, send_ipi)) {
        LOG_VMM_ERR("Failed to initialise SMP\n");
        return;
    }

    if (vcpu_index != DEVICE_VMM) {
        fault_set_forwarder(forward_to_device_vmm);
    } else if (!pio_register_passthrough(COM1_IO_PORT_ID, COM1_IO_PORT_ADDR, COM1_IO_PORT_SIZE)) {
        LOG_VMM_ERR("Failed to pass COM1 through for the other vCPUs\n");
        return;
    }

    if (!bsp) {
        /* Tell vmm0 this vCPU exists. It starts when the guest sends it a Startup IPI. */
        microkit_notify(PEER_CH_BASE + 0);
        return;
    }

    microkit_vcpu_x86_enable_ioport(GUEST_BOOT_VCPU_ID, COM1_IO_PORT_ID, COM1_IO_PORT_ADDR, COM1_IO_PORT_SIZE);
    if (all_vcpus_present()) {
        start_bsp();
    }
}

void notified(microkit_channel ch)
{
#if defined(GUEST_linux)
    if (ch == SERIAL_IRQ_CH && vcpu_index == DEVICE_VMM) {
        if (!virq_handle_passthrough(ch)) {
            LOG_VMM_ERR("Serial IRQ dropped\n");
        }
        return;
    }
#endif
    if (ch >= PEER_CH_BASE && ch < PEER_CH_BASE + NUM_VCPUS && ch != PEER_CH_BASE + vcpu_index) {
        size_t from = ch - PEER_CH_BASE;
        receive_ipis(from);
        if (vcpu_index == DEVICE_VMM) {
            handle_forward(from);
        } else if (from == DEVICE_VMM) {
            complete_forward();
        }
    } else {
        LOG_VMM_ERR("Unexpected channel, ch: 0x%x\n", ch);
    }
    if (vcpu_index == 0 && !bsp_started && all_vcpus_present()) {
        start_bsp();
    }
}

seL4_Bool fault(microkit_child child, microkit_msginfo msginfo, microkit_msginfo *reply_msginfo)
{
    if (fault_handle(child, msginfo)) {
        *reply_msginfo = microkit_msginfo_new(0, 0);
        return seL4_True;
    }
    return seL4_False;
}
