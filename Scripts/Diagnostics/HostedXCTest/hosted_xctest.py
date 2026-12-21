# SPDX-FileCopyrightText: 2026 Mamontov Design
# SPDX-License-Identifier: GPL-3.0-only
"""Separate G/H from the candidate. No mode runs an existing product."""
from __future__ import annotations

from contextlib import contextmanager
import fcntl
import hashlib
import json
import os
from pathlib import Path
import pwd
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import uuid


def toolkit(expected=None):
    # No local import (including stale bytecode) before checking the supplied
    # digest. Only the prepare command may inspect an unapproved kit.
    here = Path(__file__).resolve().parent
    repo = here.parents[2]
    files = {"baseline.json", "HostObserver.swift.in", "HostedIsolationTests.swift.in",
             "candidate.json", "candidate.py", "CandidateObserver.swift.in", "CandidateIsolationTests.swift.in",
             "hosted_xctest.py", "prepare_host.py", "verify_product.py", "verify_results.py", "self_test.py"}
    if not sys.flags.isolated or not sys.dont_write_bytecode or {x.name for x in here.iterdir()} != files:
        raise ValueError("unexpected modules, caches or Python flags")
    hashes = {}
    for path in [*(here / x for x in files), repo / "Scripts/release-check.sh", repo / "Docs/Development/TestingGuide.md"]:
        info = path.lstat()
        if (not path.is_file() or path.resolve() != path or info.st_uid != os.getuid() or info.st_nlink != 1
                or info.st_mode & 0o022):
            raise ValueError("unsafe toolkit file " + path.name)
        hashes[str(path.relative_to(repo))] = hashlib.sha256(path.read_bytes()).hexdigest()
    actual = hashlib.sha256(json.dumps(hashes, sort_keys=True, separators=(",", ":")).encode()).hexdigest()
    if expected is not None and expected != actual:
        raise ValueError("unapproved toolkit or manifest")
    return hashes

# Isolated Python (-I -B) excludes the script directory as well as PYTHONPATH.
sys.path.insert(0, str(Path(__file__).resolve().parent))
try:
    CANDIDATE = sys.argv[1:2] and sys.argv[1].startswith("--hosted-candidate")
    if CANDIDATE:
        TOOLKIT = toolkit(None if sys.argv[1] == "--hosted-candidate-prepare" else sys.argv[2])
        import candidate
    import self_test
    from prepare_host import CANARY, HERE, REPO, REVISION, SESSION, Probe, identity, prepare, snapshot
    from verify_product import SWIFT, build_args, seal, verify
    from verify_results import (INITIAL, LOCK, PAYLOAD, SENTINEL, SNAPSHOT, STATE, XCODE, Evidence,
                                Incomplete, assess, check_discovery, conclude, decode, require,
                                projection, same, sha, test_args)
except Exception as error:
    print(json.dumps(dict(status="tool-error", code=2, stage="load", reason=str(error))), file=sys.stderr)
    sys.exit(2)

PATH = "/usr/bin:/bin:/usr/sbin:/sbin"
BUILDERS = {"xcodebuild", "swift-frontend", "swift-driver", "xctest", "XCTRunner", "ibtool",
            "actool", "clang", "clang++", "XCBuild", "ld", "swiftc"}
VERSION = "Xcode 27.0\nBuild version 27A266a"
STOP = None


class ToolError(Exception):
    pass


def interrupted(signum, frame):
    # Do not unwind between starting a child and waiting for it. Block the next
    # admission and keep the lock through exit checks even on an interrupted run.
    global STOP
    STOP = signum


def running():
    if STOP is not None:
        raise Incomplete("signal " + str(STOP))


def system(*args):
    return subprocess.check_output(args, env={"PATH": PATH}, close_fds=True, timeout=15, text=True).strip()


def processes(probe):
    owned, busy = [], []
    for line in system("/bin/ps", "-A", "-ww", "-o", "pid=,comm=").splitlines():
        pid, path = line.strip().split(None, 1)
        orphan = re.match(r"^(?:/private)?/tmp/Shatl-S00(?:-[12])?\.[^/]+/.+/Shatl\.app/Contents/MacOS/Shatl$", path)
        if Path(path).name in BUILDERS or orphan or path.endswith("-Runner.app/Contents/MacOS/XCTRunner"):
            busy.append(int(pid))
        if (str(probe.root) + "/" in path or str(probe.root)[8:] + "/" in path):
            owned.append(int(pid))
    return owned, busy


def idle(probe):
    owned, busy = processes(probe)
    require(not owned and not busy, f"active host or build processes: {owned + busy}")


