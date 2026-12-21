# SPDX-FileCopyrightText: 2026 Mamontov Design
# SPDX-License-Identifier: GPL-3.0-only
"""Standalone ETA regression, no application or session.

Run with nice -n 10 /usr/sbin/taskpolicy -b and Xcode's python3 -I -B.
Each invocation takes PHASE and a private attempt path, e.g.
  verify_eta.py prepare /private/tmp/Shatl-S27-37.XXXXXXXX/after/debug/0001
Then build, inspect, review inspection.txt and link.map, and run, in order.
Only 'before' accepts the known defect on the exact historical source.
"""

import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import sys

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
APP = ROOT / "App"
DEV = Path("/Applications/Xcode.app/Contents/Developer")
BIN = DEV / "Toolchains/XcodeDefault.xctoolchain/usr/bin"
SDK = DEV / "Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk"
VENDOR = ROOT / "Vendor/Artifacts"
LT = VENDOR / "libtorrent/macos-arm64"
ARCHIVE = LT / "lib/libtorrent-rasterbar.a"
MM = APP / "EngineShim/LibtorrentSessionBridge.mm"
BEFORE = "860708bced8d02eee040b1515e128177d6df67c3eabe95dc76bd8129b0729565"
PHASES = ["prepare", "build", "inspect", "run"]
COLUMNS = "id wanted done calculation boxed stored rate useful nativeRemaining remaining encoded intValue int64Value exact metrics simple detailed near"


def require(ok, message):
    if not ok:
        raise ValueError(message)


def sha(data):
    return hashlib.sha256(data).hexdigest()


def sources(before):
    """Expand only the approved declarations. Keep byte offsets for independent review."""
    paths = [MM, MM.with_suffix(".h"), MM.with_name("LibtorrentEngine.swift"),
             APP / "Core/Engine/TorrentEngine.swift", APP / "Core/Torrents/Models/TorrentStatus.swift",
             APP / "Core/Torrents/Models/TorrentMetrics.swift", APP / "Core/Transfers/Metrics/MetricsFormatter.swift",
             APP / "Core/Preferences/Preferences.swift", APP / "Core/Transfers/Metrics/MetricsDisplayRules.swift",
             APP / "Core/Queue/DownloadQueuePolicy.swift"]
    files = {path: path.read_bytes() for path in paths}
    require(before == (sha(files[MM]) == BEFORE), "wrong source revision for this suite")
    clips = []

    def take(index, marker, end=None):
        data = files[paths[index]]
        if marker is None:
            begin, stop = 0, len(data)
        else:
            marker = marker.encode()
            require(data.count(marker) == 1, f"ambiguous source {paths[index]} {marker!r}")
            begin = data.index(marker)
            token = end.encode() if end else b"\n"
            stop = data.index(token, begin + len(marker)) + len(token)
        part = data[begin:stop]
        clips.append((paths[index], begin, part))
        return part

    mm = take(0, "namespace lt = libtorrent;") + take(0, "static NSString *LTToNSString(", "\n}\n")
    mm += take(0, "static NSNumber * _Nullable LTBoxedIntIfPositive(", "\n}\n")
    mm += take(0, "static int LTDownloadingPeerCount(", "\n}\n")
    if before:
        eta = take(0, "static NSNumber * _Nullable LTBoxedETA(", "\n}\n")
        require(sha(eta) == "3316e9412f1e217bd5be43873cd90fe6dcc47506442c7d8654537d4f2e82cb75", "baseline ETA")
        mm += eta
    else:
        mm += take(0, "static std::optional<std::int64_t> LTSelectedRemainingBytes(", "\n}\n")
        mm += take(0, "static std::optional<std::int64_t> LTETASeconds(", "\n}\n")
    mm += take(0, "static NSInteger LTPOSIXErrorCode(", "\n}\n")
    mm += take(0, "@interface LTTorrentSnapshot ()", "\n    return self;\n}\n\n@end\n")
    constructor = take(0, "    LTTorrentSnapshot *snapshot = [[LTTorrentSnapshot alloc]", "    return snapshot;\n")
    argument, = re.findall(rb"^\s+etaSeconds:(.+)$", constructor, re.M)
    locals_ = b"" if before else take(0, "    auto const remainingBytes = LTSelectedRemainingBytes(status);", "status.download_rate);\n")
    evidence = b"" if before else b"""    out->hasCalculation = true;
    out->hasRaw = etaSeconds.has_value();
    out->raw = etaSeconds.value_or(0);"""
    native = (HERE / "snapshot.mm").read_bytes().replace(b"// @native", mm)
    native = native.replace(b"// @constructor", locals_ + constructor)
    native = native.replace(b"// @locals", locals_ + evidence).replace(b"/*@argument*/", argument)

    header = take(1, "#import <Foundation/Foundation.h>", "NS_ASSUME_NONNULL_BEGIN\n")
    header += take(1, "typedef NS_ENUM(NSInteger, LTTorrentRuntimeStatus)", "\n};\n")
    header += take(1, "/// A snapshot of torrent runtime state.", "\n@end\n")
    header += b"""
typedef struct {
    int64_t wanted, done, raw, boxed, stored;
    bool hasCalculation, hasRaw, hasBox, hasStored;
} ETAEvidence;
FOUNDATION_EXPORT LTTorrentSnapshot *ETARead(int64_t, int64_t, int, int, ETAEvidence *);
"""
    header += take(1, "NS_ASSUME_NONNULL_END")
    types = take(5, None) + take(3, "nonisolated struct EngineTasterSample:", "\n}\n")
    types += take(4, "nonisolated enum TorrentStatus:", "    case checking\n") + b"}\n"
    types += take(6, "nonisolated enum MetricsPresentationMode:", "\n}\n")
    types += take(7, "nonisolated enum LocaleOverride:", "\n}\n")
    types += take(8, "nonisolated struct MetricsDisplayRules:", "\n    }\n")
    types += take(8, "    nonisolated enum ETAValue:", "\n    }\n")
    types += take(8, "    nonisolated func etaValue(", "\n    }\n")
    types += take(8, "    private nonisolated func ceilDiv(", "\n    }\n") + b"}\n"
    swift = (HERE / "main.swift").read_bytes().replace(b"// @types", types)
    swift = swift.replace(b"// @status", take(2, "    private func mapStatus(", "\n    }\n"))
    swift = swift.replace(b"// @metrics", take(2, "        let status = mapStatus(snapshot.status)", "\n        }\n"))
    swift = swift.replace(b"/*@sample*/", take(2, "EngineTasterSample(\n", "\n            )"))
    swift = swift.replace(b"// @predicate", take(9, "    private static func isNearCompletion(", "\n    }\n"))
    generated = {"bridge.h": header, "snapshot.mm": native, "main.swift": swift}
    manifest = []
    for path, offset, part in clips:
        name, = (name for name, data in generated.items() if part in data)
        where = generated[name].index(part)
        require(generated[name][where:where+len(part)] == files[path][offset:offset+len(part)], "changed clip")
        manifest.append([str(path.relative_to(ROOT)), offset, len(part), sha(part), name, where])
    paths += [HERE / f for f in ("snapshot.mm", "main.swift", "cases.tsv", "verify_eta.py")]
    paths += [ARCHIVE, LT / "include/libtorrent/torrent_status.hpp", SDK / "SDKSettings.json"]
    return generated, manifest, {str(p): sha(p.read_bytes()) for p in paths}


