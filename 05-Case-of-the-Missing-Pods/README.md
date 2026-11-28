# K8s Troubleshooting: Case of the Missing Pods

## Table of Contents

- [1. Understand Missing Pods](#1-understand-missing-pods)
- [2. Prepare Your Local kind Environment](#2-prepare-your-local-kind-environment)
- [3. How Controllers Report Failed Pod Creation](#3-how-controllers-report-failed-pod-creation)
- [4. Lab 1 - Pod-Count ResourceQuota Blocks Deployment](#4-lab-1---pod-count-resourcequota-blocks-deployment)
- [5. Lab 2 - Missing ServiceAccount Blocks Pod Creation](#5-lab-2---missing-serviceaccount-blocks-pod-creation)
- [6. General Missing Pod Troubleshooting Workflow](#6-general-missing-pod-troubleshooting-workflow)
- [7. Cleanup](#7-cleanup)

---

## 1. Understand Missing Pods

"Missing Pods" means you declared more replicas than actually exist, and the absent Pods are **not even Pending** - they were never created. There is no Pod object to inspect, so `kubectl get pods` and `kubectl describe pod` give you nothing.

This happens when the **ReplicaSet controller** tries to create a Pod and the **API server rejects the request at admission time**. The ReplicaSet controller retries Pod creation and reports failures through ReplicaSet events and Deployment conditions. However, no Pod object exists for the rejected creation request.

Two common causes:

| Cause | What happens |
|---|---|
| Pod-count ResourceQuota | The namespace has a quota like `pods: "5"`. Existing Pods fill it, so new Pod creation is forbidden. |
| Missing ServiceAccount | The Pod template references a ServiceAccount that does not exist in the namespace, so Pod creation is forbidden. |

**Important:** This is different from a Pending Pod. In [Pending Pods](../04-Pending-Pods/README.md) you saw that a ResourceQuota rejection happens at the API server before any Pod object exists. When a Deployment is involved, the failure surfaces in the **Deployment/ReplicaSet events**, not in Pod events, because there is no Pod to attach events to.

Key symptom to recognise:

```text
Deployment shows: 5 desired | 2 updated | 2 total | 2 available | 3 unavailable
kubectl get pods: only 2 api pods exist, no Pending pods at all
```

No Pending, no ContainerCreating, no ImagePullBackOff - the Pods are simply absent.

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
kind create cluster --name missing-pods-lab
kind get clusters
kubectl cluster-info --context kind-missing-pods-lab
kubectl get nodes -o wide
```

Create a dedicated namespace:

```bash
kubectl create namespace missing-pods-lab
kubectl config set-context --current --namespace=missing-pods-lab
kubectl get namespace missing-pods-lab
```

All manifests below explicitly use `missing-pods-lab`, so they work even if your current namespace changes.

### Useful troubleshooting commands

```bash
# --- Deployment status: desired vs actual ---
kubectl get deployments -n missing-pods-lab
kubectl describe deployment <name> -n missing-pods-lab
# Replicas line and Conditions show desired vs available
# ReplicaFailure=True / FailedCreate → Pod creation rejected

# --- ReplicaSet events: the actual admission error ---
kubectl get replicasets -n missing-pods-lab
kubectl describe replicaset -n missing-pods-lab -l <pod-template-label>=<value>
# Read Events for "exceeded quota" or "serviceaccount ... not found"

# --- Events across the namespace ---
kubectl get events -n missing-pods-lab --sort-by=.metadata.creationTimestamp

# --- ResourceQuotas ---
kubectl get resourcequota -n missing-pods-lab
kubectl describe resourcequota <name> -n missing-pods-lab
kubectl describe namespace missing-pods-lab
# Compare Used against Hard

# --- ServiceAccounts ---
kubectl get serviceaccounts -n missing-pods-lab
kubectl create serviceaccount <name> -n missing-pods-lab

# --- Verify Deployment recovery ---
kubectl rollout status deployment <name> -n missing-pods-lab

# Optional: trigger a new rollout when deliberately required
kubectl rollout restart deployment <name> -n missing-pods-lab

# --- Patch a quota to raise limits ---
kubectl patch resourcequota <name> -n missing-pods-lab \
  --type=merge -p '{"spec":{"hard":{"pods":"10"}}}'
```

**Key habit:** When Pods are missing, work top-down: Deployment → ReplicaSet → events. The Pod-level tools (`kubectl logs`, `kubectl describe pod`) are useless because there is no Pod. The exact reason for a ReplicaSet Pod-creation failure is usually available in its `FailedCreate` events.

---

## 3. How Controllers Report Failed Pod Creation

A Deployment does not create Pods directly. The chain is:

```
Deployment → ReplicaSet → Pods
```

When Pod creation is rejected:

1. The **deployment controller** scales the ReplicaSet (event: `ScalingReplicaSet`).
2. The **ReplicaSet controller** tries to create each Pod.
3. The **API server admission** rejects the request (quota, missing ServiceAccount, etc.).
4. The ReplicaSet records a `FailedCreate` **Warning event** and retries with backoff.

The Deployment reflects this through its conditions:

| Condition | Status | Reason | Meaning |
|---|---|---|---|
| `Available` | `False` | `MinimumReplicasUnavailable` | Fewer replicas available than desired |
| `ReplicaFailure` | `True` | `FailedCreate` | Pod creation is being rejected |
| `Progressing` | `True` | `NewReplicaSetCreated` / `ReplicaSetUpdated` | The Deployment rollout is progressing; this is not an error by itself |

`ReplicaFailure=True` with reason `FailedCreate` is a strong signal that Pod creation has failed. Read the ReplicaSet events to identify the exact cause.

> Compare with Pending Pods: a scheduling failure creates the Pod object and attaches `FailedScheduling` events to it. An admission failure prevents the Pod object from ever existing, so the events attach to the ReplicaSet instead.

---

## 4. Lab 1 - Pod-Count ResourceQuota Blocks Deployment

### Scenario

A namespace has a ResourceQuota limiting the total number of Pods. One deployment already runs 3 Pods. You deploy a second app with 5 replicas, but only 2 Pods appear. No Pod is Pending - the other 3 were never created because the pod-count quota is full.

### Step 1: Create the ResourceQuota

Save as `01-quota.yaml`:

```yaml
apiVersion: v1
kind: ResourceQuota
metadata:
  name: pod-quota
  namespace: missing-pods-lab
spec:
  hard:
    pods: "5"
```

Apply and verify:

```bash
kubectl apply -f 01-quota.yaml
kubectl describe resourcequota pod-quota -n missing-pods-lab
```

### Step 2: Deploy the first application (3 replicas)

Save as `01-data-processor.yaml`:

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: data-processor
  namespace: missing-pods-lab
  labels:
    app: data-processor
spec:
  replicas: 3
  selector:
    matchLabels:
      app: data-processor
  template:
    metadata:
      labels:
        app: data-processor
    spec:
      containers:
        - name: data-processor
          image: nginx:alpine
          ports:
            - containerPort: 80
```

Apply and verify all 3 Pods run:

```bash
kubectl apply -f 01-data-processor.yaml
kubectl get pods -n missing-pods-lab -w
```

Expected: 3 Pods in `Running`. The quota now shows `pods 3/5`.

### Step 3: Deploy the second application (5 replicas)

Save as `01-api-deployment.yaml`:

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: api
  namespace: missing-pods-lab
  labels:
    app: api
spec:
  replicas: 5
  selector:
    matchLabels:
      app: api
  template:
    metadata:
      labels:
        app: api
    spec:
      containers:
        - name: api
          image: kodekloud/webapp-color:latest
          ports:
            - containerPort: 8080
```

Apply and watch:

```bash
kubectl apply -f 01-api-deployment.yaml
kubectl get pods -n missing-pods-lab -w
```

**The problem:** 5 replicas were requested, but only **2** api Pods are created. Both are `Running`. There are no Pending Pods, no ContainerCreating Pods - just missing Pods.

### Step 4: Investigate the Deployment

```bash
kubectl describe deployment api -n missing-pods-lab
```

The output confirms the mismatch and shows the failing condition:

```text
Replicas:               5 desired | 2 updated | 2 total | 2 available | 3 unavailable
Conditions:
  Type             Status  Reason
  ----             ------  ------
  Available        False   MinimumReplicasUnavailable
  ReplicaFailure   True    FailedCreate
  Progressing      True    ReplicaSetUpdated
OldReplicaSets:    <none>
NewReplicaSet:     api-1a2b3c4d5e (2/5 replicas created)

```

`ReplicaFailure=True` with reason `FailedCreate` means Pod creation is being rejected. Now find the exact error. Describe the ReplicaSet created by the deployment:

```bash
kubectl describe replicaset -n missing-pods-lab -l app=api
```

The Events section shows the real cause:

```text
Warning  FailedCreate  ...  Error creating: pods "api-1a2b3c4d5e-6f7g8" is forbidden: exceeded quota: pod-quota, requested: pods=1, used: pods=5, limited: pods=5
```

### Step 5: Confirm the quota is exhausted

```bash
kubectl describe namespace missing-pods-lab
```

```text
Resource Quotas
  Name:     pod-quota
  Resource  Used  Hard
  --------  ---   ---
  pods      5     5
```

The namespace already runs 5 Pods (3 data-processor + 2 api). The quota allows no more.

### Step 6: Fix by raising the quota

Raise the hard limit to 10 Pods:

```bash
kubectl patch resourcequota pod-quota -n missing-pods-lab \
  --type=merge -p '{"spec":{"hard":{"pods":"10"}}}'
```

The ReplicaSet controller retries failed creates automatically with backoff. Wait and verify:

```bash
kubectl get deployment api -n missing-pods-lab -w
kubectl get pods -n missing-pods-lab
```

Expected: all 5 api Pods reach `Running`, and the deployment reports `5/5`.

> The ReplicaSet controller retries failed Pod creation automatically.
> After fixing the quota, monitor the Deployment and Pods. A rollout restart
> is normally not required. If Pods do not appear, inspect the latest
> ReplicaSet events and Deployment conditions for another failure.

**What you learned:** A pod-count ResourceQuota silently caps how many Pods a namespace can hold. When a Deployment requests more, the extra Pods are never created - they do not appear as Pending. Diagnose by comparing `desired` vs `total` in the Deployment status, checking the `ReplicaFailure=True / FailedCreate` condition, and reading the **ReplicaSet events** for the `exceeded quota` error. Confirm with `kubectl describe namespace` or `kubectl describe resourcequota`. Fix by raising the quota or freeing Pods.

---

## 5. Lab 2 - Missing ServiceAccount Blocks Pod Creation

### Scenario

A Deployment's Pod template references a ServiceAccount that does not exist in the namespace. Every Pod creation attempt is forbidden, so the Pod never appears - not even as Pending.

### Step 1: Deploy the application

Save as `02-analytics-deployment.yaml`:

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: analytics
  namespace: missing-pods-lab
  labels:
    app: analytics
spec:
  replicas: 1
  selector:
    matchLabels:
      app: web-dashboard
  template:
    metadata:
      labels:
        app: web-dashboard
    spec:
      serviceAccountName: analytics-service-account
      containers:
        - name: web-dashboard
          image: kodekloud/webapp-color:latest
          imagePullPolicy: Always
```

Apply and watch:

```bash
kubectl apply -f 02-analytics-deployment.yaml
kubectl get pods -n missing-pods-lab -w
```

**The problem:** No analytics Pod appears at all. The Pod list stays unchanged.

### Step 2: Investigate the Deployment

```bash
kubectl describe deployment analytics -n missing-pods-lab
```

```text
Replicas:               1 desired | 0 updated | 0 total | 0 available | 1 unavailable
Conditions:
  Type             Status  Reason
  ----             ------  ------
  Progressing      True    NewReplicaSetCreated
  Available        False   MinimumReplicasUnavailable
  ReplicaFailure   True    FailedCreate
OldReplicaSets:    <none>
NewReplicaSet:     analytics-1a2b3c4d5e (0/1 replicas created)

```

Zero Pods created. Get the exact error from the ReplicaSet:

```bash
kubectl describe replicaset -n missing-pods-lab -l app=web-dashboard
```

```text
Warning  FailedCreate  ...  Error creating: pods "analytics-1a2b3c4d5e-" is forbidden: error looking up service account missing-pods-lab/analytics-service-account: serviceaccount "analytics-service-account" not found
```

### Step 3: Verify the ServiceAccount is missing

```bash
kubectl get serviceaccounts -n missing-pods-lab
```

```text
NAME      SECRETS   AGE
default   0         13m
```

Only `default` exists. The manifest requires `analytics-service-account`, which does not exist.

### Step 4: Fix by creating the ServiceAccount

```bash
kubectl create serviceaccount analytics-service-account -n missing-pods-lab
kubectl get serviceaccounts -n missing-pods-lab
```

### Step 5: Verify automatic recovery

The ReplicaSet controller retries failed Pod creation automatically.
After creating the missing ServiceAccount, monitor the Pods:

```bash
kubectl get pods -n missing-pods-lab -w
kubectl get deployment analytics -n missing-pods-lab
```
Expected: the analytics Pod reaches `ContainerCreating` and then `Running`.

**What you learned:** A `serviceAccountName` in the Pod template must refer to an existing ServiceAccount in the same namespace. If it does not exist, Pod creation is forbidden and the Pod never appears. The error is visible in the **ReplicaSet events**: `error looking up service account ... not found`. Fix the issue by creating the missing ServiceAccount using `kubectl create serviceaccount`. The ReplicaSet controller automatically retries Pod creation, so a Deployment restart is normally not required.

---

## 6. General Missing Pod Troubleshooting Workflow

```text
Deployment shows fewer Pods than desired replicas
                    |
                    ↓
             kubectl get pods
                    |
                    ↓
       Are all desired Pod objects present?
                    |
          +---------+---------+
          |                   |
          ↓                   ↓
         Yes                  No
          |                   |
          ↓                   ↓
   Inspect existing      kubectl describe
   Pods for Pending,     deployment <name>
   ContainerCreating,          |
   ImagePullBackOff,           ↓
   etc.                 Check Deployment
                        Conditions:
                        ReplicaFailure=True
                        / FailedCreate?
                              |
                              ↓
                       kubectl describe
                       replicaset <name>
                       -n missing-pods-lab
                              |
                              ↓
                         Read Events
                              |
                +-------------+-------------+
                |                           |
                ↓                           ↓
       "exceeded quota: ..."     "serviceaccount ... not found"
                |                           |
                ↓                           ↓
       kubectl describe          kubectl get serviceaccounts
       resourcequota <name>                 |
                |                           ↓
                ↓                 Create the missing SA
       Raise quota or            kubectl create serviceaccount
       free existing Pods        <name> -n missing-pods-lab
                |                           |
                +-------------+-------------+
                              |
                              ↓
                    Controller retries
                    Pod creation automatically
                              |
                              ↓
                    kubectl get pods -w
                              |
                              ↓
                    Verify expected Pods
                    reach Running
```

Remember the two failure layers:

| Layer | Who rejects | Symptom |
|---|---|---|
| Scheduler | Cannot find a fitting node | Pod exists, stays Pending, `FailedScheduling` event on the Pod |
| API admission | Quota, missing ServiceAccount, etc. | Pod never exists, `FailedCreate` event on the ReplicaSet |

---

## 7. Cleanup

Delete the namespace and all resources inside it:

```bash
kubectl delete namespace missing-pods-lab
```

Delete the kind cluster when you no longer need it:

```bash
kind delete cluster --name missing-pods-lab
kind get clusters
```
