# Terminal — everyday build, verification, and install tasks.
#
# Xcode 27 is required (see CONTRIBUTING.md). If it is not the selected
# toolchain, point make at it for the whole run:
#
#   make build DEVELOPER_DIR=/Applications/Xcode-27.0.0-Beta.4.app/Contents/Developer
#
# On Linux the same two commands build and launch the GTK app instead: `make`
# builds it and `make run` starts it. That needs Swift 6.4 or later, Rust, and
# the GTK 4, libadwaita, GtkSourceView 5 and WebKitGTK 6.0 development
# packages; no Xcode.

PROJECT     := terminal.xcodeproj
SCHEME      := terminal
BRIDGE      := Vendor/alacritty-bridge/Cargo.toml
CORE        := TerminalCore
LINUX       := TerminalLinux
BRIDGE_ARCHIVE := Vendor/alacritty-bridge/target/release/libterminal_alacritty.a
LINUX_APP   := $(LINUX)/.build/debug/terminal-linux
HOST_OS     := $(shell uname -s)
DESTINATION ?= platform=macOS,arch=$(shell uname -m)
INSTALL_DIR ?= /Applications
DERIVED     ?= $(HOME)/Library/Developer/Xcode/DerivedData
# The e2e suite runs once per backend: the two surfaces implement one protocol
# separately, so only driving the default hides where they disagree.
E2E_BACKENDS ?= alacritty libghostty

# xcodebuild reads DEVELOPER_DIR from the environment, not the command line.
ifdef DEVELOPER_DIR
export DEVELOPER_DIR
endif

XCODEBUILD := xcodebuild -project $(PROJECT) -scheme $(SCHEME) -destination '$(DESTINATION)'

# Every target here builds unsigned, `install` included. Automatic signing falls
# back to an ad-hoc signature when there is no Developer ID, and an ad-hoc
# signature plus ENABLE_HARDENED_RUNTIME trips Library Validation: it demands a
# Team ID match that ad-hoc code can never satisfy, so dyld rejects the embedded
# Sparkle.framework and the app dies at launch. Unsigned builds carry no
# hardened runtime, so they run. Shipping builds are signed and notarized by
# scripts/release.ts (see RELEASING.md), never from here. To sign an install
# with your own identity anyway:
#
#   make install INSTALL_SIGNING=""
UNSIGNED        := CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO
BUILD_SIGNING   ?= $(UNSIGNED)
INSTALL_SIGNING ?= $(UNSIGNED)

# The product name differs per configuration ("Terminal Debug.app" vs
# "Terminal.app"), and derived data lives wherever Xcode put it, so the built
# bundle is resolved from the build settings rather than guessed.
define resolve_app
settings=$$($(XCODEBUILD) -configuration $(1) -showBuildSettings 2>/dev/null); \
dir=$$(printf '%s\n' "$$settings" | sed -n 's/^ *BUILT_PRODUCTS_DIR = //p'); \
name=$$(printf '%s\n' "$$settings" | sed -n 's/^ *WRAPPER_NAME = //p'); \
if [ -z "$$dir" ] || [ -z "$$name" ]; then \
	echo "make: could not resolve the built app from xcodebuild settings" >&2; exit 1; \
fi; \
app="$$dir/$$name"
endef

# A bare `make` builds on Linux, where there is one thing to build; on macOS it
# lists the targets, as it always has.
ifeq ($(HOST_OS),Linux)
.DEFAULT_GOAL := build
# swiftly and rustup install per user and are put on PATH by the login shell's
# profile, which a `make` started from a desktop launcher, an editor or a cron
# job never read. Their default locations are added when they exist, so the
# build finds the same toolchains either way.
LINUX_TOOLCHAINS := $(wildcard $(HOME)/.local/share/swiftly/bin $(HOME)/.cargo/bin)
ifneq ($(LINUX_TOOLCHAINS),)
empty :=
space := $(empty) $(empty)
export PATH := $(subst $(space),:,$(strip $(LINUX_TOOLCHAINS))):$(PATH)
endif
# swiftly finds its own configuration through HOME, which the display and
# install checks point at a throwaway directory: told where it really is, its
# `swift` still runs there.
ifneq ($(wildcard $(HOME)/.local/share/swiftly/config.json),)
export SWIFTLY_HOME_DIR ?= $(HOME)/.local/share/swiftly
endif

