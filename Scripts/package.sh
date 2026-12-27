#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/build"
BUILD_NUMBERS="$ROOT/.dmg-build-number"
APP_NAME="LightIsland"
DMG_PREFIX="$APP_NAME-v1.0."
mkdir -p "$OUT"

# Keep the advisory lock on fd 9 until packaging finishes.
exec 9<>"$BUILD_NUMBERS"
/usr/bin/perl -MFcntl=:flock -e 'flock(STDIN, LOCK_EX) or die "Cannot lock build numbers: $!\n"' <&9

last_patch="$(tail -n 1 "$BUILD_NUMBERS")"
last_patch="${last_patch:-0}"
if ! [[ "$last_patch" =~ ^(0|[1-9][0-9]*)$ ]]; then
  printf '无效的 DMG 构建编号：%s\n' "$last_patch" >&2
  exit 1
fi
for image in "$OUT/$DMG_PREFIX"*.dmg; do
  [[ -e "$image" ]] || continue
  patch="${image##*/}"
  patch="${patch#"$DMG_PREFIX"}"
  patch="${patch%.dmg}"
  if [[ "$patch" =~ ^[1-9][0-9]*$ ]] && (( patch > last_patch )); then
    last_patch="$patch"
  fi
done
patch=$((last_patch + 1))
dmg_name="$DMG_PREFIX$patch.dmg"
dmg="$OUT/$dmg_name"

WORK="$(mktemp -d "$OUT/.package.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
STAGE="$WORK/stage"
mkdir "$STAGE"
"$ROOT/Scripts/build.sh" "$STAGE/$APP_NAME.app"
ln -s /Applications "$STAGE/Applications"
hdiutil create -quiet -volname "$APP_NAME" -srcfolder "$STAGE" -format UDZO "$WORK/$dmg_name"
mv "$WORK/$dmg_name" "$dmg"
printf '%s\n' "$patch" >> "$BUILD_NUMBERS"
printf 'DMG: %s\n' "$dmg"
stat -f 'Size: %z bytes' "$dmg"
