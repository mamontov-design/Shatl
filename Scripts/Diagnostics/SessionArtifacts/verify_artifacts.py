#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 Mamontov Design
# SPDX-License-Identifier: GPL-3.0-only
"""S02 / 13. Run as nice -n 12 .../python3 -I -B -S verify_artifacts.py.

Plan an exact composition, review the receipt, then pass its SHA-256 to run.
The runner operates only under its own private /private/tmp/Shatl-S02-13.*.
It never invokes the application, Xcode or a test host.
"""
import contextlib
import errno
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import selectors
import stat
import subprocess
import sys
import tempfile
import time

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[2]
DEV = Path("/Applications/Xcode.app/Contents/Developer")
TOOL = DEV / "Toolchains/XcodeDefault.xctoolchain/usr/bin"
SDK = DEV / "Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk"
SANDBOX = "/usr/bin/sandbox-exec"
ORIGINAL = """e86248eb9929d272e3ff2f912a961a1e86344c1d76bc153e611cc88e3b44a8a6  App/Core/Persistence/DataDirectories.swift
aaea296b860dc0865bf01811b599f48d862b0b115d2dad3530f63fc7a8d67d2d  App/Core/Persistence/TorrentArchiveStore.swift
8f55d7588c86e1fb706e612bf8caeff6d1e2a6c125877b1d0084997ad411fab4  App/Core/Persistence/BookmarkStore.swift
928a9be4246480b6dab0d555f2eb9fdb294b17e370a50b57106b5572178bec72  App/Core/Persistence/ResumeDataStore.swift
92999a5bf5d886504234d892b5062e3afeacf0a13c3e58156d88f8f461071d0d  App/Core/Persistence/Session/SessionStore.swift
969e80e5024b207e8b81ecdb03483ad746d310056874cd9e35fb892ac9e73d6a  App/Core/Persistence/Session/SessionSnapshot.swift
26ce332462b38621e08af2a264d482a22c7f1f21b0608c38057312e0f90a0c72  App/Core/Persistence/Session/SessionRestoreEntry.swift
9a4a4d9a19da7379309fca464694c58c0b9013abcbf27fb9db385b5e14faa0a2  App/Core/Torrents/Models/TorrentMetrics.swift
3143af4e98adf2f7b972f940888df9f84faea00eea7f7f2ed2a10f9527d3173a  App/Core/Filesystem/Payload/TorrentPathSafety.swift
8e5b6ea233b809c8516e9518bb97fcadbfd5e33c2a096fd1736b0411ebcff879  App/Core/Filesystem/Payload/MaterializedSelectionFootprint.swift
3dbfb24f469260a8d585fa90e82a25edf887f170cbfeccb6c0eb6e508a01bad1  App/Core/Errors/TorrentPersistentIssue.swift
18a33dfe9e41ac66f22a2af921b4688afd855559da2352ef9c66dcabf8aefd9d  App/Core/Errors/TorrentErrorState.swift
b64abf93c5b26722ba6dbcbc539844eac89dd077b0733934f24530c42e9f353d  App/Core/Lifecycle/SingleInstanceLock.swift
88916e1ba1217c7c03958d25e60968942352fc568d243198889e2ec1662f0d95  App/Core/Torrents/Models/TorrentRecord.swift
1ed8b42c2a270411ac30a9fbe604328ab8e834bb2ab8ec3fdbff811125a0e8b3  App/Core/Torrents/Models/TorrentStatus.swift
d2a765dae66b68812d15ecbf203d6345176080b561dd4978d2cb1dcca1080292  App/Core/Torrents/Presentation/TorrentBehaviorPresentation.swift
e8c9c09488532de28bc94aa8fddef06e8991fb87c8bcb8d0f47c615a585f5a31  App/Core/Filesystem/Space/DiskSpaceCheck.swift"""
INPUTS = {p: h for h, p in (line.split() for line in ORIGINAL.splitlines())}
PARTS = {
    "TorrentBehaviorPresentation.swift": ([(1, 24)], "5bb450cc5a9a5d99b3481014238dec429b8a34135e8e1a40cc932f3291d7d71f"),
    "TorrentRecord.swift": ([(1, 39), (43, 65), (160, 160)], "02b1cf9bc6e6592b55a82531599219ccce1c4e47046d340af713da031a1d1209"),
    "TorrentStatus.swift": ([(1, 13), (59, 59)], "3072ded01117d5d65d81ae780ac19849894722ef96e703747f9aaf41da1fc248"),
    "DiskSpaceCheck.swift": ([(1, 16), (111, 111)], "451d23b9fe8a75da594c4bb2ea54955c66c760da012b32d5c45acbad7b11beb9"),
}
INSPECTION = "App/Core/Persistence/SessionArtifactInspection.swift"
BUCKETS = {"torrent": "Torrents", "bookmark": "Bookmarks", "fastresume": "ResumeData"}
PROFILE = "ApplicationSupport/Session/"
CONFIG = ["-swift-version", "6", "-strict-concurrency=complete", "-default-isolation", "MainActor",
          "-enable-upcoming-feature", "MemberImportVisibility",
          "-enable-upcoming-feature", "InferIsolatedConformances",
          "-enable-upcoming-feature", "NonisolatedNonsendingByDefault",
          "-target", "arm64-apple-macosx26.0", "-sdk", str(SDK), "-parse-as-library",
          "-module-name", "SessionArtifacts", "-DDEBUG", "-Onone", "-j1", "-num-threads", "1",
          "-whole-module-optimization", "-profile-generate", "-profile-coverage-mapping"]


def require(test, why):
    if not test:
        raise RuntimeError(why)


def sha(data):
    return hashlib.sha256(data).hexdigest()


def encoded(data):
    return (json.dumps(data, sort_keys=True, ensure_ascii=True, indent=2) + "\n").encode()


def put(path, value):
    with path.open("xb") as stream:
        stream.write(value if isinstance(value, bytes) else encoded(value))


@contextlib.contextmanager
def serial():
    temp = subprocess.check_output(["/usr/bin/getconf", "DARWIN_USER_TEMP_DIR"], env={}).decode().strip()
    require(temp.startswith("/var/folders/") or temp.startswith("/private/var/folders/"), "unrecognized temp")
    path = Path(temp) / "ShatlReleaseCheck.lock"
    fd = os.open(path, os.O_WRONLY | os.O_APPEND | os.O_CREAT | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600)
    def check():
        s = os.fstat(fd)
        p = path.lstat()
        require(not os.get_inheritable(fd) and stat.S_ISREG(s.st_mode) and s.st_uid == os.getuid()
                and s.st_nlink == 1 and (s.st_dev, s.st_ino, s.st_mode) == (p.st_dev, p.st_ino, p.st_mode),
                "changed shared lock")
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        check()
        yield check
        check()
    finally:
        os.close(fd)


def sources(phase, stage):
    result = {}
    for i, (path, original) in enumerate(INPUTS.items()):
        if i >= {"A": 2, "B": 4, "C": 17}[stage]:
            continue
        name = Path(path).name
        data = (REPO / path).read_bytes()
        if phase == "baseline" or i not in (1, 2, 3, 4):
            require(sha(data) == original, "changed input " + path)
        if name in PARTS:
            ranges, expected = PARTS[name]
            lines = data.splitlines(keepends=True)
            data = b"".join(b"".join(lines[a-1:b]) for a, b in ranges)
            require(sha(data) == expected, "extraction " + path)
        result[name] = data
    if phase != "baseline":
        result[Path(INSPECTION).name] = (REPO / INSPECTION).read_bytes()
    result["main.swift"] = (HERE / "main.swift").read_bytes()
    return result


