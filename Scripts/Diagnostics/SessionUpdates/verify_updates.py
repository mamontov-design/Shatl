#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 Mamontov Design
# SPDX-License-Identifier: GPL-3.0-only
"""S03.1 only. Separate approvals: prepare, compile, inspect, run.
A matching baseline includes known losses. It does not certify a fix.
"""
import base64
import contextlib
import errno
import fcntl
import hashlib
import json
import math
import os
from pathlib import Path
import re
import select
import signal
import stat
import subprocess
import sys
import tempfile
import time


HERE = Path(__file__).resolve().parent
REPO = HERE.parents[2]
DEV = Path("/Applications/Xcode.app/Contents/Developer")
BIN = DEV / "Toolchains/XcodeDefault.xctoolchain/usr/bin"
SDK = DEV / "Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk"
SANDBOX = "/usr/bin/sandbox-exec"
DYLD = "/System/Library/Sandbox/Profiles/dyld-support.sb"
SESSION = "ApplicationSupport/Session"
LIVE = "live/" + SESSION + "/session.json"
SOURCES = """e86248eb9929d272e3ff2f912a961a1e86344c1d76bc153e611cc88e3b44a8a6 App/Core/Persistence/DataDirectories.swift
d88b9a8b92fe5ef6e297201477800692665ea6c3ff9f71748d486b123ae18e4e App/Core/Persistence/TorrentArchiveStore.swift
38146398cde89cd2c48614a94f82752b766fa8b992b07e311bf3b73a73d038b3 App/Core/Persistence/BookmarkStore.swift
acf3ebb46eb487e5216e3e0836aabe8093bf7aead22d9c7047c392a68a4317d8 App/Core/Persistence/ResumeDataStore.swift
4e7b63266a8f71060ac8d637b400957fc4c96ac7c406aab11bd3f06e6c407a52 App/Core/Persistence/SessionArtifactInspection.swift
4a9dbf272b7d4a31fa10a85e0cf109d1eda7faf9b41270c464f739851d9dcec7 App/Core/Persistence/Session/SessionStore.swift
969e80e5024b207e8b81ecdb03483ad746d310056874cd9e35fb892ac9e73d6a App/Core/Persistence/Session/SessionSnapshot.swift
26ce332462b38621e08af2a264d482a22c7f1f21b0608c38057312e0f90a0c72 App/Core/Persistence/Session/SessionRestoreEntry.swift
9a4a4d9a19da7379309fca464694c58c0b9013abcbf27fb9db385b5e14faa0a2 App/Core/Torrents/Models/TorrentMetrics.swift
3143af4e98adf2f7b972f940888df9f84faea00eea7f7f2ed2a10f9527d3173a App/Core/Filesystem/Payload/TorrentPathSafety.swift
8e5b6ea233b809c8516e9518bb97fcadbfd5e33c2a096fd1736b0411ebcff879 App/Core/Filesystem/Payload/MaterializedSelectionFootprint.swift
3dbfb24f469260a8d585fa90e82a25edf887f170cbfeccb6c0eb6e508a01bad1 App/Core/Errors/TorrentPersistentIssue.swift
18a33dfe9e41ac66f22a2af921b4688afd855559da2352ef9c66dcabf8aefd9d App/Core/Errors/TorrentErrorState.swift
88916e1ba1217c7c03958d25e60968942352fc568d243198889e2ec1662f0d95 App/Core/Torrents/Models/TorrentRecord.swift
1ed8b42c2a270411ac30a9fbe604328ab8e834bb2ab8ec3fdbff811125a0e8b3 App/Core/Torrents/Models/TorrentStatus.swift
d2a765dae66b68812d15ecbf203d6345176080b561dd4978d2cb1dcca1080292 App/Core/Torrents/Presentation/TorrentBehaviorPresentation.swift
e8c9c09488532de28bc94aa8fddef06e8991fb87c8bcb8d0f47c615a585f5a31 App/Core/Filesystem/Space/DiskSpaceCheck.swift"""
CLIPS = {
    "TorrentRecord.swift": ([(1, 39), (43, 65), (160, 160)], "02b1cf9bc6e6592b55a82531599219ccce1c4e47046d340af713da031a1d1209"),
    "TorrentStatus.swift": ([(1, 13), (59, 59)], "3072ded01117d5d65d81ae780ac19849894722ef96e703747f9aaf41da1fc248"),
    "TorrentBehaviorPresentation.swift": ([(1, 24)], "5bb450cc5a9a5d99b3481014238dec429b8a34135e8e1a40cc932f3291d7d71f"),
    "DiskSpaceCheck.swift": ([(1, 16), (111, 111)], "451d23b9fe8a75da594c4bb2ea54955c66c760da012b32d5c45acbad7b11beb9"),
}
FLAGS = ["-swift-version", "6", "-strict-concurrency=complete", "-default-isolation", "MainActor",
         "-enable-upcoming-feature", "MemberImportVisibility", "-enable-upcoming-feature",
         "InferIsolatedConformances", "-enable-upcoming-feature", "NonisolatedNonsendingByDefault",
         "-target", "arm64-apple-macosx26.0", "-sdk", str(SDK), "-parse-as-library",
         "-module-name", "SessionUpdates", "-Onone", "-j1", "-num-threads", "1",
         "-whole-module-optimization", "-profile-generate", "-profile-coverage-mapping"]


