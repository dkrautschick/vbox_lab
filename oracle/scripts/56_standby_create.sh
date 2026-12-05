#!/usr/bin/env bash
# Physical Standby per RMAN "duplicate ... from active database" aufbauen
# (laeuft als oracle auf dem Standby-Knoten). Ablauf wie in der oracle-base-
# Anleitung, aber mit vollstaendiger Parameterdatei, weil die Primaerseite
# ein RAC auf ASM ist und der Standby eine Einzelinstanz auf dem Dateisystem.
set -uo pipefail
. /opt/lab/scripts/lib.sh
. /opt/lab/oracle/ora_env.sh
. /home/oracle/scripts/setEnv.sh
export ORACLE_HOME=$DB_HOME ORACLE_SID=$DB_NAME
PRIM=${DB_NAME^^}_PRIM
PW=$LAB_ORA_PW_SYS
NET_ADMIN=$("$DB_HOME/bin/orabasehome")/network/admin
DBS=$("$DB_HOME/bin/orabaseconfig")/dbs
UQ=${STBY_UNQ^^}
mkdir -p "$NET_ADMIN" "$DBS"

log "Listener mit statischen Eintraegen (fuer RMAN und Broker) ..."
cat > "$NET_ADMIN/listener.ora" <<LSN
LISTENER =
  (DESCRIPTION_LIST =
    (DESCRIPTION =
      (ADDRESS = (PROTOCOL = TCP)(HOST = $STBY_FQ)(PORT = 1521))
      (ADDRESS = (PROTOCOL = IPC)(KEY = EXTPROC1521))
    )
  )

SID_LIST_LISTENER =
  (SID_LIST =
    (SID_DESC =
      (GLOBAL_DBNAME = $STBY_UNQ)
      (ORACLE_HOME = $DB_HOME)
      (SID_NAME = $ORACLE_SID)
    )
    (SID_DESC =
      (GLOBAL_DBNAME = ${STBY_UNQ}_DGMGRL)
      (ORACLE_HOME = $DB_HOME)
      (SID_NAME = $ORACLE_SID)
    )
  )

ADR_BASE_LISTENER = $ORACLE_BASE
LSN
lsnrctl stop >/dev/null 2>&1
lsnrctl start || die "Listener startet nicht."

log "Parameter der Primaerdatenbank abfragen ..."
compat=$(sqlplus -s "sys/\"$PW\"@$PRIM as sysdba" <<SQL | tr -d '[:space:]'
set heading off feedback off pagesize 0
whenever sqlerror exit 1
select value from v\$parameter where name = 'compatible';
exit;
SQL
)
[ -n "$compat" ] && [[ "$compat" != *ORA-* ]] || die "Primaerdatenbank ueber $PRIM nicht erreichbar: $compat"
log "compatible = $compat"

mkdir -p "$STBY_DATA_DIR/$UQ/controlfile" "$STBY_FRA_DIR/$UQ/controlfile" \
         "$ORACLE_BASE/admin/$STBY_UNQ/adump"
sga=$((LAB_ORA_MEMORY_MB * 3 / 4))
pga=$((LAB_ORA_MEMORY_MB / 4))
cat > "/tmp/init$ORACLE_SID.ora" <<PFILE
*.db_name='$DB_NAME'
*.db_unique_name='$STBY_UNQ'
*.compatible='$compat'
*.enable_pluggable_database=true
*.db_block_size=8192
*.sga_target=${sga}M
*.pga_aggregate_target=${pga}M
*.processes=320
*.open_cursors=300
*.control_files='$STBY_DATA_DIR/$UQ/controlfile/control01.ctl','$STBY_FRA_DIR/$UQ/controlfile/control02.ctl'
*.db_create_file_dest='$STBY_DATA_DIR'
*.db_recovery_file_dest='$STBY_FRA_DIR'
*.db_recovery_file_dest_size=15g
*.audit_file_dest='$ORACLE_BASE/admin/$STBY_UNQ/adump'
*.diagnostic_dest='$ORACLE_BASE'
*.remote_login_passwordfile='EXCLUSIVE'
*.standby_file_management='AUTO'
*.local_listener='(ADDRESS=(PROTOCOL=TCP)(HOST=$STBY_FQ)(PORT=1521))'
PFILE

orapwd file="$DBS/orapw$ORACLE_SID" password="$PW" entries=10 force=y ||
  die "orapwd fehlgeschlagen (Passwort braucht 8+ Zeichen, Ziffer und Sonderzeichen)."

log "Hilfsinstanz starten (nomount) ..."
echo "shutdown abort;" | sqlplus -s / as sysdba >/dev/null 2>&1    # falls ein frueherer Versuch noch laeuft
sqlplus -s / as sysdba <<SQL || die "Hilfsinstanz startet nicht."
whenever sqlerror exit 1
create spfile from pfile='/tmp/init$ORACLE_SID.ora';
startup nomount;
exit;
SQL

log "RMAN duplicate (kopiert die Datenbank vom laufenden RAC) ..."
rman target "sys/\"$PW\"@$PRIM" auxiliary "sys/\"$PW\"@${UQ}" <<RMAN
duplicate target database
  for standby
  from active database
  dorecover
  nofilenamecheck;
exit;
RMAN
rc=$?
[ "$rc" -eq 0 ] || die "RMAN duplicate fehlgeschlagen (Rueckgabewert $rc)."

sqlplus -s / as sysdba <<SQL || die "Broker-Start auf dem Standby fehlgeschlagen."
whenever sqlerror exit 1
alter system set dg_broker_start=true scope=both;
select name, db_unique_name, database_role, open_mode from v\$database;
exit;
SQL

# Start-/Stopp-Skripte fuer den systemd-Dienst (kein Grid auf dem Standby)
cat > /home/oracle/scripts/standby_start.sh <<'S'
#!/bin/bash
. /home/oracle/scripts/setEnv.sh
lsnrctl start
sqlplus -s / as sysdba <<SQL
startup mount;
exit;
SQL
S
cat > /home/oracle/scripts/standby_stop.sh <<'S'
#!/bin/bash
. /home/oracle/scripts/setEnv.sh
sqlplus -s / as sysdba <<SQL
shutdown immediate;
exit;
SQL
lsnrctl stop
S
chmod 0755 /home/oracle/scripts/standby_start.sh /home/oracle/scripts/standby_stop.sh
log "Standby-Datenbank $STBY_UNQ ist aufgebaut (mount)."
