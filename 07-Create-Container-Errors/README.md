# K8s Troubleshooting: Create Container Errors

## Table of Contents

- [1. Understand Create Container Errors](#1-understand-create-container-errors)
- [2. Prepare Your Local kind Environment](#2-prepare-your-local-kind-environment)
- [3. The Container Creation Lifecycle](#3-the-container-creation-lifecycle)
- [4. Lab 1 - Missing Secret: CreateContainerConfigError](#4-lab-1---missing-secret-createcontainerconfigerror)
- [5. Lab 2 - No Entrypoint: CreateContainerError](#5-lab-2---no-entrypoint-createcontainererror)
- [6. Lab 3 - Invalid Command: RunContainerError](#6-lab-3---invalid-command-runcontainererror)
- [7. General Container Error Troubleshooting Workflow](#7-general-container-error-troubleshooting-workflow)
- [8. Common Exit Codes and Events](#8-common-exit-codes-and-events)
- [9. Cleanup](#9-cleanup)

---

## 1. Understand Create Container Errors

After the image becomes available on the node, the kubelet still has work to do before your process runs: build the container configuration, create the container through the runtime, and start its process.

| Pod status | Stage that failed | Typical cause |
|---|---|---|
| `CreateContainerConfigError` | Container configuration | A referenced Secret, ConfigMap, or other config source does not exist |
| `CreateContainerError` | Container creation | The container runtime cannot build the container, e.g. the image has no command and the Pod defines none |
| `RunContainerError` / `CrashLoopBackOff` | Container start | The process fails to start, e.g. the command does not exist in the image |

**Important:** These errors generally occur after the image availability stage has succeeded. The image may have been pulled from a registry or already exist in the node's local image cache.

Do not confuse them with `ImagePullBackOff` (registry, image name, tag, or credential problem). Check the Events section of `kubectl describe pod` to understand whether the image was pulled, already available, or encountered a pull failure.

**Important:** The `STATUS` column in `kubectl get pods` may display container waiting reasons such as `CreateContainerConfigError`, `CreateContainerError`, or `CrashLoopBackOff`.

These are not Pod phases. The actual Pod phase is available through `.status.phase`.

For example, a Pod can have phase `Running` while its container is in `CrashLoopBackOff`. Always distinguish the displayed container status from the actual Pod phase.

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
kind create cluster --name container-errors-lab
kind get clusters
kubectl cluster-info --context kind-container-errors-lab
kubectl get nodes -o wide
```

Create a dedicated namespace:

```bash
kubectl create namespace container-errors-lab
kubectl config set-context --current --namespace=container-errors-lab
kubectl get namespace container-errors-lab
```

All manifests below explicitly use `container-errors-lab`, so they work even if your current namespace changes.

### Build the custom no-entrypoint image (Lab 2)

Lab 2 needs an image that defines **no** `ENTRYPOINT` and **no** `CMD`. 

Create a directory `no-entrypoint/` with a `Dockerfile`:

```dockerfile
FROM debian:bookworm-slim
ENTRYPOINT []
CMD []
# Intentionally no ENTRYPOINT and no CMD
```

Build and load it into the kind cluster:

```bash
docker build -t container-errors-lab/no-entrypoint:v1 no-entrypoint/
kind load docker-image container-errors-lab/no-entrypoint:v1 --name container-errors-lab
```

Because the image is loaded into the cluster's containerd cache, no registry is needed.

### Useful troubleshooting commands

```bash
# --- Pod status and error states ---
kubectl get pods -n container-errors-lab -o wide
kubectl get pods -n container-errors-lab -w

# --- Diagnose (most important) ---
kubectl describe pod <pod-name> -n container-errors-lab
# State: Waiting / Reason → which stage failed
# Events → the exact error message
# Last State: Terminated → for CrashLoopBackOff, the real failure

# --- Events sorted by time ---
kubectl get events -n container-errors-lab --sort-by=.metadata.creationTimestamp

# --- Current container logs (if the process started) ---
kubectl logs <pod-name> -n container-errors-lab

# --- Previous container instance logs (after a restart) ---
kubectl logs <pod-name> -n container-errors-lab --previous

# --- Verify referenced config exists ---
kubectl get secrets -n container-errors-lab
kubectl get configmaps -n container-errors-lab
kubectl describe secret <name> -n container-errors-lab

# --- Create a missing Secret ---
kubectl create secret generic demo-a-secret -n container-errors-lab \
  --from-literal=some_key=supersecretvalue

# --- Inspect an image's default command ---
docker inspect <image> --format 'Entrypoint: {{.Config.Entrypoint}} | Cmd: {{.Config.Cmd}}'

# --- Load a local image into kind ---
kind load docker-image <image> --name container-errors-lab

# --- Pod env var sources at a glance ---
kubectl get pod <pod-name> -n container-errors-lab \
  -o jsonpath='{.spec.containers[*].env}'
```

**Key habit:** For `CreateContainerConfigError`, `CreateContainerError`, and `RunContainerError`, always run `kubectl describe pod` and read two places: the `State: Waiting / Reason: ...` block for the failure stage, and the Events section for the exact error message. `kubectl logs` may be unavailable when the process never starts. However, when a process starts and then crashes, inspect its current or previous container logs using `kubectl logs --previous`.

---

## 3. The Container Creation Lifecycle

The kubelet turns a Pod into a running process in four stages. Knowing which stage failed is half the diagnosis:

```
1. Image Pulling          → registry → node
      Failure: ImagePullBackOff / ErrImagePull
2. Container Configuration → env vars, volumes, security context, ports
      Failure: CreateContainerConfigError
3. Container Creation      → runtime builds filesystem + namespaces
      Failure: CreateContainerError
4. Container Start         → the process executes its command
      Failure: RunContainerError (often surfaces as CrashLoopBackOff)
```

What happens at each stage:

| Stage | Who does it | What it needs to succeed |
|---|---|---|
| 1. Image Pulling | kubelet | Reachable registry and valid credentials |
| 2. Container Configuration | kubelet | Every referenced Secret, ConfigMap, and field resolvable |
| 3. Container Creation | container runtime (containerd) | A runnable container spec: valid filesystem root and a command to execute |
| 4. Container Start | container runtime | The command must exist inside the image and be executable |

Where the errors from this guide fit:

- **Stage 2** fails when `env.valueFrom` references a Secret or ConfigMap that does not exist, or an `optional: false` reference cannot be resolved. Status: `CreateContainerConfigError`.
- **Stage 3** fails when the runtime cannot generate a container spec - for example, when neither the image nor the Pod defines a command, or when the container runtime encounters another container-creation error. Status: `CreateContainerError`, event: `failed to generate spec: no command specified`.
- **Stage 4** fails when the command is set but does not exist in the image. Status: `RunContainerError` on first start, then `CrashLoopBackOff` as the kubelet retries.

> The kubelet periodically retries container operations. If a missing Secret or ConfigMap is created, the existing Pod can recover without being deleted.
>
> If you update a Deployment's Pod template (for example, correcting its container command), the Deployment controller creates a new ReplicaSet and replacement Pods.

---

## 4. Lab 1 - Missing Secret: CreateContainerConfigError

### Scenario

A Pod sets an environment variable from a Secret that does not exist. The image pulls fine, but the kubelet cannot build the container configuration, and the Pod sits in `CreateContainerConfigError`.

### Step 1: Create the faulty Pod

Save as `01-config-error-pod.yaml`:

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: demo-a
  namespace: container-errors-lab
  labels:
    app: demo-a
spec:
  containers:
    - name: example-container
      image: nginx:alpine
      env:
        - name: KEY_A
          valueFrom:
            secretKeyRef:
              name: demo-a-secret
              key: some_key
```

Apply and inspect:

```bash
kubectl apply -f 01-config-error-pod.yaml
kubectl get pod demo-a -n container-errors-lab
kubectl describe pod demo-a -n container-errors-lab
```

The Pod status is `CreateContainerConfigError`. The container block in describe shows:

```text
State:          Waiting
  Reason:       CreateContainerConfigError
Ready:          False
Environment:
  KEY_A:  <set to the key 'some_key' in secret 'demo-a-secret'>  Optional: false
```

The Events section shows the exact cause:

```text
Normal  Pulled   ...  Successfully pulled image "nginx:alpine" ...
Warning Failed   ...  Error: secret "demo-a-secret" not found
```

Note the sequence: `Pulled` succeeded, then the config stage failed. The image is not the problem.

### Step 2: Verify the Secret is missing

```bash
kubectl get secrets -n container-errors-lab
```

Only the default service-account token (if any) is listed - `demo-a-secret` does not exist.

### Step 3: Fix by creating the Secret

Save as `01-demo-secret.yaml`:

```yaml
apiVersion: v1
kind: Secret
metadata:
  name: demo-a-secret
  namespace: container-errors-lab
type: Opaque
stringData:
  some_key: supersecretvalue
```

```bash
kubectl apply -f 01-demo-secret.yaml
kubectl get secrets -n container-errors-lab
```

### Step 4: Verify the Pod recovers

The kubelet retries automatically - no restart needed:

```bash
kubectl get pod demo-a -n container-errors-lab -w
```

Expected: the Pod transitions from `CreateContainerConfigError` to `Running` and `1/1` Ready within a retry cycle or two.

**What you learned:** `CreateContainerConfigError` means the image is fine but the kubelet cannot resolve the Pod's configuration - almost always a missing Secret or ConfigMap referenced with `optional: false`. The Events section names the exact missing object: `Error: secret "demo-a-secret" not found`. Fix by creating the referenced object; the kubelet retries and recovers the existing Pod automatically.

---

## 5. Lab 2 - No Entrypoint: CreateContainerError

### Scenario

The image `container-errors-lab/no-entrypoint:v1` (built in Section 2) defines no `ENTRYPOINT` and no `CMD`. The Pod also defines no `command`. The image pulls fine, but the runtime cannot generate a container spec and Pod creation fails at the container creation stage.

### Step 1: Create the faulty Pod

Save as `02-no-entrypoint-pod.yaml`:

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: demo-b
  namespace: container-errors-lab
  labels:
    app: demo-b
spec:
  containers:
    - name: example-container
      image: container-errors-lab/no-entrypoint:v1
      imagePullPolicy: IfNotPresent
```

Apply and inspect:

```bash
kubectl apply -f 02-no-entrypoint-pod.yaml
kubectl get pod demo-b -n container-errors-lab
kubectl describe pod demo-b -n container-errors-lab
```

The Pod status is `CreateContainerError`. The Events section shows:

```text
Normal  Scheduled  ...  Successfully assigned container-errors-lab/demo-b to ...
Normal  Pulled     ...  Successfully pulled image "container-errors-lab/no-entrypoint:v1" ...
Warning Failed     ...  Error: failed to generate container "<CONTAINER-ID>" spec: failed to apply OCI options: no command specified
```

`failed to generate container spec: no command specified` is the signature of this failure: the runtime has nothing to execute.

### Step 2: Confirm the image has no default command

```bash
docker inspect container-errors-lab/no-entrypoint:v1 \
  --format 'Entrypoint: {{.Config.Entrypoint}} | Cmd: {{.Config.Cmd}}'
```

```text
Entrypoint: [] | Cmd: []
```

Both empty - the image and the Pod leave nothing to run.

### Step 3: Fix by providing a command

Save as `02-no-entrypoint-fixed.yaml`:

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: demo-b
  namespace: container-errors-lab
  labels:
    app: demo-b
spec:
  containers:
    - name: example-container
      image: container-errors-lab/no-entrypoint:v1
      imagePullPolicy: IfNotPresent
      command: ["sleep", "3600"]
```

Recreate and verify:

```bash
kubectl delete pod demo-b -n container-errors-lab
kubectl apply -f 02-no-entrypoint-fixed.yaml
kubectl get pod demo-b -n container-errors-lab -w
```

Expected: `Running` and `1/1` Ready.

**What you learned:** `CreateContainerError` with `failed to generate spec: no command specified` means neither the image's `ENTRYPOINT`/`CMD` nor the Pod's `command` provides anything to execute. Fix by setting a valid `command` in the Pod (or, better, by building the image with a proper `ENTRYPOINT`). This error is a container creation problem - it happens before any process starts, so logs are empty.

---

## 6. Lab 3 - Invalid Command: RunContainerError

### Scenario

The container is now created successfully, but its command does not exist in the image. The first start fails with `RunContainerError`, and the kubelet's retries surface as `CrashLoopBackOff`. This is the start-stage failure - one step further along than Lab 2.

### Step 1: Create the faulty Pod

Save as `03-invalid-command-pod.yaml`:

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: demo-c
  namespace: container-errors-lab
  labels:
    app: demo-c
spec:
  containers:
    - name: example-container
      image: container-errors-lab/no-entrypoint:v1
      imagePullPolicy: IfNotPresent
      command: ["jibberish"]
```

Apply and inspect:

```bash
kubectl apply -f 03-invalid-command-pod.yaml
kubectl get pod demo-c -n container-errors-lab -w
```

The Pod starts, fails, restarts, and settles into `CrashLoopBackOff` with a growing RESTARTS count.

### Step 2: Investigate the Pod

```bash
kubectl describe pod demo-c -n container-errors-lab
```

The container status shows the last failure in detail:

```text
Command:       jibberish
State:         Waiting
  Reason:      CrashLoopBackOff
Last State:    Terminated
  Reason:      StartError
  Message:     ... exec: "jibberish": executable file not found in $PATH ...
  Exit Code:   128
Restart Count: 2
```

Key details:

- `Reason: StartError` with `exec: "jibberish": executable file not found in $PATH` identifies the actual problem: the command does not exist in the image.
- `Exit Code: 128` is the value reported in this particular runtime example. Do not treat it as a universal meaning for command execution failures. Always prioritize the `Last State` message and Events.

```bash
kubectl logs demo-c -n container-errors-lab
```

Logs are still empty: the process never ran, so there is nothing to log. This is how you distinguish a start error from an application crash - A process that starts and then crashes may produce application logs and an application-defined exit code. A command execution failure, such as the missing `jibberish` executable in this lab, occurs before the application process starts and generally produces no application logs.

### Step 3: Fix by using a valid command

Save as `03-invalid-command-fixed.yaml`:

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: demo-c
  namespace: container-errors-lab
  labels:
    app: demo-c
spec:
  containers:
    - name: example-container
      image: container-errors-lab/no-entrypoint:v1
      imagePullPolicy: IfNotPresent
      command: ["sleep", "3600"]
```

Recreate and verify:

```bash
kubectl delete pod demo-c -n container-errors-lab
kubectl apply -f 03-invalid-command-fixed.yaml
kubectl get pod demo-c -n container-errors-lab -w
```

Expected: `Running` and `1/1` Ready, restarts staying at 0.

**What you learned:** `RunContainerError` (which may later surface as `CrashLoopBackOff` with `Reason: StartError`) means the container runtime could not successfully start the requested process. In this lab, the message `executable file not found in $PATH` identifies the missing command. Exit code 128 is specific to this runtime example, not a universal error code. Fix by correcting the `command`.

Remember: `CrashLoopBackOff` is a symptom, not a cause - always read the `Last State` block to find the real error.

---

## 7. General Container Error Troubleshooting Workflow

```text
          Pod not Running / Ready
                   |
                   ↓
          kubectl describe pod
      Check State: Waiting / Reason
          and the Events section
                   |
       +-----------+-------------------+
       |           |                   |
       ↓           ↓                   ↓
CreateContainer    CreateContainer   RunContainerError /
ConfigError        Error             CrashLoopBackOff
       |           |                   |
       ↓           ↓                   ↓
Check Events     Check Events        Inspect Last State,
       |         for runtime         Reason and Events
       |         error                 |
       ↓           ↓                   ↓
Missing Secret/  "no command         Identify the actual
ConfigMap?       specified"          start failure
       |           |                   |
       ↓           ↓             +-----+---------------+
kubectl get      Check image     |                     |
secrets/         ENTRYPOINT/     ↓                     ↓
configmaps       CMD           Invalid command     Application
       |           |           or executable       starts, then
       ↓           ↓           missing             crashes
Create the       Add a valid     |                     |
missing          command or      ↓                     ↓
object           fix image     Correct the         Inspect logs
       |         ENTRYPOINT    command or          using kubectl
       |           |           image config        logs --previous
       |           |                                  
       +-----------+-------------+---------------------+
                                 |
                                 ↓
                       Apply the required fix
                                 |
                                 ↓
                        kubectl get pods -w
                                 |
                                 ↓
                      Verify Running and Ready
                         (e.g. 1/1 Ready)
```

**Important:**

- `CreateContainerConfigError`: Check for missing Secrets, ConfigMaps, or other configuration dependencies.
- `CreateContainerError`: Inspect Events for container creation failures, such as a missing command.
- `RunContainerError` / `CrashLoopBackOff`: Inspect `Last State`, Events, and previous logs to identify why the process could not start or repeatedly exited.

**Remember:** `CrashLoopBackOff` is a symptom, not a root cause. It does not always mean the command is missing. An application can also start successfully and then crash repeatedly.

The three states in one line each:

| Status | One-liner | First fix to try |
|---|---|---|
| `CreateContainerConfigError` | Config references something that does not exist | Create the missing Secret/ConfigMap |
| `CreateContainerError` | Runtime cannot build the container (no command to run) | Set `command` or fix the image `ENTRYPOINT` |
| `CrashLoopBackOff` + `StartError` | Command set but not executable in the image | Fix the `command` path |

**Note:** `RunContainerError` may appear during the initial container start failure. After repeated unsuccessful attempts, the displayed waiting reason may become `CrashLoopBackOff`. Inspect `Last State` and Events to identify the original failure.

---

## 8. Common Exit Codes and Events

### Exit Codes

**Important:** Exit codes are not universal Kubernetes error codes. Their meaning depends on the process, shell, runtime, and how the container was terminated.

| Exit code | Common convention | Important detail |
|---|---|---|
| `0` | Successful termination | Process exited normally |
| `1` | General application error | Meaning depends on the application |
| `125` | Docker CLI error | Commonly indicates a Docker command/runtime invocation error |
| `126` | Command cannot be executed | Shell found the command but could not execute it |
| `127` | Command not found | Common shell convention when an executable cannot be found |
| `137` | `SIGKILL` (128 + 9) | Could be OOM termination or another forced kill |
| `143` | `SIGTERM` (128 + 15) | Process terminated after receiving SIGTERM |

**Remember:** Do not diagnose a Kubernetes container failure using only its exit code. Check `Last State`, `Reason`, Events, and application logs where available.

### Where each error appears in describe

| Error | Pod status | `State` block | Events / Last State message |
|---|---|---|---|
| Missing Secret | `CreateContainerConfigError` | `Waiting: CreateContainerConfigError` | `Error: secret "<name>" not found` |
| Missing ConfigMap | `CreateContainerConfigError` | `Waiting: CreateContainerConfigError` | `Error: configmap "<name>" not found` |
| No command anywhere | `CreateContainerError` | `Waiting: CreateContainerError` | `Error: failed to generate spec: no command specified` |
| Command not in image | `CrashLoopBackOff` | `Waiting: CrashLoopBackOff` + `Last State: Terminated / StartError` | `exec: "<cmd>": executable file not found in $PATH` (Exit code 128 in this lab's runtime example) |

### The four lifecycle stages at a glance

| Stage | Failure status | Fix at |
|---|---|---|
| 1. Image pulling | `ImagePullBackOff` / `ErrImagePull` | Registry, image name, tag, pull secrets |
| 2. Container configuration | `CreateContainerConfigError` | Create the referenced Secret/ConfigMap |
| 3. Container creation | `CreateContainerError` | Provide a `command` or image `ENTRYPOINT` |
| 4. Container start | `RunContainerError` → possibly `CrashLoopBackOff` | Investigate the start error and correct the command or other underlying cause |

---

## 9. Cleanup

Delete the namespace and all resources inside it:

```bash
kubectl delete namespace container-errors-lab
```

Delete the kind cluster when you no longer need it:

```bash
kind delete cluster --name container-errors-lab
kind get clusters
```
