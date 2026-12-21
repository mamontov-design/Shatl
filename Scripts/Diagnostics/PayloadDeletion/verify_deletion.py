#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 Mamontov Design
# SPDX-License-Identifier: GPL-3.0-only
"""S02 / 20. Run with nice -n 12 python3 -I -B -S. No project or test host.

pack ROOT
plan ROOT LABEL REVIEWED_FS_SHA
build ROOT LABEL PLAN_SHA
run ROOT LABEL PLAN_SHA BUILD_SHA
Use a new numeric label per attempt. Build never enters the candidate.
"""
import contextlib
import ctypes
import errno
import fcntl
import hashlib
import itertools
import json
import os
from pathlib import Path
import re
import resource
import selectors
import stat
import subprocess
import sys
import time

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[2]
SOURCE = REPO / "App/Core/Filesystem/Payload"
DEV = Path("/Applications/Xcode.app/Contents/Developer")
BIN = DEV / "Toolchains/XcodeDefault.xctoolchain/usr/bin"
SDK = DEV / "Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk"
SANDBOX = "/usr/bin/sandbox-exec"
DYLD = Path("/System/Library/Sandbox/Profiles/dyld-support.sb")
FS = "SecureTorrentPayloadFileSystem.swift"
ORIGINAL = "b7a79b24846ae8aa0d178eaf397bd1b60f2e7e7434a5140780e5baedf91c6b1d"
SAFETY = "3143af4e98adf2f7b972f940888df9f84faea00eea7f7f2ed2a10f9527d3173a"
LOCATOR = "f8f82ac7e501dcc7e44fb8259db869885e6c219c3f30a6e8ba91b14f6d7422ec"
DECL = "49986c3bcbbbd0f4507e31cdf674d7337110456ae579529b24aeecd537810e6c"
EXTRACT = "1be5cf702da796a0b44487794ed4e6ad9f9f00bd2bfc6234de3d9916b62c5296"
FLAGS = ["-target", "arm64-apple-macosx26.0", "-sdk", str(SDK), "-swift-version", "6",
         "-strict-concurrency=complete", "-default-isolation", "MainActor",
         "-enable-upcoming-feature", "MemberImportVisibility",
         "-enable-upcoming-feature", "InferIsolatedConformances",
         "-enable-upcoming-feature", "NonisolatedNonsendingByDefault",
         "-parse-as-library", "-module-name", "PayloadDeletion", "-DDEBUG", "-Onone",
         "-j1", "-num-threads", "1", "-whole-module-optimization", "-profile-generate",
         "-profile-coverage-mapping"]
MARKER = b"independent marker\n"
TEST_ATTR = b"org.shatl.synthetic.PayloadDeletion"
TEST_VALUE = b"only the synthetic object"
LIB = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)


def require(ok, why):
    if not ok:
        raise RuntimeError(why)


def sha(data):
    return hashlib.sha256(data).hexdigest()


def encoded(value):
    return (json.dumps(value, ensure_ascii=True, sort_keys=True, separators=(",", ":")) + "\n").encode()


def put(path, data):
    with path.open("xb") as stream:
        stream.write(data if isinstance(data, bytes) else encoded(data))


def regular(path, mode=None):
    s = path.lstat()
    require(stat.S_ISREG(s.st_mode) and s.st_uid == os.getuid() and s.st_nlink == 1
            and (mode is None or stat.S_IMODE(s.st_mode) == mode), "unsafe file " + str(path))
    return s


def private(path):
    s = path.lstat()
    require(stat.S_ISDIR(s.st_mode) and s.st_uid == os.getuid() and stat.S_IMODE(s.st_mode) == 0o700
            and path.resolve(strict=True) == path, "unsafe work directory " + str(path))


@contextlib.contextmanager
def serial():
    temp = subprocess.check_output(["/usr/bin/getconf", "DARWIN_USER_TEMP_DIR"], env={}).decode().strip()
    require(temp.startswith(("/var/folders/", "/private/var/folders/")), "unexpected temporary root")
    path = Path(temp) / "ShatlReleaseCheck.lock"
    fd = os.open(path, os.O_WRONLY | os.O_APPEND | os.O_CREAT | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600)

    def check():
        a, b = os.fstat(fd), regular(path)
        require(not os.get_inheritable(fd) and (a.st_dev, a.st_ino, a.st_mode) == (b.st_dev, b.st_ino, b.st_mode),
                "lost release lock")

    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        check()
        yield check
        check()
    finally:
        os.close(fd)


def marker(path):
    s = regular(path, 0o600)
    for flag in (os.O_RDONLY, os.O_WRONLY):
        os.close(os.open(path, flag | os.O_NOFOLLOW | os.O_CLOEXEC))
    require(path.read_bytes() == MARKER, "marker contents")
    return [s.st_dev, s.st_ino, s.st_mode, s.st_mtime_ns, sha(MARKER)]


def fixture(root):
    return root / "control/0000-baseline/fixtures"


def pack(root):
    folder = fixture(root)
    private(folder.parent)
    folder.mkdir()
    source, image, target = [folder / name for name in ("source.bin", "packed.bin", "unpacked.bin")]
    put(source, b"managed movie")
    put(target, b"synthetic destination")
    require(LIB.setxattr(os.fsencode(source), TEST_ATTR, TEST_VALUE, len(TEST_VALUE), 0, 3) == 0,
            "setxattr failed")
    # SDK copyfile.h: ALL, NOFOLLOW, EXCL (fresh image), PACK / UNPACK.
    flags = 0xF | (1 << 18) | (1 << 19)
    require(LIB.copyfile(os.fsencode(source), os.fsencode(image), None, flags | (1 << 17) | (1 << 22)) == 0,
            "pack failed")
    regular(image)
    blob = image.read_bytes()
    require(blob[:4] == b"\0\x05\x16\x07" and TEST_VALUE in blob, "missing packed test attribute")
    require(LIB.copyfile(os.fsencode(image), os.fsencode(target), None, flags | (1 << 23)) == 0,
            "unpack failed")
    value = ctypes.create_string_buffer(256)
    size = LIB.getxattr(os.fsencode(target), TEST_ATTR, value, len(value), 0, 1)
    require(size == len(TEST_VALUE) and value.raw[:size] == TEST_VALUE and blob == image.read_bytes(), "round trip")
    result = {"sha": sha(blob), "bytes": len(blob), "attribute": TEST_ATTR.decode(), "value": TEST_VALUE.hex()}
    put(folder / "inputs.json", result)
    print(result)


def sources(phase, fs_sha):
    folder = SOURCE
    for name in (FS, "TorrentPathSafety.swift", "TorrentPayloadLocator.swift"):
        regular(folder / name)
    fs = (folder / FS).read_bytes()
    safety = (folder / "TorrentPathSafety.swift").read_bytes()
    locator = (folder / "TorrentPayloadLocator.swift").read_bytes()
    lines = locator.splitlines(keepends=True)
    decl = b"".join(lines[43:48])
    extracted = b"".join(lines[:5]) + decl
    require(sha(locator) == LOCATOR and sha(decl) == DECL and sha(extracted) == EXTRACT
            and sha(safety) == SAFETY, "unreviewed dependencies")
    require(sha(fs) == fs_sha and (phase == "baseline") == (fs_sha == ORIGINAL), "wrong FS revision")
    require((b"willDeleteSidecar" in fs) == (phase == "baseline")
            and (b"GroupObservations" in fs) == (phase == "final"), "wrong phase")
    return {FS: fs, "TorrentPathSafety.swift": safety, "ManagedTorrentFile.swift": extracted,
            "main.swift": (HERE / "main.swift").read_bytes()}


def profile(binary, work, build=False):
    libs = ["/usr/lib", "/System/Library/Frameworks", "/System/Library/PrivateFrameworks",
            "/System/Library/dyld", "/System/Library/Extensions"]
    files = ["/dev/null", "/dev/urandom", "/dev/random", "/System/Library/CoreServices/SystemVersion.plist"]
    ancestors = set(work.parents) | set(binary.parents)
    rules = ["(version 1)", "(deny default)", '(import "dyld-support.sb")', "(deny network*)",
             "(allow sysctl-read)", "(allow signal (target self))",
             '(allow file-read-metadata ' + " ".join('(literal "%s")' % p for p in sorted(ancestors)) + ")",
             '(allow file-read* ' + " ".join('(literal "%s")' % s for s in files) + ")",
             '(allow file-read* file-map-executable ' + " ".join('(subpath "%s")' % p for p in libs) + ")",
             '(allow file-read* file-write* (subpath "%s"))' % work]
    if build:
        rules += ['(allow file-read* file-map-executable (subpath "%s") (subpath "%s"))' % (DEV, DEV.parent / "SharedFrameworks"),
                  '(allow process-fork)', '(allow process-exec (subpath "%s"))' % BIN,
                  '(allow file-write* (literal "/dev/null"))']
    else:
        rules += ['(allow process-exec file-map-executable file-read* (literal "%s"))' % binary]
    return "\n".join(rules) + "\n"


def environment(work, build=False):
    env = {"HOME": str(work), "TMPDIR": str(work) + "/", "CFFIXED_USER_HOME": str(work),
           "LC_ALL": "C", "LANG": "C", "PATH": "", "SWIFT_BACKTRACE": "enable=no"}
    if build:
        env.update(PATH=str(BIN), DEVELOPER_DIR=str(DEV), SDKROOT=str(SDK),
                   CLANG_MODULE_CACHE_PATH=str(work / "modules"), SWIFT_DRIVER_SWIFT_FRONTEND_EXEC=str(BIN / "swift-frontend"))
    else:
        env["LLVM_PROFILE_FILE"] = str(work / "coverage.profraw")
    return env


# Test descriptions are explicit postconditions, not an implementation of the deletion algorithm.
MOVIE = "Show/movie.bin"
NOTES = "Show/._notes.txt"
DS = "Show/.DS_Store"
PAIR = "Show/._movie.bin"
DATA = "managed movie"
TEXT = "Plain text notes. No AppleDouble metadata."
DIRECTORY = {"dir": True}
OTHER = "@Personal/target"
LINK = {"link": "../../Personal/target"}
DIR_LINK = {"link": "../Personal"}
PREFLIGHT = ["preflight"]


