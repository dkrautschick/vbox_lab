#!/usr/bin/env bash
# Funktionen fuer das PostgreSQL-Provisioning. Wird von provision.sh und
# pg_lab_report.sh eingebunden (erwartet lib.sh und pg_lab.conf).
# Hinweis: Die Funktionen laufen ueber run_step in einem "||"-Kontext, in dem
# "set -e" nicht greift - Fehler werden deshalb ausdruecklich behandelt.

# ------------------------------------------------------------------ Pfade
pg_pkg_home() {
  case "$DISTRO" in
    debian) echo "/usr/lib/postgresql/$1" ;;
    *)      echo "/usr/pgsql-$1" ;;
  esac
}
pg_src_home() { echo "${PG_SOURCE_PREFIX}$1"; }

# Home einer installierten Version (leer, wenn nicht installiert)
pg_home() {
  local h
  for h in "$(pg_pkg_home "$1")" "$(pg_src_home "$1")"; do
    if [ -x "$h/bin/postgres" ]; then
      echo "$h"
      return 0
    fi
  done
  return 0
}
pg_origin() {
  if [ -x "$(pg_pkg_home "$1")/bin/postgres" ]; then echo paket
  elif [ -x "$(pg_src_home "$1")/bin/postgres" ]; then echo quelle
  else echo fehlt; fi
}

# ------------------------------------------------------------------ Pakete
pkg_available() {
  case "$DISTRO" in
    debian)
      # kein "grep -q": mit pipefail wuerde das fruehe Ende von grep als Fehler gelten
      apt-cache policy "$1" 2>/dev/null | grep -E 'Candidate: [^(]' >/dev/null
      ;;
    *)
      if [ ! -s "$LAB_STATE_DIR/dnf_names.txt" ] || [ -z "${DNF_NAMES_FRESH:-}" ]; then
        dnf -q repoquery --qf '%{name}\n' 2>/dev/null | sort -u > "$LAB_STATE_DIR/dnf_names.txt"
        DNF_NAMES_FRESH=1
      fi
      grep -qxF "$1" "$LAB_STATE_DIR/dnf_names.txt"
      ;;
  esac
}

pg_setup_repo() {
  case "$DISTRO" in
    debian)
      # shellcheck disable=SC1091
      . /etc/os-release
      install -d /usr/share/postgresql-common/pgdg
      retry curl -fsSL -o /usr/share/postgresql-common/pgdg/apt.postgresql.org.asc \
        https://www.postgresql.org/media/keys/ACCC4CF8.asc || return 1
      echo "deb [signed-by=/usr/share/postgresql-common/pgdg/apt.postgresql.org.asc] https://apt.postgresql.org/pub/repos/apt ${VERSION_CODENAME}-pgdg main" \
        > /etc/apt/sources.list.d/pgdg.list
      retry apt-get update -q || return 1
      pkg_install postgresql-common || return 1
      # Kein automatisches "main"-Cluster pro installierter Version anlegen.
      sed -i -E 's/^#?\s*create_main_cluster\s*=.*/create_main_cluster = false/' \
        /etc/postgresql-common/createcluster.conf
      ;;
    fedora)
      # shellcheck disable=SC1091
      . /etc/os-release
      if ! rpm -q pgdg-fedora-repo >/dev/null 2>&1; then
        retry dnf install -y -q \
          "https://download.postgresql.org/pub/repos/yum/reporpms/F-${VERSION_ID}-x86_64/pgdg-fedora-repo-latest.noarch.rpm" ||
          warn "Kein PGDG-Repository fuer Fedora ${VERSION_ID} - alle Versionen werden aus dem Quelltext gebaut."
      fi
      ;;
    *) warn "Unbekannte Distribution $DISTRO - es wird nur aus dem Quelltext gebaut." ;;
  esac
  DNF_NAMES_FRESH=""
  return 0
}

ensure_postgres_user() {
  id postgres >/dev/null 2>&1 && return 0
  useradd --system --user-group --create-home --home-dir /var/lib/pgsql \
          --shell /bin/bash --comment "PostgreSQL Server" postgres
}