def require(condition, reason):
    if not condition:
        raise RuntimeError(reason)


def sha(data):
    return hashlib.sha256(data).hexdigest()


def encode(value):
    return (json.dumps(value, sort_keys=True, separators=(",", ":"), allow_nan=False) + "\n").encode()


def decode(data):
    def unique(items):
        obj = dict(items)
        require(len(obj) == len(items), "duplicate JSON key")
        return obj
    return json.loads(data, object_pairs_hook=unique)


def put(path, data):
    raw = data if isinstance(data, bytes) else encode(data)
    with path.open("xb") as f:
        f.write(raw)
    return sha(raw)


def sources():
    files = {}
    for pair in SOURCES.splitlines():
        digest, path = pair.split()
        source = REPO / path
        require(source.resolve(strict=True) == source, path)
        data = source.read_bytes()
        require(sha(data) == digest, "source drift " + path)
        if source.name in CLIPS:
            ranges, expected = CLIPS[source.name]
            lines = data.splitlines(True)
            data = b"".join(b"".join(lines[i-1:j]) for i, j in ranges)
            require(sha(data) == expected, "clip " + path)
        files[source.name] = data
    files["main.swift"] = (HERE / "main.swift").read_bytes()
    require(len(files) == 18 and sha(files["main.swift"]) ==
            "862802e3822f8ac6eaa8a6f62acc1d4ec6e5b6d268632443f0dc3d39745b8822", "adapter drift")
    return files


# Each step: actual input, expected proposal (None = no writer), expected
# disk, delivery order, fault. These are literal oracles, not a merge model.
# a/b = stopped, c = renamed C, W/w = B waiting/cancelled, D/E = disk issue
# on A/B, T = request for A with a different attempt.
def cases():
    table = {
        "rights": ("", []),
        "single": ("A", [("a", "a", "a", [1], "")]),
        "serial": ("AB", [("aB", "aB", "aB", [1], ""), ("ab", "ab", "ab", [2], "")]),
        "stale-ab": ("AB", [("aB", "aB", "aB", [], ""), ("Ab", "Ab", "Ab", [2, 1], "")]),
        "stale-ba": ("AB", [("Ab", "Ab", "Ab", [], ""), ("aB", "aB", "aB", [2, 1], "")]),
        "reply-order": ("AB", [("aB", "aB", "aB", [], ""), ("Ab", "Ab", "Ab", [1, 2], "")]),
        "stale-acb": ("ABC", [("aBC", "aBC", "aBC", [], ""), ("c", "aBc", "aBc", [], ""),
                              ("AbC", "AbC", "AbC", [3, 2, 1], "")]),
        "stale-bca": ("ABC", [("AbC", "AbC", "AbC", [], ""), ("c", "Abc", "Abc", [], ""),
                              ("aBC", "aBC", "aBC", [3, 2, 1], "")]),
        "local-acb": ("ABC", [("a", "aBC", "aBC", [], ""), ("c", "aBc", "aBc", [], ""),
                              ("b", "abc", "abc", [3, 2, 1], "")]),
        "local-ba": ("AB", [("b", "Ab", "Ab", [], ""), ("a", "ab", "ab", [2, 1], "")]),
        "same-id": ("AB", [("a", "aB", "aB", [1], ""), ("A", "AB", "AB", [2], "")]),
        "waiting-first": ("AW", [("w", "Aw", "Aw", [], ""), ("aW", "aW", "aW", [2, 1], "")]),
        "active-first": ("AW", [("aW", "aW", "aW", [], ""), ("w", "aw", "aw", [2, 1], "")]),
        "local-waiting": ("AW", [("w", "Aw", "Aw", [], ""), ("a", "aw", "aw", [2, 1], "")]),
        "reject-b-retry": ("AB", [("a", "aB", "aB", [1], ""), ("b", "ab", "aB", [2], "before"),
                                   ("b", "ab", "ab", [3], "")]),
        "unchanged": ("AB", [("A", None, "AB", [1], ""), ("T", None, "AB", [2], "")]),
        "issue-a": ("AB", [("DB", "DB", "DB", [], ""), ("Ab", "Ab", "Ab", [2, 1], "")]),
        "issue-b": ("AB", [("a", "aB", "aB", [], ""), ("E", "aE", "aE", [2, 1], "")]),
    }
    # No second update contains A. Each cell starts with a different real file.
    for kind, fault, first, release, b_disk, verify_disk in [
        ("after", "after", "aB", [1], "Ab", "AB"),
        ("before", "before", "AB", [1], "Ab", "AB"),
        ("success", "", "aB", [1], "ab", "aB"),
        ("held", "", "aB", [], "ab", "aB"),
    ]:
        for action, proposed, disk in [("b", b_disk, b_disk), ("flush", None, first),
                                       ("verify", verify_disk, verify_disk)]:
            table["m08-" + kind + "-" + action] = (
                "AB", [("a", "aB", first, release, fault),
                       (action, proposed, disk, [2] if release else [2, 1], "")])
    require(len(table) == 30, "case count")
    return table


def uid(n):
    return "A0300000-0000-4000-8000-%012d" % n


