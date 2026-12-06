# K8s Troubleshooting: enableServiceLinks

## Table of Contents

- [1. Understand Service Link Environment Variables](#1-understand-service-link-environment-variables)
- [2. Prepare Your Local kind Environment](#2-prepare-your-local-kind-environment)
- [3. What Gets Injected, and When](#3-what-gets-injected-and-when)
- [4. Lab 1 - Watch the Injection Happen](#4-lab-1---watch-the-injection-happen)
- [5. Lab 2 - Reproduce the Bloat: Dev vs Staging](#5-lab-2---reproduce-the-bloat-dev-vs-staging)
- [6. Lab 3 - Env Name Collision and Precedence](#6-lab-3---env-name-collision-and-precedence)
- [7. Lab 4 - Fix With enableServiceLinks: false](#7-lab-4---fix-with-enableservicelinks-false)
- [8. General Service-Link Troubleshooting Workflow](#8-general-service-link-troubleshooting-workflow)
- [9. Cleanup](#9-cleanup)

---

## 1. Understand Service Link Environment Variables

By default, a Pod has `spec.enableServiceLinks: true`. When the kubelet prepares a container, it adds environment variables for eligible Services in the Pod's namespace that are visible in its Service cache, plus the special `kubernetes` Service from the `default` namespace. These variables are a startup-time snapshot; they are not watched or refreshed when Services change.

For a Service named `logging` with one TCP port `80`, the generated variables use the Service name as the prefix:

```text
LOGGING_SERVICE_HOST=10.107.148.177
LOGGING_SERVICE_PORT=80
LOGGING_PORT=tcp://10.107.148.177:80
LOGGING_PORT_80_TCP=tcp://10.107.148.177:80
LOGGING_PORT_80_TCP_ADDR=10.107.148.177
LOGGING_PORT_80_TCP_PORT=80
LOGGING_PORT_80_TCP_PROTO=tcp
```

**Important naming correction:** Kubernetes does not add a `SERVICE_` prefix before the Service name. A Service named `logging` produces `LOGGING_SERVICE_HOST`, not `SERVICE_LOGGING_SERVICE_HOST`. A Service named `mysql` produces variables such as `MYSQL_SERVICE_HOST` and `MYSQL_PORT`.

This is the legacy Docker-Link-style service-discovery mechanism, controlled by the Pod field `enableServiceLinks` (default `true`). Modern applications generally use Kubernetes DNS instead, so the injected variables can be unnecessary and can create avoidable problems:

| Problem | Mechanism |
|---|---|
| Container fails during process startup with `argument list too long` / `E2BIG` | A very large combined argument-and-environment block can exceed the operating system's process-execution limit; the threshold depends on the node OS, architecture, stack limit, runtime, and actual variable sizes |
| App reads an unexpected value | A generated Service variable can conflict with an application variable expected from the image environment or application configuration; explicitly declared container `env` values take precedence |
| Larger container environment | Every eligible Service adds generated variables to each newly created container's environment |
| Works in dev, behaves differently in staging | The same Pod template can receive different environment variables because the namespaces contain different Services |

**Important:** A namespace containing 150 Services demonstrates environment growth, but it does not reliably reproduce `argument list too long`. The generated variables are usually far smaller than the process-execution limit at that scale. Do not present a fixed Service count as a guaranteed crash threshold.

**Connection to [Config Out of Date](../08-Config-Out-of-Date/README.md):** Variables such as `MYSQL_PORT_3306_TCP_ADDR` and `MYSQL_SERVICE_HOST` can appear even when they are absent from the Pod manifest. They are generated from a Service named `mysql`; they are not automatically created by a Secret or ConfigMap.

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

This lab uses a separate cluster so it does not interfere with other labs. Use a hyphenated cluster name consistently:

```bash
kind create cluster --name service-links-lab
kind get clusters
kubectl cluster-info --context kind-service-links-lab
kubectl get nodes -o wide
```

### Create namespaces matching the scenario

The labs compare a small `app-dev` namespace with a Service-heavy `app-staging` namespace:

```bash
kubectl create namespace app-dev
kubectl create namespace app-staging
kubectl config set-context --current --namespace=app-staging
kubectl get namespaces
```

Manifests below specify their namespaces explicitly, so they work even if your current namespace changes.

### The app image

The labs use `busybox:1.36`, which is pulled directly from Docker Hub by the manifests and requires no custom image build.

### Useful troubleshooting commands

```bash
# --- Measure the environment size a container receives ---
kubectl exec <pod-name> -n app-staging -- printenv | wc -l

# --- Show common generated Service-link variables ---
kubectl exec <pod-name> -n app-staging -- printenv | grep -E '(_SERVICE_HOST=|_SERVICE_PORT=|_PORT=tcp://)' | head -20

# --- Check the setting on a Pod or Deployment ---
kubectl get pod <pod-name> -n app-staging -o jsonpath='{.spec.enableServiceLinks}'; echo
kubectl get deployment <name> -n app-staging -o jsonpath='{.spec.template.spec.enableServiceLinks}'; echo

# --- Count Services in a namespace ---
kubectl get services -n app-staging --no-headers | wc -l

# --- Count generated variables for the svc-<number> lab Services ---
kubectl exec <pod-name> -n app-staging -- printenv | grep -cE '^SVC_[0-9]+_SERVICE_HOST='
kubectl exec <pod-name> -n app-staging -- printenv | grep -cE '^SVC_[0-9]+_'

# --- Inspect the variables explicitly declared in a Pod spec ---
kubectl get pod <pod-name> -n app-staging -o jsonpath='{.spec.containers[0].env}'; echo

# --- Set the fix in a Deployment Pod template ---
kubectl patch deployment <name> -n app-staging --type=merge -p '{"spec":{"template":{"spec":{"enableServiceLinks":false}}}}'

# --- Wait for the Deployment rollout ---
kubectl rollout status deployment <name> -n app-staging

# --- Verify DNS discovery after disabling Service links ---
kubectl run dns-check -n app-staging --rm -i --restart=Never --image=busybox:1.36 -- nslookup svc-1.app-staging.svc.cluster.local

# --- Inspect Pod events and container state after a startup failure ---
kubectl describe pod <pod-name> -n app-staging
kubectl get pod <pod-name> -n app-staging -o yaml
```

**Key habit:** Treat `enableServiceLinks: false` as a sensible default for workloads that use DNS and do not need legacy Service-link variables. When an unexpected `*_SERVICE_HOST`, `*_SERVICE_PORT`, or `*_PORT=tcp://...` value appears, compare it with the Service names in the Pod's namespace before assuming it came from application configuration.

---

## 3. What Gets Injected, and When

The injection rules:

```text
Pod is created in namespace N
          |
          ↓
kubelet builds the container environment
          |
          ↓
eligible ClusterIP Services already present in N
are considered when enableServiceLinks is true
          |
          +---- enableServiceLinks: false
          |       |
          |       +---- skip ordinary Services in N
          |
          ↓
the kubernetes Service in the default namespace
is included as a special exception
          |
          ↓
generated Service variables are added to the
container environment before the process starts
```

Key details that matter in practice:

- **Startup-time snapshot, not a watch:** The kubelet generates Service-link variables while preparing the container. A Service created after the Pod is already running does not add variables to that existing container; recreate the Pod to get a new environment.
- **Eligible Services:** The kubelet generates these variables for Services with an allocated ClusterIP. Headless Services (`clusterIP: None`) and Services without a ClusterIP, such as `ExternalName` Services, do not produce the normal Service-link variables.
- **Name mapping:** The Service name is uppercased and hyphens are converted to underscores; for example, Service `user-management` produces `USER_MANAGEMENT_SERVICE_HOST`.
- **Multiple ports:** The base `*_SERVICE_HOST` and `*_SERVICE_PORT` variables are generated along with port-specific variables. The number of variables therefore depends on the Service's ports and protocols; seven is the example for one TCP port, not a universal count for every Service.
- **The Kubernetes API Service remains:** The `kubernetes` Service in the `default` namespace is a special exception and its environment variables are included even when `enableServiceLinks: false`. This supports in-cluster clients that use the Kubernetes API service environment variables; it is not because the kubelet itself needs those variables.
- **DNS is the recommended discovery method:** With cluster DNS available, a Service can be reached by its name and namespace, such as `logging.app-dev.svc.cluster.local`. DNS does not depend on the Pod being recreated after a Service is created.
- **There can be a startup race:** The kubelet's Service cache and Pod startup are asynchronous. A Pod can start before the kubelet has observed a newly created Service, which is another reason not to depend on Service-link variables for reliable discovery.

The default is `true` for backward compatibility with applications that expect Docker-Link-style variables. For workloads that use DNS, setting `enableServiceLinks: false` avoids injecting ordinary namespace Service variables.

---

## 4. Lab 1 - Watch the Injection Happen

### Scenario

Create a small namespace with a few ClusterIP Services. A Pod created afterward shows variables for those Services, proving that injection is automatic, namespace-scoped, and performed when the container is created.

### Step 1: Create Services and a Pod

Save as `01-services.yaml`. These are ordinary ClusterIP Services; their selectors intentionally match no Pods because Service endpoints are not required for Service-link variable generation:

```yaml
apiVersion: v1
kind: Service
metadata:
  name: logging
  namespace: app-dev
spec:
  selector:
    app: nonexistent
  ports:
    - name: http
      port: 80
      targetPort: 8080
---
apiVersion: v1
kind: Service
metadata:
  name: payments
  namespace: app-dev
spec:
  selector:
    app: nonexistent
  ports:
    - name: http
      port: 80
      targetPort: 8080
---
apiVersion: v1
kind: Service
metadata:
  name: user-management
  namespace: app-dev
spec:
  selector:
    app: nonexistent
  ports:
    - name: http
      port: 8088
      targetPort: 8080
```

Save as `01-probe-pod.yaml`:

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: probe
  namespace: app-dev
  labels:
    app: probe
spec:
  containers:
    - name: app
      image: busybox:1.36
      command: ["sh", "-c", "sleep 3600"]
```

Apply the Services first and then create the Pod:

```bash
kubectl apply -f 01-services.yaml
# This delay gives kubelet time to observe the newly created Services.
# It is a practical precaution, not a synchronization guarantee.
sleep 5
kubectl apply -f 01-probe-pod.yaml
kubectl wait --for=condition=Ready pod/probe -n app-dev --timeout=120s
kubectl exec probe -n app-dev -- printenv | grep -E '^(LOGGING|PAYMENTS|USER_MANAGEMENT)_' | sort
```

Expected variable names (the IP addresses are assigned by your cluster):

```text
LOGGING_PORT=tcp://10.96.0.x:80
LOGGING_PORT_80_TCP=tcp://10.96.0.x:80
LOGGING_PORT_80_TCP_ADDR=10.96.0.x
LOGGING_PORT_80_TCP_PORT=80
LOGGING_PORT_80_TCP_PROTO=tcp
LOGGING_SERVICE_HOST=10.96.0.x
LOGGING_SERVICE_PORT=80
PAYMENTS_...
      :
USER_MANAGEMENT_...
      :
```

The exact output can vary with the cluster IP range, Service ports, and Kubernetes version. The important point is the prefix: it is the uppercased Service name, without an extra leading `SERVICE_`.

### Step 2: The snapshot rule - new Services are not injected

Create a Service after the Pod exists:

```bash
kubectl create -f - <<'EOF'
apiVersion: v1
kind: Service
metadata:
  name: late-arrival
  namespace: app-dev
spec:
  selector:
    app: nonexistent
  ports:
    - name: http
      port: 80
      targetPort: 8080
EOF

# Give kubelet time to observe the newly created Service.
# This is a practical precaution, not a synchronization guarantee.
sleep 5

kubectl exec probe -n app-dev -- printenv | grep '^LATE_ARRIVAL_SERVICE_HOST='
# Expected: No output. The running container's environment is not updated.
```

No output is expected because the existing container's environment is not updated. Recreate the Pod so the kubelet builds a new environment:

```bash
kubectl delete pod probe -n app-dev
kubectl apply -f 01-probe-pod.yaml
kubectl wait --for=condition=Ready pod/probe -n app-dev --timeout=120s

kubectl exec probe -n app-dev -- printenv | grep '^LATE_ARRIVAL_SERVICE_HOST='
# Expected: LATE_ARRIVAL_SERVICE_HOST=<Service ClusterIP>
# The variable is present when kubelet has observed the Service before container startup.
```

Expected:

```text
LATE_ARRIVAL_SERVICE_HOST=10.96.0.x
```

**What you learned:** Service-link variables are generated from eligible Services visible when the container is created. They are not dynamically added to running containers, and the generated names are based directly on the Service names.

---

## 5. Lab 2 - Reproduce the Bloat: Dev vs Staging

### Scenario

The same Pod template can receive a small environment in `app-dev` and a much larger environment in `app-staging` because the staging namespace contains many more Services. This lab measures the growth; it does not claim that 150 Services will always cause a process-start failure.

### Step 1: Populate the staging namespace with many Services

Generate 150 ClusterIP Services to simulate a shared staging namespace:

```bash
for i in $(seq 1 150); do
  kubectl create -f - <<EOF
apiVersion: v1
kind: Service
metadata:
  name: svc-$i
  namespace: app-staging
spec:
  selector:
    app: nonexistent
  ports:
    - name: http
      port: 80
      targetPort: 8080
EOF
done

# This delay gives kubelet time to observe the newly created Services.
# It is a practical precaution, not a synchronization guarantee.
sleep 5

kubectl get services -n app-staging --no-headers | wc -l
```

Expected:

```text
150
```

The command uses `--no-headers`, so the count does not include the table header.

### Step 2: Compare the same Pod template in both namespaces

Save as `02-env-report-pods.yaml`. This file creates one Pod in each namespace:

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: env-report
  namespace: app-dev
  labels:
    app: env-report
spec:
  containers:
    - name: app
      image: busybox:1.36
      command: ["sh", "-c", "echo \"env var count: $(printenv | wc -l)\" && sleep 3600"]
---
apiVersion: v1
kind: Pod
metadata:
  name: env-report
  namespace: app-staging
  labels:
    app: env-report
spec:
  containers:
    - name: app
      image: busybox:1.36
      command: ["sh", "-c", "echo \"env var count: $(printenv | wc -l)\" && sleep 3600"]
```

Apply and wait for both Pods:

```bash
kubectl apply -f 02-env-report-pods.yaml
kubectl wait --for=condition=Ready pod/env-report -n app-dev --timeout=120s
kubectl wait --for=condition=Ready pod/env-report -n app-staging --timeout=120s
kubectl logs env-report -n app-dev
kubectl logs env-report -n app-staging
```

The staging count should be substantially higher than the dev count. Do not copy a fixed expected number: base environment variables, the Kubernetes API Service, image/runtime details, and Kubernetes versions can change the exact count.

### Step 3: Count the generated variables directly

Count one predictable variable per generated Service:

```bash
kubectl exec env-report -n app-staging -- printenv | grep -cE '^SVC_[0-9]+_SERVICE_HOST='
```

Expected: 150, provided kubelet has observed all 150 Services before the container starts.

If the count is lower, the kubelet may not have observed every Service when the Pod was created. Recreate the Pod after allowing more time for Service observation, then check again.

```bash
# Allow additional time for kubelet to observe the Services.
sleep 10

# Recreate the staging Pod so it receives a newly constructed environment.
kubectl delete pod env-report -n app-staging --wait=true
kubectl apply -f 02-env-report-pods.yaml
kubectl wait --for=condition=Ready pod/env-report -n app-staging --timeout=120s

# Recheck the generated Service host variables.
kubectl exec env-report -n app-staging -- printenv | grep -cE '^SVC_[0-9]+_SERVICE_HOST='
```

Expected: 150, provided kubelet has observed all 150 Services before the container starts. If the count is still lower, investigate kubelet Service observation rather than assuming the Service count is incorrect.

Count all variables generated for these one-port Services:

```bash
kubectl exec env-report -n app-staging -- printenv | grep -cE '^SVC_[0-9]+_'
```

For one TCP port per Service, the result should be approximately seven variables per Service. Use the actual output rather than assuming a universal total.

Compare the two namespaces:

```bash
kubectl exec env-report -n app-dev -- printenv | wc -l
kubectl exec env-report -n app-staging -- printenv | wc -l
```

### Step 4: Understand the process-execution limit correctly

Linux limits the combined argument and environment data passed to a new process. If the total exceeds the effective limit, process execution can fail with `E2BIG` (`Argument list too long`). The effective limit is not a fixed Kubernetes Service count: it depends on the node's operating system, architecture, stack limit, runtime, argument sizes, and environment-variable sizes.

A Pod may show `CrashLoopBackOff` when its container process repeatedly fails to start, but `argument list too long` is not guaranteed to appear in every Service-heavy namespace. A small demonstration with 150 one-port Services proves environment growth, not the kernel-limit failure itself.

For a real incident, inspect the Pod events and container state:

```bash
kubectl describe pod <pod-name> -n app-staging
kubectl get pod <pod-name> -n app-staging -o jsonpath='{range .status.containerStatuses[*]}{.name}{" reason="}{.state.waiting.reason}{" message="}{.state.waiting.message}{" lastExitCode="}{.lastState.terminated.exitCode}{"\n"}{end}'
kubectl logs <pod-name> -n app-staging --previous
```

If the process cannot be created, application logs may be absent because the application never started. Use node/runtime events and the container environment configuration as supporting evidence; do not diagnose from `CrashLoopBackOff` alone.

**What you learned:** A Service-heavy namespace increases the environment passed to each newly created container. The increase is measurable and can contribute to process-start failures when the effective argument/environment limit is exceeded, but the threshold must be measured rather than guessed.

---

## 6. Lab 3 - Env Name Collision and Precedence

### Scenario

A Service named `app-config` generates environment variables including `APP_CONFIG_SERVICE_HOST`, `APP_CONFIG_SERVICE_PORT`, and `APP_CONFIG_PORT`. The application also explicitly defines `APP_CONFIG_PORT` as `8443`. This creates a name collision, but Kubernetes gives the explicitly declared container `env` value precedence over the generated Service-link variable. This lab demonstrates the collision and how Kubernetes resolves it.

### Step 1: Create a Service whose generated variable will collide

Create a Service named `app-config` on port `80`:

```bash
kubectl create -f - <<'EOF'
apiVersion: v1
kind: Service
metadata:
  name: app-config
  namespace: app-staging
spec:
  selector:
    app: nonexistent
  ports:
    - name: http
      port: 80
      targetPort: 8080
EOF

# Give kubelet time to observe the newly created Service.
# This is a practical precaution, not a synchronization guarantee.
sleep 5
```

### Step 2: Create a Pod that defines the same variable name

The application intends `APP_CONFIG_PORT` to be the numeric value `8443`. However, the Service named `app-config` also generates an `APP_CONFIG_PORT` variable.

Create a Pod with an explicitly declared environment variable:

```bash
kubectl create -f - <<'EOF'
apiVersion: v1
kind: Pod
metadata:
  name: collision
  namespace: app-staging
  labels:
    app: collision
spec:
  containers:
    - name: app
      image: busybox:1.36
      command: ["sh", "-c", "echo APP_CONFIG_PORT=$APP_CONFIG_PORT && sleep 3600"]
      env:
        - name: APP_CONFIG_PORT
          value: "8443"
EOF

kubectl wait --for=condition=Ready pod/collision -n app-staging --timeout=120s
kubectl exec collision -n app-staging -- printenv APP_CONFIG_PORT

# Verify that the Service-link variable was also generated.
kubectl exec collision -n app-staging -- printenv APP_CONFIG_SERVICE_HOST
```

Expected output:

```text
8443
<app-config Service ClusterIP>
```

`APP_CONFIG_PORT=8443` confirms that the explicitly declared container environment variable takes precedence. `APP_CONFIG_SERVICE_HOST` confirms that kubelet generated the Service-link variables for the `app-config` Service.

### Step 3: Understand the realistic database example

A Service named `mysql` generates names such as `MYSQL_SERVICE_HOST`, `MYSQL_SERVICE_PORT`, and `MYSQL_PORT`. It does **not** automatically generate `MYSQL_HOST` or `DB_PORT`.

If an application explicitly declares an environment variable with the same name as a generated Service variable, the explicitly declared container `env` value takes precedence. For example, an explicitly declared `MYSQL_PORT=3306` is retained instead of being replaced by the Service-generated `MYSQL_PORT` value.

To avoid confusion and make application configuration easier to understand, prefer application-specific names such as `APP_MYSQL_HOST` and `APP_MYSQL_PORT`, or disable Service-link injection when the application uses DNS.

### Step 4: Verify where a variable was declared

Inspect the Pod's explicit environment configuration:

```bash
kubectl get pod collision -n app-staging -o jsonpath='{.spec.containers[0].env}'; echo
```

This shows only variables explicitly declared in the Pod spec. It does not list the generated Service-link variables.

Inspect the Services that can generate those variables:

```bash
kubectl get services -n app-staging
kubectl exec collision -n app-staging -- printenv | grep -E '^(APP_CONFIG|MYSQL|DB)_'
```

**What you learned:** Service-link variable names are derived from Service names. A name collision can occur, but an explicitly declared container `env` variable takes precedence over a generated Service-link variable with the same name. Use clear application-specific environment variable names and prefer DNS or `enableServiceLinks: false` when legacy Service-link variables are not required.

---

## 7. Lab 4 - Fix With enableServiceLinks: false

### Scenario

Disable ordinary Service-link injection for a Pod in the same crowded staging namespace. The Pod should retain the special Kubernetes API Service variables, lose the ordinary `app-staging` Service variables, and continue to resolve Services through DNS.

### Step 1: Deploy with Service links disabled

Save as `03-env-report-no-links.yaml`. The field belongs under the Pod's `spec`, at the same level as `containers`. In a Deployment, it belongs under `spec.template.spec`:

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: env-report-clean
  namespace: app-staging
  labels:
    app: env-report-clean
spec:
  enableServiceLinks: false
  containers:
    - name: app
      image: busybox:1.36
      command: ["sh", "-c", "echo \"env var count: $(printenv | wc -l)\" && sleep 3600"]
```

Apply and wait for the Pod:

```bash
kubectl apply -f 03-env-report-no-links.yaml
kubectl wait --for=condition=Ready pod/env-report-clean -n app-staging --timeout=120s
kubectl logs env-report-clean -n app-staging
kubectl logs env-report -n app-staging
```

The clean Pod's environment count should be much smaller than the original staging Pod. Exact counts vary, so compare the actual output rather than relying on a fixed number.

### Step 2: Verify which variables remain

```bash
kubectl exec env-report-clean -n app-staging -- printenv | sort
```

The output should contain the normal container environment and the special `KUBERNETES_*` variables for the Kubernetes API Service. It should not contain variables generated from the 150 ordinary `svc-*` Services.

Verify that no generated variables from the test Services remain:

```bash
kubectl exec env-report-clean -n app-staging -- printenv | grep -E '^SVC_[0-9]+_' || echo "No ordinary svc-* Service links found"
```

Expected:

```text
No ordinary svc-* Service links found
```

Verify the Pod setting:

```bash
kubectl get pod env-report-clean -n app-staging -o jsonpath='{.spec.enableServiceLinks}'; echo
```

Expected:

```text
false
```

### Step 3: Confirm DNS discovery still works

Disabling Service links does not disable Service networking or DNS. Prove DNS resolution by querying one of the Services:

```bash
kubectl run dns-check -n app-staging --rm -i --restart=Never --image=busybox:1.36 -- nslookup svc-1.app-staging.svc.cluster.local
```

Expected output includes the queried DNS name and the Service's ClusterIP. The exact IP depends on the cluster's Service CIDR.

**What you learned:** `enableServiceLinks: false` disables ordinary same-namespace Service-link environment variables but preserves the special Kubernetes API Service variables. Service networking and DNS continue to work. This is a per-Pod setting, so apply it to each workload Pod template that does not require legacy Service-link variables.

### Step 4: Apply the setting to a Deployment

For a Deployment named `my-app` in `app-staging`, set the field in its Pod template:

```bash
kubectl patch deployment my-app -n app-staging --type=merge -p '{"spec":{"template":{"spec":{"enableServiceLinks":false}}}}'
kubectl rollout status deployment my-app -n app-staging
kubectl get deployment my-app -n app-staging -o jsonpath='{.spec.template.spec.enableServiceLinks}'; echo
```

The Pod-template change triggers a Deployment rollout. Confirm the new Pods are Ready and that the application uses DNS successfully before considering the rollout complete.

---

## 8. General Service-Link Troubleshooting Workflow

```text
Container fails to start, or an environment value looks wrong
                         |
                         ↓
              kubectl describe pod
                         |
            +------------+-------------+
            |                          |
            ↓                          ↓
 Process-start / E2BIG issue      App reads unexpected value
            |                          |
            ↓                          ↓
 Inspect container state,        Inspect actual environment:
 events, and runtime message     kubectl exec <pod> -- printenv
            |                          |
            ↓                          ↓
 Count environment variables    Does the variable match a
 and inspect generated names    Service-link naming pattern?
            |                          |
            +------------+-------------+
                         |
                         ↓
        Check Services in the Pod's namespace
        and inspect spec.enableServiceLinks
                         |
                         ↓
        If legacy links are not required:
        set enableServiceLinks: false
        in the Pod template and roll out
                         |
                         ↓
        Verify ordinary Service-link variables
        are absent and DNS still resolves
```

Decision notes:

- **Legacy applications that require `*_SERVICE_HOST` variables:** Keep `enableServiceLinks: true` only for those workloads while planning a migration to DNS. Remember that these variables are created at container startup and are not updated dynamically.
- **`KUBERNETES_*` variables remain after the fix:** This is expected; the Kubernetes API Service in the `default` namespace is a special exception.
- **Crowded shared namespaces:** `enableServiceLinks: false` is configured per Pod, so application teams can opt their own workloads out without changing namespace-wide Service objects.
- **A large environment does not prove `E2BIG`:** Measure the actual environment and inspect the runtime error. Do not assume a particular Service count always causes the failure.
- **A variable appears in `printenv` but not in the Pod manifest:** Check the Service names in the Pod's namespace and check `envFrom`, ConfigMaps, Secrets, image defaults, and the application entrypoint before attributing the value to Service links.

---

## 9. Cleanup

Delete the lab namespaces and all resources inside them:

```bash
kubectl delete namespace app-staging
kubectl delete namespace app-dev
```

Delete the kind cluster when you no longer need it:

```bash
kind delete cluster --name service-links-lab
kind get clusters
```
