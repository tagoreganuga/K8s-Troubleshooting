# K8s Troubleshooting: Port Mania

## Table of Contents

- [1. Understand the Port Chain](#1-understand-the-port-chain)
- [2. Prepare Your Local kind Environment](#2-prepare-your-local-kind-environment)
- [3. The Four Port Fields](#3-the-four-port-fields)
- [4. Lab 1 - Deploy and Hit the Wall](#4-lab-1---deploy-and-hit-the-wall)
- [5. Lab 2 - Diagnose the Mismatch](#5-lab-2---diagnose-the-mismatch)
- [6. Lab 3 - Fix and Verify](#6-lab-3---fix-and-verify)
- [7. Lab 4 - The NodePort Leg and the Full Path](#7-lab-4---the-nodeport-leg-and-the-full-path)
- [8. General Port Troubleshooting Workflow](#8-general-port-troubleshooting-workflow)
- [9. Cleanup](#9-cleanup)

---

## 1. Understand the Port Chain

The app is deployed, the Pod is `Running`, the Service exists, but `curl` cannot retrieve the application response. Nothing may be crashing; traffic may simply be directed to a port where no process is listening.

A port mismatch is one common cause of an unreachable application, but it is not the only cause. DNS failures, NetworkPolicies, routing problems, firewalls, incorrect selectors, failed readiness checks, and application errors can also interrupt traffic.

```bash
# Normal in-cluster Service traffic:

In-cluster client
       |
       ↓
Service DNS / ClusterIP : Service port
       |
       ↓
Service dataplane
       |
       ↓
Pod IP : targetPort
       |
       ↓
Application listener

# External NodePort traffic:

External client
       |
       ↓
Node IP : nodePort
       |
       ↓
Service dataplane
       |
       ↓
Pod IP : targetPort
       |
       ↓
Application listener

# kubectl port-forward:

Local client
       |
       ↓
localhost : local port
       |
       ↓
kubectl port-forward
       |
       ↓
Selected Pod : resolved destination port
       |
       ↓
Application listener
```

A mismatch between the Service's `targetPort` and the application's actual listening port can make the application unreachable even when the Deployment and Service objects exist and the Pod is running. The classic mistake in this lab is a Service whose `targetPort` points to a port the application never opened.

| Broken area | Possible symptom |
|---|---|
| Service `port` vs. the port used by the client | Client connects to the wrong Service port; connection may be refused or fail |
| Service `targetPort` vs. application listen port | Connection refused, timeout, or failed request, depending on the path and network behaviour |
| `nodePort` vs. host mapping/firewall/client port | In-cluster access works, but external access fails |
| Application listens on `127.0.0.1` only | The application may respond inside its own network namespace, but Pod-IP/Service traffic cannot reach that loopback-only listener |

**Important:** `Running` describes the Pod phase; `Ready` describes whether the Pod is considered ready to receive traffic. Neither status alone proves that a client can successfully reach the application through every network path. A readiness probe can verify an application endpoint, but it does not prove that the Service, NodePort, firewall, or external load-balancer path is correct.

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

This lab uses a separate cluster so it does not interfere with other labs. The NodePort lab maps host port `30000` to port `30000` on the kind control-plane node. Save as `kind-config.yaml`:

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
kind create cluster --name port-lab --config kind-config.yaml
kind get clusters
kubectl cluster-info --context kind-port-lab
kubectl get nodes -o wide
```

Create a dedicated namespace:

```bash
kubectl create namespace port-lab
kubectl config set-context --current --namespace=port-lab
kubectl get namespace port-lab
```

### Build the app image

The labs use a small BusyBox-based web server. It writes the `MESSAGE` environment variable into its home page and listens on TCP port `3000`. 

Create a directory `env-app/` with a `Dockerfile`:

```dockerfile
FROM busybox:1.36
WORKDIR /www
CMD ["sh", "-c", "echo \"$MESSAGE\" > /www/index.html && exec httpd -f -p 3000 -h /www"]
```

Build and load the image into the kind cluster:

```bash
docker build -t port-lab/env-app:v1 env-app/
kind load docker-image port-lab/env-app:v1 --name port-lab
```

### Useful troubleshooting commands

```bash
# --- Service configuration ---
kubectl get service <name> -n port-lab -o wide
kubectl describe service <name> -n port-lab
kubectl get service <name> -n port-lab -o yaml

# --- Service backend addresses and destination ports ---
kubectl get endpoints <name> -n port-lab
kubectl get endpointslices -n port-lab -l kubernetes.io/service-name=<name>
kubectl describe endpointslice -n port-lab <endpointslice-name>

# --- Container port metadata (not proof of a listener) ---
kubectl get pod <pod-name> -n port-lab \
  -o jsonpath='{.spec.containers[*].ports}'; echo

# --- Actual listening sockets (if netstat is available) ---
kubectl exec <pod-name> -n port-lab -- netstat -lnt

# --- Test the application inside the Pod network namespace ---
kubectl exec <pod-name> -n port-lab -- wget -qO- http://127.0.0.1:3000

# --- Test through the Pod IP ---
POD_IP=$(kubectl get pod <pod-name> -n port-lab -o jsonpath='{.status.podIP}')
kubectl exec <pod-name> -n port-lab -- wget -qO- "http://$POD_IP:3000"

# --- In-cluster Service path ---
kubectl run curl-test -n port-lab --rm -i --restart=Never \
  --image=curlimages/curl:latest -- curl -sS --max-time 3 http://web-svc:80

# --- Port-forward to Service port 80; make a request from another terminal ---
kubectl port-forward -n port-lab svc/web-svc 3000:80

# --- Host-to-kind NodePort path ---
curl -sS --max-time 3 http://localhost:30000

# --- Fix the single-port Service translation ---
kubectl patch service web-svc -n port-lab --type=merge \
  -p '{"spec":{"ports":[{"name":"http","protocol":"TCP","port":80,"targetPort":3000,"nodePort":30000}]}}'

# --- Verify the Service endpoints after the fix ---
kubectl get endpoints web-svc -n port-lab
kubectl get endpointslices -n port-lab -l kubernetes.io/service-name=web-svc
```

**Key habit:** Do not trust a port number in YAML as proof that a process is listening. `containerPort` is metadata; `targetPort` configures the Service's destination. Compare the Service's resolved endpoint port with the application's real listening port and bind address, then test the access path that is failing.

---

## 3. The Four Port Fields

Keeping the names straight is essential for troubleshooting:

| Field | Where | Meaning | Mutable? |
|---|---|---|---|
| `containerPort` | Pod spec, under a container | Optional declarative metadata describing a port the container is expected to listen on; it does not create a listener or perform routing | Change it in the workload's Pod template; the controller creates replacement Pods as needed |
| `port` (Service) | Service spec | The port exposed by the Service and used by clients connecting to that Service | Yes, subject to Service API validation |
| `targetPort` (Service) | Service spec | The destination port on selected Pods; it can be a number or a named container port | Yes |
| `nodePort` (Service) | Service spec, `type: NodePort` or `LoadBalancer` | The port allocated on each node for NodePort access, within the configured NodePort range (default `30000–32767`) | Yes, subject to allocation and API validation |

Typical NodePort traffic flow:

```text
External client
       |
       ↓
Node IP : nodePort (30000)
       |
       ↓
Service dataplane
       |
       ↓
Selected Pod IP : targetPort (3000)
       |
       ↓
Application listener on TCP port 3000
```

For in-cluster traffic, a client normally connects to the Service DNS name and Service `port`, for example `http://web-svc:80`. The Service's dataplane then directs traffic to a selected Pod at the resolved `targetPort`.

Rules that prevent common mistakes:

- **`targetPort` must resolve to the application's actual listening port.** Do not assume it matches `containerPort`; that field is metadata and can be inaccurate.
- **Service `port` and `targetPort` can differ by design.** For example, clients use Service port `80`, while the application listens on Pod port `3000`.
- **A named `targetPort`** such as `targetPort: http` resolves to a container port named `http` in the selected Pod. Kubernetes uses the declared numeric port associated with that name. This avoids duplicating the number in the Service manifest, but it does not configure the application or prove that a process is listening on that port.
- **`kubectl port-forward svc/web-svc 3000:80`** uses Service port `80` to select a Pod and resolve the destination port, then forwards to that Pod. It does not test the normal ClusterIP Service dataplane in the same way as an in-cluster client connecting to the Service IP.
- **Use probes for their intended purpose.** A failed readiness probe marks the container unready and normally makes its Pod endpoint ineligible for normal Service traffic; `publishNotReadyAddresses` can alter this behavior. Failed liveness or startup probes can cause the container to be restarted. Ensure each probe uses the correct port and endpoint; a successful probe does not verify every Service or external network path.

---

## 4. Lab 1 - Deploy and Hit the Wall

### Scenario

Deploy the app and a Service with the classic mistake baked in: the container listens on port `3000`, but the Service's `targetPort` is `8000`. The resources can be created successfully even though the Service points to a port where the application is not listening.

### Step 1: The Deployment

Save as `01-web-app-deployment.yaml`. The image starts its HTTP server on port `3000`:

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: web-app
  namespace: port-lab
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
    spec:
      containers:
        - name: web-app
          image: port-lab/env-app:v1
          imagePullPolicy: IfNotPresent
          env:
            - name: MESSAGE
              value: "hello from port 3000"
          ports:
            - containerPort: 3000
              protocol: TCP
```

### Step 2: The Service with the mismatch

Save as `01-web-svc.yaml`. The Service exposes port `80` but forwards to port `8000`, where this application has no listener:

```yaml
apiVersion: v1
kind: Service
metadata:
  name: web-svc
  namespace: port-lab
spec:
  type: NodePort
  selector:
    app: web-app
  ports:
    - name: http
      protocol: TCP
      port: 80
      targetPort: 8000
      nodePort: 30000
```

### Step 3: Deploy and observe the false sense of health

```bash
kubectl apply -f 01-web-app-deployment.yaml
kubectl apply -f 01-web-svc.yaml
kubectl rollout status deployment/web-app -n port-lab
kubectl get all -n port-lab
```

Representative output (Pod name, IP, ClusterIP, and age will differ):

```text
NAME                           READY   STATUS    RESTARTS   AGE
pod/web-app-xxxxxxxxxx-xxxxx   1/1     Running   0          30s

NAME              TYPE       CLUSTER-IP     EXTERNAL-IP   PORT(S)         AGE
service/web-svc   NodePort   10.96.x.x      <none>        80:30000/TCP    30s
```

The Pod can be `Running` and `Ready`, and the Service can exist, even though the Service points to the wrong destination port. Now test the NodePort exposed through the kind host mapping:

```bash
curl -sS --max-time 3 http://localhost:30000
```

The exact curl error depends on where the connection fails. A connection to a Pod port with no listener commonly produces a connection-refused error; some paths or intermediaries can instead time out or return another error. Do not assume every environment will print `Empty reply from server`.

**What you learned:** Successful resource creation and a healthy-looking Pod do not prove application reachability. Verify the application with an actual request through the intended access path.

---

## 5. Lab 2 - Diagnose the Mismatch

### Scenario

Start with the failed request and work through the Service-to-Pod path. Use the Service's published endpoints, inspect the application's actual listener, and use port-forwarding as an additional diagnostic.

### Step 1: Check the endpoints

```bash
kubectl get endpoints web-svc -n port-lab
```

Representative output:

```text
NAME      ENDPOINTS          AGE
web-svc   10.244.0.5:8000    2m
```

The endpoint exists, which indicates that the Service currently has a selected endpoint. Notice the port: `10.244.0.5:8000`. The Service's resolved destination is port `8000` on that Pod. This output alone does not prove the application is listening there.

You can also inspect the modern EndpointSlice representation:

```bash
kubectl get endpointslices -n port-lab -l kubernetes.io/service-name=web-svc

# Describe the specific EndpointSlice returned above
kubectl describe endpointslice -n port-lab <endpointslice-name>
```

### Step 2: Ask the container what it actually listens on

```bash
POD=$(kubectl get pod -n port-lab -l app=web-app -o jsonpath='{.items[0].metadata.name}')
kubectl exec "$POD" -n port-lab -- netstat -lnt
```

Representative output (format varies by tool and image):

```text
Active Internet connections (only servers)
Proto Recv-Q Send-Q Local Address           Foreign Address         State
tcp        0      0 :::3000                 :::*                    LISTEN
```

The application listens on port **3000**, while the Service endpoint targets **8000**. That is the mismatch.

A listener bound only to `127.0.0.1:3000` is another possible problem: it accepts connections only through the Pod's loopback interface, not through the Pod IP. The example server in this lab listens on all interfaces; verify the actual bind address rather than inferring it from the port alone.

If `netstat` is unavailable in the container, do not assume the application is not listening. Use a suitable debugging container/image or another available tool to inspect sockets.

### Step 3: Confirm with port-forwarding

Start the port-forward:

```bash
kubectl port-forward -n port-lab svc/web-svc 3000:80
```

Representative output when the Service resolves the named/numbered destination to port `8000`:

```text
Forwarding from 127.0.0.1:3000 -> 8000
```

In a second terminal, send a request:

```bash
curl -sS --max-time 3 http://localhost:3000
```

The port-forward process may then print an error indicating that it could not connect to port `8000` in the selected Pod's network namespace. Exact log wording, file names, and line numbers vary by Kubernetes version.

Interpret the output carefully:

- `Forwarding from 127.0.0.1:3000 -> 8000` shows that local port `3000` is forwarded to the resolved Pod destination port `8000`.
- A subsequent `connect: connection refused` indicates that the connection to that destination port was refused inside the Pod network namespace.
- Port-forwarding selects a Pod and forwards to its resolved destination port; it is not a complete test of normal ClusterIP Service routing.

### Step 4: Rule the application itself in or out

```bash
kubectl exec "$POD" -n port-lab -- wget -qO- http://127.0.0.1:3000

# Get the Pod IP
POD_IP=$(kubectl get pod "$POD" -n port-lab -o jsonpath='{.status.podIP}')

# Test the application through the Pod IP
kubectl exec "$POD" -n port-lab -- wget -qO- "http://$POD_IP:3000"
```

The loopback test confirms that the application responds through `127.0.0.1`. The Pod-IP test checks whether the application is reachable through its Pod network interface. If loopback succeeds but the Pod-IP test fails, inspect the application's bind address. A listener bound only to `127.0.0.1` cannot accept connections addressed to the Pod IP.

Expected response:

```text
hello from port 3000
```

**What you learned:** Compare the Service's resolved endpoint port with the application's actual listening port. Endpoint/EndpointSlice inspection shows where the Service intends to send traffic; socket inspection shows what the process has opened. Port-forwarding can provide an additional diagnostic, but it does not replace testing the normal in-cluster Service path.

---

## 6. Lab 3 - Fix and Verify

### Scenario

Point the Service's `targetPort` at the port the application actually listens on, then verify the Service endpoint and each access path.

### Step 1: Fix the Service

For this single-port Service, use a JSON merge patch:

```bash
kubectl patch service web-svc -n port-lab --type=merge \
  -p '{"spec":{"ports":[{"name":"http","protocol":"TCP","port":80,"targetPort":3000,"nodePort":30000}]}}'
```

This patch replaces the Service's `spec.ports` list with the supplied one-port list. It is appropriate for this lab's single-port Service. For a multi-port Service, preserve every intended port entry when patching the list.

### Step 2: Verify the endpoints moved

```bash
kubectl get endpoints web-svc -n port-lab
kubectl get endpointslices -n port-lab -l kubernetes.io/service-name=web-svc
```

Representative Endpoints output:

```text
NAME      ENDPOINTS          AGE
web-svc   10.244.0.5:3000    5m
```

The endpoint now targets port `3000`, which matches the application's listening port. Confirm the EndpointSlice also reports the expected endpoint port.

### Step 3: Verify the full path

Test through the Service from inside the cluster:

```bash
kubectl run curl-test -n port-lab --rm -i --restart=Never \
  --image=curlimages/curl:latest -- curl -sS --max-time 3 http://web-svc:80
```

Expected response:

```text
hello from port 3000
```

Test through the NodePort from the host (using the kind host-port mapping):

```bash
curl -sS --max-time 3 http://localhost:30000
```

Expected response:

```text
hello from port 3000
```

Test through port-forwarding. Start this command and keep it running:

```bash
kubectl port-forward -n port-lab svc/web-svc 3000:80
```

In a second terminal:

```bash
curl -sS --max-time 3 http://localhost:3000
```

Expected response:

```text
hello from port 3000
```

The three tests validate different access paths: in-cluster Service traffic, NodePort traffic through the kind host mapping, and kubectl port-forwarding. They all reach the application after the Service's destination port is corrected.

### Step 4: Make the fix durable with a named port

Update the Deployment container port to include a name. In `01-web-app-deployment.yaml`, use:

```yaml
ports:
  - name: http
    containerPort: 3000
    protocol: TCP
```

Update the Service in `01-web-svc.yaml` to use the name:

```yaml
ports:
  - name: http
    protocol: TCP
    port: 80
    targetPort: http
    nodePort: 30000
```

Apply both updated manifests:

```bash
kubectl apply -f 01-web-app-deployment.yaml
kubectl apply -f 01-web-svc.yaml
kubectl rollout status deployment/web-app -n port-lab
kubectl get endpoints web-svc -n port-lab
kubectl get endpointslices -n port-lab -l kubernetes.io/service-name=web-svc
```

The Service resolves `targetPort: http` by finding the container port named `http` in the selected Pod. The name must match exactly. If you rename the container port, update the Service's `targetPort` name too. If you change only the numeric `containerPort` while keeping the name, the Service can resolve the new number, but the application must also be configured to listen on that new port.

**What you learned:** Named ports reduce duplicated numeric configuration; they do not make an incorrect application listener impossible. Keep the container port name, Service `targetPort`, and real application listener aligned.

---

## 7. Lab 4 - The NodePort Leg and the Full Path

### Scenario

The Service-to-Pod destination is fixed. Now break and fix the host-to-kind-node mapping leg. In this kind configuration, host port `30000` is mapped to port `30000` on the kind node container.

### Step 1: Change the Service nodePort

Change the Service's NodePort to `30001`, while the kind host mapping remains `30000`:

```bash
kubectl patch service web-svc -n port-lab --type=merge \
  -p '{"spec":{"ports":[{"name":"http","protocol":"TCP","port":80,"targetPort":"http","nodePort":30001}]}}'
```

Inspect the Service:

```bash
kubectl get svc web-svc -n port-lab
```

Representative output:

```text
NAME      TYPE       CLUSTER-IP     EXTERNAL-IP   PORT(S)          AGE
web-svc   NodePort   10.96.x.x      <none>        80:30001/TCP     8m
```

In-cluster traffic should still work because the Service `port` and `targetPort` are unchanged:

```bash
kubectl run curl-test -n port-lab --rm -i --restart=Never \
  --image=curlimages/curl:latest -- curl -sS --max-time 3 http://web-svc:80
```

Expected response:

```text
hello from port 3000
```

Now test the mapped host port:

```bash
curl -sS --max-time 3 http://localhost:30000 || echo UNREACHABLE
```

Expected result: the request to `localhost:30000` should fail to reach this Service because the kind host mapping forwards host port `30000` to the kind node's port `30000`, while the Service now exposes NodePort `30001`. This assumes no other Service or process is listening on the mapped port. The exact curl error depends on the environment.

This demonstrates the distinction between the Service's in-cluster path and the external host-to-node mapping. The Service's NodePort is not automatically changed when the kind `extraPortMappings` configuration remains unchanged.

### Step 2: Fix the outside leg

Restore the NodePort to `30000`:

```bash
kubectl patch service web-svc -n port-lab --type=merge \
  -p '{"spec":{"ports":[{"name":"http","protocol":"TCP","port":80,"targetPort":"http","nodePort":30000}]}}'
```

Test again:

```bash
curl -sS --max-time 3 http://localhost:30000
```

Expected response:

```text
hello from port 3000
```

In production clusters, similar external-only failures can be caused by firewall rules, security groups, routing, load-balancer configuration, or restrictions on the NodePort range. A correct Kubernetes Service definition alone does not guarantee that the external network path is open.

### Step 3: Trace the whole chain on a working setup

Verify each hop independently:

```bash
# 1. Application Pod and its declared container port
POD=$(kubectl get pod -n port-lab -l app=web-app -o jsonpath='{.items[0].metadata.name}')
kubectl get pod "$POD" -n port-lab -o jsonpath='{.spec.containers[*].ports}'; echo

# 2. Application's actual listening socket (if netstat is available)
kubectl exec "$POD" -n port-lab -- netstat -lnt

# 3. Test application through the Pod IP
POD_IP=$(kubectl get pod "$POD" -n port-lab -o jsonpath='{.status.podIP}')
kubectl exec "$POD" -n port-lab -- wget -qO- "http://$POD_IP:3000"

# 4. Service's resolved destination
kubectl get endpoints web-svc -n port-lab
kubectl get endpointslices -n port-lab -l kubernetes.io/service-name=web-svc

# 5. Service port and NodePort
kubectl get svc web-svc -n port-lab -o wide

# 6. In-cluster Service path
kubectl run curl-test -n port-lab --rm -i --restart=Never \
  --image=curlimages/curl:latest -- curl -sS --max-time 3 http://web-svc:80

# 7. Host-to-kind NodePort path
curl -sS --max-time 3 http://localhost:30000
```

For this lab, the configured Service-to-Pod port relationship is:

```text
Client
  |
  +--> Service port 80
          |
          +--> targetPort http
                    |
                    +--> Pod port 3000
                              |
                              +--> application listens on TCP 3000

External host path:
localhost:30000 --> kind node:30000 --> Service NodePort 30000
```

**What you learned:** A wrong `targetPort` affects the Service-to-Pod destination path. A mismatch between the NodePort and the host mapping can break host access while in-cluster Service access continues to work. Test each path independently instead of assuming that one successful test validates every path.

---

## 8. General Port Troubleshooting Workflow

```text
       Application unreachable; resources appear healthy
                            |
                            ↓
              Test the intended access paths
                            |
          +-----------------+------------------+
          |                 |                  |
          ↓                 ↓                  ↓
     In-cluster         Port-forward        External
     Service request    to Service port     NodePort/LB
          |                 |                  |
          +-----------------+------------------+
                            |
                            ↓
               Inspect Service and endpoints
                            |
              +-------------+--------------+
              |                            |
              ↓                            ↓
      No usable endpoints            Endpoints exist
              |                            |
              ↓                            ↓
    Check selector, Pod labels,      Compare endpoint port
    Pod readiness, and events        with actual listener
                                           |
                              +------------+------------+
                              |                         |
                              ↓                         ↓
                     Ports do not match       Ports match, still fails
                              |                         |
                              ↓                         ↓
                     Correct targetPort       Check bind address,
                     or named targetPort      NetworkPolicy, routing,
                                              app protocol, and logs
                                                        |
                                                        ↓
                                              If only external access fails,
                                              inspect NodePort, host mapping,
                                              firewall, and load balancer
                                                        |
                                                        ↓
                                              Retest every intended access path
```

A practical diagnostic sequence:

1. **Inspect the Service:** `kubectl describe service <svc> -n <namespace>` and `kubectl get service <svc> -n <namespace> -o yaml` show the selector, Service port, `targetPort`, and NodePort.
2. **Inspect endpoints:** `kubectl get endpoints <svc> -n <namespace>` and the matching EndpointSlices show selected backend addresses and destination ports. No usable endpoints can result from a selector mismatch, missing Pods, or endpoint readiness conditions. Inspect the Service selector, Pod labels, Pod readiness conditions, and EndpointSlice conditions (ready, serving, and terminating). Remember that an unset ready condition is not necessarily equivalent to false, and publishNotReadyAddresses can affect endpoint selection.
3. **Inspect the listener:** Check the real listening port and bind address inside the Pod. A declared `containerPort` is not proof of a listener.
4. **Test each path:** Test the Service from inside the cluster, port-forwarding separately, and the external NodePort/LoadBalancer path where applicable.
5. **Expand the investigation if ports match:** Check NetworkPolicies, DNS, routes, firewalls, application logs, protocol/TLS expectations, and the relevant load-balancer or Ingress configuration.

The most useful first comparison is the Service's resolved endpoint port versus the application's actual listening port. It quickly identifies a common `targetPort` mismatch, but it is not a complete diagnosis for every connectivity failure.

---

## 9. Cleanup

Delete the namespace and all resources inside it:

```bash
kubectl delete namespace port-lab
```

Delete the kind cluster when you no longer need it:

```bash
kind delete cluster --name port-lab
kind get clusters
```
