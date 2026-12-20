# Makefile for BusinessBar

.PHONY: all build release app app-release install uninstall dmg run clean setup xcode test test-clt help

APP_NAME  = BusinessBar
INSTALL   = /Applications/$(APP_NAME).app
DEBUG_BIN = .build/debug/$(APP_NAME)
# Empty under full Xcode; CLT builds need the SwiftUI macro plugin flags.
PLUGIN_FLAGS = $(shell scripts/swift-clt-plugins.sh flags 2>/dev/null)
# `make test-clt FILTER=MeetingManager` runs only matching suites/methods.
TEST_FILTER_ARG = $(if $(FILTER),--filter $(FILTER),)

# ── Default ────────────────────────────────────────────────────────────────────
all: app

# ── Swift build ────────────────────────────────────────────────────────────────
build:
	@echo "Building $(APP_NAME) (debug)…"
	@swift build $(PLUGIN_FLAGS)
	@echo "Done → $(DEBUG_BIN)"

release:
	@echo "Building $(APP_NAME) (release)…"
	@swift build -c release $(PLUGIN_FLAGS)
	@echo "Done → .build/release/$(APP_NAME)"

# ── .app bundle ────────────────────────────────────────────────────────────────
# Produces BusinessBar.app in the project root.
# bundle_app.sh builds release internally and auto-detects version from git
# (e.g. 1.1.1-snapshot+7.abc1234).  No separate swift build needed.
app:
	@./bundle_app.sh

# Alias for backward compatibility — identical to `make app`.
app-release:
	@./bundle_app.sh

# ── Install / uninstall ────────────────────────────────────────────────────────
install: app-release
	@echo "Installing to $(INSTALL)…"
	@rm -rf "$(INSTALL)"
	@cp -R "$(APP_NAME).app" "$(INSTALL)"
	@echo "Installed → $(INSTALL)"

uninstall:
	@echo "Removing $(INSTALL)…"
	@rm -rf "$(INSTALL)"
	@echo "Done"

# ── DMG ────────────────────────────────────────────────────────────────────────
# Creates a versioned DMG (e.g. BusinessBar-1.1.1-snapshot.dmg).
dmg:
	@./bundle_app.sh dmg

# ── Run ────────────────────────────────────────────────────────────────────────
run: app
	@open "$(APP_NAME).app"

# ── Tests ─────────────────────────────────────────────────────────────────────
# Needs full Xcode: XCTest.framework is Xcode-only.
test:
	@echo "Running tests…"
	@swift test $(PLUGIN_FLAGS)

# Same test sources, no Xcode: vendored XCTest shim plus a generated runner.
# See DEVELOPMENT.md.
test-clt:
	@echo "Running unit tests under Command Line Tools…"
	@bash scripts/test-unit-clt.sh $(TEST_FILTER_ARG)

# Stash the SwiftUI macro plugin dylibs from an installed Xcode into the
# gitignored Vendor/ dir, so CLT builds keep working without Xcode.
plugins-refresh:
	@scripts/swift-clt-plugins.sh refresh

# ── Utilities ─────────────────────────────────────────────────────────────────
setup:
	@echo "Resolving dependencies…"
	@swift package resolve
	@echo "Done"

xcode:
	@xed .

clean:
	@echo "Cleaning…"
	@rm -rf .build .swiftpm $(APP_NAME).app $(APP_NAME).dmg
	@echo "Done"

# ── Help ──────────────────────────────────────────────────────────────────────
help:
	@echo "BusinessBar — available targets"
	@echo ""
	@echo "  make             → build .app (same as make app)"
	@echo "  make app         → snapshot .app bundle (version from git)"
	@echo "  make app-release → same as make app (backward compat)"
	@echo "  make run         → build .app and open it"
	@echo "  make install     → release .app → /Applications"
	@echo "  make uninstall   → remove from /Applications"
	@echo "  make dmg         → snapshot .app + versioned DMG"
	@echo "  make test        → run unit tests (needs Xcode)"
	@echo "  make test-clt    → run unit tests under CLT only"
	@echo "                     (FILTER=Name to run a subset)"
	@echo "  make setup       → resolve SPM dependencies"
	@echo "  make plugins-refresh → stash SwiftUI macro plugins from Xcode (CLT builds)"
	@echo "  make xcode       → open in Xcode"
	@echo "  make clean       → delete .build, .app, .dmg"
