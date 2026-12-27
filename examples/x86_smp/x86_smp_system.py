#!/usr/bin/env python3
#
# Copyright 2026, UNSW
#
# SPDX-License-Identifier: BSD-2-Clause
#
"""Writes the Microkit system file: one VMM per vCPU, all sharing guest RAM."""

import argparse

COPYRIGHT = """<!--
 Copyright 2026, UNSW (ABN 57 195 873 179)
 SPDX-License-Identifier: BSD-2-Clause
-->"""

# vmmN's end of its channel to vmmM is PEER_CH_BASE + M, as vmm.c expects.
PEER_CH_BASE = 10
# vmm0's channel for the COM1 IRQ, as vmm.c expects.
SERIAL_IRQ_CH = 1


def system(num_vcpus: int, guest_ram_size: int, serial_irq: bool, core_per_vcpu: bool) -> str:
    lines = ['<?xml version="1.0" encoding="UTF-8"?>', COPYRIGHT, "<system>"]
    lines += [
        '    <memory_region name="tsc_bootinfo" size="0x1000" prefill_bootinfo="x86_tsc_freq" />',
        f'    <memory_region name="guest_ram" size="{guest_ram_size:#x}" />',
        '    <memory_region name="smp_shared" size="0x4000" />',
    ]
    for i in range(num_vcpus):
        role = ("the bootstrap processor. It runs the guest's devices"
                if i == 0 else "started by the guest with INIT and Startup IPIs")
        lines += [
            "",
            f"    <!-- Runs the guest's vCPU with APIC ID {i}, {role}. -->",
            f'    <protection_domain name="vmm{i}" priority="100" stack_size="0x2000"'
            + (f' cpu="{i}">' if core_per_vcpu else ">"),
            '        <program_image path="vmm.elf" />',
            '        <map mr="tsc_bootinfo" vaddr="0x70000000" perms="r" setvar_vaddr="tsc_bootinfo_vaddr" />',
            '        <map mr="guest_ram" vaddr="0x80000000" perms="rw" setvar_vaddr="guest_ram_vaddr" />',
            '        <map mr="smp_shared" vaddr="0x90000000" perms="rw" setvar_vaddr="smp_shared_vaddr" />',
            f'        <virtual_machine name="cpu{i}">',
            '            <vcpu id="0" />',
            '            <map mr="guest_ram" vaddr="0" perms="rwx" cached="true" />',
            "        </virtual_machine>",
        ]
        if i == 0:
            lines += [
                "        <!-- Passthrough COM1 serial port -->",
                '        <ioport id="0" addr="0x3f8" size="8" />',
            ]
            if serial_irq:
                lines += [
                    "        <!-- COM1 serial port IRQ -->",
                    f'        <irq pin="4" vector="41" id="{SERIAL_IRQ_CH}" ioapic="0" trigger="edge" />',
                ]
        lines.append("    </protection_domain>")
    lines += ["", f"    <!-- vmmN's end of its channel to vmmM is {PEER_CH_BASE} + M -->"]
    for i in range(num_vcpus):
        for j in range(i + 1, num_vcpus):
            lines += [
                "    <channel>",
                f'        <end pd="vmm{i}" id="{PEER_CH_BASE + j}" />',
                f'        <end pd="vmm{j}" id="{PEER_CH_BASE + i}" />',
                "    </channel>",
            ]
    lines.append("</system>")
    return "\n".join(lines) + "\n"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--num-vcpus", type=int, required=True)
    parser.add_argument("--guest-ram-size", type=lambda s: int(s, 0), required=True)
    parser.add_argument("--serial-irq", action="store_true")
    # seL4 does not keep a vCPU's CR2 when it switches between vCPUs on one
    # core, so a page fault on one vCPU can be taken at the other's address.
    # With a core each, no two vCPUs share one.
    parser.add_argument("--core-per-vcpu", action="store_true", help="run vmmN on core N")
    parser.add_argument("--output", required=True)
    args = parser.parse_args()
    if not 1 <= args.num_vcpus <= 8:
        parser.error("--num-vcpus must be between 1 and 8")
    with open(args.output, "w") as f:
        f.write(system(args.num_vcpus, args.guest_ram_size, args.serial_irq, args.core_per_vcpu))


if __name__ == "__main__":
    main()
