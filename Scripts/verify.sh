#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export HOME="$PWD/build/home" CFFIXED_USER_HOME="$PWD/build/home" TMPDIR="$PWD/build/tmp/"
export CLANG_MODULE_CACHE_PATH="$PWD/build/clang" SWIFTPM_MODULECACHE_OVERRIDE="$PWD/build/clang"
mkdir -p "$HOME" "$TMPDIR"

echo "==> 1. Running MemosWatchCore unit tests..."
(cd Packages/MemosWatchCore && swift test)

export HOME="$PWD/build/xcode" CFFIXED_USER_HOME="$PWD/build/xcode"
mkdir -p "$HOME"

echo "==> 2. Building full app bundle (MemosWatchIOS + embedded MemosWatchApp + embedded MemosWatchWidgets)..."
xcodebuild \
    -project MemosWatch.xcodeproj \
    -target MemosWatchIOS \
    -configuration Debug \
    SYMROOT="$PWD/build/Products" \
    OBJROOT="$PWD/build/Intermediates" \
    CACHE_ROOT="$PWD/build/Caches" \
    ONLY_ACTIVE_ARCH=NO \
    CODE_SIGNING_ALLOWED=NO \
    build

WATCH_SDK_VER=$(xcrun --sdk watchos --show-sdk-version 2>/dev/null || echo "")
if [ -n "$WATCH_SDK_VER" ] && xcrun simctl list runtimes 2>/dev/null | grep -q "watchOS ${WATCH_SDK_VER}"; then
    echo "==> 3. Building iOS & watchOS simulator schemes (watchOS ${WATCH_SDK_VER} runtime detected)..."
    xcodebuild -project MemosWatch.xcodeproj -scheme MemosWatchIOS -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build
    xcodebuild -project MemosWatch.xcodeproj -scheme MemosWatchApp -destination 'generic/platform=watchOS Simulator' CODE_SIGNING_ALLOWED=NO build
else
    echo "==> 3. Note: watchOS ${WATCH_SDK_VER} simulator runtime is not installed; skipped scheme simulator build (full embedded device bundle build passed)."
fi

echo "==> All verification checks passed!"