# What the Linux build needs, in one place. The floor is what the build is
# checked against before anything compiles (`linux-requirements`), so an
# older system stops with this table's line rather than with a compiler or
# linker error three modules in; "tested" is what CI and the maintainer's
# machine run. Ubuntu 22.04 on X11 is the target; Wayland is unverified.
#
#   what                    floor   tested
#   Swift                   6.4     6.4.3 (CI: swift:6.4.3-jammy)
#   Rust (cargo)            1.88    1.100 (CI: rustup's stable)
#   GTK 4          gtk4     4.6     4.6.9 (22.04)
#   libadwaita     -1       1.1     1.1.7
#   GtkSourceView  -5       5.4     5.4.1
#   WebKitGTK      -6.0     2.40    2.50.4 (22.04's -updates)
#   GLib           -2.0     2.72    2.72.4
#   libepoxy                1.5     1.5.10
#
# Swift 6.4 is the oldest the Linux app and its tests have been built with:
# Swift 6.2's compiler crashes building TerminalCore's tests, though 6.2 is
# still the manifests' tools version. Rust 1.88 is the newest `rust-version`
# among the bridge's locked dependencies; 2.40 is the first WebKitGTK with
# the 6.0 API.
LINUX_SWIFT_FLOOR := 6.4
LINUX_RUST_FLOOR := 1.88
LINUX_PKG_FLOORS := gtk4:4.6 libadwaita-1:1.1 gtksourceview-5:5.4 webkitgtk-6.0:2.40 glib-2.0:2.72 epoxy:1.5
# The Ubuntu 22.04 package that ships each module's runtime library: the
# Debian package (`make deb`) depends on each at least at the floor above.
LINUX_DEB_PACKAGES := gtk4:libgtk-4-1 libadwaita-1:libadwaita-1-0 gtksourceview-5:libgtksourceview-5-0 \
	webkitgtk-6.0:libwebkitgtk-6.0-4 glib-2.0:libglib2.0-0 epoxy:libepoxy0
export LINUX_PKG_FLOORS LINUX_DEB_PACKAGES
else
.DEFAULT_GOAL := help
endif
.PHONY: help deps build build-release run install uninstall deb \
        test test-swift test-rust test-web e2e e2e-remote lint fmt fmt-check \
        bridge-linux linux-requirements test-linux test-linux-display test-linux-smoke test-linux-install \
        web web-build dist clean clean-derived prune-derived

# A target defined once per platform is listed once, with the description of
# the definition this platform runs: each pair has the Linux one first.
HELP_PICK := $(if $(filter Linux,$(HOST_OS)),first,last)
help: ## Show this help
	@grep -hE '^[a-z][a-z0-9-]*:.*## ' $(MAKEFILE_LIST) \
		| awk -v pick=$(HELP_PICK) 'BEGIN {FS = ":.*## "} \
			!($$1 in text) {order[++n] = $$1} pick == "last" || !($$1 in text) {text[$$1] = $$2} \
			END {for (i = 1; i <= n; i++) printf "  \033[36m%-14s\033[0m %s\n", order[i], text[order[i]]}'

deps: ## Fetch submodules and JS dependencies
	git submodule update --init --recursive
	bun install

ifeq ($(HOST_OS),Linux)
# The app and the `terminal` command it puts on its panes' PATH; the
# package's checks and tests build with `make test-linux`.
build: bridge-linux ## Build the app (Debug)
	@$(relink_after_bridge)
	@test -f Vendor/libghostty-spm/Sources/GhosttyTheme/GhosttyThemeCatalog.swift || git submodule update --init --depth 1 Vendor/libghostty-spm
	swift build --package-path $(LINUX) --product terminal-linux
	swift build --package-path $(LINUX) --product terminal-cli
