# K8s Troubleshooting: Image Pull Errors

## Table of Contents

- [1. Understand Image Pull Errors](#1-understand-image-pull-errors)
- [2. Prepare Your Local kind Environment](#2-prepare-your-local-kind-environment)
- [3. Lab 1 - Incorrect Image Name / Typo](#3-lab-1---incorrect-image-name--typo)
- [4. Lab 2 - Private Registry Authentication (Image Pull Secret)](#4-lab-2---private-registry-authentication-image-pull-secret)
- [5. Lab 3 - Incorrect Image Tag](#5-lab-3---incorrect-image-tag)
- [6. Lab 4 - Registry DNS Resolution Failure](#6-lab-4---registry-dns-resolution-failure)
- [7. General Image Pull Troubleshooting Workflow](#7-general-image-pull-troubleshooting-workflow)
- [8. Image Pull Configuration and Management](#8-image-pull-configuration-and-management)
- [9. Cleanup](#9-cleanup)

---

## 1. Understand Image Pull Errors

When Kubernetes schedules a Pod, the kubelet asks the container runtime on the node to pull the image. If the pull fails, the container cannot start. Kubernetes retries after a delay that increases between attempts; this is called **exponential backoff**.

| Status | Meaning |
|---|---|
| `ErrImagePull` | The latest image-pull attempt failed. |
| `ImagePullBackOff` | Kubernetes is waiting before retrying the failed image pull. |

Common causes:

| Cause | Example |
|---|---|
| Image name typo | `ngnix` instead of `nginx` |
| Missing/invalid registry credentials | Registry responds with `401 Unauthorized` |
| Invalid image tag | Requested tag does not exist |
| Registry DNS/network issue | Node cannot resolve or reach the registry |

**Important:** `ImagePullBackOff` is the retry state, not the root cause. Inspect Pod events to find the actual error.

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

```bash
kind create cluster --name image-pull-lab
kind get clusters
kubectl cluster-info --context kind-image-pull-lab
kubectl get nodes -o wide
```

Create a dedicated namespace:

```bash
kubectl create namespace image-pull-lab
kubectl config set-context --current --namespace=image-pull-lab
kubectl get namespace image-pull-lab
```

All manifests below explicitly use `image-pull-lab`, so they work even if your current namespace changes.

### Useful troubleshooting commands

```bash
# List Pods
kubectl get pods -n image-pull-lab -o wide

# Inspect Pod details and events
kubectl describe pod <pod-name> -n image-pull-lab

# Recent events
kubectl get events -n image-pull-lab --sort-by=.metadata.creationTimestamp

# Watch Pod status
kubectl get pods -n image-pull-lab -w

# Show configured image
kubectl get pod <pod-name> -n image-pull-lab \
  -o jsonpath='{.spec.containers[*].image}'

# Image pull Secrets referenced by the Pod
kubectl get pod <pod-name> -n image-pull-lab \
  -o jsonpath='{.spec.imagePullSecrets[*].name}'

```

**Habit:** Start with `kubectl get pods`, then run `kubectl describe pod` and read the **Events** section.

---

## 3. Lab 1 - Incorrect Image Name / Typo

### Scenario

The Pod references `ngnix:alpine`, but the correct image name is `nginx`.

### Step 1: Create the faulty Pod

Save as `01-image-name-typo.yaml`:

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: nginx-typo
  namespace: image-pull-lab
  labels:
    app: nginx-typo
spec:
  containers:
    - name: nginx
      image: ngnix:alpine
      imagePullPolicy: IfNotPresent
```

Apply and inspect:

```bash
kubectl apply -f 01-image-name-typo.yaml
kubectl get pods -n image-pull-lab
kubectl describe pod nginx-typo -n image-pull-lab
```

> In Events, look for a message indicating that the repository or image cannot be found. Exact wording varies by runtime and registry.

### Step 2: Fix the image name

Save as `01-image-name-fixed.yaml`:

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: nginx-typo
  namespace: image-pull-lab
  labels:
    app: nginx-typo
spec:
  containers:
    - name: nginx
      image: nginx:alpine
      imagePullPolicy: IfNotPresent
```

You can update the image on this Pod with:

```bash
kubectl set image pod/nginx-typo nginx=nginx:alpine -n image-pull-lab
```

Or recreate it from the corrected manifest:

```bash
kubectl delete pod nginx-typo -n image-pull-lab
kubectl apply -f 01-image-name-fixed.yaml
```

Verify:

```bash
kubectl get pod nginx-typo -n image-pull-lab -w
```

Expected: `Running` and `1/1` Ready.

**What you learned:** Verify the registry, repository, and image name. A spelling mistake can prevent the node from finding the image.

---

## 4. Lab 2 - Private Registry Authentication (Image Pull Secret)

### Scenario

The application image is in a private registry such as GitHub Container Registry (GHCR). The registry requires authentication, but the Pod has no valid credentials.

A common event message is:

```text
401 Unauthorized
failed to authorize
failed to fetch anonymous token
```

You need:
- A private image that you are authorized to pull.
- Your registry username.
- An access token/password with permission to pull that image.

For GHCR, the token commonly needs package read permission (`read:packages`). Use your own image in place of:

```text
ghcr.io/YOUR_GITHUB_USERNAME/YOUR_PRIVATE_IMAGE:YOUR_TAG
```

Never commit registry credentials to Git or store real tokens in your notes.

### Step 1: Create the registry Secret

Create it in the same namespace as the Pod:

```bash
kubectl create secret docker-registry ghcr-secret \
  --namespace=image-pull-lab \
  --docker-server=ghcr.io \
  --docker-username=YOUR_GITHUB_USERNAME \
  --docker-password='YOUR_GHCR_TOKEN' \
  --docker-email='YOUR_EMAIL'
```

Replace the placeholders before running. Avoid leaving a real token in shell history; use a safer interactive or environment-variable-based approach where possible.

Check the Secret:

```bash
kubectl get secret ghcr-secret -n image-pull-lab
kubectl describe secret ghcr-secret -n image-pull-lab
```

Expected Secret type:

```text
kubernetes.io/dockerconfigjson
```

### Step 2: Demonstrate the failure without the Secret (optional)

Save as `02-private-image-no-secret.yaml`:

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: private-app
  namespace: image-pull-lab
spec:
  containers:
    - name: app
      image: ghcr.io/YOUR_GITHUB_USERNAME/YOUR_PRIVATE_IMAGE:YOUR_TAG
      imagePullPolicy: IfNotPresent
```

Apply and inspect:

```bash
kubectl apply -f 02-private-image-no-secret.yaml
kubectl describe pod private-app -n image-pull-lab
```

**Note:** This failure is expected only when the image is private and the node does not already have valid registry credentials available through another authentication mechanism.

### Step 3: Add `imagePullSecrets`

Save as `02-private-image-with-secret.yaml`:

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: private-app
  namespace: image-pull-lab
spec:
  imagePullSecrets:
    - name: ghcr-secret
  containers:
    - name: app
      image: ghcr.io/YOUR_GITHUB_USERNAME/YOUR_PRIVATE_IMAGE:YOUR_TAG
      imagePullPolicy: IfNotPresent
```

### Step 4: Recreate the Pod

The `imagePullSecrets` field is part of the Pod specification. For a standalone Pod, recreate it with the updated manifest:

```bash
kubectl delete pod private-app -n image-pull-lab --ignore-not-found
kubectl apply -f 02-private-image-with-secret.yaml
```

Verify:

```bash
kubectl get pod private-app -n image-pull-lab -w
kubectl describe pod private-app -n image-pull-lab
```

Expected: the image pulls and the Pod becomes `Running`, provided the image reference and credentials are valid.

### Alternative: Attach the Secret to a ServiceAccount

For multiple Pods in the namespace, you can configure a ServiceAccount to use the image pull Secret.

Save as `registry-reader-serviceaccount.yaml`:

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: registry-reader
  namespace: image-pull-lab
imagePullSecrets:
  - name: ghcr-secret
```

Apply it:

```bash
kubectl apply -f registry-reader-serviceaccount.yaml
```

Then set this in the Pod:

```yaml
spec:
  serviceAccountName: registry-reader
  containers:
    - name: app
      image: ghcr.io/YOUR_GITHUB_USERNAME/YOUR_PRIVATE_IMAGE:YOUR_TAG
```

The Secret and ServiceAccount must be in the same namespace as the Pod.

**What you learned:** Private registry authentication uses a registry Secret referenced by `spec.imagePullSecrets` or a ServiceAccount.

---

## 5. Lab 3 - Incorrect Image Tag

### Scenario

The repository exists, but the requested tag does not.

```yaml
image: nginx:this-tag-does-not-exist
```

The registry may return messages such as `manifest unknown` or `not found`.

### Step 1: Create the faulty Pod

Save as `03-invalid-tag.yaml`:

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: invalid-tag
  namespace: image-pull-lab
spec:
  containers:
    - name: nginx
      image: nginx:this-tag-does-not-exist
      imagePullPolicy: IfNotPresent
```

Apply and inspect:

```bash
kubectl apply -f 03-invalid-tag.yaml
kubectl get pods -n image-pull-lab
kubectl describe pod invalid-tag -n image-pull-lab
```

### Step 2: Correct the tag

Save as `03-valid-tag.yaml`:

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: invalid-tag
  namespace: image-pull-lab
spec:
  containers:
    - name: nginx
      image: nginx:alpine
      imagePullPolicy: IfNotPresent
```

Recreate and verify:

```bash
kubectl delete pod invalid-tag -n image-pull-lab
kubectl apply -f 03-valid-tag.yaml
kubectl get pod invalid-tag -n image-pull-lab -w
```

**What you learned:** A valid repository with a non-existent tag still causes an image pull failure. Verify the tag in the registry.

---

## 6. Lab 4 - Registry DNS Resolution Failure

### Scenario

The node/container runtime cannot resolve the registry hostname.

An event may contain:

```text
failed to resolve reference
lookup registry.example: no such host
```

This is different from an invalid image name or tag. The node cannot resolve the registry hostname to an IP address.

### Step 1: Create a Pod with an invalid registry hostname

The `.invalid` domain is reserved for invalid names, so it is useful for an intentional failure exercise.

Save as `04-registry-dns-failure.yaml`:

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: registry-dns-failure
  namespace: image-pull-lab
spec:
  containers:
    - name: app
      image: no-such-registry.invalid:5000/team/app:v1
      imagePullPolicy: Always
```

Apply and inspect:

```bash
kubectl apply -f 04-registry-dns-failure.yaml
kubectl get pod registry-dns-failure -n image-pull-lab
kubectl describe pod registry-dns-failure -n image-pull-lab
```

Look for a DNS lookup failure in Events.

### Step 2: Understand where to troubleshoot

Image pulls are performed by the container runtime on the Kubernetes node, not by the application container inside the Pod.

With kind, Kubernetes nodes run as Docker containers. Investigate registry DNS and connectivity from the kind node:

```bash
# Find the kind node container
docker ps --filter "name=image-pull-lab"

# Open a shell in the control-plane node
docker exec -it image-pull-lab-control-plane bash
```

Inside the node:

```bash
cat /etc/resolv.conf
# Invalid registry hostname (Ours)
getent hosts no-such-registry.invalid

# Valid registry hostname
getent hosts registry-1.docker.io
```

If `getent` is unavailable, use an available tool such as `nslookup` or `dig`, if installed.

Exit:

```bash
exit
```

### Step 3: Correct the registry reference

For this lab, use a valid image reference such as `nginx:alpine`.

Save as `04-registry-dns-fixed.yaml`:

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: registry-dns-failure
  namespace: image-pull-lab
spec:
  containers:
    - name: app
      image: nginx:alpine
      imagePullPolicy: IfNotPresent
```

Recreate and verify:

```bash
kubectl delete pod registry-dns-failure -n image-pull-lab
kubectl apply -f 04-registry-dns-fixed.yaml
kubectl get pod registry-dns-failure -n image-pull-lab -w
```

**In a real environment:** If the registry hostname is correct but DNS fails, check node DNS configuration, node egress/firewall rules, proxy configuration, and registry/network availability. Work with the cluster or networking administrator when required. A successful DNS lookup from your laptop does not prove that the Kubernetes node can resolve the same hostname.

---

## 7. General Image Pull Troubleshooting Workflow

```bash
                 Pod is not starting
                         |
                         ↓
                 kubectl get pods
                         |
                         ↓
             kubectl describe pod <pod>
                         |
                         ↓
             Read the Events section
                         |
                         ↓
              Identify the actual error
                         |
          +--------------+---------------+
          |              |               |
          ↓              ↓               ↓
  Image/repository   401 / denied    DNS / network
     not found       unauthorized    resolution error
          |              |               |
          ↓              ↓               ↓
    Check image   Check registry    Check node DNS,
   name and tag   credentials and   connectivity,
                  imagePullSecrets  proxy/firewall
          |              |               |
          ↓              ↓               ↓
   Correct image   Recreate Pod    Fix node/registry
                  if spec changed   connectivity
          |              |               |
          +--------------+---------------+
                         |
                         ↓
               # Verify Pod is Running
                         |
                         ↓
          # Verify Pod status and readiness
```

### Interpret common event messages

| Event/error clue | Likely cause | What to check |
|---|---|---|
| `pull access denied` | Private repository or insufficient permission | Credentials, repository visibility, token permissions |
| `401 Unauthorized` | Missing or invalid authentication | Secret, registry server, username/token |
| `repository does not exist` | Wrong registry/repository or inaccessible private repository | Image path and repository access |
| `manifest unknown` / `not found` | Tag or manifest does not exist | Correct image tag and architecture |
| `no such host` | Registry hostname DNS lookup failed | DNS from the Kubernetes node |
| `connection refused` / timeout | Registry endpoint cannot be reached | Network, firewall, proxy, registry availability |
| `ImagePullBackOff` | Kubernetes is backing off after a failed pull | Read the earlier `Failed` event |

Exact wording varies between container runtimes and registries. Read the full event message.

---

## 8. Image Pull Configuration and Management

### Image pull policies

| Policy | Behavior |
|---|---|
| `Always` | The kubelet asks the container runtime to resolve the image reference whenever a container starts. The runtime can reuse cached image layers, but checks the registry for the image reference. |
| `IfNotPresent` | Uses a locally available image; pulls it if it is not present. |
| `Never` | Does not pull the image. The image must already exist on the node. |

### Updating a Pod versus a Deployment

Some Pod specification fields cannot be changed on an existing Pod. In particular, adding/changing `spec.imagePullSecrets` on a standalone Pod requires recreating it.

For a Deployment, update the Pod template. For example:

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: private-app
  namespace: image-pull-lab
spec:
  replicas: 1
  selector:
    matchLabels:
      app: private-app
  template:
    metadata:
      labels:
        app: private-app
    spec:
      imagePullSecrets:
        - name: ghcr-secret
      containers:
        - name: app
          image: ghcr.io/YOUR_GITHUB_USERNAME/YOUR_PRIVATE_IMAGE:YOUR_TAG
```

Apply the updated Deployment manifest:

```bash
kubectl apply -f private-app-deployment.yaml
kubectl rollout status deployment/private-app -n image-pull-lab
kubectl get pods -n image-pull-lab
```

For a Deployment, `imagePullSecrets` belongs under `spec.template.spec`, not the Deployment's top-level `spec`.

### Namespace requirement

A Secret is namespaced. The Pod can only reference an image pull Secret from its own namespace.

```bash
kubectl get secrets -n image-pull-lab
```

---

## 9. Cleanup

Delete the namespace and all resources inside it:

```bash
kubectl delete namespace image-pull-lab
```

Delete the kind cluster when you no longer need it:

```bash
kind delete cluster --name image-pull-lab
kind get clusters
```
