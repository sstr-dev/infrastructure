#!/usr/bin/env bash
set -Eeuo pipefail

source "$(dirname "${0}")/lib/common.sh"

export LOG_LEVEL="debug"
export ROOT_DIR="$(git rev-parse --show-toplevel)"

# Talos requires the nodes to be 'Ready=False' before applying resources
function wait_for_nodes() {
    log debug "Waiting for nodes to be available"

    # Skip waiting if all nodes are 'Ready=True'
    if kubectl --context ${cluster}  wait nodes --for=condition=Ready=True --all --timeout=10s &>/dev/null; then
        log info "Nodes are available and ready, skipping wait for nodes"
        return
    fi

    # Wait for all nodes to be 'Ready=False'
    until kubectl --context ${cluster} wait nodes --for=condition=Ready=False --all --timeout=10s &>/dev/null; do
        log info "Nodes are not available, waiting for nodes to be available. Retrying in 10 seconds..."
        sleep 10
    done
}

# CRDs to be applied before the helmfile charts are installed
function apply_crds() {
    log debug "Applying CRDs"

    local -r crds=(
        # renovate: datasource=github-releases depName=kubernetes-sigs/gateway-api
        # https://github.com/kubernetes-sigs/gateway-api/releases/download/v1.7.0/experimental-install.yaml
        # renovate: datasource=github-releases depName=prometheus-operator/prometheus-operator
        https://github.com/prometheus-operator/prometheus-operator/releases/download/v0.95.2/stripped-down-crds.yaml
        # renovate: datasource=github-releases depName=kubernetes-sigs/external-dns
        # https://raw.githubusercontent.com/kubernetes-sigs/external-dns/refs/tags/v0.24.0/docs/sources/crd/crd-manifest.yaml
    )

    for crd in "${crds[@]}"; do
        if kubectl --context ${cluster} diff --filename "${crd}" &>/dev/null; then
            log info "CRDs are up-to-date" "crd=${crd}"
            continue
        fi
        # kubectl --context ${cluster} apply --server-side --filename "${crd}" --force-conflicts
        if kubectl --context ${cluster} apply --server-side --filename "${crd}" &>/dev/null; then
            log info "CRDs applied" "crd=${crd}"
        else
            log error "Failed to apply CRDs" "crd=${crd}"
        fi
    done
}

function apply_secrets() {

    local -r cluster_secrets=(
        vault-cluster-creds.sops.yaml
    )
    # SOPS age key for Flux (Secret sops-age in flux-system):
    # cluster-specific bootstrap/<cluster>/age-key.sops.yaml wins. Without it, fall back to the GENERIC key
    # (shared by all clusters, can decrypt every secret in the repo) only after explicit confirmation.
    local -r cluster_age_secret="${ROOT_DIR}/bootstrap/${cluster}/age-key.sops.yaml"
    local -r generic_age_secret="${components_dir}/common/sops/secret.sops.yaml"
    local flux_secrets=()
    if [[ -f "${cluster_age_secret}" ]]; then
        log info "Using cluster-specific SOPS age secret" "file=${cluster_age_secret}"
        flux_secrets=("${cluster_age_secret}")
    else
        log warn "No cluster-specific SOPS age secret found, fallback is the GENERIC key of all clusters" \
            "missing=${cluster_age_secret}" "fallback=${generic_age_secret}"
        if gum confirm --default=false "Apply the GENERIC sops-age key to cluster '${cluster}'?"; then
            log warn "Confirmed: using the generic SOPS age secret" "cluster=${cluster}"
            flux_secrets=("${generic_age_secret}")
        else
            log error "Aborted: create ${cluster_age_secret} first" "cluster=${cluster}"
        fi
    fi
    for secret in "${cluster_secrets[@]}"; do
        if [[ -f "${ROOT_DIR}/bootstrap/${cluster}/${secret}" ]]; then
            # Check if the secret resources are up-to-date
            if sops exec-file "${ROOT_DIR}/bootstrap/${cluster}/${secret}" "kubectl --context ${cluster} --namespace flux-system diff --filename {}" &>/dev/null; then
                log info "Secret resource is up-to-date" "resource=$(basename "${ROOT_DIR}/bootstrap/${cluster}/${secret}" ".sops.yaml")"
                continue
            fi
            if sops --decrypt ${ROOT_DIR}/bootstrap/${cluster}/${secret} | kubectl apply --context ${cluster} --server-side --filename - &>/dev/null; then
                log info "secret applied" "secret=${secret}"
            else
                log error "Failed to apply secret" "secret=${secret}"
            fi
        else
            log info "File does not exist" "file=${ROOT_DIR}/bootstrap/${cluster}/${secret}"
        fi
    done
    for secret in "${flux_secrets[@]}"; do
        # enforce
        if sops --decrypt ${secret} | kubectl apply --context ${cluster} --namespace flux-system --force-conflicts --server-side --filename - &>/dev/null; then
            log info "secret applied" "secret=${secret}"
        else
            log error "Failed to apply secret" "secret=${secret}"
        fi
    done
}

