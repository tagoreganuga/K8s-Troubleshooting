# K8s Troubleshooting: Multi-Attach Volume Errors

## Table of Contents

- [1. Understand Multi-Attach Volume Errors](#1-understand-multi-attach-volume-errors)
- [2. Prepare Your Local kind Environment](#2-prepare-your-local-kind-environment)
- [3. Volume Attachment, Access Modes and Scheduling](#3-volume-attachment-access-modes-and-scheduling)
- [4. Lab 1 - Build the Setup and Trigger the Scheduling Conflict](#4-lab-1---build-the-setup-and-trigger-the-scheduling-conflict)
- [5. Lab 2 - The Manual Fix: Scale to Zero and Back](#5-lab-2---the-manual-fix-scale-to-zero-and-back)
- [6. Lab 3 - The Deployment-Level Fix: Recreate Strategy](#6-lab-3---the-deployment-level-fix-recreate-strategy)
- [7. Lab 4 - The Storage Fix: RWX Instead of RWO](#7-lab-4---the-storage-fix-rwx-instead-of-rwo)
- [8. General Volume-Attach Troubleshooting Workflow](#8-general-volume-attach-troubleshooting-workflow)
- [9. Cleanup](#9-cleanup)

---

## 1. Understand Multi-Attach Volume Errors

A rollout restart of a single-replica Deployment that uses a PersistentVolumeClaim can fail when the replacement Pod needs the same single-node storage volume while the old Pod is still using it.

The new Pod may remain in `ContainerCreating`, and `kubectl describe pod` may show an event such as:

```text
Warning  FailedAttachVolume  ...  Multi-Attach error for volume "pvc-xxxx":
Volume is already exclusively attached to one node and can't be attached to another
```

The exact event wording depends on the CSI driver and storage platform. The important point is that the storage system cannot attach the same single-node volume to the requested second node while it remains attached to the first node.

### How the conflict happens

```text
Deployment uses RollingUpdate
        |
        ↓
A rollout creates a replacement Pod while the old Pod may still exist
        |
        ↓
The replacement Pod is scheduled to another node
        |
        ↓
The volume is still attached to the old Pod's node
        |
        ↓
The CSI attach operation requests the volume on the new node
        |
        ↓
The storage backend rejects the second-node attachment
        |
        ↓
The replacement Pod reports FailedAttachVolume / Multi-Attach
and remains unable to start
```

`RollingUpdate` permits overlap; it does not guarantee that every replacement Pod will be scheduled to a different node. A cross-node conflict occurs only when the replacement Pod is placed on a different node while the volume is still attached to the original node.

### Three conditions that can contribute to the error

| Factor | Role in the error |
|---|---|
| `RollingUpdate` strategy | Can create a replacement Pod before the old Pod has terminated. The default Deployment strategy is `RollingUpdate`. |
| Access mode `RWO` | Allows read-write mounting from one node at a time. It does not mean one Pod only. |
| Cross-node placement | The replacement Pod is scheduled to a different node from the node currently using the volume. Anti-affinity, topology constraints, or scheduling conditions can contribute. |

A multi-attach error is not inevitable for every RWO Deployment rollout. If both Pods can use the volume on the same node, the RWO access mode alone does not create a cross-node attach conflict. The storage driver and backend also determine the exact attachment behavior.

### Three remediation approaches

1. **Manual scaling:** Scale the Deployment to zero, wait for the old Pod to terminate and storage cleanup to complete, then scale it back up. This is a one-time operational workaround and causes downtime.
2. **`strategy: Recreate`:** Configure the Deployment to terminate its old Pods before creating replacement Pods during an update. This avoids Deployment-managed overlap but causes downtime during updates.
3. **RWX storage:** Use a storage backend that supports `ReadWriteMany` when multiple Pods on different nodes genuinely need concurrent read-write access to the same volume.

**Important distinction:** `Recreate` controls Deployment Pod replacement order. It does not repair a stale CSI attachment or guarantee that a failed detach operation will complete. If the old Pod has disappeared but the volume remains attached, investigate the CSI attachment and detach process.

**Also check for a Pod stuck in `Terminating`:** A Pod that is not completing deletion may still be using the volume or may be involved in the storage cleanup delay. Do not assume that a finalizer alone is the cause. Inspect the Pod's deletion state, node condition, events, and storage attachment objects before choosing a remedy.

---

## 2. Prepare Your Local kind Environment

### Prerequisites

Install Docker, kind, and kubectl. Verify the tools:

```bash
docker version
kind version
kubectl version --client
```

### Create a kind cluster with two worker nodes

This local lab uses two worker nodes to demonstrate **PV node-affinity and scheduling behavior**. It does not reproduce a cloud CSI `Multi-Attach` event.

Save the following as `kind-config.yaml`:

```yaml
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
  - role: control-plane
  - role: worker
  - role: worker
```

Create the cluster:

```bash
kind create cluster --name volume-lab --config kind-config.yaml
kind get clusters
kubectl get nodes -o wide
```

Example output (node names and ages will differ):

```text
NAME                       STATUS   ROLES           AGE
volume-lab-control-plane   Ready    control-plane   1m
volume-lab-worker          Ready    <none>          1m
volume-lab-worker2         Ready    <none>          1m
```

### Create a dedicated namespace

Use `monitoring`, matching the namespace in the source scenario:

```bash
kubectl create namespace monitoring
kubectl config set-context --current --namespace=monitoring
kubectl get namespace monitoring
```

### Understand the storage available in kind

kind does not guarantee that every cluster has a StorageClass named `standard`. Available StorageClasses depend on the cluster configuration and installed storage provisioners.

Check the StorageClasses available in your cluster:

```bash
kubectl get storageclass
```

Example output (your output may differ):

```text
NAME       PROVISIONER             RECLAIMPOLICY   VOLUMEBINDINGMODE      ALLOWVOLUMEEXPANSION   AGE
standard   rancher.io/local-path   Delete          WaitForFirstConsumer   false                  1m
```

**Prerequisite check:** Identify the StorageClass you intend to use. Verify its provisioner and volume binding mode before continuing. Use the actual StorageClass name in the PVC manifest.

```bash
kubectl get storageclass
```

If `standard` is missing, you have two options:

1. Install/configure a local-path provisioner and use the StorageClass it creates.
2. Use another suitable StorageClass that is already available in your cluster.

For example, you can install the Rancher local-path provisioner using:

```bash
kubectl apply -f https://raw.githubusercontent.com/rancher/local-path-provisioner/master/deploy/local-path-storage.yaml
```

Then check the StorageClass name created by the installation:

```bash
kubectl get storageclass
```

If your cluster already has another suitable StorageClass, you can use that instead. Update the PVC's `storageClassName` accordingly. Do not continue with `storageClassName: standard` until that class exists.

The local-path provisioner creates storage backed by a directory on a particular kind node. The resulting PV uses node affinity to constrain the Pod to a node where that local data directory is available.

**Important limitation:** local-path is useful for learning about node-local storage and PV node affinity, but it is not a faithful simulation of Azure Disk, Amazon EBS, or Google Persistent Disk CSI attachment. It does not reproduce the cloud CSI attach/detach workflow or the cloud driver's literal `Multi-Attach` event.

With local-path, if a Pod is forced onto a different node, the scheduler normally rejects that placement because the PV's node affinity does not match. The Pod remains `Pending`; it does not reach `ContainerCreating` and fail with a cloud-style `FailedAttachVolume` event.

This document therefore uses kind to demonstrate the **related node-affinity scheduling conflict** and the Deployment remedies. The cloud CSI multi-attach behavior is explained separately so that the lab does not promise an event that local-path cannot reliably produce.

### Useful troubleshooting commands

```bash
# --- Inspect the Pod failure ---
kubectl describe pod <pod-name> -n monitoring
kubectl get events -n monitoring --sort-by=.lastTimestamp

# --- Inspect PVC and PV ---
kubectl get pvc -n monitoring
kubectl describe pvc <pvc-name> -n monitoring
kubectl get pv
kubectl describe pv <pv-name>

# --- Compare Pod placement with PV topology ---
kubectl get pods -n monitoring -o wide

# --- Inspect CSI attachment state, when applicable ---
kubectl get volumeattachment
kubectl describe volumeattachment <volumeattachment-name>

# --- Inspect Deployment strategy ---
kubectl get deployment logger -n monitoring \
  -o jsonpath='{.spec.strategy}'; echo

# --- Manual recovery: scale down, wait, then scale up ---
# Scale down
kubectl scale deployment logger --replicas=0 -n monitoring

# Watch until all logger Pods have terminated
kubectl get pods -n monitoring -w

# Press Ctrl+C after all logger Pods have disappeared.

# Verify that no logger Pods remain
kubectl get pods -n monitoring

# For CSI storage, verify detach/cleanup where applicable.

# Only after the required cleanup, scale back up
kubectl scale deployment logger --replicas=1 -n monitoring

# --- Configure the Deployment update strategy ---
kubectl patch deployment logger -n monitoring --type=merge \
  -p '{"spec":{"strategy":{"type":"Recreate","rollingUpdate":null}}}'

kubectl get deployment logger -n monitoring \
  -o jsonpath='{.spec.strategy}'; echo

kubectl rollout restart deployment logger -n monitoring

# --- Identify available StorageClasses ---
kubectl get storageclass

# --- Create an RWX claim from a manifest ---
kubectl apply -f 02-logger-rwx-pvc.yaml
kubectl get pvc -n monitoring

# --- Change the Deployment to use the RWX claim ---
kubectl patch deployment logger -n monitoring --type=merge \
  -p '{"spec":{"strategy":{"type":"RollingUpdate","rollingUpdate":{"maxSurge":"25%","maxUnavailable":"25%"}},"template":{"spec":{"volumes":[{"name":"logger-volume","persistentVolumeClaim":{"claimName":"my-azurefile"}}]}}}}'

# --- Scale to two replicas and inspect placement ---
kubectl scale deployment logger --replicas=2 -n monitoring
kubectl get pods -n monitoring -o wide
```

Execute the scale-up command only after confirming that the old Pods have terminated and the required storage cleanup has completed.

**Key habit:** Start with `kubectl describe pod` and read the exact event. Then inspect the PVC, PV topology, Pod placement, and-when CSI is involved-the `VolumeAttachment`. Distinguish `FailedScheduling`, `FailedAttachVolume`, and `FailedMount` before choosing a remedy; these indicate different failure stages.

---

## 3. Volume Attachment, Access Modes and Scheduling

The mental model for a single-node block volume is:

```text
PVC (accessModes: RWO)
        |
        ↓
PVC binds to a PV
        |
        ↓
The storage backend provides a volume with single-node read-write semantics
        |
        ↓
The volume can be mounted read-write from one node at a time
        |
        +--> Multiple Pods on that same node may use it
        |
        +--> A Pod on another node may be unable to use it
             while the volume is attached to the first node
```

### Access modes, accurately stated

| Mode | Name | Meaning |
|---|---|---|
| `RWO` | ReadWriteOnce | Read-write mounting is allowed from one node at a time. Multiple Pods on that same node may use the volume, if the application and filesystem permit it. |
| `ROX` | ReadOnlyMany | Read-only mounting is allowed from multiple nodes, if the backend supports it. |
| `RWX` | ReadWriteMany | Read-write mounting is allowed from multiple nodes, if the backend supports it. |
| `RWOP` | ReadWriteOncePod | The volume can be mounted read-write by a single Pod cluster-wide. This is a CSI-only capability; it became stable in Kubernetes 1.29. |

**The important distinction:** `RWO` is about the node, not the number of Pods. Two Pods on the same node can use an RWO volume. Two Pods on different nodes cannot both mount that RWO volume read-write at the same time.

Access modes are used for PV/PVC matching and communicate the supported mounting pattern. They should not be treated as a general application-level locking or data-consistency mechanism. The actual capabilities also depend on the storage driver and backend.

### Where the storage backend decides

RWX is a capability of the storage backend and its CSI driver, not something that can be created by changing a label in YAML.

| Backend | Typical access-mode considerations |
|---|---|
| Azure Disk | Commonly used as block storage with RWO semantics. Do not assume ordinary Azure Disk claims provide RWX. |
| Amazon EBS | Commonly used as block storage with RWO semantics. EBS Multi-Attach is a separate, restricted capability and does not make an ordinary EBS PVC a general-purpose RWX filesystem. |
| Google Persistent Disk | Access modes depend on disk type, CSI driver, and supported multi-writer features. Verify the exact GKE/storage configuration rather than assuming RWX. |
| Azure Files | File storage; supports shared access patterns including RWX when configured with a compatible protocol and CSI setup. |
| Amazon EFS | NFS file storage commonly used for RWX workloads. |
| Google Filestore | Managed NFS file storage commonly used for RWX workloads. |
| NFS server | Can provide RWX when the NFS server and client setup are correctly configured. |
| kind local-path | Node-local storage with PV node affinity; not a multi-node RWX backend. |

Changing a bound PVC from RWO to RWX is not a way to convert the underlying storage. Select an RWX-capable StorageClass/backend and create a new PVC for it. Plan data migration if the existing volume contains data that must be retained.

---

## 4. Lab 1 - Build the Setup and Trigger the Scheduling Conflict

### Scenario

The original cloud scenario uses a single-replica `logger` Deployment, a 1Gi RWO claim, and a rollout that can create a cross-node attachment conflict.

The kind version below demonstrates the **local-path equivalent at the scheduling layer**: the PV is pinned to the node where its local directory exists, while required Pod anti-affinity prevents the replacement Pod from using that same node during a surge rollout.

Do not expect the kind lab to produce the literal cloud CSI `Multi-Attach` event. The expected kind result is a `Pending` Pod with a scheduling event explaining the PV node-affinity conflict.

### Step 1: Create the claim and application

Save as `01-logger.yaml`:

```yaml
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: azure-managed-disk
  namespace: monitoring
spec:
  accessModes:
    - ReadWriteOnce
  storageClassName: <your-actual-storage-class>
  resources:
    requests:
      storage: 1Gi
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: logger
  namespace: monitoring
  labels:
    app: logger
spec:
  replicas: 1
  selector:
    matchLabels:
      app: logger
  strategy:
    type: RollingUpdate
    rollingUpdate:
      maxSurge: 25%
      maxUnavailable: 25%
  template:
    metadata:
      labels:
        app: logger
    spec:
      affinity:
        podAntiAffinity:
          requiredDuringSchedulingIgnoredDuringExecution:
            - labelSelector:
                matchExpressions:
                  - key: app
                    operator: In
                    values:
                      - logger
              topologyKey: kubernetes.io/hostname
      containers:
        - name: logger
          image: nginx:alpine
          imagePullPolicy: IfNotPresent
          ports:
            - containerPort: 80
          volumeMounts:
            - name: logger-volume
              mountPath: /usr/share/nginx/html
      volumes:
        - name: logger-volume
          persistentVolumeClaim:
            claimName: azure-managed-disk
```

Replace <your-actual-storage-class> with the StorageClass name you verified in Section 2. For example, use `local-path` if that is the class created by your local-path provisioner. Do not leave the placeholder unchanged when applying the manifest.

The required Pod anti-affinity rule prevents two `logger` Pods from being scheduled on the same node. During a RollingUpdate, the old Pod is still present when the surge Pod is created, so the new Pod cannot use the old Pod's node.

Apply the resources:

```bash
kubectl apply -f 01-logger.yaml
kubectl rollout status deployment logger -n monitoring
kubectl get pods -n monitoring -o wide
```

Example output:

```text
NAME                      READY   STATUS    RESTARTS   AGE   NODE
logger-6cf5df489f-txkrn   1/1     Running   0          30s   volume-lab-worker
```

### Step 2: Inspect the PV's node affinity

```bash
PV=$(kubectl get pvc azure-managed-disk -n monitoring \
  -o jsonpath='{.spec.volumeName}')

kubectl describe pv "$PV"
```

Find the `Node Affinity` section. For local-path, it identifies the node where the local volume directory is available.

The PV is therefore constrained to the node on which the original Pod was provisioned.

### Step 3: Trigger the rollout scheduling conflict

```bash
kubectl rollout restart deployment logger -n monitoring
kubectl get pods -n monitoring -o wide -w
```

The Deployment creates a replacement Pod as part of the RollingUpdate. The old Pod is still present, and required anti-affinity prevents the new Pod from using the same node.

With local-path, the PV's node affinity also restricts the replacement Pod to the original node.

**Expected result:** the replacement Pod remains `Pending`. Its scheduling events should report that the PV's node affinity conflicts with the nodes available after applying the Pod's anti-affinity rules. Exact event wording depends on the Kubernetes version and scheduler.

Inspect the Pod and events:

```bash
kubectl get pods -n monitoring -o wide
kubectl describe pod <new-pod-name> -n monitoring
kubectl get events -n monitoring --sort-by=.lastTimestamp
```

You may see a scheduling message similar in meaning to:

```text
0/... nodes are available:
... node(s) didn't match PersistentVolume's node affinity
... node(s) didn't match pod anti-affinity rules
```

This is a **scheduling conflict**, not a CSI `FailedAttachVolume` event. The Pod has not been scheduled to the other worker, so it has not reached the cloud-style attach stage.

### Step 4: Understand the equivalent cloud CSI failure

On a cloud cluster using a CSI block disk, the PV topology may permit scheduling on another node in the same storage topology (for example, the same availability zone). If the old Pod's volume is still attached to the first node, the CSI attach operation for the second node can fail with `FailedAttachVolume` / `Multi-Attach`.

The cloud failure occurs at the **attachment stage**; the kind local-path example fails earlier at the **scheduling stage**.

### Step 5: Read the whole picture before acting

```bash
kubectl get pv
kubectl get pvc -n monitoring
kubectl get pods -n monitoring -o wide
kubectl describe pod <new-pod-name> -n monitoring
kubectl rollout status deployment logger -n monitoring --timeout=10s
```

During the intentionally blocked rollout, this command may time out because the replacement Pod is still Pending. That timeout is expected in this lab; use the Pod events and scheduling details to diagnose the conflict.

For the local-path lab, the diagnosis is:

- The old Pod is still running on the PV's node.
- The replacement Pod is blocked by required Pod anti-affinity.
- The PV is constrained to the original node by node affinity.
- No eligible node satisfies both constraints.

**What you learned:** The kind lab demonstrates how Pod anti-affinity and local PV node affinity can block a rollout. A cloud CSI multi-attach error is a related but distinct failure that occurs during volume attachment after scheduling.

---

## 5. Lab 2 - The Manual Fix: Scale to Zero and Back

### Scenario

Unblock the Deployment by ensuring that the old Pod is removed before a replacement Pod is created. This is the manual workaround for the source scenario and also resolves the local-path scheduling conflict.

### Step 1: Scale down

```bash
# Scale down
kubectl scale deployment logger --replicas=0 -n monitoring

# Watch until all logger Pods have terminated
kubectl get pods -n monitoring -w

# Press Ctrl+C after all logger Pods have disappeared.

# Verify that no logger Pods remain
kubectl get pods -n monitoring
```

Expected result when the namespace has no remaining Pods:

```text
No resources found in monitoring namespace.
```

For CSI-backed cloud storage, do not assume that Pod disappearance alone proves the disk has detached. Check the relevant attachment state and events before relying on the volume being available on another node.

For local-path, the PV remains associated with its original node; there is no cloud CSI detach operation to wait for.

### Step 2: Scale back up

```bash
kubectl scale deployment logger --replicas=1 -n monitoring
kubectl get pods -n monitoring -o wide -w
```

The old Pod is gone, so required anti-affinity no longer prevents the replacement Pod from using the original node. The local-path PV's node affinity directs it to that node.

Expected result: one `logger` Pod becomes `Running` on the node associated with the PV.

### Step 3: Understand why this is not a permanent configuration fix

The scale-to-zero operation does not change the Deployment's update strategy. A future rollout can recreate the same overlap or scheduling/attachment problem.

It also causes a complete application outage while the replica count is zero and the replacement Pod starts.

**What you learned:** Scaling to zero and back is an operational workaround. It creates a sequential Pod lifecycle for this recovery, but it does not change the Deployment's future rollout behavior.

---

## 6. Lab 3 - The Deployment-Level Fix: Recreate Strategy

### Scenario

Configure the Deployment to terminate its old Pods before creating replacement Pods during an update. This removes Deployment-managed overlap, which is useful when a workload uses a single-node RWO volume and update downtime is acceptable.

### Step 1: Change the Deployment strategy

Use a JSON merge patch:

```bash
kubectl patch deployment logger -n monitoring --type=merge \
  -p '{"spec":{"strategy":{"type":"Recreate","rollingUpdate":null}}}'
```

The `strategy` field is mutable. `Recreate` is a Deployment update strategy; it is not a storage setting.

### Step 2: Restart and observe the replacement order

```bash
kubectl rollout restart deployment logger -n monitoring
kubectl get pods -n monitoring -o wide -w
```

With the watch running, observe that the old Deployment Pod terminates before the replacement Pod is created.

The new Pod can then be scheduled to the node allowed by the PV's node affinity, without the old Pod still triggering the required anti-affinity rule.

### Step 3: Verify the strategy

```bash
kubectl get deployment logger -n monitoring \
  -o jsonpath='{.spec.strategy}'; echo
```

Example output:

```json
{"type":"Recreate"}
```

Future Deployment template updates use the configured strategy, including updates initiated by a CI/CD pipeline.

### Step 4: Understand the trade-off

With `Recreate`, an update has an availability gap while the old Pod is terminated and the new Pod is created, scheduled, mounted, and made Ready.

| Requirement | Appropriate approach |
|---|---|
| Normal stateless workload with multiple replicas and availability during updates | `RollingUpdate`, with suitable readiness probes and rollout settings |
| Workload uses an RWO volume and update downtime is acceptable | `Recreate` may avoid Deployment-managed Pod overlap |
| Multiple Pods on different nodes must concurrently read/write the same data | Use an RWX-capable storage backend, if the application supports concurrent access |

**Important:** `Recreate` prevents the Deployment from intentionally overlapping old and new Pods during an update. It does not guarantee that a stale CSI attachment will disappear. If a new Pod still cannot attach the volume after the old Pod has terminated, inspect the CSI `VolumeAttachment`, controller logs, and storage-provider events.

**What you learned:** `Recreate` is the declarative Deployment-level alternative to manually scaling to zero. It avoids overlap during Deployment updates, at the cost of downtime. It is not a universal repair for every storage attachment failure.

---

## 7. Lab 4 - The Storage Fix: RWX Instead of RWO

### Scenario

The requirement is now different: multiple `logger` Pods on different nodes must mount and read/write the same volume concurrently.

An RWO volume does not provide concurrent read-write mounting from multiple nodes. The solution is a storage backend and driver that support `ReadWriteMany`.

Examples include Azure Files, Amazon EFS, Google Filestore, and a correctly configured NFS server.

**Important kind limitation:** kind's default local-path StorageClass does not provide RWX. Therefore, the RWX lab below is **not a runnable default kind lab**. It is a configuration template for a separate Kubernetes cluster that already has a verified RWX-capable storage backend and StorageClass.

Examples of suitable backends include Azure Files, Amazon EFS, Google Filestore, and a correctly configured NFS CSI driver or provisioner.

A working NFS/RWX setup requires an NFS server, an exported directory, and a compatible NFS CSI driver or provisioner. A bare NFS server Pod and a hand-written PV are not sufficient unless the server actually exports the requested path and the Kubernetes nodes can mount it.

**Do not apply the RWX PVC using kind's default local-path StorageClass.** Use a separately configured RWX-capable cluster and its actual StorageClass name. The `<rwx-storage-class>` value in the PVC manifest is a placeholder that must be replaced before applying the manifest.

### Step 1: Identify an RWX-capable StorageClass

On a cluster configured with an RWX-capable storage driver:

```bash
kubectl get storageclass
```

Identify the StorageClass documented by your cloud/provider administrator for RWX use. Examples may include an Azure Files, EFS, Filestore, or NFS-backed class. The actual StorageClass name depends on the cluster installation.

Do not assume that a StorageClass supports RWX based only on its name. Verify the CSI driver and provider documentation.

### Step 2: Create a new RWX claim

Save as `02-logger-rwx-pvc.yaml`.

Before applying it, replace `<rwx-storage-class>` with the actual StorageClass name provided by your RWX-capable storage installation. The placeholder is not a valid StorageClass name:

```yaml
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: my-azurefile
  namespace: monitoring
spec:
  accessModes:
    - ReadWriteMany
  storageClassName: <rwx-storage-class>
  resources:
    requests:
      storage: 1Gi
```

Apply it:

```bash
kubectl apply -f 02-logger-rwx-pvc.yaml
kubectl get pvc my-azurefile -n monitoring
```

Wait for the claim to become `Bound`. Some StorageClasses use `WaitForFirstConsumer`, so binding may occur only after a Pod that uses the claim is created.

Example output after successful provisioning:

```text
NAME           STATUS   VOLUME             CAPACITY   ACCESS MODES
my-azurefile   Bound    pvc-xxxx            1Gi        RWX
```

The example volume name is illustrative; Kubernetes assigns the actual PV name.

### Step 3: Point the Deployment at the RWX claim

The following patch changes the Deployment's volume claim and restores the RollingUpdate strategy:

```bash
kubectl patch deployment logger -n monitoring --type=merge \
  -p '{"spec":{"strategy":{"type":"RollingUpdate","rollingUpdate":{"maxSurge":"25%","maxUnavailable":"25%"}},"template":{"spec":{"volumes":[{"name":"logger-volume","persistentVolumeClaim":{"claimName":"my-azurefile"}}]}}}}'
```

Check the Deployment and Pod status:

```bash
kubectl rollout status deployment logger -n monitoring --timeout=120s
kubectl get pods -n monitoring -o wide
kubectl get pvc -n monitoring
```

### Step 4: Scale to two replicas

The original Deployment includes required Pod anti-affinity, so the two Pods must be scheduled on different nodes.

```bash
kubectl scale deployment logger --replicas=2 -n monitoring
kubectl get pods -n monitoring -o wide
```

If the RWX claim is provisioned correctly and there are enough eligible nodes, both Pods can mount the same shared volume.

**Verify the shared data, not just the Pod status:** A useful RWX test writes a uniquely named file through one Pod and reads that file through the other Pod. This confirms that both mounts access the same export. The exact commands depend on the container image and mounted path.

For example, with a shell-capable test container mounting the claim at `/usr/share/nginx/html`, as configured in the logger Deployment:

```bash
# Write through the first Pod
kubectl exec -n monitoring <pod-1> -- sh -c \
  'echo shared-storage-test > /usr/share/nginx/html/rwx-check.txt'

# Read through the second Pod
kubectl exec -n monitoring <pod-2> -- \
  cat /usr/share/nginx/html/rwx-check.txt
```

The expected output is:

```text
shared-storage-test
```

**What you learned:** RWX is the storage-level solution when concurrent multi-node read/write access is a real application requirement. It removes the single-node mounting restriction, but it does not automatically guarantee zero downtime. Availability still depends on replica count, readiness, rollout settings, storage availability, and application behavior. Concurrent writers may also need application-level coordination or file locking.

---

## 8. General Volume-Attach Troubleshooting Workflow

```text
           Pod is not starting; inspect its events
                           |
                           ↓
               kubectl describe pod <name>
                           |
       +-------------------+-------------------+
       |                   |                   |
       ↓                   ↓                   ↓
FailedScheduling   FailedAttachVolume    FailedMount
       |                   |                   |
       ↓                   ↓                   ↓
 Check scheduler   Check CSI attach      Check mount source,
 events, node      events and            filesystem, permissions,
 selectors, PV     VolumeAttachment      driver and node state
 node affinity     where applicable
       |                   |
       ↓                   ↓
 Is PV node        Is the volume still
 affinity          attached to another
 compatible?       node?
       |                   |
       ↓                   ↓
 Check Pod         Inspect old Pod,
 anti-affinity,    VolumeAttachment,
 taints,           CSI controller/node
 tolerations       logs and provider events
                           |
                           ↓
                   Choose a remedy based on
                   the actual failure mechanism
                           |
         +-----------------+-----------------+
         |                 |                 |
         ↓                 ↓                 ↓
 Deployment overlap   Stale attachment   Concurrent multi-node
 is the issue         or detach issue    access is required
         |                 |                 |
         ↓                 ↓                 ↓
 Recreate or scale    Diagnose CSI       RWX-capable backend
 to zero and back     detach path        and a new claim
```

### Diagnostic sequence

1. **Read the Pod events first.**

   ```bash
   kubectl describe pod <pod-name> -n monitoring
   kubectl get events -n monitoring --sort-by=.lastTimestamp
   ```

2. **Check Pod placement and the claim.**

   ```bash
   kubectl get pods -n monitoring -o wide
   kubectl get pvc -n monitoring
   kubectl get pv
   ```

3. **Inspect PV topology.**

   ```bash
   kubectl describe pv <pv-name>
   ```

   Look at `Node Affinity` and confirm whether the scheduled node is eligible to use the volume.

4. **For CSI-backed volumes, inspect attachment state.**

   ```bash
   kubectl get volumeattachment
   kubectl describe volumeattachment <volumeattachment-name>
   ```

   A `VolumeAttachment` object is relevant to CSI volumes that use Kubernetes attach/detach handling. Do not expect it for local-path storage.

5. **Check whether the old Pod is actually terminating.**

   ```bash
   kubectl get pods -n monitoring -o wide
   kubectl describe pod <old-pod-name> -n monitoring
   ```

   Inspect deletion timestamps, finalizers, node health, and events. A `Terminating` status by itself does not prove that a finalizer is holding the volume.

6. **Select the fix based on the diagnosis.**

   - Deployment overlap with an RWO volume and downtime acceptable: consider `Recreate`.
   - Immediate recovery needed: scale to zero, wait for Pod termination and verify storage detach where applicable, then scale up.
   - Concurrent multi-node access required: use a supported RWX backend and a new PVC.
   - CSI attachment remains after the old Pod is gone: investigate the CSI driver and provider detach path; do not assume changing the Deployment strategy will repair it.
   - PV node affinity conflicts with Pod scheduling: correct the scheduling constraints or use storage provisioned for the intended topology.

### One-line decision table

| Requirement or finding | Appropriate action |
|---|---|
| "I need to recover the workload now" | Scale to zero, wait for Pod termination and required storage cleanup, then scale back up |
| "Deployment updates must not overlap; downtime is acceptable" | Configure `strategy: Recreate` |
| "Pods on different nodes must concurrently read/write the same data" | Use an RWX-capable backend and a new claim |
| "Old Pod is stuck in Terminating" | Diagnose why deletion is blocked; inspect finalizers, node state, and storage cleanup |
| "PV node affinity conflicts with Pod placement" | Fix scheduling constraints or provision storage in the correct topology |
| "Old Pod is gone but CSI volume remains attached" | Investigate CSI detach and provider attachment state |

---

## 9. Cleanup

Delete the namespace and all namespaced resources inside it:

```bash
kubectl delete namespace monitoring
```

Delete the kind cluster when you no longer need it:

```bash
kind delete cluster --name volume-lab
kind get clusters
```

**Note:** If you used a cloud cluster for the RWX lab, clean up the PVC and any dynamically provisioned cloud storage according to your provider's reclaim policy. Deleting a namespace does not always mean the underlying storage asset is deleted; verify the PV reclaim policy and provider-side resources.