def private(path):
    s = path.lstat()
    require(path.resolve() == path and stat.S_ISDIR(s.st_mode) and s.st_uid == os.getuid()
            and stat.S_IMODE(s.st_mode) == 0o700, "not a private directory " + str(path))


def tree(arg):
    if arg == "new":
        root = Path(tempfile.mkdtemp(prefix="Shatl-S02-13.", dir="/private/tmp"))
        for d in ("compiler", "candidate", "logs", "control", "neighbor", "runs"):
            (root / d).mkdir()
        put(root / "neighbor/marker", b"independent marker\n")
    else:
        require(re.fullmatch(r"/private/tmp/Shatl-S02-13\.[A-Za-z0-9_-]+", arg), "unexpected root")
        root = Path(arg)
    private(root)
    for d in ("compiler", "candidate", "logs", "control", "neighbor", "runs"):
        private(root / d)
    check_marker(root / "neighbor/marker")
    return root


def check_marker(path):
    s = path.lstat()
    require(stat.S_ISREG(s.st_mode) and stat.S_IMODE(s.st_mode) == 0o600 and s.st_nlink == 1
            and s.st_uid == os.getuid() and path.read_bytes() == b"independent marker\n", "neighbor changed")
    for access in (os.O_RDONLY, os.O_WRONLY):
        os.close(os.open(path, access | os.O_NOFOLLOW | os.O_CLOEXEC))
    return [s.st_dev, s.st_ino, s.st_mode, s.st_mtime_ns, sha(path.read_bytes())]


def profile(binary, work, build=False):
    # No imports, child processes, network, user directories or system-wide write grants.
    libs = ["/usr/lib", "/System/Library/Frameworks", "/System/Library/PrivateFrameworks",
            "/System/Library/dyld", "/System/Library/Extensions"]
    files = ["/dev/null", "/dev/urandom", "/dev/random", "/System/Library/CoreServices/SystemVersion.plist"]
    ancestors = set(work.parents) | set(binary.parents)
    # dyld's OS cryptexes and executable mapping/F_GETPATH. Do not import system.sb
    # (it would grant unrelated Apple services and account databases).
    rules = ["(version 1)", "(deny default)", '(import "dyld-support.sb")',
             "(allow sysctl-read)", "(allow signal (target self))",
             '(allow file-read-metadata ' + " ".join('(literal "%s")' % p for p in sorted(ancestors)) + ")",
             '(allow file-read* ' + " ".join('(literal "%s")' % s for s in files) + ")",
             '(allow file-read* file-map-executable ' + " ".join('(subpath "%s")' % p for p in libs) + ")",
             '(allow file-read* file-write* (subpath "%s"))' % work]
    if build:
        rules += ['(allow file-read* file-map-executable (subpath "%s") (subpath "%s"))' % (DEV, DEV.parent / "SharedFrameworks"),
                  '(allow process-fork)', '(allow process-exec (subpath "%s"))' % TOOL,
                  '(allow file-write* (literal "/dev/null"))']
    else:
        rules += ['(allow process-exec file-map-executable file-read* (literal "%s"))' % binary]
    return ("\n".join(rules) + "\n").encode()


def environment(work, build=False):
    env = {"HOME": str(work), "TMPDIR": str(work) + "/", "CFFIXED_USER_HOME": str(work),
           "LC_ALL": "C", "LANG": "C", "PATH": "", "SWIFT_BACKTRACE": "enable=no"}
    if build:
        env.update(PATH=str(TOOL), DEVELOPER_DIR=str(DEV), SDKROOT=str(SDK),
                   CLANG_MODULE_CACHE_PATH=str(work / "modules"), SWIFT_DRIVER_SWIFT_FRONTEND_EXEC=str(TOOL / "swift-frontend"))
    else:
        env["LLVM_PROFILE_FILE"] = str(work / "coverage.profraw")
    return env


def ident(n):
    return "ABCDEFA0-0000-4000-8000-%012d" % n


def fixture(kind, reverse=False):
    hashes = hashlib.sha1(b"a" * 16384).digest() + hashlib.sha1(b"b").digest()
    info = b"d6:lengthi16385e4:name4:demo12:piece lengthi16384e6:pieces40:" + hashes + b"e"
    if kind == "torrent":
        return b"d4:info" + info + b"e"
    if kind == "fastresume":
        return (b"d11:file-format22:libtorrent resume file9:info-hash20:" + hashlib.sha1(info).digest()
                + b"6:pieces2:" + (b"\0\1" if reverse else b"\1\0") + b"e")
    return b"synthetic bookmark bytes"


def filename(kind, n):
    return PROFILE + BUCKETS[kind] + "/" + ident(n) + "." + kind


def frame(work):
    for path in ("Caches", "ApplicationSupport", PROFILE, *(PROFILE + s for s in BUCKETS.values())):
        (work / path).mkdir()
    put(work / "twin", b"twin")
    put(work / "Caches/keep", b"cache")
    put(work / "ApplicationSupport/Shatl.lock", b"lock")
    put(work / "ApplicationSupport/keep", b"neighbor")
    put(work / PROFILE / "keep", b"outside")


def storage_input(work, stage, case):
    put(work / PROFILE / "session.json", b"synthetic snapshot")
    for kind, bucket in BUCKETS.items():
        folder = work / PROFILE / bucket
        if case == "error" and (stage == "A" or kind == "bookmark"):
            folder.rmdir()
            put(folder, b"not a directory")
            continue
        if case in ("boundary", "overflow", "many") and kind == "torrent":
            for i in range({"boundary": 512, "overflow": 513, "many": 2049}[case]):
                put(folder / ("unknown-%04d" % i), b"backlog")
            continue
        (folder / "LocalBackup").mkdir()
        put(folder / "LocalBackup/readme.txt", b"backup")
        put(work / filename(kind, 1), fixture(kind))
        target = work / filename(kind, 2)
        if case == "direct-directory":
            target.mkdir()
            put(target / "keep", b"directory content")
        elif case == "direct-symlink":
            target.symlink_to("LocalBackup/readme.txt")
        elif case == "direct-hardlink":
            os.link(folder / "LocalBackup/readme.txt", target)
        elif case == "direct-dangling":
            target.symlink_to("never-created")
        elif case != "direct-missing":
            put(target, fixture(kind, True))
        if case == "direct-denied":
            folder.chmod(0o500)
        if case == "mixed":
            put(folder / "unknown", b"unrecognized")
            put(work / filename(kind, 3), b"damaged")
            put(folder / (ident(4).lower() + "." + kind), fixture(kind))
            (work / filename(kind, 5)).mkdir()
            put(work / filename(kind, 5) / "keep", b"nested")
            (work / filename(kind, 6)).symlink_to("../../keep")
            os.link(work / "ApplicationSupport/keep", work / filename(kind, 7))
            (work / filename(kind, 8)).symlink_to("missing")
            put(folder / ".hidden", b"also unknown")
    # Use only relative links whose targets the verifier just created in the same case.
    if case.startswith("alias-"):
        path = {"alias-root": work / "ApplicationSupport", "alias-session": work / PROFILE,
                "alias-folder": work / PROFILE / "Torrents"}[case]
        moved = path.with_name("Displaced")
        path.rename(moved)
        path.symlink_to(moved.name)