def row(work, token, *, durable):
    """Fixture vocabulary. No values are inferred from actor output."""
    key = {"W": "B", "w": "B", "D": "A", "E": "B", "T": "A"}.get(token, token.upper())
    n = " ABC".index(key)
    waiting = token in "Ww"
    issue = token in "DE"
    status = "error" if issue else "stopped" if waiting or token in "abT" else "downloading"
    indices = [0, 2] if key == "C" else [0]
    count = len(indices)
    size = 4096 * count
    progress = 0 if waiting else 0.25
    r = dict(attemptID=uid(99 if token == "T" else n + 10), originalName="demo-" + key,
             alias="renamed" if token == "c" else "alias-" + key, status=status, progress=progress,
             canonicalSavePath=str(work / "live/Caches" / key), stopAfterDownload=key != "C",
             behaviorChosenAtAddition=True, sequentialDownload=key == "C", removesAfterDownload=False,
             seedingChoiceSource="contextMenu" if key == "C" else "addition",
             explicitBehaviorChoices=dict(removal=False, seeding=True, sequential=key == "C"),
             selectedFileIndices=indices, selectedFileRelativePaths=[key + "/" + str(i) for i in indices],
             selectedFileCount=count, totalFileCount=3 if key == "C" else 1, hasVerifiedPayloadSelection=True,
             materializedSelectionFootprint=dict(selectedFileCount=count, bitsetData="AA==" if waiting else "AQ=="))
    if key == "B":
        r["destinationBookmarkID"] = uid(22)
    if token == "W":
        r["downloadQueueOrder"] = 7
    if issue:
        r["persistentIssue"] = dict(kind="missingContent", detectedAt=800000100, statusBeforeIssue="downloading")
    if not waiting:
        r.update(resumeCheckpointedAt=800000000 + n, resumeCheckpointProgress=0.25)
    if durable:
        r.update(torrentID=uid(n), archivedTorrentRelativePath=uid(n) + ".torrent",
                 totalBytes=4096 * r["totalFileCount"], selectedBytes=size, automaticRemovalPending=False)
        if waiting:
            r["hasUnstartedQueuePayload"] = True
    else:
        r.update(id=uid(n), lastKnownProgress=progress, isAutomaticRemovalPending=False,
                 isSavedForLater=False, isSavedByChoice=False, isDownloadQueueOverride=False,
                 hasUnstartedQueuePayload=waiting, metrics=dict(downloadSpeedBytesPerSecond=0,
                 uploadSpeedBytesPerSecond=0, uploadedBytes=0, totalBytes=4096 * r["totalFileCount"], selectedBytes=size))
    return r


def scenario(work, initial, steps):
    def snapshot(code):
        return [row(work, t, durable=True) for t in code]
    packet = dict(name=work.name, steps=[])
    expected = []
    for op, proposed, disk, release, fault in steps:
        method = op if op in ("flush", "verify") else "update"
        rows = [row(work, t, durable=False) for t in op] if method == "update" else []
        packet["steps"].append(dict(method=method, rows=rows, deliver=release))
        expected.append(dict(proposal=snapshot(proposed) if proposed else None, disk=snapshot(disk),
                             fault=fault, result="failed" if fault else "saved"))
    seed = dict(schemaVersion=5, savedAt=800000200, torrents=snapshot(initial))
    # Check the premise independently of the expected final file.
    if initial:
        start = seed["torrents"]
        for field in ("torrentID", "attemptID", "canonicalSavePath"):
            require(len({r[field] for r in start}) == len(start), "ambiguous fixture " + field)
        require(all(r["status"] == "downloading" and r["progress"] == 0.25
                    for r in (start[:1] if initial == "AW" else start)), "inactive initial row")
        if initial == "AW":
            require(start[1]["downloadQueueOrder"] == 7 and start[1]["hasUnstartedQueuePayload"] is True
                    and start[1]["status"] == "stopped", "waiting fixture")
    if work.name.startswith("m08-"):
        first, second = packet["steps"]
        require([r["id"] for r in first["rows"]] == [uid(1)] and first["rows"][0]["status"] == "stopped",
                "M08 requires only A")
        require([r["id"] for r in second["rows"]] == ([uid(2)] if work.name.endswith("-b") else []),
                "M08 second input must exclude A")
    return dict(packet=packet, seed=seed, expected=expected)


@contextlib.contextmanager
def serial():
    temp = subprocess.check_output(["/usr/bin/getconf", "DARWIN_USER_TEMP_DIR"], env={}, timeout=5).decode().strip()
    require(temp.startswith(("/var/folders/", "/private/var/folders/")), "temp path")
    path = Path(temp) / "ShatlReleaseCheck.lock"
    fd = os.open(path, os.O_WRONLY | os.O_APPEND | os.O_CREAT | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600)

    def check():
        st = os.fstat(fd)
        require(stat.S_ISREG(st.st_mode) and st.st_nlink == 1 and st.st_uid == os.getuid()
                and os.path.samestat(st, path.lstat()) and not os.get_inheritable(fd), "shared lock")
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        check()
        yield check
        check()
    finally:
        os.close(fd)


def stamp(path, mode=0o600):
    st = path.lstat()
    require(st.st_uid == os.getuid() and stat.S_IMODE(st.st_mode) == mode, "ownership " + str(path))
    if stat.S_ISDIR(st.st_mode):
        require(mode == 0o700, "directory " + str(path))
        return [st.st_dev, st.st_ino, mode]
    require(stat.S_ISREG(st.st_mode) and st.st_nlink == 1 and st.st_size < 32 * 1024 * 1024, str(path))
    return [st.st_dev, st.st_ino, mode, st.st_size, st.st_mtime_ns, sha(path.read_bytes())]


