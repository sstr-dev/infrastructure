# hrz01: Target Architecture

Status: **target picture** for the external site `hrz01` (one Hetzner host). Interim states and the migration path are tracked
outside this repo.

## Overview

```mermaid
flowchart LR
    internet["Internet clients"]

    subgraph hetzner["Site hrz01 (Hetzner host)"]
        subgraph edge["Edge"]
            opn["OPNsense<br/>single public service IP<br/>DNAT, outbound NAT, edge bans"]
        end

        subgraph lan["LAN vmbr1 192.168.7.0/24"]
            subgraph talos["Talos cluster hrz01<br/>3 control plane nodes, API VIP .40"]
                envoyExt["Envoy external .45<br/>public HTTP(S), TLS termination"]
                envoyInt["Envoy internal .46<br/>internal HTTP(S)"]
                ts["TeamSpeak<br/>Cilium L2 VIP"]
                eso["External Secrets"]
                agent["Prometheus agent"]
            end
        end

        subgraph dmz["DMZ vmbr4 192.168.78.0/24"]
            isp["ISPConfig VM .10<br/>web, mail, FTP"]
        end

        pve["Proxmox host<br/>own address, management only"]
    end

    subgraph home["Home site"]
        main["main cluster<br/>Vault, ingest gateway, Grafana, alerting"]
        pbs["PBS"]
        wazuh["Wazuh manager"]
        s3["S3 (Garage on NAS)"]
        mgmt["Management clients"]
    end

    internet -->|"80/443"| opn --> envoyExt
    envoyExt -->|"HTTP"| isp
    internet -->|"mail, FTP"| opn -->|"direct DNAT"| isp
    internet -->|"voice"| opn --> ts

    isp -.->|"only allowed flows, via OPNsense"| opn

    opn <==>|"site-to-site IPsec<br/>default deny, per-flow allows"| main
    eso -.->|"secrets via ingest"| main
    agent -.->|"remote_write via ingest"| main
    talos -.->|"volume backups"| s3
    isp -.->|"agent"| wazuh

    pve <==>|"WireGuard, egress-filtered"| home
    pve -.->|"VM backups"| pbs
    pve -.->|"agent"| wazuh
    mgmt -.->|"IPsec / WireGuard"| lan
    mgmt -.->|"IPsec, via OPNsense"| dmz
```

## Zones

| Zone | Contents | Trust |
|---|---|---|
| Internet | clients, mail senders, attackers | untrusted |
| Edge | OPNsense with the **single public service IP** | enforcement point for all public traffic |
| LAN `192.168.7.0/24` (vmbr1) | Talos nodes `.41-.43`, API VIP `.40`, Envoy `.45`/`.46`, service VIPs | internal, only reachable through the edge |
| DMZ `192.168.78.0/24` (vmbr4, own OPNsense interface) | ISPConfig VM `.10` (runs customer code) | semi-trusted: may only open explicitly allowed flows |
| Transit `192.168.77.0/30` (vmbr2) | Proxmox host ↔ OPNsense | point-to-point |
| Host | Proxmox host with its own provider address | management only, not a service endpoint; publicly only TCP 80 for ACME HTTP-01 (listener only during validation), management ports only from the management sources |
| Home | main cluster, Vault, PBS, Wazuh, S3, management clients | trusted, reached only via IPsec or the host WireGuard |

## Flows

| Flow | Path | Notes |
|---|---|---|
| Public web | Internet → OPNsense DNAT → Envoy external → backend (cluster app, or ISPConfig across the DMZ boundary) | TLS ends at Envoy; client IP kept (`externalTrafficPolicy: Local`) |
| Mail, FTP | Internet → OPNsense DNAT → ISPConfig VM (DMZ) | not proxied, real client IP |
| DMZ → LAN/home | ISPConfig VM → OPNsense → only: Kubernetes API `.40:6443` (cert read), Wazuh, DNS/NTP | everything else denied, including Talos API and the IPsec tunnel |
| Voice (TeamSpeak) | Internet → OPNsense DNAT → Cilium L2 VIP | UDP + TCP, real client IP |
| Egress | LAN/DMZ → OPNsense outbound NAT → single public IP | outbound TCP 25 only from the ISPConfig VM |
| Secrets | hrz01 External Secrets → IPsec → main ingest gateway → Vault | pull model, nothing secret in hrz01 Git |
| Certificates | cert-manager in hrz01 (DNS-01); selected certs pushed from main | hosts outside the cluster read a **dedicated** cert (only their own hostnames, no wildcard) via a read-only service account |
| Metrics | Prometheus agent → IPsec → main ingest gateway | Grafana and alert rules only in main |
| Security events | Wazuh agents (host, OPNsense, ISPConfig) → Wazuh manager at home | host via its WireGuard, others via IPsec/WireGuard |
| Backups | VMs → PBS at home (host WireGuard); cluster volumes → S3 at home (IPsec) | writers can add backups but not delete them |
| Management | management clients → IPsec (LAN, Kubernetes API, ISPConfig panel/SSH); → host WireGuard (Proxmox) | no management port is public |

