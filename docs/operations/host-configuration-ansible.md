# Host Configuration (Ansible)

Ansible configures hosts outside Kubernetes (Proxmox, the ISPConfig VM). It is not a scheduler: anything that
must happen regularly (e.g. certificate renewal) runs as a systemd timer on the host, and Ansible only installs it.

```mermaid
flowchart LR
    operator["Admin PC<br/>direnv: KUBECONFIG, SOPS_AGE_KEY_FILE, .venv"]
    task["task ansible:setup:&lt;group&gt;:config"]
    playbook["ansible/remote/servers/&lt;group&gt;/setup.yaml"]
    inventory["ansible/inventory.yaml<br/>(local only, not in git)"]
    sops["group_vars/*.sops.yaml"]
    k8s["Clusters<br/>kubectl --context &lt;cluster&gt;"]
    host["Host"]

    operator --> task --> playbook
    inventory --> playbook
    sops --> playbook
    k8s -. runtime lookups .-> playbook
    playbook --> host
```

## Layout

- `ansible/remote/servers/<group>/setup.yaml`: one playbook per host group (`hosts: servers:&<group>`).
- `ansible/roles/<role>/`: shared roles, usable by any playbook. `ANSIBLE_ROLES_PATH` and `roles_path` list the galaxy dir
  (`.venv/galaxy/ansible_roles`) **first**, because galaxy/ansible-lint install into the first path. `.ansible-lint` has `offline: true`.
- `ansible/remote/servers/<group>/roles/<role>/`: roles used only by that group.
- `ansible/remote/servers/<group>/group_vars/*.sops.yaml`: encrypted group variables (vars plugin `community.sops.sops`).
- `ansible/inventory.yaml`: hosts, addresses, and host-specific values such as real domain names. **Not in git** (public repo).
- `.taskfiles/Ansible/setup/<group>.yaml`: `task ansible:setup:<group>:config`.

## Tasks

All tasks live in `.taskfiles/Ansible/` (namespace `ansible`) and use `.venv` plus `ansible/inventory.yaml`.

| Task | What it does |
|---|---|
| `task ansible:deps` | pip `ansible/requirements.txt` + galaxy `ansible/requirements.yaml` (only `community.sops`) into `.venv` (collections under `.venv/galaxy`) |
| `task ansible:list [prefix=<pattern>]` | list hosts (`--list-hosts`, default `all`) |
| `task ansible:ping [prefix=<pattern>]` | `ping` module against the hosts |
| `task ansible:uptime [prefix=<pattern>]` | `uptime` on the hosts |
| `task ansible:console` | interactive `ansible-console` |
| `task ansible:lint` | `ansible-lint` with `ansible/.ansible-lint` over `ansible/**/*.yaml` |
| `task ansible:setup:proxmox:config` | playbook `remote/servers/proxmox/setup.yaml` |
| `task ansible:setup:ispconfig:config` | playbook `remote/servers/ispconfig/setup.yaml` |
| `task ansible:setup:proxmox_ext:config` | playbook `remote/servers/proxmox_ext/setup.yaml` |
| `task ansible:setup:wazuh:config` | playbook `remote/servers/wazuh/setup.yaml` |
| `task ansible:setup:netcup:config` | playbook `remote/servers/netcup/setup.yaml` |

Arguments after `--` go to `ansible-playbook`, e.g. `-- --check --diff`, `-- --limit <host>`, `-- --tags upgrade` (dist-upgrade via `base`).

```bash
task ansible:deps                                     # once
task ansible:ping prefix=proxmox
task ansible:setup:<group>:config -- --check --diff   # dry run
task ansible:setup:<group>:config                     # apply
```

Run these from the repo root with direnv loaded. `KUBECONFIG` then contains all clusters, so roles reach them with
`kubectl --context <cluster>`; no kubeconfig paths in roles.

## Rules

- No secrets, real customer domains, or public host addresses in plain files.
  - Secrets go to `*.sops.yaml`, or are read at runtime from the cluster/Vault.
  - Host-specific values go to the inventory.
- Secrets that exist in a cluster are **read at runtime** (delegated to localhost, `no_log: true`) instead of copied into sops.
  This avoids a second copy that drifts on rotation.
- Roles must be idempotent and support `--check`. Tasks that need live data skip themselves in check mode.
- Service changes go through handlers (reload only on change). Rollback via a role variable, not a separate script.