def private(path):
    require(path.is_dir() and path.resolve(strict=True) == path, "directory " + str(path))
    return stamp(path, 0o700)


def marker(root):
    path = root / "neighbor/marker"
    result = stamp(path)
    require(path.read_bytes() == b"outside\n", "marker")
    for mode in (os.O_RDONLY, os.O_WRONLY):
        os.close(os.open(path, mode | os.O_NOFOLLOW | os.O_CLOEXEC))
    return result


def inventory(work):
    result = {".": private(work)}

    def visit(folder):
        for entry in folder.iterdir():
            name = str(entry.relative_to(work))
            require(entry.lstat().st_dev == result["."][0], "device change")
            if name == "coverage.profraw":
                stamp(entry)
            elif stat.S_ISDIR(entry.lstat().st_mode):
                result[name] = private(entry)
                visit(entry)
            else:
                result[name] = stamp(entry)
    visit(work)
    return result


def fixture(work, spec):
    work.mkdir()
    (work / "tmp").mkdir()
    put(work / "twin", b"inside\n")
    if work.name == "rights":
        return
    for i in range(len(spec["expected"]) + 1):
        base = work / ("live" if i == 0 else "cold-%d" % i)
        session = base / SESSION
        session.mkdir(parents=True)
        (base / "Caches").mkdir()
        for folder in ("Torrents", "Bookmarks", "ResumeData"):
            (session / folder).mkdir()
        put(session.parent / "Shatl.lock", b"inert\n")
        put(session / "keep", b"unrelated\n")
        for r in spec["seed"]["torrents"]:
            key = r["torrentID"]
            (base / "Caches" / Path(r["canonicalSavePath"]).name).mkdir()
            put(session / "Torrents" / r["archivedTorrentRelativePath"], ("inert archive " + key).encode())
            bookmark = r.get("destinationBookmarkID", key)
            put(session / "Bookmarks" / (bookmark + ".bookmark"), ("inert bookmark " + key).encode())
            if not r.get("hasUnstartedQueuePayload"):
                put(session / "ResumeData" / (key + ".fastresume"), ("inert map " + key).encode())
    put(work / LIVE, spec["seed"])


def sandbox(work, executable=None):
    libs = ("/usr/lib", "/System/Library/Frameworks", "/System/Library/PrivateFrameworks",
            "/System/Library/dyld", "/System/Library/Extensions")
    files = ("/dev/null", "/dev/urandom", "/dev/random", "/System/Library/CoreServices/SystemVersion.plist")
    parents = set(work.parents) | set((executable or BIN).parents)
    rules = ['(version 1)', '(deny default)', '(import "dyld-support.sb")', '(allow sysctl-read)',
             '(allow signal (target self))', '(allow file-read* (subpath "%s"))' % work,
             '(allow file-read-metadata ' + ' '.join('(literal "%s")' % p for p in sorted(parents)) + ')',
             '(allow file-read* ' + ' '.join('(literal "%s")' % p for p in files) + ')',
             '(allow file-read* file-map-executable ' + ' '.join('(subpath "%s")' % p for p in libs) + ')']
    if executable:
        rules += ['(allow process-exec file-map-executable file-read* (literal "%s"))' % executable,
                  '(allow file-write* (subpath "%s/live/%s") (subpath "%s/tmp")' % (work, SESSION, work),
                  ' (literal "%s/twin") (literal "%s/coverage.profraw"))' % (work, work)]
    else:
        rules += ['(allow file-write* (subpath "%s") (literal "/dev/null"))' % work,
                  '(allow file-read* file-map-executable (subpath "%s") (subpath "%s"))' %
                  (DEV, DEV.parent / "SharedFrameworks"),
                  '(allow process-fork)', '(allow process-exec (subpath "%s"))' % BIN]
    return ("\n".join(rules) + "\n").encode()


def environment(work, compiler=False):
    env = dict(HOME=str(work), TMPDIR=str(work / "tmp") + "/", CFFIXED_USER_HOME=str(work),
               LC_ALL="C", LANG="C", PATH="", SWIFT_BACKTRACE="enable=no")
    if compiler:
        env.update(PATH=str(BIN), DEVELOPER_DIR=str(DEV), SDKROOT=str(SDK),
                   CLANG_MODULE_CACHE_PATH=str(work / "modules"),
                   SWIFT_DRIVER_SWIFT_FRONTEND_EXEC=str(BIN / "swift-frontend"))
    else:
        env["LLVM_PROFILE_FILE"] = str(work / "coverage.profraw")
    return env


def toolchain():
    result = {}
    for path in [Path(sys.executable), Path(SANDBOX), Path(DYLD),
                 *(BIN / name for name in ("swiftc", "swift-frontend", "clang", "ld",
                                           "otool", "nm", "llvm-profdata", "llvm-cov"))]:
        digest = hashlib.sha256()
        with path.open("rb") as f:
            for block in iter(lambda: f.read(1024 * 1024), b""):
                digest.update(block)
        result[str(path)] = [str(path.resolve(strict=True)), digest.hexdigest()]
    require(result[DYLD][1] == "bdfc2354c683c8fb95a39e63fbc8610e9739b0256c89ab880564edefbe73a5ce", "dyld profile")
    result["sdk"] = str(SDK.resolve(strict=True))
    return result


