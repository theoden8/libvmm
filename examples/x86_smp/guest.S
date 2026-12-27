/*
 * Copyright 2026, UNSW
 *
 * SPDX-License-Identifier: BSD-2-Clause
 */

/*
 * A tiny guest with two CPUs. The VMM copies the BSP's code to GUEST_BSP_GPA
 * and starts it in long mode, with guest RAM identity mapped. The BSP sends
 * INIT and two Startup IPIs to APIC ID 1, whose code is at GUEST_AP_GPA. The
 * AP starts in real mode, enters long mode as Linux's trampoline does,
 * enables its local APIC and interrupts, prints a line and reads the I/O
 * APIC's version through the devices that vmm0 runs, writes a marker and
 * counts. The BSP waits for the marker and
 * prints the AP's counter as it moves. It then sends the running AP fixed
 * IPIs to its physical ID, to its logical ID and to all but itself, an NMI,
 * and INIT and Startup IPIs again, checking each arrives. Then one result
 * line. A wait that lasts WAIT_CYCLES of the TSC, which the guest reads
 * without trapping, ends in a FAIL line.
 */

#define GUEST_AP_VECTOR 0x09 /* The AP starts at 0x9000 */
#define MARKER_GPA      0x7000
#define COUNTER_GPA     0x7004
#define AP_CPUID_ID_GPA 0x7008 /* The AP's initial APIC ID, from CPUID */
#define AP_IPIS_GPA     0x700c /* Fixed IPIs the AP took */
#define AP_NMIS_GPA     0x7010 /* NMIs the AP took */
#define AP_STARTS_GPA   0x7014 /* Times the AP started */
#define AP_IOAPIC_VER_GPA 0x7018 /* The I/O APIC version the AP read */
#define AP_KGS_GPA      0x701c /* The AP's IA32_KERNEL_GS_BASE, as it last read it */
#define AP_XMM_GPA      0x7020 /* The AP's XMM0, as it last read it */
#define AP_CR2_GPA      0x7024 /* The AP's CR2, as it last read it */

/* Each CPU's own IA32_KERNEL_GS_BASE. */
#define MSR_KERNEL_GS_BASE 0xc0000102
#define BSP_KGS 0x42530000
#define AP_KGS  0x41500000

/* Each CPU's own XMM0. */
#define BSP_XMM 0x42535858
#define AP_XMM  0x41505858

/* Each CPU's own CR2, the address of its last page fault. */
#define BSP_CR2 0x42530002
#define AP_CR2  0x41500002
#define STACK_TOP_GPA   0x7000
#define AP_STACK_GPA    0x6000
#define AP_IDT_GPA      0xa000 /* 256 gates of 16 bytes */
#define PML4_GPA        0x1000
#define GDT_GPA         0x5000
#define GDT_LIMIT       31
#define CODE64_SEL      0x08
#define DATA_SEL        0x10
#define CODE32_SEL      0x18
#define MSR_EFER        0xc0000080
#define MARKER          0xa9a9a9a9

#define GUEST_AP_GPA    (GUEST_AP_VECTOR << 12)
/* The guest physical address of AP code at label \sym. */
#define AP_GPA(sym)     ((sym) - guest_ap_start + GUEST_AP_GPA)

#define IPI_VECTOR      0x40
#define AP_LOGICAL_ID   0x02 /* flat model: bit 1 */

#define IOAPIC_REGSEL  0xfec00000
#define IOAPIC_WIN     0xfec00010
#define IOAPIC_VER     1
#define LAPIC_EOI      0xfee000b0
#define LAPIC_LDR      0xfee000d0
#define LAPIC_SVR      0xfee000f0
#define LAPIC_ICR_LOW  0xfee00300
#define LAPIC_ICR_HIGH 0xfee00310
#define ICR_INIT       0x00004500 /* INIT, level assert, physical destination */
#define ICR_STARTUP    0x00004600 /* Startup, level assert, physical destination */
#define ICR_FIXED      0x00004000 /* Fixed, level assert, physical destination */
#define ICR_NMI        0x00004400 /* NMI, level assert, physical destination */
#define ICR_LOGICAL    0x00000800
#define ICR_ALL_BUT_SELF 0x000c0000
#define AP_APIC_ID     1

