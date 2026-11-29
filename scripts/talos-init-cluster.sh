#!/usr/bin/env bash
set -Eeuo pipefail

# Description:
#   Prepares the Talos secrets + talosconfig for a cluster (talos/<cluster>/), idempotent.
#   Sensitive artifacts only in talos/<cluster>/.private/ (gitignored via ".private").
#
#   Secrets (source of truth = Vault path from machineconfig.yaml.j2, e.g. vault://Kubernetes/talos-<cluster>):
#     - .private/talos-secrets.yaml exists  -> use it; must match Vault (if present), otherwise abort.
#                                             Missing in Vault -> write after confirmation.
#     - only Vault has them                 -> rebuild the bundle from Vault into .private/ (e.g. on a second PC).
#     - neither                             -> talosctl gen secrets, write to Vault after confirmation.
#   talosconfig: created only if missing (--force-talosconfig recreates it, e.g. new client cert).
#   Endpoints/nodes: always set from the repo:
#     nodes     = all nodes/*.yaml.j2
#     endpoints = controlplane nodes, mapped via maintenance-endpoints.yaml if present (port forwards, hrz01).
#   --iso <version>: download the Image Factory ISO to .private/ (if not present yet).
#
# Usage:
#   scripts/talos-init-cluster.sh <cluster> [--iso v1.14.4] [--force-talosconfig]
#   task talos:init cluster=<cluster> [version=v1.14.4]

source "$(dirname "${0}")/lib/common.sh"

ROOT_DIR="$(git rev-parse --show-toplevel)"
readonly ROOT_DIR
readonly CLUSTER="${1:?missing cluster argument}"
shift
ISO_VERSION=""
FORCE_TALOSCONFIG=false
while [[ $# -gt 0 ]]; do
    case "$1" in
        --iso) ISO_VERSION="${2:?--iso needs a version}"; shift 2 ;;
        --force-talosconfig) FORCE_TALOSCONFIG=true; shift ;;
        *) log error "Unknown argument" "arg=$1" ;;
    esac
done

readonly TALOS_DIR="${ROOT_DIR}/talos/${CLUSTER}"
readonly PRIVATE_DIR="${TALOS_DIR}/.private"
readonly SECRETS_FILE="${PRIVATE_DIR}/talos-secrets.yaml"
readonly TALOSCONFIG_FILE="${TALOS_DIR}/talosconfig"
readonly MACHINECONFIG_FILE="${TALOS_DIR}/machineconfig.yaml.j2"
readonly NODES_DIR="${TALOS_DIR}/nodes"
readonly MAINT_FILE="${TALOS_DIR}/maintenance-endpoints.yaml"

# Vault field <-> secrets bundle path (same mapping as talos/README.md)
readonly FIELD_MAP='{
  "CLUSTER_ID": ".cluster.id", "CLUSTER_SECRET": ".cluster.secret",
  "CLUSTER_TOKEN": ".secrets.bootstraptoken", "CLUSTER_SECRETBOXENCRYPTIONSECRET": ".secrets.secretboxencryptionsecret",
  "MACHINE_TOKEN": ".trustdinfo.token",
  "CLUSTER_ETCD_CA_CRT": ".certs.etcd.crt", "CLUSTER_ETCD_CA_KEY": ".certs.etcd.key",
  "CLUSTER_CA_CRT": ".certs.k8s.crt", "CLUSTER_CA_KEY": ".certs.k8s.key",
  "CLUSTER_AGGREGATORCA_CRT": ".certs.k8saggregator.crt", "CLUSTER_AGGREGATORCA_KEY": ".certs.k8saggregator.key",
  "CLUSTER_SERVICEACCOUNT_KEY": ".certs.k8sserviceaccount.key",
  "MACHINE_CA_CRT": ".certs.os.crt", "MACHINE_CA_KEY": ".certs.os.key"
}'

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "${TMP_DIR}"' EXIT

