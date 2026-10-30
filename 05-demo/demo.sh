#!/usr/bin/env bash
# Mini AI factory demo for "Will everyone build an AI Factory?" (ContainerDays Singapore, 27 Oct 2026).
# Runs on machine 1 (ai-factory-1) as root, after make-kubeconfig.sh. Every command waits for Enter,
# so you set the pace.
# When a screen is done, one more Enter clears it and starts the next screen.
#   ./demo.sh      both parts
#   ./demo.sh 1    part 1: three teams on one shared machine, one GPU in portions (machine 1)
#   ./demo.sh 2    part 2: the inference cluster on its own machine, whole GPUs (machine 2)
set -o pipefail
DIR=$(cd "$(dirname "$0")" && pwd)
export KUBECONFIG="$DIR/demo.kubeconfig"
cd "$DIR/.." || exit 1

O=$'\e[38;2;255;102;0m'; G=$'\e[38;2;130;133;146m'; B=$'\e[1m'; R=$'\e[0m'
say() { printf "\n${G}# %s${R}\n" "$*"; }
# Show the command, wait for Enter, run it.
run() { printf "${O}\$${R} ${B}%s${R}" "$*"; read -r _; eval "$*"; }
# Same, but drops stderr: HAMi-core prints a cleanup line when nvidia-smi exits inside a pod.
runq() { printf "${O}\$${R} ${B}%s${R}" "$*"; read -r _; eval "$*" 2>/dev/null; }
# A new screen. After the first one, wait for Enter so the last output stays up until you move on.
section() { [ -n "$SHOWN" ] && read -r _; SHOWN=1; clear; printf "${O}${B}%s${R}\n" "$*"; }

# The team endpoints are ClusterIP services on machine 1. Dynamo's frontend runs on machine 2,
# so part 2 reaches it with a port-forward through the inference cluster's API server.
svcip() { kubectl --context factory get svc -n "team-$1" "$1-x-default-x-team-$1" -o jsonpath='{.spec.clusterIP}'; }
CHAT=http://$(svcip chat):8000
CODE=http://$(svcip code):8000
DOCS=http://$(svcip docs):8000
INFERENCE=http://localhost:18000
# A fresh number up front makes this prompt new on every run, so the first send never hits the cache.
LONG="Run $RANDOM$RANDOM. $(printf 'The Port of Singapore handled 44.66 million TEU in 2025, and every box has the same corners, so any crane can lift it. %.0s' {1..40}) Summarise this in one short sentence."

# ask BASE_URL MODEL "question" [max_tokens]: one OpenAI chat request, prints time, tokens and the answer.
ask() { python3 "$DIR/ask.py" "$@"; }

# trace: the prefill and decode workers log the same request id, so we can follow the last request.
trace() {
  local strip='s/\x1b\[[0-9;]*m//g' id
  id=$(kubectl --context inference logs "$PREFILL" --since=10m | sed "$strip" | grep -o 'request received request_id=[0-9a-f-]*' | tail -1 | cut -d= -f2)
  [ -z "$id" ] && { echo "no request in the last 10 minutes"; return; }
  echo "request $id"
  kubectl --context inference logs "$PREFILL" --since=10m | sed "$strip" | grep "request_id=$id" | grep -E "request (received|completed)" |
    awk '{ printf "  prefill  %s  %s\n", substr($1,12,12), ($0 ~ /received/) ? "received: reads the prompt, builds the KV cache" : "done" }'
  kubectl --context inference logs "$DECODE" --since=10m | sed "$strip" | grep "request_id=$id" | grep -E "request (received|completed)" |
    awk '{ printf "  decode   %s  %s\n", substr($1,12,12), ($0 ~ /received/) ? "received: pulls the KV cache from prefill over NIXL" : "done: answer streamed back" }'
}

port_forward() {
  kubectl --context inference port-forward svc/qwen3-disagg-frontend 18000:8000 >/dev/null 2>&1 &
  PF=$!
  trap 'kill $PF 2>/dev/null' EXIT
  trap 'kill $PF 2>/dev/null; exit' INT TERM HUP
  for _ in $(seq 30); do curl -s -o /dev/null "$INFERENCE/health" && return; sleep 0.5; done
  echo "port-forward to the Dynamo frontend did not come up"
}