def item(path):
    return path[1:] if path.startswith("@") else "save/" + path


def req(i, paths, root="save/", **extra):
    return dict(id=i, root=root, paths=paths, **extra)


def issue(path, reason, kind="-", code="-"):
    return [path, reason, kind, str(code)]


def failure(path, code=errno.EACCES):
    return issue(path, "filesystem-failure", code=code)


def changed(path, kind="regular-file"):
    return issue(path, "object-changed", kind)


def veto(path, kind="regular-file"):
    return issue(path, "group-observation-changed", kind)


def mismatch(path, kind="directory"):
    return issue(path, "object-type-mismatch", kind)


def completed(deleted=(), *, protected=0, missing=(), failed=(), unsafe=(), dirs=0, side=0, errors=0, cleanup=()):
    return ["completed", list(deleted), protected, list(missing), list(failed), list(unsafe),
            dirs, side, errors, list(cleanup)]


def refused(*issues):
    return ["refused", list(issues)]


def event(tag, path, removed=None, change=()):
    return dict(line=[tag, path], drop=[] if removed is None else [removed], change=list(change))


def file(path, removed=True, change=()):
    return event("file", path, path if removed is True else (removed or None), change)


def side(path, removed=True, change=()):
    return event("sidecar", path, path if removed else None, change)


def rmdir(path, removed=True, change=()):
    return event("rmdir", path, path if removed else None, change)


def verify(path, change=()):
    return event("verify", path, change=change)


def step(line, change=()):
    return dict(line=line, drop=[], change=list(change))


class Case:
    def __init__(self, name, files, records, *, owners=(), unknown=(), ready=(), observe=(),
                 observed=None, prepared=(), tagged=None):
        self.name = name
        self.input = dict(name=name, owners=list(owners), unknown=list(unknown), observe=list(observe), remove=records)
        self.files = files
        self.tagged = tagged
        trace = [step(["begin", name]), step(["rights", "ok/ok", "1/1"])]
        if name == "rights":
            trace.append(dict(line=["positive", 0, 0], drop=["@control-file", "@control-directory"], change=[]))
        else:
            trace.append(step(["ready"], ready))
            for record in observe:
                trace.append(step(["observed", record["id"]], (observed or {}).get(record["id"], ())))
            trace.append(step(["prepared"], prepared))
        self.traces = [trace]
        self.n = 0

    def result(self, events, report, *, preflight=(), done=(), permutations=None):
        record = self.input["remove"][self.n]
        self.n += 1
        traces = []
        for trace in self.traces:
            for variant in (permutations or [events]):
                prefix = [] if report[0] == "refused" else [step(PREFLIGHT, preflight)]
                traces.append(trace + prefix + variant + [step(report), step(["done", record["id"]], done)])
        self.traces = traces
        return self

    def finish(self, work):
        require(self.n == len(self.input["remove"]), "missing outcome " + self.name)
        return dict(input=dict(self.input, directory=str(work)), files=self.files, tagged=self.tagged,
                    traces=[trace + [step(["end", self.name])] for trace in self.traces])


