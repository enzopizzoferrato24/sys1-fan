#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "Error: Run with sudo: sudo ./scripts/uninstall.sh" >&2
  exit 1
fi

if [[ -n "${SUDO_USER:-}" ]]; then
  TARGET_USER="${SUDO_USER}"
  TARGET_UID="$(id -u "${TARGET_USER}")"
  TARGET_HOME="$(dscl . -read "/Users/${TARGET_USER}" NFSHomeDirectory | awk '{print $2}')"
  AGENT_PLIST="${TARGET_HOME}/Library/LaunchAgents/io.sys1fan.menu.plist"
  LEGACY_AGENT_PLIST="${TARGET_HOME}/Library/LaunchAgents/com.enzo.sys1-fan-menu.plist"

  echo "Stopping LaunchAgent io.sys1fan.menu..."
  launchctl bootout "gui/${TARGET_UID}/com.enzo.sys1-fan-menu" 2>/dev/null || true
  launchctl bootout "gui/${TARGET_UID}/io.sys1fan.menu" 2>/dev/null || true
  rm -f "${AGENT_PLIST}" "${LEGACY_AGENT_PLIST}"
fi

DAEMON_PLIST="/Library/LaunchDaemons/io.sys1fan.daemon.plist"
LEGACY_DAEMON_PLIST="/Library/LaunchDaemons/com.enzo.sys1-fan.plist"
echo "Stopping LaunchDaemon io.sys1fan.daemon..."
launchctl bootout system/com.enzo.sys1-fan 2>/dev/null || true
launchctl bootout system/io.sys1fan.daemon 2>/dev/null || true
rm -f "${DAEMON_PLIST}" "${LEGACY_DAEMON_PLIST}"

if [[ -x /usr/local/bin/sys1-fan ]]; then
  echo "Restoring Apple Automatic fan control..."
  /usr/local/bin/sys1-fan reset || true
fi

echo "Removing /usr/local/bin/sys1-fan and /Applications/Sys1FanMenu.app..."
rm -f /usr/local/bin/sys1-fan
rm -rf /Applications/Sys1FanMenu.app

echo "Uninstalled cleanly. Learned RLS model state in ~/.config/sys1-fan/model_state.json was preserved."
