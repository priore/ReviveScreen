#!/bin/sh
set -e
cd "$(dirname "$0")"
app="ReviveScreen.app"
bin="$app/Contents/MacOS/ReviveScreen"
# rebuild only on source change: a new signature makes macOS ask for permissions again
stale=
[ -x "$bin" ] || stale=1
for f in main.swift Settings.swift Touch.swift Auth.swift bridge.h Info.plist run.sh AppIcon.icns; do
  if [ "$f" -nt "$bin" ]; then stale=1; fi
done
if [ -n "$stale" ]; then
  mkdir -p "$app/Contents/MacOS"
  cp Info.plist "$app/Contents/Info.plist"
  mkdir -p "$app/Contents/Resources"
  cp AppIcon.icns "$app/Contents/Resources/"
  swiftc -O -swift-version 5 -target "$(uname -m)-apple-macos14.0" -import-objc-header bridge.h main.swift Settings.swift Touch.swift Auth.swift -o "$bin"
  # a stable identity keeps the Screen Recording permission across rebuilds
  # macOS trashes an app signed with a revoked certificate as malware, and find-identity -v still lists such certificates
  signed=
  for id in $(security find-identity -v -p codesigning | awk '/"Apple Development: /{print $2}' | awk '!seen[$0]++'); do
    codesign --force --sign "$id" "$app" || continue
    case $(spctl -a -t exec -vv "$app" 2>&1) in *CERT_REVOKED*) continue ;; esac
    signed=1; break
  done
  if [ -z "$signed" ]; then
    echo "run.sh: signing ad-hoc" >&2
    codesign --force --sign - "$app"
  fi
fi
[ "$1" = "--selftest" ] && exec "$bin" --selftest
open "$app"
