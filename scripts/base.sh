#!/usr/bin/env bash
# Grundeinrichtung jeder Labor-VM (Debian, Fedora, Oracle Linux):
#   - /etc/lab/lab.env mit allen LAB_*-Variablen schreiben
#   - Hostname, Zeitzone, Basis-Pakete
#   - Root-Dateisystem auf die volle Plattengroesse erweitern
#   - feste IP auf der Bridge-Netzwerkkarte (per MAC gefunden)
#   - /etc/hosts fuer alle Knoten der Umgebung
# Laeuft als root und ist beliebig oft wiederholbar.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=scripts/lib.sh
. "$HERE/lib.sh"

DISTRO=$(lab_distro)

write_env() {
  mkdir -p /etc/lab
  local tmp
  tmp=$(mktemp)
  for v in $(compgen -v | grep '^LAB_' | grep -v -e '^LAB_STATE_DIR$' -e '^LAB_LOG_DIR$'); do
    printf 'export %s=%q\n' "$v" "${!v}" >> "$tmp"
  done
  install -m 0644 "$tmp" /etc/lab/lab.env
  rm -f "$tmp"
}

set_hostname() {
  if command -v hostnamectl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
    hostnamectl set-hostname "$LAB_HOSTNAME"
  else
    echo "$LAB_HOSTNAME" > /etc/hostname
    hostname "$LAB_HOSTNAME" 2>/dev/null || true
  fi
  if [ -n "${LAB_TIMEZONE:-}" ] && [ -d /run/systemd/system ]; then
    timedatectl set-timezone "$LAB_TIMEZONE" || warn "Zeitzone $LAB_TIMEZONE konnte nicht gesetzt werden."
  fi
}

base_packages() {
  case "$DISTRO" in
    debian)
      retry apt-get update -q
      pkg_install ca-certificates curl gnupg git tar gzip bzip2 xz-utils unzip rsync sudo \
                  cloud-guest-utils fdisk lvm2 iproute2 less vim-tiny
      ;;
    *)
      retry dnf install -y -q ca-certificates git tar gzip bzip2 xz unzip rsync sudo \
                  cloud-utils-growpart util-linux lvm2 iproute less
      # nicht pauschal: "curl" kollidiert mit einem vorhandenen curl-minimal
      command -v curl >/dev/null 2>&1 || retry dnf install -y -q curl
      ;;
  esac
}

# Bringt die Box auf den aktuellen Stand der Distribution (z. B. Debian 13.1
# aus der Box -> aktuelles 13.x). Ein neuer Kernel wird erst nach
# "vagrant reload" aktiv.
os_upgrade() {
  case "$DISTRO" in
    debian)
      # Die Box kennt ihr GRUB-Zielgeraet nicht mehr (debconf-Datenbank geleert).
      # Ohne diese Angabe bricht ein grub-pc-Update im unbeaufsichtigten Lauf ab.
      if dpkg -s grub-pc >/dev/null 2>&1; then
        local src bootdisk
        src=$(findmnt -no SOURCE /boot 2>/dev/null || findmnt -no SOURCE /)
        bootdisk=$(lsblk -nslo NAME,TYPE "${src%%\[*}" | awk '$2=="disk" {print $1}' | tail -1)
        if [ -n "$bootdisk" ] && [ -b "/dev/$bootdisk" ]; then
          echo "grub-pc grub-pc/install_devices multiselect /dev/$bootdisk" | debconf-set-selections
          log "GRUB-Zielgeraet: /dev/$bootdisk"
        else
          warn "Boot-Platte nicht ermittelt - grub-pc-Update kann scheitern."
        fi
      fi
      # Reste eines abgebrochenen Laufs zu Ende konfigurieren
      DEBIAN_FRONTEND=noninteractive dpkg --configure -a || return 1
      DEBIAN_FRONTEND=noninteractive apt-get -y -q \
        -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold dist-upgrade
      ;;
    *) dnf upgrade -y -q ;;
  esac
}

