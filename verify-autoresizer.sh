#!/usr/bin/env bash
#
# verify-autoresizer.sh — End-to-end verification of pvc-autoresizer on EKS with EBS CSI
#
# Prerequisites:
#   - kubectl configured with an EKS cluster context
#   - helm v3 installed
#   - EBS CSI driver running on the cluster
#   - metrics-server running on the cluster
#   - StorageClass "gp3" (or change SC_NAME below) with provisioner ebs.csi.aws.com
#
# Usage:
#   ./verify-autoresizer.sh          # Run full test (install → test → cleanup)
#   ./verify-autoresizer.sh install   # Install only
#   ./verify-autoresizer.sh test      # Run test only (assumes already installed)
#   ./verify-autoresizer.sh cleanup   # Cleanup only

set -euo pipefail

# ──────────────────────────────────────────────
# Configuration — adjust these for your cluster
# ──────────────────────────────────────────────
SC_NAME="gp3"                          # StorageClass to use (must use ebs.csi.aws.com)
AUTORESIZER_NS="pvc-autoresizer"       # Namespace for the controller
TEST_NS="autoresizer-test"             # Namespace for test resources
PVC_NAME="test-pvc"
POD_NAME="volume-writer"
INITIAL_SIZE="1Gi"                     # Starting PVC size
STORAGE_LIMIT="3Gi"                    # Max PVC size
THRESHOLD="50%"                        # Resize when free space < this
INCREASE="1Gi"                         # Grow by this amount each time
FILL_MB=600                            # MB to write (must exceed threshold on INITIAL_SIZE)
POLL_INTERVAL=10                       # Seconds between resize checks
MAX_WAIT=300                           # Max seconds to wait for resize

# ──────────────────────────────────────────────
# Colors
# ──────────────────────────────────────────────
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
NC='\033[0m' # No Color

info()    { echo -e "${BLUE}[INFO]${NC}  $*"; }
ok()      { echo -e "${GREEN}[OK]${NC}    $*"; }
warn()    { echo -e "${YELLOW}[WARN]${NC}  $*"; }
err()     { echo -e "${RED}[ERROR]${NC} $*"; }
step()    { echo -e "\n${CYAN}━━━ $* ━━━${NC}"; }

# ──────────────────────────────────────────────
# Preflight checks
# ──────────────────────────────────────────────
preflight() {
    step "Preflight checks"

    # kubectl
    if ! command -v kubectl &>/dev/null; then
        err "kubectl not found in PATH"; exit 1
    fi
    ok "kubectl found"

    # helm
    if ! command -v helm &>/dev/null; then
        err "helm not found in PATH"; exit 1
    fi
    ok "helm found"

    # cluster reachable
    if ! kubectl cluster-info &>/dev/null; then
        err "Cannot reach cluster — check your kubeconfig"; exit 1
    fi
    ok "Cluster reachable: $(kubectl config current-context)"

    # EBS CSI driver
    if ! kubectl get pods -n kube-system -l app.kubernetes.io/name=aws-ebs-csi-driver --no-headers 2>/dev/null | grep -q Running; then
        # Fallback: check by pod name prefix
        if ! kubectl get pods -n kube-system --no-headers 2>/dev/null | grep -q "ebs-csi"; then
            err "EBS CSI driver not found in kube-system"; exit 1
        fi
    fi
    ok "EBS CSI driver running"

    # metrics-server
    if ! kubectl top node &>/dev/null 2>&1; then
        err "metrics-server not available (kubectl top node failed)"; exit 1
    fi
    ok "metrics-server available"

    # StorageClass
    local sc_expansion
    sc_expansion=$(kubectl get sc "$SC_NAME" -o jsonpath='{.allowVolumeExpansion}' 2>/dev/null || true)
    if [[ "$sc_expansion" != "true" ]]; then
        err "StorageClass '$SC_NAME' does not have allowVolumeExpansion: true"
        err "Fix: kubectl patch sc $SC_NAME -p '{\"allowVolumeExpansion\": true}'"
        exit 1
    fi
    ok "StorageClass '$SC_NAME' has allowVolumeExpansion: true"
}