part1() {
  section "Part 1 · machine 1 · three teams, one GPU"
  say "Machine 1 is one bare-metal server. vCluster Standalone turns it into the control plane cluster."
  run "kubectl --context factory get nodes"
  say "Four tenant clusters live on it: one per team, and the inference cluster from part 2."
  run "vcluster list | head -8"
  say "Team chat has a whole cluster of its own: its own API server, and it only sees its own pods."
  run "kubectl --context team-chat get pods -A"

  section "Part 1 · every team gets a portion of the GPU"
  say "Team chat asks for one GPU, but only 7,000 MiB of its memory. HAMi enforces that portion."
  run "grep -A2 'limits:' 03-team-clusters/chat.yaml"
  say "Inside the team's pod, the GPU looks like a 7,000 MiB card. Team docs sees 5,000 MiB."
  runq "kubectl --context team-chat exec deploy/chat -- nvidia-smi --query-gpu=name,memory.total --format=csv"
  runq "kubectl --context team-docs exec deploy/docs -- nvidia-smi --query-gpu=name,memory.total --format=csv"

  section "Part 1 · the same GPU, seen from the machine"
  say "One NVIDIA L4, three vLLM engines, each inside its own portion."
  run "nvidia-smi"

  section "Part 1 · three endpoints, one OpenAI API"
  say "Every team gets an OpenAI-compatible endpoint. Same API, different base URL."
  run "curl -s \$CHAT/v1/chat/completions -H 'Content-Type: application/json' -d '{\"model\": \"chat\", \"messages\": [{\"role\": \"user\", \"content\": \"What is a container ship? One sentence.\"}]}' | jq -r '.choices[0].message.content'"
  run "ask \$CODE code 'Write a Python one-liner that reverses a string. Reply with only the code.'"
  run "ask \$DOCS docs 'Explain Kubernetes in one sentence.'"
}

part2() {
  PREFILL=$(kubectl --context inference get deploy -o name | grep prefill)
  DECODE=$(kubectl --context inference get deploy -o name | grep decode)
  section "Part 2 · machine 2 · an inference cluster on its own machine"
  port_forward
  say "Machine 2 is a second bare-metal server with two L4s. It joined the inference cluster as a private node."
  run "kubectl --context inference get nodes -o custom-columns='NODE:.metadata.name,GPUS:.status.allocatable.nvidia\.com/gpu,VERSION:.status.nodeInfo.kubeletVersion'"
  say "The control plane cluster does not even list machine 2. Only the inference cluster can use it."
  run "kubectl --context factory get nodes"

  section "Part 2 · NVIDIA Dynamo on machine 2"
  say "One DynamoGraphDeployment gives us a frontend, a prefill worker and a decode worker."
  run "kubectl --context inference get dynamographdeployments"
  run "kubectl --context inference get pods"
  say "Prefill and decode each own a whole L4: two different GPUs on the same machine."
  runq "kubectl --context inference exec \$PREFILL -- nvidia-smi --query-gpu=name,pci.bus_id,memory.total --format=csv"
  runq "kubectl --context inference exec \$DECODE -- nvidia-smi --query-gpu=name,pci.bus_id,memory.total --format=csv"

  section "Part 2 · one request, two GPUs"
  say "Same OpenAI API, different base URL. This request goes to machine 2."
  run "ask \$INFERENCE Qwen/Qwen3-0.6B 'What is a container ship? One sentence.'"
  say "Where did it go? Prefill read the prompt, then decode pulled the KV cache and wrote the answer."
  run "trace"

  section "Part 2 · the same long prompt, twice"
  say "About 1,500 tokens about the Port of Singapore. The second time, the KV cache already has it."
  run "ask \$INFERENCE Qwen/Qwen3-0.6B \"\$LONG\" 30"
  run "ask \$INFERENCE Qwen/Qwen3-0.6B \"\$LONG\" 30"
}

case "${1:-all}" in
  1) part1 ;;
  2) part2 ;;
  *) part1; part2 ;;
esac
# Wait before exiting, so the last screen stays up (and a recording never shows a shell prompt).
read -r _
