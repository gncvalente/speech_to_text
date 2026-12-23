# SpeechToText -- menu bar dictation app.
#
# Every target below carries its own "##" description comment; `make` with no
# target renders the list from those comments and builds nothing.
#
# Tested with GNU Make 3.81 (Apple stock): no GNU Make 4-only syntax is used.

SHELL := /bin/sh

APP_NAME    := SpeechToText
BUNDLE_ID   := com.giancarlovalente.speechtotext
DIST_DIR    := dist
APP_BUNDLE  := $(DIST_DIR)/$(APP_NAME).app
INFO_PLIST  := Resources/Info.plist
BUILD_DIR   := .build
# Make's own state lives outside $(BUILD_DIR): `swift package clean` empties that
# directory, and a sentinel stored there would not survive `clean` -- which is
# exactly what separates `clean` from `distclean`.
STATE_DIR   := .make
SETUP_STAMP := $(STATE_DIR)/setup-complete
INSTALL_DIR := /Applications

# Ad-hoc by default. Override to adopt a real identity without editing recipes:
#   make build SIGN_IDENTITY="Developer ID Application: ..."
SIGN_IDENTITY ?= -

MIN_SWIFT_MAJOR := 6
MIN_SWIFT_MINOR := 2

.DEFAULT_GOAL := help

.PHONY: help doctor setup build run test check-paste diagnose-permissions permissions install clean distclean

# ---------------------------------------------------------------------------
# Prerequisite checks. Each one names what is missing and the exact command
# that installs it, instead of letting a compiler error surface.
# ---------------------------------------------------------------------------

define check_clt
	@xcode-select -p >/dev/null 2>&1 || { \
		printf 'Missing prerequisite: Xcode Command Line Tools\n'; \
		printf '  Install with: xcode-select --install\n'; \
		exit 1; \
	}
endef

define check_swift
	@command -v swift >/dev/null 2>&1 || { \
		printf 'Missing prerequisite: the Swift compiler (swift)\n'; \
		printf '  Install with: xcode-select --install\n'; \
		exit 1; \
	}
	@v=`swift --version 2>/dev/null | sed -n 's/.*Apple Swift version \([0-9][0-9.]*\).*/\1/p' | head -1`; \
	if [ -z "$$v" ]; then \
		printf 'Missing prerequisite: a usable Swift toolchain\n'; \
		printf '  Install with: xcode-select --install\n'; \
		exit 1; \
	fi; \
	maj=`echo "$$v" | cut -d. -f1`; \
	min=`echo "$$v" | cut -d. -f2`; \
	[ -n "$$min" ] || min=0; \
	if [ "$$maj" -lt $(MIN_SWIFT_MAJOR) ] || { [ "$$maj" -eq $(MIN_SWIFT_MAJOR) ] && [ "$$min" -lt $(MIN_SWIFT_MINOR) ]; }; then \
		printf 'Missing prerequisite: Swift >= %s.%s (found %s)\n' '$(MIN_SWIFT_MAJOR)' '$(MIN_SWIFT_MINOR)' "$$v"; \
		printf '  Install with: install Xcode 26 or later from the App Store, then: sudo xcode-select -s /Applications/Xcode.app\n'; \
		exit 1; \
	fi
endef

define check_codesign
	@command -v codesign >/dev/null 2>&1 || { \
		printf 'Missing prerequisite: codesign\n'; \
		printf '  Install with: xcode-select --install\n'; \
		exit 1; \
	}
endef

define check_bundle
	@[ -x "$(APP_BUNDLE)/Contents/MacOS/$(APP_NAME)" ] && [ -f "$(APP_BUNDLE)/Contents/Info.plist" ] || { \
		printf 'Missing prerequisite: the assembled application bundle\n'; \
		printf '  Build it with: make build\n'; \
		exit 1; \
	}
endef

# Quote a Make value for one POSIX shell argument. This keeps a signing
# identity containing an apostrophe intact when passed through the recipe.
define shell_quote
'$(subst ','"'"',$(1))'
endef

# ---------------------------------------------------------------------------
# Targets
# ---------------------------------------------------------------------------

