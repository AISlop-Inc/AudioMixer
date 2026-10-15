#!/bin/zsh
set -euo pipefail
cd "$(dirname "$0")"
case "${1:-}" in
    ""|--open|--distribute) ;;
    *) print -u2 "Usage: ./build.sh [--open|--distribute]"; exit 2 ;;
esac
./format.sh --check
build_args=(-c release)
if [[ "${1:-}" == "--distribute" ]]; then
    build_args+=(--arch arm64 --arch x86_64)
fi
swift build "${build_args[@]}"
bin_path=$(swift build "${build_args[@]}" --show-bin-path)
app="$PWD/build/AudioMixer.app"
mkdir -p "$app/Contents/MacOS"
cp "$bin_path/AudioMixer" "$app/Contents/MacOS/AudioMixer"
mkdir -p "$app/Contents/Resources"
ditto "$bin_path/AudioMixer_AudioMixer.bundle" "$app/Contents/Resources/AudioMixer_AudioMixer.bundle"
cp LICENCE "$app/Contents/Resources/LICENCE"
for language in en ja; do
    mkdir -p "$app/Contents/Resources/$language.lproj"
    cp "Sources/Resources/$language.lproj/InfoPlist.strings" "$app/Contents/Resources/$language.lproj/InfoPlist.strings"
done
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>AudioMixer</string>
<key>CFBundleIdentifier</key><string>dev.mattyatea.AudioMixerPoC</string>
<key>CFBundleName</key><string>AudioMixer</string>
<key>CFBundleDevelopmentRegion</key><string>en</string>
<key>CFBundleLocalizations</key><array><string>en</string><string>ja</string></array>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.1</string>
<key>LSMinimumSystemVersion</key><string>15.0</string>
<key>LSUIElement</key><true/>
<key>NSAudioCaptureUsageDescription</key><string>Capture audio from selected apps to adjust their volume and play it through the output device.</string>
</dict></plist>
PLIST
codesign --force --sign - "$app"
for language in en ja; do
    "$app/Contents/MacOS/AudioMixer" --self-test -AppleLanguages "($language)"
done
print "Built: $app"
if [[ "${1:-}" == "--distribute" ]]; then
    for architecture in arm64 x86_64; do
        lipo "$app/Contents/MacOS/AudioMixer" -verify_arch "$architecture"
    done
    codesign --verify --deep --strict "$app"
    archive="$PWD/build/AudioMixer-0.1-universal.zip"
    ditto -c -k --sequesterRsrc --keepParent "$app" "$archive"
    print "Packaged (ad-hoc signed, not notarized): $archive"
fi
if [[ "${1:-}" == "--open" ]]; then
    open "$app"
fi
