#!/bin/sh
# scripts/make-app.sh: builds dist/vm-tr.app, which carries the vm-tr command and, when guest/ has them,
# the guest kernel, initrd and Alpine template.
set -eu
cd "$(dirname "$0")/.."
APP=dist/vm-tr.app
VERSION=$(sed -n 's/^public let vmtrVersion = "\(.*\)"/\1/p' Sources/VmtrHost/Control.swift)

make build & CLI=$!
swift build -c release --package-path app
wait $CLI

rm -rf dist/vm-tr.app
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/bin" "$APP/Contents/Resources/share/vm-tr"
cp app/.build/release/VMTrApp "$APP/Contents/MacOS/vm-tr-app"
for b in app/.build/release/*.bundle; do
  if [ -d "$b" ]; then cp -R "$b" "$APP/Contents/Resources/"; fi
done
cp .build/release/vm-tr "$APP/Contents/Resources/bin/vm-tr"
cp LICENSE "$APP/Contents/Resources/LICENSE"
cp app/.build/checkouts/SwiftTerm/LICENSE "$APP/Contents/Resources/LICENSE-SwiftTerm"
for f in vmlinuz initrd.img alpine.vmtr; do
  if [ -f "guest/$f" ]; then
    cp -L "guest/$f" "$APP/Contents/Resources/share/vm-tr/$f"
  else
    echo "note: guest/$f is missing; the app will look for an installed one" >&2
  fi
done
cat > "$APP/Contents/Info.plist" << EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleExecutable</key><string>vm-tr-app</string>
	<key>CFBundleIdentifier</key><string>io.github.swuecho.vm-tr</string>
	<key>CFBundleName</key><string>vm-tr</string>
	<key>CFBundlePackageType</key><string>APPL</string>
	<key>CFBundleShortVersionString</key><string>$VERSION</string>
	<key>CFBundleVersion</key><string>$VERSION</string>
	<key>LSApplicationCategoryType</key><string>public.app-category.developer-tools</string>
	<key>LSMinimumSystemVersion</key><string>14.0</string>
	<key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
EOF
# Inside out: only the command that boots VMs needs the virtualization entitlement.
codesign --force --sign - --entitlements vm-tr.entitlements "$APP/Contents/Resources/bin/vm-tr"
codesign --force --sign - "$APP"
codesign --verify --strict "$APP"
echo "built $APP ($VERSION)"
