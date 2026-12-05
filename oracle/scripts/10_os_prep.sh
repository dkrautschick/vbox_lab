#!/usr/bin/env bash
# Betriebssystem-Vorbereitung aller drei Oracle-Knoten (laeuft als root):
# Pakete, Benutzer, Verzeichnisse, Swap, Zeit, DNS (dnsmasq mit SCAN-Namen),
# SSH-Schluessel, gemeinsame Platten (nur RAC-Knoten), Umgebungsskripte.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=scripts/lib.sh
. "$HERE/../scripts/lib.sh"
# shellcheck source=oracle/scripts/ora_env.sh
. "$HERE/ora_env.sh"
exec > >(tee -a "$LAB_LOG_DIR/os_prep.log") 2>&1

ROLE=$LAB_ORA_ROLE

# Skripte dauerhaft ablegen: die Installation ruft sie spaeter per SSH auf
# den anderen Knoten auf, /tmp/lab gibt es dort dann evtl. nicht mehr.
install -d /opt/lab/oracle /opt/lab/scripts
cp -f "$HERE"/*.sh /opt/lab/oracle/
cp -f "$HERE/../scripts"/*.sh /opt/lab/scripts/
chmod 0755 /opt/lab/oracle/*.sh /opt/lab/scripts/*.sh

os_packages() {
  retry dnf install -y -q oracle-ai-database-preinstall-26ai || return 1
  local p
  for p in bc binutils elfutils-libelf fontconfig glibc glibc-devel ksh libaio libgcc \
           libibverbs libnsl libnsl2 libstdc++ libxcb libX11 libXau libXi libXrender libXtst \
           libxcrypt-compat make policycoreutils policycoreutils-python-utils smartmontools \
           sysstat net-tools nfs-utils unzip zip bind-utils dnsmasq chrony psmisc tar \
           openssh-clients unixODBC; do
    rpm -q "$p" >/dev/null 2>&1 || dnf install -y -q "$p" || warn "Paket $p nicht installierbar."
  done
  systemctl disable --now firewalld >/dev/null 2>&1 || true
  sed -i -e 's/^SELINUX=enforcing/SELINUX=permissive/' /etc/selinux/config
  setenforce permissive 2>/dev/null || true
}

users_and_dirs() {
  id oracle >/dev/null 2>&1 || return 1          # legt das Preinstall-Paket an
  echo "root:$LAB_ORA_PW_ROOT" | chpasswd
  echo "oracle:$LAB_ORA_PW_ORACLE" | chpasswd
  getent group vagrant >/dev/null && usermod -aG vagrant oracle
  mkdir -p "$ORACLE_BASE" "$ORA_INVENTORY" "$DB_HOME" "$SOFTWARE_DIR"
  if [ "$ROLE" = standby ]; then
    mkdir -p "$STBY_DATA_DIR" "$STBY_FRA_DIR"
  else
    mkdir -p "$GRID_HOME"
  fi
  chown -R oracle:oinstall /u01
  chmod -R 775 /u01
}

# Oracle erwartet Swap in Hoehe des RAM (bei 2-16 GB); die Box bringt 4 GB mit.
swap_space() {
  local have want add
  have=$(awk '/SwapTotal/ {print int($2/1024)}' /proc/meminfo)
  want=$(awk '/MemTotal/ {print int($2/1024)}' /proc/meminfo)
  add=$((want - have))
  if [ "$add" -gt 256 ] && [ ! -f /swapfile_lab ]; then
    dd if=/dev/zero of=/swapfile_lab bs=1M count="$add" status=none
    chmod 600 /swapfile_lab
    mkswap /swapfile_lab >/dev/null
    swapon /swapfile_lab
    echo "/swapfile_lab none swap defaults 0 0" >> /etc/fstab
  fi
  free -m | sed 's/^/    /'
}

time_sync() {
  systemctl enable --now chronyd
  chronyc -a 'burst 4/4' >/dev/null 2>&1 || true
  chronyc -a makestep >/dev/null 2>&1 || true
}

# dnsmasq auf jedem Knoten: loest die Namen aus /etc/hosts und den SCAN-Namen
# (drei Adressen, im Wechsel) auf und reicht alles andere an den bisherigen
# DNS-Server weiter. Ersetzt die eigene DNS-VM aus der oracle-base-Anleitung.
dns_setup() {
  local ip
  mkdir -p /etc/lab
  if [ ! -s /etc/lab/upstream-resolv.conf ]; then
    grep -E '^nameserver' /etc/resolv.conf 2>/dev/null | grep -v -e "$LAB_PUBLIC_IP" -e '127\.0\.0\.1' \
      > /etc/lab/upstream-resolv.conf || true
    [ -s /etc/lab/upstream-resolv.conf ] || echo "nameserver 10.0.2.3" > /etc/lab/upstream-resolv.conf
  fi
  : > /etc/lab/scan.hosts
  for ip in $LAB_ORA_SCAN_IPS; do
    echo "$ip $SCAN_FQ $LAB_ORA_SCAN_NAME" >> /etc/lab/scan.hosts
  done
  [ -f /etc/dnsmasq.conf.orig ] || cp /etc/dnsmasq.conf /etc/dnsmasq.conf.orig
  cat > /etc/dnsmasq.conf <<CONF
# vbox_lab - Original: /etc/dnsmasq.conf.orig
user=dnsmasq
group=dnsmasq
bind-dynamic
interface=lo
listen-address=127.0.0.1
listen-address=$LAB_PUBLIC_IP
resolv-file=/etc/lab/upstream-resolv.conf
addn-hosts=/etc/lab/scan.hosts
domain=$DOMAIN
local=/$DOMAIN/
expand-hosts
cache-size=1000
CONF
  mkdir -p /etc/systemd/system/dnsmasq.service.d
  cat > /etc/systemd/system/dnsmasq.service.d/lab.conf <<'CONF'
[Unit]
After=network-online.target
Wants=network-online.target
[Service]
Restart=on-failure
RestartSec=5s
CONF
  systemctl daemon-reload
  systemctl enable dnsmasq >/dev/null
  systemctl restart dnsmasq

  # NetworkManager darf /etc/resolv.conf nicht mehr ueberschreiben.
  cat > /etc/NetworkManager/conf.d/90-lab-dns.conf <<'CONF'
[main]
dns=none
CONF
  systemctl reload NetworkManager || systemctl restart NetworkManager
  rm -f /etc/resolv.conf
  cat > /etc/resolv.conf <<CONF
search $DOMAIN
nameserver $LAB_PUBLIC_IP
options timeout:2 attempts:2
CONF
  local n
  n=$(getent ahosts "$SCAN_FQ" | awk '{print $1}' | sort -u | wc -l)
  log "DNS: $SCAN_FQ loest auf $n Adressen auf."
  [ "$n" -ge 1 ] || return 1
  getent hosts yum.oracle.com >/dev/null || warn "Externe Namen werden gerade nicht aufgeloest (Upstream-DNS pruefen)."
}

# Ein gemeinsames Schluesselpaar fuer root und oracle auf allen Knoten.
ssh_keys() {
  local u home
  [ -f /tmp/lab/keys/id_rsa ] || { warn "Schluessel /tmp/lab/keys/id_rsa fehlt."; return 1; }
  sed -i 's/\r$//' /tmp/lab/keys/id_rsa /tmp/lab/keys/id_rsa.pub      # falls unter Windows mit CRLF erzeugt
  for u in root oracle; do
    home=$(getent passwd "$u" | cut -d: -f6)
    install -d -m 0700 -o "$u" "$home/.ssh"
    install -m 0600 -o "$u" /tmp/lab/keys/id_rsa "$home/.ssh/id_rsa"
    install -m 0644 -o "$u" /tmp/lab/keys/id_rsa.pub "$home/.ssh/id_rsa.pub"
    touch "$home/.ssh/authorized_keys"
    grep -qxF "$(cat /tmp/lab/keys/id_rsa.pub)" "$home/.ssh/authorized_keys" ||
      cat /tmp/lab/keys/id_rsa.pub >> "$home/.ssh/authorized_keys"
    chown "$u" "$home/.ssh/authorized_keys"
    chmod 0600 "$home/.ssh/authorized_keys"
    chown -R "$u":"$(id -gn "$u")" "$home/.ssh"
  done
  restorecon -R /root/.ssh /home/oracle/.ssh 2>/dev/null || true
}

# Gemeinsame ASM-Platten: partitionieren (einmalig) und per udev feste Namen
# unter /dev/oracleasm/ mit Besitzer oracle:dba vergeben.
shared_disks() {
  local entry name serial dev i=0 rules=/etc/udev/rules.d/99-oracle-asmdevices.rules id osdisk
  local -a others=()
  osdisk=$(lsblk -no PKNAME "$(findmnt -no SOURCE /boot)" | head -1)
  # Platten ohne die Systemplatte, in Reihenfolge der SATA-Ports
  mapfile -t others < <(lsblk -dno NAME,TYPE | awk -v os="$osdisk" '$2=="disk" && $1!=os {print $1}')
  : > "$rules"
  for entry in $LAB_ORA_ASM_SERIALS; do
    name=${entry%%=*}
    serial=${entry#*=}
    dev=$(lsblk -dno NAME,SERIAL | awk -v s="$serial" '$2==s {print $1}' | head -1)
    if [ -z "$dev" ]; then
      dev=${others[$i]:-}
      warn "Platte mit Seriennummer $serial nicht gefunden - nehme der Reihe nach /dev/$dev."
    fi
    [ -n "$dev" ] && [ -b "/dev/$dev" ] || { warn "Keine Platte fuer ASM-$name vorhanden."; return 1; }
    if [ ! -b "/dev/${dev}1" ]; then
      partprobe "/dev/$dev" 2>/dev/null || true
      sleep 2
    fi
    if [ ! -b "/dev/${dev}1" ]; then
      log "Partitioniere /dev/$dev (ASM-$name)"
      echo -e "n\np\n1\n\n\nw" | fdisk "/dev/$dev" >/dev/null
      partprobe "/dev/$dev" 2>/dev/null || true
      sleep 2
    fi
    id=$(/usr/lib/udev/scsi_id -g -u -d "/dev/$dev")
    [ -n "$id" ] || { warn "scsi_id liefert nichts fuer /dev/$dev."; return 1; }
    echo "KERNEL==\"sd?1\", SUBSYSTEM==\"block\", PROGRAM==\"/usr/lib/udev/scsi_id -g -u -d /dev/\$parent\", RESULT==\"$id\", SYMLINK+=\"oracleasm/asm-$name\", OWNER=\"oracle\", GROUP=\"dba\", MODE=\"0660\"" >> "$rules"
    i=$((i + 1))
  done
  echo "options=-g" > /etc/scsi_id.config
  udevadm control --reload-rules
  udevadm trigger --type=devices --action=change
  udevadm settle
  sleep 5
  ls -l /dev/oracleasm/ | sed 's/^/    /'
  [ "$(find /dev/oracleasm -maxdepth 1 -type l | wc -l)" -eq "$(echo "$LAB_ORA_ASM_SERIALS" | wc -w)" ]
}

# Umgebung des Benutzers oracle (angelehnt an die oracle-base-Skripte)
oracle_profile() {
  local sid asm_sid=""
  case "$ROLE" in
    rac1)    sid=${DB_NAME}1; asm_sid=+ASM1 ;;
    rac2)    sid=${DB_NAME}2; asm_sid=+ASM2 ;;
    standby) sid=$DB_NAME ;;
  esac
  install -d -o oracle -g oinstall /home/oracle/scripts
  cat > /home/oracle/scripts/setEnv.sh <<EOS
# Oracle-Umgebung (vbox_lab) - Rolle: $ROLE
export TMP=/tmp
export TMPDIR=\$TMP
export ORACLE_HOSTNAME=$LAB_HOSTNAME
export ORACLE_UNQNAME=$([ "$ROLE" = standby ] && echo "$STBY_UNQ" || echo "$DB_NAME")
export ORACLE_BASE=$ORACLE_BASE
export GRID_HOME=$GRID_HOME
export DB_HOME=$DB_HOME
export ORACLE_HOME=\$DB_HOME
export ORACLE_SID=$sid
export ORACLE_TERM=xterm
export BASE_PATH=/usr/sbin:/usr/local/bin:/usr/bin:/bin
export PATH=\$ORACLE_HOME/bin:\$ORACLE_HOME/OPatch:\$BASE_PATH
export LD_LIBRARY_PATH=\$ORACLE_HOME/lib:/lib:/usr/lib
export CLASSPATH=\$ORACLE_HOME/jlib:\$ORACLE_HOME/rdbms/jlib
alias db_env='. /home/oracle/scripts/db_env'
EOS
  cat > /home/oracle/scripts/db_env <<EOS
export ORACLE_SID=$sid
export ORACLE_HOME=\$DB_HOME
export PATH=\$ORACLE_HOME/bin:\$ORACLE_HOME/OPatch:\$BASE_PATH
export LD_LIBRARY_PATH=\$ORACLE_HOME/lib:/lib:/usr/lib
EOS
  if [ -n "$asm_sid" ]; then
    echo "alias grid_env='. /home/oracle/scripts/grid_env'" >> /home/oracle/scripts/setEnv.sh
    cat > /home/oracle/scripts/grid_env <<EOS
export ORACLE_SID=$asm_sid
export ORACLE_HOME=\$GRID_HOME
export PATH=\$ORACLE_HOME/bin:\$BASE_PATH
export LD_LIBRARY_PATH=\$ORACLE_HOME/lib:/lib:/usr/lib
EOS
  fi
  grep -q 'scripts/setEnv.sh' /home/oracle/.bash_profile 2>/dev/null ||
    echo '. /home/oracle/scripts/setEnv.sh' >> /home/oracle/.bash_profile
  chown -R oracle:oinstall /home/oracle/scripts /home/oracle/.bash_profile
}

banner "Oracle-Vorbereitung $LAB_HOSTNAME (Rolle $ROLE)"
run_step ora_packages   os_packages
run_step ora_users      users_and_dirs
run_step ora_swap       swap_space
run_step ora_time       time_sync
dns_setup || die "DNS-Einrichtung fehlgeschlagen."
ssh_keys  || die "SSH-Schluessel konnten nicht eingerichtet werden."
if [ "$ROLE" != standby ]; then
  shared_disks || die "Gemeinsame ASM-Platten nicht korrekt eingebunden."
fi
oracle_profile
log "Oracle-Vorbereitung abgeschlossen ($LAB_HOSTNAME)."
