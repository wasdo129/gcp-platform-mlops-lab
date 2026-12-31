# Phase 5 Qwen3 CPU serving

## Phase 5.4 CPU serving results

On 31 December 2026, Qwen3-1.7B ran with vLLM 0.34.0 in BF16 on a dedicated `e2-standard-8` node with AVX2. Argo CD synced revision `211b7a6389cc1de4c24bb6ef79e81ddfa89a74c5`. The smoke test passed after warm-up, including streaming, cancellation, slot reuse and rejection of an oversized context.

| Test | Time to first text (TTFT) | Full response | Output tokens | Tokens/s |
| --- | ---: | ---: | ---: | ---: |
| First request after Pod replacement | 158.51 s | 306.85 s | 33 | 0.11 |
| Two-token warm-up after another replacement | 154.23 s | 294.52 s | 2 | 0.01 |
| Next two requests, mean | 2.16 s | 8.33 s | 33 each | 3.97 |
| Ten sequential requests on the warm model, mean | 2.12 s | — | 33 each | 3.76 |

Both replacement tests started after `Ready` with a zero TTFT count. Client timings include the local port-forward and exclude model download and startup. The first request remained slow after readiness. A two-token warm-up restored normal response times in this trial. The cause of the delay remains open. Allow for this delay before sending user traffic.

### Snapshot failure and recovery on GKE

In the temporary `llm-serving-test` namespace, a deliberately wrong SHA-256 for `LICENSE` stopped the snapshot init container with `SHA-256 mismatch: LICENSE.part`. The test Service had no ready endpoints. A fresh Pod with the original lock downloaded and verified all 10 files. A second pass with `--verify-only` confirmed every checksum.

The live Qwen Pod kept its UID and had zero restarts. Argo CD reported `Synced` and `Healthy`. The test namespace was deleted. This check covered the loader only. A full Helm rollback followed by an inference request remains untested.

## Local FP32 baseline — DEFERRED (host memory gate)

The complete snapshot passed size and SHA-256 verification. The last preflight had approximately 8.64 GiB available, below the 9.6 GiB gate. Full model loading and inference were deferred. The synthetic model benchmark only validates the measurement script.

### Rerun after the memory gate passes

The pinned [model lock](../../gitops/charts/qwen-serving/files/model-lock.json) contains the Apache-2.0 license, revision, sizes and SHA-256 hashes. The two weight hashes and tokenizer JSON hash come from Hugging Face LFS metadata. Hashes for the remaining configuration and license files were computed from the exact upstream revision. Total download is 4,079,434,577 bytes (3.80 GiB), excluding dependencies. Keep the snapshot and reports outside the checkout.

The Mac preflight showed ARM64, 10 logical CPUs, 16 GiB RAM and 59 GiB free disk. The macOS memory-pressure command reported 62% system-wide free memory, about 10 GiB as a rough indicator. Recheck before loading FP32. Inspect the pressure level and swap as well as the free percentage. For the initial 16 GiB Mac run require normal pressure, no swap use and about 10 GiB available by this estimate. The index lists 4,063,479,808 bytes of stored tensors, or up to 7.57 GiB when all are widened to FP32. The loader maps safetensors shards and converts tensors serially, which avoids requiring an extra anonymous copy of the complete BF16 checkpoint. Mapped pages, temporary tensors and framework overhead can still raise the peak. Stop if the preflight fails or pressure rises. Use native macOS ARM64 Python 3.11 with the pinned dependency versions. Capture the resolved environment with the benchmark report.

