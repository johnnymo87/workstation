#!/usr/bin/env python3
"""Tests for monitor-rollout.py.

Run: python3 assets/agents/skills/monitoring-deployments/test_monitor_rollout.py

Wired into CI as the `monitor-rollout` flake check (see flake.nix), which
invokes this file directly.

THE LOAD-BEARING CLAIM under test is how a pod's REVISION is judged.

`status.containerStatuses[].image` is not a fact about the pod -- it is a fact
about the kubelet's image cache. The kubelet reports whichever TAG it first
saw for a given DIGEST, so on reproducible builds (bazel) an image that did
not change between two commits keeps the older commit's tag in pod status
forever, while the pod is a member of the newest ReplicaSet and its spec names
the newest tag.

Measured on the monorepo, 2026-09-12 (merge adf1a60, superseded by
c092993): all three example-service pods in ReplicaSet 846f965849 have
spec image `:c092993...` and imageID `sha256:d68597cae56b...`; ONE of them
reports status image `:adf1a60...`. A second service's pod in the
c092993 ReplicaSet reports status image `:adb33b1...`. Judging by the status
tag, the watcher reported "pods updating" for 30 hours against a rollout that
had completed, then declared the merge "still on the old tag".

So these tests pin: the pod's OWN SPEC image decides, in both directions. A
stale status tag must not hold a finished rollout open, and a matching status
tag must not pass a pod whose spec is still on the old revision.
"""

from __future__ import annotations

import importlib.util
import io
import json
import os
import subprocess
import sys
import tempfile
import time
import unittest
from contextlib import redirect_stdout
from pathlib import Path

# Every test except PersistentLookupCache runs with the on-disk lookup cache
# OFF: fixtures reuse the same SHAs with different GitHub answers, and a cache
# shared between them would make results depend on test order. Set before the
# module loads so nothing can touch the real ~/.cache.
os.environ["MONITOR_ROLLOUT_CACHE_DIR"] = ""

# The script is `monitor-rollout.py` -- a hyphen, so it is not importable by
# name. Load it by path rather than renaming a file the SKILL.md, the lgtm
# watcher (LGTM_ROLLOUT_SCRIPT) and home-manager all address by that name.
_SPEC = importlib.util.spec_from_file_location(
    "monitor_rollout", Path(__file__).resolve().parent / "monitor-rollout.py"
)
mr = importlib.util.module_from_spec(_SPEC)
assert _SPEC.loader is not None
_SPEC.loader.exec_module(mr)


REPO = "acme/monorepo"
# The real SHAs from the incident, so a fixture cannot drift into a shape the
# cluster never produces.
OURS = "adf1a604e0ff86f1bd40cef9a117e0ba57c22455"
LATER = "c09299320924d327476a35066c886b179f83af27"
OLDER = "adb33b1feeba1cc4748dbfafeb3c7dcf975ee6f4"
DESCENDANT = "b111111111111111111111111111111111111111"
IMG = "registry.example.com/team/example-service"
DIGEST = "sha256:d68597cae56bc0f346b9066bf8f9db182f54791cdcb1dec39f46701583389453"

TARGET = "UAT:ctx:ns:example-service"


def container(name, tag):
    return {"name": name, "image": f"{IMG}:{tag}"}


def status(name, tag, *, ready=True, restarts=0, waiting=None, digest=DIGEST):
    st = {
        "name": name,
        "image": f"{IMG}:{tag}",
        "imageID": f"{IMG}@{digest}",
        "ready": ready,
        "restartCount": restarts,
        "state": {"running": {}},
    }
    if waiting:
        st["state"] = {"waiting": {"reason": waiting}}
    return st


def pod(name, *, containers, statuses, phase="Running", conditions=None):
    """A pod as the API returns it.

    `conditions` defaults to the Ready condition a real kubelet would publish
    -- true only when EVERY container is ready. A fixture that omitted it
    would not be a pod kubernetes can produce, and the readiness assertions
    below would be testing a shape that never occurs.
    """
    if conditions is None:
        every = bool(statuses) and all(s.get("ready") for s in statuses)
        conditions = [{"type": "Ready", "status": "True" if every else "False"}]
    return {
        "metadata": {"name": name},
        "spec": {"containers": containers},
        "status": {
            "phase": phase,
            "containerStatuses": statuses,
            "conditions": conditions,
        },
    }


def pod_simple(name, spec_tag, status_tag, **kw):
    """The common single-container shape: spec says one tag, the kubelet
    reports another."""
    return pod(
        name,
        containers=[container("app", spec_tag)],
        statuses=[status("app", status_tag, **kw)],
    )


class FakeCluster:
    """A `run_cmd` stand-in covering the three commands the script issues:
    `kubectl get deploy`, `kubectl get pods`, and the `gh api` containment
    lookups."""

    def __init__(self, spec_tag, pods, *, later=LATER, ours=OURS, descendant=None):
        self.spec_tag = spec_tag
        self.pods = pods
        self.later = later
        self.ours = ours
        self.descendant = descendant
        self.calls = []

    def __call__(self, cmd):
        self.calls.append(cmd)
        if cmd[0] == "kubectl" and "deploy" in cmd:
            return f"{IMG}:{self.spec_tag}"
        if cmd[0] == "kubectl" and "pods" in cmd:
            return json.dumps({"items": self.pods})
        if cmd[0] == "gh" and cmd[1] == "api":
            path = cmd[2]
            if "/commits/" in path:
                rev = path.rsplit("/", 1)[-1]
                for full in (self.later, self.ours, OLDER, self.descendant):
                    if full and full.startswith(rev):
                        return full
                raise subprocess.CalledProcessError(1, cmd, stderr="no such commit")
            if "/compare/" in path:
                base, head = path.rsplit("/", 1)[-1].split("...")
                if head == base:
                    return "identical"
                if head == self.later or (self.descendant and head == self.descendant):
                    return "ahead"
                return "behind"
        raise AssertionError(f"unexpected command: {cmd}")