def cases(phase, blob, insensitive):
    old = phase == "baseline"
    final = phase == "final"
    result = {}

    def add(case):
        require(case.name not in result and re.fullmatch("[a-z0-9-]+", case.name), "bad test name")
        result[case.name] = case

    def one(name, files, paths=(MOVIE,), **kwargs):
        return Case(name, files, [req(1, list(paths))], **kwargs)

    def clean(path):
        return rmdir(path) if old else verify(path)

    def kept(path):
        return [] if old else [verify(path)]

    def lone(name, neighbors, **kwargs):
        case = one(name, {MOVIE: DATA, **neighbors}, **kwargs)
        if old:
            traces = [[file(MOVIE)] + [side(p) for p in order] + [rmdir("Show")]
                      for order in itertools.permutations(neighbors)]
            add(case.result([], completed([MOVIE], side=len(neighbors), dirs=1), permutations=traces))
        else:
            add(case.result([file(MOVIE), verify("Show")], completed([MOVIE])))

    add(Case("rights", {"@control-file": "disposable", "@control-directory": DIRECTORY}, []))
    lone("audit", {NOTES: TEXT})
    lone("audit-long", {NOTES: TEXT + " Different length."})
    lone("paired-text", {PAIR: TEXT})
    packed = {"bytes": blob.hex()}
    lone("apple-paired", {PAIR: packed}, tagged=MOVIE)
    lone("apple-copied", {PAIR: packed})
    lone("apple-unpaired", {NOTES: packed})
    lone("apple-short", {PAIR: {"bytes": blob[:11].hex()}})
    lone("apple-fake", {PAIR: {"bytes": (blob[:4] + b"not a valid metadata file").hex()}})
    lone("finder", {DS: "personal settings"})
    lone("several", {DS: "preferences", NOTES: TEXT, PAIR: packed})
    lone("only-movie", {})
    lone("unselected", {"Show/._episode-2": "unselected in same torrent"})
    lone("linked", {PAIR: {"hard": MOVIE}})
    add(one("root-file", {"root.bin": DATA}, ["root.bin"]).result([file("root.bin")], completed(["root.bin"])))
    for name, neighbors in [
        ("mixed", {DS: "settings", NOTES: TEXT, PAIR: packed, "Show/other.bin": TEXT}),
        ("unpaired-real", {NOTES: packed, "Show/notes.txt": "not selected"}),
        ("ordinary-link", {DS: LINK, OTHER: TEXT, "Show/other": "keep"}),
        ("foreign-empty", {"Show/Guest": DIRECTORY}),
        ("extra-link", {"Show/alias": {"hard": MOVIE}}),
    ]:
        add(one(name, {MOVIE: DATA, **neighbors}).result([file(MOVIE)] + kept("Show"), completed([MOVIE])))

    movie = "Папка/映画/épisode.bin"
    add(one("unicode", {movie: DATA}, [movie]).result([file(movie), clean("Папка/映画"), clean("Папка")],
                                                       completed([movie], dirs=2 if old else 0)))
    nested = "Show/Season/movie.bin"
    add(one("finder-two-levels", {nested: DATA, "Show/Season/.DS_Store": TEXT, DS: "personal"}, [nested])
        .result([file(nested)] + ([side("Show/Season/.DS_Store"), rmdir("Show/Season"), side(DS), rmdir("Show")]
                                   if old else [verify("Show/Season"), verify("Show")]),
                completed([nested], side=2 if old else 0, dirs=2 if old else 0)))
    for name, path in (("selected-finder", DS), ("selected-dot", NOTES)):
        add(one(name, {path: TEXT, MOVIE: DATA}, [path]).result([file(path)] + kept("Show"), completed([path])))
    add(one("selected-both", {MOVIE: DATA, PAIR: {"hard": MOVIE}}, [PAIR, MOVIE])
        .result([file(MOVIE), file(PAIR), clean("Show")], completed([MOVIE, PAIR], dirs=int(old))))
    for name, obj, kind in [("symbolic", LINK, "symbolic-link"), ("directory", DIRECTORY, "directory")]:
        extra = {OTHER: TEXT} if kind == "symbolic-link" else {}
        add(one(name, {MOVIE: DATA, DS: obj, **extra})
            .result([file(MOVIE)] + kept("Show"), completed([MOVIE], cleanup=[mismatch(DS, kind)] if old else [])))
        add(one("selected-" + name, {MOVIE: DATA, DS: obj, **extra}, [MOVIE, DS])
            .result([], refused(mismatch(DS, kind))))
    add(one("personal-under-sidecar", {MOVIE: DATA, DS + "/personal.txt": TEXT})
        .result([file(MOVIE)] + kept("Show"), completed([MOVIE], cleanup=[mismatch(DS)] if old else [])))
    for folder in ("._Season", ".DS_Store"):
        sub = "Show/" + folder
        path = sub + "/movie"
        add(one("reserved-" + ("dir" if folder == "._Season" else "store"), {path: DATA}, [path])
            .result([file(path), clean(sub), clean("Show")], completed([path], dirs=2 if old else 0)))
    for keep in (False, True):
        extra = {"Show/Season/keep": TEXT} if keep else {}
        add(one("upper-link" + ("-kept" if keep else ""), {nested: DATA, DS: LINK, OTHER: TEXT, **extra}, [nested])
            .result([file(nested)] + (kept("Show/Season") if keep else [clean("Show/Season")]) + kept("Show"),
                    completed([nested], dirs=int(old and not keep),
                              cleanup=[mismatch(DS, "symbolic-link")] if old and not keep else [])))
    add(one("empty-parent", {"Show": DIRECTORY}).result([clean("Show")], completed(missing=[MOVIE], dirs=int(old))))
    add(one("missing-with-neighbor", {NOTES: TEXT})
        .result([side(NOTES), rmdir("Show")] if old else [verify("Show")],
                completed(missing=[MOVIE], side=int(old), dirs=int(old))))
    add(one("missing-parent", {}).result([], completed(missing=[MOVIE])))
    add(one("created-late", {"Show": DIRECTORY})
        .result(kept("Show"), completed(missing=[MOVIE]), preflight=[["create", MOVIE, "new file"]]))
    add(one("created-late-dot", {"Show": DIRECTORY}, [NOTES])
        .result(kept("Show"), completed(missing=[NOTES]), preflight=[["create", NOTES, "unclaimed"]]))
    add(one("root-absent", {}, ["data"], ready=[["move", "@save", "@Original"]])
        .result([], refused(issue("", "root-unavailable", code=errno.ENOENT))))
    add(one("root-denied", {MOVIE: DATA}, ready=[["mode", "@save", 0]])
        .result([], refused(issue("", "root-unavailable", code=errno.EACCES))))
    add(one("root-file-instead", {"@Personal/file": TEXT},
            ready=[["move", "@save", "@Original"], ["move", "@Personal/file", "@save"]])
        .result([], refused(issue("", "root-unavailable", code=errno.ENOTDIR))))
    for name, bad in [("dots", "Show/../target"), ("dot", "./item"), ("empty", "Show//movie"),
                      ("absolute", "/synthetic-invalid"), ("nul", "Show/\0movie"), ("separator", "Show\\movie")]:
        add(one("invalid-" + name, {MOVIE: DATA}, [MOVIE, bad])
            .result([], refused(issue(bad, "invalid-manifest"))))
    add(one("duplicate", {MOVIE: DATA}, [MOVIE, MOVIE]).result([], refused(issue(MOVIE, "invalid-manifest"))))
    add(one("prefix", {MOVIE: DATA}, ["Show", MOVIE]).result([], refused(issue(MOVIE, "invalid-manifest"))))
    add(Case("mismatch", {MOVIE: DATA}, [req(1, [MOVIE], components=[["Show", "other"]])])
        .result([], refused(issue(MOVIE, "invalid-manifest"))))
    add(one("shared", {MOVIE: DATA, NOTES: TEXT}, owners=["save/" + MOVIE]).result([], completed(protected=1)))
    # A metadata-only profile cannot complete O_EVTONLY up to /. This checks the actual fail-closed
    # branch, separately from ordinary file owners. It does not establish successful subtree lookup.
    no_ascent = refused(issue("", "ownership-unresolved", code=errno.EIO))
    for name, owner in [("tree-owner", "save/Show/"), ("owner-above", "save/")]:
        add(one("restricted-" + name, {MOVIE: DATA, NOTES: TEXT}, owners=[owner]).result([], no_ascent))
    add(Case("restricted-owner-parent", {MOVIE: DATA}, [req(1, ["movie.bin"], "save/Show/")], owners=["save/"])
        .result([], no_ascent))
    add(one("future-owner", {MOVIE: DATA, DS: TEXT}, owners=["save/Show/future.bin"])
        .result([file(MOVIE)], completed([MOVIE])))
    add(one("protected-selected", {MOVIE: DATA, NOTES: TEXT}, [MOVIE, NOTES], owners=["save/" + NOTES])
        .result([file(MOVIE)], completed([MOVIE], protected=1)))
    add(one("missing-protected", {DS: TEXT}, owners=["save/" + MOVIE])
        .result([], completed(missing=[MOVIE], protected=1)))
    add(one("protected-hardlink", {MOVIE: DATA, PAIR: {"hard": MOVIE}}, owners=["save/" + PAIR])
        .result([file(MOVIE)], completed([MOVIE])))
    add(one("owner-alias", {MOVIE: DATA, "@alias": {"link": "save/Show"}}, owners=["alias/movie.bin"])
        .result([], completed(protected=1)))
    add(one("owner-appears", {}, owners=["save/" + MOVIE], ready=[["mkdir", "Show"], ["create", MOVIE, DATA]])
        .result([], completed(protected=1)))
    for name, unknown in [("uncertain-root", ["save/"]), ("uncertain-nested", ["save/Show/"])]:
        add(one("restricted-" + name, {MOVIE: DATA}, unknown=unknown).result([], no_ascent))
    add(one("restricted-uncertain-plus", {MOVIE: DATA, "z.bin": TEXT}, [MOVIE, "z.bin"], unknown=["save/Show/"])
        .result([], no_ascent))
    add(one("restricted-unknown-appears", {}, unknown=["save/Show/"],
            ready=[["mkdir", "Show"], ["create", MOVIE, DATA]]).result([], no_ascent))
    add(one("independent-owner", {MOVIE: DATA, "z.bin": TEXT}, [MOVIE, "z.bin"], owners=["save/" + MOVIE])
        .result([file("z.bin")], completed(["z.bin"], protected=1)))
    bad = one("owner-failed", {MOVIE: DATA, "Denied/Folder": DIRECTORY}, owners=["save/Denied/Folder/f"])
    bad.traces[0][1]["change"] = [["mode", "Denied", 0]]
    add(bad.result([], refused(issue("", "ownership-unresolved", code=errno.EACCES))))
    add(one("component-link", {"Show": DIR_LINK, "@Personal/movie.bin": TEXT})
        .result([], refused(issue(MOVIE, "symlink-component", code=errno.ELOOP))))
    add(Case("root-alias", {MOVIE: DATA, "@alias": {"link": "save/Show"}, "@Personal/movie.bin": TEXT},
             [req(1, ["movie.bin"], "alias/")])
        .result([file("movie.bin", MOVIE)], completed(["movie.bin"]),
                preflight=[["move", "@alias", "@Original"], ["symlink", "@alias", "Personal"]]))
    for label, replacement, reason in [
        ("same-bytes", [["create", MOVIE, DATA]], changed(MOVIE)),
        ("other-bytes", [["create", MOVIE, TEXT]], changed(MOVIE)),
        ("folder", [["mkdir", MOVIE], ["create", MOVIE + "/personal", TEXT]], mismatch(MOVIE)),
        ("link", [["symlink", MOVIE, LINK["link"]]], mismatch(MOVIE, "symbolic-link")),
    ]:
        add(one("leaf-" + label, {MOVIE: DATA, OTHER: TEXT})
            .result([file(MOVIE, False, [["move", MOVIE, "@Original"]] + replacement)], completed(unsafe=[reason])))
    swap_parent = [["move", "Show", "@Original"], ["mkdir", "Show"], ["hard", MOVIE, "@Original/movie.bin"]]
    add(one("parent-same-leaf", {MOVIE: DATA})
        .result([file(MOVIE, False, swap_parent)], completed(unsafe=[changed(MOVIE)])))
    add(one("parent-link", {MOVIE: DATA, "@Personal/movie.bin": TEXT})
        .result([file(MOVIE, False, [["move", "Show", "@Original"], ["symlink", "Show", "../Personal"]])],
                completed(unsafe=[issue(MOVIE, "symlink-component", code=errno.ELOOP)])))
    add(one("gone-before-file", {MOVIE: DATA, "Show/keep": TEXT})
        .result([file(MOVIE, False, [["move", MOVIE, "@Original"]])] + kept("Show"), completed(missing=[MOVIE])))
    change_ds = [["move", DS, "@Original"], ["mkdir", DS], ["create", DS + "/personal.txt", TEXT]]
    add(one("sidecar-race", {MOVIE: DATA, DS: "metadata"})
        .result([file(MOVIE), side(DS, False, change_ds) if old else verify("Show", change_ds)],
                completed([MOVIE], cleanup=[changed(DS, "directory")] if old else [])))
    add(one("selected-race", {MOVIE: DATA, DS: "metadata"}, [DS])
        .result([file(DS, False, change_ds)], completed(unsafe=[mismatch(DS)])))
    for name, changes, earlier, later in [
        ("new-dir", [["mkdir", "Show"], ["create", "Show/personal", TEXT]],
         changed("Show", "directory"), changed("Show", "directory")),
        ("new-link", [["symlink", "Show", "../Personal"]],
         changed("Show", "symbolic-link"), mismatch("Show", "symbolic-link")),
        ("gone", [], None, None),
    ]:
        mutations = [["move", "Show", "@Original"]] + changes
        late = rmdir("Show", False, mutations) if old else verify("Show", mutations)
        problem = earlier if old else later
        add(one("late-" + name, {MOVIE: DATA, OTHER: TEXT})
            .result([file(MOVIE), late],
                    completed([MOVIE], errors=int(old and bool(problem)), cleanup=[problem] if problem else [])))
    deny = [["mode", "Show", 0]]
    add(one("postcheck-inaccessible", {nested: DATA, "Show/Season/keep": TEXT, "z.bin": TEXT}, [nested, "z.bin"])
        .result([file(nested), file("z.bin", True, deny)] + ([] if old else [verify("Show/Season"), verify("Show")]),
                completed([nested, "z.bin"], errors=int(old), cleanup=[failure("Show/Season")] + ([failure("Show")] if old else []))))
    for label, path in (("dot", NOTES), ("normal", "Show/ordinary")):
        removes = old and label == "dot"
        add(one("late-neighbor-" + label, {MOVIE: DATA, "z.bin": "last"}, [MOVIE, "z.bin"])
            .result([file(MOVIE), file("z.bin", True, [["create", path, TEXT]])] +
                    ([side(path), rmdir("Show")] if removes else kept("Show")),
                    completed([MOVIE, "z.bin"], side=int(removes), dirs=int(removes))))
    add(one("late-sidecar-dir", {MOVIE: DATA, "z.bin": "last", DS: "metadata"}, [MOVIE, "z.bin"])
        .result([file(MOVIE), file("z.bin", True, change_ds)] + kept("Show"),
                completed([MOVIE, "z.bin"], cleanup=[mismatch(DS)] if old else [])))
    add(one("cannot-list", {MOVIE: DATA, NOTES: TEXT}, ready=[["mode", "Show", 0o300]])
        .result([file(MOVIE)] + kept("Show"),
                completed([MOVIE], errors=int(old), cleanup=[failure("Show")] if old else [])))
    add(one("cannot-search", {MOVIE: DATA}, ready=deny).result([], refused(failure(MOVIE))))
    z, a = "Show/z.bin", "Show/a.bin"
    deny_second = [file(z), file(a, False, [["mode", "Show", 0o500]])]
    add(one("partial-failure", {z: DATA, a: TEXT, NOTES: TEXT}, [z, a])
        .result(deny_second, completed([z], failed=[failure(a)])))
    add(one("partial-change", {z: DATA, a: TEXT}, [z, a])
        .result([file(z), file(a, False, [["move", a, "@Original"], ["create", a, TEXT]])],
                completed([z], unsafe=[changed(a)])))
    add(Case("retry", {z: DATA, a: TEXT}, [req(1, [z, a]), req(2, [z, a], fresh=True)])
        .result(deny_second, completed([z], failed=[failure(a)]), done=[["mode", "Show", 0o700]])
        .result([file(a), clean("Show")], completed([a], missing=[z], dirs=int(old))))
    add(Case("repeat", {MOVIE: DATA, NOTES: TEXT}, [req(1, [MOVIE]), req(2, [MOVIE], fresh=True)])
        .result([file(MOVIE)] + ([side(NOTES), rmdir("Show")] if old else [verify("Show")]),
                completed([MOVIE], side=int(old), dirs=int(old)))
        .result(kept("Show"), completed(missing=[MOVIE])))

    # A shared ledger alone cannot bind an as yet unselected name. Exercise both levels.
    first = req(1, [MOVIE])
    second = req(2, ["._movie.bin"], "save/Show/")
    left = [file(MOVIE)] + ([side(PAIR), rmdir("Show")] if old else [verify("Show")])
    left_report = completed([MOVIE], side=int(old), dirs=int(old))

    def group(name, files, records, **kwargs):
        early = kwargs.pop("early", records)
        return Case(name, files, records, observe=early if final else [], **kwargs)

    for name, replace in (("unchanged", False), ("replacement", True)):
        change = []
        if replace:
            change = ([["mkdir", "Show"]] if old else [["move", PAIR, "@Original"]]) + [["create", PAIR, TEXT]]
        case = group("batch-" + name, {MOVIE: DATA, PAIR: TEXT}, [first, second])
        case.result(left, left_report, done=change)
        if old and not replace:
            case.result([], refused(issue("", "root-unavailable", code=errno.ENOENT)))
        elif old:
            case.result([], completed())
        elif final and replace:
            case.result([], completed(unsafe=[veto("._movie.bin")]))
        else:
            case.result([file("._movie.bin", PAIR)], completed(["._movie.bin"]))
        add(case)
    add(group("batch-reversed", {MOVIE: DATA, PAIR: TEXT}, [second, first])
        .result([file("._movie.bin", PAIR)], completed(["._movie.bin"]))
        .result([file(MOVIE), clean("Show")], completed([MOVIE], dirs=int(old))))
    add(group("batch-protected", {MOVIE: DATA, PAIR: TEXT}, [first, second], owners=["save/" + PAIR])
        .result([file(MOVIE)], completed([MOVIE]))
        .result([], completed(protected=1)))
    add(Case("batch-invalid-next", {MOVIE: DATA, PAIR: TEXT}, [first, req(2, ["../._movie.bin"])])
        .result(left, left_report).result([], refused(issue("../._movie.bin", "invalid-manifest"))))
    for different in (False, True):
        path = "Show/shared.bin"
        flags = {"Show/keep": TEXT} if not different else {}
        actions = []
        if different:
            if not old:
                actions.append(["move", "Show", "@Original"])
            actions.append(["mkdir", "Show"])
        actions.append(["create", path, "fresh"])
        add(Case("ledger-" + ("replace-dir" if different else "same-dir"),
                 {path: DATA, **flags}, [req(1, [path]), req(2, ["shared.bin"], "save/Show/")])
            .result([file(path)] + ([clean("Show")] if different else kept("Show")),
                    completed([path], dirs=int(old and different)), done=actions).result([], completed()))
    add(Case("ledger-missing", {"Show/keep": TEXT}, [first, req(2, ["movie.bin"], "save/Show/")])
        .result(kept("Show"), completed(missing=[MOVIE]), done=[["create", MOVIE, TEXT]])
        .result([], completed()))

    if final:
        local = req(2, [PAIR])
        pair = {MOVIE: DATA, PAIR: TEXT}
        original = "@Original"
        a_ok = [file(MOVIE), verify("Show")]
        a_report = completed([MOVIE])
        late_swap = [["move", PAIR, original], ["create", PAIR, TEXT]]
        examples = [
            ("new-inode", late_swap + [["same-time", PAIR, original]]),
            ("new-size", [["resize", PAIR, "other bytes"]]),
            ("new-time", [["retime", PAIR]]),
            ("same-leaf", [["move", "Show", original], ["mkdir", "Show"], ["hard", PAIR, "@Original/._movie.bin"]]),
        ]
        for name, changes in examples:
            add(group("group-" + name, pair, [first, local]).result(a_ok, a_report, done=changes)
                .result([], completed(unsafe=[veto(PAIR)])))
        add(group("group-other-new", pair, [first, local])
            .result(a_ok, a_report, done=[["create", NOTES, "extra"]])
            .result([file(PAIR), verify("Show")], completed([PAIR])))
        add(group("group-was-absent", {MOVIE: DATA}, [first, local])
            .result(a_ok, a_report, done=[["create", PAIR, TEXT]])
            .result([], completed(unsafe=[veto(PAIR)])))
        add(group("group-still-absent", {MOVIE: DATA}, [first, local])
            .result(a_ok, a_report).result([verify("Show")], completed(missing=[PAIR])))
        add(group("group-first-drift", pair, [first, local],
                  observed={1: [["move", MOVIE, original], ["create", MOVIE, DATA]]})
            .result([], completed(unsafe=[veto(MOVIE)]))
            .result([file(PAIR), verify("Show")], completed([PAIR])))
        for timing in ("after", "last"):
            add(group("group-swap-" + timing, pair, [first, local]).result(a_ok, a_report)
                .result([file(PAIR, False, late_swap if timing == "last" else [])],
                        completed(unsafe=[changed(PAIR)]), preflight=late_swap if timing == "after" else []))
        add(group("group-last-in-place", pair, [first, local]).result(a_ok, a_report)
            .result([file(PAIR, False, [["rewrite", PAIR, "new bytes"]])], completed(unsafe=[veto(PAIR)])))
        add(group("group-last-parent", pair, [first, local]).result(a_ok, a_report)
            .result([file(PAIR, False, examples[-1][1])], completed(unsafe=[changed(PAIR)])))
        add(group("group-shared", {MOVIE: DATA}, [first, req(2, ["movie.bin"], "save/Show/")])
            .result(a_ok, a_report).result([], completed(missing=["movie.bin"])))
        add(group("group-hardlinks", {MOVIE: DATA, PAIR: {"hard": MOVIE}}, [first, second])
            .result(a_ok, a_report).result([file("._movie.bin", PAIR)], completed(["._movie.bin"])))
        alias = req(2, ["._movie.bin"], "alias/")
        add(group("group-root-alias", {**pair, "@alias": {"link": "save/Show"}, "@Personal/._movie.bin": TEXT},
                  [first, alias]).result(a_ok, a_report, done=[
                      ["move", "@alias", "@Original"], ["symlink", "@alias", "Personal"]])
            .result([], refused(veto("", "directory"))))
        add(group("group-new-choice", {**pair, NOTES: "keep"}, [first, req(2, [NOTES])], early=[first, local])
            .result(a_ok, a_report).result([], refused(veto("", "-"))))
        add(group("group-no-snapshot", pair, [first, local], early=[first])
            .result(a_ok, a_report).result([], refused(veto("", "-"))))
        add(group("group-mixed-failure", {**pair, a: "denied"}, [first, req(2, [a, PAIR])])
            .result(a_ok, a_report, done=late_swap)
            .result([file(a, False, [["mode", "Show", 0o500]])],
                    completed(unsafe=[veto(PAIR)], failed=[failure(a)])))
        none = group("group-empty", pair, [first, local], early=[])
        none.input["groupRequired"] = True
        add(none.result([], refused(veto("", "-"))).result([], refused(veto("", "-"))))
        add(group("group-duplicate", pair, [first, local], early=[first, first, local])
            .result([], refused(veto("", "-"))).result([], refused(veto("", "-"))))
        add(group("group-consumed", pair, [first, local, local], early=[first, local])
            .result(a_ok, a_report).result([file(PAIR), verify("Show")], completed([PAIR]),
                                         done=[["create", PAIR, TEXT]])
            .result([], refused(veto("", "-"))))
        add(group("group-reversed-swap", pair, [second, first])
            .result([file("._movie.bin", PAIR)], completed(["._movie.bin"]),
                    done=[["move", MOVIE, original], ["create", MOVIE, DATA]])
            .result([], completed(unsafe=[veto(MOVIE)])))
        add(group("group-missing-late", pair, [first, local]).result(a_ok, a_report, done=[["move", PAIR, original]])
            .result([verify("Show")], completed(missing=[PAIR])))
        add(group("group-drift-then-return", pair, [first, local]).result(a_ok, a_report, done=late_swap)
            .result([], completed(unsafe=[veto(PAIR)]),
                    preflight=[["move", PAIR, "@replacement"], ["move", original, PAIR]]))
        add(group("group-late-link", {**pair, OTHER: TEXT}, [first, local]).result(
            a_ok, a_report, done=[["move", PAIR, original], ["symlink", PAIR, LINK["link"]]])
            .result([], refused(mismatch(PAIR, "symbolic-link"))))
        add(group("group-protected-changed", pair, [first, local], owners=["save/" + PAIR])
            .result([file(MOVIE)], a_report, done=late_swap)
            .result([], completed(protected=1)))
        add(group("group-recreated-claimed", {MOVIE: DATA}, [first, req(2, ["movie.bin"], "save/Show/")])
            .result(a_ok, a_report, done=[["create", MOVIE, "fresh"]]).result([], completed()))
        add(group("group-in-place-after", pair, [first, local]).result(a_ok, a_report)
            .result([file(PAIR, False)], completed(unsafe=[veto(PAIR)]), preflight=[["retime", PAIR]]))
        add(group("group-new-parent", {"z.bin": DATA}, [req(1, ["z.bin"]), req(2, [MOVIE])])
            .result([file("z.bin")], completed(["z.bin"]), done=[["mkdir", "Show"], ["create", MOVIE, DATA]])
            .result([], completed(unsafe=[veto(MOVIE)])))
        for timing in ("early", "last"):
            rename = [["move", "Show", original], ["mkdir", "Show"], ["move", "@Original/Season", "Show/Season"]]
            add(group("group-ancestor-" + timing, {nested: DATA, "z.bin": DATA}, [req(1, ["z.bin"]), req(2, [nested])])
                .result([file("z.bin")], completed(["z.bin"]), done=rename if timing == "early" else [])
                .result([] if timing == "early" else [file(nested, False, rename)], completed(unsafe=[veto(nested)])))
        for drift in (False, True):
            suffix = "-changed" if drift else "-stable"
            add(group("group-ancestor-shared" + suffix, {nested: DATA},
                      [req(2, ["movie.bin"], "save/Show/Season/"), req(1, [nested])],
                      early=[req(1, [nested]), req(2, ["movie.bin"], "save/Show/Season/")],
                      observed={1: rename} if drift else {})
                .result([] if drift else [file("movie.bin", nested)],
                        completed(unsafe=[veto("movie.bin")]) if drift else completed(["movie.bin"]))
                .result([verify("Show/Season"), verify("Show")],
                        completed() if drift else completed(missing=[nested])))
            add(group("group-ancestor-late" + suffix, {nested: DATA},
                      [req(2, ["movie.bin"], "save/Show/Season/"), req(1, [nested])])
                .result([file("movie.bin", False, rename)] if drift else [file("movie.bin", nested)],
                        completed(unsafe=[veto("movie.bin")]) if drift else completed(["movie.bin"]))
                .result([verify("Show/Season"), verify("Show")],
                        completed() if drift else completed(missing=[nested])))
            move_root = [["move", "@save", "@Original"], ["mkdir", "@save"], ["create", "z.bin", TEXT]]
            add(group("group-root-last" + suffix, {"z.bin": DATA, "@Personal/a": TEXT},
                      [req(1, ["z.bin"]), req(2, ["a"], "Personal/")])
                .result([file("z.bin", False, move_root)] if drift else [file("z.bin")],
                        completed(unsafe=[veto("z.bin")]) if drift else completed(["z.bin"]))
                .result([file("a", "@Personal/a")], completed(["a"])))
        add(group("group-untouched-third", {**pair, "extra.bin": DATA},
                  [first, local, req(3, ["extra.bin"])])
            .result(a_ok, a_report, done=late_swap)
            .result([], completed(unsafe=[veto(PAIR)]))
            .result([file("extra.bin")], completed(["extra.bin"])))
        b = req(2, [PAIR, "bad.bin"])
        c = req(3, ["._movie.bin"], "save/Show/")
        for drift in (False, True):
            add(group("group-conflict" + ("-changed" if drift else "-stable"),
                      {**pair, "bad.bin": TEXT, OTHER: TEXT}, [first, b, c],
                      observed={2: late_swap} if drift else {},
                      prepared=[["move", "bad.bin", "@original-bad"], ["symlink", "bad.bin", "../Personal/target"]])
                .result(a_ok, a_report).result([], refused(mismatch("bad.bin", "symbolic-link")))
                .result([] if drift else [file("._movie.bin", PAIR)],
                        completed(unsafe=[veto("._movie.bin")]) if drift else completed(["._movie.bin"])))
        for label, spelling, actual in ([("case", "._MOVIE.BIN", "._movie.bin")] if insensitive else []) + [
                ("unicode", "e\u0301", "é")]:
            path = "Show/" + actual
            add(group("group-stable-" + label, {MOVIE: DATA, path: TEXT},
                      [first, req(2, [spelling], "save/Show/")])
                .result(a_ok, a_report).result([file(spelling, path)], completed([spelling])))
            add(group("group-recreated-" + label, {path: TEXT},
                      [req(1, [path]), req(2, [spelling], "save/Show/")])
                .result([file(path), verify("Show")], completed([path]), done=[["create", path, DATA]])
                .result([], completed()))
            add(group("group-equivalent-" + label, {MOVIE: DATA, path: TEXT},
                      [first, req(2, [spelling], "save/Show/")])
                .result(a_ok, a_report, done=[["move", path, "@Original"], ["create", path, TEXT]])
                .result([], completed(unsafe=[veto(spelling)])))
            add(group("group-conflict-" + label, {MOVIE: DATA, path: TEXT, "bad.bin": TEXT, OTHER: TEXT},
                      [first, req(2, [path, "bad.bin"]), req(3, [spelling], "save/Show/")],
                      observed={2: [["move", path, "@Original"], ["create", path, TEXT]]},
                      prepared=[["move", "bad.bin", "@original-bad"], ["symlink", "bad.bin", "../Personal/target"]])
                .result(a_ok, a_report).result([], refused(mismatch("bad.bin", "symbolic-link")))
                .result([], completed(unsafe=[veto(spelling)])))
    # Same path counts before and after. One existing file per record, all other entries missing.
    for count in (8, 128):
        records = []
        files = {}
        for i in range(1, count + 1):
            names = ["r%03d-%03d" % (i, j) for j in range(128)]
            files[names[-1]] = DATA
            records.append(req(i, names))
        cost = group("cost-%03d" % count, files, records)
        for r in records:
            paths = r["paths"]
            cost.result([file(paths[-1])], completed([paths[-1]], missing=paths[:-1]))
        add(cost)
    # A dense control exercises all selected unlinks and a single shared parent per record.
    dense = [req(i, ["R%02d/file%02d" % (i, j) for j in range(32)]) for i in range(1, 17)]
    cost = group("cost-dense", {key: DATA for r in dense for key in r["paths"]}, dense)
    for r in dense:
        paths = sorted(r["paths"], reverse=True)
        cost.result([file(name) for name in paths] + [clean("R%02d" % r["id"])], completed(paths, dirs=int(old)))
    add(cost)
    return result


