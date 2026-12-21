# SPDX-FileCopyrightText: 2026 Mamontov Design
# SPDX-License-Identifier: GPL-3.0-only
"""Admission for exactly one reviewed overlay. No command here blesses new hashes."""
from __future__ import annotations

import io
import json
import os
from pathlib import Path
import re
import stat
import zipfile

from prepare_host import HERE, REPO, REVISION, TEST_SOURCE, identity, snapshot
from verify_results import BASE, INITIAL, XCODE, decode, require, same, sha

DESKTOP = "App/Startup/DesktopApplication.swift"
RUNTIME = "App/Startup/RuntimeEnvironment.swift"
UPDATER = "App/Integrations/UpdateController.swift"
DELEGATE = "App/Lifecycle/ApplicationDelegate.swift"
MAIN = "App/UI/Views/Main/MainWindowView.swift"
ACCESS = "App/Integrations/Notifications/MacNotificationAuthorizationRequester.swift"
NOTIFIER = "App/Integrations/Notifications/MacTorrentUserEventNotifier.swift"
SOURCES = (DESKTOP, RUNTIME, UPDATER, DELEGATE, MAIN, ACCESS, NOTIFIER)
ABOUT = "App/UI/Views/Settings/About/AboutSettingsTab.swift"
RECOVERY = "App/UI/Views/Main/SessionLoadBlockingView.swift"
GUIDE = "Docs/Development/TestingGuide.md"
WRAPPER = "Scripts/release-check.sh"
TREE = "5bb90f0db36d2b9cfaa0aaa5535d69def454be91"
HASH = r"[0-9a-f]{64}"
NAME = r"Shatl-S00-2\.[a-z0-9_]{8}"
ROOT = Path("/private/tmp")
PROFILE = "Hosted-XCTest-Debug-NoNetwork"
SPARKLE = "6276ba2b404829d139c45ff98427cf90e2efc59b"
SPARKLE_ZIP = "b83e37436774556ed055e0244b297ef2c790e0737393bf65bf495fcbba6eed65"


def digest(obj):
    return sha(json.dumps(obj, sort_keys=True, separators=(",", ":"), allow_nan=False).encode())


def files_only(folder):
    return {name: entry[-1] for name, entry in snapshot(folder).items()}


def read_at(folder, name, *, private=False):
    """Read only known, owned paths. No symlinks in intermediate components."""
    path = Path(name)
    require(name and not path.is_absolute() and ".." not in path.parts and str(path) == name,
            "unexpected source path")
    flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC | os.O_NONBLOCK
    fd = os.open(folder, flags | os.O_DIRECTORY)
    try:
        root = os.fstat(fd)
        for part in path.parts[:-1]:
            child = os.open(part, flags | os.O_DIRECTORY, dir_fd=fd)
            os.close(fd)
            fd = child
            info = os.fstat(fd)
            require(info.st_uid == os.getuid() and info.st_dev == root.st_dev, "foreign directory")
        with os.fdopen(os.open(path.name, flags, dir_fd=fd), "rb") as source:
            def stamp():
                info = os.fstat(source.fileno())
                require(stat.S_ISREG(info.st_mode) and info.st_nlink == 1 and
                        info.st_uid == os.getuid() and info.st_dev == root.st_dev and
                        (not private or not info.st_mode & 0o077), "unsafe file " + name)
                return info.st_dev, info.st_ino, info.st_mode, info.st_size, info.st_mtime_ns, info.st_ctime_ns
            before = stamp()
            raw = source.read()
            require(before == stamp() and len(raw) == before[3] and
                    identity(folder / path, private=private) == before[:3], "file replaced " + name)
            return raw, before
    finally:
        os.close(fd)


def check_manifest(spec):
    require(set(spec) == {"revision", "tree", "archive", "sources", "fragments", "prepared", "normalized",
                          "tools", "sparkle"} and spec["revision"] == REVISION and spec["tree"] == TREE
            and spec["archive"] == BASE["archiveSHA256"] and
            spec["sparkle"] == {"revision": SPARKLE, "archive": SPARKLE_ZIP}, "unreviewed candidate base")
    require(set(spec["sources"]) == set(SOURCES), "wrong candidate paths")
    for name, value in spec["sources"].items():
        require(set(value) == {"before", "after", "mode"} and value["mode"] == "100644" and
                all(re.fullmatch(HASH, value[k]) for k in ("before", "after")) and
                value["after"] != value["before"], "missing or empty product change " + name)


