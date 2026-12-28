#!/usr/bin/env bash
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
fixture=$(mktemp -d)
trap 'rm -rf -- "$fixture"' EXIT
export LLMOPS_RUNTIME_DIR="$fixture/runtime" LLMOPS_BACKUP_DIR="$fixture/backups"
export log="$fixture/events"
mkdir "$fixture/scripts"
cp "$repo"/scripts/{gke-down,serving-down,lab-common,postgres-backup}.sh "$repo"/scripts/serving-*.{jq,json} "$fixture/scripts/"

# Only the disposable copy gets the command stubs. Keep the real lock, backup,
# saved-plan checks and jq guards, including the platform destroy allowlist.
cat >>"$fixture/scripts/lab-common.sh" <<'MOCK'
require_commands() { command -v jq shasum >/dev/null; }
check_project() { :; }
check_target() { :; }
check_terraform() { :; }
confirm() {
  printf 'confirm %s\n' "$1" >>"$log"
  [[ "$scenario" != "cancel-${1%% *}" ]] || die "Cancelled."
  if [[ "$scenario" == changed-plan && "$1" == delete* ]]; then
    echo changed >>"$WORK_DIR/serving.tfplan"
  fi
  if [[ "$1" == DESTROY* ]]; then
    case "$scenario" in
      changed-destroy) echo changed >>"$WORK_DIR/destroy.tfplan" ;;
      missing-destroy) rm "$WORK_DIR/destroy.tfplan" ;;
      linked-destroy)
        mv "$WORK_DIR/destroy.tfplan" "$fixture/linked"
        ln -s "$fixture/linked" "$WORK_DIR/destroy.tfplan"
        ;;
    esac
  fi
  if [[ "$scenario" == replaced-app && "$1" == CASCADE* ]]; then
    jq '.metadata.uid = "replacement"' "$fixture/app" >"$fixture/new"
    mv "$fixture/new" "$fixture/app"
  fi
}
fixture_pool=$(jq -cn --arg project "$PROJECT" --arg location "$ZONE" --arg cluster "$CLUSTER" \
  --arg id "$CLUSTER_ID/nodePools/serving" '
  {$id, $project, $location, $cluster, name:"serving", instance_group_urls:["fixture-mig"]}')
tf() {
  [[ -d "$LAB_DIR/lifecycle.lock" ]] || die "Missing lifecycle lock."
  case "$1 $2" in
    'init -input=false') [[ "$*" == *prefix=llmops/gke-lab ]] ;;
    'output -raw') echo "$CLUSTER_ID" ;;
    'show -json')
      if [[ $# == 2 ]]; then
        jq -cn --argjson pool "$fixture_pool" --arg scenario "$scenario" --arg state "$(cat "$fixture/state")" '
          def resource($address; $values): {address:$address, type:"google_container_node_pool", mode:"managed",
            provider_name:"registry.terraform.io/hashicorp/google", values:$values};
          {values:{root_module:{resources:([resource("google_container_node_pool.cpu"; {})] +
            (if $state == "absent" then [] else [resource("google_container_node_pool.serving[0]";
              if $scenario == "wrong-state" then $pool | .cluster = "other" else $pool end)] end))}}}'
      else
        cat "$3"
      fi ;;
    'show -no-color') echo "Review ${3##*/}" >>"$log" ;;
    'plan '*)
      local path=${!#}
      path=${path#-out=}
      printf 'plan %s\n' "${path##*/}" >>"$log"
      [[ "$*" == *-var=enable_serving_pool=false* && "$path" == "$WORK_DIR/"* ]] || die "Unexpected plan."
      jq -cn --argjson pool "$fixture_pool" --arg scenario "$scenario" --arg mode "$2" '
        def delete($address; $before): {address:$address, mode:"managed", change:{actions:["delete"], before:$before, after:null}};
        {complete:true, errored:false, applyable:true, resource_changes:[
          if $mode == "-destroy" then delete("google_container_cluster.lab"; $pool | .name = .cluster)
          else delete("google_container_node_pool.serving[0]"; $pool) end,
          if $scenario == "foundation" or ($scenario == "bad-plan" and $mode != "-destroy")
          then delete("google_storage_bucket.foundation"; {}) else empty end]}' >"$path" ;;
    'apply -input=false')
      [[ "$3" == -lock-timeout=30s && "$4" == "$WORK_DIR/"* && -s "$4" ]] || die "Expected saved plan."
      echo "apply ${4##*/}" >>"$log"
      if [[ "$4" == */serving.tfplan ]]; then
        [[ "$scenario" != failed-delete ]] || return 1
        if [[ "$scenario" != still-in-state ]]; then echo absent >"$fixture/state"; fi
        if [[ "$scenario" != still-live ]]; then echo absent >"$fixture/live"; fi
      fi ;;
    *) die "Unexpected Terraform command: $*" ;;
  esac
}
gcloud() {
  case "$1 $2 $3" in
    'container node-pools list')
      if [[ $(cat "$fixture/live") == absent ]]; then echo '[{"name":"cpu"}]'
      else echo '[{"name":"cpu"},{"name":"serving"}]'; fi ;;
    'container node-pools describe')
      jq -cn --arg link "https://container.googleapis.com/v1/$CLUSTER_ID/nodePools/serving" --arg scenario "$scenario" '
        {name:"serving", selfLink:$link, instanceGroupUrls:[if $scenario == "wrong-mig" then "other" else "fixture-mig" end]}' ;;
    'container clusters list') echo '[]' ;;
    'compute disks list') echo 'retained-disk' ;;
    'compute addresses list'|'compute networks list'|'compute forwarding-rules list') : ;;
    *) die "Unexpected gcloud command: $*" ;;
  esac
}
k() {
  case "$*" in
    '-n argocd get applications.argoproj.io qwen-serving '*)
      if [[ -f "$fixture/app" ]]; then cat "$fixture/app"; fi ;;
    '-n argocd delete applications.argoproj.io qwen-serving --wait=true --timeout=10m')
      echo cascade >>"$log"
      [[ "$scenario" != failed-cascade ]] || return 1
      rm "$fixture/app" ;;
    'get nodes '*)
      echo nodes >>"$log"
      if [[ "$scenario" == no-nodes ]]; then echo '{"items":[]}'
      else echo '{"items":[{"metadata":{"name":"node"}}]}'; fi ;;
    'get pods -A '*)
      if [[ "$scenario" == foreign-pod ]] || { [[ "$scenario" == late-pod ]] && grep -q 'confirm delete' "$log"; }; then
        echo '{"items":[{"spec":{"nodeName":"node"}}]}'
      else echo '{"items":[{"spec":{"nodeName":"node"},"metadata":{"ownerReferences":[{"kind":"DaemonSet","controller":true}]}}]}'; fi ;;
    'get deployments,'*)
      [[ "$scenario" != inventory-error ]] || return 1
      if [[ "$scenario" == remaining || "$scenario" == orphan-endpoint ]]; then echo '{"items":[{"kind":"EndpointSlice","metadata":{"namespace":"llm-serving"}}]}'
      elif [[ "$scenario" == workload || "$scenario" == orphan-workload ]]; then echo '{"items":[{"kind":"Deployment","metadata":{"namespace":"llm-serving"}}]}'
      else echo '{"items":[]}'; fi ;;
    '-n ml-platform get pvc -l cnpg.io/cluster=mlflow-postgres -o json')
      [[ "$scenario" != pvc-error ]] || return 1
      jq -cn --arg scenario "$scenario" '
        {items:[{metadata:{name:"mlflow-postgres-1",namespace:"ml-platform",uid:"claim-1"},
          status:{phase:"Bound"},spec:{volumeName:"pvc-1"}}]}
        | if $scenario == "empty-pvc" then .items = []
          elif $scenario == "pending-pvc" then .items[0].status.phase = "Pending"
          elif $scenario == "missing-volume" then del(.items[0].spec.volumeName)
          elif $scenario == "multiple-pvcs" then .items += .items
          elif $scenario == "wrong-primary" then .items[0].metadata.name = "mlflow-postgres-2"
          else . end' ;;
    'get pv pvc-1 -o json')
      [[ "$scenario" != pv-error ]] || return 1
      local handle=projects/lab/zones/zone/disks/disk-1
      if [[ "$scenario" == changed-disk ]] && grep -q 'confirm DESTROY' "$log"; then handle=replacement; fi
      jq -cn --arg scenario "$scenario" --arg handle "$handle" '
        {metadata:{name:"pvc-1"},status:{phase:"Bound"},spec:{
          claimRef:{name:"mlflow-postgres-1",namespace:"ml-platform",uid:"claim-1"},
          csi:{volumeHandle:$handle},persistentVolumeReclaimPolicy:"Delete"}}
        | if $scenario == "wrong-claim" then .spec.claimRef.uid = "other"
          elif $scenario == "released-pv" then .status.phase = "Released"
          elif $scenario == "missing-handle" then del(.spec.csi.volumeHandle)
          elif $scenario == "blank-handle" then .spec.csi.volumeHandle = " "
          else . end' ;;
    '-n argocd get application mlflow '*|'-n ml-platform get deployment mlflow '*) : ;;
    '-n ml-platform get pods '*) echo '{"items":[]}' ;;
    *) die "Unexpected kubectl command: $*" ;;
  esac
}
prepare_postgres() { PRIMARY=mlflow-postgres-1; echo postgres >>"$log"; }
database_identity() { echo '123:456'; }
sql() {
  case "$2" in
    ALTER*) echo freeze >>"$log" ;;
    SELECT*) echo t ;;
    *) die "Unexpected SQL." ;;
  esac
}
pg() {
  case "$1" in
    pg_dump) [[ "$scenario" != failed-backup ]] || return 1
      echo archive ;;
    pg_restore) cat >/dev/null ;;
    *) die "Unexpected backup command." ;;
  esac
}
MOCK

