# K8s Troubleshooting: Interns Can See Our Secrets

## Table of Contents

- [1. Understand the Problem: RBAC Leaks](#1-understand-the-problem-rbac-leaks)
- [2. Prepare Your Local kind Environment](#2-prepare-your-local-kind-environment)
- [3. How RBAC Decisions Are Made](#3-how-rbac-decisions-are-made)
- [4. Lab 1 - Build the Scenario](#4-lab-1---build-the-scenario)
- [5. Lab 2 - The Intern Can Read Secrets](#5-lab-2---the-intern-can-read-secrets)
- [6. Lab 3 - Find the Leak](#6-lab-3---find-the-leak)
- [7. Lab 4 - Remediate and Verify](#7-lab-4---remediate-and-verify)
- [8. Lab 5 - Audit the Whole Cluster for Similar Leaks](#8-lab-5---audit-the-whole-cluster-for-similar-leaks)
- [9. General RBAC Troubleshooting Workflow](#9-general-rbac-troubleshooting-workflow)
- [10. Cleanup](#10-cleanup)

---

## 1. Understand the Problem: RBAC Leaks

The report: interns, who were granted read-only access to Pod listings in `staging`, can read Secrets in the `top-secret` namespace. Nobody wrote a Role that grants that. Yet `kubectl auth can-i get secrets -n top-secret --as=Bob --as-group=interns` answers `yes`.

This is the classic RBAC leak shape: **the narrow Role is innocent; a wide ClusterRoleBinding grants the group more than anyone noticed.**

| What people check | What is often missed |
|---|---|
| The Role in the namespace (`intern-role` - looks correct) | **ClusterRoleBindings** - cluster-wide, easy to forget, often edited by hand "just temporarily" |
| The RoleBinding in the namespace (`interns-rolebinding` - looks correct) | The *subjects list* of a ClusterRoleBinding: an extra group added months ago for a deadline and never removed |
| Whether users can do their jobs | Whether users can do **more** than their jobs (over-privilege) |

Three properties of RBAC that make this scenario possible:

- **Permissions are additive.** For a namespaced request, Kubernetes evaluates applicable RoleBindings in the target namespace and applicable ClusterRoleBindings. A RoleBinding in another namespace does not grant access to the target namespace. There is no deny rule in Kubernetes RBAC - a narrower Role cannot cancel permissions granted by another binding.
- **ClusterRoleBindings are cluster-wide.** A binding applies the referenced ClusterRole's rules across namespaces and to covered cluster-scoped resources. It does not grant permissions beyond the rules defined by that ClusterRole.
- **Groups are just strings.** A binding listing group `interns` applies to users whose authenticated group membership includes that exact group name. One extra line in a subjects list can silently enlarge an entire team's access.

**Important:** The fix is to remove the over-privileged subject from the wide binding - and the follow-up is an audit, because a cluster that accumulated one binding like this may have more.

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
kind create cluster --name rbac-lab
kind get clusters
kubectl cluster-info --context kind-rbac-lab
kubectl get nodes -o wide
```

### Why impersonation makes this lab possible without user certificates

Real users ("Bob" in the interns group) normally authenticate through an identity provider or client certificates, and the authenticator supplies their username and group memberships.

The lab uses **impersonation** instead - a feature where an authorized caller asks the API server to evaluate a request as if it came from another user or group:

```bash
kubectl auth can-i get pods -n staging --as=Bob --as-group=interns
```

This requires no certificate for Bob. Your current identity must be authorized to impersonate the requested user and groups; the API server then evaluates the request using that impersonated identity. This is also useful when auditing real user permissions in production, provided your account has the required impersonation permissions.

### Create namespaces

The scenario needs the ordinary `staging` namespace and a sensitive `top-secret` namespace:

```bash
kubectl create namespace staging
kubectl create namespace top-secret
kubectl get namespaces staging top-secret
```

### Useful troubleshooting commands

```bash
# --- Impersonation checks (the core tool) ---
kubectl auth can-i get pods -n staging --as=Bob --as-group=interns
kubectl auth can-i get secrets -n top-secret --as=Bob --as-group=interns
kubectl auth can-i create deployments -n staging --as=Bob --as-group=interns

# --- Review permissions in a specific namespace ---
kubectl auth can-i --list -n staging --as=Bob --as-group=interns
kubectl auth can-i --list -n top-secret --as=Bob --as-group=interns

# --- Check a cluster-scoped resource explicitly ---
kubectl auth can-i list nodes --as=Bob --as-group=interns

# --- Verbosity: see the API call behind the check ---
kubectl auth can-i get secrets -n top-secret --as=Bob --as-group=interns -v=8

# --- Find every binding that includes a group ---
kubectl get rolebindings,clusterrolebindings -A -o json \
  | jq -r '.items[]
      | select(.subjects != null)
      | select(any(.subjects[]; .kind == "Group" and .name == "interns"))
      | "\(.kind)\t\(.metadata.name)\t\(.metadata.namespace // "cluster-wide")"'

# --- Read a binding and its role's actual rules ---
kubectl get clusterrolebinding developers-binding -o yaml
kubectl get clusterrole developer-role -o yaml
kubectl get role intern-role -n staging -o yaml

# --- Edit a binding safely ---
kubectl edit clusterrolebinding developers-binding

# --- Audit: wildcard ClusterRoles ---
kubectl get clusterroles -o json | jq -r '
  .items[]
  | select(any(.rules[]?;
      ((.apiGroups // []) | index("*")) and
      ((.resources // []) | index("*")) and
      ((.verbs // []) | index("*"))))
  | .metadata.name'

# --- Audit: list all cluster-wide bindings and their subjects ---
kubectl get clusterrolebindings -o json | jq -r '
  .items[] |
  "\(.metadata.name)\t\(.roleRef.name)\t\([.subjects[]?.name] | join(","))"'

# --- Audit: list namespace-scoped RoleBindings ---
kubectl get rolebindings -A -o wide
```

**Key habit:** Answer permission questions with `kubectl auth can-i`, never from memory of the YAML. The API server evaluates the applicable authorization rules. For an access review, check each relevant namespace and use specific `can-i` commands for cluster-scoped resources; do not treat one `--list` output as a cluster-wide permission dump.

---

## 3. How RBAC Decisions Are Made

The API server evaluates the applicable RBAC bindings and the rules of the Roles or ClusterRoles they reference:

```text
Request: "Bob (group: interns) wants GET secret db-creds in top-secret"
         |
         ↓
API server authenticates the original caller
         |
         ↓
Authorize impersonation of Bob and group interns
         |
         ↓
Evaluate the request using the impersonated identity
(user = Bob, groups = [interns, ...])
         |
         ↓
Evaluate applicable RBAC bindings:
  - RoleBindings in the target namespace (their grants apply only there)
  - RoleBindings in other namespaces (ignored for this request;
    they grant access only within their own namespace)
  - ClusterRoleBindings (their referenced ClusterRole rules apply
    across namespaces and to covered cluster-scoped resources)
         |
         ↓
Does any applicable rule cover verb=GET, resource=secrets,
and namespace=top-secret?
         |
    yes -> RBAC authorizes the request
    no  -> RBAC does not authorize the request;
       another configured authorizer may still allow it
```

The four objects and their scope:

| Object | Scope | Typical use |
|---|---|---|
| `Role` | Defines permissions within one namespace | "list pods in staging" |
| `RoleBinding` | Grants permissions within its own namespace; can reference a Role or ClusterRole | Grant a Role or reusable ClusterRole rules to a group in one namespace |
| `ClusterRole` | Defines reusable rules for namespaced and/or cluster-scoped resources | Define permissions for Pods, Nodes, Secrets, or other API resources |
| `ClusterRoleBinding` | Applies the referenced ClusterRole's rules cluster-wide | Grant a group permissions across namespaces and for covered cluster-scoped resources |

Two combinations people get wrong:

- **RoleBinding → ClusterRole** is legitimate and useful: the ClusterRole defines reusable rules, while the RoleBinding limits the grant to *its* namespace.
- **ClusterRoleBinding → ClusterRole** applies the referenced ClusterRole's rules cluster-wide. The binding does not automatically grant every permission; the actual access depends on the rules in the referenced ClusterRole.

> `kubectl auth can-i` checks whether the API server authorizes a specific action and has no side effects. The impersonated user does not need to provide credentials, but the caller must be authorized to impersonate that identity.

---

## 4. Lab 1 - Build the Scenario

### Scenario

Set up the cluster exactly as the story describes: a correct, narrow intern setup in `staging` - plus one sloppy ClusterRoleBinding that includes the interns group.

### Step 1: The narrow intern Role (correct)

Save as `01-intern-role.yaml`:

```yaml
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: intern-role
  namespace: staging
rules:
  - apiGroups: [""]
    resources: ["pods"]
    verbs: ["get", "watch", "list"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: interns-rolebinding
  namespace: staging
subjects:
  - apiGroup: rbac.authorization.k8s.io
    kind: Group
    name: interns
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: intern-role
```

### Step 2: Define the developers' wide ClusterRole

Save as `02-developer-role.yaml`:

```yaml
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: developer-role
rules:
  - apiGroups: ["*"]
    resources: ["*"]
    verbs: ["*"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: developers-binding
subjects:
  - apiGroup: rbac.authorization.k8s.io
    kind: Group
    name: developers
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: developer-role
```

A ClusterRole does not grant permissions by itself; a binding assigns its rules to users or groups. This wildcard definition is extremely powerful and should only be used when there is a justified administrative requirement.

### Step 3: Put a Secret in the sensitive namespace

Save as `03-top-secret-data.yaml`:

```yaml
apiVersion: v1
kind: Secret
metadata:
  name: db-creds
  namespace: top-secret
type: Opaque
stringData:
  username: admin
  password: sup3r-s3cret
```

Apply the three manifests before attempting to patch the ClusterRoleBinding:

```bash
kubectl apply -f 01-intern-role.yaml
kubectl apply -f 02-developer-role.yaml
kubectl apply -f 03-top-secret-data.yaml

kubectl get rolebindings -n staging
kubectl get clusterrolebindings
```

### Step 4: Add the leak - the subjects edit nobody documented

The ClusterRoleBinding gets the `interns` group added "so the interns can see the dashboards." This is the misconfiguration:

```bash
kubectl patch clusterrolebinding developers-binding --type=merge -p '{"subjects":[{"apiGroup":"rbac.authorization.k8s.io","kind":"Group","name":"developers"},{"apiGroup":"rbac.authorization.k8s.io","kind":"Group","name":"interns"}]}'
```

**Important:** A JSON merge patch replaces the complete `subjects` array; it does not append an entry. This command is safe in this lab because the initial binding is known to contain only the `developers` subject. In production, inspect the existing subjects first and preserve every legitimate entry. Use `kubectl edit` or construct a patch containing the complete intended list.

**What you built:** A correct narrow setup (Step 1), a correct wide setup for developers (Step 2), and one undocumented subject added to the wide binding (Step 4) - the full anatomy of the incident, before anyone noticed it.

---

## 5. Lab 2 - The Intern Can Read Secrets

### Scenario

Validate the setup as the security team believes it works - then find out it does not.

### Step 1: The permissions everyone expects

```bash
kubectl auth can-i get pods -n staging --as=Bob --as-group=interns
```

```text
yes
```

```bash
kubectl auth can-i get secrets -n staging --as=Bob --as-group=interns
```

```text
yes
```

The wildcard ClusterRoleBinding currently grants the interns group access to Secrets in `staging` too. To isolate the narrow Role's intended behavior, first note that the Role itself grants only Pod access; the effective permission check includes all applicable bindings. The unexpected `yes` is already evidence of the leak.

### Step 2: The permission nobody expects

```bash
kubectl auth can-i get secrets -n top-secret --as=Bob --as-group=interns
```

```text
yes
```

An intern can read the database credentials. Nothing in `staging`'s Role or RoleBinding mentions `top-secret` - the answer comes from the ClusterRoleBinding.

### Step 3: Confirm the data exposure is real

Impersonation checks permissions, not just claims. Read the synthetic Secret as the intern would:

```bash
kubectl get secret db-creds -n top-secret \
  -o jsonpath='{.data.password}' --as=Bob --as-group=interns | base64 -d; echo
```

```text
sup3r-s3cret
```

The leak is real end-to-end: permission granted, data readable. Kubernetes Secret values in `.data` are Base64-encoded; Base64 is an encoding, not encryption. The `base64 -d` command only decodes the value. This Secret contains lab-only credentials. Never print real Secret values into terminal logs, screenshots, or incident reports.

### Step 4: Measure the blast radius

The interns group has `*` over `*` cluster-wide. Confirm a few extremes:

```bash
kubectl auth can-i delete nodes --as=Bob --as-group=interns
kubectl auth can-i create clusterrolebindings --as=Bob --as-group=interns
kubectl auth can-i --list -n top-secret --as=Bob --as-group=interns | head -10
```

The first two checks should return `yes` with this wildcard grant. The namespace-scoped listing shows permissions applicable in `top-secret`; it is not a complete inventory of every namespace or cluster-scoped resource. The wildcard grant also includes the special RBAC `bind` and `escalate` verbs. These permissions authorize certain operations involving RoleBindings, Roles, and ClusterRoles that can enable privilege escalation. Having these verbs does not automatically cause escalation; the corresponding protected operations must still be performed.

**What you learned:** `kubectl auth can-i` answers the real question - not what the configuration *should* allow. One extra subject in a ClusterRoleBinding silently granted the interns group `*/*/*` across the cluster, including namespace `top-secret`. A narrow Role cannot cancel permissions granted by another applicable binding.

---

## 6. Lab 3 - Find the Leak

### Scenario

You know an intern can read Secrets in `top-secret`. Find *which* binding grants it - the audit path from symptom to cause.

### Step 1: Trace the permission with verbosity

```bash
kubectl auth can-i get secrets -n top-secret --as=Bob --as-group=interns -v=8 2>&1 \
  | grep -E "selfsubjectaccessreviews|Response"
```

The verbose output shows the API call and response. It confirms the authorization decision but does not reliably identify the source binding - for that, search the bindings directly.

### Step 2: Search all bindings for the group

Every binding that includes the interns group as a subject is a potential source of excessive permissions. Search all namespaces and cluster-wide bindings to find them.

**Option 1: Using jq (recommended)**

```bash
kubectl get rolebindings,clusterrolebindings -A -o json \
  | jq -r '.items[]
      | select(.subjects != null)
      | select(any(.subjects[]; .kind == "Group" and .name == "interns"))
      | "\(.kind)\t\(.metadata.name)\t\(.metadata.namespace // "cluster-wide")"'
```

**Option 2: Using Python (if jq is not installed)**

```bash
kubectl get rolebindings,clusterrolebindings -A -o json |
python -c '
import json, sys

data = json.load(sys.stdin)

for item in data["items"]:
    subjects = item.get("subjects", [])
    if any(s.get("kind") == "Group" and s.get("name") == "interns" for s in subjects):
        metadata = item["metadata"]
        namespace = metadata.get("namespace", "cluster-wide")
        print("{}\t{}\t{}".format(item["kind"], metadata["name"], namespace))
'
```

Expected output:

```text
RoleBinding             interns-rolebinding     staging
ClusterRoleBinding      developers-binding      cluster-wide
```

Two suspects: the expected RoleBinding, and a ClusterRoleBinding spanning the whole cluster.

### Step 3: Inspect the suspects

```bash
kubectl get clusterrolebinding developers-binding -o yaml
```

```yaml
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: developer-role
subjects:
  - apiGroup: rbac.authorization.k8s.io
    kind: Group
    name: developers
  - apiGroup: rbac.authorization.k8s.io
    kind: Group
    name: interns
```

The `interns` group in the subjects list - this is the leak. Check what the referenced ClusterRole grants:

```bash
kubectl get clusterrole developer-role -o yaml
```

```yaml
rules:
  - apiGroups: ["*"]
    resources: ["*"]
    verbs: ["*"]
```

`*/*/*` means every API group, every resource, and every verb covered by these API-resource rules. The chain is complete: `interns` → `developers-binding` → `developer-role` → broad API access across the cluster.

### Step 4: Diff against what the narrow Role intended

```bash
kubectl get role intern-role -n staging -o yaml
```

The Role is exactly what was intended (get/watch/list Pods). The incident is in the ClusterRoleBinding's subjects list - which is where the fix will go.

**What you learned:** The audit path is: impersonation check confirms the symptom → search all bindings for the user's groups (one jq query) → read the binding's `roleRef` and the referenced role's rules. ClusterRoleBindings are the source of cluster-wide RBAC grants; namespace-scoped RoleBindings can still create serious exposure within their own namespaces.

---

## 7. Lab 4 - Remediate and Verify

### Scenario

Remove the over-privileged subject from the wide binding without touching the developers' legitimate access, then re-verify both the fix and the absence of regressions.

### Step 1: Remove the interns group from the binding

Edit the binding and remove only the `interns` subject:

```bash
kubectl edit clusterrolebinding developers-binding
```

Delete this entry:

```diff
-- apiGroup: rbac.authorization.k8s.io
-  kind: Group
-  name: interns
```

Keep the `developers` subject and any other legitimate subjects. Before modifying a production binding, inspect its complete subjects list and preserve all legitimate entries. Avoid replacing the entire list unless you have verified that every existing subject is accounted for.

### Step 2: Verify the leak is closed

```bash
kubectl auth can-i get secrets -n top-secret --as=Bob --as-group=interns
```

```text
no
```

And confirm at the data level:

```bash
kubectl get secret db-creds -n top-secret \
  -o jsonpath='{.data.password}' --as=Bob --as-group=interns
```

```text
Error from server (Forbidden): secrets "db-creds" is forbidden: User "Bob" cannot get resource "secrets" in API group "" in the namespace "top-secret"
```

### Step 3: Verify no regressions

The remediation must not break legitimate access. Run the full expected-permission set:

```bash
kubectl auth can-i get pods -n staging --as=Bob --as-group=interns
kubectl auth can-i get secrets -n staging --as=Bob --as-group=interns
kubectl auth can-i delete pods -n staging --as=Bob --as-group=interns
kubectl auth can-i get secrets -n top-secret --as=Bob --as-group=interns
```

Expected results:

```text
yes
no
no
no
```

And confirm developers are untouched - impersonate a developer user:

```bash
kubectl auth can-i get secrets -n top-secret --as=Alice --as-group=developers
```

```text
yes
```

### Step 4: Consider the remediation's incomplete parts

A production incident does not end at the patch:

| Question | Why it matters |
|---|---|
| Who added the subject, and when? | `kubectl get clusterrolebinding developers-binding -o yaml` shows the current object, not a complete change history - check API-server audit logs (not available on kind by default) to learn how the change happened |
| Was the access *used*? | Audit logs help determine whether the leaked permissions were exercised; if exposure is possible, treat affected Secrets as compromised |
| Are the credentials still valid? | Rotate every Secret readable through the leak (starting with `db-creds`), regardless of whether misuse is proven |
| Can it happen again? | Add binding review to your workflow - Lab 5 |

**What you learned:** Remediation is the removal of one subject, verified in both directions: the leak is closed (`can-i` and an actual forbidden read) and legitimate access still works for both groups. The operational follow-through - rotate exposed credentials and investigate who made the change - is part of the fix, not optional paperwork.

---

## 8. Lab 5 - Audit the Whole Cluster for Similar Leaks

### Scenario

One leak found. Assume there may be others: audit bindings in the cluster for over-privilege, the way a periodic security review would.

### Step 1: Inventory wide bindings

Find every ClusterRoleBinding (cluster-wide by definition) and the ClusterRole and subjects it references:

```bash
kubectl get clusterrolebindings -o json | jq -r '
  .items[] |
  "\(.metadata.name)\t\(.roleRef.name)\t\([.subjects[]?.name] | join(","))"'
```

Example output (the exact entries depend on the cluster):

```text
developers-binding      developer-role      developers
cluster-admin           cluster-admin       system:masters
```

Also inspect RoleBindings across namespaces. A RoleBinding can reference a powerful ClusterRole and grant its permissions within that particular namespace. Such a binding does not create cluster-wide access, but it can still expose Secrets or other sensitive resources in its namespace.

```bash
kubectl get rolebindings -A -o wide
```

### Step 2: Inventory wildcard rules

ClusterRoles with wildcard API groups, resources, and verbs grant extremely broad access to Kubernetes API resources. They should be treated as highly privileged, but do not automatically assume they are identical to the built-in `cluster-admin` role. List them:

```bash
kubectl get clusterroles -o json | jq -r '
  .items[]
  | select(any(.rules[]?;
      ((.apiGroups // []) | index("*")) and
      ((.resources // []) | index("*")) and
      ((.verbs // []) | index("*"))))
  | .metadata.name'
```

**Audit limitation:** This query identifies ClusterRoles with at least one rule containing all three wildcard fields. It can miss broadly privileged roles that distribute permissions across multiple rules or use extensive but non-wildcard permissions. Treat this as a targeted wildcard check, not a complete privilege audit. Review the actual rules of every high-privilege role.

Example output:

```text
cluster-admin
developer-role
```

The exact output depends on the Kubernetes version and installed components. The important result for this lab is that `developer-role` appears in the list. Cross-reference the results with the subjects in Step 1: Every subject bound to a wildcard ClusterRole is a candidate for review, including system groups. Pay particular attention to unexpected users and groups, and verify the binding scope, referenced rules, and intended access before declaring a leak.

### Step 3: Audit one user's effective permissions

For each group of interest, review permissions in each relevant namespace:

```bash
kubectl auth can-i --list -n staging --as=Bob --as-group=interns
kubectl auth can-i --list -n top-secret --as=Bob --as-group=interns
```

Example output for `staging` after the fix:

```text
Resources   Non-Resource URLs   Resource Names   Verbs
pods        []                  []               [get list watch]
```

The output should show permissions available to Bob in `staging`. Exact formatting and additional rows can vary. If the API server reports that returned rules are incomplete, do not treat the listing as an exhaustive permission inventory; use specific `can-i` checks to verify important permissions. Use specific checks for cluster-scoped resources too, for example:

```bash
kubectl auth can-i list nodes --as=Bob --as-group=interns
```

### Step 4: Make it a habit

| Practice | Purpose |
|---|---|
| Review `clusterrolebindings` quarterly | Catches subject drift (people/groups added "temporarily") |
| Use `kubectl auth can-i --list -n <namespace>` for each relevant namespace during onboarding | Makes intended permissions explicit and comparable to actual permissions in that namespace |
| Avoid wildcard ClusterRoles for teams | Define narrow ClusterRoles bound per namespace with RoleBindings instead |
| Prefer RoleBindings (namespace-scoped) over ClusterRoleBindings when cluster-wide access is unnecessary | Limits the blast radius of a binding mistake to one namespace |
| Enable API-server audit logging | Helps answer "who changed this binding and when" during incidents |

**What you learned:** The leak in this lab is one instance of a class: broad ClusterRoles bound to groups that do not need that access. The audit commands (Steps 1–3) turn "assume we're fine" into a checkable inventory, and the practices table converts the incident into a durable process.

---

## 9. General RBAC Troubleshooting Workflow

```text
     "This user can do X, but shouldn't be able to"
     (or the inverse: "user can't do Y they need")
                       |
                       ↓
     Confirm the symptom with impersonation
     kubectl auth can-i <verb> <resource> -n <ns> --as=<user> --as-group=<group>
                       |
         +-------------+-------------+
         |                           |
         ↓                           ↓
     Access should be            Access should be
     denied but isn't            granted but isn't
         |                           |
         ↓                           ↓
     Find applicable bindings    Check RoleBindings in the
     for the user's groups       relevant namespace first,
     (jq query, Lab 3)           then ClusterRoleBindings
         |                           |
         ↓                           ↓
     For each suspect:           Check identity and scope:
     read roleRef + rules        username, group membership,
         |                       namespace, verb, and resource
         ↓                           |
     Identify the overly             ↓
     broad grant                 Re-check the applicable rules
         |
         ↓
     Remove or narrow the over-privileged grant (Lab 4)
         |
         ↓
     Verify BOTH directions:
       - the leak is closed (can-i -> no)
       - legitimate access still works (can-i -> yes)
         |
         ↓
     Follow through: rotate exposed credentials,
     review audit logs, and schedule binding reviews
```

Two questions resolve most RBAC incidents:

1. **What CAN the user do?** Use `kubectl auth can-i` for specific actions and `kubectl auth can-i --list -n <namespace>` for a namespace-specific permission review. Never infer effective permissions from one Role or one namespace listing.
2. **Where does a permission come from?** Search applicable RoleBindings and ClusterRoleBindings for both the user's username (`kind: User`) and authenticated groups (`kind: Group`). Read each matching binding's `roleRef` and the referenced Role or ClusterRole rules. Also verify group membership and other configured authorization mechanisms if RBAC does not explain the result.

---

## 10. Cleanup

Remove the lab resources:

```bash
kubectl delete clusterrolebinding developers-binding
kubectl delete clusterrole developer-role

kubectl delete namespace staging
kubectl delete namespace top-secret
```

Delete the kind cluster when you no longer need it:

```bash
kind delete cluster --name rbac-lab
kind get clusters
```
