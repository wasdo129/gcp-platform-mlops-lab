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

# Validate the JSON shape while collecting resources from every child module.
def plan_module_resources:
  if type == "object"
    and (has("resources") or has("child_modules"))
    and ((.resources // []) | type) == "array"
    and ((.child_modules // []) | type) == "array"
    and (if has("resources") then (.resources | type) == "array" else true end)
    and (if has("child_modules") then (.child_modules | type) == "array" else true end)
  then (.resources // []) + [(.child_modules // [])[] | plan_module_resources[]]
  else error("invalid plan module resource view") end;

def serving_address:
  (.address | test("(^|\\.)google_container_node_pool\\.serving(\\[|$)"));

def reviewed_serving_create($project; $zone; $cluster):
  .address == "google_container_node_pool.serving[0]"
  and .mode == "managed"
  and .provider_name == "registry.terraform.io/hashicorp/google"
  and .previous_address == null and .change.importing == null
  and .change.actions == ["create"] and .change.before == null
  and ((.change.replace_paths // []) | length == 0)
  and (.change | has("before") and has("after"))
  and .change.after == {
    project: $project, location: $zone, cluster: $cluster, name: "serving",
    node_count: 1, autoscaling: [], deletion_policy: "DELETE", ignore_node_count_changes: null,
    maintenance_policy: [], placement_policy: [], queued_provisioning: [], timeouts: null,
    management: [{auto_repair: true, auto_upgrade: true}],
    network_config: [{
      accelerator_network_profile: null, additional_pod_network_configs: [],
      create_pod_range: null, enable_private_nodes: false, network_performance_config: []
    }],
    node_config: [{
      machine_type: "e2-standard-8", disk_type: "pd-balanced", disk_size_gb: 50,
      service_account: ("gke-lab-nodes@" + $project + ".iam.gserviceaccount.com"),
      labels: {"llmops.workload": "serving"},
      taint: [{key: "llmops.workload", value: "serving", effect: "NO_SCHEDULE"}],
      oauth_scopes: ["https://www.googleapis.com/auth/cloud-platform"],
      workload_metadata_config: [{mode: "GKE_METADATA"}],
      shielded_instance_config: [{enable_integrity_monitoring: true, enable_secure_boot: true}],
      spot: false, preemptible: false, advanced_machine_features: [], boot_disk_kms_key: null,
      enable_confidential_storage: null, ephemeral_storage_local_ssd_config: [],
      fast_socket: [], flex_start: null, gvnic: [], host_maintenance_policy: [],
      local_nvme_ssd_block_config: [], local_ssd_encryption_mode: null,
      max_run_duration: null, node_group: null, reservation_affinity: [],
      resource_labels: null, resource_manager_tags: null, sandbox_config: [],
      secondary_boot_disks: [], sole_tenant_config: [], storage_pools: null, tags: null, taint_config: []
    }]
  }
  # Terraform leaves these provider outputs unknown until the new pool exists.
  and all((.change.after_unknown // {}) | paths(. == true) | join(".");
    IN("id", "initial_node_count", "instance_group_urls", "managed_instance_group_urls",
      "max_pods_per_node", "name_prefix", "node_drain_config", "node_locations", "operation",
      "upgrade_settings", "version", "network_config.0.additional_node_network_configs",
      "network_config.0.pod_cidr_overprovision_config", "network_config.0.pod_ipv4_cidr_block",
      "network_config.0.pod_range", "network_config.0.subnetwork", "node_config.0.boot_disk",
      "node_config.0.confidential_nodes", "node_config.0.containerd_config",
      "node_config.0.effective_taints", "node_config.0.gcfs_config", "node_config.0.gpudirect_strategy",
      "node_config.0.guest_accelerator", "node_config.0.image_type", "node_config.0.kubelet_config",
      "node_config.0.linux_node_config", "node_config.0.local_ssd_count",
      "node_config.0.logging_variant", "node_config.0.metadata", "node_config.0.min_cpu_platform",
      "node_config.0.node_image_config", "node_config.0.windows_node_config"))
  and ((.change.after_unknown // {}) | type) == "object";

def post_deletion_plan($project; $zone; $cluster):
  . as $plan
  | try (
    (.prior_state.values.root_module | plan_module_resources) as $prior
    | (.planned_values.root_module | plan_module_resources) as $planned
    | ([$planned[] | select(serving_address)]) as $pools
    | ([.resource_changes[] | select(serving_address)]) as $changes
    | all(($prior + $planned + .resource_changes + (.resource_drift // []))[]; (.address | type) == "string")
    and all(($prior + (.resource_drift // []))[]; serving_address | not)
    and (if $pools == [] and $changes == [] then true
      else
        ($pools | length) == 1 and ($changes | length) == 1
        and ($changes[0] | reviewed_serving_create($project; $zone; $cluster))
        and ($pools[0] | .address == $changes[0].address and .mode == "managed"
          and .provider_name == $changes[0].provider_name and .values == $changes[0].change.after)
        and ([$plan.resource_changes[] | select(.mode == "managed" and .change.actions != ["no-op"])] == $changes)
        and all($plan.resource_changes[]; .previous_address == null and .change.importing == null)
        and (($plan.deferred_changes // []) | length) == 0
      end)
  ) catch false;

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
                # State views are checked here; operators also verify live inventory.
                and ($plan | post_deletion_plan($project; $zone; $cluster))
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
