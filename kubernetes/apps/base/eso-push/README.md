# eso-push (hrz01)

Target side for secrets pushed from cluster `main` (ESO PushSecret, `apps/base/hrz01-sync`).
hrz01 has no ESO and no access to Vault; `main` reaches the hrz01 API via IPsec (`k8s.hrz01.internal:6443`).

- `ServiceAccount eso-push` + long-lived token `eso-push-token`
- `ClusterRole eso-push-secrets`, bound only in target namespaces via `components/eso-push-target`

## Bootstrap / token rotation

```sh
export KUBECONFIG=kubernetes/clusters/hrz01/kubeconfig
kubectl -n eso-push get secret eso-push-token -o json \
  | jq '{token: (.data.token|@base64d), "ca.crt": (.data["ca.crt"]|@base64d)}' \
  | vault kv put kv/hrz01/eso-push -
```
or
```sh
flux --context hrz01 reconcile ks cluster-apps --with-source
kubectl --context hrz01 -n eso-push get secret eso-push-token -o json \
  | jq '{token: (.data.token|@base64d), "ca.crt": (.data["ca.crt"]|@base64d)}' \
  | vault kv put kv/hrz01/eso-push -
```

Rotation: `kubectl -n eso-push delete secret eso-push-token`, reconcile Flux, run the command again.