def entry(parent, relative):
    require(relative and not any(x in ("", ".", "..") for x in relative.split("/")), "untrusted path")
    path = parent / relative
    require(path.parent.resolve(strict=True) == path.parent, "link in controller path")
    return path


def attr(path):
    value = ctypes.create_string_buffer(256)
    length = LIB.getxattr(os.fsencode(path), TEST_ATTR, value, len(value), 0, 1)
    if length < 0:
        require(ctypes.get_errno() == 93, "cannot check test attribute")
        return None
    return value.raw[:length].hex()


def inode(row):
    return row["dev"], row["ino"]


def payload(data):
    return dict(size=len(data), bytes=data.hex(), sha256=sha(data))


def read_entry(path, s):
    require(s.st_uid == os.getuid(), "foreign file")
    info = dict(dev=s.st_dev, ino=s.st_ino, mode=stat.S_IMODE(s.st_mode), links=s.st_nlink)
    if stat.S_ISDIR(s.st_mode):
        return dict(info, kind="folder")
    if stat.S_ISLNK(s.st_mode):
        return dict(info, kind="link", target=os.readlink(path))
    require(stat.S_ISREG(s.st_mode) and s.st_size <= 65536, "unexpected object")
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW), "rb") as f:
        opened = os.fstat(f.fileno())
        require(inode(info) == (opened.st_dev, opened.st_ino), "regular file replaced")
        data = f.read(65537)
    require(len(data) == s.st_size, "file size")
    return dict(info, kind="file", time=s.st_mtime_ns, attribute=attr(path), **payload(data))


