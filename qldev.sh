#!/bin/bash
#
# qldev.sh — manage the daemon: build | install | uninstall
#
#   ./qldev.sh build                  compile QuickLookDev.app into /Applications (+ stable signature, QLDEV_IDENTITY)
#   ./qldev.sh install [--debug]      build + LaunchAgent (--debug: with a log)
#   ./qldev.sh uninstall              remove the app, the LaunchAgent, logs and lock
#
set -euo pipefail

PROJ_DIR="$(cd "$(dirname "$0")" && pwd)"
# An app bundle, not a bare binary: the Accessibility list and Activity Monitor show its name and icon.
APP="/Applications/QuickLookDev.app"
OUT="$APP/Contents/MacOS/qldev"
LABEL="com.qldev.daemon"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
OUT_LOG="$HOME/Library/Logs/qldev.out.log"

build() {
    local SDK="${SDK:-$(xcrun --sdk macosx --show-sdk-path)}"
    echo "==> Compiling QuickLookDev.app..."
    local TMP; TMP="$(mktemp -d)"   # in $TMPDIR, which macOS cleans
    local B="$TMP/QuickLookDev.app/Contents"
    mkdir -p "$B/MacOS" "$B/Resources"
    swiftc -O -swift-version 6 -sdk "$SDK" -target "$(uname -m)-apple-macos15.0" \
        -framework Cocoa -framework Carbon -framework QuickLookUI -framework Quartz \
        -module-name qldev -o "$B/MacOS/qldev" "$PROJ_DIR"/src/*.swift
    cp "$PROJ_DIR/assets/"*.js "$B/Resources/"            # highlight.js + marked, read from the bundle (kAssetsDir)
    cp "$PROJ_DIR/icon/qldev.icns" "$B/Resources/AppIcon.icns"
    cat > "$B/Info.plist" <<INFOEOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key><string>$LABEL</string>
    <key>CFBundleName</key><string>QuickLookDev</string>
    <key>CFBundleDisplayName</key><string>QuickLookDev</string>
    <key>CFBundleExecutable</key><string>qldev</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>1.0</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>LSMinimumSystemVersion</key><string>15.0</string>
    <!-- A background agent: no Dock icon, no menu bar -->
    <key>LSUIElement</key><true/>
    <!-- Without it macOS refuses every Apple Event without asking: the Finder-selection fallback (Selection.swift) -->
    <key>NSAppleEventsUsageDescription</key><string>QuickLookDev asks Finder for the selected files when Accessibility cannot name them, as with a file an editor has just saved.</string>
</dict>
</plist>
INFOEOF
    # Stable signature: the Accessibility grant is tied to the certificate (designated requirement by
    # cert leaf), not to the cdhash, so it survives rebuilds. A self-signed cert fails policy trust
    # (hence find-identity without -p codesigning), but codesign signs with it.
    local IDENT="${QLDEV_IDENTITY:-qldev-sign}"
    local SIGNED=0
    if security find-identity 2>/dev/null | grep "$IDENT" >/dev/null; then   # not -q: an early exit SIGPIPEs security under pipefail
        codesign --force --sign "$IDENT" "$TMP/QuickLookDev.app"
        SIGNED=1
    else
        codesign --force --sign - "$TMP/QuickLookDev.app"   # ad-hoc: still seals the bundle's resources
    fi
    # A new bundle moved into place, not written over: the kernel remembers the old inode's signature and kills the relaunch (Code Signature Invalid).
    if [ -w "$(dirname "$APP")" ]; then
        rm -rf "$APP"; mv "$TMP/QuickLookDev.app" "$APP"
    else
        # Two commands, not an && list: set -e skips a failure on its left side and the build would report success.
        sudo rm -rf "$APP"
        sudo mv "$TMP/QuickLookDev.app" "$APP"
    fi
    # Checked as macOS checks a launch: a resource fork or Finder info in the bundle gets it killed at start.
    codesign -v --strict "$APP"
    if [ "$SIGNED" = 1 ]; then
        echo "    Built and signed ($IDENT) — the Accessibility grant survives the rebuild"
    else
        echo "    Built (ad-hoc signature — the Accessibility grant is lost on every rebuild; see docs/how-it-works.md, \"Stable code signature\")"
    fi
}

install_daemon() {
    # --debug: the daemon writes ~/Library/Logs/qldev.log (events, errors, tap counts) and its stdout/stderr; default: no log.
    local debug=0; [ "${1:-}" = "--debug" ] && debug=1
    local env="<key>MallocSpaceEfficient</key><string>1</string>" out=""
    if [ "$debug" = 1 ]; then
        env="$env<key>QLDEV_DEBUG</key><string>1</string>"
        out="<key>StandardOutPath</key><string>$OUT_LOG</string><key>StandardErrorPath</key><string>$OUT_LOG</string>"
    fi
    build
    remove_bare_install

    echo "==> LaunchAgent..."
    launchctl unload "$PLIST" 2>/dev/null || true
    mkdir -p "$(dirname "$PLIST")"   # missing on a fresh account
    cat > "$PLIST" <<PLISTEOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>$LABEL</string>
    <key>ProgramArguments</key><array><string>$OUT</string></array>
    <key>RunAtLoad</key><true/>
    <!-- Restart after a crash or kill, not after a clean exit (a second instance finding the lock taken) -->
    <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
    <!-- malloc hands freed pages back: without it each scanned PDF left more behind (133 → 264 MB over 6) -->
    <key>EnvironmentVariables</key><dict>$env</dict>
    $out
</dict>
</plist>
PLISTEOF
    launchctl load "$PLIST"
    sleep 1
    # Asked by label, not `launchctl list | grep -q`: grep quitting early gets launchctl a SIGPIPE, and pipefail fails the check.
    if launchctl print "gui/$(id -u)/$LABEL" >/dev/null 2>&1; then
        echo
        echo "QuickLookDev is running. Until it has Accessibility it waits (macOS asks once); turn it on:"
        echo "    System Settings → Privacy & Security → Accessibility → QuickLookDev"
        echo "It starts by itself within a couple of seconds of the grant."
        echo "Try it: select any file in Finder and press space."
        if [ "$debug" = 1 ]; then echo "Debug log: ~/Library/Logs/qldev.log (and $OUT_LOG)"; fi
    else
        echo "It did not start.$([ "$debug" = 1 ] && echo " Log: cat $OUT_LOG" || echo " Reinstall with --debug for a log.")"; exit 1
    fi
}

# Before QuickLookDev.app, qldev was a bare binary with its assets beside it: gone on install and uninstall.
remove_bare_install() {
    local old
    for old in /usr/local/bin/qldev /usr/local/share/qldev; do
        if [ -e "$old" ]; then rm -rf "$old" 2>/dev/null || sudo rm -rf "$old"; fi
    done
}

uninstall_daemon() {
    launchctl unload "$PLIST" 2>/dev/null || true
    rm -f "$PLIST"
    killall qldev 2>/dev/null || true
    rm -f "$HOME/Library/Logs/qldev.log" "$OUT_LOG" "$HOME/Library/Caches/qldev.lock"
    defaults delete "$LABEL" 2>/dev/null || true   # its preferences: the build that last ran, the player's time display, the wrap toggle
    if [ -w "$(dirname "$APP")" ]; then rm -rf "$APP"; else sudo rm -rf "$APP"; fi
    remove_bare_install
    echo "QuickLookDev removed. Now remove it from System Settings → Privacy & Security → Accessibility."
}

case "${1:-install}" in
    build)     build ;;
    install)   install_daemon "${2:-}" ;;
    uninstall) uninstall_daemon ;;
    *) echo "usage: $0 {build|install [--debug]|uninstall}"; exit 1 ;;
esac