/* Test hooks: a CPUID always traps to the VMM. */
#ifdef BSP_EXITS
#define BSP_EXIT xor %eax, %eax; cpuid
#else
#define BSP_EXIT
#endif
#ifdef AP_EXITS
#define AP_EXIT xor %eax, %eax; cpuid
#else
#define AP_EXIT
#endif

#define WAIT_CYCLES (1ull << 33)

/* Sets %r15 to the TSC WAIT_CYCLES from now. */
.macro start_wait
    rdtsc
    shl $32, %rdx
    or %rdx, %rax
    mov $WAIT_CYCLES, %r15
    add %rax, %r15
.endm

/* Jumps to \label once the TSC passes %r15. */
.macro check_wait label
    rdtsc
    shl $32, %rdx
    or %rdx, %rax
    cmp %r15, %rax
    jae \label
.endm

/* Writes \value to the local APIC register at \reg. In long mode an
 * absolute address above 2 GiB would be sign extended, so go through %rdi. */
.macro lapic_write reg, value
    mov $\reg, %edi
    movl $\value, (%rdi)
.endm

/* Sends the IPI in ICR \high and \low. */
.macro send_ipi high, low
    lapic_write LAPIC_ICR_HIGH, \high
    lapic_write LAPIC_ICR_LOW, \low
.endm

/* Waits for the 32-bit count at \addr to reach \value, else jumps to \label. */
.macro expect_count addr, value, label
    start_wait
1:  pause
    BSP_EXIT
    cmpl $\value, \addr
    jae 2f
    check_wait \label
    jmp 1b
2:
.endm

#define COM1_DATA 0x3f8
#define COM1_LSR  0x3fd

.section .rodata.guest, "a"

.global guest_bsp_start
.global guest_bsp_end
.global guest_ap_start
.global guest_ap_end

.code64
guest_bsp_start:
    mov $STACK_TOP_GPA, %rsp
    lea msg_hello(%rip), %rsi
    call puts

    mov $MSR_KERNEL_GS_BASE, %ecx
    mov $BSP_KGS, %eax
    xor %edx, %edx
    wrmsr
    mov $BSP_XMM, %eax
    movd %eax, %xmm0
    mov $BSP_CR2, %eax
    mov %rax, %cr2

    /* INIT to the AP */
    mov $(AP_APIC_ID << 24), %eax
    mov $LAPIC_ICR_HIGH, %edi
    mov %eax, (%rdi)
    mov $ICR_INIT, %eax
    mov $LAPIC_ICR_LOW, %edi
    mov %eax, (%rdi)

    /* Two Startup IPIs, as the MP initialisation protocol sends */
    mov $2, %ecx
1:  mov $(AP_APIC_ID << 24), %eax
    mov $LAPIC_ICR_HIGH, %edi
    mov %eax, (%rdi)
    mov $(ICR_STARTUP | GUEST_AP_VECTOR), %eax
    mov $LAPIC_ICR_LOW, %edi
    mov %eax, (%rdi)
    dec %ecx
    jnz 1b

    lea msg_sent(%rip), %rsi
    call puts

    /* Wait for the AP's marker */
    mov $MARKER_GPA, %edi
    start_wait
2:  pause
    BSP_EXIT
    cmpl $MARKER, (%rdi)
    je 6f
    check_wait fail_not_started
    jmp 2b
6:

    lea msg_ap_up(%rip), %rsi
    call puts

    /* Each CPU's CPUID leaf 1 reports its own initial APIC ID. */
    mov $1, %eax
    cpuid
    shr $24, %ebx
    test %ebx, %ebx
    jnz fail_cpuid
    cmpl $AP_APIC_ID, AP_CPUID_ID_GPA
    jne fail_cpuid
    lea msg_cpuid(%rip), %rsi
    call puts

    /* The AP reaches the I/O APIC, which only vmm0 runs, as the BSP does. */
    mov $IOAPIC_REGSEL, %edi
    movl $IOAPIC_VER, (%rdi)
    mov $IOAPIC_WIN, %edi
    mov (%rdi), %eax
    cmp %eax, AP_IOAPIC_VER_GPA
    jne fail_ioapic
    lea msg_ioapic(%rip), %rsi
    call puts

    /* Print the AP's counter five times, each time once it has moved */
    mov $5, %r12d