pg_install_base_tools() {
  case "$DISTRO" in
    debian)
      pkg_install lsof procps bashtop bpytop pgtop pg-activity || return 1
      ;;
    *)
      pkg_install lsof procps-ng || return 1
      local p
      for p in pg_top pg_activity; do
        if pkg_available "$p"; then pkg_install "$p" || warn "$p liess sich nicht installieren."; else warn "$p ist nicht als Paket verfuegbar."; fi
      done
      if pkg_available bashtop; then
        pkg_install bashtop
      else
        pkg_install git || return 1
        rm -rf "$PG_BUILD_DIR/bashtop"
        mkdir -p "$PG_BUILD_DIR"
        retry git clone -q --depth 1 --branch "$BASHTOP_REF" "$BASHTOP_REPO" "$PG_BUILD_DIR/bashtop" &&
          install -m 0755 "$PG_BUILD_DIR/bashtop/bashtop" /usr/local/bin/bashtop ||
          warn "bashtop konnte nicht installiert werden."
      fi
      if pkg_available bpytop; then
        pkg_install bpytop
      else
        # bpytop ist ein einzelnes Python-Programm; psutil kommt aus der Distribution.
        pkg_install python3 python3-pip python3-psutil || return 1
        rm -rf /opt/bpytop
        python3 -m venv --system-site-packages /opt/bpytop &&
          retry /opt/bpytop/bin/pip install -q --no-deps "bpytop==$BPYTOP_VERSION" &&
          ln -sf /opt/bpytop/bin/bpytop /usr/local/bin/bpytop ||
          warn "bpytop konnte nicht installiert werden."
      fi
      ;;
  esac
  return 0
}

pg_install_cluster_tools() {
  case "$DISTRO" in
    debian)
      # Ohne Recommends: sonst wird u. a. ein etcd-Server mitinstalliert und gestartet.
      DEBIAN_FRONTEND=noninteractive apt-get install -y -q --no-install-recommends patroni pgbackrest || return 1
      if [ "$INSTALL_ETCD" = true ]; then
        pkg_install etcd-server etcd-client || warn "etcd liess sich nicht installieren."
        systemctl disable --now etcd >/dev/null 2>&1 || true
      fi
      ;;
    *)
      local p
      # patroni spricht etcd v3 von Haus aus; ein Zusatzpaket ist nicht noetig.
      for p in patroni pgbackrest; do
        if pkg_available "$p"; then pkg_install "$p" || warn "$p liess sich nicht installieren."; else warn "$p ist nicht als Paket verfuegbar."; fi
      done
      if [ "$INSTALL_ETCD" = true ]; then
        if pkg_available etcd; then pkg_install etcd; else warn "etcd ist fuer diese Distribution nicht als Paket verfuegbar."; fi
      fi
      ;;
  esac
  systemctl disable --now patroni >/dev/null 2>&1 || true
  return 0
}

# ---------------------------------------------------------- Server je Version
pg_install_server_pkg() {
  local v=$1
  case "$DISTRO" in
    debian)
      pkg_available "postgresql-$v" || return 1
      pkg_install "postgresql-$v" "postgresql-client-$v"
      ;;
    fedora)
      pkg_available "postgresql${v}-server" || return 1
      pkg_install "postgresql${v}-server" "postgresql${v}-contrib"
      ;;
    *) return 1 ;;
  esac
}

# Aeltere PostgreSQL-Versionen kennen OpenSSL 4 nicht. Fedora liefert dafuer
# openssl3-devel (schliesst sich mit openssl-devel gegenseitig aus).
ssl_dev_for_source() {
  case "$DISTRO" in
    debian) pkg_install libssl-dev ;;
    *)
      if pkg_available openssl3-devel; then
        dnf install -y -q --allowerasing openssl3-devel
      else
        dnf install -y -q openssl-devel
      fi
      ;;
  esac
}