else
build: ## Build the app (Debug)
	$(XCODEBUILD) -configuration Debug $(BUILD_SIGNING) build
endif

ifeq ($(HOST_OS),Linux)
# What `make install` copies, without installing it.
build-release: bridge-linux ## Build the app and the `terminal` command (Release)
	@$(relink_after_bridge)
	$(LINUX_RELEASE) --product terminal-linux
	$(LINUX_RELEASE) --product terminal-cli
else
build-release: ## Build the app (Release)
	$(XCODEBUILD) -configuration Release $(BUILD_SIGNING) build
endif

# `open` hands the calling shell's environment to the app it launches. A shell
# running inside Terminal exports the CLI bridge, and the app treats an inherited
# bridge for its own bundle as "I was invoked as the `terminal` CLI" — so
# launching a build from a shell inside that same build would open a project in
# the running instance instead of starting the app. Dropping the bridge here
# makes `make run` mean "launch the app" wherever it is typed.
ifeq ($(HOST_OS),Linux)
# `make run ARGS="~/src/project"` opens that directory as a project; with no
# arguments the app restores the last session.
run: build ## Build and launch the app (Debug)
	$(LINUX_APP) $(ARGS)
else
run: build ## Build and launch the app (Debug)
	@$(call resolve_app,Debug); \
	echo "Launching $$app"; \
	env -u TERMINAL_CLI_STATE -u TERMINAL_CLI_TOKEN -u TERMINAL_CLI_BUNDLE open "$$app"
endif

ifeq ($(HOST_OS),Linux)
# For this user alone, with no root: the binaries in PREFIX/lib/terminal, the
# `terminal` command linked into PREFIX/bin, the files `AppResources` reads in
# PREFIX/share/terminal, and the desktop entry and icons in the user's data
# directory, written by the installed app itself. Every file and directory it
# creates is listed in PREFIX/share/terminal/install-manifest, and that list is
# all `make uninstall` removes; see scripts/install-linux.sh.
#
# PREFIX (~/.local unless given) reaches the script as data, through the
# environment, never spelled into a recipe line: there a backtick, a `$(` or
# a quote in a directory's name would run as shell. `$(value …)` keeps make
# from expanding a `$` in it, too, so it arrives as it was typed.
ifneq ($(filter command line environment environment override override,$(origin PREFIX)),)
export TERMINAL_INSTALL_PREFIX := $(value PREFIX)
else
export TERMINAL_INSTALL_PREFIX :=
endif
# The Swift runtime is linked in, so an installed app does not depend on the
# toolchain it was built with staying where it is: swiftly removes one when it
# moves to the next release.
LINUX_RELEASE := swift build --package-path $(LINUX) -c release --static-swift-stdlib
install: build-release ## Build Release and install into PREFIX (~/.local)
	bin=$$($(LINUX_RELEASE) --show-bin-path) && \
		scripts/install-linux.sh install "$${TERMINAL_INSTALL_PREFIX:-$$HOME/.local}" "$$bin"

uninstall: ## Remove what make install put in PREFIX
	scripts/install-linux.sh uninstall "$${TERMINAL_INSTALL_PREFIX:-$$HOME/.local}"

