#!/usr/bin/env bash
# Data-Guard-Broker-Konfiguration anlegen (laeuft als oracle auf dem ersten
# RAC-Knoten), Befehle wie in der oracle-base-Anleitung.
set -uo pipefail
. /opt/lab/scripts/lib.sh
. /opt/lab/oracle/ora_env.sh
. /home/oracle/scripts/setEnv.sh
PRIM=${DB_NAME^^}_PRIM
PW=$LAB_ORA_PW_SYS

dgmgrl -silent "sys/\"$PW\"@$PRIM" <<DG
create configuration ${DB_NAME}_dg as primary database is $DB_NAME connect identifier is $PRIM;
add database $STBY_UNQ as connect identifier is ${STBY_UNQ^^};
enable configuration;
exit;
DG

log "Warte, bis der Broker die Konfiguration abgeglichen hat ..."
ok=""
out=""
for _ in $(seq 1 20); do
  sleep 30
  out=$(dgmgrl -silent "sys/\"$PW\"@$PRIM" "show configuration" 2>&1)
  # Die Zeile nach "Configuration Status:" nennt SUCCESS, WARNING oder ERROR.
  # WARNING ist direkt nach dem Aufbau normal (Apply-Lag noch unbekannt).
  status=$(echo "$out" | awk '/Configuration Status:/ {getline; print $1}')
  case "$status" in
    SUCCESS|WARNING) ok=1; break ;;
  esac
done
echo "$out"
dgmgrl -silent "sys/\"$PW\"@$PRIM" <<DG
show database $DB_NAME;
show database $STBY_UNQ;
validate database $STBY_UNQ;
exit;
DG
[ -n "$ok" ] || die "Broker-Konfiguration meldet Fehler - siehe Ausgabe oben."
log "Data-Guard-Konfiguration ${DB_NAME}_dg ist aktiv."