def compare(expected, actual):
    require(expected.keys() == actual.keys(), "names " + repr(sorted(expected.keys() ^ actual.keys())[:12]))
    for path, row in expected.items():
        other = actual[path]
        for key in ("kind", "dev", "ino", "mode", "links", "bytes", "sha256",
                    "size", "target", "attribute", "time"):
            require(row.get(key) == other.get(key), "%s %s %s != %s" % (key, path, row.get(key), other.get(key)))


class Tree:
    """Only controller operations can change the prediction, never a snapshot after a probe operation."""
    def __init__(self, work, logs, neighbor, original):
        self.work, self.logs = work, logs
        self.neighbor, self.marker = neighbor, original
        self.expected = {}
        self.held = {}
        self.modes = {}
        self.number = 0

    def close(self):
        for fd in self.modes:
            os.fchmod(fd, 0o700)
        for fd in self.held.values():
            os.close(fd)

    def add(self, name, spec, tagged=False):
        path = self.work if not name else entry(self.work, name)
        if isinstance(spec, str):
            spec = {"bytes": spec.encode().hex()}
        flags = os.O_RDONLY | os.O_NOFOLLOW
        if spec == DIRECTORY:
            path.mkdir()
            expected = dict(kind="folder", mode=0o700, links=2)
        elif "link" in spec:
            target = spec["link"]
            require(not os.path.isabs(target) and (path.parent / target).resolve().is_relative_to(self.work),
                    "symlink escape")
            path.symlink_to(target)
            flags = 0x00200000  # Darwin O_SYMLINK, open the symbolic link itself.
            expected = dict(kind="link", target=target, links=1)
        elif "hard" in spec:
            existing = item(spec["hard"])
            expected = self.expected[existing]
            require(expected["kind"] == "file", "bad hardlink")
            os.link(entry(self.work, existing), path, follow_symlinks=False)
            for row in self.expected.values():
                if inode(row) == inode(expected):
                    row["links"] += 1
        else:
            data = bytes.fromhex(spec["bytes"])
            put(path, data)
            if tagged:
                require(LIB.setxattr(os.fsencode(path), TEST_ATTR, TEST_VALUE, len(TEST_VALUE), 0, 3) == 0, "xattr")
            expected = dict(kind="file", mode=0o600, links=1,
                            attribute=TEST_VALUE.hex() if tagged else None, **payload(data))
        fd = os.open(path, flags | os.O_CLOEXEC)
        s = os.fstat(fd)
        key = s.st_dev, s.st_ino
        if "hard" in spec:
            os.close(fd)
            require(key == inode(expected), "wrong hardlink")
        else:
            require(key not in self.held, "unexpected inode reuse")
            self.held[key] = fd
        row = read_entry(path, path.lstat())
        require(inode(row) == key and row["dev"] == self.work.stat().st_dev
                and all(row[k] == v for k, v in expected.items()), "creation " + name)
        self.expected[name] = row
        if name:
            self.expected[name.rpartition("/")[0]]["links"] += 1

    def prepare(self, case):
        self.add("", DIRECTORY)
        self.add("save", DIRECTORY)
        self.add("twin", {"bytes": MARKER.hex()})
        for name, spec in sorted(case["files"].items(), key=lambda kv: isinstance(kv[1], dict) and "hard" in kv[1]):
            path = item(name)
            for parent in reversed(Path(path).parents):
                if str(parent) not in (".", "save") and str(parent) not in self.expected:
                    self.add(str(parent), DIRECTORY)
            self.add(path, spec, name == case["tagged"])
        self.snapshot("before")

    def drop(self, names):
        for name in names:
            path = item(name)
            old = self.expected.pop(path)
            self.expected[path.rpartition("/")[0]]["links"] -= 1
            if old["kind"] == "file" and old["links"] > 1:
                for row in self.expected.values():
                    if inode(row) == inode(old):
                        row["links"] -= 1

    def intervene(self, commands):
        for op, name, *args in commands:
            path = item(name)
            source = entry(self.work, path)
            if op in ("mkdir", "create", "symlink", "hard"):
                spec = DIRECTORY if op == "mkdir" else (args[0] if op == "create" else
                        {"link" if op == "symlink" else "hard": args[0]})
                self.add(path, spec)
            elif op == "move":
                new = item(args[0])
                destination = entry(self.work, new)
                require(not os.path.lexists(destination), "would overwrite " + new)
                source.rename(destination)
                self.expected[path.rpartition("/")[0]]["links"] -= 1
                self.expected[new.rpartition("/")[0]]["links"] += 1
                for key in list(self.expected):
                    if key == path or key.startswith(path + "/"):
                        self.expected[new + key[len(path):]] = self.expected.pop(key)
            elif op == "mode":
                mode, = args
                row = self.expected[path]
                require(row["kind"] == "folder" and mode in (0, 0o300, 0o500, 0o700), "mode change")
                fd = self.held[inode(row)]
                os.fchmod(fd, mode)
                self.modes[fd] = mode
                row["mode"] = mode
            elif op in ("retime", "rewrite", "resize", "same-time"):
                row = self.expected[path]
                require(row["kind"] == "file" and row["links"] == 1, "unexpected rewrite")
                if op in ("rewrite", "resize"):
                    data = args[0].encode()
                    with os.fdopen(os.open(source, os.O_WRONLY | os.O_TRUNC | os.O_NOFOLLOW), "wb") as f:
                        f.write(data)
                    row.update(payload(data))
                if op == "same-time":
                    row["time"] = self.expected[item(args[0])]["time"]
                elif op != "resize":
                    row["time"] -= 2_000_000_000
                os.utime(source, ns=(row["time"], row["time"]), follow_symlinks=False)
            else:
                raise RuntimeError("unknown mutation " + op)
            self.snapshot("controller-" + op)

    def restore(self):
        if not self.modes:
            return
        for row in self.expected.values():
            fd = self.held[inode(row)]
            if fd in self.modes:
                os.fchmod(fd, 0o700)
                row["mode"] = 0o700
        self.modes.clear()
        self.snapshot("restored")

    def snapshot(self, tag):
        # Inspection only while the probe is waiting or stopped. Restore its precise rights before resuming.
        saved = {}
        for fd, mode in self.modes.items():
            s = os.fstat(fd)
            require(stat.S_IMODE(s.st_mode) == mode, "directory rights changed")
            saved[(s.st_dev, s.st_ino)] = mode
            os.fchmod(fd, 0o700)
        actual = {}

        def visit(name):
            path = self.work / name
            s = path.lstat()
            row = read_entry(path, s)
            actual[name] = row
            if inode(row) in saved:
                row["mode"] = saved[inode(row)]
            if row["kind"] == "folder":
                for child in sorted(os.listdir(os.fsencode(path))):
                    key = (name + "/" if name else "") + os.fsdecode(child)
                    if key == "coverage.profraw":
                        regular(self.work / key)
                        row["links"] -= 1  # the sole permitted instrumentation output
                    else:
                        visit(key)
        try:
            visit("")
        finally:
            for fd, mode in self.modes.items():
                os.fchmod(fd, mode)
        self.number += 1
        stem = "%03d-%s" % (self.number, tag)
        put(self.logs / (stem + ".json"), dict(actual=actual, expected=self.expected))
        compare(self.expected, actual)
        counts = {}
        for row in self.expected.values():
            counts[inode(row)] = row["links"]
        for key, fd in self.held.items():
            s = os.fstat(fd)
            require((s.st_dev, s.st_ino) == key, "held identity")
            if stat.S_ISREG(s.st_mode):
                require(s.st_nlink == counts.get(key, 0), "held link count")
        require(marker(self.neighbor) == self.marker, "neighbor changed")
        marker(self.work / "twin")
        return actual