# ------------------------------------------------------------ Root-Dateisystem
grow_rootfs() {
  local src fstype part pv="" vg="" disk partnum out
  src=$(findmnt -no SOURCE /)
  src=${src%%\[*}                       # btrfs meldet /dev/sda3[/root]
  fstype=$(findmnt -no FSTYPE /)

  if [ "$(lsblk -no TYPE "$src" 2>/dev/null | head -1)" = "lvm" ]; then
    vg=$(lvs --noheadings -o vg_name "$src" | tr -d ' ')
    pv=$(pvs --noheadings -o pv_name -S "vg_name=$vg" | head -1 | tr -d ' ')
    part=$pv
  else
    part=$src
  fi

  disk=/dev/$(lsblk -no PKNAME "$part" | head -1)
  partnum=$(cat "/sys/class/block/$(basename "$part")/partition")
  log "Root: $src ($fstype) auf $part, Platte $disk, Partition $partnum"

  # MBR mit logischer Partition (Debian-Box): zuerst die erweiterte Partition.
  if [ "$partnum" -ge 5 ] && [ "$(lsblk -dno PTTYPE "$disk")" = "dos" ]; then
    local ext
    ext=$(sfdisk -d "$disk" | awk '/type=(5|f|85)([ ,]|$)/ {print $1}' | head -1 | sed -E 's/.*[^0-9]([0-9]+)$/\1/')
    if [ -n "$ext" ]; then
      out=$(growpart "$disk" "$ext" 2>&1) || true
      log "$out"
    fi
  fi
  out=$(growpart "$disk" "$partnum" 2>&1) || true
  log "$out"
  case "$out" in
    CHANGED*|NOCHANGE*) ;;
    *) warn "growpart meldet Unerwartetes - Dateisystem wird trotzdem geprueft." ;;
  esac

  if [ -n "$pv" ]; then
    pvresize "$pv"
    if [ "$(vgs --noheadings -o vg_free_count "$vg" | tr -d ' ')" -gt 0 ]; then
      lvextend -l +100%FREE "$src"
    fi
  fi

  case "$fstype" in
    ext2|ext3|ext4) resize2fs "$src" ;;
    xfs)            xfs_growfs / ;;
    btrfs)          btrfs filesystem resize max / ;;
    *)              warn "Dateisystem $fstype wird nicht automatisch vergroessert." ;;
  esac
  df -h / | sed 's/^/    /'
}

# ----------------------------------------------------------------------- Netz
# net_static <dev> <name> <ip> <prefix> [gateway]
# Mit Gateway wird die Standardroute ueber diese Karte gelegt, sonst bekommt
# sie ausdruecklich keine.
net_static() {
  local dev=$1 name=$2 ip=$3 prefix=$4 gw=${5:-}
  if command -v nmcli >/dev/null 2>&1 && systemctl is-active --quiet NetworkManager; then
    local c
    nmcli -t -f NAME,DEVICE connection show | awk -F: -v d="$dev" '$2==d {print $1}' |
      while read -r c; do nmcli connection delete "$c" >/dev/null 2>&1 || true; done
    nmcli connection delete "$name" >/dev/null 2>&1 || true
    if [ -n "$gw" ]; then
      nmcli connection add type ethernet ifname "$dev" con-name "$name" \
        ipv4.method manual ipv4.addresses "$ip/$prefix" ipv4.gateway "$gw" ipv4.route-metric 50 \
        ipv6.method link-local connection.autoconnect yes >/dev/null
    else
      nmcli connection add type ethernet ifname "$dev" con-name "$name" \
        ipv4.method manual ipv4.addresses "$ip/$prefix" ipv4.never-default yes \
        ipv6.method link-local connection.autoconnect yes >/dev/null
    fi
    nmcli connection up "$name" >/dev/null
  elif command -v ifup >/dev/null 2>&1 && [ -f /etc/network/interfaces ]; then
    grep -Eq '^\s*source(-directory)?\s+/etc/network/interfaces\.d' /etc/network/interfaces ||
      echo 'source /etc/network/interfaces.d/*' >> /etc/network/interfaces
    mkdir -p /etc/network/interfaces.d
    {
      echo "auto $dev"
      echo "iface $dev inet static"
      echo "    address $ip/$prefix"
      [ -n "$gw" ] && echo "    post-up ip route replace default via $gw dev $dev metric 50"
    } > "/etc/network/interfaces.d/$name"
    ifdown --force "$dev" >/dev/null 2>&1 || true
    ip addr flush dev "$dev" || true
    ifup "$dev"
  elif systemctl is-active --quiet systemd-networkd; then
    {
      echo "[Match]"
      echo "Name=$dev"
      echo "[Network]"
      echo "Address=$ip/$prefix"
      echo "LinkLocalAddressing=ipv6"
      if [ -n "$gw" ]; then
        echo "[Route]"
        echo "Gateway=$gw"
        echo "Metric=50"
      fi
    } > "/etc/systemd/network/50-$name.network"
    networkctl reload || systemctl restart systemd-networkd
  else
    warn "Kein bekannter Netzwerkdienst gefunden - IP wird nur fuer diese Sitzung gesetzt."
    ip link set "$dev" up
    ip addr replace "$ip/$prefix" dev "$dev"
  fi
  log "$dev ($name): $ip/$prefix${gw:+, Standardroute ueber $gw}"
}