help: ## Show this help and exit without building anything
	@printf '%s -- make targets\n\n' '$(APP_NAME)'
	@awk 'BEGIN { FS = ":.*## " } /^[a-zA-Z_-]+:.*## / { printf "  %-12s %s\n", $$1, $$2 }' "$(CURDIR)/Makefile"
	@printf '\nVariables:\n'
	@printf '  %-12s %s\n' 'SIGN_IDENTITY' 'code signing identity (default: "-", ad-hoc)'
	@printf '\nExamples:\n'
	@printf '  %s\n' 'make doctor                      # check the toolchain, change nothing'
	@printf '  %s\n' 'make setup                       # resolve dependencies once'
	@printf '  %s\n' 'make build                       # build and assemble $(APP_BUNDLE)'
	@printf '  %s\n' 'make run                         # launch existing build; build only if absent'
	@printf '  %s\n' 'make build                       # after code changes, quit app and rebuild'
	@printf '  %s\n' 'make test                        # run the Swift Testing suite'
	@printf '  %s\n' 'make build SIGN_IDENTITY="Developer ID Application: Your Name"'
	@printf '  %s\n' 'make distclean && make setup     # start from scratch'
	@printf '\n'

doctor: ## Check every prerequisite and report it, without modifying anything
	@printf 'doctor: checking prerequisites (nothing is installed or modified)\n'
	@failed=0; \
	if xcode_select=`xcode-select -p 2>/dev/null`; then printf '  ok  Xcode Command Line Tools: %s\n' "$$xcode_select"; else printf 'Missing prerequisite: Xcode Command Line Tools\n  Install with: xcode-select --install\n'; failed=1; fi; \
	if swift_path=`command -v swift`; then \
		version=`swift --version 2>/dev/null | sed -n 's/.*Apple Swift version \([0-9][0-9.]*\).*/\1/p' | head -1`; \
		major=`printf '%s' "$$version" | cut -d. -f1`; minor=`printf '%s' "$$version" | cut -d. -f2`; [ -n "$$minor" ] || minor=0; \
		if [ -n "$$version" ] && { [ "$$major" -gt $(MIN_SWIFT_MAJOR) ] || { [ "$$major" -eq $(MIN_SWIFT_MAJOR) ] && [ "$$minor" -ge $(MIN_SWIFT_MINOR) ]; }; }; then printf '  ok  Swift: %s (>= %s.%s)\n' "$$version" '$(MIN_SWIFT_MAJOR)' '$(MIN_SWIFT_MINOR)'; else printf 'Missing prerequisite: Swift >= %s.%s (found %s)\n  Install with: install Xcode 26 or later from the App Store, then: sudo xcode-select -s /Applications/Xcode.app\n' '$(MIN_SWIFT_MAJOR)' '$(MIN_SWIFT_MINOR)' "$${version:-none}"; failed=1; fi; \
	else printf 'Missing prerequisite: the Swift compiler (swift)\n  Install with: xcode-select --install\n'; failed=1; fi; \
	if codesign_path=`command -v codesign`; then printf '  ok  codesign: %s\n' "$$codesign_path"; else printf 'Missing prerequisite: codesign\n  Install with: xcode-select --install\n'; failed=1; fi; \
	arch=`uname -m`; if [ "$$arch" = arm64 ]; then printf '  ok  architecture: %s\n' "$$arch"; else printf 'Missing prerequisite: an arm64 (Apple silicon) Mac, found %s\n  Install with: no command can fix this -- run on Apple silicon hardware\n' "$$arch"; failed=1; fi; \
	[ "$$failed" -eq 0 ] || exit 1; \
	printf 'doctor: all prerequisites satisfied\n'

setup: $(SETUP_STAMP) ## Resolve package dependencies once; safe and idempotent to re-run
	$(check_clt)
	$(check_swift)
	@printf 'setup: prerequisites satisfied\n'

$(SETUP_STAMP): Package.swift
	$(check_clt)
	$(check_swift)
	@set -e; \
	printf 'setup: resolving package dependencies\n'; \
	swift package resolve; \
	mkdir -p "$(STATE_DIR)"; \
	date -u '+%Y-%m-%dT%H:%M:%SZ' > "$(SETUP_STAMP)"; \
	printf 'setup: complete\n'

build: setup ## Build in release mode and assemble the signed dist/SpeechToText.app bundle
	$(check_codesign)
	@if pgrep -f '$(abspath $(APP_BUNDLE))/Contents/MacOS/$(APP_NAME)$$' >/dev/null; then \
		printf 'build: quit the running %s before replacing its signed bundle, then run make build again.\n' '$(APP_NAME)'; \
		exit 1; \
	fi
	@printf 'build: compiling (release)\n'
	@swift build -c release
	@set -e; \
	bin=`swift build -c release --show-bin-path`; \
	printf 'build: assembling %s\n' '$(APP_BUNDLE)'; \
	rm -rf "$(APP_BUNDLE)"; \
	mkdir -p "$(APP_BUNDLE)/Contents/MacOS"; \
	mkdir -p "$(APP_BUNDLE)/Contents/Resources"; \
	cp "$$bin/$(APP_NAME)" "$(APP_BUNDLE)/Contents/MacOS/$(APP_NAME)"; \
	cp "$(INFO_PLIST)" "$(APP_BUNDLE)/Contents/Info.plist"; \
	printf 'build: signing with identity "%s"\n' "$(SIGN_IDENTITY)"; \
	SIGN_IDENTITY=$(call shell_quote,$(SIGN_IDENTITY)); export SIGN_IDENTITY; \
	codesign --force --sign "$$SIGN_IDENTITY" --timestamp=none "$(APP_BUNDLE)"; \
	codesign --verify --strict "$(APP_BUNDLE)"; \
	if [ "$$SIGN_IDENTITY" = - ]; then \
		printf 'build: ad-hoc signing; a changed binary may require granting Accessibility again.\n'; \
		printf 'build: use a stable SIGN_IDENTITY to preserve permissions across code changes.\n'; \
	fi; \
	printf 'build: done -- %s\n' '$(APP_BUNDLE)'