# ──────────────────────────────────────────────
# Step 1: Install pvc-autoresizer
# ──────────────────────────────────────────────
install_autoresizer() {
    step "Step 1: Install pvc-autoresizer via Helm"

    # Add helm repo
    info "Adding Helm repo..."
    helm repo add pvc-autoresizer https://topolvm.github.io/pvc-autoresizer 2>/dev/null || true
    helm repo update pvc-autoresizer
    ok "Helm repo ready"

    # Install (or upgrade if already exists)
    info "Installing pvc-autoresizer in namespace '$AUTORESIZER_NS'..."
    helm upgrade --install pvc-autoresizer pvc-autoresizer/pvc-autoresizer \
        --namespace "$AUTORESIZER_NS" \
        --create-namespace \
        --set "controller.args.useK8sMetricsApi=true" \
        --set "controller.args.interval=10s" \
        --wait \
        --timeout 120s
    ok "Helm release installed"

    # Verify pods
    info "Waiting for controller pods..."
    kubectl rollout status deployment -n "$AUTORESIZER_NS" -l app.kubernetes.io/name=pvc-autoresizer --timeout=90s 2>/dev/null || \
        kubectl wait --for=condition=Ready pod -n "$AUTORESIZER_NS" -l app.kubernetes.io/name=pvc-autoresizer --timeout=90s
    ok "Controller pods running:"
    kubectl get pods -n "$AUTORESIZER_NS"
}

# ──────────────────────────────────────────────
# Step 2: Annotate StorageClass
# ──────────────────────────────────────────────
annotate_sc() {
    step "Step 2: Annotate StorageClass '$SC_NAME'"

    kubectl annotate sc "$SC_NAME" resize.topolvm.io/enabled=true --overwrite
    ok "StorageClass annotated"
    kubectl get sc "$SC_NAME" -o jsonpath='{.metadata.annotations}' | python3 -m json.tool 2>/dev/null || \
        kubectl get sc "$SC_NAME" -o jsonpath='{.metadata.annotations}'
    echo
}

# ──────────────────────────────────────────────
# Step 3: Create test resources
# ──────────────────────────────────────────────
create_test_resources() {
    step "Step 3: Create test namespace, PVC, and pod"

    # Namespace
    kubectl create namespace "$TEST_NS" --dry-run=client -o yaml | kubectl apply -f -
    ok "Namespace '$TEST_NS' ready"

    # PVC
    info "Creating PVC '$PVC_NAME' (${INITIAL_SIZE}, limit ${STORAGE_LIMIT}, threshold ${THRESHOLD})..."
    cat <<EOF | kubectl apply -f -
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: ${PVC_NAME}
  namespace: ${TEST_NS}
  annotations:
    resize.topolvm.io/storage_limit: "${STORAGE_LIMIT}"
    resize.topolvm.io/threshold: "${THRESHOLD}"
    resize.topolvm.io/increase: "${INCREASE}"
spec:
  accessModes: [ReadWriteOnce]
  storageClassName: ${SC_NAME}
  resources:
    requests:
      storage: ${INITIAL_SIZE}
EOF
    ok "PVC created"

    # Pod
    info "Creating pod '$POD_NAME'..."
    cat <<EOF | kubectl apply -f -
apiVersion: v1
kind: Pod
metadata:
  name: ${POD_NAME}
  namespace: ${TEST_NS}
spec:
  containers:
  - name: writer
    image: public.ecr.aws/amazonlinux/amazonlinux:2023
    command: ["sleep", "infinity"]
    volumeMounts:
    - name: data
      mountPath: /data
  volumes:
  - name: data
    persistentVolumeClaim:
      claimName: ${PVC_NAME}
EOF

    # Wait for pod
    info "Waiting for pod to be Ready (this may take a minute for EBS attach)..."
    kubectl wait --for=condition=Ready pod/"$POD_NAME" -n "$TEST_NS" --timeout=180s
    ok "Pod running"

    # Show initial state
    info "Initial volume state:"
    kubectl exec -n "$TEST_NS" "$POD_NAME" -- df -h /data
    echo
    info "Initial PVC state:"
    kubectl get pvc -n "$TEST_NS" "$PVC_NAME"
}

# ──────────────────────────────────────────────
# Step 4: Fill volume to trigger resize
# ──────────────────────────────────────────────
fill_volume() {
    step "Step 4: Fill volume to trigger auto-resize"

    info "Writing ${FILL_MB}MB to /data/fill ..."
    kubectl exec -n "$TEST_NS" "$POD_NAME" -- \
        dd if=/dev/zero of=/data/fill bs=1M count="$FILL_MB" 2>&1
    ok "Write complete"

    info "Volume state after fill:"
    kubectl exec -n "$TEST_NS" "$POD_NAME" -- df -h /data
}

