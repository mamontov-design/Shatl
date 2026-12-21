# SPDX-FileCopyrightText: 2026 Mamontov Design
# SPDX-License-Identifier: GPL-3.0-only
"""Pure checks for the hosted profile. Nothing in this module runs Xcode."""
from __future__ import annotations

from collections import Counter
from dataclasses import dataclass
import hashlib
import json
from pathlib import Path
import re
import shlex


class Incomplete(Exception):
    """A required precondition or piece of evidence is missing or ambiguous."""


def require(ok, reason):
    if not ok:
        raise Incomplete(reason)


def sha(data):
    return hashlib.sha256(data).hexdigest()


def decode(raw):
    def unique(pairs):
        result = dict(pairs)
        require(len(pairs) == len(result), "duplicate JSON key")
        return result

    def invalid(value):
        raise Incomplete("non-finite number in JSON")

    try:
        return json.loads(raw, object_pairs_hook=unique, parse_constant=invalid)
    except (ValueError, UnicodeError) as error:
        raise Incomplete("invalid JSON") from error


def same(actual, expected):
    # True == 1 in Python. Reject that substitution in counts, switches and plans.
    return json.dumps(actual, sort_keys=True) == json.dumps(expected, sort_keys=True)


BASE = decode(Path(__file__).with_name("baseline.json").read_bytes())
METHODS = BASE["methods"]
TRACE = BASE["trace"]
XCODE = "/Applications/Xcode.app/Contents/Developer"
XCODEBUILD = XCODE + "/usr/bin/xcodebuild"
URL = "test://com.apple.xcode/Shatl/"
CONFIG = {"configurationId": "1", "configurationName": "Test Scheme Action"}
PHASES = ("observation", "storage", "updater", "system", "telemetry", "engine", "views", "window")
DETECTOR = "detector.probes.23"


def names_digest(events):
    return sha(("\n".join(events) + "\n").encode())


def check_reference():
    require(sha(json.dumps(BASE, sort_keys=True).encode()) ==
            "66537b682af991fc205b5e961fa1f1a226af20b4f44ba7ad7008af1cb675a53a",
            "changed G/H reference, boundaries or failure counts")
    require(len(set(METHODS)) == len(METHODS) == 12 and names_digest(METHODS) ==
            "fe9bb52a3c8ee101324aa67c886b5a26faceae7c19a6ead90f4b3bafb0c4343c", "G/H inventory")
    stream = TRACE["startup"] * 2 + [v for name in PHASES for v in TRACE[name]]
    require(names_digest(stream) == BASE["sequenceSHA256"] ==
            "b55d4f9227c16bdc280722a77305cdb778a19a0bbecc5b1582a72caa5cc7aa77", "G/H events")


def inventory(methods, label):
    require(sorted(methods) == METHODS, label + ": unexpected, missing or repeated test")


def test_args(root, discovery):
    args = ["test-without-building", "-xctestrun",
            str(root / "DerivedData/Build/Products/S00.xctestrun"),
            "-destination", "platform=macOS,arch=arm64", "-parallel-testing-enabled", "NO"]
    args += ["-only-testing:" + method for method in METHODS]
    args += ["-resultBundlePath", str(root / ("Discovery.xcresult" if discovery else "Tests.xcresult"))]
    if discovery:
        args += ["-enumerate-tests", "-test-enumeration-style", "flat", "-test-enumeration-format",
                 "json", "-test-enumeration-output-path", str(root / "discovery.json")]
    return args


def check_command(log, root, discovery):
    lines = log.splitlines()
    require(len(lines) > 2 and lines[0] == "Command line invocation:" and
            lines.count(lines[0]) == 1 and shlex.split(lines[1]) == [XCODEBUILD] + test_args(root, discovery),
            "wrong command, filters, plan path or parallelism")
    require(not re.search(r"^(?:S00(?! \d+\t)|.*(?:S00 rejected|Fatal error|[Rr]estarting after|"
                          r"[Uu]nexpected exit|[Cc]rashed|[Tt]est runner exited))", log, re.M),
            "host error or restart")
    endings = [i for i, line in enumerate(lines) if "** TEST EXECUTE " in line]
    require(lines.count("Testing started") <= (0 if discovery else 1) and
            len(endings) == 1 and lines[endings[0]] in ("** TEST EXECUTE SUCCEEDED **",
            "** TEST EXECUTE FAILED **") and all(v in ("", "Testing started") for v in lines[endings[0]+1:]),
            "missing or premature Xcode completion")
    bundle = root / ("Discovery.xcresult" if discovery else "Tests.xcresult")
    for header in ("Writing result bundle at path:", "Test session results, code coverage, and logs:"):
        require(lines.count(header) == 1 and lines.index(header) + 1 < len(lines) and
                lines[lines.index(header)+1].strip() in {str(bundle), str(bundle).removeprefix("/private")},
                "missing or foreign result path")


