<!--
     Copyright 2026, UNSW
     SPDX-License-Identifier: CC-BY-SA-4.0
-->

# One VMM per vCPU on x86

Two VMMs share one guest's RAM and each run one of its vCPUs. vmm0 runs the
guest's devices, and vmm1 forwards its vCPU's device accesses to it. A tiny
guest's BSP starts its AP with INIT and Startup IPIs, and the AP enters long
mode as Linux's trampoline does, then prints a line through COM1 and reads
the I/O APIC, both of which only vmm0 has. The BSP checks that CPUID gives
each CPU its own APIC ID and that the AP read the same I/O APIC version, and
prints the AP's counter as it moves. It checks that each CPU kept its own
IA32_KERNEL_GS_BASE, XMM0 and CR2, which the guest writes without VM exits.
It then sends the running AP fixed IPIs
by physical ID, by logical ID and to all but itself, an NMI, and INIT and
Startup IPIs again, and checks each arrives. Then one result line:

```
GUEST|RESULT: PASS, both CPUs ran
```

A FAIL line says which check failed. No result line means the BSP never
finished.

Under Bochs with the uni-core kernel (`MICROKIT_CONFIG=debug`), the CR2
check fails: seL4 does not keep a vCPU's CR2, which the VMCS does not hold,
when it switches between vCPUs on one core. This is not yet checked with
KVM. A page fault on one vCPU can then be
handled at the other's fault address; Linux with 2 vCPUs had user processes
segfault under load because of it. With a multi-core kernel
(`MICROKIT_CONFIG=smp-debug`), each VMM runs on a core of its own, so no
two vCPUs share a CR2, and the test passes.

`GUEST_FLAGS="-DBSP_EXITS -DAP_EXITS"` adds a CPUID, which always traps to
the VMM, to each CPU's busy loop. Without it, the result depends on seL4
preempting a vCPU that spins without trapping.

With KVM, both builds passed at commit 6ee790e and a3279ac (one run each,
one core). Stock Bochs fails the default build: on VM entry it recomputes
which interrupts EFLAGS.IF blocks only when IF changes, so a guest entered
with IF clear, from a host with IF clear, stays blocked although
'External-interrupt exiting' is set. seL4 is then never preempted out of a
guest that spins without trapping. `bochs-vmentry-interrupt-mask.patch`
fixes this; with it the default build passes under Bochs too.

## Building

```sh
make MICROKIT_BOARD=x86_64_generic_vtx MICROKIT_SDK=/path/to/sdk
```

`NUM_VCPUS` sets the number of vCPUs, and so of VMMs, from 1 to 8; it
defaults to 2. `GUEST=linux` boots the simple example's Linux and initrd
instead of the tiny test, with every vCPU in the MADT:

```sh
make MICROKIT_BOARD=x86_64_generic_vtx MICROKIT_SDK=/path/to/sdk \
    BUILD_DIR=build-linux4 GUEST=linux NUM_VCPUS=4
```

Linux should report `smp: Brought up 1 node, 4 CPUs` and reach the login
prompt. Under patched Bochs with the uni-core kernel it did with 1, 2 and 4
vCPUs, but see the CR2 problem above. With the multi-core kernel under
Bochs, Linux panics in its entry code once Bochs has two cores, even with
one vCPU and so one VMM; with one core it does not. Whether Bochs or seL4 is
at fault is not known yet.

## Running with KVM

This needs an Intel host with VT-x and nested virtualisation.

```sh
make MICROKIT_BOARD=x86_64_generic_vtx MICROKIT_SDK=/path/to/sdk qemu
make MICROKIT_BOARD=x86_64_generic_vtx MICROKIT_SDK=/path/to/sdk \
    BUILD_DIR=build-exits GUEST_FLAGS="-DBSP_EXITS -DAP_EXITS" qemu
```

## Running with Bochs

Without KVM, Bochs emulates VT-x. It must be built with VMX and, for the
default build to pass, with `bochs-vmentry-interrupt-mask.patch`. For a
multi-core kernel, it also needs `--enable-smp` and
`bochs-init-sipi-order.patch`: seL4 sends a Startup IPI straight after an
INIT, and Bochs drops it because it has not yet acted on the INIT. The
patches are against Bochs 3.0 and apply to its master as of December 2026:

```sh
patch -p1 < /path/to/libvmm/examples/x86_smp/bochs-vmentry-interrupt-mask.patch
patch -p1 < /path/to/libvmm/examples/x86_smp/bochs-init-sipi-order.patch
cd bochs
./configure --enable-x86-64 --enable-vmx=2 --enable-avx --enable-pci --enable-smp --with-nogui
make && make install
```

Boot the image from a GRUB ISO:

```sh
mkdir -p iso/boot/grub
cp build/sel4_32.elf build/loader.img iso/
cat > iso/boot/grub/grub.cfg <<EOF
set timeout=0
serial --unit=0 --speed=115200
terminal_output serial
menuentry "sel4" {
  multiboot /sel4_32.elf
  module /loader.img
  boot
}
EOF
grub-mkrescue -o boot.iso iso
cat > bochsrc <<EOF
megs: 2048
cpu: model=corei7_skylake_x, count=2, ips=200000000, reset_on_triple_fault=0
display_library: nogui
ata0-master: type=cdrom, path=boot.iso, status=inserted
boot: cdrom
com1: enabled=1, mode=file, dev=serial.log
clock: sync=none, time0=local
EOF
bochs -q -f bochsrc
```

`count` is the number of cores: 1 for the uni-core kernel, and at least
`NUM_VCPUS` for a multi-core one. The guest's output goes to `serial.log`
and takes a few minutes to appear.
