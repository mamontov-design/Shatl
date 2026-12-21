# SPDX-FileCopyrightText: 2026 Mamontov Design
# SPDX-License-Identifier: GPL-3.0-only
"""Exercise the real admission and result checks without invoking Xcode."""
from copy import deepcopy
from pathlib import Path
import shlex

from verify_results import (BASE, CONFIG, INITIAL, LOCK, METHODS, PAYLOAD, PHASES,
                            SNAPSHOT, STATE, TRACE, URL, XCODEBUILD, Evidence,
                            Incomplete, assess, check_reference, decode, projection, require,
                            sha, test_args)


def model(fixed):
    traces = deepcopy(TRACE)
    if fixed:
        # Construct an inert host. Never remove backend events from the live control.
        traces["startup"] = [v for v in traces["startup"] if not v.startswith(
            ("binding.", "spu.", "un.", "accent.", "path.realHome."))]
        updater = traces["updater"]
        i = updater.index("routes.host.begin")
        traces["updater"] = updater[:i] + [v for v in updater[i:] if not v.startswith(
            ("spu.", "binding.", "main."))]
    return traces


def example(fixed=True, traces=None, late=()):
    """Build two streams, the actual Xcode tree shape and a distinct summary."""
    root = Path("/private/tmp/HostedXCTest-synthetic")
    traces = traces if traces is not None else model(fixed)
    result = "Passed" if fixed else "Failed"
    failures = {} if fixed else BASE["failures"]
    device = dict(platform="macOS", architecture="arm64", osBuildNumber="26B131")
    counts = dict(passedTests=12-len(failures), failedTests=len(failures), skippedTests=0, expectedFailures=0)
    target = dict(device=device, testPlanConfiguration=CONFIG, **counts)
    summary = dict(devicesAndConfigurations=[target], title="Test - Shatl", testFailures=[],
                   startTime=11, finishTime=12, runtimeWarnings=[], result=result, totalTestCount=12, **counts)
    bundle = dict(name="ShatlTests", nodeIdentifierURL=URL+"ShatlTests", nodeType="Unit test bundle",
                  result=result, children=[])
    plan = dict(name="Shatl", nodeType="Test Plan", result=result, children=[bundle])
    tree = dict(devices=[device], testNodes=[plan], testPlanConfigurations=[CONFIG])
    catalog = dict(errors=[], values=[dict(testPlan="Shatl", disabledTests=[],
                   enabledTests=[dict(identifier=m+"()") for m in METHODS])])

    def header(discovery):
        name = "Discovery.xcresult" if discovery else "Tests.xcresult"
        return ["Command line invocation:", shlex.join([XCODEBUILD] + test_args(root, discovery)),
                "Writing result bundle at path:", "\t" + str(root / name)]

    def emit(pid, log, rows, events):
        for name in events:
            row = f"{pid}\t{len(rows)+1}\t{10000*pid+len(rows)}\t{name}"
            rows.append(row)
            log.append("S00 " + row)

    discovery, enumerated = header(True), []
    emit(101, discovery, enumerated, traces["startup"])
    discovery.extend(["Test session results, code coverage, and logs:",
                      "\t" + str(root / "Discovery.xcresult"), "** TEST EXECUTE SUCCEEDED **"])
    log, rows = header(False), []
    emit(102, log, rows, traces["startup"])
    suites = {}

    def begin(name):
        log.append(f"Test Suite '{name}' started at 2026-12-15 00:00:00")

    def finish(name, count, errors):
        state = "failed" if errors else "passed"
        log.append(f"Test Suite '{name}' {state} at 2026-12-15 00:00:01")
        log.append(f"Executed {count} tests, with {errors} failures (0 unexpected)")

    begin("Selected tests")
    begin("ShatlTests.xctest")
    for i, method in enumerate(METHODS):
        target_name, klass, name = method.split("/")
        identifier = klass + "/" + name + "()"
        full = "-[" + target_name + "." + klass + " " + name + "]"
        outcome = "Failed" if method in failures else "Passed"
        if klass not in suites:
            begin(klass)
            suites[klass] = dict(name=klass, nodeType="Test Suite", result="Passed",
                                 nodeIdentifierURL=URL + target_name + "/" + klass, children=[])
            bundle["children"].append(suites[klass])
        node = dict(nodeType="Test Case", name=name+"()", nodeIdentifier=identifier,
                    nodeIdentifierURL=URL+method, result=outcome, children=[], durationInSeconds=0.001)
        suites[klass]["children"].append(node)
        log.append(f"Test Case '{full}' started.")
        if i < len(PHASES):
            emit(102, log, rows, traces[PHASES[i]])
        for key, value in failures.get(method, {}).items():
            text = f'XCTAssertEqual failed: ("{value}") is not equal to ("0") - M35.{key}'
            path = str(root / "source/Tests/ShatlLaunchModeTests.swift")
            log.append(f"{path}:7: error: {full} : {text}")
            if not node["children"]:
                summary["testFailures"].append(dict(targetName=target_name, testName=name+"()",
                    testIdentifierString=identifier, testIdentifierURL=URL+method, failureText=text))
                suites[klass]["result"] = "Failed"
            node["children"].append(dict(nodeType="Failure Message", name=text,
                                         sourceLocation=dict(filePath=path, lineNumber=7)))
        log.append(f"Test Case '{full}' {outcome.lower()} (0.001 seconds).")
        if i + 1 == len(METHODS) or METHODS[i+1].split("/")[1] != klass:
            cases = suites[klass]["children"]
            finish(klass, len(cases), sum(len(c["children"]) for c in cases))
    emit(102, log, rows, late)
    total = sum(len(f) for f in failures.values())
    finish("ShatlTests.xctest", 12, total)
    finish("Selected tests", 12, total)
    log.extend(["Test session results, code coverage, and logs:", "\t" + str(root / "Tests.xcresult")])
    if failures:
        log.append("Failing tests:")
        for method in METHODS:
            for _ in failures.get(method, {}):
                log.append("\t" + ".".join(method.split("/")[1:]) + "()")
        log.append("")
    log.append("** TEST EXECUTE SUCCEEDED **" if fixed else "** TEST EXECUTE FAILED **")
    events = "\n".join(enumerated + rows) + "\n"
    files = dict.fromkeys(INITIAL | {LOCK, SNAPSHOT, PAYLOAD, STATE}, "synthetic")
    files["events.tsv"] = sha(events.encode())
    cleanup = dict(observedPIDs=[101, 102], pidsExited=[101, 102], active=[], lockReacquiredAndReleased=[LOCK], files=files,
                   sentinelsIntact=True, fixturesVerified=True, released=True, permitAbsent=True,
                   discarded=["DerivedData", "source"], cleanupError=None)
    return Evidence(root, 0, catalog, "\n".join(discovery), "\n".join(enumerated)+"\n",
                    0 if fixed else 65, "\n".join(log), events, tree, summary, (10, 13), cleanup)