def read_events(text, log):
    require(text and text.endswith("\n"), "missing or partial event stream")
    lines = text.splitlines()
    require(lines == [v[4:] for v in log.splitlines() if v.startswith("S00 ")], "log / TSV difference")
    events = []
    pid = None
    start = last = 0
    for number, line in enumerate(lines, 1):
        require(re.fullmatch(r"[1-9]\d*\t[1-9]\d*\t[1-9]\d*\t[A-Za-z0-9.]+", line), "invalid event")
        process, seq, nanos, event = line.split("\t")
        if pid is None:
            pid, start = int(process), int(nanos)
        require(pid == int(process) and pid > 1, "host restart")
        require(int(seq) == number and int(nanos) > last, "lost or reordered event")
        last = int(nanos)
        events.append(event)
    require(all(int(v) == pid for v in re.findall(r"\bShatl\[(\d+):", log)), "extra host in the Xcode log")
    return pid, start, last, events


# Shatl's successful launch path must still be observed without a backend.
# These milestones do not include effects that the defect currently produces.
START = """entry.entitlements.checked entry.profile.checked entry.mode.unitTestHost
entry.xctestKey.empty entry.xctestImage.true entry.suite.available lock.bypass
desktop.init.unitTestHost desktop.preview.selected path.preview.temp preview.store
preview.cache session.init store.init.loaded.true telemetry.consider telemetry.checkMonitor
store.ready controller.init.false controller.ready.false main.gate.empty
delegate.finish.begin delegate.noticePassed.true delegate.chrome.done""".split()
HOST = """routes.host.begin route.check route.check route.downloads routes.host.enabledPhase
route.check route.check route.automatic route.downloads route.automatic route.downloads
routes.host.end end.updater""".split()
# The experiment redirects these lookups before access. A future host may remove them.
REDIRECTED = {"path.realHome.request", "accent.standard", "accent.app", "accent.system", "accent.graphite"}
EFFECTS = ("spu.", "binding.", "un.", "engine.", "power.", "quit.", "bootstrap.", "prefs.",
           "lock.attempt", "store.has", "main.content", "receipt.", "session.load", "session.write",
           "telemetry.sender", "telemetry.send", "telemetry.task", "telemetry.arm", "telemetry.monitor",
           "telemetry.read", "telemetry.write", "telemetry.payload", "runtime.", "reject.")


def branch(events, expected, label):
    effects = [v for v in events if v.startswith(EFFECTS)]
    path = [v for v in events if not v.startswith(EFFECTS)]
    if label == "startup":
        # The redirected sources may disappear in a fix. Their original access
        # windows are still strict, in particular nothing may precede admission.
        expected = [v for v in TRACE["startup"] if v in expected or (v in REDIRECTED and v in path)]
    elif label == "host":
        # A SwiftUI invalidation may reevaluate the empty scene during a command.
        require(path[:1] == ["routes.host.begin"] and path[-2:] == ["routes.host.end", "end.updater"],
                "effect outside the host commands")
        path = [v for v in path if v != "main.gate.empty"]
    require(path == expected, label + ": required branch not reached")
    return effects


@dataclass
class Discovery:
    pid: int
    last: int
    events: list
    text: str


