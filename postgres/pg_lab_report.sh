#!/usr/bin/env bash
# Zeigt, welche PostgreSQL-Versionen, Extensions und Werkzeuge auf diesem
# Knoten vorhanden sind.
#   pg_lab_report           Uebersicht aus dem letzten Provisioning
#   pg_lab_report --test    alle Extensions erneut in Wegwerf-Clustern pruefen
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=scripts/lib.sh
. "$HERE/../scripts/lib.sh"
# shellcheck source=postgres/pg_lab.conf
. "$HERE/pg_lab.conf"
[ -f /etc/lab/lab.env ] && . /etc/lab/lab.env
[ "$(id -u)" -eq 0 ] || die "Bitte als root ausfuehren (sudo pg_lab_report)."

DISTRO=$(lab_distro)
PG_VERSIONS=${LAB_PG_VERSIONS:-"10 11 12 13 14 15 16 17 18 19"}
BUILD_MISSING=false
INSTALL_ETCD=false
JOBS=$(nproc)
EXTENSIONS="pg_wait_sampling pg_stat_kcache powa pg_profile pg_stat_monitor"
MATRIX=$LAB_STATE_DIR/pg_matrix.tsv
TESTDIR=/var/tmp/lab-pgtest
# shellcheck source=postgres/lib_pg.sh
. "$HERE/lib_pg.sh"

if [ "${1:-}" = "--test" ]; then
  for v in $PG_VERSIONS; do
    [ -n "$(pg_home "$v")" ] || continue
    if ! pg_test_start "$v" "$(pg_test_libs "$v")"; then
      pg_test_stop "$v"
      continue
    fi
    for ext in $EXTENSIONS; do
      st=$(ext_state_file "$v" "$ext")
      [ -s "$st" ] || continue
      how=$(awk '{print $2}' "$st")
      case "$(awk '{print $1}' "$st")" in
        fehlt) continue ;;
      esac
      if ext_check "$v" "$ext"; then echo "ok $how" > "$st"; else echo "defekt $how" > "$st"; fi
    done
    pg_test_stop "$v"
  done
fi
pg_report