def test_results():
    check_reference()
    checks = []

    def expect(name, data, status="incomplete"):
        result = assess(data)
        require(result["status"] == status and (result["code"] == 0) == (status == "passed"),
                f"self-test {name}: expected {status}, got {result}")
        checks.append(name)

    original, clean = example(False), example()
    expect("G/H", original, "reproduced")
    expect("inert", clean, "passed")
    require(assess(clean)["events"] != [55, 333], "inert fixture still requires G/H")
    for raw in ('{', '{"errors":[],"errors":[]}', '[NaN]'):
        try:
            decode(raw)
        except Incomplete:
            checks.append("bad JSON " + raw)
        else:
            raise RuntimeError("accepted malformed or duplicate JSON")

    def cases(data):
        return data.tree["testNodes"][0]["children"][0]["children"][0]["children"]

    for name in ("missing", "extra", "duplicate", "swapped", "wrong target"):
        for source in ("discovery", "result"):
            d = deepcopy(clean)
            rows = d.catalog["values"][0]["enabledTests"] if source == "discovery" else cases(d)
            if name == "missing":
                rows.pop()
            elif name == "duplicate":
                rows[-1] = rows[0]
            else:
                row = deepcopy(rows[0])
                if source == "discovery":
                    row["identifier"] = ("Other/M35Tests/testOther()" if name == "wrong target"
                                         else "ShatlTests/M35Tests/testOther()")
                elif name == "wrong target":
                    row["nodeIdentifierURL"] = row["nodeIdentifierURL"].replace("ShatlTests", "Other")
                else:
                    row["nodeIdentifier"] = "M35Tests/testOther()"
                if name == "extra":
                    rows.append(row)
                else:
                    rows[0] = row
            expect(source + " " + name, d)

    for name, update in [
        ("zero but discovery error", lambda d: d.catalog.update(errors=["exit 88"])),
        ("missing errors", lambda d: d.catalog.pop("errors")),
        ("disabled", lambda d: d.catalog["values"][0].update(disabledTests=[{}])),
        ("other scheme", lambda d: d.catalog["values"][0].update(testPlan="Other")),
        ("empty trace", lambda d: setattr(d, "discovery_events", "")),
        ("lost discovery event", lambda d: setattr(d, "discovery_events", d.discovery_events[1:])),
        ("wrong filter", lambda d: setattr(d, "log", d.log.replace(METHODS[-1], METHODS[0]))),
        ("skip", lambda d: d.summary.update(skippedTests=1)),
        ("hidden skip", lambda d: cases(d)[1].update(result="Skipped")),
        ("expected failure", lambda d: d.summary.update(expectedFailures=1)),
        ("no total", lambda d: d.summary.update(totalTestCount=0)),
        ("runtime warning", lambda d: d.summary.update(runtimeWarnings=["crash"])),
        ("another run", lambda d: d.summary.update(startTime=1)),
        ("wrong device", lambda d: d.tree.update(devices=[{}])),
        ("unused permit", lambda d: d.cleanup.update(unusedPermitRevoked=True)),
        ("extra permit", lambda d: d.cleanup.update(permitAbsent=False)),
        ("remaining tree", lambda d: d.cleanup.update(discarded=["source"])),
        ("cleanup I/O error", lambda d: d.cleanup.update(cleanupError="EIO")),
        ("driver error", lambda d: setattr(d, "code", 65)),
        ("missing start", lambda d: setattr(d, "log", d.log.replace(" started.", "", 1))),
        ("missing finish", lambda d: setattr(d, "log", d.log.replace(" passed ", " skipped ", 1))),
        ("unfinished PID", lambda d: d.cleanup.update(active=[102])),
        ("wrong PID", lambda d: d.cleanup.update(pidsExited=[101, 103])),
        ("extra process", lambda d: d.cleanup.update(observedPIDs=[101, 102, 103])),
        ("lost process", lambda d: d.cleanup.update(observedPIDs=[102])),
        ("cleanup error", lambda d: d.cleanup.update(released=False)),
        ("different lock", lambda d: d.cleanup.update(lockReacquiredAndReleased=["other"])),
        ("other file", lambda d: d.cleanup["files"].update(other=d.cleanup["files"].pop(STATE))),
        ("changed sentinel", lambda d: d.cleanup.update(sentinelsIntact=False)),
        ("damaged data", lambda d: d.cleanup.update(fixturesVerified=False)),
        ("restart", lambda d: setattr(d, "log", d.log + "\nRestarting after unexpected exit")),
        ("second PID without events", lambda d: setattr(d, "log",
            d.log.replace("S00 ", "Shatl[103:11] host\nS00 ", 1))),
        ("unexpected start", lambda d: setattr(d, "discovery_log", d.discovery_log + "\nTesting started")),
        ("foreign result path", lambda d: setattr(d, "log",
            d.log.replace("\t" + str(d.root / "Tests.xcresult"), "\t/tmp/Other.xcresult", 1))),
        ("rejected host", lambda d: setattr(d, "log", d.log.replace("S00 ", "S00 rejected permit\nS00 ", 1))),
        ("error before discovery", lambda d: setattr(d, "discovery_log",
            d.discovery_log.replace("S00 ", "error: discovery error\nS00 ", 1))),
        ("unknown error", lambda d: setattr(d, "log", d.log.replace("S00 ", "error: failure\nS00 ", 1))),
        ("premature result", lambda d: setattr(d, "log", d.log + "\nExecuted 1 test")),
        ("contradictory completion", lambda d: setattr(d, "discovery_log",
            d.discovery_log.replace("** TEST EXECUTE", " ** TEST EXECUTE FAILED **\n** TEST EXECUTE"))),
        ("cancelled discovery", lambda d: setattr(d, "discovery_log", d.discovery_log + " (cancelled)")),
        ("failed suite", lambda d: setattr(d, "log", d.log.replace("'M35Tests' passed", "'M35Tests' failed"))),
        ("hidden total", lambda d: setattr(d, "log", d.log.replace("8 tests, with 0", "8 tests, with 1"))),
        ("unexpected failure", lambda d: setattr(d, "log", d.log.replace("(0 unexpected)", "(1 unexpected)", 1))),
        ("indented case", lambda d: setattr(d, "log", d.log.replace("Test Case ", " Test Case error\nTest Case ", 1))),
        ("conflicting failures", lambda d: setattr(d, "log", d.log.replace(
            "** TEST EXECUTE", "Failing tests:\n\tOther.test()\n\n** TEST EXECUTE"))),
        ("partial log", lambda d: setattr(d, "log", d.log.replace("S00 ", "", 1))),
    ]:
        d = deepcopy(clean)
        update(d)
        expect(name, d)

    for name, update in [
        ("lost violation", lambda d: cases(d)[0]["children"].pop()),
        ("foreign failure", lambda d: cases(d)[0]["children"][0].update(name="Crash")),
        ("wrong error", lambda d: setattr(d, "log", d.log.replace("M35.factory", "M35.other"))),
        ("wrong summary", lambda d: d.summary["testFailures"][0].update(failureText="wrong")),
        ("foreign path", lambda d: cases(d)[0]["children"][0]["sourceLocation"].update(filePath="other")),
        ("wrong failure list", lambda d: setattr(d, "log", d.log.replace("\tM35Tests.test01", "\tOther.test01"))),
    ]:
        d = deepcopy(original)
        update(d)
        expect(name, d)
        require(assess(d)["code"] == 1, "incomplete evidence hid the failed command")

    # Change both persisted copies, so a check that only compares streams is insufficient.
    for name, old, new in (("PID restart", "102\t2\t", "103\t2\t"),
                           ("gap", "102\t2\t", "102\t4\t"),
                           ("clock", "102\t2\t1020001", "102\t2\t1020000")):
        d = deepcopy(clean)
        d.log, d.events = d.log.replace(old, new), d.events.replace(old, new)
        d.cleanup["files"]["events.tsv"] = sha(d.events.encode())
        expect(name, d)

    # Re-number both streams after omission. Every required branch and positive
    # control must still be checked independently of PID and counter checks.
    for fixed in (False, True):
        for phase, values in model(fixed).items():
            for event in dict.fromkeys(values):
                t = model(fixed)
                t[phase].remove(event)
                d = example(fixed, t)
                if fixed:
                    expect(phase + " missing " + event, d)
                else:
                    require(assess(d)["status"] in ("violation", "incomplete"),
                            "lost baseline event accepted: " + event)
                    checks.append("G/H missing " + event)
    for event in ("session.load", "lock.attempt", "spu.start", "telemetry.send", "power.acquire",
                  "un.authorization.false", "reject.host", "entry.xctestKey.missing"):
        t = model(True)
        t["startup"].append(event)
        expect("discovery " + event, example(traces=t))
    for event in ("un.current", "un.delegate", "spu.manual", "binding.sink.check", "spu.read.check",
                  "session.write", "engine.boot.attempt", "quit.terminal"):
        t = model(True)
        t["updater"].insert(-2, event)
        expect("single contact " + event, example(traces=t), "violation")
        expect("late contact " + event, example(late=[event]), "violation")
    d = example(late=["spu.manual"])
    d.cleanup.update(cleanupError="EIO")
    expect("violation and incomplete cleanup", d)
    result = assess(d)
    require(result["code"] == 1 and result["measurement"] == "violation"
            and result["contacts"] == {"spu.manual": 1}, "cleanup hid a confirmed violation")
    for event in ("accent.system", "path.realHome.request"):
        t = model(True)
        t["startup"].insert(0, event)
        expect("lookup before admission " + event, example(traces=t))
    t = model(True)
    system = t["system"]
    system.remove("delegate.chrome.done")
    system.insert(system.index("un.current"), "delegate.chrome.done")
    expect("delegate task before registration", example(traces=t))
    t = model(True)
    system = t["system"]
    add = system.index("un.add")
    system[add], system[add+2] = system[add+2], system[add]
    expect("independent notification tasks", example(traces=t), "passed")
    return checks


