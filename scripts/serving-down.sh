#!/usr/bin/env bash
# Shared by full teardown and standalone serving maintenance.

begin_teardown() {
  require_commands gcloud shasum
  check_project
  check_terraform
  begin_lifecycle
  check_target
  init_lab_backend
  [[ $(tf output -raw cluster_id) == "$CLUSTER_ID" ]] || die "Terraform state targets a different cluster."
}

serving_inventory() {
  local state live pool
  # Read only the pool identities from the sensitive state JSON.
  state=$(tf show -json | jq -ce -L "$REPO/scripts" --arg project "$PROJECT" --arg zone "$ZONE" \
    --arg cluster "$CLUSTER" --arg id "$CLUSTER_ID/nodePools/serving" '
    include "serving-drift";
    .values.root_module | plan_module_resources
    | map(select(.mode == "managed" and (.type == "google_container_node_pool" or serving_address)))
    | if (map(.address) | sort) == ["google_container_node_pool.cpu"] then null
      elif (map(.address) | sort) == ["google_container_node_pool.cpu", "google_container_node_pool.serving[0]"] then
        .[] | select(.address == "google_container_node_pool.serving[0]")
        | select(.provider_name == "registry.terraform.io/hashicorp/google")
        | .values | select(.id == $id and .project == $project and .location == $zone
          and .cluster == $cluster and .name == "serving")
        | .instance_group_urls | select(type == "array" and length == 1 and (.[0] | type == "string" and length > 0))
      else error("Unexpected Terraform node pools") end
    | if . == null then "absent" else . end
  ') || die "Invalid Terraform serving inventory."

  live=$(gcloud container node-pools list --cluster="$CLUSTER" --zone="$ZONE" --project="$PROJECT" --format=json |
    jq -ce 'select(type == "array") | map(.name) | sort') || die "Could not read GKE node pools."
  if [[ "$state" == '"absent"' && "$live" == '["cpu"]' ]]; then
    printf 'absent\n'
    return
  fi
  [[ "$state" != '"absent"' && "$live" == '["cpu","serving"]' ]] ||
    die "Inconsistent Terraform and GKE node pools. Reconcile inventory before teardown."

  pool=$(gcloud container node-pools describe serving --cluster="$CLUSTER" --zone="$ZONE" --project="$PROJECT" --format=json)
  jq -e --arg id "$CLUSTER_ID/nodePools/serving" --argjson groups "$state" '
    .name == "serving" and .instanceGroupUrls == $groups
    and (.selfLink | endswith("/" + $id) or endswith("/" + ($id | sub("/locations/"; "/zones/"))))
  ' <<<"$pool" >/dev/null || die "GKE serving pool identity or instance group differs from Terraform."
  printf '%s\n' "$state"
}

serving_application() {
  k -n argocd get applications.argoproj.io qwen-serving --ignore-not-found -o json
}

remove_serving_application() {
  local app current
  app=$(serving_application)
  [[ -n "$app" ]] || return 0
  jq -e '
    .apiVersion == "argoproj.io/v1alpha1" and .kind == "Application"
    and .metadata.name == "qwen-serving" and .metadata.namespace == "argocd"
    and (.metadata.uid | type == "string" and length > 0)
    and .metadata.deletionTimestamp == null and (.metadata.ownerReferences // []) == []
    and .metadata.annotations["argocd.argoproj.io/tracking-id"] == null
    and .metadata.labels["argocd.argoproj.io/instance"] == null
    and .metadata.labels["app.kubernetes.io/instance"] == null
    and .metadata.finalizers == ["resources-finalizer.argocd.argoproj.io"]
    and .spec.project == "default" and .spec.sources == null
    and .spec.destination == {server: "https://kubernetes.default.svc", namespace: "llm-serving"}
    and (.spec.source.targetRevision | test("^[0-9a-f]{40}$"))
    and (.spec.source | del(.targetRevision)) == {
      repoURL: "https://github.com/wasdo129/gcp-platform-mlops-lab.git", path: "gitops/charts/qwen-serving"
    }
    and .spec.syncPolicy == {syncOptions: ["CreateNamespace=true"]}
    and .operation == null and (.status.operationState.phase | IN("Running", "Terminating") | not)
    and all(.status.resources[]?;
      .namespace == "llm-serving" and (
        (.name == "qwen-serving" and (.kind | IN("Deployment", "Service", "ServiceAccount")))
        or (.name == "qwen-serving-snapshot" and .kind == "ConfigMap")))
  ' <<<"$app" >/dev/null || die "Unexpected qwen-serving Application identity, ownership or resources."

  jq -r '"Cascade delete argocd/qwen-serving at revision " + .spec.source.targetRevision' <<<"$app"
  confirm "CASCADE $CLUSTER/argocd/qwen-serving"
  check_target
  current=$(serving_application)
  [[ "$current" == "$app" ]] || die "Application changed during confirmation."
  k -n argocd delete applications.argoproj.io qwen-serving --wait=true --timeout=10m ||
    die "Cascade deletion failed. Inspect the Application and serving resources before retrying."
}

assert_serving_namespace_empty() {
  local app
  app=$(serving_application)
  [[ -z "$app" ]] || die "qwen-serving Application still exists."
  k get deployments,replicasets,statefulsets,daemonsets,jobs,cronjobs,services,endpoints,endpointslices,pods -A -o json |
    jq -e '(.items | type == "array") and all(.items[];
      (.metadata.namespace | type == "string" and length > 0) and .metadata.namespace != "llm-serving")' >/dev/null ||
    die "Serving workloads, services or endpoints remain, or inventory could not be verified."
}

assert_serving_empty() {
  local nodes
  assert_serving_namespace_empty
  nodes=$(k get nodes -l cloud.google.com/gke-nodepool=serving -o json |
    jq -ce '[.items[].metadata.name] | select(length > 0 and all(.[]; type == "string" and length > 0))') ||
    die "Could not identify serving nodes."
  k get pods -A -o json | jq -e --argjson nodes "$nodes" '
    (.items | type == "array") and all(.items[];
      (.spec | type == "object") and (
        (.spec.nodeName as $node | $nodes | index($node)) == null
        or any(.metadata.ownerReferences[]?; .kind == "DaemonSet" and .controller == true)))
  ' >/dev/null || die "Non-DaemonSet pods remain on serving nodes, or pod inventory could not be verified."
}

remove_serving_pool() {
  local inventory current plan checksum
  inventory=$(serving_inventory)
  if [[ "$inventory" == absent ]]; then
    assert_serving_namespace_empty
    [[ "${1-}" != require-pool ]] || die "No serving pool to remove."
    return
  fi

  remove_serving_application
  assert_serving_empty
  plan="$WORK_DIR/serving.tfplan"
  tf plan -input=false -lock-timeout=30s -var=allow_public_node_egress=true -var=enable_serving_pool=false -out="$plan"
  tf show -json "$plan" | jq -L "$REPO/scripts" -e --arg operation delete --arg project "$PROJECT" \
    --arg zone "$ZONE" --arg cluster "$CLUSTER" -f "$REPO/scripts/serving-plan.jq" >/dev/null ||
    die "Rejected serving delete plan. Review drift before retrying."
  checksum=$(shasum -a 256 <"$plan")
  tf show -no-color "$plan"
  confirm "delete $PROJECT/$ZONE/$CLUSTER/serving"
  check_target
  current=$(serving_inventory)
  [[ "$current" == "$inventory" ]] || die "Serving inventory changed during confirmation."
  assert_serving_empty
  [[ -f "$plan" && ! -L "$plan" && $(shasum -a 256 <"$plan") == "$checksum" ]] ||
    die "Serving plan changed or disappeared."
  tf apply -input=false -lock-timeout=30s "$plan" ||
    die "Serving deletion failed. Inspect Terraform state and GKE before retrying."
  current=$(serving_inventory)
  [[ "$current" == absent ]] || die "Serving pool still exists after deletion."
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  set -euo pipefail
  # shellcheck source=scripts/lab-common.sh
  source "$(dirname "$0")/lab-common.sh"
  [[ $# == 0 ]] || die "Usage: $0"
  begin_teardown
  remove_serving_pool require-pool
fi