def swap(work, case, kind):
    child = work / filename(kind, 2)
    displaced = work / "Caches" / ("original-" + kind)
    if case.endswith("file"):
        child.rename(displaced)
        put(child, displaced.read_bytes())
        require(child.stat().st_ino != displaced.stat().st_ino, "identical replacement failed")
    elif case.endswith("parent"):
        child.parent.rename(displaced)
        child.parent.mkdir()
        put(child, (displaced / child.name).read_bytes())
        require(child.parent.stat().st_ino != displaced.stat().st_ino, "parent replacement failed")
    else:
        raise RuntimeError("bad substitution")


def snapshot(base, stack=None):
    # Keep descriptors to the before set open until after the second independent observation.
    result = {}
    def visit(file):
        s = file.lstat()
        name = os.fsencode(str(file.relative_to(base))).hex()
        ops = [s.st_dev, s.st_ino, s.st_mode, s.st_nlink]
        if stat.S_ISLNK(s.st_mode):
            ops += [os.readlink(os.fsencode(file)).hex()]
        elif stat.S_ISREG(s.st_mode):
            ops += [s.st_size, sha(file.read_bytes())]
        elif not stat.S_ISDIR(s.st_mode):
            raise RuntimeError("unexpected file type")
        result[name] = ops
        if stack is not None and not stat.S_ISLNK(s.st_mode):
            fd = os.open(file, os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC)
            stack.callback(os.close, fd)
            orig = os.fstat(fd)
            require((orig.st_dev, orig.st_ino) == (s.st_dev, s.st_ino), "unstable before set")
        if stat.S_ISDIR(s.st_mode):
            for child in sorted(file.iterdir()):
                if file == base and child.name == "coverage.profraw":
                    continue
                visit(child)
    visit(base)
    return {os.fsdecode(bytes.fromhex(k)): v for k, v in result.items()}


def remove_expected(items, path):
    require(path in items, "missing expected input " + path)
    gone = [key for key in items if key == path or key.startswith(path + "/")]
    for key in gone:
        item = items.pop(key)
        if stat.S_ISDIR(item[2]):
            items[str(Path(key).parent)][3] -= 1
        elif item[3] > 1:
            for s in items.values():
                if s[:2] == item[:2]:
                    s[3] -= 1


SESSION_CASES = [
    "rights", "lock", "schema3", "schema4", "schema5", "broken", "duplicate", "unknown", "lost",
    "missing", "reset-fail", "reset", "partial", "occupied", "collision",
    "add-pending", "add-abort", "add-saved", "add-fail", "add-after", "add-after-cold",
    "stage-pending", "stage-discard", "stage-saved", "stage-fail", "stage-after", "stage-after-cold",
    "attempt", "attempt-fail", "early", "remove", "remove-moved", "remove-pending", "remove-fail",
    "stop-reset", "stop-reset-cold", "stop-stage", "stop-stage-cold", "stop-add", "stop-add-cold",
    "collision-logical", "occupied-torrent", "occupied-bookmark", "occupied-fastresume", "reset-partial",
]
FINAL_CASES = ["search", "inaccessible", "inaccessible-occupied", "stale-keys", "add-detach",
               "stage-moved", "remove-pending-cold", "remove-after", "remove-after-cold", "remove-cold",
               "destination-current", "destination-old", "retire-empty", "stage-inaccessible",
               "stage-readers", "stop-mixed", "stop-mixed-cold", "reset-after", "reset-after-cold",
               "missing-folder", "duplicate-bookmark", "order-reversed", "order-reversed-cold",
               "order-rekey", "order-rekey-cold", "stage-replaced"]
RETIRED = ["during true true true true false", "release 1 1 1 false", "release absent"]
RESET = ("reset", "reset-fail", "stop-reset", "reset-partial", "reset-after")
FAILED = ("broken", "duplicate", "duplicate-bookmark", "missing-folder", "unknown", "lost", *RESET)
SESSION = PROFILE + "session.json"


def record(work, n, moved=False):
    r = dict(torrentID=ident(n), attemptID=ident(n+10), originalName="demo", progress=0,
             status="stopped", canonicalSavePath=str(work / "Caches"), selectedFileIndices=[0],
             selectedFileRelativePaths=["demo"], selectedFileCount=1, totalFileCount=1,
             archivedTorrentRelativePath=ident(n) + ".torrent", stopAfterDownload=False,
             behaviorChosenAtAddition=False, sequentialDownload=False, removesAfterDownload=False,
             automaticRemovalPending=False, hasVerifiedPayloadSelection=True)
    if moved:
        r["destinationBookmarkID"] = ident(2)
    return r


def session_input(work, case):
    if case not in ("missing", "lost"):
        if case in ("broken", *RESET):
            put(work / SESSION, b"{broken")
        else:
            version = {"schema3": 3, "schema4": 4, "unknown": 999}.get(case, 5)
            moved = case in ("collision", "collision-logical", "remove-moved", "remove-pending", "stage-moved",
                             "destination-current", "destination-old", "stage-replaced")
            r = record(work, 1, moved)
            records = [r, r] if case == "duplicate" else [r]
            if case == "duplicate-bookmark":
                records.append(dict(record(work, 4), destinationBookmarkID=ident(1)))
            if case == "stop-mixed":
                records.append(dict(record(work, 4), destinationBookmarkID=ident(5)))
            put(work / SESSION, dict(schemaVersion=version, savedAt=0, torrents=records))
    for k, folder in BUCKETS.items():
        if case == "missing-folder" and k == "bookmark":
            (work / PROFILE / folder).rmdir()
            continue
        if case == "stop-mixed":
            put(work / filename(k, 4), fixture(k, True))
            if k == "bookmark":
                put(work / filename(k, 5), fixture(k))
        if case != "missing":
            if k != "bookmark" or case != "destination-current":
                put(work / filename(k, 1), fixture(k))
            only = {"search": "bookmark", "inaccessible-occupied": "fastresume"}.get(case)
            include = (case != "collision-logical" and (only is None or k == only)
                       and (case != "destination-old" or k != "bookmark")
                       and (not case.startswith("occupied-") or case.endswith(k)))
            if include:
                put(work / filename(k, 2), fixture(k, True))
        marker = work / PROFILE / folder / "LocalBackup"
        marker.mkdir()
        put(marker / "readme.txt", b"backup")


def load_answer(case):
    if case == "missing":
        return "missing"
    if case == "missing-folder":
        return "lost"
    if case in FAILED:
        return case if case in ("unknown", "lost") else "unreadable"
    version = {"schema3": 3, "schema4": 4}.get(case, 5)
    total = 1
    if case in ("stop-reset-cold", "reset-after-cold") or (case.startswith("remove-") and case.endswith("-cold")):
        total = 0
    elif case in ("stop-add-cold", "add-after-cold", "stop-mixed"):
        total = 2
    elif case in ("order-rekey-cold", "order-reversed-cold"):
        total = 3
    return f"loaded {version} {total}"


def inspection_answer(phase, case, label):
    denied = case == "partial" or (case == "reset-partial" and label == "first")
    result = [label + (" partial" if denied else " complete")]
    for kind in BUCKETS:
        if denied and kind == "bookmark":
            result.append(kind + " 0 0 0 0 0 1 0")
            continue
        files = 0 if case == "missing" else 2
        empty = case.startswith("remove-") and case.endswith("-cold")
        owners = 0 if empty or case in ("reset", "reset-partial", "stop-reset-cold", "reset-after-cold", "missing") else 1
        if case in ("order-rekey-cold", "order-reversed-cold"):
            files, owners = 4, 3
        if case in ("stop-mixed", "stop-mixed-cold"):
            files = 6 if kind == "bookmark" else 4
            owners = 1 if case.endswith("-cold") else files - 1
        if case in ("add-pending", "add-detach", "stop-add-cold") or (case == "add-after-cold" and phase == "final"):
            files += 1
            owners += 1
        if kind == "bookmark":
            if case in ("destination-current", "destination-old"):
                files = 1
                owners = int(case == "destination-current")
            elif case == "stage-pending":
                files += 1
                owners += 1
            elif case == "stage-replaced":
                files += 1
                owners = 2 if label == "overlap" else 1
            elif case == "stop-stage-cold":
                files += 1
            elif case == "stage-after-cold":
                files += int(phase == "final")
                owners = int(phase == "final")
            elif case == "remove-pending":
                owners = 2
        result.append(f"{kind} {files+1} {owners} {files-owners} 1 0 0 0")
    return result