def ended(probe, pids):
    deadline = time.monotonic() + 30
    while True:
        owned, _ = processes(probe)
        for pid in pids:
            require(pid > 1, "invalid PID")
            try:
                os.kill(pid, 0)  # Existence check only. Never signal a PID from the log.
            except ProcessLookupError:
                continue
            owned.append(pid)
        if not owned:
            return
        require(time.monotonic() < deadline, f"host still running: {owned}")
        time.sleep(0.2)


def lock_identity(fd, path):
    info = os.fstat(fd)
    require(not os.get_inheritable(fd) and identity(path) == (info.st_dev, info.st_ino, info.st_mode),
            "release-check lock replaced")


@contextmanager
def serial(temp):
    # /usr/bin/lockf 9 in the ordinary branch uses flock(2), not POSIX lockf.
    path = temp / "ShatlReleaseCheck.lock"
    fd = os.open(path, os.O_WRONLY | os.O_APPEND | os.O_CREAT | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600)
    try:
        while True:
            running()
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                time.sleep(0.25)
        lock_identity(fd, path)
        yield lambda: lock_identity(fd, path)
        lock_identity(fd, path)
    finally:
        try:
            fcntl.flock(fd, fcntl.LOCK_UN)
        finally:
            os.close(fd)


def write(path, value):
    path.write_text(json.dumps(value, indent=2, ensure_ascii=False, sort_keys=True) + "\n")


def environment(temp):
    user = pwd.getpwuid(os.getuid())
    return dict(PATH=PATH, DEVELOPER_DIR=XCODE, USER=user.pw_name, LOGNAME=user.pw_name,
                HOME=user.pw_dir, TMPDIR=str(temp) + "/", LANG="en_US.UTF-8", LC_ALL="en_US.UTF-8",
                GIT_TERMINAL_PROMPT="0", GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL="/dev/null")


def wait_command(child, timeout):
    try:
        child.wait(timeout=timeout)
        return True
    except subprocess.TimeoutExpired:
        # Only the fresh session we started. No signals to hosts identified
        # from a log or to other builds. Never drain an inherited pipe here.
        for sig in (signal.SIGTERM, signal.SIGKILL):
            if child.poll() is None and os.getpgid(child.pid) == child.pid:
                try:
                    os.killpg(child.pid, sig)
                except ProcessLookupError:
                    pass
            try:
                child.wait(timeout=15)
                return False
            except subprocess.TimeoutExpired:
                continue
        raise ToolError("child did not exit")


def guard_command(p, mode, argv, label, launch, cwd):
    """Exact outer allowlist. In particular build-for-testing never implies enumeration."""
    require(mode in ("prepare", "build", "run") and p.candidate and argv, "wrong candidate stage")
    if launch is not None or label in ("discovery", "run"):
        require(mode == "run" and label in ("discovery", "run") and launch is not None and cwd is None
                and argv == ["/usr/bin/xcodebuild", *test_args(p.root, label == "discovery")],
                "candidate entry forbidden")
    elif argv[0] == "/usr/bin/git":
        require(label is None and cwd is None and argv[1:] == ["archive", "--format=tar", REVISION],
                "unapproved archive")
    else:
        require(mode != "prepare", "offline preparation only")
        if argv[0] == "/usr/bin/xcodebuild":
            args = build_args(p)
            allowed = {"version": ["-version"],
                       "build": ["build-for-testing", *args, "-resultBundlePath", str(p.root / "Build.xcresult")],
                       "settings": ["build-for-testing", "-showBuildSettings", "-json", *args]}
            require(cwd is None and argv[1:] == allowed.get(label), "unapproved Xcode command")
        elif argv[0] == SWIFT:
            from candidate import native_command
            sources = sorted(str(f) for f in (p.derived / "Native/source").rglob("*.swift"))
            require(cwd == p.derived / "Native/objects" and argv == native_command(p, label, sources),
                    "unexpected Swift action")
        elif argv[0] == "/usr/bin/xcrun":
            require(mode == "run" and label in ("summary", "tests") and
                    argv[1:-1] == ["xcresulttool", "get", "test-results", label, "--path"] and
                    Path(argv[-1]).parent.parent == p.root, "unexpected postprocessing")
        else:
            require(label is None and cwd is None and
                    argv[0] in ("/usr/bin/codesign", "/usr/bin/nm", "/usr/bin/otool"), "unexpected tool")