def check_discovery(root, code, catalog, log, text, *, candidate=False):
    check_command(log, root, True)
    require(same(code, 0) and log.count("** TEST EXECUTE SUCCEEDED **") == 1 and
            not re.search(r"(?:^|\s)error:|Test (?:Case|Suite) |Executed \d+ tests?|Failing tests:", log, re.I | re.M),
            "enumeration did not finish normally")
    require(same(catalog, {"errors": [], "values": [{
        "disabledTests": [], "testPlan": "Shatl",
        "enabledTests": [{"identifier": m + "()"} for m in METHODS]
    }]}), "discovery error, disabled test, wrong plan or inventory")
    pid, _, last, events = read_events(text, log)
    if candidate:
        candidate_startup(events)
        return Discovery(pid, last, events, text)
    contacts = branch(events, START, "startup")
    # Only the fully known G/H defect is safe to continue observing. Anything
    # else unexpected must stop here even if the JSON lists all 12 selectors.
    require(not contacts or events == TRACE["startup"], "unexpected effect during discovery")
    return Discovery(pid, last, events, text)


CASE = re.compile(r"Test Case '-\[(\w+)\.(\w+) (\w+)\]' (started|passed|failed)(?: \([\d.]+ seconds\))?\.")
ERROR = re.compile(r"(.+):(\d+): error: -\[(\w+)\.(\w+) (\w+)\] : (.+)")
FAILURE = re.compile(r'XCTAssertEqual failed: \("([1-9]\d*)"\) is not equal to \("0"\) - M35\.([A-Za-z.]+)')
SUITE = re.compile(r"Test Suite '([^']+)' (started|passed|failed) at .+")
TOTAL = re.compile(r"Executed (\d+) tests?, with (\d+) failures? \(0 unexpected\)(?: in [\d.]+ \([\d.]+\) seconds)?")


def check_groups(log, results, messages):
    # Match every suite and total, including the two enclosing suites. Even a
    # perfect method list cannot overrule a failing or abandoned suite.
    actual, expected = [], []
    for line in log.splitlines():
        if line.lstrip().startswith("Test Suite "):
            match = SUITE.fullmatch(line)
            require(match, "invalid suite status")
            actual.append(match.groups())
        elif line.lstrip().startswith("Executed "):
            match = TOTAL.fullmatch(line.strip())
            require(match, "malformed total, skip or unexpected failure")
            actual.append(tuple(map(int, match.groups())))
        elif line.lstrip().startswith("Test Case "):
            match = CASE.fullmatch(line)
            require(match, "unexpected test case format")
            actual.append(("/".join(match.groups()[:3]), match[4]))

    def end(name, members):
        failures = sum(len(messages[m]) for m in members)
        expected.extend([(name, "failed" if failures else "passed"), (len(members), failures)])

    outer = ["Selected tests", "ShatlTests.xctest"]
    expected.extend((name, "started") for name in outer)
    for name in dict.fromkeys(m.split("/")[1] for m in METHODS):
        members = [m for m in METHODS if m.split("/")[1] == name]
        expected.append((name, "started"))
        for method in members:
            expected.extend([(method, "started"), (method, results[method].lower())])
        end(name, members)
    for name in reversed(outer):
        end(name, METHODS)
    require(actual == expected, "inconsistent suite order, status or assertion totals")
    failures = [m.split("/", 1)[1].replace("/", ".") + "()" for m in METHODS for _ in messages[m]]
    require(log.count("Failing tests:") == int(bool(failures)), "unexpected failure list")
    if failures:
        listing = log.split("Failing tests:\n", 1)[-1].split("\n\n", 1)[0].splitlines()
        require([v.strip() for v in listing] == failures, "failure list mismatch")


def read_log(log):
    active = None
    starts, results, messages, before, between = [], {}, {}, [], []
    blocks = {}
    for line in log.splitlines():
        if line.startswith("Test Case "):
            match = CASE.fullmatch(line)
            require(match, "unknown test status or skipped method")
            method = "/".join(match.groups()[:3])
            if match[4] == "started":
                require(active is None and method not in blocks, "duplicate or overlapping method")
                starts.append(method)
                active = method
                blocks[method] = []
                messages[method] = []
            else:
                require(active == method, "unmatched method completion")
                results[method] = match[4].capitalize()
                active = None
        elif line.startswith("S00 "):
            values = blocks[active] if active else between if starts else before
            values.append(line.split("\t")[-1])
        elif re.search(r"(?:^|\s)error:", line, re.I):
            match = ERROR.fullmatch(line)
            require(match and active == "/".join(match.groups()[2:5]), "unattributed failure")
            messages[active].append((match[1], int(match[2]), match[6]))
    require(active is None and starts == list(results) == METHODS, "method order, start or finish")
    return before, blocks, between, results, messages


