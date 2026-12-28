import copy
import importlib.util
import json
import re
import subprocess
import unittest
from pathlib import Path

import yaml


ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location("validate_gitops", ROOT / "scripts/validate-gitops.py")
VALIDATOR = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(VALIDATOR)
IDENTITY = {"project": "lab", "location": "zone", "cluster": "cluster", "name": "serving"}
POOL = "google_container_node_pool.serving[0]"


class ServingDeploymentTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        rendered = subprocess.check_output([
            "helm", "template", "qwen-serving", "gitops/charts/qwen-serving", "-n", "llm-serving",
        ], cwd=ROOT, text=True)
        cls.deployment = next(item for item in yaml.safe_load_all(rendered) if item["kind"] == "Deployment")

    def test_chart_profile(self):
        VALIDATOR.validate_serving_deployment(self.deployment)

    def test_documented_serving_sizing_matches_pool_and_chart(self):
        architecture = (ROOT / "docs/architecture/phase-5-llm-serving.md").read_text()
        pool = (ROOT / "infra/terraform/gke-lab/serving.tf").read_text()
        machine = re.search(r'machine_type\s*=\s*"([^"]+)"', pool).group(1)
        self.assertIn(f"dedicated zonal `{machine}` node pool", architecture)
        resources = self.deployment["spec"]["template"]["spec"]["containers"][0]["resources"]
        row = ["vLLM"] + [
            f"{resources['requests'][key]} / {resources['limits'][key]}"
            for key in ("cpu", "memory", "ephemeral-storage")
        ]
        self.assertIn("| " + " | ".join(row) + " |", architecture.splitlines())

    def test_rejects_unsafe_or_unqualified_profile(self):
        changes = (
            (("progressDeadlineSeconds",), 1800, "progress deadline"),
            (("template", "spec", "containers", 0, "resources", "requests", "memory"), "8Gi", "resource budget"),
            (("template", "spec", "containers", 0, "resources", "limits", "memory"), "10Gi", "resource budget"),
            (("template", "spec", "containers", 0, "startupProbe", "failureThreshold"), 60, "startupProbe"),
            (("replicas",), 2, "one replica"),
            (("strategy", "type"), "RollingUpdate", "Recreate"),
            (("template", "spec", "nodeName"), "platform-node", "fixed node"),
            (("template", "spec", "automountServiceAccountToken"), True, "token automount"),
            (("template", "spec", "securityContext", "runAsUser"), 0, "non-root"),
            (("template", "spec", "securityContext", "seccompProfile", "type"), "Unconfined", "seccomp"),
            (("template", "spec", "tolerations"), [{"operator": "Exists"}], "dedicated"),
            (("template", "spec", "initContainers", 0, "image"), "python:latest", "digest-pinned"),
            (("template", "spec", "containers", 0, "securityContext", "capabilities", "add"), ["SYS_ADMIN"], "restricted"),
            (("template", "spec", "containers", 0, "securityContext", "privileged"), True, "restricted"),
            (("template", "spec", "containers", 0, "securityContext", "readOnlyRootFilesystem"), False, "restricted"),
            (("template", "spec", "containers", 0, "resources", "limits", "ephemeral-storage"), "1Gi", "resource budget"),
            (("template", "spec", "containers", 0, "readinessProbe", "httpGet", "path"), "/", "readinessProbe"),
            (("template", "spec", "containers", 0, "volumeMounts", 0, "readOnly"), False, "volume mounts"),
            (("template", "spec", "volumes", 2, "hostPath"), {"path": "/"}, "volumes"),
        )
        for path, value, reason in changes:
            with self.subTest(path=path):
                deployment = copy.deepcopy(self.deployment)
                field = deployment["spec"]
                for part in path[:-1]:
                    field = field[part]
                field[path[-1]] = value
                with self.assertRaisesRegex(ValueError, reason):
                    VALIDATOR.validate_serving_deployment(deployment)

    def test_rejects_old_omp_thread_budget(self):
        deployment = copy.deepcopy(self.deployment)
        env = deployment["spec"]["template"]["spec"]["containers"][0]["env"]
        next(item for item in env if item["name"] == "OMP_NUM_THREADS")["value"] = "2"
        with self.assertRaisesRegex(ValueError, "OMP_NUM_THREADS=4"):
            VALIDATOR.validate_serving_deployment(deployment)

    def test_requires_eager_execution(self):
        deployment = copy.deepcopy(self.deployment)
        args = deployment["spec"]["template"]["spec"]["containers"][0]["args"]
        args.remove("--enforce-eager")
        with self.assertRaisesRegex(ValueError, "requires exactly --enforce-eager"):
            VALIDATOR.validate_serving_deployment(deployment)

    def test_rejects_noncanonical_kv_cache_value(self):
        for invalid in ("5.36870912e+08", "536870913"):
            with self.subTest(value=invalid):
                deployment = copy.deepcopy(self.deployment)
                container = deployment["spec"]["template"]["spec"]["containers"][0]
                container["args"] = [
                    f"--kv-cache-memory-bytes={invalid}" if arg.startswith("--kv-cache-memory-bytes=") else arg
                    for arg in container["args"]
                ]
                with self.assertRaisesRegex(ValueError, "requires exactly --kv-cache-memory-bytes=536870912"):
                    VALIDATOR.validate_serving_deployment(deployment)

    def test_every_or_term_must_require_pool_and_amd64(self):
        deployment = copy.deepcopy(self.deployment)
        pod = deployment["spec"]["template"]["spec"]
        terms = pod["affinity"]["nodeAffinity"]["requiredDuringSchedulingIgnoredDuringExecution"]["nodeSelectorTerms"]
        terms.append({"matchExpressions": terms[0]["matchExpressions"][:1]})
        with self.assertRaisesRegex(ValueError, "pool label and AMD64"):
            VALIDATOR.validate_serving_deployment(deployment)