3:  mov COUNTER_GPA, %r14d
    start_wait
4:  pause
    BSP_EXIT
    mov COUNTER_GPA, %eax
    cmp %eax, %r14d
    jne 7f
    check_wait fail_stopped
    jmp 4b
7:  mov %eax, %r13d
    lea msg_count(%rip), %rsi
    call puts
    mov %r13d, %edi
    call puthex
    lea msg_newline(%rip), %rsi
    call puts
    dec %r12d
    jnz 3b

    /* Each CPU keeps the IA32_KERNEL_GS_BASE it wrote, though the guest
     * writes it without a VM exit and the CPUs share one core. */
    mov $MSR_KERNEL_GS_BASE, %ecx
    rdmsr
    cmp $BSP_KGS, %eax
    jne fail_kernel_gs
    cmpl $AP_KGS, AP_KGS_GPA
    jne fail_kernel_gs
    lea msg_kernel_gs(%rip), %rsi
    call puts

    /* Each CPU keeps the XMM0 it loaded. */
    movd %xmm0, %eax
    cmp $BSP_XMM, %eax
    jne fail_xmm
    cmpl $AP_XMM, AP_XMM_GPA
    jne fail_xmm
    lea msg_xmm(%rip), %rsi
    call puts

    /* Each CPU keeps the CR2 it wrote. */
    mov %cr2, %rax
    cmp $BSP_CR2, %rax
    jne fail_cr2
    cmpl $AP_CR2, AP_CR2_GPA
    jne fail_cr2
    lea msg_cr2(%rip), %rsi
    call puts

    /* Fixed IPIs to the running AP: by physical ID, by logical ID, and to all but self. */
    send_ipi (AP_APIC_ID << 24), (ICR_FIXED | IPI_VECTOR)
    expect_count AP_IPIS_GPA, 1, fail_ipi
    send_ipi (AP_LOGICAL_ID << 24), (ICR_FIXED | ICR_LOGICAL | IPI_VECTOR)
    expect_count AP_IPIS_GPA, 2, fail_ipi
    send_ipi 0, (ICR_FIXED | ICR_ALL_BUT_SELF | IPI_VECTOR)
    expect_count AP_IPIS_GPA, 3, fail_ipi
    lea msg_ipis(%rip), %rsi
    call puts

    send_ipi (AP_APIC_ID << 24), ICR_NMI
    expect_count AP_NMIS_GPA, 1, fail_nmi
    lea msg_nmi(%rip), %rsi
    call puts

    /* INIT and Startup IPIs restart the running AP. */
    send_ipi (AP_APIC_ID << 24), ICR_INIT
    send_ipi (AP_APIC_ID << 24), (ICR_STARTUP | GUEST_AP_VECTOR)
    expect_count AP_STARTS_GPA, 2, fail_restart
    lea msg_restart(%rip), %rsi
    call puts

    lea msg_pass(%rip), %rsi
    jmp finish
fail_not_started:
    lea msg_fail_not_started(%rip), %rsi
    jmp finish
fail_stopped:
    lea msg_fail_stopped(%rip), %rsi
    jmp finish
fail_cpuid:
    lea msg_fail_cpuid(%rip), %rsi
    jmp finish
fail_ipi:
    lea msg_fail_ipi(%rip), %rsi
    jmp finish
fail_nmi:
    lea msg_fail_nmi(%rip), %rsi
    jmp finish
fail_restart:
    lea msg_fail_restart(%rip), %rsi
    jmp finish
fail_ioapic:
    lea msg_fail_ioapic(%rip), %rsi
    jmp finish
fail_kernel_gs:
    lea msg_fail_kernel_gs(%rip), %rsi
    jmp finish
fail_xmm:
    lea msg_fail_xmm(%rip), %rsi
    jmp finish
fail_cr2:
    lea msg_fail_cr2(%rip), %rsi
finish:
    call puts