def evaluate(spec_tag, pods, *, short=None, merge_sha=OURS, targets=(TARGET,), **cluster_kw):
    """Run one evaluate_rollout pass against a fake cluster, swallowing the
    script's progress output. Returns (exit_code, message, printed)."""
    fake = FakeCluster(spec_tag, list(pods), **cluster_kw)
    parsed = [mr.parse_target(t) for t in targets]
    buf = io.StringIO()
    original = mr.run_cmd
    mr.run_cmd = fake
    try:
        with redirect_stdout(buf):
            code, msg = mr.evaluate_rollout(
                parsed,
                short or merge_sha[: mr.SHORT_SHA_LEN],
                mr.DEFAULT_SELECTOR,
                merge_sha=merge_sha,
                repo=REPO,
            )
    finally:
        mr.run_cmd = original
    return code, msg, buf.getvalue()


def get_pods(pods):
    fake = FakeCluster(LATER, list(pods))
    original = mr.run_cmd
    mr.run_cmd = fake
    try:
        return mr.get_pods(mr.parse_target(TARGET), "app=x")
    finally:
        mr.run_cmd = original


class PodRevisionJudgement(unittest.TestCase):
    """The bug: which field decides that a pod is on the new revision."""

    def test_stale_status_tag_does_not_hide_a_finished_rollout(self):
        # The live example-service-846f965849-psd9l shape: the pod is a
        # member of the current ReplicaSet and its spec names the new tag, but
        # the kubelet reports the tag it first cached for that digest.
        p = get_pods([pod_simple("psd9l", LATER, OURS)])[0]
        self.assertTrue(mr.on_target(p, LATER[: mr.SHORT_SHA_LEN]))

    def test_matching_status_tag_does_not_pass_an_old_revision_pod(self):
        # The inverse, and the reason this cannot be fixed by accepting EITHER
        # tag: an old-revision pod that happens to carry the new tag in status
        # is still an old-revision pod, and the rollout is still running.
        p = get_pods([pod_simple("old", OLDER, LATER)])[0]
        self.assertFalse(mr.on_target(p, LATER[: mr.SHORT_SHA_LEN]))

    def test_status_tag_and_digest_are_still_reported(self):
        # Judging by spec must not throw away what the kubelet said: the
        # digest is the evidence a human needs to see that the two tags name
        # the same image rather than a genuine mismatch.
        p = get_pods([pod_simple("psd9l", LATER, OURS)])[0]
        self.assertTrue(p["tag"].startswith(LATER))
        self.assertTrue(p["status_tag"].startswith(OURS))
        self.assertIn(DIGEST, p["image_id"])

    def test_container_status_is_matched_by_name_not_position(self):
        # containerStatuses is not ordered like spec.containers (the kubelet
        # sorts by name), so taking [0] from each can pair the app's spec tag
        # with a sidecar's readiness. Spec container [0] is "web"; the status
        # list puts "istio-proxy" first.
        p = get_pods([
            pod(
                "sidecar",
                containers=[container("web", LATER), container("istio-proxy", "1.20")],
                statuses=[
                    status("istio-proxy", "1.20", ready=True, restarts=0),
                    status("web", OURS, ready=False, restarts=7),
                ],
            )
        ])[0]
        self.assertTrue(p["tag"].startswith(LATER))   # from spec container "web"
        self.assertFalse(p["ready"])                  # from status "web", not the proxy
        self.assertEqual(7, p["restarts"])

    def test_readiness_comes_from_the_pods_ready_condition(self):
        # The app container being ready is NOT the pod being ready: a failing
        # sidecar keeps the pod out of the Service's endpoints. Readiness must
        # come from the pod-level condition, which is the same fact kube-proxy
        # routes on -- otherwise the script reports "rolled out & healthy"
        # over a pod receiving no traffic.
        p = get_pods([
            pod(
                "sidecar-down",
                containers=[container("app", LATER), container("istio-proxy", "1.20")],
                statuses=[
                    status("app", LATER, ready=True),
                    status("istio-proxy", "1.20", ready=False,
                           waiting="CrashLoopBackOff"),
                ],
            )
        ])[0]
        self.assertFalse(p["ready"])

    def test_a_wedged_sidecar_is_a_wedge(self):
        # ... and it must be actionable rather than an eternal "still
        # rolling": an unready pod nobody explains is exactly how this script
        # burned 30 hours the first time.
        p = get_pods([
            pod(
                "sidecar-down",
                containers=[container("app", LATER), container("istio-proxy", "1.20")],
                statuses=[
                    status("app", LATER, ready=True),
                    status("istio-proxy", "1.20", ready=False,
                           waiting="ImagePullBackOff"),
                ],
            )
        ])[0]
        self.assertIsNotNone(p["wedge_reason"])
        self.assertIn("ImagePullBackOff", p["wedge_reason"])
        self.assertIn("istio-proxy", p["wedge_reason"])

    def test_a_healthy_pod_that_restarted_earlier_is_NOT_a_wedge(self):
        # MEASURED, org/mono#1234 (merged 2026-09-16T16:29Z): eleven
        # JVMs rolled at once in one UAT namespace and starved each other past
        # the startup-probe budget -- `failed startup probe, will be restarted`
        # -> SIGKILL, exitCode 137, NOT OOMKilled. They then came up clean.
        # PROD ran the identical tag with restarts=0 throughout.
        #
        # restartCount is CUMULATIVE and never decreases, and this arm consulted
        # neither readiness nor whether the restarts were still happening -- so
        # the script printed, on adjacent lines about the same pod:
        #
        #   pod ...-pttlb: phase=Running ready=True restarts=4 ... <-- WEDGED
        #   => UAT/example-worker rolled out & healthy
        #
        # and `if wedged:` precedes the all-healthy branch, so the run exited 1
        # (action needed) for a rollout that had entirely succeeded. A settled
        # restart count on a pod that is Ready now is history, not a wedge.
        p = get_pods([
            pod(
                "noisy-but-healthy",
                containers=[container("app", LATER)],
                statuses=[status("app", LATER, ready=True, restarts=4)],
            )
        ])[0]
        self.assertTrue(p["ready"])
        self.assertIsNone(p["wedge_reason"])

    def test_a_restart_spike_on_an_UNREADY_pod_is_still_a_wedge(self):
        # The arm exists for a crash that backoff has not yet labelled
        # CrashLoopBackOff, where the pod is unready and the count is climbing.
        # Gating on readiness must not weaken that.
        p = get_pods([
            pod(
                "crashing",
                containers=[container("app", LATER)],
                statuses=[status("app", LATER, ready=False, restarts=4)],
            )
        ])[0]
        self.assertIsNotNone(p["wedge_reason"])
        self.assertIn("4 restarts", p["wedge_reason"])

    def test_an_unready_sidecar_with_a_restart_spike_is_named(self):
        # Multi-container: the pod is unready because of the sidecar, and the
        # sidecar is the one with the spike. Readiness is a POD-level fact, so
        # gating on it must not stop the reason naming the right container.
        p = get_pods([
            pod(
                "sidecar-spiking",
                containers=[container("app", LATER), container("istio-proxy", "1.20")],
                statuses=[
                    status("app", LATER, ready=True),
                    status("istio-proxy", "1.20", ready=False, restarts=5),
                ],
            )
        ])[0]
        self.assertFalse(p["ready"])
        self.assertIn("istio-proxy", p["wedge_reason"])

    def test_readiness_falls_back_to_the_container_when_conditions_are_absent(self):
        # A pod object truncated by a projection or an old API version still
        # has to yield an answer; fall back to the container we judged.
        p = get_pods([
            pod("bare", containers=[container("app", LATER)],
                statuses=[status("app", LATER, ready=True)], conditions=[])
        ])[0]
        self.assertTrue(p["ready"])

    def test_pod_with_no_container_status_yet_is_not_ready(self):
        # A just-created pod has a spec but no containerStatuses. It is on the
        # new revision (spec says so) and NOT ready, which is "still rolling".
        p = get_pods([pod("new", containers=[container("app", LATER)], statuses=[])])[0]
        self.assertTrue(mr.on_target(p, LATER[: mr.SHORT_SHA_LEN]))
        self.assertFalse(p["ready"])
        self.assertIsNone(p["status_tag"])

    def test_pod_with_no_spec_container_is_not_on_target(self):
        # Malformed/unreadable pod: fail to the safe side (still rolling),
        # never to "done".
        p = get_pods([{"metadata": {"name": "weird"}, "status": {"phase": "Running"}}])[0]
        self.assertFalse(mr.on_target(p, LATER[: mr.SHORT_SHA_LEN]))