pg_build_deps() {
  [ -n "${PG_BUILD_DEPS_DONE:-}" ] && return 0
  case "$DISTRO" in
    debian)
      pkg_install build-essential bison flex perl pkg-config bzip2 git \
        libreadline-dev zlib1g-dev libicu-dev libxml2-dev uuid-dev libsystemd-dev libkrb5-dev || return 1
      ;;
    *)
      pkg_install gcc make bison flex perl pkgconf-pkg-config bzip2 git redhat-rpm-config \
        readline-devel zlib-devel libicu-devel libxml2-devel libuuid-devel systemd-devel krb5-devel || return 1
      ;;
  esac
  ssl_dev_for_source || return 1
  PG_BUILD_DEPS_DONE=1
}

pg_latest_minor() {
  curl -fsSL "$PG_SOURCE_URL/" | grep -oE "v$1\.[0-9]+/" | tr -d 'v/' | sort -uV | tail -1
}

pg_build_server_src() {
  local v=$1 minor prefix src tarball log opts ok=""
  prefix=$(pg_src_home "$v")
  pg_build_deps || return 1
  ensure_postgres_user || return 1
  minor=$(pg_latest_minor "$v")
  [ -n "$minor" ] || { warn "Keine Quelltext-Version fuer PostgreSQL $v gefunden."; return 1; }
  mkdir -p "$PG_BUILD_DIR"
  tarball="$PG_BUILD_DIR/postgresql-$minor.tar.bz2"
  log "PostgreSQL $minor wird aus dem Quelltext gebaut (Ziel $prefix) ..."
  retry curl -fsSL -o "$tarball" "$PG_SOURCE_URL/v$minor/postgresql-$minor.tar.bz2" || return 1
  retry curl -fsSL -o "$tarball.sha256" "$PG_SOURCE_URL/v$minor/postgresql-$minor.tar.bz2.sha256" || return 1
  (cd "$PG_BUILD_DIR" && sha256sum -c "$(basename "$tarball").sha256" >/dev/null) ||
    { warn "Pruefsumme von $tarball stimmt nicht."; return 1; }
  src="$PG_BUILD_DIR/postgresql-$minor"
  log="$LAB_LOG_DIR/build-postgresql-$v.log"
  : > "$log"

  # Erster Versuch mit allem, danach schrittweise schlanker.
  for opts in \
      "--with-openssl --with-icu --with-libxml --with-uuid=e2fs --with-systemd" \
      "--with-icu --with-libxml --with-uuid=e2fs --with-systemd" \
      "--with-libxml" \
      ""; do
    rm -rf "$src"
    tar -xjf "$tarball" -C "$PG_BUILD_DIR" || return 1
    echo "=== configure $opts" >> "$log"
    # Aeltere Versionen und aktuelle Compiler/Bibliotheken:
    #   gnu17       - seit C23 ist "bool" ein Schluesselwort
    #   -Wno-error  - GCC 14+ bricht bei Zeigertyp-Warnungen ab (z. B. libxml2 >= 2.12)
    # shellcheck disable=SC2086
    if (cd "$src" &&
        ./configure CC="$PG_SOURCE_CC" --prefix="$prefix" --with-readline --with-zlib $opts &&
        make -j"$JOBS" && make -C contrib -j"$JOBS") >> "$log" 2>&1; then
      ok=1
      break
    fi
    warn "Bau von PostgreSQL $minor mit '$opts' fehlgeschlagen - naechster Versuch (Details: $log)."
  done
  [ -n "$ok" ] || { warn "PostgreSQL $minor liess sich nicht bauen."; return 1; }
  (cd "$src" && make install && make -C contrib install) >> "$log" 2>&1 || return 1
  printf 'version=%s\noptions=%s\n' "$minor" "$opts" > "$prefix/LAB_BUILD_INFO"
  rm -rf "$src" "$tarball" "$tarball.sha256"
  log "PostgreSQL $minor installiert in $prefix (Optionen: ${opts:-minimal})."
}

pg_install_server() {
  local v=$1
  if [ -n "$(pg_home "$v")" ]; then
    log "PostgreSQL $v ist bereits installiert ($(pg_home "$v"))."
    return 0
  fi
  if pg_install_server_pkg "$v"; then
    log "PostgreSQL $v als Paket installiert."
    return 0
  fi
  if [ "$BUILD_MISSING" != true ]; then
    warn "PostgreSQL $v gibt es nicht als Paket, Quelltext-Bau ist abgeschaltet."
    return 0
  fi
  pg_build_server_src "$v" || warn "PostgreSQL $v steht NICHT zur Verfuegung."
  return 0
}

