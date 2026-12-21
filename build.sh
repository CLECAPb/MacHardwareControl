#!/bin/sh
# Сборка приложения Hardware Control из исходников.
# Запуск: sh build.sh
set -eu

DIR="$(cd "$(dirname "$0")" && pwd)"
APP_NAME="Hardware Control"
APP="$DIR/$APP_NAME.app"
BUILD="$DIR/build"
SRC="$DIR/Sources"
RES="$DIR/Resources"

mkdir -p "$BUILD"

if [ ! -f "$RES/AppIcon.icns" ] || [ "${1:-}" = "--icon" ]; then
    echo "→ Собираем иконку из Logo/icon.png…"
    ICONSET="$BUILD/AppIcon.iconset"
    rm -rf "$ICONSET"
    mkdir -p "$ICONSET"
    python3 - "$DIR/Logo/icon.png" "$ICONSET" <<'PY'
import os, sys
from PIL import Image
src, out = sys.argv[1], sys.argv[2]
im = Image.open(src).convert("RGBA")
pairs = {
    16: ["icon_16x16.png"],
    32: ["icon_16x16@2x.png", "icon_32x32.png"],
    64: ["icon_32x32@2x.png"],
    128: ["icon_128x128.png"],
    256: ["icon_128x128@2x.png", "icon_256x256.png"],
    512: ["icon_256x256@2x.png", "icon_512x512.png"],
    1024: ["icon_512x512@2x.png"],
}
for size, names in pairs.items():
    resized = im.resize((size, size), Image.LANCZOS)
    for name in names:
        resized.save(os.path.join(out, name))
PY
    iconutil -c icns "$ICONSET" -o "$RES/AppIcon.icns"
fi

echo "→ Компилируем corectl…"
clang -O2 -Wall -Wextra -target x86_64-apple-macos10.15 \
    -o "$BUILD/corectl" "$SRC/corectl.c"

echo "→ Компилируем gpuctl…"
clang -O2 -Wall -Wextra -target x86_64-apple-macos10.15 \
    -o "$BUILD/gpuctl" "$SRC/gpuctl.c" -framework IOKit -framework CoreFoundation

echo "→ Компилируем fanctl…"
clang -O2 -Wall -Wextra -target x86_64-apple-macos10.15 \
    -o "$BUILD/fanctl" "$SRC/fanctl.c" -framework IOKit -framework CoreFoundation

echo "→ Компилируем yadrad, yadrasetup и turboctl (фоновый помощник)…"
clang -O2 -Wall -Wextra -target x86_64-apple-macos10.15 \
    -o "$BUILD/yadrad" "$SRC/yadrad.c" -framework IOKit -framework CoreFoundation
clang -O2 -Wall -Wextra -target x86_64-apple-macos10.15 \
    -o "$BUILD/yadrasetup" "$SRC/yadrasetup.c"
clang -O2 -Wall -Wextra -target x86_64-apple-macos10.15 \
    -o "$BUILD/turboctl" "$SRC/turboctl.c"

echo "→ Компилируем PrivilegedRunner и считыватель частоты CPU…"
clang -fobjc-arc -O2 -Wall -Wextra -Wno-deprecated-declarations -target x86_64-apple-macos10.15 \
    -c "$SRC/PrivilegedRunner.m" -o "$BUILD/PrivilegedRunner.o"
clang -O2 -Wall -Wextra -target x86_64-apple-macos10.15 \
    -c "$SRC/cpufreq.c" -o "$BUILD/cpufreq.o"

echo "→ Компилируем приложение (AppKit)…"
swiftc -O -swift-version 5 -parse-as-library \
    -target x86_64-apple-macos10.15 \
    -import-objc-header "$SRC/Bridging-Header.h" \
    -framework SwiftUI -framework AppKit -framework Foundation -framework Security -framework Metal -framework Combine -framework IOKit \
    "$SRC/Localization.swift" "$SRC/CoreModel.swift" "$SRC/PrivilegedSupport.swift" "$SRC/GpuModel.swift" \
    "$SRC/HardwareProfile.swift" "$SRC/FanModel.swift" "$SRC/LaunchManager.swift" "$SRC/TurboModel.swift" \
    "$SRC/CPUFrequency.swift" \
    "$SRC/AppKitUI.swift" "$SRC/CorePaneController.swift" "$SRC/GpuPaneController.swift" \
    "$SRC/FanPaneController.swift" "$SRC/SettingsWindowController.swift" \
    "$SRC/TurboAutomationWindowController.swift" \
    "$SRC/MainWindowController.swift" "$SRC/PopoverViewController.swift" \
    "$SRC/SupportFooter.swift" "$SRC/UpdateManager.swift" \
    "$SRC/ContentView.swift" "$SRC/GpuView.swift" "$SRC/FanView.swift" "$SRC/TurboView.swift" \
    "$SRC/SettingsView.swift" "$SRC/ModernSwiftUIApp.swift" \
    "$SRC/HardwareControlApp.swift" \
    "$BUILD/PrivilegedRunner.o" "$BUILD/cpufreq.o" \
    -o "$BUILD/HardwareControl"

echo "→ Собираем бандл $APP_NAME.app…"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BUILD/HardwareControl" "$APP/Contents/MacOS/HardwareControl"
cp "$BUILD/corectl" "$APP/Contents/Resources/corectl"
cp "$BUILD/gpuctl" "$APP/Contents/Resources/gpuctl"
cp "$BUILD/fanctl" "$APP/Contents/Resources/fanctl"
cp "$BUILD/yadrad" "$APP/Contents/Resources/yadrad"
cp "$BUILD/yadrasetup" "$APP/Contents/Resources/yadrasetup"
cp "$BUILD/turboctl" "$APP/Contents/Resources/turboctl"
cp -R "$RES/DisableTurboBoost.64bits.kext" "$APP/Contents/Resources/DisableTurboBoost.64bits.kext"
cp "$RES/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
cp "$RES/GitHubMark.png" "$APP/Contents/Resources/GitHubMark.png"
cp "$RES/Info.plist" "$APP/Contents/Info.plist"
printf 'APPL????' > "$APP/Contents/PkgInfo"
chmod 755 "$APP/Contents/MacOS/HardwareControl" \
    "$APP/Contents/Resources/corectl" "$APP/Contents/Resources/gpuctl" \
    "$APP/Contents/Resources/fanctl" "$APP/Contents/Resources/yadrad" \
    "$APP/Contents/Resources/yadrasetup" "$APP/Contents/Resources/turboctl"

echo "→ Подписываем (ad-hoc)…"
codesign --force --sign - "$APP/Contents/Resources/corectl" >/dev/null
codesign --force --sign - "$APP/Contents/Resources/gpuctl" >/dev/null
codesign --force --sign - "$APP/Contents/Resources/fanctl" >/dev/null
codesign --force --sign - "$APP/Contents/Resources/yadrad" >/dev/null
codesign --force --sign - "$APP/Contents/Resources/yadrasetup" >/dev/null
codesign --force --sign - "$APP/Contents/Resources/turboctl" >/dev/null
# DisableTurboBoost.64bits.kext намеренно не подписываем: macOS узнаёт его
# по хешу из списка исключений Apple, любой re-sign изменит хеш.
codesign --force --sign - "$APP" >/dev/null

echo "Готово: $APP"