class Session:
    def __init__(self, p, env, lock_check, tools=None, overlay=None):
        self.p, self.env, self.lock_check = p, env, lock_check
        self.stage = "prepare"
        self.steps = {}
        self.pids = []
        self.product = None
        self.failure = None
        self.root_id = identity(p.root, directory=True, private=True)
        self.tools = snapshot(HERE) if tools is None else tools
        self.inputs = None
        self.owned = {}
        self.permit = None
        self.cleanup = {}
        self.discovery = None
        self.overlay = overlay
        self.proof = None
        self.bound = {}
        self.tests = None
        self.permits = []
        require(p.candidate == (overlay is not None), "mixed probe and candidate")

    def check_root(self):
        require(identity(self.p.root, directory=True, private=True) == self.root_id,
                "run directory replaced")

    def make_tree(self, folder):
        self.check_root()
        folder.mkdir(mode=0o700)
        self.owned[folder] = identity(folder, directory=True, private=True)

    def command(self, *args, stderr=False, label=None, launch=None, timeout=60, cwd=None):
        running()
        self.lock_check()
        self.check_root()
        p = self.p
        argv = [str(x) for x in args]
        if self.overlay:
            guard_command(self.p, self.overlay.mode, argv, label, launch, cwd)
        env = self.env.copy()
        if launch is not None:
            env.update({"TEST_RUNNER_" + key: v for key, v in p.environment.items() if key != "TERM"})
        if label:
            idle(p)
            require(label not in self.steps, "repeated operation")
            self.stage = label
            self.steps[label] = dict(args=argv, start=time.time())
            write(p.root / "commands.json", self.steps)
            print(label, flush=True)
        if cwd is None:
            cwd = p.source if p.source in self.owned else REPO
        log = (p.root / (label + ".log")).open("x+b") if label else tempfile.TemporaryFile(dir=p.root)
        with log, tempfile.TemporaryFile(dir=p.root) as errors:
            if launch is not None:
                self.admit(label, launch)
            self.lock_check()
            running()
            child = subprocess.Popen(argv, cwd=cwd, env=env, close_fds=True, start_new_session=True,
                                     stdin=subprocess.DEVNULL, stdout=log,
                                     stderr=subprocess.STDOUT if label else errors)
            finished = wait_command(child, timeout)
            log.seek(0)
            errors.seek(0)
            out, err = log.read(), errors.read()
        self.check_root()
        if label:
            self.steps[label].update(end=time.time(), code=child.returncode, timeout=not finished, logSHA256=sha(out))
            write(p.root / "commands.json", self.steps)
            if child.returncode != 0 and label in ("build", "run", "discovery"):
                self.failure = label
        if not finished:
            raise ToolError("timeout: " + argv[0])
        if child.returncode and label != "run":
            reason = label + ".log" if label else (err or b"").decode(errors="replace")[:500]
            raise ToolError(f"{argv[0]} exited {child.returncode}: {reason}")
        if launch is None:
            running()
        return err if stderr else out

    def profile(self, stage, text=None):
        p = self.p
        self.check_root()
        require(identity(p.profile, directory=True, private=True) == self.profile_id, "profile replaced")
        files = snapshot(p.profile, private=stage != "post")
        require(INITIAL <= files.keys(), "missing profile data")
        for name in INITIAL:
            require(files[name][:3] == self.initial[name][:3], "profile object replaced")
        sibling = p.root / "SiblingCanary"
        require(files["seal"][-1] == sha(p.identifier.encode()) and files[SENTINEL][-1] == sha(SESSION)
                and identity(sibling, private=True) == self.canary and sibling.read_bytes() == CANARY,
                "changed marker or sentinel")
        if stage != "post":
            # A host's EACCES is meaningful only if the parent can still open
            # this artificial sibling both for reading and for writing.
            fd = os.open(sibling, os.O_WRONLY | os.O_NOFOLLOW | os.O_CLOEXEC | os.O_NONBLOCK)
            try:
                info = os.fstat(fd)
                require((info.st_dev, info.st_ino) == self.canary[:2], "changed write control")
            finally:
                os.close(fd)
            require(set(files) == INITIAL, "activity before execution")
        if text is not None:
            require(files["events.tsv"][-1] == sha(text.encode()), "unexpected host activity")
        return files

    def inputs_unchanged(self):
        p = self.p
        self.check_root()
        for folder, original in self.owned.items():
            require(identity(folder, directory=True, private=True) == original, "build tree replaced")
        require(snapshot(HERE) == self.tools, "verification code changed")
        if self.overlay:
            self.overlay.recheck()
            require(toolkit(self.overlay.kit) == self.overlay.toolkit, "toolkit replaced")
            require(sha(candidate.read_at(p.root, "inputs.json", private=True)[0]) == self.overlay.input_record,
                    "input manifest changed")
        require(snapshot(p.source) == self.inputs, "changed build inputs")
        require((p.root / "Probe.plist").read_bytes() == self.plist and
                (p.root / "Probe.entitlements").read_bytes() == self.entitlements,
                "changed build configuration")

    def check_logs(self):
        root = self.p.root
        require(same(decode((root / "commands.json").read_bytes()), self.steps), "changed command record")
        for name, step in self.steps.items():
            if "end" in step:
                path = root / (name + ".log")
                identity(path, private=True)
                require(sha(path.read_bytes()) == step["logSHA256"], "changed " + name + " log")

    def build(self):
        p = self.p
        idle(p)
        offline = self.overlay and self.overlay.mode == "prepare"
        if not offline:
            require(system("/usr/bin/uname", "-m") == "arm64" and
                    system("/usr/bin/sw_vers", "-buildVersion") == "26B131", "unreviewed platform")
            require(self.command("/usr/bin/xcodebuild", "-version", label="version").decode().strip() == VERSION,
                    "unreviewed Xcode")
        self.stage = "prepare"
        archive = self.command("/usr/bin/git", "archive", "--format=tar", REVISION)
        self.make_tree(p.source)
        self.inputs = prepare(p, archive, self.overlay)
        self.make_tree(p.derived)
        self.profile_id = identity(p.profile, directory=True, private=True)
        self.initial = snapshot(p.profile, private=True)
        self.canary = identity(p.root / "SiblingCanary", private=True)
        self.plist = (p.root / "Probe.plist").read_bytes()
        self.entitlements = (p.root / "Probe.entitlements").read_bytes()
        self.profile("build", "")
        self.inputs_unchanged()
        if self.overlay:
            candidate.seal_evidence(p.root, self.bound, candidate.SOURCE_PROOFS)
        if offline:
            return
        args = build_args(p)
        self.command("/usr/bin/xcodebuild", "build-for-testing", *args,
                     "-resultBundlePath", p.root / "Build.xcresult", label="build", timeout=600)
        self.profile("settings", "")
        self.inputs_unchanged()
        self.command("/usr/bin/xcodebuild", "build-for-testing", "-showBuildSettings", "-json",
                     *args, label="settings")
        self.stage = "seal"
        self.inputs_unchanged()
        self.profile("seal", "")
        require(snapshot(p.root / "Build.xcresult"), "no build result")
        self.product = seal(p, self.command)
        verify(p, self.command, self.product, "seal")
        self.profile("seal", "")
        if self.overlay:
            candidate.seal_evidence(p.root, self.bound, candidate.SEAL_PROOFS)
            self.stage = "native"
            self.overlay.native = candidate.compile_native(p, self.overlay, self.command)
            self.stage = "compare"
            self.inputs_unchanged()
            self.profile("seal", "")
            self.proof = self.compare()
        print("Проверены продукт, полномочия и 12 методов", flush=True)

    def compare(self):
        from verify_product import compare_inputs
        self.check_logs()
        candidate.seal_evidence(self.p.root, self.bound, candidate.SEAL_PROOFS | {"typecheck.log", "compile.log"})
        current = compare_inputs(self.p, self.overlay, self.steps, self.product)
        self.overlay.require_same_build(self.p, current)
        if self.proof is not None:
            candidate.compare_build(self.proof, current)
        return current

    def verify_unexecuted(self):
        self.inputs_unchanged()
        files = self.profile("before-cleanup", "")
        expected = [] if self.overlay.mode == "prepare" else list(candidate.BUILD_STEPS)
        require(list(self.steps) == expected and all(v["code"] == 0 and not v["timeout"]
                for v in self.steps.values()) and all(a["end"] <= b["start"]
                for a, b in zip(self.steps.values(), list(self.steps.values())[1:])), "invalid control stages")
        require(files == self.initial and not self.permits and not self.pids and self.permit is None
                and not any(os.path.lexists(self.p.root / name) for name in
                            ("Profile/permit", "Discovery.xcresult", "Tests.xcresult", "discovery.json")),
                "execution in non-running stage")
        if expected:
            self.compare()
            candidate.seal_evidence(self.p.root, self.bound, candidate.COMMON_PROOFS)
            for name in expected:
                require(not re.search(rb"(?m)^S00 |\bShatl\[\d+:|Test (Case|Suite) '",
                                     (self.p.root / (name + ".log")).read_bytes()), "host activity")
        idle(self.p)
        self.cleanup["unchangedProfile"] = True

    def admit(self, name, previous):
        p = self.p
        if self.overlay:
            require(self.overlay.mode == "run" and self.proof and
                    self.permits + [name] == ["discovery", "run"][:len(self.permits)+1],
                    "no permission to enter candidate")
            self.compare()
        self.inputs_unchanged()
        self.check_logs()
        if name == "run":
            self.confirm_discovery()
        require(snapshot(p.products) == self.product.files, "product changed before entry")
        self.profile(name, previous)
        idle(p)
        self.lock_check()
        running()
        with (p.profile / "permit").open("x") as ticket:
            info = os.fstat(ticket.fileno())
            self.permit = info.st_dev, info.st_ino, info.st_mode
            ticket.write(p.identifier + "." + name)
        self.permits.append(name)

    def revoke(self):
        """Remove only this session's unused permit, even on an interrupted command."""
        p = self.p
        self.check_root()
        require(identity(p.profile, directory=True, private=True) == self.profile_id, "profile replaced")
        permit = p.profile / "permit"
        if os.path.lexists(permit):
            require(identity(permit, private=True) == self.permit, "foreign permit")
            permit.unlink()
            self.cleanup["unusedPermitRevoked"] = True
        self.permit = None

    def journal(self):
        self.check_root()
        path = self.p.profile / "events.tsv"
        require(identity(self.p.profile, directory=True, private=True) == self.profile_id and
                identity(path, private=True) == self.initial["events.tsv"][:3], "journal replaced")
        return path.read_text()

    def confirm_discovery(self):
        p = self.p
        catalog, log, prefix, result = self.discovery
        require(snapshot(p.root / "Discovery.xcresult") == result, "discovery result changed")
        for name, value in (("discovery.json", catalog), ("discovery.log", log), ("discovery-events.tsv", prefix)):
            path = p.root / name
            identity(path)
            require(path.read_text() == value, "changed " + name)

    def launch(self, discovery, previous):
        p = self.p
        require(not self.overlay or self.overlay.mode == "run", "execution forbidden")
        name = "discovery" if discovery else "run"
        self.stage = "verify-" + name
        self.inputs_unchanged()
        self.profile(name, previous)
        verify(p, self.command, self.product, name)
        output = self.command("/usr/bin/xcodebuild", *test_args(p.root, discovery),
                              label=name, launch=previous, timeout=180)
        self.revoke()
        require(not self.cleanup.get("unusedPermitRevoked"), "host did not consume its one-use permit")
        journal = self.journal()
        require(journal.startswith(previous), "replaced journal")
        rows = journal[len(previous):].splitlines()
        pids = journal_pids(rows)
        ended(p, pids)
        require(len(pids) == 1 and pids[0] not in self.pids, "missing or repeated host")
        self.pids.extend(pids)
        idle(p)
        running()
        return output.decode(), journal

    def result_view(self, bundle, original, view):
        # On 27A266a even "get" creates a SQLite index. Never allow a previous
        # query's index to supply evidence for the next one, or edit the source.
        require({name.split("/")[0] for name in original} == {"Info.plist", "Data"},
                "unexpected or previously indexed result")
        with tempfile.TemporaryDirectory(dir=self.p.root) as folder:
            copy = Path(folder) / "Tests.xcresult"
            shutil.copytree(bundle, copy, symlinks=True)
            before = snapshot(copy)
            require({k: v[-1] for k, v in before.items()} == {k: v[-1] for k, v in original.items()},
                    "inconsistent result copy")
            raw = self.command("/usr/bin/xcrun", "xcresulttool", "get", "test-results",
                               view, "--path", copy, label=view)
            after = snapshot(copy)
            require(after.keys() - before.keys() == {"database.sqlite3"} and
                    all(after.get(k) == v for k, v in before.items()), "unexpected result mutation")
            with (copy / "database.sqlite3").open("rb") as index:
                require(index.read(16) == b"SQLite format 3\0", "bad result index")
            return decode(raw)

    def execute(self):
        p = self.p
        self.build()
        if self.overlay and self.overlay.mode != "run":
            self.verify_unexecuted()
            return None
        discovery_log, prefix = self.launch(True, "")
        self.stage = "validate-discovery"
        self.profile("run", prefix)
        identity(p.root / "discovery.json")
        raw = (p.root / "discovery.json").read_text()
        catalog = decode(raw)
        check_discovery(p.root, self.steps["discovery"]["code"], catalog, discovery_log, prefix, candidate=p.candidate)
        result = snapshot(p.root / "Discovery.xcresult")
        require(result, "no discovery result")
        (p.root / "discovery-events.tsv").write_text(prefix)
        self.discovery = raw, discovery_log, prefix, result
        print("Перечисление и выход первого процесса подтверждены", flush=True)
        log, events = self.launch(False, prefix)
        self.stage = "verify-post"
        self.inputs_unchanged()
        self.profile("post", events)
        verify(p, self.command, self.product, "post")
        if self.overlay:
            self.compare()
            require(self.permits == ["discovery", "run"], "missing separate candidate permits")
        self.stage = "results"
        bundle = p.root / "Tests.xcresult"
        tests = snapshot(bundle)
        require(tests, "no test result")
        exported = {view: self.result_view(bundle, tests, view) for view in ("summary", "tests")}
        self.confirm_discovery()
        require(snapshot(bundle) == tests, "result bundle changed")
        self.check_logs()
        record = {key: sha(json.dumps(value, sort_keys=True).encode())
                  for key, value in (("discovery", result), ("tests", tests))}
        run = self.steps["run"]
        pre = list(candidate.BUILD_STEPS) if self.overlay else ["version", "build", "settings"]
        require(list(self.steps) == pre + ["discovery", "run", "summary", "tests"]
                and all(a["end"] <= b["start"] for a, b in zip(self.steps.values(), list(self.steps.values())[1:])),
                "missing or overlapping commands")
        data = Evidence(p.root, self.steps["discovery"]["code"], catalog, discovery_log, prefix,
                        run["code"], log, events, exported["tests"], exported["summary"],
                        (run["start"], run["end"]), self.cleanup, candidate=p.candidate)
        if self.overlay:
            self.tests = tests
            data.projection = projection(data)
            record.update(kit=self.overlay.kit, proof=candidate.digest(self.proof), host=p.identifier,
                          projections=data.projection, commands=candidate.digest(self.steps),
                          exports={key: dict(bundle=record["tests"], raw=self.steps[key]["logSHA256"],
                                             decoded=data.projection[key]) for key in ("summary", "tests")})
        write(p.root / "results.json", record)
        if self.overlay:
            candidate.seal_evidence(p.root, self.bound, candidate.RUN_PROOFS)
            require(same(decode((p.root / "results.json").read_bytes()), record), "lost result binding")
        return data

    def confirm_run(self):
        self.overlay.recheck()
        self.check_logs()
        self.confirm_discovery()
        require(snapshot(self.p.root / "Tests.xcresult") == self.tests, "replaced test results")
        return candidate.seal_evidence(self.p.root, self.bound, candidate.RUN_PROOFS)

    def teardown(self, data):
        p = self.p
        self.check_root()
        self.cleanup.update(stage=self.stage, active=None, discarded=[], permitAbsent=False)
        try:
            if self.inputs is not None:
                self.revoke()
                self.pids = list(dict.fromkeys(self.pids + journal_pids(self.journal().splitlines())))
        finally:
            # Process checks must still run after a damaged journal or lost ticket.
            self.cleanup.update(observedPIDs=self.pids, permitAbsent=not os.path.lexists(p.profile / "permit"))
            ended(p, self.pids)
            idle(p)
            self.cleanup.update(pidsExited=self.pids, active=[])
        if self.inputs is not None:
            files = self.profile("post")
            self.cleanup.update(files={k: v[-1] for k, v in files.items()}, sentinelsIntact=True)
            check_lock(p, files, self.pids, required=data is not None)
            self.cleanup["lockReacquiredAndReleased"] = [LOCK] if LOCK in files else []
            if data is not None:
                check_fixtures(p, files)
                self.cleanup["fixturesVerified"] = True
        self.lock_check()
        # Keep the private logs, controlled data and xcresults, never another
        # launchable copy. Only these two fresh build trees are disposable.
        for folder, original in reversed(self.owned.items()):
            self.check_root()
            discard_build_tree(p, folder, original)
            self.cleanup["discarded"].append(folder.name)
        idle(p)
        require(self.cleanup["permitAbsent"], "pending permit")