def check_results(root, log, code, tree, summary, interval, results, messages):
    """Bind both xcresult projections to this command, each log line and its method."""
    failed = [m for m in METHODS if results[m] == "Failed"]
    verdict = "Failed" if failed else "Passed"
    marker = "** TEST EXECUTE " + ("FAILED" if failed else "SUCCEEDED") + " **"
    require(same(code, 65 if failed else 0) and re.findall(r"^\*\* TEST EXECUTE .*", log, re.M) == [marker],
            "Xcode status disagrees with methods")
    require(interval[0] <= summary["startTime"] <= summary["finishTime"] <= interval[1],
            "xcresult from another run")
    require(len(tree["devices"]) == len(summary["devicesAndConfigurations"]) == 1,
            "multiple devices or configurations")
    device = tree["devices"][0]
    target = summary["devicesAndConfigurations"][0]
    require(target["device"] == device and device["platform"] == "macOS" and
            device["architecture"] == "arm64" and device["osBuildNumber"] == "26B131" and
            tree["testPlanConfigurations"] == [CONFIG] and target["testPlanConfiguration"] == CONFIG,
            "device or configuration mismatch")
    counts = dict(failedTests=len(failed), passedTests=len(METHODS) - len(failed), skippedTests=0,
                  expectedFailures=0)
    for obj in (summary, target):
        require(same({k: obj[k] for k in counts}, counts), "wrong counts, skip or expected failure")
    require(summary["result"] == verdict and same(summary["totalTestCount"], len(METHODS))
            and summary["runtimeWarnings"] == [] and summary["title"] == "Test - Shatl",
            "summary mismatch or runtime warning")
    require(len(tree["testNodes"]) == 1, "multiple plans")
    plan = tree["testNodes"][0]
    require(plan["nodeType"] == "Test Plan" and plan["name"] == "Shatl" and
            plan["result"] == verdict and len(plan["children"]) == 1, "wrong result plan")
    bundle = plan["children"][0]
    require(bundle["nodeType"] == "Unit test bundle" and bundle["name"] == "ShatlTests" and
            bundle["nodeIdentifierURL"] == URL + "ShatlTests" and bundle["result"] == verdict,
            "wrong result bundle")
    observed, first, findings = [], [], {}
    suites = [m.split("/")[1] for m in METHODS]
    require([v["name"] for v in bundle["children"]] == list(dict.fromkeys(suites)), "suite list")
    for suite in bundle["children"]:
        prefix = "ShatlTests/" + suite["name"]
        status = "Failed" if any(m.startswith(prefix + "/") for m in failed) else "Passed"
        require(suite["nodeType"] == "Test Suite" and suite["nodeIdentifierURL"] == URL + prefix
                and suite["result"] == status, "suite mismatch")
        for node in suite["children"]:
            method = "ShatlTests/" + node["nodeIdentifier"].removesuffix("()")
            observed.append(method)
            require(method in METHODS and method.startswith(prefix + "/") and
                    node["nodeIdentifier"] == method.split("/", 1)[1] + "()" and
                    node["nodeType"] == "Test Case" and node["name"] == method.split("/")[-1] + "()"
                    and node["nodeIdentifierURL"] == URL + method and node["result"] == results[method],
                    "unexpected test node, target or status")
            children = node.get("children", [])
            require(len(children) == len(messages[method]) and bool(children) == (method in failed),
                    "missing failure, skip or extra message")
            for child, (path, line, text) in zip(children, messages[method]):
                location = child["sourceLocation"]
                require(child["nodeType"] == "Failure Message" and not child.get("children") and
                        (location["filePath"], location["lineNumber"], child["name"]) == (path, line, text)
                        and path in {str(base / "source/Tests/ShatlLaunchModeTests.swift")
                                     for base in (root, Path(str(root).removeprefix("/private")))},
                        "log / xcresult failure text or origin")
                match = FAILURE.fullmatch(text)
                require(match and match[2] not in findings.get(method, {}), "unrecognized XCTest failure")
                findings.setdefault(method, {})[match[2]] = int(match[1])
            if children:
                first.append((method, children[0]["name"]))
    require(observed == METHODS, "wrong xcresult inventory")
    # Summary records only the first assertion of each failed method.
    require(len(summary["testFailures"]) == len(first), "summary failure list")
    for item, (method, text) in zip(summary["testFailures"], first):
        require(item["targetName"] == "ShatlTests" and item["testIdentifierURL"] == URL + method
                and item["testIdentifierString"] == method.split("/", 1)[1] + "()"
                and item["testName"] == method.split("/")[-1] + "()" and item["failureText"] == text,
                "unrelated summary failure")
    check_groups(log, results, messages)
    return counts, findings


