# vbox_lab

Drei Vagrant-Umgebungen für VirtualBox:

| Umgebung | Ordner | VMs | je VM | Zweck |
|---|---|---|---|---|
| Debian 13 | `debian/` | `deb-node0` – `deb-node2` | 2 CPU, 4 GB RAM, 70 GB | PostgreSQL 10 – 19 mit Extensions und Werkzeugen |
| Fedora 45 | `fedora/` | `fed-node0` – `fed-node2` | 2 CPU, 4 GB RAM, 70 GB | dasselbe auf Fedora |
| Oracle Linux 10 | `oracle/` | `ol-node0` – `ol-node2` | 2 CPU, 8 GB RAM, 70 GB | Oracle AI Database 26ai: Zwei-Knoten-RAC plus Physical Standby (Data Guard Broker) |

Alle Einstellungen stehen in **`config/lab.yml`**. Die Vagrantfiles sind nur
wenige Zeilen lang; die gemeinsame Logik liegt in `lib/lab.rb`.

## Stand der Prüfung

| Teil | geprüft | nicht geprüft |
|---|---|---|
| Vagrantfiles | `vagrant validate` mit Vagrant 2.4.9 für alle drei Umgebungen | Lauf gegen VirtualBox (Import, Verschieben in den VM-Ordner, Bridge, Plattenvergrößerung) |
| Plattenlayout der Boxen | Partitionstabellen aller drei Boxen ausgelesen, Vergrößerung auf 70 GB an den Images durchgespielt | – |
| PostgreSQL-Provisioning | kompletter Lauf in Debian-13- und Fedora-45-Containern, alle zehn Versionen, jede Extension per `CREATE EXTENSION` getestet (Tabelle unten) | Lauf in den echten VMs (systemd, Netz) |
| Oracle | Shell-Syntax, DNS-/SCAN-Konfiguration in einem OL10-Container | **die gesamte Installation** – dafür braucht es die Oracle-Medien und die VMs |

Der Oracle-Teil folgt den oracle-base-Builds Schritt für Schritt, ist aber noch
nie durchgelaufen. Rechne dort mit Nacharbeit; jeder Schritt ist einzeln
wiederholbar (siehe unten).

## Voraussetzungen

- VirtualBox 7.2 und **Vagrant 2.4.9 oder neuer** (erste Version mit Unterstützung für VirtualBox 7.2)
- Git. Die `.gitattributes` erzwingt Unix-Zeilenenden, unabhängig von der Git-Einstellung des Hosts.
- **Arbeitsspeicher:** alle neun VMs gleichzeitig brauchen 48 GB (6 × 4 + 3 × 8). Die Umgebungen lassen sich einzeln starten.
- **Plattenplatz im VM-Ordner:** die VM-Platten wachsen dynamisch bis 70 GB. Die fünf gemeinsamen ASM-Platten des RAC belegen sofort 56 GB, weil VirtualBox für geteilte Platten eine feste Größe verlangt.
- Die Adressen 192.168.0.210 – 240 dürfen nicht im DHCP-Bereich des Routers liegen.
- Für Oracle: die beiden Installationsarchive, siehe `oracle/software/README.md`.

### Boxen

| Umgebung | Box | Quelle |
|---|---|---|
| Debian | `bento/debian-13` | Vagrant-Registry |
| Fedora | Fedora 45 Cloud Base | direkt von den Fedora-Spiegeln (`box_url`) |
| Oracle | `oraclelinux/10` | Katalog von Oracle (`box_url`) |

HashiCorp stellt die Vagrant-Registry zum **31.12.2026** ein. Die Debian-Box
deshalb jetzt laden; einmal geladen bleibt sie lokal nutzbar:

```bash
vagrant box add bento/debian-13 --provider virtualbox
```

Debian selbst veröffentlicht für Version 13 nur libvirt-Boxen, deshalb bento.

## Schnellstart

```bash
git clone https://github.com/dkrautschick/vbox_lab.git
cd vbox_lab

# 1. In config/lab.yml eintragen:
#    vm_folder               Ordner für die VMs
#    network.bridge_adapter  Host-Adapter für die Bridge (sonst fragt Vagrant bei jeder VM nach)
VBoxManage list bridgedifs       # Zeile "Name:" liefert den Adapternamen

# 2. Umgebung bauen
cd debian
vagrant up
```

