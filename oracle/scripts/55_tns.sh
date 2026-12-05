#!/usr/bin/env bash
# tnsnames.ora-Eintraege fuer Primaer- und Standby-Datenbank im DB-Home
# (laeuft als oracle auf jedem der drei Knoten).
set -uo pipefail
. /opt/lab/scripts/lib.sh
. /opt/lab/oracle/ora_env.sh
. /home/oracle/scripts/setEnv.sh
export ORACLE_HOME=$DB_HOME

# Bei Read-Only-Homes liegt network/admin unter ORACLE_BASE/homes/...
NET_ADMIN=$("$DB_HOME/bin/orabasehome")/network/admin
mkdir -p "$NET_ADMIN"
TNS=$NET_ADMIN/tnsnames.ora
touch "$TNS"
sed -i '/^# BEGIN vbox_lab$/,/^# END vbox_lab$/d' "$TNS"
cat >> "$TNS" <<TNS
# BEGIN vbox_lab
${DB_NAME^^}_PRIM =
  (DESCRIPTION =
    (ADDRESS = (PROTOCOL = TCP)(HOST = $SCAN_FQ)(PORT = 1521))
    (CONNECT_DATA = (SERVER = DEDICATED)(SERVICE_NAME = $DB_NAME))
  )

${STBY_UNQ^^} =
  (DESCRIPTION =
    (ADDRESS = (PROTOCOL = TCP)(HOST = $STBY_FQ)(PORT = 1521))
    (CONNECT_DATA = (SERVER = DEDICATED)(SERVICE_NAME = $STBY_UNQ))
  )

${PDB_NAME^^} =
  (DESCRIPTION =
    (ADDRESS = (PROTOCOL = TCP)(HOST = $SCAN_FQ)(PORT = 1521))
    (CONNECT_DATA = (SERVER = DEDICATED)(SERVICE_NAME = $PDB_NAME))
  )
# END vbox_lab
TNS
log "tnsnames.ora aktualisiert: $TNS"