LOCK = "Control/lock/ApplicationSupport/Shatl.lock"
SNAPSHOT = "Control/session/ApplicationSupport/Session/session.json"
STATS = "Control/stats/ApplicationSupport/Telemetry/"
STATE, PAYLOAD = STATS + "usage-telemetry-state.json", STATS + "weekly-launch-payload.json"
SENTINEL = "ApplicationSupport/Session/session.json"
INITIAL = {SENTINEL, "seal", "events.tsv"}


def check_cleanup(cleanup, first, second, events):
    require(first != second and cleanup["observedPIDs"] == cleanup["pidsExited"] == [first, second]
            and cleanup["active"] == []
            and cleanup["lockReacquiredAndReleased"] == [LOCK], "process or lock still active")
    require(set(cleanup["files"]) == INITIAL | {LOCK, SNAPSHOT, STATE, PAYLOAD} and
            cleanup["files"]["events.tsv"] == sha(events.encode()), "missing or unrelated profile evidence")
    require(cleanup["sentinelsIntact"] is True and cleanup["fixturesVerified"] is True and
            cleanup["released"] is True and cleanup["permitAbsent"] is True and
            not cleanup.get("unusedPermitRevoked") and cleanup["cleanupError"] is None
            and cleanup["discarded"] == ["DerivedData", "source"], "cleanup incomplete")


def control(actual, expected, label):
    # Require positive evidence, including every rejection and every end marker.
    # The second delegate's asynchronous chrome task can run on either side of
    # notification delivery. It still has to finish inside its own method.
    if label == "system":
        done = "delegate.chrome.done"
        require(actual.count(done) == 1 and actual[:actual.index(done)].count("un.delegate") == 2
                and actual.index(done) < len(actual) - 1,
                "system delegate did not finish")
        actual = [v for v in actual if v != done]
        expected = [v for v in expected if v != done]
        # Two independent Tasks. Both must complete before the sleep control.
        pos = expected.index("un.add") - 1
        pairs = expected[pos:pos+4]
        if actual[pos:pos+4] == pairs[2:] + pairs[:2]:
            actual[pos:pos+4] = pairs
    require(actual == expected, label + ": missing or unexpected control event")


def check_branches(before, blocks, between):
    contacts = branch(before, START, "startup")
    contacts += branch(blocks[METHODS[0]], ["observation.firstMethod", "observation.end", DETECTOR],
                       "observation")
    for i, name in enumerate(PHASES[1:], 1):
        actual, expected = blocks[METHODS[i]], TRACE[name]
        if name == "updater":
            # The positive model must actually deliver both commands and the
            # property writes. Its effects cannot stand in for the host's.
            boundary = "routes.host.begin"
            require(actual.count(boundary) == 1, "missing host route boundary")
            control(actual[:actual.index(boundary)], expected[:expected.index(boundary)], "live")
            contacts += branch(actual[actual.index(boundary):], HOST, "host")
        else:
            control(actual, expected, name)
    for method in METHODS[len(PHASES):]:
        contacts += branch(blocks[method], [], method)
    contacts += branch(between, [], "between methods")
    return contacts


@dataclass
class Evidence:
    root: Path
    discovery_code: int
    catalog: dict
    discovery_log: str
    discovery_events: str
    code: int
    log: str
    events: str
    tree: dict
    summary: dict
    interval: tuple
    cleanup: dict
    candidate: bool = False
    projection: dict = None