# ------------------------------------------------------------- Extensions
ext_pkg_name() {
  local ext=$1 v=$2
  case "$DISTRO:$ext" in
    debian:pg_wait_sampling) echo "postgresql-$v-pg-wait-sampling" ;;
    debian:pg_stat_kcache)   echo "postgresql-$v-pg-stat-kcache" ;;
    debian:powa)             echo "postgresql-$v-powa" ;;
    debian:pg_profile)       echo "postgresql-$v-pg-profile" ;;
    debian:pg_stat_monitor)  echo "postgresql-$v-pg-stat-monitor" ;;
    fedora:pg_wait_sampling) echo "pg_wait_sampling_$v" ;;
    fedora:pg_stat_kcache)   echo "pg_stat_kcache_$v" ;;
    fedora:powa)             echo "powa-archivist_$v" ;;
    fedora:pg_profile)       echo "pg_profile_$v" ;;
    fedora:pg_stat_monitor)  echo "pg_stat_monitor_$v" ;;
  esac
}

# Bibliothek, die die Extension in shared_preload_libraries braucht
ext_preload_lib() {
  case "$1" in
    pg_profile) echo "" ;;
    *)          echo "$1" ;;
  esac
}

ext_refs() { local n="EXT_REFS_$1"; echo "${!n:-}"; }
ext_repo() { local n="EXT_REPO_$1"; echo "${!n:-}"; }

# Header fuer den Bau gegen eine paketierte PostgreSQL-Version
pg_dev_for_pkg() {
  local v=$1
  [ "$(pg_origin "$v")" = paket ] || return 0
  case "$DISTRO" in
    debian)
      dpkg -s "postgresql-server-dev-$v" >/dev/null 2>&1 ||
        DEBIAN_FRONTEND=noninteractive apt-get install -y -q --no-install-recommends "postgresql-server-dev-$v"
      ;;
    *)
      rpm -q "postgresql${v}-devel" >/dev/null 2>&1 ||
        dnf install -y -q --allowerasing "postgresql${v}-devel"
      ;;
  esac
}

ext_build() {
  local ext=$1 v=$2 ref=$3 home pgc src work log
  home=$(pg_home "$v")
  pgc="$home/bin/pg_config"
  src="$PG_BUILD_DIR/ext/$ext-$ref"
  work="$PG_BUILD_DIR/ext/work-$ext-$v"
  log="$LAB_LOG_DIR/build-$ext-$v.log"
  mkdir -p "$PG_BUILD_DIR/ext"
  if [ ! -d "$src/.git" ]; then
    rm -rf "$src"
    retry git clone -q --depth 1 --branch "$ref" "$(ext_repo "$ext")" "$src" >> "$log" 2>&1 || return 1
  fi
  rm -rf "$work"
  cp -a "$src" "$work"
  echo "=== $ext $ref gegen PostgreSQL $v" >> "$log"
  # with_llvm=no: kein JIT-Bitcode, sonst waere der passende clang noetig.
  (make -C "$work" USE_PGXS=1 PG_CONFIG="$pgc" with_llvm=no -j"$JOBS" &&
   make -C "$work" USE_PGXS=1 PG_CONFIG="$pgc" with_llvm=no install) >> "$log" 2>&1
  local rc=$?
  rm -rf "$work"
  return $rc
}

# --- Wegwerf-Cluster zum Testen ------------------------------------------
pg_test_port() { echo $((5900 + $1)); }

pg_as_postgres() { runuser -u postgres -- "$@"; }

pg_test_sql() {
  local v=$1 sql=$2
  pg_as_postgres "$(pg_home "$v")/bin/psql" -XAtq -v ON_ERROR_STOP=1 \
    -h "$TESTDIR" -p "$(pg_test_port "$v")" -U postgres -d postgres -c "$sql"
}

