#!/usr/bin/env python3
"""Vendor a grafana.com dashboard with a datasource selector.

Dashboards with a fixed datasource input (${DS_...}) can't be switched to the per-cluster
datasources (prometheus-<cluster> via prom-label-proxy). This replaces every ${DS_...}
placeholder with the variable ${datasource} and adds that variable (type prometheus).
Optionally renames a label (e.g. origin_prometheus -> cluster) in all queries/variables and
replaces hard-coded datasource uids (--ds-uid) with ${datasource}.

Usage:
  scripts/grafana-dashboard-vendor.py URL OUT.json [--rename-label old=new] [--ds-uid UID]
Re-run with the new revision URL to update.
"""
import argparse
import json
import re
import sys
import urllib.request

p = argparse.ArgumentParser()
p.add_argument("url")
p.add_argument("out")
p.add_argument("--rename-label", action="append", default=[], help="old=new")
p.add_argument("--ds-uid", action="append", default=[], help="hard-coded datasource uid to replace")
a = p.parse_args()

with urllib.request.urlopen(a.url, timeout=30) as r:
    raw = r.read().decode()

raw = re.sub(r"\$\{DS_[A-Za-z0-9_-]+\}", "${datasource}", raw)
for pair in a.rename_label:
    old, new = pair.split("=", 1)
    raw = re.sub(rf"\b{re.escape(old)}\b", new, raw)

d = json.loads(raw)
d = d.get("dashboard", d)
for k in ("__inputs", "__requires", "__elements", "id"):
    d.pop(k, None)


def fix_ds(node):
    """Point hard-coded prometheus datasource refs (by uid or name) to ${datasource}."""
    if isinstance(node, dict):
        ds = node.get("datasource")
        if isinstance(ds, dict) and ds.get("uid") in a.ds_uid:
            ds["uid"] = "${datasource}"
        elif isinstance(ds, str) and ds in a.ds_uid:
            node["datasource"] = {"type": "prometheus", "uid": "${datasource}"}
        for v in node.values():
            fix_ds(v)
    elif isinstance(node, list):
        for v in node:
            fix_ds(v)


if a.ds_uid:
    fix_ds(d)

tpl = d.setdefault("templating", {}).setdefault("list", [])
if not any(v.get("type") == "datasource" and v.get("name") == "datasource" for v in tpl):
    tpl.insert(0, {
        "name": "datasource",
        "label": "Datasource",
        "type": "datasource",
        "query": "prometheus",
        "current": {"text": "prometheus", "value": "prometheus"},
        "hide": 0,
        "refresh": 1,
        "regex": "",
        "options": [],
    })

with open(a.out, "w") as f:
    json.dump(d, f, indent=2, sort_keys=False)
    f.write("\n")
print(f"{a.out}: {len(tpl)} variables, source {a.url}", file=sys.stderr)
