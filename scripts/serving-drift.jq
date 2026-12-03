import "serving-cluster-read" as $legacy;
import "serving-pool-read" as $serving;

# Terraform 1.17.2 / Google 7.46.1 read-side shapes observed on this lab.
# Compare entire resource values after canonicalizing only approved paths.
def normalize_firewall:
  .source_tags |= (if . == null then [] else . end)
  | .source_service_accounts |= (if . == null then [] else . end)
  | .target_service_accounts |= (if . == null then [] else . end);

def normalize_cpu:
  .node_config[0].resource_manager_tags |= (if . == null then {} else . end)
  | .node_config[0].storage_pools |= (if . == null then [] else . end);

def known_serving_drift($project; $zone; $cluster):
  . as $plan
  | ($legacy[0] | .node_config as $config | .node_pool | map(.node_config = $config)) as $cpu
  | all((.resource_drift // [])[];
    . as $entry
    | .mode == "managed"
      and .provider_name == "registry.terraform.io/hashicorp/google"
      and .change.actions == ["update"]
      and ((.change.replace_paths // []) | length == 0)
      and ([.change.after_unknown // {} | .. | select(. == true)] | length == 0)
      and (
        .change.before as $before | .change.after as $after
        | if $entry.address == "google_compute_firewall.cnpg_webhook" then
            $after.project == $project and $after.name == ($cluster + "-cnpg-webhook")
            and ($before | normalize_firewall) == $after
          elif $entry.address == "google_container_node_pool.cpu" then
            $after.project == $project and $after.location == $zone
            and $after.cluster == $cluster and $after.name == "cpu"
            and ($before | normalize_cpu) == $after
          elif $entry.address == "google_container_node_pool.serving[0]" then
            $after.project == $project and $after.location == $zone
            and $after.cluster == $cluster and $after.name == "serving"
            and ($before | normalize_cpu
              | .node_config[0].tags |= (if . == null then [] else . end)) == $after
          elif $entry.address == "google_container_cluster.lab" then
            $after.project == $project and $after.location == $zone and $after.name == $cluster
            and $after.node_config == $legacy[0].node_config
            and (
              ($before.node_config == [] and $before.node_pool == [] and $after.node_pool == $cpu)
              or (
                $before.node_config == $legacy[0].node_config
                and $before.node_pool == ($cpu + [$serving[0]])
                and $after.node_pool == $cpu
                # A baseline can prove absence in the plan's state views only.
                # Operators must also check remote state and live GKE inventory.
                and ($plan.prior_state.values.root_module.resources | type) == "array"
                and ($plan.planned_values.root_module.resources | type) == "array"
                and all(
                  ($plan.prior_state.values.root_module.resources
                    + $plan.planned_values.root_module.resources
                    + $plan.resource_changes
                    + ($plan.resource_drift // []))[];
                  (.address | split("[")[0]) != "google_container_node_pool.serving")
              )
              or (
                $before.node_config == $legacy[0].node_config and $before.node_pool == $cpu
                and $after.node_pool == ($cpu + [$serving[0]])
                and any($plan.resource_changes[];
                  .address == "google_container_node_pool.serving[0]"
                  and .mode == "managed"
                  and (.change.actions == ["no-op"] or .change.actions == ["delete"])
                  and (.change.before |
                    .project == $project and .location == $zone and .cluster == $cluster
                    and .name == "serving"
                    and .instance_group_urls == $serving[0].instance_group_urls
                    and .managed_instance_group_urls == $serving[0].managed_instance_group_urls
                    and .node_config == ($serving[0].node_config | map(.taint = .effective_taints))))
              )
            )
            and ($before | del(.node_config, .node_pool)) == ($after | del(.node_config, .node_pool))
          else false end
      )
  );

# Baseline validation is separate from the one-change create/delete guard.
def serving_baseline_clean($project; $zone; $cluster):
  (.errored == false) and (.complete == true)
  and ((.deferred_changes // []) | length == 0)
  and ((.action_invocations // []) | length == 0)
  and ((.deferred_action_invocations // []) | length == 0)
  and all(.resource_changes[];
    .previous_address == null and .change.importing == null
    and (.mode != "managed" or .change.actions == ["no-op"]))
  and all((.output_changes // {})[]; .actions == ["no-op"])
  and known_serving_drift($project; $zone; $cluster);