pg_test_stop() {
  local v=$1 home
  home=$(pg_home "$v")
  if [ -d "$TESTDIR/$v" ]; then
    pg_as_postgres "$home/bin/pg_ctl" -D "$TESTDIR/$v" -m immediate -w stop >/dev/null 2>&1 || true
  fi
  rm -rf "${TESTDIR:?}/$v"
}

# pg_test_start <version> <preload-liste, durch Leerzeichen getrennt>
# Bibliotheken, mit denen der Server nicht startet, werden weggelassen und in
# PG_TEST_BAD_LIBS vermerkt.
pg_test_start() {
  local v=$1 libs=$2 home data try list lib bad
  home=$(pg_home "$v")
  data="$TESTDIR/$v"
  PG_TEST_BAD_LIBS=""
  ensure_postgres_user || return 1
  pg_test_stop "$v"
  install -d -o postgres -g postgres -m 0755 "$TESTDIR"
  pg_as_postgres "$home/bin/initdb" -D "$data" -A trust -U postgres -E UTF8 --locale=C \
    > "$TESTDIR/initdb-$v.log" 2>&1 || { warn "initdb fuer PostgreSQL $v fehlgeschlagen ($TESTDIR/initdb-$v.log)."; return 1; }
  for try in 1 2 3 4 5 6 7; do
    list=$(echo "$libs" | xargs | tr ' ' ',')
    cat > "$data/postgresql.auto.conf" <<EOF
port = $(pg_test_port "$v")
listen_addresses = ''
unix_socket_directories = '$TESTDIR'
shared_preload_libraries = '$list'
shared_buffers = 32MB
max_connections = 20
fsync = off
logging_collector = off
EOF
    chown postgres:postgres "$data/postgresql.auto.conf"
    if pg_as_postgres "$home/bin/pg_ctl" -D "$data" -l "$TESTDIR/server-$v.log" -w -t 60 start >/dev/null 2>&1; then
      return 0
    fi
    # Schuldige Bibliothek aus dem Log ermitteln (von hinten, damit
    # pg_stat_statements zuletzt drankommt), sonst die letzte der Liste.
    bad=""
    for lib in $(echo "$libs" | tr ' ' '\n' | tac); do
      if grep -E "FATAL|ERROR|could not" "$TESTDIR/server-$v.log" 2>/dev/null | grep "$lib" >/dev/null; then
        bad=$lib
        break
      fi
    done
    [ -n "$bad" ] || bad=$(echo "$libs" | awk '{print $NF}')
    [ -n "$bad" ] || break
    PG_TEST_BAD_LIBS="$PG_TEST_BAD_LIBS $bad"
    libs=$(echo " $libs " | sed "s/ $bad / /")
    : > "$TESTDIR/server-$v.log"
  done
  warn "Test-Cluster fuer PostgreSQL $v startet nicht ($TESTDIR/server-$v.log)."
  return 1
}

# Preload-Liste aus dem, was fuer diese Version tatsaechlich installiert ist
pg_test_libs() {
  local v=$1 libdir lib out=""
  libdir=$("$(pg_home "$v")/bin/pg_config" --pkglibdir)
  for lib in pg_stat_statements pg_wait_sampling pg_stat_kcache powa pg_stat_monitor; do
    [ -f "$libdir/$lib.so" ] && out="$out $lib"
  done
  echo "$out"
}

ext_state_file() { echo "$LAB_STATE_DIR/ext_${1}_${2}.state"; }

# Prueft eine installierte Extension im Test-Cluster. Rueckgabe 0 = nutzbar.
ext_check() {
  local v=$1 ext=$2 lib
  lib=$(ext_preload_lib "$ext")
  if [ -n "$lib" ] && [[ " ${PG_TEST_BAD_LIBS:-} " == *" $lib "* ]]; then
    return 1
  fi
  pg_test_sql "$v" "DROP EXTENSION IF EXISTS $ext CASCADE; CREATE EXTENSION $ext CASCADE;" \
    >> "$LAB_LOG_DIR/check-$ext-$v.log" 2>&1
}