def test_product():
    import os
    from tempfile import TemporaryDirectory

    from prepare_host import BUNDLE, MACH, PLUGIN, READ, SANDBOX, SERVICES, TEST_ID, WRITE, Probe, snapshot
    from verify_product import (DISPATCH, HARDENING, HOST, TRIPLE, check_flags, check_images, check_info, check_plan,
                                check_rights, signing_action, verify, Seal)

    checks = []

    def reject(name, action, *args):
        try:
            action(*args)
        except Incomplete:
            checks.append(name)
        else:
            raise RuntimeError("accepted invalid " + name)

    p = Probe(Path("/private/tmp/Shatl-S00-1.synthetic"), "local.shatls00.probe" + "a" * 32)
    info = dict(p.info, CFBundleExecutable="Shatl", CFBundleIdentifier=p.identifier, CFBundlePackageType="APPL",
                CFBundleShortVersionString="1.0.7", CFBundleVersion="7", DTXcodeBuild="27A266a")
    target = dict(TestHostBundleIdentifier=p.identifier, BlueprintName="ShatlTests",
                  BundleIdentifiersForCrashReportEmphasis=[p.identifier, TEST_ID],
                  IsAppHostedTestBundle=True, ProductModuleName="ShatlTests",
                  InProcessParallelizationEnabled=False, CommandLineArguments=[],
                  DependentProductPaths=[HOST, HOST + "/" + PLUGIN], TestHostPath=HOST,
                  TestBundlePath="__TESTHOST__/" + PLUGIN, EnvironmentVariables=p.environment,
                  OnlyTestIdentifiers=[m.split("/", 1)[1] for m in METHODS])
    plan = dict(ShatlTests=target, __xctestrun_metadata__={})
    check_info(info, p)
    check_plan(plan, p)
    check_rights(p.rights, p)
    require(signing_action(p.rights, p) == "unchanged", "already narrow signature")
    injected = {**p.rights, READ: ["/"], MACH: SERVICES * 2 + ["com.apple.coresymbolicationd"]}
    require(signing_action(injected, p) == "restrict", "known Xcode signature")
    reject("pre-signing rights", check_rights, injected, p)
    for key, value in [
        (READ, ["/"]), (WRITE, [str(p.profile) + "/", "/"]), (MACH, SERVICES + ["unexpected"]),
        (SANDBOX, False), (SANDBOX, 1), ("com.apple.security.network.client", True),
        ("com.apple.security.network.server", True), ("com.apple.security.get-task-allow", True),
        ("com.apple.security.files.user-selected.read-write", True),
        ("com.apple.security.files.downloads.read-only", True),
        ("com.apple.security.application-groups", ["synthetic"]), ("unknown", False),
    ]:
        reject(key, check_rights, {**p.rights, key: value}, p)
        if key != READ:
            reject("unrecognized signature " + key, signing_action, {**injected, key: value}, p)
    for key, value in [
        ("CFBundleIdentifier", "mamontov.design.shatl"), ("CFBundleDocumentTypes", []),
        ("CFBundleURLTypes", []), ("SUFeedURL", "invalid"), ("UTImportedTypeDeclarations", []),
        ("S00Role", "live"), ("S00Profile", str(p.root)), ("S00Suite", "other"), ("S00Run", ""),
    ]:
        reject(key, check_info, {**info, key: value}, p)
    for key, value in [
        ("TestHostPath", "__TESTROOT__/Release/Shatl.app"), ("ProductModuleName", "ShatlUITests"),
        ("InProcessParallelizationEnabled", True), ("TestBundlePath", "__TESTROOT__/Other.xctest"),
        ("OnlyTestIdentifiers", target["OnlyTestIdentifiers"][:-1]), ("SkipTestIdentifiers", ["other"]),
        ("IsAppHostedTestBundle", False), ("CommandLineArguments", ["-unexpected"]),
    ]:
        reject(key, check_plan, {**plan, "ShatlTests": {**target, key: value}}, p)
    for key, value in [("SHATL_TEST_STORAGE_ROOT", ""), ("SHATL_TEST_STORAGE_ROOT", str(p.root)),
                       ("SHATL_TEST_USER_DEFAULTS_SUITE", "mamontov.design.shatl"),
                       ("SHATL_PERFORMANCE_BENCH", "1"), ("S00_RUN_ID", "")]:
        env = {**p.environment, key: value}
        reject(key, check_plan, {**plan, "ShatlTests": dict(target, EnvironmentVariables=env)}, p)
    for swift in (False, True):
        args = ["-target", TRIPLE] + (["-Onone", "-DDEBUG", "-Xcc", HARDENING, "-Xcc", "-DDEBUG=1"]
                                      if swift else [HARDENING, "-O0", "-DDEBUG=1", DISPATCH])
        check_flags(args, swift)
        reject("lost DEBUG", check_flags, [v for v in args if v != ("-DDEBUG" if swift else "-DDEBUG=1")], swift)
        reject("unapproved define", check_flags, args + ["-DOTHER_ROLE"], swift)
        reject("overridden DEBUG", check_flags, args + ["-UDEBUG"], swift)
        reject("conflicting optimization", check_flags, args + ["-O"], swift)
    reject("lost importer DEBUG", check_flags,
           ["-target", TRIPLE, "-Onone", "-DDEBUG", "-Xcc", HARDENING], True)

    with TemporaryDirectory(dir="/private/tmp", prefix="Shatl-S00-1.") as folder:
        sample = Probe(Path(folder), p.identifier)
        sample.products.mkdir(parents=True)
        file = sample.products / "sample"
        file.write_text("before")
        original = snapshot(sample.products)
        file.write_text("after!")
        reject("changed after seal", verify, sample, None, Seal(original, {}, b""), "run")
        other = file.with_name("other")
        other.symlink_to(file)
        reject("symbolic link", snapshot, sample.products)
        other.unlink()
        os.link(file, other)
        reject("hard link", snapshot, sample.products)
    paths = {k: (1, i, 0o100700 if "/MacOS/" in k else 0o100600)
             for i, k in enumerate(BASE["productPaths"])}
    check_images(paths, True)
    reject("extra library", check_images, {**paths, "Debug/other.dylib": (1, 0, 0o600)}, True)
    paths.pop(BUNDLE + "/Contents/MacOS/__preview.dylib")
    reject("lost image", check_images, paths, True)
    return checks


