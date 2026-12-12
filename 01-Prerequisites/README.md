# K8s Prerequisites: The kubectl Troubleshooting Toolkit

## Table of Contents

- [1. The Toolkit at a Glance](#1-the-toolkit-at-a-glance)
- [2. Prepare Your Local kind Environment](#2-prepare-your-local-kind-environment)
- [3. Deploy the Lab Workloads](#3-deploy-the-lab-workloads)
- [4. kubectl get - Reading the Cluster State](#4-kubectl-get---reading-the-cluster-state)
- [5. kubectl describe - Deep Detail on One Object](#5-kubectl-describe---deep-detail-on-one-object)
- [6. kubectl get events - The Cluster Timeline](#6-kubectl-get-events---the-cluster-timeline)
- [7. kubectl logs - Part 1: Basics and Containers](#7-kubectl-logs---part-1-basics-and-containers)
- [8. kubectl logs - Part 2: Labels, Timestamps, Windows, Streaming](#8-kubectl-logs---part-2-labels-timestamps-windows-streaming)
- [9. kubectl exec - Running Commands in Containers](#9-kubectl-exec---running-commands-in-containers)
- [10. kubectl port-forward - Local Tunnels to Cluster Services](#10-kubectl-port-forward---local-tunnels-to-cluster-services)
- [11. kubectl auth can-i - Permission Questions Answered](#11-kubectl-auth-can-i---permission-questions-answered)
- [12. kubectl top - Live Resource Metrics](#12-kubectl-top---live-resource-metrics)
- [13. kubectl explain - Inline API Documentation](#13-kubectl-explain---inline-api-documentation)
- [14. kubectl diff - File vs Live State](#14-kubectl-diff---file-vs-live-state)
- [15. kubectl debug - Ephemeral Containers, Copies, and Nodes](#15-kubectl-debug---ephemeral-containers-copies-and-nodes)
- [16. k9s - The Terminal UI](#16-k9s---the-terminal-ui)
- [17. The Troubleshooting Decision Map](#17-the-troubleshooting-decision-map)
- [18. Cleanup](#18-cleanup)

---

## 1. The Toolkit at a Glance

Every later note in this series uses the same small set of kubectl commands to diagnose failures. This document is the hands-on refresher for them: each command is demonstrated against a local kind cluster with representative output. Output values, Pod names, IPs, timestamps, and version details vary between runs.

| Command | Use case | Where it matters later |
|---|---|---|
| `kubectl get` | List resources, read live manifests, extract fields | Every lab: the first look at state |
| `kubectl describe` | Detailed information about one object, including related **events** | Image pull errors (02), Pod scheduling (04) |
| `kubectl get events` | Namespace or cluster-wide timeline of recent events | Readiness failures, scheduling conflicts |
| `kubectl logs` | What a container process writes to stdout/stderr | Crashing Pods (03), config issues (08) |
| `kubectl exec` | Run a command inside a running container | Port ground truth (14), environment checks (08, 12) |
| `kubectl port-forward` | Temporary local tunnel to a selected Pod behind a Pod, Service, or Deployment target | Ingress isolation (16), port diagnosis (14) |
| `kubectl auth can-i` | Is this action authorized for the current or impersonated identity? | RBAC leaks (13) |
| `kubectl top` | Sampled CPU/memory usage for Pods and nodes | Resource investigation and capacity awareness |
| `kubectl explain` | Inline documentation for API resources and fields | Writing YAML without the docs open |
| `kubectl diff` | What would an apply-style change modify? | Safe change review before apply (11) |
| `kubectl debug` | Add diagnostic tooling, create a debug copy, or inspect a node | Distroless images, crashing containers, node-level issues |
| `k9s` | Interactive terminal UI for common cluster operations | Day-to-day cluster navigation |

Three principles govern the whole series:

1. **Read state, then act.** `get` shows object state; `describe` adds object details and related events; `logs` shows container output. Nearly every diagnosis uses these in some order.
2. **Impersonate, don't guess.** Permission and behaviour questions are answered against the live API (`auth can-i --as`), never from memory of YAML.
3. **Prefer non-invasive tools in production.** `get`, `describe`, `events`, `logs`, `top`, `explain`, `diff`, and `auth can-i` do not modify workload objects. `exec` runs inside a workload container; `debug` may add an ephemeral container, create a debug copy, or create a privileged node-debug Pod. Use these operations deliberately, and prefer `debug --copy-to` when the original Pod must remain unchanged.

---

## 2. Prepare Your Local kind Environment

### Prerequisites

Install Docker, kind, and kubectl. Verify:

```bash
docker version
kind version
kubectl version --client
```

### Create a kind cluster

This lab uses a separate cluster so it does not interfere with other labs:

Save this as `kind-config.yaml` in your lab directory:

```yaml
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
  - role: control-plane
  - role: worker
  - role: worker
```

Create the three-node cluster:

```bash
kind create cluster --name prereq-lab --config kind-config.yaml
kind get clusters
kubectl cluster-info --context kind-prereq-lab
kubectl get nodes -o wide
```

### Set up the `k` alias and shell completion

Most short-form examples use the alias `k=kubectl`. Set it up now; examples may also use the full `kubectl` command for clarity.

```bash
alias k=kubectl
echo 'alias k=kubectl' >> ~/.bashrc  # make it permanent
```

Enable tab completion (pick your shell - this is the single biggest speedup for the whole series):

```bash
# bash
source <(kubectl completion bash)
echo 'source <(kubectl completion bash)' >> ~/.bashrc
echo 'complete -o default -F __start_kubectl k' >> ~/.bashrc

source ~/.bashrc  # Reload your Bash configuration
```

Test: type `k get po<TAB>` - it completes to `pods`. With the alias configured, `k get deploy<TAB>` completes to `deployments.apps`.

### Understand the kubeconfig basics you will rely on

```bash
# Which cluster am I talking to?
kubectl config current-context

# All known contexts
kubectl config get-contexts

# Switch (used in later labs)
kubectl config use-context kind-prereq-lab
```

Cluster operations performed by kubectl generally use HTTPS requests to the API server selected by your current kubeconfig context and authenticated with the configured credentials. Some commands and shell features are client-side, so do not assume every kubectl subcommand contacts the API server.

### Create the lab namespaces

The labs use two namespaces - `dev` for exec/multicontainer work and `uat` for the notes-app style workloads, matching the source walkthroughs:

```bash
kubectl create namespace dev
kubectl create namespace uat
kubectl get namespaces
```

---

## 3. Deploy the Lab Workloads

### The app image

The labs use a tiny web server that renders the `MESSAGE` environment variable into its home page on port 3000.

Create a directory `env-app/` with a `Dockerfile`:

```dockerfile
FROM busybox:1.36
WORKDIR /www
CMD ["sh", "-c", "printf '%s\\n' \"$MESSAGE\" > /www/index.html && echo 'notes-app started' && echo 'App is running on port 3000' && exec httpd -f -p 3000 -h /www"]
```

Build and load into the cluster:

```bash
docker build -t prereq-lab/env-app:v1 env-app/
kind load docker-image prereq-lab/env-app:v1 --name prereq-lab
```

### Workload 1: the notes-app (two replicas, in uat)

The `get`/`describe`/`logs`/`port-forward`/`explain`/`diff` labs use this. 

Save as `01-notes-app.yaml`:

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: notes-app-deployment
  namespace: uat
  labels:
    app: notes-app
spec:
  replicas: 2
  selector:
    matchLabels:
      app: notes-app
  template:
    metadata:
      labels:
        app: notes-app
    spec:
      containers:
        - name: notes-app
          image: prereq-lab/env-app:v1
          imagePullPolicy: IfNotPresent
          env:
            - name: MESSAGE
              value: "Note Keeper v1"
          ports:
            - containerPort: 3000
          resources:
            requests:
              cpu: 100m
              memory: 32Mi
            limits:
              cpu: 250m
              memory: 64Mi
---
apiVersion: v1
kind: Service
metadata:
  name: notes-app-deployment
  namespace: uat
spec:
  selector:
    app: notes-app
  ports:
    - port: 80
      targetPort: 3000
```

### Workload 2: a multicontainer pod (in dev)

The multicontainer-logs and exec labs use this: an nginx container plus a logger sidecar writing a line every 10 seconds. 

Save as `02-multi-container-pod.yaml`:

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: multi-container-pod
  namespace: dev
  labels:
    app: multi
spec:
  containers:
    - name: nginx-container
      image: nginx:alpine
      ports:
        - containerPort: 80
    - name: cron-logger
      image: busybox:1.36
      command: ["sh", "-c", "while true; do echo \"$(date -u +%Y-%m-%dT%H:%M:%SZ) - Regular log message.\"; sleep 10; done"]
```

### Workload 3: a log generator (in dev)

The timestamp/time-window labs need a pod producing a steady stream. 

Save as `03-logs-generator.yaml`:

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: logs-generator
  namespace: dev
  labels:
    app: generator
spec:
  containers:
    - name: generator
      image: busybox:1.36
      command: ["sh", "-c", "i=0; while true; do echo \"$i GET /api/v1/namespaces/default/pods/x$i 200\"; i=$((i+1)); sleep 1; done"]
```

### Workload 4: a distroless pod (in dev, for the debug lab)

A container with **no shell** - the kubectl debug lab's subject. To make the lab reproducible without relying on a registry image, build a tiny web server with **no shell and no diagnostic tools** - a two-stage Dockerfile that compiles a C web server and copies only the binary into an empty image. 

Save as `no-shell-app/Dockerfile`:

```dockerfile
FROM gcc:13 AS build
RUN printf '%s\n' \
  '#include <stdio.h>' \
  '#include <string.h>' \
  '#include <unistd.h>' \
  '#include <sys/socket.h>' \
  '#include <netinet/in.h>' \
  'int main(void) {' \
  '  int srv = socket(AF_INET, SOCK_STREAM, 0);' \
  '  int one = 1; setsockopt(srv, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);' \
  '  struct sockaddr_in a = {0};' \
  '  a.sin_family = AF_INET; a.sin_addr.s_addr = INADDR_ANY; a.sin_port = htons(3000);' \
  '  bind(srv, (struct sockaddr*)&a, sizeof a); listen(srv, 8);' \
  '  while (1) {' \
  '    int c = accept(srv, 0, 0);' \
  '    if (c < 0) continue;' \
  '    char buf[2048]; read(c, buf, sizeof buf - 1);' \
  '    const char* body = "Note Keeper (no-shell app)";' \
  '    char out[512];' \
  '    int n = snprintf(out, sizeof out,' \
  '      "HTTP/1.1 200 OK\\r\\nContent-Type: text/plain\\r\\nContent-Length: %zu\\r\\nConnection: close\\r\\n\\r\\n%s",' \
  '      strlen(body), body);' \
  '    write(c, out, n); close(c);' \
  '  }' \
  '}' > server.c
RUN gcc -static -O2 -o /server server.c

FROM scratch
COPY --from=build /server /server
CMD ["/server"]
```

```bash
docker build -t prereq-lab/no-shell-app:v1 no-shell-app/
kind load docker-image prereq-lab/no-shell-app:v1 --name prereq-lab
```

The image contains exactly one binary - no shell, no `ls`, nothing to exec into. The pod itself:

Save as `04-distroless-pod.yaml`:

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: distroless-debug-pod
  namespace: dev
  labels:
    app: distroless
spec:
  containers:
    - name: app
      image: prereq-lab/no-shell-app:v1
```

The teaching goal - `kubectl exec ... -- /bin/sh` failing because no usable shell exists, and `kubectl debug` providing a separate diagnostic shell - is fully reproducible this way. The custom `scratch` image is used so the lab does not depend on pulling a separate distroless image.

Apply everything and verify:

```bash
kubectl apply -f 01-notes-app.yaml
kubectl apply -f 02-multi-container-pod.yaml
kubectl apply -f 03-logs-generator.yaml
kubectl apply -f 04-distroless-pod.yaml
kubectl get pods -A
```

Representative selected rows from the output (the actual `-A` output also includes system Pods from namespaces such as `kube-system`):

```text
NAMESPACE     NAME                      READY   STATUS    RESTARTS   AGE
dev           distroless-debug-pod      1/1     Running   0          20s
dev           logs-generator            1/1     Running   0          25s
dev           multi-container-pod       2/2     Running   0          30s
uat           notes-app-deployment-xxx  1/1     Running   0          40s
uat           notes-app-deployment-yyy  1/1     Running   0          40s
```

---

## 4. kubectl get - Reading the Cluster State

### Listing everything in a namespace

```bash
k get all -n uat
```

```text
NAME                                       READY   STATUS    RESTARTS   AGE
pod/notes-app-deployment-d4fcc5ccd-5fl7z   1/1     Running   0          5m
pod/notes-app-deployment-d4fcc5ccd-n7nm8   1/1     Running   0          5m

NAME                           TYPE        CLUSTER-IP    EXTERNAL-IP   PORT(S)   AGE
service/notes-app-deployment   ClusterIP   10.96.x.x     <none>        80/TCP    5m

NAME                                    READY   UP-TO-DATE   AVAILABLE   AGE
deployment.apps/notes-app-deployment    2/2     2            2           5m

NAME                                             DESIRED   CURRENT   READY   AGE
replicaset.apps/notes-app-deployment-d4fcc5ccd   2         2         2       5m
```

`get all` lists a useful subset of common workload and service resources, such as Pods, Services, Deployments, ReplicaSets, StatefulSets, DaemonSets, and Jobs when present. It does **not** literally list every Kubernetes resource: for example, ConfigMaps, Secrets, PVCs, and many other kinds are not included. Use it as a quick overview, not a complete inventory.

### Across all namespaces

```bash
k get all -A          # every namespace
k get pods -A         # just pods, everywhere
```

For a busy cluster, start with the full namespace-aware list and then narrow it using labels, field selectors, or a specific namespace. Do not treat `grep -v Running` as a health check: it also matches normally completed Pods, and a `Running` Pod can still be unready.

### Namespaces and deployments

```bash
k get ns
```

Representative output - additional namespaces may appear depending on the cluster and installed add-ons:

```text
NAME              STATUS   AGE
default           Active   20m
dev               Active   18m
kube-node-lease   Active   20m
kube-public       Active   20m
kube-system       Active   20m
uat               Active   18m
```

```bash
k get -n uat deployments.apps
```

```text
NAME                    READY   UP-TO-DATE   AVAILABLE   AGE
notes-app-deployment    2/2     2            2           6m
```

`-n <namespace>` scopes namespaced resources. If you omit it, kubectl uses the namespace in the current context (commonly `default`, but it can be configured otherwise). A resource that appears missing may simply be in another namespace.

### The full manifest: `-o yaml`

```bash
k get -n uat deployments.apps notes-app-deployment -o yaml
```

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  creationTimestamp: "YYYY-MM-DDTHH:mm:ssZ"
  generation: 1
  labels:
    app: notes-app
  name: notes-app-deployment
  namespace: uat
  resourceVersion: "8757"
  uid: 7e486af6-f24e-4136-b259-f5e1513dac5f
spec:
  progressDeadlineSeconds: 600
  replicas: 2
  revisionHistoryLimit: 10
  selector:
    matchLabels:
      app: notes-app
  strategy:
    rollingUpdate:
      maxSurge: 25%
      maxUnavailable: 25%
    type: RollingUpdate
  template:
    metadata:
      labels:
        app: notes-app
    spec:
      containers:
        - image: prereq-lab/env-app:v1
          imagePullPolicy: IfNotPresent
          name: notes-app
          ports:
            - containerPort: 3000
              protocol: TCP
          resources:
            requests:
              cpu: 100m
              memory: 32Mi
            limits:
              cpu: 250m
              memory: 64Mi
```

The live YAML represents the object returned by the API server, including metadata, defaulted fields, and other server-managed fields that may not have appeared in the original manifest. The output can also contain status and managed fields, depending on the resource and output. The example above is abbreviated. Use the live object as the source of truth when comparing the manifest you intended to apply with the state currently stored in the cluster.

### Filtering: grep vs JSONPath

Two ways to extract one fact:

```bash
# grep - quick, but matches across the whole document
k get -n uat deployments.apps notes-app-deployment -o yaml | grep replicas

# JSONPath - precise, addresses the exact field
k get -n uat deployments.apps notes-app-deployment \
  -o jsonpath="{.spec.replicas}"
```

```text
2
```

JSONPath syntax: `.spec.replicas` walks the document; `{.items[*].metadata.name}` (with `-o jsonpath`) iterates lists. The JSONPath syntax is reusable, but the available field paths depend on the resource type. Learn the commonly used paths for the resources you troubleshoot regularly.

### Extracting container specifications

Containers are nested three levels deep: `spec.template.spec.containers`:

```bash
k get -n uat deployments.apps notes-app-deployment \
  -o jsonpath="{.spec.template.spec.containers}"
```

Representative abbreviated output:

```json
[{"image":"prereq-lab/env-app:v1","imagePullPolicy":"IfNotPresent","name":"notes-app","ports":[{"containerPort":3000,"protocol":"TCP"}],"resources":{"requests":{"cpu":"100m"}}}]
```

Prettify with `jq` when available:

```bash
k get -n uat deployments.apps notes-app-deployment \
  -o jsonpath="{.spec.template.spec.containers}" | jq
```

Or go straight for one field of the first container - the pattern used throughout later labs:

```bash
k get -n uat deployments.apps notes-app-deployment \
  -o jsonpath='{.spec.template.spec.containers[0].image}'
```

### Wide output and other useful forms

```bash
k get pods -n uat -o wide                        # adds Pod IP and node placement details
k get svc -A                                     # all services, all namespaces
k get pods -n uat -w                             # watch: live stream of state changes in uat
k get events -n uat --sort-by='.lastTimestamp'   # ascending timeline; latest rows at the end
```

### The `get` habits that pay off later

| Habit | Command | Why |
|---|---|---|
| Always name the namespace explicitly | `k get pods -n uat` | Eliminates "wrong namespace" confusion |
| Prefer `-o jsonpath` over grep for fields | one fact, no noise | Scripts and repeated checks stay correct |
| Use `-o wide` when placement matters | node + IP columns | Placement bugs (volumes, nodes) live there |
| Use `-w` while changing things | live confirmation | You see the new Pod before you look for it |

---

## 5. kubectl describe - Deep Detail on One Object

### Basic syntax and node detail

```bash
kubectl describe <resource-type> <resource-name>
```

List nodes first, then describe one:

```bash
k get nodes
NODE=$(k get nodes -o jsonpath='{.items[0].metadata.name}')
k describe node "$NODE"
```

Key sections of the node output (abbreviated; names, addresses, and resource values are representative):

```text
Name:               prereq-lab-control-plane
Roles:              control-plane
Labels:             kubernetes.io/hostname=prereq-lab-control-plane
Taints:             node-role.kubernetes.io/control-plane:NoSchedule
Unschedulable:      false
Conditions:
  Type                 Status  Reason
  MemoryPressure       False   KubeletHasSufficientMemory
  DiskPressure         False   KubeletHasNoDiskPressure
  PIDPressure          False   KubeletHasSufficientPID
  Ready                True    KubeletReady
Addresses:
  InternalIP:  172.18.0.2
  Hostname:    prereq-lab-control-plane
Capacity:
  cpu:              8
  memory:           8Gi
Allocatable:
  cpu:              8
  memory:           7.8Gi
Allocated resources:
  Resource          Requests      Limits
  cpu               900m (11%)    1 (13%)
  memory            1140Mi (14%)   1600Mi (20%)
Events:
  Type    Reason                  Age   From      Message
  ----    ------                  ----  ----      -------
  Normal  NodeHasSufficientMemory 60m   kubelet   Node status is now: NodeHasSufficientMemory
  Normal  NodeReady               60m   kubelet   Node is ready
```

What to read, in order: **Taints** (what repels pods), **Conditions** (memory/disk/PID pressure), **Allocated resources** (how full the node is), **Events** (the node's own lifecycle timeline). A node under `MemoryPressure: True` explains pods being evicted or failing to schedule without any pod-level clue.

### Describing a pod - the troubleshooting workhorse

```bash
POD=$(k get pod -n uat -l app=notes-app -o jsonpath='{.items[0].metadata.name}')
k describe -n uat pod "$POD"
```

The output contains, in order:

| Section | What to look for |
|---|---|
| Labels / Annotations | What selects this pod; applied-configuration history |
| IP / Node | Placement and address (compare with endpoints in port labs) |
| Containers → State, Restart Count, Image | Is the container Running? Pulling? Crashed? |
| Conditions (PodScheduled, Initialized, Ready) | Which lifecycle stage is failing |
| Volumes | What the pod claims to mount |
| **Events** | **The story of the pod's recent life - read this first in an incident** |

The events section on a healthy pod:

```text
Events:
  Type    Reason     Age   From                    Message
  ----    ------     ----  ----                    -------
  Normal  Scheduled  6m    default-scheduler       Successfully assigned uat/notes-app-deployment-d4fcc5ccd-5fl7z to prereq-lab-worker
  Normal  Pulled     6m    kubelet                 Container image "prereq-lab/env-app:v1" already present on machine
  Normal  Created    6m    kubelet                 Created container notes-app
  Normal  Started    6m    kubelet                 Started container notes-app
```

On a broken pod, the same section carries the diagnosis - this is where `describe` earns its place in every later lab (image pull failures in `02-Image-Pull-Errors.md`, scheduling failures in `04-Pending-Pods.md`, probe failures in `05`, attach errors in `17`).

> `describe` is a read-only diagnostic command: it does not modify the Kubernetes object. It is generally low-risk in production, but its output may contain sensitive configuration details, and repeated large-scale queries can add API-server load. Use it before corrective actions, while following your cluster's access and data-handling policies.

### The resource-shortcut form

`describe` accepts `type/name`:

```bash
k describe -n monitoring pod/grafana-68cd584679-jrwd5  # any namespace's pod
k describe -n uat deployment/notes-app-deployment
```

### `get events` vs the describe events section

`describe` shows events **for that object**; `k get events` shows the namespace. Both matter: describe answers "what happened to this pod", get events answers "what happened around the same time to anything" - which is how you catch correlated failures (a node problem showing up across many pods).

---

## 6. kubectl get events - The Cluster Timeline

### Reading events for a namespace

```bash
k get events -n uat
```

```text
LAST SEEN   TYPE     REASON              OBJECT
6m          Normal   Scheduled           pod/notes-app-deployment-d4fcc5ccd-5fl7z
6m          Normal   Pulling             pod/notes-app-deployment-d4fcc5ccd-5fl7z
6m          Normal   Pulled              pod/notes-app-deployment-d4fcc5ccd-5fl7z
6m          Normal   Created             pod/notes-app-deployment-d4fcc5ccd-5fl7z
6m          Normal   Started             pod/notes-app-deployment-d4fcc5ccd-5fl7z
6m          Normal   ScalingReplicaSet   deployment/notes-app-deployment
```

The API does not guarantee that an unsorted event list is chronological. Sort explicitly when reconstructing a timeline. `--sort-by` sorts in ascending order (oldest to newest for this field); use `tail` to focus on the most recent rows:

```bash
k get events -n uat --sort-by='.lastTimestamp'
k get events -n uat --sort-by='.lastTimestamp' | tail -n 20
```

Event timestamps can be represented by different fields across Kubernetes event formats and versions. If a field is empty in your cluster, inspect the event object with `-o yaml` and sort using a populated timestamp field.

### The two event types

| TYPE | Meaning | Examples |
|---|---|---|
| `Normal` | Expected lifecycle progress | `Scheduled`, `Pulling`, `Pulled`, `Created`, `Started`, `SuccessfulCreate` |
| `Warning` | Something needs attention | `FailedScheduling`, `Unhealthy` (probe failures), `Failed` (mount/exec errors), `BackOff` (crash loops) |

Triage by type, then read the message:

```bash
k get events -n uat --sort-by='.lastTimestamp' | grep -i warning
```

### Reading a warning properly

A Warning event has a reason and a message. Depending on the kubectl version and output format, the default table may not display all event details. Use `-o yaml` or `describe` to inspect the complete event message. For example, a probe failure:

```text
LAST SEEN   TYPE      REASON      OBJECT
30s         Warning   Unhealthy   pod/notes-app-deployment-d4fcc5ccd-5fl7z
```

with the message visible in the full-width output:

```text
Readiness probe failed: Get "http://10.244.0.5:3000/api/health": dial tcp 10.244.0.5:3000: connect: connection refused
```

That single message contains: which probe, which protocol/path, which IP:port, and the network-level failure. This is exactly the string you will chase in `05-Case-of-the-Missing-Pods.md` (readiness) and `14-Port-Mania.md` (port mismatch).

### Events from `describe`, correlated

```bash
k describe deployment -n uat notes-app-deployment
```

```text
Events:
  Type    Reason             Age   From                   Message
  ----    ------             ----  ----                   -------
  Normal  ScalingReplicaSet  8m    deployment-controller  Scaled up replica set to 2
```

Deployment-level events show controller actions (`ScalingReplicaSet`); the *pod's* describe shows the consequences. Reading both for the same incident gives you cause and effect.

### Field selectors - events for one object only

```bash
k get events -n uat \
  --field-selector involvedObject.name=notes-app-deployment-d4fcc5ccd-5fl7z
```

This narrows the namespace-wide feed to one object - often faster than scrolling `describe` output on a noisy namespace.

> Events are short-lived cluster records, not durable application logs. Their retention is controlled by API-server configuration (commonly about one hour by default). They can remain available across an ordinary API-server restart while stored in the cluster datastore, but they eventually expire and should not be treated as an audit trail. API-server audit logging is a separate feature and must be configured.

---

## 7. kubectl logs - Part 1: Basics and Containers

### Basic log retrieval

Logs are often the first diagnostic after `describe` - the application's own account of what happened:

```bash
k logs -n uat notes-app-deployment-d4fcc5ccd-5fl7z
```

```text
notes-app started
App is running on port 3000
```

(the env-app writes these startup lines before starting BusyBox httpd; real apps print their own startup diagnostics)

Syntax: `kubectl logs [-n namespace] <pod> [-c container] [flags]`. Container flags are covered below.

### Multicontainer pods: the ambiguity problem

```bash
k logs -n dev multi-container-pod
```

```text
error: a container name must be specified for pod multi-container-pod,
choose one of: [nginx-container cron-logger]
```

A 2/2 pod has two containers, each with its own log stream. The error message itself lists your options - kubectl will not guess.

### All containers at once

```bash
k logs -n dev multi-container-pod --all-containers
```

```text
/docker-entrypoint.sh: Configuration complete; ready for start up
YYYY/MM/DD 10:05:00 [notice] 1#1: nginx/1.27.4
...nginx startup...
YYYY-MM-DDTHH:05:00+00:00 - Regular log message.
YYYY-MM-DDTHH:05:10+00:00 - Regular log message.
```

Both streams are interleaved. That is the trade-off: one command, but you must mentally separate sources - the nginx lines and the logger lines have distinct shapes, but similar apps would not.

### One container precisely: `-c`

First discover the container names from the pod spec:

```bash
k get pod -n dev multi-container-pod -o jsonpath='{.spec.containers[*].name}'
```

```text
nginx-container cron-logger
```

Then target one:

```bash
k logs -n dev multi-container-pod -c nginx-container
```

```text
/docker-entrypoint.sh: Launching /docker-entrypoint.d/10-listen-on-ipv6-by-default.sh
YYYY/MM/DD 10:05:00 [notice] 1#1: using the "epoll" event method
YYYY/MM/DD 10:05:00 [notice] 1#1: start worker processes
```

```bash
k logs -n dev multi-container-pod -c cron-logger
```

```text
YYYY-MM-DDTHH:05:00+00:00 - Regular log message.
YYYY-MM-DDTHH:05:10+00:00 - Regular log message.
YYYY-MM-DDTHH:05:20+00:00 - Regular log message.
```

**The rule for real incidents:** when diagnosing one container, always use `-c`. `--all-containers` is for quick sweeps ("is *anything* erroring?"), not root-cause work - mixed streams bury the one line that matters.

### When the container is restarting: `--previous`

Not in the source walkthrough, but essential and used constantly in `03-Crashing-Pod.md`:

```bash
k logs -n dev <pod-name> --previous     # logs of the LAST TERMINATED instance
```

A Pod in `CrashLoopBackOff` repeatedly fails to start successfully. Kubernetes applies restart backoff, so the delay between restart attempts can increase rather than remaining a few seconds. Plain `k logs` shows the current container instance's logs, which may be empty or unavailable. `--previous` shows the immediately preceding terminated instance's logs when they are still available. For a multi-container Pod, add `-c <container>` to inspect the correct container. No output at all, together with a restart count that keeps increasing, can mean the container exits before producing logs (see `07-Create-Container-Errors.md`).

### init containers

Logs of init containers need explicit targeting too:

```bash
k logs <pod> -c <init-container-name>   # works like any container
```

A pod stuck in `Init:0/2` is debugged by reading the init container's logs with `-c`. Without an explicit container name, kubectl may select an application container instead of the init container, or report that the selected container has not started.

---

## 8. kubectl logs - Part 2: Labels, Timestamps, Windows, Streaming

### Logs from many pods at once: the label selector

Two replicas of notes-app share the label `app=notes-app`. Verify it:

```bash
k get deployments.apps -n uat notes-app-deployment \
  -o jsonpath='{.spec.template.metadata.labels}'; echo
```

```text
{"app":"notes-app"}
```

Then fetch logs from **both pods in one command** with `-l`:

```bash
k logs -n uat -l app=notes-app
```

Representative abbreviated output:

```text
App is running on port 3000
App is running on port 3000
```

(One block per matching pod, in unspecified order - with `--prefix` kubectl labels each block with the pod name.)

The label-selector form scales to any replica count and any number of deployments sharing a label - the standard way to inspect a whole tier during an incident. When following logs from more than the default allowed number of matching Pods, increase `--max-log-requests` deliberately:

```bash
k logs -n uat -l app=notes-app --prefix --timestamps
# For a larger selector result set, set an appropriate limit:
k logs -n uat -l app=notes-app -f --prefix --timestamps --max-log-requests=20
```

### Timestamps

Application logs often omit timestamps. The container runtime still knows them - `--timestamps` surfaces the metadata:

```bash
k logs -n uat -l app=notes-app --timestamps
```

```text
YYYY-MM-DDTHH:05:00.123456789Z App is running on port 3000
```

With the log generator (a line per second), the effect is obvious:

```bash
k logs -n dev logs-generator --timestamps --since=5s
```

```text
YYYY-MM-DDTHH:mm:01.000000123Z 41 GET /api/v1/namespaces/default/pods/x41 200
YYYY-MM-DDTHH:mm:02.000000234Z 42 GET /api/v1/namespaces/default/pods/x42 200
...
```

Correlating app logs with `k get events` (Section 6) requires timestamps on both - make `--timestamps` your default for incident work.

### Time windows: `--since` and `--since-time`

```bash
k logs -n dev logs-generator --since=5s                         # last 5 seconds
k logs -n dev logs-generator --since=10m                        # last 10 minutes
k logs -n dev logs-generator --since=1h                         # last hour
k logs -n dev logs-generator --since-time=YYYY-MM-DDTHH:mm:ssZ  # absolute cutoff
```

`--since=5s` on the generator shows only the newest lines - the standard narrowing move when a pod logs heavily and you know roughly *when* the problem started:

```text
96 GET /api/v1/namespaces/default/pods/x96 200
97 GET /api/v1/namespaces/default/pods/x97 200
98 GET /api/v1/namespaces/default/pods/x98 200
```

### Streaming: `--follow`

Plain `k logs` is a snapshot - output as it exists at execution time. `-f`/`--follow` keeps the stream open:

```bash
k logs -n dev logs-generator -f
```

```text
99 GET /api/v1/namespaces/default/pods/x99 200
100 GET /api/v1/namespaces/default/pods/x100 200
101 GET /api/v1/namespaces/default/pods/x101 200
^C
```

New lines appear as the app writes them; Ctrl+C ends it. Combine everything for the full incident stream:

```bash
k logs -n uat -l app=notes-app -f --timestamps --prefix
```

| Flag combination | Use |
|---|---|
| `k logs <pod>` | Quick look at the current state |
| `k logs <pod> -f` | Live debugging, watch behaviour while acting |
| `k logs <pod> -n <ns> -c <container> --previous` | Crash diagnosis - the dead run's output |
| `k logs -l app=x` | Whole tier at once |
| `-l app=x -f --timestamps` | Incident monitoring across replicas |

> Log retention is controlled by kubelet/container-runtime log rotation settings. Common kubelet defaults are a 10MiB maximum log file size and 5 files per container, but cluster configuration can differ. Old output can disappear after rotation or container cleanup; `--previous` requests logs from the immediately previous terminated container instance when they are still available. For durable retention and cross-Pod correlation, ship logs to a centralized logging system.

---

## 9. kubectl exec - Running Commands in Containers

### Purpose and basic syntax

`kubectl exec` runs a command inside a **running container** - the same capability as `docker exec`, through the API server and kubelet. It is how you inspect the *inside* of a container: files, environment, listening ports, network reachability.

```bash
kubectl exec [-n namespace] <pod> [-c container] -- <command> [args...]
```

The `--` separates kubectl's flags from the command to run - always include it.

### Single commands

```bash
k exec -n dev multi-container-pod -- ls
```

(uses the `kubectl.kubernetes.io/default-container` annotation when present; otherwise it uses the first regular container in the Pod spec)

```text
bin
boot
dev
docker-entrypoint.d
...
usr
var
```

### Interactive shells: `-it`

`-i` keeps stdin open, `-t` allocates a terminal - together they give you a shell:

```bash
k exec -n dev multi-container-pod -it -c nginx-container -- /bin/sh
```

```text
/ # ls
bin  boot  dev  docker-entrypoint.d  etc  home  lib  ...
/ # cat /usr/share/nginx/html/index.html
<!DOCTYPE html>
<html>
<head><title>Welcome to nginx!</title></head>
<body><h1>Welcome to nginx!</h1>...</body>
</html>
/ # exit
```

The shell you get depends on what exists in the selected container image. Debian-based images commonly provide `/bin/bash` and `/bin/sh`, while Alpine and BusyBox images commonly provide `/bin/sh` but not Bash. The `nginx:alpine` container in this lab should therefore use `/bin/sh`. Minimal images may also lack tools such as `netstat`, `nc`, `wget`, or `curl`; check what is actually installed before relying on a command.

### The workhorse patterns from later labs

These single-command forms are the ones the whole series leans on:

```bash
# Environment ground truth (08-Config-Out-of-Date, 12-enableServiceLinks)
k exec <pod> -n <ns> -- printenv | grep MESSAGE

# Listening-port ground truth (14-Port-Mania)
k exec <pod> -n <ns> -- netstat -tln

# Self-test: can the app serve itself?
k exec <pod> -n <ns> -- wget -qO- http://localhost:3000

# Connectivity probes (15-NetworkPolicies)
k exec <pod> -n <ns> -- nc -zv -w 2 api-svc 80
```

### Ambiguity and the `-c` rule

Same as logs: multicontainer pods require `-c` when the command targets a specific container. For a 2/2 pod:

```bash
k exec -n dev multi-container-pod -c cron-logger -- ps
```

```text
PID   USER     TIME  COMMAND
1     root     0:00  sh -c while true; do echo ...
12    root     0:00  ps
```

Each container has its own process and mount namespaces by default, while containers in a Pod share the Pod network namespace (one Pod IP). A Pod can opt into process-namespace sharing, and `kubectl debug --target` can request target-process visibility when the runtime supports it. That asymmetry is exactly why `ps` in one container does not show the other's processes (and why `kubectl debug --target` exists - Section 15).

### Production discipline

- `exec` runs **inside the workload's containers** with the workload's privileges. A bad command can kill the process, fill the disk, or disturb the app.
- **Prefer read-only inspection commands**: `printenv`, `cat`, `ls`, and `netstat`. Use `wget`/`curl` only against known safe GET endpoints, such as a health or root endpoint. Do not assume every application endpoint is read-only. Avoid installing packages or editing files in production containers.
- When separate diagnostic tooling is needed, consider `kubectl debug` (Section 15). An ephemeral container does not replace or modify the application container, but it does modify the Pod's ephemeral-container state and consumes resources. If the original Pod object must remain unchanged, consider `--copy-to` after reviewing the copy's configuration and side effects.
- Non-interactive single commands (`k exec -- printenv`) are safer than interactive shells: they finish and exit on their own.

> `exec` requires a running target container. If it is currently terminated or restarting, there may be no running process to exec into; inspect `describe` and use `logs --previous` for the immediately previous terminated instance when available.

---

## 10. kubectl port-forward - Local Tunnels to Cluster Services

### Why it exists

`ClusterIP` Services are normally reachable from within the cluster network. When you need to test one from your machine - without a NodePort, LoadBalancer, or Ingress - `port-forward` opens a temporary tunnel from a local port through the Kubernetes control plane to a selected Pod port.

```bash
kubectl port-forward [-n namespace] <type>/<name> <local-port>:<remote-port>
```

### The notes-app example

The service listens on port 80 in-cluster and forwards to the pods' port 3000. Verify the config first:

```bash
k get svc -n uat notes-app-deployment -o yaml
```

```yaml
spec:
  clusterIP: 10.96.x.x
  ports:
    - port: 80
      protocol: TCP
      targetPort: 3000
  selector:
    app: notes-app
  type: ClusterIP
```

Forward local port 8000 → Service port 80 (kubectl selects one backing Pod):

```bash
k port-forward -n uat svc/notes-app-deployment 8000:80
```

```text
Forwarding from 127.0.0.1:8000 -> 3000
```

Read that line carefully - it shows the *effective Pod-side destination*. You asked for the Service's port 80; kubectl selected a backing Pod and forwards to its target port 3000. This line is a diagnostic tool in its own right: in `14-Port-Mania.md`, a mismatch here (`-> 8000` when the app listens on 80) is the smoking gun.

Test it (second terminal):

```bash
curl -sS -w '\nHTTP %{http_code}\n' http://localhost:8000/
```

```text
Note Keeper v1
HTTP 200
```

### Properties that matter

- **It is temporary.** The tunnel lives only while the command runs. Ctrl+C tears it down; the next invocation re-establishes it (possibly picking a different backend pod).
- **Bind address is local by default** (`localhost`). kubectl attempts to bind to both `127.0.0.1` and `::1`. Using `--address=0.0.0.0` listens on all IPv4 interfaces and may expose the forwarded port to other machines that can reach your host. Do this deliberately, never casually.
- **Target types:** `pod/<name>`, `svc/<name>`, and `deployment/<name>` are supported. For a Service or Deployment target, kubectl selects a backing Pod; the tunnel is not a test of the Service ClusterIP load-balancing path.
- **It bypasses Ingress rules and does not exercise normal Service ClusterIP load balancing** - the tunnel reaches one selected backend Pod. Excellent for isolating what a backend serves; unsuitable for load testing or validating load distribution.

### The diagnostic pattern from later labs

```bash
# Terminal 1: the tunnel
k port-forward -n ingress-lab svc/techy-service 4444:80
# Forwarding from 127.0.0.1:4444 -> 3000

# Terminal 2: test both the root and the prefixed path     
curl -sS -w '\nHTTP %{http_code}\n' http://localhost:4444/       # test the backend root path
curl -sS -w '\nHTTP %{http_code}\n' http://localhost:4444/techy  # test the prefixed path, if Ingress forwards it unchanged
```

This pair helps isolate Ingress problems from application problems. However, the exact path received by the backend depends on the Ingress path rule and any rewrite configuration. Test the path that the Ingress actually forwards after applying its rewrite behavior - do not assume every Ingress forwards `/techy` unchanged.
### Common port-forward errors

| Error | Meaning | Fix |
|---|---|---|
| `Unable to forward request: no pods` | No matching or usable Pod was selected (for example, the Service selector matches no Pods, or no suitable Pod is running) | Check the Service selector, matching Pods, Pod status, and endpoints before retrying (05, 14) |
| `bind: address already in use` | Local port taken | Pick another local port |
| Forwarding line shows the wrong `-> port` | `targetPort` mismatch | Fix the Service (14-Port-Mania) |
| Connection drops on pod restart | Forward pinned to a dying pod | Re-run the command |

### Two related tricks

```bash
# Forward to a specific pod (pin one replica)
k port-forward -n uat pod/<pod-name> 8000:3000

# Create a service-account token when needed (use sparingly, store safely)
kubectl -n <namespace> create token <service-account-name>
```

---

## 11. kubectl auth can-i - Permission Questions Answered

### The question and the answer

`kubectl auth can-i` asks the API server's authorization system whether a subject may perform an action. The answer reflects the configured authorization chain; when RBAC is enabled, RBAC grants are part of that decision:

```bash
# For yourself
k auth can-i list pods -n monitoring
```

```text
yes
```

Confirm who "yourself" is:

```bash
k auth whoami
```

```text
ATTRIBUTE   VALUE
Username    kubernetes-admin
Groups      [system:masters system:authenticated]
```

This is representative output for a typical kind administrator context. Your actual username and groups depend on the credentials configured in your kubeconfig.

### Verb + resource, optionally namespaced

```bash
k auth can-i get pods -n uat            # yes
k auth can-i delete pods -n uat         # depends on your roles
k auth can-i create deployments -n uat
k auth can-i get secrets -n uat         # the sensitive one to check
```

Default checks apply to the current user; `--as` and `--as-group` impersonate others. Your identity needs permission to impersonate the requested user, group, or ServiceAccount; administrator kubeconfigs commonly have this permission:

```bash
k auth can-i get pods -n uat --as=jane
k auth can-i get secrets -n top-secret --as=Bob --as-group=interns
```

Service accounts are impersonated with the username `system:serviceaccount:<namespace>:<name>`:

```bash
k auth can-i delete pods -n default \
  --as=system:serviceaccount:default:default
```

```text
no
```

### The two flags that make it a diagnostic tool

```bash
# Ask the API server to enumerate this subject's rules
k auth can-i --list --as=Bob --as-group=interns
```

```text
Resources   Verbs
pods        [get watch list]
```

```bash
# Verbosity: watch the actual API call (SelfSubjectAccessReview)
k auth can-i get pods -n uat --as=jane -v=10 2>&1 | grep -i "selfsubject"
```

```text
POST https://<apiserver>:6443/apis/authorization.k8s.io/v1/selfsubjectaccessreviews 201 Created
```

`--list` asks the API server to enumerate the subject's rules (including the combined RBAC grants when RBAC is used). Some authorization mechanisms cannot provide a complete rule list, so treat it as a useful summary rather than proof that every possible permission is displayed. `-v=10` is the "show your work" view for inspecting the access-review request.

### Read the rest of the story

`auth can-i` answers whether - to find *why*, inspect the RBAC objects:

```bash
k get role pod-reader -n default -o yaml  # the rules
k get rolebindings -n default             # who holds them
k get clusterrolebindings                 # the cluster-wide ones - audit these
```

That chain - check, list, inspect - is the full workflow of `13-Interns-can-see-our-Secrets.md`.

### The mental model

Kubernetes RBAC is **allow-only**: Roles and ClusterRoles grant permissions, and there are no RBAC deny rules. Grants are additive - a subject receives the union of permissions granted by all applicable RoleBindings and ClusterRoleBindings. This describes the RBAC authorizer; the API server may also have other authorization mechanisms configured.

---

## 12. kubectl top - Live Resource Metrics

### The requirement: a metrics backend

`kubectl top` reads from the **metrics-server** (a separate component that scrapes kubelets and serves aggregated CPU/memory). Values are sampled rather than instantaneous, and the first metrics may take time to appear. kind clusters do not include metrics-server by default; `k top` fails until it is installed:

```bash
k top nodes
```

```text
error: Metrics API not available
```

Install metrics-server on kind (downloads a manifest and image - needs network):

```bash
METRICS_SERVER_VERSION="v0.9.1"

kubectl apply -f "https://github.com/kubernetes-sigs/metrics-server/releases/download/${METRICS_SERVER_VERSION}/components.yaml"
# On a local kind cluster, metrics-server may need to skip kubelet certificate verification because the kubelet certificates are not trusted by metrics-server by default. This is a lab-only workaround; do not use it as a production security setting:
kubectl patch deployment metrics-server -n kube-system --type='json' -p='[{"op":"add","path":"/spec/template/spec/containers/0/args/-","value":"--kubelet-insecure-tls"}]'
# Optional: watch the Pod while it starts; press Ctrl+C when it is ready.
kubectl get pods -n kube-system -l k8s-app=metrics-server -w
```

Wait for the Deployment rollout to complete, then give metrics-server time to collect its first samples:

```bash
kubectl rollout status deployment/metrics-server -n kube-system
kubectl get pods -n kube-system -l k8s-app=metrics-server
sleep 30
kubectl top nodes
```

### `top nodes` - the cluster view

```bash
k top nodes
```

Representative output (percentages depend on node allocatable resources):

```text
NAME                        CPU(cores)   CPU%   MEMORY(bytes)   MEMORY%
prereq-lab-control-plane    130m         2%     933Mi           12%
prereq-lab-worker           82m          1%     1553Mi          19%
prereq-lab-worker2          65m          1%     1102Mi          14%
```

CPU is shown in cores (`130m` = 0.13 cores); memory is displayed in a human-readable byte unit (for example, `Mi`). The percentage columns are calculated against node allocatable resources. Enrich the base listing too - `get -o wide` adds IP, OS, kernel, runtime:

```bash
k get nodes -o wide
```

```text
NAME                      STATUS   ROLES           AGE   VERSION   INTERNAL-IP   OS-IMAGE              KERNEL   CONTAINER-RUNTIME
prereq-lab-control-plane  Ready    control-plane   60m   v1.35.x   172.18.0.2    Debian GNU/Linux 12   6.x      containerd://1.7.x
prereq-lab-worker         Ready    <none>          60m   v1.35.x   172.18.0.3    Debian GNU/Linux 12   6.x      containerd://1.7.x
prereq-lab-worker2        Ready    <none>          60m   v1.35.x   172.18.0.4    Debian GNU/Linux 12   6.x      containerd://1.7.x
```

### `top pods` - the pod view

```bash
k top pods -n kube-system
```

Representative abbreviated output - a three-node kind cluster normally has multiple kube-proxy Pods and may have multiple CoreDNS Pods:

```text
NAME                             CPU(cores)   MEMORY(bytes)
coredns-69f9c977-6lfhh           2m           16Mi
kube-proxy-5rhnl                 1m           22Mi
metrics-server-69fb86c66-fdw25   3m           20Mi
```

```bash
k top pods -n uat               # your workload's consumption
k top pods -A --sort-by=memory  # the memory hogs of the whole cluster
```

### `get` vs `top` - different questions

| Command | Answers | Derived from |
|---|---|---|
| `k get pods` | Is it running? Restarted? Since when? | Object status (API server) |
| `k top pods` | What is it consuming right now? | Live metrics (metrics-server) |

The pair answers different questions: `get` shows declared requests/limits and Pod status; `top` shows sampled current usage. A container approaching its memory limit may be OOM-killed when it exceeds that limit, but metrics are sampled and do not guarantee advance warning. The scheduler places Pods using requests and node allocatable capacity - not current `top` usage. Use `describe node` and scheduling events to investigate `FailedScheduling`; use `top` to understand current consumption.

### Reading the numbers against requests/limits

Compare `top` output with the pod's resource declarations:

```bash
k get pod <name> -n <ns> -o jsonpath='{.spec.containers[*].resources}'; echo
```

Compare live usage from `top` with the Pod's declared requests and limits from `get`. Separately compare summed Pod requests with node allocatable capacity when investigating scheduling failures; `kubectl describe node` and `FailedScheduling` events are useful for that analysis. Do not infer scheduler decisions from live usage alone.

---

## 13. kubectl explain - Inline API Documentation

### The documentation tool in your terminal

`kubectl explain` displays schema documentation for API resources exposed by the Kubernetes API server selected by your current context. The available resource versions and fields depend on the cluster's API discovery and schema information:

```bash
k explain pods
```

```text
KIND:     Pod
VERSION:  v1

DESCRIPTION:
Pod is a collection of containers that can run on a host. This resource is
created by clients and scheduled onto hosts.

FIELDS:
  apiVersion <string>
    APIVersion defines the versioned schema of this representation...

  kind <string>
    Kind is a string value representing the REST resource this object
    represents...

  metadata <ObjectMeta>
    Standard object's metadata.

  spec <PodSpec>
    Specification of the desired behavior of the pod.

  status <PodStatus>
    Most recently observed status of the pod. Populated by the system.
    Read-only.
```

### Drilling into fields

Dot-notation walks the schema:

```bash
k explain pods.spec.containers
k explain pods.spec.containers.livenessProbe
k explain pods.spec.securityContext --recursive
```

`--recursive` expands every nested field at once - the complete hierarchy:

```text
FIELD: securityContext <PodSecurityContext>

FIELDS:
  fsGroup <integer>
  fsGroupChangePolicy <string>
  runAsGroup <integer>
  runAsNonRoot <boolean>
  runAsUser <integer>
  seLinuxOptions <SELinuxOptions>
      level <string>
      ...
  sysctls <[]string>
      name <string> -required-
      value <string> -required-
  ...
```

Fields marked `-required-` must be supplied for that schema. Other fields may be omitted, but a default is applied only where the API defines one; optional does not mean every field has a documented default.

### Why this beats memory in the labs

Writing YAML for later labs - affinity blocks, probe schemas, RBAC rules - is where typos happen:

```bash
k explain deployment.spec.template.spec.affinity.podAntiAffinity --recursive
k explain networkpolicy.spec.ingress
k explain statefulset.spec.volumeClaimTemplates
```

The explainer shows the field names and nesting exposed by the API server's schema. It can also work for **installed CRDs** when their schemas are discoverable:

```bash
k explain <plural-resource>.<group> [--recursive]
```

### Bonus: `k explain` vs `--dry-run`

Pair them when writing a manifest:

```bash
k explain pods.spec.containers.volumeMounts      # what the field means
kubectl apply --dry-run=client -f manifest.yaml  # perform client-side validation without persisting
```

`explain` answers "what fields and types does the schema expose?" A client-side dry run performs local validation; a server-side dry run also asks the API server to run applicable validation and admission without persisting the object. Use server-side dry run when admission policies or server-side schema validation matter.

---

## 14. kubectl diff - File vs Live State

### What it does

`kubectl diff -f <file>` asks the API server for a dry-run apply result and compares it with the live object, showing the proposed difference without persisting the change. Its behavior follows the apply mode and flags you use; do not treat the diff as proof that the rollout or application behavior will succeed:

```bash
kubectl diff -f <file>.yaml
```

### Set up the drift

The live deployment has 2 replicas. Create a file that says 3:

```bash
k get -n uat deployments.apps notes-app-deployment  # READY 2/2
```

Save as `05-notes-app-3replicas.yaml` - a copy of `01-notes-app.yaml` with:

```yaml
spec:
  replicas: 3
```

### The diff

```bash
kubectl diff -f 05-notes-app-3replicas.yaml
```

```diff
diff -u -N /tmp/LIVE-xxx/apps.v1.Deployment.notes-app-deployment /tmp/MERGED-xxx/apps.v1.Deployment.notes-app-deployment
--- /tmp/LIVE-xxx/...
+++ /tmp/MERGED-xxx/...
@@ -15,7 +15,7 @@
 spec:
   progressDeadlineSeconds: 600
-  replicas: 2
+  replicas: 3
   revisionHistoryLimit: 10
```

`-` is the live state, `+` is what apply would produce. One fact, exactly located.

### No differences

```bash
kubectl diff -f 01-notes-app.yaml
```

(empty output, exit code 0 - the file matches the cluster; nothing would change)

### Exit codes - the scripting contract

| Exit code | Meaning |
|---|---|
| 0 | No differences |
| 1 | Differences found (would change) |
| >1 | Error (unreachable API, invalid file) |

CI pipelines can use the exit status to detect drift, but handle exit code `1` explicitly: it means differences were found, not that the command itself failed. Exit codes greater than `1` indicate an error.

### Where it fits the series

- **`11-Field-Immutability.md`** uses `diff`'s cousin - `apply --dry-run=server` - to catch immutable-field rejections; `diff` shows *what* would change, dry-run shows *whether* it would be accepted. Run both on shared clusters.
- **`09-Reloader.md`** and `08-Config-Out-of-Date.md` change config through files; `diff` verifies that *only* the intended fields move before touching anything.

### The pre-apply ritual

```bash
kubectl diff -f file.yaml                         # what changes?
kubectl apply --dry-run=server -f file.yaml       # will it be accepted?
kubectl apply -f file.yaml                        # commit
kubectl rollout status deployment/<name> -n <ns>  # verify
```

These steps reduce surprises, but a successful diff and server-side dry run do not guarantee that a rollout, dependency, or application-level change will succeed. Verify the resulting workload and service behavior after applying.

---

## 15. kubectl debug - Ephemeral Containers, Copies, and Nodes

### Why it exists

Three situations where `exec` cannot help:

1. **Distroless/minimal images** - no shell, no tools; `exec -- /bin/sh` fails outright.
2. **Crashing containers** - the container exits before you can exec into it.
3. **Production discipline** - you want separate diagnostic tooling rather than installing tools or changing files inside the workload container. Filesystem and process visibility depend on the debug mode and runtime; they are not automatically shared.

`kubectl debug` provides different workflows for these situations. For a running Pod, it can add a **separate ephemeral container** that shares the Pod network namespace; process visibility can be requested with `--target=<container>` when the container runtime supports it. For a crashing workload, use an appropriate debug-copy workflow when the original container cannot be inspected. The original application container is not replaced by an ephemeral container, but adding a debugger still changes the Pod's ephemeral-container state and consumes resources.

### Lab A - the no-shell pod

Try exec on the distroless pod from Section 3:

```bash
k exec -n dev distroless-debug-pod -- /bin/sh
```

```text
OCI runtime exec failed: exec failed: unable to start container process:
exec "/bin/sh": stat /bin/sh: no such file or directory: unknown
```

No shell in the image - nothing to exec. Now debug instead:

```bash
k debug -n dev distroless-debug-pod -it --image=busybox:1.36
```

```text
Defaulting debug container name to debugger-h6qr8.
If you don't see a command prompt, try pressing enter.
/ #
```

You are in a separate ephemeral debug container inside the same Pod. It shares the Pod's network namespace, but does not automatically share the application container's process namespace or filesystem.

```bash
/ # wget -qO- http://localhost:3000
Note Keeper (no-shell app)
/ # ps
PID   USER     TIME   COMMAND
    1 root      0:00  sh
    7 root      0:00  ps
```

Exiting the shell terminates the debug container. Ephemeral containers are not restarted, and a terminated ephemeral container cannot be restarted:

```text
/ # exit
Session ended. The ephemeral container will not be restarted.
```

If the terminal disconnects while the debug process is still running, you may attach to that running container. Exiting the shell is different: it stops the container.

The pod's events record the creation and start of the ephemeral container:

```bash
k describe pod -n dev distroless-debug-pod | tail -8
```

```text
Normal  Created  3m  kubelet  Created container debugger-h6qr8
Normal  Started  3m  kubelet  Started container debugger-h6qr8
```

### Lab B - `--target`: share the process namespace

By default the debug container sees only its own processes. `--target=<container>` asks the runtime to join the *target container's* process namespace. This depends on container-runtime support and may not work identically on every cluster:

```bash
k debug -n dev multi-container-pod -it --image=busybox:1.36 --target=nginx-container
```

```text
/ # ps
PID   USER   TIME  COMMAND
  1   root   0:00  nginx: master process       ← from nginx-container
  55  root   0:00  nginx: worker process
  ...
  120 root   0:00  ps
```

When process-namespace targeting works, `/proc` can expose the target container's processes. Access to another process's environment or root filesystem may still be restricted by security settings and permissions:

```bash
/ # cat /proc/1/cmdline | tr '\0' ' '    # the master's command line
/ # ls /proc/1/root/etc/nginx/           # its filesystem via /proc/1/root
```

Without `--target`, `ps` shows only the debug container's own processes - the flag is the difference between "a shell in the pod" and "a shell seeing the workload".

### Lab C - `--copy-to`: debug a copy, leave production alone

Creates a separate Pod copy with a debugging container; the original Pod object and its running container are left untouched. The `--share-processes` flag enables a shared process namespace among containers in the copied Pod, allowing the debugging container to see the other containers' processes when supported by the runtime. This is different from `--target`, which asks the runtime to join a specific target container's process namespace. The copy is still a workload running in the cluster, so it consumes resources and may interact with dependencies:

```bash
k debug -n dev multi-container-pod --image=busybox:1.36 -it \
  --copy-to=debugging-pod --share-processes
```

```text
/ # ps
...nginx master + workers + your shell...
```

```bash
k get pods -n dev
```

```text
NAME                  READY   STATUS    RESTARTS   AGE
debugging-pod         3/3     Running   0          2m
distroless-debug-pod  1/1     Running   0          20m
multi-container-pod   2/2     Running   0          30m
```

By default, kubectl removes the original Pod's labels from the copy unless `--keep-labels` is requested. This helps prevent Services from selecting the debug copy, but verify its labels and endpoints before relying on that behavior. Delete the copy when done:

```bash
k delete pod -n dev debugging-pod
```

This is a useful isolation pattern, but a copied Pod is not always an exact reproduction of production behavior: dependencies, volumes, identity, scheduling, and external side effects may differ. Review the copied Pod before running it in a production cluster.

### Lab D - debugging a node

`kubectl debug node/<name>` creates a privileged node-debug Pod using host namespaces and mounts the node's root filesystem at `/host` (subject to the cluster's security policy and runtime support). Treat this as highly privileged access:

```bash
NODE=$(k get nodes -o jsonpath='{.items[0].metadata.name}')
k debug node/"$NODE" -it --image=busybox:1.36
```

```text
/ # ls /host
bin  etc  lib  opt  root  run  srv  sys  usr  var
/ # cat /host/var/log/...    # node-level logs and config
```

Use for kubelet/container-runtime issues invisible from Pod-level tooling. This grants powerful access to the node. Find and delete the generated debug Pod when finished:

```bash
kubectl get pods -A | grep node-debugger
kubectl delete pod <node-debugger-pod> -n <namespace>
```

### Resource discipline

Debug containers consume node and Pod resources and can affect the workload through CPU, memory, and network contention. Use the smallest suitable image, avoid unnecessary tools, and remove debug-copy Pods when finished. Ephemeral containers cannot be removed from a Pod's spec after they are added; they remain recorded for the Pod's lifetime.

---

## 16. k9s - The Terminal UI

### What it is

k9s is a terminal UI for navigating Kubernetes resources. It uses the current kubeconfig context and the permissions of that identity, and provides live resource views, logs, shell access, and dashboards. Available shortcuts and screens can vary by k9s version and configuration; use the built-in help (`?`) to confirm the key for the current view.

### Install and launch

Download a release binary from the k9s GitHub releases page (no package manager required):

```bash
# Example for linux amd64 - grab the latest release asset, then:
tar -xzf k9s_Linux_amd64.tar.gz k9s
sudo mv k9s /usr/local/bin/
k9s version
```

For Windows, download the appropriate Windows AMD64 release archive from the k9s GitHub Releases page, extract `k9s.exe`, and add its directory to your Windows PATH. Then verify:

```powershell
k9s version
```

It reads the same kubeconfig - your current context and namespace apply:

```bash
k9s                     # current context
k9s --context kind-prereq-lab
k9s -n uat              # start scoped to one namespace
```

### The screen

```text
Context: kind-prereq-lab        |  CPU: 130m  MEM: 933Mi
Cluster: kind-prereq-lab        |  Pods: 39 (34 ready, 5 problem)

NAMESPACE  NAME                          READY  STATUS    RESTARTS  AGE
uat        notes-app-deployment-5fl7z    1/1    Running   0         20m
dev        multi-container-pod           2/2    Running   0         25m
```

- **Top left:** context, cluster, version, live metrics (when metrics-server exists).
- **Centre:** the resource table, live-refreshing.
- **Right:** the keyboard shortcuts valid for the selected row.
- **Bottom:** the command prompt (`:`) and search (`/`).

Navigation is Vim-style: `j`/`k` move, `Enter` descends, `Esc` backs out, `q` quits.

### The core shortcuts

| Key | Action | kubectl equivalent |
|---|---|---|
| `:` then `pods` | Pod view | `k get pods` |
| `0` | All namespaces | `-A` |
| `:` then `deploy` | Deployment view (the walkthrough opens all namespaces) | `k get deployments -A` |
| `:` then `svc` | Service view | `k get svc` or `k get svc -A` |
| `d` (on a pod) | Describe | `k describe pod` |
| `l` (on a pod) | Logs (streaming) | `k logs -f` |
| `s` (on a pod) | Shell into the container | `k exec -it` |
| `e` (on a deployment) | Edit YAML | `k edit deployment` |
| `Ctrl-d` (on a pod) | Delete | `k delete pod` |
| `y` (on a pod) | YAML view | `k get -o yaml` |
| `/` then text | Filter the view | `grep` |
| `q` / `Esc` | Back out / quit | - |
| `?` | Help for the current view | - |

### In the log view

The log view provides controls for scrolling, timestamps, and searching. Exact keys can change between releases; press `?` while viewing logs to see the current shortcuts.

### Sorting and resource discovery

In the Service view, `Shift-A` sorts by age; press it again to reverse the order. `Shift-N` sorts by name. `Ctrl-A` opens the list of resource kinds so you can type a resource name to filter it. These shortcuts are from the walkthrough and may vary by k9s release; use `?` in the active view to confirm them.

Do not assume a resource browser provides a complete RBAC authorization audit; use `kubectl auth can-i` for explicit permission checks.

### Dashboards

`pulse` provides a cluster summary. `xray` can display resource relationships where supported by the installed k9s version. Use `?` or the command prompt's completion to confirm the available views.

### k9s in the labs

Many later labs can also be explored in k9s, but keep kubectl as the source of exact, reproducible commands for scripts and troubleshooting records. Use k9s for interactive exploration and live triage.

---

## 17. The Troubleshooting Decision Map

The commands, in the order a real incident uses them:

```text
        Something is wrong with the app
                   |
                   ↓
   1. WHAT state is it in?                    k get pods -n <ns> -o wide
     (Running? Pending? CrashLoop? 0/1?)      k get all -n <ns>
                                                (quick overview, not a complete inventory)
                   |
        +----------+-----------+--------------+
        ↓          ↓           ↓              ↓
     Pending   CrashLoop    Running but    Restarting
        |          |        unreachable    often
        ↓          ↓           ↓              ↓
   2. WHY? - events                        2. WHY? - what the app says
   k describe pod <pod> -n <ns>            k logs <pod> -n <ns> -c <container> --previous
   (FailedScheduling, FailedMount,         k logs <pod> -n <ns> -c <container> -f --timestamps
    Unhealthy, Multi-Attach, ...)          k logs -n <ns> -l app=x
        |                                  k get events -n <ns> --sort-by='.lastTimestamp' (ascending; latest rows at the end)
        |                                     |
        ↓                                     ↓
   3. GROUND TRUTH inside the container (if running)
   k exec -n <ns> <pod> -c <container> -- printenv (environment values)
   k exec -n <ns> <pod> -c <container> -- netstat -tln (real listen ports; if the tool exists)
   k exec -n <ns> <pod> -c <container> -- wget -qO- http://127.0.0.1:PORT (self-test; if wget exists)
        |
        ↓
   4. ISOLATE layers while preserving the original workload
   k get svc -n <ns> <svc> -o yaml
   k get endpointslices -n <ns> -l kubernetes.io/service-name=<svc>
   k port-forward -n <ns> svc/<svc> <local-port>:<service-port>           (bypass Ingress; selects one backend Pod)
   k debug -n <ns> <pod> -it --image=busybox:1.36 --copy-to=<debug-copy>  (inspect a copy; review side effects)
        |
        ↓
   5. PERMISSIONS and CAPACITY questions
   k auth can-i <verb> <resource> -n <ns> --as=<user>   (RBAC)
   k auth can-i --list -n <ns> --as=<user>              (enumerated permission rules)
   k top pods -n <ns>                                   (Pod resource consumption)
   k top nodes                                          (Node resource consumption)
        |
        ↓
   6. CHANGE safely, then verify
   kubectl diff -f file.yaml               (what would change?)
   k explain <field>                       (what does the API schema define?)
   k apply -f file.yaml
   k rollout status deployment/<name> -n <ns>
   k get pods -n <ns> -o wide -w           (watch it land)
```

Every later note in this series applies this map to one failure class. Treat the map as a starting sequence, not a rigid script: choose the next command based on the evidence, and avoid running unnecessary or invasive checks.

---

## 18. Cleanup

Delete the lab namespaces and everything in them. This removes the Pods, Services, and other namespaced objects created for these labs:

```bash
kubectl delete namespace dev
kubectl delete namespace uat
```

(If you installed metrics-server, you may leave it - later labs use it. To remove:)

```bash
# Set this to the same release installed in Section 12.
METRICS_SERVER_VERSION="v0.9.1"

kubectl delete -f "https://github.com/kubernetes-sigs/metrics-server/releases/download/${METRICS_SERVER_VERSION}/components.yaml"
```

Delete the kind cluster when you no longer need it:

```bash
kind delete cluster --name prereq-lab
kind get clusters
```
