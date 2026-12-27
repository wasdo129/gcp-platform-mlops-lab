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
    'get nodes '*) echo '{"items":[{"metadata":{"name":"node"}}]}' ;;
    'get pods -A '*)
      if [[ "$scenario" == foreign-pod ]] || { [[ "$scenario" == late-pod ]] && grep -q 'confirm delete' "$log"; }; then
        echo '{"items":[{"spec":{"nodeName":"node"}}]}'
      else echo '{"items":[{"spec":{"nodeName":"node"},"metadata":{"ownerReferences":[{"kind":"DaemonSet","controller":true}]}}]}'; fi ;;
    'get deployments,'*)
      if [[ "$scenario" == remaining ]]; then echo '{"items":[{"kind":"EndpointSlice","metadata":{"namespace":"llm-serving"}}]}'
      elif [[ "$scenario" == workload ]]; then echo '{"items":[{"kind":"Deployment","metadata":{"namespace":"llm-serving"}}]}'
      else echo '{"items":[]}'; fi ;;
    '-n argocd get application mlflow '*|'-n ml-platform get deployment mlflow '*|'-n ml-platform get pvc '*) : ;;
    '-n ml-platform get pods '*) echo '{"items":[]}' ;;
    *) die "Unexpected kubectl command: $*" ;;
  esac
}
prepare_postgres() { echo postgres >>"$log"; }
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
  cancel-CASCADE cancel-delete cancel-QUIESCE cancel-DESTROY foundation; do
  : >"$log"
  rm -rf "$LLMOPS_BACKUP_DIR"
  rm -f "$fixture/app"
  echo present >"$fixture/state"
  echo present >"$fixture/live"
  case "$scenario" in
    platform | foundation)
      echo absent >"$fixture/state"
      echo absent >"$fixture/live"
      ;;
    state-only) echo absent >"$fixture/live" ;;
    live-only) echo absent >"$fixture/state" ;;
    app | wrong-app | wrong-source | owned-app | missing-finalizer | replaced-app | failed-cascade | cancel-CASCADE)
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
  bash "$fixture/scripts/gke-down.sh" >"$fixture/output" 2>&1 || status=$?
  events=$(cat "$log")
  case "$scenario" in
    platform | serving | app)
      [[ "$status" == 0 && "$events" == *freeze*'apply destroy.tfplan' ]] &&
        grep -q retained-disk "$fixture/output" || die_test=1
      if [[ "$scenario" == platform ]]; then
        [[ "$events" != *serving.tfplan* ]] || die_test=1
      else
        [[ "$events" == *'Review serving.tfplan'*'confirm delete '*'apply serving.tfplan'*postgres* ]] || die_test=1
      fi
      if [[ "$scenario" == app ]]; then
        [[ "$events" == 'confirm CASCADE '*cascade*'plan serving.tfplan'* ]] || die_test=1
      else
        [[ "$events" != *cascade* ]] || die_test=1
      fi
      ;;
    *)
      [[ "$status" != 0 && "$events" != *'apply destroy.tfplan'* ]] || die_test=1
      case "$scenario" in
        failed-backup) [[ "$events" == *freeze* && "$events" != *'plan destroy.tfplan'* ]] || die_test=1 ;;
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