def plan(root, create):
    c, control, binary = root / "compiler", root / "control", root / "candidate/SessionUpdates"
    files = sources()
    pins = {}

    def pin(path, data):
        if create:
            put(path, data)
        pins[str(path.relative_to(root))] = stamp(path)
        require(path.read_bytes() == data, "different bytes " + str(path))

    for name, data in files.items():
        pin(c / name, data)
    pin(control / "verify_updates.py", Path(__file__).read_bytes())
    pin(control / "tools.sb", sandbox(c))

    def command(tool, *args):
        return list(map(str, [SANDBOX, "-f", control / "tools.sb", BIN / tool, *args]))

    probe = c / "probe"
    commands = {
        "compile": command("swiftc", *FLAGS, "-module-cache-path", c / "modules",
                           *(c / n for n in files), "-o", probe),
        "otool": command("otool", "-L", probe),
        "nm": command("nm", "-arch", "arm64", probe)
    }
    tests = {}
    for name, (start, steps) in cases().items():
        work = root / "runs" / name
        spec = scenario(work, start, steps)
        if create:
            fixture(work, spec)
        profile = control / (name + ".sb")
        pin(profile, sandbox(work, binary))
        raw, prof = c / (name + ".raw"), c / (name + ".profdata")
        commands[name + "-merge"] = command("llvm-profdata", "merge", "-num-threads=1", "-sparse", raw, "-o", prof)
        commands[name + "-export"] = command("llvm-cov", "export", "-num-threads=1",
                                              "-instr-profile=" + str(prof), probe)
        require(not os.path.lexists(work / "coverage.profraw"), "stale coverage")
        spec.update(before=inventory(work), argv=[SANDBOX, "-f", str(profile), str(binary)], env=environment(work))
        tests[name] = spec
    return dict(root=str(root), files=pins, tools=toolchain(), marker=marker(root), commands=commands,
                env=environment(c, True), cases=tests, sequence=list(tests))


def verify_snapshot(raw, rows):
    doc = decode(raw)
    require(set(doc) == {"schemaVersion", "savedAt", "torrents"} and type(doc["schemaVersion"]) is int
            and doc["schemaVersion"] == 5, "schema")
    saved = doc["savedAt"]
    require(type(saved) in (int, float) and math.isfinite(saved) and saved > 0, "savedAt")
    require(encode(doc["torrents"]) == encode(rows), "durable rows")


def dialogue(spec, send, receive, observe):
    """Validate every line in order, including writer entry vs actual installation."""
    packet = spec["packet"]
    name = packet["name"]

    def event(key):
        require(receive() == key.encode(), "expected " + key)

    def payload(key):
        line = receive()
        prefix = (key + " ").encode()
        require(line.startswith(prefix), "expected " + key)
        return base64.b64decode(line[len(prefix):], validate=True)

    def loaded(i, raw):
        require(payload("read %d" % i) == raw, "reader bytes")
        require(encode(decode(payload("loaded %d" % i))) == encode(decode(raw)), "reader snapshot")
        observe("loaded-%d" % i, raw)

    send(encode(packet))
    event("begin " + name)
    if name == "rights":
        event("twin ok/ok")
        event("neighbor %d/%d" % (errno.EPERM, errno.EPERM))
    else:
        raw = encode(spec["seed"])
        loaded(0, raw)
        send(b"accept\n")
        event("accepted")
        pending = {}
        require(len(packet["steps"]) == len(spec["expected"]) > 0, "empty or incomplete series")
        for i, (step, want) in enumerate(zip(packet["steps"], spec["expected"]), 1):
            require(encode(decode(payload("call %d" % i))) == encode(step), "request rows or delivery")
            observe("before-%d" % i, raw)
            send(("invoke %d\n" % i).encode())
            if want["proposal"] is not None:
                proposed = payload("writer")
                verify_snapshot(proposed, want["proposal"])
                observe("writer-%d" % i, raw)
                if want["fault"] == "before":
                    send(b"before\n")
                    event("throw before")
                else:
                    send(b"install\n")
                    event("installed")
                    raw = proposed
                    observe("installed-%d" % i, raw, replace=True)
                    if want["fault"] == "after":
                        send(b"after\n")
                        event("throw after")
                    else:
                        send(b"return\n")
                        event("writer returned")
            event("returned %d %s" % (i, want["result"]))
            pending[i] = want["result"]
            verify_snapshot(raw, want["disk"])
            observe("returned-%d" % i, raw, cold=i)
            send(("cold %d\n" % i).encode())
            loaded(i, raw)
            for index in step["deliver"]:
                require(index in pending, "duplicate or premature delivery")
                send(("deliver %d\n" % index).encode())
                event("delivered %d %s" % (index, pending.pop(index)))
        require(not pending, "undelivered result")
    send(b"finish\n")
    event("end " + name)


def remaining(deadline):
    seconds = deadline - time.monotonic()
    require(seconds > 0, "case timeout")
    return seconds


def check_install(old, new, proposed, observed):
    require(old[:2] != new[:2], "no atomic replacement")
    require(observed == proposed and new[-1] == sha(proposed), "wrong installed bytes")


