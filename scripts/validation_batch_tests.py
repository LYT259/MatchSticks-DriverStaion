"""纯本地回归。使用一次性 Git 历史与可控时间，不访问远端或启动测试 App。"""
import contextlib
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent))
import validation_batch as batch
import validation_state as state


def capture(fn, *args):
    out = io.StringIO()
    with contextlib.redirect_stdout(out):
        fn(*args)
    return out.getvalue().strip()


class BatchTests(unittest.TestCase):
    def setUp(self):
        here = Path.cwd()
        work = tempfile.TemporaryDirectory(dir=here / ".build")
        self.addCleanup(work.cleanup)
        self.addCleanup(os.chdir, here)
        os.chdir(work.name)
        self.work = Path.cwd()
        self.now = 1800000000
        self.git("init", "-q", "-b", "fixture")
        self.base = self.commit("README.md")
        self.start = dict(base=self.base, checked=self.base)

    def git(self, *args):
        env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
        env.update(GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL=os.devnull,
                   GIT_COMMITTER_DATE=str(self.now) + " +0000",
                   GIT_AUTHOR_DATE=str(self.now) + " +0000")
        return subprocess.check_output(
            ["git", "-c", "user.name=fixture", "-c", "user.email=fixture@example.invalid",
             "-c", "core.hooksPath=/dev/null", *args], text=True, env=env).strip()

    def commit(self, *files, content="test"):
        for name in files:
            f = Path(name)
            f.parent.mkdir(parents=True, exist_ok=True)
            with f.open("a") as target:
                target.write(content + "\n")
        self.git("add", "-A")
        self.git("commit", "-qm", "测试")
        return self.git("rev-parse", "HEAD")

    def call(self, *args):
        with mock.patch.object(sys, "argv", ["batch", *args]), mock.patch.object(
                batch.time, "time", return_value=self.now):
            return capture(batch.main)

    def test_classification(self):
        for mode, files in [
                ("docs", ["docs/x.md"]), ("offline-docs", ["docs/a.md", "scripts/room-p7/a.py"]),
                ("style", ["app/web/src/pages/Robot.css"]),
                ("core", ["Tests/DSCoreTests/main.swift"]),
                ("full", ["scripts/validate-all.sh"]), ("full", ["Sources/DSCore/DSClient.swift"]),
                ("full", ["docs/b.md", "Tests/DSCoreTests/main.swift"]),
                ("full", ["app/web/src/pages/Operation.css"]), ("full", ["unknown"])]:
            self.assertEqual(mode, batch.classify(self.commit(*files)), files)
        self.assertEqual("full", batch.classify(self.commit(
            "app/web/src/pages/MacPage.tsx", content="triggerEstop()")))
        Path("docs/x.md").rename("docs/y.md")
        self.assertEqual("full", batch.classify(self.commit()))
        Path("docs/y.md").unlink()
        self.assertEqual("full", batch.classify(self.commit()))

    def test_threshold_and_deadline(self):
        page = "app/web/src/pages/MessagesPage.tsx"
        for i in range(4):
            head = self.commit(page)
            self.assertEqual(batch.decide(self.start, head, self.now, False),
                             ("ordinary", i+1, self.now + 14400))
        self.assertEqual("full", batch.decide(self.start, head, self.now, True)[0])
        self.assertEqual("ordinary", batch.decide(self.start, head, self.now + 14399, False)[0])
        self.assertEqual("full", batch.decide(self.start, head, self.now + 14400, False)[0])
        self.assertEqual("full", batch.decide(self.start, self.commit(page), self.now, False)[0])

    def test_unchecked_risk_not_hidden(self):
        self.commit("Sources/DSCoreFFI/Core.swift")
        head = self.commit("README.md")
        self.assertEqual("full", batch.decide(self.start, head, self.now, False)[0])
        self.assertEqual("full", batch.decide({}, head, self.now, False)[0])

    def test_restart_timer_and_forward_tip(self):
        self.assertEqual("full", self.call("begin", self.base, "--merge"))
        self.call("end", self.base, "full", self.base)
        head = self.commit("app/web/src/pages/CameraPage.tsx")
        self.assertEqual("ordinary", self.call("begin", head, "--merge"))
        self.call("end", head, "ordinary", head)
        self.assertEqual("idle", self.call("begin", head, "--merge"))
        self.assertEqual("60", self.call("watch", str(os.getpid())))
        self.now += 14400
        self.assertEqual(head + "\t" + str(self.work), self.call("watch", str(os.getpid())))
        self.assertEqual("full", self.call("begin", head, "--timer"))
        self.assertEqual("obsolete", self.call("begin", head, "--timer"))
        newer = self.commit("README.md")
        with self.assertRaises(RuntimeError):
            self.call("end", head, "full", newer)
        result = json.loads(self.call("status"))
        self.assertEqual(head, result["base"])
        self.assertEqual(newer, result["next_head"])

    def test_failed_flush_must_not_be_downgraded(self):
        self.call("begin", self.base, "--merge")
        self.call("end", self.base, "full", self.base)
        head = self.commit("app/web/src/pages/CameraPage.tsx")
        self.assertEqual("full", self.call("begin", head, "--flush"))
        newer = self.commit("README.md")
        self.assertEqual("full", self.call("begin", newer, "--merge"))
        with self.assertRaises(RuntimeError):
            self.call("end", head, "full", newer)
        self.assertEqual(newer, json.loads(self.call("status"))["head"])
        self.call("end", newer, "full", newer)
        self.assertEqual("docs", self.call("begin", self.commit("README.md"), "--merge"))

    def test_same_contract_only_and_owner_recovery(self):
        def enter(kind="full", head=self.base, host="one"):
            return capture(state.claim, self.work, os.getpid(), head, kind, host).split()
        # 隔离外层 validate-all.sh --fresh / --stable 导出的 MATCHSTICKS_DRIVER_STAION_PERF_OBSERVE_SECONDS=180
        # 及外部残留的 MDS_SMOKE_FLOAT，避免基准 enter() 与覆写为 180 时契约相同而假失败。
        base_env = {
            k: v for k, v in os.environ.items()
            if k not in ("MATCHSTICKS_DRIVER_STAION_PERF_OBSERVE_SECONDS", "MDS_SMOKE_FLOAT")
        }
        with mock.patch.dict(os.environ, base_env, clear=True):
            lead, run = enter()
            self.assertEqual("lead", lead)
            self.assertEqual(["follow", run], enter())
            with mock.patch.dict(os.environ, MATCHSTICKS_DS_WINDOWS_REF="beta",
                                 MATCHSTICKS_DS_LINUX_GITHUB_APPROVED="允许",
                                 MATCHSTICKS_DS_WINDOWS_WORKFLOW="full-validation.yml",
                                 MATCHSTICKS_DS_TEST_PORT_WAIT="14400",
                                 MATCHSTICKS_DS_BUILD_JOBS="4",
                                 MATCHSTICKS_DS_BUILD_NICE="10",
                                 CARGO_TARGET_DIR="/tmp/shared-cargo",
                                 PATH="/custom/a:" + os.environ.get("PATH", "")):
                self.assertEqual(["follow", run], enter())
            with mock.patch.dict(os.environ, MATCHSTICKS_DRIVER_STAION_PERF_OBSERVE_SECONDS="180"):
                lead180, run180 = enter()
                self.assertEqual("lead", lead180)
                self.assertEqual(["follow", run180], enter())
            with mock.patch.dict(os.environ, MATCHSTICKS_DRIVER_STAION_PERF_OBSERVE_SECONDS="60"):
                self.assertEqual("lead", enter()[0])
            with mock.patch.dict(os.environ, MDS_SMOKE_FLOAT="different"):
                self.assertEqual("lead", enter()[0])
            for kw in (dict(kind="core"), dict(head="0"*40), dict(host="two"),
                       dict(kind="fresh"), dict(kind="stable"), dict(kind="stable")):
                self.assertEqual("lead", enter(**kw)[0])
            state.finish(self.work, run, os.getpid(), 1)
            self.assertEqual("1", capture(state.status, self.work, run, self.base))
            new, run = enter()
            self.assertEqual("lead", new)
            owner = self.work / run / "owner.json"
            state.write(owner, dict(state.read(owner), start="上次启动"))
            with self.assertRaises(RuntimeError):
                state.status(self.work, run, self.base)
            self.assertEqual("lead", enter()[0])

    def test_attach_supersedes_older_beta_runner_only(self):
        self.assertEqual("full", self.call("begin", self.base, "--merge"))
        sleeper = subprocess.Popen(["/bin/sleep", "30"])
        self.addCleanup(lambda: (sleeper.terminate(), sleeper.wait()))
        self.assertEqual("", self.call("attach", self.base, str(sleeper.pid)))
        # 同 SHA 再 attach 不触发让位
        self.assertEqual("", self.call("attach", self.base, str(os.getpid())))
        db = json.loads(self.call("status"))
        self.assertEqual(sleeper.pid, db["runner"]["pid"])
        # 更新提交登记后 attach 返回旧执行者 pid/head/start
        newer = self.commit("Sources/DSCore/X.swift")
        self.assertEqual("full", self.call("begin", newer, "--merge"))
        superseded = self.call("attach", newer, str(os.getpid()))
        parts = superseded.split("\t")
        self.assertEqual(3, len(parts))
        self.assertEqual(str(sleeper.pid), parts[0])
        self.assertEqual(self.base, parts[1])
        self.assertTrue(parts[2])
        db = json.loads(self.call("status"))
        self.assertEqual(os.getpid(), db["runner"]["pid"])
        self.assertEqual(newer, db["runner"]["head"])
        # detach 只清自己的记录
        self.call("detach", str(sleeper.pid))
        self.assertIn("runner", json.loads(self.call("status")))
        self.call("detach", str(os.getpid()))
        self.assertNotIn("runner", json.loads(self.call("status")))


if __name__ == "__main__":
    Path(".build").mkdir(exist_ok=True)
    unittest.main(verbosity=2)