`vagrant up` in `fedora/` und `oracle/` funktioniert genauso. Einzelne Knoten:
`vagrant up deb-node0`.

## Namen und Adressen

| Knoten | IP |
|---|---|
| `deb-node0`, `deb-node1`, `deb-node2` | 192.168.0.210 – 212 |
| `fed-node0`, `fed-node1`, `fed-node2` | 192.168.0.215 – 217 |
| `ol-node0`, `ol-node1` (RAC) | 192.168.0.220, 221 |
| `ol-node2` (Standby) | 192.168.0.222 |
| RAC-VIPs `ol-node0-vip`, `ol-node1-vip` | 192.168.0.223, 224 |
| SCAN `ol-scan` | 192.168.0.225 – 227 |

Frei bleiben 213, 214, 218, 219 und 228 – 240.

- **Ein Name pro Knoten:** der Name aus `config/lab.yml` ist zugleich VM-Name in VirtualBox, Maschinenname in Vagrant (`vagrant ssh deb-node0`) und Hostname im Gast. Durchgehend Bindestriche, weil Unterstriche in Hostnamen nicht zulässig sind (Vagrant und die Oracle Grid Infrastructure lehnen sie ab).
- **`ol-node2` statt `ol-node3`:** in der Anforderung stand `ol-node0, ol-node1, ol-node3`; ich habe das als Tippfehler gelesen. Falls Absicht: Name in `config/lab.yml` ändern.
- Jede VM hat zwei Netzwerkkarten: NAT (Internet, `vagrant ssh`) und die Bridge ins Heimnetz mit fester IP. Die Standardroute bleibt auf NAT; mit `network.default_route_via_bridge: true` läuft sie über den Router.
- Bridging über WLAN funktioniert in VirtualBox nur eingeschränkt. Für das RAC mit seinen wandernden VIPs besser einen kabelgebundenen Adapter nehmen.

## Anmelden

```bash
ssh deb-node0                # als vagrant
ssh deb-node0-postgres       # als postgres
ssh ol-node0-oracle          # als oracle
```

Das funktioniert vom Host aus ohne weitere Angaben, weil das Labor beim ersten
`vagrant up` (und bei jedem `vagrant provision` oder `reload`) drei Dinge auf
dem Host einrichtet:

| Datei | Inhalt |
|---|---|
| `~/.ssh/vbox_lab_ed25519` | eigener SSH-Schlüssel für das Labor; wird einmal erzeugt und nie überschrieben |
| `~/.ssh/vbox_lab.conf` | SSH-Konfiguration mit allen Knoten: `<knoten>` für vagrant, `<knoten>-postgres` und `<knoten>-oracle` |
| `~/.ssh/config` | bekommt am Anfang die Zeile `Include vbox_lab.conf`; der übrige Inhalt bleibt unverändert |

Auf jeder VM gibt es neben `vagrant` die Benutzer **`postgres`** und
**`oracle`** (`login_users` in `config/lab.yml`). Alle drei melden sich mit dem
Laborschlüssel an und dürfen `sudo` ohne Passwort für alles. Zusätzlich werden
vorhandene eigene Schlüssel vom Host hinterlegt (`~/.ssh/id_ed25519.pub`,
`id_rsa.pub`). Passwort-Anmeldung per SSH ist abgeschaltet.

- **`/home/postgres`:** Arbeitsverzeichnis des Benutzers `postgres` auf jeder VM. Sein Home bleibt `/var/lib/postgresql` (Debian) bzw. `/var/lib/pgsql`, wo es die PostgreSQL-Pakete erwarten.
- **Bestehende VMs nachziehen:** `vagrant provision` im Umgebungsordner.
- **Anderer Rechner im Heimnetz:** `vbox_lab_ed25519` und `vbox_lab.conf` dorthin nach `~/.ssh` kopieren und die Include-Zeile eintragen.
- **Termius und andere SSH-Programme:** `vbox_lab.conf` importieren; der Schlüssel steht darin als `IdentityFile`.
- **Host-Schlüssel:** werden für die Laborknoten nicht geprüft (wie bei `vagrant ssh`), weil neu gebaute VMs neue Host-Schlüssel bekommen. Mit `ssh_config.verify_host_keys: true` gilt die normale Prüfung.
- `vagrant ssh deb-node0` geht weiterhin und braucht nichts davon.

