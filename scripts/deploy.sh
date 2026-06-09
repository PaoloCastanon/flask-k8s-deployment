#!/usr/bin/env bash
# deploy.sh — Deploy the Flask app to a local minikube cluster.
# Usage: ./scripts/deploy.sh

set -euo pipefail

# ── Colors ───────────────────────────────────────────────────────────────────
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
CYAN='\033[0;36m'
NC='\033[0m'

info()    { echo -e "${CYAN}[INFO]${NC}  $*"; }
success() { echo -e "${GREEN}[OK]${NC}    $*"; }
warn()    { echo -e "${YELLOW}[WARN]${NC}  $*"; }
error()   { echo -e "${RED}[ERROR]${NC} $*" >&2; exit 1; }

# ── Pre-flight checks ─────────────────────────────────────────────────────────
command -v minikube &>/dev/null || error "minikube not found. Install it first."
command -v kubectl  &>/dev/null || error "kubectl not found. Install it first."

echo ""
echo -e "${GREEN}╔══════════════════════════════════════╗${NC}"
echo -e "${GREEN}║   Flask K8s Deployment — minikube    ║${NC}"
echo -e "${GREEN}╚══════════════════════════════════════╝${NC}"
echo ""

# ── 1. Start minikube if not running ─────────────────────────────────────────
MINIKUBE_STATUS=$(minikube status --format='{{.Host}}' 2>/dev/null || echo "Stopped")
if [[ "$MINIKUBE_STATUS" != "Running" ]]; then
  info "Starting minikube..."
  minikube start
else
  success "minikube is already running."
fi

# ── 2. Enable metrics-server ──────────────────────────────────────────────────
info "Enabling metrics-server addon (required by HPA)..."
minikube addons enable metrics-server

# ── 3. Pre-load images into minikube BEFORE enabling ingress ──────────────────
# minikube runs inside a Docker container whose DNS may not resolve external
# registries reliably. We pull on the host then load into minikube's image
# cache so containerd can find them without a network pull.
#
# We also strip @sha256 digests: minikube image load stores images by tag only,
# but the ingress addon manifests reference images as tag@sha256. The digest
# lookup fails even though the image is present. Pre-loading by tag + patching
# the deployment afterwards is the reliable workaround.
#
# Known image versions for minikube v1.38.1 ingress addon:
INGRESS_CONTROLLER_IMG="registry.k8s.io/ingress-nginx/controller:v1.14.3"
CERTGEN_IMG="registry.k8s.io/ingress-nginx/kube-webhook-certgen:v1.6.7"
FLASK_IMG="paolocastanon/flask-cicd-pipeline:latest"

preload_image() {
  local tag="$1"
  if minikube image ls 2>/dev/null | grep -qF "${tag%%:*}"; then
    success "Image already in minikube cache: $tag"
    return
  fi
  info "Pre-loading image into minikube: $tag"
  docker pull "$tag" 2>&1 | tail -1
  minikube image load "$tag"
  success "Loaded: $tag"
}

preload_image "$FLASK_IMG"
preload_image "$INGRESS_CONTROLLER_IMG"
preload_image "$CERTGEN_IMG"

# ── 4. Enable ingress addon ───────────────────────────────────────────────────
info "Enabling ingress addon (required by Ingress)..."
# Allow the addon enable to fail (it times out waiting for pods that have
# digest-referenced images); we fix the image references right after.
minikube addons enable ingress || warn "Ingress addon reported an error — will attempt image patch fix."

# Give Kubernetes a moment to create the ingress-nginx resources
sleep 5

# Patch the ingress controller deployment to remove @sha256 digest so containerd
# can resolve the image from its local cache (loaded by preload_image above).
fix_ingress_image() {
  local resource_type="$1"   # deployment or job
  local resource_name="$2"
  local namespace="ingress-nginx"
  local json_path="$3"       # jsonpath to the image field

  local full_img
  full_img=$(kubectl get "$resource_type" "$resource_name" -n "$namespace" \
    -o jsonpath="$json_path" 2>/dev/null || echo "")

  [[ -z "$full_img" ]] && return
  [[ "$full_img" != *"@"* ]] && return  # no digest, nothing to do

  local tag_only="${full_img%%@*}"
  info "Patching $resource_type/$resource_name: removing @sha256 digest from image"
  kubectl patch "$resource_type" "$resource_name" -n "$namespace" \
    --type='json' \
    -p="[{\"op\":\"replace\",\"path\":\"/spec/template/spec/containers/0/image\",\"value\":\"${tag_only}\"}]" \
    2>/dev/null || true
}

