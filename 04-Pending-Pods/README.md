# K8s Troubleshooting: Pending Pods

## Table of Contents

- [1. Understand Pending Pods](#1-understand-pending-pods)
- [2. Prepare Your Local kind Environment](#2-prepare-your-local-kind-environment)
- [3. The Scheduling Pipeline](#3-the-scheduling-pipeline)
- [4. The PodScheduled Condition](#4-the-podscheduled-condition)
- [5. Lab 1 - Insufficient CPU Resources](#5-lab-1---insufficient-cpu-resources)
- [6. Lab 2 - NodeSelector Label Mismatch](#6-lab-2---nodeselector-label-mismatch)
- [7. Lab 3 - Taints Without Matching Tolerations](#7-lab-3---taints-without-matching-tolerations)
- [8. Lab 4 - Pending PersistentVolumeClaim](#8-lab-4---pending-persistentvolumeclaim)
- [9. Lab 5 - ResourceQuota Exceeded](#9-lab-5---resourcequota-exceeded)
- [10. Lab 6 - NodeAffinity No Matching Nodes](#10-lab-6---nodeaffinity-no-matching-nodes)
- [11. General Pending Pod Troubleshooting Workflow](#11-general-pending-pod-troubleshooting-workflow)
- [12. Common Pending Causes and Event Messages](#12-common-pending-causes-and-event-messages)
- [13. Cleanup](#13-cleanup)

---

## 1. Understand Pending Pods

A Pod enters the `Pending` phase after it is accepted by the Kubernetes API server and remains in this phase until it transitions to `Running` or another terminal phase. Pending includes the time spent waiting for scheduling, as well as the time required to set up its containers and volumes.

If the scheduler cannot find a suitable node, the Pod remains in `Pending` because it has not been assigned to a node. Its containers cannot start until it is scheduled. Even after scheduling, the Pod may remain Pending while images are being pulled, volumes are mounted, or containers are being created.

**Important:** `ImagePullBackOff` is a container waiting state, not a Pod phase. A Pod experiencing this condition can still have the `Pending` phase. Similarly, `CrashLoopBackOff` describes a container repeatedly failing to start, not a Pod phase.

Common causes:

| Cause | Example |
|---|---|
| Insufficient resources | Pod requests 4 CPUs, but no node has enough available allocatable CPU after accounting for existing Pod requests |
| NodeSelector mismatch | Pod selects `disktype=ssd` but no node has that label |
| Taints without tolerations | All nodes are tainted and the Pod has no matching toleration |
| Unbound PVC | Pod references a PersistentVolumeClaim that has no matching PV |
| ResourceQuota exceeded | Namespace quota is full; new Pod would exceed it |
| NodeAffinity rules | `requiredDuringScheduling` rules exclude every node |

**Important:** When the Pod is stuck on scheduling, no container has been created, so `kubectl logs` will not work. Focus on `kubectl describe pod` (Events section), node capacity, labels, taints, and quotas. If the Pod is already scheduled but still Pending, check container creation status and init containers.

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

This lab uses a separate cluster so it does not interfere with other labs.

```bash
kind create cluster --name pending-pods-lab
kind get clusters
kubectl cluster-info --context kind-pending-pods-lab
kubectl get nodes -o wide
```

Create a dedicated namespace:

```bash
kubectl create namespace pending-pods-lab
kubectl config set-context --current --namespace=pending-pods-lab
kubectl get namespace pending-pods-lab
```

All manifests below explicitly use `pending-pods-lab`, so they work even if your current namespace changes.

### Useful troubleshooting commands

```bash
# --- Pod status ---
kubectl get pods -n pending-pods-lab -o wide
kubectl get pods -n pending-pods-lab -w

# --- Check PodScheduled condition ---
kubectl get pod <pod-name> -n pending-pods-lab \
  -o jsonpath='{.status.conditions[?(@.type=="PodScheduled")]}'
# PodScheduled=False → scheduler has not assigned the Pod
# PodScheduled=True  → Pod is scheduled, containers may be starting

# --- Diagnose a Pending Pod (most important) ---
kubectl describe pod <pod-name> -n pending-pods-lab
# Read the Events section for the scheduling failure reason

# --- Events ---
kubectl get events -n pending-pods-lab --sort-by=.metadata.creationTimestamp

# --- Node capacity ---
kubectl describe nodes
# Look at Allocatable and Capacity for CPU and memory

# --- Node labels ---
kubectl get nodes --show-labels

# --- Add/remove a node label ---
kubectl label node <node-name> <key>=<value>
kubectl label node <node-name> <key>-

# --- Taints ---
kubectl taint node <node-name> <key>=<value>:NoSchedule
kubectl taint node <node-name> <key>=<value>:NoSchedule-
kubectl get nodes -o jsonpath='{.items[*].metadata.name}{"\t"}{.items[*].spec.taints}{"\n"}'
kubectl describe node <node-name> | grep Taints

# --- PersistentVolumes and Claims ---
kubectl get pv
kubectl get pvc -n pending-pods-lab
kubectl describe pvc <name> -n pending-pods-lab

# --- ResourceQuotas ---
kubectl get resourcequota -n pending-pods-lab
kubectl describe resourcequota <name> -n pending-pods-lab

# --- Pod resource requests and limits ---
kubectl get pod <pod-name> -n pending-pods-lab \
  -o jsonpath='{.spec.containers[*].resources}'
```

**Key habit:** First check the `PodScheduled` condition to determine whether the Pod is stuck on scheduling or on container creation. If `PodScheduled=False`, `kubectl describe pod` and its **Events** section are the most important diagnostic tools. The scheduler writes a specific message explaining exactly why the Pod cannot be scheduled. If the Pod is stuck on scheduling, `kubectl logs` will not work because no container has been created.

---

## 3. The Scheduling Pipeline

The Kubernetes scheduler follows a pipeline to place a Pod on a node. This is a simplified view of the scheduler framework phases:

```bash
1. Filter → Identify nodes that satisfy the Pod's scheduling requirements
2. Score  → Rank the feasible nodes based on scoring rules
3. Bind   → Assign the Pod to the selected node
```

> The scheduler framework also performs queueing, pre-binding, and other steps. For troubleshooting, Filter → Score → Bind is sufficient to understand why a Pod is Pending.

The **filter** phase removes nodes that fail any of these checks:

| Check | What it verifies |
|---|---|
| Resource fit | Does the node have enough allocatable CPU/memory for the Pod's **requests**? |
| NodeSelector | Does the node have all labels the Pod requires? |
| NodeAffinity (required) | Does the node match the required affinity rules? |
| Tolerations | Does the Pod tolerate every taint on the node? |
| Volume binding | Can the Pod's PVCs be satisfied by available PVs? |

> ResourceQuota is enforced by an admission controller at the API server, not by the scheduler. See Lab 5 for details.

If no node passes the filter phase, the Pod stays Pending. The Events section of `kubectl describe pod` will state the reason.

---

## 4. The PodScheduled Condition

Every Pod has a `PodScheduled` condition that tells you whether the scheduler has assigned it to a node:

```bash
kubectl get pod <pod-name> -n pending-pods-lab \
  -o jsonpath='{.status.conditions[?(@.type=="PodScheduled")]}'
```

| Condition | Meaning |
|---|---|
| `PodScheduled=False` | The scheduler has not yet assigned the Pod to a node. The Pod is Pending because of a scheduling failure. |
| `PodScheduled=True` | The Pod has been assigned to a node, but it may still be Pending while containers are being created or initialized. |

This distinction is critical in production:
- If `PodScheduled=False`, focus on node capacity, labels, taints, and PVCs.
- If `PodScheduled=True` but the Pod is still Pending, focus on container creation, init containers, and image pulls.

---

## 5. Lab 1 - Insufficient CPU Resources

### Scenario

A Pod requests more CPU than any node can provide. The scheduler cannot find a node with enough allocatable CPU, so the Pod stays Pending.

### Step 1: Create the faulty Pod

Save as `01-cpu-pending.yaml`:

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: cpu-hungry
  namespace: pending-pods-lab
  labels:
    app: cpu-hungry
spec:
  containers:
    - name: app
      image: nginx:alpine
      resources:
        requests:
          cpu: "12"
          memory: "64Mi"
        limits:
          cpu: "12"
          memory: "128Mi"
```

> CPU **requests** determine scheduling decisions. The scheduler checks whether the node has enough allocatable CPU to satisfy the Pod's `requests.cpu`. CPU **limits** restrict usage at runtime but do not reserve CPU. When diagnosing "Insufficient cpu", focus on the `requests.cpu` value, not the limit.

Apply and inspect:

```bash
kubectl apply -f 01-cpu-pending.yaml
kubectl get pod cpu-hungry -n pending-pods-lab
kubectl describe pod cpu-hungry -n pending-pods-lab
```

The Pod status is `Pending`. The Events section shows:

```text
Warning  FailedScheduling  ...  0/1 nodes are available: 1 Insufficient cpu.
```

### Step 2: Check node capacity

```bash
kubectl describe nodes | grep -A 5 "Allocatable"
```

The allocatable CPU depends on the resources available to Docker and the kind node. Check the actual value using `kubectl describe nodes`.

If the node has fewer than 12 allocatable CPUs, the Pod's `requests.cpu: "12"` cannot be satisfied, so the scheduler cannot place it.

### Step 3: Reduce the CPU request

Save as `01-cpu-fixed.yaml`:

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: cpu-hungry
  namespace: pending-pods-lab
  labels:
    app: cpu-hungry
spec:
  containers:
    - name: app
      image: nginx:alpine
      resources:
        requests:
          cpu: "100m"
          memory: "64Mi"
        limits:
          cpu: "200m"
          memory: "128Mi"
```

Recreate and verify:

```bash
kubectl delete pod cpu-hungry -n pending-pods-lab
kubectl apply -f 01-cpu-fixed.yaml
kubectl get pod cpu-hungry -n pending-pods-lab -w
```

Expected: `Running` and `1/1` Ready.

**What you learned:** A Pod's `requests` must fit within the node's allocatable capacity. CPU requests determine scheduling; CPU limits restrict runtime usage but do not reserve CPU. Check `kubectl describe nodes` to see how much CPU and memory is available. The event message "Insufficient cpu" or "Insufficient memory" points directly to this cause. Focus on the `requests.cpu` value when diagnosing scheduling failures.

---

## 6. Lab 2 - NodeSelector Label Mismatch

### Scenario

A Pod uses `nodeSelector` to require nodes with the label `disktype=ssd`, but no node in the cluster has that label. The scheduler filters out all nodes and the Pod stays Pending.

### Step 1: Create the faulty Pod

Save as `02-nodeselector-pending.yaml`:

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: selector-mismatch
  namespace: pending-pods-lab
  labels:
    app: selector-mismatch
spec:
  nodeSelector:
    disktype: ssd
  containers:
    - name: app
      image: nginx:alpine
```

Apply and inspect:

```bash
kubectl apply -f 02-nodeselector-pending.yaml
kubectl get pod selector-mismatch -n pending-pods-lab
kubectl describe pod selector-mismatch -n pending-pods-lab
```

The Events section shows:

```text
Warning  FailedScheduling  ...  0/1 nodes are available: 1 node(s) didn't match Pod's node affinity/selector.
```

### Step 2: Verify node labels

```bash
kubectl get nodes --show-labels
```

No node has the `disktype=ssd` label, so the scheduler cannot place the Pod.

### Step 3: Add the label to a node

```bash
NODE_NAME=$(kubectl get nodes -o jsonpath='{.items[0].metadata.name}')
kubectl label node "$NODE_NAME" disktype=ssd
kubectl get nodes --show-labels
```

Verify the Pod is now scheduled:

```bash
kubectl get pod selector-mismatch -n pending-pods-lab -w
```

Expected: `Running` and `1/1` Ready.

### Step 4: Clean up the label (optional)

```bash
kubectl label node "$NODE_NAME" disktype-
```

**What you learned:** `nodeSelector` requires all specified labels to be present on the node. If no node matches, the Pod stays Pending with a "didn't match Pod's node selector" event. Check node labels with `kubectl get nodes --show-labels` and add the missing label with `kubectl label node`.

> **Note:** `nodeSelector` is used by the scheduler when initially assigning a Pod to a node. Once the Pod is scheduled, removing the matching node label does not evict or remove the existing Pod. The Pod continues running on its assigned node.

---

## 7. Lab 3 - Taints Without Matching Tolerations

### Scenario

A node is tainted with `NoSchedule`, which repels Pods that do not have a matching toleration. If every node is tainted and the Pod has no toleration, the scheduler cannot place it.

### Step 1: Taint the node

```bash
NODE_NAME=$(kubectl get nodes -o jsonpath='{.items[0].metadata.name}')
kubectl taint node "$NODE_NAME" env=test:NoSchedule
```

Verify the taint:

```bash
kubectl describe node "$NODE_NAME" | grep Taints
```

### Step 2: Create a Pod without a toleration

Save as `03-taint-pending.yaml`:

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: no-toleration
  namespace: pending-pods-lab
  labels:
    app: no-toleration
spec:
  containers:
    - name: app
      image: nginx:alpine
```

Apply and inspect:

```bash
kubectl apply -f 03-taint-pending.yaml
kubectl get pod no-toleration -n pending-pods-lab
kubectl describe pod no-toleration -n pending-pods-lab
```

The Events section shows:

```text
Warning  FailedScheduling  ...  0/1 nodes are available: 1 node(s) had untolerated taint {env: test} that the pod didn't tolerate.
```

### Step 3: Add a toleration to the Pod

Save as `03-taint-fixed.yaml`:

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: no-toleration
  namespace: pending-pods-lab
  labels:
    app: no-toleration
spec:
  tolerations:
    - key: "env"
      operator: "Equal"
      value: "test"
      effect: "NoSchedule"
  containers:
    - name: app
      image: nginx:alpine
```

Recreate and verify:

```bash
kubectl delete pod no-toleration -n pending-pods-lab
kubectl apply -f 03-taint-fixed.yaml
kubectl get pod no-toleration -n pending-pods-lab -w
```

Expected: `Running` and `1/1` Ready.

### Step 4: Clean up the taint

```bash
kubectl taint node "$NODE_NAME" env=test:NoSchedule-
```

**What you learned:** Taints repel Pods; tolerations allow Pods to be scheduled on tainted nodes. A `NoSchedule` taint prevents new Pods without a matching toleration from being placed. Check taints with `kubectl describe node` and the event message for "untolerated taint". Either add a toleration to the Pod or remove the taint from the node.

### Taint effects

| Effect | Behaviour |
|---|---|
| `NoSchedule` | Pod is not scheduled on the node if it has no matching toleration |
| `PreferNoSchedule` | Scheduler tries to avoid placing the Pod, but will if no other option exists |
| `NoExecute` | Existing Pods without a toleration are evicted; new Pods without one are not scheduled |

**Important:** A toleration does not guarantee that a Pod will be scheduled on a tainted node. It only removes that taint as a scheduling barrier. Other scheduling requirements, such as resource availability and node affinity, must still be satisfied.

---

## 8. Lab 4 - Pending PersistentVolumeClaim

### Scenario

A Pod references a PersistentVolumeClaim, but no matching PersistentVolume exists. The PVC stays in `Pending` state, and the Pod that depends on it also stays Pending.

### Step 1: Create a PVC without a matching PV

Save as `04-pvc-pending.yaml`:

```yaml
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: data-claim
  namespace: pending-pods-lab
spec:
  accessModes:
    - ReadWriteOnce
  resources:
    requests:
      storage: 5Gi
  storageClassName: manual
```

Apply and inspect:

```bash
kubectl apply -f 04-pvc-pending.yaml
kubectl get pvc data-claim -n pending-pods-lab
kubectl describe pvc data-claim -n pending-pods-lab
```

The PVC status is `Pending`. No PV matches the requested `storageClassName: manual` and 5Gi size.

```text
Warning  ProvisioningFailed  ...  persistentvolume-controller  storageclass.storage.k8s.io "<STORAGE-CLASS-NAME>" not found
```

### Step 2: Create a Pod that references the PVC

Save as `04-pvc-pod.yaml`:

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: pvc-pod
  namespace: pending-pods-lab
  labels:
    app: pvc-pod
spec:
  containers:
    - name: app
      image: nginx:alpine
      volumeMounts:
        - name: data
          mountPath: /usr/share/nginx/html
  volumes:
    - name: data
      persistentVolumeClaim:
        claimName: data-claim
```

Apply and inspect:

```bash
kubectl apply -f 04-pvc-pod.yaml
kubectl get pod pvc-pod -n pending-pods-lab
kubectl describe pod pvc-pod -n pending-pods-lab
```

The Pod is `Pending` because the PVC is unbound. The Events section shows:

```text
Warning  FailedScheduling  ...  0/1 nodes are available: pod has unbound immediate PersistentVolumeClaims. not found
```

### Step 3: Create a matching PersistentVolume

Save as `04-pv.yaml`:

```yaml
apiVersion: v1
kind: PersistentVolume
metadata:
  name: data-pv
spec:
  capacity:
    storage: 5Gi
  accessModes:
    - ReadWriteOnce
  persistentVolumeReclaimPolicy: Retain
  storageClassName: manual
  hostPath:
    path: /mnt/data
    type: DirectoryOrCreate
```

Apply the PV:

```bash
kubectl apply -f 04-pv.yaml
kubectl get pv
kubectl get pvc data-claim -n pending-pods-lab
```

The PVC should now be `Bound`. The Pod is scheduled automatically:

```bash
kubectl get pod pvc-pod -n pending-pods-lab -w
```

Expected: `Running` and `1/1` Ready.

> In production, use a dynamic provisioner with a `StorageClass` instead of `hostPath`. `hostPath` is for local development only.

**What you learned:** A Pod that references an unbound PVC stays Pending with the event "pod has unbound immediate PersistentVolumeClaims". Check the PVC status first: `kubectl get pvc`. If it is Pending, check whether a matching PV exists or a storage class provisioner is available.

### PVC access modes

| Mode | Meaning |
|---|---|
| `ReadWriteOnce` | Mounted as read-write by a single **node** (not necessarily a single Pod; multiple Pods on the same node may share it, depending on the volume implementation) |
| `ReadOnlyMany` | Mounted as read-only by many nodes |
| `ReadWriteMany` | Mounted as read-write by many nodes |

> A common misconception is that `ReadWriteOnce` means a single Pod. It means a single **node**. Multiple Pods on that same node can potentially use the volume, depending on the underlying volume plugin.

---

## 9. Lab 5 - ResourceQuota Exceeded

### Scenario

A namespace has a ResourceQuota that limits total CPU and memory. When a new Pod would exceed that quota, the **API server** rejects the Pod creation request itself at admission time. The Pod is not created, so it never becomes Pending for the scheduler to reject.

> ResourceQuota is enforced by an admission controller at the API server, not by the scheduler. This is different from insufficient node resources or taints, which are scheduler-side failures that produce a Pending Pod.

### Step 1: Create a ResourceQuota

Save as `05-quota.yaml`:

```yaml
apiVersion: v1
kind: ResourceQuota
metadata:
  name: compute-quota
  namespace: pending-pods-lab
spec:
  hard:
    requests.cpu: "1"
    requests.memory: "512Mi"
    limits.cpu: "2"
    limits.memory: "1Gi"
    pods: "2"
```

Apply and verify:

```bash
kubectl apply -f 05-quota.yaml
kubectl get resourcequota compute-quota -n pending-pods-lab
kubectl describe resourcequota compute-quota -n pending-pods-lab
```

### Step 2: Create a Pod that consumes the quota

Save as `05-quota-pod-1.yaml`:

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: quota-pod-1
  namespace: pending-pods-lab
  labels:
    app: quota-pod-1
spec:
  containers:
    - name: app
      image: nginx:alpine
      resources:
        requests:
          cpu: "500m"
          memory: "256Mi"
        limits:
          cpu: "1"
          memory: "512Mi"
```

Apply and verify it runs:

```bash
kubectl apply -f 05-quota-pod-1.yaml
kubectl get pod quota-pod-1 -n pending-pods-lab -w
```

Expected: `Running`.

### Step 3: Try to create a second Pod that would exceed the quota

Save as `05-quota-pod-2.yaml`:

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: quota-pod-2
  namespace: pending-pods-lab
  labels:
    app: quota-pod-2
spec:
  containers:
    - name: app
      image: nginx:alpine
      resources:
        requests:
          cpu: "600m"
          memory: "300Mi"
        limits:
          cpu: "1"
          memory: "512Mi"
```

Apply and observe the error:

```bash
kubectl apply -f 05-quota-pod-2.yaml
```

The API server rejects the request immediately. The Pod is not created:

```text
Example output (exact formatting may vary):

Error from server (Forbidden): error when creating "05-quota-pod-2.yaml": 
pods "quota-pod-2" is forbidden: exceeded quota: compute-quota, 
requested: requests.cpu=600m,requests.memory=300Mi, 
used: requests.cpu=500m,requests.memory=256Mi, 
limited: requests.cpu=1,requests.memory=512Mi
```

> Unlike scheduler failures, a quota rejection does not create a Pending Pod. The `kubectl apply` command returns an error and no Pod object exists. This is because ResourceQuota is an admission controller that runs before the object is persisted, not a scheduler filter.

### Step 4: Check the quota usage

```bash
kubectl describe resourcequota compute-quota -n pending-pods-lab
```

The output shows the hard limits and current usage:

```text
Name:            compute-quota
Namespace:       pending-pods-lab
Resource         Used   Hard
--------         ----   ----
limits.cpu       1      2
limits.memory    512Mi  1Gi
pods             1      2
requests.cpu     500m   1
requests.memory  256Mi  512Mi
```

The first Pod uses 500m of the 1 CPU quota. The second Pod requests 600m, which would total 1100m and exceed the 1 CPU limit.

### Step 5: Fix by reducing the request or raising the quota

Raise the quota so the second Pod fits:

```bash
kubectl patch resourcequota compute-quota -n pending-pods-lab \
  --type=merge -p '{"spec":{"hard":{"requests.cpu":"2","requests.memory":"1Gi","limits.cpu":"4"}}}'
```

Now create the second Pod again:

```bash
kubectl apply -f 05-quota-pod-2.yaml
kubectl get pod quota-pod-2 -n pending-pods-lab -w
```

Expected: `Running` and `1/1` Ready.

**What you learned:** A ResourceQuota limits the total resources a namespace can consume. It is enforced by an admission controller at the API server, not by the scheduler. When a new Pod would exceed the quota, the API server rejects the creation request with a `Forbidden` error; no Pending Pod is created. Check `kubectl describe resourcequota` to compare usage against hard limits. Fix by reducing the Pod's requests, removing old Pods, or raising the quota.

---

## 10. Lab 6 - NodeAffinity No Matching Nodes

### Scenario

A Pod uses `requiredDuringSchedulingIgnoredDuringExecution` node affinity to require nodes with a specific label. No node matches, so the Pod stays Pending. This is similar to `nodeSelector` but supports more expressive rules.

### Step 1: Create the faulty Pod

Save as `06-affinity-pending.yaml`:

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: affinity-mismatch
  namespace: pending-pods-lab
  labels:
    app: affinity-mismatch
spec:
  affinity:
    nodeAffinity:
      requiredDuringSchedulingIgnoredDuringExecution:
        nodeSelectorTerms:
          - matchExpressions:
              - key: zone
                operator: In
                values:
                  - us-east-1a
  containers:
    - name: app
      image: nginx:alpine
```

Apply and inspect:

```bash
kubectl apply -f 06-affinity-pending.yaml
kubectl get pod affinity-mismatch -n pending-pods-lab
kubectl describe pod affinity-mismatch -n pending-pods-lab
```

The Events section shows:

```text
Warning  FailedScheduling  ...  0/1 nodes are available: 1 node(s) didn't match Pod's node affinity/selector. no new claims to deallocate, preemption: 0/1 nodes are available: 1 Preemption is not helpful for scheduling.
```

### Step 2: Verify node labels

```bash
kubectl get nodes --show-labels
```

No node has the `zone=us-east-1a` label.

### Step 3: Add the label to the node

```bash
NODE_NAME=$(kubectl get nodes -o jsonpath='{.items[0].metadata.name}')
kubectl label node "$NODE_NAME" zone=us-east-1a
kubectl get pod affinity-mismatch -n pending-pods-lab -w
```

Expected: `Running` and `1/1` Ready.

### Step 4: Clean up the label

```bash
kubectl label node "$NODE_NAME" zone-
```

**What you learned:** Required node affinity rules act like a stronger `nodeSelector`. If no node matches the `matchExpressions`, the Pod stays Pending. Check node labels and either add the missing label or relax the affinity rules.

### NodeAffinity operators

| Operator | Meaning |
|---|---|
| `In` | Node label value is in the specified set |
| `NotIn` | Node label value is not in the specified set |
| `Exists` | Node has the key, regardless of value |
| `DoesNotExist` | Node does not have the key |
| `Gt` | Node label value is greater than the specified value |
| `Lt` | Node label value is less than the specified value |

### nodeSelector vs NodeAffinity

| Feature | `nodeSelector` | `nodeAffinity` |
|---|---|---|
| Matching | Exact label match only | Supports `In`, `NotIn`, `Exists`, `Gt`, `Lt` operators |
| Strength | Required | Can be `required` or `preferred` |
| Multiple terms | No | Yes, multiple `nodeSelectorTerms` (OR logic) |

### NodeAffinity Matching Logic

NodeAffinity uses two levels of logical operations:

- Multiple `nodeSelectorTerms` are evaluated using **OR** logic.
- Multiple `matchExpressions` inside a single `nodeSelectorTerm` use **AND** logic.

**Example:**

```yaml
nodeSelectorTerms:
  - matchExpressions:
      - key: zone
        operator: In
        values:
          - us-east-1a
      - key: disktype
        operator: In
        values:
          - ssd
```

In this example, both conditions must match:

1. The node must have `zone=us-east-1a`.
2. The node must have `disktype=ssd`.

If either condition fails, the node does not match this term.

**Remember:**
- Multiple terms = OR (any one term can match).
- Multiple expressions within one term = AND (all expressions must match).

---

## 11. General Pending Pod Troubleshooting Workflow

```bash
                         Pod is Pending
                               |
                               ↓
                        kubectl get pods
                               |
                               ↓
                    Check PodScheduled condition
                               |
                 +-------------+-------------------------+
                 |                                       |
                 ↓                                       ↓
        PodScheduled=False                        PodScheduled=True
        (Scheduling failure)                       (Node assigned)
                 |                                       |
                 ↓                                       ↓
        kubectl describe pod                     kubectl describe pod
        Read Events section                      Read container status
                 |                                       |
                 ↓                                       ↓
        Identify scheduling                      Check init containers,
        failure reason                           image pulls, volumes
                 |                                       |
    +------------+-------------+------------+            |
    |            |             |            |            |
    ↓            ↓             ↓            ↓            ↓
 Insufficient  Node         Taint /     Unbound     Container
 CPU/Memory   Selector      Toleration   PVC        setup issues
              Mismatch      Mismatch                     |
    |           |              |            |            |
    ↓           ↓              ↓            ↓            ↓
 Check node   Add the       Add the      Create        Check image,
 allocatable  required      required     a matching    Secrets,
 resources    node          toleration   PV or         ConfigMaps,
    ↓         label         or remove    configure     volumes and
 Reduce Pod   or correct    taint if     a suitable    container
 resource     nodeSelector  appropriate  StorageClass  configuration
 requests
    |            |             |             |             |
    +------------+-------------+-------------+-------------+
                               |
                               ↓
                       Verify Pod status
                               |
                               ↓
                     kubectl get pods -o wide
                               |
                               ↓
                  Confirm Pod is Running and Ready

```

> *Note:* ResourceQuota exceeded is NOT a scheduler failure. The API server rejects Pod creation with a Forbidden error before any Pod object exists.

---

## 12. Common Pending Causes and Event Messages

### Event messages

| Event clue | Likely cause | What to check |
|---|---|---|
| `Insufficient cpu` / `Insufficient memory` | Node does not have enough free resources for the Pod's **requests** | `kubectl describe nodes` (focus on allocatable CPU/memory and the Pod's `requests`) |
| `node(s) didn't match Pod's node selector` | NodeSelector label not on any node | `kubectl get nodes --show-labels` |
| `had untolerated taint` | Node is tainted and Pod has no toleration | `kubectl describe node` and Pod `tolerations` |
| `pod has unbound immediate PersistentVolumeClaims` | PVC is Pending because no PV matches | `kubectl get pvc` and `kubectl get pv` |
| `didn't match node selector` (affinity) | Required node affinity rules exclude all nodes | `kubectl get nodes --show-labels` and Pod affinity rules |

> ResourceQuota exceeded does not appear as a Pending event. The API server rejects Pod creation with `Error from server (Forbidden): exceeded quota` before the Pod object is created.

### API server rejection vs scheduler failure

| Failure type | Where it happens | What you see |
|---|---|---|
| Insufficient resources, nodeSelector, taints, PVC | Scheduler and volume-binding workflow | Pod is created but may stay Pending; scheduling or volume-related events explain the issue |
| ResourceQuota exceeded | API server (admission controller) | `kubectl apply` returns `Forbidden: exceeded quota`; no Pod is created |

### Quick reference: nodeSelector vs NodeAffinity vs Tolerations

| Mechanism | Direction | Effect |
|---|---|---|
| `nodeSelector` | Pod pulls toward nodes | Only nodes with all matching labels are candidates |
| `nodeAffinity` (required) | Pod pulls toward nodes | Only nodes matching the expressions are candidates |
| `nodeAffinity` (preferred) | Pod prefers nodes | Scheduler prefers matching nodes but will use others |
| `taints` + `tolerations` | Node repels Pods | Tainted nodes reject Pods without matching tolerations |
| `ResourceQuota` | Namespace limit | API server rejects Pod creation that would exceed the quota (not a scheduler failure) |

---

## 13. Cleanup

Delete the namespace and all resources inside it:

```bash
kubectl delete namespace pending-pods-lab
```

Delete any cluster-scoped resources created during the labs:

```bash
kubectl delete pv data-pv --ignore-not-found
```

Delete the kind cluster when you no longer need it:

```bash
kind delete cluster --name pending-pods-lab
kind get clusters
```