def session_answer(phase, case):
    if case == "lock":
        return ["locked"]
    lines = ["load " + load_answer(case), "pre blocked"]
    def inspect(label):
        blocked = case in ("reset-fail", "reset-after")
        if phase == "baseline" or blocked:
            lines.append(label + (" blocked" if blocked else " saved"))
        else:
            lines.extend(inspection_answer(phase, case, label))
    def write(label):
        lines.append("write")
        if not case.endswith("-fail"):
            lines.append("installed")
        if case == "stage-inaccessible":
            lines.append("at unreadable-after")
        if case in ("stop-reset", "stop-add"):
            lines.append("at interruption")
        else:
            lines.append(label + (" failed" if case.endswith(("-after", "-fail")) else " saved"))
    if case == "progress":
        write("progress")
    elif case in RESET:
        if case == "reset-partial":
            lines += ["write", "installed", "at unreadable-after", "reset saved", "at restore"]
        else:
            write("reset")
        if case != "stop-reset":
            inspect("again")
            if phase != "baseline":
                if case in ("reset-fail", "reset-after"):
                    lines.append("first absent")
                else:
                    inspect("first")
    elif case in FAILED:
        lines.append("flush blocked")
    elif case.endswith("-cold"):
        if case.startswith("order-"):
            lines.append("order " + " ".join(ident(n) for n in (13, 12, 11)))
        inspect("active")
    elif case == "stop-mixed":
        lines += ["key *", "at stage-and-install"]
        write("remove")
        lines += ["held true"] * 4
        inspect("mixed")
        lines.append("at interruption")
    elif case in ("order-rekey", "order-reversed"):
        lines += ["key *", "at two-additions"]
        earlier, later = ("first", "second") if case == "order-rekey" else ("second", "first")
        write(earlier)
        lines.append("at first-write")
        write(later)
        lines.append("held false false")
    elif case == "retire-empty":
        lines += ["empty true true true", "released false true", "reuse true", "key *", "fresh true true"]
    elif case == "stale-keys":
        lines += ["foreign failed", "alias failed", "update saved"]
    elif case.startswith("add-") or case == "stop-add":
        lines += ["lease", "other true", "at install"]
        if case == "add-pending":
            inspect("active")
        elif case == "add-detach":
            lines.append("pending true false true failed true false")
            inspect("waiting")
            lines += RETIRED + ["finished false true"]
        else:
            if case != "add-abort":
                write("add")
            if case != "stop-add":
                if phase == "final":
                    if case == "add-saved":
                        lines += ["release absent", "release absent", "finished false false"]
                    else:
                        lines += RETIRED + ["finished false true"]
                lines.append("late failed")
    elif case.startswith("stage-") or case == "stop-stage":
        if phase == "final":
            lines.append("reserved vacant true true")
        lines += ["key *", "at stage"]
        if case == "stage-pending":
            inspect("active")
        elif case == "stage-readers":
            lines += ["discard true false true", "next true true", "late false false", "last true false"]
        elif case != "stop-stage":
            if case != "stage-discard":
                write("stage")
            if phase == "final":
                if case == "stage-replaced":
                    lines.append("before publication true false false")
                    inspect("overlap")
                    lines += ["reentrant true true true false", "after publication true true false true"]
                    inspect("settled")
                else:
                    if case == "stage-discard":
                        lines.append("during true true failed false")
                    lines.append("inspection true true" if case == "stage-inaccessible" else "inspection false false")
                    if case in ("stage-moved", "stage-saved", "stage-inaccessible"):
                        lines.append("discard false true false")
                        lines.append("retired false true false" if case == "stage-moved" else "retired true false false")
                    else:
                        lines += ["discard true true false", "retired false false true"]
    elif case in ("attempt", "attempt-fail"):
        write("attempt")
    elif case.startswith(("occupied", "collision", "inaccessible")) or case == "search":
        if phase != "final":
            lines.append("conflict false")
        else:
            limited = case.startswith("inaccessible") or case == "search"
            status = "inaccessible" if case.startswith("inaccessible") else "vacant"
            if limited:
                lines.append("at limit")
            if case == "inaccessible":
                lines.append("choice false inaccessible true")
            else:
                lines += ["conflict true", "key *", f"choice true {status} true"]
            lines += ["unused true true false", "free false"]
            if limited:
                lines.append("destination vacant true false false" if case == "search"
                             else "destination inaccessible false true false")
    elif case == "early" or case.startswith("remove"):
        if case != "early":
            write("remove")
        if case == "remove-pending":
            inspect("active")
        elif phase == "final":
            if case == "remove-fail":
                lines += ["release absent", "live false"]
            else:
                if case in ("early", "remove-after"):
                    lines += ["release absent", "release absent", "held false false", "retired false false"]
                else:
                    lines += RETIRED + ["held false false"]
                    lines.append("retired false true" if case == "remove-moved" else "retired true false")
        elif case != "remove-fail":
            lines.append("finalized")
    else:
        if case == "partial":
            lines.append("at unreadable")
        inspect("active")
        if case == "schema5":
            inspect("again")
    return lines


def staged_name(key):
    return PROFILE + "Bookmarks/" + key + ".bookmark"


def session_expected(tree, phase, case, stage_key):
    if case.endswith("-cold") or case.startswith("schema") or case in (
            "missing", "reset", "reset-partial", "partial", "stage-pending", "add-pending", "remove-pending"):
        if phase == "baseline":
            for k, folder in BUCKETS.items():
                if case == "partial" and k == "bookmark":
                    continue
                remove_expected(tree, PROFILE + folder + "/LocalBackup")
                if case not in ("missing",):
                    if case in ("reset", "reset-partial", "stop-reset-cold"):
                        remove_expected(tree, filename(k, 1))
                    if k == "bookmark" and case == "stage-after-cold":
                        remove_expected(tree, filename(k, 1))
                    if not (k == "bookmark" and case == "remove-pending"):
                        remove_expected(tree, filename(k, 2))
            if case == "stop-stage-cold":
                remove_expected(tree, staged_name(stage_key))
    elif case == "attempt":
        remove_expected(tree, filename("fastresume", 1))
    elif phase != "final":
        direct = {"early": 1, "remove": 1, "remove-moved": 1, "occupied": 2, "collision": 2,
                  "add-abort": 3, "add-fail": 3, "add-after": 3}
        if case.startswith("occupied-"):
            remove_expected(tree, filename(case.split("-")[1], 2))
        if case in direct and (direct[case] != 3 or filename("torrent", 3) in tree):
            for k in BUCKETS:
                remove_expected(tree, filename(k, direct[case]))
            if case == "remove-moved":
                remove_expected(tree, filename("bookmark", 2))
        if case == "stage-saved":
            remove_expected(tree, filename("bookmark", 1))
        if case in ("stage-discard", "stage-fail", "stage-after") and stage_key:
            remove_expected(tree, staged_name(stage_key))
    return tree


