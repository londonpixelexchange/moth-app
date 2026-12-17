#!/bin/bash
# Copyright (c) 2026 T E Vaughan.
# SPDX-License-Identifier: GPL-3.0-or-later
# Licensed under GNU GPL version 3 or later. See LICENSE.

set -euo pipefail
ROOT="$(cd "$(dirname "$0")" && pwd -P)"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
MOTH_DERIVED_DATA="${MOTH_DERIVED_DATA:-$ROOT/Build/DerivedData}"
MOTH_ARCH="$(uname -m)"
"$DEVELOPER_DIR/usr/bin/xcodebuild" -project "$ROOT/Moth.xcodeproj" -scheme Moth -configuration Release -destination "platform=macOS,arch=$MOTH_ARCH" -derivedDataPath "$MOTH_DERIVED_DATA" -clonedSourcePackagesDirPath "$ROOT/Build/SourcePackages" build CODE_SIGNING_ALLOWED=NO "ARCHS=$MOTH_ARCH"
mkdir -p "$ROOT/Build"
stage="$(mktemp -d "$ROOT/Build/.stage.XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT
MOTH_STAGED_APP="$stage/Moth.app"
ditto "$MOTH_DERIVED_DATA/Build/Products/Release/Moth.app" "$MOTH_STAGED_APP"
codesign --force --deep --sign - "$MOTH_STAGED_APP"
# Keep mapped files intact while a local build is running.
previous=""
retired="$ROOT/Build/.retired"
[[ ! -L "$retired" ]] || exit 1
mkdir -p "$retired"
if [[ -d "$ROOT/Build/Moth.app" ]]; then
  previous="$(mktemp -d "$retired/build.XXXXXXXX")"
  mv "$ROOT/Build/Moth.app" "$previous/Moth.app"
fi
if ! mv "$MOTH_STAGED_APP" "$ROOT/Build/Moth.app"; then
  if [[ -n "${previous:-}" ]]; then
    mv "$previous/Moth.app" "$ROOT/Build/Moth.app"
  fi
  exit 1
fi
# Retry busy bundles on the next build. Keep everything if inspection fails.
if /usr/sbin/lsof -nP -Fn -u "$UID" > "$stage/open-files" && grep -q '^n/' "$stage/open-files"; then
  for dir in "$retired"/build.????????; do
    [[ -d "$dir" && ! -L "$dir" ]] || continue
    if grep -Fq "n$dir/" "$stage/open-files"; then
      continue
    elif [[ $? == 1 ]]; then
      rm -rf "$dir/Moth.app"
      rmdir "$dir"
    fi
  done
else
  echo "Could not check open files. Retaining previous builds for now." >&2
fi
# Register the final stable location after moving the signed bundle into place.
# Archived running builds must not become Launch Services' preferred icon source.
touch "$ROOT/Build/Moth.app"
"/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister" -f "$ROOT/Build/Moth.app"
printf '\nBuilt: %s\n' "$ROOT/Build/Moth.app"
