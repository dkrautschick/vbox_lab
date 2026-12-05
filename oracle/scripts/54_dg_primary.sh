#!/usr/bin/env bash
# Primaerdatenbank (RAC) fuer Data Guard vorbereiten - die "manuellen Schritte"
# aus der oracle-base-Anleitung, angepasst an RAC: Archivelog, Force Logging,
# Standby-Redo-Logs fuer jeden Thread, Flashback, Broker-Dateien in ASM.
# Laeuft als oracle auf dem ersten RAC-Knoten.
set -uo pipefail
. /opt/lab/scripts/lib.sh
. /opt/lab/oracle/ora_env.sh
. /home/oracle/scripts/setEnv.sh
UP=${DB_NAME^^}

sqlq() { sqlplus -s / as sysdba <<SQL
set heading off feedback off pagesize 0 verify off
whenever sqlerror exit 1
$1
exit;
SQL
}

mode=$(sqlq "select log_mode from v\$database;" | tr -d '[:space:]')
log "Log-Modus: $mode"
if [ "$mode" != ARCHIVELOG ]; then
  log "Schalte Archivelog-Modus ein (Datenbank wird kurz gestoppt) ..."
  srvctl stop database -d "$DB_NAME" || die "srvctl stop database fehlgeschlagen."
  sqlplus -s / as sysdba <<SQL || die "Umschalten auf Archivelog fehlgeschlagen."
whenever sqlerror exit 1
startup mount;
alter database archivelog;
shutdown immediate;
exit;
SQL
  srvctl start database -d "$DB_NAME" || die "srvctl start database fehlgeschlagen."
fi

sqlplus -s / as sysdba <<SQL || die "Data-Guard-Vorbereitung der Primaerdatenbank fehlgeschlagen."
whenever sqlerror exit 1
set serveroutput on
alter system set db_recovery_file_dest_size=15g scope=both sid='*';
alter database force logging;
alter system set standby_file_management=auto scope=both sid='*';

-- Standby-Redo-Logs: je Thread eine Gruppe mehr als Online-Redo-Log-Gruppen
declare
  l_size number;
  l_have number;
  l_grp  number;
begin
  select max(bytes) into l_size from v\$log;
  select max(group#) into l_grp from (select group# from v\$log union all select group# from v\$standby_log);
  for t in (select thread#, count(*) cnt from v\$log group by thread# order by thread#) loop
    select count(*) into l_have from v\$standby_log where thread# = t.thread#;
    for i in l_have + 1 .. t.cnt + 1 loop
      l_grp := l_grp + 1;
      execute immediate 'alter database add standby logfile thread ' || t.thread# ||
                        ' group ' || l_grp || ' size ' || l_size;
      dbms_output.put_line('Standby-Redo-Log Thread ' || t.thread# || ' Gruppe ' || l_grp);
    end loop;
  end loop;
end;
/

declare
  l_on varchar2(20);
begin
  select flashback_on into l_on from v\$database;
  if l_on = 'NO' then
    execute immediate 'alter database flashback on';
  end if;
end;
/

-- Broker-Konfigurationsdateien muessen bei RAC auf gemeinsamem Speicher liegen.
alter system set dg_broker_start=false scope=both sid='*';
alter system set dg_broker_config_file1='+DATA/$UP/dr1$DB_NAME.dat' scope=both sid='*';
alter system set dg_broker_config_file2='+RECO/$UP/dr2$DB_NAME.dat' scope=both sid='*';
alter system set dg_broker_start=true scope=both sid='*';
alter system archive log current;
exit;
SQL
# RMAN sichert beim Duplizieren die Kontrolldatei; deren Snapshot muss bei RAC
# auf gemeinsamem Speicher liegen (sonst ORA-00245).
rman target / <<RMAN || die "RMAN-Konfiguration fehlgeschlagen."
configure snapshot controlfile name to '+RECO/$UP/snapcf_$DB_NAME.f';
exit;
RMAN
log "Primaerdatenbank ist fuer Data Guard vorbereitet."
