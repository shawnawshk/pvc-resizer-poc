# pvc-autoresizer with AWS EBS on EKS — Analysis

## 1. Does pvc-autoresizer work with AWS EBS? If yes, how?

**Yes, it works with AWS EBS via the EBS CSI driver.** pvc-autoresizer is **CSI-driver agnostic** — it doesn't talk to AWS APIs at all.

### Architecture

```
pvc-autoresizer                         EBS CSI Driver
    │                                        │
    ├─ Monitors volume usage via             │
    │  Prometheus or K8s Metrics API         │
    │                                        │
    ├─ When free space < threshold:          │
    │  patches PVC .spec.resources.          │
    │  requests.storage to a larger value    │
    │                                        │
    └──────── PVC patched ──────────────────►│
                                             ├─ Detects PVC size change
                                             ├─ Calls EC2 ModifyVolume API
                                             ├─ Waits for EBS modification
                                             └─ Runs online filesystem resize
                                                (resize2fs / xfs_growfs)
```

The autoresizer simply **patches the PVC spec** — the same thing a human would do with `kubectl patch`. The EBS CSI driver then handles the actual AWS-side volume expansion. So pvc-autoresizer is purely the "automation trigger" layer; the heavy lifting is 100% done by the EBS CSI driver's existing volume expansion capability.

### Requirements for this to work with EBS

- EBS CSI driver must be installed (which customer already has)
- EBS CSI driver must support `NodeGetVolumeStats` (it does — this is how kubelet reports volume usage metrics)
- StorageClass must have `allowVolumeExpansion: true`

---

## 2. Is it compatible with existing EBS usage on EKS?

**Yes — and this is the good news.** No CRDs are involved. The project uses **annotations only**.

### On the StorageClass (one-time change)

```yaml
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: ebs-gp3            # can be the existing StorageClass
  annotations:
    resize.topolvm.io/enabled: "true"   # ← add this annotation
provisioner: ebs.csi.aws.com            # ← keeps using EBS CSI, no change
allowVolumeExpansion: true               # ← must be true (may already be)
parameters:
  type: gp3
```

**You do NOT need a new/dedicated StorageClass.** You can annotate the existing one. The only gotcha: the default `gp2` StorageClass that EKS ships with has `allowVolumeExpansion: false` — that needs to be changed to `true`.

Alternatively, if you pass `--no-annotation-check` to the controller, you don't even need the StorageClass annotation — it will apply to all PVCs with the right PVC-level annotations.

### On each PVC you want auto-resized

```yaml
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: my-data-pvc
  annotations:
    resize.topolvm.io/storage_limit: "500Gi"   # ← required: upper bound
    resize.topolvm.io/threshold: "20%"          # ← optional: trigger when <20% free (default 10%)
    resize.topolvm.io/increase: "20%"           # ← optional: grow by 20% each time (default 10%)
    resize.topolvm.io/inodes-threshold: "20%"   # ← optional: inode threshold
spec:
  accessModes: [ReadWriteOnce]
  storageClassName: ebs-gp3
  resources:
    requests:
      storage: 50Gi
```

### Migration effort assessment

**It is NOT a rip-and-replace.** The migration is incremental:

| What | Effort |
|------|--------|
| Install pvc-autoresizer controller | Helm install — straightforward |
| Modify StorageClass | Add annotation + ensure `allowVolumeExpansion: true` — low risk, no impact on existing PVCs |
| Annotate existing PVCs | Add 1-3 annotations per PVC — **no disruption**, no pod restart needed |
| Metrics source | Need either Prometheus/VictoriaMetrics or K8s Metrics API (metrics-server). Most EKS clusters already have one of these |

**Existing PVCs continue to work exactly as before.** You're just adding annotations to opt them into auto-resizing. PVCs without the annotations are completely unaffected.

---

## 3. What else to consider? (Gotchas & Considerations)

### EBS-specific limitations

| Concern | Detail |
|---------|--------|
| **EBS modification cooldown** | EBS allows **max 4 modifications per volume per 24-hour rolling window**. If pvc-autoresizer triggers resizes too frequently (small threshold + small increase), you can hit this limit and the resize will fail. **Recommendation:** use larger increase values (e.g., 20-30%) to avoid frequent small bumps. |
| **Size can only increase** | EBS volumes cannot shrink. If the autoresizer over-provisions, that storage cost is permanent. The `storage_limit` annotation is critical to cap runaway growth. |
| **gp2 IOPS scaling** | With gp2, IOPS scale with volume size (3 IOPS/GiB). Auto-growing a gp2 volume also grows its IOPS, which can change performance characteristics and cost. gp3 is better here since IOPS are decoupled from size. |

### EBS volume expansion — how it works under the hood

The EBS CSI driver supports **online volume expansion** — no pod restart or volume detach needed:

