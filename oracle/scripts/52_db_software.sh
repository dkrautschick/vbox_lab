#!/usr/bin/env bash
# Datenbank-Software installieren (laeuft als oracle).
#   52_db_software.sh rac      auf dem ersten RAC-Knoten, verteilt auf beide
#   52_db_software.sh single   auf dem Standby-Knoten
set -uo pipefail
. /opt/lab/scripts/lib.sh
. /opt/lab/oracle/ora_env.sh
MODE=${1:?rac oder single}

ZIP=$(ora_software "$LAB_ORA_DB_ZIP") || die "Datenbank-Archiv $LAB_ORA_DB_ZIP nicht gefunden (oracle/software)."
if [ ! -x "$DB_HOME/runInstaller" ]; then
  log "Entpacke $ZIP nach $DB_HOME ..."
  (cd "$DB_HOME" && unzip -oq "$ZIP") || die "Entpacken fehlgeschlagen."
fi

ARGS=(
  -responseFile "$DB_HOME/install/response/db_install.rsp"
  "installOption=INSTALL_DB_SWONLY"
  "ORACLE_HOSTNAME=$(hostname -s)"
  "UNIX_GROUP_NAME=oinstall"
  "INVENTORY_LOCATION=$ORA_INVENTORY"
  "SELECTED_LANGUAGES=en,en_GB"
  "ORACLE_HOME=$DB_HOME"
  "ORACLE_BASE=$ORACLE_BASE"
  "installEdition=EE"
  "OSDBA=dba" "OSBACKUPDBA=dba" "OSDGDBA=dba" "OSKMDBA=dba" "OSRACDBA=dba"
  "dbType=GENERAL_PURPOSE"
)
[ "$MODE" = rac ] && ARGS+=("clusterNodes=$RAC1,$RAC2")

"$DB_HOME/runInstaller" -ignorePrereq -waitforcompletion -silent "${ARGS[@]}"
rc=$?
log "runInstaller ($MODE) Rueckgabewert $rc"
ora_rc_ok "$rc"