## Groups and Roles

Inventory groups (local `inventory.yaml`):
- `servers` (`proxmox`, `proxmox_ext`, `ispconfig`, `wazuh`, `games`); `games` holds the Pelican game servers and has no playbook.
- `external` (`netcup`)
- `routers` (`opnsense` primary/secondary)
- `switches` (`sx6036`, `icx7250`)
- `power` (`mpr3141`)

Only the `servers` groups and `netcup` have playbooks; the others are for `ping`/`console`/ad-hoc commands. New groups must be added to the
inventory under `servers.children` (4 spaces indent).

| Group | Playbook | Roles (in order) | Purpose |
|---|---|---|---|
| `proxmox` | `remote/servers/proxmox/setup.yaml` | `base`, `install_exporters`, `wazuh_agent` | Proxmox hosts at home |
| `proxmox_ext` | `remote/servers/proxmox_ext/setup.yaml` | `base`, `wazuh_agent`, `wg_egress_filter` | External Proxmox (Hetzner), connected via WireGuard `wg-unifi` |
| `ispconfig` | `remote/servers/ispconfig/setup.yaml` | `base`, `wazuh_agent`, `k8s_cert_sync` | ISPConfig VM (mail/FTP) |
| `wazuh` | `remote/servers/wazuh/setup.yaml` | `base`, `wazuh_manager_rules` | Wazuh all-in-one manager (LXC 10.0.60.16) |
| `netcup` (`external`) | `remote/servers/netcup/setup.yaml` | `base`, `nftables_docker_host` | Netcup server (external VPS, Docker) |

The roles under `ansible/roles/` are shared. Only `install_exporters` is Proxmox-local (`remote/servers/proxmox/roles/`).

### Proxmox (`servers:&proxmox`)

1. **`base`**, with extra origin `origin=Proxmox` for unattended-upgrades and extra package `dhcpdump`.
2. **`install_exporters`**:
   - `ipmitool` (only if `/sys/class/ipmi` exists)
   - `prometheus-node-exporter` + `-collectors`, `nvme-cli`, `smartmontools`
   - node-exporter listens on `<default IPv4>:9100`, restarted via handler
   - `prometheus-node-exporter-nvme.timer` disabled (broken with nvme-cli 2.8)
3. **`wazuh_agent`**, groups `hypervisors, linux-clients`.

The repo switch from enterprise to no-subscription is **not** managed. The old role `configure_apt` used `.list` files, which are
outdated for PVE 9 (deb822 `.sources`), so it was removed.

### External Proxmox (`servers:&proxmox_ext`)

1. **`base`**, with extra origin `origin=Proxmox`.
2. **`wazuh_agent`**, groups `hypervisors, linux-clients`.
3. **`wg_egress_filter`** on `wg-unifi`:
   - **Out:** only `10.0.60.15:8007` (PBS) and `10.0.60.16:1514` (Wazuh).
   - **In:** from `10.0.10.100`, `10.6.0.2`, `10.6.0.3` to 22/8006.
   - Everything else is logged (`WGEXT-DROP-OUT/IN`) and dropped. Wazuh rule 100320 (L12, Pushover) fires on drops.
   - **New agent enrollment (1515) through the tunnel** needs a temporary allow entry.

### ISPConfig (`servers:&ispconfig`)

The playbook runs `base` and the Wazuh agent (groups `linux-clients`; set `wazuh_agent_name` as a host var), then calls `k8s_cert_sync` once: name `ispconfig-mail`, context `hrz01`, API `https://192.168.7.40:6443`,
secret `network/ispconfig-mail-tls` (only `srv1` + `mail`, no wildcard; issued in main, pushed), token `isp-cert-reader-token` (`kubernetes/apps/hrz01/network/cert-reader`).

Links:
- `/etc/postfix/smtpd.{cert,key}`
- `/etc/ssl/private/pure-ftpd.pem` (only if pure-ftpd is installed)

Reload: `postfix reload`, `doveadm reload`. After the role, the playbook warns if Postfix/Dovecot do not use
`/etc/postfix/smtpd.cert`. The VM must reach the API VIP: either directly in `192.168.7.0/24`, or from the DMZ `192.168.78.0/24` through the OPNsense rule for exactly `:6443`.

