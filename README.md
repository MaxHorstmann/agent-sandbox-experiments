# agent-sandbox-experiments
Experimenting with [Kubernetes Agent Sandbox](https://agent-sandbox.sigs.k8s.io/)

## Contents

- `diy-sandbox-kind.yaml`: a DIY sandbox on a local [kind](https://kind.sigs.k8s.io/) cluster. A headless Service plus a single-replica StatefulSet (`ubuntu:24.04`) with a 1Gi PVC mounted at `/workspace`. It tests state persistence across pod deletion and the stable DNS name (`workspace-0.workspace`), not isolation. The file header has the commands to try it.