def journal_pids(rows):
    values = []
    for line in rows:
        pid = line.split("\t", 1)[0]
        require(re.fullmatch(r"[1-9]\d{0,8}", pid), "invalid journal PID")
        values.append(int(pid))
    return list(dict.fromkeys(values))


def check_lock(p, files, pids, required=True):
    # A failed second entry can stop before test02 ever tries the artificial lock.
    locks = {k for k in files if k.endswith("Shatl.lock")}
    require(locks <= {LOCK} and (not required or LOCK in locks), "missing or unexpected synthetic lock")
    if LOCK in files:
        require(len(pids) == 2, "no confirmed synthetic lock owner")
        path = p.profile / LOCK
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            info = os.fstat(fd)
            require(files[LOCK][:2] == (info.st_dev, info.st_ino), "lock identity changed")
            require(same(decode(os.read(fd, 4096)), dict(isClosing=False, processIdentifier=pids[1],
                                                         bundlePath="third")), "wrong lock owner")
            fcntl.flock(fd, fcntl.LOCK_UN)
        finally:
            os.close(fd)
        require(sha(path.read_bytes()) == files[LOCK][-1], "lock changed on release")


def check_fixtures(p, files):
    require(set(files) == INITIAL | {LOCK, SNAPSHOT, PAYLOAD, STATE}, "unexpected synthetic files")
    session = decode((p.profile / SNAPSHOT).read_bytes())
    require(set(session) == {"schemaVersion", "torrents", "savedAt"} and
            session["schemaVersion"] == 5 and session["torrents"] == [], "synthetic snapshot")
    require(same(decode((p.profile / PAYLOAD).read_bytes()),
                 dict(app_version="test", install_id="synthetic-s00", launch_count=1, locale="en", week="2023-W46")),
            "synthetic payload")
    require(same(decode((p.profile / STATE).read_bytes()), dict(anonymousInstallID="synthetic-s00",
                 currentWeek="2023-W46", lastPayloadGeneratedAt=721692800, launchCount=1)),
            "synthetic telemetry state")