1. pvc-autoresizer patches the PVC's `spec.resources.requests.storage` to a larger value
2. The `csi-resizer` sidecar in the EBS CSI controller detects the change
3. It calls the AWS EC2 `ModifyVolume` API to increase the EBS volume size
4. Once the EBS modification reaches the `optimizing` state (usually within seconds), the new size takes effect at the block device level
5. The EBS CSI driver's node component performs an online filesystem resize (`resize2fs` for ext4, `xfs_growfs` for XFS)
6. The PVC's `.status.capacity.storage` is updated to reflect the new size

All current EBS volume types support online expansion: gp2, gp3, io1, io2, st1, sc1.

**IAM requirement:** The EBS CSI driver's IAM role needs `ec2:ModifyVolume` permission (included in the AWS managed policy `AmazonEBSCSIDriverPolicy`).

### Operational considerations

| Concern | Detail |
|---------|--------|
| **Metrics dependency** | The controller **requires** either Prometheus or K8s Metrics API to read volume usage. If Prometheus goes down, auto-resizing stops. This is a single point of failure for the automation. |
| **Polling interval** | Default is 10 seconds. For bursty workloads that fill disks quickly, this might not be fast enough. For steady-state, it's fine. |
| **`storage_limit` is mandatory** | Every PVC must have a limit annotation. Without it, the PVC is skipped. This is actually a safety feature — no runaway growth — but means you need to think about limits upfront. |
| **`volumeMode: Filesystem` only** | Block-mode PVCs are not supported (no filesystem metrics to monitor). |
| **Webhook** | The Helm chart installs a mutating webhook for PVCs. In production, ensure the webhook's TLS certs are properly managed (cert-manager or self-signed). Webhook failures could block PVC creation. |
| **No shrink / no alerting** | It only grows, never shrinks. It doesn't alert you — it just resizes. You'll want separate monitoring/alerting to track resize events and costs. |
| **Cost visibility** | Auto-growing EBS volumes means auto-growing your AWS bill. Make sure the team has CloudWatch or Cost Explorer visibility into EBS spend, and that `storage_limit` values are set responsibly. |

---

## 4. Recommendations

1. **Start small** — pick a few non-critical PVCs, annotate them, and observe the behavior for a week
2. **Use `--no-annotation-check` + PVC-level annotations** — this is the least invasive approach, no StorageClass changes needed
3. **Set conservative `storage_limit` values** — prevents bill shock
4. **Use larger `increase` values (20-30%)** — fewer resize events = fewer chances to hit the EBS cooldown
5. **Ensure Prometheus/metrics reliability** — if metrics go down, resizing stops
6. **Monitor resize events** — the controller emits Kubernetes events on PVCs when it resizes; set up alerts on these
7. **Prefer gp3 over gp2** — decoupled IOPS means auto-resizing doesn't have side effects on performance characteristics

---

## Bottom line

It's not too good to be true — it's a well-designed automation layer on top of standard Kubernetes PVC expansion. The "magic" is just patching PVCs, which the EBS CSI driver already knows how to handle. The real risks are in EBS-side constraints (cooldown, no shrink) and metrics availability, not in the tool itself.

---

## 5. Verification — Live Test on EKS (2026-04-23)

### Cluster environment

| Component | Detail |
|-----------|--------|
| Cluster | `tf-eks-demo`, EKS 1.35, us-west-2 |
| EC2 nodes | 3x ARM64 Graviton (Karpenter spot): c8gd.2xlarge, c8gn.2xlarge, c7gd.2xlarge |
| EBS CSI driver | v1.x, running (2 controller pods, 3 node DaemonSet pods) |
| StorageClass | `gp3` (default), provisioner `ebs.csi.aws.com`, `allowVolumeExpansion: true` |
| Metrics source | K8s Metrics API (metrics-server) |

### What we installed

```bash
helm install pvc-autoresizer pvc-autoresizer/pvc-autoresizer \
  --namespace pvc-autoresizer \
  --create-namespace \
  --set "controller.args.useK8sMetricsApi=true" \
  --set "controller.args.interval=10s"
```

- 2 controller replicas deployed on EC2 nodes
- Leader election active — one pod is the active controller
- Multi-arch image worked on ARM64/Graviton without issues

### Test setup

| Parameter | Value |
|-----------|-------|
| Initial PVC size | 1Gi |
| Storage limit | 3Gi |
| Threshold | 50% (trigger when <50% free) |
| Increase | 1Gi per event |
| Data written | 600MB via `dd` |

### Stage-by-stage test results

