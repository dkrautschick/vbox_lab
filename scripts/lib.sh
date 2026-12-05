#!/usr/bin/env bash
# Gemeinsame Shell-Helfer fuer alle Provisioning-Skripte.

LAB_STATE_DIR=/var/lib/lab
LAB_LOG_DIR=/var/log/lab
mkdir -p "$LAB_STATE_DIR" "$LAB_LOG_DIR" 2>/dev/null || true

log()  { printf '%s [lab] %s\n' "$(date '+%F %T')" "$*"; }
warn() { printf '%s [lab] WARN: %s\n' "$(date '+%F %T')" "$*" >&2; }
die()  { printf '%s [lab] FEHLER: %s\n' "$(date '+%F %T')" "$*" >&2; exit 1; }

banner() {
  echo "=============================================================================="
  log "$*"
  echo "=============================================================================="
}

# Schrittmarker: einmal erfolgreich gelaufene Schritte werden bei erneutem
# "vagrant provision" uebersprungen. Zum Wiederholen Marker loeschen:
#   rm /var/lib/lab/<name>.done
step_done() { [ -e "$LAB_STATE_DIR/$1.done" ]; }
mark_done() { date > "$LAB_STATE_DIR/$1.done"; }

# run_step <name> <funktion|kommando ...>
run_step() {
  local name=$1; shift
  if step_done "$name"; then
    log "Schritt '$name' bereits erledigt - uebersprungen."
    return 0
  fi
  banner "Schritt '$name'"
  "$@" || die "Schritt '$name' fehlgeschlagen."
  mark_done "$name"
}

# Distribution ermitteln: debian | fedora | ol
lab_distro() {
  # shellcheck disable=SC1091
  . /etc/os-release
  case "$ID" in
    debian|ubuntu) echo debian ;;
    fedora)        echo fedora ;;
    ol|rhel|rocky|almalinux|centos) echo ol ;;
    *)             echo "$ID" ;;
  esac
}

pkg_install() {
  case "$(lab_distro)" in
    debian) DEBIAN_FRONTEND=noninteractive apt-get install -y -q "$@" ;;
    *)      dnf install -y -q "$@" ;;
  esac
}

# Wiederholt ein Kommando (Netzwerk-Schluckauf beim Paketdownload).
retry() {
  local n=0 max=${RETRY_MAX:-4}
  until "$@"; do
    n=$((n + 1))
    [ "$n" -ge "$max" ] && return 1
    warn "Versuch $n fehlgeschlagen: $* - neuer Versuch in 10 s"
    sleep 10
  done
}

# Name der Netzwerkkarte zu einer MAC-Adresse (Schreibweise 080027A800D2)
dev_by_mac() {
  local want d
  want=$(echo "$1" | sed 's/../&:/g; s/:$//' | tr 'A-F' 'a-f')
  for d in /sys/class/net/*; do
    if [ "$(cat "$d/address" 2>/dev/null)" = "$want" ]; then
      basename "$d"
      return 0
    fi
  done
  return 1
}
