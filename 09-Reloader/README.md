# K8s Troubleshooting: Reloader

## Table of Contents

- [1. Understand What Reloader Solves](#1-understand-what-reloader-solves)
- [2. Prepare Your Local kind Environment](#2-prepare-your-local-kind-environment)
- [3. How Reloader Works](#3-how-reloader-works)
- [4. Lab 1 - Install Reloader and Verify](#4-lab-1---install-reloader-and-verify)
- [5. Lab 2 - Automated Restart on ConfigMap Change](#5-lab-2---automated-restart-on-configmap-change)
- [6. Lab 3 - Scoped Annotations and the Search Mode](#6-lab-3---scoped-annotations-and-the-search-mode)
- [7. General Config Change Workflow with Reloader](#7-general-config-change-workflow-with-reloader)
- [8. Cleanup](#8-cleanup)

---

## 1. Understand What Reloader Solves

In [Config Out of Date](../08-Config-Out-of-Date/README.md), you learned that environment variables injected from ConfigMaps or Secrets are set when a container starts. Updating the ConfigMap or Secret does not update those existing environment variables, so the workload needs new Pods to receive the updated values.

For volume-mounted ConfigMaps and Secrets, Kubernetes can update the mounted files automatically after its synchronization period. However, the application must be able to detect and reload the updated files. A `subPath` mount does not receive these automatic updates.

Without an automated restart mechanism, you may need to restart the workload manually when its configuration needs to be reloaded.

**Reloader** (from Stakater) is a controller that watches ConfigMaps and Secrets and uses workload annotations to determine which configuration changes should trigger a workload update and restart.

The problem and the solution in one view:

| Without Reloader | With Reloader |
|---|---|
| Edit ConfigMap/Secret | Edit ConfigMap/Secret |
| Remember which deployments consume it | - |
| `kubectl rollout restart deployment <name>` for each | Automatic: Reloader restarts the deployment |
| Forget a restart → app serves stale config | New Pods receive the updated configuration |

What Reloader watches and acts on:

- Workloads: `Deployment`, `DaemonSet`, and `StatefulSet`. Reloader also supports OpenShift `DeploymentConfig` resources. Current Reloader versions additionally support `Job` and `CronJob` resources.
- References: In `auto` and `search` modes, Reloader identifies ConfigMaps and Secrets referenced by the workload through mechanisms such as `envFrom`, `env.valueFrom`, and volume mounts. Named `reload` annotations can monitor explicitly named resources even when they are not referenced by the workload.
- Action: Reloader triggers a workload update. For a Deployment using `RollingUpdate`, Kubernetes creates replacement Pods with fresh configuration and terminates old Pods according to the rollout strategy.
- Availability: A suitable `maxSurge`, sufficient cluster capacity, and correctly configured readiness checks can help maintain application availability during the rollout. However, zero downtime is not guaranteed.
- Argo Rollouts: Supported when `reloader.isArgoRollouts: true` is enabled in the Helm configuration.

**Important:** Reloader automates the restart, not the config edit itself. The same rules from [Config Out of Date](../08-Config-Out-of-Date/README.md) still apply: env vars are refreshed only because the container is replaced, and apps reading mounted files must still re-read them.

---

## 2. Prepare Your Local kind Environment

### Prerequisites

Install Docker, kind, kubectl, Helm 3+, and curl. Verify:

```bash
docker version
kind version
kubectl version --client
helm version
curl --version
```

### Create a kind cluster

This lab uses a separate cluster so it does not interfere with other labs. The web Service is `NodePort` type, so the cluster config maps the node port to your host. Save as `kind-config.yaml`:

```yaml
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
  - role: control-plane
    extraPortMappings:
      - containerPort: 30000
        hostPort: 30000
        protocol: TCP
```

Create the cluster:

```bash
kind create cluster --name reloader-lab --config kind-config.yaml
kind get clusters
kubectl cluster-info --context kind-reloader-lab
kubectl get nodes -o wide
```

Create dedicated namespaces - one for Reloader itself, one for the app:

```bash
kubectl create namespace reloader
kubectl create namespace reloader-lab
kubectl config set-context --current --namespace=reloader-lab
kubectl get namespace reloader-lab
```

### Build the env app image

The labs use the same tiny web server as Config Out of Date : it renders the `MESSAGE` environment variable into its home page. 

Create a directory `env-app/` with a `Dockerfile`:

```dockerfile
FROM busybox:1.36
WORKDIR /www
CMD ["sh", "-c", "echo \"$MESSAGE\" > /www/index.html && exec httpd -f -p 3000 -h /www"]
```

Build and load it into the kind cluster:

```bash
docker build -t config-lab/env-app:v1 env-app/
kind load docker-image config-lab/env-app:v1 --name reloader-lab
```

The image is loaded into the cluster's containerd cache, so no registry is needed.

**Note:** Helm downloads the Reloader chart from the Stakater Helm repository through your local machine. The kind node also needs network access to pull the Reloader container image from its image registry. Ensure both downloads can complete during installation.

### Useful troubleshooting commands

```bash
# --- Controller health ---
kubectl get pods -n reloader
kubectl logs -n reloader -l app=reloader-reloader --tail=20

# --- Check which mode a workload uses ---
kubectl get deployment <name> -n reloader-lab \
  -o jsonpath='{.metadata.annotations}'; echo
# Look for reloader.stakater.com/auto, .search, or the .reload annotations

# --- Trigger a restart the manual way (no annotation needed) ---
kubectl rollout restart deployment <name> -n reloader-lab
kubectl rollout status deployment <name> -n reloader-lab
kubectl rollout history deployment <name> -n reloader-lab

# --- Change config and let Reloader react ---
kubectl patch configmap web-message -n reloader-lab \
  --type=merge -p '{"data":{"MESSAGE":"Hello Reloader"}}'
kubectl patch secret app-secrets -n reloader-lab \
  --type=merge -p '{"stringData":{"DB_HOST":"mysql2"}}'

# --- Watch the rollout Reloader performs ---
kubectl get pods -n reloader-lab -w
kubectl get events -n reloader-lab --sort-by=.metadata.creationTimestamp
kubectl describe deployment <name> -n reloader-lab
# Expected event:
# Normal  Reloader  ...  reloader  Updated 'web-app' of type 'Deployment'
# because of changes in ConfigMap 'web-message'

# --- The decisive env check ---
kubectl exec <pod-name> -n reloader-lab -- printenv | grep MESSAGE

# --- Manage annotations ---
kubectl annotate deployment <name> -n reloader-lab \
  reloader.stakater.com/auto="true" --overwrite
kubectl annotate deployment <name> -n reloader-lab \
  reloader.stakater.com/auto-   # remove the annotation
```

**Key Habit:** Reloader changes the restart mechanism, not the configuration itself. The workflow remains the same: edit the ConfigMap or Secret → Reloader triggers a workload restart → new containers receive the updated configuration → verify using `printenv` or an application request.

If Reloader does not trigger a restart, check in this order:
1. Is the Reloader controller running?
2. Does the workload have the correct annotation?
3. Does the changed ConfigMap or Secret match the selected annotation mode?
4. If these are correct, inspect Reloader logs, Kubernetes Events, RBAC permissions, and controller namespace-scope settings.

**Remember:** `auto` and `search` modes identify configuration resources referenced by the workload, while named `reload` annotations can monitor explicitly named ConfigMaps or Secrets without requiring a Pod specification reference.

---

## 3. How Reloader Works

Reloader runs as a controller Deployment, typically with one replica in a basic installation. It watches ConfigMaps and Secrets for changes and identifies the annotated workloads that should be updated.

Its watch-and-act loop:

1. Watches ConfigMaps and Secrets for data changes.
2. Identifies workloads with applicable Reloader annotations.
3. Checks which workloads are affected by the changed configuration.
4. Updates the relevant Pod templates to trigger workload rollouts.

The rolling update is a standard one: Reloader triggers a workload update by modifying its Pod template. By default, it uses the `env-vars` strategy, which adds or updates a dummy environment variable in the container specification. This changes the Pod template hash, causing Kubernetes to create replacement Pods.

Reloader also supports an `annotations` strategy, which updates the Pod template metadata instead. The strategy can be configured at the controller level.

### The three annotation modes

| Annotation | Where | Effect |
|---|---|---|
| `reloader.stakater.com/auto: "true"` | Workload | Restart on a change to **any** referenced ConfigMap or Secret |
| `configmap.reloader.stakater.com/reload: "web-message"` | Workload | Restart only when the named ConfigMaps change |
| `secret.reloader.stakater.com/reload: "app-secrets"` | Workload | Restart only when the named Secrets change |
| `reloader.stakater.com/search: "true"` | Workload | Restart only when a referenced ConfigMap or Secret also has `reloader.stakater.com/match: "true"`. |
| `reloader.stakater.com/match: "true"` | ConfigMap / Secret | Marks the config as a trigger for search-mode workloads |

Use `auto` when every consumed config change should restart the app. Use the named `reload` annotations when some referenced configs change often but should not cause restarts (for example a large shared ConfigMap). Use search mode to invert the default: workloads restart only for explicitly marked configs.

### What counts as a change

- A change to `.data` or `.binaryData` in a ConfigMap, or `.data` in a Secret. This includes updates through `kubectl edit`, `kubectl patch`, and `kubectl apply`.
- Metadata-only changes (labels and annotations) do not trigger a restart.
- Reapplying identical configuration data does not trigger a restart because the configuration content has not changed.

> Reloader respects your rollout strategy (`maxSurge` / `maxUnavailable`). With the default 25% maxSurge and 25% maxUnavailable, a
one-replica Deployment can temporarily have two Pods during a RollingUpdate, provided cluster capacity and Pod readiness allow the replacement Pod to become available.

---

## 4. Lab 1 - Install Reloader and Verify

### Scenario

Install the Reloader controller into its own namespace and confirm it is running with the permissions it needs.

### Step 1: Install Reloader using Helm

Helm installs the Reloader controller, its ServiceAccount, and the required RBAC resources into the `reloader` namespace created in Section 2.

```bash
# Add the Stakater Helm repository
helm repo add stakater https://stakater.github.io/stakater-charts

# Download the latest chart information
helm repo update

# Install Reloader in the dedicated reloader namespace
helm install reloader stakater/reloader \
  --namespace reloader \
  --create-namespace
```

Expected output lists objects being created:

```text
NAME: reloader
LAST DEPLOYED: ...
NAMESPACE: reloader
STATUS: deployed
REVISION: 1
DESCRIPTION: Install complete
```

### Step 2: Verify the controller is running

```bash
kubectl get pods -n reloader -w
```

Expected:

```text
NAME                               READY   STATUS    RESTARTS   AGE
reloader-reloader-1a2b3c4d5e-fghij   1/1     Running   0          30s
```

Once the Reloader Pod reaches Running and shows 1/1 Ready, press Ctrl+C to stop watching and continue to Step 3.

### Step 3: Inspect what Reloader installed

```bash
# Inspect Reloader's Deployment and ServiceAccount
kubectl get deployment,serviceaccount -n reloader

# Find the ClusterRole created for Reloader
kubectl get clusterrole | grep reloader

# Find the ClusterRoleBinding created for Reloader
kubectl get clusterrolebinding | grep reloader
```

The ClusterRole grants Reloader the permissions it needs to watch ConfigMaps and Secrets, inspect supported workloads, and update their Pod templates. Additional permissions support operations such as emitting Kubernetes Events and handling Jobs/CronJobs.

**What you learned:** Reloader installs as a controller Deployment with the required RBAC resources. Keep it in its own namespace. With the default cluster-wide watch scope and no namespace restrictions, supported workloads across the cluster can opt in using annotations - no separate Reloader installation is needed for each application namespace.

---

## 5. Lab 2 - Automated Restart on ConfigMap Change

### Scenario

The same setup that required a manual restart in [Config Out of Date](../08-Config-Out-of-Date/README.md) : a web app with an env var from a ConfigMap. This time, after adding the Reloader annotation, editing the ConfigMap triggers the rollout automatically.

### Step 1: Create the ConfigMap and the deployment

Save as `01-web-message-cm.yaml`:

```yaml
apiVersion: v1
kind: ConfigMap
metadata:
  name: web-message
  namespace: reloader-lab
data:
  MESSAGE: "Hello, World"
```

Save as `01-web-app-deployment.yaml`. Note the Reloader annotation under `metadata.annotations` - this is the only addition compared to the deployment from Config Out of Date :

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: web-app
  namespace: reloader-lab
  labels:
    app: node-env-app
  annotations:
    reloader.stakater.com/auto: "true"
spec:
  replicas: 1
  selector:
    matchLabels:
      app: node-env-app
  template:
    metadata:
      labels:
        app: node-env-app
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
```

Save as `01-web-svc.yaml`:

```yaml
apiVersion: v1
kind: Service
metadata:
  name: web-svc
  namespace: reloader-lab
spec:
  type: NodePort
  selector:
    app: node-env-app
  ports:
    - port: 3000
      targetPort: 3000
      nodePort: 30000
```

Apply and verify:

```bash
kubectl apply -f 01-web-message-cm.yaml
kubectl apply -f 01-web-app-deployment.yaml
kubectl apply -f 01-web-svc.yaml
kubectl get pods -n reloader-lab
kubectl rollout status deployment web-app -n reloader-lab
curl -s http://localhost:30000
```

Expected output contains `Hello, World`.

### Step 2: Update the ConfigMap - without restarting anything

Change the message and **do not** run `kubectl rollout restart`:

Terminal 1 – Watch application Pods

```bash
kubectl get pods -n reloader-lab -w
```

Terminal 2 – Follow Reloader logs

```bash
kubectl logs -n reloader -l app=reloader-reloader -f
```

Terminal 3 – Update the ConfigMap

```bash
kubectl patch configmap web-message -n reloader-lab \
  --type merge -p '{"data":{"MESSAGE":"Hello Reloader"}}'

kubectl get configmap web-message -n reloader-lab -o yaml
```

Run each command block in its own terminal. Keep the Pod and log watches running while the ConfigMap is updated.

### Step 3: Watch Reloader do the restart

Wait until Reloader detects the ConfigMap change and reports that it updated the web-app Deployment.

Then verify the new rollout:

```bash
kubectl rollout status deployment/web-app -n reloader-lab
kubectl rollout history deployment/web-app -n reloader-lab
```

Inspect the Deployment events:

```bash
kubectl describe deployment web-app -n reloader-lab
```

Look for an event similar to:

```text
Events:
  Type    Reason             Age    From                   Message
  ----    ------             ----   ----                   -------
  Normal  Reloaded           5s     reloader-configmaps    Changes detected in 'web-message' of type 'CONFIGMAP' in namespace 'reloader-lab', Updated 'web-app' of type 'Deployment' in namespace 'reloader-lab'
```

### Step 4: Verify the fresh environment

```bash
curl -s http://localhost:30000
```

Expected output now contains `Hello Reloader`. The decisive check inside the new container:

```bash
POD=$(kubectl get pod -n reloader-lab -l app=node-env-app -o jsonpath='{.items[0].metadata.name}')
kubectl exec "$POD" -n reloader-lab -- printenv MESSAGE
```

```text
Hello Reloader
```

**What you learned:** The only change versus the manual workflow is the `reloader.stakater.com/auto: "true"` annotation. With it, a ConfigMap edit triggers a workload update automatically. Kubernetes creates replacement Pods according to the Deployment's rollout strategy, and the new containers receive fresh environment variables. Verify the updated value using `printenv` and confirm the application response through the Service.

**Important:** An automated rolling update does not guarantee zero downtime. Application readiness checks, sufficient capacity, and a suitable rollout strategy are important for maintaining availability.

---

## 6. Lab 3 - Scoped Annotations and the Search Mode

### Scenario

`auto: "true"` restarts on **every** referenced config change. In production you often want narrower control: restart only when a specific Secret changes, or only when a config is explicitly marked as a trigger. This lab deploys a second consumer and walks through all three scoping modes.

### Step 1: Named reload - restart only for a specific Secret

Create a Secret the app consumes. Save as `02-app-secrets.yaml`:

```yaml
apiVersion: v1
kind: Secret
metadata:
  name: app-secrets
  namespace: reloader-lab
type: Opaque
stringData:
  DB_HOST: mysql
```

Save as `02-named-reload-deployment.yaml`. The deployment consumes both the ConfigMap (which changes often and should **not** cause restarts) and the Secret (which should):

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: two-tier-app
  namespace: reloader-lab
  labels:
    app: two-tier-app
  annotations:
    secret.reloader.stakater.com/reload: "app-secrets"
spec:
  replicas: 1
  selector:
    matchLabels:
      app: two-tier-app
  template:
    metadata:
      labels:
        app: two-tier-app
    spec:
      containers:
        - name: web-app
          image: config-lab/env-app:v1
          imagePullPolicy: IfNotPresent
          env:
            - name: MESSAGE
              valueFrom:
                configMapKeyRef:
                  name: web-message
                  key: MESSAGE
            - name: DB_HOST
              valueFrom:
                secretKeyRef:
                  name: app-secrets
                  key: DB_HOST
          ports:
            - containerPort: 3000
```

Apply, then change the ConfigMap - the deployment must **not** restart:

```bash
kubectl apply -f 02-app-secrets.yaml
kubectl apply -f 02-named-reload-deployment.yaml
kubectl rollout status deployment two-tier-app -n reloader-lab
```

Terminal 1 – Watch only the two-tier-app Pods

```bash
kubectl get pods -n reloader-lab -l app=two-tier-app -w
```

Terminal 2 – Monitor Reloader logs

```bash
kubectl logs -n reloader -l app=reloader-reloader -f
```

Terminal 3 – Patch the ConfigMap

```bash
kubectl patch configmap web-message -n reloader-lab \
  --type=merge -p '{"data":{"MESSAGE":"Scoped test"}}'
```

Wait until Reloader logs show that `web-app` was updated because of the ConfigMap change. Since `web-app` uses `auto` mode, its restart is expected.

The `two-tier-app` Pod should remain unchanged because its named reload annotation only watches the `app-secrets` Secret. Confirm that the existing Pod name remains the same and that no replacement Pod is created.

```bash
# Terminal 1: Monitor Reloader's activity
kubectl logs -n reloader -l app=reloader-reloader -f
```

In another terminal:

```bash
# Update the Secret
kubectl patch secret app-secrets -n reloader-lab \
  --type=merge -p '{"stringData":{"DB_HOST":"mysql2"}}'
```

Wait until the Reloader logs show that `two-tier-app` was updated. Then:

```bash
# Verify the new rollout
kubectl rollout status deployment/two-tier-app -n reloader-lab

# Check the Pods
kubectl get pods -n reloader-lab -l app=two-tier-app
```

A new ReplicaSet is created for the two-tier-app deployment only.

**Important distinction:**

Named reload annotations watch the explicitly named ConfigMap or Secret, even if that object is not referenced in the workload's Pod specification.

Search mode is different: the workload must reference the ConfigMap or Secret, and that resource must have `reloader.stakater.com/match: "true"`.

### Step 2: Search mode - opt-in triggers

In search mode a workload restarts only for configs annotated with `match: "true"`. Update the deployment annotation:

```bash
kubectl annotate deployment two-tier-app -n reloader-lab \
  secret.reloader.stakater.com/reload- \
  --overwrite
kubectl annotate deployment two-tier-app -n reloader-lab \
  reloader.stakater.com/search="true" --overwrite
```

Mark the Secret as a trigger:

```bash
kubectl annotate secret app-secrets -n reloader-lab \
  reloader.stakater.com/match="true" --overwrite
```

Now only changes to this annotated Secret restart the workload - even though the deployment also references other configs. Test by patching the Secret again:

```bash
# Terminal 1: Monitor Reloader's activity
kubectl logs -n reloader -l app=reloader-reloader -f
```

In another terminal:

```bash
# Update the Secret with a different value
kubectl patch secret app-secrets -n reloader-lab \
  --type=merge -p '{"stringData":{"DB_HOST":"mysql3"}}'
```

Wait until the Reloader logs show that `two-tier-app` was updated. Then:

```bash
# Verify the new rollout
kubectl rollout status deployment/two-tier-app -n reloader-lab

# Check the Pods
kubectl get pods -n reloader-lab -l app=two-tier-app
```

Expected: a restart occurs because the Secret carries `match: "true"`.

**What you learned:** Scoping keeps restart discipline under control. Use `auto` for simple apps where every config change matters, `configmap/secret.reloader.stakater.com/reload` to name the objects that matter, and `search`/`match` when you want restarts to be an explicit opt-in on the config objects themselves. Do not combine `auto` and `search` on the same workload. If both are enabled, `auto` takes precedence and `search` is ignored.

---

## 7. General Config Change Workflow with Reloader

```text
             ConfigMap / Secret needs updating
                            |
                            ↓
                 Verify configuration data
                     actually changed
                            |
                            ↓
                  Does Reloader controller
                      run correctly?
                    /                \
                   No                Yes
                   |                  |
                   ↓                  ↓
             Check controller    Check workload
             Pod and logs        annotations
                                      |
                                      ↓
                            Which annotation mode?
                                      |
                  +-------------------+------------------+
                  |                   |                  |
                  ↓                   ↓                  ↓
                Auto             Named reload         Search
                  |                   |                  |
         Is config referenced?   Is config name       Is config
                  |              included in list?    referenced AND
                  |                   |               marked match?
                  +-------------------+------------------+
                                      |
                                      ↓
                           Does configuration match?
                             /               \
                            No               Yes
                            |                 |
                            ↓                 ↓
                       Check annotation   Reloader updates
                       and references     workload Pod template
                                              |
                                              ↓
                                     Wait for Reloader event
                                              |
                                              ↓
                                     Verify workload rollout
                                              |
                                              ↓
                                     Verify new Pod config
                                     printenv / cat file
                                              |
                                              ↓
                                     Verify application
                                     behaviour through Service
```

**Important:** Reloader detects configuration changes asynchronously. Wait for the controller to process the change and update the workload before checking rollout status. If no update occurs, investigate annotation matching, controller health, namespace scope, RBAC permissions, and resource exclusions.

Notes for production use:

| Concern | Practice |
|---|---|
| Who watches Reloader itself | Its Pod in the `reloader` namespace; add it to your monitoring like any controller |
| Rollout storms | Many configs referenced by one workload can restart it often - scope with named `reload` annotations |
| Jobs / CronJobs | Supported by current Reloader versions; their restart handling differs from a normal Deployment rolling update. |
| Debugging "no restart happened" | Check the annotation spelling, controller health, and whether the changed resource satisfies the configured annotation mode |

---

## 8. Cleanup

Uninstall the Reloader Helm release

```bash
helm uninstall reloader -n reloader
```

Delete the app namespace and all resources inside it:

```bash
kubectl delete namespace reloader-lab
```

Delete the Reloader namespace:

```bash
kubectl delete namespace reloader
```

Delete the kind cluster when you no longer need it:

```bash
kind delete cluster --name reloader-lab
kind get clusters
```