def compare_members(candidate, members):
    require(candidate == dict(schemaVersion=5, torrents=members), "durable membership " + repr(candidate))


def validate_write(work, case, want, actual, stage_key, first_write=False):
    # A successful write and a lost response both require the exact new durable membership.
    if case in ("reset", "reset-partial", "reset-after", "stop-reset", "remove", "remove-moved", "remove-pending", "remove-after"):
        members = []
    elif case == "stop-mixed":
        members = [record(work, 1)]
    elif case in ("order-rekey", "order-reversed"):
        require(stage_key is not None, "no replacement identity")
        earlier = dict(record(work, 2), torrentID=stage_key, archivedTorrentRelativePath=stage_key + ".torrent")
        later = record(work, 3)
        members = [later, earlier, record(work, 1)]
        if first_write:
            members = [earlier if case == "order-rekey" else later, record(work, 1)]
    elif case in ("add-saved", "add-after", "stop-add"):
        members = [record(work, 3), record(work, 1)]
    elif case in ("stage-saved", "stage-after", "stage-moved", "stage-inaccessible", "stage-replaced"):
        require(stage_key is not None, "no staged identity")
        members = [dict(record(work, 1), destinationBookmarkID=stage_key)]
    elif case == "progress":
        members = [dict(record(work, 1), progress=0.45)]
    elif case == "attempt":
        members = [dict(record(work, 1), attemptID=ident(12))]
    else:
        return
    s = actual[SESSION]
    require(stat.S_ISREG(s[2]) and s[3] == 1 and s[:2] != want[SESSION][:2], "no atomic replacement")
    candidate = json.loads((work / SESSION).read_bytes())
    stamp = candidate.pop("savedAt")
    require(isinstance(stamp, (float, int)) and stamp > 0, "missing timestamp")
    compare_members(candidate, members)
    want[SESSION] = s

def cases(phase, stage):
    if stage == "C":
        return SESSION_CASES + ([] if phase == "baseline" else ["progress"]) + (FINAL_CASES if phase == "final" else [])
    basic = ["rights", "protected", "unprotected", "error"]
    if stage == "A":
        return basic
    if phase != "baseline":
        basic.extend(["alias-root", "alias-session", "alias-folder"])
    if phase == "final":
        basic.extend(["direct-search", "direct-noaccess"])
    return basic + ["mixed", "boundary", "overflow", "many", "direct-ordinary", "direct-directory", "direct-symlink",
                    "direct-hardlink", "direct-dangling", "direct-missing", "direct-denied",
                    "direct-race-file", "direct-race-parent"]


def answer(phase, stage, case):
    lines = ["begin " + case, "twin ok/ok", "neighbor 1/1", "at rights"]
    if stage == "C" and case != "rights":
        lines += session_answer(phase, case)
        if case in ("stop-reset", "stop-add", "stop-stage", "stop-mixed"):
            return lines
    elif case.startswith("direct"):
        if phase != "final":
            if case.startswith("direct-race"):
                lines.append("at replace")
            lines.append("direct legacy")
        else:
            if case in ("direct-search", "direct-noaccess"):
                lines.append("at restricted")
            for k in BUCKETS:
                if case.startswith("direct-race"):
                    lines.append("at replace-" + k)
                if case in ("direct-directory", "direct-dangling", "direct-symlink", "direct-hardlink"):
                    lines.append(k + " 1 0 0 1 0 0 0 0 0 ok")
                elif case == "direct-race-file":
                    lines.append(k + " 1 0 0 0 0 1 0 0 1 changed")
                elif case == "direct-race-parent":
                    lines.append(k + " 1 0 1 0 0 1 0 0 0 changed")
                elif case == "direct-noaccess":
                    lines.append(k + " 0 0 0 0 0 1 0 0 0 errno-" + str(errno.EACCES))
                elif case == "direct-missing":
                    lines.append(k + " 0 0 0 0 0 0 0 1 0 ok")
                else:
                    lines.append(k + " 1 0 1 0 0 0 0 0 0 ok")
            lines.append("retired true false false")
    elif case != "rights":
        for k in (["torrent"] if stage == "A" else BUCKETS):
            if phase == "baseline":
                lines.append(k + " legacy")
            elif case in ("alias-root", "alias-session") or (case == "alias-folder" and k == "torrent"):
                lines.append(k + " 0 0 0 0 0 1 0")
            elif case == "mixed":
                lines.append(k + " 11 1 2 5 3 0 0")
            elif k == "torrent" and case in ("boundary", "overflow", "many"):
                lines.append(k + " 512 0 0 0 512 0 " + ("0" if case == "boundary" else "1"))
            elif case == "error" and (stage == "A" or k == "bookmark"):
                lines.append(k + " 0 0 0 0 0 1 0")
            else:
                lines.append(k + (" 3 0 2 1 0 0 0" if case == "unprotected" else " 3 1 1 1 0 0 0"))
    return lines + ["end " + case]


def expected_tree(before, phase, stage, case, stage_key=None):
    tree = json.loads(json.dumps(before))
    if stage == "C":
        return session_expected(tree, phase, case, stage_key)
    if case.startswith("direct"):
        if phase != "final" and case not in ("direct-dangling", "direct-missing", "direct-denied"):
            for k in BUCKETS:
                remove_expected(tree, filename(k, 2))
    elif phase == "baseline" and case != "rights":
        for k in (["torrent"] if stage == "A" else BUCKETS):
            if case == "error" and (stage == "A" or k == "bookmark"):
                continue
            folder = PROFILE + BUCKETS[k] + "/"
            if case in ("boundary", "overflow", "many") and k == "torrent":
                for file in list(tree):
                    if file.startswith(folder + "unknown-"):
                        remove_expected(tree, file)
                continue
            remove_expected(tree, folder + "LocalBackup")
            remove_expected(tree, filename(k, 2))
            if case == "mixed":
                for name in list(tree):
                    if (name.startswith(folder) and name != filename(k, 1)
                            and "/" not in name[len(folder):]):
                        remove_expected(tree, name)
            if case == "unprotected":
                remove_expected(tree, filename(k, 1))
    return tree


def compare_tree(want, actual):
    require(want.keys() == actual.keys(), f"names missing {want.keys()-actual.keys()}, extra {actual.keys()-want.keys()}")
    for key, old in want.items():
        current = actual[key]
        # Directory link counts can include each child on APFS. The complete child set
        # is compared above. For non-directories the count is part of the assertion.
        if stat.S_ISDIR(old[2]):
            require(old[:3] == current[:3], f"directory identity {key}")
        else:
            require(old == current, f"object {key}: {old} vs {current}")


def compare_events(expected, lines):
    require(lines == expected, "incomplete or incorrect " + repr(lines))


def check_substitution(before, mid, case, kinds):
    expected = dict(before)
    for kind in kinds:
        key = filename(kind, 2)
        moved = "Caches/original-" + kind
        parent = str(Path(key).parent)
        if case.endswith("parent"):
            require(moved in mid and mid[moved][:3] == before[parent][:3]
                    and mid[parent][:2] != before[parent][:2], "no parent substitution")
            for original in before:
                if original == parent or original.startswith(parent + "/"):
                    expected[moved + original[len(parent):]] = expected.pop(original)
            expected[parent] = mid[parent]
            moved += "/" + Path(key).name
        else:
            expected[moved] = before[key]
        require(moved in mid and mid[moved] == before[key] and mid[key][:2] != before[key][:2]
                and mid[key][2:] == before[key][2:], "no same-byte substitution")
        expected[key] = mid[key]
    compare_tree(expected, mid)


