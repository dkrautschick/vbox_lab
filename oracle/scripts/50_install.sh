#!/usr/bin/env bash
# Steuert die komplette Oracle-Installation vom ersten RAC-Knoten aus:
#   Grid Infrastructure (2 Knoten) -> RAC-Datenbank -> Software auf dem
#   Standby-Knoten -> Physical Standby -> Data-Guard-Broker
# Laeuft als root. Jeder Schritt setzt einen Marker unter /var/lib/lab und wird
# bei einem erneuten Lauf uebersprungen:
#   vagrant provision OL_node0 --provision-with install
set -euo pipefail
# shellcheck source=scripts/lib.sh
. /opt/lab/scripts/lib.sh
# shellcheck source=oracle/scripts/ora_env.sh
. /opt/lab/oracle/ora_env.sh
exec > >(tee -a "$LAB_LOG_DIR/install.log") 2>&1

[ "$LAB_ORA_ROLE" = rac1 ] || die "50_install.sh laeuft nur auf dem ersten RAC-Knoten."
S=$LAB_ORA_SCRIPTS
SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=15)

as_oracle()   { su - oracle -c "$*"; }
remote_root() { local h=$1; shift; ssh "${SSH_OPTS[@]}" "root@$h" "$*"; }
remote_ora()  { local h=$1; shift; ssh "${SSH_OPTS[@]}" "root@$h" "su - oracle -c '$*'"; }

check_software() {
  ora_software "$LAB_ORA_GRID_ZIP" >/dev/null ||
    die "Grid-Archiv $LAB_ORA_GRID_ZIP fehlt. Bitte von oracle.com laden und nach oracle/software legen."
  ora_software "$LAB_ORA_DB_ZIP" >/dev/null ||
    die "Datenbank-Archiv $LAB_ORA_DB_ZIP fehlt. Bitte von oracle.com laden und nach oracle/software legen."
}

# Alle Knoten muessen laufen; danach gegenseitiges SSH ohne Rueckfragen.
wait_nodes() {
  local h i names
  for h in "$RAC2" "$STBY"; do
    for i in $(seq 1 60); do
      ssh "${SSH_OPTS[@]}" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "root@$h" true 2>/dev/null && break
      [ "$i" -eq 60 ] && { warn "$h ist per SSH nicht erreichbar. Laeuft die VM (vagrant status)?"; return 1; }
      sleep 10
    done
  done
  names="$RAC1 $RAC1_FQ $LAB_ORA_RAC1_IP $RAC2 $RAC2_FQ $LAB_ORA_RAC2_IP $STBY $STBY_FQ $LAB_ORA_STBY_IP localhost"
  # shellcheck disable=SC2086
  ssh-keyscan -T 15 $names 2>/dev/null > /etc/ssh/ssh_known_hosts
  [ -s /etc/ssh/ssh_known_hosts ] || return 1
  chmod 0644 /etc/ssh/ssh_known_hosts
  for h in "$RAC2" "$STBY"; do
    scp -q "${SSH_OPTS[@]}" /etc/ssh/ssh_known_hosts "root@$h:/etc/ssh/ssh_known_hosts" || return 1
  done
  # Probe in alle Richtungen, als root und als oracle
  for h in "$RAC1" "$RAC2" "$STBY"; do
    as_oracle "ssh -o BatchMode=yes $h hostname" >/dev/null || { warn "oracle@$RAC1 -> $h schlaegt fehl."; return 1; }
  done
  remote_ora "$RAC2" "ssh -o BatchMode=yes $RAC1 hostname" >/dev/null || { warn "oracle@$RAC2 -> $RAC1 schlaegt fehl."; return 1; }
  remote_ora "$STBY" "ssh -o BatchMode=yes $RAC1 hostname" >/dev/null || { warn "oracle@$STBY -> $RAC1 schlaegt fehl."; return 1; }
  remote_root "$RAC2" "getent hosts $SCAN_FQ" >/dev/null || { warn "$RAC2 kann $SCAN_FQ nicht aufloesen."; return 1; }
}