pg_install_extensions() {
  local v=$1 ext pkg refs ref st how done_ok origin
  origin=$(pg_origin "$v")
  mkdir -p "$PG_BUILD_DIR"

  # 1. Installieren: Paket, sonst erster baubarer Stand aus dem Quelltext
  for ext in $EXTENSIONS; do
    st=$(ext_state_file "$v" "$ext")
    if [ -s "$st" ] && { grep -q '^ok ' "$st" || [ "${LAB_PG_RETRY_FAILED:-false}" != true ]; }; then
      continue
    fi
    : > "$st"
    pkg=$(ext_pkg_name "$ext" "$v")
    if [ "$origin" = paket ] && [ -n "$pkg" ] && pkg_available "$pkg" && pkg_install "$pkg"; then
      echo "neu paket:$pkg" > "$st"
      continue
    fi
    if [ "$BUILD_MISSING" != true ]; then
      echo "fehlt kein-paket" > "$st"
      continue
    fi
    pg_build_deps && pg_dev_for_pkg "$v" || { echo "fehlt keine-header" > "$st"; continue; }
    for ref in $(ext_refs "$ext"); do
      if ext_build "$ext" "$v" "$ref"; then
        echo "neu quelle:$ref" > "$st"
        break
      fi
    done
    [ -s "$st" ] || echo "fehlt nicht-baubar" > "$st"
  done

  # 2. Pruefen im Wegwerf-Cluster; selbst gebaute Extensions bei Bedarf auf
  #    einen aelteren Stand zurueckfallen lassen.
  if ! pg_test_start "$v" "$(pg_test_libs "$v")"; then
    for ext in $EXTENSIONS; do
      st=$(ext_state_file "$v" "$ext")
      grep -q '^neu ' "$st" && sed -i 's/^neu /ungeprueft /' "$st"
    done
    pg_test_stop "$v"
    return 0
  fi
  for ext in $EXTENSIONS; do
    st=$(ext_state_file "$v" "$ext")
    grep -q '^neu ' "$st" || continue
    how=$(awk '{print $2}' "$st")
    # Cluster kann durch einen frueheren Rueckfall-Versuch gestoppt sein.
    if ! pg_test_sql "$v" "SELECT 1" >/dev/null 2>&1 && ! pg_test_start "$v" "$(pg_test_libs "$v")"; then
      sed -i 's/^neu /ungeprueft /' "$st"
      continue
    fi
    if ext_check "$v" "$ext"; then
      echo "ok $how" > "$st"
      continue
    fi
    done_ok=""
    case "$how" in
      quelle:*)
        refs=$(ext_refs "$ext")
        refs=${refs#*"${how#quelle:}"}          # nur die aelteren Staende
        for ref in $refs; do
          ext_build "$ext" "$v" "$ref" || continue
          pg_test_start "$v" "$(pg_test_libs "$v")" || break
          if ext_check "$v" "$ext"; then
            echo "ok quelle:$ref" > "$st"
            done_ok=1
            break
          fi
        done
        ;;
    esac
    [ -n "$done_ok" ] || echo "defekt $how" > "$st"
  done
  pg_test_stop "$v"
  return 0
}