def digest(path, mode=0o600):
    regular(path, mode)
    return sha(path.read_bytes())


def tools():
    result = {}
    for path in [Path(SANDBOX), DYLD, Path(sys.executable),
                 *(BIN / name for name in ("swiftc", "swift-frontend", "clang", "ld", "nm",
                                           "otool", "llvm-profdata", "llvm-cov"))]:
        data = hashlib.sha256()
        with path.open("rb") as stream:
            for block in iter(lambda: stream.read(1024 * 1024), b""):
                data.update(block)
        result[str(path)] = [str(path.resolve(strict=True)), data.hexdigest()]
    require(result[str(DYLD)][1] == "bdfc2354c683c8fb95a39e63fbc8610e9739b0256c89ab880564edefbe73a5ce",
            "recheck dyld-support.sb")
    return result


def volume(root):
    # sys/mount.h, arm64 struct statfs. f_flags is at 64 and f_fstypename at 72.
    buffer = ctypes.create_string_buffer(4096)
    require(LIB.statfs(os.fsencode(root), buffer) == 0, "statfs")
    flags = int.from_bytes(buffer.raw[64:68], "little")
    kind = buffer.raw[72:88].split(b"\0")[0].decode()
    device = root.stat().st_dev
    require(kind == "apfs" and flags & 0x1000 and not flags & 0x200
            and device == root.parent.stat().st_dev == (root / "runs").stat().st_dev, "unexpected volume")
    alias = root / "neighbor/MARKER"
    require(not alias.exists() or alias.samefile(root / "neighbor/marker"), "ambiguous case probe")
    return dict(kind=kind, flags=flags, device=device, sensitive=not alias.exists())


class Plan:
    def __init__(self, root, label, fs_sha, create=False):
        self.root = root
        self.label = label
        self.phase = phase = label.split("-")[1]
        self.c = c = root / "compiler" / label
        self.binary = binary = root / "candidate" / label
        self.logs = logs = root / "logs" / label
        self.control = control = root / "control" / label
        self.neighbor = root / "neighbor/marker"
        self.stamp = marker(self.neighbor)
        if create:
            for folder in (control, c, logs, c / "modules", c / "tmp"):
                folder.mkdir()
        for folder in (control, c, logs):
            private(folder)
        self.inputs = sources(phase, fs_sha)
        self.verifier = Path(__file__).read_bytes()
        self.files = {}
        for name, data in {**self.inputs, "verify_deletion.py": self.verifier}.items():
            self.pin(c / name, data, create)
        self.pin(control / "sources.json", encoded({key: sha(data) for key, data in self.inputs.items()}), create)
        self.pin(logs / "compile.sb", profile(BIN / "swiftc", c, True).encode(), create)
        self.args = [SANDBOX, "-f", str(logs / "compile.sb"), str(BIN / "swiftc"), *FLAGS,
                     "-DS02_" + phase.upper(), "-module-cache-path", str(c / "modules"),
                     *(str(c / n) for n in self.inputs), "-o", str(c / "probe")]
        self.env = environment(c, True)
        image = fixture(root) / "packed.bin"
        require(digest(image) == "18227e7584c17644f88fd2981b7080087fc7cfbed3c493e8957b32843b6a676b",
                "review synthetic metadata image")
        self.volume = volume(root)
        insensitive = not self.volume["sensitive"]
        self.cases = {}
        for name, scenario in cases(phase, image.read_bytes(), insensitive).items():
            work = root / "runs" / (label + "-" + name)
            self.pin(logs / (name + ".sb"), profile(binary, work).encode(), create)
            scenario = scenario.finish(work)
            scenario.update(argv=[SANDBOX, "-f", str(logs / (name + ".sb")), str(binary)],
                            env=environment(work))
            self.cases[name] = scenario
        self.pin(control / "inputs.json", encoded({n: {k: v for k, v in d.items() if k != "traces"}
                                                   for n, d in self.cases.items()}), create)
        self.pin(control / "expected.json", encoded({n: d["traces"] for n, d in self.cases.items()}), create)
        self.plan = dict(label=label, fs=fs_sha, neighbor=self.stamp, sdk=str(SDK.resolve(strict=True)), tools=tools(),
                         packed=digest(image), files=self.files, close_fds=True, umask="077", compile=self.args,
                         cwd=str(c), env=self.env, order=list(self.cases), volume=self.volume,
                         inspection=[self.command(name, args) for name, args in self.inspection()],
                         coverage={name: self.coverage(name) for name in self.cases})
        require(list(self.cases)[:2] == ["rights", "audit"], "first controls")
        self.seal = sha(encoded(self.plan))
        if create:
            put(control / "plan.json", self.plan)
        require(digest(control / "plan.json") == self.seal, "plan mismatch")

    def pin(self, path, data, create):
        if create:
            put(path, data)
        value = sha(data)
        require(digest(path) == value, "plan input " + str(path))
        self.files[str(path)] = value

    def command(self, tool, args):
        return [SANDBOX, "-f", str(self.logs / "compile.sb"), str(BIN / tool), *map(str, args)]

    def inspection(self):
        return [("otool", ["-L", self.c / "probe"]), ("nm", ["-arch", "arm64", self.c / "probe"])]

    def coverage(self, name):
        raw = self.c / (name + ".profraw")
        prof = self.c / (name + ".profdata")
        return [self.command("llvm-profdata", ["merge", "-num-threads=1", "-sparse", raw, "-o", prof]),
                self.command("llvm-cov", ["export", "-num-threads=1", "-instr-profile=" + str(prof), self.c / "probe"])]

    def confirm(self, name="compile"):
        for path in [self.c / f for f in (*self.inputs, "verify_deletion.py")] + [
                self.logs / "compile.sb", self.logs / (name + ".sb")]:
            require(digest(path) == self.files[str(path)], "changed " + str(path))
        require(Path(__file__).read_bytes() == self.verifier and self.inputs == sources(self.phase, self.plan["fs"]),
                "unreviewed source")
        require(volume(self.root) == self.volume and marker(self.neighbor) == self.stamp
                and digest(self.control / "plan.json") == self.seal,
                "plan changed")


