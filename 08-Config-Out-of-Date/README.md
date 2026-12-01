# K8s Troubleshooting: Config Out of Date

## Table of Contents

- [1. Understand the Config Out of Date Problem](#1-understand-the-config-out-of-date-problem)
- [2. Prepare Your Local kind Environment](#2-prepare-your-local-kind-environment)
- [3. How ConfigMaps and Secrets Reach Containers](#3-how-configmaps-and-secrets-reach-containers)
- [4. Lab 1 - Stale ConfigMap Environment Variable](#4-lab-1---stale-configmap-environment-variable)
- [5. Lab 2 - Stale Secret Keeps the Pod Not Ready](#5-lab-2---stale-secret-keeps-the-pod-not-ready)
- [6. Lab 3 - Volume-Mounted ConfigMaps Do Update](#6-lab-3---volume-mounted-configmaps-do-update)
- [7. General Config Update Troubleshooting Workflow](#7-general-config-update-troubleshooting-workflow)
- [8. Cleanup](#8-cleanup)

---

## 1. Understand the Config Out of Date Problem

You update a ConfigMap or Secret, verify the new value is stored in the cluster - and the application keeps using the **old** value. Nothing is broken in the usual sense: the Pods are `Running`, the Service routes fine, the config object itself shows the new data. The application is simply out of date.

The root cause is a fundamental behaviour of environment variables in Kubernetes:

**Environment variables are injected once, when the container starts. They are never updated while the container runs.**

There is no notification, no watch, no refresh. A container started with `MESSAGE=Hello, World` keeps that environment variable for the lifetime of that container. Updating the ConfigMap or Secret does not change the running container's environment. A newly created container receives the updated value.

Common symptoms:

| Symptom | What you observe |
|---|---|
| App serves old config after `kubectl edit cm` / `kubectl patch secret` | New value confirmed in the object, old value served by the app |
| Pod never becomes Ready after a Secret fix | Readiness probe still fails because the container still holds the stale value |
| `kubectl exec ... printenv` shows the old value | Confirms that the running container has the old environment value. The application may also have its own cached configuration. |

**Important:** When the application consumes configuration through environment variables, `kubectl exec ... printenv` is the decisive check for verifying the environment value inside the running container. It reads the container's actual environment, not the current ConfigMap or Secret.

If it shows the old value, editing the ConfigMap or Secret alone will not update that container - it must be replaced. However, if `printenv` shows the new value but the application still behaves as if it has the old configuration, investigate application-level configuration caching or whether the application needs to reload its configuration.

---

## 2. Prepare Your Local kind Environment

### Prerequisites

Install Docker, kind, and kubectl. Verify:

```bash
docker version
kind version
kubectl version --client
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
kind create cluster --name config-lab --config kind-config.yaml
kind get clusters
kubectl cluster-info --context kind-config-lab
kubectl get nodes -o wide
```

Create a dedicated namespace:

```bash
kubectl create namespace config-lab
kubectl config set-context --current --namespace=config-lab
kubectl get namespace config-lab
```

All manifests below explicitly use `config-lab`, so they work even if your current namespace changes.

### Build the env app image

The labs use a tiny web server that renders the `MESSAGE` environment variable into its home page. 

Create a directory `env-app/` with a `Dockerfile`:

```dockerfile
FROM busybox:1.36
WORKDIR /www
CMD ["sh", "-c", "echo \"$MESSAGE\" > /www/index.html && exec httpd -f -p 3000 -h /www"]
```

Build and load it into the kind cluster:

```bash
docker build -t config-lab/env-app:v1 env-app/
kind load docker-image config-lab/env-app:v1 --name config-lab
```

The image is loaded into the cluster's containerd cache, so no registry is needed.

### Useful troubleshooting commands

```bash
# --- The decisive check: what the container actually holds ---
kubectl exec <pod-name> -n config-lab -- printenv
kubectl exec <pod-name> -n config-lab -- printenv MESSAGE

# --- What the cluster stores (may differ) ---
kubectl get configmap <name> -n config-lab -o yaml
kubectl get secret <name> -n config-lab -o yaml
kubectl get configmap <name> -n config-lab -o jsonpath='{.data}'; echo
kubectl get secret <name> -n config-lab -o jsonpath='{.data.MYSQL_HOST}' | base64 -d; echo

# --- Create / update config objects ---
kubectl create configmap web-message -n config-lab --from-literal=MESSAGE="Hello, World"
kubectl create secret generic app-secrets -n config-lab --from-literal=MYSQL_HOST=mysql
kubectl patch configmap web-message -n config-lab \
  --type=merge -p '{"data":{"MESSAGE":"Hello, Kube"}}'
kubectl patch secret app-secrets -n config-lab \
  --type=merge -p '{"stringData":{"MYSQL_HOST":"mysql"}}'
kubectl edit configmap web-message -n config-lab

# --- Readiness probe failures ---
kubectl describe pod <pod-name> -n config-lab
# Warning  Unhealthy  Readiness probe failed: ...

# --- Replace containers to re-inject env ---
kubectl rollout restart deployment <name> -n config-lab
kubectl rollout status deployment <name> -n config-lab
kubectl rollout history deployment <name> -n config-lab

# --- Test the app ---
kubectl port-forward -n config-lab svc/web-svc 3000:3000
curl -s localhost:3000

# --- Inspect volume mounts of a Pod ---
kubectl get pod <pod-name> -n config-lab \
  -o jsonpath='{.spec.containers[*].volumeMounts}'; echo
```

**Key habit:** When config "does not apply", first decide where the app reads it from: For configuration injected through *environment variables*, treat "update the object" and "replace the consuming containers" as one operation. Edit the ConfigMap or Secret, then run `kubectl rollout restart deployment` to inject the updated values. For *volume-mounted* configuration, allow kubelet synchronization and ensure the application re-reads the updated files. Before blaming the application, inspect the actual configuration inside the container.

---

## 3. How ConfigMaps and Secrets Reach Containers

Two common ways to provide ConfigMap or Secret configuration to containers are environment variables and volume mounts. They behave differently when the source configuration is updated:

```text
ConfigMap / Secret
      |
      +-- envFrom / env.valueFrom  →  injected at container start NEVER updated while running
      |                               fix = replace the container
      |                               
      |
      +-- volumes[].configMap /    
          volumes[].secret         →  mounted as files on disk updated by the kubelet eventually
                                      (the delay depends on the kubelet sync period and change-detection strategy)
```

### Environment variables

- With `envFrom.configMapRef`, every key in the ConfigMap becomes an environment variable.
- With `env.valueFrom`, a single key is injected under a name you choose.
- The kubelet resolves the values **once, at container start**, and passes them to the container runtime.
- If the referenced key exists but is later changed, the running container keeps the old value. If a required referenced key is missing when the container starts, container startup fails. Optional references can allow startup without the missing configuration. (see [Create Container Errors](../07-Create-Container-Errors/README.md)).

### Volume mounts

- The kubelet detects ConfigMap or Secret changes and updates the projected volume eventually.
- The delay depends on the kubelet synchronization period and ConfigMap change-detection strategy.
- Files are updated through a symlink swap, so applications must re-read the file to notice the change. A process that read the file at startup and cached the value is still stale.
- Mounting a single key with `subPath` does not receive subsequent ConfigMap updates.

> Production rule of thumb: env-var config means "restart required on every change". File mounts mean "eventual update, and the app must re-read the file". Neither is instant for the running process.

---

## 4. Lab 1 - Stale ConfigMap Environment Variable

### Scenario

A web app receives its message from a ConfigMap via `envFrom`. You update the ConfigMap from `Hello, World` to `Hello, Kube`. The app keeps serving `Hello, World` even though the ConfigMap holds the new value.

### Step 1: Create the ConfigMap and the deployment

Save as `01-web-message-cm.yaml`:

```yaml
apiVersion: v1
kind: ConfigMap
metadata:
  name: web-message
  namespace: config-lab
data:
  MESSAGE: "Hello, World"
```

Save as `01-web-app-deployment.yaml`:

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: web-app
  namespace: config-lab
  labels:
    app: node-env-app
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
  namespace: config-lab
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
kubectl get pods -n config-lab -w
```

Test through the Service (the app renders its message in the HTML):

```bash
curl -s http://localhost:30000
```

Expected output contains `Hello, World`.

### Step 2: Update the ConfigMap

```bash
kubectl patch configmap web-message -n config-lab \
  --type=merge -p '{"data":{"MESSAGE":"Hello, Kube"}}'
kubectl get configmap web-message -n config-lab -o jsonpath='{.data}'; echo
```

The ConfigMap now holds the new value: `{"MESSAGE":"Hello, Kube"}`.

### Step 3: Observe the problem

```bash
curl -s http://localhost:30000
```

The app still serves `Hello, World`. Confirm the container env is stale - this is the decisive check:

```bash
POD=$(kubectl get pod -n config-lab -l app=node-env-app -o jsonpath='{.items[0].metadata.name}')
kubectl exec "$POD" -n config-lab -- printenv MESSAGE
```

```text
Hello, World
```

The ConfigMap is new; the container env is old. There is no mechanism that would update it.

### Step 4: Fix by replacing the containers

```bash
kubectl rollout restart deployment web-app -n config-lab
kubectl rollout status deployment web-app -n config-lab
curl -s http://localhost:30000
```

Expected output now contains `Hello, Kube`.

> For a Deployment using the `RollingUpdate` strategy, `kubectl rollout restart` triggers a rollout: new Pods are created with the fresh environment, and old Pods are terminated according to the rollout settings.
>
> With suitable replica availability and correctly configured readiness checks, a Deployment restart can replace Pods without application downtime. However, zero downtime is not guaranteed in every configuration.
>
> With the `Recreate` strategy, existing Pods are terminated before new Pods are created, so downtime can occur.
>
> Deleting Pods by hand works too, but using a Deployment rollout is the standard approach.

**What you learned:** Environment variables sourced from a ConfigMap are injected once at container start and never refreshed. After changing the ConfigMap, `curl` still returns the old message and `kubectl exec ... printenv` proves the container holds the old value. Fix with `kubectl rollout restart deployment`. Plan config changes as "edit + restart" - the restart is part of the change.

---

## 5. Lab 2 - Stale Secret Keeps the Pod Not Ready

### Scenario

A two-tier app depends on a database Service named `mysql`. Its readiness probe checks connectivity using `MYSQL_HOST` from the `app-secrets` Secret. The Secret holds a typo (`mysqlp`), so the probe fails and the Pod never becomes Ready. The fix has two parts - correcting the Secret **and** restarting, because the corrected value only reaches a new container.

### Step 1: Deploy the database stub

A tiny stand-in that accepts TCP connections on 3306. Save as `02-mysql-stub.yaml`:

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: mysql
  namespace: config-lab
  labels:
    app: mysql
spec:
  replicas: 1
  selector:
    matchLabels:
      app: mysql
  template:
    metadata:
      labels:
        app: mysql
    spec:
      containers:
        - name: mysql
          image: busybox:1.36
          command: ["sh", "-c", "while true; do nc -l -p 3306; done"]
---
apiVersion: v1
kind: Service
metadata:
  name: mysql
  namespace: config-lab
spec:
  selector:
    app: mysql
  ports:
    - port: 3306
      targetPort: 3306
```

Apply and verify:

```bash
kubectl apply -f 02-mysql-stub.yaml
kubectl get pods -n config-lab -l app=mysql
kubectl get service mysql -n config-lab
```

### Step 2: Create the faulty Secret and the app

The `MYSQL_HOST` value is `mysqlp` - a typo for the `mysql` Service. 

Save as `02-app-secrets.yaml` (base64: `mysqlp` = `bXlzcWxw`):

```yaml
apiVersion: v1
kind: Secret
metadata:
  name: app-secrets
  namespace: config-lab
type: Opaque
data:
  MYSQL_HOST: bXlzcWxw
```

Save as `02-two-tier-app.yaml`. The readiness probe mimics a database connectivity check driven by env values:

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: two-tier-app
  namespace: config-lab
  labels:
    app: two-tier-app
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
              value: "two-tier-app"
            - name: MYSQL_HOST
              valueFrom:
                secretKeyRef:
                  name: app-secrets
                  key: MYSQL_HOST
          readinessProbe:
            exec:
              command:
                - sh
                - -c
                - nc -z "$MYSQL_HOST" 3306
            periodSeconds: 10
            failureThreshold: 3
          ports:
            - containerPort: 3000
```

Apply and watch:

```bash
kubectl apply -f 02-app-secrets.yaml
kubectl apply -f 02-two-tier-app.yaml
kubectl get pods -n config-lab -l app=two-tier-app -w
```

The Pod reaches `Running` but sits at `0/1` - the readiness probe fails, so it never receives traffic.

### Step 3: Diagnose the probe failure

```bash
POD=$(kubectl get pod -n config-lab -l app=two-tier-app -o jsonpath='{.items[0].metadata.name}')
kubectl describe pod "$POD" -n config-lab
```

The events show the probe failing:

```text
Warning  Unhealthy  ...  Readiness probe failed: nc: bad address 'mysqlp'
```

`bad address` means the name cannot be resolved - `mysqlp` is not a Service. Verify what the container actually uses:

```bash
kubectl exec "$POD" -n config-lab -- printenv | grep MYSQL
```

```text
MYSQL_HOST=mysqlp
```

### Step 4: Correct the Secret - and observe nothing improves

Decode the current value (base64: `mysql` = `bXlzcWw=`):

```bash
kubectl get secret app-secrets -n config-lab \
  -o jsonpath='{.data.MYSQL_HOST}' | base64 -d; echo
```

```text
mysqlp
```

Fix the Secret:

```bash
kubectl patch secret app-secrets -n config-lab \
  --type=merge -p '{"stringData":{"MYSQL_HOST":"mysql"}}'
kubectl get secret app-secrets -n config-lab \
  -o jsonpath='{.data.MYSQL_HOST}' | base64 -d; echo
```

```text
mysql
```

The Secret is correct now. Check the Pod anyway:

```bash
kubectl get pods -n config-lab -l app=two-tier-app
```

Still `0/1`. The container was started with `MYSQL_HOST=mysqlp` and holds it forever. This is the trap: the config object is fixed, but nothing re-reads it.

### Step 5: Fix by replacing the containers

```bash
kubectl rollout restart deployment two-tier-app -n config-lab
kubectl rollout status deployment two-tier-app -n config-lab
kubectl get pods -n config-lab -l app=two-tier-app
```

Expected: `1/1` Ready. Verify inside the new container:

```bash
POD=$(kubectl get pod -n config-lab -l app=two-tier-app -o jsonpath='{.items[0].metadata.name}')
kubectl exec "$POD" -n config-lab -- printenv MYSQL_HOST
```

```text
mysql
```

**What you learned:** A Pod whose readiness probe depends on Secret-sourced env values stays NotReady until it is restarted - even after the Secret is corrected. The diagnosis chain is: `describe pod` for the probe failure → `kubectl exec ... printenv` for the value the container actually holds → `kubectl get secret -o jsonpath | base64 -d` for what the cluster stores. Correcting the Secret and restarting the deployment are both required; either alone leaves the Pod failing.

> **Note:** This lab uses a lightweight TCP server as a stand-in for MySQL. The readiness probe attempts to resolve the database Service name and establish a TCP connection to port 3306. It does not verify MySQL authentication or execute SQL queries. The original KodeKloud lesson uses an actual MySQL client to test database connectivity.

---

## 6. Lab 3 - Volume-Mounted ConfigMaps Do Update

### Scenario

The same ConfigMap, consumed differently: mounted as a file instead of injected as env. Editing the ConfigMap updates the file on disk within about a minute - no restart needed. This is the deliberate contrast to Lab 1.

### Step 1: Create a Pod with a mounted ConfigMap

Save as `03-file-consumer-pod.yaml`:

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: file-consumer
  namespace: config-lab
  labels:
    app: file-consumer
spec:
  containers:
    - name: app
      image: busybox:1.36
      command: ["sleep", "3600"]
      volumeMounts:
        - name: config
          mountPath: /etc/message
  volumes:
    - name: config
      configMap:
        name: web-message
```

Apply and inspect the mounted file:

```bash
kubectl apply -f 03-file-consumer-pod.yaml
kubectl get pod file-consumer -n config-lab -w
```

Read the Mounted ConfigMap File:

```bash
MSYS_NO_PATHCONV=1 kubectl exec file-consumer -n config-lab -- cat /etc/message/MESSAGE
# OR
kubectl exec file-consumer -n config-lab -- cat //etc/message/MESSAGE
```

```text
Hello, Kube
```

The file reflects the ConfigMap's current value.

### Step 2: Update the ConfigMap and watch the file

```bash
kubectl patch configmap web-message -n config-lab \
  --type=merge -p '{"data":{"MESSAGE":"Hello, Volume"}}'
kubectl exec file-consumer -n config-lab -- cat //etc/message/MESSAGE
```

Immediately, the file still shows the old value. Wait for the kubelet's sync period (up to about a minute), then check again:

```bash
sleep 60
kubectl exec file-consumer -n config-lab -- cat //etc/message/MESSAGE
```

```text
Hello, Volume
```

The file updated **without any restart**. The env-var consumer from Lab 1 (if still running) still holds its original value - compare:

```bash
POD=$(kubectl get pod -n config-lab -l app=node-env-app -o jsonpath='{.items[0].metadata.name}')
kubectl exec "$POD" -n config-lab -- printenv MESSAGE
```

### Step 3: The subPath exception

Mount a single key with `subPath` and the file never updates:

```bash
kubectl patch pod file-consumer -n config-lab --type=merge -p '...'
```

Patching a running Pod's volumes is not allowed - instead, note the rule and test it by replacing the Pod with a variant that uses:

```yaml
volumeMounts:
  - name: config
    mountPath: /etc/message/MESSAGE
    subPath: MESSAGE
```

After editing the ConfigMap, the subPath-mounted file keeps its original content indefinitely. Avoid `subPath` for anything that must pick up changes.

**What you learned:** Volume-mounted ConfigMaps are synced to disk by the kubelet, eventually - usually within a minute. Environment variables are never synced. A process must still re-read a mounted file to pick up changes, and `subPath` mounts never update at all.

---

## 7. General Config Update Troubleshooting Workflow

```bash
                  Config change not taking effect
                                |
                                ↓
                  Verify the ConfigMap or Secret
                  contains the expected new value
                                |
                                ↓
                  Check the Deployment / Pod spec
                  How does the application consume it?
                                |
              +-----------------+-----------------------+
              |                                         |
              ↓                                         ↓
      Environment variables                     Volume-mounted files
      envFrom / env.valueFrom                   volumes[].configMap /
                                                volumes[].secret
              |                                         |
              ↓                                         ↓
      Check container env                       Check the mounted file
      kubectl exec ...                          kubectl exec ...
      printenv                                  cat <file-path>
              |                                         |
              ↓                                         ↓
      Is the value old?                         Is the file old?
              |                                         |
        +-----+-----+                       +-----------+-----------------+
        |           |                       |                             |
        ↓           ↓                       ↓                             ↓
       Yes          No                     Yes                            No
        |           |                       |                             |
        ↓           ↓                       ↓                             ↓
  Environment   Check app               Is subPath                   Application
  variables     configuration           being used?                  may be caching
  are set at    and references              |                        old configuration
  container     for another         +-------+-------------+               |
  start         issue               |                     |               ↓
        |                           ↓                     ↓          Reload or re-read
        ↓                          Yes                    No         configuration
  Restart the Deployment            |                     |               |
  to create new Pods                ↓                     ↓               |
  with updated values            Recreate Pod        Check volume         |
        |                        to receive          reference,           |
        ↓                        updated data        mount path           |
  Verify new Pod                    |                     |               |
  environment                       ↓                     ↓               |
        |                        Read file           Allow kubelet        |
        ↓                        again               synchronization      |
  Is the environment                |                     |               |
  value updated?                    |                     ↓               |
        |                        Is the file         Read file again      |
    +---+---+                    updated?                 |               |
    |       |                       |                     ↓               |
    ↓       ↓                 +-----+-----+          Is file updated?     |
   Yes      No                |           |               |               |
    |       |                 ↓           ↓           +---+---+           |
    |       ↓                Yes          No          |       |           |
    |   Recheck Deployment    |           |           ↓       ↓           |
    |   reference and Pod     |           ↓          Yes      No          |
    |   environment           |   Recheck Pod,        |       |           |
    |                         |   ConfigMap /         |       |           |
    |                         |   Secret reference    |       ↓           |
    |                         |   and volume mount    |  Recheck volume   |
    |                         +-----------+           |  configuration    |
    |                               |                 |                   |
    +-------------------------------+-----------------+-------------------+
                                 |
                                 ↓
                     Verify application response
                        through the Service
                                 |
                                 ↓
                     Is the application using the
                       expected configuration?
                                 |
                        +--------+-------+
                        |                |
                        ↓                ↓
                       Yes              No
                        |                |
                        ↓                ↓
                     Troubleshooting   Recheck application
                     completed         reload, configuration
                                       and application logs
```

Two questions resolve almost every config-update issue:

1. **Env or file?** Check the Pod spec. Env means restart required; file means eventual update.
2. **Object or container?** Compare `kubectl get cm/secret -o yaml` with `kubectl exec ... printenv` (or `cat` the file). The first is what the cluster stores; the second is what the container actually has.

---

## 8. Cleanup

Delete the namespace and all resources inside it:

```bash
kubectl delete namespace config-lab
```

Delete the kind cluster when you no longer need it:

```bash
kind delete cluster --name config-lab
kind get clusters
```