# The same files as `make install`, under /usr, as a Debian package for
# Ubuntu 22.04 that the release attaches beside the .dmg; see
# scripts/build-deb.sh. Written into build/, or DEB_DIR, as
# tigercosmos-terminal_<version>_<arch>.deb. VERSION, given on the command
# line, labels it (the release passes its tag); it must be MARKETING_VERSION,
# which is the default, or that with a +suffix or ~suffix. Both reach the
# script as data, as PREFIX does; VERSION only from the command line, so
# that a VERSION some other tool left in the environment cannot relabel a
# package.
ifeq ($(origin VERSION),command line)
export TERMINAL_DEB_VERSION := $(value VERSION)
else
export TERMINAL_DEB_VERSION :=
endif
ifneq ($(filter command line environment environment override override,$(origin DEB_DIR)),)
export TERMINAL_DEB_DIR := $(value DEB_DIR)
else
export TERMINAL_DEB_DIR :=
endif
deb: build-release ## Build Release and package it as a .deb in build/ (VERSION=, DEB_DIR=)
	bin=$$($(LINUX_RELEASE) --show-bin-path) && \
		sh scripts/build-deb.sh "$$bin" "$${TERMINAL_DEB_DIR:-build}"
else
deb: ## Linux only: the Debian package of the Linux app
	@echo "make deb is Linux-only: it packages the Linux app. On macOS the release's .dmg comes from scripts/build-dmg.ts." >&2; exit 1

install: ## Build Release and install into /Applications
	$(XCODEBUILD) -configuration Release $(INSTALL_SIGNING) build
	@$(call resolve_app,Release); \
	echo "Installing $$app -> $(INSTALL_DIR)/$$name"; \
	rm -rf "$(INSTALL_DIR)/$$name"; \
	ditto "$$app" "$(INSTALL_DIR)/$$name"

uninstall: ## Remove the installed app from /Applications
	rm -rf "$(INSTALL_DIR)/Terminal.app"
endif

ifeq ($(HOST_OS),Linux)
test: test-swift test-rust test-linux test-web ## Run every test suite, the Linux app's included
else
test: test-swift test-rust test-web ## Run every test suite
endif

# No Xcode, no signing, and no app launch: the package holds the app's logic
# that needs no window, so this is the suite to reach for first.
# SWIFT_TEST_FLAGS reaches `swift test` as it is: CI's macOS job passes
# --no-parallel (see .github/workflows/tests.yml for why).
test-swift: ## Test the TerminalCore package
	swift test --package-path $(CORE) $(SWIFT_TEST_FLAGS)
	python3 scripts/test-remote-agents.py

ifeq ($(HOST_OS),Linux)
# The whole end-to-end check, every step, on a display of its own (see
# test-linux-display): it starts the app, drives it with real input and
# restarts it, in throwaway directories.
e2e: build ## Run the whole end-to-end check on a private X server
	@swift build --package-path $(LINUX) --product $(LINUX_CHECK_PRODUCT)
	@LINUX_CHECK_MODE=e2e $(LINUX_DISPLAY_RUN)

e2e-remote: ## macOS only: the e2e suite on another Mac
	@echo "make e2e-remote is macOS-only: it copies a .app to another Mac. On Linux, run make e2e here." >&2; exit 1
else
# Needs a GUI session: it launches the app and drives it. Nothing is captured
# from the screen and no input is synthesized from outside the app, so neither
# Screen Recording nor Accessibility is ever requested.
e2e: prune-derived build ## Drive a running Debug build over the CLI channel
	@$(call resolve_app,Debug); \
	for backend in $(E2E_BACKENDS); do \
		scripts/e2e.sh "$$app" "$$backend" || exit 1; \
	done

# The build stays here; only the bundle and the driver cross the wire. The
# other Mac needs a console login and nothing from Xcode. See the script.
E2E_HOST ?= air
e2e-remote: prune-derived build ## Run the e2e suite on E2E_HOST against a build made here
	@$(call resolve_app,Debug); \
	scripts/e2e-remote.sh "$(E2E_HOST)" "$$app" $(E2E_BACKENDS)
endif

test-rust: ## Test the Alacritty backend's Rust bridge
	cargo test --locked --manifest-path $(BRIDGE)

# The Linux app links the bridge as cargo leaves it, straight from the crate's
# own target directory. scripts/build-alacritty-bridge.sh is not reused: it is
# an Xcode build phase, driven by Xcode's variables and ending in `lipo`.
bridge-linux: linux-requirements ## Build the Alacritty bridge archive the Linux app links
	cargo build --release --locked --manifest-path $(BRIDGE)

