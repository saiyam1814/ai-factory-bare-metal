# A small AI factory on two bare-metal GPU servers

This is the demo from my keynote "Will everyone build an AI Factory?" at ContainerDays & AI Context Singapore on 27 October 2026. Two bare-metal servers with three NVIDIA L4 GPUs serve four OpenAI-compatible endpoints:

- **Part 1, machine 1: three teams, one GPU.** Each team gets its own tenant cluster and a portion of one L4, enforced by HAMi. Each team serves a small model with vLLM.
- **Part 2, machine 2: an inference cluster on its own machine.** Machine 2 joins the inference tenant cluster as a private node, so nothing else can run on it. NVIDIA Dynamo runs prefill on one L4 and decode on the other.

```text
machine 1: ai-factory-1, 1x L4                   machine 2: ai-factory-2, 2x L4
control plane cluster (vCluster Standalone)      private node of the inference cluster
├── HAMi: scheduler + device plugin              ├── Dynamo frontend + KV-aware router
├── team-chat: vLLM on 7,000 MiB of the L4       ├── prefill worker on GPU 1
├── team-code: vLLM on 7,000 MiB of the L4       └── decode worker on GPU 2
├── team-docs: vLLM on 5,000 MiB of the L4
└── inference: control plane only, its node is machine 2
```

