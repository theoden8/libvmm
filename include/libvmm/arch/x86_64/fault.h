/*
 * Copyright 2025, UNSW
 * SPDX-License-Identifier: BSD-2-Clause
 */

#pragma once

#include <stdbool.h>
#include <stdint.h>
#include <stddef.h>
#include <microkit.h>

#include <libvmm/arch/x86_64/instruction.h>

/* Documents referenced:
 * 1. Intel® 64 and IA-32 Architectures Software Developer’s Manual
 *    Combined Volumes: 1, 2A, 2B, 2C, 2D, 3A, 3B, 3C, 3D, and 4
 *    Order Number: 325462-080US June 2023
 */

bool ept_fault_is_read(seL4_Word qualification);
bool ept_fault_is_write(seL4_Word qualification);

char *fault_to_string(int exit_reason);
bool fault_handle(size_t vcpu_id, microkit_msginfo msginfo);

typedef bool (*ept_exception_callback_t)(size_t vcpu_id, size_t offset, size_t qualification,
                                         decoded_instruction_ret_t decoded_ins, seL4_VCPUContext *vctx, void *cookie);

bool fault_update_ept_exception_handler(uintptr_t base, uintptr_t new_base);
bool fault_register_ept_exception_handler(uintptr_t base, size_t size, ept_exception_callback_t callback, void *cookie);

typedef bool (*pio_exception_callback_t)(size_t vcpu_id, uint16_t port_offset, size_t qualification,
                                         seL4_VCPUContext *vctx, void *cookie);
bool fault_register_pio_exception_handler(uint16_t base, uint16_t size, pio_exception_callback_t callback,
                                          void *cookie);

/* A device access from a vCPU whose VMM does not run the guest's devices,
 * for the VMM that does to handle on its behalf. */
struct fault_forward {
    uint64_t reason; /* IO or EPT_VIOLATION */
    uint64_t qualification;
    uint64_t gpa;
    decoded_instruction_ret_t decoded_ins;
    seL4_VCPUContext vctx;
    bool success;
};

/* Sends an access to the VMM that runs the guest's devices. Returns whether it was sent. */
typedef bool (*fault_forwarder_t)(const struct fault_forward *forward);

/* Makes this VMM send I/O port accesses, and memory-mapped accesses outside
 * its local APIC, to the VMM that runs the guest's devices with `forwarder`.
 * The vCPU waits until fault_complete_forwarded() gives the result. */
void fault_set_forwarder(fault_forwarder_t forwarder);

/* In the VMM that runs the guest's devices: handles an access another VMM
 * forwarded, updating its registers and setting its success. */
void fault_handle_forwarded(struct fault_forward *forward);

/* Completes the access this VMM forwarded, and resumes its vCPU. */
bool fault_complete_forwarded(const struct fault_forward *forward);

/* Drops the access this VMM forwarded, as when INIT resets the vCPU. */
void fault_cancel_forwarded(void);