class EvaluateRollout(unittest.TestCase):
    """End to end over one target, with the containment (exit 4) path live."""

    def test_exit_4_with_stale_status_tags_on_every_pod(self):
        # The incident, reduced: deployment bumped to a commit that contains
        # ours, all pods in the current ReplicaSet, two of three reporting a
        # stale tag. Before the fix this returned None ("pods updating") on
        # every poll until the 30h horizon expired.
        code, msg, _ = evaluate(LATER, [
            pod_simple("psd9l", LATER, OURS),
            pod_simple("q7vnq", LATER, LATER),
            pod_simple("4842f", LATER, OLDER),
        ])
        self.assertEqual(mr.EXIT_DEPLOYED_AS_ANCESTOR, code)
        self.assertIn("contains", msg)

    def test_exit_0_when_deployed_under_our_own_tag(self):
        code, msg, _ = evaluate(OURS, [pod_simple("a", OURS, OLDER)])
        self.assertEqual(mr.EXIT_ALL_MET, code)

    def test_old_pod_on_our_own_merge_counts_once_a_batch_head_is_rolling(self):
        # The verdict is about OUR merge, not the batch head: a Ready pod on
        # our own commit is already serving it, so a later head rolling over
        # it does not hold the merge open. (Before descendant-pod acceptance
        # this case read "pods updating".)
        code, _, _ = evaluate(LATER, [
            pod_simple("new", LATER, LATER),
            pod_simple("old", OURS, OURS),
        ])
        self.assertEqual(mr.EXIT_DEPLOYED_AS_ANCESTOR, code)

    def test_still_rolling_while_an_old_revision_pod_survives(self):
        # A surviving old-revision pod that does NOT contain our merge keeps
        # the rollout open, which is the behaviour the fix must NOT loosen.
        code, msg, _ = evaluate(LATER, [
            pod_simple("new", LATER, LATER),
            pod_simple("old", OLDER, OLDER),
        ])
        self.assertIsNone(code)
        self.assertIn("pods updating", msg)

    def test_wedged_is_judged_on_the_new_revision_by_spec_tag(self):
        code, msg, _ = evaluate(LATER, [
            pod_simple("bad", LATER, LATER, ready=False, waiting="CrashLoopBackOff"),
        ])
        self.assertEqual(mr.EXIT_ACTION_NEEDED, code)
        self.assertIn("CrashLoopBackOff", msg)

    def test_old_revision_crashloop_is_not_this_rollouts_wedge(self):
        code, msg, _ = evaluate(LATER, [
            pod_simple("new", LATER, LATER),
            pod_simple("pre-existing", OLDER, OLDER, ready=False, waiting="CrashLoopBackOff"),
        ])
        self.assertIsNone(code)

    def test_a_new_revision_pod_stuck_on_imagepull_is_wedged(self):
        # A pod whose image never pulled reports NO usable status image -- the
        # kubelet has nothing cached to name. The spec tag is the only thing
        # that identifies it as THIS rollout's pod, so under the old code this
        # wedge was invisible and the rollout idled to the horizon instead of
        # exiting 1.
        p = pod(
            "pulling",
            containers=[container("app", LATER)],
            statuses=[{
                "name": "app", "image": "", "imageID": "",
                "ready": False, "restartCount": 0,
                "state": {"waiting": {"reason": "ImagePullBackOff"}},
            }],
        )
        code, msg, _ = evaluate(LATER, [p])
        self.assertEqual(mr.EXIT_ACTION_NEEDED, code)
        self.assertIn("ImagePullBackOff", msg)

    def test_output_flags_the_tag_the_kubelet_reported(self):
        # Diagnosability: a reader seeing "on target" against a pod whose
        # status says otherwise must be told why.
        _, _, printed = evaluate(LATER, [pod_simple("psd9l", LATER, OURS)])
        self.assertIn(OURS[: mr.SHORT_SHA_LEN], printed)
        self.assertIn("kubelet", printed.lower())

    def test_exit_4_when_serving_pods_on_intermediate_descendant(self):
        # (a) spec=Y, pods on X(ready, descendant) + Y(not ready) -> exit 4
        # Intermediate descendant X contains our merge, and its pods are Ready.
        code, msg, printed = evaluate(
            LATER,
            [
                pod_simple("ready-x", DESCENDANT, DESCENDANT, ready=True),
                pod_simple("unready-y", LATER, LATER, ready=False),
            ],
            descendant=DESCENDANT,
        )
        self.assertEqual(mr.EXIT_DEPLOYED_AS_ANCESTOR, code)
        self.assertIn("intermediate descendant", (msg + printed).lower())
        self.assertIn(DESCENDANT[: mr.SHORT_SHA_LEN], msg + printed)

    def test_still_rolling_when_batch_head_pods_are_not_all_ready(self):
        # Every pod on the batch head, one Ready and two not: that is an
        # unfinished (possibly crashing) rollout, not a served merge. Exit 4
        # here would end the watch before a CrashLoopBackOff could surface.
        code, msg, _ = evaluate(LATER, [
            pod_simple("a", LATER, LATER, ready=True),
            pod_simple("b", LATER, LATER, ready=False),
            pod_simple("c", LATER, LATER, ready=False),
        ])
        self.assertIsNone(code)
        self.assertIn("pods updating", msg)

    def test_still_rolling_when_an_intermediate_pod_is_unready(self):
        # Pods on the older proven head are what carry the merge in the
        # mid-rollout case, so all of them must be serving.
        code, msg, _ = evaluate(LATER, [
            pod_simple("x1", DESCENDANT, DESCENDANT, ready=True),
            pod_simple("x2", DESCENDANT, DESCENDANT, ready=False),
            pod_simple("y", LATER, LATER, ready=False),
        ], descendant=DESCENDANT)
        self.assertIsNone(code)
        self.assertIn("pods updating", msg)

    def test_still_rolling_when_intermediate_pod_is_not_descendant(self):
        # (b) same but X NOT a descendant (compare 'behind') -> exit 3
        code, msg, _ = evaluate(
            LATER,
            [
                pod_simple("ready-x", OLDER, OLDER, ready=True),
                pod_simple("unready-y", LATER, LATER, ready=False),
            ],
            descendant=DESCENDANT,
        )
        self.assertIsNone(code)
        self.assertIn("pods updating", msg)

    def test_still_rolling_when_intermediate_pod_is_unresolvable(self):
        # (c) X unresolvable -> exit 3
        code, msg, _ = evaluate(
            LATER,
            [
                pod_simple("ready-x", "deadbeef1234", "deadbeef1234", ready=True),
                pod_simple("unready-y", LATER, LATER, ready=False),
            ],
            descendant=DESCENDANT,
        )
        self.assertIsNone(code)
        self.assertIn("pods updating", msg)