function preflight() {
    check_cli gum jq minijinja-cli talosctl vault yq
    [[ -f "${MACHINECONFIG_FILE}" ]] || log error "Machine config template not found" "file=${MACHINECONFIG_FILE}"
    compgen -G "${NODES_DIR}/*.yaml.j2" >/dev/null || log error "No node templates found" "dir=${NODES_DIR}"
    yq --version 2>/dev/null | grep -q mikefarah || log error "yq must be mikefarah/yq (go-yq)"
    vault token lookup >/dev/null 2>&1 || log error "No valid Vault login (task vault:ensure)"
    install -d -m 700 "${PRIVATE_DIR}"
}

# Vault path + cluster endpoint from the template (rendered as controlplane, without vault:inject)
function read_template() {
    minijinja-cli --define "machinetype=controlplane" "${MACHINECONFIG_FILE}" > "${TMP_DIR}/base.yaml"
    VAULT_PATH="$(grep -oP 'vault://\K[^#"]+(?=#)' "${TMP_DIR}/base.yaml" | sort -u)"
    [[ $(wc -l <<<"${VAULT_PATH}") -eq 1 && -n "${VAULT_PATH}" ]] || log error "Expected exactly one Vault path in the template" "found=${VAULT_PATH//$'\n'/,}"
    CLUSTER_ENDPOINT="$(yq 'select(documentIndex == 0) | .cluster.controlPlane.endpoint' "${TMP_DIR}/base.yaml")"
    [[ -n "${CLUSTER_ENDPOINT}" && "${CLUSTER_ENDPOINT}" != "null" ]] || log error "cluster.controlPlane.endpoint missing in the template"
    log info "Template read" "vault=${VAULT_PATH}" "endpoint=${CLUSTER_ENDPOINT}"
}

# 0 = exists (JSON in $1), 1 = does not exist, error otherwise (e.g. no permission)
function vault_get() {
    local out
    if out="$(vault kv get -format=json "${VAULT_PATH}" 2>&1)"; then
        jq '.data.data' <<<"${out}" > "$1"
        return 0
    fi
    [[ "${out}" == *"No value found"* ]] && return 1
    log error "Vault read failed" "path=${VAULT_PATH}" "error=${out}"
}

function bundle_to_json() { yq -o=json "$(jq -r 'to_entries | map("\"\(.key)\": \(.value)") | join(", ") | "{" + . + "}"' <<<"${FIELD_MAP}")" "$1"; }

function json_to_bundle() {
    local expr
    expr="$(jq -r --arg f "$1" 'to_entries | map("\(.value) = load(\"" + $f + "\").\(.key)") | join(" | ")' <<<"${FIELD_MAP}")"
    yq -n "${expr}"
}

function vault_put() {
    gum confirm --default=false "Write Talos secrets for '${CLUSTER}' to Vault (${VAULT_PATH})?" \
        || log error "Aborted: secrets not written to Vault" "cluster=${CLUSTER}"
    bundle_to_json "${SECRETS_FILE}" > "${TMP_DIR}/put.json"
    vault kv put "${VAULT_PATH}" "@${TMP_DIR}/put.json" >/dev/null
    log info "Secrets written to Vault" "path=${VAULT_PATH}"
}

