#!/usr/bin/env bash

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT="$(cd "$SCRIPT_DIR/.." && pwd)"

# ENV_FILE selects a per-phone config (e.g. ENV_FILE=.env.se2); defaults to .env.
ENV_FILE="${ENV_FILE:-$PROJECT/.env}"
[[ "$ENV_FILE" = /* ]] || ENV_FILE="$PROJECT/$ENV_FILE"
if [[ -f "$ENV_FILE" ]]; then
  set -a
  # shellcheck disable=SC1090
  source "$ENV_FILE"
  set +a
fi

DEVICE_IP="${DEVICE_IP:-}"
DEVICE_USER="${DEVICE_USER:-root}"
DEVICE_PASS="${DEVICE_PASS:-alpine}"
LAUNCH_DAEMON_PLIST="/Library/LaunchDaemons/com.github.bryce.securitycamd.plist"

# Drop-in replacement for `sshpass -p PASS cmd...`. Real sshpass races with the
# post-quantum warning newer OpenSSH clients print and intermittently sends a
# garbled password; SSH_ASKPASS hands it to ssh/scp directly instead.
sshpass() {
  local pass=""
  if [[ "${1:-}" == "-p" ]]; then
    pass="$2"
    shift 2
  fi
  SECURITYCAM_SSH_PASS="$pass" SSH_ASKPASS="$SCRIPT_DIR/askpass.sh" SSH_ASKPASS_REQUIRE=force DISPLAY="${DISPLAY:-:0}" "$@"
}

require_command() {
  local name="$1"
  if ! command -v "$name" >/dev/null 2>&1; then
    echo "Missing required command: $name" >&2
    exit 2
  fi
}

require_device_ip() {
  if [[ -z "$DEVICE_IP" ]]; then
    echo "Set DEVICE_IP to the jailbroken iPhone address." >&2
    echo "Example: DEVICE_IP=192.168.1.50 $0" >&2
    exit 2
  fi
}

find_theos() {
  if [[ -n "${THEOS:-}" && -d "$THEOS/makefiles" ]]; then
    return
  fi
  if [[ -d "$PROJECT/theos/makefiles" ]]; then
    export THEOS="$PROJECT/theos"
    return
  fi
  if [[ -d "$HOME/theos/makefiles" ]]; then
    export THEOS="$HOME/theos"
    return
  fi
  if [[ -d "/opt/theos/makefiles" ]]; then
    export THEOS="/opt/theos"
    return
  fi
  if [[ -d "/tmp/theos/makefiles" ]]; then
    export THEOS="/tmp/theos"
    return
  fi

  echo "Theos was not found." >&2
  echo "Set THEOS=/path/to/theos or install Theos into one of:" >&2
  echo "  $PROJECT/theos" >&2
  echo "  $HOME/theos" >&2
  echo "  /opt/theos" >&2
  echo "  /tmp/theos" >&2
  exit 2
}

latest_deb() {
  ls -t "$PROJECT"/packages/*.deb 2>/dev/null | head -n1
}