def test_candidate_inputs(guard):
    """No subprocesses. Corrupt independently pinned inputs and control receipts."""
    import os
    import struct
    import tempfile
    from candidate import (BUILD_STEPS, BUILD_PROOFS, SOURCES, GUIDE, WRAPPER, SPARKLE, SPARKLE_ZIP,
                           TEST_SOURCE, native_command, seal_evidence, check_source, check_status,
                           compare_build, digest, read_at, validate_overlay, validate_receipt)
    from prepare_host import Probe
    from verify_product import (IMAGES, build_args, load_commands, normalized_stubs, object_header,
                                relocation_name, require_linked)
    checks = []

    def reject(name, func, *args):
        try:
            func(*args)
        except (Incomplete, OSError):
            checks.append(name)
        else:
            raise RuntimeError("accepted invalid " + name)

    name = "Shatl-S00-2.aaaaaaaa"
    probe = Probe(Path("/private/tmp") / name, "local.shatls00.probe" + "a"*32, True)
    diagnostics = {"Scripts/Diagnostics/HostedXCTest/candidate.py"}
    status = b"".join(b" M " + x.encode() + b"\0" for x in (*SOURCES, GUIDE, WRAPPER))
    status += b"?? Scripts/Diagnostics/HostedXCTest/candidate.py\0"
    check_status(status, diagnostics)
    for change in (status+b"?? extra\0", status[1:], b"", status.replace(b" M ", b"M  ")):
        reject("status", check_status, change, diagnostics)
    old = {k: (1, i, 0o100600, sha(k.encode())) for i, k in enumerate(SOURCES)}
    new = {k: (*v[:3], sha((k+"new").encode())) for k, v in old.items()}
    allowed = {k: dict(before=old[k][-1], after=new[k][-1]) for k in SOURCES}
    validate_overlay(old, new, allowed)
    reject("archive without overlay", validate_overlay, old, old, allowed)
    reject("foreign file", validate_overlay, old, dict(new, other=old[SOURCES[0]]), allowed)
    for k in SOURCES:
        for wrong in (old[k], (*new[k][:3], sha(b"wrong")), (1, 100, *new[k][2:])):
            reject("overlay " + k, validate_overlay, old, {**new, k: wrong}, allowed)
        reject("input " + k, check_source, k, new[k][-1], k.encode(), 0o100644)
    with tempfile.TemporaryDirectory(dir="/private/tmp", prefix="Shatl-S00-2.") as folder:
        base = Path(folder)
        (base / "real").mkdir()
        file = base / "real/source"
        file.write_bytes(b"original")
        (base / "other").symlink_to(base / "real")
        reject("component symlink", read_at, base, "other/source")
        reject("parent reference", read_at, base, "real/../real/source")
        os.link(file, base / "hard")
        reject("hardlink", read_at, base, "real/source")
        (base / "hard").unlink()
        file.chmod(0o600)
        recorded = {}
        seal_evidence(base, recorded, {"real/source"})
        file.write_bytes(b"changed after seal")
        reject("changed sealed proof", seal_evidence, base, recorded, {"real/source"})
        file.unlink()
        file.write_bytes(b"original")
        file.chmod(0o600)
        reject("replaced sealed proof", seal_evidence, base, recorded, {"real/source"})
        if guard:
            test = Probe(base, probe.identifier, True)
            root = test.derived / "Native/source"
            objects = test.derived / "Native/objects"
            inputs = sorted(str(root / rel) for rel in (*SOURCES, *(f"Input{i}.swift" for i in range(242))))
            for item in inputs:
                path = Path(item)
                path.parent.mkdir(parents=True, exist_ok=True)
                path.touch()
            for label in ("typecheck", "compile"):
                native_args = native_command(test, label, inputs)
                guard(test, "build", native_args, label, None, objects)
                for flags in (["-emit-library"], ["-Xfrontend", "-emit-executable"], ["-j2"],
                              ["-Xlinker", "Other"], ["-DOTHER"], ["-F", "/tmp"]):
                    reject("extra native flags", guard, test, "build", native_args + flags, label, None, objects)
                reject("other destination", guard, test, "build", native_args, label, None, base)
                reject("incomplete Swift", guard, test, "build", native_args[:-1], label, None, objects)
                reject("native during prepare", guard, test, "prepare", native_args, label, None, objects)
                reject("different role", native_command, test, "run", inputs)
                reject("substituted input", native_command, test, label, ["/tmp/file.swift"] + inputs[1:])
    native = dict(revision=SPARKLE, archive=SPARKLE_ZIP, swift=249, objects=249, typecheck=0, compile=0, linked=False)
    proof = dict(kit="A", settings="S", inputs="I", objects=dict.fromkeys((*SOURCES, TEST_SOURCE), "C"),
                 images=dict.fromkeys(IMAGES, "M"), effective="E", plan="P", overlay="raw", normalized="N",
                 native=native)
    control = dict(status="build-verified", mode="build", completed=True, code=0, name=name, kit="A",
                   bundle=probe.identifier, native=dict(native, products=sha(b"objects")), overlay="raw", normalized="N",
                   steps=list(BUILD_STEPS), permits=[], pids=[], proof=proof, proofSHA256=digest(proof),
                   evidence=dict.fromkeys(BUILD_PROOFS, sha(b"")),
                   cleanup=dict(active=[], discarded=["DerivedData","source"], permitAbsent=True, released=True,
                                unchangedProfile=True))
    validate_receipt(control, name, "A")
    for key, value in (("status", "passed"), ("mode", "run"), ("name", "replaced"), ("kit", "old"),
                       ("code", False), ("steps", ["version"]), ("proofSHA256", "not the actual proof"),
                       ("bundle", "real"), ("normalized", "other"), ("overlay", "other"),
                       ("native", dict(native, linked=True)), ("native", dict(native, typecheck=1)),
                       ("pids", [12]), ("permits", ["discovery"]), ("cleanup", {}), ("evidence", {})):
        reject("build-only " + key, validate_receipt, {**control, key: value}, name, "A")
    for key in proof:
        reject("changed " + key, compare_build, proof, {**proof, key: "replaced"})
    if guard:
        build = ["/usr/bin/xcodebuild", "build-for-testing", *build_args(probe),
                 "-resultBundlePath", str(probe.root / "Build.xcresult")]
        guard(probe, "build", build, "build", None, None)
        reject("offline build", guard, probe, "prepare", build, "build", None, None)
        for mode in ("prepare", "build", "run"):
            for discovery in (True, False):
                argv = ["/usr/bin/xcodebuild", *test_args(probe.root, discovery)]
                label = "discovery" if discovery else "run"
                if mode != "run":
                    reject("no entry " + mode, guard, probe, mode, argv, label, "", None)
                reject("missing ticket", guard, probe, mode, argv, label, None, None)
                reject("concealed execution", guard, probe, mode, argv, "build", None, None)
                reject("unapproved selector", guard, probe, mode, argv + ["-only-testing:Other"], label, "", None)
                reject("run executable", guard, probe, mode, [str(probe.app)], None, None, None)
    obj = struct.pack("<8I", 0xfeedfacf, 0x100000c, 0, 1, 0, 0, 0, 0)
    object_header(obj)
    head = struct.pack("<8I", 0xfeedfacf, 0x100000c, 0, 2, 2, 48, 0, 0)
    main = struct.pack("<IIQQ", 0x80000028, 24, 8192, 0)
    unique = struct.pack("<II", 0x1b, 24) + b"X"*16
    raw = head + main + unique
    require(load_commands(raw) == load_commands(raw[:-16]+b"Y"*16) and
            load_commands(raw) != load_commands(raw[:41]+b"\1"+raw[42:]) and
            load_commands(raw) != load_commands(head + unique + main), "masked loader change")
    reject("duplicate UUID", load_commands, head + unique + unique)
    reject("absent UUID", load_commands, head + main + main)
    bound = {b"abc": b"ID", b"xyz": b"ID"}
    norm = relocation_name(b"l_.str.3.abc", bound)
    require(norm == relocation_name(b"l_.str.3.xyz", bound), "different IDs in equivalent relocation")
    for other in (b"l_.str.3.bad", b"l_.str.4.abc", b"l_.str.4.abc.", b"other.abc", b"abc"):
        require(norm != relocation_name(other, bound), "masked foreign relocation")
        checks.append("foreign relocation")
    reject("executable as object", object_header, obj[:12]+b"\2"+obj[13:])
    for side in (0,1):
        pair = [b"source-id\0"] * 2
        pair[side] = b"old-id\0"
        reject("old input marker", require_linked, "source-id", *pair)
    # Two equivalent GOT targets, then a different pointer or a different symbol.
    blob = bytearray(256)
    struct.pack_into("<4I", blob, 8, 128, 2, 192, 40)
    struct.pack_into("<2I", blob, 96, 160, 2)
    struct.pack_into("<2I", blob, 160, 0, 1)
    blob[192:206] = b"_objc_msgSend\0"
    stub = lambda slot: struct.pack("<III", 0x90000010, 0xf9400210+(slot<<10), 0xd61f0200)
    normalize = lambda: normalized_stubs(bytes(blob), {"__DATA_CONST/__got": (8,16,224,0,0,0,0,0)},
                                         {2: 0, 11: 40}, (0,), stub(2))
    require(normalize() == stub(1), "equivalent GOT targets differ")
    for index in (232, 148, 144):
        blob[index] = 1
        require(normalize() == stub(2), "masked different GOT entry")
        blob[index] = 0
        checks.append("different GOT target")
    return checks


