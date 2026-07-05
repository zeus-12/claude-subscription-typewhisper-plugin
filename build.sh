#!/usr/bin/env bash
#
# Builds the "Claude (subscription)" TypeWhisper plugin as a loadable .bundle
# using only Command Line Tools (no Xcode), then installs it.
#
# Why it's built this way:
#  - The SDK module is compiled from source WITHOUT library evolution, to match
#    the ABI of the TypeWhisperPluginSDK.framework shipped inside TypeWhisper.app
#    (which exports no dispatch thunks). Building with evolution made the bundle
#    reference `…Tq` thunks the host doesn't export → "bundle couldn't be loaded".
#  - The plugin links with `-undefined dynamic_lookup` so SDK symbols resolve at
#    load time against the host's already-loaded framework.
set -euo pipefail
cd "$(dirname "$0")"

SDK_MODULES="sdk/.build/arm64-apple-macosx/debug/Modules"
ID="ClaudePlugin"
BUNDLE="ClaudePlugin.bundle"
DEST="$HOME/Library/Application Support/TypeWhisper/Plugins"

echo "==> Building SDK module (no library evolution) if needed"
if [ ! -f "$SDK_MODULES/TypeWhisperPluginSDK.swiftmodule" ]; then
    ( cd sdk && swift build )
fi

echo "==> Compiling plugin bundle"
swiftc plugin/ClaudePlugin.swift \
    -I "$SDK_MODULES" \
    -target arm64-apple-macosx14.0 \
    -o "$ID" \
    -Xlinker -bundle \
    -Xlinker -undefined -Xlinker dynamic_lookup

# Fail fast only if we reference SDK dispatch thunks the host doesn't export
# (the library-evolution mismatch). Stdlib/Foundation thunks are fine — they
# resolve from the OS Swift runtime.
if nm -u "$ID" | grep 'Tq$' | grep -q 'TypeWhisperPluginSDK'; then
    echo "ERROR: bundle references TypeWhisperPluginSDK dispatch thunks — host won't load it." >&2
    exit 1
fi

echo "==> Assembling $BUNDLE"
rm -rf "$BUNDLE"
mkdir -p "$BUNDLE/Contents/MacOS" "$BUNDLE/Contents/Resources"
mv -f "$ID" "$BUNDLE/Contents/MacOS/$ID"
cat > "$BUNDLE/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>$ID</string>
  <key>CFBundleIdentifier</key><string>com.claudeproxy.claude-stt</string>
  <key>CFBundleName</key><string>Claude (subscription)</string>
  <key>CFBundlePackageType</key><string>BNDL</string>
  <key>CFBundleShortVersionString</key><string>0.1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>NSPrincipalClass</key><string>ClaudePlugin</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
</dict></plist>
PLIST
cat > "$BUNDLE/Contents/Resources/manifest.json" <<'JSON'
{
  "id": "com.claudeproxy.claude-stt",
  "name": "Claude (subscription)",
  "version": "0.1.0",
  "minHostVersion": "1.0.0",
  "sdkCompatibilityVersion": "v1",
  "minOSVersion": "14.0",
  "author": "claude-proxy",
  "principalClass": "ClaudePlugin",
  "category": "transcription",
  "requiresAPIKey": false
}
JSON

echo "==> Signing"
codesign --force --sign "Claude Proxy Dev" "$BUNDLE" >/dev/null 2>&1 || codesign --force --sign - "$BUNDLE"

echo "==> Installing to $DEST"
mkdir -p "$DEST"
rm -rf "$DEST/$BUNDLE"
cp -R "$BUNDLE" "$DEST/"

echo "==> Done. Enable 'Claude (subscription)' in TypeWhisper ▸ Settings ▸ Integrations,"
echo "    then pick it as your transcription engine."