def check_status(raw, diagnostics):
    approved = {b" M " + s.encode() for s in (*SOURCES, WRAPPER, GUIDE)}
    approved.update(b"?? " + s.encode() for s in diagnostics)
    entries = raw.split(b"\0")
    require(entries[-1] == b"" and len(entries) == len(approved) + 1 and set(entries[:-1]) == approved,
            "unexpected working tree, staged changes or missing overlay")


def check_source(path, expected, body, mode):
    require(sha(body) == expected and stat.S_ISREG(mode) and not mode & 0o111, "wrong source " + path)


class Candidate:
    def __init__(self, mode, toolkit, git, admission=None):
        self.mode, self.git, self.toolkit = mode, git, toolkit
        self.kit = digest(toolkit)
        self.spec = decode(read_at(HERE, "candidate.json")[0])
        check_manifest(self.spec)
        locked = {k: v for k, v in toolkit.items() if k != "Scripts/Diagnostics/HostedXCTest/candidate.json"}
        require(same(self.spec["tools"], locked), "tool or documentation hash mismatch")
        self.current = self.workspace()
        self.receipt = admission
        self.approved = self.preflight() if mode == "run" else None
        self.fragments = {}
        self.markers = {}
        self.intermediates = {}
        self.normalized = None
        self.native = None

    def workspace(self):
        git = self.git
        require(git("symbolic-ref", "--quiet", "HEAD") == b"refs/heads/main\n" and
                git("rev-parse", "HEAD", "HEAD^{tree}") == f"{REVISION}\n{TREE}\n".encode() and
                not git("diff", "--cached", "--name-only", "-z", "--no-ext-diff", REVISION),
                "unexpected ref, commit, tree or index")
        require(all(not line or line.startswith(b"H ") for line in git("ls-files", "-v", "-z").split(b"\0")),
                "hidden, missing or unmerged index entries")
        check_status(git("status", "--porcelain=v1", "--untracked-files=all", "-z"),
                     set(self.toolkit) - {WRAPPER, GUIDE})
        result = {}
        for name, expected in self.toolkit.items():
            value, stamp = read_at(REPO, name)
            require(sha(value) == expected, "changed toolkit " + name)
            if name == GUIDE:
                heading = b"## " + "Карта возможностей Pulsar".encode()
                require(sha(value[value.index(heading):]) ==
                        "0e03bbfcdfe3d744868368d7fcfab8ed803af0da37ef584e463d008d7d57e518",
                        "capability map changed")
            result[name] = stamp
        for name, item in self.spec["sources"].items():
            value, stamp = read_at(REPO, name)
            check_source(name, item["after"], value, stamp[2])
            result[name] = stamp
        return result

    def recheck(self):
        require(self.workspace() == self.current, "changed working inputs")
        if self.mode == "run":
            require(same(self.preflight(), self.approved), "control build replaced")

    def overlay(self, p):
        before = snapshot(p.source)
        for name in SOURCES:
            spec = self.spec["sources"][name]
            original, stamp = read_at(p.source, name)
            check_source(name, spec["before"], original, stamp[2])
            raw, stamp = read_at(REPO, name)
            check_source(name, spec["after"], raw, stamp[2])
            require(stamp == self.current[name], "changed overlay file " + name)
            (p.source / name).write_bytes(raw)
        after = snapshot(p.source)
        validate_overlay(before, after, self.spec["sources"])
        self.overlaid = {name: v[-1] for name, v in after.items()}
        self.overlaySHA = digest(self.overlaid)
        resolved = "Shatl.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
        pins = decode(read_at(p.source, resolved)[0])["pins"]
        require(len(pins) == 1 and pins[0]["identity"] == "sparkle" and
                pins[0]["state"] == {"revision": SPARKLE, "version": "2.9.2"}, "wrong Sparkle revision")
        # Keep the pre-instrumentation Swift and bridging inputs, not the modified tree.
        self.raw = {}
        for name, expected in self.overlaid.items():
            if (name.startswith("App/") and name.endswith((".swift", ".h"))) or name == "Bridge/Shatl-Bridging-Header.h":
                raw = read_at(p.source, name)[0]
                require(sha(raw) == expected, "changed production input " + name)
                self.raw[name] = raw

    def preflight(self):
        name, receipt = self.receipt
        require(re.fullmatch(NAME, name) and re.fullmatch(HASH, receipt), "bad control build ID")
        root = ROOT / name
        identity(root, directory=True, private=True)
        raw = read_at(root, "verdict.json", private=True)[0]
        require(sha(raw) == receipt, "different build-only report")
        report = decode(raw)
        validate_receipt(report, name, self.kit)
        require(not any(os.path.lexists(root / x) for x in
                    ("source", "DerivedData", "Profile/permit", "Discovery.xcresult", "Tests.xcresult",
                     "discovery.json", "discovery.log", "run.log", "results.json")),
                "unexpected execution or retained product at control build")
        for path, expected in report["evidence"].items():
            require(sha(read_at(root, path, private=True)[0]) == expected, "changed build evidence " + path)
        commands = decode(read_at(root, "commands.json", private=True)[0])
        cleanup = decode(read_at(root, "teardown.json", private=True)[0])
        seal = decode(read_at(root, "verification-seal.json", private=True)[0])
        require(set(commands) == set(BUILD_STEPS) and
                all(same(commands[key]["code"], 0) and commands[key]["timeout"] is False and
                    commands[key]["logSHA256"] == report["evidence"][key + ".log"] for key in BUILD_STEPS)
                and same({k: cleanup[k] for k in report["cleanup"]}, report["cleanup"])
                and cleanup["observedPIDs"] == cleanup["pidsExited"] == [] and cleanup["cleanupError"] is None
                and cleanup["sentinelsIntact"] is True and not cleanup.get("unusedPermitRevoked")
                and seal["host"] == report["bundle"] and seal["profile"] == str(root / "Profile")
                and seal["role"] == PROFILE and seal["stage"] == "seal"
                and report["normalized"] == self.spec["normalized"] and report["overlay"] == self.spec["prepared"],
                "control evidence disagrees with receipt")
        return report

    def require_same_build(self, p, proof):
        require(self.normalized == self.spec["normalized"], "unapproved prepared source set")
        if self.mode == "run":
            require(self.approved["name"] != p.root.name and self.approved["bundle"] != p.identifier,
                    "reused control build")
            compare_build(self.approved["proof"], proof)


