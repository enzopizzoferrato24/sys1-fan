#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "Error: Run with sudo: sudo ./scripts/install.sh" >&2
  exit 1
fi

if [[ -z "${SUDO_USER:-}" ]]; then
  echo "Error: SUDO_USER is not set. Run via sudo from your normal user account." >&2
  exit 1
fi

TARGET_USER="${SUDO_USER}"
TARGET_UID="$(id -u "${TARGET_USER}")"
TARGET_GID="$(id -g "${TARGET_USER}")"
TARGET_HOME="$(dscl . -read "/Users/${TARGET_USER}" NFSHomeDirectory | awk '{print $2}')"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
CONFIG_DIR="${TARGET_HOME}/.config/sys1-fan"
BIN_SRC="${REPO_DIR}/.build/release/sys1-fan"
MENU_SRC="${REPO_DIR}/.build/release/Sys1FanMenu"
BIN_DST="/usr/local/bin/sys1-fan"
APP_DST="/Applications/Sys1FanMenu.app"
DAEMON_PLIST="/Library/LaunchDaemons/io.sys1fan.daemon.plist"
AGENT_PLIST="${TARGET_HOME}/Library/LaunchAgents/io.sys1fan.menu.plist"
LEGACY_DAEMON_PLIST="/Library/LaunchDaemons/com.enzo.sys1-fan.plist"
LEGACY_AGENT_PLIST="${TARGET_HOME}/Library/LaunchAgents/com.enzo.sys1-fan-menu.plist"

if [[ ! -x "${BIN_SRC}" || ! -x "${MENU_SRC}" ]]; then
  echo "Release binaries missing; building as ${TARGET_USER}..."
  sudo -u "${TARGET_USER}" bash -c "cd '${REPO_DIR}' && swift build -c release"
fi

echo "Installing sys1-fan CLI to ${BIN_DST}..."
install -d -m 755 /usr/local/bin
install -m 755 -o root -g wheel "${BIN_SRC}" "${BIN_DST}"

echo "Installing Sys1FanMenu.app to ${APP_DST}..."
rm -rf "${APP_DST}"
mkdir -p "${APP_DST}/Contents/MacOS"
install -m 755 "${MENU_SRC}" "${APP_DST}/Contents/MacOS/Sys1FanMenu"

cat > "${APP_DST}/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key>
  <string>Sys1FanMenu</string>
  <key>CFBundleIdentifier</key>
  <string>io.sys1fan.menu</string>
  <key>CFBundleName</key>
  <string>Sys1FanMenu</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>1.0</string>
  <key>CFBundleVersion</key>
  <string>1</string>
  <key>LSMinimumSystemVersion</key>
  <string>13.0</string>
  <key>LSUIElement</key>
  <true/>
</dict>
</plist>
EOF

if command -v codesign >/dev/null 2>&1; then
  codesign --force --sign - "${APP_DST}" >/dev/null 2>&1 || true
fi

echo "Ensuring config directory ${CONFIG_DIR}..."
install -d -o "${TARGET_UID}" -g "${TARGET_GID}" -m 755 "${CONFIG_DIR}"
if [[ ! -f "${CONFIG_DIR}/control.json" ]]; then
  cat > "${CONFIG_DIR}/control.json" <<EOF
{
  "enabled" : true,
  "profile" : "balanced",
  "updatedAt" : "$(date -u +"%Y-%m-%dT%H:%M:%SZ")"
}
EOF
fi
chown -R "${TARGET_UID}:${TARGET_GID}" "${CONFIG_DIR}"

echo "Installing LaunchDaemon ${DAEMON_PLIST}..."
cat > "${DAEMON_PLIST}" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>io.sys1fan.daemon</string>
  <key>ProgramArguments</key>
  <array>
    <string>${BIN_DST}</string>
    <string>run</string>
    <string>--apply</string>
    <string>--daemon</string>
    <string>--config-dir</string>
    <string>${CONFIG_DIR}</string>
    <string>--owner-user</string>
    <string>${TARGET_USER}</string>
  </array>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
  <key>ExitTimeOut</key>
  <integer>10</integer>
  <key>ProcessType</key>
  <string>Background</string>
  <key>StandardOutPath</key>
  <string>/var/log/sys1-fan.log</string>
  <key>StandardErrorPath</key>
  <string>/var/log/sys1-fan.err.log</string>
</dict>
</plist>
EOF
chown root:wheel "${DAEMON_PLIST}"
chmod 644 "${DAEMON_PLIST}"

launchctl bootout system/com.enzo.sys1-fan 2>/dev/null || true
rm -f "${LEGACY_DAEMON_PLIST}"
launchctl bootout system/io.sys1fan.daemon 2>/dev/null || true
launchctl bootstrap system "${DAEMON_PLIST}"

echo "Installing LaunchAgent ${AGENT_PLIST}..."
install -d -o "${TARGET_UID}" -g "${TARGET_GID}" -m 755 "${TARGET_HOME}/Library/LaunchAgents"
cat > "${AGENT_PLIST}" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>io.sys1fan.menu</string>
  <key>ProgramArguments</key>
  <array>
    <string>${APP_DST}/Contents/MacOS/Sys1FanMenu</string>
  </array>
  <key>RunAtLoad</key>
  <true/>
</dict>
</plist>
EOF
chown "${TARGET_UID}:${TARGET_GID}" "${AGENT_PLIST}"
chmod 644 "${AGENT_PLIST}"

launchctl bootout "gui/${TARGET_UID}/com.enzo.sys1-fan-menu" 2>/dev/null || true
rm -f "${LEGACY_AGENT_PLIST}"
launchctl bootout "gui/${TARGET_UID}/io.sys1fan.menu" 2>/dev/null || true
launchctl bootstrap "gui/${TARGET_UID}" "${AGENT_PLIST}"

echo ""
echo "Installed! sys1-fan is now running automatically on boot."
echo "Passwordless controls:"
echo "  sys1-fan status"
echo "  sys1-fan toggle"
echo "  sys1-fan on | off"
echo "  sys1-fan profile balanced | performance | quiet"
echo "Menu bar icon: look for the fan icon in the top-right menu bar."