run: ## Launch the existing signed app; build only on first run (preserves permission identity)
	@if [ ! -x "$(APP_BUNDLE)/Contents/MacOS/$(APP_NAME)" ]; then $(MAKE) build; fi
	$(check_bundle)
	@printf 'run: launching %s in the background (focus is not taken)\n' '$(APP_NAME)'
	@printf 'run: reusing the signed bundle; after source changes, quit the app and run make build.\n'
	@open -g "$(APP_BUNDLE)"
	@printf 'run: %s is in the menu bar -- use its Quit item, or: osascript -e '\''quit app "%s"'\''\n' '$(APP_NAME)' '$(APP_NAME)'

diagnose-permissions: ## Print real Accessibility and event-posting status from the signed app
	$(check_bundle)
	@sh scripts/check-delivery.sh "$(APP_BUNDLE)" --diagnose-permissions

check-paste: ## Verify native Command-V in a temporary editor in the signed app (requires Accessibility)
	$(check_bundle)
	@sh scripts/check-delivery.sh "$(APP_BUNDLE)" --check-paste

test: ## Run the Swift Testing suite (offline, no permissions required)
	$(check_clt)
	$(check_swift)
	@identity="Test O'Name"; SIGN_IDENTITY=$(call shell_quote,Test O'Name); export SIGN_IDENTITY; \
	[ "$$SIGN_IDENTITY" = "$$identity" ] || { printf 'test: shell_quote did not preserve an apostrophe\n'; exit 1; }
	@printf 'test: running swift test\n'
	@swift test

permissions: ## Open the Microphone and Accessibility privacy panes and explain them
	@printf 'permissions: %s needs two macOS privacy grants.\n' '$(APP_NAME)'
	@printf '  Microphone     -- to record the audio you dictate.\n'
	@printf '  Accessibility  -- to observe the global hotkey and insert the transcribed text.\n'
	@printf '  make run reuses the signed app. make build with code changes can invalidate ad-hoc grants.\n'
	@printf '  For rebuilds, use a stable SIGN_IDENTITY (security find-identity -v -p codesigning).\n'
	@printf '  Opening Microphone first. Enable %s, then press Return for Accessibility.\n' '$(APP_NAME)'
	@open 'x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone'
	@read -r _ </dev/tty || { printf 'permissions: no interactive terminal; open the Accessibility pane manually after Microphone.\n'; exit 1; }
	@open 'x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility'

install: build ## Copy the assembled bundle into /Applications
	$(check_bundle)
	@if [ ! -w '$(INSTALL_DIR)' ]; then \
		printf 'Missing prerequisite: write access to %s\n' '$(INSTALL_DIR)'; \
		printf '  Install with: sudo rm -rf /Applications/%s.app && sudo cp -R %s /Applications/\n' '$(APP_NAME)' '$(APP_BUNDLE)'; \
		exit 1; \
	fi
	@printf 'install: copying %s to %s\n' '$(APP_BUNDLE)' '$(INSTALL_DIR)'
	@rm -rf '$(INSTALL_DIR)/$(APP_NAME).app'
	@cp -R "$(APP_BUNDLE)" '$(INSTALL_DIR)/'
	@printf 'install: done -- %s/%s.app\n' '$(INSTALL_DIR)' '$(APP_NAME)'

clean: ## Remove build products (compiled objects and the assembled bundle)
	@printf 'clean: removing build products\n'
	@rm -rf "$(DIST_DIR)"
	@rm -rf "$(BUILD_DIR)"
	@printf 'clean: done\n'

distclean: clean ## Remove build products plus resolved dependencies and the setup sentinel
	@printf 'distclean: removing resolved dependencies and the setup sentinel\n'
	@rm -rf "$(STATE_DIR)"
	@printf 'distclean: done -- run "make setup" to start again\n'