def validate_overlay(before, after, approved):
    require(set(before) == set(after) and {k for k in before if before[k] != after[k]} == set(SOURCES),
            "extra, lost or unchanged source")
    for k in SOURCES:
        require(before[k][:3] == after[k][:3] and before[k][-1] == approved[k]["before"] and
                after[k][-1] == approved[k]["after"], "wrong overlay bytes " + k)


def compare_build(expected, fresh):
    require(isinstance(expected, dict) and expected and same(expected, fresh),
            "build differs from control: " + ", ".join(k for k in sorted(set(fresh) | set(expected))
                                                       if not same(expected.get(k), fresh.get(k))))


BUILD_STEPS = ("version", "build", "settings", "typecheck", "compile")
SOURCE_PROOFS = {"tool.json", "self-test.json", "inputs.json", "Probe.plist", "Probe.entitlements",
                 "methods.txt", "Profile/seal", "Profile/ApplicationSupport/Session/session.json", "SiblingCanary"}
SEAL_PROOFS = SOURCE_PROOFS | {"verification-seal.json", "product.json", "before-signing.plist", "effective.plist",
                               "Shatl_macosx27.0-arm64.xctestrun", "S00.xctestrun", "Shatl.app.xcent",
                               "Shatl.SwiftFileList", "ShatlTests.SwiftFileList",
                               "af3fcb34312c57c0f52879cdce924b91-common-args.resp",
                               "version.log", "build.log", "settings.log"}
COMMON_PROOFS = SEAL_PROOFS | {"typecheck.log", "compile.log", "commands.json", "Profile/events.tsv"}
BUILD_PROOFS = COMMON_PROOFS | {"teardown.json"}
RUN_PROOFS = COMMON_PROOFS | {"verification-discovery.json", "verification-run.json", "verification-post.json",
                             "discovery.log", "discovery-events.tsv", "discovery.json", "run.log",
                             "summary.log", "tests.log", "results.json"}


def seal_evidence(root, known, names):
    for path in names:
        body, stamp = read_at(root, path, private=True)
        item = (stamp, sha(body))
        require(known.setdefault(path, item) == item, "changed evidence " + path)
    return {k: v[1] for k, v in known.items()}


