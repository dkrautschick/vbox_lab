#!/usr/bin/env bash
# PostgreSQL-Labor auf Debian und Fedora:
#   - alle PostgreSQL-Hauptversionen aus LAB_PG_VERSIONS inkl. contrib
#     (Paket aus dem PGDG-Repository, sonst Bau aus dem Quelltext)
#   - je Version: pg_wait_sampling, pg_stat_kcache, powa, pg_profile,
#     pg_stat_monitor (Paket, sonst Bau aus dem Quelltext)
#   - patroni, pgbackrest, pg_top, pg_activity, bashtop, bpytop
#   - pgBasEnv fuer den Benutzer postgres
#   - Abschlusstest: jede Extension wird in einem Wegwerf-Cluster angelegt
# Laeuft als root, ist wiederholbar und protokolliert nach /var/log/lab/.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=scripts/lib.sh
. "$HERE/../scripts/lib.sh"
# shellcheck source=postgres/pg_lab.conf
. "$HERE/pg_lab.conf"
[ -f /etc/lab/lab.env ] && . /etc/lab/lab.env

DISTRO=$(lab_distro)
PG_VERSIONS=${LAB_PG_VERSIONS:-"10 11 12 13 14 15 16 17 18 19"}
BUILD_MISSING=${LAB_PG_BUILD_MISSING:-true}
INSTALL_ETCD=${LAB_PG_INSTALL_ETCD:-false}
JOBS=$(nproc)
EXTENSIONS="pg_wait_sampling pg_stat_kcache powa pg_profile pg_stat_monitor"
MATRIX=$LAB_STATE_DIR/pg_matrix.tsv
TESTDIR=/var/tmp/lab-pgtest

exec > >(tee -a "$LAB_LOG_DIR/postgres.log") 2>&1

# shellcheck source=postgres/lib_pg.sh
. "$HERE/lib_pg.sh"

banner "PostgreSQL-Labor auf $(hostname) ($DISTRO), Versionen: $PG_VERSIONS"

run_step pg_repo        pg_setup_repo
run_step pg_tools_base  pg_install_base_tools

for v in $PG_VERSIONS; do
  run_step "pg_${v}_server" pg_install_server "$v"
done

for v in $PG_VERSIONS; do
  if [ -z "$(pg_home "$v")" ]; then
    warn "PostgreSQL $v ist nicht installiert - Extensions uebersprungen."
    continue
  fi
  run_step "pg_${v}_extensions" pg_install_extensions "$v"
done

run_step pg_cluster_tools pg_install_cluster_tools
run_step pg_basenv        pg_install_pgbasenv

banner "Abschlusstest"
pg_report
# Skripte dauerhaft ablegen, damit der Bericht spaeter ohne Vagrant laeuft.
install -d /usr/local/lib/vbox_lab/scripts /usr/local/lib/vbox_lab/postgres
install -m 0644 "$HERE/../scripts/lib.sh" /usr/local/lib/vbox_lab/scripts/
install -m 0644 "$HERE"/*.sh "$HERE"/pg_lab.conf /usr/local/lib/vbox_lab/postgres/
printf '#!/bin/sh\nexec bash /usr/local/lib/vbox_lab/postgres/pg_lab_report.sh "$@"\n' > /usr/local/bin/pg_lab_report
chmod 0755 /usr/local/bin/pg_lab_report
log "Fertig. Uebersicht jederzeit mit: sudo pg_lab_report"