function ensure_secrets() {
    local in_vault=false legacy="${TALOS_DIR}/talos-secrets.yaml"
    # old location (README/manual: talos/<cluster>/talos-secrets.yaml) -> take it over into .private, never regenerate
    if [[ -f "${legacy}" ]]; then
        [[ -f "${SECRETS_FILE}" ]] && log error "Secrets bundle exists twice - clean up manually" "old=${legacy}" "new=${SECRETS_FILE}"
        mv "${legacy}" "${SECRETS_FILE}" && chmod 600 "${SECRETS_FILE}"
        log warn "Moved existing secrets bundle into .private" "from=${legacy}" "to=${SECRETS_FILE}"
    fi
    vault_get "${TMP_DIR}/vault.json" && in_vault=true

    if [[ -f "${SECRETS_FILE}" ]]; then
        log info "Using existing secrets bundle" "file=${SECRETS_FILE}"
        if ${in_vault}; then
            bundle_to_json "${SECRETS_FILE}" > "${TMP_DIR}/local.json"
            if ! jq -e --slurpfile v "${TMP_DIR}/vault.json" '. == $v[0]' "${TMP_DIR}/local.json" >/dev/null; then
                log error "Local bundle and Vault differ - NOT overwriting anything. Check manually" \
                    "file=${SECRETS_FILE}" "vault=${VAULT_PATH}"
            fi
            log info "Local bundle matches Vault"
        else
            log warn "Secrets missing in Vault" "path=${VAULT_PATH}"
            vault_put
        fi
    elif ${in_vault}; then
        log info "Rebuilding secrets bundle from Vault" "path=${VAULT_PATH}"
        json_to_bundle "${TMP_DIR}/vault.json" > "${SECRETS_FILE}"
        chmod 600 "${SECRETS_FILE}"
    else
        log info "No secrets present - generating new ones" "cluster=${CLUSTER}"
        talosctl gen secrets -o "${SECRETS_FILE}" >/dev/null
        chmod 600 "${SECRETS_FILE}"
        vault_put
    fi
}

function ensure_talosconfig() {
    if [[ -f "${TALOSCONFIG_FILE}" ]] && ! ${FORCE_TALOSCONFIG}; then
        log info "talosconfig exists, keeping it (--force-talosconfig to recreate)" "file=${TALOSCONFIG_FILE}"
        return
    fi
    rm -f "${TALOSCONFIG_FILE}"
    talosctl gen config "${CLUSTER}" "${CLUSTER_ENDPOINT}" --with-secrets "${SECRETS_FILE}" \
        --output-types talosconfig -o "${TALOSCONFIG_FILE}" >/dev/null
    chmod 600 "${TALOSCONFIG_FILE}"
    log info "talosconfig created" "file=${TALOSCONFIG_FILE}"
}

function set_endpoints_nodes() {
    local f node nodes=() endpoints=() target
    for f in "${NODES_DIR}"/*.yaml.j2; do
        node="$(basename "${f}" .yaml.j2)"
        nodes+=("${node}")
        [[ "$(yq 'select(documentIndex == 0) | .machine.type' "${f}")" == "controlplane" ]] || continue
        target=""
        [[ -f "${MAINT_FILE}" ]] && target="$(yq ".[\"${node}\"] // \"\"" "${MAINT_FILE}")"
        endpoints+=("${target:-${node}}")
    done
    [[ ${#endpoints[@]} -gt 0 ]] || log error "No controlplane node found in ${NODES_DIR}"
    talosctl --talosconfig "${TALOSCONFIG_FILE}" config endpoint "${endpoints[@]}"
    talosctl --talosconfig "${TALOSCONFIG_FILE}" config node "${nodes[@]}"
    log info "talosconfig endpoints/nodes set" "endpoints=${endpoints[*]}" "nodes=${nodes[*]}"
}

function ensure_iso() {
    [[ -n "${ISO_VERSION}" ]] || return 0
    local iso="${PRIVATE_DIR}/talos-${CLUSTER}-${ISO_VERSION}.iso" url
    if [[ -f "${iso}" ]]; then
        log info "ISO exists" "file=${iso}"
        return
    fi
    url="$(task --silent talos:generate-iso-url cluster="${CLUSTER}" version="${ISO_VERSION}")"
    curl -fL --progress-bar -o "${iso}.part" "${url}" && mv "${iso}.part" "${iso}"
    log info "ISO downloaded" "file=${iso}" "url=${url}"
}

function main() {
    preflight
    read_template
    ensure_secrets
    ensure_talosconfig
    set_endpoints_nodes
    ensure_iso
    if git -C "${ROOT_DIR}" status --porcelain --ignored=no -- "talos/${CLUSTER}" | grep -E 'secrets|controlplane\.yaml|worker\.yaml|\.iso|\.private' >/dev/null; then
        log error "Sensitive file visible in git status - check .gitignore!" "dir=talos/${CLUSTER}"
    fi
    log info "Done" "cluster=${CLUSTER}"
}

main "$@"
