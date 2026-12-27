#!/usr/bin/env python3
"""Hermetic unit tests for pkgs/goose-poll-guard/poll_guard.py."""

from __future__ import annotations

import json
import os
import sqlite3
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))

import poll_guard as pg


def _make_tags_db(path: Path, rows: list[tuple[str, str]]) -> None:
    conn = sqlite3.connect(str(path))
    conn.execute(
        "CREATE TABLE session_tag (session_id TEXT PRIMARY KEY, tag TEXT NOT NULL, created_at INTEGER NOT NULL)"
    )
    for sid, tag in rows:
        conn.execute("INSERT INTO session_tag VALUES (?, ?, 1700000000)", (sid, tag))
    conn.commit()
    conn.close()


def _make_sessions_db(
    path: Path,
    sessions: list[tuple[str, str]],
    tags: list[tuple[str, str, str]] | None = None,
) -> None:
    conn = sqlite3.connect(str(path))
    conn.execute(
        "CREATE TABLE IF NOT EXISTS sessions (id TEXT PRIMARY KEY, name TEXT NOT NULL DEFAULT '')"
    )
    for sid, name in sessions:
        conn.execute("INSERT OR REPLACE INTO sessions (id, name) VALUES (?, ?)", (sid, name))
    if tags is not None:
        conn.execute(
            "CREATE TABLE IF NOT EXISTS session_tags (session_id TEXT NOT NULL, key TEXT NOT NULL, value TEXT NOT NULL, PRIMARY KEY (session_id, key))"
        )
        for sid, k, v in tags:
            conn.execute(
                "INSERT OR REPLACE INTO session_tags (session_id, key, value) VALUES (?, ?, ?)",
                (sid, k, v),
            )
    conn.commit()
    conn.close()