def candidate_model():
    """A separate, synthetic XCTest transcript. Never learn it from a run."""
    t = {}
    t["startup"] = """base.entry.entitlements.checked base.entry.profile.checked
        base.entry.mode.unitTestHost base.entry.xctestKey.empty base.entry.xctestImage.true
        base.entry.suite.available base.lock.bypass host.delegate.attached
        base.desktop.init.unitTestHost host.services.inert.false base.desktop.preview.selected
        base.path.realHome.request base.path.preview.temp host.preview.store host.preview.cache
        host.session.init host.store.init.loaded.true host.telemetry.consider host.telemetry.checkMonitor
        host.store.ready host.store.attached base.accent.standard base.accent.app base.accent.system
        base.accent.graphite host.controller.init.inert host.controller.attached
        host.controller.ready.false.0 base.main.gate.empty host.delegate.finish.begin
        host.delegate.noticePassed.true host.delegate.chrome.done""".split()
    t["observation"] = ["base.observation.firstMethod", "base.observation.end", "base.detector.probes.25"]
    for block, tags in (
        ("storage", ["base"]*7 + ["lock"]*3 + ["session"]*7 + ["base"] + ["session"]*5 + ["base"]*3),
        ("engine", ["base"]*2 + ["engine"]*14 + ["base"]),
        ("telemetry", ["base"]*2 + ["stats"]*11 + ["base"] + ["stats"]*4 + ["base"]),
    ):
        require(len(tags) == len(TRACE[block]), "candidate fixture " + block)
        t[block] = [tag + "." + v for tag, v in zip(tags, TRACE[block])]
    # The supplied NSObject still produces the original reads, subscriptions and start.
    old = TRACE["updater"]
    live = old[3:old.index("spu.start")+1]
    t["updater"] = ["base.control.begin", "base.begin.updater", "live.controller.init.active"]
    t["updater"] += ["live." + v for v in live]
    t["updater"] += """
        live.controller.ready.true.4 live.binding.sink.check live.binding.sink.automatic
        live.binding.sink.downloads live.binding.sink.permits base.routes.live.begin
        live.route.check live.route.check live.spu.fixture.permits.false live.spu.read.permits
        live.spu.read.permits live.binding.sink.permits live.route.downloads live.spu.read.permits
        live.route.automatic live.spu.read.automatic live.spu.write.automatic.true
        live.spu.read.automatic live.spu.read.automatic live.route.automatic live.spu.read.automatic
        live.binding.sink.automatic live.route.automatic live.spu.read.automatic
        live.spu.fixture.permits.true live.spu.read.permits live.spu.read.permits live.binding.sink.permits
        live.spu.fixture.check.true live.spu.read.check live.spu.read.check live.binding.sink.check
        base.manual.about live.route.check live.spu.manual base.manual.recovery live.route.check live.spu.manual
        live.route.downloads live.spu.read.permits live.spu.read.downloads live.spu.write.downloads.true
        live.spu.read.downloads live.spu.read.downloads live.route.downloads live.spu.read.permits
        live.spu.read.downloads live.binding.sink.downloads live.route.downloads live.spu.read.permits
        live.spu.read.downloads live.route.automatic live.spu.read.automatic live.spu.write.automatic.false
        live.spu.read.automatic live.spu.read.automatic live.binding.sink.automatic
        live.route.downloads live.spu.read.permits live.spu.read.downloads live.spu.write.downloads.false
        live.spu.read.downloads live.spu.read.downloads live.binding.sink.downloads
        live.spu.fixture.check.false live.spu.read.check live.spu.read.check live.binding.sink.check
        live.route.check live.route.check base.routes.live.end base.live.released live.spu.fixture.check.true
        base.routes.host.begin host.route.check host.route.check host.route.downloads base.routes.host.repeat
        host.route.check host.route.check host.route.automatic host.route.downloads host.route.automatic
        host.route.downloads base.routes.host.end base.end.updater""".split()
    t["system"] = """
        base.control.begin base.begin.system system.delegate.finish.begin system.delegate.noticePassed.true
        system.receiver.live system.un.current system.un.delegate system.delegate.chrome.done
        system.un.current system.un.authorization.begin system.un.authorization.false
        system.un.current system.un.authorization.begin system.un.authorization.true
        system.delivery.notify system.un.current system.un.add system.delivery.notify.done
        system.delivery.badge system.un.current system.un.badge.0 system.delivery.badge.done
        base.exit.immediate system.delivery.exit system.un.current system.un.addExit system.exit.response
        system.exit.resume system.exit.timer base.exit.delayed system.delivery.exit system.un.current
        system.un.addExit system.exit.timer system.exit.resume system.exit.response base.exit.drained
        inert.delivery.notify inert.delivery.badge inert.delivery.exit base.inert.delivery.end
        system.reopen.clear system.reopen.clear system.reopen.activate system.reopen.front
        system.power.factory system.power.acquire system.power.release system.quit.request system.quit.request
        system.quit.dispatch system.quit.request system.quit.request system.quit.dispatch system.quit.terminal
        base.receiver.released base.end.system""".split()
    t["views"] = """
        base.control.begin base.begin.views views.preview.control views.preview.cache views.session.init
        views.store.init.loaded.true views.telemetry.consider views.telemetry.checkMonitor views.store.ready
        base.view.accent base.accent.app base.accent.system base.accent.graphite
        host.about.bound base.view.about.measured host.about.bound base.view.about.measured
        host.recovery.bound base.view.recovery.measured base.end.views views.telemetry.deinit""".split()
    t["window"] = """
        base.control.begin base.begin.window onboarding.preview.control onboarding.preview.cache
        onboarding.session.init onboarding.store.init.loaded.true onboarding.telemetry.consider
        onboarding.telemetry.checkMonitor onboarding.store.ready base.window.first onboarding.bootstrap.attempt
        onboarding.window.handler onboarding.window.task.begin onboarding.un.current
        onboarding.un.authorization.begin onboarding.window.handler onboarding.un.authorization.false
        onboarding.window.task.done onboarding.window.handler base.window.completed
        onboarding.bootstrap.attempt onboarding.window.handler base.window.reopened
        onboarding.bootstrap.attempt reopen.window.handler reopen.window.task.begin reopen.un.current
        reopen.un.authorization.begin reopen.un.authorization.false reopen.window.task.done
        onboarding.bootstrap.attempt reopen.window.handler onboarding.telemetry.deinit
        base.window.negative direct.preview.control direct.preview.cache direct.session.init
        direct.store.init.loaded.true direct.telemetry.consider direct.telemetry.checkMonitor
        direct.store.ready base.window.first direct.bootstrap.attempt direct.window.handler
        direct.window.handler direct.window.handler base.window.completed direct.bootstrap.attempt
        direct.window.handler base.window.reopened direct.bootstrap.attempt directReopen.window.handler
        direct.bootstrap.attempt directReopen.window.handler direct.telemetry.deinit
        base.window.drained base.end.window""".split()
    return t


