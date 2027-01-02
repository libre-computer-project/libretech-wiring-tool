# SPDX-License-Identifier: GPL-2.0-only
DTC	?= dtc
DTC_OPTIONS	?= -@ -q
PREFIX ?= $(DESTDIR)/opt/librecomputer/libretech-wiring-tool
UDEV_DIR ?= $(DESTDIR)/usr/lib/udev/rules.d
SYSUSERS_DIR ?= $(DESTDIR)/usr/lib/sysusers.d

# LBS invokes: make BOARD_NAME=<lwt-board>
# Accept BOARD= as an alias (historical LBS comment; same meaning).
BOARD_FILTER := $(or $(BOARD_NAME),$(BOARD))

ifneq ($(BOARD_FILTER),)
  BOARD_DT := libre-computer/$(BOARD_FILTER)/dt
  ifeq ($(wildcard $(BOARD_DT)/.),)
    $(error LWT: no dt/ directory for BOARD_NAME=$(BOARD_FILTER) (expected $(BOARD_DT)))
  endif
  # Whole-dir symlink boards (e.g. aml-s905x-cc-v2/dt -> ../aml-s905x-cc/dt)
  # must compile the real tree: the pattern rules no-op when $(@D) is a
  # symlink, and LBS copies .dtbo via the symlink path either way.
  BOARD_DT_REAL := $(shell if [ -L "$(BOARD_DT)" ]; then readlink -f "$(BOARD_DT)"; else echo "$(BOARD_DT)"; fi)
  DT_DTS := $(wildcard $(BOARD_DT_REAL)/*.dts)
  ifeq ($(DT_DTS),)
    $(error LWT: no .dts overlays under $(BOARD_DT_REAL) (BOARD_NAME=$(BOARD_FILTER)))
  endif
else
  DT_DTS_ALL := $(wildcard libre-computer/*/dt/*.dts)
  # Whole-dir symlink boards (aml-s905x-cc-v2/dt -> ../aml-s905x-cc/dt) are
  # compiled once, through the real directory. Listing them too made two
  # targets write the same .pre.dts/.dtbo under -j and lost overlays.
  DT_DIRS_LINKED := $(shell for d in libre-computer/*/dt; do if [ -L "$$d" ]; then echo "$$d"; fi; done)
  DT_DTS := $(filter-out $(addsuffix /%,$(DT_DIRS_LINKED)),$(DT_DTS_ALL))
endif

# Same-dir alias .dts → .dtbo symlinks. Cross-dir .dts symlinks compile locally.
# Avoid `case`/`;;` inside $(shell) — make/sh mangles them into the recipe.
DT_DTS_REAL := $(shell for f in $(DT_DTS); do if [ ! -L "$$f" ]; then echo "$$f"; elif echo "$$(readlink "$$f")" | grep -q /; then echo "$$f"; fi; done)
DT_DTS_SYM  := $(shell for f in $(DT_DTS); do if [ -L "$$f" ] && ! echo "$$(readlink "$$f")" | grep -q /; then echo "$$f"; fi; done)
DTOS_REAL   := $(patsubst %.dts,%.dtbo,$(DT_DTS_REAL))
DTOS_SYM    := $(patsubst %.dts,%.dtbo,$(DT_DTS_SYM))
DTOS        := $(DTOS_REAL) $(DTOS_SYM)

DESTGPIOMAPS	:= $(patsubst %,$(PREFIX)/%,$(wildcard libre-computer/*/gpio.map))
DESTDTMAPS	:= $(patsubst %,$(PREFIX)/%,$(wildcard libre-computer/*/dt.map))
DESTDTOCFG	:= $(patsubst %,$(PREFIX)/%,$(wildcard libre-computer/*/dt.config))
DESTBOOTCFG	:= $(patsubst %,$(PREFIX)/%,$(wildcard libre-computer/*/boot.config))
DESTGPIOCFG	:= $(patsubst %,$(PREFIX)/%,$(wildcard libre-computer/*/gpio.config))
# lgpio debug sources the GPIO_DEBUG_PATH named in gpio.config, relative to
# the install root.
DESTGPIODBG	:= $(patsubst %,$(PREFIX)/%,$(wildcard vendor/*/*/gpio_debug))
# Derived from the build targets, not a parse-time wildcard of built files, so
# `make install` on a clean tree builds and installs every overlay. The .dts
# sources are installed beside them: ldto reads Summary:/Pins:/Resource-*
# from <board>/dt/<name>.dts at run time.
DESTDTBOS	:= $(addprefix $(PREFIX)/,$(DTOS))
DESTDTS		:= $(addprefix $(PREFIX)/,$(DT_DTS))
# Per-board auto-dependency tables (consumer -> provider).
ifneq ($(BOARD_FILTER),)
  DEPS_FILES := libre-computer/$(BOARD_FILTER)/dt.deps