configure_network() {
  local dev gw=""
  dev=$(dev_by_mac "$LAB_PUBLIC_MAC") || die "Keine Netzwerkkarte mit MAC $LAB_PUBLIC_MAC gefunden."
  [ "${LAB_DEFAULT_ROUTE_VIA_BRIDGE:-false}" = "true" ] && gw=$LAB_GATEWAY
  net_static "$dev" lab-public "$LAB_PUBLIC_IP" "$LAB_PUBLIC_PREFIX" "$gw"

  if [ -n "${LAB_PRIV_IP:-}" ]; then
    dev=$(dev_by_mac "$LAB_PRIV_MAC") || die "Keine Netzwerkkarte mit MAC $LAB_PRIV_MAC gefunden."
    net_static "$dev" lab-private "$LAB_PRIV_IP" "$LAB_PRIV_PREFIX"
  fi
}

# ---------------------------------------------------------------- /etc/hosts
configure_hosts() {
  local h=$LAB_HOSTNAME tmp entry ip name
  tmp=$(mktemp)
  # Hostnamen von Loopback-Zeilen entfernen - er muss auf die Labor-IP zeigen.
  sed -E -e '/^# BEGIN vbox_lab$/,/^# END vbox_lab$/d' \
         -e "/^(127\.|::1)/ s/[[:space:]]+${h}(\.[A-Za-z0-9.-]+)?//g" \
         -e '/^(127\.[0-9.]+|::1)[[:space:]]*$/d' /etc/hosts > "$tmp"
  grep -Eq '^127\.0\.0\.1[[:space:]]' "$tmp" || echo "127.0.0.1 localhost" >> "$tmp"
  {
    echo "# BEGIN vbox_lab"
    for entry in ${LAB_PEERS:-} ${LAB_EXTRA_HOSTS:-}; do
      ip=${entry%%=*}
      name=${entry#*=}
      echo "$ip $name.$LAB_DOMAIN $name"
    done
    echo "# END vbox_lab"
  } >> "$tmp"
  cat "$tmp" > /etc/hosts
  rm -f "$tmp"
}

# Oeffentliche SSH-Schluessel des Host-Benutzers fuer den Benutzer vagrant.
install_ssh_keys() {
  [ -n "${LAB_SSH_PUBKEYS:-}" ] || return 0
  local home=/home/vagrant key
  [ -d "$home" ] || return 0
  install -d -m 0700 -o vagrant -g vagrant "$home/.ssh"
  touch "$home/.ssh/authorized_keys"
  while IFS= read -r key; do
    [ -n "$key" ] || continue
    grep -qxF "$key" "$home/.ssh/authorized_keys" || echo "$key" >> "$home/.ssh/authorized_keys"
  done <<< "$LAB_SSH_PUBKEYS"
  chown vagrant:vagrant "$home/.ssh/authorized_keys"
  chmod 0600 "$home/.ssh/authorized_keys"
}

# Die VMs haengen per Bridge im Heimnetz; die Boxen bringen aber teils das
# Standardpasswort "vagrant" mit. Anmeldung deshalb nur noch per Schluessel.
harden_ssh() {
  [ "${LAB_SSH_PASSWORD_LOGIN:-false}" = "true" ] && return 0
  [ -d /etc/ssh/sshd_config.d ] || return 0
  # 00-...: sshd nimmt den ersten Treffer, die Datei muss vor allen anderen stehen.
  printf 'PasswordAuthentication no\nKbdInteractiveAuthentication no\n' > /etc/ssh/sshd_config.d/00-vbox-lab.conf
  if sshd -t 2>/dev/null; then
    systemctl reload ssh 2>/dev/null || systemctl reload sshd 2>/dev/null || true
  else
    warn "sshd-Konfiguration ungueltig - Aenderung zurueckgenommen."
    rm -f /etc/ssh/sshd_config.d/00-vbox-lab.conf
  fi
}

banner "Grundeinrichtung $LAB_HOSTNAME ($DISTRO)"
write_env
set_hostname
run_step base_packages base_packages
run_step grow_rootfs grow_rootfs
if [ "${LAB_OS_UPGRADE:-false}" = "true" ]; then
  run_step os_upgrade os_upgrade
fi
configure_network
configure_hosts
install_ssh_keys
harden_ssh
log "Grundeinrichtung abgeschlossen: $LAB_HOSTNAME -> $LAB_PUBLIC_IP"
