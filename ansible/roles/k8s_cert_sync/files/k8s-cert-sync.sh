#!/usr/bin/env bash
# Pull a TLS secret (tls.crt/tls.key) from a Kubernetes cluster via the Kubernetes API (read-only SA token)
# and install it to DEST_DIR. Runs RELOAD_CMDS only if the cert changed.
# Dependencies: bash, curl, jq, openssl, coreutils. Usage: k8s-cert-sync.sh /etc/k8s-cert-sync/<name>/config
set -euo pipefail

CONFIG="${1:?usage: $0 <config>}"
TAG="k8s-cert-sync"
MIN_VALID_SECONDS=604800

log()  { logger -t "$TAG" -- "$*"; echo "$*"; }
fail() { logger -p user.err -t "$TAG" -- "ERROR: $*"; echo "ERROR: $*" >&2; exit 1; }

[[ -r "$CONFIG" ]] || fail "config $CONFIG not readable"
# shellcheck source=/dev/null
source "$CONFIG"
TAG="k8s-cert-sync-${NAME:-unknown}"   # journalctl -t k8s-cert-sync-<name>
for v in API NAMESPACE SECRET TOKEN_FILE CA_FILE DEST_DIR HOSTNAMES; do
  [[ -n "${!v:-}" ]] || fail "config: $v not set"
done
[[ -r "$TOKEN_FILE" && -r "$CA_FILE" ]] || fail "token/CA file missing"

umask 077
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# 1. Fetch (token via header file -> not visible in the process list)
printf 'Authorization: Bearer %s\n' "$(tr -d '\n' <"$TOKEN_FILE")" >"$TMP/auth"
code=$(curl -sS --max-time 30 --cacert "$CA_FILE" -H @"$TMP/auth" -o "$TMP/secret.json" -w '%{http_code}' \
  "$API/api/v1/namespaces/$NAMESPACE/secrets/$SECRET") || fail "API not reachable ($API)"
[[ "$code" == "200" ]] || fail "API returned HTTP $code for $NAMESPACE/$SECRET"

jq -er '.data["tls.crt"]' "$TMP/secret.json" | base64 -d >"$TMP/fullchain.pem" || fail "tls.crt missing"
jq -er '.data["tls.key"]' "$TMP/secret.json" | base64 -d >"$TMP/privkey.pem"   || fail "tls.key missing"
rm -f "$TMP/secret.json" "$TMP/auth"

# 2. Validate before touching anything
openssl x509 -in "$TMP/fullchain.pem" -noout 2>/dev/null || fail "tls.crt is not a valid certificate"
crt_pub=$(openssl x509 -in "$TMP/fullchain.pem" -noout -pubkey | openssl sha256)
key_pub=$(openssl pkey -in "$TMP/privkey.pem" -pubout 2>/dev/null | openssl sha256) || fail "tls.key unreadable"
[[ "$crt_pub" == "$key_pub" ]] || fail "certificate and key do not match"
openssl x509 -in "$TMP/fullchain.pem" -noout -checkend "$MIN_VALID_SECONDS" >/dev/null \
  || fail "certificate expires within ${MIN_VALID_SECONDS}s (renewal in the cluster broken?)"
for h in $HOSTNAMES; do
  openssl x509 -in "$TMP/fullchain.pem" -noout -checkhost "$h" | grep -q 'does match' \
    || fail "certificate does not cover $h"
done
[[ "$(grep -c 'BEGIN CERTIFICATE' "$TMP/fullchain.pem")" -ge 2 ]] || log "WARN: tls.crt has no intermediate chain"

cat "$TMP/privkey.pem" "$TMP/fullchain.pem" >"$TMP/combined.pem"   # pure-ftpd: key + chain in one file

# 3. Unchanged? -> done
mkdir -p "$DEST_DIR"; chmod 0755 "$DEST_DIR"
if cmp -s "$TMP/fullchain.pem" "$DEST_DIR/fullchain.pem" && cmp -s "$TMP/privkey.pem" "$DEST_DIR/privkey.pem"; then
  exit 0
fi

# 4. Install atomically (backup of the previous version as *.prev)
for f in fullchain.pem privkey.pem combined.pem; do
  [[ -f "$DEST_DIR/$f" ]] && cp -p "$DEST_DIR/$f" "$DEST_DIR/$f.prev"
  mode=0600; [[ "$f" == "fullchain.pem" ]] && mode=0644
  install -m "$mode" "$TMP/$f" "$DEST_DIR/.$f.new"   # owner = root when run as root (systemd)
  mv -f "$DEST_DIR/.$f.new" "$DEST_DIR/$f"
done
enddate=$(openssl x509 -in "$DEST_DIR/fullchain.pem" -noout -enddate | cut -d= -f2)
log "installed new certificate $NAMESPACE/$SECRET (notAfter $enddate)"

# 5. Reload
rc=0
while IFS= read -r cmd; do
  [[ -z "${cmd// }" ]] && continue
  if bash -c "$cmd" >/dev/null 2>&1; then log "reload ok: $cmd"; else log "WARN: reload failed: $cmd"; rc=1; fi
done <<<"${RELOAD_CMDS:-}"
exit "$rc"
