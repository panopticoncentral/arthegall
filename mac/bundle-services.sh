#!/bin/sh
set -eu
repo="$SRCROOT/.."
dest="$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH/Services/node_modules"
mkdir -p "$dest/@arthegall"
for role in control-plane runner shared; do
  mkdir -p "$dest/@arthegall/$role"
  /usr/bin/rsync -a --delete "$repo/packages/$role/" "$dest/@arthegall/$role/"
done
for dependency in luxon ws; do
  cp -R "$repo/node_modules/$dependency" "$dest/"
done
