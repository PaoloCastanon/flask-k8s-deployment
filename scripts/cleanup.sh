#!/usr/bin/env bash
# cleanup.sh — Remove all project resources from minikube.
# Usage: ./scripts/cleanup.sh [--stop-minikube]

set -euo pipefail

GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
CYAN='\033[0;36m'
NC='\033[0m'

info()    { echo -e "${CYAN}[INFO]${NC}  $*"; }
success() { echo -e "${GREEN}[OK]${NC}    $*"; }
warn()    { echo -e "${YELLOW}[WARN]${NC}  $*"; }

echo ""
echo -e "${RED}╔══════════════════════════════════════╗${NC}"
echo -e "${RED}║     Flask K8s Deployment — Cleanup   ║${NC}"
echo -e "${RED}╚══════════════════════════════════════╝${NC}"
echo ""

# Delete all resources inside the namespace first, then the namespace itself.
# --ignore-not-found=true prevents errors if resources were already deleted.
info "Deleting all resources in namespace flask-app..."
kubectl delete -f k8s/ --ignore-not-found=true

success "All project resources deleted."

# Optionally stop minikube
if [[ "${1:-}" == "--stop-minikube" ]]; then
  warn "Stopping minikube cluster..."
  minikube stop
  success "minikube stopped."
else
  echo ""
  warn "minikube is still running. Pass --stop-minikube to also stop it."
  echo "  → ./scripts/cleanup.sh --stop-minikube"
fi

echo ""
success "Cleanup complete."
