#!/usr/bin/env bash
# Anmeldebenutzer auf jeder Labor-VM (LAB_USERS, Standard: postgres oracle):
#   - Benutzer anlegen, falls es ihn noch nicht gibt
#   - SSH-Anmeldung mit den Schluesseln aus LAB_SSH_PUBKEYS
#   - sudo ohne Passwort fuer alle Kommandos
# Laeuft als root nach dem eigentlichen Provisioning, damit die PostgreSQL-
# Pakete bzw. das Oracle-Preinstall-Paket "ihren" Benutzer selbst anlegen.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=scripts/lib.sh
. "$HERE/lib.sh"

DISTRO=$(lab_distro)
USERS=${LAB_USERS:-}
[ -n "$USERS" ] || { log "Keine zusaetzlichen Benutzer konfiguriert (login_users)."; exit 0; }

ensure_user() {
  local u=$1 home
  if id "$u" >/dev/null 2>&1; then
    return 0
  fi
  case "$u" in
    postgres)
      # wie die PostgreSQL-Pakete: Systembenutzer mit Home unter /var/lib
      home=/var/lib/pgsql
      [ "$DISTRO" = debian ] && home=/var/lib/postgresql
      useradd --system --user-group --create-home --home-dir "$home" \
              --shell /bin/bash --comment "PostgreSQL Server" postgres
      ;;
    oracle)
      # Auf den Oracle-Knoten legt das Preinstall-Paket den Benutzer mit den
      # richtigen Gruppen an - dem darf dieses Skript nicht zuvorkommen.
      [ -z "${LAB_ORA_ROLE:-}" ] || die "Benutzer oracle fehlt - zuerst muss der Schritt 'os-prep' laufen."
      useradd --user-group --create-home --shell /bin/bash --comment "Oracle" oracle
      ;;
    *)
      useradd --user-group --create-home --shell /bin/bash "$u"
      ;;
  esac
  log "Benutzer $u angelegt ($(getent passwd "$u" | cut -d: -f6))."
}

# Frisch angelegte Konten haben ein gesperrtes Passwort ("!"). Fuer die
# Anmeldung per Schluessel reicht "kein gueltiges Passwort" ("*").
allow_key_login() {
  local u=$1 pw
  pw=$(getent shadow "$u" | cut -d: -f2)
  case "$pw" in
    '!'*|'') usermod -p '*' "$u" ;;
  esac
}

sudo_for_all() {
  local file=/etc/sudoers.d/90-vbox-lab tmp u
  command -v visudo >/dev/null 2>&1 || pkg_install sudo
  tmp=$(mktemp)
  {
    echo "# vbox_lab: sudo ohne Passwort fuer die Laborbenutzer"
    for u in $USERS; do
      echo "$u ALL=(ALL:ALL) NOPASSWD: ALL"
    done
  } > "$tmp"
  if ! visudo -cf "$tmp" >/dev/null; then
    rm -f "$tmp"
    die "sudoers-Datei ungueltig - nichts geaendert."
  fi
  install -m 0440 -o root -g root "$tmp" "$file"
  rm -f "$tmp"
}

# Arbeitsverzeichnis /home/postgres. Das Home des Benutzers bleibt dort, wo es
# die PostgreSQL-Pakete erwarten (/var/lib/postgresql bzw. /var/lib/pgsql).
postgres_workdir() {
  local dir=/home/postgres
  id postgres >/dev/null 2>&1 || return 0
  [ -d "$dir" ] || install -d -m 0700 "$dir"
  chown "postgres:$(id -gn postgres)" "$dir"
  if command -v restorecon >/dev/null 2>&1; then
    restorecon "$dir" 2>/dev/null || true
  fi
}

banner "Benutzer auf $(hostname): $USERS"
for u in $USERS; do
  ensure_user "$u"
  allow_key_login "$u"
  install_authorized_keys "$u"
done
postgres_workdir
sudo_for_all
[ -n "${LAB_SSH_PUBKEYS:-}" ] || warn "Keine SSH-Schluessel konfiguriert - Anmeldung als $USERS nur ueber 'sudo su -'."
log "Benutzer eingerichtet: $USERS (SSH-Schluessel, sudo ohne Passwort)."