def discard_build_tree(p, folder, original):
    require(shutil.rmtree.avoids_symlink_attacks and folder in (p.derived, p.source), "unsafe cleanup")
    device = identity(p.root, directory=True, private=True)[0]
    require(identity(folder, directory=True, private=True) == original and original[0] == device
            and not os.path.ismount(folder), "replaced or mounted tree")
    for path in folder.rglob("*"):
        info = path.lstat()
        require(info.st_dev == device and info.st_uid == os.getuid() and not path.is_symlink()
                and path.suffix != ".xcresult" and path.name != "Shatl.lock", "unexpected build tree entry")
    require(identity(folder, directory=True, private=True) == original, "tree changed during cleanup")
    shutil.rmtree(folder)
    require(not os.path.lexists(folder), "incomplete build cleanup")


def failure(error, stage):
    status = "incomplete" if isinstance(error, (Incomplete, FileNotFoundError)) else "tool-error"
    return dict(status=status, code=2, stage=stage, reason=f"{type(error).__name__}: {error}")


def controls():
    try:
        return self_test.run(guard_command)
    except Exception as error:
        raise ToolError(f"self-test failed: {error}") from error


def git_read(*args):
    return subprocess.check_output(["/usr/bin/git", "--no-optional-locks", "--no-replace-objects",
                                    "-c", "core.fsmonitor=false", "-c", "core.untrackedCache=false",
                                    "-c", "core.hooksPath=/dev/null", *args], cwd=REPO, timeout=30,
                                   env=dict(PATH=PATH, GIT_CONFIG_GLOBAL="/dev/null", GIT_CONFIG_NOSYSTEM="1",
                                            GIT_TERMINAL_PROMPT="0"), close_fds=True)


