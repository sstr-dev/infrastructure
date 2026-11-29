# Talos

This directory contains the Talos base configuration for all clusters in this repository. Each cluster has its own subdirectory, for example `main`, `registry`, or `test`.

## Structure

Each cluster directory under `talos/<cluster>/` usually contains:

- `schematic.yaml`: definition for Talos Image Factory and the required system extensions.
- `machineconfig.yaml.j2`: shared base template for the cluster.
- `nodes/*.yaml.j2`: node-specific patches for hostname, IPs, disk layout, and roles.
- `talosconfig`: generated Talos client configuration used to access the cluster (gitignored).
- `maintenance-endpoints.yaml` (optional): node → reachable address, only for clusters behind port forwards (see below).
- `.private/` (gitignored): local sensitive artifacts such as `talos-secrets.yaml` and the ISO. Never outside of it.

The final MachineConfig is not stored permanently. It is rendered on demand from `machineconfig.yaml.j2` and `nodes/*.yaml.j2`. Rendering is handled by [`scripts/render-machine-config.sh`](../scripts/render-machine-config.sh).

## Configuration model

The configuration is split into two layers:

1. `machineconfig.yaml.j2` contains the shared cluster values such as CA certificates, tokens, SANs, registry mirrors, kernel modules, and Kubernetes settings.
2. `nodes/<node>.yaml.j2` contains only the node-specific differences, for example `machine.type`, hostname, static IP, interface, and volumes.

When applying configuration, the base template is rendered with Vault values first and then merged with the node patch.

## New cluster

For a new cluster, create a new directory at `talos/<cluster>/`. At a minimum, it should contain:

- `schematic.yaml`
- `machineconfig.yaml.j2`
- `nodes/<node>.yaml.j2`

Recommended workflow:

1. Create the cluster directory, for example `talos/test/`.
2. Create `schematic.yaml` for the required extensions.
3. Derive `machineconfig.yaml.j2` from an existing cluster and adjust cluster name, endpoint, SANs, and Vault paths.
4. Create one file in `nodes/` for every control plane and worker node.
5. Generate the secrets, store them in Vault and create `talosconfig`: `task talos:init cluster=<cluster>` (see below).
6. Install the nodes with the rendered MachineConfigs and then bootstrap Kubernetes.

```mermaid
flowchart TD
    A[Prepare talos/<cluster>] --> D[Create schematic.yaml, machineconfig.yaml.j2 and nodes/*.yaml.j2]
    D --> B[task talos:init cluster=<cluster>: secrets in .private + Vault, talosconfig]
    B --> C[Install nodes from the ISO]
    C --> E
    E{Bootstrap}
    E -->|Scripted| F[task talos:bootstrap cluster=<cluster>]
    F --> J[task talos:apps cluster=<cluster>]
    E -->|Manual| K[task talos:apply-node or task talos:apply-cluster]
    K --> L[talosctl bootstrap]
    L --> M[task talos:kubeconfig cluster=<cluster>]
    M --> J
```

## Secrets and talosconfig: `task talos:init`

```bash
task talos:init cluster=<cluster>                     # secrets + Vault + talosconfig
task talos:init cluster=<cluster> version=v1.14.4     # additionally download the ISO to talos/<cluster>/.private/
task talos:init cluster=<cluster> force=1             # recreate talosconfig (new client certificate)
```

[`scripts/talos-init-cluster.sh`](../scripts/talos-init-cluster.sh) is idempotent and reads the Vault path and the cluster
endpoint from `machineconfig.yaml.j2`:

| Starting point | Behavior |
|---|---|
| `talos/<cluster>/talos-secrets.yaml` (old location) | moved to `.private/`, never regenerated |
| `.private/talos-secrets.yaml` + Vault | compared, **abort on mismatch** (nothing is overwritten) |
| only local | written to Vault after `gum confirm` |
| only Vault | bundle is rebuilt from Vault into `.private/` (e.g. on a second workstation) |
| neither | `talosctl gen secrets`, then written to Vault after confirmation |
| `talosconfig` exists | kept (unless `force=1`) |

Endpoints/nodes in `talosconfig` are always set from the repo: `nodes` = all `nodes/*.yaml.j2`, `endpoints` = the
control plane nodes (mapped through `maintenance-endpoints.yaml` if present). Requirements: mikefarah `yq` (go-yq), valid Vault login.

## Clusters behind port forwards (e.g. `hrz01`)

If the nodes are not directly reachable from the workstation (only through port forwards on a firewall), `endpoints`
and `nodes` differ:

- `endpoints` = the forwarded addresses (e.g. `10.6.1.3:50001`), `nodes` = node names that resolve **inside** the cluster
  (apid on the endpoint node proxies to them).
- Bootstrap and kubeconfig use `nodes[0]`, not `endpoints[0]`.
- `--insecure` (maintenance mode) talks directly to `--nodes` without the endpoint proxy → `maintenance-endpoints.yaml`
  maps node → forwarded address, used by `talos:bootstrap` and `talos:apply-node`.
- certSANs must include the forwarded address; `controlPlane.endpoint` via split DNS (workstation → forward, cluster → VIP).

## Example: cluster `test` (manual, without `task talos:init`)

### 1. Generate Talos secrets and configuration

