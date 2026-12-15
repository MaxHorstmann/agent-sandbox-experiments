# agent-sandbox-experiments
Experimenting with [Kubernetes Agent Sandbox](https://agent-sandbox.sigs.k8s.io/)

## Contents

- `diy-sandbox-kind.yaml`: a DIY sandbox on a local [kind](https://kind.sigs.k8s.io/) cluster. A headless Service plus a single-replica StatefulSet (`ubuntu:24.04`) with a 1Gi PVC mounted at `/workspace`. It tests state persistence across pod deletion and the stable DNS name (`workspace-0.workspace`), not isolation. The file header has the commands to try it.
- `sandbox.yaml`: the Agent Sandbox counterpart of the DIY manifest. A single `Sandbox` object with the same `ubuntu:24.04` container. No volume and no isolation: the Kata `runtimeClassName` lines are commented out, because Kata needs nested virtualization, which kind on Docker Desktop doesn't provide.
- `setup-kind.sh`: sets up Agent Sandbox end to end on kind. Run `./setup-kind.sh` to set up, `./setup-kind.sh down` to delete the cluster. It creates the `agent-sandbox-test` cluster, installs agent-sandbox `v1.0.14` (core + extensions), applies `sandbox.yaml`, installs the sandbox router, creates the upstream Python `SandboxTemplate` and a one-replica `SandboxWarmPool`, then runs the Python SDK quickstart through `uv`. Requires `docker`, `kind`, `kubectl`, `curl`, `git` and `uv`. Settings can be overridden with env vars (`VERSION`, `CLUSTER`, `NAMESPACE`, ...).

  The sandbox router runs with `--authz-mode=allow-all` (no authentication), so this setup is for local use only. Sandboxes use kind's default `runc` runtime, so they share the node's kernel: this tests the API and lifecycle, not isolation.

## Observations from a run on kind

Tested with kind v0.33.0 (Kubernetes v1.37.0) and agent-sandbox v1.0.14. A full `./setup-kind.sh` run takes about 2 minutes.

- **No StatefulSet, ReplicaSet or Service per sandbox.** Each pod is owned directly by its `Sandbox`, and the pod is named after it (`my-sandbox`, not `workspace-0`). The SDK reaches sandboxes through the router, not a Service.
- **Ownership chain for warm sandboxes:** `SandboxWarmPool` → `Sandbox` → pod. When the SDK claims a warm sandbox, the claim takes ownership of it. Terminating the sandbox deletes it (and its PVC) rather than returning it to the pool, and the pool creates a replacement.
- **The Python runtime listens on port 8888.** The router forwards the SDK's `commands.run` and `files.write` calls to it, and the template's readiness probe checks it. `my-sandbox` has no ports and is only reachable with `kubectl exec`.
- **No CPU or memory metrics.** kind doesn't ship metrics-server, so `kubectl top` and Lens show N/A.
- **Disk space.** kind needs several GB of free space in Docker Desktop's VM. A full disk shows up as `no space left on device` while kind is preparing nodes.