def exercise(root, spec, logs, check):
    work = root / "runs" / spec["packet"]["name"]
    known = dict(spec["before"])
    require(inventory(work) == known and not os.path.lexists(work / "coverage.profraw"), "initial objects")
    history = []

    def observe(label, raw, replace=False, cold=0):
        check()
        actual = inventory(work)
        data = (work / LIVE).read_bytes()
        if replace:
            check_install(known[LIVE], actual[LIVE], raw, data)
            known[LIVE] = actual[LIVE]
        require(known == actual, "unexpected object change at " + label)
        require(data == raw, "disk bytes at " + label)
        history.append([label, known[LIVE]])
        if replace or cold or label == "loaded-0" or label.startswith("before-"):
            put(logs / (label + ".json"), data)
        if cold:
            key = "cold-%d/%s/session.json" % (cold, SESSION)
            put(work / key, data)
            known[key] = stamp(work / key)
            require(known[key][:2] != known[LIVE][:2] and known[key][-1] == sha(raw), "cold copy")

    sent, out, err = bytearray(), bytearray(), bytearray()
    tail = bytearray()
    deadline = time.monotonic() + 25
    proc = subprocess.Popen(spec["argv"], cwd=work, env=spec["env"], close_fds=True, start_new_session=True,
                            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, bufsize=0)

    def send(data):
        finish = data == b"finish\n"
        while data:
            require(select.select([], [proc.stdin], [], remaining(deadline))[1], "input timeout")
            n = os.write(proc.stdin.fileno(), data[:512])
            require(n > 0, "closed input")
            sent.extend(data[:n])
            data = data[n:]
        if finish:
            proc.stdin.close()

    def receive():
        while b"\n" not in tail:
            readable = select.select([proc.stdout, proc.stderr], [], [], remaining(deadline))[0]
            require(readable, "output timeout")
            if proc.stderr in readable:
                err.extend(os.read(proc.stderr.fileno(), 65536))
                require(not err and proc.stdout in readable, "unexpected stderr or early exit")
            if proc.stdout in readable:
                chunk = os.read(proc.stdout.fileno(), 65536)
                require(chunk and len(out) + len(chunk) <= 512 * 1024, "incomplete or excessive output")
                out.extend(chunk)
                tail.extend(chunk)
        index = tail.index(10)
        line = bytes(tail[:index])
        del tail[:index+1]
        return line

    try:
        os.set_blocking(proc.stdin.fileno(), False)
        dialogue(spec, send, receive, observe)
        require(proc.wait(timeout=remaining(deadline)) == 0, "nonzero exit")
        extra = proc.stdout.read(65536)
        out.extend(extra)
        err.extend(proc.stderr.read(65536))
        require(not extra and not tail and not err, "trailing output")
        require(inventory(work) == known, "objects after exit")
    finally:
        if proc.poll() is None:
            with contextlib.suppress(ProcessLookupError):
                os.killpg(proc.pid, signal.SIGKILL)
            proc.wait()
        out.extend(proc.stdout.read(65536))
        err.extend(proc.stderr.read(65536))
        for stream in (proc.stdin, proc.stdout, proc.stderr):
            stream.close()
        put(logs / "stdin", bytes(sent))
        put(logs / "stdout", bytes(out))
        put(logs / "stderr", bytes(err))
        put(logs / "events.json", dict(pid=proc.pid, status=proc.returncode, cuts=history))
    put(logs / "after.json", known)
    return bytes(out).splitlines()


