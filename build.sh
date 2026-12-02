#!/bin/zsh
# Builds Sidecar Connect.app (universal arm64 + x86_64, macOS 13+) with swiftc, runs self-tests, ad-hoc signs.
set -euo pipefail
cd "${0:A:h}"

APP="build/Sidecar Connect.app"
MIN=13.0
CORE=(Sources/Core/*.swift)
APPSRC=(Sources/App/*.swift)
FLAGS=(-O -parse-as-library -swift-version 5 -framework AppKit -framework SwiftUI -framework IOKit -framework CoreWLAN -framework Carbon -framework ServiceManagement)

rm -rf build && mkdir -p build

echo "▸ Building tests"
swiftc -swift-version 5 -target "arm64-apple-macos$MIN" -framework IOKit -framework CoreWLAN -framework AppKit \
  -o build/selftest "${CORE[@]}" Tests/main.swift
echo "▸ Running tests"
build/selftest

echo "▸ Building app"
for arch in arm64 x86_64; do
  swiftc "${FLAGS[@]}" -target "$arch-apple-macos$MIN" -o "build/SidecarConnect-$arch" "${CORE[@]}" "${APPSRC[@]}"
done
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
lipo -create -output "$APP/Contents/MacOS/SidecarConnect" build/SidecarConnect-arm64 build/SidecarConnect-x86_64
cp Resources/Info.plist "$APP/Contents/Info.plist"
[[ -f Resources/AppIcon.icns ]] && cp Resources/AppIcon.icns "$APP/Contents/Resources/"

echo "▸ Signing (ad-hoc)"
codesign --force --deep --sign - "$APP"
codesign --verify --verbose "$APP"
echo "✔ Built $APP"
