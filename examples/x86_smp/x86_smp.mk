#
# Copyright 2026, UNSW
#
# SPDX-License-Identifier: BSD-2-Clause
#

MICROKIT_TOOL ?= $(MICROKIT_SDK)/bin/microkit

BOARD_DIR := $(MICROKIT_SDK)/board/$(MICROKIT_BOARD)/$(MICROKIT_CONFIG)
ARCH := ${shell grep 'CONFIG_SEL4_ARCH  ' $(BOARD_DIR)/include/kernel/gen_config.h | cut -d' ' -f4}
SYSTEM_DIR := $(EXAMPLE_DIR)/board/$(MICROKIT_BOARD)
SYSTEM_FILE := $(SYSTEM_DIR)/x86_smp.system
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

CFLAGS := \
	  -ffreestanding \
	  -g3 -O3 -Wall \
	  -Wno-unused-function \
	  -DBOARD_$(MICROKIT_BOARD) \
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

vmm.elf: vmm.o guest.o libvmm.a
	$(LD) $(LDFLAGS) $^ $(LIBS) -o $@

all: loader.img

-include vmm.d

$(IMAGES): libvmm.a libsddf_util_debug.a

$(IMAGE_FILE) $(REPORT_FILE): $(IMAGES) $(SYSTEM_FILE)
	$(MICROKIT_TOOL) $(SYSTEM_FILE) --search-path $(BUILD_DIR) --board $(MICROKIT_BOARD) --config $(MICROKIT_CONFIG) -o $(IMAGE_FILE) -r $(REPORT_FILE)

vmm.o: $(EXAMPLE_DIR)/vmm.c $(CHECK_FLAGS_BOARD_MD5)
	$(CC) $(CFLAGS) -c -o $@ $<

guest.o: $(EXAMPLE_DIR)/guest.S
	$(CC) -c $(ARCH_FLAGS) $(GUEST_FLAGS) $< -o $@

include $(LIBVMM)/vmm.mk

qemu: $(IMAGE_FILE)
	qemu-system-x86_64 -accel kvm -m 512M \
			-cpu host,+fsgsbase,+pdpe1gb,+xsaveopt,+xsave,+vmx,+vme \
			-kernel sel4_32.elf -initrd $(IMAGE_FILE) -nographic

clean::
	$(RM) -f *.elf .depend*