export fixture scenario
for scenario in platform serving app state-only live-only wrong-state wrong-mig wrong-app wrong-source owned-app \
  missing-finalizer replaced-app failed-cascade remaining workload foreign-pod late-pod \
  bad-plan changed-plan failed-delete still-live still-in-state failed-backup \
  cancel-CASCADE cancel-delete cancel-QUIESCE cancel-DESTROY foundation \
  orphan-workload orphan-endpoint inventory-error pvc-error empty-pvc pending-pvc missing-volume \
  multiple-pvcs wrong-primary pv-error wrong-claim released-pv missing-handle blank-handle \
  changed-disk changed-destroy missing-destroy linked-destroy pool-only pool-only-app pool-only-absent no-nodes; do
  : >"$log"
  rm -rf "$LLMOPS_BACKUP_DIR"
  rm -f "$fixture/app"
  echo present >"$fixture/state"
  echo present >"$fixture/live"
  case "$scenario" in
    platform | foundation | orphan-* | inventory-error | pool-only-absent)
      echo absent >"$fixture/state"
      echo absent >"$fixture/live"
      ;;
    state-only) echo absent >"$fixture/live" ;;
    live-only) echo absent >"$fixture/state" ;;
    app | pool-only-app | wrong-app | wrong-source | owned-app | missing-finalizer | replaced-app | failed-cascade | cancel-CASCADE)
      jq -cn --arg scenario "$scenario" '
        {apiVersion:"argoproj.io/v1alpha1",kind:"Application",
         metadata:{name:"qwen-serving",namespace:"argocd",uid:"test",finalizers:["resources-finalizer.argocd.argoproj.io"]},
         spec:{project:"default",destination:{server:"https://kubernetes.default.svc",namespace:"llm-serving"},
           source:{repoURL:"https://github.com/wasdo129/gcp-platform-mlops-lab.git",path:"gitops/charts/qwen-serving",
             targetRevision:("a"*40)},syncPolicy:{syncOptions:["CreateNamespace=true"]}}}
        | if $scenario == "wrong-app" then .spec.destination.namespace = "ml-platform"
          elif $scenario == "wrong-source" then .spec.source.path = "gitops/apps/mlflow"
          elif $scenario == "missing-finalizer" then del(.metadata.finalizers)
          elif $scenario == "owned-app" then .metadata.ownerReferences = [{kind:"ApplicationSet"}] else . end' >"$fixture/app"
      ;;
  esac
  status=0
  entry=gke-down.sh
  case "$scenario" in pool-only* | no-nodes) entry=serving-down.sh ;; esac
  bash "$fixture/scripts/$entry" >"$fixture/output" 2>&1 || status=$?
  events=$(cat "$log")
  case "$scenario" in
    platform | serving | app)
      [[ "$status" == 0 && "$events" == *freeze*'apply destroy.tfplan' ]] &&
        grep -q retained-disk "$fixture/output" && grep -q 'disks/disk-1' "$fixture/output" || die_test=1
      if [[ "$scenario" == platform ]]; then
        [[ "$events" != *serving.tfplan* && "$events" != *nodes* ]] || die_test=1
      else
        [[ "$events" == *'Review serving.tfplan'*'confirm delete '*'apply serving.tfplan'*postgres* ]] || die_test=1
      fi
      if [[ "$scenario" == app ]]; then
        [[ "$events" == 'confirm CASCADE '*cascade*'plan serving.tfplan'* ]] || die_test=1
      else
        [[ "$events" != *cascade* ]] || die_test=1
      fi
      ;;
    pool-only | pool-only-app)
      [[ "$status" == 0 && "$events" == *'confirm delete '*'apply serving.tfplan' && "$events" != *postgres* ]] || die_test=1
      if [[ "$scenario" == pool-only-app ]]; then
        [[ "$events" == 'confirm CASCADE '*cascade* ]] || die_test=1
      fi
      ;;
    *)
      [[ "$status" != 0 && "$events" != *'apply destroy.tfplan'* ]] || die_test=1
      case "$scenario" in
        failed-backup) [[ "$events" == *freeze* && "$events" != *'plan destroy.tfplan'* ]] || die_test=1 ;;
        pvc-error | empty-pvc | pending-pvc | missing-volume | multiple-pvcs | wrong-primary | pv-error | wrong-claim | released-pv | missing-handle | blank-handle)
          [[ "$events" == *freeze* && "$events" != *'plan destroy.tfplan'* ]] && grep -q 'Could not verify the .*CNPG' "$fixture/output" || die_test=1
          ;;
        changed-disk) [[ "$events" == *'confirm DESTROY '* ]] && grep -q 'Database disk identity changed' "$fixture/output" || die_test=1 ;;
        changed-destroy | missing-destroy | linked-destroy)
          [[ "$events" == *'confirm DESTROY '* ]] && grep -q 'Destroy plan changed or disappeared' "$fixture/output" || die_test=1
          ;;
        orphan-* | inventory-error)
          [[ -z "$events" ]] && grep -q 'Serving workloads, services or endpoints' "$fixture/output" || die_test=1
          ;;
        no-nodes) [[ "$events" == nodes ]] && grep -q 'Could not identify serving nodes' "$fixture/output" || die_test=1 ;;
        pool-only-absent) [[ -z "$events" ]] && grep -q 'No serving pool to remove' "$fixture/output" || die_test=1 ;;
        cancel-QUIESCE) [[ "$events" == *'confirm QUIESCE '* && "$events" != *freeze* ]] || die_test=1 ;;
        cancel-DESTROY) [[ "$events" == *'confirm DESTROY '* ]] || die_test=1 ;;
        foundation) [[ "$events" == *'plan destroy.tfplan'* && "$events" != *'confirm DESTROY '* ]] || die_test=1 ;;
        failed-cascade) [[ "$events" == *cascade* && "$events" != *plan* && "$events" != *postgres* ]] || die_test=1 ;;
        late-pod | changed-plan | cancel-delete) [[ "$events" == *'confirm delete '* && "$events" != *apply* && "$events" != *postgres* ]] || die_test=1 ;;
        bad-plan) [[ "$events" == *'plan serving.tfplan'* && "$events" != *'confirm delete '* && "$events" != *apply* && "$events" != *postgres* ]] || die_test=1 ;;
        failed-delete | still-live | still-in-state) [[ "$events" == *'apply serving.tfplan'* && "$events" != *postgres* ]] || die_test=1 ;;
        *) [[ "$events" != *cascade* && "$events" != *'apply serving.tfplan'* && "$events" != *postgres* ]] || die_test=1 ;;
      esac
      ;;
  esac
  if [[ -n ${die_test-} || -d "$LLMOPS_RUNTIME_DIR/lifecycle.lock" ]]; then
    printf 'Failed: %s\n' "$scenario" >&2
    cat "$log" "$fixture/output" >&2
    exit 1
  fi
  printf 'Passed: %s\n' "$scenario"
done