Host vars (inventory):
- `ispconfig_cert_hostnames`: names the cert must cover.
- `ispconfig_cert_link`:
  - `true` links the services.
  - `false` restores `*.orig` (rollback).

### Wazuh manager (`servers:&wazuh`)

1. **`base`.**
2. **`wazuh_manager_rules`:** deploys only the listed files from the role
   (`files/rules/*.xml`, `files/decoders/*.xml`; today `wgext_rules.xml`). Hand-deployed rules on the manager stay untouched.
   - After copying it runs `wazuh-analysisd -t`. On error the previous files are restored and the manager is **not** restarted.
   - On success, the handler restarts `wazuh-manager`.
   - **ID ranges:**
     - 100100-199 UniFi
     - 100200-299 Windows tuning
     - 100300-399 Linux/Proxmox (`wgext_rules.xml`: 100320/100321)
     - 100400-499 manager
     - 100800-899 ISPConfig (`ispconfig_rules.xml` + `ispconfig_decoders.xml`: fail2ban bans via journald, panel logins, 100820 web scan tuning)
   - **Agent groups:** `wazuh_manager_groups` lists the groups whose shared `agent.conf` lives in `files/groups/<name>/`
     (created if missing, checked with `verify-agent-conf`). Other groups stay hand-managed on the manager.

### Netcup server (`external:&netcup`)

1. **`base`.**
2. **`nftables_docker_host`:** ports, Docker bridges and NAT subnets are set in the playbook. Bridges named `br-<id>` contain the
   Docker network ID: if a network is recreated, update the name, otherwise its containers lose internet access.

SSH is open in nftables. Limiting it to the home IP is the job of the netcup firewall (Server Control Panel), like the Robot
firewall at Hetzner. That firewall is stateful for TCP only: replies to outgoing UDP need their own incoming rules (source port 7844
for cloudflared, 123 for NTP).

fail2ban, Docker (`daemon.json`), the compose stacks and cloudflared are **not** managed.

## Shared Roles

### `base`

Debian/Ubuntu baseline.

- **Packages:** `base_packages` + `base_packages_extra`. APT installs no recommends/suggests.
- **unattended-upgrades:** distro default origins plus `base_unattended_origins_extra`, no automatic reboot.
- **Full `dist-upgrade`:** only with `-- --tags upgrade`, deliberately per host (`--limit`).
- **Time:** timezone `Europe/Berlin`, NTP on (not possible in LXC, ignored there). journald capped at `SystemMaxUse=500M`.
- **SSH:**
  - Drop-in `/etc/ssh/sshd_config.d/10-base.conf`:
    - root `prohibit-password`
    - no password / keyboard-interactive login
    - no X11
    - `MaxAuthTries 4`
  - The drop-in is validated with `sshd -t` on its own and again with the full config; sshd is only reloaded if both pass.
  - Ansible connects with a key, so key auth can't break.
- **`base_ssh_authorized_keys`:** `{user: [keys]}`, additive only (never removes keys).
- **Tested** in a Debian trixie systemd container: second run 0 changed, sshd values effective.


### `k8s_cert_sync`

Pulls a `kubernetes.io/tls` secret from a cluster onto a host and keeps it current. One role call = one certificate
(`include_role` several times for several certs).

- **Cluster side:** a read-only SA with `get` on exactly this secret, plus a token secret (`kubernetes.io/service-account-token`).
- **Controller side:** the token and CA are read at runtime with `kubectl --context <cluster>` (repo direnv) and written to the
  host with `no_log`. No copy in git or sops.
- **Host side:**
  - `/usr/local/sbin/k8s-cert-sync.sh`
  - `/etc/k8s-cert-sync/<name>/{config,token,ca.crt}`
  - units `k8s-cert-sync-<name>.{service,timer}` (every 6 h)
  - output in `/etc/ssl/k8s-cert-sync/<name>/`: `fullchain.pem`, `privkey.pem`, `combined.pem` (key + chain)
- **Safety checks before installing:**
  - cert and key match
  - at least 7 days of validity left
  - all `k8s_cert_sync_hostnames` covered

  On failure, nothing changes and an `ERROR` is logged.
- **Consumers:**
  - `k8s_cert_sync_links` with `{path, src, requires}`.
  - `k8s_cert_sync_link: true` backs up the originals once as `*.orig` and creates the symlinks; `false` restores them.
  - `k8s_cert_sync_reload_cmds` run on cert change (timer) and after link/rollback (role).