def validate_receipt(report, name, kit):
    require(report.get("status") == "build-verified" and report.get("mode") == "build" and
            report.get("name") == name and
            re.fullmatch(r"local\.shatls00\.probe[0-9a-f]{32}", report.get("bundle", "")) and
            report.get("kit") == kit and same(report.get("code"), 0) and report.get("completed") is True and
            report["steps"] == list(BUILD_STEPS) and report["permits"] == [] and report["pids"] == [] and
            report["proof"]["kit"] == kit and report["proofSHA256"] == digest(report["proof"]) and
            report["proof"]["normalized"] == report["normalized"] and report["proof"]["overlay"] == report["overlay"]
            and same(report["proof"]["native"], {k: v for k, v in report["native"].items() if k != "products"})
            and all(same(report["native"][k], v) for k, v in
                    dict(revision=SPARKLE, archive=SPARKLE_ZIP, swift=249, objects=249,
                         typecheck=0, compile=0, linked=False).items()) and
            set(report["proof"]["objects"]) == set(SOURCES) | {TEST_SOURCE} and
            len(report["proof"]["images"]) == 4 and
            set(report["evidence"]) == BUILD_PROOFS and report["evidence"]["Profile/events.tsv"] == sha(b"") and
            all(re.fullmatch(HASH, item) for item in report["evidence"].values()) and
            same(report["cleanup"], dict(active=[], discarded=["DerivedData", "source"], permitAbsent=True,
                                         released=True, unchangedProfile=True)), "invalid build-only admission")


def extract_headers(dest):
    # This archive's hash comes from Package.swift at the revision pinned in the original Git tree.
    folder = Path.home() / "Library/Caches/org.swift.swiftpm/artifacts"
    filename = "https___github_com_sparkle_project_Sparkle_releases_download_2_9_2_Sparkle_for_Swift_Package_Manager_zip"
    data = read_at(folder, filename)[0]
    require(sha(data) == SPARKLE_ZIP, "wrong local Sparkle archive")
    prefix = "Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework/Versions/B/"
    target = dest / "Sparkle.framework"
    with zipfile.ZipFile(io.BytesIO(data)) as archive:
        for entry in archive.infolist():
            if not entry.filename.startswith(prefix):
                continue
            name = entry.filename[len(prefix):]
            if name == "Modules/module.modulemap" or re.fullmatch(r"Headers/[A-Za-z0-9_]+\.h", name):
                path = target / name
                path.parent.mkdir(parents=True, exist_ok=True)
                with path.open("xb") as out:
                    out.write(archive.read(entry))
    view = files_only(target)
    require(len(view) == 24 and view["Modules/module.modulemap"] ==
            "2bcae1eb66d55dc49f58acfe856375a5bbc91c6e83bdb298d19442ae6264cfa6",
            "unexpected Sparkle declarations")
    return view


SDK = XCODE + "/Platforms/MacOSX.platform/Developer/SDKs/MacOSX27.0.sdk"
NOTIFICATIONS = Path(SDK) / "System/Library/Frameworks/UserNotifications.framework"
SYSTEM_HEADERS = {
    "Modules/module.modulemap": "99c0bbb1e83d4e192e3a1ab967bdb213b41e5e2551b1aa89c1134884890c3024",
    "Headers/UserNotifications.h": "5961c600a3d66cfbce4820a0491dd81b46b2870ac6023c910a98141c12dcb785",
    "Headers/UNUserNotificationCenter.h": "7e79a7672061ab07511f71aa9cd5b7883dc83107cfabfb100d32d758bae3d281",
}


def native_command(p, phase, sources):
    from verify_product import SWIFT, TRIPLE, HARDENING, check_flags
    work = p.derived / "Native"
    raw = work / "source"
    framework = work / "Frameworks"
    require(phase in ("typecheck", "compile") and len(set(sources)) == len(sources) == 249,
            "unexpected native phase or inputs")
    require(all(str(raw / rel) in sources for rel in SOURCES) and
            all(Path(v).suffix == ".swift" and Path(v).is_relative_to(raw)
                and ".." not in Path(v).parts for v in sources), "different native inputs")
    # Keep each SDK header in the dependency trace together with the module map.
    action = (["-typecheck"] if phase == "typecheck" else
              ["-c", "-enable-batch-mode", "-driver-batch-count", "1", "-emit-dependencies",
               "-Xfrontend", "-track-system-dependencies"])
    args = ["-module-name", "Shatl", "-Onone", "-DDEBUG", "-swift-version", "6",
            "-default-isolation", "MainActor", "-enable-upcoming-feature", "MemberImportVisibility",
            "-enable-upcoming-feature", "InferIsolatedConformances", "-enable-upcoming-feature",
            "NonisolatedNonsendingByDefault", "-enable-experimental-feature", "DebugDescriptionMacro",
            "-sdk", SDK, "-target", TRIPLE, "-g", "-enable-testing", "-j1",
            "-Xcc", HARDENING, "-Xcc", "-DDEBUG=1",
            "-Xcc", "-I" + str(p.source / "Vendor/Artifacts/boost/include"),
            "-Xcc", "-I" + str(p.source / "Vendor/Artifacts/libtorrent/macos-arm64/include"),
            "-import-objc-header", str(raw / "Bridge/Shatl-Bridging-Header.h"),
            "-F", str(framework), "-module-cache-path", str(work / "cache")]
    check_flags(args, True)
    return [SWIFT, *action, *args, *sources]


