#!/bin/sh
set -eu
ROOT="$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)"
PREFIX="${QUOTAPIER_INSTALL_DIR:-$HOME/.local/bin}"
case "$PREFIX" in
  /) ;;
  */) PREFIX="${PREFIX%/}" ;;
esac
cd "$ROOT"
swift build -c release --product quotapier
BIN_DIR="$(swift build -c release --show-bin-path)"
mkdir -p "$PREFIX"
install -m 0755 "$BIN_DIR/quotapier" "$PREFIX/quotapier"
echo "Installed quotapier to $PREFIX/quotapier"
case ":${PATH:-}:" in
  *":$PREFIX:"*) ;;
  *) echo "Add $PREFIX to your PATH to run 'quotapier' directly." ;;
esac