def table(before):
    rows = [line.split("\t") for line in (HERE / "cases.tsv").read_text().splitlines()[1:]]
    ids = [f"Q{i:02}" for i in range(1, 35)] + [f"X{i:02}" for i in range(1, 28)]
    require([r[0] for r in rows] == ids and all(len(r) == 15 for r in rows), "case list")
    inputs, expected = [], []
    for row in rows:
        key, wanted, done, rate, useful = row[:5]
        unsafe = key in ("X24", "X25", "X26", "X27")
        require(unsafe == (row[5:10] == ["!"] * 5), key)
        if before and unsafe:
            continue
        # Arbitrary precision here only checks the input domain. Answers are literal fixtures.
        if before:
            require(-(1 << 63) <= int(wanted) - int(done) < (1 << 63), key)
        left, eta, simple, detail, near = row[5:10] if before else row[10:]
        inputs.append(row[:5])
        expected.append([key, wanted, done, "unavailable" if before else eta, eta, eta, rate, useful,
                         "-1" if left == "-" else left, left, left, eta, eta, eta, eta, simple, detail, near])
    return tuple("".join("\t".join(r) + "\n" for r in items).encode() for items in (inputs, expected))


def compare(actual, expected):
    for n, (a, b) in enumerate(zip(actual.splitlines(), expected.splitlines()), 1):
        require(a == b, f"line {n}: {a!r}, expected {b!r}")
    require(actual == expected, "incomplete or extra output")