```bash
memory_pressure -Q
sysctl kern.memorystatus_vm_pressure_level vm.swapusage
df -h . /tmp
run_dir=$(mktemp -d /tmp/qwen-baseline.XXXXXXXX)
python3.11 -m venv "$run_dir/venv"
py="$run_dir/venv/bin/python"
"$py" -m pip install -r apps/qwen-baseline/requirements.txt
"$py" -m pip freeze > "$run_dir/requirements-resolved.txt"
"$py" gitops/charts/qwen-serving/files/model_snapshot.py \
  gitops/charts/qwen-serving/files/model-lock.json "$run_dir/model"
HF_HUB_OFFLINE=1 HF_ENABLE_PARALLEL_LOADING=false "$py" apps/qwen-baseline/benchmark.py "$run_dir/model" |
  tee "$run_dir/benchmark.json"
```

Run in a shell with `set -o pipefail`. The report separates model loading, tokenization and generation. TTFT is the first generated token callback, excluding tokenization. Peak RSS is the whole Python process, including model load. ARM64 memory bandwidth, kernels and variable cache warmth differ from GCE AMD64. The local numbers establish a reference for correctness and observation, with native GCE qualification required for sizing.

## CPU qualification gate

The upstream vLLM 0.34.0 CPU image is pinned in chart values. Registry metadata confirmed `linux/amd64` and entrypoint `vllm serve`. No custom build is planned unless the verified upstream image fails a target requirement. vLLM documents Linux AVX2 with limited functionality and recommends AVX-512F. Linux Arm needs NEON and Apple Silicon CPU support is experimental. E2 host selection can vary. Check the allocated node's actual flags and image behavior, then confirm BF16, `--kv-cache-memory-bytes`, `nobind`, warm-up and restrictive security context on native AMD64. Inspect the CLI help and logs; ARM64 emulation is insufficient. If the upstream image needs additional capabilities or a different machine, stop for review. [Pinned vLLM CPU documentation](https://docs.vllm.ai/en/v0.34.0/getting_started/installation/cpu/)

## Temporary pool, after separate infrastructure approval

