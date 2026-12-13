SHELL := /usr/bin/env bash
.PHONY: build test lint format check bundle bundle-debug release run clean

build:
	source ./scripts/swift-env.sh && swift build

test:
	source ./scripts/swift-env.sh && swift test $${VETRO_TEST_PLUGIN_FLAGS[@]+"$${VETRO_TEST_PLUGIN_FLAGS[@]}"}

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
