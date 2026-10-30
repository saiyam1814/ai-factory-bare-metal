#!/usr/bin/env bash
# Builds 05-demo/demo.kubeconfig with five short contexts: factory (the control plane cluster),
# team-chat, team-code, team-docs and inference. Run it on machine 1 as root, after steps 1 to 4.
# The team contexts use each tenant cluster's ClusterIP service, so they only work on machine 1.
#   MACHINE_1_IP=<address> ./make-kubeconfig.sh
set -euo pipefail
: "${MACHINE_1_IP:?set MACHINE_1_IP to machine 1 address, the one machine 2 can reach}"
DIR=$(cd "$(dirname "$0")" && pwd)
OUT="$DIR/demo.kubeconfig"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
export KUBECONFIG=/var/lib/vcluster/kubeconfig.yaml

# rename-context FILE NAME: give the only context in FILE a short name.
rename() { kubectl --kubeconfig "$1" config rename-context "$(kubectl --kubeconfig "$1" config current-context)" "$2" >/dev/null; }

cp /var/lib/vcluster/kubeconfig.yaml "$TMP/factory.yaml"
rename "$TMP/factory.yaml" factory

for t in chat code docs; do
  ip=$(kubectl get svc -n "team-$t" "team-$t" -o jsonpath='{.spec.clusterIP}')
  vcluster connect "team-$t" -n "team-$t" --print --server="https://$ip:443" 2>/dev/null > "$TMP/team-$t.yaml"
  rename "$TMP/team-$t.yaml" "team-$t"
done

# The inference cluster's API server is a NodePort on machine 1, the same address machine 2 joined through.
# Skipped when there is no inference cluster yet (part 1 only needs machine 1).
files="$TMP/factory.yaml:$TMP/team-chat.yaml:$TMP/team-code.yaml:$TMP/team-docs.yaml"
contexts="factory team-chat team-code team-docs"
if np=$(kubectl get svc -n inference inference -o jsonpath='{.spec.ports[?(@.name=="https")].nodePort}' 2>/dev/null) && [ -n "$np" ]; then
  vcluster connect inference -n inference --print --server="https://$MACHINE_1_IP:$np" 2>/dev/null > "$TMP/inference.yaml"
  rename "$TMP/inference.yaml" inference
  files="$files:$TMP/inference.yaml"
  contexts="$contexts inference"
fi

KUBECONFIG="$files" kubectl config view --flatten > "$OUT"
chmod 600 "$OUT"

for c in $contexts; do
  printf '%-10s %s\n' "$c" "$(kubectl --kubeconfig "$OUT" --context "$c" get nodes --no-headers 2>&1 | awk '{print $1, $2}' | tr '\n' ' ')"
done
echo "wrote $OUT"