else
  DEPS_BOARDS := $(sort $(foreach d,$(DT_DTS_ALL),$(word 2,$(subst /, ,$(d)))))
  DEPS_FILES := $(addprefix libre-computer/,$(addsuffix /dt.deps,$(DEPS_BOARDS)))
endif

.PHONY : clean install-lgpio install-ldto install deps check check-strict check-fdtoverlay check-conflicts check-pinmux check-rails check-self-test check-overlay-pins check-overlay-schema check-ldto check-stacking base-dtbs

# Integrity + gpio.map accuracy (lgpio pinout). Warnings only — does not fail the build.
# Use `make check-strict` or scripts/* --strict in CI if desired.
# fdtoverlay smoke needs base DTBs: `make base-dtbs LINUX=<kernel tree>` makes
# them, or set LWT_DTB_DIR. Missing bases SKIP under check and fail check-strict.
# check-conflicts: host ldto pin/resource matrix (no board); || true under make check.
# check-pinmux: gpio.map Desc vs the SoC pinctrl driver's mux table. Needs a
# kernel source tree (--linux, else auto-search) and walks it, so it is NOT in
# `all` or `check` -- run it when a map's alt-function list changes.
# check-rails: the same script's --rails half -- Chip (rail class) vs Ref (net
# name) on supply/ground rows. Reads only the maps, so unlike check-pinmux it IS
# in `check`, and it hard-fails there: four boards published a 3.3V supply as
# ground for four years because no checker ran on those rows at all. It also
# checks every board's Pad against the datasheet ball in the claude repo's
# extracts (reported UNAUDITED, not failed, when an extract is absent).
# check-overlay-pins: what each overlay actually muxes (pinctrl groups, GPIO
# and interrupt specifiers, resolved on the applied DTB) against its Pins:
# header, and against the SoC package's real pads. Needs base DTBs and, for
# Amlogic pinctrl group tables, a kernel tree -- so like check-pinmux it is
# not in `check`; its self-test is.
# check-stacking: every pair of overlays on every board -- do two contend for
# something ldto's conflict gate does not see -- and each overlay against the
# kernel's own run-time rules. Same needs as check-overlay-pins.
CHECK_STACKING := python3 scripts/check-stacking.py
LINUX_ARG := $(if $(LINUX),--linux $(LINUX))
CHECK_LWT := python3 scripts/check-lwt.py
CHECK_OVERLAY_PINS := python3 scripts/check-overlay-pins.py
CHECK_DRIVERS := python3 scripts/check-drivers.py
# check-overlay-schema: dt-validate (dtschema) per overlay against the kernel's
# bindings, reporting only errors the overlay adds. Needs SCHEMA=<processed
# schema json>; reports, never gates (much of it is binding hygiene).
CHECK_OVERLAY_SCHEMA := python3 scripts/check-overlay-schema.py
CHECK_FDT := python3 scripts/check-fdtoverlay.py
CHECK_CONFLICTS := bash scripts/check-conflicts.sh
CHECK_PINMUX := python3 scripts/check-pinmux.py
# Runs ON a board against the live kernel; only its self-test runs here.
VERIFY_GPIO := python3 scripts/verify-gpio-map.py
ifneq ($(BOARD_FILTER),)
  CHECK_LWT_ARGS := --board $(BOARD_FILTER)
  CHECK_FDT_ARGS := --board $(BOARD_FILTER)
  CHECK_PINMUX_ARGS := --board $(BOARD_FILTER)
  CHECK_CONFLICTS_ARGS := --board $(BOARD_FILTER)