def compile_native(p, overlay, command):
    """Compile an isolated copy of the *unmodified* app inputs. Never link or run it."""
    from verify_product import object_code, object_header

    work = p.derived / "Native"
    raw = work / "source"
    output = work / "objects"
    output.mkdir(parents=True)
    for name, value in overlay.raw.items():
        path = raw / name
        path.parent.mkdir(exist_ok=True, parents=True)
        with path.open("xb") as out:
            out.write(value)
    generated = "GeneratedAssetSymbols.swift"
    derived = p.derived / "Build/Intermediates.noindex/Shatl.build/Debug/Shatl.build/DerivedSources"
    (raw / generated).write_bytes(read_at(derived, generated)[0])
    expected = {name: overlay.overlaid[name] for name in overlay.raw}
    expected[generated] = sha((raw / generated).read_bytes())
    framework = work / "Frameworks"
    headers = extract_headers(framework)
    sources = sorted(str(raw / name) for name in expected if name.endswith(".swift"))
    names = {Path(path).stem for path in sources}
    require(len(sources) == len(names) == 249 and all(str(raw / path) in sources for path in SOURCES),
            "unknown Swift input set for native type check")
    def verify_files():
        require(files_only(raw) == expected and files_only(framework / "Sparkle.framework") == headers,
                "native inputs changed")
        require(sha(read_at(derived, generated)[0]) == expected[generated], "changed generated source")
        require(all(sha((NOTIFICATIONS / key).read_bytes()) == value for key, value in SYSTEM_HEADERS.items()),
                "wrong SDK notification declarations")

    verify_files()
    command(*native_command(p, "typecheck", sources), label="typecheck", timeout=900, cwd=output)
    verify_files()
    require(not any(output.iterdir()), "unexpected output from type check")
    command(*native_command(p, "compile", sources), label="compile", timeout=1000, cwd=output)
    verify_files()
    items = snapshot(output)
    require(set(items) == {name + ext for name in names for ext in (".o", ".d")} and
            not any(v[2] & 0o111 for v in items.values()), "native compilation did not produce only objects and dependencies")
    selected = {Path(path).stem: path for path in SOURCES}
    code = {}
    for name in names:
        obj = (output / (name + ".o")).read_bytes()
        object_header(obj)
        if name in selected:
            code[selected[name]] = object_code(obj)
        if name == "UpdateController":
            require(b"_OBJC_CLASS_$_SPUStandardUpdaterController" in obj and b"S00Sparkle" not in obj,
                    "real Sparkle type not referenced")
        if name == "MacNotificationAuthorizationRequester":
            require(b"_OBJC_CLASS_$_UNUserNotificationCenter" in obj and b"S00NotificationCenter" not in obj,
                    "real notification type not referenced")
    for name in ("UpdateController", "MacNotificationAuthorizationRequester"):
        deps = set((output / (name + ".d")).read_text().split())
        require(str(raw / "Bridge/Shatl-Bridging-Header.h") in deps and set(sources) <= deps,
                "native bridge or Swift inputs missing")
        require(all(str(framework / "Sparkle.framework" / h) in deps for h in headers if h.endswith(".h")),
                "native Sparkle declarations missing")
        system = {Path(v).resolve() for v in deps if "UserNotifications.framework/" in v}
        for h in SYSTEM_HEADERS:
            require((NOTIFICATIONS / h).resolve() in system, "native notification dependency missing " + h)
    require(set(code) == set(SOURCES) and snapshot(output) == items, "native outputs changed")
    return dict(revision=SPARKLE, archive=SPARKLE_ZIP, headers=digest(headers), sources=digest(expected), code=code,
                swift=len(names), objects=len(names), sdk=SDK, notifications=digest(SYSTEM_HEADERS),
                typecheck=0, compile=0, linked=False,
                inputs={k: expected[k] for k in SOURCES}, products=digest({k: v[-1] for k, v in items.items()}))