- **Variables:** see `ansible/roles/k8s_cert_sync/defaults/main.yaml`.
- **Logs:** `journalctl -t k8s-cert-sync-<name>`.
- **Token rotation:** delete the token secret in the cluster, Flux recreates it, then re-run the playbook.

### `wazuh_agent`

Installs, enrolls and pins the Wazuh agent on Debian/Ubuntu. The manager is the all-in-one LXC `10.0.60.16`. The agent
connects on TCP 1514 and enrolls on TCP 1515.

- **Version:** `wazuh_agent_version` (e.g. `4.14.11-1`), pinned with `dpkg` hold. The role asserts that it is **not newer than the
  manager**: it reads `wazuh-control info -v` over SSH from the controller (`wazuh_agent_manager_ssh`, default `root@10.0.60.16`).
  Raise the version after upgrading the manager. Existing agents are upgraded in place, their `ossec.conf` stays untouched.
- **Enrollment:** only if `/var/ossec/etc/client.keys` is empty.
  - The enrollment password (`/var/ossec/etc/authd.pass` on the manager) is read at runtime over SSH with `no_log`.
    There is no copy in git or sops.
  - The installer gets `WAZUH_MANAGER`, `WAZUH_AGENT_NAME`, `WAZUH_AGENT_GROUP` and `WAZUH_REGISTRATION_PASSWORD`.
  - The role then waits for `client.keys` and `status='connected'`, and finally removes the password file the installer leaves on the agent.
- **Name/groups** (`wazuh_agent_name`, default inventory `hostname`; `wazuh_agent_groups`) only apply at enrollment.
  - The groups must exist on the manager: `linux-clients`, `hypervisors`, `storage`, `network`, `firewalls`, `windows-clients`.
  - For existing agents the role compares them with `agent_groups -s` on the manager and only **warns** on a mismatch.
    It does not change the manager.
- **Repository:**
  - deb822 `wazuh.sources` with `signed_by` set to the Wazuh key URL.
  - A manually created `/etc/apt/sources.list.d/wazuh.list` is removed (conflicting `Signed-By`).
  - `gnupg` is installed first, because it is missing on minimal Debian/PBS.
- **Not covered:** agent-side `ossec.conf` tuning (shared config comes from the manager groups `agent.conf`), "agent silent" monitors,
  Wazuh rules.
- **Run against hosts with a manually installed agent:** run with `--check --diff` first. The role then switches the repo to deb822
  and, if the pinned version is newer, upgrades the agent.

### `wg_egress_filter`

nftables port filter plus drop logging, **only** on one WireGuard interface. Other interfaces, VMs and the PVE firewall
(iptables) are unaffected.

- **Ruleset:** `/etc/wireguard/<if>.nft` with its own table `inet <table>`, validated with `nft -c` before writing.
  - It is idempotent: declare, flush, define.
  - `PostUp = nft -f …` and `PostDown = nft delete table inet …` are added to `[Interface]` of `/etc/wireguard/<if>.conf`,
    with backup and **without diff output**, because the conf holds the private key.
- **Reload:** live via handler, only if the interface is up. **No tunnel restart**: a failed restart would cut the management path.
- **Allow lists:** `wg_egress_filter_out_allow` `{daddr, proto, dports}`, `wg_egress_filter_in_allow` `{saddrs, proto, dports}`.
  An empty out list is refused (it would block every new connection).
- **Rollback:** `nft delete table inet <table>`, remove the PostUp/PostDown lines (backup file next to the conf).
- **Tested** in a container: ruleset loaded, PostDown works, second run 0 changed, private key not in `--diff`.

### `nftables_docker_host`

Complete `/etc/nftables.conf` for a Docker host with `"iptables": false`: input filter (default drop), forwarding from the listed
bridges to the WAN interface, and masquerading of the container subnets.

- **SSH:** always open; `nftables_docker_host_ssh_saddrs` (inventory) optionally limits it to source addresses.
- **Safety:** validated with `nft -c`; the previous file is kept as a backup next to it.
- **Reload:** via handler, only on change. `flush ruleset` also removes the fail2ban chains, so fail2ban is restarted afterwards.
- **Rollback:** copy the backup back, `systemctl reload nftables && systemctl restart fail2ban`.
