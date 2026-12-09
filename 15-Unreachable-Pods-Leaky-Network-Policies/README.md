# K8s Troubleshooting: Unreachable Pods, Leaky Network Policies

## Table of Contents

- [1. Understand NetworkPolicy Semantics](#1-understand-networkpolicy-semantics)
- [2. Prepare Your Local kind Environment](#2-prepare-your-local-kind-environment)
- [3. The Three Rules That Explain Every NetPol Bug](#3-the-three-rules-that-explain-every-netpol-bug)
- [4. Lab 1 - Build the Two-Namespace Scenario](#4-lab-1---build-the-two-namespace-scenario)
- [5. Lab 2 - The Leak: Frontend Reaches the Database](#5-lab-2---the-leak-frontend-reaches-the-database)
- [6. Lab 3 - Fix the QA Policies and Add Default-Deny](#6-lab-3---fix-the-qa-policies-and-add-default-deny)
- [7. Lab 4 - Staging: The Egress Deny-All Outage](#7-lab-4---staging-the-egress-deny-all-outage)
- [8. Lab 5 - Staging: The Empty NamespaceSelector](#8-lab-5---staging-the-empty-namespaceselector)
- [9. General NetworkPolicy Troubleshooting Workflow](#9-general-networkpolicy-troubleshooting-workflow)
- [10. Cleanup](#10-cleanup)

---

## 1. Understand NetworkPolicy Semantics

The design: in each of two namespaces (`qa-test` and `staging`), frontend may talk to API, and API may talk to the database. The intended in-cluster application paths are frontend → API → DB; direct frontend → DB access and unintended cross-namespace access must be blocked.

The observed reality: frontend connects straight to the database, pods in staging cannot reach anything, and cross-namespace probes succeed where they should fail. The policies *look* reasonable in YAML. The bugs are in semantics - three rules explain the surprises in this lab:

| Rule | Consequence |
|---|---|
| **Selectors in one `from` entry are AND; separate entries are OR** | `namespaceSelector: env=qa` and `podSelector: app=api` as *separate* entries means "any Pod in an `env=qa` namespace" OR "any `app=api` Pod in the policy's own namespace". The frontend matches the first entry, so it gets in. |
| **Policies are additive** | For a given Pod and direction, every NetworkPolicy selecting that Pod contributes allowed traffic. The effective allowed traffic is the union of those policies' rules. There is no deny-rule precedence. |
| **No policy selecting a Pod for a direction = non-isolated for that direction** | If no Ingress policy selects a Pod, its ingress is unrestricted by NetworkPolicy. If no Egress policy selects it, its egress is unrestricted by NetworkPolicy. |

For ordinary Pod-to-Pod traffic, the connection must be allowed by both sides: the source Pod's egress policy (if it is egress-isolated) and the destination Pod's ingress policy (if it is ingress-isolated). If either side is isolated and does not allow the connection, the connection is denied.

And the inverse trap: a policy with `policyTypes: [Ingress, Egress]` and no rules isolates every selected Pod for both directions and contributes no allowed traffic. Because policies are additive, another applicable policy can still allow traffic in either direction. If no other policy allows a connection, it is denied. This is an easy way to take down namespace connectivity.

**Important:** NetworkPolicies are enforced by the cluster's networking implementation, not by the API server. The API server validates and stores the objects; the networking implementation must enforce them. kind v0.24.0 introduced built-in NetworkPolicy support using the `kube-network-policies` component. kind v0.25.0 updated the component with a DNS fix. Use kind v0.25.0 or later for this lab, and verify enforcement on your actual cluster before continuing.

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

This lab uses a separate cluster so it does not interfere with other labs:

```bash
kind create cluster --name netpol-lab
kind get clusters
kubectl cluster-info --context kind-netpol-lab
kubectl get nodes -o wide
```

### Verify NetworkPolicy enforcement

kind v0.24.0 introduced built-in NetworkPolicy support using the kube-network-policies component. kind v0.25.0 updated the component with a DNS fix. Use kind v0.25.0 or later for this lab, and verify enforcement on your actual cluster before continuing.

```bash
kubectl create namespace netpol-check

kubectl run server -n netpol-check \
  --image=busybox:1.36 \
  --labels=app=server \
  --command -- sh -c 'mkdir -p /www && echo ok > /www/index.html && exec httpd -f -p 80 -h /www'

kubectl wait --for=condition=Ready pod/server -n netpol-check --timeout=90s

kubectl expose pod server -n netpol-check --name=server --port=80 --target-port=80

kubectl get endpointslice -n netpol-check

kubectl get endpointslice -n netpol-check \
  -l kubernetes.io/service-name=server -o yaml

kubectl wait --for=jsonpath='{.endpoints[0].conditions.ready}'=true \
  endpointslice -l kubernetes.io/service-name=server \
  -n netpol-check --timeout=60s

kubectl create -f - <<'EOF'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: deny-server-ingress
  namespace: netpol-check
spec:
  podSelector:
    matchLabels:
      app: server
  policyTypes:
    - Ingress
EOF

kubectl run client -n netpol-check \
  --rm -it --restart=Never \
  --image=busybox:1.36 \
  -- wget -q -T 3 -O- http://server.netpol-check.svc.cluster.local
```

Expected: the client cannot retrieve the page; with common implementations, `wget` reports a timeout. Exact error text and timing can vary by networking implementation. If the page downloads successfully, do not continue assuming NetworkPolicy enforcement works. Check the kind version and networking implementation; use a supported NetworkPolicy-capable implementation if necessary. For an external CNI installation, follow that CNI's current kind installation instructions and configure kind to disable its default CNI where the CNI guide requires it (for example, `networking.disableDefaultCNI: true`). Do not blindly combine CNI installation instructions.

Clean up the check:

```bash
kubectl delete namespace netpol-check
```

### Create and label the namespaces

The policies select namespaces by label (`env=qa`, `env=staging`), so label them before applying the policies:

```bash
kubectl create namespace qa-test
kubectl create namespace staging
kubectl label namespace qa-test env=qa
kubectl label namespace staging env=staging
kubectl get namespaces --show-labels | grep -E 'qa-test|staging'
```

### Useful troubleshooting commands

```bash
# --- Enumerate policies ---
kubectl get netpol -A
kubectl get netpol -n <namespace>
kubectl get netpol <name> -n <namespace> -o yaml
kubectl describe netpol <name> -n <namespace>

# --- Inspect Pod and namespace labels ---
kubectl get pod <pod> -n <namespace> --show-labels
kubectl get ns --show-labels
kubectl label namespace staging env=staging --overwrite

# --- Inspect Services and their selected backends ---
kubectl get svc -n <namespace>
kubectl get endpointslice -n <namespace>
kubectl get pods -n <namespace> --show-labels

# --- Connectivity probes ---
kubectl exec <pod> -n qa-test -- wget -q -T 2 -O- http://api-svc/
kubectl exec <pod> -n qa-test -- wget -q -T 2 -O- http://db-svc:3306/
kubectl exec <pod> -n qa-test -- wget -q -T 2 -O- http://db-svc.staging.svc.cluster.local:3306/
kubectl exec <pod> -n staging -- nslookup db-svc

# --- Fix the OR leak: one peer entry, both selectors (AND) ---
kubectl patch netpol db-np -n qa-test --type=merge -p '
spec:
  ingress:
    - from:
        - namespaceSelector:
            matchLabels: {env: qa}
          podSelector:
            matchLabels: {app: api}'

# --- Fix the deny-all outage: remove Egress from policyTypes ---
kubectl patch netpol test-np -n staging --type=merge -p '
spec:
  podSelector: {}
  policyTypes: ["Ingress"]'

# --- Default-deny ingress for every Pod in a namespace ---
kubectl create -f - <<'EOF'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny-ingress
  namespace: qa-test
spec:
  podSelector: {}
  policyTypes:
    - Ingress
EOF

# --- Check networking components (then run the enforcement probe) ---
kubectl get pods -n kube-system -o wide
kubectl get nodes -o wide
```

**Key habit:** Never assume connectivity is correct just by reviewing NetworkPolicy YAML. After every NetworkPolicy change, immediately run at least two connectivity tests:

- **Allowed path:** Verify that traffic that should be permitted still works.
- **Blocked path:** Verify that traffic that should be denied is actually blocked.

---

## 3. The Three Rules That Explain Every NetPol Bug

Applied to the `db-np` policy in this lab, showing exactly how the leak happens:

```yaml
# LEAKY - two separate "from" entries = OR
ingress:
  - from:
      - namespaceSelector:
          matchLabels: {env: qa}      # entry 1: any Pod in any env=qa namespace
      - podSelector:
          matchLabels: {app: api}     # entry 2: app=api Pods in this policy's namespace
```

```yaml
# CORRECT - one entry, two selectors = AND
ingress:
  - from:
      - namespaceSelector:
          matchLabels: {env: qa}      # must be in an env=qa namespace
        podSelector:
          matchLabels: {app: api}     # AND must be an app=api Pod
```

The indentation *is* the boolean logic: a single list item containing both selectors is a conjunction; two separate list items are a disjunction. The frontend Pod (`app=frontend`, living in an `env=qa` namespace) fails the `app=api` selector but passes the first namespace-only entry - so the leaky version admits it.

The other two rules in the same lab:

- `test-np` with `podSelector: {}` and `policyTypes: [Ingress, Egress]` and no rules selects every Pod in the namespace and isolates both directions. It contributes no allowed traffic; other applicable policies can still allow specific connections because NetworkPolicies are additive.
- `namespaceSelector: {}` matches **every namespace**. When combined with `podSelector: {matchLabels: {app: api}}` in the same peer entry, it matches `app=api` Pods from every namespace.

Remember: `podSelector` by itself in a peer entry selects Pods in the **same namespace as the NetworkPolicy**. `namespaceSelector` plus `podSelector` in the same peer entry selects matching Pods in matching namespaces.

---

## 4. Lab 1 - Build the Two-Namespace Scenario

### Scenario

Deploy the same three-tier setup in `qa-test` and `staging`: a database listening on TCP 3306, an API serving HTTP on port 80, and a frontend HTTP server on port 8080 that acts as both the test client and a target for the default-deny ingress test. Then add the deliberately leaky policies.

### Step 1: The apps

A generic manifest generator keeps both namespaces identical. The database stand-in serves a small HTTP test page on TCP port 3306. The API is a tiny HTTP server on port 80, and the frontend serves a test page on port 8080. The DB stand-in verifies network reachability on port 3306; it does not implement the MySQL protocol.

```bash
cat > 01-apps-gen.sh <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

NS=$1

cat <<YO
apiVersion: apps/v1
kind: Deployment
metadata:
  name: db
  namespace: $NS
  labels: {app: db}
spec:
  replicas: 1
  selector: {matchLabels: {app: db}}
  template:
    metadata: {labels: {app: db}}
    spec:
      containers:
        - name: db
          image: busybox:1.36
          command: ["sh", "-c", "mkdir -p /www && echo db-ok > /www/index.html && exec httpd -f -p 3306 -h /www"]
          ports:
            - name: http
              containerPort: 3306
              protocol: TCP
---
apiVersion: v1
kind: Service
metadata:
  name: db-svc
  namespace: $NS
spec:
  selector: {app: db}
  ports: [{name: http, port: 3306, targetPort: 3306, protocol: TCP}]
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: api
  namespace: $NS
  labels: {app: api}
spec:
  replicas: 1
  selector: {matchLabels: {app: api}}
  template:
    metadata: {labels: {app: api}}
    spec:
      containers:
        - name: api
          image: busybox:1.36
          command: ["sh", "-c", "mkdir -p /www && echo api-ok > /www/index.html && exec httpd -f -p 80 -h /www"]
          ports:
            - name: http
              containerPort: 80
              protocol: TCP
---
apiVersion: v1
kind: Service
metadata:
  name: api-svc
  namespace: $NS
spec:
  selector: {app: api}
  ports: [{name: http, port: 80, targetPort: 80, protocol: TCP}]
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: frontend
  namespace: $NS
  labels: {app: frontend}
spec:
  replicas: 1
  selector: {matchLabels: {app: frontend}}
  template:
    metadata: {labels: {app: frontend}}
    spec:
      containers:
        - name: frontend
          image: busybox:1.36
          command: ["sh", "-c", "mkdir -p /www && echo frontend-ok > /www/index.html && exec httpd -f -p 8080 -h /www"]
          ports:
            - name: http
              containerPort: 8080
              protocol: TCP
---
apiVersion: v1
kind: Service
metadata:
  name: frontend-svc
  namespace: $NS
spec:
  selector: {app: frontend}
  ports: [{name: http, port: 80, targetPort: 8080, protocol: TCP}]
YO
EOF

chmod +x 01-apps-gen.sh

./01-apps-gen.sh qa-test | kubectl apply -f -
./01-apps-gen.sh staging | kubectl apply -f -

kubectl wait --for=condition=Available deployment --all -n qa-test --timeout=120s
kubectl wait --for=condition=Available deployment --all -n staging --timeout=120s
kubectl get pods,svc -n qa-test
kubectl get pods,svc -n staging
```

Wait for both namespace deployments to become Available before continuing. `kubectl wait` is more reliable than watching only one Pod because each namespace contains three Deployments.

### Step 2: The leaky policies (as deployed in the scenario)

Save as `02-netpols-leaky.yaml` - the deliberate bugs are flagged in comments:

```yaml
# qa-test: db policy - BUG: two "from" entries = OR
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: db-np
  namespace: qa-test
spec:
  podSelector:
    matchLabels:
      app: db
  policyTypes: ["Ingress"]
  ingress:
    - from:
        - namespaceSelector:
            matchLabels:
              env: qa
        - podSelector:
            matchLabels:
              app: api
---
# qa-test: api policy - only frontend may call the API
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: frontend-api-np
  namespace: qa-test
spec:
  podSelector:
    matchLabels:
      app: api
  policyTypes: ["Ingress"]
  ingress:
    - from:
        - podSelector:
            matchLabels:
              app: frontend
---
# staging: db policy - BUG: namespaceSelector matches ALL namespaces
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: db-np
  namespace: staging
spec:
  podSelector:
    matchLabels:
      app: db
  policyTypes: ["Ingress"]
  ingress:
    - from:
        - namespaceSelector: {}
          podSelector:
            matchLabels:
              app: api
---
# staging: api policy - only frontend may call the API
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: frontend-api-np
  namespace: staging
spec:
  podSelector:
    matchLabels:
      app: api
  policyTypes: ["Ingress"]
  ingress:
    - from:
        - podSelector:
            matchLabels:
              app: frontend
---
# staging: test-np - BUG: isolates BOTH directions for ALL Pods
# It contributes no allow rules; other applicable policies remain additive.
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: test-np
  namespace: staging
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
```

Apply and inspect:

```bash
kubectl apply -f 02-netpols-leaky.yaml
kubectl get networkpolicies -A
```

Representative output:

```text
NAMESPACE   NAME               POD-SELECTOR   AGE
qa-test     db-np              app=db         10s
qa-test     frontend-api-np    app=api        10s
staging     db-np              app=db         10s
staging     frontend-api-np    app=api        10s
staging     test-np            <none>         10s
```

**What you built:** Two identical app stacks, one API ingress policy per namespace, and three defective policies - the OR leak, the empty `namespaceSelector`, and the double deny-all. The next labs test, diagnose, and fix each one.

---

## 5. Lab 2 - The Leak: Frontend Reaches the Database

### Scenario

Verify the `qa-test` namespace behaves as designed - then catch the frontend talking to the database and trace the leak to the OR semantics.

### Step 1: The allowed path works

```bash
FE=$(kubectl get pod -n qa-test -l app=frontend -o jsonpath='{.items[0].metadata.name}')
kubectl exec "$FE" -n qa-test -- wget -q -T 2 -O- http://api-svc/
```

Expected output:

```text
api-ok
```

Frontend → API is permitted by `frontend-api-np` and works.

### Step 2: The forbidden path also works - the leak

```bash
kubectl exec "$FE" -n qa-test -- wget -q -T 2 -O- http://db-svc:3306/
```

Expected output:

```text
db-ok
```

The frontend successfully retrieved the database stand-in's HTTP test page. This proves that the frontend can reach the DB stand-in on TCP port 3306 and complete an HTTP request. The design says this connection must be blocked.

### Step 3: Trace why the DB policy allows it

```bash
kubectl get netpol db-np -n qa-test -o yaml
```

Read the `ingress.from` list:

```yaml
ingress:
  - from:
      - namespaceSelector:
          matchLabels:
            env: qa
      - podSelector:
          matchLabels:
            app: api
```

Two separate list entries: **OR**. The frontend Pod lives in `qa-test` - a namespace carrying the `env=qa` label - so it satisfies entry 1 regardless of its own Pod labels. The `app=api` selector is a separate alternative; it does not narrow the namespace selector. Confirm the namespace label:

```bash
kubectl get namespace qa-test --show-labels
```

Representative output:

```text
NAME      STATUS   AGE   LABELS
qa-test   Active   ...   env=qa,kubernetes.io/metadata.name=qa-test
```

**What you learned:** The leak was visible in the YAML - two separate `from` entries - but only meaningful once traced to a concrete source Pod. For an ingress rule, check whether the source matches at least one peer entry **and** whether the destination port matches the rule. A matching peer alone is not sufficient if the rule restricts ports.

---

## 6. Lab 3 - Fix the QA Policies and Add Default-Deny

### Scenario

Convert the OR into the intended AND, verify the leak is closed, and then harden the namespace with default-deny ingress so unlisted Pods cannot receive inbound connections.

### Step 1: Fix the AND semantics

Apply the corrected DB policy:

```bash
kubectl patch netpol db-np -n qa-test --type=merge -p '
spec:
  ingress:
    - from:
        - namespaceSelector:
            matchLabels:
              env: qa
          podSelector:
            matchLabels:
              app: api'
```

Note the indentation: `podSelector` is now at the **same level** as `namespaceSelector` inside one peer entry - conjunction. The policy still selects the DB Pods and still allows ingress on all ports because no `ports` restriction is specified.

### Step 2: Verify both paths

```bash
# Blocked path must fail
kubectl exec "$FE" -n qa-test -- wget -q -T 2 -O- http://db-svc:3306/

# Allowed path must still work
AP=$(kubectl get pod -n qa-test -l app=api -o jsonpath='{.items[0].metadata.name}')
kubectl exec "$AP" -n qa-test -- wget -q -T 2 -O- http://db-svc:3306/
```

For the blocked command, expect a non-zero exit status. For the allowed command, expect:

```text
db-ok
```

Only `app=api` Pods in an `env=qa` namespace match the DB ingress peer. The frontend no longer matches. A timeout is common when the CNI drops a disallowed packet, but do not treat timeout as a universal NetworkPolicy signature; verify the result against the expected access matrix.

### Step 3: Add default-deny ingress

Before this policy, the frontend Pods had no policy selecting them for ingress, so they were non-isolated for ingress. Lock down ingress for every Pod in `qa-test`:

```bash
kubectl create -f - <<'EOF'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny-ingress
  namespace: qa-test
spec:
  podSelector: {}
  policyTypes:
    - Ingress
EOF
```

This policy selects every Pod in `qa-test` and adds no ingress allow rules. It does **not** deny egress. Existing allow rules remain effective because NetworkPolicies are additive; this policy does not override them.

Verify the allowed and blocked paths:

```bash
# Set the Pod names
FE=$(kubectl get pod -n qa-test -l app=frontend -o jsonpath='{.items[0].metadata.name}')
AP=$(kubectl get pod -n qa-test -l app=api -o jsonpath='{.items[0].metadata.name}')

# Frontend -> API remains allowed
kubectl exec "$FE" -n qa-test -- wget -q -T 2 -O- http://api-svc/

# Frontend -> DB remains blocked
kubectl exec "$FE" -n qa-test -- wget -q -T 2 -O- http://db-svc:3306/

# API -> frontend must be blocked
kubectl exec "$AP" -n qa-test -- wget -q -T 2 -O- http://frontend-svc/
```

The frontend has a real HTTP listener on port 8080, exposed by `frontend-svc` on port 80. Therefore, the last test would connect if ingress were allowed; its failure now demonstrates the default-deny ingress policy is filtering the connection.

**What you learned:** One indentation level separated the leaky policy from the correct one. Default-deny plus explicit additive allow rules is a common production pattern. With `default-deny-ingress` in place, every current and future Pod in the namespace is ingress-isolated unless an applicable policy allows the connection.

**Scope reminder:** This lab demonstrates ingress controls. It does not implement a complete egress allowlist. If the security requirement is also to restrict what frontend and API Pods can initiate outbound connections to, create explicit Egress policies and allow required destinations such as DNS.

---

## 7. Lab 4 - Staging: The Egress Deny-All Outage

### Scenario

In staging, API-to-DB connectivity and DNS resolution fail. The culprit is `test-np`, an empty policy that isolates both directions for every Pod. Diagnose and fix the unintended Egress isolation.

### Step 1: Observe the outage

First get the API Pod and the DB Service ClusterIP:

```bash
AP=$(kubectl get pod -n staging -l app=api -o jsonpath='{.items[0].metadata.name}')
DB_IP=$(kubectl get svc db-svc -n staging -o jsonpath='{.spec.clusterIP}')
echo "$DB_IP"
```

Test the DB connection by IP so the result does not depend on DNS:

```bash
kubectl exec "$AP" -n staging -- wget -q -T 2 -O- "http://$DB_IP:3306/"
```

Expected result: wget fails with a non-zero exit status because the connection cannot complete. The exact error message depends on the networking implementation.

Now test DNS separately:

```bash
kubectl exec "$AP" -n staging -- nslookup db-svc
```

Representative output:

```text
;; connection timed out; no servers could be reached
```

Even the API's allowed application path fails, and DNS is also unavailable. When name resolution and outbound connections both fail, investigate egress isolation as well as ingress.

### Step 2: Find the policy selecting the API Pod

```bash
kubectl get netpol -n staging
```

Representative output:

```text
NAME               POD-SELECTOR   AGE
db-np              app=db         10m
frontend-api-np    app=api        10m
test-np            <none>         10m
```

`test-np` selects **all** Pods because `podSelector: {}` is an empty selector:

```bash
kubectl get netpol test-np -n staging -o yaml
```

Relevant policy fields:

```yaml
spec:
  podSelector: {}
  policyTypes:
    - Ingress
    - Egress
```

`policyTypes` includes **Egress** with **no egress rules**. The policy isolates Egress for every selected Pod and contributes no egress allow rules. In this lab, no other applicable Egress policy allows these connections, so ordinary outbound traffic—including DNS queries to the cluster DNS Service and the API's connection to the DB Service—is denied. The same policy also isolates ingress and contributes no ingress allows. However, `db-np` and `frontend-api-np` can still allow their explicitly permitted ingress paths. The immediate outage in this lab is caused by Egress isolation: `test-np` provides no egress allow rules.

### Step 3: Fix - deny ingress only

The intended role of `test-np` was default-deny for ingress. Remove Egress from `policyTypes`:

```bash
kubectl patch netpol test-np -n staging --type=merge -p '
spec:
  podSelector: {}
  policyTypes:
    - Ingress'
```

The `test-np` policy now isolates ingress only. It no longer isolates egress, so egress is unrestricted by NetworkPolicy unless another Egress policy selects a Pod.

### Step 4: Verify recovery

```bash
# DNS resolution should work again
kubectl exec "$AP" -n staging -- nslookup db-svc

# API -> DB should work
kubectl exec "$AP" -n staging -- wget -q -T 2 -O- http://db-svc:3306/
```

Expected output from the final command:

```bash
db-ok
```

Optional external-egress test (requires the cluster to have outbound internet access):

```bash
kubectl exec "$AP" -n staging -- wget -q -T 5 -O- http://example.com >/dev/null \
  && echo "external egress OK"
```

DNS resolves and the API reaches the database. The optional external test is not required to prove the NetworkPolicy fix; external connectivity can fail for reasons unrelated to NetworkPolicy, such as a restricted environment, proxy requirements, or unavailable internet access.

**What you learned:** `policyTypes` declares which directions the policy isolates; an isolated direction with no matching allow rules is denied. `[Ingress, Egress]` with no rules is a full isolation policy for selected Pods. When connectivity fails, especially when DNS also fails, inspect every policy selecting the source Pod for Egress isolation and every policy selecting the destination Pod for Ingress isolation.

---

## 8. Lab 5 - Staging: The Empty NamespaceSelector

### Scenario

With staging functional again, test its cross-namespace boundary. The staging `db-np` has `namespaceSelector: {}` - which matches every namespace - so an `app=api` Pod in QA can reach the staging database when it should not.

### Step 1: The cross-namespace probe

**Important:** The staging DB policy combines `namespaceSelector: {}` and `podSelector: app=api` in the **same** peer entry. It allows API Pods from any namespace; it does not allow every Pod from every namespace. Therefore, run this test from the **QA API Pod**, not the QA frontend Pod.

```bash
QA_AP=$(kubectl get pod -n qa-test -l app=api -o jsonpath='{.items[0].metadata.name}')

kubectl exec "$QA_AP" -n qa-test -- wget -q -T 2 -O- http://db-svc.staging.svc.cluster.local:3306/
```

Expected output while the policy is still leaky:

```text
db-ok
```

The connection succeeds because the QA API Pod has `app=api`, and the staging DB policy currently accepts matching API Pods from **any** namespace.

An unqualified `db-svc` name resolves within the caller's own namespace. Use the FQDN `db-svc.staging.svc.cluster.local` to target the staging Service from QA. DNS resolution identifies the destination; it does not grant network access.

Inspect the staging policy:

```yaml
# staging db-np - the bug
ingress:
  - from:
      - namespaceSelector: {}          # matches ALL namespaces
        podSelector:
          matchLabels:
            app: api
```

`namespaceSelector: {}` selects every namespace. The AND with `app=api` is real - but "API Pods from any namespace" is broader than "staging API Pods".

### Step 2: Fix - pin the namespace label

```bash
kubectl patch netpol db-np -n staging --type=merge -p '
spec:
  ingress:
    - from:
        - namespaceSelector:
            matchLabels:
              env: staging
          podSelector:
            matchLabels:
              app: api'
```

The namespace label `env=staging` was applied in Section 2. The peer now matches only `app=api` Pods inside namespaces carrying that label.

### Step 3: Verify both sides of the boundary

```bash
# Cross-namespace QA API -> staging DB must fail
kubectl exec "$QA_AP" -n qa-test -- wget -q -T 2 -O- http://db-svc.staging.svc.cluster.local:3306/

# Staging's own API Pod must still reach the staging DB
AP=$(kubectl get pod -n staging -l app=api -o jsonpath='{.items[0].metadata.name}')
kubectl exec "$AP" -n staging -- wget -q -T 2 -O- http://db-svc:3306/
```

The first command should fail with a non-zero exit status. The second should return `db-ok`.

The namespace boundary is now enforced for this DB ingress rule: only `app=api` Pods in namespaces labelled `env=staging` match the allowed peer.

Set the staging frontend variable before running the matrix:

```bash
FE_STAGING=$(kubectl get pod -n staging -l app=frontend -o jsonpath='{.items[0].metadata.name}')
```

### Step 4: The full design matrix

With every fix applied, verify the intended application paths. Run each command from the source Pod shown:

```bash
# QA frontend -> QA API
kubectl exec "$FE" -n qa-test -- wget -q -T 2 -O- http://api-svc/

# QA frontend -> QA DB
kubectl exec "$FE" -n qa-test -- wget -q -T 2 -O- http://db-svc:3306/

# QA API -> QA DB
kubectl exec "$QA_AP" -n qa-test -- wget -q -T 2 -O- http://db-svc:3306/

# QA API -> staging DB
kubectl exec "$QA_AP" -n qa-test -- wget -q -T 2 -O- http://db-svc.staging.svc.cluster.local:3306/

# Staging API -> staging DB
kubectl exec "$AP" -n staging -- wget -q -T 2 -O- http://db-svc:3306/

# Staging frontend -> staging API
kubectl exec "$FE_STAGING" -n staging -- wget -q -T 2 -O- http://api-svc/

# Staging frontend -> staging DB
kubectl exec "$FE_STAGING" -n staging -- wget -q -T 2 -O- http://db-svc:3306/
```

Run every row after any policy change. A Pod's `Running` or `Ready` status does not prove that its network paths match the intended design.

**What you learned:** Three bug classes covered the incident: OR where AND was meant (QA), deny-all where deny-ingress was meant (staging), and all namespaces where one namespace was meant (staging). These policy objects can be accepted and show up normally in `kubectl get`; traffic tests are required to verify their actual effect.

---

## 9. General NetworkPolicy Troubleshooting Workflow

```text
    Connectivity is broken (or allowed when it should be blocked)
                              |
                              ↓
          Identify the source Pod and destination Pod
            Check their labels and namespace labels
                              |
                              ↓
            Enumerate policies selecting each Pod
              kubectl get netpol -n <namespace>
    Inspect every policy that selects the source or destination
                              |
               +--------------+--------------+
               |                             |
               ↓                             ↓
       Connection is blocked          Connection is allowed
       but should work                but should be blocked
               |                             |
               ↓                             ↓
       1. Check source egress         1. Check destination ingress
          isolation and rules           policies and rules
       2. Check destination           2. For each from/to peer,
          ingress isolation              check whether the source
          and rules                      matches at least one entry
       3. Check empty rule lists      3. Check separate peer entries
          and policyTypes                (OR) versus selectors in
       4. Check DNS egress if            one peer (AND)
          name resolution fails       4. Check namespaceSelector: {}
               |                             |
               ↓                             ↓
       Add the required allow         Narrow overly broad peers;
       rules for the isolated         combine selectors in one
       direction                      peer when AND is intended
               |                             |
               +--------------+--------------+
                              |
                              ↓
                  Verify with real probes:
         required path succeeds; forbidden path fails
                              |
                              ↓
       Run the complete regression matrix after the change
       Confirm that the CNI actually enforces NetworkPolicies
```

Two habits resolve most NetworkPolicy issues:

1. **Read policies as logic, not intent.** Indentation decides AND/OR; `policyTypes` decides which direction is isolated; `{}` can mean "select all". Check both source egress and destination ingress.
2. **Prove with traffic.** A policy being accepted by the API server does not prove that the networking implementation enforces it. Test allowed and forbidden paths from the correct source Pods. `wget -q -T 2 -O-` verifies that the HTTP test endpoint is reachable and returns a response; it does not test the MySQL protocol.

---

## 10. Cleanup

Delete the lab namespaces and all resources inside them:

```bash
kubectl delete namespace qa-test
kubectl delete namespace staging
```

Delete the kind cluster when you no longer need it:

```bash
kind delete cluster --name netpol-lab
kind get clusters
```