else
  CHECK_LWT_ARGS :=
  CHECK_FDT_ARGS :=
  CHECK_PINMUX_ARGS :=
  # Default matrix board when make check is unscoped
  CHECK_CONFLICTS_ARGS := --board aml-s905x-cc
endif

all: $(DTOS_REAL) $(DTOS_SYM) $(DEPS_FILES)
	@$(CHECK_LWT) $(CHECK_LWT_ARGS) || true
	@$(CHECK_FDT) $(CHECK_FDT_ARGS) || true
	@$(CHECK_CONFLICTS) $(CHECK_CONFLICTS_ARGS) || true
	@$(CHECK_PINMUX) $(CHECK_PINMUX_ARGS) --rails || true

# check-self-test: drive the map checkers and the on-board verifier against
# their own case tables. It reads no board file, so it is fast and always
# runnable -- and it is the only thing that answers "would this checker still
# fail if the defect came back?". It hard-fails: a checker that cannot fire is
# worse than no checker.
check: check-self-test check-maps check-rails check-fdtoverlay check-conflicts check-ldto check-overlay-pins-warn

# check-ldto: the ldto merge/reset/edit lifecycle in a scratch system root
# (simulated boots: override DTB if present, else the built-in DT). Needs the
# aml-s905x-cc overlays built and its base DTB (LWT_BASE_DTB); SKIPs otherwise.
check-ldto: $(DTOS)
	bash test/ldto-merge-lifecycle.sh

check-self-test:
	$(CHECK_LWT) --self-test
	$(CHECK_PINMUX) --self-test
	$(CHECK_FDT) --self-test
	$(CHECK_OVERLAY_PINS) --self-test
	$(CHECK_DRIVERS) --self-test
	$(CHECK_STACKING) --self-test
	$(CHECK_OVERLAY_SCHEMA) --self-test
	$(VERIFY_GPIO) --self-test
	bash test/gpio/reset-pin.sh

check-maps:
	$(CHECK_LWT) $(CHECK_LWT_ARGS) || true

check-fdtoverlay:
	$(CHECK_FDT) $(CHECK_FDT_ARGS) || true

check-conflicts:
	$(CHECK_CONFLICTS) $(CHECK_CONFLICTS_ARGS) || true

check-pinmux:
	$(CHECK_PINMUX) $(CHECK_PINMUX_ARGS) || true

check-rails:
	$(CHECK_PINMUX) $(CHECK_PINMUX_ARGS) --rails

check-overlay-pins:
	$(CHECK_OVERLAY_PINS) $(CHECK_PINMUX_ARGS) $(LINUX_ARG)

check-overlay-pins-warn:
	$(CHECK_OVERLAY_PINS) $(CHECK_PINMUX_ARGS) $(LINUX_ARG) || true

check-drivers:
	$(CHECK_DRIVERS) $(CHECK_PINMUX_ARGS) $(LINUX_ARG)

check-stacking: $(DTOS) $(DEPS_FILES)
	$(CHECK_STACKING) $(CHECK_PINMUX_ARGS) $(LINUX_ARG)

base-dtbs:
	python3 scripts/base-dtbs.py $(LINUX_ARG)

check-overlay-schema:
	$(CHECK_OVERLAY_SCHEMA) $(CHECK_PINMUX_ARGS) --schema "$(SCHEMA)"

check-strict:
	$(CHECK_LWT) $(CHECK_LWT_ARGS) --strict
	$(CHECK_PINMUX) $(CHECK_PINMUX_ARGS) --rails
	$(CHECK_FDT) $(CHECK_FDT_ARGS) --strict --require-base
	$(CHECK_CONFLICTS) $(CHECK_CONFLICTS_ARGS)

deps: $(DEPS_FILES)