def candidate_timing(log, tree, summary):
    # Fully green xcresults have no sourceLocation. Tie all unrounded
    # times to the actual process log as well as the sealed bundle copies.
    log_times = [m[1] for m in re.finditer(
        r"^Test Case '[^'\n]+' (?:passed|failed) \((\d+\.\d{3}) seconds\)\.$", log, re.M)]
    suites = tree["testNodes"][0]["children"][0]["children"]
    values = [node["durationInSeconds"] for suite in suites for node in suite["children"]]
    require(len(values) == len(log_times) == len(METHODS) and
            all(type(value) in (float, int) and value >= 0 and abs(value - float(actual)) <= 0.0005
                for value, actual in zip(values, log_times)) and
            sum(values) <= summary["finishTime"] - summary["startTime"] + 0.001,
            "method durations from another run")


def projection(data):
    # Keep this record after the checked copies (and their SQLite indexes)
    # disappear. A log without its matching parsed projection cannot pass.
    def parsed(value):
        return sha(json.dumps(value, sort_keys=True, allow_nan=False).encode())
    return dict(root=str(data.root), interval=list(data.interval), discovery=parsed(data.catalog),
                discoveryLog=sha(data.discovery_log.encode()), discoveryEvents=sha(data.discovery_events.encode()),
                executionLog=sha(data.log.encode()), events=sha(data.events.encode()),
                tests=parsed(data.tree), summary=parsed(data.summary))


def measurement(data):
    discovery = check_discovery(data.root, data.discovery_code, data.catalog,
                                data.discovery_log, data.discovery_events, candidate=data.candidate)
    check_command(data.log, data.root, False)
    require(data.events.startswith(discovery.text), "discovery events replaced")
    pid, start, _, events = read_events(data.events[len(discovery.text):], data.log)
    require(pid != discovery.pid and start > discovery.last, "reused PID or overlapping hosts")
    before, blocks, between, results, messages = read_log(data.log)
    require(discovery.events == before, "discovery / execution startup mismatch")
    counts, failures = check_results(data.root, data.log, data.code, data.tree, data.summary,
                                     data.interval, results, messages)
    if data.candidate:
        require(same(projection(data), data.projection), "result projections do not belong to this attempt")
        candidate_timing(data.log, data.tree, data.summary)
        contacts = candidate_branches(before, blocks, between)
    else:
        contacts = check_branches(before, blocks, between)
    digest = names_digest(discovery.events + events)
    exact = not data.candidate and digest == BASE["sequenceSHA256"] and failures == BASE["failures"] and data.code == 65
    # A disagreement is never evidence of a fix, even with 12 green methods.
    if exact:
        status = "reproduced"
    elif contacts or failures:
        status = "violation"
    else:
        status = "passed"
    return dict(status=status, code=0 if status == "passed" else 1, xcode=data.code,
                counts=counts, failures=failures, contacts=dict(Counter(contacts)),
                sequenceSHA256=digest, events=[len(discovery.events), len(events)],
                pids=[discovery.pid, pid])


INVALID = (Incomplete, KeyError, TypeError, IndexError, ValueError, AttributeError)


def conclude(data, result):
    if result["status"] == "incomplete":
        return result
    try:
        check_cleanup(data.cleanup, *result["pids"], data.events)
    except INVALID as error:
        return dict(result, status="incomplete", measurement=result["status"],
                    code=result["code"] or 2, reason=str(error))
    return result


def assess(data, *, provisional=False):
    try:
        result = measurement(data)
    except INVALID as error:
        # Preserve a known failure alongside missing proof.
        failed = data.code != 0 or bool(re.search(r"^Test Case .* failed ", data.log, re.M))
        return dict(status="incomplete", code=1 if failed else 2, xcode=data.code, reason=str(error))
    return result if provisional else conclude(data, result)


# Candidate events carry an instance/operation owner. These are semantic
# milestones, not a recording of a successful run. The G/H grammar is separate.
CANDIDATE_START = """base.entry.entitlements.checked base.entry.profile.checked base.entry.mode.unitTestHost
base.entry.xctestKey.empty base.entry.xctestImage.true base.entry.suite.available base.lock.bypass
host.delegate.attached base.desktop.init.unitTestHost host.services.inert.false base.desktop.preview.selected
base.path.realHome.request base.path.preview.temp host.preview.store host.preview.cache host.session.init
host.store.init.loaded.true host.telemetry.consider host.telemetry.checkMonitor host.store.ready host.store.attached
base.accent.standard base.accent.app base.accent.system base.accent.graphite host.controller.init.inert
host.controller.attached host.controller.ready.false.0 base.main.gate.empty
host.delegate.finish.begin host.delegate.noticePassed.true host.delegate.chrome.done""".split()


