#!/usr/bin/env bash
# RAC-Datenbank (CDB mit einer PDB) auf ASM anlegen. Laeuft als oracle auf dem
# ersten RAC-Knoten.
set -uo pipefail
. /opt/lab/scripts/lib.sh
. /opt/lab/oracle/ora_env.sh
. /home/oracle/scripts/setEnv.sh

dbca -silent -createDatabase \
  -templateName General_Purpose.dbc \
  -gdbname "$DB_NAME" -responseFile NO_VALUE \
  -characterSet AL32UTF8 \
  -sysPassword "$LAB_ORA_PW_SYS" \
  -systemPassword "$LAB_ORA_PW_SYS" \
  -createAsContainerDatabase true \
  -numberOfPDBs 1 \
  -pdbName "$PDB_NAME" \
  -pdbAdminPassword "$LAB_ORA_PW_PDB" \
  -databaseType MULTIPURPOSE \
  -automaticMemoryManagement false \
  -totalMemory "$LAB_ORA_MEMORY_MB" \
  -redoLogFileSize 50 \
  -emConfiguration NONE \
  -ignorePreReqs \
  -nodelist "$RAC1,$RAC2" \
  -storageType ASM \
  -diskGroupName +DATA \
  -recoveryGroupName +RECO \
  -useOMF true \
  -asmsnmpPassword "$LAB_ORA_PW_SYS"
rc=$?
log "dbca Rueckgabewert $rc"
ora_rc_ok "$rc" || exit 1

sqlplus -s / as sysdba <<SQL
alter pluggable database $PDB_NAME save state instances=all;
exit;
SQL
srvctl config database -d "$DB_NAME"
srvctl status database -d "$DB_NAME"
