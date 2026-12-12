# Kubernetes ☸️ Troubleshooting Labs..

> A hands-on repository focused on diagnosing and resolving real-world Kubernetes issues.

Each lab provides practical scenarios to understand Kubernetes behavior, reproduce failures, inspect resources and events, identify root causes, and verify solutions.

## What This Repository Covers

- Pod lifecycle, container failures, and termination
- Scheduling, resource constraints, and missing Pods
- Deployments, ReplicaSets, selectors, and field immutability
- ConfigMaps, Secrets, environment variables, and workload restarts
- Kubernetes RBAC, security, and enableServiceLinks
- Services, port mapping, networking, NetworkPolicies, and Ingress
- Persistent storage, PVCs, volume attachment, and Multi-Attach errors

## Troubleshooting Approach

The labs encourage a consistent workflow:

1. **Observe** the affected resource and its symptoms.
2. **Inspect** resource status, events, logs, and configuration.
3. **Isolate** the failing component or lifecycle stage.
4. **Identify** the root cause.
5. **Remediate** the issue with an appropriate change.
6. **Verify** that the workload or service is working as expected.

**Key principle:** Identify the exact failure stage before choosing a remedy. `FailedScheduling`, `FailedAttachVolume`, and `FailedMount` indicate different types of failures and require different troubleshooting approaches.

## Lab Index

| # | Lab | Topics |
|---|---|---|
| 01 | [Prerequisites](./01-Prerequisites/README.md) | kubectl, kind, events, logs, exec, port-forward, RBAC checks, metrics, diff, debug containers, and k9s |
| 02 | [Image Pull Errors](./02-Image-Pull-Errors/README.md) | Image names, registries, pull policies, and image-pull diagnosis |
| 03 | [Crashing Pods](./03-Crashing-Pods/README.md) | Application crashes, restart counts, logs, probes, and `CrashLoopBackOff` |
| 04 | [Pending Pods](./04-Pending-Pods/README.md) | Scheduling, resource requests, taints, tolerations, and node capacity |
| 05 | [Case of the Missing Pods](./05-Case-of-the-Missing-Pods/README.md) | Selectors, ReplicaSets, Services, readiness, and endpoints |
| 06 | [Schrodinger's Deployment](./06-Schrodingers-Deployment/README.md) | Investigating confusing or contradictory Deployment status |
| 07 | [Create Container Errors](./07-Create-Container-Errors/README.md) | Container creation failures, including runtime configuration and volume setup issues |
| 08 | [Config Out of Date](./08-Config-Out-of-Date/README.md) | Stale environment variables, ConfigMap and Secret updates, and volume mounts |
| 09 | [Reloader](./09-Reloader/README.md) | Automatic restarts after ConfigMap or Secret changes |
| 10 | [Endlessly Terminating Pods](./10-Endlessly-Terminating-Pods/README.md) | Grace periods, finalizers, force deletion, and stuck namespaces |
| 11 | [Field Immutability](./11-Field-Immutability/README.md) | Immutable fields, dry-run validation, orphan replacement, and downtime trade-offs |
| 12 | [enableServiceLinks](./12-enableServiceLinks/README.md) | Service environment variable injection, naming collisions, and oversized environments |
| 13 | [Interns Can See Our Secrets](./13-Interns-can-see-our-Secrets/README.md) | RBAC scope, impersonation, additive permissions, and Secret exposure |
| 14 | [Port Mania](./14-Port-Mania/README.md) | The port path from client to application process, including Service and endpoint diagnosis |
| 15 | [Unreachable Pods: Leaky Network Policies](./15-Unreachable-Pods-Leaky-Network-Policies/README.md) | AND/OR selectors, default-deny policies, DNS, and CNI enforcement |
| 16 | [What the Ingress](./16-What-the-Ingress/README.md) | Ingress routing, controller versus backend 404s, and rewrite capture groups |
| 17 | [Multi-Attach Volume Errors](./17-Multi-Attach-Volume-Errors/README.md) | RWO volume access, attachment conflicts, rolling updates, `Recreate`, and RWX storage |

## Tools

The labs primarily use:

- Kubernetes
- kubectl
- kind
- Docker
- Helm (where required)
- Kubernetes Events, Logs, and Resource Inspection
- Ephemeral Debug Containers
- k9s

## Getting Started

### Prerequisites

Install Docker, kubectl, and kind. Install Helm for labs that require it.

### Clone the repository

```bash
git clone https://github.com/tagoreganuga/K8s-Troubleshooting.git
cd K8s-Troubleshooting
```

### Start a lab

Open the lab directory and follow its `README.md`. Each lab explains its own setup, reproduction steps, troubleshooting commands, and cleanup.

> **Environment note:** The labs use kind for local Kubernetes practice. Some cloud-specific scenarios are adapted to demonstrate equivalent Kubernetes behavior locally. These simulations may not reproduce every cloud-provider or CSI-driver behavior exactly. Refer to each lab for its environment-specific limitations.

## Learning Goal

Develop the ability to troubleshoot unfamiliar Kubernetes issues, understand component interactions, identify root causes, apply appropriate fixes, and verify successful recovery.

**Observe → Inspect → Isolate → Diagnose → Remediate → Verify**