5:  pause
    jmp 5b

/* Prints the byte in %r8b. */
putc:
    mov $COM1_LSR, %dx
1:  in %dx, %al
    test $0x20, %al
    jz 1b
    mov %r8b, %al
    mov $COM1_DATA, %dx
    out %al, %dx
    ret

/* Prints the NUL-terminated string at %rsi. */
puts:
1:  movb (%rsi), %r8b
    test %r8b, %r8b
    jz 2f
    call putc
    inc %rsi
    jmp 1b
2:  ret

/* Prints %edi as eight hex digits. */
puthex:
    mov $8, %ecx
    lea hex_digits(%rip), %r9
1:  rol $4, %edi
    mov %edi, %eax
    and $0xf, %eax
    movb (%r9, %rax), %r8b
    call putc
    dec %ecx
    jnz 1b
    ret

msg_hello:   .asciz "GUEST|BSP: running, sending INIT and Startup IPIs to APIC ID 1\r\n"
msg_sent:    .asciz "GUEST|BSP: IPIs sent, waiting for the AP\r\n"
msg_ap_up:   .asciz "GUEST|BSP: AP is up\r\n"
msg_cpuid:   .asciz "GUEST|BSP: CPUID gives APIC ID 0 on the BSP and 1 on the AP\r\n"
msg_ioapic:  .asciz "GUEST|BSP: AP read the same I/O APIC version as the BSP\r\n"
msg_ipis:    .asciz "GUEST|BSP: AP took fixed IPIs by physical ID, logical ID and all-but-self\r\n"
msg_nmi:     .asciz "GUEST|BSP: AP took an NMI\r\n"
msg_kernel_gs: .asciz "GUEST|BSP: each CPU kept its own IA32_KERNEL_GS_BASE\r\n"
msg_xmm:     .asciz "GUEST|BSP: each CPU kept its own XMM0\r\n"
msg_cr2:     .asciz "GUEST|BSP: each CPU kept its own CR2\r\n"
msg_restart: .asciz "GUEST|BSP: INIT and Startup IPIs restarted the AP\r\n"
msg_count:   .asciz "GUEST|BSP: AP counter 0x"
msg_newline: .asciz "\r\n"
msg_pass:    .asciz "GUEST|RESULT: PASS, both CPUs ran\r\n"
msg_fail_not_started: .asciz "GUEST|RESULT: FAIL, the AP never ran\r\n"
msg_fail_stopped:     .asciz "GUEST|RESULT: FAIL, the AP stopped running\r\n"
msg_fail_cpuid:       .asciz "GUEST|RESULT: FAIL, CPUID gives the wrong APIC ID\r\n"
msg_fail_ipi:         .asciz "GUEST|RESULT: FAIL, the AP missed a fixed IPI\r\n"
msg_fail_nmi:         .asciz "GUEST|RESULT: FAIL, the AP missed an NMI\r\n"
msg_fail_ioapic:      .asciz "GUEST|RESULT: FAIL, the AP read another I/O APIC version\r\n"
msg_fail_kernel_gs:   .asciz "GUEST|RESULT: FAIL, a CPU saw the other's IA32_KERNEL_GS_BASE\r\n"
msg_fail_xmm:         .asciz "GUEST|RESULT: FAIL, a CPU saw the other's XMM0\r\n"
msg_fail_cr2:         .asciz "GUEST|RESULT: FAIL, a CPU saw the other's CR2\r\n"
msg_fail_restart:     .asciz "GUEST|RESULT: FAIL, INIT and Startup IPIs did not restart the AP\r\n"
hex_digits:  .ascii "0123456789abcdef"
guest_bsp_end:

.code16
guest_ap_start:
    cli
    xor %ax, %ax
    mov %ax, %ds
    mov $1, %eax
    cpuid
    shr $24, %ebx
    mov %ebx, AP_CPUID_ID_GPA

    /* Into 32-bit protected mode, with the BSP's flat GDT. */
    lgdtl AP_GPA(ap_gdtr)
    mov %cr0, %eax
    or $1, %eax
    mov %eax, %cr0
    ljmpl $CODE32_SEL, $AP_GPA(ap_protected)

