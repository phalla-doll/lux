APP_NAME := Lux
HELPER_NAME := LuxHiDPIHelper
BUNDLE_ID := com.phalla.lux
HELPER_BUNDLE_ID := com.phalla.lux.helper
BUILD_DIR := build
APP_BUNDLE := $(BUILD_DIR)/$(APP_NAME).app
BIN_PATH := .build/release/$(APP_NAME)
HELPER_BIN_PATH := .build/release/$(HELPER_NAME)
ICON_SRC := AppIcon.icon
ICON_BUILD := $(BUILD_DIR)/icon
ICNS := $(ICON_BUILD)/AppIcon.icns
ASSETS_CAR := $(ICON_BUILD)/Assets.car
SDK_VERSION := $(shell xcrun --show-sdk-version)
# Optional override: `make install SIGN_IDENTITY="Developer ID Application: ..."`
# When unset, auto-selects a valid local signing identity so macOS TCC (Accessibility)
# preserves permissions across rebuilds instead of resetting on ad-hoc cdhash changes.
SIGN_IDENTITY ?=
# Keychain profile for `make notarize`. Create it with `xcrun notarytool store-credentials`.
NOTARY_PROFILE ?=
ZIP := $(BUILD_DIR)/$(APP_NAME).zip

.PHONY: all build install run check test notarize clean

all: build

build: $(APP_BUNDLE)

$(BIN_PATH): $(wildcard Sources/Lux/*.swift) $(wildcard Sources/LuxCore/*.swift) $(wildcard Sources/LuxHiDPIHelper/*.swift) Package.swift Makefile
	swift build -c release -Xlinker -platform_version -Xlinker macos -Xlinker 14.0 -Xlinker $(SDK_VERSION)

$(HELPER_BIN_PATH): $(BIN_PATH)
	@test -f $(HELPER_BIN_PATH)

$(ICNS) $(ASSETS_CAR): $(ICON_SRC)/icon.json $(wildcard $(ICON_SRC)/Assets/*)
	@mkdir -p $(ICON_BUILD)
	xcrun actool $(ICON_SRC) \
		--compile $(ICON_BUILD) \
		--output-format human-readable-text \
		--notices --warnings --errors \
		--output-partial-info-plist $(ICON_BUILD)/partial.plist \
		--app-icon AppIcon \
		--include-all-app-icons \
		--enable-on-demand-resources NO \
		--development-region en \
		--target-device mac \
		--minimum-deployment-target 14.0 \
		--platform macosx

$(APP_BUNDLE): $(BIN_PATH) $(HELPER_BIN_PATH) $(ICNS) $(ASSETS_CAR) Info.plist Makefile
	@rm -rf $(APP_BUNDLE)
	@mkdir -p $(APP_BUNDLE)/Contents/MacOS $(APP_BUNDLE)/Contents/Helpers $(APP_BUNDLE)/Contents/Resources
	cp $(BIN_PATH) $(APP_BUNDLE)/Contents/MacOS/$(APP_NAME)
	cp $(HELPER_BIN_PATH) $(APP_BUNDLE)/Contents/Helpers/$(HELPER_NAME)
	cp Info.plist $(APP_BUNDLE)/Contents/Info.plist
	cp $(ICNS) $(APP_BUNDLE)/Contents/Resources/AppIcon.icns
	cp $(ASSETS_CAR) $(APP_BUNDLE)/Contents/Resources/Assets.car
	@IDENTITY="$(SIGN_IDENTITY)"; \
	if [ -z "$$IDENTITY" ]; then \
		IDENTITY=$$(security find-identity -v -p codesigning 2>/dev/null | awk ' \
			/^[[:space:]]*[0-9]+\)/ { \
				h = $$2; \
				if (!devid && /"Developer ID Application:/) devid = h; \
				else if (!appledev && /"Apple Development:/) appledev = h; \
				else if (!other) other = h; \
			} \
			END { \
				if (devid) print devid; \
				else if (appledev) print appledev; \
				else if (other) print other; \
				else print "-"; \
			}'); \
	fi; \
	if [ "$$IDENTITY" = "-" ]; then \
		echo "Warning: No code-signing identity found; using ad-hoc signing (Accessibility permission will reset on rebuild)."; \
	else \
		echo "Signing $(APP_BUNDLE) with identity $$IDENTITY"; \
	fi; \
	TIMESTAMP=--timestamp=none; \
	if security find-identity -v -p codesigning 2>/dev/null | grep -F -- "$$IDENTITY" | grep -q '"Developer ID Application:'; then \
		TIMESTAMP=--timestamp; \
	fi; \
	codesign --force --options runtime $$TIMESTAMP --sign "$$IDENTITY" \
		--identifier $(HELPER_BUNDLE_ID) $(APP_BUNDLE)/Contents/Helpers/$(HELPER_NAME) && \
	codesign --force --options runtime $$TIMESTAMP --sign "$$IDENTITY" \
		--identifier $(BUNDLE_ID) $(APP_BUNDLE) && \
	codesign --verify --strict --deep $(APP_BUNDLE)
	@echo "Built $(APP_BUNDLE)"

install: build
	@pkill -x $(APP_NAME) 2>/dev/null || true
	@pkill -x $(HELPER_NAME) 2>/dev/null || true
	@for i in 1 2 3 4 5 6 7 8 9 10; do \
		pgrep -x $(APP_NAME) >/dev/null 2>&1 || pgrep -x $(HELPER_NAME) >/dev/null 2>&1 || break; \
		sleep 0.2; \
	done
	@rm -rf /Applications/$(APP_NAME).app
	cp -R $(APP_BUNDLE) /Applications/$(APP_NAME).app
	@echo "Installed to /Applications/$(APP_NAME).app"

run: build
	@pkill -x $(APP_NAME) 2>/dev/null || true
	@pkill -x $(HELPER_NAME) 2>/dev/null || true
	@for i in 1 2 3 4 5 6 7 8 9 10; do \
		pgrep -x $(APP_NAME) >/dev/null 2>&1 || pgrep -x $(HELPER_NAME) >/dev/null 2>&1 || break; \
		sleep 0.2; \
	done
	open $(APP_BUNDLE)

check: build
	$(APP_BUNDLE)/Contents/MacOS/$(APP_NAME) --check

test:
	swift test

# Requires a Developer ID Application certificate and NOTARY_PROFILE.
notarize: build
	@test -n "$(NOTARY_PROFILE)" || { echo "Set NOTARY_PROFILE=<keychain profile>"; exit 1; }
	ditto -c -k --keepParent $(APP_BUNDLE) $(ZIP)
	xcrun notarytool submit $(ZIP) --keychain-profile "$(NOTARY_PROFILE)" --wait
	xcrun stapler staple $(APP_BUNDLE)
	ditto -c -k --keepParent $(APP_BUNDLE) $(ZIP)

clean:
	rm -rf $(BUILD_DIR) .build