def negative_controls(logs, plan, reference):
    # Apply the same comparison functions to deliberate corruption, away from all runs.
    rejected = []
    def reject(label, fn, *args):
        try:
            fn(*args)
        except RuntimeError:
            rejected.append(label)
        else:
            raise RuntimeError("false success: " + label)
    test = "schema5" if plan["stage"] == "C" else "protected"
    protocol = plan["cases"][test]["expected"]
    for label, corrupt in (("empty", []), ("skip", protocol[:-1]), ("duplicate", protocol + protocol[-1:]),
                           ("no action", protocol[:4] + protocol[-1:]),
                           ("owner", protocol[:4] + ["foreign"] + protocol[5:]),
                           ("false success", protocol[:-2] + ["success"] + protocol[-1:])):
        reject(label, compare_events, protocol, corrupt)
    target = filename("torrent", 1)
    for label, field in (("inode", 1), ("link count", 3), ("bytes", 5)):
        fake = dict(reference)
        fake[target] = list(reference[target])
        fake[target][field] = "invalid"
        reject(label, compare_tree, reference, fake)
    reject("missing", compare_tree, reference, {k: v for k, v in reference.items() if k != target})
    reject("extra", compare_tree, reference, dict(reference, extra=[]))
    for role in ("file", "parent"):
        reject("no swap " + role, check_substitution, reference, reference, role, ["torrent"])
    if plan["phase"] == "final":
        def replace_event(case, label, correct, wrong):
            intended = plan["cases"][case]["expected"]
            require(intended.count(correct) == 1, "bad control " + label)
            other = [wrong if line == correct else line for line in intended]
            reject(label, compare_events, intended, other)
        if plan["stage"] == "C":
            rows = [record(logs, i) for i in (3, 2, 1)]
            reject("wrong durable order", compare_members, dict(schemaVersion=5, torrents=[rows[1], rows[0], rows[2]]), rows)
            replace_event("destination-current", "wrong current key", "bookmark 2 1 0 1 0 0 0", "bookmark 2 0 1 1 0 0 0")
            replace_event("destination-old", "wrong old key", "bookmark 2 0 1 1 0 0 0", "bookmark 2 1 0 1 0 0 0")
            replace_event("remove-moved", "retired owner swapped", "retired false true", "retired true false")
            replace_event("stage-replaced", "early retirement", "before publication true false false",
                          "before publication false false true")
            replace_event("add-detach", "double release", "release absent", "release 1 1 1 false")
            replace_event("inaccessible", "unavailable as vacant", "choice false inaccessible true", "choice false vacant true")
        else:
            replace_event("protected", "lost protection", "torrent 3 1 1 1 0 0 0", "torrent 3 0 2 1 0 0 0")
            if plan["stage"] == "B":
                replace_event("direct-race-file", "replacement unobserved",
                              "bookmark 1 0 0 0 0 1 0 0 1 changed", "bookmark 1 0 1 0 0 0 0 0 0 ok")
                replace_event("direct-noaccess", "inaccessible as absent",
                              "fastresume 0 0 0 0 0 1 0 0 0 errno-13", "fastresume 0 0 0 0 0 0 0 1 0 ok")
    put(logs / "rejected", rejected)


def configure(root, label):
    parts = label.split("-")
    require(re.fullmatch(r"[0-9]{4}-(baseline|bulk|final)-[ABC]", label), "invalid label")
    _, phase, stage = parts
    c = root / "compiler" / label
    binpath = root / "candidate" / label
    logs = root / "logs" / label
    inputs = sources(phase, stage)
    args = [str(TOOL / "swiftc"), *CONFIG, "-DS02_" + stage, "-DS02_" + phase.upper(),
            "-module-cache-path", str(c / "modules"), *(str(c / n) for n in inputs),
            "-o", str(c / "probe")]
    checks = {}
    for case in cases(phase, stage):
        work = root / "runs" / (label + "-" + case.removesuffix("-cold"))
        checks[case] = dict(input=case + "|" + str(work) + "|" + str(root / "neighbor/marker"),
                            argv=[SANDBOX, "-f", str(logs / (case + ".sb")), str(binpath)],
                            env=environment(work), sandbox=profile(binpath, work).decode(),
                            expected=answer(phase, stage, case))
    return dict(phase=phase, stage=stage, label=label,
                sources={n: sha(data) for n, data in inputs.items()},
                verifier=sha(Path(__file__).read_bytes()), marker=check_marker(root / "neighbor/marker"),
                compile=[SANDBOX, "-f", str(logs / "compile.sb"), *args],
                env=environment(c, True), compilerProfile=profile(TOOL / "swiftc", c, True).decode(), cases=checks)


def observe(check, logs, command, cwd, name, env, timeout=120):
    check()
    args = list(map(str, command))
    put(logs / (name + ".command"), args)
    start = time.monotonic()
    p = subprocess.run(args, cwd=cwd, env=env, close_fds=True, capture_output=True,
                       stdin=subprocess.DEVNULL, timeout=timeout)
    put(logs / (name + ".out"), p.stdout)
    put(logs / (name + ".err"), p.stderr)
    put(logs / (name + ".status"), dict(code=p.returncode, seconds=time.monotonic()-start))
    require(p.returncode == 0, f"{name} {p.returncode}: " + p.stderr.decode(errors="replace")[-2400:])
    check()
    return p.stdout


def inspect_binary(check, logs, c, env, inputs):
    binary = c / "probe"
    require(binary.is_file() and not binary.is_symlink(), "missing product")
    def tool(name, *args):
        command = [SANDBOX, "-f", logs / "compile.sb", TOOL / name, *args, binary]
        return observe(check, logs, command, c, name, env).decode()
    libraries = tool("otool", "-L")
    deps = [s.strip().split(" (")[0] for s in libraries.splitlines()[1:]]
    require(deps and all(x.startswith(("/usr/lib/", "/System/Library/Frameworks/")) for x in deps),
            "unexpected library " + repr(deps))
    symbols = tool("nm", "-arch", "arm64")
    require(len(re.findall(r"\bT _main$", symbols, re.M)) == 1, "entry point")
    require("TorrentArchiveStore" in symbols and "DataDirectories" in symbols, "missing Swift store")
    require(not re.search(r"ShatlApp|XCTest|SwiftUI|AppKit|Sparkle|Libtorrent|libtorrent|RuntimeEnvironment|"
                          r"URLSession| _(?:socket|connect|fork|posix_spawn|execve)$",
                          libraries + symbols, re.M), "unexpected code")
    for n, h in inputs.items():
        require(sha((c / n).read_bytes()) == h, "source changed during build")