def plan(root, label, fs_sha):
    p = Plan(root, label, fs_sha, True)
    print(label, len(p.cases), p.seal)


def load_plan(root, label, seal):
    path = root / "control" / label / "plan.json"
    private(path.parent)
    require(digest(path) == seal, "supplied plan digest")
    p = Plan(root, label, json.loads(path.read_bytes())["fs"])
    require(p.seal == seal, "review inputs again")
    return p


def observe(p, check, name, args):
    check()
    prefix = str(p.logs / name)
    put(Path(prefix + ".command"), args)
    start = time.monotonic()
    try:
        process = subprocess.run(args, cwd=p.c, env=p.env, close_fds=True, capture_output=True,
                                 stdin=subprocess.DEVNULL, timeout=120)
    except subprocess.TimeoutExpired as error:
        put(Path(prefix + ".out"), error.stdout or b"")
        put(Path(prefix + ".err"), error.stderr or b"")
        put(Path(prefix + ".status"), dict(timeout=True, seconds=time.monotonic() - start))
        raise
    put(Path(prefix + ".out"), process.stdout)
    put(Path(prefix + ".err"), process.stderr)
    put(Path(prefix + ".status"), dict(code=process.returncode, seconds=time.monotonic() - start))
    require(process.returncode == 0, name + " " + process.stderr.decode(errors="replace")[-2500:])
    check()
    return process.stdout


def binary_info(path, mode):
    s = regular(path, mode)
    data = path.read_bytes()
    require(data[:8] == b"\xcf\xfa\xed\xfe\x0c\x00\x00\x01" and data[12:16] == b"\x02\0\0\0",
            "not a thin arm64 executable")
    return dict(sha=sha(data), dev=s.st_dev, ino=s.st_ino, mode=stat.S_IMODE(s.st_mode), size=s.st_size)


def build(root, label, plan_sha, check):
    p = load_plan(root, label, plan_sha)
    p.confirm()
    observe(p, check, "compile", p.args)
    probe = p.c / "probe"
    original = binary_info(probe, 0o700)
    libs, symbols = [observe(p, check, task[0], cmd).decode()
                     for task, cmd in zip(p.inspection(), p.plan["inspection"])]
    deps = [s.strip().split(" (")[0] for s in libs.splitlines()[1:]]
    require(deps and all(x.startswith(("/usr/lib/", "/System/Library/Frameworks/")) for x in deps),
            "unexpected dependencies " + repr(deps))
    require(len(re.findall(r"\bT _main$", symbols, re.M)) == 1 and "SecureTorrentPayloadFileSystem" in symbols
            and " _unlinkat" in symbols and " _fstatat" in symbols, "missing entry / FS")
    require(not re.search(r"ShatlApp|XCTest|SwiftUI|AppKit|Sparkle|[Ll]ibtorrent|RuntimeEnvironment|Telemetry|"
                          r"URLSession|AppStore|TorrentPayloadDeletionService| _(?:socket|connect|fork|posix_spawn|execve)$",
                          libs + symbols, re.M), "unexpected component")
    if p.phase != "baseline":
        require(" _readdir" not in symbols and b"AT_REMOVEDIR" not in p.inputs[FS], "cleanup remains")
    p.confirm()
    require(original == binary_info(probe, 0o700), "changed binary")
    put(p.binary, probe.read_bytes())
    p.binary.chmod(0o500)
    candidate = binary_info(p.binary, 0o500)
    require(original["sha"] == candidate["sha"], "copy changed")
    report = dict(plan=plan_sha, probe=original, candidate=candidate, libraries=deps,
                  nm=digest(p.logs / "nm.out"), otool=digest(p.logs / "otool.out"))
    put(p.control / "build.json", report)
    print(label, candidate, digest(p.control / "build.json"))


def coverage_count(segments, line, column):
    candidates = [seg for seg in segments if (seg[0], seg[1]) <= (line, column)]
    require(candidates and candidates[-1][3], "unknown coverage at " + str(line))
    return candidates[-1][2]


def check_branches(expected, actual):
    require(expected == actual, "coverage " + repr((expected, actual)))


def measure(p, check, work, logs, name, trace):
    raw = work / "coverage.profraw"
    require(0 < regular(raw).st_size < 8 * 1024 * 1024, "profile size")
    data = raw.read_bytes()
    put(logs / "coverage.profraw", data)
    put(p.c / (name + ".profraw"), data)
    merge, export = p.plan["coverage"][name]
    observe(p, check, name + ".llvm-profdata", merge)
    doc = json.loads(observe(p, check, name + ".llvm-cov", export))["data"][0]
    paths = {str(p.c / path) for path in p.inputs}
    origins = {x for f in doc["functions"] for x in f["filenames"] if x.endswith(".swift")}
    require(origins <= paths and str(p.c / FS) in origins and str(p.c / "main.swift") in origins,
            "wrong coverage sources")
    fs, = [x for x in doc["files"] if x["filename"] == str(p.c / FS)]
    called = {x["name"]: x["count"] for x in doc["functions"] if x["count"]}
    put(logs / "called.json", called)
    lines = p.inputs[FS].decode().splitlines()
    sites = {}
    for key, fragment in [("unlink", "Darwin.unlinkat("), ("verify", "eventHook?(.willVerifyDirectory"),
                          ("preflight", "eventHook?(.didCompletePreflight"), ("file", "eventHook?(.willDeleteFile"),
                          ("sidecar", "eventHook?(.willDeleteSidecar"), ("rmdir", "eventHook?(.willRemoveDirectory")]:
        sites[key] = [(i, line.index(fragment) + 1) for i, line in enumerate(lines, 1) if fragment in line]
    require(len(sites["unlink"]) == (3 if p.phase == "baseline" else 1), "unlink sites")
    counts = {key: [coverage_count(fs["segments"], *site) for site in locations] for key, locations in sites.items()}
    failed = sum(len(e["line"][4]) for e in trace if e["line"][0] == "completed")
    drops = lambda tag: sum(len(e["drop"]) for e in trace if e["line"][0] == tag)
    expected = {"unlink": [drops("file") + failed]}
    old = p.phase == "baseline"
    if old:
        expected["unlink"].extend([drops("sidecar"), drops("rmdir")])
    for key in ("verify", "preflight", "file", "sidecar", "rmdir"):
        exists = key in ("file", "preflight") or (old and key in ("sidecar", "rmdir")) or (not old and key == "verify")
        expected[key] = [sum(e["line"][0] == key for e in trace)] if exists else []
    # Tie entries to the actual FS body, including early returns and the rights-only negative control.
    if name == "rights":
        require(not any(fn["count"] for fn in doc["functions"] if str(p.c / FS) in fn["filenames"]),
                "production FS in control")
    request = p.cases[name]["input"]
    entries = {"delete": (len(request["remove"]), -1)}
    if p.phase == "final":
        n = len(request["observe"])
        grouped = bool(n or request.get("groupRequired"))
        entries.update(observe=(n, 0), finish=(int(grouped), 0), take=(len(request["remove"]) if grouped else 0, 0))
    for key, (calls, offset) in entries.items():
        start = [i for i, line in enumerate(lines) if ("func " + key + "(") in line][offset]
        body = next(i for i in range(start, len(lines)) if "{" in lines[i])
        pos = (body + 1, lines[body].index("{") + 1)
        sites[key] = [pos]
        expected[key] = [calls]
        counts[key] = [coverage_count(fs["segments"], *pos)]
    guard, = [(i, line.index("throw") + 1) for i, line in enumerate(lines, 1)
              if "guard parent >= 0 else { throw POSIXError(.EIO)" in line]
    sites["deniedAscent"] = [guard]
    expected["deniedAscent"] = [int(name.startswith("restricted-"))]
    counts["deniedAscent"] = [coverage_count(fs["segments"], *guard)]
    put(logs / "branches.json", dict(sites=sites, expected=expected, actual=counts))
    check_branches(expected, counts)
    return counts


def match(traces, index, line):
    remaining = [trace for trace in traces if len(trace) > index and encoded(trace[index]["line"]) == encoded(line)]
    if not remaining:
        wanted = [trace[index]["line"] if len(trace) > index else None for trace in traces]
        raise RuntimeError("protocol %d expected %s got %s" % (index, str(wanted)[:550], str(line)[:550]))
    event = remaining[0][index]
    require(all(event == trace[index] for trace in remaining), "ambiguous intervention")
    return remaining, event


def finish(traces, count):
    require(len(traces) == 1 and len(traces[0]) == count, "incomplete stream")
    return traces[0]


def lines(proc, limit, output, errors):
    total = 0
    buf = bytearray()
    with selectors.DefaultSelector() as watch:
        watch.register(proc.stdout, selectors.EVENT_READ)
        watch.register(proc.stderr, selectors.EVENT_READ)
        while watch.get_map():
            events = watch.select(max(limit - time.monotonic(), 0))
            require(events and time.monotonic() <= limit, "timeout")
            for key, _ in events:
                part = os.read(key.fd, 65536)
                if not part:
                    watch.unregister(key.fileobj)
                    continue
                if key.fileobj is proc.stderr:
                    errors.write(part)
                    raise RuntimeError("candidate stderr " + repr(part[:512]))
                total += len(part)
                require(total <= 4 * 1024 * 1024, "oversized protocol")
                output.write(part)
                output.flush()
                buf.extend(part)
                while b"\n" in buf:
                    line, _, buf = buf.partition(b"\n")
                    require(0 < len(line) <= 65536, "malformed frame")
                    yield bytes(line)
        require(not buf, "truncated line")


