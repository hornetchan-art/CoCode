"""Tests for server/cocode-run. Run with: python3 -m unittest discover -s server/tests"""
import importlib.machinery
import importlib.util
import io
import json
import os
import shutil
import tempfile
import time
import unittest
from contextlib import redirect_stdout

SCRIPT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "cocode-run")


class CocodeRunTest(unittest.TestCase):
    def setUp(self):
        """cocode-run loaded as a module with HOME in a temp folder."""
        self.home = tempfile.mkdtemp()
        self.old_home = os.environ.get("HOME")
        os.environ["HOME"] = self.home
        loader = importlib.machinery.SourceFileLoader("cocode_run", SCRIPT)
        spec = importlib.util.spec_from_loader("cocode_run", loader)
        self.run_module = importlib.util.module_from_spec(spec)
        loader.exec_module(self.run_module)
        for folder in (self.run_module.TASKS, self.run_module.UPLOADS, self.run_module.JOBS):
            os.makedirs(folder, exist_ok=True)

    def tearDown(self):
        if self.old_home is None:
            os.environ.pop("HOME", None)
        else:
            os.environ["HOME"] = self.old_home
        shutil.rmtree(self.home, ignore_errors=True)

    # Helpers

    def call(self, fn, *args):
        buffer = io.StringIO()
        with redirect_stdout(buffer):
            fn(*args)
        return json.loads(buffer.getvalue().strip().splitlines()[-1])

    def make_task(self, task_id, status="done", age_days=0, attachments=()):
        m = self.run_module
        directory = os.path.join(m.TASKS, task_id)
        os.makedirs(directory)
        stamp = time.time() - age_days * 86400
        m.write_json(os.path.join(directory, "meta.json"),
                     {"id": task_id, "status": status, "created": stamp, "updated": stamp, "pid": None})
        m.write_json(os.path.join(directory, "attachments.json"), list(attachments))
        with open(os.path.join(directory, "events.jsonl"), "w") as f:
            f.write('{"type":"system"}\n')
        return directory

    def make_upload(self, folder, name="a.txt", age_days=0):
        path = os.path.join(self.run_module.UPLOADS, folder, name)
        os.makedirs(os.path.dirname(path))
        with open(path, "w") as f:
            f.write("hello")
        stamp = time.time() - age_days * 86400
        os.utime(os.path.dirname(path), (stamp, stamp))
        return path

    # Tests

    def test_delete_removes_task_and_its_uploads(self):
        upload = self.make_upload("abc123")
        other = self.make_upload("keep01")
        directory = self.make_task("t1", attachments=[upload])
        self.assertEqual(self.call(self.run_module.cmd_delete, "t1"), {"ok": True})
        self.assertFalse(os.path.exists(directory))
        self.assertFalse(os.path.exists(os.path.dirname(upload)))
        self.assertTrue(os.path.exists(other))

    def test_delete_ignores_attachments_outside_uploads(self):
        outside = os.path.join(self.home, "precious.txt")
        with open(outside, "w") as f:
            f.write("keep me")
        self.make_task("t1", attachments=[outside, "../../etc/passwd", 42])
        self.call(self.run_module.cmd_delete, "t1")
        self.assertTrue(os.path.exists(outside))
        self.assertTrue(os.path.isdir(self.run_module.UPLOADS))

    def test_delete_refuses_a_running_task(self):
        self.run_module.pid_alive = lambda pid: True
        directory = self.make_task("t1", status="running")
        with self.assertRaises(SystemExit):
            self.call(self.run_module.cmd_delete, "t1")
        self.assertTrue(os.path.exists(directory))

    def test_prune_deletes_only_old_finished_tasks(self):
        self.run_module.pid_alive = lambda pid: True
        old_done = self.make_task("old", age_days=40)
        recent = self.make_task("new", age_days=2)
        old_running = self.make_task("busy", status="running", age_days=40)
        result = self.call(self.run_module.cmd_prune, "30")
        self.assertEqual(result["deleted"], 1)
        self.assertGreater(result["freed"], 0)
        self.assertFalse(os.path.exists(old_done))
        self.assertTrue(os.path.exists(recent))
        self.assertTrue(os.path.exists(old_running))

    def test_prune_rejects_tiny_windows(self):
        with self.assertRaises(SystemExit):
            self.call(self.run_module.cmd_prune, "0")

    def test_housekeeping_removes_old_uploads_and_finished_jobs(self):
        m = self.run_module
        old = self.make_upload("old001", age_days=30)
        fresh = self.make_upload("new001", age_days=1)
        stale = time.time() - 30 * 86400
        for suffix in (".sh", ".log", ".pid", ".sh.status"):
            path = os.path.join(m.JOBS, "j1" + suffix)
            open(path, "w").close()
            os.utime(path, (stale, stale))
        # A job without a status file is still running and stays.
        open(os.path.join(m.JOBS, "j2.log"), "w").close()
        m.housekeeping()
        self.assertFalse(os.path.exists(old))
        self.assertTrue(os.path.exists(fresh))
        self.assertEqual(sorted(os.listdir(m.JOBS)), ["j2.log"])

    def test_housekeeping_runs_at_most_twice_a_day(self):
        self.run_module.housekeeping()
        old = self.make_upload("old001", age_days=30)
        self.run_module.housekeeping()
        self.assertTrue(os.path.exists(old))

    def test_trim_log_keeps_the_tail(self):
        path = os.path.join(self.home, "supervisor.log")
        with open(path, "wb") as f:
            f.write(b"a" * 2000 + b"END")
        self.run_module.trim_log(path, limit=1000)
        with open(path, "rb") as f:
            data = f.read()
        self.assertTrue(data.startswith(b"[older output removed]"))
        self.assertTrue(data.endswith(b"END"))
        self.assertLess(len(data), 400)

    def test_poll_tail_starts_at_a_whole_line(self):
        directory = self.make_task("t1")
        with open(os.path.join(directory, "events.jsonl"), "w") as f:
            for i in range(200):
                f.write(json.dumps({"type": "assistant", "n": i}) + "\n")
        result = self.call(self.run_module.cmd_poll, "t1", "-300")
        lines = [line for line in result["events"].split("\n") if line]
        self.assertTrue(lines)
        for line in lines:
            self.assertEqual(json.loads(line)["type"], "assistant")
        self.assertEqual(json.loads(lines[-1])["n"], 199)
        self.assertFalse(result["more"])

    def test_list_reports_tasks_newest_first(self):
        self.make_task("older", age_days=3)
        self.make_task("newer", age_days=1)
        result = self.call(self.run_module.cmd_list)
        self.assertEqual([t["id"] for t in result], ["newer", "older"])


if __name__ == "__main__":
    unittest.main()