def tool(root, p, name, check):
    check()
    out = root / "logs" / name
    out.mkdir()
    proc = subprocess.Popen(p["commands"][name], cwd=root / "compiler", env=p["env"], start_new_session=True,
                            close_fds=True, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    data, err = b"", b""
    try:
        data, err = proc.communicate(timeout=180)
    except BaseException:
        with contextlib.suppress(ProcessLookupError):
            os.killpg(proc.pid, signal.SIGKILL)
        data, err = proc.communicate()
        raise
    finally:
        put(out / "stdout", data)
        put(out / "stderr", err)
        put(out / "status", dict(pid=proc.pid, code=proc.returncode))
    require(proc.returncode == 0 and not err, name + " failed or emitted diagnostics")
    check()
    return data


def executable(path, mode):
    identity = stamp(path, mode)
    data = path.read_bytes()
    require(data[:8] == b"\xcf\xfa\xed\xfe\x0c\x00\x00\x01" and data[12:16] == b"\x02\0\0\0", "Mach-O arm64")
    return identity


def inspect_binary(root, p, check):
    libraries = tool(root, p, "otool", check)
    symbols = tool(root, p, "nm", check)
    deps = [line.strip().split(" (")[0] for line in libraries.decode().splitlines()[1:]]
    require(deps and all(x.startswith(("/usr/lib/", "/System/Library/Frameworks/")) for x in deps), "dependencies")
    require(len(re.findall(rb"\bT _main$", symbols, re.M)) == 1 and
            all(key in symbols for key in (b"SessionUpdates", b"updateExisting", b"persistCandidate",
                                            b"verifyWritable", b"flush", b"acceptInitialLoad")), "entry or methods")
    require(not re.search(rb"ShatlApp|DesktopApplication|RuntimeEnvironment|TestHost|AppStore|XCTest|Sparkle|"
                          rb"[Ll]ibtorrent|SwiftUI|AppKit|URLSession|replaceAllRecordsForTesting|SingleInstanceLock|"
                          rb" _(?:socket|connect|fork|posix_spawn|execve)$", libraries + symbols, re.M), "unwanted code")
    return dict(dependencies=deps, nm=sha(symbols), otool=sha(libraries))


def coverage(root, p, name, check):
    c, spec = root / "compiler", p["cases"][name]
    raw = root / "runs" / name / "coverage.profraw"
    require(stamp(raw)[3] > 0, "missing coverage")
    raw_sha = put(c / (name + ".raw"), raw.read_bytes())
    tool(root, p, name + "-merge", check)
    exported = tool(root, p, name + "-export", check)
    doc, = decode(exported)["data"]
    allowed = {str(root / f) for f in p["files"] if f.endswith(".swift")}
    origins = {f for fn in doc["functions"] for f in fn["filenames"] if f.endswith(".swift")}
    require(origins <= allowed and str(c / "main.swift") in origins, "coverage source")
    files = {f["filename"]: f["segments"] for f in doc["files"]}

    def count(source, number):
        path = c / source
        line = path.read_text().splitlines()[number-1]
        point = (number, len(line) - len(line.lstrip()) + 1)
        seen = [s for s in files[str(path)] if (s[0], s[1]) <= point]
        require(seen and seen[-1][3], "unknown coverage " + source + ":" + str(number))
        return seen[-1][2]

    steps = spec["packet"]["steps"]
    methods = [s["method"] for s in steps]
    writers = sum(s["proposal"] is not None for s in spec["expected"])
    errors = sum(bool(s["fault"]) for s in spec["expected"])
    applied = sum(len(s["rows"]) for s in steps) - int(name == "unchanged")  # T has a stale attempt.
    # Lines in the pinned SessionStore, from the real decode to the writer's catch.
    expected = {216: len(steps) + bool(steps), 240: int(bool(steps)), 352: methods.count("update"),
                361: applied, 510: methods.count("flush"), 518: methods.count("verify"), 572: len(steps),
                574: len(steps) - writers, 586: writers, 591: errors}
    actual = {line: count("SessionStore.swift", line) for line in expected}
    require(actual == expected, "store coverage " + repr((actual, expected)))
    for file, sites in [("DataDirectories.swift", [22, 33]), ("BookmarkStore.swift", [23, 103, 161, 171, 190, 209]),
                        ("SessionStore.swift", [525])]:
        require(all(count(file, line) == 0 for line in sites), "unexpected activity in " + file)
    if name == "rights":
        require(all(not fn["count"] or Path(fn["filenames"][0]).name == "main.swift"
                    for fn in doc["functions"]), "store work in rights probe")
    return dict(raw=raw_sha, export=sha(exported), counts=actual)


def negative_controls(spec, lines, logs):
    """Corrupt only in-memory copies of accepted evidence."""
    name = spec["packet"]["name"]
    rejected = []

    def must_fail(label, reason, verify):
        try:
            verify()
        except RuntimeError as error:
            require(str(error) == reason, "wrong rejection " + label)
            rejected.append(label)
        else:
            raise RuntimeError("accepted corruption " + label)

    def reject(label, prefix, replacement, reason):
        copy = lines.copy()
        i = next(i for i, line in enumerate(copy) if line.startswith(prefix))
        copy[i] = replacement
        stream = iter(copy)
        must_fail(label, reason, lambda: dialogue(spec, lambda data: None, lambda: next(stream, b""),
                                                 lambda *a, **k: None))

    def change(prefix, edit):
        obj = decode(base64.b64decode(next(s for s in lines if s.startswith(prefix))[len(prefix):]))
        edit(obj)
        return prefix + base64.b64encode(encode(obj))

    if name == "stale-acb":
        reject("lost-c", b"writer ", change(b"writer ", lambda s: s["torrents"].pop()), "durable rows")
        reject("wrong-order", b"writer ", change(b"writer ", lambda s: s["torrents"].reverse()), "durable rows")
        reject("early-delivery", b"call 2 ", b"delivered 1 saved", "expected call 2")
        reject("no-cold", b"read 3 ", b"read 3 e30=", "reader bytes")
        reject("missing-b", b"call 3 ", b"end", "expected call 3")
        reject("altered-name", b"loaded 2 ", change(b"loaded 2 ", lambda s: s["torrents"][2].update(alias="old")),
               "reader snapshot")
        reject("truncated", b"end ", b"", "expected end " + name)
    elif name == "m08-after-b":
        cuts = dict(decode((logs / "events.json").read_bytes())["cuts"])
        old, new = cuts["before-1"], cuts["installed-1"]
        original = (logs / "before-1.json").read_bytes()
        installed = (logs / "installed-1.json").read_bytes()
        must_fail("same-object", "no atomic replacement", lambda: check_install(old, old, installed, installed))
        must_fail("old-bytes", "wrong installed bytes", lambda: check_install(old, new, installed, original))
        reject("not-installed", b"installed", b"throw after", "expected installed")
        reject("missing-error", b"throw after", b"writer returned", "expected throw after")
        first = spec["packet"]["steps"][0]["rows"][0]
        reject("unexpected-a", b"call 2 ", change(b"call 2 ", lambda s: s["rows"].append(first)),
               "request rows or delivery")
        reject("changed-footprint", b"writer ", change(b"writer ", lambda s:
               s["torrents"][0]["materializedSelectionFootprint"].update(bitsetData="AA==")), "durable rows")
    elif name == "m08-after-flush":
        reject("extra-writer", b"returned 2 ", b"writer e30=", "expected returned 2 saved")
    elif name == "waiting-first":
        for key in ("downloadQueueOrder", "hasUnstartedQueuePayload", "destinationBookmarkID", "canonicalSavePath"):
            reject("lost-" + key, b"loaded 0 ", change(b"loaded 0 ", lambda s: s["torrents"][1].pop(key)),
                   "reader snapshot")
    return rejected


def phase(args, check):
    mode = args[0]
    create = mode == "prepare"
    if create:
        sources()  # No new tree for a stale source set.
        root = Path(tempfile.mkdtemp(prefix="Shatl-S03-02.", dir="/private/tmp"))
        print(root, flush=True)
    else:
        require(re.fullmatch(r"/private/tmp/Shatl-S03-02\.[A-Za-z0-9_-]+", args[1]), "unrecognized tree")
        root = Path(args[1])
    require(private(root)[0] == root.parent.stat().st_dev, "temporary volume")
    c, control = root / "compiler", root / "control"
    probe, candidate = c / "probe", root / "candidate/SessionUpdates"
    for folder in ("control", "compiler", "compiler/modules", "compiler/tmp", "candidate", "logs", "neighbor", "runs"):
        if create:
            (root / folder).mkdir()
        private(root / folder)
    if create:
        put(root / "neighbor/marker", b"outside\n")
    p = plan(root, create)
    if create:
        print("plan", put(control / "plan.json", p))
        return

    def receipt(label, digest):
        path = control / (label + ".json")
        require(stamp(path)[-1] == digest, "wrong " + label + " seal")
        return decode(path.read_bytes())

    require(encode(receipt("plan", args[2])) == encode(p), "changed plan")

    def confirm():
        check()
        require(marker(root) == p["marker"], "neighbor")
        require(all(stamp(root / k) == v for k, v in p["files"].items()), "changed inputs")
        require(all((c / n).read_bytes() == data for n, data in sources().items()), "source drift")
        require((control / "verify_updates.py").read_bytes() == Path(__file__).read_bytes(), "verifier drift")

    confirm()
    if mode == "compile":
        require(not os.path.lexists(probe), "stale product")
        tool(root, p, "compile", check)
        confirm()
        build = dict(plan=args[2], probe=executable(probe, 0o700))
        print("build", put(control / "build.json", build), build)
        return
    build = receipt("build", args[3])
    require(build == dict(plan=args[2], probe=executable(probe, 0o700)), "unapproved build")
    if mode == "inspect":
        report = inspect_binary(root, p, check)
        confirm()
        require(executable(probe, 0o700) == build["probe"], "probe changed")
        put(candidate, probe.read_bytes())
        candidate.chmod(0o500)
        report.update(build=args[3], candidate=executable(candidate, 0o500))
        require(report["candidate"][-1] == build["probe"][-1], "binary copy")
        print("inspection", put(control / "inspection.json", report), report)
        return

    approved = receipt("inspection", args[4])
    require(approved["build"] == args[3] and approved["candidate"][-1] == build["probe"][-1], "wrong candidate")
    for name in ("otool", "nm"):
        require(stamp(root / "logs" / name / "stdout")[-1] == approved[name], "changed inspection")
    results, rejections = {}, []
    require(p["sequence"][0] == "rights", "rights first")
    for name in p["sequence"]:
        print(name, flush=True)
        confirm()
        require(executable(candidate, 0o500) == approved["candidate"], "candidate identity")
        logs = root / "logs" / name
        logs.mkdir()
        spec = p["cases"][name]
        lines = exercise(root, spec, logs, check)
        confirm()
        require(executable(probe, 0o700) == build["probe"], "coverage product")
        counts = coverage(root, p, name, check)
        rejections.extend(negative_controls(spec, lines, logs))
        results[name] = dict(coverage=counts, installed=lines.count(b"installed"),
                             logs={path.name: stamp(path)[-1] for path in logs.iterdir()})
    confirm()
    require(executable(candidate, 0o500) == approved["candidate"] and toolchain() == p["tools"], "final identity")
    require(list(results) == list(cases()) and len(set(rejections)) == len(rejections) == 18, "incomplete controls")
    totals = {line: sum(r["coverage"]["counts"][line] for r in results.values())
              for line in (216, 240, 352, 361, 510, 518, 572, 574, 586, 591)}
    require(totals == {216: 90, 240: 29, 352: 53, 361: 72, 510: 4, 518: 4, 572: 61, 574: 6, 586: 55, 591: 7}
            and sum(r["installed"] for r in results.values()) == 51, "incomplete baseline")
    receipt_sha = put(control / "baseline.json", dict(seals=args[2:], results=results, rejected=rejections, totals=totals))
    print("Matched original behavior, including losses", len(results), receipt_sha)


if __name__ == "__main__":
    require(sys.flags.isolated and sys.flags.dont_write_bytecode and sys.flags.no_site, "use -I -B -S")
    require(sys.platform == "darwin" and os.uname().machine == "arm64" and os.getuid() != 0 and
            os.getpriority(os.PRIO_PROCESS, 0) >= 12, "non-root, arm64, nice -n 12")
    options = sys.argv[1:]
    require(options and len(options) == {"prepare": 1, "compile": 3, "inspect": 4, "run": 5}.get(options[0]),
            "prepare | compile ROOT PLAN_SHA | inspect ROOT PLAN_SHA BUILD_SHA | run ROOT PLAN_SHA BUILD_SHA INSPECTION_SHA")
    os.umask(0o077)
    with serial() as lock_check:
        phase(options, lock_check)