def exercise(p, check, name, scenario, work, logs, tree):
    traces = scenario["traces"]
    times = {}
    count = 0
    bulk = name.startswith("cost-")
    limit = time.monotonic() + 60
    with (logs / "stderr").open("xb") as errors, (logs / "stdout").open("xb") as output:
        proc = subprocess.Popen(scenario["argv"], cwd=work, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE, env=scenario["env"], close_fds=True, bufsize=0)
        try:
            message = encoded(scenario["input"])
            require(len(message) < 2 * 1024 * 1024, "oversized input")
            os.set_blocking(proc.stdin.fileno(), False)
            with selectors.DefaultSelector() as watch:
                watch.register(proc.stdin, selectors.EVENT_WRITE)
                while message:
                    require(watch.select(max(limit - time.monotonic(), 0)), "input timeout")
                    sent = proc.stdin.write(message[:4096])
                    require(sent, "input stopped")
                    message = message[sent:]
            os.set_blocking(proc.stdin.fileno(), True)
            for data in lines(proc, limit, output, errors):
                t = time.monotonic()
                line = json.loads(data)
                traces, event = match(traces, count, line)
                count += 1
                tag = line[0]
                if tag in ("prepared", "end"):
                    times[tag] = t
                stop = (tag in ("rights", "ready", "positive") or
                        (not bulk and tag in ("observed", "prepared", "preflight", "file", "verify",
                                              "sidecar", "rmdir", "done")))
                if tag == "positive":
                    tree.drop(event["drop"])
                if stop:
                    check()
                    tree.snapshot("at-" + tag)
                    tree.intervene(event["change"])
                else:
                    require(not event["change"], "mutation outside barrier")
                if tag != "positive":
                    tree.drop(event["drop"])
                if stop:
                    if tag == "ready":
                        times["start"] = time.monotonic()
                    require(proc.stdin.write(b"continue\n") == 9, "continuation")
            trace = finish(traces, count)
            while time.monotonic() < limit:
                pid, status, usage = os.wait4(proc.pid, os.WNOHANG)
                if pid:
                    proc.returncode = os.waitstatus_to_exitcode(status)
                    break
                time.sleep(0.005)
            require(proc.returncode is not None, "exit timeout")
            result = dict(pid=proc.pid, code=proc.returncode, messages=count, rssBytes=usage.ru_maxrss,
                          cpu=usage.ru_utime + usage.ru_stime)
            if bulk:
                result.update(prepare=times["prepared"] - times["start"], total=times["end"] - times["start"])
            put(logs / "process.json", result)
            require(proc.returncode == 0 and errors.tell() == 0, "candidate failure / stderr")
            return trace, result
        finally:
            if proc.returncode is None:
                proc.kill()
                proc.wait()
            proc.stdin.close()
            proc.stdout.close()
            proc.stderr.close()


def run(root, label, plan_sha, build_sha, check):
    p = load_plan(root, label, plan_sha)
    path = p.control / "build.json"
    require(digest(path) == build_sha, "build receipt changed")
    built = json.loads(path.read_bytes())
    require(built["plan"] == plan_sha and digest(p.logs / "nm.out") == built["nm"]
            and digest(p.logs / "otool.out") == built["otool"], "wrong binary inspection")
    soft, hard = resource.getrlimit(resource.RLIMIT_NOFILE)
    if soft < 1024:
        resource.setrlimit(resource.RLIMIT_NOFILE, (1024, hard))
    results = {}
    for name, scenario in p.cases.items():
        logs = p.logs / name
        logs.mkdir()
        work = Path(scenario["input"]["directory"])
        tree = Tree(work, logs, p.neighbor, p.stamp)

        def confirm():
            check()
            p.confirm(name)
            require(binary_info(p.binary, 0o500) == built["candidate"] and
                    binary_info(p.c / "probe", 0o700) == built["probe"], "changed executable")
        try:
            confirm()
            tree.prepare(scenario)
            require(not os.path.lexists(work / "coverage.profraw"), "stale profile")
            trace, receipt = exercise(p, check, name, scenario, work, logs, tree)
            confirm()
            tree.snapshot("after")
            tree.restore()
            receipt["branches"] = measure(p, check, work, logs, name, trace)
            put(logs / "receipt.json", receipt)
            results[name] = receipt
            if name in ("rights", "audit", "batch-replacement") or name.startswith("cost-"):
                print(name, receipt, flush=True)
        except BaseException as error:
            put(logs / "failure.json", dict(case=name, exception=repr(error)))
            print("STOP", name, flush=True)
            raise
        finally:
            tree.close()
    negative_controls(p)
    p.confirm()
    put(p.logs / "receipt.json", dict(plan=plan_sha, build=build_sha, cases=results))
    print("verified", label, len(results), digest(p.logs / "receipt.json"))


def negative_controls(p):
    rejected = {}

    def reject(label, check, reason):
        try:
            check()
        except RuntimeError as error:
            require(str(error).startswith(reason), "wrong rejection " + label + " " + str(error))
            rejected[label] = str(error)
        else:
            raise RuntimeError("accepted corruption " + label)

    def corrupt(label, case, pattern, reason, mutation):
        path, = (p.logs / case).glob(pattern)
        sample = json.loads(path.read_bytes())
        verify = lambda: compare(sample["expected"], sample["actual"])
        verify()
        mutation(sample["actual"])
        reject(label, verify, reason)

    def change(label, case, name, key, value, pattern="*-after.json"):
        corrupt(label, case, pattern, key + " ", lambda d: d[item(name)].update({key: value}))

    neighbor = "mixed" if p.phase == "baseline" else "audit"
    corrupt("loss", neighbor, "*-after.json", "names", lambda d: d.pop(item(NOTES)))
    corrupt("extra", neighbor, "*-after.json", "names", lambda d: d.update(extra={}))
    change("same bytes", neighbor, NOTES, "ino", -1)
    change("content", neighbor, NOTES, "bytes", "00")
    change("type", neighbor, NOTES, "kind", "folder")
    change("mode", neighbor, NOTES, "mode", 0)
    change("parent", neighbor, "Show", "ino", -1)
    change("target", "symbolic", DS, "target", "foreign")
    change("hardlink", "extra-link", "Show/alias", "links", 2)
    original = json.loads(next((p.logs / "audit").glob("*-before.json")).read_bytes())["actual"][item(MOVIE)]
    corrupt("undeleted", "audit", "*-after.json", "names", lambda d: d.update({item(MOVIE): original}))
    change("missed swap", "leaf-same-bytes", MOVIE, "ino",
           json.loads(next((p.logs / "leaf-same-bytes").glob("*-before.json")).read_bytes())["actual"][item(MOVIE)]["ino"],
           "*-controller-create.json")
    branch = json.loads((p.logs / "audit/branches.json").read_bytes())
    check_branches(branch["expected"], branch["actual"])
    branch["actual"]["unlink"][0] = 0
    reject("not reached", lambda: check_branches(branch["expected"], branch["actual"]), "coverage")

    if p.phase == "final":
        sample = json.loads((p.logs / "batch-replacement/branches.json").read_bytes())
        check_branches(sample["expected"], sample["actual"])
        sample["actual"]["observe"][0] -= 1
        reject("missed observation", lambda: check_branches(sample["expected"], sample["actual"]), "coverage")

    def corrupt_stream(label, case, mutate, reason="protocol"):
        stream = [json.loads(line) for line in (p.logs / case / "stdout").read_bytes().splitlines()]

        def verify():
            traces = p.cases[case]["traces"]
            for index, line in enumerate(stream):
                traces, _ = match(traces, index, line)
            finish(traces, len(stream))
        verify()
        mutate(stream)
        reject(label, verify, reason)
    corrupt_stream("counter", "audit", lambda d: next(x for x in d if x[0] == "completed").__setitem__(7, 99))
    corrupt_stream("order", "audit", lambda d: d.insert(2, d.pop(3)))
    corrupt_stream("duplicate", "audit", lambda d: d.insert(1, d[1]))
    corrupt_stream("truncation", "audit", lambda d: d.pop(), "incomplete")
    corrupt_stream("access", "rights", lambda d: d[1].__setitem__(2, "ok/ok"))
    corrupt_stream("errno", "partial-failure",
                   lambda d: next(x for x in d if x[0] == "completed")[4][0].__setitem__(3, "1"))
    corrupt_stream("category", "partial-failure",
                   lambda d: next(x for x in d if x[0] == "completed").__setitem__(4, []))
    require(marker(p.neighbor) == p.stamp, "foreign marker")
    reject("foreign marker", lambda: require(marker(p.neighbor) == p.stamp[:-1] + ["wrong"], "foreign marker"),
           "foreign marker")
    put(p.logs / "rejected.json", rejected)


def main():
    require(sys.platform == "darwin" and os.getuid() != 0 and os.getpriority(os.PRIO_PROCESS, 0) >= 12,
            "use nice -n 12, non-root macOS")
    require(sys.flags.isolated and sys.flags.no_site and sys.flags.dont_write_bytecode, "use -I -B -S")
    os.umask(0o077)
    with serial() as check:
        mode, arg, *options = sys.argv[1:]
        require(re.fullmatch(r"/private/tmp/Shatl-S02-20\.[A-Za-z0-9_-]+", arg), "bad root")
        root = Path(arg)
        private(root)
        for d in ("compiler", "candidate", "logs", "control", "neighbor", "runs"):
            private(root / d)
        stamp = marker(root / "neighbor/marker")
        if mode == "pack":
            require(not options, "pack ROOT")
            pack(root)
        else:
            label, *seals = options
            require(re.fullmatch(r"\d{4}-(baseline|neighbors|final)", label), "bad label")
            require(all(re.fullmatch("[a-f0-9]{64}", value) for value in seals), "invalid seal")
            if mode == "plan" and len(seals) == 1:
                plan(root, label, seals[0])
            elif mode == "build" and len(seals) == 1:
                build(root, label, seals[0], check)
            elif mode == "run" and len(seals) == 2:
                run(root, label, *seals, check)
            else:
                raise RuntimeError(__doc__)
        require(stamp == marker(root / "neighbor/marker"), "changed marker")


if __name__ == "__main__":
    main()
