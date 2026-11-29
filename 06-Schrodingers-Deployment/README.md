# K8s Troubleshooting: Schrodingers Deployment

## Table of Contents

- [1. Understand the Schrodingers Deployment Problem](#1-understand-the-schrodingers-deployment-problem)
- [2. Prepare Your Local kind Environment](#2-prepare-your-local-kind-environment)
- [3. How Services Route Traffic](#3-how-services-route-traffic)
- [4. Lab 1 - Overlapping Selectors Cause Mixed Responses](#4-lab-1---overlapping-selectors-cause-mixed-responses)
- [5. Lab 2 - Selector Matches Nothing: No Endpoints](#5-lab-2---selector-matches-nothing-no-endpoints)
- [6. General Service Routing Troubleshooting Workflow](#6-general-service-routing-troubleshooting-workflow)
- [7. Cleanup](#7-cleanup)

---

## 1. Understand the Schrodingers Deployment Problem

A "Schrodingers Deployment" is when an application appears healthy - all Pods `Running`, deployments `2/2` ready - but some requests randomly get the **wrong response**. The blue service sometimes returns green responses. Repeated requests may reach different backend Pods, and nothing looks broken in `kubectl get all`.

A common root cause is a **Service label selector that matches more Pods than intended**. A Service routes traffic to *every* Pod whose labels match its selector - nothing restricts it to the Pods of "its" deployment. If two different apps share one label and the selector matches only that label, the Service load-balances across both apps.

Common causes:

| Cause | Example |
|---|---|
| Overlapping selectors | Two deployments share `version: v1`; the Service selects only `version: v1` |
| Copy-paste Service selector | A new Service reuses an old selector that matches another app's Pods |
| Selector typo | `app: bleu` matches nothing; the Service has zero endpoints |
| Missing unique label | Deployments never had an app-specific label, so none exists to select on |

**Important:** The failure is *intermittent by design*. The misrouted requests still return a valid HTTP response, so monitoring based on status codes and uptime stays green. Only checking **which endpoints a Service actually targets** reveals the problem.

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

This lab uses a separate cluster so it does not interfere with other labs. The Services are `NodePort` type, so the cluster config maps the node ports to your host ports. Save as `kind-config.yaml`:

```yaml
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
  - role: control-plane
    extraPortMappings:
      - containerPort: 30101
        hostPort: 30101
        protocol: TCP
      - containerPort: 30102
        hostPort: 30102
        protocol: TCP
      - containerPort: 30103
        hostPort: 30103
        protocol: TCP
```

Create the cluster:

```bash
kind create cluster --name schrodingers-lab --config kind-config.yaml
kind get clusters
kubectl cluster-info --context kind-schrodingers-lab
kubectl get nodes -o wide
```

Create a dedicated namespace:

```bash
kubectl create namespace schrodingers-lab
kubectl config set-context --current --namespace=schrodingers-lab
kubectl get namespace schrodingers-lab
```

All manifests below explicitly use `schrodingers-lab`, so they work even if your current namespace changes.

### Useful troubleshooting commands

```bash
# --- Which Pods does a selector match? (key command) ---
# Show Pod IPs so they can be compared with Service endpoints
kubectl get pods -n schrodingers-lab -o wide --show-labels

# --- Service selector and endpoints (ground truth) ---
kubectl get service <name> -n schrodingers-lab -o jsonpath='{.spec.selector}'; echo
kubectl get endpoints -n schrodingers-lab
kubectl get endpoints <name> -n schrodingers-lab
kubectl get endpointslices -n schrodingers-lab

# --- All labels on Pods, Deployments, Services ---
kubectl get pods -n schrodingers-lab --show-labels
kubectl get deployments -n schrodingers-lab --show-labels

# --- Full Service definition ---
kubectl describe service <name> -n schrodingers-lab
kubectl get service <name> -n schrodingers-lab -o yaml

# --- Fix a selector without an editor ---
kubectl patch service <name> -n schrodingers-lab \
  -p '{"spec":{"selector":{"app":"blue","version":"v1"}}}'

# --- Relabel a Pod (careful: this detaches it from its Service) ---
kubectl label pod <pod-name> -n schrodingers-lab version=v2 --overwrite

# --- Quick smoke test of a NodePort from outside the cluster ---
for i in $(seq 1 6); do curl -s http://localhost:<nodePort> | grep -oiE "blue|green"; done
```

**Key habit:** When behaviour is intermittent, trust the endpoints, not the Pod status. `kubectl get all` can look completely healthy while a Service routes traffic to the wrong Pods. `kubectl get endpoints` is a two-second check that catches both selector-too-broad and selector-matches-nothing.

---

## 3. How Services Route Traffic

A Service does not select Pods based on their Deployment ownership. For a selector-based Service, its selector determines which Pods are selected as backends:

```
Service spec.selector  →  matches Pod labels  →  Endpoints (Pod IP:port)  →  load balanced
```

Three facts that drive this whole class of problem:

1. **The selector matches labels, not owners.** A Pod created by any Deployment, Job, or hand-written manifest is a valid target if its labels match.
2. **Endpoints are computed automatically.** The endpoints controller watches for Pods matching the selector and publishes their IPs. `kubectl get endpoints` shows the backend addresses published for the Service. EndpointSlices provide the newer API representation used by Kubernetes networking components.
3. **Load balancing is connection-based.** With multiple endpoints, Kubernetes distributes connections across available backends. Different connections may reach different Pods. With HTTP keep-alive, multiple requests over the same connection may reach the same Pod. Therefore, repeated requests can produce responses from different application versions or colors.

### Selector matching rules

- Every key-value pair in `spec.selector` must be present on the Pod (AND logic).
- A Pod with *extra* labels still matches (selectors are not exact-match).
- A Service with an empty selector does not automatically discover Pods. It can use manually managed EndpointSlices, but Kubernetes does not automatically select Pods for it.
- A selector that matches no eligible Pods results in no endpoints. Requests through the Service may fail or time out because no backend is available.

> In modern clusters, each Service gets one or more **EndpointSlices** (`kubectl get endpointslices`) instead of a single Endpoints object. For small labs the two show the same information; Endpoints is easier to read at a glance.

---

## 4. Lab 1 - Overlapping Selectors Cause Mixed Responses

### Scenario

Two deployments, `blue` and `green`, both label their Pods with `version: v1`. Each also has its own app label (`app: blue` / `app: green`). The green Service selects both labels and works correctly. The blue Service selects only `version: v1` - so it load-balances across **both** blue and green Pods. Requests to the blue endpoint randomly return green responses.

### Step 1: Deploy both applications

Both apps use the same image with a different `APP_COLOR` environment variable. 

Save as `01-blue-deployment.yaml`:

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: blue
  namespace: schrodingers-lab
  labels:
    app: blue
spec:
  replicas: 2
  selector:
    matchLabels:
      app: blue
      version: v1
  template:
    metadata:
      labels:
        app: blue
        version: v1
    spec:
      containers:
        - name: web
          image: kodekloud/webapp-color:latest
          ports:
            - containerPort: 8080
          env:
            - name: APP_COLOR
              value: blue
```

Save as `01-green-deployment.yaml`:

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: green
  namespace: schrodingers-lab
  labels:
    app: green
spec:
  replicas: 2
  selector:
    matchLabels:
      app: green
      version: v1
  template:
    metadata:
      labels:
        app: green
        version: v1
    spec:
      containers:
        - name: web
          image: kodekloud/webapp-color:latest
          ports:
            - containerPort: 8080
          env:
            - name: APP_COLOR
              value: green
```

Apply both and verify:

```bash
kubectl apply -f 01-blue-deployment.yaml
kubectl apply -f 01-green-deployment.yaml
kubectl get pods -n schrodingers-lab -o wide --show-labels
```

Expected: 4 Pods `Running`, two labelled `app=blue,version=v1` and two labelled `app=green,version=v1`.

### Step 2: Create the two Services

The blue Service has the faulty selector. Save as `01-blue-svc.yaml`:

```yaml
apiVersion: v1
kind: Service
metadata:
  name: blue-service
  namespace: schrodingers-lab
spec:
  type: NodePort
  selector:
    version: v1
  ports:
    - port: 8080
      targetPort: 8080
      nodePort: 30102
```

The green Service correctly isolates its Pods with both labels. Save as `01-green-svc.yaml`:

```yaml
apiVersion: v1
kind: Service
metadata:
  name: green-service
  namespace: schrodingers-lab
spec:
  type: NodePort
  selector:
    version: v1
    app: green
  ports:
    - port: 8080
      targetPort: 8080
      nodePort: 30101
```

Apply both:

```bash
kubectl apply -f 01-blue-svc.yaml
kubectl apply -f 01-green-svc.yaml
kubectl get services -n schrodingers-lab
```

### Step 3: Observe the problem

The Services are reachable on `localhost` because of the port mappings configured in the kind config. The app renders its colour in the HTML, so grep for it:

```bash
# Blue endpoint (expected: always blue)
for i in $(seq 1 6); do curl -s http://localhost:30102 | grep -oiE "blue|green"; done

# Green endpoint (expected: always green)
for i in $(seq 1 6); do curl -s http://localhost:30101 | grep -oiE "blue|green"; done
```

The green endpoint returns `green` every time. The blue endpoint returns a **mix** of `blue` and `green` - the Schrodingers symptom. Everything looks healthy:

```bash
kubectl get all -n schrodingers-lab
```

```text
NAME                         READY   STATUS    RESTARTS   AGE
pod/blue-85df5bc877-stcqw    1/1     Running   0          10m
pod/blue-85df5bc877-tcxcl    1/1     Running   0          10m
pod/green-7cd6dff8b9-srd9f   1/1     Running   0          10m
pod/green-7cd6dff8b9-v2vzd   1/1     Running   0          10m

NAME                    TYPE       CLUSTER-IP      EXTERNAL-IP   PORT(S)          AGE
service/blue-service    NodePort   10.96.25.162    <none>        8080:30102/TCP   3m39s
service/green-service   NodePort   10.96.112.184   <none>        8080:30101/TCP   3m39s

NAME                    READY   UP-TO-DATE   AVAILABLE   AGE
deployment.apps/blue    2/2     2            2           10m
deployment.apps/green   2/2     2            2           10m

NAME                               DESIRED   CURRENT   READY   AGE
replicaset.apps/blue-85df5bc877    2         2         2       10m
replicaset.apps/green-7cd6dff8b9   2         2         2       10m
```

No Pending Pods, no restarts, no failed conditions. The Pods are fine - the **routing** is wrong.

### Step 4: Investigate the Service selectors

Inspect what each Service matches:

```bash
kubectl get service blue-service -n schrodingers-lab \
  -o jsonpath='{.spec.selector}'; echo
kubectl get service green-service -n schrodingers-lab \
  -o jsonpath='{.spec.selector}'; echo
```

```text
{"version":"v1"}
{"app":"green","version":"v1"}
```

The blue Service selects only `version: v1`. Check which Pods match that selector:

```bash
# Show Pod IPs and labels to compare with Service endpoints
kubectl get pods -n schrodingers-lab --show-labels
```

The output includes Pod IP addresses and labels. Compare the Pod IPs and labels with the Service selector and the addresses shown by kubectl get endpoints.

```text
NAME                     READY   STATUS    RESTARTS   AGE   LABELS
blue-85df5bc877-stcqw    1/1     Running   0          17m   app=blue,pod-template-hash=85df5bc877,version=v1
blue-85df5bc877-tcxcl    1/1     Running   0          17m   app=blue,pod-template-hash=85df5bc877,version=v1
green-7cd6dff8b9-srd9f   1/1     Running   0          17m   app=green,pod-template-hash=7cd6dff8b9,version=v1
green-7cd6dff8b9-v2vzd   1/1     Running   0          17m   app=green,pod-template-hash=7cd6dff8b9,version=v1
```

All four Pods match the blue Service's current selector. Confirm the actual backend addresses with the endpoints:

```bash
kubectl get endpoints -n schrodingers-lab
```

```text
NAME            ENDPOINTS                                                     AGE
blue-service    10.244.0.5:8080,10.244.0.6:8080,10.244.0.7:8080 + 1 more...   12m
green-service   10.244.0.7:8080,10.244.0.8:8080                               12m
```

The blue Service has **four** endpoints - both blue and green Pods. The green Service correctly has only two.

### Step 5: Fix by adding the unique label to the selector

Patch the blue Service selector to include `app: blue`:

```bash
kubectl patch service blue-service -n schrodingers-lab \
  -p '{"spec":{"selector":{"app":"blue","version":"v1"}}}'
```

Verify the endpoints shrank to only the blue Pods:

```bash
kubectl get endpoints blue-service -n schrodingers-lab
```

```text
NAME           ENDPOINTS                         AGE
blue-service   10.244.0.5:8080,10.244.0.6:8080   13m
```

Re-test:

```bash
for i in $(seq 1 6); do curl -s http://localhost:30102 | grep -oiE "blue|green"; done
```

Expected: `blue` every time.

**What you learned:** A Service selector matches **labels**, not Deployments. When two apps share a label (`version: v1`) and a Service selects only that label, it load-balances across both apps, producing intermittent wrong responses. The diagnosis path is: compare `spec.selector` with Pod labels (`kubectl get pods -l`), then confirm with `kubectl get endpoints`. Fix by making the selector unique per app. Give every deployment a distinct app label and include it in every Service selector.

---

## 5. Lab 2 - Selector Matches Nothing: No Endpoints

### Scenario

The inverse mistake: a Service selector contains a typo, so it matches **zero** Pods. The Service exists, but it has no eligible backend endpoints. Requests through the Service will fail or time out because there are no Pods available to receive the traffic. This is the "silent" twin of Lab 1 - no traffic at all instead of mixed traffic.

### Step 1: Create a Service with a wrong selector

Save as `02-analytics-svc.yaml`:

```yaml
apiVersion: v1
kind: Service
metadata:
  name: analytics-service
  namespace: schrodingers-lab
spec:
  type: NodePort
  selector:
    app: analytics
    version: v2
  ports:
    - port: 8080
      targetPort: 8080
      nodePort: 30103
```

Save as `02-analytics-deployment.yaml` - the Pods it is meant to target:

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: analytics
  namespace: schrodingers-lab
  labels:
    app: analytics
spec:
  replicas: 2
  selector:
    matchLabels:
      app: analytics
      version: v1
  template:
    metadata:
      labels:
        app: analytics
        version: v1
    spec:
      containers:
        - name: web
          image: kodekloud/webapp-color:latest
          ports:
            - containerPort: 8080
          env:
            - name: APP_COLOR
              value: red
```

Apply both:

```bash
kubectl apply -f 02-analytics-deployment.yaml
kubectl apply -f 02-analytics-svc.yaml
kubectl rollout status deployment/analytics -n schrodingers-lab
kubectl get pods -n schrodingers-lab -l app=analytics
```

Both analytics Pods run fine - but the Service serves nothing.

### Step 2: Observe the problem

```bash
curl -sS --fail --max-time 5 http://localhost:30103 || echo "REQUEST FAILED"
```

```text
REQUEST FAILED
```

The request fails or times out because the Service has no eligible backend endpoints.

### Step 3: Investigate the endpoints

```bash
kubectl get endpoints analytics-service -n schrodingers-lab
```

```text
NAME                 ENDPOINTS   AGE
analytics-service    <none>      2m
```

`<none>` - the selector matches no Pods. The Pods are Running, so compare the selector against the actual Pod labels:

```bash
kubectl get service analytics-service -n schrodingers-lab \
  -o jsonpath='{.spec.selector}'; echo
kubectl get pods -n schrodingers-lab -l app=analytics --show-labels
```

The Service selector is:

- `app=analytics`
- `version=v2`

But the analytics Pods have:

- `app=analytics`
- `version=v1`

The `app` label matches, but the `version` label does not. Because Kubernetes requires every key-value pair in a Service selector to match, neither Pod is selected.

The mismatch is confirmed. Correct the Service selector in the next step.

A selector matching zero Pods produces an empty endpoints list - this is the signature of this failure class.

### Step 4: Fix by correcting the selector

```bash
kubectl patch service analytics-service -n schrodingers-lab \
  -p '{"spec":{"selector":{"app":"analytics","version":"v1"}}}'
kubectl get endpoints analytics-service -n schrodingers-lab
```

```text
NAME                 ENDPOINTS                            AGE
analytics-service    10.244.0.11:8080,10.244.0.12:8080    6m
```

Endpoints appear within seconds. Re-test:

```bash
curl -s http://localhost:30103 | grep -qi '#e74c3c' && echo "red"
```

Expected: `red`.

**What you learned:** A Service whose selector matches no eligible Pods has no endpoints (`<none>`). In this lab, the reason is a label mismatch: the Service selects `version=v2`, while the Pods have `version=v1`.

After correcting the selector, Kubernetes discovers the eligible backend addresses automatically.

A populated endpoint list confirms that the Service has discovered eligible backend addresses. If requests still fail, investigate the target port, application listener, NetworkPolicies, and network connectivity.

---


## 6. General Service Routing Troubleshooting Workflow

```text
          Service returns wrong / no responses
                         |
                         ↓
              kubectl get pods -o wide
                         |
                Are the Pods healthy?
                  /               \
                No                Yes
                |                  |
                ↓                  ↓
        Troubleshoot      kubectl get endpoints <svc>
        Pod problems               |
                           Are endpoints populated?
                              /          \
                            No            Yes
                            |              |
                            ↓              ↓
                   Inspect Service     Do endpoints contain
                   selector and        unexpected Pod IPs?
                   Pod labels              /           \
                            |            Yes           No
                            ↓             |             |
                   Check whether          ↓             ↓
                   matching Pods      Selector       Check Service
                   are Ready          is too broad   port/targetPort,
                            |             |          app listener,
                            ↓             ↓          NetworkPolicy,
                   Correct selector   Tighten        and connectivity
                   or Pod readiness   selector          |
                            |             |             |
                            +-------------+-------------+
                                          |
                                          ↓
                              kubectl get endpoints <svc>
                                          |
                                          ↓
                              Verify intended Pod IPs
                                          |
                                          ↓
                              curl the Service endpoint
                              and verify the response
```

### Troubleshooting steps

1. **Check Pod health:** Use `kubectl get pods -o wide` to verify Pod status and readiness.
2. **Inspect Service endpoints:** Use `kubectl get endpoints <service-name>` to see which backend addresses are published.
3. **If endpoints show `<none>`:** Compare the Service selector with Pod labels. Also check whether matching Pods are Ready.
4. **If endpoints contain unexpected Pods:** The selector is too broad. Add an app-specific label to isolate the intended Pods.
5. **If endpoints are correct but traffic fails:** Check `port`, `targetPort`, application listening port, NetworkPolicies, and network connectivity.
6. **Verify the fix:** Check the endpoints again and send requests to confirm that the intended application responds.

**The two golden checks, in order:**

1. `kubectl get endpoints <service-name>` - shows the backend addresses published for the Service. Empty endpoints mean there are currently no eligible backends.
2. `kubectl get pods -l <key>=<value>` - checks which Pods match a label selector. Compare the actual Pod labels against every key-value pair in the Service selector.

---

## 7. Cleanup

Delete the namespace and all resources inside it:

```bash
kubectl delete namespace schrodingers-lab
```

Delete the kind cluster when you no longer need it:

```bash
kind delete cluster --name schrodingers-lab
kind get clusters
```
