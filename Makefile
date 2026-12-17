APP_NAME := Lux
BUNDLE_ID := com.phalla.lux
BUILD_DIR := build
APP_BUNDLE := $(BUILD_DIR)/$(APP_NAME).app
BIN_PATH := .build/release/$(APP_NAME)
ICONSET := $(BUILD_DIR)/AppIcon.iconset
ICNS := $(BUILD_DIR)/AppIcon.icns
SDK_VERSION := $(shell xcrun --show-sdk-version)

.PHONY: all build install run check test clean

all: build

build: $(APP_BUNDLE)

$(BIN_PATH): $(wildcard Sources/Lux/*.swift) $(wildcard Sources/LuxCore/*.swift) Package.swift Makefile
	swift build -c release -Xlinker -platform_version -Xlinker macos -Xlinker 14.0 -Xlinker $(SDK_VERSION)

$(ICNS): scripts/make_icon.swift
	@mkdir -p $(BUILD_DIR)
	swift scripts/make_icon.swift $(ICONSET)
	iconutil -c icns $(ICONSET) -o $(ICNS)
	@rm -rf $(ICONSET)

$(APP_BUNDLE): $(BIN_PATH) $(ICNS) Info.plist
	@rm -rf $(APP_BUNDLE)
	@mkdir -p $(APP_BUNDLE)/Contents/MacOS $(APP_BUNDLE)/Contents/Resources
	cp $(BIN_PATH) $(APP_BUNDLE)/Contents/MacOS/$(APP_NAME)
	cp Info.plist $(APP_BUNDLE)/Contents/Info.plist
	cp $(ICNS) $(APP_BUNDLE)/Contents/Resources/AppIcon.icns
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