class StillRollingMessage(unittest.TestCase):
    """Exit 3 is read by agents, and its last line is what they act on. It said
    "Re-invoke.", and agents re-ran the script for as long as a deploy took,
    although lgtm-shepherd's rollout sweep already watches configured repos
    (lgtm-0q1b.53). The sweep judges by exit code; the text is for agents,
    including eng-agent-platform's rollout lane, which receives the stdout tail
    through shepherdCli.ts --rollout-check, so it points at the skill rather than
    telling any one caller to end its turn."""

    def run_main(self, argv, fake):
        buf = io.StringIO()
        original = mr.run_cmd
        mr.run_cmd = fake
        try:
            with redirect_stdout(buf), self.assertRaises(SystemExit) as cm:
                mr.main(argv)
        finally:
            mr.run_cmd = original
        return cm.exception.code, buf.getvalue()

    def assert_no_loop_instruction(self, out):
        last = out.strip().splitlines()[-1]
        self.assertNotIn("re-invoke", out.lower())
        self.assertIn("monitoring-deployments", last)
        self.assertIn("who is watching", last)

    def test_still_rolling_does_not_tell_the_caller_to_loop(self):
        fake = FakeCluster(OLDER[:9], [pod_simple("p1", OLDER[:9], OLDER[:9])])
        code, out = self.run_main(
            ["--merge-sha", OURS, "--repo", REPO, "--target", TARGET,
             "--budget-seconds", "0", "--no-batch-head-detect"],
            fake,
        )
        self.assertEqual(code, mr.EXIT_STILL_WAITING)
        self.assert_no_loop_instruction(out)

    def test_unmerged_pr_does_not_tell_the_caller_to_loop(self):
        def fake(cmd):
            return json.dumps({"state": "OPEN", "mergeCommit": None})
        code, out = self.run_main(
            ["--pr", "1", "--repo", REPO, "--target", TARGET, "--budget-seconds", "0"],
            fake,
        )
        self.assertEqual(code, mr.EXIT_STILL_WAITING)
        self.assert_no_loop_instruction(out)