def measure_coverage(check, logs, c, env, work, case, phase, stage):
    raw = work / "coverage.profraw"
    require(raw.is_file() and not raw.is_symlink() and raw.stat().st_size > 0, "missing raw coverage")
    # Copies (also binary) are kept in the read-only verifier's area, not the child's.
    put(c / (case + ".raw"), raw.read_bytes())
    prof = c / (case + ".profdata")
    def tool(name, *args):
        return observe(check, logs, [SANDBOX, "-f", logs / "compile.sb", TOOL / name, *args],
                       c, case + "." + name, env)
    tool("llvm-profdata", "merge", "-num-threads=1", "-sparse", c / (case + ".raw"), "-o", prof)
    doc = json.loads(tool("llvm-cov", "export", "-num-threads=1", "-instr-profile=" + str(prof), c / "probe"))
    functions = doc["data"][0]["functions"]
    paths = [x for x in doc["data"][0]["files"] if x["filename"].endswith("/DataDirectories.swift")]
    require(len(paths) == 1, "missing path coverage")
    for line in (20, 24, 31, 35):
        counts = [s[2] for s in paths[0]["segments"] if s[0] == line and s[4]]
        require(counts == [0], "fallback path taken or unknown")
    origins = {Path(x) for f in functions for x in f["filenames"] if x.endswith(".swift")}
    require(origins and all(x.parent == c and (c / x.name).is_file() for x in origins), "coverage source paths " + repr(origins))
    used = {f["name"]: f["count"] for f in functions if f["count"]}
    put(logs / (case + ".called"), used)
    def count(fragment):
        return sum(v for n, v in used.items() if fragment in n)
    called_rows = {}
    sweeps = {key: 0 for key in ("TorrentArchiveStore", "BookmarkStore", "ResumeDataStore")}
    direct = {name: 0 for name in ("inspectArchive", "retireBookmark", "inspectResumeData", "removeResumeData")}
    for f in functions:
        if not f["count"] or not f["regions"]:
            continue
        first = f["regions"][0]
        source = Path(f["filenames"][first[5]])
        if source in origins:
            source_lines = source.read_text().splitlines()
            definition = source_lines[first[0] - 1].strip()
            if source.stem in sweeps:
                signature = definition
                if definition.startswith(")"):
                    signature = " ".join(source_lines[max(0, first[0]-3):first[0]])
                for method in direct:
                    if "func " + method + "(" in signature:
                        direct[method] += f["count"]
            called_rows[(source.name, first[0])] = definition
            if "func cleanupOrphaned" in definition:
                sweeps[source.stem] += f["count"]
    put(logs / (case + ".rows"), {f"{k[0]}:{k[1]}": v for k, v in called_rows.items()})
    require(not any(("func " + op + "(") in row for op in ("makeBookmarkData", "resolveURL", "stageDestination",
                    "saveBookmarkData", "saveBookmark", "resolveFreshURL") for row in called_rows.values()),
            "unexpected permission lookup")
    if phase != "baseline" and case in ("boundary", "overflow", "many"):
        # 512 first-level entries in Torrents plus three entries in each of the two other directories.
        require(count("classify") == 518, "unbounded inspection or false truncation")
    if case == "rights":
        require(all(s == "main.swift" for (s, _) in called_rows), "unexpected work during control")
    elif stage != "C" and not case.startswith("direct"):
        require(count("cleanupOrphaned") > 0, "missing reconciliation")
        if stage == "B":
            for owner in ("TorrentArchiveStore", "BookmarkStore", "ResumeDataStore"):
                require(any(owner in n and "cleanup" in n for n in used), "missing inspection for " + owner)
    elif stage == "B" and case.startswith("direct"):
        methods = (("inspectArchive", "retireBookmark", "inspectResumeData") if phase == "final"
                   else ("removeArchive", "removeBookmark", "removeResumeData"))
        for owner, method in zip(("TorrentArchiveStore", "BookmarkStore", "ResumeDataStore"), methods):
            source = (c / (owner + ".swift")).read_text().splitlines()
            require(any(s == owner + ".swift" and "func " + method + "(" in " ".join(source[max(0, n-3):n])
                        for s, n in called_rows), "missing direct path " + method)
        require(not any(sweeps.values()), "single-key operation enumerated directories")
    if phase == "final":
        triple = int((stage == "B" and case.startswith("direct")) or case in
                     ("add-abort", "add-after", "add-fail", "add-detach", "retire-empty", "remove", "remove-moved"))
        bookmark_only = int(case in ("search", "inaccessible", "inaccessible-occupied", "stage-saved",
                                     "stage-fail", "stage-after", "stage-discard", "stage-moved", "stage-inaccessible", "stage-replaced"))
        if case == "stage-readers":
            bookmark_only = 2
        require(direct == dict(inspectArchive=triple, retireBookmark=triple+bookmark_only, inspectResumeData=triple,
                               removeResumeData=int(case == "attempt")), "unexpected direct path " + repr(direct))
        require(count("clearActiveScopedURL") == triple + bookmark_only, "missing or extra access retirement")
    if stage == "C" and case not in ("rights", "lock"):
        rows = [v for (s, _), v in called_rows.items() if s == "SessionStore.swift"]
        require(any("func load(" in v for v in rows), "missed owner")
        require(any("func reconcileOrphanedArtifacts(" in v for v in rows), "missed gate")
        sweep = (case.startswith("schema") or case.endswith("-cold") or case in
                 ("stage-pending", "remove-pending", "add-pending", "add-detach", "partial", "reset", "reset-partial",
                  "missing", "destination-current", "destination-old", "stop-mixed"))
        expected = 2 if case in ("schema5", "reset", "reset-partial", "stage-replaced") else int(sweep)
        require(all(n == expected for n in sweeps.values()), "unexpected sweep count " + str(sweeps))
    return len(used)


