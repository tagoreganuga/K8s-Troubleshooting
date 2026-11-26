# K8s Troubleshooting: Crashing Pods

## Table of Contents

- [1. Understand CrashLoopBackOff](#1-understand-crashloopbackoff)
- [2. Prepare Your Local kind Environment](#2-prepare-your-local-kind-environment)
- [3. Pod Restart Policies](#3-pod-restart-policies)
- [4. Lab 1 - MySQL Pod: Missing Environment Variables](#4-lab-1---mysql-pod-missing-environment-variables)
- [5. Lab 2 - Orders API Pod: Script Permission Issues](#5-lab-2---orders-api-pod-script-permission-issues)
- [6. Lab 3 - Nginx Pod: Missing Volume Mount for Configuration](#6-lab-3---nginx-pod-missing-volume-mount-for-configuration)
- [7. Lab 4 - Shipping API Pod: Memory Limits Causing OOMKilled](#7-lab-4---shipping-api-pod-memory-limits-causing-oomkilled)
- [8. Lab 5 - Notifications Pod: Failing Liveness Probe Due to 404 Response](#8-lab-5---notifications-pod-failing-liveness-probe-due-to-404-response)
- [9. Lab 6 - Analytics Pod: Liveness Probe Timing and startupProbe](#9-lab-6---analytics-pod-liveness-probe-timing-and-startupprobe)
- [10. Liveness vs Readiness Probes](#10-liveness-vs-readiness-probes)
- [11. General CrashLoopBackOff Troubleshooting Workflow](#11-general-crashloopbackoff-troubleshooting-workflow)
- [12. Common Exit Codes and Events](#12-common-exit-codes-and-events)
- [13. Cleanup](#13-cleanup)

---

## 1. Understand CrashLoopBackOff

A `CrashLoopBackOff` is not an error itself; it is a symptom. It means a container starts, crashes, and Kubernetes restarts it repeatedly. After each failed restart, Kubernetes increases the wait before the next attempt (exponential backoff). The container status shows `CrashLoopBackOff` while the restart count keeps climbing.

Common causes:

| Cause | Example |
|---|---|
| Missing environment variables | MySQL needs `MYSQL_ROOT_PASSWORD` but it is not set |
| File permission issues | An entrypoint script is not executable |
| Missing volume mount | A config file exists in a ConfigMap but is never mounted |
| Insufficient resources | Container needs more memory than its limit allows |
| Bad liveness probe path | Probe checks `/healthz` but the app exposes `/health` |
| Liveness probe too early | App has not finished starting when the first probe runs |

**Important:** `CrashLoopBackOff` is the retry state, not the root cause. Inspect logs, events, and the container's last state to find the actual error.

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

This lab uses a separate cluster from the Image Pull Errors lab so the two do not interfere.

```bash
kind create cluster --name crashing-pods-lab
kind get clusters
kubectl cluster-info --context kind-crashing-pods-lab
kubectl get nodes -o wide
```

Create a dedicated namespace:

```bash
kubectl create namespace crashing-pods-lab
kubectl config set-context --current --namespace=crashing-pods-lab
kubectl get namespace crashing-pods-lab
```

All manifests below explicitly use `crashing-pods-lab`, so they work even if your current namespace changes.

### Useful troubleshooting commands

```bash
# --- Pod status ---
kubectl get pods -n crashing-pods-lab -o wide
kubectl get pods -n crashing-pods-lab -w

# --- Diagnose a crash ---
kubectl describe pod <pod-name> -n crashing-pods-lab
kubectl logs <pod-name> -n crashing-pods-lab
kubectl logs <pod-name> -n crashing-pods-lab --previous

# --- Events ---
kubectl get events -n crashing-pods-lab --sort-by=.metadata.creationTimestamp

# --- Container details ---
kubectl get pod <pod-name> -n crashing-pods-lab \
  -o jsonpath='{.status.containerStatuses[0].restartCount}'
kubectl get pod <pod-name> -n crashing-pods-lab \
  -o jsonpath='{.spec.containers[*].image}'

# --- Deployments ---
kubectl apply -f <file>.yaml
kubectl rollout status deployment/<name> -n crashing-pods-lab

# --- kind image loading ---
kind load docker-image <image>:<tag> --name crashing-pods-lab
```

**Key habit:** `kubectl describe pod` and `kubectl logs --previous` are the two most important commands for diagnosing a CrashLoopBackOff. Read the `Last State` block for the exit code and reason, then read the events for probe failures or OOMKilled messages.

---

## 3. Pod Restart Policies

Pod restart behavior is set by `restartPolicy` in the pod specification.

| Policy | Behavior |
|---|---|
| `Always` (default) | Restart the container regardless of exit status |
| `OnFailure` | Restart only if it exits with a non-zero status code |
| `Never` | Do not restart when the container terminates |

A typical Pod spec includes these default settings:

```yaml
terminationMessagePath: /dev/termination-log
terminationMessagePolicy: File
dnsPolicy: ClusterFirst
enableServiceLinks: true
preemptionPolicy: PreemptLowerPriority
priority: 0
restartPolicy: Always
schedulerName: default-scheduler
securityContext: {}
serviceAccountName: default
terminationGracePeriodSeconds: 30
```

With `OnFailure`, the container restarts only if it exits with a non-zero exit code. With `Always`, it restarts regardless of exit status.

---

## 4. Lab 1 - MySQL Pod: Missing Environment Variables

### Scenario

A MySQL pod crashes because it lacks the necessary environment variables during initialization. The container terminates with exit code 1, which typically indicates an application error.

### Step 1: Create the faulty Deployment

Pin a specific image version instead of relying on the implicit `latest` tag, so the behaviour is reproducible.

Save as `01-mysql-crash.yaml`:

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: mysql
  namespace: crashing-pods-lab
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
        - name: app
          image: mysql:8.4
```

Apply and inspect:

```bash
kubectl apply -f 01-mysql-crash.yaml
kubectl get pods -n crashing-pods-lab
kubectl describe pod <mysql-pod-name> -n crashing-pods-lab
```

The describe output shows:

```bash
Containers:
  app:
    Image: mysql:8.4
    State: Waiting
    Reason: CrashLoopBackOff
    Last State: Terminated
      Reason: Error
      Exit Code: 1
    Restart Count: 5
```

### Step 2: Check the logs

```bash
kubectl logs <mysql-pod-name> -n crashing-pods-lab --previous
```

The logs show:

```text
[ERROR] [Entrypoint]: Database is uninitialized and password option is not specified
You need to specify one of the following as an environment variable:
- MYSQL_ROOT_PASSWORD
- MYSQL_ALLOW_EMPTY_PASSWORD
- MYSQL_RANDOM_ROOT_PASSWORD
```

### Step 3: Fix by adding the environment variables

For a production setup, store the password in a Kubernetes Secret rather than hardcoding it.

Create the Secret:

```bash
kubectl create secret generic mysql-secret \
  --namespace=crashing-pods-lab \
  --from-literal=mysql-root-password='my-secret-pw'
```

Save as `01-mysql-fixed.yaml`:

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: mysql
  namespace: crashing-pods-lab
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
        - name: app
          image: mysql:8.4
          env:
            - name: MYSQL_ROOT_PASSWORD
              valueFrom:
                secretKeyRef:
                  name: mysql-secret
                  key: mysql-root-password
```

Apply the fix and verify:

```bash
kubectl apply -f 01-mysql-fixed.yaml
kubectl rollout status deployment/mysql -n crashing-pods-lab
kubectl get pods -n crashing-pods-lab -w
```

Expected: `Running` and `1/1` Ready.

**What you learned:** When a container exits with code 1, check `kubectl logs --previous` for the application error. Missing required environment variables are a common cause. Pass them through a ConfigMap, Secret, or direct configuration. For secrets like passwords, always use a Kubernetes Secret instead of a plaintext value. Pin a specific image tag so the behaviour stays reproducible.

---

## 5. Lab 2 - Orders API Pod: Script Permission Issues

### Scenario

The orders API pod fails to start because its startup script (`script.sh`) lacks executable permissions. The container is configured to run `/script.sh`, but it fails with "permission denied".

### Step 1: Create the faulty Deployment

Save as `02-orders-api-crash.yaml`:

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: orders-api
  namespace: crashing-pods-lab
spec:
  replicas: 1
  selector:
    matchLabels:
      app: orders-api
  template:
    metadata:
      labels:
        app: orders-api
    spec:
      containers:
        - name: exit-code-container
          image: rakshithraka/app:v1
```

Apply and inspect:

```bash
kubectl apply -f 02-orders-api-crash.yaml
kubectl get pods -n crashing-pods-lab
kubectl describe pod <orders-pod-name> -n crashing-pods-lab
```

The describe output shows:

```text
Last State: Terminated
  Reason: StartError
  Message: failed to create containerd task: ... exec: "/script.sh": permission denied: unknown
  Exit Code: 128
```

### Step 2: Investigate the image locally

Run the Docker image locally to inspect the file system:

```bash
docker run -it rakshithraka/app:v1 sh
```

Inside the container:

```bash
ls -l script.sh
```

The output confirms the file is not executable (missing `x` permission).

### Step 3: Fix the permissions and rebuild the image

Make sure your Dockerfile copies the script and sets the executable bit at build time, so the fix is permanent:

```dockerfile
COPY script.sh /script.sh
RUN chmod +x /script.sh
```

Rebuild the image:

```bash
docker build -t rakshithraka/app:v2 .
```

### Step 4: Load the new image into the kind cluster

kind nodes do not automatically see images you build locally. Load the rebuilt image into the cluster:

```bash
kind load docker-image rakshithraka/app:v2 \
  --name crashing-pods-lab
```

Alternatively, push the image to a registry the cluster can reach.

### Step 5: Update the Deployment with the new image tag

Save as `02-orders-api-fixed.yaml`:

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: orders-api
  namespace: crashing-pods-lab
spec:
  replicas: 1
  selector:
    matchLabels:
      app: orders-api
  template:
    metadata:
      labels:
        app: orders-api
    spec:
      containers:
        - name: exit-code-container
          image: rakshithraka/app:v2
          imagePullPolicy: IfNotPresent
```

Apply the fix and verify:

```bash
kubectl apply -f 02-orders-api-fixed.yaml
kubectl rollout status deployment/orders-api -n crashing-pods-lab
kubectl get pods -n crashing-pods-lab -w
```

Expected: `Running` and `1/1` Ready.

**What you learned:** Exit code 128 with a "permission denied" message means the entrypoint script is not executable. Run the image locally, check with `ls -l`, fix with `chmod +x` in the Dockerfile, rebuild, and update the Deployment with the new tag. With kind, you must `kind load docker-image` so the cluster can see the rebuilt image. Set `imagePullPolicy: IfNotPresent` so Kubernetes uses the loaded image instead of trying to pull it.

---

## 6. Lab 3 - Nginx Pod: Missing Volume Mount for Configuration

### Scenario

A custom Nginx container crashes because it cannot locate its `nginx.conf` file. A volume is defined to hold the configuration file, but the volume is not mounted inside the container.

> A missing volume mount does not crash every Nginx image. This lab assumes a custom image that is built to require the config file at a specific path. The stock `nginx` image would simply use its default config.

### Step 1: Create the ConfigMap and faulty Deployment

Save as `03-nginx-conf-configmap.yaml`:

```yaml
apiVersion: v1
kind: ConfigMap
metadata:
  name: nginx-conf
  namespace: crashing-pods-lab
data:
  nginx.conf: |
    worker_processes 1;
    events { worker_connections 1024; }
    http {
      server {
        listen 80;
        location / {
          return 200 "hello";
        }
      }
    }
```

Save as `03-nginx-crash.yaml`:

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: nginx-project
  namespace: crashing-pods-lab
spec:
  replicas: 1
  selector:
    matchLabels:
      app: nginx-project
  template:
    metadata:
      labels:
        app: nginx-project
    spec:
      containers:
        - name: nginx
          image: rakshithraka/custom-nginx:latest
          ports:
            - containerPort: 80
              protocol: TCP
      volumes:
        - name: nginx-conf
          configMap:
            name: nginx-conf
            defaultMode: 420
            items:
              - key: nginx.conf
                path: nginx.conf
```

Apply and inspect:

```bash
kubectl apply -f 03-nginx-conf-configmap.yaml
kubectl apply -f 03-nginx-crash.yaml
kubectl get pods -n crashing-pods-lab
kubectl describe pod <nginx-pod-name> -n crashing-pods-lab
```

The volume exists in the Pod spec, but the container has no `volumeMounts` entry, so the file never reaches the container.

### Step 2: Add the volume mount with subPath

Mounting a ConfigMap directly over `/etc` would hide every other file already in that directory. Use `subPath` to mount only the single config file into the correct location.

Save as `03-nginx-fixed.yaml`:

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: nginx-project
  namespace: crashing-pods-lab
spec:
  replicas: 1
  selector:
    matchLabels:
      app: nginx-project
  template:
    metadata:
      labels:
        app: nginx-project
    spec:
      containers:
        - name: nginx
          image: rakshithraka/custom-nginx:latest
          ports:
            - containerPort: 80
              protocol: TCP
          volumeMounts:
            - name: nginx-conf
              mountPath: /etc/nginx/nginx.conf
              subPath: nginx.conf
      volumes:
        - name: nginx-conf
          configMap:
            name: nginx-conf
            defaultMode: 420
            items:
              - key: nginx.conf
                path: nginx.conf
```

Apply the fix and verify:

```bash
kubectl apply -f 03-nginx-fixed.yaml
kubectl rollout status deployment/nginx-project -n crashing-pods-lab
kubectl get pods -n crashing-pods-lab -w
```

Expected: `Running` and `1/1` Ready.

**What you learned:** Defining a volume is not enough; you must also add a `volumeMounts` entry in the container spec. Use `subPath` to mount a single file into a directory without hiding the other files that already exist there. A ConfigMap volume with `defaultMode: 420` gives read-only `0644` permissions. This crash only happens with a custom image that depends on the config file being present at a specific path.

---

## 7. Lab 4 - Shipping API Pod: Memory Limits Causing OOMKilled

### Scenario

A pod running the `polinux/stress` image is terminated by the system due to memory over-allocation. The container needs 250M of memory, but its limit is only 100Mi.

### Resource requests vs limits

| Field | Purpose |
|---|---|
| `requests` | Used by the scheduler to find a node with enough capacity. Does not enforce a ceiling. |
| `limits` | Enforced at runtime. If the container tries to use more memory than its limit, it is killed (`OOMKilled`). |

### Step 1: Create the faulty Deployment

Save as `04-shipping-api-crash.yaml`:

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: shipping-api
  namespace: crashing-pods-lab
spec:
  replicas: 1
  selector:
    matchLabels:
      app: shipping-api
  template:
    metadata:
      labels:
        app: shipping-api
    spec:
      containers:
        - name: memory-demo-2-ctr
          image: polinux/stress
          command: ["stress"]
          args: ["--vm", "1", "--vm-bytes", "250M", "--vm-hang", "1"]
          resources:
            requests:
              memory: "50Mi"
            limits:
              memory: "100Mi"
```

Apply and inspect:

```bash
kubectl apply -f 04-shipping-api-crash.yaml
kubectl get pods -n crashing-pods-lab
kubectl describe pod <shipping-pod-name> -n crashing-pods-lab
```

The describe output shows the container was `OOMKilled` (exit code 137). The `Restart Count` increments each time the container exceeds its memory limit.

### Step 2: Increase the memory limits

Save as `04-shipping-api-fixed.yaml`:

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: shipping-api
  namespace: crashing-pods-lab
spec:
  replicas: 1
  selector:
    matchLabels:
      app: shipping-api
  template:
    metadata:
      labels:
        app: shipping-api
    spec:
      containers:
        - name: memory-demo-2-ctr
          image: polinux/stress
          command: ["stress"]
          args: ["--vm", "1", "--vm-bytes", "250M", "--vm-hang", "1"]
          resources:
            requests:
              memory: "50Mi"
            limits:
              memory: "256Mi"
```

Apply the fix and verify:

```bash
kubectl apply -f 04-shipping-api-fixed.yaml
kubectl rollout status deployment/shipping-api -n crashing-pods-lab
kubectl get pods -n crashing-pods-lab -w
```

Expected: `Running` and `1/1` Ready.

**What you learned:** Exit code 137 means the container was killed by `SIGKILL`. The `Last State` reason in `kubectl describe pod` tells you whether it was `OOMKilled` or killed for another reason. `requests` affects scheduling; `limits` is the hard ceiling the container runtime enforces. Increase the memory limit above what the workload actually needs.

---

## 8. Lab 5 - Notifications Pod: Failing Liveness Probe Due to 404 Response

### Scenario

The notifications pod uses a liveness probe that checks the `/healthz` endpoint. The probe fails with a 404 error because the application does not expose `/healthz`; it uses `/health` instead. After the configured `failureThreshold` is reached, Kubernetes kills and restarts the container (exit code 137).

> A failed liveness probe does not restart a container immediately. Kubernetes waits until `failureThreshold` consecutive failures are reached, then restarts it. Exit code 137 indicates termination by `SIGKILL`. It can happen after a liveness probe failure or because of `OOMKilled`. Always inspect both `Last State` and `Events` in `kubectl describe pod` to distinguish the two.

### Step 1: Create the faulty Deployment

Save as `05-notifications-crash.yaml`:

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: notifications
  namespace: crashing-pods-lab
spec:
  replicas: 1
  selector:
    matchLabels:
      test: liveness
  template:
    metadata:
      labels:
        test: liveness
    spec:
      containers:
        - name: liveness
          image: rakshithraka/liveness
          ports:
            - containerPort: 8080
          livenessProbe:
            httpGet:
              path: /healthz
              port: 8080
              scheme: HTTP
            initialDelaySeconds: 3
            periodSeconds: 10
```

Apply and inspect:

```bash
kubectl apply -f 05-notifications-crash.yaml
kubectl get pods -n crashing-pods-lab
kubectl describe pod <notifications-pod-name> -n crashing-pods-lab
```

Pod events show:

```text
Warning  Unhealthy  ...  Liveness probe failed: HTTP probe failed with statuscode: 404
```

### Step 2: Correct the probe path

Save as `05-notifications-fixed.yaml`:

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: notifications
  namespace: crashing-pods-lab
spec:
  replicas: 1
  selector:
    matchLabels:
      test: liveness
  template:
    metadata:
      labels:
        test: liveness
    spec:
      containers:
        - name: liveness
          image: rakshithraka/liveness
          ports:
            - containerPort: 8080
          livenessProbe:
            httpGet:
              path: /health
              port: 8080
              scheme: HTTP
            initialDelaySeconds: 3
            periodSeconds: 10
            failureThreshold: 3
```

Apply the fix and verify:

```bash
kubectl apply -f 05-notifications-fixed.yaml
kubectl rollout status deployment/notifications -n crashing-pods-lab
kubectl get pods -n crashing-pods-lab -w
```

Expected: `Running` and `1/1` Ready.

**What you learned:** A failing liveness probe causes Kubernetes to restart the container after `failureThreshold` consecutive failures, which looks like a crash. Check Pod events for "Liveness probe failed". Confirm the probe path, port, and scheme match what the application actually exposes. Exit code 137 can come from a probe kill or OOMKill, so read both `Last State` and `Events` in the describe output.

---

## 9. Lab 6 - Analytics Pod: Liveness Probe Timing and startupProbe

### Scenario

An analytics pod fails its liveness probe because the application is not ready to serve requests immediately on startup. The probe was configured with `initialDelaySeconds: 1` and `periodSeconds: 1`, which does not give the web server enough time to initialize.

### Step 1: Create the faulty Deployment

Save as `06-analytics-crash.yaml`:

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: analytics
  namespace: crashing-pods-lab
spec:
  replicas: 1
  selector:
    matchLabels:
      test: liveness
  template:
    metadata:
      labels:
        test: liveness
    spec:
      containers:
        - name: analytics
          image: rakshithraka/analytics:v1
          imagePullPolicy: IfNotPresent
          livenessProbe:
            httpGet:
              path: /health
              port: 3000
              scheme: HTTP
            initialDelaySeconds: 1
            periodSeconds: 1
```

Apply and inspect:

```bash
kubectl apply -f 06-analytics-crash.yaml
kubectl get pods -n crashing-pods-lab
kubectl describe pod <analytics-pod-name> -n crashing-pods-lab
```

Pod events show:

```bash
Warning  Unhealthy  ...  Liveness probe failed: Get "http://10.244.1.7:3000/health": dial tcp 10.244.1.7:3000: connect: connection refused
Warning  BackOff    ...  Back-off restarting failed container <CONAINER-NAME> in pod <POD-NAME>
```

### Step 2: Use a startupProbe for slow-starting applications

Raising `initialDelaySeconds` can work, but it assumes the application always starts within that fixed delay. A more robust pattern is a `startupProbe`. While the startup probe is running, liveness probes are held back. Once startup succeeds, the liveness probe takes over.

Save as `06-analytics-fixed.yaml`:

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: analytics
  namespace: crashing-pods-lab
spec:
  replicas: 1
  selector:
    matchLabels:
      test: liveness
  template:
    metadata:
      labels:
        test: liveness
    spec:
      containers:
        - name: analytics
          image: rakshithraka/analytics:v1
          imagePullPolicy: IfNotPresent
          startupProbe:
            httpGet:
              path: /health
              port: 3000
              scheme: HTTP
            periodSeconds: 5
            failureThreshold: 30
          livenessProbe:
            httpGet:
              path: /health
              port: 3000
              scheme: HTTP
            periodSeconds: 10
            failureThreshold: 3
            timeoutSeconds: 1
            successThreshold: 1
```

With `periodSeconds: 5` and `failureThreshold: 30`, the startup probe allows up to approximately 150 seconds for the application to come up. If the app never starts, Kubernetes eventually restarts the container. Once startup succeeds, the liveness probe runs every 10 seconds and needs 3 consecutive failures to trigger a restart.

Apply the fix and verify:

```bash
kubectl apply -f 06-analytics-fixed.yaml
kubectl rollout status deployment/analytics -n crashing-pods-lab
kubectl get pods -n crashing-pods-lab -w
```

Expected: `Running` and `1/1` Ready.

**What you learned:** If the probe path is correct but the probe fails with "connection refused", the application has not finished starting. For slow-starting apps, use a `startupProbe` instead of a large `initialDelaySeconds`. The startup probe gates the liveness probe, so the liveness probe does not run until the app is ready.

### Probe fields

| Field | Meaning |
|---|---|
| `initialDelaySeconds` | Wait this long after the container starts before the first probe |
| `periodSeconds` | Time between probes |
| `timeoutSeconds` | How long to wait for a response before considering the probe failed |
| `successThreshold` | Consecutive successes needed to be considered healthy |
| `failureThreshold` | Consecutive failures before the container is restarted |

---

## 10. Liveness vs Readiness Probes

| Probe | Simple question | What happens when it fails? |
|---|---|---|
| `livenessProbe` | Should Kubernetes restart the container? | Container is restarted after `failureThreshold` consecutive failures. |
| `readinessProbe` | Can the application receive traffic? | Pod is marked NotReady and removed from ready Service endpoints. Container is not restarted. |
| `startupProbe` | Has the application finished starting? | Liveness and readiness probes are not executed until startup succeeds. |

Key points:

- A **liveness** probe failure restarts the container. Use it to detect deadlocks or unrecoverable states.
- A **readiness** probe failure removes the Pod from the Service load balancer but does not restart it. Use it to signal that the app is temporarily busy or warming up.
- A **startup** probe is ideal for slow-starting applications. It disables liveness and readiness checks until the app reports it has started, so you do not need to guess a large `initialDelaySeconds`.

---

## 11. General CrashLoopBackOff Troubleshooting Workflow

```bash
              Pod is CrashLoopBackOff
                         |
                         ↓
                 kubectl get pods
                         |
                         ↓
             kubectl describe pod <pod>
                         |
                         ↓
           Read Last State: exit code, reason
                         |
                         ↓
               kubectl logs --previous
                         |
                         ↓
                kubectl get events
                         |
                         ↓
               Identify the actual error
                         |
        +----------------+----------------+
        |                |                |
        ↓                ↓                ↓
   Exit code 1      Exit code 128    Exit code 137
   App error        Permission       OOMKilled or
                    denied           probe killed
        |                |                |
        ↓                ↓                ↓
  Check logs for   Check script      Check events for
  missing env      permissions,      OOMKilled or
  vars, config     rebuild image     probe failure
        |                |                |
        ↓                ↓                ↓
  Add env vars,    chmod +x,         Increase memory
  fix config       new tag,          or fix probe
                   kind load
        |                |                |
        +----------------+----------------+
                         |
                         ↓
               # Verify Pod is Running
```

---

## 12. Common Exit Codes and Events

### Exit codes

| Exit code | Meaning | What to check |
|---|---|---|
| 1 | Application error | `kubectl logs --previous` for the error message |
| 128 | No universal meaning; depends on the process/runtime | Check the error message, container state, and events |
| 137 | Killed by `SIGKILL` (OOMKilled or probe failure) | `Last State` reason in describe, liveness probe events, memory limits |

### Event messages

| Event clue | Likely cause | What to check |
|---|---|---|
| `Liveness probe failed: HTTP probe failed with statuscode: 404` | Wrong probe path | Confirm the endpoint the app actually exposes |
| `Liveness probe failed: connect: connection refused` | App not ready yet | Use a `startupProbe` or increase `initialDelaySeconds` |
| `OOMKilled` | Container exceeded its memory limit | Increase `resources.limits.memory` |
| `permission denied` | Entrypoint script not executable | `chmod +x` in the Dockerfile, rebuild, `kind load` |
| `CrashLoopBackOff` | Kubernetes is backing off after repeated crashes | Read `Last State` and `logs --previous` for the real cause |

---

## 13. Cleanup

Delete the namespace and all resources inside it:

```bash
kubectl delete namespace crashing-pods-lab
```

Delete the kind cluster when you no longer need it:

```bash
kind delete cluster --name crashing-pods-lab
kind get clusters
```
