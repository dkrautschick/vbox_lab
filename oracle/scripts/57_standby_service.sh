#!/usr/bin/env bash
# systemd-Dienst, der Listener und Standby-Instanz beim Booten startet
# (laeuft als root auf dem Standby-Knoten). Der Broker startet die
# Redo-Anwendung danach von selbst.
set -euo pipefail
cat > /etc/systemd/system/lab-oracle-standby.service <<'UNIT'
[Unit]
Description=Oracle Physical Standby (vbox_lab)
After=network-online.target dnsmasq.service
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
User=oracle
Group=oinstall
LimitNOFILE=65536
LimitNPROC=16384
LimitSTACK=10485760:33554432
LimitMEMLOCK=infinity
ExecStart=/home/oracle/scripts/standby_start.sh
ExecStop=/home/oracle/scripts/standby_stop.sh
TimeoutStartSec=600
TimeoutStopSec=300

[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
systemctl enable lab-oracle-standby.service
