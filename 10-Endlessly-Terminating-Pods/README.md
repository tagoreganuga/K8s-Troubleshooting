# K8s Troubleshooting: Endlessly Terminating Pods

## Table of Contents

- [1. Understand Terminating Resources](#1-understand-terminating-resources)
- [2. Prepare Your Local kind Environment](#2-prepare-your-local-kind-environment)
- [3. The Deletion Lifecycle](#3-the-deletion-lifecycle)
- [4. Lab 1 - Grace Period in Action (Normal Deletion)](#4-lab-1---grace-period-in-action-normal-deletion)
- [5. Lab 2 - Finalizer Blocks Deletion](#5-lab-2---finalizer-blocks-deletion)
- [6. Lab 3 - Force Deletion and Its Risks](#6-lab-3---force-deletion-and-its-risks)
- [7. Lab 4 - Stuck Namespace in Terminating](#7-lab-4---stuck-namespace-in-terminating)
- [8. General Terminating Resource Troubleshooting Workflow](#8-general-terminating-resource-troubleshooting-workflow)
- [9. Cleanup](#9-cleanup)

---

## 1. Understand Terminating Resources

You run `kubectl delete pod NAME`, it prints `deleted` - and minutes later the Pod is still there, stuck in `Terminating`. The same can happen to a PVC, and in the worst case an entire namespace sits in `Terminating` forever.

The key insight: `kubectl delete` requests deletion; it does not necessarily remove the object immediately. The API server sets `metadata.deletionTimestamp` and deletion proceeds subject to the applicable graceful-termination period and finalizers. The object remains until the required deletion conditions are satisfied and all finalizers have been removed. A stalled grace period, finalizer cleanup, or other deletion-related problem can leave the object in `Terminating`.

Three distinct situations behind a stuck `Terminating`:

| Situation | What you see | Root cause |
|---|---|---|
| Grace period in progress | `Terminating` for up to `terminationGracePeriodSeconds` (default 30s) | Normal: the container is being given time to shut down |
| Stuck finalizer | `Terminating` for many minutes, `deletionTimestamp` set long ago | A finalizer blocks; its controller either is gone or never runs its cleanup |
| Unresponsive node | Pod remains `Terminating`, and its node is NotReady or unreachable | The kubelet may be unable to complete or confirm termination. Investigate the node first; force deletion is a last resort after assessing the risk. |

**Important:** Before reaching for `--force` or removing finalizers, always identify what is preventing deletion. Force deletion removes a Pod object from the API server without waiting for kubelet confirmation that its processes have stopped. Removing finalizers allows an object to be deleted without completing the cleanup those finalizers were protecting. Neither operation guarantees that running processes or external resources have been stopped or cleaned up.

---

## 2. Prepare Your Local kind Environment

### Prerequisites

Install Docker, kind, and kubectl. Verify:

```bash
docker version
kind version
kubectl version --client
jq --version 2>/dev/null || echo "jq optional but useful"
```

### Create a kind cluster

This lab uses a separate cluster so it does not interfere with other labs.

```bash
kind create cluster --name terminating-lab
kind get clusters
kubectl cluster-info --context kind-terminating-lab
kubectl get nodes -o wide
```

Create a dedicated namespace:

```bash
kubectl create namespace terminating-lab
kubectl config set-context --current --namespace=terminating-lab
kubectl get namespace terminating-lab
```

All manifests below explicitly use `terminating-lab`, so they work even if your current namespace changes.

### Useful troubleshooting commands

```bash
# --- Deletion state of any object ---
kubectl get pod <name> -n terminating-lab \
  -o jsonpath='deletionTimestamp: {.metadata.deletionTimestamp}{"\n"}grace: {.metadata.deletionGracePeriodSeconds}{"\n"}finalizers: {.metadata.finalizers}{"\n"}'

# --- Watch a deletion ---
kubectl get pod <name> -n terminating-lab -w

# --- Normal deletion with a custom grace period ---
kubectl delete pod <name> -n terminating-lab --grace-period=5
kubectl delete deployment <name> -n terminating-lab --timeout=1m

# --- Finalizer removal (surgical) ---
kubectl patch pod <name> -n terminating-lab \
  -p '{"metadata":{"finalizers":null}}'
kubectl patch pvc <name> -n terminating-lab \
  -p '{"metadata":{"finalizers":null}}'

# --- Force deletion (last resort) ---
kubectl delete pod <name> -n terminating-lab --force --grace-period=0

# --- Find all objects with finalizers in a namespace ---
kubectl get all,secrets,configmaps,pvc -n terminating-lab \
  -o jsonpath='{range .items[*]}{.kind}{"\t"}{.metadata.name}{"\t"}{.metadata.finalizers}{"\n"}{end}'

# --- Namespace status and finalizers ---
kubectl get namespace <name> -o yaml
kubectl get namespace <name> -o jsonpath='{.spec.finalizers}'; echo

# --- Namespace finalize (last resort, after confirming empty) ---
kubectl get namespace <name> -o json > <name>.json
# edit <name>.json: set .spec.finalizers to []
kubectl replace --raw /api/v1/namespaces/<name>/finalize -f <name>.json

# --- PVC protection finalizer (the common "real" one) ---
kubectl get pvc -n terminating-lab
# kubernetes.io/pvc-protection: prevents PVC deletion while a Pod is using it
# kubernetes.io/pv-protection: prevents PV deletion while it is bound to a PVC
```

**Key habit:** Read before you force. `deletionTimestamp` tells you how long deletion has been pending; `finalizers` tells you what is still holding the object; `kubectl get nodes` tells you whether the kubelet could even have confirmed the shutdown. Each of the three answers points to a different fix.


---

## 3. The Deletion Lifecycle

Deleting a Pod is a negotiation between three parties, and understanding it explains every stuck-Terminating symptom:

```bash
kubectl delete pod NAME
        |
        ↓
API server receives deletion request
        |
        ↓
Sets metadata.deletionTimestamp
        |
        +----------------------------------+
        |                                  |
        ↓                                  ↓
  Kubelet handles                      Finalizer controllers
  Pod termination                      handle cleanup
        |                                  |
        ↓                                  ↓
  Graceful termination begins          Complete required cleanup
        |                                  |
        ↓                                  ↓
  Run PreStop hooks (if configured)    Remove finalizer entries
        |                                  |
        ↓                                  |
  Send SIGTERM to container process        |
        |                                  |
        ↓                                  |
  Wait for remaining grace period          |
        |                                  |
        ↓                                  |
  SIGKILL if required                      |
        |                                  |
        +---------------+------------------+
                        |
                        ↓
          Grace period has expired or
          graceful termination is complete,
          and all finalizers are removed
                        |
                        ↓
                API object disappears
```

The three parties and what can stall each:

| Step | Who | Can stall when |
|---|---|---|
| Graceful shutdown | kubelet | The process takes too long to stop, the grace period is long, or the node is NotReady or unreachable. |
| PreStop hooks | kubelet | A configured `PreStop` hook hangs or takes too long to complete. |
| Finalizers | each finalizer's controller | The controller responsible for cleanup is no longer running, has failed, or cannot complete its cleanup work. |

### Finalizers in one paragraph

A finalizer is a string stored in `metadata.finalizers`. It signals that cleanup or another prerequisite must be completed before Kubernetes removes the object. A controller or other component responsible for that finalizer watches for the deletion request, performs the required work, and removes its finalizer entry. The finalizer key itself does not contain the cleanup code or guarantee that a controller is running. When an object has a deletion timestamp and its finalizer list is non-empty, the API server keeps the object marked for deletion instead of removing it. Once all finalizers are removed and the other deletion conditions are satisfied, Kubernetes can remove the object. Finalizers are used for several deletion-related safeguards. Examples include PVC/PV protection, foreground and orphan deletion through garbage collection, and namespace finalization. These mechanisms use different finalizer entries and controllers; owner references themselves are not finalizers.

> The critical production rule: **never** remove a finalizer you do not understand. It exists to prevent exactly the data-loss scenario its controller was written to handle - for example deleting a PVC still in use because its volume was never released. Removing the finalizer skips that safety check.

---

## 4. Lab 1 - Grace Period in Action (Normal Deletion)

### Scenario

A Pod whose process handles SIGTERM exits promptly. Another Pod ignores SIGTERM and remains in termination until the grace period expires and the kubelet requests forced shutdown.

### Step 1: Create a Pod with a long grace period

Save as `01-graceful-pod.yaml`. The process traps SIGTERM and shuts down promptly :

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: graceful
  namespace: terminating-lab
  labels:
    app: graceful
spec:
  terminationGracePeriodSeconds: 20
  containers:
    - name: app
      image: busybox:1.36
      command: ["sh", "-c", "trap 'echo caught SIGTERM; exit 0' TERM; while true; do sleep 1; done"]
```

Save as `01-ignorant-pod.yaml`. The process ignores SIGTERM entirely (`trap '' TERM`), so the kubelet must SIGKILL it at the deadline :

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: ignorant
  namespace: terminating-lab
  labels:
    app: ignorant
spec:
  terminationGracePeriodSeconds: 20
  containers:
    - name: app
      image: busybox:1.36
      command: ["sh", "-c", "trap '' TERM; while true; do sleep 1; done"]
```

Apply both:

```bash
kubectl apply -f 01-graceful-pod.yaml
kubectl apply -f 01-ignorant-pod.yaml
kubectl get pods -n terminating-lab -w
```

### Step 2: Delete both and watch

```bash
kubectl delete pod graceful ignorant -n terminating-lab --wait=false
kubectl get pods -n terminating-lab -w
```

The deletion requests are submitted without waiting for the Pods to disappear. The `graceful` Pod should exit promptly after its process handles SIGTERM. The `ignorant` Pod should remain in termination until its 20-second grace period expires and the kubelet requests forced termination.

Use `kubectl get pods -n terminating-lab -w` to observe the deletion progress. The graceful Pod may disappear before you see its `Terminating` state.


### Step 3: See the deadline in the object

Create the `ignorant` Pod and request deletion without waiting for the command to finish. Quickly inspect its deletion timestamp and grace period while it is terminating:

```bash
kubectl apply -f 01-ignorant-pod.yaml

kubectl delete pod ignorant -n terminating-lab --wait=false

kubectl get pod ignorant -n terminating-lab \
  -o jsonpath='deletionTimestamp: {.metadata.deletionTimestamp}{"\n"}gracePeriod: {.metadata.deletionGracePeriodSeconds}{"\n"}'
```

Example output:

```text
deletionTimestamp: <YEAR>-<MONTH>-<DAY>T<HOUR>:<MINUTE>:<SECOND>Z
gracePeriod: 20
```

The timestamp is an example and will vary. The Pod may disappear before you inspect it, depending on command timing.

### Step 4: Shorten the grace period at delete time

Kubernetes allows you to override the grace period for an individual deletion request.

Recreate the `ignorant` Pod and delete it with a five-second grace period:

```bash
kubectl apply -f 01-ignorant-pod.yaml

kubectl delete pod ignorant -n terminating-lab --grace-period=5
```

Because the process ignores SIGTERM, the kubelet requests forced termination when the five-second grace period expires. The Pod should normally disappear after approximately five seconds, although actual timing may vary.

A grace period of `0` requires the additional `--force` flag to perform force deletion. Without `--force`, kubectl uses a one-second grace period instead.

**What you learned:** A short-lived `Terminating` state is normal and healthy. The default Pod termination grace period is 30 seconds unless configured otherwise. Processes that exit after receiving SIGTERM finish sooner, while processes that ignore SIGTERM are forcibly terminated when the grace period expires. To improve slow graceful shutdowns, fix the application's SIGTERM handling or adjust `terminationGracePeriodSeconds` in the workload's Pod template. You can also override the grace period for an individual deletion request using `--grace-period`. Avoid force deletion unless necessary.

---

## 5. Lab 2 - Finalizer Blocks Deletion

### Scenario

A Pod carries a custom finalizer, but the controller responsible for it no longer exists. The Pod stays `Terminating` forever. You learn to identify the blockage and clear it surgically.

### Step 1: Create a Pod with a finalizer and no controller

Save as `02-finalizer-pod.yaml`. Simulate a dead controller by adding a finalizer directly and never removing it :

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: blocked
  namespace: terminating-lab
  labels:
    app: blocked
  finalizers:
    - example.com/block-deletion
spec:
  containers:
    - name: app
      image: busybox:1.36
      command: ["sleep", "3600"]
```

Apply and then delete:

```bash
kubectl apply -f 02-finalizer-pod.yaml
kubectl get pod blocked -n terminating-lab
kubectl delete pod blocked -n terminating-lab
```

The delete command hangs (it waits for the object to disappear). Press Ctrl+C - the deletion request was still registered. Check the Pod:

```bash
kubectl get pod blocked -n terminating-lab
```

```text
NAME      READY   STATUS        RESTARTS   AGE
blocked   1/1     Terminating   0          2m
```

The Pod sits in `Terminating` indefinitely - five minutes later, it is still there.

### Step 2: Diagnose the blockage

Check the deletion markers on the object:

```bash
kubectl get pod blocked -n terminating-lab \
  -o jsonpath='deletionTimestamp: {.metadata.deletionTimestamp}{"\n"}finalizers: {.metadata.finalizers}{"\n"}'
```

```text
deletionTimestamp: <YEAR>-<MONTH>-<DAY>T<HOUR>:<MINUTE>:<SECOND>Z
finalizers: ["example.com/block-deletion"]
```

`deletionTimestamp` is set (deletion is registered) and `finalizers` is non-empty (removal is blocked). Nothing else in the cluster owns `example.com/block-deletion` - the finalizer's controller is gone, so nothing will ever clear it. This is the signature of a stuck finalizer.

### Step 3: Fix by removing the finalizer

If you have confirmed the finalizer's owner no longer exists (or its cleanup is genuinely not needed), clear it with a patch:

```bash
kubectl patch pod blocked -n terminating-lab \
  -p '{"metadata":{"finalizers":null}}'
kubectl get pod blocked -n terminating-lab
```

```text
Error from server (NotFound): pods "blocked" not found
```

Once the finalizer list is empty, the finalizer no longer blocks deletion. If the Pod's grace period has also expired and other deletion conditions are satisfied, the API object can be removed. In this lab, the earlier wait allows the grace period to expire before the finalizer is cleared.

**What you learned:** A `Terminating` state that outlasts the grace period by minutes means a finalizer is blocking. Diagnose with `deletionTimestamp` (set) plus `finalizers` (non-empty). The correct fix is to resolve the finalizer's owner; the pragmatic fix, when the owner is provably gone, is `kubectl patch ... -p '{"metadata":{"finalizers":null}}'`. Never strip a finalizer whose controller might still need to run - the cleanup it gates would be skipped.

---

## 6. Lab 3 - Force Deletion and Its Risks

### Scenario

Force deletion is often used too quickly. This lab demonstrates what force deletion does to a healthy Pod and explains the unmanaged-container risk that can occur when a node becomes unreachable. The node-failure scenario is explained conceptually; this lab does not simulate an unreachable node.

### Step 1: See what force does to a healthy Pod

Save as `03-force-pod.yaml`

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: force-demo
  namespace: terminating-lab
spec:
  containers:
    - name: app
      image: busybox:1.36
      command: ["sh", "-c", "while true; do sleep 1; done"]
```

```bash
kubectl apply -f 03-force-pod.yaml
kubectl get pod force-demo -n terminating-lab
```

Delete it with force and zero grace:

```bash
kubectl delete pod force-demo -n terminating-lab --force --grace-period=0
```

```text
Warning: Immediate deletion does not wait for confirmation that the running resource has been terminated. The resource may continue to run on the cluster indefinitely.
pod "force-demo" force deleted from terminating-lab namespace
```

Note two important points:

- The warning confirms that force deletion does not wait for the kubelet to confirm that the running container has stopped.
- The Pod object is removed from the API server, but this does not guarantee that the container or process has stopped on the node.

**Important:** Force deletion does not ordinarily bypass finalizers. If a Pod still has a finalizer, that finalizer can continue to prevent the API object from being removed.


### Step 2: Understand the unmanaged-container risk

Force deletion removes the Pod object from the API server without waiting for confirmation from the kubelet that the container has stopped.

Consider a scenario where a Pod is running on a node that becomes unreachable:

1. The API server cannot communicate with the kubelet on that node.
2. You force-delete the Pod using `--force --grace-period=0`.
3. The Pod object disappears from the API server.
4. However, the original container or process may still be running on the unreachable node.
5. Kubernetes may schedule a replacement Pod on another node.

This can result in two instances of the same workload running simultaneously.

**Important:** This is a conceptual demonstration of the risk. The current kind lab does not simulate an unreachable node or verify that an orphaned container continues running.


| Situation | Correct assessment |
|---|---|
| Pod on a healthy node | Normal deletion is preferred. Force deletion still does not wait for kubelet confirmation. |
| Pod blocked by a finalizer | Investigate and resolve the finalizer. Force deletion does not ordinarily bypass finalizers. |
| Pod on a NotReady node | Risky: the process may continue running without API tracking. Investigate the node failure and confirm that the original workload cannot continue before replacing it. |

### Step 3: When force is the right call


**Special caution for StatefulSets:**

A legitimate use case for force deletion is a StatefulSet Pod whose node has been permanently lost.

StatefulSet Pods have stable identities and may use persistent storage. Force-deleting a StatefulSet Pod while its node is unreachable can create two instances with the same identity if the original Pod is still running.

A node being reported as `NotReady` does not prove that the original Pod has stopped.

For a genuinely lost-node scenario, the safe procedure is:

1. Investigate the node and confirm that it has been permanently lost or is otherwise prevented from running the original workload.
2. Ensure the original Pod cannot continue running. Fence or power off the node if necessary.
3. Force-delete the lost Pod:

   ```bash
   kubectl delete pod <pod-name> -n <namespace> --force --grace-period=0
   ```

4. Handle persistent volumes appropriately, including reattaching or decommissioning them as required, before allowing the replacement Pod to use the storage.

**Important:** Force deletion should always follow investigation of the node. Never use it as the first response to a StatefulSet Pod stuck in `Terminating`.

**What you learned:** `--force --grace-period=0` removes a Pod object from the API server without waiting for confirmation from the kubelet that its processes have stopped. It does not ordinarily bypass finalizers. On an unreachable node, the original processes may continue running without API tracking. Investigate and resolve finalizers separately, confirm the original workload cannot continue before allowing a replacement, and use force deletion only when justified.

---

## 7. Lab 4 - Stuck Namespace in Terminating

### Scenario

An entire namespace can remain in `Terminating` when Kubernetes cannot complete namespace cleanup. Possible causes include remaining namespaced resources, finalizers on those resources, unavailable API services, or problems during API discovery. The namespace controller must successfully discover and remove the namespace's contents before it can complete namespace finalization.

### Step 1: Create a namespace and get it stuck

Create the namespace, then simulate the stuck state - add a finalizer to an object inside it that nothing will clear:

```bash
kubectl create namespace stuck-ns
kubectl create -f - <<'EOF'
apiVersion: v1
kind: Secret
metadata:
  name: leftover
  namespace: stuck-ns
  finalizers:
    - example.com/never-clears
type: Opaque
stringData:
  key: value
EOF
```

Now try to delete the namespace:

```bash
kubectl delete namespace stuck-ns
```

The command blocks. In a second terminal:

```bash
kubectl get namespace stuck-ns
```

```text
NAME       STATUS        AGE
stuck-ns   Terminating   2m
```

### Step 2: Diagnose what is blocking

The namespace status tells you the stage it is waiting on:

```bash
kubectl get namespace stuck-ns -o yaml
```

The `status.conditions` show the content phase; check the spec finalizers:

```bash
kubectl get namespace stuck-ns \
  -o jsonpath='{.spec.finalizers}'; echo
```

```text
["kubernetes"]
```

`kubernetes` is still present, meaning the namespace controller has not finished - it cannot, because the `leftover` Secret inside cannot be removed while its own finalizer blocks it. Find the blocking object:

```bash
kubectl get all,secrets,configmaps,pvc -n stuck-ns -o jsonpath='{range .items[*]}{.kind}{"\t"}{.metadata.name}{"\t"}{.metadata.finalizers}{"\n"}{end}'
```

**Important:** This command checks common resource types, but it does not cover every namespaced API resource or custom resource. If the namespace remains stuck, inspect `status.conditions` and check whether API discovery or unavailable API services are preventing namespace cleanup.

```text
Secret     leftover     ["example.com/never-clears"]
```

The chain is: stuck object → stuck namespace controller → stuck namespace.

### Step 3: Fix from the bottom up

Clear the blocking object's finalizer first - then the namespace controller finishes on its own:

```bash
kubectl patch secret leftover -n stuck-ns \
  -p '{"metadata":{"finalizers":null}}'
kubectl get namespace stuck-ns -w
```

Expected: the namespace completes its deletion and disappears from `kubectl get ns` without any intervention on the namespace object itself.

### Step 4: The last-resort path

If the namespace is stuck because the API server itself is confused (rare; e.g. content already deleted but the finalizer remains), the documented last resort is clearing the namespace object's own finalizer:

```bash
kubectl get namespace stuck-ns -o json > stuck-ns.json
# edit stuck-ns.json: set .spec.finalizers to []
kubectl replace --raw /api/v1/namespaces/stuck-ns/finalize -f stuck-ns.json
```

Only do this when Step 3 has confirmed nothing inside the namespace is left to clean up - orphaned resources in a "deleted" namespace are invisible to `kubectl get all` afterwards and cause confusing ghosts later.

**What you learned:** A namespace in `Terminating` is a symptom of objects inside it (or its own `spec.finalizers`) blocking the namespace controller. Diagnose bottom-up: list contained objects with finalizers, clear the genuinely stuck ones, and let the namespace finish by itself. The `finalize` raw-replace is the supported last resort, used only after confirming the namespace is empty.

---

## 8. General Terminating Resource Troubleshooting Workflow

```bash
              Resource stuck in Terminating
                           |
                           ↓
              Inspect deletionTimestamp,
              deletionGracePeriodSeconds
               and metadata.finalizers
                           |
                           ↓
                  Identify the blocker
                           |
            +--------------+--------------+
            |              |              |
            ↓              ↓              ↓
       Grace period    Finalizers     Pod on an
         active?       present?       unhealthy node?
            |              |              |
            ↓              ↓              ↓
    Wait and inspect   Identify the   Investigate
    Pod termination    finalizer      node health
                       controller     and kubelet
                           |          connectivity
                           ↓
                       Investigate
                       cleanup status
                           |
                           ↓
                       Complete cleanup
                       and remove the
                       finalizer only
                       when safe
            |              |              |
            +-------------+---------------+
                           |
                           ↓
                    Verify deletion
                  kubectl get <resource>
                           |
                           ↓
                    Confirm NotFound
```

The escalation ladder, in order of preference:

1. Wait out the grace period (normal).
2. Fix the blockage (finalizer owner, node health) so cleanup completes properly.
3. Remove a provably-orphaned finalizer (surgical, per object).
4. Force delete (control-plane removal without confirmation; last resort, never a habit).

---

## 9. Cleanup

Delete the namespace and all resources inside it:

```bash
kubectl delete namespace terminating-lab
```

The `stuck-ns` namespace was deleted during Lab 4; if any finalizer experiment left it behind, clear and verify:

```bash
kubectl get namespace stuck-ns --ignore-not-found
```

Delete the kind cluster when you no longer need it:

```bash
kind delete cluster --name terminating-lab
kind get clusters
```