class ServingPlanTests(unittest.TestCase):
    def accepted(self, operation, changes, **other):
        plan = {"resource_changes": changes, "complete": True, "errored": False, "applyable": True, **other}
        result = subprocess.run([
            "jq", "-L", str(ROOT / "scripts"), "-e", "--arg", "operation", operation, "--arg", "project", "lab",
            "--arg", "zone", "zone", "--arg", "cluster", "cluster", "-f", ROOT / "scripts/serving-plan.jq",
        ], input=json.dumps(plan), text=True, capture_output=True)
        self.assertIn(result.returncode, (0, 1), result.stderr)
        return result.returncode == 0

    def test_create_and_delete(self):
        for op in ("create", "delete"):
            before, after = (None, IDENTITY) if op == "create" else (IDENTITY, None)
            change = {"mode": "managed", "address": POOL, "change": {"actions": [op], "before": before, "after": after}}
            platform = {"mode": "managed", "address": "google_container_node_pool.cpu", "change": {"actions": ["no-op"]}}
            with self.subTest(op=op):
                self.assertTrue(self.accepted(op, [change, platform]))
                for action in (["update"], ["delete"], ["delete", "create"]):
                    platform["change"]["actions"] = action
                    self.assertFalse(self.accepted(op, [change, platform]))
                self.assertFalse(self.accepted(op, [change], resource_drift=[platform]))
                self.assertFalse(self.accepted(op, [change], deferred_changes=[{}]))
                self.assertFalse(self.accepted(op, [change], action_invocations=[{}]))
                self.assertFalse(self.accepted(op, [change], output_changes={"cluster_id": {"actions": ["update"]}}))
                platform["change"]["actions"] = ["no-op"]
                platform["previous_address"] = "google_container_node_pool.old"
                self.assertFalse(self.accepted(op, [change, platform]))
                change["change"]["after" if op == "create" else "before"] = {**IDENTITY, "cluster": "wrong"}
                self.assertFalse(self.accepted(op, [change]))
                change["change"]["actions"] = ["delete", "create"]
                self.assertFalse(self.accepted(op, [change]))

    def baseline_accepted(self, plan):
        command = [
            "jq", "-L", str(ROOT / "scripts"), "-e",
            'include "serving-drift"; serving_baseline_clean("lab"; "zone"; "cluster")',
        ]
        result = subprocess.run(command, input=json.dumps(plan), text=True, capture_output=True)
        self.assertIn(result.returncode, (0, 1), result.stderr)
        return result.returncode == 0

    def test_baseline_requires_no_managed_actions(self):
        plan = {"complete": True, "errored": False, "applyable": False, "resource_changes": [
            {"mode": "managed", "address": "google_container_node_pool.cpu", "change": {"actions": ["no-op"]}},
        ]}
        for action in ("no-op", "create", "update", "delete"):
            with self.subTest(action=action):
                plan["resource_changes"][0]["change"]["actions"] = [action]
                self.assertEqual(self.baseline_accepted(plan), action == "no-op")

    def test_exact_read_side_drift_and_rejected_mutations(self):
        legacy = json.loads((ROOT / "scripts/serving-cluster-read.json").read_text())
        cluster_before = {"project": "lab", "location": "zone", "name": "cluster", "node_config": [], "node_pool": []}
        cluster_after = {
            **cluster_before, "node_config": legacy["node_config"],
            "node_pool": [{**pool, "node_config": legacy["node_config"]} for pool in legacy["node_pool"]],
        }
        cpu_before = {**IDENTITY, "name": "cpu", "node_config": [{
            "resource_manager_tags": None, "storage_pools": None, "machine_type": "e2-standard-2",
            "tags": ["llmops-lab-node"], "service_account": "expected@example.test",
        }]}
        cpu_after = copy.deepcopy(cpu_before)
        cpu_after["node_config"][0].update(resource_manager_tags={}, storage_pools=[])
        firewall_before = {
            "project": "lab", "name": "cluster-cnpg-webhook", "source_ranges": ["10.46.0.0/28"],
            "allow": [{"protocol": "tcp", "ports": ["9443"]}], "target_tags": ["llmops-lab-node"],
            "source_tags": None, "source_service_accounts": None, "target_service_accounts": None,
        }
        firewall_after = {
            **firewall_before, "source_tags": [], "source_service_accounts": [], "target_service_accounts": [],
        }
        drift = [
            {"address": address, "mode": "managed", "provider_name": "registry.terraform.io/hashicorp/google",
             "change": {"actions": ["update"], "before": before, "after": after}}
            for address, before, after in (
                ("google_container_cluster.lab", cluster_before, cluster_after),
                ("google_container_node_pool.cpu", cpu_before, cpu_after),
                ("google_compute_firewall.cnpg_webhook", firewall_before, firewall_after),
            )
        ]
        mutations = (
            (2, ("source_ranges",), ["0.0.0.0/0"]),
            (2, ("allow", 0, "ports"), ["22"]),
            (2, ("target_tags",), ["wrong"]),
            (2, ("source_tags",), ["wrong"]),
            (1, ("node_config", 0, "tags"), []),
            (1, ("node_config", 0, "machine_type"), "e2-standard-4"),
            (1, ("node_config", 0, "service_account"), "wrong@example.test"),
            (1, ("name",), "wrong"),
            (0, ("node_pool", 0, "instance_group_urls", 0), "https://example.test/wrong-mig"),
            (0, ("node_pool", 0, "managed_instance_group_urls", 0), "https://example.test/wrong-group"),
            (0, ("node_pool", 0, "name"), "wrong"),
            (0, ("node_pool", 0, "node_config", 0, "unknown"), True),
            (0, ("node_config", 0, "service_account"), "wrong@example.test"),
            (0, ("node_config", 0, "machine_type"), "e2-standard-4"),
            (0, ("new_field",), True),
        )
        for operation, before, after in (("create", None, IDENTITY), ("delete", IDENTITY, None)):
            change = {"mode": "managed", "address": POOL,
                      "change": {"actions": [operation], "before": before, "after": after}}
            self.assertTrue(self.accepted(operation, [change], resource_drift=drift))
            for index, parts, value in mutations:
                with self.subTest(operation=operation, path=parts):
                    changed = copy.deepcopy(drift)
                    target = copy.deepcopy(changed[index]["change"]["after"])
                    changed[index]["change"]["after"] = target
                    for part in parts[:-1]:
                        target = target[part]
                    target[parts[-1]] = value
                    self.assertFalse(self.accepted(operation, [change], resource_drift=changed))

    def test_two_pool_projection_matches_audited_managed_pool(self):
        def read(name):
            return json.loads((ROOT / "scripts" / name).read_text())

        legacy = read("serving-cluster-read.json")
        serving = read("serving-pool-read.json")
        cpu = [{**pool, "node_config": legacy["node_config"]} for pool in legacy["node_pool"]]
        before = {"project": "lab", "location": "zone", "name": "cluster",
                  "node_config": legacy["node_config"], "node_pool": cpu}
        after = {**before, "node_pool": [*cpu, serving]}
        managed = {**IDENTITY, **{key: serving[key] for key in ("instance_group_urls", "managed_instance_group_urls")},
                   "node_config": [{**cfg, "taint": cfg["effective_taints"]} for cfg in serving["node_config"]]}
        delete = {"address": POOL, "mode": "managed", "change": {
            "actions": ["delete"], "before": managed, "after": None,
        }}
        normalized_before = copy.deepcopy(managed)
        normalized_before["node_config"][0].update(tags=None, storage_pools=None, resource_manager_tags=None)
        drift = [
            {"address": address, "mode": "managed", "provider_name": "registry.terraform.io/hashicorp/google",
             "change": {"actions": ["update"], "before": old, "after": new}}
            for address, old, new in (("google_container_cluster.lab", before, after), (POOL, normalized_before, managed))
        ]
        self.assertTrue(self.accepted("delete", [delete], resource_drift=drift))
        mutations = (
            (0, ("node_pool", 1, "name"), "wrong"),
            (0, ("node_pool", 1, "instance_group_urls"), ["different-mig"]),
            (0, ("node_pool", 1, "node_config", 0, "machine_type"), "e2-standard-16"),
            (0, ("node_pool", 1, "node_config", 0, "service_account"), "unexpected"),
            (0, ("node_pool", 1, "node_config", 0, "labels"), {}),
            (0, ("node_pool", 1, "node_config", 0, "effective_taints"), []),
            (0, ("node_pool", 1, "node_config", 0, "unknown"), True),
            (1, ("node_config", 0, "tags"), ["unexpected"]),
        )
        for index, parts, value in mutations:
            with self.subTest(path=parts):
                changed = copy.deepcopy(drift)
                target = copy.deepcopy(changed[index]["change"]["after"])
                changed[index]["change"]["after"] = target
                for part in parts[:-1]:
                    target = target[part]
                target[parts[-1]] = value
                self.assertFalse(self.accepted("delete", [delete], resource_drift=changed))


    def post_deletion_baseline(self):
        legacy = json.loads((ROOT / "scripts" / "serving-cluster-read.json").read_text())
        old_serving = json.loads((ROOT / "scripts" / "serving-pool-read.json").read_text())
        cpu = [{**pool, "node_config": legacy["node_config"]} for pool in legacy["node_pool"]]
        after = {"project": "lab", "location": "zone", "name": "cluster",
                 "node_config": legacy["node_config"], "node_pool": cpu}
        before = {**after, "node_pool": [*cpu, old_serving]}
        address = "google_container_cluster.lab"
        plan = {
            "complete": True, "errored": False, "applyable": False,
            "prior_state": {"values": {"root_module": {"resources": [{"address": address}]}}},
            "planned_values": {"root_module": {"resources": [{"address": address}]}},
            "resource_changes": [{"address": address, "mode": "managed", "change": {"actions": ["no-op"]}}],
            "resource_drift": [{
                "address": address, "mode": "managed", "provider_name": "registry.terraform.io/hashicorp/google",
                "change": {"actions": ["update"], "before": before, "after": after},
            }],
        }
        return plan

    def test_post_deletion_baseline_requires_exact_reverse_projection(self):
        plan = self.post_deletion_baseline()
        self.assertTrue(self.baseline_accepted(plan))
        cpu, old_serving = plan["resource_drift"][0]["change"]["before"]["node_pool"]

        mutations = (
            ("before", ("node_pool", 1, "instance_group_urls"), ["wrong-mig"]),
            ("before", ("node_pool", 1, "instance_group_urls"), None),
            ("before", ("node_pool", 1, "managed_instance_group_urls"), []),
            ("after", ("node_pool", 0, "instance_group_urls"), ["wrong-cpu-mig"]),
            ("before", ("node_pool", 1, "node_config", 0, "machine_type"), "e2-standard-16"),
            ("before", ("node_pool", 1, "node_config", 0, "labels"), {}),
            ("before", ("node_pool", 1, "node_config", 0, "effective_taints"), []),
            ("before", ("node_pool", 1, "node_config", 0, "service_account"), "wrong@example.test"),
            ("before", ("node_pool", 1, "node_config", 0, "disk_size_gb"), 99),
            ("before", ("node_pool", 1, "network_config", 0, "enable_private_nodes"), True),
            ("before", ("node_pool",), [cpu, old_serving, {"name": "extra"}]),
            ("after", ("unexpected_field",), True),
        )
        for side, parts, value in mutations:
            with self.subTest(side=side, path=parts):
                invalid = copy.deepcopy(plan)
                entry = invalid["resource_drift"][0]["change"]
                entry[side] = copy.deepcopy(entry[side])
                target = entry[side]
                for part in parts[:-1]:
                    target = target[part]
                if value is None:
                    del target[parts[-1]]
                else:
                    target[parts[-1]] = value
                self.assertFalse(self.baseline_accepted(invalid))

        for changes in (["update"], ["delete", "create"]):
            with self.subTest(changes=changes):
                invalid = copy.deepcopy(plan)
                invalid["resource_changes"][0]["change"]["actions"] = changes
                self.assertFalse(self.baseline_accepted(invalid))
        self.assertFalse(self.baseline_accepted({**plan, "deferred_changes": [{}]}))

        for state_view in ("prior_state", "planned_values"):
            with self.subTest(state_view=state_view):
                invalid = copy.deepcopy(plan)
                module = invalid[state_view]["values"] if state_view == "prior_state" else invalid[state_view]
                module["root_module"]["resources"].append({"address": POOL})
                self.assertFalse(self.baseline_accepted(invalid))
                del invalid[state_view]
                self.assertFalse(self.baseline_accepted(invalid))

        for operation, previous, desired in (("create", None, IDENTITY), ("delete", IDENTITY, None)):
            with self.subTest(operation=operation):
                change = {"address": POOL, "mode": "managed",
                          "change": {"actions": [operation], "before": previous, "after": desired}}
                self.assertFalse(self.baseline_accepted({**plan, "resource_changes": [change]}))
                self.assertFalse(self.accepted(
                    operation, [change], resource_drift=plan["resource_drift"],
                    prior_state=plan["prior_state"], planned_values=plan["planned_values"],
                ))


    def test_post_deletion_create_requires_exact_plan(self):
        plan = self.post_deletion_baseline()
        desired = {
            **IDENTITY, "node_count": 1, "autoscaling": [], "deletion_policy": "DELETE",
            "ignore_node_count_changes": None, "maintenance_policy": [], "placement_policy": [],
            "queued_provisioning": [], "timeouts": None,
            "management": [{"auto_repair": True, "auto_upgrade": True}],
            "network_config": [{
                "accelerator_network_profile": None, "additional_pod_network_configs": [],
                "create_pod_range": None, "enable_private_nodes": False, "network_performance_config": [],
            }],
            "node_config": [{
                "machine_type": "e2-standard-8", "disk_type": "pd-balanced", "disk_size_gb": 50,
                "service_account": "gke-lab-nodes@lab.iam.gserviceaccount.com",
                "labels": {"llmops.workload": "serving"},
                "taint": [{"key": "llmops.workload", "value": "serving", "effect": "NO_SCHEDULE"}],
                "oauth_scopes": ["https://www.googleapis.com/auth/cloud-platform"],
                "workload_metadata_config": [{"mode": "GKE_METADATA"}],
                "shielded_instance_config": [{"enable_integrity_monitoring": True, "enable_secure_boot": True}],
                "spot": False, "preemptible": False, "advanced_machine_features": [], "boot_disk_kms_key": None,
                "enable_confidential_storage": None, "ephemeral_storage_local_ssd_config": [],
                "fast_socket": [], "flex_start": None, "gvnic": [], "host_maintenance_policy": [],
                "local_nvme_ssd_block_config": [], "local_ssd_encryption_mode": None,
                "max_run_duration": None, "node_group": None, "reservation_affinity": [],
                "resource_labels": None, "resource_manager_tags": None, "sandbox_config": [],
                "secondary_boot_disks": [], "sole_tenant_config": [], "storage_pools": None,
                "tags": None, "taint_config": [],
            }],
        }
        provider = "registry.terraform.io/hashicorp/google"
        change = {"address": POOL, "mode": "managed", "provider_name": provider,
                  "change": {"actions": ["create"], "before": None, "after": desired,
                             "after_unknown": {"instance_group_urls": True}}}
        pool = {"address": POOL, "mode": "managed", "provider_name": provider, "values": copy.deepcopy(desired)}
        plan["resource_changes"].append(change)
        plan["planned_values"]["root_module"]["resources"].append(pool)

        def accepted(candidate):
            resources = candidate.pop("resource_changes")
            candidate.pop("applyable")
            return self.accepted("create", resources, **candidate)

        self.assertTrue(accepted(copy.deepcopy(plan)))
        self.assertFalse(self.baseline_accepted(plan))
        for parts, value in (
            (("project",), "wrong"), (("location",), "wrong"), (("cluster",), "wrong"), (("name",), "wrong"),
            (("node_count",), 2), (("node_config", 0, "machine_type"), "e2-standard-4"),
            (("node_config", 0, "disk_type"), "pd-standard"), (("node_config", 0, "disk_size_gb"), 99),
            (("node_config", 0, "service_account"), "wrong@example.test"),
            (("node_config", 0, "labels"), {}), (("node_config", 0, "taint"), []),
            (("network_config", 0, "enable_private_nodes"), True),
            (("node_config", 0, "guest_accelerator"), [{"count": 1}]),
        ):
            with self.subTest(path=parts):
                invalid = copy.deepcopy(plan)
                for target in (invalid["resource_changes"][-1]["change"]["after"],
                               invalid["planned_values"]["root_module"]["resources"][-1]["values"]):
                    for key in parts[:-1]:
                        target = target[key]
                    target[parts[-1]] = value
                self.assertFalse(accepted(invalid))

        for action in (["update"], ["delete"], ["delete", "create"]):
            invalid = copy.deepcopy(plan)
            invalid["resource_changes"][-1]["change"]["actions"] = action
            self.assertFalse(accepted(invalid))

        for copy_of_plan in (
            {**plan, "prior_state": {}}, {**plan, "planned_values": None},
            {**plan, "deferred_changes": [{}]}, {**plan, "action_invocations": [{}]},
            {**plan, "planned_values": {"root_module": {"resources": {}}}},
            {**plan, "planned_values": {"root_module": {"resources": []}}},
            {**plan, "planned_values": {"root_module": {"resources": [pool, pool]}}},
            {**plan, "prior_state": {"values": {"root_module": {"resources": [pool]}}}},
            {**plan, "prior_state": {"values": {"root_module": {"resources": [], "child_modules": [
                {"resources": [{**pool, "address": "module.lab." + POOL,
                                "type": "google_container_node_pool", "name": "serving"}]}
            ]}}}},
            {**plan, "resource_changes": [*plan["resource_changes"], {
                "address": "google_container_node_pool.cpu", "mode": "managed", "change": {"actions": ["update"]},
            }]},
        ):
            self.assertFalse(accepted(copy_of_plan))

        for key, value in (("importing", {"id": "existing"}), ("before", {}), ("replace_paths", [["node_config"]]),
                           ("after_unknown", {"node_config": [{"machine_type": True}]}),
                           ("after_unknown", {"unreviewed": True})):
            invalid = copy.deepcopy(plan)
            invalid["resource_changes"][-1]["change"][key] = value
            self.assertFalse(accepted(invalid))
        invalid = copy.deepcopy(plan)
        invalid["resource_changes"][-1]["previous_address"] = "google_container_node_pool.old"
        self.assertFalse(accepted(invalid))

        for pool_index in (0, 1):
            invalid = copy.deepcopy(plan)
            historical = invalid["resource_drift"][0]["change"]["before"]["node_pool"][pool_index]
            historical["instance_group_urls"] = ["wrong-mig"]
            self.assertFalse(accepted(invalid))
        invalid = copy.deepcopy(plan)
        invalid["resource_drift"][0]["change"]["after"]["node_pool"].append({"name": "extra"})
        self.assertFalse(accepted(invalid))
        invalid = copy.deepcopy(plan)
        invalid["resource_drift"][0]["change"]["after"]["unrelated"] = True
        self.assertFalse(accepted(invalid))
