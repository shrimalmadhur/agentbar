#!/bin/sh
# Builds build/AgentBar.app. Run it with: open build/AgentBar.app
set -e
cd "$(dirname "$0")"
# Bundle the native CLI. Only the first build and explicit updates need a download.
arch=$(uname -m)
[ "$arch" != x86_64 ] || arch=x64
pkg=ccusage-darwin-$arch
cache=build/$pkg
version=20.1.3
if [ "${1:-}" = --update-ccusage ]; then
    version=latest
elif [ -f "$cache/version" ]; then
    version=$(cat "$cache/version")
fi
if [ ! -x "$cache/$version/bin/ccusage" ]; then
    mkdir -p "$cache"
    curl -fsSL "https://registry.npmjs.org/@ccusage/$pkg/$version" -o "$cache/meta.json"
    version=$(plutil -extract version raw "$cache/meta.json")
    integrity=$(plutil -extract dist.integrity raw "$cache/meta.json")
    curl -fsSL "https://registry.npmjs.org/@ccusage/$pkg/-/$pkg-$version.tgz" -o "$cache/package.tgz"
    [ "sha512-$(openssl dgst -sha512 -binary "$cache/package.tgz" | openssl base64 -A)" = "$integrity" ] || exit 1
    mkdir -p "$cache/$version"
    tar -xzf "$cache/package.tgz" -C "$cache/$version" --strip-components 1 package/bin/ccusage package/LICENSE
fi
echo "$version" > "$cache/version"
echo "Bundling ccusage $version"
app=build/AgentBar.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$cache/$version/bin/ccusage" "$app/Contents/MacOS/"
cp "$cache/$version/LICENSE" "$app/Contents/Resources/ccusage-LICENSE"
codesign --force -s - "$app/Contents/MacOS/ccusage"
cp icon/AppIcon.icns "$app/Contents/Resources/"
swiftc -O -parse-as-library *.swift -o "$app/Contents/MacOS/AgentBar"
cat > "$app/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key><string>AgentBar</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundleIdentifier</key><string>local.agentbar</string>
    <key>CFBundleName</key><string>AgentBar</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
</dict>
</plist>
EOF
codesign --force -s - "$app"
echo "built $app"
