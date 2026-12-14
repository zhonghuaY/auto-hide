.PHONY: all run check check-hiding clean

ARCH ?= $(shell uname -m)

all:
	mkdir -p "Auto Hide.app/Contents/MacOS"
	xcrun swiftc -swift-version 6 -O -whole-module-optimization -target $(ARCH)-apple-macosx13.0 Sources/*.swift -o "Auto Hide.app/Contents/MacOS/Auto Hide"
	cp Info.plist "Auto Hide.app/Contents/Info.plist"
	codesign --force --sign - "Auto Hide.app"

run: all
	open "Auto Hide.app"

check:
	mkdir -p .build
	xcrun swiftc -swift-version 6 Sources/WindowVisibility.swift Sources/WindowServerCPUMonitor.swift Tests/WindowVisibilityTests.swift -o .build/WindowVisibilityTests
	.build/WindowVisibilityTests

# Interactive: requires macOS 14+, the current app running, and Accessibility permission for this check only.
check-hiding:
	mkdir -p .build
	xcrun swiftc -swift-version 6 -parse-as-library Tests/ApplicationHidingTests.swift -o .build/ApplicationHidingTests
	.build/ApplicationHidingTests

clean:
	rm -rf .build "Auto Hide.app"
