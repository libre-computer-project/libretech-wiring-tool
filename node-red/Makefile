# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Libre Computer Project contributors
#
# make            build the native module for every architecture, and copy the pin maps
# make test       host tests (no GPIO hardware needed)
# make pack       npm package in build/

NODE_INC ?= /usr/include/node
CC_arm64 ?= aarch64-linux-gnu-gcc
CC_arm   ?= arm-linux-gnueabihf-gcc
CC_x64   ?= x86_64-linux-gnu-gcc
CFLAGS   ?= -O2 -g0
ARCHS    := arm64 arm x64
MODULES  := $(ARCHS:%=prebuilds/linux-%/gpio.node)
MAPS     := $(patsubst ../libre-computer/%,boards/%,$(wildcard ../libre-computer/*/gpio.map))

.PHONY: all test pack clean
all: $(MODULES) $(MAPS)

prebuilds/linux-%/gpio.node: src/gpio.c
	@mkdir -p $(@D)
	$(CC_$*) $(CFLAGS) -Wall -Wextra -Werror -std=gnu11 -fPIC -shared -pthread \
		-fvisibility=hidden -I$(NODE_INC) -Wl,-z,relro,-z,now -s -o $@ $<

boards/%/gpio.map: ../libre-computer/%/gpio.map
	@mkdir -p $(@D)
	cp -L $< $@

test: all
	node --test test/*.test.js

pack: all
	@mkdir -p build
	npm pack --pack-destination build

clean:
	rm -rf prebuilds boards build
