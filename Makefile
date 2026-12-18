APP_NAME := Lux
BUNDLE_ID := com.phalla.lux
BUILD_DIR := build
APP_BUNDLE := $(BUILD_DIR)/$(APP_NAME).app
BIN_PATH := .build/release/$(APP_NAME)
ICON_SRC := AppIcon.icon
ICON_BUILD := $(BUILD_DIR)/icon
ICNS := $(ICON_BUILD)/AppIcon.icns
ASSETS_CAR := $(ICON_BUILD)/Assets.car
SDK_VERSION := $(shell xcrun --show-sdk-version)

.PHONY: all build install run check test clean

all: build

build: $(APP_BUNDLE)

$(BIN_PATH): $(wildcard Sources/Lux/*.swift) $(wildcard Sources/LuxCore/*.swift) Package.swift Makefile
	swift build -c release -Xlinker -platform_version -Xlinker macos -Xlinker 14.0 -Xlinker $(SDK_VERSION)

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

$(APP_BUNDLE): $(BIN_PATH) $(ICNS) $(ASSETS_CAR) Info.plist
	@rm -rf $(APP_BUNDLE)
	@mkdir -p $(APP_BUNDLE)/Contents/MacOS $(APP_BUNDLE)/Contents/Resources
	cp $(BIN_PATH) $(APP_BUNDLE)/Contents/MacOS/$(APP_NAME)
	cp Info.plist $(APP_BUNDLE)/Contents/Info.plist
	cp $(ICNS) $(APP_BUNDLE)/Contents/Resources/AppIcon.icns
	cp $(ASSETS_CAR) $(APP_BUNDLE)/Contents/Resources/Assets.car
	codesign --force --deep --sign - --identifier $(BUNDLE_ID) $(APP_BUNDLE)
	@echo "Built $(APP_BUNDLE)"

install: build
	@pkill -x $(APP_NAME) 2>/dev/null || true
	@rm -rf /Applications/$(APP_NAME).app
	cp -R $(APP_BUNDLE) /Applications/$(APP_NAME).app
	@echo "Installed to /Applications/$(APP_NAME).app"

run: build
	@pkill -x $(APP_NAME) 2>/dev/null || true
	open $(APP_BUNDLE)

check: build
	$(APP_BUNDLE)/Contents/MacOS/$(APP_NAME) --check

test:
	swift test

clean:
	rm -rf $(BUILD_DIR) .build