For **complete lab teardown**, follow the [lifecycle runbook](lifecycle.md#4-back-up-and-remove-the-lab) and run `bash scripts/gke-down.sh`. It handles Qwen cleanup, the serving-only plan and the platform backup and deletion. Use the pool-only procedure below when retaining the platform or migrating the serving pool.

Use a reviewed checkout and coordinate a single operator. The scripts use the shared lifecycle lock, the lab GCS backend and the default workspace. Review each plan for exactly one serving pool action. Unknown drift, deferred changes, replacements and other managed changes stop the operation. Review any snapshot changes separately.

### Remove serving while retaining the platform

Stop serving clients and run the shared cleanup helper. If Qwen is deployed, verify its revision and confirm the cascade. Review and approve the serving-only delete plan separately. The helper checks workloads and endpoints, verifies node placement, rechecks the saved plan after approval and confirms pool absence in Terraform and GKE.

```bash
bash scripts/serving-down.sh
```

### Create the serving pool

Keep the existing node egress setting. Require a clean disabled baseline before planning creation.

```bash
(
  set -euo pipefail
  source scripts/lab-common.sh
  source scripts/serving-down.sh
  begin_teardown
  test "$(serving_inventory)" = absent
  assert_serving_namespace_empty

  baseline="$WORK_DIR/baseline.tfplan"
  tf plan -input=false -lock-timeout=30s -var=allow_public_node_egress=true \
    -var=enable_serving_pool=false -out="$baseline"
  tf show -json "$baseline" | jq -L scripts -e --arg project "$PROJECT" --arg zone "$ZONE" \
    --arg cluster "$CLUSTER" 'include "serving-drift"; serving_baseline_clean($project; $zone; $cluster)'

  plan="$WORK_DIR/serving.tfplan"
  tf plan -input=false -lock-timeout=30s -var=allow_public_node_egress=true \
    -var=enable_serving_pool=true -out="$plan"
  tf show -json "$plan" | jq -L scripts -e --arg operation create --arg project "$PROJECT" \
    --arg zone "$ZONE" --arg cluster "$CLUSTER" -f scripts/serving-plan.jq
  tf show -no-color "$plan"
  confirm "create $PROJECT/$ZONE/$CLUSTER/serving"
  tf apply -input=false -lock-timeout=30s "$plan"
)
```

Confirm that the platform pool identity and settings are unchanged, the dedicated labels and taint match the chart, and PostgreSQL and MLflow Pod UIDs and counters are unchanged. The serving pool has one node and no autoscaling. Delete it when the experiment ends. The platform up script sets the feature false explicitly and rejects deletion plans. Full teardown requires confirmed pool absence in both Terraform and GKE before PostgreSQL or MLflow changes. Use the reviewed checkout containing these guards for lifecycle operations.

## Migrate the dedicated pool from e2-standard-4 to e2-standard-8

Treat deletion and creation as separate approved operations. Keep the Application absent throughout. Record node provider IDs, the platform pool MIG, PVC identity, and platform Pod UIDs, readiness and restart counts. Check zonal machine-type availability and regional CPU, instance, external-IP and disk quota, plus the project-wide CPU quota. A listed machine type and sufficient quota do not guarantee zonal stock.

1. Use the reviewed checkout containing the cleanup helper and the matching audited snapshot. Run `bash scripts/serving-down.sh` to compare the pool managed instance group (MIG) in state and GKE. The historical revision `87eb3013b1af24790a7d94659e64c71de29cafd8` predates the helper. Check the delete plan contains only `google_container_node_pool.serving[0] — delete`. Retain the audited serving read snapshot for this step.
2. After separately approved deletion, verify the pool is absent from both Terraform state and the GKE API. Confirm the platform MIG, workloads, PVC and health still match the baseline. From the approved upgrade revision, run the pool creation workflow above. Require the clean disabled baseline and exactly one serving create. Before confirming, inspect the saved plan for one e2-standard-8, 50 GB pd-balanced boot disk, existing node account, public egress, expected label and NoSchedule taint. Snapshots of plans made before deletion cannot serve as the create plan.
3. After separately approved creation, compare state, the new GKE pool and Compute MIG, and verify one Ready AMD64 node with the expected isolation, healthy platform and sufficient actual resources. The frozen serving read snapshot contains the previous MIG and machine type. If the refreshed cluster projection differs, capture the complete new projection and independently verify it against state and GKE/Compute data. Review an exact update of `scripts/serving-pool-read.json` before using it. Never regenerate it automatically from a rejected plan. Require a strict zero-change enabled baseline and a strict read-only delete plan before scheduling any serving workload.
4. If creation fails and live inventory or state is ambiguous, stop and reconcile identity. If the pool is absent in both places, rollback uses the old approved revision and its own guarded create procedure for e2-standard-4. If the new pool exists, first establish its strict delete path as in step 3 and remove it only with approval. Recreating either size produces a new MIG and may require review of its exact projection. Keep serving offline until the restored pool passes the baseline and delete guard.

With the previous node's system requests of 509m and 1030 MiB, a planning estimate of 7910m and about 28.4 GiB allocatable leaves roughly 3400m CPU and 15.4 GiB schedulable memory after the new serving request. System working sets vary. Before rollout require a fresh memory and filesystem preflight. Four OpenMP threads match the CPU request, while the 6000m limit allows room for other runtime threads. E2 host CPU flags can differ after pool recreation. Repeat native qualification on the new node before the approved cold start.

## GitOps serving, after separate rollout approval

From a reviewed checkout, verify a full Git SHA reachable from published `origin/main`. The standalone Application uses manual sync. Confirm the target node has at least 4000m schedulable CPU and 12 GiB schedulable memory, with at least 22 GiB of measured node memory available before the Pod starts plus disk space for the image and 12 GiB model cache. Record current App health, MLflow/PostgreSQL UIDs, restart counts and node pressure before syncing.

```bash
export KUBECONFIG="$HOME/.llmops-lab/lab.kubeconfig"
reviewed_sha=$(git rev-parse HEAD)
git fetch origin main
git merge-base --is-ancestor "$reviewed_sha" origin/main
git show "$reviewed_sha:gitops/applications/qwen-serving.yaml" |
  sed "s/@GIT_REVISION@/$reviewed_sha/g" | kubectl apply -f -
# From an authenticated Argo CD CLI session:
argocd app sync qwen-serving --revision "$reviewed_sha" --timeout 2400
kubectl -n llm-serving rollout status deployment/qwen-serving --timeout=45m
kubectl -n llm-serving port-forward --address 127.0.0.1 service/qwen-serving 18000:8000
```

In a separate terminal run `python3 scripts/qwen-smoke.py`. Save the smoke measurements, then repeat success requests with the fixed benchmark prompts to compare TTFT, TPOT and throughput. Verify valid streaming, client disconnect followed by successful slot reuse, and context rejection. Report client timing with network overhead and note that SSE chunks can combine tokens.

- Record Pod scheduling, init download duration, engine startup and first readiness. Observe `kubectl -n llm-serving get pods -w` and `kubectl -n llm-serving logs deploy/qwen-serving -c snapshot`. Verify a deliberately bad checksum or path locally and confirm that no endpoint becomes ready.
- Collect memory peak from the container cgroup `memory.peak` when exposed, plus `kubectl top nodes` and `kubectl -n llm-serving top pods --containers` during cold start and generation. The bounded 512 MiB shared-memory volume is charged to workload memory. A metrics-server snapshot alone can miss peaks. Check CPU throttling and leave at least 512 MiB below the 20 GiB limit at peak (maximum 19.5 GiB). Record snapshot init and engine startup times separately. Eager execution bypasses the CPU AOT compilation path. The probe allows approximately 1200 seconds for startup after the snapshot init.
- Review warning events and container termination states. Require zero unexpected restarts, OOMKilled, evictions or unresolved Pending Pods, `MemoryPressure=False`, all platform Applications healthy, PostgreSQL Ready and MLflow health OK. Compare Pod UIDs and restart counters with the preflight.

## Serving Node Recreation Acceptance Test

Run only with separate approval for live tests. Exercise both replacement of the underlying node while the Application remains deployed and independent removal and recreation of the serving pool. Continue to use the existing Terraform backend, plan guard and GitOps workflow above.

### Initial serving state

1. Create the serving pool with the reviewed pool-only create plan. Wait for one Ready node with the GKE pool label `cloud.google.com/gke-nodepool=serving`, custom pool label `llmops.workload=serving` and taint `llmops.workload=serving:NoSchedule`. The separate platform pool must retain its original identity and configuration.
2. Sync the reviewed Application. Run the API smoke test. Record the Application Git SHA, Deployment UID and generation, model lock revision and checksum, requested vLLM image and resolved image ID, Service UID and ClusterIP, serving node UID and Pod UID. Record all platform Pod UIDs and restart counts. Check all platform Applications are healthy, PostgreSQL is Ready and MLflow health is OK.
3. Verify the vLLM Pod is on the serving pool, and no Argo CD, MLflow or PostgreSQL Pod is there. Check every Ready serving node, including any transient surge during a managed operation. The chart requires the stable custom pool label and AMD64 via node affinity. Its toleration permits the dedicated taint. Platform workloads lack that toleration. A missing serving node leaves vLLM Pending rather than placing it on the platform pool.

These read-only commands capture placement, identity and the mounted revision. Save output privately outside Git.

```bash
kubectl get nodes -L cloud.google.com/gke-nodepool,llmops.workload,kubernetes.io/arch
kubectl get nodes -l cloud.google.com/gke-nodepool=serving -o json |
  jq '.items[] | {name:.metadata.name,uid:.metadata.uid,labels:.metadata.labels,taints:.spec.taints}'
kubectl -n argocd get application qwen-serving -o jsonpath='{.spec.source.targetRevision}{"\n"}'
kubectl -n llm-serving get deploy,svc,pods -o json |
  jq '.items[] | {kind, name:.metadata.name, uid:.metadata.uid, generation:.metadata.generation, clusterIP:.spec.clusterIP, node:.spec.nodeName, containers:.status.containerStatuses}'
kubectl -n llm-serving get configmap qwen-serving-snapshot -o json |
  python3 -c 'import base64,json,sys; lock=base64.b64decode(json.load(sys.stdin)["binaryData"]["model-lock.json"]); print(json.loads(lock)["revision"])'
kubectl -n llm-serving logs deployment/qwen-serving -c snapshot
kubectl -n argocd get applications
kubectl -n ml-platform get cluster.postgresql.cnpg.io mlflow-postgres
kubectl get --raw /api/v1/namespaces/ml-platform/services/http:mlflow:5000/proxy/health
```

### Node replacement with Application preserved

1. Use a separately approved GKE managed node replacement or observe a scheduled replacement on the serving pool only. Keep the Application, Deployment, Service and desired replica count in place. Record the replacement operation and watch the old node and Pod disappear. Leave the platform pool untouched.
2. Confirm the new node has a different UID, is Ready, and inherits the same pool labels and taint. Confirm a different vLLM Pod UID and placement on that serving node. The Deployment controller must recover its replica without a manual resync or a change to the pinned Git SHA.
3. The Pod's disk-backed `emptyDir` is lost on Pod replacement and is shared only across containers in that Pod. A container restart can reuse it. The init container on the new Pod fetches the same ~3.80 GiB snapshot and verifies every SHA-256 before the inference container starts. Record the successful init exit code and the `Verified` lines for every locked file. A missing file is downloaded and verified before startup. A checksum mismatch, unexpected cache entry or unavailable upstream prevents readiness. An interrupted init may retry an expected partial download. A corrupted complete file fails closed until the Pod volume is replaced. Each init attempt is capped at 900 seconds and the deployment has a separate rollout deadline. With one replica, expect API downtime during node recovery, download and warm-up. [Kubernetes emptyDir lifecycle](https://kubernetes.io/docs/concepts/storage/volumes/#emptydir)
4. Require the same Deployment UID and generation, Service UID and ClusterIP, Git revision, model revision and vLLM digest. Wait for Deployment availability, a ready EndpointSlice on the new Pod and successful model listing, chat completion and SSE. A port-forward attached to the old Pod may close and can be restarted locally. Record time from node loss to readiness and first successful inference.
5. During and after recovery, check PostgreSQL readiness and MLflow health. Compare platform node and Pod UIDs, readiness and restart counters. Require no unexpected platform restarts, migrations, OOM or eviction. Serving unavailability is expected within this test window.

### Full pool removal and recreation

Run the pool-only cleanup above and approve the cascade and serving-pool delete plan separately. Confirm the pool is absent in both GKE and Terraform state while the platform and its data services remain healthy. Repeat the initial creation and GitOps sync from the same approved revision. Verify a fresh node, verified model download, readiness and API smoke test. A new Service UID or ClusterIP is expected here because the Application was intentionally removed. Record both scenarios independently.

## Rollback and cleanup

The following cleanup retains the platform. For full teardown, use the lifecycle command above.

For an upgrade, locally render the last-good source and apply the Application pinned to its prior full SHA, then explicitly sync and repeat API, readiness and platform health checks. A one-replica Recreate rollback causes downtime and can fetch the verified snapshot again. For a first rollout, use the pool-only cleanup above. Leave the empty serving namespace for inspection or remove it separately after inventory. Recheck the original pool, platform health and inventory for leftover serving disks or addresses. This operation leaves the database and its backup lifecycle intact.

Budget approximately USD 0.36 per additional node-hour for one on-demand e2-standard-8, its 50 GB balanced disk and ephemeral external IPv4. Four hours is about USD 1.44 before transfer, logs and taxes. Verify Frankfurt rates before provisioning. [Capacity and cost assumptions](../architecture/phase-5-llm-serving.md#gke-capacity-and-cost)