# The floors of the table at the top, each said with what was found.
linux-requirements: ## Check the Linux toolchains and libraries against their floors
	@missing=; \
	below() { [ "$$(printf '%s\n%s\n' "$$1" "$$2" | sort -V | head -n 1)" != "$$1" ]; }; \
	found=$$(swift --version 2>/dev/null | sed -n 's/.*Swift version \([0-9][0-9.]*\).*/\1/p' | head -n 1); \
	if [ -z "$$found" ] || below $(LINUX_SWIFT_FLOOR) "$$found"; then \
		missing="$$missing$${missing:+, }Swift $(LINUX_SWIFT_FLOOR) (found $${found:-none})"; fi; \
	found=$$(cargo --version 2>/dev/null | sed -n 's/^cargo \([0-9][0-9.]*\).*/\1/p'); \
	if [ -z "$$found" ] || below $(LINUX_RUST_FLOOR) "$$found"; then \
		missing="$$missing$${missing:+, }Rust $(LINUX_RUST_FLOOR) (found $${found:-none})"; fi; \
	for floor in $(LINUX_PKG_FLOORS); do \
		module=$${floor%%:*} least=$${floor#*:}; \
		pkg-config --atleast-version=$$least $$module 2>/dev/null && continue; \
		missing="$$missing$${missing:+, }$$module $$least (found $$(pkg-config --modversion $$module 2>/dev/null || echo none))"; \
	done; \
	if [ -n "$$missing" ]; then \
		echo "make: the Linux build needs at least: $$missing." >&2; \
		echo "make: the versions it is tested with are listed at the top of the Makefile." >&2; \
		exit 1; \
	fi

# SwiftPM does not see the bridge's archive as an input, so a rebuilt bridge
# would be linked into nothing: tests would go on running the old one and
# pass. Touching one source of the module that links the archive makes SwiftPM
# recompile that module and relink every product above it. Nothing is deleted;
# the stamp records which archive the products were last linked against, so
# it moves only once the touch has worked: a source whose time cannot be set
# fails here, rather than leave the products linked to the old archive under
# a stamp that says they are not.
BRIDGE_STAMP := $(LINUX)/.build/bridge-archive.stamp
define relink_after_bridge
if [ ! -e $(BRIDGE_STAMP) ] || [ $(BRIDGE_ARCHIVE) -nt $(BRIDGE_STAMP) ]; then \
	touch $(LINUX)/Sources/AlacrittyHost/AlacrittySession.swift \
		&& mkdir -p $(LINUX)/.build && touch $(BRIDGE_STAMP) \
		|| { echo "make: could not mark the Linux app to be relinked against the rebuilt bridge" >&2; false; }; \
fi
endef

# The install script first: it needs no build and takes a second — and so
# runs before the bridge is built, which is a step of the recipe rather than
# a prerequisite, so that a toolchain or Rust failure is one more step that
# failed, not a stop before any has run. Then each
# test target in a process of its own, as swift-build (Swift 6.4's default)
# runs them anyway: Swift 6.2's native build system runs every target in one
# process, where one target's GTK initialization and timing become another's —
# a second `gtk_init_check` there reports a display the first found missing.
LINUX_TEST_TARGETS = $(notdir $(wildcard $(LINUX)/Tests/*Tests))
# The products the tests run besides themselves: the app, and the `terminal`
# command the command-line suites drive (without it they skip, and say so).
LINUX_TEST_PRODUCTS := terminal-linux terminal-cli
# Builds each product in $(1), noting each that fails in the recipe's
# `failed` and going on, so one broken product hides none after it.
build_linux_products = for product in $(1); do \
		swift build --package-path $(LINUX) --product $$product || failed="$$failed build:$$product"; \
	done
# Every step runs whatever an earlier one did, so one broken step cannot
# hide the ones after it; the target fails at the end, naming each that did.
# The tests themselves run through scripts/test-linux-display.sh with no
# display: in a throwaway HOME and XDG directories, on a private bus, with
# no ssh agent or keyring of the session that ran `make` — they run real
# shells and ssh, and GTK reads the user's settings, fonts and dconf — and a
# suite that skips for want of `terminal-cli` counts as failed: the build
# above made it, so a skip means the tests could not find it.
#
# The bridge is built by `$(MAKE_COMMAND)`, not `$(MAKE)`: make runs any
# recipe line that names `$(MAKE)` even under `-n`, and this recipe is one
# line, so `make -n test-linux` would have run every step of it.
test-linux: ## Test the Linux app's package (Ubuntu, GTK 4 dev packages)
	@failed=; \
	sh scripts/test-install-linux.sh || failed="$$failed install-linux.sh"; \
	$(MAKE_COMMAND) --no-print-directory bridge-linux || failed="$$failed bridge-linux"; \
	$(relink_after_bridge) || failed="$$failed relink"; \
	$(call build_linux_products,$(LINUX_TEST_PRODUCTS)); \
	if swift build --package-path $(LINUX) --build-tests; then \
		LINUX_CHECK_MODE=headless $(LINUX_DISPLAY_RUN) || failed="$$failed tests"; \
	else \
		failed="$$failed build:tests"; \
	fi; \
	if [ -n "$$failed" ]; then echo "test-linux: failed:$$failed" >&2; exit 1; fi

# The same suites again on a display, then the pane checks below, and then
# the app itself, through the end-to-end check (see
# scripts/test-linux-display.sh): a private X server (xvfb-run, or
# LINUX_TEST_DISPLAY=:N naming one already running — never the desktop's), a
# private D-Bus session, software GL and throwaway home and XDG directories.
# A suite that skips for want of a display fails here.
#
# The end-to-end check: the smoke and `make e2e` run it, as
# `terminal-linux-check --shell-check` from the package's build directory. A
# program of its own beside the app, over the same host library, which
# `make install` never installs.
LINUX_CHECK_PRODUCT := terminal-linux-check
# The pane-level checks, each a program of its own on the same private
# display, which the display gate runs after the test targets.
LINUX_PANE_CHECKS := pane-gl-renderer-check pane-pointer-check pane-clipboard-check shell-sessions-check
# What a user may set reaches the script as data, through the environment,
# as PREFIX does above.
export LINUX_TEST_DISPLAY LINUX_TEST_TARGETS LINUX_PANE_CHECKS
LINUX_DISPLAY_RUN = sh scripts/test-linux-display.sh
test-linux-display: bridge-linux ## Test the Linux app's package on a private display, then its pane checks and the smoke
	@$(relink_after_bridge)
	@failed=; \
	$(call build_linux_products,$(LINUX_TEST_PRODUCTS) $(LINUX_CHECK_PRODUCT) $(LINUX_PANE_CHECKS)); \
	swift build --package-path $(LINUX) --build-tests || failed="$$failed build:tests"; \
	if [ -z "$$failed" ]; then \
		LINUX_CHECK_MODE=tests $(LINUX_DISPLAY_RUN) || failed="$$failed tests"; \
		LINUX_CHECK_MODE=smoke $(LINUX_DISPLAY_RUN) || failed="$$failed smoke"; \
	fi; \
	if [ -n "$$failed" ]; then echo "test-linux-display: failed:$$failed" >&2; exit 1; fi

# The smoke alone: launch, a pane's output and typed input, a split, quit
# and restore, a second window. Seconds, not the whole check's minutes.
test-linux-smoke: build ## Run the app's short smoke check on a private display
	@swift build --package-path $(LINUX) --product $(LINUX_CHECK_PRODUCT)
	@LINUX_CHECK_MODE=smoke $(LINUX_DISPLAY_RUN)

# What a release install ships, tried as installed: `make install` with the
# real release binaries into a staged PREFIX outside the checkout, the app
# started from its desktop entry's Exec line, and the installed `terminal`
# command run against it, each finding its own files; then `make uninstall`.
# Then `make deb`, the package checked file by file and its app run unpacked
# from a throwaway root, never installed. On a private display like the
# rest; see scripts/test-installed-linux.sh and scripts/test-deb-linux.sh.
test-linux-install: build-release ## Install a release into a staged PREFIX and try it there, then the .deb
	@bin=$$($(LINUX_RELEASE) --show-bin-path) && \
		LINUX_CHECK_MODE=installed LINUX_RELEASE_BIN_DIR="$$bin" $(LINUX_DISPLAY_RUN)

test-web: ## Type-check the website
	cd web && bun run typecheck

lint: ## Lint the Rust bridge
	cargo clippy --locked --manifest-path $(BRIDGE) --all-targets -- -D warnings

fmt: ## Format the Rust bridge
	cargo fmt --manifest-path $(BRIDGE)

fmt-check: ## Check Rust formatting without writing
	cargo fmt --manifest-path $(BRIDGE) --check

web: ## Run the website dev server
	cd web && bun run dev

web-build: ## Build the website
	cd web && bun run build

dist: ## Cut a release (maintainers only — see RELEASING.md)
	bun scripts/release.ts

ifeq ($(HOST_OS),Linux)
# Xcode's: they delete whole directories, which on Linux nothing does for you.
# Each says where the Linux build's products are instead, for you to remove by
# hand if you want the space back; the next build makes them again.
clean: ## macOS only; on Linux, says where the build products are
	@echo "make clean is macOS-only. The Linux build's products are in"
	@echo "  $(LINUX)/.build             the app, its checks and tests (SwiftPM)"
	@echo "  $(CORE)/.build              TerminalCore's tests"
	@echo "  Vendor/alacritty-bridge/target   the Rust bridge (cargo)"
	@echo "Nothing was removed. Delete what you no longer want yourself."

clean-derived: ## macOS only: Xcode's derived data
	@echo "make clean-derived is macOS-only: it removes Xcode's derived data, which Linux has none of. Nothing was removed."

prune-derived: ## macOS only: Xcode's derived data
	@echo "make prune-derived is macOS-only: it removes Xcode's derived data, which Linux has none of. Nothing was removed."
else
clean: clean-derived ## Remove build products
	$(XCODEBUILD) -configuration Debug clean
	$(XCODEBUILD) -configuration Release clean
	cargo clean --manifest-path $(BRIDGE)
	rm -rf build

# Xcode keys derived data to the project's path, so every worktree builds its
# own multi-gigabyte copy of "Terminal Debug.app" and every one of them answers
# a Spotlight search for Terminal. Nothing here is a source of truth: a removed
# directory is rebuilt on the next build, so the only cost of dropping one is
# the rebuild.
#
# The checkout is identified by info.plist's WorkspacePath rather than by asking
# xcodebuild, which would cost a settings load per invocation.
define each_derived
for dir in $(DERIVED)/terminal-*; do \
	[ -d "$$dir" ] || continue; \
	src=$$(plutil -extract WorkspacePath raw "$$dir/info.plist" 2>/dev/null) || continue
endef

clean-derived: ## Drop derived data belonging to other checkouts of this project
	@$(each_derived); \
		[ "$$src" = "$(CURDIR)/$(PROJECT)" ] && continue; \
		echo "Removing derived data for $$src"; \
		rm -rf "$$dir"; \
	done

# Safe enough to run before every e2e pass: it only touches derived data whose
# checkout is gone, which no build can reach again.
prune-derived: ## Drop derived data whose checkout no longer exists
	@$(each_derived); \
		[ -e "$$src" ] && continue; \
		echo "Removing derived data for deleted $$src"; \
		rm -rf "$$dir"; \
	done
endif
