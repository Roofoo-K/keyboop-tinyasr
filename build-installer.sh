#!/bin/bash
# Собирает приложение и установщик "Keyboop TinyASR.pkg" (ставит в /Applications).
# Подпись ad-hoc: пакет для своего Mac; на чужом Gatekeeper его не пропустит без Developer ID.
set -e
cd "$(dirname "$0")"
KEYBOOP_SIGN_ID="${KEYBOOP_SIGN_ID:--}" bash build-app.sh
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
mkdir "$STAGE/root"
ditto "Keyboop TinyASR.app" "$STAGE/root/Keyboop TinyASR.app"
pkgbuild --analyze --root "$STAGE/root" "$STAGE/components.plist" >/dev/null
# Без этого установщик может «переехать» поверх найденной на диске копии вместо /Applications.
plutil -replace 0.BundleIsRelocatable -bool NO "$STAGE/components.plist"
mkdir -p dist
pkgbuild --root "$STAGE/root" --component-plist "$STAGE/components.plist" \
  --identifier ru.keyboop.tinyasr --version 0.4.10.1 --install-location /Applications \
  "dist/Keyboop TinyASR.pkg"