Hinweis zu sudo: Wer sich als `postgres` oder `oracle` anmelden oder in deren
Namen Kommandos ausführen kann, ist damit root auf der VM. Für ein Labor ist
das bequem, für alles andere nicht gedacht.

## VM-Ordner

Die VMs liegen im Ordner `vm_folder` aus `config/lab.yml` (voreingestellt
`D:/VM`; jeder andere Pfad geht genauso, etwa `/data/vm`).

Vagrant hat keine Einstellung für den Zielordner einer VM. `lib/lab.rb`
verschiebt deshalb jede VM direkt nach dem Import mit `VBoxManage movevm` nach
`vm_folder`. Ist das bereits der VirtualBox-Standardordner, entfällt das.
Alternative ohne Verschieben: `vm_folder: ""` setzen und den Standardordner
global ändern (`VBoxManage setproperty machinefolder <Ordner>`).

Die Platte jeder VM wird auf 70 GB vergrößert, das Root-Dateisystem wächst beim
ersten Start mit (Debian: LVM/ext4, Fedora: btrfs, Oracle Linux: LVM/xfs).

## PostgreSQL-Umgebungen (Debian, Fedora)

Auf jedem Knoten:

- PostgreSQL **10 bis 19** einschließlich contrib, jeweils der neueste Minor-Stand
- je Version `pg_wait_sampling`, `pg_stat_kcache`, `powa` (powa-archivist), `pg_profile`, `pg_stat_monitor`
- `patroni`, `pgbackrest`, `pg_top`, `pg_activity`, `bashtop`, `bpytop`
- [pgBasEnv](https://github.com/Trivadis/pgbasenv) für den Benutzer `postgres`

Was es im PGDG-Repository als Paket gibt, kommt von dort. Alles andere wird
aus dem Quelltext gebaut:

| | Debian 13 | Fedora 45 |
|---|---|---|
| PostgreSQL als Paket | 10 – 19, `/usr/lib/postgresql/<v>` | 14 – 19, `/usr/pgsql-<v>` |
| PostgreSQL aus Quelltext | – | 10 – 13, `/usr/local/pgsql-<v>` |
| Extensions aus Quelltext | `pg_profile`, `pg_stat_monitor`, `pg_wait_sampling` für 11 | alle für 10 – 13 |

Es werden **keine Cluster angelegt** (auf Debian ist das automatische
`main`-Cluster abgeschaltet), damit Patroni oder eigene Layouts freie Bahn
haben. Zehn laufende Cluster pro Knoten wären auch reine Speicherverschwendung.

Ergebnis des Testlaufs vom 5.12.2026 (Container mit Debian 13.8 und Fedora 45;
„ok“ heißt: `CREATE EXTENSION` in einem Wegwerf-Cluster der jeweiligen Version
war erfolgreich):

| PostgreSQL | Debian 13 | Fedora 45 | pg_wait_sampling | pg_stat_kcache | powa | pg_profile | pg_stat_monitor |
|---|---|---|---|---|---|---|---|
| 10.23 | Paket | Quelltext | ok | ok | ok | ok | **nicht verfügbar** |
| 11.22 | Paket | Quelltext | ok | ok | ok | ok | ok |
| 12.22 | Paket | Quelltext | ok | ok | ok | ok | ok |
| 13.23 | Paket | Quelltext | ok | ok | ok | ok | ok |
| 14.25 | Paket | Paket | ok | ok | ok | ok | ok |
| 15.20 | Paket | Paket | ok | ok | ok | ok | ok |
| 16.16 | Paket | Paket | ok | ok | ok | ok | ok |
| 17.12 | Paket | Paket | ok | ok | ok | ok | ok |
| 18.7 | Paket | Paket | ok | ok | ok | ok | ok |
| 19.0 | Paket | Paket | ok | ok | ok | ok | ok |

`pg_stat_monitor` lässt sich mit keinem Release gegen PostgreSQL 10 bauen.
Für 11 – 13 nimmt das Skript automatisch ältere Stände (2.1.1 bzw. 2.3.2), für
`pg_wait_sampling` unter 13 den Stand 1.1.5. Der Lauf dauerte im Container mit
zwei Kernen 6 Minuten (Debian) und 15 Minuten (Fedora, vier Versionen aus dem
Quelltext); in den VMs kommt das Betriebssystem-Update dazu.

Die Übersicht lässt sich auf jedem Knoten jederzeit abrufen:

```bash
sudo pg_lab_report           # Stand des letzten Provisionings
sudo pg_lab_report --test    # alle Extensions erneut in Wegwerf-Clustern prüfen
```

pgBasEnv:

```bash
sudo su - postgres           # zeigt beim Anmelden alle Homes und Cluster
pgh190                       # Umgebung auf ein Home setzen (Alias aus der Liste)
u                            # Liste erneut anzeigen
pgbasenv                     # neu suchen, z. B. nach dem Anlegen eines Clusters
```

Stellschrauben in `config/lab.yml` unter `postgres`: Versionsliste, etcd-Pakete
für Patroni (`install_etcd`), Quelltext-Bau abschalten. Die Tags der
selbst gebauten Extensions stehen in `postgres/pg_lab.conf`.

`vagrant provision` ist wiederholbar und überspringt Erledigtes. Um eine
Version neu aufzusetzen, in der VM die Marker löschen und erneut provisionieren:

```bash
sudo rm /var/lib/lab/pg_17_extensions.done /var/lib/lab/ext_17_*.state
```

Protokolle liegen in der VM unter `/var/log/lab/`.

Beim ersten Start werden die Boxen auf den aktuellen Stand ihrer Distribution
gebracht (`os_upgrade: true`; die Debian-Box ist 13.1). Ein dabei installierter
neuer Kernel wird erst nach `vagrant reload` aktiv.

## Oracle: RAC und Data Guard

Vorlage sind die oracle-base-Builds
[rac/ol10_26](https://github.com/oraclebase/vagrant/tree/master/rac/ol10_26) und
[dataguard/ol10_26](https://github.com/oraclebase/vagrant/tree/master/dataguard/ol10_26)
samt den beiden Artikeln. Die Installer-Aufrufe und Parameter sind von dort
übernommen.

### Aufbau

| Knoten | Rolle | Inhalt |
|---|---|---|
| `ol-node0` | RAC-Knoten 1 | Grid Infrastructure, Instanz `cdbrac1`; steuert die Installation |
| `ol-node1` | RAC-Knoten 2 | Grid Infrastructure, Instanz `cdbrac2` |
| `ol-node2` | Standby | Einzelinstanz `cdbrac`, `db_unique_name` `cdbrac_stby`, Dateisystem statt ASM |

- ASM-Diskgroups: `CRS` (3 × 2 GB, Normal Redundancy), `DATA` (30 GB), `RECO` (20 GB)
- Interconnect: internes VirtualBox-Netz 192.168.10.0/24
- CDB `cdbrac` mit PDB `pdb1`, Archivelog, Force Logging, Flashback, Standby-Redo-Logs für beide Threads
- Broker-Konfiguration `cdbrac_dg`, TNS-Aliase `CDBRAC_PRIM` (über SCAN) und `CDBRAC_STBY`
- Passwörter für root, oracle, SYS und PDB-Admin: siehe `oracle.passwords` in `config/lab.yml`

### Abweichungen von der Vorlage

- **Keine eigene DNS-VM.** Auf jedem der drei Knoten läuft dnsmasq und löst den SCAN-Namen auf drei Adressen auf.
- **SSH zwischen den Knoten** über ein vorab erzeugtes Schlüsselpaar (`oracle/.keys/`, von Git ignoriert). Die Vorlage nutzt `sshpass`, was laut ihrem README unter OL10 derzeit scheitert und dort Handarbeit verlangt.
- **Eine 70-GB-Systemplatte** statt separater `/u01`-Platte.
- **Ein Vagrantfile für alle drei Knoten**, die ASM-Platten werden vor dem ersten Start angelegt.
- Archivelog-Modus, Standby-Redo-Logs und Broker-Parameter setze ich von Hand statt mit `PREPARE DATABASE FOR DATA GUARD`, weil die Primärseite ein RAC ist.
- Der Standby wird mit einer vollständigen Parameterdatei gestartet statt mit der `SPFILE`-Klausel von RMAN (RAC auf ASM als Quelle, Einzelinstanz auf Dateisystem als Ziel).
- Der OJVM-Patch aus der Vorlage ist nicht enthalten.

### Ablauf

```bash
# Archive nach oracle/software legen, dann:
cd oracle
vagrant up
```

`vagrant up` startet `ol-node1`, `ol-node2` und zuletzt `ol-node0`. Auf den
ersten beiden läuft nur die Betriebssystem-Vorbereitung; `ol-node0` installiert
danach alles. Die Vorlage nennt 3,5 Stunden allein für das RAC.

Die Installation besteht aus diesen Schritten (Skript `oracle/scripts/50_install.sh`):

| Schritt | Inhalt |
|---|---|
| `ora_wait_nodes` | alle Knoten erreichbar, SSH in alle Richtungen |
| `ora_grid_unzip` | Grid-Home entpacken, `cvuqdisk` auf beiden RAC-Knoten |
| `ora_grid_software`, `ora_grid_root_scripts`, `ora_grid_config` | Grid Infrastructure |
| `ora_asm_diskgroups` | `DATA` und `RECO` |
| `ora_db_software`, `ora_db_root_scripts` | Datenbank-Software auf beiden RAC-Knoten |
| `ora_db_create` | RAC-Datenbank per DBCA |
| `ora_dg_primary` | Primärseite für Data Guard vorbereiten, `tnsnames.ora` |
| `ora_stby_software` | Datenbank-Software auf dem Standby |
| `ora_stby_create` | Listener, RMAN `duplicate … from active database`, systemd-Dienst |
| `ora_broker` | Broker-Konfiguration anlegen und prüfen |

Bricht ein Schritt ab, nach der Korrektur fortsetzen:

```bash
vagrant provision ol-node0 --provision-with install
```

Erledigte Schritte haben einen Marker `/var/lib/lab/<schritt>.done` auf
`ol-node0` und werden übersprungen. Zum Wiederholen den Marker löschen.
Vorsicht bei `ora_grid_root_scripts`: ein halb gelaufenes `root.sh` muss vor
einem neuen Versuch mit `rootcrs.sh -deconfig -force` zurückgebaut werden.
Das Protokoll steht in `/var/log/lab/install.log`.

Liegen die Archive wegen eines Problems mit dem Shared Folder nicht in der VM,
`oracle.software_transfer: "upload"` setzen; dann werden sie per SSH kopiert.

### Nach der Installation

```bash
ssh vagrant@192.168.0.220
sudo su - oracle
grid_env; crsctl stat res -t          # Cluster
db_env;   srvctl status database -d cdbrac
dgmgrl sys@CDBRAC_PRIM                # show configuration
```

Stoppen: `vagrant halt` im Ordner `oracle/`. Beim Start kommen Cluster und
RAC-Datenbank über die Clusterware von selbst hoch, der Standby über den
Dienst `lab-oracle-standby` (Listener und `startup mount`; die Redo-Anwendung
startet der Broker).

Komplett entfernen: `vagrant destroy -f`. Danach prüfen, dass der Ordner
`vbox_lab_rac_shared` im VM-Ordner leer ist. Bleiben ASM-Platten zurück, werden sie
beim nächsten Aufbau wiederverwendet, und die Grid-Installation scheitert an
den alten Plattenköpfen.

## Aufbau des Repositorys

```
config/lab.yml            alle Einstellungen
lib/lab.rb                gemeinsame Vagrant-Logik
scripts/                  Grundeinrichtung jeder VM (Platte, Netz, /etc/hosts)
postgres/                 PostgreSQL-Provisioning für Debian und Fedora
debian/Vagrantfile        Debian-Umgebung
fedora/Vagrantfile        Fedora-Umgebung
oracle/Vagrantfile        Oracle-Umgebung
oracle/scripts/           Betriebssystem-Vorbereitung und Installation
oracle/software/          Platz für die Oracle-Archive
```

## Quellen

- [Oracle Database 26ai RAC on Oracle Linux 10 using VirtualBox and Vagrant](https://oracle-base.com/articles/26/oracle-db-26-rac-installation-on-oracle-linux-10-using-virtualbox) und [Data Guard Setup using Broker](https://oracle-base.com/articles/26/data-guard-setup-using-broker-26) (Tim Hall, oracle-base.com)
- [oraclebase/vagrant](https://github.com/oraclebase/vagrant) (GPL-3.0) – Vorlage für die Oracle-Skripte
- [Trivadis/pgbasenv](https://github.com/Trivadis/pgbasenv) (Apache-2.0)
