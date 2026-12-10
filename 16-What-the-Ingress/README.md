# K8s Troubleshooting: What the Ingress

## Table of Contents

- [1. Understand Path-Based Routing and Rewriting](#1-understand-path-based-routing-and-rewriting)
- [2. Prepare Your Local kind Environment](#2-prepare-your-local-kind-environment)
- [3. What the Ingress Controller Actually Does](#3-what-the-ingress-controller-actually-does)
- [4. Lab 1 - Deploy the Three-App Setup](#4-lab-1---deploy-the-three-app-setup)
- [5. Lab 2 - The 404s and the Diagnosis](#5-lab-2---the-404s-and-the-diagnosis)
- [6. Lab 3 - Fix With rewrite-target](#6-lab-3---fix-with-rewrite-target)
- [7. Lab 4 - Subpaths With the Regex Capture Group](#7-lab-4---subpaths-with-the-regex-capture-group)
- [8. Lab 5 - Read the Generated Nginx Configuration](#8-lab-5---read-the-generated-nginx-configuration)
- [9. General Ingress Troubleshooting Workflow](#9-general-ingress-troubleshooting-workflow)
- [10. Cleanup](#10-cleanup)

---

## 1. Understand Path-Based Routing and Rewriting

Three apps - Kanye, Techie, and Useless quotes - are exposed through one Ingress. Each Service has its own URL path: `/kanye`, `/techy`, and `/useless`. The Ingress routes requests by path. However, every request returns **404** - the request reaches the selected backend, but the app answers `404 Not Found` because it does not serve the prefixed path.

The root cause is a contract mismatch:

```text
Client sends:        GET /techy
Ingress matches:     /techy  →  techy-service
Backend receives:    GET /techy          ← the FULL path, unchanged
Backend expects:     GET /               ← it only serves its root
Backend answers:     404
```

An Ingress `Prefix` match **routes** the request; it does not **rewrite** it. The backend receives the original request path unless the Ingress controller is configured to rewrite it. An app written to serve only `/` sees `/techy`, has no handler or file for that path, and answers 404.

The fix is a rewrite annotation: strip the service-specific prefix before proxying to the backend.

| Layer | Before rewrite | After `rewrite-target: /` |
|---|---|---|
| Client sends | `GET /techy` | `GET /techy` |
| Ingress routes to | `techy-service` | `techy-service` |
| Backend receives | `GET /techy` → 404 | `GET /` → 200 |

**Important:** A backend-specific response header such as `X-Powered-By: Express` is a strong clue that the response came from the application. However, response headers alone are not definitive: a proxy can modify or hide upstream headers. Confirm the response body, controller access logs (including upstream status where available), and backend logs. A controller-generated 404 and a backend-generated 404 are different failure cases - telling them apart is the first fork in an Ingress investigation.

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

This lab uses a separate cluster so it does not interfere with other labs. The Ingress controller must be reachable from your host, so the cluster configuration maps host port 8081 to port 80 on the kind node. Save as `kind-config.yaml`:

```yaml

kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
  - role: control-plane
    kubeadmConfigPatches:
      - |
        kind: InitConfiguration
        nodeRegistration:
          kubeletExtraArgs:
            node-labels: "ingress-ready=true"
    extraPortMappings:
      - containerPort: 80
        hostPort: 8081
        protocol: TCP
      - containerPort: 443
        hostPort: 8444
        protocol: TCP
```

Create the cluster:

```bash
kind create cluster --name ingress-lab --config kind-config.yaml
kind get clusters
kubectl cluster-info --context kind-ingress-lab
kubectl get nodes -o wide
kubectl get nodes --show-labels
```

Confirm that the control-plane node has the label `ingress-ready=true`. The kind-specific ingress-nginx manifest uses this label to schedule the controller.

Create a dedicated namespace:

```bash
kubectl create namespace ingress-lab
kubectl config set-context --current --namespace=ingress-lab
kubectl get namespace ingress-lab
```

### Install the ingress-nginx controller

> **Learning-lab status:** This lab uses the community `ingress-nginx` controller to demonstrate its historical NGINX annotations and generated configuration. The community project was retired on March 24, 2026, and its repository was archived on the same date. It no longer receives releases, bug fixes, or security updates. Existing deployments and published artifacts remain available, but do not select this retired project for a new production deployment. For new production workloads, evaluate a maintained Ingress controller or a Gateway API implementation.

The kind-specific controller manifest is preconfigured for kind's networking. Applying it downloads the manifest from the repository, and the cluster must be able to pull the controller image:

```bash
kubectl apply -f https://raw.githubusercontent.com/kubernetes/ingress-nginx/controller-v1.14.3/deploy/static/provider/kind/deploy.yaml
```

Wait for the controller Deployment to become available:

```bash
kubectl wait --namespace ingress-nginx \
  --for=condition=Available deployment/ingress-nginx-controller \
  --timeout=180s

kubectl get pods -n ingress-nginx -o wide
kubectl get ingressclass
kubectl get ingressclass nginx -o yaml
```

Example Pod output (the generated Pod name and age will differ):

```text
NAME                                        READY   STATUS    RESTARTS   AGE
ingress-nginx-controller-7c6d7c9d8b-x2k4p   1/1     Running   0          90s
```

The controller Pod runs the reverse proxy and watches Ingress resources assigned to its IngressClass. It translates accepted Ingress configuration into NGINX configuration and updates that configuration as resources change.

**Important:** An Ingress resource by itself does not implement traffic routing. A compatible Ingress controller must be installed and must watch the IngressClass used by the resource.

### The app image

Each quote app is the same small BusyBox web server. It writes the `MESSAGE` environment variable to its home page and serves that page at the root path `/` only. Requests for `/techy`, `/kanye`, or `/useless` do not map to files in the web root and return 404. Verbose mode (`-v`) is enabled so the HTTP server writes request information to its logs for this lab.

Create a directory `env-app/` with a `Dockerfile`:

```dockerfile
FROM busybox:1.36
WORKDIR /www
CMD ["sh", "-c", "echo \"$MESSAGE\" > /www/index.html && exec httpd -f -v -p 3000 -h /www"]
```

Build and load:

```bash
docker build -t ingress-lab/quote-app:v1 env-app/
kind load docker-image ingress-lab/quote-app:v1 --name ingress-lab
```

### Useful troubleshooting commands

```bash
# --- Ingress state ---
kubectl get ingress -n ingress-lab
kubectl get ingress app-ingress -n ingress-lab -o yaml
kubectl describe ingress app-ingress -n ingress-lab
kubectl get ingressclasses
kubectl get ingressclass nginx -o yaml

# --- Controller health and logs ---
kubectl get pods -n ingress-nginx -o wide
kubectl logs -n ingress-nginx \
  -l app.kubernetes.io/component=controller --since=5m

# --- The generated NGINX config ---
NP=$(kubectl get pod -n ingress-nginx \
  -l app.kubernetes.io/component=controller \
  -o jsonpath='{.items[0].metadata.name}')

kubectl exec -n ingress-nginx "$NP" -- nginx -T 2>/dev/null \
  | grep -nE 'server_name|location|rewrite|proxy_pass'

# --- Bypass the Ingress to test the backend directly ---
kubectl port-forward -n ingress-lab svc/techy-service 4444:80
curl -i --max-time 3 http://localhost:4444/
curl -i --max-time 3 http://localhost:4444/techy

# --- Test through the Ingress with full response details ---
curl -i --max-time 3 http://localhost:8081/techy
curl -v --max-time 3 http://localhost:8081/techy

# --- The simple root rewrite ---
kubectl annotate ingress app-ingress -n ingress-lab \
  nginx.ingress.kubernetes.io/rewrite-target=/ --overwrite

# --- Apply the updated Ingress with consolidated regex paths ---
kubectl apply -f 03-ingress-regex.yaml

# --- Timeout tuning via annotation ---
kubectl annotate ingress app-ingress -n ingress-lab \
  nginx.ingress.kubernetes.io/proxy-read-timeout="120" --overwrite
```

**Key habit:** Never conclude anything about Ingress behavior from the Ingress YAML alone. Use response details and controller access logs to identify where traffic is going, `port-forward` to verify what the backend serves, backend logs to confirm the path it receives, and `nginx -T` to inspect the controller's generated configuration. Use these checks together to diagnose Ingress problems accurately.

---

## 3. What the Ingress Controller Actually Does

The following components cooperate on every request; knowing which layer can produce which failure narrows the search:

```text
Client
  ↓ 1. reaches the controller      (host port / LoadBalancer / NodePort)
ingress-nginx Pod
  ↓ 2. matches host + path rules   (from your Ingress object)
  ↓ 3. applies controller settings (rewrite, timeouts, TLS, ...)
  ↓ 4. proxies to a Service        (using the Service's available endpoints)
Backend Pod
  ↓ 5. serves the path it received
```

| Failure at step | Common signature |
|---|---|
| 1 - unreachable controller | Connection refused or timeout; request does not reach the controller |
| 2 - no matching rule | Controller's default-server 404; inspect host, path, path type, and controller logs |
| 3 - rewrite or annotation problem | Request reaches an unexpected path or backend; may produce backend 404 or unexpected content |
| 4 - Service or endpoint problem | Often 503 when no usable endpoints exist; 502 can occur when an upstream connection fails or returns an invalid response |
| 5 - backend path handling | 404 generated by the backend because it does not serve the path it received |

Two facts about the Ingress resource prevent common mistakes:

- **`pathType: Prefix`** matches a URL path prefix on path-element boundaries. For example, `/techy` matches `/techy`, `/techy/`, and `/techy/quotes`, but does not match `/techyextra`. It forwards the original request path unless the controller applies a rewrite. Matching and rewriting are independent concerns.
- **Annotations are controller-specific.** `nginx.ingress.kubernetes.io/rewrite-target` is an ingress-nginx annotation, not a portable Kubernetes Ingress API field. Another controller may ignore it, reject it, or require its own configuration. Confirm the controller and IngressClass before expecting annotation behavior.

> The Ingress object is configuration, not the data-plane proxy itself. The controller implements the routing behavior. Inspecting its generated NGINX configuration can help when YAML review and events do not explain the observed behavior.

---

## 4. Lab 1 - Deploy the Three-App Setup

### Scenario

Three quote apps behind three Services, exposed by one path-based Ingress with no rewriting - the initial, broken state from the story.

### Step 1: The apps and Services

Save as `01-apps.yaml` - three identical Deployments distinguished only by their `MESSAGE` values and labels:

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: kanye
  namespace: ingress-lab
  labels: {app: kanye}
spec:
  replicas: 1
  selector: {matchLabels: {app: kanye}}
  template:
    metadata: {labels: {app: kanye}}
    spec:
      containers:
        - name: web
          image: ingress-lab/quote-app:v1
          imagePullPolicy: IfNotPresent
          env:
            - name: MESSAGE
              value: "Life is the ultimate gift"
          ports: [{containerPort: 3000}]
---
apiVersion: v1
kind: Service
metadata:
  name: kanye-service
  namespace: ingress-lab
spec:
  selector: {app: kanye}
  ports: [{port: 80, targetPort: 3000}]
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: techy
  namespace: ingress-lab
  labels: {app: techy}
spec:
  replicas: 1
  selector: {matchLabels: {app: techy}}
  template:
    metadata: {labels: {app: techy}}
    spec:
      containers:
        - name: web
          image: ingress-lab/quote-app:v1
          imagePullPolicy: IfNotPresent
          env:
            - name: MESSAGE
              value: "All you have to do is hash the capacity adapter"
          ports: [{containerPort: 3000}]
---
apiVersion: v1
kind: Service
metadata:
  name: techy-service
  namespace: ingress-lab
spec:
  selector: {app: techy}
  ports: [{port: 80, targetPort: 3000}]
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: useless
  namespace: ingress-lab
  labels: {app: useless}
spec:
  replicas: 1
  selector: {matchLabels: {app: useless}}
  template:
    metadata: {labels: {app: useless}}
    spec:
      containers:
        - name: web
          image: ingress-lab/quote-app:v1
          imagePullPolicy: IfNotPresent
          env:
            - name: MESSAGE
              value: "Obsession is the most popular boat name."
          ports: [{containerPort: 3000}]
---
apiVersion: v1
kind: Service
metadata:
  name: useless-service
  namespace: ingress-lab
spec:
  selector: {app: useless}
  ports: [{port: 80, targetPort: 3000}]
```

Apply and verify:

```bash
kubectl apply -f 01-apps.yaml
kubectl rollout status deployment/kanye -n ingress-lab --timeout=120s
kubectl rollout status deployment/techy -n ingress-lab --timeout=120s
kubectl rollout status deployment/useless -n ingress-lab --timeout=120s
kubectl get pods -n ingress-lab
kubectl get services -n ingress-lab
kubectl get endpointslices -n ingress-lab
```

Confirm that each Service has a ready endpoint before continuing. A running Pod alone does not prove that the Service selector and endpoint configuration are correct.

### Step 2: The Ingress without a rewrite

Save as `02-ingress-no-rewrite.yaml`:

```yaml
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: app-ingress
  namespace: ingress-lab
  annotations:
    nginx.ingress.kubernetes.io/ssl-redirect: "false"
spec:
  ingressClassName: nginx
  rules:
    - http:
        paths:
          - path: /kanye
            pathType: Prefix
            backend:
              service:
                name: kanye-service
                port: {number: 80}
          - path: /techy
            pathType: Prefix
            backend:
              service:
                name: techy-service
                port: {number: 80}
          - path: /useless
            pathType: Prefix
            backend:
              service:
                name: useless-service
                port: {number: 80}
```

Apply and inspect:

```bash
kubectl apply -f 02-ingress-no-rewrite.yaml
kubectl get ingress -n ingress-lab -w
```

The ADDRESS column may show `localhost` with the kind-specific manifest. The exact status display can vary by controller version and environment. The host request used in this lab is `localhost`, and traffic enters through the mapped host port `8081`.

Example output (the exact ADDRESS and AGE can differ):

```text
NAME          CLASS   HOSTS   ADDRESS     PORTS   AGE
app-ingress   nginx   *       localhost   80      40s
```

**What you built:** Three running backends, three Services, and one path-routed Ingress on the nginx controller. Kubernetes object readiness does not prove that the backend understands the path forwarded by the Ingress.

---

## 5. Lab 2 - The 404s and the Diagnosis

### Scenario

Test through the Ingress, identify the source of the 404, isolate the cause with port-forward, and determine exactly which layer has the mismatched path assumption.

### Step 1: Requests through the Ingress fail

```bash
curl -v --max-time 3 http://localhost:8081/techy
```

Example response shape (exact headers and body vary by controller and BusyBox version):

```text
< HTTP/1.1 404 Not Found
< Server: nginx
...
404 Not Found
```

The response proves that something listening behind the mapped host port answered. The `Server: nginx` header indicates NGINX handled the connection, but **does not prove that the controller itself generated the 404**. NGINX can proxy an upstream response while controlling response headers.

Try all three paths:

```bash
curl -i --max-time 3 http://localhost:8081/kanye
curl -i --max-time 3 http://localhost:8081/techy
curl -i --max-time 3 http://localhost:8081/useless
```

The root path also has no matching path rule:

```bash
curl -i --max-time 3 http://localhost:8081/
```

No user-defined `defaultBackend` is configured in this Ingress. With ingress-nginx, an unmatched request is handled by the controller's default server/default backend behavior, which normally returns a 404. This is an expected unmatched-path response, not evidence that one of the three application Services is broken.

### Step 2: Whose 404 is it?

Distinguish the two possible 404 sources:

- A **controller-generated 404** commonly has the controller's default response body and no application-specific response headers. Confirm it using controller logs and the absence of a matching host/path rule.
- A **backend-generated 404** may contain application-specific headers or a recognizable application response body. In the original Express scenario, `X-Powered-By: Express` was evidence that the request reached the Express application. Headers are clues, not proof by themselves.

Our BusyBox backend runs with verbose logging. First identify the Techie Pod and inspect the page it serves at its root:

```bash
POD=$(kubectl get pod -n ingress-lab -l app=techy \
  -o jsonpath='{.items[0].metadata.name}')

kubectl exec -n ingress-lab "$POD" -- cat //www/index.html
```

Expected content:

```text
All you have to do is hash the capacity adapter
```

Now make a request through the Ingress and inspect the backend log:

```bash
curl -i --max-time 3 http://localhost:8081/techy
kubectl logs -n ingress-lab "$POD" --since=2m
```

With BusyBox `httpd` verbose mode enabled, the backend log should show the request path it received. The exact log format depends on the BusyBox build.

The controller access log can corroborate the upstream request and status:

```bash
kubectl logs -n ingress-nginx \
  -l app.kubernetes.io/component=controller \
  --since=2m
```

Look for the request path, selected upstream, and upstream status where those fields are present in the configured access-log format. Do not rely on a short `--tail` window that might omit the request.

Routing to a backend is not the same as the backend successfully handling the requested path. Now test the backend contract independently.

### Step 3: Bypass the Ingress - port-forward to the Service

Start port-forwarding:

```bash
kubectl port-forward -n ingress-lab svc/techy-service 4444:80
```

Keep this terminal running. In a second terminal, request the backend root:

```bash
curl -i --max-time 3 http://localhost:4444/
```

Expected body:

```text
All you have to do is hash the capacity adapter
```

The app serves its quote at `/`. Now request the prefixed path directly:

```bash
curl -i --max-time 3 http://localhost:4444/techy
```

Expected result: HTTP 404, because the BusyBox web root does not contain a `techy` file or route.

Diagnosis complete: the Ingress forwards `/techy` unchanged, and the backend serves `/` only. The mismatch is in the path contract between the Ingress and the backend.

**What you learned:** The diagnostic sequence for an Ingress 404 is: (1) use `curl -i` or `curl -v` and inspect the response, (2) inspect controller access logs and backend logs, (3) port-forward to the Service and test both `/` and the prefixed path, and (4) compare the path the client sent with the path the backend received. Prefix routing without rewriting is behaving as designed.

---

## 6. Lab 3 - Fix With rewrite-target

### Scenario

Strip the service prefix so every backend receives `/`. For this layout - one path per Service and the entire path intentionally removed - the simple form of the annotation is sufficient.

### Step 1: Add the annotation

```bash
MSYS_NO_PATHCONV=1 kubectl annotate ingress app-ingress -n ingress-lab \
  nginx.ingress.kubernetes.io/rewrite-target=/ --overwrite

kubectl get ingress app-ingress -n ingress-lab \
  -o jsonpath='{.metadata.annotations}'; echo
```

The controller should reconcile the Ingress and update its generated NGINX configuration. Do not assume a fixed number of seconds; verify the result with requests and controller logs.

### Step 2: Verify all three paths

```bash
curl -i --max-time 3 http://localhost:8081/kanye
curl -i --max-time 3 http://localhost:8081/techy
curl -i --max-time 3 http://localhost:8081/useless
```

Expected response bodies:

```text
Life is the ultimate gift
All you have to do is hash the capacity adapter
Obsession is the most popular boat name.
```

All three previous backend 404s should now be successful responses. Each backend receives `/` after the rewrite and serves its quote.

### Step 3: Understand what was traded away

`rewrite-target: /` replaces the matching request path with `/`. A request to `/techy/anything` also arrives at the backend as `/`:

```bash
curl -i --max-time 3 http://localhost:8081/techy/deep/path
```

Expected body:

```text
All you have to do is hash the capacity adapter
```

For a backend that intentionally serves only one root endpoint, this may be acceptable. It is not suitable when the backend needs the remaining path for versioned APIs, nested resources, or static assets.

**What you learned:** `rewrite-target: /` is a simple fix for backends that serve their content at the root. It applies to the paths handled by that Ingress configuration. Its cost is that the original path suffix is discarded. Test a subpath before deciding that the rewrite is correct.

---

## 7. Lab 4 - Subpaths With the Regex Capture Group

### Scenario

A new requirement: the Techie app must serve versioned endpoints. `/techy/v1` and `/techy/v1/status` should reach the backend as `/v1` and `/v1/status`, preserving everything after the prefix. The simple `rewrite-target: /` would flatten these requests to `/`. The fix uses a regex path with a capture group.

### Step 1: Add the regex path

Save as `03-ingress-regex.yaml`. This manifest updates the existing `app-ingress` resource rather than creating a second Ingress. It replaces the three original Prefix paths with regex paths and uses capture groups to preserve the remaining request path:

```yaml
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: app-ingress
  namespace: ingress-lab
  annotations:
    nginx.ingress.kubernetes.io/ssl-redirect: "false"
    nginx.ingress.kubernetes.io/use-regex: "true"
    nginx.ingress.kubernetes.io/rewrite-target: /$2
spec:
  ingressClassName: nginx
  rules:
    - http:
        paths:
          - path: /kanye(/|$)(.*)
            pathType: ImplementationSpecific
            backend:
              service:
                name: kanye-service
                port:
                  number: 80
          - path: /techy(/|$)(.*)
            pathType: ImplementationSpecific
            backend:
              service:
                name: techy-service
                port:
                  number: 80
          - path: /useless(/|$)(.*)
            pathType: ImplementationSpecific
            backend:
              service:
                name: useless-service
                port:
                  number: 80
```

Apply:

```bash
kubectl apply -f 03-ingress-regex.yaml
kubectl get ingress -n ingress-lab
```

Read the annotation and path together:

- `(/|$)` is capture group 1. It matches either a slash or the end of the path.
- `(.*)` is capture group 2. It captures the remaining suffix, which may be empty.
- `rewrite-target: /$2` replaces the incoming path with `/` followed by capture group 2.

The behavior is:

| Incoming path | Capture group 2 | Backend receives |
|---|---|---|
| `/techy` | empty | `/` |
| `/techy/` | empty | `/` |
| `/techy/v1` | `v1` | `/v1` |
| `/techy/v1/status` | `v1/status` | `/v1/status` |

**Important - shared-host behavior:** These Ingress resources omit `host`, so their rules belong to the same default host/server. In ingress-nginx, if `use-regex` or `rewrite-target` is used on any Ingress for a given host, case-insensitive regex location matching is enforced for **all paths for that host**, including paths declared in other Ingress resources. This can change how the other paths are matched. This lab deliberately keeps the resources on the same host to expose that behavior. In production, avoid casually combining overlapping paths and regex annotations across separate Ingress resources for the same host. Consolidate related rules or isolate them with distinct hostnames when appropriate.

Also remember that ingress-nginx orders regex locations by path length before generating the NGINX configuration, but NGINX regex locations use first-match behavior. Review the generated configuration when paths overlap.

**Lab verification:** After applying the updated `app-ingress` manifest, test all three original routes again (`/kanye`, `/techy`, and `/useless`), as well as `/techy/v1` and `/techy/v1/status`. The regex matching behavior can affect all paths for the same host, including paths declared in other Ingress resources. However, the rewrite-target annotation belongs to the Ingress resource on which it is configured. Verify all routes after the update.

### Step 2: Verify the rewrite behavior

```bash
# /techy -> backend receives /
curl -i --max-time 3 http://localhost:8081/techy

# /techy/ -> backend receives /
curl -i --max-time 3 http://localhost:8081/techy/

# /techy/v1 -> backend receives /v1
curl -i --max-time 3 http://localhost:8081/techy/v1

# /techy/v1/status -> backend receives /v1/status
curl -i --max-time 3 http://localhost:8081/techy/v1/status

# Optional edge-case test: repeated slashes
curl -i --max-time 3 http://localhost:8081/techy//
curl -i --max-time 3 http://localhost:8081/techy/v1//
```

**Edge-case note:** The regex example is designed for normal paths. Repeated slashes and other unusual URI forms should be tested against the actual controller configuration and backend behavior if the application accepts such requests. Do not assume that unusual paths behave identically to the normal examples.

Expected behavior:

- `/techy` and `/techy/` should return the Techie quote because the backend receives `/`.
- `/techy/v1` and `/techy/v1/status` should return 404 from this BusyBox backend because those files or routes do not exist. That 404 is expected in this demonstration: the rewrite preserved `/v1` and `/v1/status` rather than flattening them to `/`.

The last 404 is the *useful* 404: it demonstrates that the backend received a distinct subpath. On a real API that implements those routes, the same preserved paths can return successful responses.

### Step 3: Prove the path preservation

Use a scratch BusyBox HTTP server with verbose request logging. Unlike the earlier quote app, this Pod is only a path-observation backend. It does not need to return a successful response for the requested file; its verbose log is used to inspect the URI received by the backend.

Create the Pod and Service:

```bash
kubectl apply -f - <<'EOF'
apiVersion: v1
kind: Pod
metadata:
  name: path-echo
  namespace: ingress-lab
  labels:
    app: path-echo
spec:
  containers:
    - name: app
      image: busybox:1.36
      command:
        - sh
        - -c
        - |
          mkdir -p /www
          echo ok > /www/index.html
          exec httpd -f -v -p 3000 -h /www
      ports:
        - name: http
          containerPort: 3000
---
apiVersion: v1
kind: Service
metadata:
  name: path-echo-svc
  namespace: ingress-lab
spec:
  selector:
    app: path-echo
  ports:
    - port: 80
      targetPort: 3000
EOF
```

Wait for the Pod and Service endpoint to be ready:

```bash
kubectl wait --for=condition=Ready pod/path-echo \
  -n ingress-lab --timeout=90s

kubectl get endpointslices -n ingress-lab \
  -l kubernetes.io/service-name=path-echo-svc

kubectl wait \
  --for=jsonpath='{.endpoints[0].conditions.ready}'=true \
  endpointslice \
  -l kubernetes.io/service-name=path-echo-svc \
  -n ingress-lab --timeout=60s
```

Create the echo Ingress. The quoted heredoc delimiter (`'EOF'`) prevents the shell from expanding `$2` before Kubernetes receives the annotation:

```bash
kubectl apply -f - <<'EOF'
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: echo-ingress
  namespace: ingress-lab
  annotations:
    nginx.ingress.kubernetes.io/use-regex: "true"
    nginx.ingress.kubernetes.io/rewrite-target: /$2
spec:
  ingressClassName: nginx
  rules:
    - http:
        paths:
          - path: /echo(/|$)(.*)
            pathType: ImplementationSpecific
            backend:
              service:
                name: path-echo-svc
                port:
                  number: 80
EOF
```

Send a request and inspect the backend log:

```bash
curl -i --max-time 3 http://localhost:8081/echo/a/b/c
kubectl logs -n ingress-lab path-echo --since=2m
```

The BusyBox verbose request log should show the rewritten request URI `/a/b/c` (the exact log format varies by BusyBox build). The server may return 404 because `/a/b/c` is not a file under `/www`; that is acceptable for this path-observation test. The important evidence is the URI in the backend log.

`/echo` was stripped; `/a/b/c` was preserved. If you change the rewrite target to `/`, the backend receives `/`. If you change it to `/$1`, the backend receives the first capture group instead - usually `/` for this pattern. Keep the capture-group numbering aligned with the actual regex.

**What you learned:** `use-regex: "true"` plus a capturing path and `rewrite-target: /$N` provides controlled path rewriting in ingress-nginx. In this example, group 1 consumes the slash-or-end delimiter and group 2 carries the remaining subpath. `pathType` must be `ImplementationSpecific` because regex interpretation belongs to the controller, not the portable Kubernetes `Prefix` path semantics.

---

## 8. Lab 5 - Read the Generated Nginx Configuration

### Scenario

YAML review has limits - the Ingress is input, not the complete data-plane behavior. When annotation interactions get complex, inspect the NGINX configuration generated by the controller.

### Step 1: Dump the effective configuration

```bash
NP=$(kubectl get pod -n ingress-nginx \
  -l app.kubernetes.io/component=controller \
  -o jsonpath='{.items[0].metadata.name}')

kubectl exec -n ingress-nginx "$NP" -- nginx -T 2>/dev/null \
  > /tmp/nginx.conf

wc -l /tmp/nginx.conf
```

The command is `nginx -T` (the NGINX binary with the `-T` option), not `/nginx -T`.

### Step 2: Find your Ingress in it

The generated configuration contains server and location blocks. Locate the paths:

```bash
grep -nE 'server_name|location' /tmp/nginx.conf | head -30
```

Depending on the controller version and configuration, you should find a regex location corresponding to `/techy(/|$)(.*)` and locations for the other paths. The exact generated text and ordering can vary.

Inspect the relevant location and rewrite directives:

```bash
grep -n -A 12 -B 2 'techy' /tmp/nginx.conf | head -80
grep -nE 'rewrite|proxy_pass|upstream_balancer' /tmp/nginx.conf | head -40
```

An illustrative excerpt may look like:

```nginx
location ~* "^/techy(/|$)(.*)" {
    rewrite ... /$2 break;
    proxy_pass http://upstream_balancer;
    ...
}
```

This is an illustrative shape, not a guaranteed verbatim output. The controller may generate additional directives, use a dynamic upstream such as `upstream_balancer`, and render rewrite expressions differently depending on its version and configuration. Confirm the actual location, rewrite target, and upstream in your own `/tmp/nginx.conf`.

There it is, in NGINX's generated configuration: the rewrite implementing `rewrite-target: /$2`, followed by proxying to the upstream selected for `techy-service`.

### Step 3: Check timeouts and defaults

Annotation-driven settings such as timeouts, buffer sizes, and client limits also appear in the generated configuration:

**Important:** `proxy-read-timeout` controls the maximum time NGINX waits between successive read operations from the upstream server. It does not limit the total duration of the complete response. Therefore, a long-running or streaming response can continue beyond the configured timeout as long as data continues to arrive within the timeout interval.

```bash
grep -E 'proxy_(connect|read|send)_timeout|client_max_body_size|keepalive_timeout' \
  /tmp/nginx.conf | sort -u
```

Example values that may appear in this controller configuration:

```text
keepalive_timeout 75s;
proxy_connect_timeout 5s;
proxy_read_timeout 60s;
proxy_send_timeout 60s;
```

These are example/default values for the inspected configuration, not universal Kubernetes or NGINX guarantees. Actual values depend on the controller version, ConfigMap, annotations, and generated configuration.

To change the proxy read timeout on an Ingress, use the corresponding ingress-nginx annotation:

```bash
kubectl annotate ingress app-ingress -n ingress-lab \
  nginx.ingress.kubernetes.io/proxy-read-timeout="120" --overwrite
```

Then re-dump the configuration and verify the effective value. A successful annotation command only proves that Kubernetes stored the annotation; it does not prove that the controller accepted or applied it. Check Ingress events, controller logs, and the generated configuration.

**What you learned:** `nginx -T` inside the controller Pod prints the configuration NGINX is using. It is a powerful diagnostic view, but it is not a substitute for checking controller events, logs, and actual request behavior. When an annotation seems ignored, verify the annotation key and value, controller support, controller logs, and generated configuration.

---

## 9. General Ingress Troubleshooting Workflow

```text
   Ingress returns 404 / wrong content / 502 / 503
                      |
                      ↓
       curl -i or curl -v: inspect response
(status, body, headers - do not trust Server alone)
                      |
       +--------------+------------------+
       ↓              ↓                  ↓
  Controller       Backend              502 / 503
  default 404      404                  upstream error
       |              |                  |
       ↓              ↓                  ↓
  Check host,      Routing may         Check Service,
  path, pathType,  have succeeded;     Service port,
  ingressClass,    backend may not     EndpointSlices,
  controller       serve received      readiness, Pod
  logs and events  path                listener and logs
       |              |
       ↓              ↓
  Verify the       Port-forward to the Service.
  matching rule    Test / and the prefixed path.
                      |
                      ↓
            Fix the path contract:
            - backend serves only /  → rewrite-target: /
            - backend needs suffix   → regex capture group /$N
                      |
                      ↓
        Verify all paths, including SUBPATHS.
        The simple rewrite discards the suffix.
                      |
                      ↓
        If annotations seem ignored:
        inspect events, controller logs, and
        nginx -T in the controller Pod.
```

The two questions that resolve many Ingress issues:

1. **Whose error is it?** Response headers and bodies provide clues, while controller access logs and backend logs provide stronger evidence. Port-forwarding helps isolate the backend from the Ingress path.
2. **What did the backend actually receive?** Backend request logs or a dedicated path-observation endpoint answer this. Every rewrite investigation becomes clearer once the received path is known.

---

## 10. Cleanup

Delete the lab namespace and its namespaced resources:

```bash
kubectl delete namespace ingress-lab
kubectl delete namespace ingress-nginx
```

The ingress-nginx installation also creates cluster-scoped resources such as an IngressClass, RBAC objects, and admission webhook configuration. Deleting only the `ingress-nginx` namespace does not necessarily remove those cluster-scoped resources.

Because this lab uses a dedicated kind cluster, the cleanest complete cleanup is to delete the cluster:

```bash
kind delete cluster --name ingress-lab
kind get clusters
```

If you intentionally keep the cluster and want to remove the controller installation instead, use the matching versioned kind deployment manifest to remove the resources, then verify that no ingress-nginx cluster-scoped resources remain. Do not assume that deleting the controller namespace removes every resource installed by the manifest.