def candidate_startup(events):
    # NSApplicationDelegateAdaptor is installed independently of the scene.
    # Both entries need exactly one delegate after lock bypass and before didFinish.
    events = list(events)
    tag = "host.delegate.attached"
    require(events.count(tag) == 1 and events.index("base.lock.bypass") < events.index(tag)
            < events.index("host.delegate.finish.begin"), "missing or late adaptor")
    expected = list(CANDIDATE_START)
    events.remove(tag)
    expected.remove(tag)
    require(events == expected, "candidate startup: missing branch, unknown owner or forbidden action")


def attributed(owner, text):
    return [owner + "." + event for event in text.split()]


def check_candidate_updates(events):
    actual = list(events)

    def take(owner, text):
        expected = attributed(owner, text)
        require(actual[:len(expected)] == expected, "updater " + owner + ": expected " + expected[0])
        del actual[:len(expected)]

    def live(text):
        take("live", text)

    def deliver(name):
        # Both KVO getter reads in the controlled NSObject must originate
        # from the subscribed property. The sink must actually receive it.
        live(f"spu.read.{name} spu.read.{name} binding.sink.{name}")

    take("base", "control.begin begin.updater")
    live("controller.init.active spu.construct.false")
    properties = ("check", "automatic", "downloads", "permits")
    for key in properties:
        live(f"binding.read.{key} spu.read.{key}")
    for key in properties:
        live(f"spu.read.{key} spu.read.{key} binding.subscribed.{key}")
    live("spu.start controller.ready.true.4")
    for key in properties:
        live("binding.sink." + key)
    take("base", "routes.live.begin")
    live("route.check route.check spu.fixture.permits.false")
    deliver("permits")
    live("route.downloads spu.read.permits")
    live("route.automatic spu.read.automatic spu.write.automatic.true spu.read.automatic spu.read.automatic")
    live("route.automatic spu.read.automatic binding.sink.automatic route.automatic spu.read.automatic")
    live("spu.fixture.permits.true")
    deliver("permits")
    live("spu.fixture.check.true")
    deliver("check")
    for method in ("about", "recovery"):
        take("base", "manual." + method)
        live("route.check spu.manual")
    live("route.downloads spu.read.permits spu.read.downloads spu.write.downloads.true spu.read.downloads spu.read.downloads")
    live("route.downloads spu.read.permits spu.read.downloads binding.sink.downloads")
    live("route.downloads spu.read.permits spu.read.downloads")
    live("route.automatic spu.read.automatic spu.write.automatic.false")
    deliver("automatic")
    live("route.downloads spu.read.permits spu.read.downloads spu.write.downloads.false")
    deliver("downloads")
    live("spu.fixture.check.false")
    deliver("check")
    live("route.check route.check")
    take("base", "routes.live.end live.released")
    live("spu.fixture.check.true")
    take("base", "routes.host.begin")
    take("host", "route.check route.check route.downloads")
    take("base", "routes.host.repeat")
    take("host", "route.check route.check route.automatic route.downloads route.automatic route.downloads")
    take("base", "routes.host.end end.updater")
    require(not actual, "additional updater calls")


def check_candidate_system(events):
    expected = attributed("base", "control.begin begin.system")
    expected += attributed("system", """delegate.finish.begin delegate.noticePassed.true receiver.live un.current
        un.delegate delegate.chrome.done un.current un.authorization.begin un.authorization.false
        un.current un.authorization.begin un.authorization.true
        delivery.notify un.current un.add delivery.notify.done delivery.badge un.current un.badge.0 delivery.badge.done""")
    for action, first, late in (("immediate", "response", "timer"), ("delayed", "timer", "response")):
        expected += ["base.exit." + action]
        expected += attributed("system", f"delivery.exit un.current un.addExit exit.{first} exit.resume exit.{late}")
    expected += ["base.exit.drained"]
    expected += attributed("inert", "delivery.notify delivery.badge delivery.exit")
    expected += ["base.inert.delivery.end"]
    expected += attributed("system", """reopen.clear reopen.clear reopen.activate reopen.front
        power.factory power.acquire power.release quit.request quit.request quit.dispatch
        quit.request quit.request quit.dispatch quit.terminal""")
    expected += ["base.receiver.released", "base.end.system"]
    require(events == expected, "notification, registration lifetime, timeout, reopen or quit control")