grid_unzip() {
  local zip rpm
  zip=$(ora_software "$LAB_ORA_GRID_ZIP")
  if [ ! -x "$GRID_HOME/gridSetup.sh" ]; then
    log "Entpacke $zip nach $GRID_HOME ..."
    as_oracle "cd $GRID_HOME && unzip -oq $zip" || return 1
  fi
  rpm=$(find "$GRID_HOME/cv/rpm" -name 'cvuqdisk-*.rpm' | head -1)
  [ -n "$rpm" ] || { warn "cvuqdisk-RPM nicht gefunden."; return 1; }
  rpm -q cvuqdisk >/dev/null 2>&1 || CVUQDISK_GRP=oinstall dnf install -y -q "$rpm" || return 1
  scp -q "${SSH_OPTS[@]}" "$rpm" "root@$RAC2:/tmp/" || return 1
  remote_root "$RAC2" "rpm -q cvuqdisk >/dev/null 2>&1 || CVUQDISK_GRP=oinstall dnf install -y -q /tmp/$(basename "$rpm")"
}

grid_software()     { as_oracle "bash $S/51_grid_setup.sh install"; }
grid_root_scripts() {
  sh "$ORA_INVENTORY/orainstRoot.sh" || return 1
  remote_root "$RAC2" "sh $ORA_INVENTORY/orainstRoot.sh" || return 1
  sh "$GRID_HOME/root.sh" || return 1
  remote_root "$RAC2" "sh $GRID_HOME/root.sh"
}
grid_config()       { as_oracle "bash $S/51_grid_setup.sh config"; }

asm_diskgroups() {
  as_oracle ". /home/oracle/scripts/grid_env; sqlplus -s / as sysasm" <<SQL || return 1
whenever sqlerror exit 1
create diskgroup data external redundancy disk '/dev/oracleasm/asm-data1'
  attribute 'compatible.asm'='19.0','compatible.rdbms'='19.0';
create diskgroup reco external redundancy disk '/dev/oracleasm/asm-reco1'
  attribute 'compatible.asm'='19.0','compatible.rdbms'='19.0';
exit;
SQL
  # Auf dem zweiten Knoten einbinden (schlaegt harmlos fehl, wenn schon geschehen).
  as_oracle ". /home/oracle/scripts/grid_env; srvctl start diskgroup -diskgroup DATA -node $RAC2; srvctl start diskgroup -diskgroup RECO -node $RAC2" || true
  "$GRID_HOME/bin/crsctl" stat res -t
}

db_software()     { as_oracle "bash $S/52_db_software.sh rac"; }
db_root_scripts() { sh "$DB_HOME/root.sh" && remote_root "$RAC2" "sh $DB_HOME/root.sh"; }
db_create()       { as_oracle "bash $S/53_create_db.sh"; }
dg_primary()      {
  as_oracle "bash $S/54_dg_primary.sh" || return 1
  as_oracle "bash $S/55_tns.sh" || return 1
  remote_ora "$RAC2" "bash $S/55_tns.sh"
}

stby_software() {
  remote_ora "$STBY" "bash $S/52_db_software.sh single" || return 1
  remote_root "$STBY" "sh $ORA_INVENTORY/orainstRoot.sh; sh $DB_HOME/root.sh"
}
stby_create() {
  remote_ora "$STBY" "bash $S/55_tns.sh" || return 1
  remote_ora "$STBY" "bash $S/56_standby_create.sh" || return 1
  remote_root "$STBY" "bash $S/57_standby_service.sh"
}
broker() { as_oracle "bash $S/58_broker.sh"; }

banner "Oracle-Installation: RAC ($RAC1, $RAC2) + Physical Standby ($STBY)"
check_software
run_step ora_wait_nodes        wait_nodes
run_step ora_grid_unzip        grid_unzip
run_step ora_grid_software     grid_software
run_step ora_grid_root_scripts grid_root_scripts
run_step ora_grid_config       grid_config
run_step ora_asm_diskgroups    asm_diskgroups
run_step ora_db_software       db_software
run_step ora_db_root_scripts   db_root_scripts
run_step ora_db_create         db_create
run_step ora_dg_primary        dg_primary
run_step ora_stby_software     stby_software
run_step ora_stby_create       stby_create
run_step ora_broker            broker

banner "Fertig"
"$GRID_HOME/bin/crsctl" stat res -t || true
cat <<INFO

  RAC-Datenbank : $DB_NAME  (Instanzen ${DB_NAME}1 auf $RAC1, ${DB_NAME}2 auf $RAC2)
  SCAN          : $SCAN_FQ:1521  ($LAB_ORA_SCAN_IPS)
  PDB           : $PDB_NAME
  Standby       : $STBY_UNQ auf $STBY ($LAB_ORA_STBY_IP)
  Broker        : dgmgrl sys@${DB_NAME^^}_PRIM  ->  show configuration
  Anmeldung     : ssh vagrant@$LAB_PUBLIC_IP, dann "sudo su - oracle"
                  (grid_env / db_env schalten die Umgebung um)

INFO
