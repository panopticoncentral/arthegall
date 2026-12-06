#!/bin/sh
set -eu
repo="$SRCROOT/.."
dest="$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH/Services/node_modules"
dependencies="luxon ws"
for dependency in $dependencies; do
  if [ ! -f "$repo/node_modules/$dependency/package.json" ]; then
    # Xcode launched from Finder does not inherit the shell's Homebrew PATH.
    export PATH="$PATH:/opt/homebrew/bin:/usr/local/bin"
    if ! command -v npm >/dev/null 2>&1; then
      echo "error: Install Node.js 24.13 or later and make npm available on the Xcode build PATH." >&2
      exit 1
    fi
    echo "Installing missing service dependencies with npm ci"
    # Fetch the tarball URLs recorded in the lockfile even if npm is configured for another registry.
    (cd "$repo" && npm ci --no-audit --no-fund --replace-registry-host=never)
    break
  fi
done

mkdir -p "$dest/@arthegall"
for role in control-plane runner shared; do
  mkdir -p "$dest/@arthegall/$role"
  /usr/bin/rsync -a --delete "$repo/packages/$role/" "$dest/@arthegall/$role/"
done
for dependency in $dependencies; do
  mkdir -p "$dest/$dependency"
  /usr/bin/rsync -a --delete "$repo/node_modules/$dependency/" "$dest/$dependency/"
done