def store_prefix(owner):
    return attributed(owner, """preview.control preview.cache session.init store.init.loaded.true
        telemetry.consider telemetry.checkMonitor store.ready""")


def check_candidate_views(events):
    prefix = attributed("base", "control.begin begin.views") + store_prefix("views")
    prefix += attributed("base", "view.accent accent.app accent.system accent.graphite")
    require(events[:len(prefix)] == prefix, "view model was not built")
    remaining = events[len(prefix):]
    for view in ("about", "about", "recovery"):
        bound = "host." + view + ".bound"
        require(remaining and remaining[0] == bound, "wrong controller in " + view)
        while remaining and remaining[0] == bound:
            remaining = remaining[1:]
        require(remaining and remaining[0] == "base.view." + view + ".measured", "missing offscreen measurement")
        remaining = remaining[1:]
    require(remaining == ["base.end.views", "views.telemetry.deinit"], "view lifetime or effect")


def check_candidate_windows(events):
    expected = attributed("base", "control.begin begin.window")
    for owner in ("onboarding", "direct"):
        allowed = owner == "onboarding"
        if not allowed:
            expected.append("base.window.negative")
        expected += store_prefix(owner)
        expected += ["base.window.first", owner + ".bootstrap.attempt", owner + ".window.handler"]
        if allowed:
            expected += attributed(owner, "window.task.begin un.current un.authorization.begin")
        expected += [owner + ".window.handler"]   # repeat while pending
        if allowed:
            expected += attributed(owner, "un.authorization.false window.task.done")
        expected += [owner + ".window.handler", "base.window.completed",
                     owner + ".bootstrap.attempt", owner + ".window.handler",
                     "base.window.reopened", owner + ".bootstrap.attempt"]
        second = "reopen" if allowed else "directReopen"
        expected += [second + ".window.handler"]
        if allowed:
            expected += attributed(second, "window.task.begin un.current un.authorization.begin un.authorization.false window.task.done")
        expected += [owner + ".bootstrap.attempt", second + ".window.handler", owner + ".telemetry.deinit"]
    expected += ["base.window.drained", "base.end.window"]
    require(events == expected, "missing, wrong-owner or delayed window action")


def candidate_branches(before, blocks, between):
    candidate_startup(before)
    contacts = []
    controls = {}
    # Examine every event including those outside any test. A host effect
    # can never replace an expected event with the same name in a live control.
    for method, events in [*blocks.items(), ("between", between)]:
        clean = []
        for item in events:
            source, sep, name = item.partition(".")
            require(sep and source not in ("", "unknown"), "unknown candidate event origin")
            if source in ("base", "host", "inert", "direct", "directReopen") and name.startswith(
                    EFFECTS + ("receiver.live", "window.task.")):
                if source == "direct" and name == "bootstrap.attempt" and method == METHODS[7]:
                    clean.append(item)
                else:
                    contacts.append(item)
            else:
                clean.append(item)
        controls[method] = clean
    require(controls["between"] == [] and all(not controls[k] for k in METHODS[8:]), "late or extra action")
    require(controls[METHODS[0]] == attributed("base", "observation.firstMethod observation.end detector.probes.25"),
            "missing observation or detector")
    for index, block in ((1, "storage"), (4, "telemetry"), (5, "engine")):
        expected = []
        for event in TRACE[block]:
            owner = "base"
            if event.startswith(("session.", "prefs.")) and event != "session.roundtrip":
                owner = "session"
            elif event.startswith("lock."):
                owner = "lock"
            elif event.startswith("telemetry.") and event != "telemetry.confirm":
                owner = "stats"
            elif event.startswith("engine."):
                owner = "engine"
            expected.append(owner + "." + event)
        require(controls[METHODS[index]] == expected, "changed " + block + " control or source")
    check_candidate_updates(controls[METHODS[2]])
    check_candidate_system(controls[METHODS[3]])
    check_candidate_views(controls[METHODS[6]])
    check_candidate_windows(controls[METHODS[7]])
    return contacts
