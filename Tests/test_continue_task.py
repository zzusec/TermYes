#!/usr/bin/env python3
"""Exercise the production continue helper with isolated fake agents only."""
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock

SOURCE = Path(__file__).resolve().parents[1] / "AgentGuard"


class ContinueTaskTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="termyes-continue-test-")
        self.addCleanup(temporary.cleanup)
        self.home = Path(temporary.name).resolve()
        self.bin = self.home / ".local/bin"
        self.bin.mkdir(parents=True)
        self.results = self.home / "results"
        self.results.mkdir(mode=0o700)
        self.manager = self.home / "manage.py"
        self.manager.write_text("import sys\nassert sys.argv[1:] == ['ensure', 'claude']\n")
        self.agent = self.bin / "claude"

    def run_helper(self, script, timeout=2):
        self.agent.write_text("#!" + sys.executable + "\n" + script)
        self.agent.chmod(0o700)
        driver = "\n".join([
            "import sys, pathlib, signal",
            "sys.path.insert(0, sys.argv[1])",
            "import continue_task as helper",
            "home = pathlib.Path(sys.argv[2])",
            # Never resolve an installed client or mutate the user's config.
            "helper.permission_modes._default_search_dirs = lambda _: [home / '.local/bin']",
            "signal.signal(signal.SIGTERM, helper.cancel_continue)",
            "helper.continue_task('claude', home / 'results', home, home / 'manage.py', timeout=float(sys.argv[3]))",
        ])
        environment = dict(os.environ, HOME=str(self.home), PATH=str(self.bin), PYTHONDONTWRITEBYTECODE="1")
        result = subprocess.run([sys.executable, "-I", "-B", "-c", driver, str(SOURCE), str(self.home), str(timeout)],
                                env=environment, cwd=str(self.home), capture_output=True, timeout=8)
        self.assertEqual(result.returncode, 0, result.stderr.decode(errors="replace"))
        return json.loads((self.results / "claude.json").read_text()), result

    def test_success_runs_cli_forwards_and_persists_actual_reply(self):
        record, result = self.run_helper("import sys\nprint('实际模型回复')\nprint('diagnostic', file=sys.stderr)\n")
        self.assertEqual(record["code"], 0)
        self.assertTrue(record["hasReply"])
        self.assertIsNone(record["detail"])
        self.assertEqual(record["reply"], "实际模型回复")
        self.assertEqual(record["errorOutput"], "diagnostic")
        self.assertEqual(record["cwd"], str(self.home))
        self.assertIn("实际模型回复".encode(), result.stdout)
        self.assertIn(b"diagnostic", result.stderr)
        self.assertEqual((self.results / "claude.json").stat().st_mode & 0o777, 0o600)
        saved = self.home / "Library/Application Support/Termosaic/ContinueResults/claude.json"
        self.assertTrue(saved.is_file())
        self.assertEqual(saved.stat().st_mode & 0o777, 0o600)
        self.assertEqual(saved.parent.stat().st_mode & 0o777, 0o700)
        self.assertEqual(json.loads(saved.read_text())["reply"], "实际模型回复")

    def test_nonzero_exit_is_not_hidden_by_stdout(self):
        record, result = self.run_helper("import sys\nprint('partial reply')\nprint('auth failed', file=sys.stderr)\nsys.exit(7)\n")
        self.assertEqual(record["code"], 7)
        self.assertTrue(record["hasReply"])
        self.assertEqual(record["detail"], "auth failed")
        self.assertIn(b"partial reply", result.stdout)

    def test_stderr_only_does_not_count_as_reply(self):
        record, _ = self.run_helper("import sys\nprint('warning only', file=sys.stderr)\n")
        self.assertEqual(record["code"], 0)
        self.assertFalse(record["hasReply"])
        self.assertEqual(record["detail"], "模型未返回内容")

    def test_drains_both_pipes_beyond_the_pipe_buffer(self):
        record, result = self.run_helper("import sys\nsys.stdout.write('x' * 150000)\nsys.stderr.write('y' * 150000)\n")
        self.assertEqual(record["code"], 0)
        self.assertTrue(record["hasReply"])
        self.assertIn(b"x" * 150000, result.stdout)
        self.assertEqual(result.stderr, b"y" * 150000)

    def test_closed_output_still_waits_for_process_exit(self):
        record, _ = self.run_helper("import os,time\nos.close(1)\nos.close(2)\ntime.sleep(0.1)\nraise SystemExit(9)\n")
        self.assertEqual(record["code"], 9)
        self.assertFalse(record["hasReply"])

    def assert_stopped(self, pid):
        deadline = time.monotonic() + 2
        while time.monotonic() < deadline:
            result = subprocess.run(["/bin/ps", "-p", str(pid), "-o", "stat="], capture_output=True, text=True)
            if result.returncode or result.stdout.strip().startswith("Z"):
                return
            time.sleep(0.02)
        try:
            os.kill(pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        self.fail("continue helper left its request process alive")

    def process_script(self, ending):
        return "\n".join([
            "import os,pathlib,signal,subprocess,sys,time",
            "signal.signal(signal.SIGTERM, signal.SIG_IGN)",
            "child = subprocess.Popen([sys.executable, '-c', 'import signal,time; signal.signal(signal.SIGTERM, signal.SIG_IGN); time.sleep(30)'])",
            "pathlib.Path(os.environ['HOME'], 'pids').write_text(str(os.getpid()) + ' ' + str(child.pid))",
            ending,
        ])

    def test_timeout_kills_agent_and_descendants(self):
        started = time.monotonic()
        record, _ = self.run_helper(self.process_script("time.sleep(30)"), timeout=2)
        self.assertEqual(record["code"], 124)
        self.assertEqual(record["detail"], "模型请求超时")
        self.assertLess(time.monotonic() - started, 5)
        for pid in (self.home / "pids").read_text().split():
            self.assert_stopped(int(pid))

    def test_timeout_kills_descendant_after_launcher_exits(self):
        record, _ = self.run_helper(self.process_script("sys.exit(0)"), timeout=2)
        self.assertEqual(record["code"], 124)
        for pid in (self.home / "pids").read_text().split():
            self.assert_stopped(int(pid))

    def test_window_cancellation_kills_the_request(self):
        record, _ = self.run_helper(self.process_script("time.sleep(0.1)\nos.kill(os.getppid(), signal.SIGTERM)\ntime.sleep(30)"))
        self.assertNotEqual(record["code"], 0)
        self.assertIn("请求已取消", record["detail"])
        for pid in (self.home / "pids").read_text().split():
            self.assert_stopped(int(pid))

    def test_failed_guard_never_launches_agent(self):
        self.manager.write_text("import sys\nprint('guard rejected', file=sys.stderr)\nsys.exit(5)\n")
        record, _ = self.run_helper("raise RuntimeError('must not launch')\n")
        self.assertEqual(record["code"], 1)
        self.assertFalse(record["hasReply"])
        self.assertIn("guard rejected", record["detail"])

    def test_large_output_is_bounded_in_saved_receipt_while_streaming(self):
        record, _ = self.run_helper("import sys\nsys.stdout.write('A' * 200000)\n")
        self.assertEqual(record["code"], 0)
        self.assertTrue(record["hasReply"])
        self.assertLessEqual(len(record["reply"].encode("utf-8")), 66000)
        self.assertIn("已截断", record["reply"])

    def test_codex_session_selection_across_projects_moved_and_deleted(self):
        sys.path.insert(0, str(SOURCE))
        import continue_task as helper
        codex_cli = self.bin / "codex"
        codex_cli.write_text(
            "#!" + sys.executable + "\n"
            "import json, os, sys\n"
            "print(json.dumps({'cwd': os.getcwd(), 'argv': sys.argv[1:]}))\n"
        )
        codex_cli.chmod(0o700)
        self.manager.write_text("import sys\nassert sys.argv[1:] == ['ensure', 'codex']\n")

        with mock.patch.object(helper.permission_modes, "launcher_path", return_value=codex_cli):
            # 1. Empty HOME with no Codex sessions fails visibly instead of running blind --last in HOME.
            empty_res = helper.continue_task("codex", self.results, self.home, self.manager)
            self.assertNotEqual(empty_res["code"], 0)
            self.assertIn("未找到可恢复的 Codex 会话", empty_res["detail"])

            # 2. Two projects: selects newest project session and runs in its project cwd with explicit sessionId.
            proj_a = self.home / "work/project-a"
            proj_b = self.home / "work/project-b"
            proj_a.mkdir(parents=True)
            proj_b.mkdir(parents=True)
            sessions_dir = self.home / ".codex/sessions/2026/12/23"
            sessions_dir.mkdir(parents=True)
            roll_a = sessions_dir / "rollout-a.jsonl"
            roll_b = sessions_dir / "rollout-b.jsonl"
            roll_a.write_text(json.dumps({"type": "session_meta", "payload": {"id": "sess-aaa", "cwd": str(proj_a)}}) + "\n")
            os.utime(roll_a, (1000, 1000))
            roll_b.write_text(json.dumps({"type": "session_meta", "payload": {"id": "sess-bbb", "cwd": str(proj_b)}}) + "\n")
            os.utime(roll_b, (2000, 2000))

            res_latest = helper.continue_task("codex", self.results, self.home, self.manager)
            self.assertEqual(res_latest["code"], 0, res_latest["detail"])
            self.assertEqual(res_latest["sessionId"], "sess-bbb")
            self.assertEqual(res_latest["cwd"], str(proj_b))
            invoked = json.loads(res_latest["reply"])
            self.assertEqual(Path(invoked["cwd"]).resolve(), proj_b.resolve())
            self.assertIn("sess-bbb", invoked["argv"])
            self.assertNotIn("--last", invoked["argv"])

            # 3. Explicitly pinned session overrides newer session in another project.
            helper.set_continue_target(self.home, "codex", session_id="sess-aaa", cwd=str(proj_a))
            res_pinned = helper.continue_task("codex", self.results, self.home, self.manager)
            self.assertEqual(res_pinned["code"], 0, res_pinned["detail"])
            self.assertEqual(res_pinned["sessionId"], "sess-aaa")
            self.assertEqual(res_pinned["cwd"], str(proj_a))

            # 4. Deleted pinned session fails visibly and never resumes sess-bbb.
            roll_a.unlink()
            res_deleted = helper.continue_task("codex", self.results, self.home, self.manager)
            self.assertNotEqual(res_deleted["code"], 0)
            self.assertIn("不存在或已删除", res_deleted["detail"])
            helper.set_continue_target(self.home, "codex", session_id=None, cwd=None)

            # 5. Moved project directory fails visibly instead of falling back to HOME.
            moved = self.home / "work/project-b-moved"
            proj_b.rename(moved)
            res_moved = helper.continue_task("codex", self.results, self.home, self.manager)
            self.assertNotEqual(res_moved["code"], 0)
            self.assertIn("不存在或已移动", res_moved["detail"])


if __name__ == "__main__":
    unittest.main()