| Stage | What happened | Status |
|-------|---------------|--------|
| **Preflight** | 3 EC2 nodes (ARM64 Graviton, Karpenter spot) ready. EBS CSI running (2 controller + 3 node pods). metrics-server working. gp3 SC with `allowVolumeExpansion: true`. | Pass |
| **1. Install** | Helm chart v0.17.0 / app v0.20.0 deployed. 2/2 controller pods Running on EC2 nodes. Mutating webhook registered. RBAC (ClusterRole + ClusterRoleBinding) created. Leader election acquired. | Pass |
| **2. Annotate SC** | `resize.topolvm.io/enabled=true` added to gp3 StorageClass. No impact on existing PVCs. | Pass |
| **3. Create test resources** | PVC Bound at 1Gi → EBS `vol-06363651b5e512621` (ext4). Pod Running on `ip-10-6-41-237`. Filesystem: 974M total, 958M free (1% used). | Pass |
| **4. Fill volume** | 600MB written in 3.1s via `dd`. Filesystem now 63% used / 37% free — below the 50% threshold. PVC spec still 1Gi (autoresizer hasn't polled yet). | Pass |
| **5. Auto-resize** | ~30s: autoresizer detected breach (`available=357M < threshold=487M`), patched PVC spec 1Gi→2Gi. ~35s: EBS CSI called `ModifyVolume`. ~60s: `FileSystemResizeSuccessful` — kubelet ran online `resize2fs`, filesystem grew to 2.0G. Pod never restarted. | Pass |
| **6. Cleanup** | Test namespace deleted. SC annotation removed. Helm release uninstalled. Autoresizer namespace deleted. Webhook removed. Cluster back to original state — verified clean. | Pass |

### Results — timeline

All times relative to PVC creation. Derived from actual `kubectl describe pvc` event ages.

| Time | Event |
|------|-------|
| T+0s | PVC created (1Gi, StorageClass `gp3`) |
| T+3s | EBS volume `vol-06363651b5e512621` provisioned, PV bound (ext4) |
| T+15s | Pod Running, volume mounted. Filesystem: 974M total, 958M free (1% used) |
| T+18s | Started writing 600MB via `dd` |
| T+21s | Write complete. Filesystem: 601M used, 358M free (63% used, 37% free — below 50% threshold) |
| T+65s | Autoresizer detected low space, patched PVC spec from 1Gi → 2Gi |
| T+65s | `csi-resizer` called EC2 `ModifyVolume` API |
| T+70s | EBS modification applied, `FileSystemResizeRequired` event emitted |
| T+95s | kubelet ran online `resize2fs`, `FileSystemResizeSuccessful`. Filesystem now 2.0G. Pod never restarted |

### Event log (from `kubectl describe pvc`)

```
Normal  Resized                     pvc-autoresizer    PVC volume is resized to 2Gi
Normal  ExternalExpanding           volume_expand      waiting for an external controller to expand this PVC
Normal  Resizing                    external-resizer   External resizer is resizing volume pvc-...
Normal  FileSystemResizeRequired    external-resizer   Require file system resize of volume on node
Normal  FileSystemResizeSuccessful  kubelet            MountVolume.NodeExpandVolume succeeded for volume "pvc-..."
```

### Controller log (key line)

```json
{"logger":"pvc-autoresizer.resize","msg":"resize started",
 "namespace":"autoresizer-test","name":"test-pvc",
 "from":1073741824,"to":2147483648,
 "threshold":510351360,"available":374751232,
 "inodesThreshold":6553,"inodesAvailable":65524}
```

### Key observations

1. **It works end-to-end with EBS CSI on EKS.** No special configuration beyond annotations.
2. **Online resize — no pod restart.** The filesystem grew from 974M to 2.0G while the pod was running. No disruption.
3. **Total time from threshold breach to usable space: ~90 seconds.** Most of this is EBS `ModifyVolume` propagation + kubelet filesystem resize.
4. **ARM64/Graviton compatible.** The controller image ran on Graviton nodes without any issues.
5. **Metrics-server mode works.** No Prometheus needed for basic operation (though Prometheus gives more flexibility).
6. **Initial "failed to get volume stats" logs are normal.** These appear before the pod mounts the volume and kubelet starts reporting metrics. They clear up once the pod is running.

### Reproduction script

See `verify-autoresizer.sh` in this directory — a self-contained script that runs the full install-test-cleanup cycle with color-coded output and automatic polling.



#### Event chain observed on PVC

```
Resized                     → pvc-autoresizer patches PVC to 2Gi
ExternalExpanding           → K8s volume_expand controller hands off
Resizing                    → EBS CSI csi-resizer calls EC2 ModifyVolume
FileSystemResizeRequired    → EBS volume expanded, filesystem resize needed on node
FileSystemResizeSuccessful  → kubelet ran resize2fs online on ip-10-6-41-237, done
```

#### Controller decision log

```json
{"msg":"resize started", "from":1073741824, "to":2147483648,
 "threshold":510351360, "available":374751232,
 "inodesThreshold":6553, "inodesAvailable":65524}
```

Translation: 357M available < 487M threshold (50% of 974M usable) → grow from 1Gi to 2Gi.
