#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
APP="/Applications/TouchBarLyrics.app"

if [ ! -d "$APP/Contents/Frameworks/MediaRemoteAdapter.framework" ] || [ ! -f "$APP/Contents/Resources/run.pl" ]; then
  echo "Error: $APP must already contain MediaRemoteAdapter.framework and Resources/run.pl" >&2
  exit 1
fi

pkill -x TouchBarLyrics || true
pkill -f "TouchBarLyrics.app/Contents/Resources/run.pl" || true
sleep 1

swiftc -O \
  -import-objc-header "$ROOT/src/Bridge.h" \
  "$ROOT/src/main.swift" \
  -framework AppKit \
  -framework ApplicationServices \
  -framework QuartzCore \
  -F /System/Library/PrivateFrameworks -framework DFRFoundation \
  -o "$APP/Contents/MacOS/TouchBarLyrics"

codesign --force --deep --sign - "$APP"
echo "Built and signed: $APP"
echo "Note: Re-signing invalidates macOS Accessibility TCC approval; reset/re-approve if needed."
