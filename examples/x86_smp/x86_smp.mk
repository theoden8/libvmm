#
# Copyright 2026, UNSW
#
# SPDX-License-Identifier: BSD-2-Clause
#

MICROKIT_TOOL ?= $(MICROKIT_SDK)/bin/microkit
PYTHON ?= python3

BOARD_DIR := $(MICROKIT_SDK)/board/$(MICROKIT_BOARD)/$(MICROKIT_CONFIG)
ARCH := ${shell grep 'CONFIG_SEL4_ARCH  ' $(BOARD_DIR)/include/kernel/gen_config.h | cut -d' ' -f4}
# The guest: "tiny", a test of the two CPUs in guest.S, or "linux".
GUEST ?= tiny
NUM_VCPUS ?= 2
SYSTEM_FILE := x86_smp.system
IMAGE_FILE := loader.img
REPORT_FILE := report.txt

SDDF_CUSTOM_LIBC := 1

TOOLCHAIN ?= clang

SUPPORTED_BOARDS := x86_64_generic_vtx

ifneq ($(MICROKIT_BOARD),x86_64_generic_vtx)
$(error Unsupported MICROKIT_BOARD given)
endif

vpath %.c $(LIBVMM) $(EXAMPLE_DIR)

IMAGES := vmm.elf

ARCH_FLAGS := -target x86_64-unknown-elf -march=x86-64-v2

ifeq ($(GUEST),tiny)
GUEST_RAM_SIZE := 0x1000000
GUEST_OBJS := guest.o
SYSTEM_FLAGS :=
else ifeq ($(GUEST),linux)
GUEST_RAM_SIZE := 0x10000000
GUEST_OBJS := images.o
SYSTEM_FLAGS := --serial-irq
LINUX ?= ad68a1c839149465454d059b32fb2a3593404268-linux
INITRD ?= a0b53ecb5c7d68a1c89b843d3ad07508ba9af9a3-rootfs.cpio.gz
else
$(error GUEST must be tiny or linux)
endif

# With a multi-core kernel, each VMM, and so each vCPU, gets a core of its own.
ifneq ($(filter smp-%,$(MICROKIT_CONFIG)),)
SYSTEM_FLAGS += --core-per-vcpu
QEMU_SMP := -smp $(NUM_VCPUS)
endif

CFLAGS := \
	  -ffreestanding \
	  -g3 -O3 -Wall \
	  -Wno-unused-function \
	  -DBOARD_$(MICROKIT_BOARD) \
	  -DGUEST_$(GUEST) \
	  -DNUM_VCPUS=$(NUM_VCPUS) \
	  -DGUEST_RAM_SIZE=$(GUEST_RAM_SIZE) \
	  -I$(BOARD_DIR)/include \
	  -I$(LIBVMM)/include \
	  -I$(SDDF)/include \
	  -I$(SDDF)/include/sddf/util/custom_libc \
	  -I$(SDDF)/include/microkit \
	  -MD \
	  -MP \
	  $(ARCH_FLAGS)

LIBS := libsddf_util_debug.a

CHECK_FLAGS_BOARD_MD5 := .libvmm_board_cflags-$(shell echo -- $(CFLAGS) $(BOARD) $(MICROKIT_CONFIG) | shasum | sed 's/ *-//')

$(CHECK_FLAGS_BOARD_MD5):
	-rm -f .libvmm_board_cflags-*
	touch $@

vmm.elf: vmm.o $(GUEST_OBJS) libvmm.a
	$(LD) $(LDFLAGS) $^ $(LIBS) -o $@

all: loader.img

-include vmm.d

$(IMAGES): libvmm.a libsddf_util_debug.a

$(SYSTEM_FILE): $(EXAMPLE_DIR)/x86_smp_system.py $(CHECK_FLAGS_BOARD_MD5)
	$(PYTHON) $< --num-vcpus $(NUM_VCPUS) --guest-ram-size $(GUEST_RAM_SIZE) $(SYSTEM_FLAGS) --output $@

$(IMAGE_FILE) $(REPORT_FILE): $(IMAGES) $(SYSTEM_FILE)
	$(MICROKIT_TOOL) $(SYSTEM_FILE) --search-path $(BUILD_DIR) --board $(MICROKIT_BOARD) --config $(MICROKIT_CONFIG) -o $(IMAGE_FILE) -r $(REPORT_FILE)

vmm.o: $(EXAMPLE_DIR)/vmm.c $(CHECK_FLAGS_BOARD_MD5)
	$(CC) $(CFLAGS) -c -o $@ $<

guest.o: $(EXAMPLE_DIR)/guest.S
	$(CC) -c $(ARCH_FLAGS) $(GUEST_FLAGS) $< -o $@

${LINUX}:
	curl -L https://trustworthy.systems/Downloads/libvmm/images/${LINUX}.tar.gz -o $@.tar.gz
	mkdir -p linux_download_dir
	tar -xf $@.tar.gz -C linux_download_dir
	cp linux_download_dir/${LINUX}/bzImage ${LINUX}

${INITRD}:
	curl -L https://trustworthy.systems/Downloads/libvmm/images/${INITRD}.tar.gz -o $@.tar.gz
	mkdir -p initrd_download_dir
	tar xf $@.tar.gz -C initrd_download_dir
	cp initrd_download_dir/${INITRD}/rootfs.cpio.gz ${INITRD}

# The simple example's DSDT, which describes COM1.
vm_dsdt.aml: $(EXAMPLE_DIR)/../simple/board/$(MICROKIT_BOARD)/simple_dsdt.dsl
	$(IASL) -p $@ $^

images.o: $(LIBVMM)/tools/package_guest_images.S $(LINUX) $(INITRD) vm_dsdt.aml
	$(CC) -c -g3 -x assembler-with-cpp \
					-DGUEST_KERNEL_IMAGE_PATH=\"${LINUX}\" \
					-DGUEST_INITRD_IMAGE_PATH=\"${INITRD}\" \
					-DGUEST_DSDT_AML_PATH=\"vm_dsdt.aml\" \
					$(ARCH_FLAGS) \
					$(LIBVMM)/tools/package_guest_images.S -o $@

include $(LIBVMM)/vmm.mk

qemu: $(IMAGE_FILE)
	qemu-system-x86_64 -accel kvm -m 512M $(QEMU_SMP) \
			-cpu host,+fsgsbase,+pdpe1gb,+xsaveopt,+xsave,+vmx,+vme \
			-kernel sel4_32.elf -initrd $(IMAGE_FILE) -nographic

clean::
	$(RM) -f *.elf .depend*