def test_candidate_results():
    checks = []
    source = candidate_model()

    def sample(traces, late=()):
        data = example(traces=traces, late=late)
        data.candidate = True
        data.projection = projection(data)
        return data

    def expect(data, name, status="incomplete"):
        result = assess(data)
        require(result["status"] == status and (result["code"] == 0) == (status == "passed"),
                f"candidate case {name}: expected {status}, got {result}")
        checks.append(name)

    complete = sample(source)
    expect(complete, "two tagged launches and all controls", "passed")
    # Even a green tree with identical methods and counts must be from
    # this entry. Mutate inside and outside the printed rounding interval.
    other = deepcopy(complete)
    case = other.tree["testNodes"][0]["children"][0]["children"][0]["children"][0]
    case["durationInSeconds"] = 0.002
    other.log = other.log.replace("(0.001 seconds)", "(0.002 seconds)", 1)
    other.projection = projection(other)
    expect(other, "independent consistent durations", "passed")
    for first, second in ((complete, other), (other, complete)):
        swapped = deepcopy(first)
        swapped.tree = second.tree
        expect(swapped, "foreign successful projection")
        swapped.projection = projection(swapped)
        expect(swapped, "foreign duration despite updated projection")
    for delta in (0.0011, None, True, -1):
        data = deepcopy(complete)
        node = data.tree["testNodes"][0]["children"][0]["children"][0]["children"][0]
        node["durationInSeconds"] = delta
        expect(data, "changed duration")
        if delta != 0.0011:
            data.projection = projection(data)
            expect(data, "invalid duration")
    for key in complete.projection:
        data = deepcopy(complete)
        data.projection[key] = None
        expect(data, "missing projection " + key)

    # SwiftUI can evaluate the same hidden view body repeatedly. This does
    # not excuse a missing measurement, a second startup, or another owner.
    repeated = deepcopy(source)
    repeated["views"].insert(repeated["views"].index("host.about.bound"), "host.about.bound")
    expect(sample(repeated), "second evaluation of an observed view", "passed")
    for known in (example(False), example()):
        known.candidate = True
        expect(known, "old revision as candidate")
    expect(example(traces=source), "candidate as historical profile")
    for phase, events in source.items():
        for i, event in enumerate(events):
            missing = dict(source, **{phase: events[:i] + events[i+1:]})
            expect(sample(missing), f"missing {phase}.{i}.{event}")
            owner, name = event.split(".", 1)
            if owner not in {"base", "host"}:
                wrong = dict(source, **{phase: events[:i] + ["host." + name] + events[i+1:]})
                expect(sample(wrong), f"host replacing {phase}.{i}.{event}")
    for event in ("spu.construct.false", "spu.start", "spu.read.automatic", "binding.subscribed.permits",
                  "binding.sink.downloads", "spu.manual", "spu.write.automatic.true", "spu.write.downloads.false",
                  "un.current", "un.delegate", "un.authorization.begin", "un.add", "un.addExit", "un.badge.0",
                  "window.task.begin", "receiver.live", "runtime.live", "lock.attempt", "session.load",
                  "session.write", "bootstrap.attempt", "engine.construct", "engine.boot.attempt", "telemetry.send",
                  "quit.terminal", "power.acquire", "reject.unknown"):
        item = "host." + event
        for phase in ("startup", "updater", "system", "window"):
            altered = deepcopy(source)
            altered[phase].insert(5, item)
            expect(sample(altered), "extra " + phase + item, "incomplete" if phase == "startup" else "violation")
        expect(sample(source, [item]), "late " + item, "violation")
    for item in ("live.spu.start", "onboarding.un.current", "unknown.un.current", "un.current",
                 "system.exit.response", "direct.bootstrap.attempt", "base.un.current"):
        expect(sample(source, [item]), "out of control interval " + item,
               "violation" if item in ("direct.bootstrap.attempt", "base.un.current") else "incomplete")
    for phase in PHASES:
        altered = deepcopy(source)
        altered[phase] = []
        expect(sample(altered), "disabled " + phase)
    for phase, item in (
        ("updater", "live.spu.start"), ("updater", "live.spu.write.automatic.true"),
        ("updater", "live.spu.write.downloads.false"), ("updater", "host.route.check"),
        ("system", "system.exit.resume"), ("system", "system.quit.terminal"),
        ("window", "onboarding.un.current"), ("window", "direct.window.handler"),
        ("views", "base.view.about.measured"), ("startup", "host.controller.attached"),
    ):
        altered = deepcopy(source)
        altered[phase].insert(altered[phase].index(item), item)
        expect(sample(altered), "duplicate " + item)
    for key, bad in (("released", False), ("active", [102]), ("pidsExited", [101]), ("permitAbsent", False),
                     ("discarded", ["source"]), ("lockReacquiredAndReleased", []), ("fixturesVerified", False)):
        data = deepcopy(complete)
        data.cleanup[key] = bad
        expect(data, "incomplete cleanup " + key)
    for key in ("passedTests", "expectedFailures", "failedTests", "skippedTests"):
        data = deepcopy(complete)
        data.summary[key] += 1
        expect(data, "summary contradicted " + key)
    return checks


def run(guard=None):
    product, results = test_product(), test_results()
    extra = test_candidate_inputs(guard)
    traces = test_candidate_results()
    return {"product": len(product), "results": len(results), "candidateInputs": len(extra),
            "candidateResults": len(traces), "total": len(product) + len(results) + len(extra) + len(traces)}