class SpecImageTag(unittest.TestCase):
    def test_deployment_spec_tag_is_read_from_the_first_container(self):
        fake = FakeCluster(LATER, [])
        original = mr.run_cmd
        mr.run_cmd = fake
        try:
            self.assertEqual(LATER, mr.get_spec_image_tag(mr.parse_target(TARGET)))
        finally:
            mr.run_cmd = original

    def test_image_tag_handles_registry_port_and_digest_pins(self):
        self.assertEqual("abc1234_0", mr.image_tag("r.example.com/team/svc:abc1234_0"))
        self.assertEqual("abc1234", mr.image_tag("localhost:5000/svc:abc1234"))
        self.assertIsNone(mr.image_tag("registry/svc@sha256:deadbeef"))
        self.assertIsNone(mr.image_tag(""))


class PersistentLookupCache(unittest.TestCase):
    """The containment lookups between two FULL SHAs are facts about immutable
    commits, so they are remembered on disk across invocations.

    Why this exists, measured on cloudbox 2026-12-01: lgtm-shepherd's rollout
    sweep invokes this script ~135 times a sweep, every 4-6 minutes, and each
    invocation re-asked GitHub the same `commits/<sha>` and
    `compare/<ours>...<deployed>` questions -- ~480 core REST calls a sweep,
    enough to spend the owner's whole 5000/hour quota in ~47 minutes and break
    every `gh` user on every host. The per-invocation memo could not help: it
    died with the process."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.prev = os.environ.get(mr.CACHE_DIR_ENV)
        os.environ[mr.CACHE_DIR_ENV] = self.tmp.name

    def tearDown(self):
        if self.prev is None:
            os.environ.pop(mr.CACHE_DIR_ENV, None)
        else:
            os.environ[mr.CACHE_DIR_ENV] = self.prev

    def run_once(self, spec_tag, pods, **cluster_kw):
        fake = FakeCluster(spec_tag, list(pods), **cluster_kw)
        original = mr.run_cmd
        mr.run_cmd = fake
        try:
            with redirect_stdout(io.StringIO()):
                code, _ = mr.evaluate_rollout(
                    [mr.parse_target(TARGET)], OURS[: mr.SHORT_SHA_LEN],
                    mr.DEFAULT_SELECTOR, merge_sha=OURS, repo=REPO,
                )
        finally:
            mr.run_cmd = original
        gh = [c for c in fake.calls if c[0] == "gh"]
        return code, gh

    def test_full_sha_lookups_are_served_from_disk_on_the_next_invocation(self):
        pods = [pod_simple("p1", LATER, LATER)]
        code1, gh1 = self.run_once(LATER, pods)
        code2, gh2 = self.run_once(LATER, pods)
        self.assertEqual(mr.EXIT_DEPLOYED_AS_ANCESTOR, code1)
        self.assertEqual(code1, code2)
        self.assertEqual(2, len(gh1))  # commits/<LATER>, compare/<OURS>...<LATER>
        self.assertEqual([], gh2)

    def test_a_proof_of_NON_containment_is_remembered_too(self):
        # "behind" between two fixed commits is as immutable as "ahead".
        pods = [pod_simple("p1", OLDER, OLDER)]
        code1, gh1 = self.run_once(OLDER, pods)
        code2, gh2 = self.run_once(OLDER, pods)
        self.assertEqual(code1, code2)
        self.assertEqual(2, len(gh1))
        self.assertEqual([], gh2)

    def test_a_short_prefix_is_never_persisted(self):
        # A short prefix is not an identity: a later commit can share it.
        short = LATER[: mr.SHORT_SHA_LEN]
        pods = [pod_simple("p1", short, short)]
        _, gh1 = self.run_once(short, pods)
        _, gh2 = self.run_once(short, pods)
        commits = lambda calls: [c for c in calls if "/commits/" in c[2]]
        self.assertEqual(1, len(commits(gh1)))
        self.assertEqual(1, len(commits(gh2)))
        # ...but the compare it led to was between two full SHAs.
        compares = [c for c in gh2 if "/compare/" in c[2]]
        self.assertEqual([], compares)

    def test_a_failed_lookup_is_not_remembered(self):
        pods = [pod_simple("p1", DESCENDANT, DESCENDANT)]
        # DESCENDANT unknown to GitHub on the first run...
        _, gh1 = self.run_once(DESCENDANT, pods)
        self.assertEqual(1, len(gh1))
        # ...and known on the second: it must be asked again, not "unknown".
        code2, gh2 = self.run_once(DESCENDANT, pods, descendant=DESCENDANT)
        self.assertEqual(2, len(gh2))
        self.assertEqual(mr.EXIT_DEPLOYED_AS_ANCESTOR, code2)

    def test_an_unusable_cache_dir_degrades_to_asking_github(self):
        blocker = Path(self.tmp.name) / "a-file"
        blocker.write_text("not a directory")
        os.environ[mr.CACHE_DIR_ENV] = str(blocker / "cache")
        pods = [pod_simple("p1", LATER, LATER)]
        code1, gh1 = self.run_once(LATER, pods)
        code2, gh2 = self.run_once(LATER, pods)
        self.assertEqual(mr.EXIT_DEPLOYED_AS_ANCESTOR, code2)
        self.assertEqual(2, len(gh1))
        self.assertEqual(2, len(gh2))

    def test_empty_cache_dir_env_disables_the_cache(self):
        os.environ[mr.CACHE_DIR_ENV] = ""
        pods = [pod_simple("p1", LATER, LATER)]
        _, gh1 = self.run_once(LATER, pods)
        _, gh2 = self.run_once(LATER, pods)
        self.assertEqual(2, len(gh2))
        self.assertEqual([], os.listdir(self.tmp.name))

    def test_prune_removes_only_entries_past_the_age_limit(self):
        pods = [pod_simple("p1", LATER, LATER)]
        self.run_once(LATER, pods)
        files = [p for p in Path(self.tmp.name).rglob("*") if p.is_file()]
        self.assertEqual(2, len(files))
        old = time.time() - (mr.CACHE_MAX_AGE_DAYS + 1) * 86400
        os.utime(files[0], (old, old))
        mr.prune_cache()
        left = [p for p in Path(self.tmp.name).rglob("*") if p.is_file()]
        self.assertEqual([files[1]], left)


def deployment_obj(name, tag, *, containers=None):
    """A k8s Deployment object as `kubectl get deploy -o json` returns it."""
    if containers is None:
        containers = [container("app", tag)]
    return {
        "apiVersion": "apps/v1",
        "kind": "Deployment",
        "metadata": {"name": name},
        "spec": {"template": {"spec": {"containers": containers}}},
    }


class SnapshotMode(unittest.TestCase):
    """MONITOR_ROLLOUT_SNAPSHOT=stdin lets a caller (such as a sweep watching
    many merges across shared namespaces) read each namespace once and pass the
    pre-fetched Deployment + Pods JSON to this script without duplicating its
    judging rules."""

    def setUp(self):
        self.prev_snap = os.environ.get("MONITOR_ROLLOUT_SNAPSHOT")
        os.environ.pop("MONITOR_ROLLOUT_SNAPSHOT", None)

    def tearDown(self):
        if self.prev_snap is None:
            os.environ.pop("MONITOR_ROLLOUT_SNAPSHOT", None)
        else:
            os.environ["MONITOR_ROLLOUT_SNAPSHOT"] = self.prev_snap

    def run_main(self, argv, *, fake_cmd=None, snapshot_env=None, stdin_text=""):
        if snapshot_env is None:
            os.environ.pop("MONITOR_ROLLOUT_SNAPSHOT", None)
        else:
            os.environ["MONITOR_ROLLOUT_SNAPSHOT"] = snapshot_env
        orig_run = mr.run_cmd
        orig_stdin = sys.stdin
        orig_sleep = mr.time.sleep
        slept = []
        if fake_cmd is not None:
            mr.run_cmd = fake_cmd
        mr.time.sleep = lambda s: slept.append(s)
        sys.stdin = io.StringIO(stdin_text)
        out = io.StringIO()
        err = io.StringIO()
        code = None
        try:
            with redirect_stdout(out):
                orig_stderr = sys.stderr
                sys.stderr = err
                try:
                    mr.main(argv)
                except SystemExit as e:
                    code = e.code
                finally:
                    sys.stderr = orig_stderr
        finally:
            mr.run_cmd = orig_run
            sys.stdin = orig_stdin
            mr.time.sleep = orig_sleep
        return code, out.getvalue(), err.getvalue(), slept

    def assert_parity(self, spec_tag, pods, *, merge_sha=OURS, expected_code,
                      missing_deploy=False, empty_containers=False, **cluster_kw):
        argv = [
            "--merge-sha", merge_sha,
            "--repo", REPO,
            "--budget-seconds", "10",
            "--target", TARGET,
        ]
        # 1. Live (stubbed kubectl) path
        fake_live = FakeCluster(spec_tag, list(pods), **cluster_kw)
        def live_cmd(cmd):
            if cmd[0] == "kubectl" and "deploy" in cmd:
                if missing_deploy:
                    raise subprocess.CalledProcessError(
                        1, cmd,
                        stderr='Error from server (NotFound): deployments.apps "example-service" not found',
                    )
                if empty_containers:
                    return ""
            return fake_live(cmd)

        live_code, live_out, live_err, _ = self.run_main(argv, fake_cmd=live_cmd)

        # 2. Snapshot (stdin) path: kubectl must NEVER be called.
        fake_snap = FakeCluster(spec_tag, list(pods), **cluster_kw)
        def snap_cmd(cmd):
            if cmd[0] == "kubectl":
                raise AssertionError(f"kubectl must not run in snapshot mode: {cmd}")
            return fake_snap(cmd)

        if missing_deploy:
            dep_item = None
        elif empty_containers:
            dep_item = deployment_obj("example-service", spec_tag, containers=[])
        else:
            dep_item = deployment_obj("example-service", spec_tag)

        payload = json.dumps({
            TARGET: {"deployment": dep_item, "pods": list(pods)},
        })
        snap_code, snap_out, snap_err, slept = self.run_main(
            argv, fake_cmd=snap_cmd, snapshot_env="stdin", stdin_text=payload,
        )

        self.assertEqual(expected_code, live_code)
        self.assertEqual(live_code, snap_code)
        self.assertEqual(live_out, snap_out)
        self.assertEqual(live_err, snap_err)
        self.assertEqual([], slept)

    def test_parity_landed(self):
        self.assert_parity(
            OURS, [pod_simple("p1", OURS, OURS)], expected_code=mr.EXIT_ALL_MET,
        )

    def test_parity_carried_batch_head(self):
        self.assert_parity(
            LATER, [pod_simple("p1", LATER, OURS)],
            expected_code=mr.EXIT_DEPLOYED_AS_ANCESTOR,
        )

    def test_parity_waiting_older_commit(self):
        self.assert_parity(
            OLDER, [pod_simple("p1", OLDER, OLDER)],
            expected_code=mr.EXIT_STILL_WAITING,
        )

    def test_parity_wedged_pod(self):
        self.assert_parity(
            OURS,
            [pod_simple("p1", OURS, OURS, ready=False, waiting="CrashLoopBackOff")],
            expected_code=mr.EXIT_ACTION_NEEDED,
        )

    def test_parity_missing_deployment_emits_not_found(self):
        self.assert_parity(
            OURS, [], expected_code=mr.EXIT_ERROR, missing_deploy=True,
        )

    def test_parity_deployment_without_containers(self):
        self.assert_parity(
            OURS, [], expected_code=mr.EXIT_ERROR, empty_containers=True,
        )

    def test_snapshot_runs_single_pass_without_sleeping_even_with_large_budget(self):
        argv = [
            "--merge-sha", OURS,
            "--repo", REPO,
            "--budget-seconds", "60",
            "--interval", "15",
            "--target", TARGET,
        ]
        fake = FakeCluster(OLDER, [pod_simple("p1", OLDER, OLDER)])
        payload = json.dumps({
            TARGET: {
                "deployment": deployment_obj("example-service", OLDER),
                "pods": [pod_simple("p1", OLDER, OLDER)],
            },
        })
        code, out, _, slept = self.run_main(
            argv, fake_cmd=fake, snapshot_env="stdin", stdin_text=payload,
        )
        self.assertEqual(mr.EXIT_STILL_WAITING, code)
        self.assertEqual([], slept)
        self.assertEqual(1, out.count("--- rollout check "))

    def test_snapshot_malformed_json_exits_2(self):
        argv = ["--merge-sha", OURS, "--repo", REPO, "--target", TARGET]
        code, _, err, _ = self.run_main(
            argv, snapshot_env="stdin", stdin_text="{not json",
        )
        self.assertEqual(mr.EXIT_ERROR, code)
        self.assertIn("snapshot", err.lower())

    def test_snapshot_non_object_json_exits_2(self):
        argv = ["--merge-sha", OURS, "--repo", REPO, "--target", TARGET]
        code, _, err, _ = self.run_main(
            argv, snapshot_env="stdin", stdin_text="[]",
        )
        self.assertEqual(mr.EXIT_ERROR, code)
        self.assertIn("snapshot", err.lower())

    def test_snapshot_missing_target_key_exits_2(self):
        argv = ["--merge-sha", OURS, "--repo", REPO, "--target", TARGET]
        code, out, _, _ = self.run_main(
            argv, snapshot_env="stdin", stdin_text="{}",
        )
        self.assertEqual(mr.EXIT_ERROR, code)
        self.assertIn("missing target", out.lower())

    def test_snapshot_non_list_pods_exits_2(self):
        argv = ["--merge-sha", OURS, "--repo", REPO, "--target", TARGET]
        payload = json.dumps({
            TARGET: {
                "deployment": deployment_obj("example-service", OURS),
                "pods": "not-a-list",
            },
        })
        code, out, _, _ = self.run_main(
            argv, snapshot_env="stdin", stdin_text=payload,
        )
        self.assertEqual(mr.EXIT_ERROR, code)
        self.assertIn("pods", out.lower())

    def test_snapshot_unsupported_env_value_exits_2(self):
        argv = ["--merge-sha", OURS, "--repo", REPO, "--target", TARGET]
        code, _, err, _ = self.run_main(
            argv, snapshot_env="file:/tmp/foo", stdin_text="{}",
        )
        self.assertEqual(mr.EXIT_ERROR, code)
        self.assertIn("MONITOR_ROLLOUT_SNAPSHOT", err)

    def test_snapshot_rejects_non_default_pod_selector(self):
        argv = [
            "--merge-sha", OURS, "--repo", REPO,
            "--pod-selector", "app.kubernetes.io/name={deployment}",
            "--target", TARGET,
        ]
        payload = json.dumps({
            TARGET: {
                "deployment": deployment_obj("example-service", OURS),
                "pods": [pod_simple("p1", OURS, OURS)],
            },
        })
        code, _, err, _ = self.run_main(
            argv, snapshot_env="stdin", stdin_text=payload,
        )
        self.assertEqual(mr.EXIT_ERROR, code)
        self.assertIn("pod-selector", err)

    def test_snapshot_skips_prune_cache(self):
        pruned = []
        orig_prune = mr.prune_cache
        mr.prune_cache = lambda *a, **kw: pruned.append(True)
        try:
            argv = ["--merge-sha", OURS, "--repo", REPO, "--target", TARGET]
            payload = json.dumps({
                TARGET: {
                    "deployment": deployment_obj("example-service", OURS),
                    "pods": [pod_simple("p1", OURS, OURS)],
                },
            })
            code, _, _, _ = self.run_main(
                argv, snapshot_env="stdin", stdin_text=payload,
            )
            self.assertEqual(mr.EXIT_ALL_MET, code)
            self.assertEqual([], pruned)
        finally:
            mr.prune_cache = orig_prune

    def test_snapshot_missing_deployment_key_is_not_spoofed_as_not_found(self):
        argv = ["--merge-sha", OURS, "--repo", REPO, "--target", TARGET]
        payload = json.dumps({TARGET: {"pods": []}})
        code, out, _, _ = self.run_main(
            argv, snapshot_env="stdin", stdin_text=payload,
        )
        self.assertEqual(mr.EXIT_ERROR, code)
        self.assertNotIn("NotFound", out)
        self.assertIn("missing 'deployment' key", out)

    def test_snapshot_rejects_non_object_pod_entries(self):
        argv = ["--merge-sha", OURS, "--repo", REPO, "--target", TARGET]
        payload = json.dumps({
            TARGET: {
                "deployment": deployment_obj("example-service", OURS),
                "pods": [pod_simple("p1", OURS, OURS), None, "junk"],
            },
        })
        code, out, _, _ = self.run_main(
            argv, snapshot_env="stdin", stdin_text=payload,
        )
        self.assertEqual(mr.EXIT_ERROR, code)
        self.assertIn("pod entry must be a JSON object", out)

    def test_snapshot_malformed_pod_nested_shape_exits_2_not_wedged(self):
        argv = ["--merge-sha", OURS, "--repo", REPO, "--target", TARGET]
        for bad_pod in (
            {"spec": "not-a-dict"},
            {"spec": {"containers": ["not-a-dict"]}},
            {"status": {"containerStatuses": [{"state": "not-a-dict"}]}},
        ):
            payload = json.dumps({
                TARGET: {
                    "deployment": deployment_obj("example-service", OURS),
                    "pods": [bad_pod],
                },
            })
            code, _, _, _ = self.run_main(
                argv, snapshot_env="stdin", stdin_text=payload,
            )
            self.assertEqual(mr.EXIT_ERROR, code)

    def test_snapshot_rejects_pr_flag(self):
        argv = ["--pr", "123", "--repo", REPO, "--target", TARGET]
        payload = json.dumps({
            TARGET: {
                "deployment": deployment_obj("example-service", OURS),
                "pods": [pod_simple("p1", OURS, OURS)],
            },
        })
        code, _, err, _ = self.run_main(
            argv, snapshot_env="stdin", stdin_text=payload,
        )
        self.assertEqual(mr.EXIT_ERROR, code)
        self.assertIn("--merge-sha", err)

    def test_snapshot_closed_stdin_exits_2(self):
        argv = ["--merge-sha", OURS, "--repo", REPO, "--target", TARGET]
        orig_stdin = sys.stdin
        orig_env = os.environ.get("MONITOR_ROLLOUT_SNAPSHOT")
        os.environ["MONITOR_ROLLOUT_SNAPSHOT"] = "stdin"
        sys.stdin = None
        err = io.StringIO()
        code = None
        try:
            orig_stderr = sys.stderr
            sys.stderr = err
            try:
                mr.main(argv)
            except SystemExit as e:
                code = e.code
            finally:
                sys.stderr = orig_stderr
        finally:
            sys.stdin = orig_stdin
            if orig_env is None:
                os.environ.pop("MONITOR_ROLLOUT_SNAPSHOT", None)
            else:
                os.environ["MONITOR_ROLLOUT_SNAPSHOT"] = orig_env
        self.assertEqual(mr.EXIT_ERROR, code)
        self.assertIn("stdin", err.getvalue().lower())


if __name__ == "__main__":
    unittest.main(verbosity=2)
