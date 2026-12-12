# bootstrap-scripts

Public bootstrap scripts for Tyler's homelab orchestrator. They contain **no secrets**:
the 1Password service-account token is read from stdin, and everything else is read from
1Password at run time.

- `orch-bootstrap.sh`: takes a fresh Ubuntu cloud-init VM to the point where the private
  `orchestrator-config` repo configures it with ansible. `--help` and the default `--plan`
  only print.

The full rebuild runbook lives in the private config repo (`docs/REBUILD-orch-01.md`).
