# ISPConfig Integration (hrz01)

How the ISPConfig server fits into the [hrz01 target architecture](../architecture/hrz01-target-architecture.md): web
traffic through Envoy, mail and FTP directly, bans at the OPNsense.

## Traffic

```mermaid
flowchart LR
    client["Internet clients"]
    mgmt["Management clients"]

    subgraph opn["OPNsense"]
        wan["WAN<br/>single public IP"]
        pass["Pass rules<br/>IPsec peer, management"]
        block["Block rule<br/>URL-table alias f2b_block"]
        nat["DNAT + outbound NAT"]
    end

    subgraph talos["hrz01 cluster"]
        envoy["Envoy external .45<br/>TLS termination"]
        api["Kubernetes API .40"]
    end

    subgraph isp["ISPConfig VM 192.168.78.10 (DMZ)"]
        web["Web server :80<br/>real-IP module"]
        mail["Postfix / Dovecot"]
        ftp["pure-ftpd FTPS"]
        panel["Panel / SSH"]
        f2b["fail2ban"]
        sync["k8s_cert_sync"]
    end

    client --> wan --> pass --> block --> nat
    nat -->|"80/443"| envoy -->|"HTTP + X-Forwarded-For/-Proto"| web
    nat -->|"25 465 587 993 995"| mail
    nat -->|"21 + passive range"| ftp
    mgmt -->|"IPsec"| panel
    mail -->|"outbound (PTR/SPF)"| nat
    sync -.->|"read own cert<br/>DMZ → LAN rule"| api
    block -.->|"fetch ban list (pull)"| f2b
```

| Traffic | Path | Client IP seen by ISPConfig |
|---|---|---|
| HTTP/HTTPS (sites, webmail) | DNAT → Envoy (TLS) → HTTP to `:80` | via `X-Forwarded-For` |
| Mail | DNAT → VM | real source IP |
| FTP, SFTP | DNAT → VM | real source IP |
| Panel, SSH | management clients only | real source IP |
| Outbound mail | outbound NAT → public IP (TCP 25 allowed only for this VM) | — |
| VM → LAN/home | only Kubernetes API `:6443` (cert read), Wazuh, DNS/NTP | — (everything else denied) |

## Web Server

The web server (Apache or nginx, not decided yet) takes the client IP from `X-Forwarded-For`:

| | Apache | nginx |
|---|---|---|
| Module | `mod_remoteip` | `ngx_http_realip_module` |
| Header | `RemoteIPHeader X-Forwarded-For` | `real_ip_header X-Forwarded-For;` |
| Trusted proxies | `RemoteIPInternalProxy <Envoy IPs>` | `set_real_ip_from <Envoy IP>;` (one line each) |

- Trust **exactly** the addresses Envoy connects from. A wider range lets any client spoof `X-Forwarded-For` and evade bans.
- `X-Forwarded-Proto: https` must reach PHP, otherwise apps such as WordPress loop on redirects.
- Per-site Let's Encrypt in ISPConfig is off; cert-manager issues the site certs.
- Mail/FTP certs come from the cluster via the `k8s_cert_sync` role. The VM gets a **dedicated certificate** with only its
  server and mail hostnames, not the domain wildcard: a compromised VM must not hold the key for every site of the domain
  (see [`host-configuration-ansible.md`](../operations/host-configuration-ansible.md)).

## fail2ban

```mermaid
sequenceDiagram
    participant A as Attacker
    participant O as OPNsense
    participant E as Envoy
    participant I as ISPConfig VM
    participant F as fail2ban

    A->>O: repeated login attempts (HTTP or mail)
    O->>E: HTTP (source = attacker)
    E->>I: HTTP (source = Envoy, XFF = attacker)
    O->>I: mail/FTP (source = attacker)
    I->>F: auth failures in logs (real IP via real-IP module)
    F->>F: write attacker IP to the published ban list
    O->>F: periodic fetch of the ban list (URL-table alias)
    A-xO: further packets dropped before Envoy and ISPConfig
```

- **Pull model:** one fail2ban action for all jails writes banned IPs to a plain list that the VM serves internally (DMZ,
  reachable only from the OPNsense). The OPNsense fetches it into the URL-table alias `f2b_block`, blocked by a rule near the
  top of WAN. The VM holds **no** OPNsense credentials (an API privilege for aliases would cover all aliases, including those
  used by pass rules).
- **Abuse-safe:** a compromised VM can only change the content of its ban list. Pass rules for the IPsec peer and the
  management networks come **before** the block rule, so they cannot be banned. Entries expire with the fail2ban `bantime`.
- **Latency:** the edge ban takes effect at the next fetch. Mail/FTP/SSH are covered immediately by the local ban, HTTP by the
  Envoy rate limits.
- **Local nftables ban** as a fallback for mail/FTP/SSH jails (those packets come from the client directly). For HTTP jails
  a local ban is useless; without the real-IP module it would even ban Envoy and take every site offline.
- **`ignoreip`:** management networks, Envoy source IPs.
- **Outbound mail:** Postfix rate-limits mail submitted from PHP per site, so a hacked site cannot send bulk spam.
- **Extra layer:** Envoy local rate limits on login paths (`/wp-login.php`, `/xmlrpc.php`, webmail).
- **Visibility:** the Wazuh agent reads the auth and fail2ban logs. No Wazuh active response.

## VM

- VM rather than LXC container: customer code must not share the kernel with the host that runs the cluster nodes, and
  quotas and fail2ban/nftables need their own kernel.
- **In the DMZ, not the cluster LAN:** own bridge/VLAN with its own OPNsense interface. A hacked site cannot reach the Talos
  or Kubernetes APIs, Envoy, other services or the IPsec tunnel home; only the flows in the table above are allowed.
- Debian 13, virtio, `qemu-guest-agent` (filesystem freeze for PBS backups).
- Second disk for `/var/vmail` and `/var/www`.
- **One NIC only:** DMZ bridge `vmbr4`, `192.168.78.10/24`, gateway and DNS `192.168.78.1` (OPNsense DMZ interface).
- Configured with Ansible: `base`, `wazuh_agent`, `k8s_cert_sync` (`task ansible:setup:ispconfig:config`).
