/*
 * Copyright 2026, UNSW
 *
 * SPDX-License-Identifier: BSD-2-Clause
 */

/*
 * A tiny guest with two CPUs. The VMM copies the BSP's code to GUEST_BSP_GPA
 * and starts it in long mode, with guest RAM identity mapped. The BSP sends
 * INIT and two Startup IPIs to APIC ID 1, whose code is at GUEST_AP_GPA. The
 * AP starts in real mode, writes a marker and counts. The BSP waits for the
 * marker and prints the AP's counter as it moves, then one result line. A
 * wait that lasts WAIT_CYCLES of the TSC, which the guest reads without
 * trapping, ends in a FAIL line.
 */

#define GUEST_AP_VECTOR 0x09 /* The AP starts at 0x9000 */
#define MARKER_GPA      0x7000
#define COUNTER_GPA     0x7004
#define AP_CPUID_ID_GPA 0x7008 /* The AP's initial APIC ID, from CPUID */
#define STACK_TOP_GPA   0x7000
#define MARKER          0xa9a9a9a9

#define LAPIC_ICR_LOW  0xfee00300
#define LAPIC_ICR_HIGH 0xfee00310
#define ICR_INIT       0x00004500 /* INIT, level assert, physical destination */
#define ICR_STARTUP    0x00004600 /* Startup, level assert, physical destination */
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
msg_count:   .asciz "GUEST|BSP: AP counter 0x"
msg_newline: .asciz "\r\n"
msg_pass:    .asciz "GUEST|RESULT: PASS, both CPUs ran\r\n"
msg_fail_not_started: .asciz "GUEST|RESULT: FAIL, the AP never ran\r\n"
msg_fail_stopped:     .asciz "GUEST|RESULT: FAIL, the AP stopped running\r\n"
msg_fail_cpuid:       .asciz "GUEST|RESULT: FAIL, CPUID gives the wrong APIC ID\r\n"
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
    movl $MARKER, MARKER_GPA
1:  incl COUNTER_GPA
    AP_EXIT
    jmp 1b
guest_ap_end:
