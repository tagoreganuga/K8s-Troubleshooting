# K8s Troubleshooting: Field Immutability

## Table of Contents

- [1. Understand Field Immutability](#1-understand-field-immutability)
- [2. Prepare Your Local kind Environment](#2-prepare-your-local-kind-environment)
- [3. Immutable Fields Across Resource Types](#3-immutable-fields-across-resource-types)
- [4. Lab 1 - Deployment Selector Is Immutable](#4-lab-1---deployment-selector-is-immutable)
- [5. Lab 2 - The Downtime Problem with Delete-and-Recreate](#5-lab-2---the-downtime-problem-with-delete-and-recreate)
- [6. Lab 3 - Orphan Recreate: Availability-Conscious Selector Change](#6-lab-3---orphan-recreate-availability-conscious-selector-change)
- [7. Lab 4 - Service clusterIP, Jobs, StatefulSets and PVCs](#7-lab-4---service-clusterip-jobs-statefulsets-and-pvcs)
- [8. General Field-Immutability Troubleshooting Workflow](#8-general-field-immutability-troubleshooting-workflow)
- [9. Production Pre-Change Checklist](#9-production-pre-change-checklist)
- [10. Cleanup](#10-cleanup)

---

## 1. Understand Field Immutability

You edit a YAML file, run `kubectl apply`, and instead of an update you get an error saying the field is immutable.:

``` text
The Deployment "redis-deployment" is invalid: spec.selector: Invalid value:
...: field is immutable
```

Nothing is broken in the cluster. The API server is refusing a change it considers too dangerous to apply as an update. Some fields define important parts of an object's identity or relationships with other resources. Changing them after creation could break controller ownership, traffic routing, storage binding, or other dependencies. Kubernetes therefore validates updates and rejects changes to fields that are immutable for that resource. Immutability rules are `resource-specific`; not every important field is immutable.

Why the most important one, the Deployment `spec.selector`, is immutable:

- A Deployment selector identifies the ReplicaSets that belong to the Deployment; each ReplicaSet's own selector identifies the Pods it manages. The Deployment selector is immutable to keep these ownership and management relationships stable.
- Services and NetworkPolicies may independently select the same Pods. Changing Pod labels during a migration can affect traffic routing or network-policy selection, so those dependencies must also be considered.

The universal rule and its fix:

``` text
Immutable field needs changing
       |
       ↓
Identify the resource and the immutable field
       |
       ↓
Choose a resource-specific remediation strategy
       |
       +-- Planned downtime acceptable:
       |      Delete and recreate the resource
       |      using its new configuration
       |
       +-- Availability must be preserved:
              Plan a resource-specific migration
              Keep old and new resources available
              where appropriate
              Verify readiness and dependencies
              Retire the old resources safely
```

**Important:** Delete-and-recreate is not free. Deleting a Deployment with cascading deletion removes its ReplicaSets and Pods; the application can be unavailable until replacement Pods become Ready. Deleting a StatefulSet does not normally delete its PVCs by default, but configured PVC retention policies can change that behavior. Always inspect owner references, retention policies, PV reclaim policies, backups, and dependent resources before deleting stateful workloads or namespaces.

---

## 2. Prepare Your Local kind Environment

### Prerequisites

Install Docker, kind, and kubectl. Verify:

``` bash
docker version
kind version
kubectl version --client
```

### Create a kind cluster

This lab uses a separate cluster so it does not interfere with other labs.

``` bash
kind create cluster --name immutability-lab
kind get clusters
kubectl cluster-info --context kind-immutability-lab
kubectl get nodes -o wide
```

Create a dedicated namespace:

``` bash
kubectl create namespace immutability-lab
kubectl config set-context --current --namespace=immutability-lab
kubectl get namespace immutability-lab
```

All manifests below explicitly use `immutability-lab`, so they work even if your current namespace changes.

### The app image

The labs use a tiny Redis Deployment as the subject (matching the classic scenario) and the BusyBox web server from previous notes for the downtime demonstration. Create the Dockerfile, then build and load the web app image:

Create a directory `env-app/` with a `Dockerfile`:

```Dockerfile
FROM busybox:1.36
WORKDIR /www
CMD ["sh", "-c", "echo \"$MESSAGE\" > /www/index.html && exec httpd -f -p 3000 -h /www"]
```

Build and load it into the kind cluster:

```bash
docker build -t config-lab/env-app:v1 env-app/
kind load docker-image config-lab/env-app:v1 --name immutability-lab
```
The image is loaded into the cluster's containerd cache, so no registry is needed.

> Redis uses the official `redis:7-alpine` image; kind nodes pull it from Docker Hub directly.

### Useful troubleshooting commands

``` bash
# --- Catch immutability errors before applying ---
kubectl apply --dry-run=server -f <file>.yaml

# --- The error, with the exact field named ---
kubectl apply -f <file>.yaml
# The Deployment "redis-deployment" is invalid: spec.selector: ... field is immutable

# --- Inspect the live values of critical fields ---
kubectl get deployment <name> -n immutability-lab \
  -o jsonpath='{.spec.selector.matchLabels}'; echo
kubectl get service <name> -n immutability-lab \
  -o jsonpath='{.spec.clusterIP}'; echo
kubectl get statefulset <name> -n immutability-lab \
  -o jsonpath='{.spec.volumeClaimTemplates}'; echo

# --- Template-only label change (allowed, rolling update) ---
kubectl patch deployment <name> -n immutability-lab \
  -p '{"spec":{"template":{"metadata":{"labels":{"tier":"backend"}}}}}'

# --- Delete-and-recreate (with downtime) ---
kubectl delete deployment <name> -n immutability-lab
kubectl apply -f <file>.yaml

# --- Orphan a Deployment (its dependent ReplicaSet and Pods remain) ---
kubectl delete deployment <name> -n immutability-lab --cascade=orphan

# --- Check the remaining ReplicaSets and Pods ---
kubectl get replicasets -n immutability-lab
kubectl get pods -n immutability-lab -l service=web-app

# --- PVC expansion (a supported mutable exception) ---
kubectl patch pvc data-db-0 -n immutability-lab \
  -p '{"spec":{"resources":{"requests":{"storage":"2Gi"}}}}'
kubectl get pvc -n immutability-lab

# --- Record which objects are owned by which selectors ---
kubectl get deployments,daemonsets,statefulsets -n immutability-lab \
  -o jsonpath='{range .items[*]}{.kind}{"\t"}{.metadata.name}{"\t"}{.spec.selector}{"\n"}{end}'
```

**Key habit:** Read the error to the end --- the field path tells you exactly which rule was hit. Then check whether the change you wanted lives in the template (mutable) or the identity (immutable). Most "field is immutable" emergencies are actually a template-only change applied to the wrong part of the YAML.

---

## 3. Immutable Fields Across Resource Types

The error is not specific to Deployments. Many Kubernetes resource types have fields that the API server restricts from being changed after creation:

| Resource | Immutable field(s) | Why it is locked |
|---|---|---|
| Deployment / ReplicaSet | `spec.selector` | Deployment selector identifies the ReplicaSets it manages; each ReplicaSet selector identifies the Pods it manages |
| StatefulSet | `spec.selector`, `spec.serviceName`, `spec.podManagementPolicy`, `spec.volumeClaimTemplates` | The selector identifies the Pods managed by the StatefulSet, `serviceName` establishes their governing network identity, `podManagementPolicy` controls Pod creation and deletion ordering, and `volumeClaimTemplates` define the storage claims created for StatefulSet Pods. The claim template cannot be modified after creation, but an already-created PVC can be expanded independently when its StorageClass and storage driver support volume expansion. |
| DaemonSet | `spec.selector` | Same ownership contract as Deployment |
| Job | `spec.selector` and `spec.template` are generally immutable, with limited version-dependent exceptions. | A Job represents a specific unit of work. Create a new Job when its immutable configuration needs to change. |
| CronJob | `spec.schedule` and `spec.jobTemplate` are mutable. Changes affect future Jobs, not Jobs already created. | A CronJob creates Jobs from its current template on each scheduled run. |
| Service | `spec.clusterIP` and `spec.clusterIPs` are normally immutable; `spec.ipFamilies` is conditionally mutable | Service IP identity is important to clients and service discovery; dual-stack transitions have specific API rules |
| PVC | Most of `spec` is immutable after creation. `spec.resources.requests.storage` can be increased when volume expansion is supported. `spec.volumeAttributesClassName` can be changed when supported by the CSI driver. | Storage binding and access settings are restricted, but supported volumes can be expanded or have their volume attributes modified. |
| ConfigMap / Secret | `data` (and ConfigMap `binaryData`) when `immutable: true`; once `immutable: true`, it cannot be reverted to `false` | Immutable ConfigMaps and Secrets prevent content changes and cannot be made mutable again; Secret `type` is not generally immutable. |
| Namespace | `metadata.name` | Object names are immutable after creation |
| Ingress | No commonly immutable spec fields; spec configuration is generally mutable. `metadata.name` remains immutable. | Ingress routing configuration is generally designed to be updated without recreating the resource. |

Version notes for production awareness:

- **StatefulSets:** `spec.replicas` and `spec.template` are mutable. Pod-template changes can trigger updates according to `spec.updateStrategy`. Important immutable fields include `spec.selector`, `spec.serviceName`, `spec.podManagementPolicy`, and `spec.volumeClaimTemplates`. Other fields have their own update rules; consult the API reference for the cluster version before changing less-common fields.
- **PVCs:** `spec.resources.requests.storage` can be increased when the `StorageClass` and CSI/provisioner support expansion. It cannot be decreased. Most other PVC spec fields are immutable after creation; `spec.volumeName` is not a field to change as part of normal operations. An additional exception is `spec.volumeAttributesClassName`, which can be changed when the cluster supports `VolumeAttributesClass` and the CSI driver implements the required volume modification operation.
- **Services:** `spec.clusterIP` and `spec.clusterIPs` are normally immutable. There are specific transitions involving `ExternalName` that clear or initialize cluster IP fields, so do not treat the rule as an absolute statement that no Service-type transition can affect these fields. Check the API behavior for your Kubernetes version and plan consumer/DNS changes before replacing a Service.

> Immutability is enforced by the API server during validation, so `kubectl edit`, `kubectl apply`, and `kubectl patch` all fail the same way. `--force` on delete is unrelated: it concerns deletion of stuck objects (see [Endlessly Terminating Pods](../10-Endlessly-Terminating-Pods/README.md)), not edits.

---

## 4. Lab 1 - Deployment Selector Is Immutable

### Scenario

The classic case: a running Redis Deployment, and an edit that adds a label to both `spec.selector.matchLabels` and the Pod template. The edit looks consistent --- but the API server rejects it because the selector itself cannot change.

### Step 1: Deploy Redis

Save as `01-redis-deployment.yaml`:

``` yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: redis-deployment
  namespace: immutability-lab
  labels:
    app: redis
spec:
  replicas: 1
  selector:
    matchLabels:
      app: redis
  template:
    metadata:
      labels:
        app: redis
    spec:
      containers:
        - name: redis
          image: redis:7-alpine
          ports:
            - containerPort: 6379
```

Apply and verify:

``` bash
kubectl apply -f 01-redis-deployment.yaml
kubectl rollout status deployment redis-deployment -n immutability-lab
kubectl get pods -n immutability-lab -l app=redis
```

### Step 2: Attempt the selector change

Edit the file to add `tier: backend` to **both** the selector and the template labels:

```diff
  selector:
    matchLabels:
      app: redis
+     tier: backend
  template:
    metadata:
      labels:
        app: redis
+       tier: backend
```

Apply it:

``` bash
kubectl apply -f 01-redis-deployment.yaml
```

``` text
The Deployment "redis-deployment" is invalid: spec.selector: Invalid value: {"matchLabels":{"app":"redis","tier":"backend"}}: field is immutable
```

Note that the Deployment still runs with the old selector --- the failed apply changed nothing. Verify the live state:

``` bash
kubectl get deployment redis-deployment -n immutability-lab \
  -o jsonpath='{.spec.selector.matchLabels}'; echo
```

``` text
{"app":"redis"}
```

### Step 3: Catch it before it happens

The server-side dry run gives the same error with zero risk:

``` bash
kubectl apply --dry-run=server -f 01-redis-deployment.yaml
```

``` text
error when applying patch:
...: field is immutable
```

This is the pre-flight check to run on shared clusters before every apply.

### Step 4: What IS allowed --- template-only label changes

Confirm which part of your intended change was actually fine. Changing only the Pod template (adding a template label without touching the selector) is a normal rolling update:

``` bash
kubectl patch deployment redis-deployment -n immutability-lab \
  -p '{"spec":{"template":{"metadata":{"labels":{"tier":"backend"}}}}}'
kubectl rollout status deployment redis-deployment -n immutability-lab
```

The rollout succeeds --- Pods now carry `tier: backend`, and the selector still matches (adding labels to Pods never breaks a selector; only changing the selector does). Only the selector line in the YAML is the problem.

**What you learned:** The selector is immutable; template labels are not. The fix in most real cases is to revert the selector change and apply only the template change. Reserve delete-and-recreate for cases where the selector itself genuinely must change.

---

## 5. Lab 2 - The Downtime Problem with Delete-and-Recreate

### Scenario

The documented fix for immutable fields is delete-and-recreate. But a Deployment deleted plainly takes its Pods down with it. This lab measures the outage window of the naive fix so you know what the downtime costs before choosing it.

### Step 1: Deploy the web app with a Service

Reuses the env-app from Section 2. 

Save as `02-web-message-cm.yaml`:

``` yaml
apiVersion: v1
kind: ConfigMap
metadata:
  name: web-message
  namespace: immutability-lab
data:
  MESSAGE: "v1"
```

Save as `02-web-app-deployment.yaml` (a single-replica Deployment --- the worst case):

``` yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: web-app
  namespace: immutability-lab
  labels:
    app: web-app
spec:
  replicas: 1
  selector:
    matchLabels:
      app: web-app
  template:
    metadata:
      labels:
        app: web-app
        service: web-app
    spec:
      containers:
        - name: web-app
          image: config-lab/env-app:v1
          imagePullPolicy: IfNotPresent
          envFrom:
            - configMapRef:
                name: web-message
          ports:
            - containerPort: 3000
          readinessProbe:
            httpGet:
              path: /
              port: 3000
            initialDelaySeconds: 1
            periodSeconds: 2
            timeoutSeconds: 1
            failureThreshold: 3
```

Save as `02-web-svc.yaml`:

``` yaml
apiVersion: v1
kind: Service
metadata:
  name: web-svc
  namespace: immutability-lab
spec:
  type: ClusterIP
  selector:
    service: web-app
  ports:
    - port: 3000
      targetPort: 3000
```

Apply and verify:

``` bash
kubectl apply -f 02-web-message-cm.yaml
kubectl apply -f 02-web-app-deployment.yaml
kubectl apply -f 02-web-svc.yaml

kubectl rollout status deployment web-app -n immutability-lab
kubectl get endpointslice -n immutability-lab -l kubernetes.io/service-name=web-svc
kubectl get endpoints web-svc -n immutability-lab
```

Test the application through the Service DNS name from inside the cluster:

```bash
kubectl run service-check --image=busybox:1.36 --restart=Never -n immutability-lab --rm -i --command -- wget -qO- http://web-svc:3000
```

Expected output:

```bash
v1
```

### Step 2: Measure the delete-and-recreate outage

Change the Deployment selector from `app: web-app` to `app: web-app-v2`. Update the Pod template labels to include both `app: web-app-v2` and the existing stable label `service: web-app`. The Service selector remains unchanged because it selects Pods using the stable `service: web-app` label.

```diff
  selector:
    matchLabels:
-     app: web-app
+     app: web-app-v2
  template:
    metadata:
      labels:
-        app: web-app
+        app: web-app-v2
        service: web-app
```

**Terminal 2 – Start the in-cluster probe first:**

Run the following command and wait until the probe Pod is Ready:

```bash
kubectl run service-probe --image=busybox:1.36 --restart=Never -n immutability-lab --command -- sh -c 'i=1; while [ "$i" -le 240 ]; do R=$(wget -q -T 1 -O - http://web-svc:3000 2>/dev/null || echo DOWN); echo "$(date +%T) $R"; sleep 0.5; i=$((i+1)); done'

kubectl wait --for=condition=Ready pod/service-probe -n immutability-lab --timeout=60s
```

After the probe becomes Ready, follow its output:

```bash
kubectl logs -f service-probe -n immutability-lab
```

Wait until the first `v1` appears in Terminal 2 before executing the delete-and-recreate operation in Terminal 1.

**Terminal 1 – While the probe is running, execute the delete-and-recreate operation:**

```bash
kubectl delete deployment web-app -n immutability-lab --cascade=foreground && \
kubectl apply -f 02-web-app-deployment.yaml && \
kubectl rollout status deployment web-app -n immutability-lab
```

**Terminal 2 – Observe the probe output:**

You should see `DOWN` during the outage and `v1` again after the replacement Pod becomes Ready.

After the probe finishes, inspect its output if needed:

```bash
kubectl logs service-probe -n immutability-lab
```

Clean up the probe:

```bash
kubectl delete pod service-probe -n immutability-lab
```

During the period when the old Pods have been removed and the replacement Pod is not yet Ready, the probe prints `DOWN` because the Service has no Ready backend. Once the replacement Pod becomes Ready and is added to the Service endpoints, the probe starts returning `v1` again.

With one replica, the application is unavailable during this interval. The exact failure observed by a client can vary; requests may fail or time out depending on the networking path and timing.

### Step 3: Why this hurts more than a rolling update

With the default RollingUpdate strategy, a Deployment normally creates a replacement Pod before removing the old available Pod. The `maxSurge` setting controls how many additional Pods can be created during the rollout, while `maxUnavailable` controls how many Pods can be unavailable. Custom settings can change this behavior.

Delete-and-recreate with a plain `delete` skips all of that: the Deployment and its ReplicaSets are removed, Pods get SIGTERM, and the Service has no Ready backends until the replacement Pods pass readiness.

**What you learned:** Plain delete-and-recreate is a breaking change. It is acceptable for stateless single-replica dev resources; for anything serving traffic, use the availability-preserving migration pattern in the next section --- or better, plan selectors correctly at creation time so the situation never arises. Even that migration does not guarantee zero downtime.

---

## 6. Lab 3 - Orphan Recreate: Availability-Conscious Selector Change

### Scenario

You genuinely must change a Deployment's immutable selector while aiming to preserve application availability during the migration.

The key is `kubectl delete --cascade=orphan`. It deletes the Deployment object but leaves its dependent ReplicaSet behind. That ReplicaSet continues managing its existing Pods, so they keep running.

A new Deployment with a different selector creates a new ReplicaSet and new Pods. Both generations can serve traffic temporarily because their Pods share the same stable Service label.

After the new Pods become Ready, delete the old orphaned ReplicaSet to complete the migration.

### Step 1: Set up the two-generation problem

**Reset the Lab 2 environment:** Lab 3 must start with the original Deployment selector `app: web-app`. If you completed Lab 2, restore the original Deployment configuration first.

Make sure `02-web-app-deployment.yaml` contains:

- Selector: `app: web-app`
- Pod labels: `app: web-app`, `service: web-app`
- Replicas: `1`

Delete the existing Deployment and recreate it using the restored manifest:

``` bash
kubectl delete deployment web-app -n immutability-lab --cascade=foreground
kubectl apply -f 02-web-app-deployment.yaml
kubectl rollout status deployment web-app -n immutability-lab
```

This reset is only preparation for Lab 3. It is not part of the availability-preserving migration itself.

Start from the initial state of Lab 2, where the Deployment has:

- Selector: `app: web-app`
- Pod labels: `app: web-app`, `service: web-app`
- Service selector: `service: web-app`

The target Deployment will use `app: web-app-v2` as its selector while keeping `service: web-app` as a stable Pod label.

Before deleting the old Deployment, increase its replicas to 2. This gives the old generation an additional available Pod during the migration.

``` bash
kubectl scale deployment web-app --replicas=2 -n immutability-lab
kubectl rollout status deployment web-app -n immutability-lab
kubectl get pods -n immutability-lab -l service=web-app
```

**Availability Note:** Scaling the old Deployment to two replicas keeps its existing application Pods available while the new Deployment starts and its replacement Pod becomes Ready. This provides existing backends to serve traffic during the migration. However, two replicas do not guarantee uninterrupted availability if the application, a node, or other underlying infrastructure fails. Actual availability also depends on Pod readiness, cluster capacity, application health, and successful endpoint updates.

Save the following new Deployment configuration as `03-web-app-v2.yaml`:

``` yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: web-app-v2
  namespace: immutability-lab
  labels:
    app: web-app-v2
spec:
  replicas: 1
  selector:
    matchLabels:
      app: web-app-v2
  template:
    metadata:
      labels:
        app: web-app-v2
        service: web-app
    spec:
      containers:
        - name: web-app
          image: config-lab/env-app:v1
          imagePullPolicy: IfNotPresent
          envFrom:
            - configMapRef:
                name: web-message
          ports:
            - containerPort: 3000
          readinessProbe:
            httpGet:
              path: /
              port: 3000
            initialDelaySeconds: 1
            periodSeconds: 2
            timeoutSeconds: 1
            failureThreshold: 3
```

```bash
# Record the old ReplicaSet identity before orphaning the Deployment.
OLD_RS=$(kubectl get replicasets -n immutability-lab -l app=web-app -o jsonpath='{.items[0].metadata.name}')
OLD_RS_UID=$(kubectl get replicaset "$OLD_RS" -n immutability-lab -o jsonpath='{.metadata.uid}')

echo "Old ReplicaSet: $OLD_RS"
echo "Old ReplicaSet UID: $OLD_RS_UID"
```

### Step 2: Orphan the old Deployment

Delete the old Deployment while preserving its dependent ReplicaSet:

```bash
kubectl delete deployment web-app -n immutability-lab --cascade=orphan
kubectl get replicasets -n immutability-lab
kubectl get pods -n immutability-lab -l service=web-app
```
The Deployment object is gone, but its dependent ReplicaSet remains. The old ReplicaSet continues managing its Pods, so they keep running.

The Service continues routing traffic to these Pods because they have the stable label service: web-app, which matches the Service selector.

Verify that the old ReplicaSet has no owner reference before proceeding:

```bash
OLD_RS_CONTROLLER=$(kubectl get replicaset "$OLD_RS" -n immutability-lab -o jsonpath='{.metadata.ownerReferences[?(@.controller==true)].kind}')

if [ -n "$OLD_RS_CONTROLLER" ]; then
  echo "ERROR: ReplicaSet still has a controller owner. Do not proceed."
  exit 1
fi

echo "Verified: old ReplicaSet has no controller owner."
```

### Step 3: Recreate the Deployment with the new selector

Create the new Deployment:

``` bash
kubectl apply -f 03-web-app-v2.yaml
kubectl rollout status deployment web-app-v2 -n immutability-lab
```

Check both generations:

``` bash
kubectl get deployments,replicasets,pods -n immutability-lab
kubectl get endpointslice -n immutability-lab -l kubernetes.io/service-name=web-svc
kubectl get endpoints web-svc -n immutability-lab
```

**What happens under the hood:**

1. The new Deployment is created with selector `app: web-app-v2`.
2. The old ReplicaSet remains because it was orphaned when the old Deployment was deleted.
3. The old ReplicaSet continues managing its existing Pods with label `app: web-app`.
4. The new Deployment creates a new ReplicaSet.
5. The new ReplicaSet creates a new Pod with labels `app: web-app-v2` and `service: web-app`.
6. The new Pod becomes Ready.
7. The Service can route traffic to both old and new Pods because both generations have the stable label `service: web-app`.

**Important:** The old ReplicaSet is not adopted by the new Deployment. The new Deployment manages its own ReplicaSet and Pods independently.

### Step 4: Retire the old ReplicaSet

Before retiring the old ReplicaSet, verify all of the following:

- The new Deployment reports the desired number of available replicas.
- The new Pod is Ready and has passed any application-level health check.
- The Service EndpointSlices contain the new Pod IP.
- A request through the Service succeeds and returns the expected application response.

Check the new Deployment and its Pod:

```bash
kubectl get deployment web-app-v2 -n immutability-lab
kubectl get pods -n immutability-lab -l app=web-app-v2
kubectl get endpointslice -n immutability-lab -l kubernetes.io/service-name=web-svc
```

Test the application through the Service:

```bash
kubectl run service-check --image=busybox:1.36 --restart=Never -n immutability-lab --rm -i --command -- wget -qO- http://web-svc:3000
```

Then retain the expected output:

```bash
v1
```

The Service request confirms that traffic is reaching a healthy backend, but it may be served by either the old or new Pod while both generations are available. To confirm that the new Pod is included as a Ready Service endpoint, inspect the EndpointSlice target references.

```bash
NEW_POD=$(kubectl get pods -n immutability-lab -l app=web-app-v2 -o jsonpath='{.items[0].metadata.name}')
echo "New Deployment Pod: $NEW_POD"

# Verify which Pods are registered as Service endpoints and whether they are Ready.
kubectl get endpointslice -n immutability-lab \
  -l kubernetes.io/service-name=web-svc \
  -o jsonpath='{range .items[*].endpoints[*]}{.targetRef.name}{"\t"}{.addresses[0]}{"\t"}{.conditions.ready}{"\n"}{end}'
```

Only after those checks should you re-verify the identity of the old ReplicaSet recorded before orphaning and prepare to delete it.

``` bash
kubectl get replicasets -n immutability-lab
```

**Note:** The `items[0]` JSONPath used when recording `OLD_RS` is a lab shortcut that assumes exactly one matching old ReplicaSet. In production, identify the exact ReplicaSet and record its name and UID before orphaning the Deployment. After orphaning, verify the recorded ReplicaSet's UID, labels, Pod template, and Pod ownership before deleting it. The new Deployment does not adopt the orphaned ReplicaSet, and the orphaned ReplicaSet does not retain an owner reference to the deleted Deployment.

```bash
kubectl describe replicaset "$OLD_RS" -n immutability-lab

# Verify that the recorded ReplicaSet is still the same object.
CURRENT_OLD_RS_UID=$(kubectl get replicaset "$OLD_RS" -n immutability-lab -o jsonpath='{.metadata.uid}')

if [ "$CURRENT_OLD_RS_UID" != "$OLD_RS_UID" ]; then
  echo "ERROR: ReplicaSet UID does not match the recorded UID. Do not delete it."
  exit 1
fi

echo "Verified old ReplicaSet UID: $CURRENT_OLD_RS_UID"

# Verify that the recorded old ReplicaSet still owns its Pods.
OLD_RS_PODS=$(kubectl get pods -n immutability-lab \
  -o jsonpath="{range .items[*]}{.metadata.name}{'\t'}{.metadata.ownerReferences[?(@.kind=='ReplicaSet')].uid}{'\n'}{end}" |
  awk -v uid="$OLD_RS_UID" '$2 == uid {print $1}')

if [ -z "$OLD_RS_PODS" ]; then
  echo "ERROR: No Pods were found owned by the recorded old ReplicaSet."
  exit 1
fi

echo "Pods still owned by the old ReplicaSet:"
printf '%s\n' "$OLD_RS_PODS"
```

The old ReplicaSet has the old Pod-template label `app=web-app`, while the new ReplicaSet has `app=web-app-v2`.

```bash
# Confirm this is still the old ReplicaSet.
OLD_RS_LABEL=$(kubectl get replicaset "$OLD_RS" -n immutability-lab -o jsonpath='{.spec.template.metadata.labels.app}')

if [ "$OLD_RS_LABEL" != "web-app" ]; then
  echo "ERROR: ReplicaSet does not have the expected old template label. Do not delete it."
  exit 1
fi

echo "Verified old template label: $OLD_RS_LABEL"
```

Delete the old ReplicaSet:

``` bash
kubectl delete replicaset "$OLD_RS" -n immutability-lab
```

Deleting the old ReplicaSet also deletes the Pods it manages.

Verify the final state:

``` bash
kubectl get deployments,replicasets,pods -n immutability-lab
kubectl get endpointslice -n immutability-lab -l kubernetes.io/service-name=web-svc
kubectl get endpoints web-svc -n immutability-lab

kubectl run service-check --image=busybox:1.36 --restart=Never -n immutability-lab --rm -i --command -- wget -qO- http://web-svc:3000
```

Expected application output:

```bash
v1
```

The Service continues routing to the new Pod because it still has the stable label `service: web-app`. Confirm the new Pod remains Ready and the Service request succeeds after the old ReplicaSet is removed.

**What you learned:** `--cascade=orphan` preserves the old ReplicaSet and its Pods when the Deployment is deleted. The new Deployment creates its own ReplicaSet and Pods. A stable Service label allows both generations to serve traffic during the migration. After verifying the new Pod is Ready, delete the old ReplicaSet to complete the migration.

**Important:** This approach is designed to preserve availability, but it does not guarantee zero downtime. Readiness, available capacity, Service endpoint propagation, and application health must all be verified.

---

## 7. Lab 4 - Service clusterIP, Jobs, StatefulSets and PVCs

### Scenario

The same error on four other resource types, each with its own safe remediation.

### Step 1: Service clusterIP

Create a Service, then try to change its allocated `clusterIP`. The Service selector below matches the stable label used by the web-app Pods:

``` bash
kubectl create -f - <<'EOF'
apiVersion: v1
kind: Service
metadata:
  name: fixed-ip
  namespace: immutability-lab
spec:
  type: ClusterIP
  selector:
    service: web-app
  ports:
    - port: 80
      targetPort: 3000
EOF
```

``` bash
kubectl patch service fixed-ip -n immutability-lab \
  -p '{"spec":{"clusterIP":"10.96.99.99"}}'
```

``` text
The Service "fixed-ip" is invalid: spec.clusterIPs[0]: Invalid value: ["10.96.99.99"]: may not change once set

The API server rejects changing the allocated Service IP on an existing Service. The exact error text can vary by Kubernetes version and validation path. `clusterIP` and `clusterIPs` are normally immutable; special transitions to or from `ExternalName` have separate API rules and are not a general-purpose way to move a Service IP.
```

Cluster DNS resolves the Service name to its current virtual IP, and clients may also cache that address. If the Service IP genuinely must change, plan a replacement Service and update consumers that depend on the old address. When only the backend needs to change, keep the Service and update its selector or backing EndpointSlices instead.

### Step 2: Job immutability

Create a Job, then try to change its Pod template. The Job's Pod template is generally immutable after creation, subject to limited version-dependent exceptions.

Create the Job:

``` bash
kubectl create -f - <<'EOF'
apiVersion: batch/v1
kind: Job
metadata:
  name: one-shot
  namespace: immutability-lab
spec:
  completions: 1
  template:
    spec:
      restartPolicy: Never
      containers:
        - name: work
          image: busybox:1.36
          command: ["sh", "-c", "echo done"]
EOF
```

Attempt to change the Job's container command:

``` bash
kubectl patch job one-shot -n immutability-lab \
  --type=strategic \
  -p '{"spec":{"template":{"spec":{"containers":[{"name":"work","command":["sh","-c","echo updated"]}]}}}}'
```

Expected: the API server rejects changing the Job's command because the Pod template is not generally mutable after the Job has been created.

**Version-aware exception:** Kubernetes supports limited Pod-template updates for suspended Jobs. Under the applicable version and feature-gate rules, scheduling directives such as node affinity, node selectors, tolerations, labels, annotations, and scheduling gates can be changed while the Job is suspended. In Kubernetes v1.36, changing container and init-container resource requests and limits in a suspended Job is also supported by default. If a previously running Job is suspended, its active Pods must terminate before these resource changes are accepted. These exceptions do not make arbitrary Job Pod-template changes, such as command or image changes, mutable.

Jobs represent specific units of work. For a new command or application configuration, the safest general approach is to create a new Job with a new name. For recurring work, update the CronJob template; the change affects Jobs created by future scheduled runs, not Jobs that already exist.

### Step 3: StatefulSet volumeClaimTemplates

Create the headless Service used by the StatefulSet:

``` bash
kubectl create -f - <<'EOF'
apiVersion: v1
kind: Service
metadata:
  name: db
  namespace: immutability-lab
spec:
  clusterIP: None
  selector:
    app: db
  ports:
    - name: redis
      port: 6379
      targetPort: 6379
EOF
```

Create a StatefulSet, then attempt to resize its claim template:

``` bash
kubectl create -f - <<'EOF'
apiVersion: apps/v1
kind: StatefulSet
metadata:
  name: db
  namespace: immutability-lab
spec:
  serviceName: db
  replicas: 1
  selector:
    matchLabels:
      app: db
  template:
    metadata:
      labels:
        app: db
    spec:
      containers:
        - name: db
          image: redis:7-alpine
          volumeMounts:
            - name: data
              mountPath: /data
  volumeClaimTemplates:
    - metadata:
        name: data
      spec:
        accessModes: ["ReadWriteOnce"]
        resources:
          requests:
            storage: 1Gi
EOF

kubectl get pvc -n immutability-lab
kubectl get pods -n immutability-lab -l app=db
```

Wait for the PVC `data-db-0` to become `Bound` before continuing. If it remains `Pending` because the cluster has no default StorageClass or dynamic provisioner, configure a suitable storage provisioner first. The PVC immutability and expansion tests require a provisioned PVC.

Attempt to change the claim template:

``` bash
kubectl patch statefulset db -n immutability-lab \
  --type=merge \
  -p '{"spec":{"volumeClaimTemplates":[{"metadata":{"name":"data"},"spec":{"accessModes":["ReadWriteOnce"],"resources":{"requests":{"storage":"2Gi"}}}}]}}'
```

``` text
The StatefulSet "db" is invalid: spec: Forbidden: updates to statefulset spec for fields other than 'replicas', 'ordinals', 'template', 'updateStrategy', 'revisionHistoryLimit', 'persistentVolumeClaimRetentionPolicy' and 'minReadySeconds' are forbidden
```

The claim template is baked into every PVC created from it; changing it would not automatically resize existing PVCs. The production pattern to grow storage: expand the existing PVCs in place (volume expansion, if the StorageClass permits), or migrate to a new StatefulSet with a new template and copy data across. Never delete the StatefulSet hoping to "just recreate it". PVCs created from `volumeClaimTemplates` are normally retained by default, but the StatefulSet `persistentVolumeClaimRetentionPolicy` can be configured to delete them when the StatefulSet is deleted or scaled down. The PV reclaim policy also affects what happens to the underlying storage after a PVC is deleted. Inspect both policies and take verified backups before any stateful migration.

### Step 4: PVC immutability

Most PVC specification fields are immutable after creation or binding, except for supported changes such as increasing the requested storage size.

Demonstrate the immutability restriction by attempting to change the access mode:

``` bash
kubectl get pvc -n immutability-lab

kubectl patch pvc data-db-0 -n immutability-lab \
  -p '{"spec":{"accessModes":["ReadWriteMany"]}}'
```

Expected:

``` text
The PersistentVolumeClaim "data-db-0" is invalid: spec: Forbidden: spec is immutable after creation except resources.requests and volumeAttributesClassName for bound claims
@@ -1,6 +1,6 @@
 {
  "AccessModes": [
-  "ReadWriteOnce"
+  "ReadWriteMany"
  ],
  "Selector": null,
  "Resources": {
```

Before attempting storage expansion, inspect the PVC and its StorageClass:

``` bash
kubectl get pvc data-db-0 -n immutability-lab -o wide
SC=$(kubectl get pvc data-db-0 -n immutability-lab -o jsonpath='{.spec.storageClassName}')
printf 'StorageClass: %s\\n' "$SC"

if [ -n "$SC" ]; then
  kubectl get storageclass "$SC" -o yaml
else
  echo "No StorageClass is assigned to this PVC."
fi
```

Check whether the StorageClass has:

``` yaml
allowVolumeExpansion: true
```

The underlying storage provisioner or driver must also support volume expansion. If `SC` is empty, or `allowVolumeExpansion` is not `true`, do not run the resize step as though it were supported. Even when `allowVolumeExpansion: true` is set, the CSI driver and storage backend must support the requested expansion.

If the StorageClass and underlying provisioner support expansion, try increasing the PVC size:

``` bash
kubectl patch pvc data-db-0 -n immutability-lab \
  -p '{"spec":{"resources":{"requests":{"storage":"2Gi"}}}}'
```

Verify the PVC:

``` bash
kubectl get pvc -n immutability-lab
```

If expansion is unsupported, the request may be rejected or remain pending. After a successful request, verify both the PVC capacity and, where applicable, the filesystem size inside the Pod. Do not assume every StorageClass supports resizing.

**What you learned:** Most PVC specification fields cannot be changed after creation or binding. Supported storage expansion is an important exception, but it depends on the StorageClass and underlying storage driver.

---

## 8. General Field-Immutability Troubleshooting Workflow

``` text
                 "field is immutable"
                    on kubectl apply
                           |
                           ↓
              Read the complete error message
              Identify the resource and field
              (spec.selector, spec.clusterIP,
               spec.volumeClaimTemplates, etc.)
                           |
                           ↓
              Is the requested change really
              necessary on the immutable field?
                           |
                +----------+----------+
                |                     |
                ↓                     ↓
               NO                    YES
                |                     |
                ↓                     ↓
       Revert the immutable     Identify the resource
       field to its original    type and understand its
       value                    specific restrictions
                |                     |
                ↓                     ↓
       Apply only the mutable  Does the change affect
       fields                  Pod template or labels
                               only, rather than the
                               immutable selector?
                                      |
                               +------+------+
                               |             |
                               ↓             ↓
                              YES            NO
                               |             |
                               ↓             ↓
                        Patch/update    Choose a
                        the mutable     resource-specific
                        field           migration or
                               |        recreation plan
                               |             |
                +--------------+-------------+
                               |
                               ↓
                 Choose the safe remediation
                 based on resource type and
                 application requirements
                               |
             +-----------------+------------------+
             |                 |                  |
             ↓                 ↓                  ↓
        Deployment          Service           StatefulSet,
        selector            clusterIP         PVC, Job, etc.
             |                 |                  |
             ↓                 ↓                  ↓
       If serving traffic:  Recreate Service   Follow the
       consider a planned   if IP must change;   resource-specific
       migration using      update consumers   storage, data,
       orphaned ReplicaSet  and verify DNS     lifecycle, or
       and stable Service   and connectivity   controller strategy
       labels
             |                 |                  |
             +-----------------+------------------+
                               |
                               ↓
                    Verify the new configuration
                    and application behavior
                               |
                               ↓
                    kubectl get <kind> <name>
                    kubectl describe <kind> <name>
                    Check Pods, endpoints,
                    readiness, and application
                    connectivity where relevant
```

The decision in one line: **Mutable field only → patch or apply; immutable field must change → identify the resource-specific migration strategy. For a Deployment selector change, a planned orphaned-ReplicaSet migration with a stable Service label can preserve availability. Use plain delete-and-recreate only when the expected downtime and resource lifecycle risks are acceptable.**

---

## 9. Production Pre-Change Checklist

Before changing or recreating an immutable-field resource in a shared or production cluster:

1. **Identify the exact field and API version.** Read the complete API-server error and inspect the live object with `kubectl get -o yaml`.
2. **Check ownership and dependencies.** Review owner references, selectors, Services, EndpointSlices, NetworkPolicies, PVCs, PV reclaim policies, and any external consumers.
3. **Prefer a mutable-field change when it meets the requirement.** Do not recreate a resource merely to avoid understanding its selector or storage behavior.
4. **Plan capacity and availability.** Confirm quotas, node capacity, surge capacity, readiness probes, PodDisruptionBudgets, and whether old and new application versions can run concurrently.
5. **Protect state.** Take and verify backups where data is involved. Inspect StatefulSet PVC retention policy and PV reclaim policy; do not assume deleting a controller deletes or preserves every dependent object in every configuration.
6. **Use a staged migration.** Keep a rollback path, verify new Pods and Service backends, test the application through its normal access path, and retire old resources only after validation.
7. **Observe the result.** Watch rollout status, Pod events, EndpointSlices, application health, and relevant metrics/logs. A successful API update does not prove the application is healthy.

**Production rule:** An immutable-field error is a design and migration decision, not simply a command to delete the object.

---

## 10. Cleanup

Delete the namespace and all resources inside it (including the StatefulSet PVCs):

``` bash
kubectl delete namespace immutability-lab
```

Delete the kind cluster when you no longer need it:

``` bash
kind delete cluster --name immutability-lab
kind get clusters
```