> ⚠ Never use `--output-dir` into the repository: `controlplane.yaml`/`worker.yaml` contain **all secrets in plaintext**.
> Generate only the talosconfig and keep the secrets bundle in `.private/`.

```bash
install -d -m 700 talos/test/.private
talosctl gen secrets -o talos/test/.private/talos-secrets.yaml
talosctl gen config test https://k8s.test.internal:6443 --with-secrets talos/test/.private/talos-secrets.yaml \
  --output-types talosconfig -o talos/test/talosconfig
```

### 2. Convert secrets to JSON for Vault

This command outputs the JSON payload that can be stored as a secret in Vault.

```bash
yq -o=json '{
  "CLUSTER_ID": .cluster.id,
  "CLUSTER_SECRET": .cluster.secret,
  "CLUSTER_TOKEN": .secrets.bootstraptoken,
  "CLUSTER_SECRETBOXENCRYPTIONSECRET": .secrets.secretboxencryptionsecret,
  "MACHINE_TOKEN": .trustdinfo.token,
  "CLUSTER_ETCD_CA_CRT": .certs.etcd.crt,
  "CLUSTER_ETCD_CA_KEY": .certs.etcd.key,
  "CLUSTER_CA_CRT": .certs.k8s.crt,
  "CLUSTER_CA_KEY": .certs.k8s.key,
  "CLUSTER_AGGREGATORCA_CRT": .certs.k8saggregator.crt,
  "CLUSTER_AGGREGATORCA_KEY": .certs.k8saggregator.key,
  "CLUSTER_SERVICEACCOUNT_KEY": .certs.k8sserviceaccount.key,
  "MACHINE_CA_CRT": .certs.os.crt,
  "MACHINE_CA_KEY": .certs.os.key
}' talos/test/.private/talos-secrets.yaml > talos/test/.private/talos-test.json
vault kv put Kubernetes/talos-test @talos/test/.private/talos-test.json
```

For the `test` cluster, these values must be written to `vault://Kubernetes/talos-test`, because [`machineconfig.yaml.j2`](test/machineconfig.yaml.j2) points to that path.

### 3. Set endpoint and node in `talosconfig`

```bash
talosctl --talosconfig talos/test/talosconfig config endpoint cp01.k8s.test.internal
talosctl --talosconfig talos/test/talosconfig config node cp01.k8s.test.internal
```

If the cluster has multiple nodes, you can set multiple values here. The first **node** is later used for bootstrapping
and for fetching the kubeconfig (identical to the first endpoint as long as there are no port forwards).

### 4. Maintain cluster-specific files

Before bootstrapping, these files should exist in the cluster directory:

- `talos/test/schematic.yaml`
- `talos/test/machineconfig.yaml.j2`
- `talos/test/nodes/cp01.k8s.test.internal.yaml.j2`
- additional `nodes/*.yaml.j2` files for other control planes or workers

`controlplane.yaml` and `worker.yaml` from `talosctl gen config` are not used in this repository (do not generate them,
see above; they are also gitignored as a safety net).

The relevant files are:

- `.private/talos-secrets.yaml` for the Vault import (can be deleted after the import; `task talos:init` rebuilds it from Vault when needed)
- `talosconfig` for cluster access
- `schematic.yaml`
- `machineconfig.yaml.j2`
- `nodes/*.yaml.j2`
- optional `maintenance-endpoints.yaml`

`talosconfig` is still needed for `talosctl` and the existing tasks.

## Bootstrapping a new cluster

Once the nodes are installed with the correct Talos image and reachable on the network, you can bootstrap the cluster in one of these ways:

### 1. Bootstrap with the script

```bash
task talos:bootstrap cluster=test
```

This task:

- renders the final MachineConfig for each node,
- tries `apply-config` securely first,
- automatically falls back to `--insecure` for nodes still in maintenance mode,
- bootstraps Kubernetes on the first control plane endpoint,
- fetches `kubeconfig` into `kubernetes/clusters/<cluster>/`

### 2. Alternatively, apply individual nodes

```bash
task talos:apply-node cluster=test node=cp01.k8s.test.internal
task talos:apply-cluster cluster=test
```

### 3. Bootstrap Kubernetes manually

If you want to bootstrap without the script:

```bash
talosctl --talosconfig talos/test/talosconfig --nodes cp01.k8s.test.internal bootstrap
```

#### 3.1 Fetch kubeconfig

If you bootstrap manually without the script, fetch kubeconfig afterwards:

```bash
task talos:kubeconfig cluster=test
```

With the bootstrap script, this step is handled automatically by:

```bash
task talos:bootstrap cluster=test
```

### 4. Deploy initial cluster apps

```bash
task talos:apps cluster=test
```

## Reset and rebuild

To reset a single node:

```bash
talosctl --talosconfig talos/test/talosconfig -n 10.0.60.201 reset --graceful=false
```

Or via the existing tasks:

```bash
task talos:reset-node cluster=test node=cp01.k8s.test.internal
task talos:reset-cluster cluster=test
```

## Notes

- `schematic.yaml` describes the Talos image, not the node configuration.
- `machineconfig.yaml.j2` contains only shared defaults and Vault references.
- Everything node-specific belongs in `nodes/*.yaml.j2`.
