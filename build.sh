#!/bin/zsh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"

case "${1:-}" in
  --dmg|--package)
    REBUILD_APP=1 "$ROOT/scripts/build_dmg.sh"
    ;;
  --release)
    REBUILD_APP=1 "$ROOT/scripts/build_dmg.sh"
    VERSION="${APP_VERSION:-1.0.0}"
    "$ROOT/scripts/notarize.sh" "$ROOT/dist/PhotoShrink-${VERSION}-Universal.dmg"
    ;;
  --universal)
    BUILD_UNIVERSAL=1 "$ROOT/scripts/build_app.sh"
    ;;
  *)
    BUILD_UNIVERSAL=0 "$ROOT/scripts/build_app.sh"
    ;;
esac
