#!/usr/bin/env bash
# Try out Kubernetes Agent Sandbox (https://agent-sandbox.sigs.k8s.io/) on kind.
#
#   ./setup-kind.sh          # cluster + controller + Sandbox + router + warm pool + SDK test
#   ./setup-kind.sh down     # delete the cluster
#
# Override defaults with env vars, e.g. VERSION=v1.0.14 CLUSTER=foo ./setup-kind.sh
#
# NOTE: the sandbox router runs with --authz-mode=allow-all (no auth). Local use only.

set -euo pipefail

VERSION="${VERSION:-v1.0.14}"
CLUSTER="${CLUSTER:-agent-sandbox-test}"
NAMESPACE="${NAMESPACE:-default}"
TEMPLATE_NAME="${TEMPLATE_NAME:-python-sandbox-template}"
WARMPOOL_NAME="${WARMPOOL_NAME:-python-sandbox-pool}"

REPO="kubernetes-sigs/agent-sandbox"
RELEASE_URL="https://github.com/${REPO}/releases/download/${VERSION}"
RAW_URL="https://raw.githubusercontent.com/${REPO}/refs/tags/${VERSION}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

step() { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
die()  { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

if [[ "${1:-up}" == "down" ]]; then
  step "Deleting kind cluster ${CLUSTER}"
  kind delete cluster --name "${CLUSTER}"
  exit 0
fi

step "Checking prerequisites"
for cmd in docker kind kubectl curl git uv; do
  command -v "$cmd" >/dev/null || die "$cmd not found"
done
docker info >/dev/null 2>&1 || die "docker daemon is not running"

step "Creating kind cluster ${CLUSTER}"
if kind get clusters 2>/dev/null | grep -qx "${CLUSTER}"; then
  echo "already exists, reusing"
else
  kind create cluster --wait 90s --name "${CLUSTER}"
fi
kubectl config use-context "kind-${CLUSTER}" >/dev/null
kubectl version | grep -i server

step "Installing agent-sandbox ${VERSION} (core + extensions)"
kubectl apply -f "${RELEASE_URL}/sandbox-with-extensions.yaml"
kubectl -n agent-sandbox-system rollout status deployment/agent-sandbox-controller --timeout=120s
kubectl get crd | grep agents.x-k8s.io

step "Creating a plain Sandbox (sandbox.yaml)"
kubectl apply -f "${SCRIPT_DIR}/sandbox.yaml"
kubectl wait --for=condition=Ready sandbox/my-sandbox --timeout=180s
kubectl get sandbox,pods,svc -o wide
kubectl exec my-sandbox -- sh -c 'echo "hello from $(hostname)"'

step "Installing sandbox router (allow-all auth, local only)"
kubectl kustomize "https://github.com/${REPO}//sandbox-router/deploy?ref=${VERSION}" \
  | sed "s|registry.k8s.io/agent-sandbox/sandbox-router-go:latest|registry.k8s.io/agent-sandbox/sandbox-router-go:${VERSION}|" \
  | kubectl apply -f -
kubectl -n agent-sandbox-system rollout status deployment/sandbox-router --timeout=120s

step "Creating SandboxTemplate ${TEMPLATE_NAME} and SandboxWarmPool ${WARMPOOL_NAME}"
subst() {
  sed -e "s|\${SANDBOX_NAMESPACE}|${NAMESPACE}|g" \
      -e "s|\${SANDBOX_TEMPLATE_NAME}|${TEMPLATE_NAME}|g" \
      -e "s|\${SANDBOX_WARMPOOL_NAME}|${WARMPOOL_NAME}|g"
}
curl -fsSL "${RAW_URL}/clients/python/agentic-sandbox-client/python-sandbox-template.yaml" \
  | subst | kubectl apply -f -
curl -fsSL "${RAW_URL}/clients/python/agentic-sandbox-client/python-sandbox-warmpool.yaml" \
  | subst | sed 's/replicas: 0/replicas: 1/' | kubectl apply -f -
echo "waiting for a warm sandbox (first image pull can take a few minutes)..."
kubectl -n "${NAMESPACE}" wait "sandboxwarmpool/${WARMPOOL_NAME}" \
  --for=jsonpath='{.status.readyReplicas}'=1 --timeout=600s
kubectl -n "${NAMESPACE}" get sandboxwarmpool,sandboxtemplate,sandbox

step "Running Python SDK smoke test (k8s-agent-sandbox==${VERSION#v})"
uv run --quiet --python '>=3.11' --with "k8s-agent-sandbox==${VERSION#v}" python - <<EOF
from k8s_agent_sandbox import SandboxClient

sandbox = SandboxClient().create_sandbox(warmpool="${WARMPOOL_NAME}", namespace="${NAMESPACE}")
try:
    print(sandbox.commands.run("echo 'Hello from Agent Sandbox!'").stdout)
    sandbox.files.write("hello.py", "print('Hello, World! Greetings from inside the sandbox.')")
    print(sandbox.commands.run("python3 hello.py").stdout)
finally:
    sandbox.terminate()
EOF

step "Done"
cat <<EOF
Cluster:   kind-${CLUSTER}
Try:       kubectl exec -it my-sandbox -- bash
           kubectl get sandbox,sandboxwarmpool,sandboxclaim -A
Tear down: $0 down
EOF