def reject_corruptions(actual, expected, before):
    rows = actual.splitlines(keepends=True)
    corrupt = [rows[1:], rows + [rows[0]]]
    for i, field, bad in [(27, 14, "4294967416" if before else "120"),
                          (31, 11, "9007199254740992"), (0, 14, "0")]:
        parts = rows[i].split(b"\t")
        parts[field] = bad.encode()
        corrupt.append(rows[:i] + [b"\t".join(parts)] + rows[i+1:])
    for forged in corrupt:
        try:
            compare(b"".join(forged), expected)
        except ValueError:
            continue
        raise ValueError("accepted corrupt output")
    return len(corrupt)


def commands(work, debug):
    cache = str(work / "cache")
    cpp = ["-O0", "-DDEBUG=1"] if debug else ["-O2"]
    swift = ["-Onone", "-DDEBUG", "-Xcc", "-DDEBUG=1"] if debug else ["-O"]
    exe = str(work / "eta-check")
    return {
        "build": [[str(BIN / "clang++"), "-arch", "arm64", "-mmacosx-version-min=26.0", "-isysroot", str(SDK),
                   "-std=gnu++20", "-fobjc-arc", "-stdlib=libc++", "-isystem", str(VENDOR / "boost/include"),
                   "-isystem", str(LT / "include"), *cpp, "-c", "snapshot.mm", "-o", "snapshot.o"],
                  [str(BIN / "swiftc"), "-j", "1", "-sdk", str(SDK), "-target", "arm64-apple-macosx26.0",
                   "-swift-version", "6", "-module-cache-path", cache, "-import-objc-header", "bridge.h", *swift,
                   "main.swift", "snapshot.o", str(ARCHIVE), "-lc++", "-framework", "Foundation",
                   "-Xlinker", "-dead_strip", "-Xlinker", "-map", "-Xlinker", "link.map", "-o", exe]],
        "inspect": [[str(BIN / "otool"), flag, exe] for flag in ("-hv", "-L", "-l")] + [[str(BIN / "nm"), exe]],
        "run": [[exe]]
    }


def inspect(work, reports):
    arch, deps, loads, symbols = (value.decode() for value in reports)
    require("ARM64" in arch and "EXECUTE" in arch and "_ETARead" in symbols
            and "_OBJC_CLASS_$_LTTorrentSnapshot" in symbols, "missing native path or wrong architecture")
    libs = [line.strip().split()[0] for line in deps.splitlines()[1:]]
    for lib in libs:
        require(re.fullmatch(r"/usr/lib/(?:swift/libswift\w+|lib(?:objc|c\+\+|System)(?:\.\w+)?)\.dylib"
                             r"|/System/Library/Frameworks/(Foundation|CoreFoundation)\.framework/Versions/[A-Z]/\1",
                             lib), f"unexpected dependency {lib}")
    # ld may embed arbitrary literal bytes in the symbol table after the object list.
    objects, sep, _ = (work / "link.map").read_bytes().partition(b"\n# Sections:")
    require(sep and "minos 26.0" in loads, "invalid object list or deployment target")
    objects = objects.decode().split("# Object files:\n")[1].splitlines()
    members = []
    for row in objects:
        path = row.split("] ", 1)[1]
        if path.startswith(str(ARCHIVE) + "(") and path.endswith(")"):
            members.append(path[len(str(ARCHIVE)) + 1:-1])
        else:
            require(path in ("linker synthesized", "snapshot.o") or
                    (path.startswith(str(work / "tmp") + "/") and path.endswith(".o")) or
                    (path.startswith(str(SDK) + "/") and path.endswith(".tbd")), f"unexpected object {path}")
    allowed = {"torrent_status.cpp.o", "bitfield.cpp.o", "ffs.cpp.o"}
    require("torrent_status.cpp.o" in members and set(members) <= allowed, f"linked archive members {members}")
    require(not re.search(r"ShatlApp|XCTest|Sparkle|libtorrent.*session_impl|session_handle|session_params|"
                          r"_(?:socket|connect|getaddrinfo)$", symbols, re.M), "unexpected client code")
    return {"libraries": libs, "objects": members}