## Architecture Decisions

1. **One public service IP on the OPNsense.** Every public service sits behind it; VMs and nodes have no public NIC.
   One place for filtering, NAT and bans, and symmetric routing.
2. **Public HTTP(S) terminates at Envoy external.** Routes and certificates live in Git (cert-manager DNS-01). Backends,
   including ISPConfig, receive plain HTTP with `X-Forwarded-For`/`-Proto`.
3. **Mail and FTP bypass Envoy.** Spam filtering, rate limiting and bans need the real client IP; FTP has no proxy protocol.
4. **Bans happen at the edge, pulled by the edge.** Backends publish a list of offending IPs; the OPNsense fetches it
   into a block alias. A local ban cannot work behind a reverse proxy, and backends hold no firewall credentials.
5. **Customer code runs in a VM in a DMZ.** It must not share a kernel with the host that runs the cluster nodes (VM, not
   container), and it must not share a network segment with the cluster (DMZ, not LAN). A compromised site then cannot reach
   the Talos or Kubernetes APIs, other services or the IPsec tunnel home.
6. **Home is the control center.** Secrets (Vault), dashboards and alerting, security monitoring and backups live at home;
   hrz01 runs workloads and agents.
7. **Two independent paths home.** The OPNsense carries site-to-site IPsec for the LAN. The Proxmox host has its own
   WireGuard tunnel with an egress filter (only backup and Wazuh ports), so the host stays manageable when the OPNsense
   or IPsec is down.
8. **Default deny between the sites.** Each hrz01 → home flow needs explicit allows on both sides, **per source IP**, never for
   a whole hrz01 subnet. The host's WireGuard egress filter is only a tripwire (root on the host can remove it); the boundary
   is the home firewall.
9. **Least privilege for credentials that live at hrz01.** Everything stored at hrz01 can leak if the site is compromised:
   - Vault access only to `kv/hrz01/*`.
   - Hosts get certificates only for their own hostnames, never a wildcard.
   - Backup credentials can write but not delete or prune; retention runs on the backup server. Where the backend cannot
     enforce that (S3 without versioning, backup tools that prune themselves), a copy made from the home side, out of hrz01's
     reach, protects against deletion.
   - No host at hrz01 holds credentials that can change the edge firewall.
10. **Edge bans cannot lock out the platform.** Pass rules for the IPsec peer and the management networks come **before** the
    block alias, and bans expire automatically. A compromised backend can only influence the content of its own ban list.
11. **Outbound mail only from the mail server.** The OPNsense allows outbound TCP 25 only from the ISPConfig VM, so a
    compromised pod or site cannot burn the shared IP's reputation. Postfix rate-limits mail sent from PHP per site.

## Non-Goals

- No mail or FTP through Envoy or the PROXY protocol.
- No public IP on VMs or cluster nodes.
- No customer-facing VM in the cluster LAN.
- No direct outbound mail from the cluster (it would share and damage the mail IP's reputation).
- No Wazuh active response (it would ban locally behind the proxy).
- No public management ports (Proxmox, OPNsense GUI, ISPConfig panel, Kubernetes API).

## Related

- [`ispconfig-integration.md`](../platform/ispconfig-integration.md): ISPConfig behind Envoy (real client IP, fail2ban at the edge, VM).
- [`host-configuration-ansible.md`](../operations/host-configuration-ansible.md): host roles (`base`, `wazuh_agent`,
  `wg_egress_filter`, `k8s_cert_sync`).
- [`network-high-level-pattern.md`](./network-high-level-pattern.md): network pattern of the home clusters.

## Accepted Risk

OPNsense, cluster and ISPConfig share **one** Hetzner host. A VM escape or a host compromise affects everything at the site.
Only a second host would remove this; at this size it is accepted, provided the host is hardened (no public management ports,
`base` role, updates) and monitored by Wazuh.

