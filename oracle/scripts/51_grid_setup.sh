#!/usr/bin/env bash
# Grid Infrastructure fuer den Zwei-Knoten-Cluster (laeuft als oracle auf dem
# ersten RAC-Knoten). Parameter wie im oracle-base-Build rac/ol10_26.
#   51_grid_setup.sh install   Software installieren und auf Knoten 2 verteilen
#   51_grid_setup.sh config    Cluster konfigurieren (nach den root-Skripten)
set -uo pipefail
. /opt/lab/scripts/lib.sh
. /opt/lab/oracle/ora_env.sh
MODE=${1:?install oder config}

PUB_DEV=$(dev_by_mac "$LAB_PUBLIC_MAC") || die "Public-Interface nicht gefunden."
PRIV_DEV=$(dev_by_mac "$LAB_PRIV_MAC") || die "Private-Interface nicht gefunden."
D=/dev/oracleasm

ARGS=(
  -responseFile "$GRID_HOME/install/response/gridsetup.rsp"
  "INVENTORY_LOCATION=$ORA_INVENTORY"
  "SELECTED_LANGUAGES=en,en_GB"
  "oracle.install.option=CRS_CONFIG"
  "ORACLE_BASE=$ORACLE_BASE"
  "oracle.install.asm.OSDBA=dba"
  "oracle.install.asm.OSASM=dba"
  "oracle.install.crs.config.scanType=LOCAL_SCAN"
  "oracle.install.crs.config.gpnp.scanName=$LAB_ORA_SCAN_NAME"
  "oracle.install.crs.config.gpnp.scanPort=1521"
  "oracle.install.crs.config.ClusterConfiguration=STANDALONE"
  "oracle.install.crs.config.configureAsExtendedCluster=false"
  "oracle.install.crs.config.clusterName=$LAB_ORA_CLUSTER_NAME"
  "oracle.install.crs.config.gpnp.configureGNS=false"
  "oracle.install.crs.config.autoConfigureClusterNodeVIP=false"
  "oracle.install.crs.config.clusterNodes=$RAC1_FQ:$RAC1-vip.$DOMAIN:HUB,$RAC2_FQ:$RAC2-vip.$DOMAIN:HUB"
  "oracle.install.crs.config.networkInterfaceList=$PUB_DEV:$LAB_ORA_PUBLIC_SUBNET:1,$PRIV_DEV:$LAB_ORA_PRIVATE_SUBNET:5"
  "oracle.install.crs.configureGIMR=false"
  "oracle.install.crs.config.storageOption=FLEX_ASM_STORAGE"
  "oracle.install.crs.config.useIPMI=false"
  "oracle.install.asm.storageOption=ASM"
  "oracle.install.asm.diskGroup.name=CRS"
  "oracle.install.asm.diskGroup.redundancy=NORMAL"
  "oracle.install.asm.diskGroup.disksWithFailureGroupNames=$D/asm-crs1,CRSFG1,$D/asm-crs2,CRSFG2,$D/asm-crs3,CRSFG3"
  "oracle.install.asm.diskGroup.disks=$D/asm-crs1,$D/asm-crs2,$D/asm-crs3"
  "oracle.install.asm.diskGroup.diskDiscoveryString=$D/*"
  "oracle.install.asm.monitorPassword=$LAB_ORA_PW_SYS"
  "oracle.install.asm.SYSASMPassword=$LAB_ORA_PW_SYS"
  "oracle.install.asm.configureAFD=false"
  "oracle.install.crs.configureRHPS=false"
  "oracle.install.crs.config.ignoreDownNodes=false"
  "oracle.install.config.managementOption=NONE"
  "oracle.install.config.omsPort=0"
  "oracle.install.crs.rootconfig.executeRootScript=false"
)

case "$MODE" in
  install)
    "$GRID_HOME/gridSetup.sh" -ignorePrereq -waitforcompletion -silent "${ARGS[@]}"
    rc=$?
    ;;
  config)
    "$GRID_HOME/gridSetup.sh" -silent -executeConfigTools "${ARGS[@]}"
    rc=$?
    ;;
  *) die "Unbekannter Modus $MODE" ;;
esac
log "gridSetup.sh ($MODE) Rueckgabewert $rc"
ora_rc_ok "$rc"