class ClassifierTests(unittest.TestCase):
    def test_bare_long_sleep_60s_and_300s(self):
        for cmd, expected in [("sleep 60", 60.0), ("sleep 240", 240.0), ("sleep 5m", 300.0), ("sleep 1h", 3600.0)]:
            res = pg.classify_command(cmd, allow_tmp_script_read=False)
            self.assertTrue(res.matched, cmd)
            self.assertEqual(res.rule, "long_sleep")
            self.assertEqual(res.sleep_sec, expected)
            self.assertEqual(res.wait_kind, "generic_sleep")
            self.assertIn("agent-wait", res.redirect_message or "")
            self.assertIn("swarm_schedule", res.redirect_message or "")

    def test_chained_sleep_with_gh_pr_infers_pr_poll(self):
        res = pg.classify_command(
            "sleep 240; gh pr view 123 --repo owner/repo --json state",
            allow_tmp_script_read=False,
        )
        self.assertTrue(res.matched)
        self.assertEqual(res.rule, "long_sleep")
        self.assertEqual(res.wait_kind, "pr_poll")
        self.assertIn("--watch", res.redirect_message or "")
        self.assertIn("--until merged", res.redirect_message or "")

    def test_chained_sleep_with_deploy_infers_deploy_poll(self):
        res = pg.classify_command(
            "sleep 180; kubectl rollout status deploy/web -n prod",
            allow_tmp_script_read=False,
        )
        self.assertTrue(res.matched)
        self.assertEqual(res.rule, "long_sleep")
        self.assertEqual(res.wait_kind, "deploy_poll")
        self.assertIn("swarm_schedule", res.redirect_message or "")

    def test_chained_sleep_with_slack_infers_slack_jira_poll(self):
        res = pg.classify_command(
            "sleep 120; curl -s https://slack.com/api/conversations.replies",
            allow_tmp_script_read=False,
        )
        self.assertTrue(res.matched)
        self.assertEqual(res.rule, "long_sleep")
        self.assertEqual(res.wait_kind, "slack_jira_poll")
        self.assertIn("--slack", res.redirect_message or "")
        self.assertIn("--jira", res.redirect_message or "")

    def test_short_standalone_sleeps_exempt(self):
        for cmd in ["sleep 1", "sleep 5", "date && sleep 5 && date", "sleep 30", "sleep 45"]:
            res = pg.classify_command(cmd, allow_tmp_script_read=False)
            self.assertFalse(res.matched, cmd)
            self.assertEqual(res.exempt_reason, "short_sleep", cmd)

    def test_local_readiness_loops_exempt(self):
        legit_loops = [
            'for i in $(seq 1 20); do ss -tlnp | grep -q ":$PORT " && break; sleep 1; done',
            'for i in $(seq 1 60); do st="$(systemctl --user is-active foo.service || true)"; [ "$st" = active ] && break; sleep 2; done',
            'for i in $(seq 1 20); do curl -sS http://localhost:18000/health && break; sleep 3; done',
            'setsid nohup kubectl port-forward deploy/svc 18080:8080 >/dev/null 2>&1 & for i in $(seq 1 20); do ss -tlnp | grep -q :18080 && break; sleep 1; done',
        ]
        for cmd in legit_loops:
            res = pg.classify_command(cmd, allow_tmp_script_read=False)
            self.assertFalse(res.matched, f"should be exempt: {cmd}")
            self.assertEqual(res.exempt_reason, "local_readiness_loop", cmd)

    def test_small_wordlist_retry_loop_exempt(self):
        cmd = 'for i in 1 2 3; do gh pr merge 100 --squash --auto && break; sleep 10; done'
        res = pg.classify_command(cmd, allow_tmp_script_read=False)
        self.assertFalse(res.matched, "3x10s=30s retry loop should not trigger poll_loop")

    def test_external_pr_poll_loop_caught(self):
        cmd = 'for i in $(seq 1 40); do s=$(gh pr view 99 --json state --jq .state); [ "$s" = MERGED ] && break; sleep 30; done'
        res = pg.classify_command(cmd, allow_tmp_script_read=False)
        self.assertTrue(res.matched)
        self.assertEqual(res.rule, "poll_loop")
        self.assertEqual(res.wait_kind, "pr_poll")
        self.assertEqual(res.loop_budget_sec, 1200.0)

    def test_generic_long_budget_loop_caught(self):
        cmd = "for i in $(seq 1 40); do grep -q '^exit=' /tmp/switch.log && break; sleep 10; done"
        res = pg.classify_command(cmd, allow_tmp_script_read=False)
        self.assertTrue(res.matched)
        self.assertEqual(res.rule, "poll_loop")
        self.assertEqual(res.loop_budget_sec, 400.0)

    def test_unbounded_while_poll_loop_caught(self):
        cmd = "while true; do gh pr checks 42 && break; sleep 15; done"
        res = pg.classify_command(cmd, allow_tmp_script_read=False)
        self.assertTrue(res.matched)
        self.assertEqual(res.rule, "poll_loop")
        self.assertEqual(res.wait_kind, "pr_poll")

    def test_unified_external_poll_targets(self):
        # az pipelines runs show (pr_poll)
        cmd_az = "for i in $(seq 1 15); do az pipelines runs show --id 123; sleep 10; done"
        res_az = pg.classify_command(cmd_az, allow_tmp_script_read=False)
        self.assertTrue(res_az.matched, f"should catch az pipelines poll loop: {cmd_az}")
        self.assertEqual(res_az.rule, "poll_loop")
        self.assertEqual(res_az.wait_kind, "pr_poll")
        self.assertEqual(res_az.loop_budget_sec, 150.0)

        # kubectl-ate get actor (deploy_poll)
        cmd_ate_get = "for i in $(seq 1 15); do kubectl-ate get actor test-actor; sleep 10; done"
        res_ate_get = pg.classify_command(cmd_ate_get, allow_tmp_script_read=False)
        self.assertTrue(res_ate_get.matched, f"should catch kubectl-ate get poll loop: {cmd_ate_get}")
        self.assertEqual(res_ate_get.rule, "poll_loop")
        self.assertEqual(res_ate_get.wait_kind, "deploy_poll")
        self.assertEqual(res_ate_get.loop_budget_sec, 150.0)

        # kubectl-ate logs actor (deploy_poll)
        cmd_ate_logs = "for i in $(seq 1 15); do kubectl-ate logs actor test-actor; sleep 10; done"
        res_ate_logs = pg.classify_command(cmd_ate_logs, allow_tmp_script_read=False)
        self.assertTrue(res_ate_logs.matched, f"should catch kubectl-ate logs poll loop: {cmd_ate_logs}")
        self.assertEqual(res_ate_logs.rule, "poll_loop")
        self.assertEqual(res_ate_logs.wait_kind, "deploy_poll")

        # lgtm-mono status (deploy_poll)
        cmd_lgtm = "for i in $(seq 1 15); do lgtm-mono status; sleep 10; done"
        res_lgtm = pg.classify_command(cmd_lgtm, allow_tmp_script_read=False)
        self.assertTrue(res_lgtm.matched, f"should catch lgtm-mono status poll loop: {cmd_lgtm}")
        self.assertEqual(res_lgtm.rule, "poll_loop")
        self.assertEqual(res_lgtm.wait_kind, "deploy_poll")
        self.assertEqual(res_lgtm.loop_budget_sec, 150.0)

        # Cluster actor drain loop (deploy_poll)
        cmd_drain = "for i in $(seq 1 18); do kubectl-ate get actor test-actor; sleep 20; done"
        res_drain = pg.classify_command(cmd_drain, allow_tmp_script_read=False)
        self.assertTrue(res_drain.matched)
        self.assertEqual(res_drain.rule, "poll_loop")
        self.assertEqual(res_drain.wait_kind, "deploy_poll")

        # Verify pattern compilation and matching directly
        self.assertTrue(bool(pg._PR_TARGET_RE.search("az pipelines runs show --id 123")))
        self.assertTrue(bool(pg._DEPLOY_TARGET_RE.search("kubectl-ate get actor test-actor")))
        self.assertTrue(bool(pg._DEPLOY_TARGET_RE.search("kubectl-ate logs actor test-actor")))
        self.assertTrue(bool(pg._DEPLOY_TARGET_RE.search("lgtm-mono status")))

        self.assertTrue(bool(pg._EXTERNAL_POLL_TARGET_RE.search("az pipelines runs show --id 123")))
        self.assertTrue(bool(pg._EXTERNAL_POLL_TARGET_RE.search("kubectl-ate get actor test-actor")))
        self.assertTrue(bool(pg._EXTERNAL_POLL_TARGET_RE.search("kubectl-ate logs actor test-actor")))
        self.assertTrue(bool(pg._EXTERNAL_POLL_TARGET_RE.search("lgtm-mono status")))

    def test_live_test_harness_exemptions(self):
        # 1. Inline kubectl-ate create actor with 90x5s = 450s loop
        cmd_ate_90 = (
            'kubectl-ate create actor "$A" --spec /tmp/spec.json; '
            'for i in $(seq 1 90); do kubectl-ate logs actor "$A"; sleep 5; done'
        )
        res_ate_90 = pg.classify_command(cmd_ate_90, allow_tmp_script_read=False)
        self.assertFalse(res_ate_90.matched, f"should be exempt: {cmd_ate_90}")
        self.assertEqual(res_ate_90.exempt_reason, "live_test_harness")

        # 2. Inline kubectl-ate create actor with 60x5s = 300s loop
        cmd_ate_60 = (
            'kubectl-ate -a default create actor "$A"; '
            'for i in $(seq 1 60); do kubectl-ate logs actor "$A"; sleep 5; done'
        )
        res_ate_60 = pg.classify_command(cmd_ate_60, allow_tmp_script_read=False)
        self.assertFalse(res_ate_60.matched, f"should be exempt: {cmd_ate_60}")
        self.assertEqual(res_ate_60.exempt_reason, "live_test_harness")

        # 3. Invoked /tmp/*.sh with kubectl-ate create actor + loop
        with tempfile.NamedTemporaryFile("w", dir="/tmp", suffix=".sh", delete=False) as f:
            f.write(
                '#!/usr/bin/env bash\n'
                'kubectl-ate create actor "$A"\n'
                'for i in $(seq 1 60); do kubectl-ate logs actor "$A"; sleep 5; done\n'
            )
            script_path = f.name
        try:
            res_script = pg.classify_command(f"bash {script_path}", allow_tmp_script_read=True)
            self.assertFalse(res_script.matched, "invoked script with self-contained actor creation should be exempt")
            self.assertEqual(res_script.exempt_reason, "live_test_harness")
        finally:
            os.unlink(script_path)

        # 4. kubectl create job
        cmd_k8s_job = (
            'kubectl create job test-job --image=busybox; '
            'for i in $(seq 1 60); do kubectl get job test-job; sleep 5; done'
        )
        res_k8s_job = pg.classify_command(cmd_k8s_job, allow_tmp_script_read=False)
        self.assertFalse(res_k8s_job.matched, f"should be exempt: {cmd_k8s_job}")
        self.assertEqual(res_k8s_job.exempt_reason, "live_test_harness")

        # 5. kubectl run
        cmd_k8s_run = (
            'kubectl -n test run test-pod --image=nginx; '
            'for i in $(seq 1 60); do kubectl get pod test-pod; sleep 5; done'
        )
        res_k8s_run = pg.classify_command(cmd_k8s_run, allow_tmp_script_read=False)
        self.assertFalse(res_k8s_run.matched, f"should be exempt: {cmd_k8s_run}")
        self.assertEqual(res_k8s_run.exempt_reason, "live_test_harness")

        # 6. docker run
        cmd_docker = (
            'docker run -d --name test-box alpine sleep 100; '
            'for i in $(seq 1 60); do docker logs test-box; sleep 5; done'
        )
        res_docker = pg.classify_command(cmd_docker, allow_tmp_script_read=False)
        self.assertFalse(res_docker.matched, f"should be exempt: {cmd_docker}")
        self.assertEqual(res_docker.exempt_reason, "live_test_harness")

        # 7. Unpacked bash -c with creation in outer prefix
        cmd_bash_c = (
            'kubectl-ate create actor "$A"; '
            'bash -c \'for i in $(seq 1 60); do kubectl-ate logs actor "$A"; sleep 5; done\''
        )
        res_bash_c = pg.classify_command(cmd_bash_c, allow_tmp_script_read=False)
        self.assertFalse(res_bash_c.matched, f"should be exempt: {cmd_bash_c}")
        self.assertEqual(res_bash_c.exempt_reason, "live_test_harness")

        # 8. #21/#22 style: kubectl-ate create actor "${A}" with 90x5s loop
        cmd_ate_braces = (
            'kubectl-ate create actor "${A}" --spec /tmp/spec.json; '
            'for i in $(seq 1 90); do kubectl-ate logs actor "${A}"; sleep 5; done'
        )
        res_ate_braces = pg.classify_command(cmd_ate_braces, allow_tmp_script_read=False)
        self.assertFalse(res_ate_braces.matched, f"should be exempt: {cmd_ate_braces}")
        self.assertEqual(res_ate_braces.exempt_reason, "live_test_harness")

        # 9. kubectl create job my-job with logs job/my-job
        cmd_k8s_my_job = (
            'kubectl create job my-job --image=alpine; '
            'for i in $(seq 1 60); do kubectl logs job/my-job && break; sleep 5; done'
        )
        res_k8s_my_job = pg.classify_command(cmd_k8s_my_job, allow_tmp_script_read=False)
        self.assertFalse(res_k8s_my_job.matched, f"should be exempt: {cmd_k8s_my_job}")
        self.assertEqual(res_k8s_my_job.exempt_reason, "live_test_harness")

        # 10. docker run -d --name my-box img
        cmd_docker_my_box = (
            'docker run -d --name my-box img; '
            'for i in $(seq 1 60); do docker logs my-box && break; sleep 5; done'
        )
        res_docker_my_box = pg.classify_command(cmd_docker_my_box, allow_tmp_script_read=False)
        self.assertFalse(res_docker_my_box.matched, f"should be exempt: {cmd_docker_my_box}")
        self.assertEqual(res_docker_my_box.exempt_reason, "live_test_harness")

        # 11. CID=$(docker run ...) captured container ID checked via docker logs $CID
        cmd_docker_cid = (
            'CID=$(docker run -d img); '
            'for i in $(seq 1 60); do docker logs "$CID" | grep -q READY && break; sleep 5; done'
        )
        res_docker_cid = pg.classify_command(cmd_docker_cid, allow_tmp_script_read=False)
        self.assertFalse(res_docker_cid.matched, f"should be exempt: {cmd_docker_cid}")
        self.assertEqual(res_docker_cid.exempt_reason, "live_test_harness")

        # 12. A=$(kubectl-ate create actor ...) captured actor checked via kubectl-ate logs "$A"
        cmd_ate_capture = (
            'A=$(kubectl-ate create actor -a ns --template=t); '
            'for i in $(seq 1 60); do kubectl-ate logs actor "$A" | grep -q DONE && break; sleep 5; done'
        )
        res_ate_capture = pg.classify_command(cmd_ate_capture, allow_tmp_script_read=False)
        self.assertFalse(res_ate_capture.matched, f"should be exempt: {cmd_ate_capture}")
        self.assertEqual(res_ate_capture.exempt_reason, "live_test_harness")

    def test_live_test_harness_negative_and_anti_bypass(self):
        # 1. trap cleanup EXIT alone does NOT exempt
        cmd_trap = 'trap cleanup EXIT; for i in $(seq 1 40); do gh pr view 1; sleep 30; done'
        res_trap = pg.classify_command(cmd_trap, allow_tmp_script_read=False)
        self.assertTrue(res_trap.matched, "trap cleanup EXIT alone must NOT exempt")

        # 2. trap : EXIT alone does NOT exempt
        cmd_trap_colon = 'trap : EXIT; for i in $(seq 1 90); do kubectl-ate logs actor foo; sleep 5; done'
        res_trap_colon = pg.classify_command(cmd_trap_colon, allow_tmp_script_read=False)
        self.assertTrue(res_trap_colon.matched, "trap : EXIT alone must NOT exempt")

        # 3. create actor + gh pr view (PR target never exempt)
        cmd_pr = (
            'kubectl-ate create actor "$A"; '
            'for i in $(seq 1 90); do gh pr view 1; sleep 5; done'
        )
        res_pr = pg.classify_command(cmd_pr, allow_tmp_script_read=False)
        self.assertTrue(res_pr.matched, "PR targets must never be exempt even with actor creation")
        self.assertEqual(res_pr.wait_kind, "pr_poll")

        # 4. create actor + sleep 15 (> 5s per iter)
        cmd_sleep15 = (
            'kubectl-ate create actor "$A"; '
            'for i in $(seq 1 40); do kubectl-ate logs actor "$A"; sleep 15; done'
        )
        res_sleep15 = pg.classify_command(cmd_sleep15, allow_tmp_script_read=False)
        self.assertTrue(res_sleep15.matched, "sleep 15s per iter must NOT be exempt (>5s)")

        # 5. create actor + budget 600s (> 480s max budget)
        cmd_budget600 = (
            'kubectl-ate create actor "$A"; '
            'for i in $(seq 1 120); do kubectl-ate logs actor "$A"; sleep 5; done'
        )
        res_budget600 = pg.classify_command(cmd_budget600, allow_tmp_script_read=False)
        self.assertTrue(res_budget600.matched, "budget 600s must NOT be exempt (>480s)")

        # 6. create actor in a comment
        cmd_comment = (
            '# kubectl-ate create actor "$A"\n'
            'for i in $(seq 1 90); do kubectl-ate logs actor "$A"; sleep 5; done'
        )
        res_comment = pg.classify_command(cmd_comment, allow_tmp_script_read=False)
        self.assertTrue(res_comment.matched, "creation in comment must NOT exempt")

        # 7. create actor in a quoted string
        cmd_quoted = (
            'echo "kubectl-ate create actor $A"; '
            'for i in $(seq 1 90); do kubectl-ate logs actor "$A"; sleep 5; done'
        )
        res_quoted = pg.classify_command(cmd_quoted, allow_tmp_script_read=False)
        self.assertTrue(res_quoted.matched, "creation in quoted string must NOT exempt")

        # 8. create actor placed AFTER the loop
        cmd_after = (
            'for i in $(seq 1 90); do kubectl-ate logs actor "$A"; sleep 5; done; '
            'kubectl-ate create actor "$A"'
        )
        res_after = pg.classify_command(cmd_after, allow_tmp_script_read=False)
        self.assertTrue(res_after.matched, "creation after loop must NOT exempt")

        # 9. Generic loop without creation (budget 600s)
        cmd_systemctl = 'for i in $(seq 1 120); do systemctl is-active foo; sleep 5; done'
        res_systemctl = pg.classify_command(cmd_systemctl, allow_tmp_script_read=False)
        self.assertTrue(res_systemctl.matched, "budget 600s without creation must NOT be exempt")

        # 10. false && prefix guard bypass attempt
        cmd_false_guard = (
            'false && docker run alpine; '
            'for i in $(seq 1 90); do kubectl rollout status deploy/api -n prod && break; sleep 5; done'
        )
        res_false_guard = pg.classify_command(cmd_false_guard, allow_tmp_script_read=False)
        self.assertTrue(res_false_guard.matched, "false && prefix guard bypass must be caught")

        # 11. echo $(...) subshell bypass attempt
        cmd_echo_sub = (
            'echo $(docker run alpine); '
            'for i in $(seq 1 90); do kubectl rollout status deploy/api -n prod && break; sleep 5; done'
        )
        res_echo_sub = pg.classify_command(cmd_echo_sub, allow_tmp_script_read=False)
        self.assertTrue(res_echo_sub.matched, "echo $(...) subshell bypass must be caught")

        # 12. docker run before disallowed rollout/sync loop (argocd)
        cmd_docker_argocd = (
            'docker run -d nginx; '
            'for i in $(seq 1 90); do argocd app get myapp && break; sleep 5; done'
        )
        res_docker_argocd = pg.classify_command(cmd_docker_argocd, allow_tmp_script_read=False)
        self.assertTrue(res_docker_argocd.matched, "docker run before argocd loop must be caught")

        # 13. kubectl run before disallowed deploy loop (lgtm-mono status)
        cmd_k8s_lgtm = (
            'kubectl run dbg --image=alpine -- sleep 10; '
            'for i in $(seq 1 90); do lgtm-mono status && break; sleep 5; done'
        )
        res_k8s_lgtm = pg.classify_command(cmd_k8s_lgtm, allow_tmp_script_read=False)
        self.assertTrue(res_k8s_lgtm.matched, "kubectl run before lgtm-mono status must be caught")

        # 14. kubectl-ate with mismatched target in loop ($A vs $OTHER)
        cmd_ate_mismatch = (
            'kubectl-ate create actor "$A"; '
            'for i in $(seq 1 90); do kubectl-ate logs actor "$OTHER" && break; sleep 5; done'
        )
        res_ate_mismatch = pg.classify_command(cmd_ate_mismatch, allow_tmp_script_read=False)
        self.assertTrue(res_ate_mismatch.matched, "mismatched target in loop must be caught")

        # 15. Unnamed docker run must NOT exempt arbitrary external curl loops
        cmd_unnamed_docker_curl = (
            'docker run -d alpine true; '
            'for i in $(seq 1 90); do curl -s https://ci.example.com/status && break; sleep 5; done'
        )
        res_unnamed = pg.classify_command(cmd_unnamed_docker_curl, allow_tmp_script_read=False)
        self.assertTrue(res_unnamed.matched, "unnamed docker run must NOT exempt external curl loop")

        # 16. kubectl run -n prod x must extract 'x' (not 'prod') so polling deploy/api -n prod is NOT exempt
        cmd_k8s_ns_flag = (
            'kubectl run -n prod x --image=alpine; '
            'for i in $(seq 1 90); do kubectl get deploy api -n prod && break; sleep 5; done'
        )
        res_ns_flag = pg.classify_command(cmd_k8s_ns_flag, allow_tmp_script_read=False)
        self.assertTrue(res_ns_flag.matched, "namespace flag value must not be treated as created target name")

        # 17. Comment mentioning target name inside loop must NOT satisfy linkage
        cmd_comment_link = (
            'kubectl-ate create actor my-actor; '
            'for i in $(seq 1 90); do kubectl-ate logs actor other-actor # my-actor\n sleep 5; done'
        )
        res_comment_link = pg.classify_command(cmd_comment_link, allow_tmp_script_read=False)
        self.assertTrue(res_comment_link.matched, "target name only in loop comment must NOT satisfy linkage")

    def test_container_entrypoint_sleep_exempt(self):
        for cmd in [
            "kubectl run dbg --restart=Never --image=curlimages/curl --command -- sleep 14400",
            "docker run -d alpine sleep 3600",
        ]:
            res = pg.classify_command(cmd, allow_tmp_script_read=False)
            self.assertFalse(res.matched, cmd)
            self.assertEqual(res.exempt_reason, "container_entrypoint", cmd)

    def test_detached_systemd_run_exempt(self):
        cmd = "systemd-run --user --unit=bg-job --no-block --collect bash -c 'sleep 120; echo done'"
        res = pg.classify_command(cmd, allow_tmp_script_read=False)
        self.assertFalse(res.matched)
        self.assertEqual(res.exempt_reason, "detached_systemd_run")

    def test_quoted_prose_and_comments_exempt(self):
        prose_cmds = [
            'git commit -m "Avoid sleep 300 polling loops"',
            'bd note proj-1 "previously ran sleep 600 and gh pr view"',
            'rg "sleep 60" docs/',
            'echo "do not run sleep 120"',
            "# sleep 300 in a comment only\necho ok",
            'printf "%s\\n" "wait for review" && sleep 15',
        ]
        for cmd in prose_cmds:
            res = pg.classify_command(cmd, allow_tmp_script_read=False)
            self.assertFalse(res.matched, f"prose falsely matched: {cmd}")

    def test_non_executed_heredoc_exempt(self):
        cmd = "cat > /tmp/doc.md <<'EOF'\nfor i in $(seq 1 40); do gh pr view 1; sleep 60; done\nEOF\nwc -l /tmp/doc.md"
        res = pg.classify_command(cmd, allow_tmp_script_read=False)
        self.assertFalse(res.matched)
        self.assertEqual(res.exempt_reason, "non_exec_heredoc")

    def test_heredoc_with_syntax_check_only_exempt(self):
        cmd = "cat > /tmp/check.sh <<'EOF'\nfor i in $(seq 1 40); do sleep 60; done\nEOF\nbash -n /tmp/check.sh"
        res = pg.classify_command(cmd, allow_tmp_script_read=False)
        self.assertFalse(res.matched)

    def test_executed_heredoc_wait_script_caught(self):
        cmd = (
            "cat > /tmp/wait99.sh <<'EOF'\n"
            "for i in $(seq 1 40); do\n"
            "  s=$(gh pr view 99 --json state --jq .state)\n"
            "  [ \"$s\" = MERGED ] && exit 0\n"
            "  sleep 60\n"
            "done\n"
            "EOF\n"
            "chmod +x /tmp/wait99.sh; timeout 2500 bash /tmp/wait99.sh"
        )
        res = pg.classify_command(cmd, allow_tmp_script_read=False)
        self.assertTrue(res.matched)
        self.assertEqual(res.rule, "poll_loop")
        self.assertEqual(res.wait_kind, "pr_poll")
        self.assertEqual(res.source, "exec_heredoc")

    def test_direct_bash_heredoc_caught(self):
        cmd = "bash <<'EOF'\nsleep 180\ngh pr checks 5\nEOF"
        res = pg.classify_command(cmd, allow_tmp_script_read=False)
        self.assertTrue(res.matched)
        self.assertEqual(res.rule, "long_sleep")
        self.assertEqual(res.source, "exec_heredoc")

    def test_bash_dash_c_long_sleep_caught(self):
        cmd = "bash -c 'sleep 120 && gh pr view 7'"
        res = pg.classify_command(cmd, allow_tmp_script_read=False)
        self.assertTrue(res.matched)
        self.assertEqual(res.rule, "long_sleep")

    def test_invoked_tmp_script_read_from_disk(self):
        with tempfile.NamedTemporaryFile("w", dir="/tmp", suffix=".sh", delete=False) as f:
            f.write("#!/usr/bin/env bash\nfor i in $(seq 1 30); do gh pr view 1; sleep 60; done\n")
            script_path = f.name
        try:
            res = pg.classify_command(f"timeout 2000 bash {script_path}", allow_tmp_script_read=True)
            self.assertTrue(res.matched)
            self.assertEqual(res.rule, "poll_loop")
            self.assertEqual(res.source, "tmp_script")

            # Also catches sed-copy-then-run of template script
            res2 = pg.classify_command(
                f"sed 's/1/2/g' {script_path} > /tmp/nonexistent-copy-test.sh; timeout 2000 bash /tmp/nonexistent-copy-test.sh",
                allow_tmp_script_read=True,
            )
            self.assertTrue(res2.matched)
            self.assertEqual(res2.rule, "poll_loop")
            self.assertEqual(res2.source, "tmp_script")
        finally:
            os.unlink(script_path)

    def test_invoked_tmp_script_quote_masking_and_segment_filtering(self):
        # Benign script: runs quick cleanup, no sleep/loops
        with tempfile.NamedTemporaryFile("w", dir="/tmp", suffix=".sh", delete=False) as f:
            f.write("#!/usr/bin/env bash\necho cleanup done\n")
            cleanup_path = f.name
        # Polling script: contains poll loop
        with tempfile.NamedTemporaryFile("w", dir="/tmp", suffix=".sh", delete=False) as f:
            f.write("#!/usr/bin/env bash\nfor i in $(seq 1 30); do gh pr view 1; sleep 60; done\n")
            poll_path = f.name
        try:
            # 1. Quoted /tmp/*.sh mention in bd note or echo alongside invoked cleanup script (FP #2)
            for prose_cmd in [
                f'{cleanup_path} pre1; bd note proj-1 "Verify scripts: {poll_path} <tmpl> <suffix>"',
                f'{cleanup_path}; echo "Will run {poll_path} later"',
            ]:
                res = pg.classify_command(prose_cmd, allow_tmp_script_read=True)
                self.assertFalse(res.matched, f"Quoted prose should not trigger inspection: {prose_cmd}")

            # 2. Unquoted /tmp/*.sh in unrelated segment (rm/ls) alongside invoked cleanup script
            for unrelated_cmd in [
                f"{cleanup_path}; rm {poll_path}",
                f"{cleanup_path}; ls -l {poll_path}",
            ]:
                res = pg.classify_command(unrelated_cmd, allow_tmp_script_read=True)
                self.assertFalse(res.matched, f"Unrelated non-invoking command should not read script: {unrelated_cmd}")

            # 3. Comment alongside invoked cleanup script
            comment_cmd = f"{cleanup_path}\n# {poll_path}"
            res = pg.classify_command(comment_cmd, allow_tmp_script_read=True)
            self.assertFalse(res.matched, "Comment mention should not trigger script inspection")

            # 4. bash -n / -o noexec syntax check does not read script
            for check_cmd in [
                f"bash -n {poll_path}",
                f"bash -en {poll_path}",
                f"bash -o noexec {poll_path}",
                f"{cleanup_path}; bash -n {poll_path}",
            ]:
                res = pg.classify_command(check_cmd, allow_tmp_script_read=True)
                self.assertFalse(res.matched, f"Syntax check should not read script: {check_cmd}")

            # 5. Direct invocation, shell invocation, and cp/sed-then-invoke ARE caught
            for caught_cmd in [
                f"{poll_path}",
                f"timeout 420 {poll_path}",
                f"env FOO=1 {poll_path}",
                f"bash {poll_path}",
                f"sh {poll_path}",
                f"source {poll_path}",
                f". {poll_path}",
                f"cp {poll_path} /tmp/nonexistent-cp-test.sh && /tmp/nonexistent-cp-test.sh",
                f"sed 's/1/2/g' {poll_path} > /tmp/nonexistent-sed-test.sh; bash /tmp/nonexistent-sed-test.sh",
                f"bash -o pipefail {poll_path}",
                f"bash -euo pipefail {poll_path}",
                f"bash +e {poll_path}",
                f"bash +n {poll_path}",
                f"bash +o noexec {poll_path}",
                f"bash --norc {poll_path}",
                f"bash --login {poll_path}",
                f"bash --noprofile --norc {poll_path}",
                f"stdbuf -oL {poll_path}",
                f"stdbuf -o L bash {poll_path}",
            ]:
                res = pg.classify_command(caught_cmd, allow_tmp_script_read=True)
                self.assertTrue(res.matched, f"Invocation should be caught: {caught_cmd}")
                self.assertEqual(res.source, "tmp_script")

            # 6. systemd-run --no-block
            # Invocation inside detached systemd-run is skipped
            for detached_cmd in [
                f"systemd-run --user --unit=bg-job --no-block --collect bash {poll_path}",
                f"systemd-run --user --unit=bg-job --no-block --collect {poll_path}",
            ]:
                res = pg.classify_command(detached_cmd, allow_tmp_script_read=True)
                self.assertFalse(res.matched, f"Detached systemd-run invocation should be skipped: {detached_cmd}")

            # Invocation outside detached systemd-run segment IS caught
            for mixed_cmd in [
                f"systemd-run --user --unit=bg-job --no-block --collect echo hi; bash {poll_path}",
                f"systemd-run --user --unit=bg-job --no-block --collect echo hi; {poll_path}",
            ]:
                res = pg.classify_command(mixed_cmd, allow_tmp_script_read=True)
                self.assertTrue(res.matched, f"Invocation outside detached systemd-run should be caught: {mixed_cmd}")
                self.assertEqual(res.source, "tmp_script")
        finally:
            os.unlink(cleanup_path)
            os.unlink(poll_path)

    def test_sleep_streak_triggers_on_third_call_or_90s_pair(self):
        # Single 30s -> exempt
        r1 = pg.classify_command("sleep 30", allow_tmp_script_read=False, now_s=1000.0, streak_history=[])
        self.assertFalse(r1.matched)
        # Second 30s (total 60s < 90s) -> exempt
        r2 = pg.classify_command("sleep 30", allow_tmp_script_read=False, now_s=1040.0, streak_history=[(1000.0, 30.0)])
        self.assertFalse(r2.matched)
        # Third 30s within 5m -> streak!
        r3 = pg.classify_command(
            "sleep 30",
            allow_tmp_script_read=False,
            now_s=1080.0,
            streak_history=[(1000.0, 30.0), (1040.0, 30.0)],
            recent_context="gh pr checks 42",
        )
        self.assertTrue(r3.matched)
        self.assertEqual(r3.rule, "sleep_streak")
        self.assertEqual(r3.wait_kind, "pr_poll")

        # Two 45s calls (total 90s >= 90s) -> streak on second!
        r_pair = pg.classify_command("sleep 45", allow_tmp_script_read=False, now_s=1060.0, streak_history=[(1000.0, 45.0)])
        self.assertTrue(r_pair.matched)
        self.assertEqual(r_pair.rule, "sleep_streak")

        # Expired history (>5m ago) does not trigger
        r_old = pg.classify_command(
            "sleep 30",
            allow_tmp_script_read=False,
            now_s=2000.0,
            streak_history=[(1000.0, 30.0), (1040.0, 30.0)],
        )
        self.assertFalse(r_old.matched)

    def test_streak_window_300s_fp47(self):
        # Two prior sleeps at t=1000 (15s) and t=1360 (15s) + third sleep at t=1480 (30s):
        # 6m gap between t=1000 and t=1360, then 2m gap between t=1360 and t=1480 (FP #47).
        # Under 300s window (cutoff = 1480 - 300 = 1180), t=1000 is expired, leaving only
        # 1 prior sleep (15s) + current sleep (30s) = 2 sleeps, 45s total -> does NOT trigger.
        r_fp47 = pg.classify_command(
            "sleep 30",
            allow_tmp_script_read=False,
            now_s=1480.0,
            streak_history=[(1000.0, 15.0), (1360.0, 15.0)],
            recent_context="gh pr checks 42",
        )
        self.assertFalse(r_fp47.matched, "FP #47 timestamps must not trigger sleep_streak under 300s window")

        # Three sleeps within 300s (e.g. t=1000, 1060, 1120) STILL trigger sleep_streak
        r_streak = pg.classify_command(
            "sleep 30",
            allow_tmp_script_read=False,
            now_s=1120.0,
            streak_history=[(1000.0, 30.0), (1060.0, 30.0)],
            recent_context="gh pr checks 42",
        )
        self.assertTrue(r_streak.matched)
        self.assertEqual(r_streak.rule, "sleep_streak")
        self.assertEqual(r_streak.wait_kind, "pr_poll")

    def test_deprecated_monitor_pr_caught(self):
        res = pg.classify_command(
            "python3 ~/.agents/skills/shepherding-pull-requests/monitor-pr.py 123",
            allow_tmp_script_read=False,
        )
        self.assertTrue(res.matched)
        self.assertEqual(res.rule, "deprecated_monitor")
        self.assertEqual(res.wait_kind, "pr_poll")

    def test_blocking_gh_watch_caught_and_prose_exempt(self):
        for cmd in [
            "gh pr checks 42 --watch",
            "gh pr checks 42 -R owner/repo -w",
            "gh run watch 99999 --exit-status",
        ]:
            res = pg.classify_command(cmd, allow_tmp_script_read=False)
            self.assertTrue(res.matched, cmd)
            self.assertEqual(res.rule, "blocking_watch", cmd)
            self.assertEqual(res.wait_kind, "pr_poll", cmd)

        for prose in [
            'git commit -m "ban gh pr checks --watch and gh run watch"',
            'rg -n "monitor-pr.py" docs/',
            "gh pr checks 42 --repo owner/repo",
        ]:
            res = pg.classify_command(prose, allow_tmp_script_read=False)
            self.assertFalse(res.matched, f"should not match: {prose}")

    def test_quoted_loops_and_quoted_bash_in_heredoc_header_exempt(self):
        cmds = [
            'git commit -m "fix: replace while true; do sleep 60; done loops"',
            'bd note proj-1 "previously ran for i in $(seq 1 40); do gh pr checks 1; sleep 30; done"',
            'gh pr comment 1 --body "Stop doing until ok; do sleep 20; done"',
            "gh pr create --title 'catch bash sleep loops' --body-file - <<'EOF'\nfor i in $(seq 1 40); do gh pr view 1; sleep 60; done\nEOF",
            "bd create --title 'fix sh wrapper' --body - <<'EOF'\nsleep 300\nEOF",
        ]
        for cmd in cmds:
            res = pg.classify_command(cmd, allow_tmp_script_read=False)
            self.assertFalse(res.matched, f"quoted prose/heredoc falsely matched: {cmd}")

    def test_large_unclosed_for_input_stays_linear(self):
        # Regression: quadratic regex on 20KB unclosed `for` words previously took >10s.
        import time as _time
        crafted = "for " * 4000 + "echo ok"
        t0 = _time.monotonic()
        res = pg.classify_command(crafted, allow_tmp_script_read=False)
        elapsed = _time.monotonic() - t0
        self.assertFalse(res.matched)
        self.assertLess(elapsed, 0.5, f"loop scanner took {elapsed:.2f}s (expected linear)")

    def test_infer_wait_kind_prioritizes_current_command_over_recent_context(self):
        self.assertEqual(
            pg.infer_wait_kind("kubectl rollout status deploy/web", recent_context="gh pr checks 42"),
            "deploy_poll",
        )
        self.assertEqual(
            pg.infer_wait_kind("curl -s https://slack.com/api/conversations.history", recent_context="gh pr checks 42"),
            "slack_jira_poll",
        )
        self.assertEqual(
            pg.infer_wait_kind("gh pr view 123", recent_context="kubectl rollout status deploy/web"),
            "pr_poll",
        )

    def test_infer_wait_kind_falls_back_to_recent_context_for_generic_command(self):
        self.assertEqual(pg.infer_wait_kind("sleep 120", recent_context="gh pr checks 42"), "pr_poll")
        self.assertEqual(
            pg.infer_wait_kind("sleep 120", recent_context="kubectl rollout status deploy/web"),
            "deploy_poll",
        )
        self.assertEqual(
            pg.infer_wait_kind("sleep 120", recent_context="curl -s https://slack.com/api/conversations.history"),
            "slack_jira_poll",
        )
        self.assertEqual(pg.infer_wait_kind("sleep 120", recent_context="cat /tmp/bench.log"), "generic_sleep")
        self.assertEqual(pg.infer_wait_kind("sleep 120", recent_context=""), "generic_sleep")

    def test_no_jira_does_not_match_slack_jira_poll(self):
        self.assertEqual(pg.infer_wait_kind('gh pr create --title "[NO-JIRA] foo"'), "pr_poll")
        self.assertEqual(pg.infer_wait_kind('echo "[NO-JIRA] local build"'), "generic_sleep")
        self.assertEqual(pg.infer_wait_kind('git commit -m "fix(NO-JIRA): something"'), "generic_sleep")
        self.assertEqual(pg.infer_wait_kind("jira issue view PROJ-123"), "slack_jira_poll")
        self.assertEqual(pg.infer_wait_kind("atlassian-cli get issue"), "slack_jira_poll")

        res_generic = pg.classify_command('sleep 120; echo "[NO-JIRA] done"', allow_tmp_script_read=False)
        self.assertEqual(res_generic.wait_kind, "generic_sleep")

        res_pr = pg.classify_command('sleep 120; gh pr view 123 --title "[NO-JIRA] foo"', allow_tmp_script_read=False)
        self.assertEqual(res_pr.wait_kind, "pr_poll")

    def test_blocking_watch_redirect_message_content(self):
        res = pg.classify_command("gh pr checks 42 --watch", allow_tmp_script_read=False)
        self.assertTrue(res.matched)
        self.assertEqual(res.rule, "blocking_watch")
        self.assertIn("do not block your turn with gh pr checks --watch / gh run watch", res.redirect_message or "")
        self.assertIn("agent-wait", res.redirect_message or "")
        self.assertIn("agent-wait add --run", res.redirect_message or "")

    def test_redirect_message_sharpening(self):
        # pr_poll redirects workflow runs to agent-wait add --run with stale-checkout fallback
        res_pr = pg.classify_command("sleep 120; gh pr view 42", allow_tmp_script_read=False)
        self.assertIn("For a GitHub Actions workflow run", res_pr.redirect_message or "")
        self.assertIn(
            "agent-wait add --run <owner>/<repo>#<run_id> --deadline +3h --deadline-wakes --note '<conditional next step>'",
            res_pr.redirect_message or "",
        )
        self.assertIn("unrecognized arguments: --run", res_pr.redirect_message or "")
        self.assertIn("agent-wait add --at <RFC3339>", res_pr.redirect_message or "")
        self.assertIn("git pull --ff-only", res_pr.redirect_message or "")
        self.assertNotIn("swarm_schedule(after: '10m', ref: '<bead/run>'", res_pr.redirect_message or "")

        # generic_sleep uses 10m and mentions readiness loops (no live test harness advertisement)
        res_generic = pg.classify_command("sleep 300", allow_tmp_script_read=False)
        self.assertIn("swarm_schedule(after: '10m'", res_generic.redirect_message or "")
        self.assertNotIn("after: '5m'", res_generic.redirect_message or "")
        self.assertIn("Bounded local readiness loops (<=5s/iter, <=3m checking ss/localhost/systemctl) remain allowed.", res_generic.redirect_message or "")
        self.assertNotIn("<=5s/iter, <=8m", res_generic.redirect_message or "")

    def test_heredoc_and_tmp_script_priority_over_outer_and_context(self):
        # Heredoc body takes priority over outer and recent_context
        cmd = "kubectl rollout status deploy/web && bash <<'EOF'\nsleep 120\nEOF"
        res = pg.classify_command(cmd, allow_tmp_script_read=False, recent_context="gh pr checks 42")
        self.assertTrue(res.matched)
        self.assertEqual(res.wait_kind, "deploy_poll")

        # When body has its own target, body takes priority over outer
        cmd2 = "gh pr checks 42 && bash <<'EOF'\nkubectl rollout status deploy/web\nsleep 120\nEOF"
        res2 = pg.classify_command(cmd2, allow_tmp_script_read=False)
        self.assertTrue(res2.matched)
        self.assertEqual(res2.wait_kind, "deploy_poll")


class RuntimeAndHookContractTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.state_dir = Path(self.tmp.name) / "state"
        self.tags_db = Path(self.tmp.name) / "tags.db"
        _make_tags_db(
            self.tags_db,
            [
                ("goose:w1", "my-program"),
                ("goose:coord1", "stall-watcher-runs"),
                ("goose:lane1", "maven-deps-runs"),
                ("goose:pers1", "personal"),
                ("goose:e2e_sess", "e2e"),
                ("goose:e2e_test_sess", "e2e-test"),
                ("goose:e2e_fix1", "pigeon"),
                ("goose:worker_tmp", "pigeon"),
                ("goose:e2e_outside", "my-program"),
                ("goose:human_s1", "my-program"),
                ("goose:agent_s1", "my-program"),
                ("goose:chat1", "my-program"),
                ("goose:slack1", "my-program"),
                ("goose:auto1", "my-program"),
                ("goose:auto2", "my-program"),
                ("goose:auto3", "my-program"),
            ],
        )
        self.sessions_db = Path(self.tmp.name) / "sessions.db"
        self.honk_sessions_dir = Path(self.tmp.name) / "honk_sessions"
        self.honk_sessions_dir.mkdir(parents=True, exist_ok=True)
        _make_sessions_db(self.sessions_db, [])
        self.base_env = {
            "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
            "POLL_GUARD_STATE_DIR": str(self.state_dir),
            "POLL_GUARD_TAGS_DB": str(self.tags_db),
            "POLL_GUARD_SESSIONS_DB": str(self.sessions_db),
            "POLL_GUARD_HONK_SESSIONS_DIR": str(self.honk_sessions_dir),
        }

    def tearDown(self):
        self.tmp.cleanup()

    def _run_hook(self, payload: dict | str, extra_env: dict[str, str] | None = None) -> subprocess.CompletedProcess:
        env = dict(self.base_env)
        if extra_env:
            env.update(extra_env)
        stdin_text = payload if isinstance(payload, str) else json.dumps(payload)
        return subprocess.run(
            [sys.executable, str(HERE / "poll_guard.py")],
            input=stdin_text,
            text=True,
            capture_output=True,
            env=env,
            timeout=10,
        )

    def _payload(self, cmd: str, sid: str = "w1", wd: str = "/home/dev/projects/foo", tool: str = "shell") -> dict:
        return {
            "event": "PreToolUse",
            "session_id": sid,
            "tool_call_id": "call_1",
            "tool_name": tool,
            "tool_input": {"command": cmd},
            "working_dir": wd,
        }

    def test_env_gate_unset_allows_and_logs_nothing(self):
        res = self._run_hook(self._payload("sleep 300"), extra_env={})
        self.assertEqual(res.returncode, 0)
        self.assertEqual(res.stdout, "")
        self.assertEqual(res.stderr, "")
        self.assertFalse((self.state_dir / "events.jsonl").exists())

    def test_log_only_mode_logs_event_and_exits_zero(self):
        res = self._run_hook(
            self._payload("sleep 240; gh pr view 42"),
            extra_env={"WORKER_GUARD": "1", "POLL_GUARD_MODE": "log-only"},
        )
        self.assertEqual(res.returncode, 0)
        self.assertEqual(res.stdout, "")
        self.assertEqual(res.stderr, "")
        events = [json.loads(l) for l in (self.state_dir / "events.jsonl").read_text().splitlines()]
        self.assertEqual(len(events), 1)
        ev = events[0]
        self.assertEqual(ev["outcome"], "would_deny")
        self.assertEqual(ev["rule"], "long_sleep")
        self.assertEqual(ev["wait_kind"], "pr_poll")
        self.assertEqual(ev["program"], "my-program")
        self.assertEqual(ev["session_id"], "w1")

    def test_default_mode_is_log_only_never_blocks(self):
        res = self._run_hook(self._payload("sleep 600"), extra_env={"WORKER_GUARD": "1"})
        self.assertEqual(res.returncode, 0)
        self.assertEqual(res.stdout, "")
        self.assertTrue((self.state_dir / "events.jsonl").exists())

    def test_enforce_mode_exits_2_with_redirect_on_stderr(self):
        res = self._run_hook(
            self._payload("sleep 240; gh pr view 42"),
            extra_env={"WORKER_GUARD": "1", "POLL_GUARD_MODE": "enforce"},
        )
        self.assertEqual(res.returncode, 2)
        self.assertEqual(res.stdout, "")
        self.assertIn("agent-wait add --pr", res.stderr)
        events = [json.loads(l) for l in (self.state_dir / "events.jsonl").read_text().splitlines()]
        self.assertEqual(events[0]["outcome"], "deny")

    def test_disabled_kill_switch_overrides_enforce(self):
        self.state_dir.mkdir(parents=True, exist_ok=True)
        (self.state_dir / "disabled").touch()
        res = self._run_hook(
            self._payload("sleep 600"),
            extra_env={"WORKER_GUARD": "1", "POLL_GUARD_MODE": "enforce"},
        )
        self.assertEqual(res.returncode, 0)
        self.assertFalse((self.state_dir / "events.jsonl").exists())

    def test_mode_file_is_downgrade_only(self):
        self.state_dir.mkdir(parents=True, exist_ok=True)
        # Can lower enforce -> log-only
        (self.state_dir / "mode").write_text("log-only\n")
        res = self._run_hook(
            self._payload("sleep 600"),
            extra_env={"WORKER_GUARD": "1", "POLL_GUARD_MODE": "enforce"},
        )
        self.assertEqual(res.returncode, 0)
        events = [json.loads(l) for l in (self.state_dir / "events.jsonl").read_text().splitlines()]
        self.assertEqual(events[0]["outcome"], "would_deny")

        # Cannot escalate log-only -> enforce (enforces Phase 1 no-enforcement invariant in code)
        (self.state_dir / "mode").write_text("enforce\n")
        res2 = self._run_hook(
            self._payload("sleep 600"),
            extra_env={"WORKER_GUARD": "1", "POLL_GUARD_MODE": "log-only"},
        )
        self.assertEqual(res2.returncode, 0)
        events2 = [json.loads(l) for l in (self.state_dir / "events.jsonl").read_text().splitlines()]
        self.assertEqual(events2[-1]["outcome"], "would_deny")

        # Can lower log-only -> off
        (self.state_dir / "mode").write_text("off\n")
        res3 = self._run_hook(
            self._payload("sleep 600"),
            extra_env={"WORKER_GUARD": "1", "POLL_GUARD_MODE": "log-only"},
        )
        self.assertEqual(res3.returncode, 0)
        events3 = [json.loads(l) for l in (self.state_dir / "events.jsonl").read_text().splitlines()]
        self.assertEqual(len(events3), 2)

    def test_coordinator_working_dir_exempt(self):
        res = self._run_hook(
            self._payload("sleep 300", sid="w1", wd="/home/dev/.local/state/stall-watch/coord-sessions/foo-123"),
            extra_env={"WORKER_GUARD": "1", "POLL_GUARD_MODE": "enforce"},
        )
        self.assertEqual(res.returncode, 0)
        self.assertFalse((self.state_dir / "events.jsonl").exists())

    def test_lane_working_dir_exempt(self):
        res = self._run_hook(
            self._payload("sleep 1500", sid="w1", wd="/home/dev/.local/state/lane-maven-renovate-home"),
            extra_env={"WORKER_GUARD": "1", "POLL_GUARD_MODE": "enforce"},
        )
        self.assertEqual(res.returncode, 0)
        self.assertFalse((self.state_dir / "events.jsonl").exists())

    def test_untagged_and_exempt_tag_sessions_skipped(self):
        for sid in ("untagged_sess", "coord1", "lane1", "pers1"):
            res = self._run_hook(
                self._payload("sleep 300", sid=sid),
                extra_env={"WORKER_GUARD": "1", "POLL_GUARD_MODE": "enforce"},
            )
            self.assertEqual(res.returncode, 0, sid)
        self.assertFalse((self.state_dir / "events.jsonl").exists())

    def test_per_session_exempt_file(self):
        self.state_dir.mkdir(parents=True, exist_ok=True)
        (self.state_dir / "exempt-sessions").write_text("# comment\nw1\n")
        res = self._run_hook(
            self._payload("sleep 300", sid="w1"),
            extra_env={"WORKER_GUARD": "1", "POLL_GUARD_MODE": "enforce"},
        )
        self.assertEqual(res.returncode, 0)
        self.assertFalse((self.state_dir / "events.jsonl").exists())

    def test_non_shell_tool_ignored(self):
        res = self._run_hook(
            self._payload("sleep 300", tool="write"),
            extra_env={"WORKER_GUARD": "1", "POLL_GUARD_MODE": "enforce"},
        )
        self.assertEqual(res.returncode, 0)
        self.assertFalse((self.state_dir / "events.jsonl").exists())

    def test_fail_open_on_malformed_json_and_missing_tags_db(self):
        res = self._run_hook("not-valid-json{{{", extra_env={"WORKER_GUARD": "1", "POLL_GUARD_MODE": "enforce"})
        self.assertEqual(res.returncode, 0)
        self.assertEqual(res.stdout, "")

        res2 = self._run_hook(
            self._payload("sleep 300"),
            extra_env={
                "WORKER_GUARD": "1",
                "POLL_GUARD_MODE": "enforce",
                "POLL_GUARD_TAGS_DB": "/nonexistent/tags.db",
            },
        )
        self.assertEqual(res2.returncode, 0)

    def test_streak_and_recent_context_across_invocations(self):
        env = {"WORKER_GUARD": "1", "POLL_GUARD_MODE": "log-only"}
        # Non-sleep PR check remembered as context
        self.assertEqual(self._run_hook(self._payload("gh pr checks 77"), extra_env=env).returncode, 0)
        # First and second sleep 30 allowed without event
        self.assertEqual(self._run_hook(self._payload("sleep 30"), extra_env=env).returncode, 0)
        self.assertEqual(self._run_hook(self._payload("sleep 30"), extra_env=env).returncode, 0)
        self.assertFalse((self.state_dir / "events.jsonl").exists())
        # Third sleep 30 triggers sleep_streak with inferred pr_poll!
        self.assertEqual(self._run_hook(self._payload("sleep 30"), extra_env=env).returncode, 0)
        events = [json.loads(l) for l in (self.state_dir / "events.jsonl").read_text().splitlines()]
        self.assertEqual(len(events), 1)
        self.assertEqual(events[0]["rule"], "sleep_streak")
        self.assertEqual(events[0]["wait_kind"], "pr_poll")

    def _handle_payload(self, cmd: str, now_s: float, sid: str = "w1") -> tuple[int, str]:
        old_env = dict(os.environ)
        try:
            os.environ.update(self.base_env)
            os.environ["WORKER_GUARD"] = "1"
            os.environ["POLL_GUARD_MODE"] = "log-only"
            conn = sqlite3.connect(str(self.tags_db))
            conn.execute(
                "INSERT OR IGNORE INTO session_tag VALUES (?, ?, ?)",
                (f"goose:{sid}", "my-program", 1000),
            )
            conn.commit()
            conn.close()
            return pg.handle_payload(self._payload(cmd, sid=sid), now_s=now_s)
        finally:
            os.environ.clear()
            os.environ.update(old_env)

    def test_last_cmd_ttl_expiration_and_sleep_non_extension(self):
        # 1. Within 120s: gh pr checks 42 at t=1000, sleep 120 at t=1060 -> pr_poll
        self._handle_payload("gh pr checks 42", now_s=1000.0, sid="w_ttl1")
        self._handle_payload("sleep 120", now_s=1060.0, sid="w_ttl1")
        events = [json.loads(l) for l in (self.state_dir / "events.jsonl").read_text().splitlines()]
        self.assertEqual(len(events), 1)
        self.assertEqual(events[0]["wait_kind"], "pr_poll")

        # 2. Beyond 120s: gh pr checks 42 at t=1000, sleep 120 at t=1125 -> generic_sleep
        self._handle_payload("gh pr checks 42", now_s=1000.0, sid="w_ttl2")
        self._handle_payload("sleep 120", now_s=1125.0, sid="w_ttl2")
        events = [json.loads(l) for l in (self.state_dir / "events.jsonl").read_text().splitlines()]
        self.assertEqual(len(events), 2)
        self.assertEqual(events[1]["wait_kind"], "generic_sleep")

        # 3. Sleep calls do NOT extend last_cmd_ts:
        # gh pr checks 42 at t=1000, sleep 30 at t=1060, sleep 120 at t=1125 -> generic_sleep
        self._handle_payload("gh pr checks 42", now_s=1000.0, sid="w_ttl3")
        self._handle_payload("sleep 30", now_s=1060.0, sid="w_ttl3")
        self._handle_payload("sleep 120", now_s=1125.0, sid="w_ttl3")
        events = [json.loads(l) for l in (self.state_dir / "events.jsonl").read_text().splitlines()]
        self.assertEqual(len(events), 3)
        self.assertEqual(events[2]["wait_kind"], "generic_sleep")

    def test_last_cmd_overwritten_by_every_non_sleep_command(self):
        # gh pr checks 42 at t=1000, cat /tmp/bench.log at t=1010, sleep 120 at t=1020 -> generic_sleep
        self._handle_payload("gh pr checks 42", now_s=1000.0, sid="w_overwrite")
        self._handle_payload("cat /tmp/bench.log", now_s=1010.0, sid="w_overwrite")
        self._handle_payload("sleep 120", now_s=1020.0, sid="w_overwrite")
        events = [json.loads(l) for l in (self.state_dir / "events.jsonl").read_text().splitlines()]
        self.assertEqual(len(events), 1)
        self.assertEqual(events[0]["wait_kind"], "generic_sleep")

    def test_legacy_streak_json_missing_last_cmd_ts_expires(self):
        streaks_dir = self.state_dir / "streaks"
        streaks_dir.mkdir(parents=True, exist_ok=True)
        (streaks_dir / "w_legacy.json").write_text(json.dumps({"sleeps": [], "last_cmd": "gh pr checks 42"}))
        self._handle_payload("sleep 120", now_s=1000.0, sid="w_legacy")
        events = [json.loads(l) for l in (self.state_dir / "events.jsonl").read_text().splitlines()]
        self.assertEqual(len(events), 1)
        self.assertEqual(events[0]["wait_kind"], "generic_sleep")

    def test_stop_event_resets_streak_and_last_cmd_across_turns(self):
        env = {"WORKER_GUARD": "1", "POLL_GUARD_MODE": "log-only"}
        streak_file = self.state_dir / "streaks" / "w1.json"

        # Turn 1: gh pr checks 77, sleep 30, sleep 30 (2 sleeps accumulated, last_cmd = gh pr checks 77)
        self.assertEqual(self._run_hook(self._payload("gh pr checks 77"), extra_env=env).returncode, 0)
        self.assertEqual(self._run_hook(self._payload("sleep 30"), extra_env=env).returncode, 0)
        self.assertEqual(self._run_hook(self._payload("sleep 30"), extra_env=env).returncode, 0)
        self.assertFalse((self.state_dir / "events.jsonl").exists())
        self.assertTrue(streak_file.exists())

        # Turn boundary: Stop hook
        stop_payload = {
            "event": "Stop",
            "session_id": "w1",
            "working_dir": "/home/dev/projects/foo",
            "last_assistant_message": "done",
        }
        res_stop = self._run_hook(stop_payload, extra_env=env)
        self.assertEqual(res_stop.returncode, 0)
        self.assertEqual(res_stop.stdout, "")
        self.assertEqual(res_stop.stderr, "")
        self.assertFalse((self.state_dir / "events.jsonl").exists(), "Stop must never log events")
        self.assertFalse(streak_file.exists(), "streak file must be removed by Stop")

        # Turn 2: sleep 30 -> allowed (streak was reset, so count is 1, not 3!)
        res_turn2_sleep30 = self._run_hook(self._payload("sleep 30"), extra_env=env)
        self.assertEqual(res_turn2_sleep30.returncode, 0)
        self.assertFalse((self.state_dir / "events.jsonl").exists(), "sleep count is 1 after reset, must not trigger")

        # Turn 2: sleep 60 -> matches long_sleep, with wait_kind == "generic_sleep" (not stale "pr_poll" from Turn 1!)
        res_turn2_sleep60 = self._run_hook(self._payload("sleep 60"), extra_env=env)
        self.assertEqual(res_turn2_sleep60.returncode, 0)
        events = [json.loads(l) for l in (self.state_dir / "events.jsonl").read_text().splitlines()]
        self.assertEqual(len(events), 1)
        self.assertEqual(events[0]["rule"], "long_sleep")
        self.assertEqual(events[0]["wait_kind"], "generic_sleep")

    def test_stop_event_without_streak_file_exits_zero(self):
        env = {"WORKER_GUARD": "1", "POLL_GUARD_MODE": "enforce"}
        stop_payload = {
            "event": "Stop",
            "session_id": "untagged_sess",
            "working_dir": "/home/dev/projects/foo",
            "last_assistant_message": "done",
        }
        res = self._run_hook(stop_payload, extra_env=env)
        self.assertEqual(res.returncode, 0)
        self.assertEqual(res.stdout, "")
        self.assertEqual(res.stderr, "")
        self.assertFalse((self.state_dir / "events.jsonl").exists())

    def test_stop_event_in_enforce_mode_never_blocks(self):
        env = {"WORKER_GUARD": "1", "POLL_GUARD_MODE": "enforce"}
        streak_file = self.state_dir / "streaks" / "w1.json"
        # Seed a streak file
        self.assertEqual(self._run_hook(self._payload("sleep 30"), extra_env=env).returncode, 0)
        self.assertTrue(streak_file.exists())

        stop_payload = {
            "event": "Stop",
            "session_id": "w1",
            "working_dir": "/home/dev/projects/foo",
            "last_assistant_message": "done",
        }
        res = self._run_hook(stop_payload, extra_env=env)
        self.assertEqual(res.returncode, 0)
        self.assertEqual(res.stdout, "")
        self.assertEqual(res.stderr, "")
        self.assertFalse(streak_file.exists())
        self.assertFalse((self.state_dir / "events.jsonl").exists())

    def test_user_prompt_submit_does_not_reset_in_turn_streak(self):
        env = {"WORKER_GUARD": "1", "POLL_GUARD_MODE": "enforce"}
        self.assertEqual(self._run_hook(self._payload("sleep 30"), extra_env=env).returncode, 0)
        self.assertEqual(self._run_hook(self._payload("sleep 30"), extra_env=env).returncode, 0)

        # Mid-turn steer emits UserPromptSubmit (on goose 1.63 even with working_dir)
        steer_payload = {
            "event": "UserPromptSubmit",
            "session_id": "w1",
            "message": "mid-turn steer",
            "working_dir": "/home/dev/projects/foo",
        }
        res = self._run_hook(steer_payload, extra_env=env)
        self.assertEqual(res.returncode, 0)
        self.assertTrue((self.state_dir / "streaks" / "w1.json").exists())

        # Third sleep 30 in the same turn still triggers sleep_streak
        res2 = self._run_hook(self._payload("sleep 30"), extra_env=env)
        self.assertEqual(res2.returncode, 2)

    def test_unknown_hook_event_is_safe_noop(self):
        env = {"WORKER_GUARD": "1", "POLL_GUARD_MODE": "enforce"}
        res = self._run_hook(
            {"event": "PostToolUse", "session_id": "w1", "tool_name": "shell"},
            extra_env=env,
        )
        self.assertEqual(res.returncode, 0)
        self.assertEqual(res.stdout, "")
        self.assertEqual(res.stderr, "")
        self.assertFalse((self.state_dir / "events.jsonl").exists())

    def test_exempt_tags_e2e_and_e2e_test(self):
        self.assertIn("e2e", pg.EXEMPT_TAGS)
        self.assertIn("e2e-test", pg.EXEMPT_TAGS)
        for sid in ("e2e_sess", "e2e_test_sess"):
            res = self._run_hook(
                self._payload("sleep 300", sid=sid),
                extra_env={"WORKER_GUARD": "1", "POLL_GUARD_MODE": "enforce"},
            )
            self.assertEqual(res.returncode, 0, sid)
            self.assertEqual(res.stderr, "")
        self.assertFalse((self.state_dir / "events.jsonl").exists())

    def test_e2e_fixture_session_in_tmp_exempt(self):
        _make_sessions_db(
            self.sessions_db,
            [("e2e_fix1", "e2e-j1x8-foreign-turn")],
        )
        res = self._run_hook(
            self._payload("sleep 260", sid="e2e_fix1", wd="/tmp/e2e-run-1"),
            extra_env={"WORKER_GUARD": "1", "POLL_GUARD_MODE": "enforce"},
        )
        self.assertEqual(res.returncode, 0)
        self.assertEqual(res.stderr, "")
        self.assertFalse((self.state_dir / "events.jsonl").exists())

    def test_non_e2e_session_in_tmp_not_exempt(self):
        _make_sessions_db(
            self.sessions_db,
            [("worker_tmp", "real-worker")],
        )
        res = self._run_hook(
            self._payload("sleep 260", sid="worker_tmp", wd="/tmp/sandbox"),
            extra_env={"WORKER_GUARD": "1", "POLL_GUARD_MODE": "enforce"},
        )
        self.assertEqual(res.returncode, 2)
        self.assertIn("poll-guard", res.stderr)
        self.assertTrue((self.state_dir / "events.jsonl").exists())

    def test_e2e_session_not_in_tmp_not_exempt(self):
        _make_sessions_db(
            self.sessions_db,
            [("e2e_outside", "e2e-test-runner")],
        )
        res = self._run_hook(
            self._payload("sleep 260", sid="e2e_outside", wd="/home/dev/projects/foo"),
            extra_env={"WORKER_GUARD": "1", "POLL_GUARD_MODE": "enforce"},
        )
        self.assertEqual(res.returncode, 2)
        self.assertIn("poll-guard", res.stderr)
        self.assertTrue((self.state_dir / "events.jsonl").exists())

    def test_launched_by_human_metadata_exempt(self):
        _make_sessions_db(
            self.sessions_db,
            sessions=[
                ("human_s1", "session-one"),
                ("agent_s1", "session-two"),
            ],
            tags=[
                ("human_s1", "launched_by", "human"),
                ("agent_s1", "launched_by", "agent"),
            ],
        )
        # human_s1 should be exempt
        res_human = self._run_hook(
            self._payload("sleep 300", sid="human_s1"),
            extra_env={"WORKER_GUARD": "1", "POLL_GUARD_MODE": "enforce"},
        )
        self.assertEqual(res_human.returncode, 0)
        self.assertEqual(res_human.stderr, "")
        self.assertFalse((self.state_dir / "events.jsonl").exists())

        # agent_s1 should NOT be exempt
        res_agent = self._run_hook(
            self._payload("sleep 300", sid="agent_s1"),
            extra_env={"WORKER_GUARD": "1", "POLL_GUARD_MODE": "enforce"},
        )
        self.assertEqual(res_agent.returncode, 2)
        self.assertIn("poll-guard", res_agent.stderr)
        self.assertTrue((self.state_dir / "events.jsonl").exists())

    def test_human_sessions_file_exempt(self):
        self.state_dir.mkdir(parents=True, exist_ok=True)
        (self.state_dir / "human-sessions").write_text("# human sessions\nw1\n")
        res = self._run_hook(
            self._payload("sleep 300", sid="w1"),
            extra_env={"WORKER_GUARD": "1", "POLL_GUARD_MODE": "enforce"},
        )
        self.assertEqual(res.returncode, 0)
        self.assertEqual(res.stderr, "")
        self.assertFalse((self.state_dir / "events.jsonl").exists())

    def test_honk_epoch1_auto_detection_chat_and_slack(self):
        # 1. honk chat --new
        chat_jsonl = self.honk_sessions_dir / "chat1.jsonl"
        line1 = json.dumps({"epoch": 1, "resume_from": None})
        msg_chunk = {
            "seq": 3,
            "frame": {
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "sessionId": "chat1",
                    "update": {
                        "sessionUpdate": "user_message_chunk",
                        "_meta": {
                            "honk": {
                                "source": {
                                    "client_req_id": "honk-chat-701a8439b3fc2f0c-1"
                                }
                            }
                        },
                    },
                },
            },
        }
        chat_jsonl.write_text(f"{line1}\n{json.dumps(msg_chunk)}\n")

        res = self._run_hook(
            self._payload("sleep 300", sid="chat1"),
            extra_env={"WORKER_GUARD": "1", "POLL_GUARD_MODE": "enforce"},
        )
        self.assertEqual(res.returncode, 0)
        self.assertEqual(res.stderr, "")
        self.assertFalse((self.state_dir / "events.jsonl").exists())

        # Verify persisted to human-sessions file
        human_sessions_content = (self.state_dir / "human-sessions").read_text()
        self.assertIn("chat1", human_sessions_content)

        # Now simulate epoch 2 in the jsonl
        chat_jsonl.write_text(json.dumps({"epoch": 2, "resume_from": "turn-5"}) + "\n")
        res_epoch2 = self._run_hook(
            self._payload("sleep 300", sid="chat1"),
            extra_env={"WORKER_GUARD": "1", "POLL_GUARD_MODE": "enforce"},
        )
        self.assertEqual(res_epoch2.returncode, 0)
        self.assertEqual(res_epoch2.stderr, "")
        self.assertFalse((self.state_dir / "events.jsonl").exists())

        # 2. Slack /launch with 32-char hex client_req_id
        slack_jsonl = self.honk_sessions_dir / "slack1.jsonl"
        slack_msg_chunk = {
            "seq": 2,
            "frame": {
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "sessionId": "slack1",
                    "update": {
                        "sessionUpdate": "user_message_chunk",
                        "_meta": {
                            "honk": {
                                "source": {
                                    "client_req_id": "15c9222090ff79006529e15202d87878"
                                }
                            }
                        },
                    },
                },
            },
        }
        slack_jsonl.write_text(f"{line1}\n{json.dumps(slack_msg_chunk)}\n")
        res_slack = self._run_hook(
            self._payload("sleep 300", sid="slack1"),
            extra_env={"WORKER_GUARD": "1", "POLL_GUARD_MODE": "enforce"},
        )
        self.assertEqual(res_slack.returncode, 0)
        self.assertEqual(res_slack.stderr, "")
        self.assertIn("slack1", (self.state_dir / "human-sessions").read_text())

    def test_honk_epoch1_auto_detection_automated_workers_not_exempt(self):
        line1 = json.dumps({"epoch": 1, "resume_from": None})
        test_cases = [
            ("auto1", "launch:7d6a577bcd07212b978cae38"),
            ("auto2", "honk-launch-w1-abc"),
            ("auto3", "swarm:msg_123"),
        ]
        for sid, req_id in test_cases:
            p = self.honk_sessions_dir / f"{sid}.jsonl"
            chunk = {
                "frame": {
                    "params": {
                        "update": {
                            "sessionUpdate": "user_message_chunk",
                            "_meta": {"honk": {"source": {"client_req_id": req_id}}},
                        }
                    }
                }
            }
            p.write_text(f"{line1}\n{json.dumps(chunk)}\n")
            res = self._run_hook(
                self._payload("sleep 300", sid=sid),
                extra_env={"WORKER_GUARD": "1", "POLL_GUARD_MODE": "enforce"},
            )
            self.assertEqual(res.returncode, 2, f"{sid} with {req_id} must not be exempt")
            self.assertIn("poll-guard", res.stderr)

        # Confirm none was written to human-sessions
        human_file = self.state_dir / "human-sessions"
        if human_file.exists():
            content = human_file.read_text()
            for sid, _ in test_cases:
                self.assertNotIn(sid, content)

    def test_missing_sessions_db_and_honk_dir_fails_cleanly(self):
        res = self._run_hook(
            self._payload("sleep 300", sid="w1"),
            extra_env={
                "WORKER_GUARD": "1",
                "POLL_GUARD_MODE": "enforce",
                "POLL_GUARD_SESSIONS_DB": str(self.tmp.name + "/nonexistent.db"),
                "POLL_GUARD_HONK_SESSIONS_DIR": str(self.tmp.name + "/nonexistent_dir"),
            },
        )
        self.assertEqual(res.returncode, 2)
        self.assertIn("poll-guard", res.stderr)


if __name__ == "__main__":
    unittest.main(verbosity=2)
