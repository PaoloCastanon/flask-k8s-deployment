# Flask K8s Deployment

Deploying a production-grade Flask application on a local Kubernetes cluster using minikube. This project demonstrates real Kubernetes concepts used in modern DevOps environments: self-healing deployments, horizontal autoscaling, health-check probes, traffic routing via Ingress, and resource management.

The Flask image (`paolocastanon/flask-cicd-pipeline:latest`) was built and published to Docker Hub as part of a [separate CI/CD pipeline project](https://github.com/paolocastanon/flask-cicd-pipeline).

---

## Architecture

```
  Browser / curl
       │
       │  http://flask.local          (via Ingress + /etc/hosts)
       │  http://<minikube-ip>:30080  (via NodePort)
       │
       ▼
┌─────────────────────────────────────────────────────────────┐
│                      minikube cluster                        │
│                                                              │
│  ┌─────────────────┐       ┌──────────────────┐             │
│  │  Ingress (nginx) │──────►│ Service (NodePort)│            │
│  │  flask.local     │       │ port 80 → 5000   │            │
│  └─────────────────┘       └────────┬─────────┘            │
│                                      │  load balances        │
│                             ┌────────▼──────────────┐       │
│                             │      Deployment        │       │
│                             │  ┌──────────────────┐  │       │
│                             │  │  Pod 1 (Flask)   │  │       │
│                             │  │  /health ✓        │  │       │
│                             │  └──────────────────┘  │       │
│                             │  ┌──────────────────┐  │       │
│                             │  │  Pod 2 (Flask)   │  │       │
│                             │  │  /health ✓        │  │       │
│                             │  └──────────────────┘  │       │
│                             └────────────────────────┘       │
│                                        ▲                     │
│                             ┌──────────┴─────────┐          │
│                             │  HPA (autoscaler)   │          │
│                             │  2 – 5 replicas     │          │
│                             │  scale at CPU > 50% │          │
│                             └────────────────────┘          │
│                                                              │
│  ┌──────────────────────┐   All resources live in           │
│  │  ConfigMap           │   namespace: flask-app            │
│  │  (env vars injected  │                                   │
│  │   into each Pod)     │                                   │
│  └──────────────────────┘                                   │
└─────────────────────────────────────────────────────────────┘
```

---

## Prerequisites

| Tool | Tested version | Install |
|---|---|---|
| minikube | v1.38.1 | [minikube.sigs.k8s.io](https://minikube.sigs.k8s.io/docs/start/) |
| kubectl | v1.36.1 | [kubernetes.io/docs/tasks/tools](https://kubernetes.io/docs/tasks/tools/) |

> Both tools are available on Arch Linux via `pacman -S minikube kubectl`.

---

## Project Structure

```
flask-k8s-deployment/
├── k8s/
│   ├── namespace.yaml      # Isolates resources in a virtual cluster
│   ├── configmap.yaml      # Environment variables (non-sensitive config)
│   ├── deployment.yaml     # Pod spec, replicas, health checks, resource limits
│   ├── service.yaml        # Stable network endpoint (NodePort)
│   ├── hpa.yaml            # Horizontal Pod Autoscaler (CPU-based scaling)
│   └── ingress.yaml        # HTTP routing by hostname (flask.local)
├── scripts/
│   ├── deploy.sh           # One-command deploy with readiness wait
│   └── cleanup.sh          # Remove all resources
└── README.md
```

---

## Deploy Step by Step

### 1. Clone the repository

```bash
git clone https://github.com/paolocastanon/flask-k8s-deployment.git
cd flask-k8s-deployment
```

### 2. Run the deploy script

```bash
./scripts/deploy.sh
```

The script will:
1. Start minikube (if not already running)
2. Enable the `metrics-server` addon (needed by HPA)
3. Enable the `ingress` addon (needed by Ingress)
4. Apply all manifests in the correct order
5. Wait until all Pods reach `Running` state
6. Print the access URLs

### 3. Add the hostname to /etc/hosts (for Ingress)

```bash
echo "$(minikube ip)  flask.local" | sudo tee -a /etc/hosts
```

---

## Verify Everything is Running

```bash
# Check all resources in the namespace
kubectl get all -n flask-app

# Expected output:
# NAME                                    READY   STATUS    RESTARTS   AGE
# pod/flask-deployment-xxxx-yyyy          1/1     Running   0          1m
# pod/flask-deployment-xxxx-zzzz          1/1     Running   0          1m
#
# NAME                   TYPE       CLUSTER-IP    EXTERNAL-IP   PORT(S)        AGE
# service/flask-service  NodePort   10.96.x.x     <none>        80:30080/TCP   1m
#
# NAME                               READY   UP-TO-DATE   AVAILABLE   AGE
# deployment.apps/flask-deployment   2/2     2            2           1m
#
# NAME                                          REFERENCE                     TARGETS   MINPODS   MAXPODS   REPLICAS
# horizontalpodautoscaler.apps/flask-hpa   Deployment/flask-deployment   5%/50%    2         5         2

# Check the health endpoint
curl http://$(minikube ip):30080/health

# Check via Ingress (after editing /etc/hosts)
curl http://flask.local/health
curl http://flask.local/version

# Watch Pod status in real time
kubectl get pods -n flask-app -w
```

---

## Test HPA Autoscaling

The HPA scales the Deployment when average CPU usage across all Pods exceeds 50%.

### Simulate load

Open a separate terminal and run a load generator:

```bash
# Get the NodePort URL
export APP_URL=http://$(minikube ip):30080

# Generate continuous HTTP traffic
kubectl run load-generator \
  --image=busybox:1.28 \
  --restart=Never \
  --namespace=flask-app \
  -- /bin/sh -c "while true; do wget -q -O- $APP_URL; done"
```

### Watch the HPA react

```bash
# In another terminal — watch replicas scale up
kubectl get hpa -n flask-app -w
```

You should see `REPLICAS` increase from 2 toward 5 as CPU climbs above 50%.

### Stop the load

```bash
kubectl delete pod load-generator -n flask-app
```

After ~60 seconds the HPA will scale back down to 2 replicas (the `stabilizationWindowSeconds` in `hpa.yaml` prevents premature scale-down).

---

## Clean Up

```bash
# Remove all project resources, keep minikube running
./scripts/cleanup.sh

# Remove all resources AND stop minikube
./scripts/cleanup.sh --stop-minikube
```

---

## Kubernetes Concepts Demonstrated

| Concept | File | Why it matters |
|---|---|---|
| **Namespace** | `namespace.yaml` | Isolates project resources; prevents name collisions with other workloads |
| **ConfigMap** | `configmap.yaml` | Separates configuration from the image — change config without rebuilding |
| **Deployment** | `deployment.yaml` | Manages replica count and rolling updates; restarts crashed Pods automatically |
| **livenessProbe** | `deployment.yaml` | Detects deadlocks — restarts the container if `/health` fails 3 times |
| **readinessProbe** | `deployment.yaml` | Gates traffic — removes Pod from load balancer until it's ready to serve |
| **Resource limits** | `deployment.yaml` | Prevents one Pod from starving others; required for HPA to calculate utilization |
| **Service** | `service.yaml` | Stable DNS name and IP in front of ephemeral Pods; load balances traffic |
| **HPA** | `hpa.yaml` | Scales replicas automatically based on real CPU usage |
| **Ingress** | `ingress.yaml` | HTTP routing by hostname; single entry point for multiple services |

---

## What I Learned Building This

- **Pods are ephemeral.** Every time a Pod restarts it gets a new IP. Services solve this by providing a stable virtual IP that always points to healthy Pods.
- **Requests ≠ Limits.** Resource *requests* are the scheduler's input — they decide where a Pod lands. Resource *limits* are the runtime guardrails. The HPA needs requests to calculate CPU utilization percentage.
- **Probes serve different purposes.** `livenessProbe` restarts a broken container. `readinessProbe` removes it from the load balancer without restarting it. In practice you often need both.
- **Manifest order matters.** The Namespace must exist before any namespaced resource. The Deployment must exist before the HPA references it.
- **minikube addons are the local equivalents of cloud services.** `metrics-server` replaces cloud provider metrics pipelines. `ingress` replaces a cloud load balancer. This made it easy to understand why these components are separate from the core cluster.

---

## Related Projects

- [flask-cicd-pipeline](https://github.com/paolocastanon/flask-cicd-pipeline) — The CI/CD pipeline that builds and publishes the Docker image used here.

---

*Built by [Paolo Castañón](https://github.com/paolocastanon) — DevOps portfolio project.*