# Resources to be applied before the helmfile charts are installed
function apply_resources() {
    log debug "Applying resources"

    local -r resources_file="${ROOT_DIR}/bootstrap/resources.yaml.j2"

    if ! output=$(render_template "${resources_file}") || [[ -z "${output}" ]]; then
        exit 1
    fi

    if echo "${output}" | kubectl --context ${cluster} diff --filename - &>/dev/null; then
        log info "Resources are up-to-date"
        return
    fi

    if echo "${output}" | kubectl --context ${cluster} apply --server-side --filename - &>/dev/null; then
        log info "Resources applied"
    else
        log error "Failed to apply resources"
    fi
}

# Apply Helm releases using helmfile
function apply_helm_releases() {
    log debug "Applying Helm releases with helmfile"

    local -r helmfile_file="${ROOT_DIR}/bootstrap/helmfile.yaml"

    if [[ ! -f "${helmfile_file}" ]]; then
        log error "File does not exist" "file=${helmfile_file}"
    fi

    if ! helmfile --kube-context ${cluster} --file "${helmfile_file}" apply --hide-notes --skip-diff-on-install --suppress-diff --suppress-secrets; then
        log error "Failed to apply Helm releases"
    fi

    log info "Helm releases applied successfully"
}










# Namespaces to be applied before the SOPS secrets are installed
function apply_namespaces() {
    log debug "Applying namespaces"

    local -r apps_dir="${ROOT_DIR}/kubernetes/apps/${cluster}"

    if [[ ! -d "${apps_dir}" ]]; then
        log error "Directory does not exist" "directory=${apps_dir}"
    fi

    for app in "${apps_dir}"/*/; do
        namespace=$(basename "${app}")

        # Check if the namespace resources are up-to-date
        if kubectl --context ${cluster} get namespace "${namespace}" &>/dev/null; then
            log info "Namespace resource is up-to-date" "resource=${namespace}"
            continue
        fi

        # Apply the namespace resources
        if kustomize build ${app} --load-restrictor LoadRestrictionsNone | yq ea -e 'select(.kind == "Namespace")' \
            | kubectl --context ${cluster} apply --server-side --field-manager bootstrap --force-conflicts --filename - &>/dev/null;
        then
            log info "Namespace resource applied" "resource=${namespace}"
        else
            log error "Failed to apply namespace resource" "resource=${namespace}"
        fi
    done
}
# ConfigMaps to be applied before the helmfile charts are installed
function apply_configmaps() {
    log debug "Applying ConfigMaps"

    local -r configmaps=(
        "${ROOT_DIR}/kubernetes/vars/${cluster}/cluster-settings.yaml"
    )

    for configmap in "${configmaps[@]}"; do
        if [ ! -f "${configmap}" ]; then
            log warn "File does not exist" file "${configmap}"
            continue
        fi

        # Check if the configmap resources are up-to-date
        if kubectl --context ${cluster} --namespace flux-system diff --filename "${configmap}" &>/dev/null; then
            log info "ConfigMap resource is up-to-date" "resource=$(basename "${configmap}" ".yaml")"
            continue
        fi

        # Apply configmap resources
        if kubectl --context ${cluster} --namespace flux-system apply --server-side --filename "${configmap}" &>/dev/null; then
            log info "ConfigMap resource applied successfully" "resource=$(basename "${configmap}" ".yaml")"
        else
            log error "Failed to apply ConfigMap resource" "resource=$(basename "${configmap}" ".yaml")"
        fi
    done
}

# CRDs to be applied before the helmfile charts are installed
function apply_helm_crds() {
    log debug "Applying CRDs"

    local -r helmfile_file="${ROOT_DIR}/bootstrap/${cluster}/helmfile.d/00-crds.yaml"

    if [[ ! -f "${helmfile_file}" ]]; then
        log error "File does not exist" "file=${helmfile_file}"
    fi

    if ! helmfile --kube-context ${cluster} --file "${helmfile_file}" template -q | yq ea -e 'select(.kind == "CustomResourceDefinition")' | kubectl --context ${cluster} apply --server-side --field-manager bootstrap --force-conflicts -f -; then
        log error "Failed to apply CRDs"
    fi

    log info "CRDs applied successfully"
}
# Apply Helm releases using helmfile
function apply_helm_apps() {
    log debug "Applying Helm releases with helmfile"

    local -r helmfile_file="${ROOT_DIR}/bootstrap/${cluster}/helmfile.d/01-apps.yaml"

    if [[ ! -f "${helmfile_file}" ]]; then
        log error "File does not exist" "file=${helmfile_file}"
    fi

    if ! helmfile --kube-context ${cluster} --file "${helmfile_file}" sync --hide-notes; then
        log error "Failed to apply Helm releases"
    fi

    log info "Helm releases applied successfully"
}

function main() {
    check_env cluster
    check_cli gum helmfile jq kubectl kustomize minijinja-cli yq

    # Apply resources and Helm releases
    # Talos requires the nodes to be 'Ready=False' before applying resources
    # wait_for_nodes
    apply_namespaces
    apply_configmaps
    apply_secrets
    apply_helm_crds
    apply_helm_apps

    #apply_crds
    #apply_resources
    #apply_secrets
    #apply_helm_releases

    log info "Congrats! The cluster is bootstrapped and Flux is syncing the Git repository"
}

main "$@"