def exercise(check, root, plan, case, work, logs, before, want, stack):
    spec = plan["cases"][case]
    stage_key = None
    previous = logs / (case.removesuffix("-cold") + ".key")
    if case.endswith("-cold") and previous.exists():
        stage_key = json.loads(previous.read_bytes())
    expected = spec["expected"]
    put(logs / (case + ".sb"), spec["sandbox"].encode())
    check()
    start = time.monotonic()
    proc = subprocess.Popen(spec["argv"], cwd=work, env=spec["env"], close_fds=True,
                            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, bufsize=0)
    lines = []
    started = None
    elapsed = None
    error = b""
    tail = b""
    try:
        proc.stdin.write((spec["input"] + "\n").encode())
        with selectors.DefaultSelector() as sel:
            for pipe in (proc.stdout, proc.stderr):
                sel.register(pipe, selectors.EVENT_READ)
            while sel.get_map():
                left = 15 - (time.monotonic() - start)
                require(left > 0, "timeout " + case)
                for item, _ in sel.select(left):
                    chunk = os.read(item.fd, 65536)
                    if not chunk:
                        sel.unregister(item.fd)
                        continue
                    if item.fileobj == proc.stderr:
                        error += chunk
                        raise RuntimeError("child stderr: " + error.decode(errors="replace")[:1600])
                    tail += chunk
                    require(len(tail) < 65536, "event too large")
                    while b"\n" in tail:
                        line, tail = tail.split(b"\n", 1)
                        if line.startswith(b"end ") and started is not None:
                            elapsed = time.monotonic() - started
                        if line.startswith(b"key "):
                            stage_key = line[4:].decode()
                            require(re.fullmatch(r"[0-9A-F]{8}-[0-9A-F]{4}-4[0-9A-F]{3}-[89AB][0-9A-F]{3}-[0-9A-F]{12}", stage_key)
                                    and stage_key not in {ident(n) for n in range(1, 6)}, "bad key")
                            put(logs / (case + ".key"), stage_key)
                            line = b"key *"
                        lines.append(line.decode())
                        require(lines == expected[:len(lines)], f"unexpected event {case} {lines} vs {expected}")
                        if line.startswith(b"at "):
                            step = line[3:].decode()
                            check()
                            require(plan["marker"] == check_marker(root / "neighbor/marker"), "neighbor")
                            if step == "restore":
                                (work / PROFILE / "Bookmarks").chmod(0o700)
                            mid = snapshot(work, stack if step == "first-write" else None)
                            put(logs / (case + ".at-" + step), mid)
                            if step == "restore":
                                expected_mid = dict(before)
                                validate_write(work, case, expected_mid, mid, stage_key)
                                if plan["phase"] == "baseline":
                                    for kind in ("torrent", "fastresume"):
                                        remove_expected(expected_mid, PROFILE + BUCKETS[kind] + "/LocalBackup")
                                        for n in (1, 2):
                                            remove_expected(expected_mid, filename(kind, n))
                                compare_tree(expected_mid, mid)
                            elif step == "first-write":
                                put(logs / (case + ".first-session"), (work / SESSION).read_bytes())
                                validate_write(work, case, want, mid, stage_key, first_write=True)
                                compare_tree(want, mid)
                                before[SESSION] = mid[SESSION]
                            elif step in ("interruption", "unreadable-after"):
                                expected_mid = dict(before)
                                validate_write(work, case, expected_mid, mid, stage_key)
                                compare_tree(expected_mid, mid)
                            else:
                                compare_tree(before, mid)
                            if step in ("unreadable", "unreadable-after"):
                                (work / PROFILE / "Bookmarks").chmod(0)
                            if step == "limit":
                                (work / PROFILE / "Bookmarks").chmod(0o300 if case == "search" else 0)
                            if step == "restricted":
                                for bucket in BUCKETS.values():
                                    (work / PROFILE / bucket).chmod(0o300 if case == "direct-search" else 0)
                            if step in ("stage", "install", "stage-and-install", "two-additions"):
                                if step in ("stage", "stage-and-install"):
                                    put(work / staged_name(stage_key), b"temporary bookmark")
                                if step != "stage":
                                    for kind in BUCKETS:
                                        put(work / filename(kind, 3), fixture(kind))
                                        if step == "two-additions":
                                            put(work / PROFILE / BUCKETS[kind] / (stage_key + "." + kind), fixture(kind))
                                mid = snapshot(work, stack)
                                put(logs / (case + ".prepared"), mid)
                                before.clear()
                                before.update(mid)
                                want.clear()
                                want.update(expected_tree(mid, plan["phase"], plan["stage"], case, stage_key))
                                put(logs / (case + ".prepared-expected"), want)
                            if step == "replace" or step.startswith("replace-"):
                                kinds = BUCKETS if step == "replace" else [step.removeprefix("replace-")]
                                for k in kinds:
                                    swap(work, case, k)
                                mid = snapshot(work, stack)
                                check_substitution(before, mid, case, kinds)
                                output = case + "." + step
                                put(logs / (output + ".replacement"), mid)
                                before.clear()
                                before.update(mid)
                                want.clear()
                                want.update(expected_tree(mid, plan["phase"], plan["stage"], case))
                                put(logs / (output + ".replacement-expected"), want)
                            if step == "rights":
                                started = time.monotonic()
                            proc.stdin.write(("continue " + step + "\n").encode())
        require(proc.wait(timeout=2) == 0 and not tail and not error, "incomplete " + repr(lines))
        compare_events(expected, lines)
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.wait()
        put(logs / (case + ".receipt"), dict(pid=proc.pid, elapsed=time.monotonic()-start, status=proc.returncode,
                                             lines=lines, afterRights=elapsed,
                                             stderr=error.decode(errors="replace"), tail=tail.hex()))
        for stream in (proc.stdin, proc.stdout, proc.stderr):
            stream.close()
    check()
    require(check_marker(root / "neighbor/marker") == plan["marker"], "neighbor after")
    if case in ("partial", "search", "inaccessible", "inaccessible-occupied", "stage-inaccessible"):
        (work / PROFILE / "Bookmarks").chmod(0o700)
    if case in ("direct-search", "direct-noaccess"):
        for bucket in BUCKETS.values():
            (work / PROFILE / bucket).chmod(0o700)
    return stage_key


def run(root, label, seal, check):
    plan = configure(root, label)
    phase, stage = plan["phase"], plan["stage"]
    logs = root / "logs" / label
    c = root / "compiler" / label
    candidate = root / "candidate" / label
    require(sha(encoded(plan)) == seal and (root / "control" / label).read_bytes() == encoded(plan), "wrong plan")
    logs.mkdir()
    c.mkdir()
    put(logs / "compile.sb", plan["compilerProfile"].encode())
    put(c / "verify_artifacts.py", Path(__file__).read_bytes())
    for name, data in sources(phase, stage).items():
        require(sha(data) == plan["sources"][name], "wrong version")
        put(c / name, data)
    print("Compiling", label, flush=True)
    observe(check, logs, plan["compile"], c, "swiftc", plan["env"])
    inspect_binary(check, logs, c, plan["env"], plan["sources"])
    product = (c / "probe").read_bytes()
    put(candidate, product)
    candidate.chmod(0o500)
    put(logs / "product", {"sha256": sha(product)})
    result = {}
    for case in cases(phase, stage):
        print("Checking", case, flush=True)
        work = root / "runs" / (label + "-" + case.removesuffix("-cold"))
        if not case.endswith("-cold"):
            work.mkdir()
            frame(work)
            if stage == "C":
                session_input(work, case)
            else:
                storage_input(work, stage, case)
        private(work)
        with contextlib.ExitStack() as stack:
            before = snapshot(work, stack)
            if case == "lock":
                holder = stack.enter_context((work / "ApplicationSupport/Shatl.lock").open("r+b"))
                fcntl.flock(holder, fcntl.LOCK_EX | fcntl.LOCK_NB)
            old_key = logs / (case.removesuffix("-cold") + ".key")
            key = json.loads(old_key.read_bytes()) if case.endswith("-cold") and old_key.exists() else None
            if case.endswith("-cold"):
                compare_tree(json.loads((logs / (case.removesuffix("-cold") + ".after")).read_bytes()), before)
            want = expected_tree(before, phase, stage, case, key)
            if case == "rights":
                negative_controls(logs, plan, before)
            put(logs / (case + ".before"), before)
            put(logs / (case + ".expected"), want)
            require(candidate.read_bytes() == product, "executable changed")
            key = exercise(check, root, plan, case, work, logs, before, want, stack)
            actual = snapshot(work)
            put(logs / (case + ".after"), actual)
            if stage == "C":
                validate_write(work, case, want, actual, key)
            compare_tree(want, actual)
        result[case] = measure_coverage(check, logs, c, plan["env"], work, case, phase, stage)
    require(set(result) == set(plan["cases"]) and configure(root, label) == plan, "changed plan")
    put(logs / "verified", dict(machineCode=sha(product), plan=seal, cases=result))
    print("VERIFIED", label, len(result), sha(product))


if __name__ == "__main__":
    require(sys.flags.isolated and sys.flags.dont_write_bytecode and sys.flags.no_site, "use -I -B -S")
    require(os.getuid() != 0 and os.getpriority(os.PRIO_PROCESS, 0) >= 12, "non-root nice -n 12 required")
    os.umask(0o077)
    with serial() as check:
        require(len(sys.argv) == 5 and sys.argv[1] in ("plan", "run"), "plan ROOT|new PHASE A|B|C or run ROOT LABEL SHA256")
        mode, arg, a, b = sys.argv[1:]
        require(mode == "plan" or arg != "new", "need prepared input")
        root = tree(arg)
        if mode == "plan":
            label = "%04d-%s-%s" % (len(list((root / "control").iterdir())) + 1, a, b)
            plan = configure(root, label)
            put(root / "control" / label, plan)
            print(str(root), label, sha(encoded(plan)))
            print(json.dumps(plan["sources"]), "verifier", plan["verifier"])
        else:
            run(root, a, b, check)
