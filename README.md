# A small AI factory on two bare-metal GPU servers

This is the demo from my keynote "Will everyone build an AI Factory?" at ContainerDays & AI Context Singapore on 27 October 2026. Two bare-metal servers with three NVIDIA L4 GPUs serve four OpenAI-compatible endpoints:

- **Part 1, machine 1: three teams, one GPU.** Each team gets its own tenant cluster and a portion of one L4, enforced by HAMi. Each team serves a small model with vLLM.
- **Part 2, machine 2: an inference cluster on its own machine.** Machine 2 joins the inference tenant cluster as a private node, so nothing else can run on it. NVIDIA Dynamo runs prefill on one L4 and decode on the other.

![Machine 1 runs the control plane cluster, three team tenant clusters with vLLM on portions of one L4, and the inference cluster's control plane. Machine 2 is the inference cluster's private node, with Dynamo prefill and decode on two L4s.](images/01-two-machines.png)

- A four-minute recording of the demo, made for the talk: [recording/demo.mp4](recording/demo.mp4)
- A one-machine version on a DGX Spark: [saiyam1814/mini-ai-factory](https://github.com/saiyam1814/mini-ai-factory)

Every command below is the one used to build the demo. The outputs are from a run on 30 October 2026.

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
- **A licence, for part 2 only.** Private nodes are a vCluster Platform feature. The Free tier includes them: you need an account, not a credit card. Part 1 needs no licence.

Only have one GPU machine? Steps 1 to 3 give you part 1 on their own, and `./05-demo/demo.sh 1` runs it.

## Versions

| Component | Version |
|---|---|
| vCluster (Standalone and every tenant cluster) | 0.37.0, Kubernetes v1.36.0 |
| HAMi | 2.10.0 |
| vLLM (team endpoints) | 0.32.0 |
| NVIDIA Dynamo | 1.6.0 |
| NVIDIA device plugin (inference cluster) | 0.20.1 |
| local-path-provisioner (inference cluster) | 0.0.37 |
| Models | Qwen2.5-1.5B-Instruct (chat), Qwen2.5-Coder-1.5B-Instruct (code), Qwen2.5-0.5B-Instruct (docs), Qwen3-0.6B (inference). All public, so no Hugging Face token. |

## Step 1: turn machine 1 into the control plane cluster

vCluster Standalone turns one Linux machine into a Kubernetes cluster without needing another cluster underneath. `joinNode` also makes the machine a worker, so it can run pods. Run everything on machine 1 as root.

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

[`02-hami/values.yaml`](02-hami/values.yaml) does two things. It pins HAMi's kube-scheduler image to the cluster's version (v1.36.0), because the chart's default mirror may not have that tag. It also sets `deviceSplitCount: 4`, so HAMi cuts the GPU into at most four portions, which is why the node now shows 4.

## Step 3: a tenant cluster for each team

Each team gets its own tenant cluster, with its own API server, CRDs and RBAC. Its pods run on machine 1 next to the other teams' pods. Each team then deploys one vLLM endpoint on its portion: 7,000 MiB for chat and code, 5,000 MiB for docs.

```bash
for t in chat code docs; do
  vcluster create team-$t -n team-$t --add=false --connect=false
  vcluster connect team-$t -n team-$t -- kubectl apply -f 03-team-clusters/$t.yaml
done

# The first start downloads the model into /data/models/team-<name> on machine 1
vcluster connect team-chat -n team-chat -- kubectl rollout status deploy/chat --timeout=20m
```

The deployments in [`03-team-clusters/`](03-team-clusters/) set `schedulerName: hami-scheduler`. vCluster copies each pod from the tenant cluster to the control plane cluster, where HAMi's scheduler places it on the GPU. Check what a team sees:

```bash
vcluster connect team-chat -n team-chat -- kubectl exec deploy/chat -- \
  nvidia-smi --query-gpu=name,memory.total --format=csv
# name, memory.total [MiB]
# NVIDIA L4, 7000 MiB
```

And what the machine sees, three engines on one L4, each sized to its portion:

```text
|    0   N/A  N/A           41035      C   VLLM::EngineCore                       6070MiB |
|    0   N/A  N/A           41379      C   VLLM::EngineCore                       6070MiB |
|    0   N/A  N/A           41633      C   VLLM::EngineCore                       4420MiB |
```

![One L4 with 23,034 MiB in portions: team-chat 7,000 MiB (vLLM uses 6,070), team-code 7,000 MiB (6,070), team-docs 5,000 MiB (4,420), 4,034 MiB free.](images/02-gpu-portions.png)

## Step 4: the inference cluster, with machine 2 as its private node

### 4a. Connect the CLI to vCluster Platform

```bash
vcluster platform login https://<your-platform-host> --access-key <your-access-key>
```

The demo used an existing vCluster Platform instance. If you don't have one, `vcluster platform start` installs vCluster Platform into the control plane cluster and walks you through activation. It installed fine on machine 1 but was never activated there, so that path is untested past the install.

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
vcluster connect inference -n inference -- vcluster token create --expires=2h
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

![Three team tenant clusters run on ai-factory-1, the shared node of the control plane cluster. The inference tenant cluster runs on ai-factory-2, a private node the control plane cluster does not list.](images/04-who-uses-which-machine.png)

### 4d. Storage, GPUs and Dynamo inside the inference cluster

Still with `KUBECONFIG=/root/inference.kubeconfig`:

```bash
# A default StorageClass for Dynamo's etcd and NATS
kubectl apply -f https://raw.githubusercontent.com/rancher/local-path-provisioner/v0.0.37/deploy/local-path-storage.yaml
kubectl patch storageclass local-path -p '{"metadata":{"annotations":{"storageclass.kubernetes.io/is-default-class":"true"}}}'

# The NVIDIA device plugin, for whole GPUs. It only runs on nodes with this label,
# which node feature discovery would normally set.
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
MACHINE_1_IP=$MACHINE_1_IP ./05-demo/make-kubeconfig.sh
./05-demo/demo.sh      # both parts; ./05-demo/demo.sh 1 or ./05-demo/demo.sh 2 for one part
```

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

![A request goes to the Dynamo frontend, then prefill on GPU 1, then decode on GPU 2. The same 1,475-token prompt takes 1.01 s the first time and 0.28 s the second.](images/05-one-request-two-gpus.png)

## What happens when a team asks for more than its portion

A test pod in `team-chat` with a 1,000 MiB portion allocates 600 MiB, then 1,000 MiB more:

```text
[HAMI-core ERROR (pid:1 thread=136919227430720 allocator.c:52)]: Device 0 OOM 1872756736 / 1048576000
this pod sees: NVIDIA L4, 1000 MiB
allocate 600 MiB: ok
allocate 1000 MiB more: CUDA out of memory. Tried to allocate 1000.00 MiB.
```

![HAMi's scheduler places the pod on a GPU with room for its portion. Inside the container, HAMi-core sits between the CUDA runtime and the driver, shows the portion as the whole card, and refuses allocations past it.](images/03-how-hami-enforces.png)

HAMi limits memory here, not compute. Add `nvidia.com/gpucores` to a pod's limits if you also want to cap its share of the GPU's compute.

## Things that broke along the way

- **Old installs fight for ports.** One server still had a restart-looping RKE2 cluster and an earlier Kubernetes install. Remove anything that already listens on the Kubernetes ports before step 1.
- **`nouveau` instead of the NVIDIA driver.** One L4 came up on the open-source `nouveau` driver. Blacklist it, install the NVIDIA driver and reboot.
- **HAMi's scheduler image.** Pin `kube-scheduler` to your cluster's exact version, as [`02-hami/values.yaml`](02-hami/values.yaml) does.
- **The NVIDIA runtime must be containerd's default** on every GPU machine (step 1 for machine 1, `postJoinCommands` for machine 2). Without it, GPU pods don't get the driver libraries.
- **The device plugin needs `nvidia.com/gpu.present=true`.** Without node feature discovery, nothing sets that label, and the plugin schedules nowhere.
- **Private nodes need the licence.** Without vCluster Platform, the inference cluster's control plane refuses to start and logs `you are trying to use a vCluster pro feature 'Private Nodes'`.
- **The Dynamo operator restarts.** It restarts once on first boot while it writes its webhook certificate, and that is expected. Over the next five days it restarted 25 more times. The last restart logged `leader election lost`: renewing its lease against the API server on machine 1 had timed out. Serving was not affected.
- **Qwen3 thinks before it answers.** [`ask.py`](05-demo/ask.py) sends `"chat_template_kwargs": {"enable_thinking": false}`. Without it, every answer starts with an empty `<think></think>` block.
- **The KV cache demo needs a new prompt on every run.** `demo.sh` puts a random number at the start of the long prompt. Otherwise the first send already hits the cache.

## Clean up

```bash
for c in team-chat team-code team-docs inference; do vcluster delete $c -n $c; done
```

## Security notes

The endpoints have no authentication. The team endpoints are ClusterIPs that only machine 1 can reach, and part 2 reaches Dynamo through a local port-forward. Before anyone else uses this setup, put a gateway with a key and a quota per team in front of the models.