.code32
ap_protected:
    mov $DATA_SEL, %ax
    mov %ax, %ds
    mov %ax, %es
    mov %ax, %ss

    /* Into long mode: PAE (and OSFXSR for SSE), the BSP's page tables,
     * EFER.LME, then paging. */
    mov %cr4, %eax
    or $((1 << 5) | (1 << 9)), %eax
    mov %eax, %cr4
    mov $PML4_GPA, %eax
    mov %eax, %cr3
    mov $MSR_EFER, %ecx
    rdmsr
    or $(1 << 8), %eax
    wrmsr
    mov %cr0, %eax
    or $(1 << 31), %eax
    mov %eax, %cr0
    ljmpl $CODE64_SEL, $AP_GPA(ap_long)

.code64
ap_long:
    mov $AP_STACK_GPA, %rsp
    incl AP_STARTS_GPA

    /* Interrupt gates for the IPI vector, NMI and the spurious vector. */
    mov $AP_GPA(ap_ipi), %eax
    mov $(AP_IDT_GPA + IPI_VECTOR * 16), %edi
    call set_gate
    mov $AP_GPA(ap_nmi), %eax
    mov $(AP_IDT_GPA + 2 * 16), %edi
    call set_gate
    mov $AP_GPA(ap_spurious), %eax
    mov $(AP_IDT_GPA + 0xff * 16), %edi
    call set_gate
    lidt AP_GPA(ap_idtr)

    /* Flat logical ID, and the local APIC software enabled with spurious vector 0xff. */
    lapic_write LAPIC_LDR, (AP_LOGICAL_ID << 24)
    lapic_write LAPIC_SVR, 0x1ff
    sti

    /* Print through COM1, which only vmm0 has, on the first start only so
     * as not to mix with the BSP's result line. */
    cmpl $1, AP_STARTS_GPA
    jne 5f
    lea ap_hello(%rip), %rsi
2:  movb (%rsi), %bl
    test %bl, %bl
    jz 4f
    mov $COM1_LSR, %dx
3:  in %dx, %al
    test $0x20, %al
    jz 3b
    mov %bl, %al
    mov $COM1_DATA, %dx
    out %al, %dx
    inc %rsi
    jmp 2b
4:
    /* Read the I/O APIC's version. */
    lapic_write IOAPIC_REGSEL, IOAPIC_VER
    mov $IOAPIC_WIN, %edi
    mov (%rdi), %eax
    mov %eax, AP_IOAPIC_VER_GPA
5:

    mov $MSR_KERNEL_GS_BASE, %ecx
    mov $AP_KGS, %eax
    xor %edx, %edx
    wrmsr
    mov $AP_XMM, %eax
    movd %eax, %xmm0
    mov $AP_CR2, %eax
    mov %rax, %cr2

    movl $MARKER, MARKER_GPA
1:  incl COUNTER_GPA
    mov $MSR_KERNEL_GS_BASE, %ecx
    rdmsr
    mov %eax, AP_KGS_GPA
    movd %xmm0, %eax
    mov %eax, AP_XMM_GPA
    mov %cr2, %rax
    mov %eax, AP_CR2_GPA
    AP_EXIT
    jmp 1b

/* Writes a 64-bit interrupt gate to handler %eax at %rdi. */
set_gate:
    mov %ax, (%rdi)
    movw $CODE64_SEL, 2(%rdi)
    movw $0x8e00, 4(%rdi)
    shr $16, %eax
    mov %ax, 6(%rdi)
    movl $0, 8(%rdi)
    movl $0, 12(%rdi)
    ret

ap_ipi:
    push %rdi
    incl AP_IPIS_GPA
    lapic_write LAPIC_EOI, 0
    pop %rdi
    iretq
ap_nmi:
    incl AP_NMIS_GPA
    iretq
ap_spurious:
    iretq

ap_hello:
    .asciz "GUEST|AP: printing through vmm0\r\n"

ap_gdtr:
    .word GDT_LIMIT
    .long GDT_GPA
ap_idtr:
    .word 256 * 16 - 1
    .quad AP_IDT_GPA
guest_ap_end:
