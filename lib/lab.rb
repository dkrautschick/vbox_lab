# frozen_string_literal: true
#
# Gemeinsame Helfer fuer die Vagrantfiles in debian/, fedora/ und oracle/.
# Liest config/lab.yml und kapselt alles, was fuer jede VM gleich ist:
# VM-Ordner, Plattengroesse, Bridge-Netz mit fester MAC, Upload der Skripte.

require "yaml"
require "open3"
require "fileutils"

module Lab
  ROOT = File.expand_path("..", __dir__)
  CFG  = YAML.load_file(File.join(ROOT, "config", "lab.yml"))

  # Ein Name je Knoten: VM-Name, Vagrant-Maschinenname und Hostname zugleich.
  %w[debian fedora oracle].each do |env_name|
    CFG[env_name]["nodes"].each do |n|
      unless n["name"].to_s.match?(/\A[a-z0-9]([-a-z0-9]*[a-z0-9])?\z/)
        raise "config/lab.yml: Knotenname '#{n['name']}' (#{env_name}) ist kein gueltiger Hostname - " \
              "nur Kleinbuchstaben, Ziffern und Bindestriche."
      end
    end
  end

  Array(CFG["login_users"]).each do |u|
    next if u.to_s.match?(/\A[a-z_][a-z0-9_-]*\z/)

    raise "config/lab.yml: '#{u}' in login_users ist kein gueltiger Benutzername."
  end

  module_function

  def cfg
    CFG
  end

  # ---------------------------------------------------------------- VBoxManage
  def vboxmanage
    @vboxmanage ||= begin
      dirs = []
      %w[VBOX_MSI_INSTALL_PATH VBOX_INSTALL_PATH].each do |key|
        dirs.concat(ENV[key].split(File::PATH_SEPARATOR)) if ENV[key] && !ENV[key].empty?
      end
      dirs << "C:/Program Files/Oracle/VirtualBox"
      exe = dirs.map { |d| File.join(d, "VBoxManage.exe") }.find { |p| File.exist?(p) }
      exe || "VBoxManage"
    end
  end

  # Fuehrt VBoxManage aus. Rueckgabe: [erfolgreich?, Ausgabe]
  def vbox(*args)
    out, status = Open3.capture2e(vboxmanage, *args.map(&:to_s))
    [status.success?, out]
  rescue StandardError => e
    [false, e.message]
  end

  def norm_path(path)
    path.to_s.tr("\\", "/").sub(%r{/+\z}, "").downcase
  end

  def default_machine_folder
    return @default_machine_folder if defined?(@default_machine_folder)

    ok, out = vbox("list", "systemproperties")
    @default_machine_folder = ok ? out[/^Default machine folder:\s*(.+?)\s*$/, 1] : nil
  end

  def vm_folder
    CFG["vm_folder"].to_s.strip
  end

  # Sorgt dafuer, dass die VM in vm_folder landet. Vagrant kennt dafuer keine
  # Option; deshalb wird die frisch importierte VM vor dem ersten Start einmal
  # verschoben. Ist der VirtualBox-Standardordner schon der Zielordner oder
  # liegt die VM bereits dort, passiert nichts.
  def place_vm(vbox_provider, vm_name)
    folder = vm_folder
    return if folder.empty?

    dmf = default_machine_folder
    return if dmf && norm_path(dmf) == norm_path(folder)
    return if File.exist?(File.join(folder, vm_name, "#{vm_name}.vbox"))

    begin
      FileUtils.mkdir_p(folder)
    rescue StandardError => e
      warn "[vbox_lab] Ordner #{folder} kann nicht angelegt werden (#{e.message}) - VM bleibt im VirtualBox-Standardordner."
      return
    end
    vbox_provider.customize ["movevm", :id, "--type", "basic", "--folder", folder]
  end

  # --------------------------------------------------------------------- Netz
  # Feste, aus der IP abgeleitete MAC. Darueber findet das Gast-Skript die
  # richtige Netzwerkkarte, egal wie die Distribution sie benennt.
  def mac_for(ip)
    "080027" + ip.split(".").last(3).map { |o| format("%02X", o.to_i) }.join
  end

  def public_network(node, ip)
    opts = { auto_config: false, mac: mac_for(ip) }
    bridge = CFG.dig("network", "bridge_adapter").to_s.strip
    opts[:bridge] = bridge unless bridge.empty?
    node.vm.network "public_network", **opts
  end

  def base_env(env_name, n)
    net = CFG["network"]
    {
      "LAB_ENV"           => env_name,
      "LAB_VM_NAME"       => n["name"],
      "LAB_HOSTNAME"      => n["name"],
      "LAB_DOMAIN"        => net["domain"],
      "LAB_PUBLIC_IP"     => n["ip"],
      "LAB_PUBLIC_MAC"    => mac_for(n["ip"]),
      "LAB_PUBLIC_PREFIX" => net["prefix"].to_s,
      "LAB_GATEWAY"       => net["gateway"].to_s,
      "LAB_DEFAULT_ROUTE_VIA_BRIDGE" => net["default_route_via_bridge"] ? "true" : "false",
      "LAB_TIMEZONE"      => CFG["timezone"].to_s,
      "LAB_OS_UPGRADE"    => CFG[env_name]["os_upgrade"] ? "true" : "false",
      "LAB_SSH_PUBKEYS"   => host_ssh_pubkeys,
      "LAB_USERS"         => login_users.join(" "),
      "LAB_SSH_PASSWORD_LOGIN" => CFG["ssh_password_login"] ? "true" : "false",
      # "IP=Hostname" fuer alle Knoten der Umgebung -> /etc/hosts
      "LAB_PEERS"         => CFG[env_name]["nodes"].map { |p| "#{p['ip']}=#{p['name']}" }.join(" ")
    }
  end

  # ------------------------------------------------- SSH: Schluessel und Config
  def login_users
    Array(CFG["login_users"]).map(&:to_s)
  end

  # Privater Laborschluessel auf dem Host (nil = abgeschaltet).
  def lab_key_path
    f = CFG["ssh_lab_key"].to_s.strip
    f.empty? ? nil : File.expand_path(f)
  end

  # Legt den Laborschluessel einmalig an. Ein vorhandener Schluessel wird nie
  # ueberschrieben.
  def ensure_lab_key
    path = lab_key_path
    return if path.nil? || File.exist?(path)

    FileUtils.mkdir_p(File.dirname(path))
    if defined?(Vagrant::Util::Keypair)
      _raw, private_key, openssh_pub = Vagrant::Util::Keypair.create(nil, type: :ed25519)
      public_line = openssh_pub.strip.split(/\s+/).first(2).join(" ") + " vbox_lab"
      # binmode: unter Windows wuerden sonst Zeilenenden in CRLF umgewandelt
      File.open(path, File::WRONLY | File::CREAT | File::EXCL | File::BINARY, 0o600) { |f| f.write(private_key) }
      File.binwrite("#{path}.pub", public_line + "\n")
    else
      system("ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-C", "vbox_lab", "-f", path) ||
        raise("ssh-keygen fehlgeschlagen")
    end
    puts "[vbox_lab] SSH-Schluessel fuer das Labor angelegt: #{path}"
  end

  # Oeffentliche Schluessel, die in den VMs hinterlegt werden: der Labor-
  # schluessel und die Schluessel aus ssh_public_keys (soweit vorhanden).
  def host_ssh_pubkeys
    files = []
    files << "#{lab_key_path}.pub" if lab_key_path
    files.concat(Array(CFG["ssh_public_keys"]).map { |f| File.expand_path(f.to_s) })
    files.select { |f| File.file?(f) }
         .map { |f| File.read(f).strip }
         .reject(&:empty?).uniq.join("\n")
  end

  # Pfad fuer die SSH-Config: unterhalb des Home-Verzeichnisses als ~/...
  def ssh_display_path(path)
    home = File.expand_path("~")
    shown = path.start_with?("#{home}/") ? "~/#{path[(home.length + 1)..]}" : path
    shown.include?(" ") ? "\"#{shown}\"" : shown
  end

  # Eintraege fuer alle Knoten aller Umgebungen: <knoten> meldet als vagrant
  # an, <knoten>-<benutzer> als einer der login_users.
  def ssh_config_text
    sc   = CFG["ssh_config"] || {}
    key  = lab_key_path
    out  = ["# vbox_lab - automatisch erzeugt aus config/lab.yml (lib/lab.rb).",
            "# Nicht von Hand aendern: die Datei wird bei \"vagrant up\", \"provision\"",
            "# und \"reload\" neu geschrieben.", ""]
    %w[debian fedora oracle].each do |env_name|
      out << "# --- #{env_name}"
      CFG[env_name]["nodes"].sort_by { |n| n["name"] }.each do |n|
        (["vagrant"] + login_users).uniq.each do |user|
          out << "Host #{user == 'vagrant' ? n['name'] : "#{n['name']}-#{user}"}"
          out << "  HostName #{n['ip']}"
          out << "  User #{user}"
          out << "  Port 22"
          if key
            out << "  IdentityFile #{ssh_display_path(key)}"
            out << "  IdentitiesOnly yes"
          end
          unless sc["verify_host_keys"]
            # wie "vagrant ssh": neu gebaute VMs haben neue Host-Schluessel
            out << "  UserKnownHostsFile /dev/null"
            out << "  StrictHostKeyChecking no"
            out << "  LogLevel ERROR"
          end
          out << ""
        end
      end
    end
    out.join("\n")
  end

  def write_ssh_config
    sc   = CFG["ssh_config"] || {}
    file = sc["file"].to_s.strip
    return if file.empty?

    path = File.expand_path(file)
    text = ssh_config_text
    FileUtils.mkdir_p(File.dirname(path))
    unless File.exist?(path) && File.binread(path) == text
      File.binwrite(path, text)
      puts "[vbox_lab] SSH-Konfiguration geschrieben: #{path}"
    end
    return unless sc["include_in_user_config"]

    # Eine Include-Zeile am Anfang von ~/.ssh/config; der Rest bleibt wie er ist.
    user_cfg = File.expand_path("~/.ssh/config")
    FileUtils.mkdir_p(File.dirname(user_cfg))
    target   = File.dirname(path) == File.dirname(user_cfg) ? File.basename(path) : path
    existing = File.exist?(user_cfg) ? File.binread(user_cfg) : ""
    return if existing.match?(/^[ \t]*Include[ \t]+"?#{Regexp.escape(target)}"?[ \t]*\r?$/i)

    quoted = target.include?(" ") ? "\"#{target}\"" : target
    File.binwrite(user_cfg, "# vbox_lab: Hosts des VirtualBox-Labors\nInclude #{quoted}\n\n" + existing)
    puts "[vbox_lab] Include-Zeile in #{user_cfg} eingetragen."
  end

  # Vagrant vergroessert VMDK-Platten ueber einen Umweg (VMDK -> VDI -> VMDK)
  # und benennt dabei die Originaldatei um, waehrend VirtualBox sie unter
  # Windows gelegentlich noch kurz geoeffnet hat ("Permission denied ...
  # rb_file_s_rename"). Vagrant stellt den Ausgangszustand dann selbst wieder
  # her; dieser Zusatz wiederholt den Vorgang, statt die VM aufzugeben.
  def retry_disk_resize
    return if @disk_retry_installed

    @disk_retry_installed = true
    require Vagrant.source_root.join("plugins", "providers", "virtualbox", "cap", "configure_disks").to_s
    cap = VagrantPlugins::ProviderVirtualBox::Cap::ConfigureDisks
    return unless cap.respond_to?(:resize_disk) && cap.method(:resize_disk).arity == 4

    retry_mod = Module.new do
      def resize_disk(machine, disk_config, defined_disk, controller)
        attempt = 1
        begin
          super
        rescue Errno::EACCES
          raise if attempt >= 4

          machine.ui.warn("[vbox_lab] Die Plattendatei war noch gesperrt. " \
                          "Versuch #{attempt + 1} von 4 in #{attempt * 10} s ...")
          sleep(attempt * 10)
          attempt += 1
          retry
        end
      end
    end
    cap.singleton_class.prepend(retry_mod)
  rescue StandardError, LoadError => e
    warn "[vbox_lab] Wiederholung der Plattenvergroesserung nicht eingerichtet: #{e.message}"
  end

  # Vorbereitung auf dem Host - nur bei Kommandos, die VMs bauen oder
  # provisionieren. Fehler hier duerfen Vagrant nicht aufhalten.
  def prepare_host
    return if @host_prepared
    return unless (ARGV & %w[up provision reload]).any?

    @host_prepared = true
    ensure_lab_key
    write_ssh_config
  rescue StandardError => e
    warn "[vbox_lab] SSH-Schluessel/-Konfiguration auf dem Host nicht eingerichtet: #{e.message}"
  end

  # --------------------------------------------------- gemeinsame VM-Definition
  def common_vm(node, env_name, n)
    retry_disk_resize if defined?(Vagrant) && Vagrant.respond_to?(:source_root)
    e = CFG[env_name]
    node.vm.box = e["box"]
    node.vm.box_url = e["box_url"] unless e["box_url"].to_s.empty?
    node.vm.box_check_update = false
    node.vm.boot_timeout = 900
    # Den Hostnamen (= Knotenname) setzt scripts/base.sh im Gast.
    node.vm.synced_folder ".", "/vagrant", disabled: true
    node.vm.disk :disk, size: "#{e['disk_gb']}GB", primary: true

    public_network(node, n["ip"])

    node.vm.provider "virtualbox" do |vb|
      vb.name   = n["name"]
      vb.cpus   = e["cpus"]
      vb.memory = e["memory"]
      vb.check_guest_additions = false
      vb.customize ["modifyvm", :id, "--natdnshostresolver1", "on"]
      place_vm(vb, n["name"])
      yield vb if block_given?
    end
  end

  # Laedt Skriptordner per SSH hoch (funktioniert auch ohne Guest Additions)
  # und bereinigt Windows-Zeilenenden, falls Git sie doch umgewandelt hat.
  def upload_scripts(node, dirs)
    node.vm.provision "lab-clean", type: "shell", run: "always", privileged: false,
                      inline: "rm -rf /tmp/lab && mkdir -p /tmp/lab"
    dirs.each do |src, name|
      node.vm.provision "lab-upload-#{name}", type: "file", run: "always",
                        source: File.join(ROOT, src), destination: "/tmp/lab/#{name}"
    end
    node.vm.provision "lab-eol", type: "shell", run: "always",
                      inline: "find /tmp/lab -type f \\( -name '*.sh' -o -name '*.conf' -o -name '*.env' \\) -exec sed -i 's/\\r$//' {} +"
  end

  # ------------------------------------------------- Oracle: RAC + Data Guard
  def ora
    CFG["oracle"]
  end

  def asm_folder
    f = ora.dig("asm", "folder").to_s.strip
    return f unless f.empty?

    File.join(vm_folder.empty? ? File.join(ROOT, "oracle") : vm_folder, "vbox_lab_rac_shared")
  end

  # Gemeinsame ASM-Platten: Name, Datei, Groesse und eine feste Seriennummer,
  # an der die Gast-Skripte die Platte unabhaengig von /dev/sdX erkennen.
  def asm_disks
    a = ora["asm"]
    [["crs1", a["crs_gb"]], ["crs2", a["crs_gb"]], ["crs3", a["crs_gb"]],
     ["data1", a["data_gb"]], ["reco1", a["reco_gb"]]].map do |name, gb|
      { name: name, serial: "LAB#{name.upcase}", mb: gb.to_i * 1024,
        path: File.join(asm_folder, "asm_#{name}.vdi") }
    end
  end

  # Legt fehlende ASM-Platten vor dem Start an. Geschieht hier (und nicht per
  # vb.customize), weil beide RAC-Knoten dieselben Dateien brauchen, egal
  # welcher zuerst startet. Rueckgabe false = VBoxManage nicht aufrufbar.
  def ensure_asm_disks
    return true unless (ARGV & %w[up reload]).any?
    return @asm_ready unless @asm_ready.nil?

    @asm_ready = true
    FileUtils.mkdir_p(asm_folder)
    asm_disks.each do |d|
      next if File.exist?(d[:path])

      puts "[vbox_lab] Lege ASM-Platte an: #{d[:path]} (#{d[:mb] / 1024} GB, feste Groesse) ..."
      ok, out = vbox("createmedium", "disk", "--filename", d[:path], "--size", d[:mb],
                     "--format", "VDI", "--variant", "Fixed")
      next if ok

      warn "[vbox_lab] VBoxManage createmedium fehlgeschlagen: #{out.strip}"
      @asm_ready = false
      break
    end
    @asm_ready
  rescue StandardError => e
    warn "[vbox_lab] ASM-Platten konnten nicht vorbereitet werden: #{e.message}"
    @asm_ready = false
  end

  # Ein Schluesselpaar fuer root und oracle auf allen drei Knoten (Grid- und
  # DB-Installer brauchen passwortloses SSH zwischen den Knoten).
  def cluster_keys_dir
    dir = File.join(ROOT, "oracle", ".keys")
    priv = File.join(dir, "id_rsa")
    unless File.exist?(priv) && File.exist?("#{priv}.pub")
      FileUtils.mkdir_p(dir)
      if defined?(Vagrant::Util::Keypair)
        _pub, private_key, openssh_pub = Vagrant::Util::Keypair.create(nil, type: :rsa)
        # binwrite: unter Windows wuerde File.write Zeilenenden in CRLF umwandeln
        File.binwrite(priv, private_key)
        File.binwrite("#{priv}.pub", openssh_pub.strip + "\n")
      else
        system("ssh-keygen", "-q", "-t", "rsa", "-b", "3072", "-N", "", "-C", "vbox_lab", "-f", priv) ||
          raise("ssh-keygen fehlgeschlagen - bitte oracle/.keys/id_rsa von Hand anlegen.")
      end
    end
    dir
  end

  def network_address(ip, prefix)
    require "ipaddr"
    IPAddr.new("#{ip}/#{prefix}").to_s
  end

  def oracle_env(n)
    net   = CFG["network"]
    nodes = ora["nodes"]
    by    = ->(role) { nodes.find { |x| x["role"] == role } }
    rac1, rac2, stby = by.call("rac1"), by.call("rac2"), by.call("standby")
    extra = []
    [rac1, rac2].each do |r|
      extra << "#{r['vip']}=#{r['name']}-vip"
      extra << "#{r['priv_ip']}=#{r['name']}-priv"
    end
    env = base_env("oracle", n).merge(
      "LAB_EXTRA_HOSTS"        => extra.join(" "),
      "LAB_ORA_ROLE"           => n["role"],
      "LAB_ORA_RAC1"           => rac1["name"],
      "LAB_ORA_RAC2"           => rac2["name"],
      "LAB_ORA_STBY"           => stby["name"],
      "LAB_ORA_RAC1_IP"        => rac1["ip"],
      "LAB_ORA_RAC2_IP"        => rac2["ip"],
      "LAB_ORA_STBY_IP"        => stby["ip"],
      "LAB_ORA_SCAN_NAME"      => ora["scan"]["name"],
      "LAB_ORA_SCAN_IPS"       => ora["scan"]["ips"].join(" "),
      "LAB_ORA_CLUSTER_NAME"   => ora["cluster_name"],
      "LAB_ORA_PUBLIC_SUBNET"  => network_address(rac1["ip"], net["prefix"]),
      "LAB_ORA_PRIVATE_SUBNET" => network_address(rac1["priv_ip"], ora["private_prefix"]),
      "LAB_ORA_ASM_SERIALS"    => asm_disks.map { |d| "#{d[:name]}=#{d[:serial]}" }.join(" "),
      "LAB_ORA_GRID_ZIP"       => ora["software"]["grid_zip"],
      "LAB_ORA_DB_ZIP"         => ora["software"]["db_zip"],
      "LAB_ORA_DB_NAME"        => ora["db"]["name"],
      "LAB_ORA_STBY_UNQ"       => ora["db"]["standby_unique_name"],
      "LAB_ORA_PDB"            => ora["db"]["pdb"],
      "LAB_ORA_MEMORY_MB"      => ora["db"]["memory_mb"].to_s,
      "LAB_ORA_PW_ROOT"        => ora["passwords"]["root"],
      "LAB_ORA_PW_ORACLE"      => ora["passwords"]["oracle"],
      "LAB_ORA_PW_SYS"         => ora["passwords"]["sys"],
      "LAB_ORA_PW_PDB"         => ora["passwords"]["pdbadmin"]
    )
    if n["priv_ip"]
      env["LAB_PRIV_IP"]     = n["priv_ip"]
      env["LAB_PRIV_MAC"]    = mac_for(n["priv_ip"])
      env["LAB_PRIV_PREFIX"] = ora["private_prefix"].to_s
    end
    env
  end

  def oracle_environment(config)
    prepare_host
    asm_ready = ensure_asm_disks
    keys_dir  = cluster_keys_dir
    software  = File.join(ROOT, "oracle", "software")
    first_rac = ora["nodes"].find { |x| x["role"].start_with?("rac") }

    ora["nodes"].each do |n|
      rac = n["role"].start_with?("rac")
      config.vm.define n["name"], primary: n["role"] == "rac1" do |node|
        common_vm(node, "oracle", n) do |vb|
          next unless rac

          vb.customize ["storagectl", :id, "--name", "SATA Controller", "--portcount", 8]
          asm_disks.each_with_index do |d, i|
            # Notfallweg, falls die Platten nicht schon beim Einlesen angelegt wurden.
            if !asm_ready && n.equal?(first_rac) && !File.exist?(d[:path])
              vb.customize ["createmedium", "disk", "--filename", d[:path], "--size", d[:mb],
                            "--format", "VDI", "--variant", "Fixed"]
            end
            vb.customize ["storageattach", :id, "--storagectl", "SATA Controller", "--port", i + 1,
                          "--device", 0, "--type", "hdd", "--medium", d[:path], "--mtype", "shareable"]
            vb.customize ["setextradata", :id,
                          "VBoxInternal/Devices/ahci/0/Config/Port#{i + 1}/SerialNumber", d[:serial]]
          end
        end

        if rac
          node.vm.network "private_network", ip: n["priv_ip"], auto_config: false,
                          virtualbox__intnet: ora["private_net_name"], mac: mac_for(n["priv_ip"])
        end

        # Installationsmedien: liegen in oracle/software auf dem Host.
        if ora["software_transfer"].to_s == "upload"
          wanted = { "rac1" => %w[grid_zip db_zip], "standby" => %w[db_zip] }.fetch(n["role"], [])
          wanted.each do |key|
            zip = ora["software"][key]
            node.vm.provision "lab-software-#{key}", type: "file",
                              source: File.join(software, zip), destination: "/var/tmp/lab_software/#{zip}"
          end
        else
          node.vm.synced_folder software, "/vagrant_software"
        end

        env = oracle_env(n)
        upload_scripts(node, "scripts" => "scripts", "oracle/scripts" => "oracle")
        node.vm.provision "lab-upload-keys", type: "file", run: "always",
                          source: keys_dir, destination: "/tmp/lab/keys"
        node.vm.provision "base", type: "shell", env: env,
                          inline: "bash /tmp/lab/scripts/base.sh"
        node.vm.provision "os-prep", type: "shell", env: env,
                          inline: "bash /tmp/lab/oracle/10_os_prep.sh"
        node.vm.provision "users", type: "shell", env: env,
                          inline: "bash /tmp/lab/scripts/users.sh"
        next unless n["role"] == "rac1"

        # Die eigentliche Installation (Grid, RAC-DB, Standby, Broker) steuert
        # der zuletzt gestartete Knoten. Wiederholbar mit:
        #   vagrant provision ol-node0 --provision-with install
        node.vm.provision "install", type: "shell", env: env,
                          inline: "bash /opt/lab/oracle/50_install.sh"
      end
    end
  end

  # ---------------------------------------- Debian-/Fedora-Umgebung (PostgreSQL)
  def pg_environment(config, env_name)
    prepare_host
    pg = CFG["postgres"]
    CFG[env_name]["nodes"].each do |n|
      config.vm.define n["name"] do |node|
        common_vm(node, env_name, n)
        env = base_env(env_name, n).merge(
          "LAB_PG_VERSIONS"      => pg["versions"].to_s,
          "LAB_PG_INSTALL_ETCD"  => pg["install_etcd"] ? "true" : "false",
          "LAB_PG_BUILD_MISSING" => pg["build_missing_from_source"] ? "true" : "false"
        )
        upload_scripts(node, "scripts" => "scripts", "postgres" => "postgres")
        node.vm.provision "base", type: "shell", env: env,
                          inline: "bash /tmp/lab/scripts/base.sh"
        node.vm.provision "postgres", type: "shell", env: env,
                          inline: "bash /tmp/lab/postgres/provision.sh"
        node.vm.provision "users", type: "shell", env: env,
                          inline: "bash /tmp/lab/scripts/users.sh"
      end
    end
  end
end