A one-machine version on a DGX Spark: [saiyam1814/mini-ai-factory](https://github.com/saiyam1814/mini-ai-factory)

Every command below is the one used to build the demo. The outputs come from the build on 24 October 2026 and from the running setup on 30 October 2026.

## What you need

| | Machine 1 (`ai-factory-1`) | Machine 2 (`ai-factory-2`) |
|---|---|---|
| Job | control plane cluster, three team tenant clusters, the inference cluster's control plane | the inference cluster's only node (a private node) |
| GPUs | 1x NVIDIA L4 (24 GB) | 2x NVIDIA L4 (24 GB each) |
| Hardware used | Utho bare metal: 2x AMD EPYC 7452, 251 GB RAM, Ubuntu 24.04 | the same |

- **NVIDIA driver and NVIDIA Container Toolkit on both machines.** The demo used driver 615.71.09 (open kernel modules) and toolkit 1.20.1, installed with NVIDIA's guides for the [driver](https://docs.nvidia.com/datacenter/tesla/driver-installation-guide/) and the [Container Toolkit](https://docs.nvidia.com/datacenter/cloud-native/container-toolkit/latest/install-guide.html). `nvidia-smi` must list your GPUs before you start.
- **Different hostnames.** They become Kubernetes node names. Both servers here started out as `utho` and had to be renamed.
- **Network.** Machine 2 must reach machine 1: it joins through the inference cluster's API server, which is a NodePort on machine 1.
- **Tools on machine 1:** `kubectl`, Helm 3, `jq` and `python3`. The vCluster Standalone installer adds the `vcluster` CLI.
- **Disk.** The vLLM image is 9.2 GB (machine 1) and the Dynamo runtime image is 10.1 GB (machine 2). The models are small.
- **A licence, for part 2 only.** Private nodes are a vCluster Platform feature. The Free tier includes them with no credit card, for up to 64 CPUs or 32 GPUs. How that cap counts these 128-thread servers was not tested: the demo used an existing licensed Platform instance. Part 1 needs no licence.

Only have one GPU machine? Steps 1 to 3 give you part 1 on their own, and `./05-demo/demo.sh 1` runs it.

## Versions

| Component | Version |
|---|---|
| vCluster (Standalone and every tenant cluster) | 0.37.0, Kubernetes v1.36.0 |
| HAMi | 2.10.0 |
| vLLM (team endpoints) | 0.32.0 |
| NVIDIA Dynamo | 1.6.0 (its runtime image ships vLLM 0.31.0) |
| NVIDIA device plugin (inference cluster) | 0.20.1 |
| local-path-provisioner (inference cluster) | 0.0.37 |
| Models | Qwen2.5-1.5B-Instruct (chat), Qwen2.5-Coder-1.5B-Instruct (code), Qwen2.5-0.5B-Instruct (docs), Qwen3-0.6B (inference). All public, so no Hugging Face token. |

## Step 1: turn machine 1 into the control plane cluster

vCluster Standalone turns one Linux machine into a Kubernetes cluster without needing another cluster underneath. `joinNode` (on by default) also makes the machine a worker, so it can run pods. For production, vCluster's docs recommend `joinNode.enabled: false` and dedicated worker nodes, because pods on this machine share it with the control plane process and its credentials. Run everything on machine 1 as root.

```bash
git clone https://github.com/saiyam1814/ai-factory-bare-metal && cd ai-factory-bare-metal
export MACHINE_1_IP=203.0.113.10   # machine 1's address, the one machine 2 can reach

envsubst < 01-control-plane-cluster/vcluster.yaml > /root/vcluster.yaml
curl -sfL https://github.com/loft-sh/vcluster/releases/download/v0.37.0/install-standalone.sh -o install-standalone.sh
sh install-standalone.sh --vcluster-name standalone --config /root/vcluster.yaml

kubectl get nodes
# NAME           STATUS   ROLES                  AGE   VERSION
# ai-factory-1   Ready    control-plane,master   1m    v1.36.0
```

Make the NVIDIA runtime containerd's default, so GPU pods get the driver libraries without a RuntimeClass:

```bash
nvidia-ctk runtime configure --runtime=containerd --set-as-default
systemctl restart containerd
```

## Step 2: HAMi, so a pod can ask for part of a GPU

[HAMi](https://github.com/Project-HAMi/HAMi) (a CNCF incubating project) adds a scheduler and a device plugin. A pod asks for `nvidia.com/gpu: 1` plus `nvidia.com/gpumem` in MiB, and HAMi enforces that memory limit inside the container.

```bash
kubectl label node ai-factory-1 gpu=on --overwrite
helm repo add hami https://project-hami.github.io/HAMi/ && helm repo update hami
helm upgrade --install hami hami/hami -n kube-system --version 2.10.0 \
  -f 02-hami/values.yaml --wait --timeout 6m

kubectl get node ai-factory-1 -o jsonpath='{.status.allocatable.nvidia\.com/gpu}'
# 4
```

[`02-hami/values.yaml`](02-hami/values.yaml) does two things. It pulls the kube-scheduler image in HAMi's scheduler pod from the upstream registry, `registry.k8s.io`, instead of the chart's default mirror, `registry.cn-hangzhou.aliyuncs.com`, with the cluster's version (v1.36.0) as the tag, the same tag the chart would pick on its own. It also sets `deviceSplitCount: 4`, so up to four containers can share the GPU (the default is 10), which is why the node now shows 4.

## Step 3: a tenant cluster for each team

Each team gets its own tenant cluster, with its own API server, CRDs and RBAC. Its pods run on machine 1 next to the other teams' pods. Each team then deploys one vLLM endpoint on its portion: 7,000 MiB for chat and code, 5,000 MiB for docs.

```bash
for t in chat code docs; do
  vcluster create team-$t -n team-$t --add=false --connect=false
done
vcluster list   # wait until all three are Running
```

`--add=false` keeps the team clusters out of vCluster Platform, even when the CLI is logged in to one. Only the inference cluster in step 4 needs the Platform.

Then deploy each team's endpoint. `-s` keeps `vcluster connect` quiet, so you only see kubectl's output:

```bash
for t in chat code docs; do
  vcluster connect team-$t -n team-$t -s -- kubectl apply -f 03-team-clusters/$t.yaml
done

# The first start pulls the vLLM image and downloads the model into /data/models/team-<name> on machine 1
vcluster connect team-chat -n team-chat -s -- kubectl rollout status deploy/chat --timeout=20m
# deployment "chat" successfully rolled out
```

The deployments in [`03-team-clusters/`](03-team-clusters/) set `schedulerName: hami-scheduler`. vCluster copies each pod from the tenant cluster to the control plane cluster, where HAMi's scheduler places it on the GPU. Step 5 shows what each team sees. On the machine, `nvidia-smi` shows three engines on one L4, each sized to its portion:

```text
|    0   N/A  N/A           41035      C   VLLM::EngineCore                       6070MiB |
|    0   N/A  N/A           41379      C   VLLM::EngineCore                       6070MiB |
|    0   N/A  N/A           41633      C   VLLM::EngineCore                       4420MiB |
```

## Step 4: the inference cluster, with machine 2 as its private node

### 4a. Connect the CLI to vCluster Platform

```bash
vcluster platform login https://<your-platform-host> --access-key <your-access-key> --use-driver helm
```

`--use-driver helm` keeps the CLI creating tenant clusters with Helm on machine 1, as in step 3. The demo used an existing vCluster Platform instance. If you don't have one, `vcluster platform start` installs vCluster Platform into the control plane cluster and walks you through activation. It installed fine on machine 1 but was never activated there, so that path is untested past the install.

### 4b. Create the inference cluster

```bash
envsubst < 04-inference-cluster/vcluster.yaml > /root/inference-vcluster.yaml
vcluster create inference -n inference --connect=false -f /root/inference-vcluster.yaml
```

[`04-inference-cluster/vcluster.yaml`](04-inference-cluster/vcluster.yaml) turns on private nodes, exposes the API server as a NodePort, and gives the cluster its own pod and service ranges. Its `postJoinCommands` make the NVIDIA runtime containerd's default on any node that joins.

Now tell the cluster which address machine 2 should use, then upgrade it:

```bash
NODEPORT=$(kubectl -n inference get svc inference -o jsonpath='{.spec.ports[?(@.name=="https")].nodePort}')
sed -i "/^controlPlane:/a\  endpoint: \"$MACHINE_1_IP:$NODEPORT\"" /root/inference-vcluster.yaml
vcluster create inference -n inference --upgrade --connect=false -f /root/inference-vcluster.yaml
```

### 4c. Join machine 2

On machine 1, create a join token:

```bash
vcluster connect inference -n inference -s -- vcluster token create --expires=2h
# curl -fsSLk "https://<machine-1-ip>:31824/node/join?token=<token>" | sh -
```

It prints a `curl ... | sh -` command. Run that command on machine 2 as root. It installs containerd and the kubelet, joins the node, and runs the post-join commands. Back on machine 1:

```bash
vcluster connect inference -n inference --print --server "https://$MACHINE_1_IP:$NODEPORT" > /root/inference.kubeconfig
export KUBECONFIG=/root/inference.kubeconfig
kubectl get nodes
# NAME           STATUS   ROLES    AGE   VERSION
# ai-factory-2   Ready    <none>   1m    v1.36.0
```

The control plane cluster never lists machine 2. Only the inference cluster can schedule onto it.

### 4d. Storage, GPUs and Dynamo inside the inference cluster

Still with `KUBECONFIG=/root/inference.kubeconfig`:

```bash
# Dynamo's etcd and NATS need a default StorageClass. vCluster already deploys the local-path
# provisioner (v0.0.31) into a private-node cluster and marks its StorageClass as the default
# (deploy.localPathProvisioner), so these two lines should be optional. The build ran them: the apply
# updates it to v0.0.37 and drops the default-class annotation, and the patch puts it back.
kubectl apply -f https://raw.githubusercontent.com/rancher/local-path-provisioner/v0.0.37/deploy/local-path-storage.yaml
kubectl patch storageclass local-path -p '{"metadata":{"annotations":{"storageclass.kubernetes.io/is-default-class":"true"}}}'

# The NVIDIA device plugin, for whole GPUs. It only runs on nodes with a GPU label, such as
# the NVIDIA PCI label that node feature discovery sets, or this one.
kubectl label node ai-factory-2 nvidia.com/gpu.present=true --overwrite
helm repo add nvdp https://nvidia.github.io/k8s-device-plugin && helm repo update nvdp
helm upgrade --install nvdp nvdp/nvidia-device-plugin --version 0.20.1 \
  -n nvidia-device-plugin --create-namespace --wait --timeout 5m
kubectl get node ai-factory-2 -o jsonpath='{.status.allocatable.nvidia\.com/gpu}'
# 2
```

Optional: on machine 2, pull the 10 GB Dynamo image ahead of time, so the workers start without a long download.

```bash
ctr -n k8s.io image pull nvcr.io/nvidia/ai-dynamo/vllm-runtime:1.6.0
```

Then install the Dynamo platform and the disaggregated deployment:

```bash
helm install dynamo-platform oci://nvcr.io/nvidia/ai-dynamo/dynamo-platform --version 1.6.0 \
  -n dynamo-system --create-namespace \
  --set global.nats.install=true --set global.etcd.install=true --wait --timeout 20m

kubectl apply -f 04-inference-cluster/dynamo-disagg.yaml
kubectl get dynamographdeployments
# NAME           READY   BACKEND   AGE
# qwen3-disagg   True              4m
```

[`dynamo-disagg.yaml`](04-inference-cluster/dynamo-disagg.yaml) is Dynamo's `disagg_router.yaml` example from v1.6.0, cut down to one prefill and one decode worker so it fits two L4s. It runs a frontend with the KV-aware router (`DYN_ROUTER_MODE=kv`), a prefill worker and a decode worker, each worker on a whole GPU. The KV cache moves from the prefill GPU to the decode GPU with NIXL.

## Step 5: run the demo

[`make-kubeconfig.sh`](05-demo/make-kubeconfig.sh) builds `05-demo/demo.kubeconfig` with five short contexts: `factory` (the control plane cluster), `team-chat`, `team-code`, `team-docs` and `inference`. The team contexts use each tenant cluster's ClusterIP service, so they only work on machine 1.

```bash
./05-demo/make-kubeconfig.sh   # uses MACHINE_1_IP from step 1
# factory    ai-factory-1 Ready
# team-chat  ai-factory-1 Ready
# team-code  ai-factory-1 Ready
# team-docs  ai-factory-1 Ready
# inference  ai-factory-2 Ready
# wrote /root/ai-factory-bare-metal/05-demo/demo.kubeconfig
./05-demo/demo.sh      # both parts; ./05-demo/demo.sh 1 or ./05-demo/demo.sh 2 for one part
```

To run commands yourself, `export KUBECONFIG=$PWD/05-demo/demo.kubeconfig` and use `--context factory`, `--context team-chat` and so on.

Every command waits for Enter, so you set the pace. When a screen is done, one more Enter clears it and starts the next. Part 2 starts a port-forward to the Dynamo frontend and stops it on exit. What you should see:

```text
$ ask $DOCS docs 'Explain Kubernetes in one sentence.'
0.66s  prompt=36 cached=None answer_tokens=44
Kubernetes is an open-source platform for managing and deploying containerized applications on a cluster of nodes. ...

$ ask $INFERENCE Qwen/Qwen3-0.6B 'What is a container ship? One sentence.'
0.24s  prompt=21 cached=16 answer_tokens=25
A container ship is a large, specialized vessel designed to carry and transport goods in bulk, often in a standardized format.

$ trace
request c15f7345-9516-45b2-be73-05421f24dba1
  prefill  04:35:10.349  received: reads the prompt, builds the KV cache
  prefill  04:35:10.374  done
  decode   04:35:10.377  received: pulls the KV cache from prefill over NIXL
  decode   04:35:10.543  done: answer streamed back

$ ask $INFERENCE Qwen/Qwen3-0.6B "$LONG" 30     # about 1,500 tokens, first time
1.01s  prompt=1475 cached=0 answer_tokens=30
$ ask $INFERENCE Qwen/Qwen3-0.6B "$LONG" 30     # the same prompt again
0.28s  prompt=1475 cached=1472 answer_tokens=30
```

## What happens when a team asks for more than its portion

[`03-team-clusters/over-the-limit.yaml`](03-team-clusters/over-the-limit.yaml) is a test pod with a 1,000 MiB portion. It allocates 600 MiB, then 1,000 MiB more. With the kubeconfig from step 5:

```text
$ kubectl --context team-chat apply -f 03-team-clusters/over-the-limit.yaml
pod/over-the-limit created
$ kubectl --context team-chat wait --for=jsonpath='{.status.phase}'=Succeeded pod/over-the-limit --timeout=3m
pod/over-the-limit condition met
$ kubectl --context team-chat logs over-the-limit
[HAMI-core ERROR (pid:1 thread=132318912436032 allocator.c:52)]: Device 0 OOM 1872756736 / 1048576000
[W1030 09:41:45.917487594 CUDACachingAllocator.cpp:3933] memory allocation failed with OOM on device 0 while trying to allocate 1048576000 bytes (free: 224395264, total: 1048576000).
[HAMI-core ERROR (pid:1 thread=132318912436032 allocator.c:52)]: Device 0 OOM 1872756736 / 1048576000
[W1030 09:41:45.917578076 CUDACachingAllocator.cpp:3933] memory allocation failed with OOM on device 0 while trying to allocate 1048576000 bytes (free: 224395264, total: 1048576000).
this pod sees: NVIDIA L4, 1000 MiB
allocate 600 MiB: ok
allocate 1000 MiB more: CUDA out of memory. Tried to allocate 1000.00 MiB.
$ kubectl --context team-chat delete pod over-the-limit
pod "over-the-limit" deleted from default namespace
```

HAMi-core refused the allocation because it would have taken the pod to 1,872,756,736 bytes against its 1,048,576,000-byte portion. The vLLM engines on the same GPU kept running.

HAMi limits memory here, not compute. `nvidia.com/gpucores` sets a container's share of the GPU's compute, but with the default core policy in HAMi 2.10.0 that limit never takes effect, a bug fixed after the release ([HAMi-core#350](https://github.com/Project-HAMi/HAMi-core/issues/350)). Set `devices.nvidia.gpuCorePolicy: force` in the chart values to enforce it, and test it on your workload.

## Things that broke along the way

- **Old installs fight for ports.** One server still had a restart-looping RKE2 cluster and an earlier Kubernetes install. Remove anything that already listens on the Kubernetes ports before step 1.
- **`nouveau` instead of the NVIDIA driver.** One L4 came up on the open-source `nouveau` driver. Blacklist it, install the NVIDIA driver and reboot.
- **The NVIDIA runtime must be containerd's default** on every GPU machine (step 1 for machine 1, `postJoinCommands` for machine 2). Without it, GPU pods don't get the driver libraries.
- **The device plugin needs `nvidia.com/gpu.present=true`.** Without node feature discovery, nothing sets that label, and the plugin schedules nowhere.
- **Private nodes need the licence.** Without vCluster Platform, the inference cluster's control plane refuses to start and logs `you are trying to use a vCluster pro feature 'Private Nodes'`.
- **The Dynamo operator restarts.** It restarts once on first boot while it writes its webhook certificate, and that is expected. Over the next five days it restarted 24 more times, 25 in total. The last restart logged `leader election lost`: renewing its lease against the API server on machine 1 had timed out. Serving was not affected.
- **Qwen3 thinks before it answers.** [`ask.py`](05-demo/ask.py) sends `"chat_template_kwargs": {"enable_thinking": false}`. Without it, every answer starts with an empty `<think></think>` block.
- **The KV cache demo needs a new prompt on every run.** `demo.sh` puts a random number at the start of the long prompt. Otherwise the first send already hits the cache.

## Clean up

```bash
for c in team-chat team-code team-docs inference; do vcluster delete $c -n $c; done
```

## Security notes

The endpoints have no authentication. The team endpoints are ClusterIPs that only machine 1 can reach, and part 2 reaches Dynamo through a local port-forward. Before anyone else uses this setup, put a gateway with a key and a quota per team in front of the models.