fix_ingress_image deployment ingress-nginx-controller \
  '{.spec.template.spec.containers[0].image}'

# Admission jobs are one-shot (create TLS certs for the webhook). If the
# webhook config already exists from a prior run, we can safely delete the
# stale failing jobs — they have nothing left to do.
for JOB in ingress-nginx-admission-create ingress-nginx-admission-patch; do
  if kubectl get job "$JOB" -n ingress-nginx &>/dev/null; then
    SUCCEEDED=$(kubectl get job "$JOB" -n ingress-nginx \
      -o jsonpath='{.status.succeeded}' 2>/dev/null || echo "0")
    JOB_IMG=$(kubectl get job "$JOB" -n ingress-nginx \
      -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null || echo "")
    if [[ "$JOB_IMG" == *"@"* && "$SUCCEEDED" != "1" ]]; then
      info "Deleting stale admission job $JOB (webhook config already exists, job will not be recreated)"
      kubectl delete job "$JOB" -n ingress-nginx 2>/dev/null || true
    fi
  fi
done

# ── 5. Wait for ingress-nginx controller ─────────────────────────────────────
info "Waiting for ingress-nginx controller to be ready (timeout: 180s)..."
kubectl wait --namespace ingress-nginx \
  --for=condition=ready pod \
  --selector=app.kubernetes.io/component=controller \
  --timeout=180s

# ── 6. Apply app manifests in dependency order ────────────────────────────────
info "Applying Kubernetes manifests..."

kubectl apply -f k8s/namespace.yaml
success "Namespace created."

kubectl apply -f k8s/configmap.yaml
success "ConfigMap created."

kubectl apply -f k8s/deployment.yaml
success "Deployment created."

kubectl apply -f k8s/service.yaml
success "Service created."

kubectl apply -f k8s/hpa.yaml
success "HorizontalPodAutoscaler created."

kubectl apply -f k8s/ingress.yaml
success "Ingress created."

# ── 7. Wait for app Pods to be Running ────────────────────────────────────────
echo ""
info "Waiting for Pods to reach Running state (timeout: 120s)..."
kubectl wait \
  --for=condition=ready pod \
  --selector=app=flask-cicd-pipeline \
  --namespace=flask-app \
  --timeout=120s

# ── 8. Print access summary ───────────────────────────────────────────────────
MINIKUBE_IP=$(minikube ip)

echo ""
echo -e "${GREEN}╔══════════════════════════════════════════════════════╗${NC}"
echo -e "${GREEN}║              Deployment successful!                  ║${NC}"
echo -e "${GREEN}╚══════════════════════════════════════════════════════╝${NC}"
echo ""
echo -e "  ${CYAN}NodePort access:${NC}"
echo -e "  → http://${MINIKUBE_IP}:30080"
echo -e "  → http://${MINIKUBE_IP}:30080/health"
echo -e "  → http://${MINIKUBE_IP}:30080/version"
echo ""
echo -e "  ${CYAN}Ingress access (add to /etc/hosts first):${NC}"
echo -e "  → ${YELLOW}${MINIKUBE_IP}  flask.local${NC}"
echo -e "  → http://flask.local"
echo ""
echo -e "  ${CYAN}Quick /etc/hosts command:${NC}"
echo -e "  → ${YELLOW}echo '${MINIKUBE_IP}  flask.local' | sudo tee -a /etc/hosts${NC}"
echo ""
echo -e "  ${CYAN}Useful commands:${NC}"
echo -e "  → kubectl get pods -n flask-app"
echo -e "  → kubectl get hpa -n flask-app"
echo -e "  → minikube service flask-service -n flask-app  # opens browser"
echo ""

kubectl get pods -n flask-app
