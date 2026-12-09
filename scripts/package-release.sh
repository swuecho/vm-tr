#!/bin/sh
# scripts/package-release.sh — build & package a self-contained macOS arm64 release tarball
# containing bin/vm-tr + prebuilt guest kernel, initrd, and Alpine .vmtr template.
set -eu
cd "$(dirname "$0")/.."

VERSION="${1:-v0.4.0}"
ARCH="darwin-arm64"
PKG="vm-tr-${VERSION}-${ARCH}"
STAGE="dist/${PKG}"
TARBALL="dist/${PKG}.tar.gz"

make test
make build

if [ ! -f guest/vmlinuz ] || [ ! -f guest/initrd.img ]; then
  echo "error: guest/vmlinuz and guest/initrd.img are required (run ./scripts/make-guest.sh first)" >&2
  exit 1
fi

rm -rf "$STAGE" "$TARBALL" "${TARBALL}.sha256"
mkdir -p "$STAGE/bin" "$STAGE/share/vm-tr"

cp .build/release/vm-tr "$STAGE/bin/vm-tr"
cp guest/vmlinuz "$STAGE/share/vm-tr/vmlinuz"
cp guest/initrd.img "$STAGE/share/vm-tr/initrd.img"
if [ -f guest/rootfs.raw ]; then
  .build/release/vm-tr import guest/rootfs.raw "$STAGE/share/vm-tr/alpine.vmtr"
elif [ -f guest/alpine.vmtr ]; then
  cp guest/alpine.vmtr "$STAGE/share/vm-tr/alpine.vmtr"
else
  echo "error: guest/rootfs.raw or guest/alpine.vmtr is required (run ./scripts/make-guest.sh first)" >&2
  exit 1
fi
cp vm-tr.entitlements "$STAGE/share/vm-tr/vm-tr.entitlements"
cp README.md "$STAGE/README.md"
cp LICENSE "$STAGE/LICENSE"

cat > "$STAGE/install.sh" << 'EOF'
#!/bin/sh
set -eu
SRC="$(cd "$(dirname "$0")" && pwd)"
PREFIX="${PREFIX:-$HOME/.local}"

mkdir -p "$PREFIX/bin" "$PREFIX/share/vm-tr"
cp "$SRC/bin/vm-tr" "$PREFIX/bin/vm-tr"
cp "$SRC/share/vm-tr/vmlinuz" "$PREFIX/share/vm-tr/vmlinuz"
cp "$SRC/share/vm-tr/initrd.img" "$PREFIX/share/vm-tr/initrd.img"
cp "$SRC/share/vm-tr/alpine.vmtr" "$PREFIX/share/vm-tr/alpine.vmtr"
cp "$SRC/share/vm-tr/vm-tr.entitlements" "$PREFIX/share/vm-tr/vm-tr.entitlements"
chmod +x "$PREFIX/bin/vm-tr"

# Clear macOS Gatekeeper quarantine (if downloaded via browser) and ad-hoc sign with virtualization entitlement
xattr -dr com.apple.quarantine "$PREFIX/bin/vm-tr" 2>/dev/null || true
codesign --force --sign - --entitlements "$PREFIX/share/vm-tr/vm-tr.entitlements" "$PREFIX/bin/vm-tr" >/dev/null 2>&1

echo "Installed vm-tr to $PREFIX/bin/vm-tr"
echo "Bundled guest assets in $PREFIX/share/vm-tr/"
case ":$PATH:" in
  *":$PREFIX/bin:"*) ;;
  *) echo "Add to PATH: export PATH=\"$PREFIX/bin:\$PATH\"" ;;
esac
EOF
chmod +x "$STAGE/install.sh"

tar -C dist -czf "$TARBALL" "$PKG"
shasum -a 256 "$TARBALL" | tee "${TARBALL}.sha256"
ls -lh "$TARBALL"