# ---------------------------------------------------------------- pgBasEnv
pg_install_pgbasenv() {
  local home src
  ensure_postgres_user || return 1
  pkg_install lsof coreutils git >/dev/null 2>&1 || true
  home=$(getent passwd postgres | cut -d: -f6)
  src="$PG_BUILD_DIR/pgbasenv"
  mkdir -p "$PG_BUILD_DIR"
  rm -rf "$src"
  retry git clone -q --depth 1 "$PGBASENV_REPO" "$src" || return 1
  chown -R postgres:postgres "$src"

  # Login-Shell von postgres muss ~/.pgsql_profile einlesen (dort haengt sich
  # pgBasEnv ein). Bei den PGDG-RPMs ist das schon so, bei Debian nicht.
  if [ ! -f "$home/.bash_profile" ] || ! grep -q pgsql_profile "$home/.bash_profile"; then
    cat >> "$home/.bash_profile" <<'EOF'
[ -f /etc/profile ] && . /etc/profile
[ -f ~/.bashrc ] && . ~/.bashrc
# Benutzerspezifische Einstellungen (pgBasEnv haengt sich hier ein)
[ -f ~/.pgsql_profile ] && . ~/.pgsql_profile
EOF
    chown postgres:postgres "$home/.bash_profile"
  fi

  runuser -l postgres -c "cd '$src/bundle' && ./install_pgbasenv.sh --silent TVDBASE=$home/tvdtoolbox" \
    > "$LAB_LOG_DIR/pgbasenv-install.log" 2>&1 || { warn "pgBasEnv-Installation fehlgeschlagen ($LAB_LOG_DIR/pgbasenv-install.log)."; return 1; }
  [ -f "$home/tvdtoolbox/pgbasenv/bin/pgbasenv.sh" ] || { warn "pgBasEnv wurde nicht installiert."; return 1; }

  # Suche darf laenger dauern als die voreingestellten 5 s; danach neu einlesen.
  grep -q '^PGBASENV_SEARCH_TIMEOUT' "$home/tvdtoolbox/pgbasenv/etc/pgbasenv.conf" 2>/dev/null ||
    echo 'PGBASENV_SEARCH_TIMEOUT=60' >> "$home/tvdtoolbox/pgbasenv/etc/pgbasenv.conf"
  runuser -l postgres -c "pgbasenv --force" >> "$LAB_LOG_DIR/pgbasenv-install.log" 2>&1 || true
  rm -rf "$src"
  log "pgBasEnv installiert in $home/tvdtoolbox/pgbasenv (Benutzer postgres)."
}

# ------------------------------------------------------------------ Bericht
pg_report() {
  local v home origin ver ext st cell line tool
  {
    printf 'PG\tVersion\tHerkunft\tHome'
    for ext in $EXTENSIONS; do printf '\t%s' "$ext"; done
    printf '\n'
    for v in $PG_VERSIONS; do
      home=$(pg_home "$v")
      origin=$(pg_origin "$v")
      if [ -z "$home" ]; then
        printf '%s\t-\tfehlt\t-' "$v"
        for ext in $EXTENSIONS; do printf '\t-'; done
        printf '\n'
        continue
      fi
      ver=$("$home/bin/postgres" --version | awk '{print $3}')
      printf '%s\t%s\t%s\t%s' "$v" "$ver" "$origin" "$home"
      for ext in $EXTENSIONS; do
        st=$(ext_state_file "$v" "$ext")
        cell="?"
        [ -s "$st" ] && cell=$(awk '{d=$2; if (d ~ /^paket:/) d="P"; else if (d ~ /^quelle:/) {sub(/^quelle:/, "", d); d="Q " d}; print $1 "(" d ")"}' "$st")
        printf '\t%s' "$cell"
      done
      printf '\n'
    done
  } > "$MATRIX"

  echo
  echo "PostgreSQL-Versionen und Extensions auf $(hostname)"
  echo "  ok(P) = Paket, ok(Q) = aus Quelltext gebaut, CREATE EXTENSION im Test-Cluster erfolgreich"
  echo "  fehlt/defekt = fuer diese Version nicht verfuegbar bzw. nicht nutzbar"
  echo
  column -t -s "$(printf '\t')" "$MATRIX" 2>/dev/null || cat "$MATRIX"
  echo
  line="Werkzeuge:"
  for tool in patroni patronictl pgbackrest pg_top pg_activity bashtop bpytop etcd; do
    if command -v "$tool" >/dev/null 2>&1; then line="$line $tool=ja"; else line="$line $tool=nein"; fi
  done
  echo "$line"
  local pghome
  pghome=$(getent passwd postgres | cut -d: -f6)
  if [ -f "$pghome/tvdtoolbox/pgbasenv/bin/pgbasenv.sh" ]; then
    echo "pgBasEnv: installiert ($pghome/tvdtoolbox/pgbasenv) - als postgres anmelden: sudo su - postgres"
  else
    echo "pgBasEnv: NICHT installiert"
  fi
  echo
}