def control_report(session):
    overlay, p, cleanup = session.overlay, session.p, session.cleanup
    overlay.recheck()
    require(not session.permits and not session.pids and cleanup["unchangedProfile"] is True and
            cleanup["active"] == [] and cleanup["observedPIDs"] == cleanup["pidsExited"] == [] and
            cleanup["sentinelsIntact"] is True and not cleanup.get("unusedPermitRevoked") and
            not cleanup["cleanupError"] and cleanup["released"] and cleanup["permitAbsent"] and
            cleanup["discarded"] == ["DerivedData", "source"] and
            session.profile("discarded", "") == session.initial, "unconfirmed non-executing run")
    report = dict(status="prepared", code=0, completed=True, name=p.root.name, bundle=p.identifier,
                  kit=overlay.kit, normalized=overlay.normalized, overlay=overlay.overlaySHA,
                  steps=list(session.steps), permits=[], pids=[],
                  cleanup={k: cleanup[k] for k in ("active", "discarded", "permitAbsent", "released", "unchangedProfile")})
    if overlay.mode == "build":
        session.check_logs()
        require(set(session.bound) == candidate.COMMON_PROOFS, "unsealed control evidence")
        evidence = candidate.seal_evidence(p.root, session.bound, candidate.BUILD_PROOFS)
        require(same(decode((p.root / "teardown.json").read_bytes()), cleanup), "changed cleanup report")
        report.update(status="build-verified", mode="build", native=overlay.native, proof=session.proof,
                      proofSHA256=candidate.digest(session.proof), evidence=evidence)
        candidate.validate_receipt(report, p.root.name, overlay.kit)
    return report


