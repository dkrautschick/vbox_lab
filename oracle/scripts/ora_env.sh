#!/usr/bin/env bash
# Gemeinsame Einstellungen fuer alle Oracle-Skripte. Wird per "source"
# eingebunden; die LAB_*-Werte stammen aus config/lab.yml (/etc/lab/lab.env).
# shellcheck disable=SC1091
. /etc/lab/lab.env

export ORACLE_BASE=/u01/app/oracle
export ORA_INVENTORY=/u01/app/oraInventory
export GRID_HOME=/u01/app/26.0.0/grid
export DB_HOME=$ORACLE_BASE/product/26.0.0/dbhome_1
export SOFTWARE_DIR=/u01/software
export LAB_ORA_SCRIPTS=/opt/lab/oracle

export DOMAIN=$LAB_DOMAIN
export RAC1=$LAB_ORA_RAC1 RAC2=$LAB_ORA_RAC2 STBY=$LAB_ORA_STBY
export RAC1_FQ=$RAC1.$DOMAIN RAC2_FQ=$RAC2.$DOMAIN STBY_FQ=$STBY.$DOMAIN
export SCAN_FQ=$LAB_ORA_SCAN_NAME.$DOMAIN
export DB_NAME=$LAB_ORA_DB_NAME
export STBY_UNQ=$LAB_ORA_STBY_UNQ
export PDB_NAME=$LAB_ORA_PDB

# Standby-Ablage (Dateisystem statt ASM)
export STBY_DATA_DIR=/u01/oradata
export STBY_FRA_DIR=/u01/fast_recovery_area

# Liefert den Pfad eines Installationsarchivs (Shared Folder oder Upload).
ora_software() {
  local f
  for f in "/vagrant_software/$1" "/var/tmp/lab_software/$1" "$SOFTWARE_DIR/$1"; do
    if [ -f "$f" ]; then
      echo "$f"
      return 0
    fi
  done
  return 1
}

# Die Oracle-Installer melden "erfolgreich mit Warnungen" als Rueckgabewert 6.
ora_rc_ok() { [ "$1" -eq 0 ] || [ "$1" -eq 6 ]; }
