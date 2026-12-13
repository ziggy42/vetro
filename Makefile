.PHONY: build test lint format check bundle bundle-debug release run clean

CLT_SDK_26 := /Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk
CLT_TEST_PLUGINS := /Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing

ifeq ($(wildcard /Applications/Xcode.app),)
  ifneq ($(wildcard $(CLT_SDK_26)),)
    SDK_ENV := SDKROOT=$(CLT_SDK_26)
  endif
endif

ifneq ($(wildcard $(CLT_TEST_PLUGINS)),)
  TEST_FLAGS := -Xswiftc -plugin-path -Xswiftc $(CLT_TEST_PLUGINS)
endif

build:
	$(SDK_ENV) swift build

test:
	$(SDK_ENV) swift test $(TEST_FLAGS)

lint:
	swift format lint --strict --recursive Sources Tests Package.swift

format:
	swift format --in-place --recursive Sources Tests Package.swift

check:
	./scripts/check.sh

bundle:
	./scripts/bundle.sh --release

bundle-debug:
	./scripts/bundle.sh --debug

release:
	./scripts/release.sh

run: bundle-debug
	open ./build/Vetro.app

clean:
	rm -rf .build build