# ──────────────────────────────────────────────
# Step 5: Observe auto-resize
# ──────────────────────────────────────────────
observe_resize() {
    step "Step 5: Observe auto-resize"

    local elapsed=0
    local original_size
    original_size=$(kubectl get pvc -n "$TEST_NS" "$PVC_NAME" -o jsonpath='{.status.capacity.storage}')
    info "Current PVC capacity: $original_size"
    info "Polling every ${POLL_INTERVAL}s (max ${MAX_WAIT}s) for resize..."

    while (( elapsed < MAX_WAIT )); do
        sleep "$POLL_INTERVAL"
        elapsed=$(( elapsed + POLL_INTERVAL ))

        local current_size
        current_size=$(kubectl get pvc -n "$TEST_NS" "$PVC_NAME" -o jsonpath='{.status.capacity.storage}')
        local requested_size
        requested_size=$(kubectl get pvc -n "$TEST_NS" "$PVC_NAME" -o jsonpath='{.spec.resources.requests.storage}')

        if [[ "$current_size" != "$original_size" ]]; then
            ok "PVC resized! $original_size → $current_size (after ${elapsed}s)"
            echo
            info "PVC details:"
            kubectl get pvc -n "$TEST_NS" "$PVC_NAME"
            echo
            info "Volume inside pod:"
            kubectl exec -n "$TEST_NS" "$POD_NAME" -- df -h /data
            echo
            info "PVC events:"
            kubectl describe pvc -n "$TEST_NS" "$PVC_NAME" | grep -A 20 "^Events:" || true
            echo
            info "Autoresizer controller logs (last 20 lines):"
            kubectl logs -n "$AUTORESIZER_NS" -l app.kubernetes.io/name=pvc-autoresizer --tail=20 2>/dev/null || true
            return 0
        fi

        # Check if the spec has been patched even if status hasn't caught up
        if [[ "$requested_size" != "$INITIAL_SIZE" ]]; then
            warn "PVC spec patched to $requested_size, waiting for EBS resize to complete... (${elapsed}s)"
        else
            info "No change yet... (${elapsed}s elapsed, requested=$requested_size, capacity=$current_size)"
        fi
    done

    err "Timed out after ${MAX_WAIT}s — PVC did not resize"
    warn "Debugging info:"
    echo
    info "PVC state:"
    kubectl get pvc -n "$TEST_NS" "$PVC_NAME" -o yaml
    echo
    info "Autoresizer logs:"
    kubectl logs -n "$AUTORESIZER_NS" -l app.kubernetes.io/name=pvc-autoresizer --tail=50 2>/dev/null || true
    echo
    info "PVC events:"
    kubectl describe pvc -n "$TEST_NS" "$PVC_NAME" | grep -A 20 "^Events:" || true
    return 1
}

# ──────────────────────────────────────────────
# Step 6: Cleanup
# ──────────────────────────────────────────────
cleanup() {
    step "Step 6: Cleanup"

    info "Deleting test namespace '$TEST_NS'..."
    kubectl delete ns "$TEST_NS" --ignore-not-found --timeout=120s
    ok "Test namespace deleted"

    info "Removing StorageClass annotation..."
    kubectl annotate sc "$SC_NAME" resize.topolvm.io/enabled- 2>/dev/null || true
    ok "StorageClass annotation removed"

    info "Uninstalling pvc-autoresizer Helm release..."
    helm uninstall pvc-autoresizer -n "$AUTORESIZER_NS" 2>/dev/null || true
    ok "Helm release uninstalled"

    info "Deleting autoresizer namespace..."
    kubectl delete ns "$AUTORESIZER_NS" --ignore-not-found --timeout=60s
    ok "Cleanup complete"
}

# ──────────────────────────────────────────────
# Main
# ──────────────────────────────────────────────
main() {
    local mode="${1:-all}"

    echo -e "${CYAN}"
    echo "╔════════════════════════════════════════════════════╗"
    echo "║   pvc-autoresizer Verification on EKS + EBS CSI   ║"
    echo "╚════════════════════════════════════════════════════╝"
    echo -e "${NC}"

    case "$mode" in
        install)
            preflight
            install_autoresizer
            annotate_sc
            ;;
        test)
            create_test_resources
            fill_volume
            observe_resize
            ;;
        cleanup)
            cleanup
            ;;
        all)
            preflight
            install_autoresizer
            annotate_sc
            create_test_resources
            fill_volume
            observe_resize

            echo
            step "Verification complete!"
            ok "pvc-autoresizer works with EBS CSI on EKS"
            echo
            read -rp "Press Enter to cleanup test resources (or Ctrl+C to keep them)... "
            cleanup
            ;;
        *)
            echo "Usage: $0 [install|test|cleanup|all]"
            exit 1
            ;;
    esac
}

main "$@"