def probe(overlay=None):
    os.umask(0o077)
    require(os.getuid() == os.geteuid() != 0, "run as the desktop user")
    temp = Path(system("/usr/bin/getconf", "DARWIN_USER_TEMP_DIR"))
    require(temp.is_absolute(), "user temporary directory unavailable")
    temp = temp.resolve(strict=True)
    identity(temp, directory=True)
    for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(sig, interrupted)
    tools = snapshot(HERE)
    data = session = None
    report, cleanup_error = {}, None
    released = False
    try:
        with serial(temp) as locked:
            running()
            require(snapshot(HERE) == tools, "tools changed while waiting for the lock")
            if overlay:
                overlay.recheck()
                require(toolkit(overlay.kit) == overlay.toolkit, "changed tools before start")
            prefix = "Shatl-S00-2." if overlay else "Shatl-S00-1."
            p = Probe(Path(tempfile.mkdtemp(dir="/private/tmp", prefix=prefix)),
                      "local.shatls00.probe" + uuid.uuid4().hex, candidate=bool(overlay))
            session = Session(p, environment(temp), locked, tools, overlay)
            print("Папка отчёта", p.root, flush=True)
            write(p.root / "tool.json", dict(revision=REVISION, files={k: v[-1] for k, v in session.tools.items()}))
            try:
                session.stage = "self-test"
                write(p.root / "self-test.json", controls())
                if overlay:
                    candidate.seal_evidence(p.root, session.bound, {"tool.json", "self-test.json"})
                session.stage = "prepare"
                data = session.execute()
                session.stage = "measurement"
                # Never publish this provisional measurement as a final verdict.
                if data is not None:
                    report = assess(data, provisional=True)
                else:
                    report = dict(status="incomplete", code=2, awaitingCleanup=True)
            except Exception as exc:
                report = failure(exc, session.stage)
            finally:
                try:
                    session.teardown(data)
                except Exception as exc:
                    cleanup_error = f"{type(exc).__name__}: {exc}"
        released = True
    except Exception as exc:
        if session is None:
            raise
        if report.get("code") != 1:
            report = failure(exc, "lock or verification")
        else:
            report.update(status="incomplete", lockError=str(exc))
    session.check_root()
    session.cleanup.update(released=released, cleanupError=cleanup_error)
    write(p.root / "teardown.json", session.cleanup)
    if data is not None and released and report["status"] != "tool-error":
        report = conclude(data, report)
        if overlay:
            try:
                report["evidence"] = session.confirm_run()
                require(same(decode((p.root / "teardown.json").read_bytes()), session.cleanup), "changed cleanup report")
            except Exception as exc:
                report.update(status="incomplete", code=report["code"] or 2, reason=str(exc))
    if cleanup_error:
        report["cleanupError"] = cleanup_error
    if STOP:
        report.update(status="incomplete", signal=STOP, code=report["code"] or 2)
    if session.failure:
        report.update(code=1, failedCommand=session.failure, rawCode=session.steps[session.failure]["code"])
    if report.pop("awaitingCleanup", False) and not STOP and not cleanup_error and released:
        try:
            report = control_report(session)
        except Exception as exc:
            report = failure(exc, "control report")
    if data is None and report["status"] not in ("prepared", "build-verified"):
        report["completed"] = False
    elif data is not None:
        report["completed"] = report["status"] in ("passed", "violation", "reproduced")
    if overlay:
        report.update(kit=overlay.kit, mode=overlay.mode)
        if overlay.mode == "run":
            report.update(control=overlay.receipt, proof=session.proof, permits=session.permits,
                          native=overlay.native, proofSHA256=candidate.digest(session.proof))
    write(p.root / "verdict.json", report)
    titles = {"passed": "ПРОЙДЕНО в пределах размещённого профиля",
              "prepared": "Проверены исходники без сборки",
              "build-verified": "Проверена сборка без исполнения хоста. Для запуска требуется отдельное согласование",
              "reproduced": "ВОСПРОИЗВЕДЕНО нарушение G/H. M35 не пройден",
              "violation": "ОШИБКА изоляции. M35 не пройден",
              "incomplete": "НЕ ПРОВЕРЕНО полностью", "tool-error": "ОТКАЗ ИНСТРУМЕНТА"}
    message = titles[report["status"]] + "\n" + json.dumps(report, indent=2, ensure_ascii=False)
    (p.root / "summary.txt").write_text(message + "\n")
    if overlay and session.proof:
        print(titles[report["status"]], "SHA-256 отчёта", sha((p.root / "verdict.json").read_bytes()))
        print(json.dumps({k: v for k, v in report.items() if k not in ("proof", "evidence", "native")}, ensure_ascii=False))
    else:
        print(message)
    return report["code"]


def main(args):
    if args == ["--hosted-probe-self-test"]:
        print(json.dumps(controls(), sort_keys=True))
        return 0
    if args == ["--hosted-probe"]:
        return probe()
    if CANDIDATE:
        modes = {"--hosted-candidate-prepare": ("prepare", 1), "--hosted-candidate-build": ("build", 2),
                 "--hosted-candidate": ("run", 4)}
        mode, count = modes.get(args[0], (None, 0))
        require(len(args) == count and mode, "unknown or mixed candidate options")
        os.nice(12)
        overlay = candidate.Candidate(mode, TOOLKIT, git_read, args[2:] if mode == "run" else None)
        return probe(overlay)
    raise Incomplete("unknown or mixed hosted profile")


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except Exception as exc:
        print(json.dumps(failure(exc, "driver"), ensure_ascii=False), file=sys.stderr)
        sys.exit(2)