# dt.deps is generated from .dts (not .dtbo); rebuild when sources change.
# The .dts files must be prerequisites for that to hold: with only the script
# listed, a new Resource-requires/-provides token never reached dt.deps.
# Secondary expansion lets the pattern stem name the board's dt/ directory.
# X.pre.dts is filtered out: the .dtbo rule's transient preprocessor output, in
# the same directory while X compiles. Under make -j the wildcard caught one and
# the compile deleted it before dt.deps was considered ("No rule to make target
# '.../spi-0-1cs-spidev.pre.dts', needed by '.../dt.deps'"). The pattern is a
# variable: a literal % in a pattern rule's prerequisites is replaced by the
# stem first, so `filter-out %.pre.dts` would filter out <board>.pre.dts only.
PRE_DTS := %.pre.dts
.SECONDEXPANSION:
libre-computer/%/dt.deps: scripts/overlay-deps.py $$(filter-out $$(PRE_DTS),$$(wildcard libre-computer/$$*/dt/*.dts))
	@dt=libre-computer/$*/dt; 	if [ -L "$$dt" ]; then dt=$$(readlink -f "$$dt"); fi; 	python3 scripts/overlay-deps.py "$$dt" -o $@

ifneq ($(strip $(DTOS_SYM)),)
$(DTOS_SYM): $(DTOS_REAL)
endif

# Real / cross-dir sources: cpp + dtc. Same-dir symlink .dts: .dtbo symlink only.
# One shell per recipe so the symlinked-dir guard really ends the recipe, and
# a cpp or dtc failure fails the target and leaves no partial output behind.
DTO_COMPILE = $(CC) -E -nostdinc -Iinclude -x assembler-with-cpp -undef -o $*.pre.dts $< \
		|| { rm -f $*.pre.dts $@; exit 1; }; \
	echo "DTC	$*.pre.dts"; \
	$(DTC) $(DTC_OPTIONS) -I dts -O dtb -o $@ $*.pre.dts \
		|| { rm -f $*.pre.dts $@; exit 1; }; \
	rm -f $*.pre.dts

%.dtbo: %.dts
	@if [ -L $(@D) ]; then \
		exit 0; \
	elif [ -L "$<" ]; then \
		target=$$(readlink "$<"); \
		case "$$target" in \
		*/*) \
			echo "CC	$< (via $$target)"; \
			$(DTO_COMPILE); \
			;; \
		*) \
			ln -fns "$${target%.dts}.dtbo" $@; \
			echo "LN	$@ -> $${target%.dts}.dtbo"; \
			;; \
		esac; \
	else \
		echo "CC	$<"; \
		$(DTO_COMPILE); \
	fi

clean:
	rm -f $(DTOS) $(patsubst %.dtbo,%.pre.dts,$(DTOS)) $(DEPS_FILES)

boarddirs:
	mkdir -p $(PREFIX) $(patsubst %,$(PREFIX)/%,$(wildcard libre-computer/*))

dtodirs: boarddirs
	@for dtodir in $(wildcard libre-computer/*/dt); do \
		if [ -L $$dtodir ]; then \
			ln -fns $$(readlink $$dtodir) $(PREFIX)/$$dtodir; \
		else \
			if [ -L $(PREFIX)/$$dtodir ]; then rm -f $(PREFIX)/$$dtodir; fi; \
			mkdir -p $(PREFIX)/$$dtodir; \
		fi \
	done

$(PREFIX)/libre-computer/%/gpio.map: boarddirs
	@if [ -L $(patsubst $(PREFIX)/%,%,$@) ]; then \
		ln -fns $$(readlink $(patsubst $(PREFIX)/%,%,$@)) $@; \
	else \
		install -p -m 644 $(patsubst $(PREFIX)/%,%,$@) $@; \
	fi

$(PREFIX)/libre-computer/%/gpio.config: boarddirs
	install -p -m 644 $(patsubst $(PREFIX)/%,%,$@) $@

$(PREFIX)/vendor/%/gpio_debug:
	install -D -p -m 644 $(patsubst $(PREFIX)/%,%,$@) $@

install-lgpio: boarddirs $(DESTGPIOMAPS) $(DESTGPIOCFG) $(DESTGPIODBG)
	install -p -m 755 lgpio $(PREFIX)
	install -D -p -m 644 packaging/udev/60-libre-computer-gpio.rules $(UDEV_DIR)/60-libre-computer-gpio.rules
	install -D -p -m 644 packaging/sysusers/libre-computer-gpio.conf $(SYSUSERS_DIR)/libre-computer-gpio.conf

$(PREFIX)/libre-computer/%/dt.map: boarddirs
	@if [ -L $(patsubst $(PREFIX)/%,%,$@) ]; then \
		ln -fns $$(readlink $(patsubst $(PREFIX)/%,%,$@)) $@; \
	else \
		install -p -m 644 $(patsubst $(PREFIX)/%,%,$@) $@; \
	fi

$(PREFIX)/libre-computer/%/dt.config: boarddirs
	install -p -m 644 $(patsubst $(PREFIX)/%,%,$@) $@

$(PREFIX)/libre-computer/%/boot.config: boarddirs
	install -p -m 644 $(patsubst $(PREFIX)/%,%,$@) $@

# Prerequisite on the built overlay so install never runs ahead of the build.
# Whole-dir symlink boards are not in DESTDTBOS/DESTDTS; dtodirs links their
# dt/ to the real one, and the guard below stops a write through that link.
$(PREFIX)/libre-computer/%.dtbo: libre-computer/%.dtbo | boarddirs dtodirs
	@src=$(patsubst $(PREFIX)/%,%,$@); \
	srcdts=$${src%.dtbo}.dts; \
	if [ -L $(@D) ]; then \
		exit 0; \
	elif [ -L "$$srcdts" ]; then \
		target=$$(readlink "$$srcdts"); \
		case "$$target" in \
		*/*) install -p -m 644 "$$src" $@ ;; \
		*) ln -fns "$${target%.dts}.dtbo" $@ ;; \
		esac; \
	elif [ -L "$$src" ]; then \
		ln -fns $$(readlink "$$src") $@; \
	else \
		install -p -m 644 "$$src" $@; \
	fi

# Overlay sources beside the .dtbo (ldto's Summary/Pins/Resource-* source).
# A same-dir alias stays a relative symlink; a cross-dir one is copied.
$(PREFIX)/libre-computer/%.dts: libre-computer/%.dts | boarddirs dtodirs
	@if [ -L $(@D) ]; then \
		exit 0; \
	elif [ -L "$<" ] && ! readlink "$<" | grep -q /; then \
		ln -fns "$$(readlink "$<")" $@; \
	else \
		install -p -m 644 "$<" $@; \
	fi

install-ldto: boarddirs $(DESTDTOCFG) $(DESTBOOTCFG) $(DESTDTMAPS) $(DESTDTBOS) $(DESTDTS) $(DEPS_FILES)
	install -p -m 755 ldto $(PREFIX)
	install -d -m 755 $(PREFIX)/scripts
	install -p -m 755 scripts/overlay-deps.py $(PREFIX)/scripts/overlay-deps.py
	@for f in $(DEPS_FILES); do 		if [ -f "$$f" ]; then 			install -p -m 644 "$$f" $(PREFIX)/$$f; 		fi; 	done

install: install-lgpio install-ldto

# --- SBOM / REUSE (optional; needs `reuse` from https://reuse.software/) ---
# Install: pipx install reuse   OR   python3 -m venv .venv && .venv/bin/pip install reuse
REUSE ?= reuse

.PHONY: reuse-lint sbom

reuse-lint:
	$(REUSE) lint

# The SBOM describes the committed tree: reuse runs on an export of HEAD, so
# untracked files and uncommitted edits in the working tree never enter it.
sbom:
	@set -e; tmp=$$(mktemp -d "$$HOME/local/build/lwt-sbom-XXXXXX"); \
	trap 'rm -rf "$$tmp"' EXIT; \
	git archive HEAD | tar -x -C "$$tmp"; \
	rm -f "$$tmp/sbom.spdx"; \
	(cd "$$tmp" && $(REUSE) spdx -o sbom.spdx); \
	cp "$$tmp/sbom.spdx" sbom.spdx
	@echo "Wrote sbom.spdx (SPDX SBOM of HEAD). Re-run after license changes."