def main(phase, work):
    require(phase in PHASES and work == work.resolve()
            and re.fullmatch(r"/private/tmp/Shatl-S27-37\.\w{8}/(before|after)/(debug|optimized)/\d{4}", str(work)),
            "unexpected phase or path")
    base = work.parents[2].stat()
    require(base.st_uid == os.getuid() and not base.st_mode & 0o077, "need a private work directory")
    before = work.parents[1].name == "before"
    plan = commands(work, work.parent.name == "debug")
    if phase == "prepare":
        work.mkdir(parents=True)
        for folder in ("cache", "tmp", "home"):
            (work / folder).mkdir()
        result = {"columns": COLUMNS, "history": []}
    else:
        result = json.loads((work / "result.json").read_text())
        require(result["history"] == list(PHASES[:PHASES.index(phase)]) and "error" not in result, "wrong order")
        for line in (work / "sha256.txt").read_text().splitlines():
            digest, name = line.split("  ", 1)
            path = work / name
            require(path.is_file() and not path.is_symlink() and sha(path.read_bytes()) == digest, name)
    env = {"HOME": str(work / "home"), "CFFIXED_USER_HOME": str(work / "home"), "TMPDIR": str(work / "tmp"),
           "CLANG_MODULE_CACHE_PATH": str(work / "cache"), "SWIFT_MODULECACHE_PATH": str(work / "cache"),
           "PATH": str(BIN) + ":/usr/bin:/bin", "DEVELOPER_DIR": str(DEV), "SDKROOT": str(SDK), "LC_ALL": "C"}
    try:
        generated, clips, hashes = sources(before)
        inputs, expected = table(before)
        generated.update({"inputs.tsv": inputs, "expected.tsv": expected,
                          "commands.json": json.dumps(plan, indent=2).encode()})
        if phase == "prepare":
            result.update({"sources": hashes, "clips": clips, "environment": env})
            for name, data in generated.items():
                (work / name).write_bytes(data)
        require(hashes == result["sources"] and clips == result["clips"]
                and all((work / name).read_bytes() == data for name, data in generated.items()), "inputs changed")
        reports = []
        for cmd in plan.get(phase, []):
            if phase == "run":
                binary = work / "eta-check"
                require(binary.stat().st_nlink == 1 and sha(binary.read_bytes()) == result["inspected"], "binary changed")
            proc = subprocess.run(cmd, cwd=work, env=env, close_fds=True, input=inputs if phase == "run" else b"",
                                  capture_output=True, timeout=10 if phase == "run" else 180)
            with (work / "stderr.log").open("ab") as log:
                log.write(proc.stderr)
            reports.append(proc.stdout)
            result.setdefault("exits", []).append([phase, proc.returncode])
            if phase == "inspect":
                with (work / "inspection.txt").open("ab") as log:
                    log.write(proc.stdout)
            if phase == "run":
                (work / "stdout.tsv").write_bytes(proc.stdout)
            require(proc.returncode == 0, f"exit {proc.returncode}: {proc.stderr.decode(errors='replace')[-800:]}")
        if phase == "inspect":
            result.update(inspect(work, reports))
            result["inspected"] = sha((work / "eta-check").read_bytes())
        if phase == "run":
            require(not proc.stderr, "unexpected executor stderr")
            actual, = reports
            compare(actual, expected)
            result.update({"cases": len(actual.splitlines()), "rejected": reject_corruptions(actual, expected, before)})
            if before:
                corrected = table(False)[1].splitlines()
                # Compare the observed metrics (the historical local quotient is inaccessible).
                mismatch = [a.split()[0].decode() for a, b in zip(actual.splitlines(), corrected)
                            if a.split()[14] != b.split()[14]]
                require("Q28" in mismatch and "X01" not in mismatch, "missing control")
                result["incorrectOriginalETAs"] = mismatch
            result["outcome"] = "reproduced" if before else "passed"
        result["history"].append(phase)
    except Exception as error:
        result["error"] = str(error)
        raise
    finally:
        (work / "result.json").write_text(json.dumps(result, indent=2) + "\n")
        (work / "sha256.txt").write_text("".join(f"{sha(p.read_bytes())}  {p.name}\n"
                                         for p in sorted(work.iterdir()) if p.is_file() and p.name != "sha256.txt"))
    print(work, phase, result.get("outcome", "OK"))


if __name__ == "__main__":
    os.umask(0o077)
    require(os.getpriority(os.PRIO_PROCESS, 0) >= 10, "use nice -n 10 and taskpolicy -b")
    tmp = subprocess.check_output(["/usr/bin/getconf", "DARWIN_USER_TEMP_DIR"], env={}).decode().strip()
    lock = os.open(Path(tmp) / "ShatlReleaseCheck.lock", os.O_WRONLY | os.O_CREAT | os.O_APPEND | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600)
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        info = os.fstat(lock)
        require(stat.S_ISREG(info.st_mode) and info.st_uid == os.getuid() and not os.get_inheritable(lock), "bad lock")
        main(sys.argv[1], Path(sys.argv[2]))
    finally:
        os.close(lock)
