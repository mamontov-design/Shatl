# SPDX-FileCopyrightText: 2026 Mamontov Design
# SPDX-License-Identifier: GPL-3.0-only

"""Expand a fixed table before Swift runs. Compare its output without loading Swift.

In a private scratch directory, for each build in the policy:
  python3 -I -B -S verify_policy.py prepare BUILD DIRECTORY
  # Feed BUILD.input.jsonl to the standalone binary. Save BUILD.actual.jsonl.
  python3 -I -B -S verify_policy.py verify BUILD DIRECTORY

The two independent inputs to review are launch-policy.json and the digests
below. There is deliberately no regeneration mode for the pins or the policy.
"""

import argparse
import copy
import hashlib
import itertools
import json
import sys
from collections import Counter
from pathlib import Path

POLICY = Path(__file__).with_name("launch-policy.json")
POLICY_SHA256 = "f9dd50c95ce8a6bdb16641ce8487d8ec84c9b5137a00e820dd4da63aeaa0093b"
# SHA-256 of the complete input and expectation streams, in that order.
PINS = {
    "debug": (
        "8114c3ae3258c40e365b8e5a1915061308deeab7c3b887877351af3ed6d7d71b",
        "c3ba63f1c83d3a65841cc32e1ddc7952cef1640faedf98d35d5a1ce32241505b",
    ),
    "optimized-debug": (
        "251faf785c69d1a79b3f6e4d3e126bfa8a298cd0320bf5915be5c4fd0207b9d8",
        "544fbb49cb714bad83a23f339a84aba0307c8d2f4a3ec2f5e5dce336a8237be7",
    ),
    "without-debug": (
        "3417aa380b678b9069de83069b44b14dad45ac5fc5e19cda066c2191be275ddb",
        "0fd9338fd1f3e654cd1d5aae93124200c4cdf67004fbe31b3318f26a06c55a98",
    ),
}


class Mismatch(ValueError):
    pass


def require(condition, detail):
    if not condition:
        raise Mismatch(detail)


def unique(pairs):
    result = {}
    for key, value in pairs:
        require(key not in result, f"duplicate key {key!r}")
        result[key] = value
    return result


def load(raw):
    def invalid(token):
        raise Mismatch(f"invalid number {token}")

    return json.loads(raw.decode("utf-8"), object_pairs_hook=unique, parse_constant=invalid)


def encode(value):
    # A typed, byte-exact comparison. In particular true != 1, absent != null.
    return json.dumps(value, ensure_ascii=False, sort_keys=True,
                      separators=(",", ":"), allow_nan=False).encode("utf-8")


def sha(data):
    return hashlib.sha256(data).hexdigest()


def pinned(data, expected, name):
    require(sha(data) == expected, f"{name} digest mismatch")


def historical(policy, build):
    """All choices are indices into reviewed cells, including earlier barriers."""
    table = policy["historical"]
    axes, order = table["axes"], table["order"]
    seen, counts, masks, pairs = set(), Counter(), Counter(), Counter()
    previous, original = [], hashlib.sha256()
    for ordinal, coords in enumerate(itertools.product(*(range(len(axes[k])) for k in order)), 1):
        indexes = dict(zip(order, coords))
        values = {k: axes[k][i] for k, i in indexes.items() if axes[k][i] is not None}
        env = {policy["keys"][k]: v for k, v in values.items()}
        line = (json.dumps(env, sort_keys=True) + "\n").encode()
        require(line not in seen, f"duplicate historical input {ordinal}")
        original.update(line)
        seen.add(line)

        mask = "".join(table["projection"][k][indexes[k]] for k in "BXPG")
        r, s = indexes["R"], indexes["S"]
        masks[mask] += 1
        pairs[mask, r, s] += 1
        cell = table["masks"][mask][table["pairColumns"][r][s]]
        if cell == "@x":
            cell = table["x"][indexes["X"]]
        if cell == "@pair":
            cell = table["pairs"][r][s]
        counts[cell] += 1
        # This subset is checked against the historical disagreements. It
        # never determines a new expected answer.
        if cell == "benchProfileConflict" and r > 1 and s > 1:
            previous.append(ordinal)
        if not build["swiftDebug"]:
            cell, mask = build["history"], policy["wire"]["unchecked"]
        yield "noKeys", {"set": values}, mask, cell

    require(len(seen) == 3888 and original.hexdigest() == table["inputSHA256"], "historical inputs")
    require(counts == table["debugCounts"], "historical groups")
    require(set(masks) == {format(i, "04b") for i in range(16)}, "mask space")
    for mask, count in masks.items():
        require(count == table["masks"][mask][0], f"mask {mask}")
        require(all(pairs[mask, r, s] * 48 == count for r in range(8) for s in range(6)),
                f"profile coverage {mask}")
    subset = table["subsets"]
    require(len(previous) == subset["benchWithNonemptyPair"] and
            counts["benchProfileConflict"] == subset["benchWithProfile"] and
            masks["1000"] - counts["benchProfileConflict"] == subset["benchWithoutProfile"] and
            counts["@host"] == subset["hostPositive"], "historical subsets")
    pinned(encode(previous), table["previousConflictOrdinalsSHA256"], "96 ordinals")


def fixture(policy, build, name, changes):
    """Expand sparse input edits. No answer or case name enters the model."""
    product, values = policy["bases"][name]
    aliases = {"@host": build["host"],
               "@otherHost": {"host": "measurementHost", "measurementHost": "host"}[build["host"]]}
    product = aliases.get(product, product)
    facts = copy.deepcopy(policy["fixture"])
    facts.update(products=[product], clangDebug=build["swiftDebug"])
    facts["permit"]["product"] = product
    if name not in policy["profileBases"]:
        del facts["permit"]["profile"]

    def entry(k, value):
        if isinstance(value, list):
            value, source = value
        else:
            source = "injection" if k == "X" else "plan"
        require(source in policy["sources"] and isinstance(value, str), "invalid fixture entry")
        return {"name": policy["keys"].get(k, k), "value": value, "source": source}

    for side, tail in (("listed", "listAppend"), ("seen", "append")):
        merged = {**values, **changes.get("set", {}), **changes.get(side, {})}
        facts[side] = [entry(k, merged[k]) for k in sorted(merged) if merged[k] is not None]
        if tail in changes:
            key, value, source = changes[tail]
            facts[side].append(entry(key, [value, source]))

    for path, value in changes.items():
        if path in {"set", "seen", "listed", "append", "listAppend", "path"}:
            continue
        obj, tokens = facts, path.split(".")
        for part in tokens[:-1]:
            obj = obj[part]
        key = tokens[-1]
        require(key in obj or path == "permit.profile", f"unknown fixture axis {path}")
        if value is None:
            del obj[key]
        elif path == "products":
            obj[key] = [aliases.get(v, v) for v in value]
        else:
            obj[key] = value
    continuity = facts.pop("continuity")
    return facts, continuity


def answers(policy):
    """Build a one-to-one index. No priority or default answer for missing cells."""
    w = policy["wire"]
    refused = ((v, (outcome, stage)) for group, outcome in
               (("stops", w["refusal"]), ("deferred", w["defer"]))
               for stage, cells in policy[group].items() for v in cells)
    index = unique(itertools.chain(refused, ((k, (w["positive"], "commit")) for k in policy["admissions"]),
                                  ((k, (w["withdrawal"], "continuation")) for k in policy["withdrawn"])))
    require(len(index) == 97 and len(policy["actions"]) == len(set(policy["actions"])), "answer universe")
    return index


def expectation(policy, index, build, mask, cell, path):
    """Project the named row onto the exact wire fields."""
    w = policy["wire"]
    aliases = {"@host": build["history"], "@discovery": build.get("discovery")}
    cell = aliases.get(cell, cell)
    outcome, barrier = index[cell]
    required, allowed, role, profile = [], [], w["noRole"], w["none"]
    reason = cell
    if cell in policy["withdrawn"]:
        cell, reason = policy["withdrawn"][cell]
        cell = aliases.get(cell, cell)
    if cell in policy["admissions"]:
        path, role, kind, allowed, required, identity, generation = policy["admissions"][cell]
        profile = dict(kind=kind, id=identity, generation=generation)
        if outcome == w["positive"]:
            reason = w["success"]
        else:
            allowed, required = [], policy["continuation"]["requiredEvents"]
    trace = policy["paths"][path] + [policy["continuation"]["barrier"]]
    require(trace.count(barrier) == 1, f"bad barrier for {cell}")
    steps = trace[:trace.index(barrier) + 1]
    require((mask != w["unchecked"]) == ("combination" in steps), f"bad mask for {cell}")
    intent = "unchecked" if mask == w["unchecked"] else policy["historical"]["masks"][mask][1]
    require(len(set(allowed)) == len(allowed) and set(allowed) <= set(policy["actions"]), "actions")
    result = dict(outcome=outcome, barrier=barrier, reason=reason, steps=steps, mask=mask,
                  intent=intent, role=role, profile=profile, allowed=allowed, required=required,
                  forbidden=[v for v in policy["actions"] if v not in allowed])
    require(set(result) == set(w["decision"]) and set(profile) == set(w["profile"]), "decision schema")
    return result


def expand(policy, name):
    build, index = policy["builds"][name], answers(policy)
    w = policy["wire"]
    compiled = dict(swiftDebug=build["swiftDebug"], assertions=not build["optimized"])
    extra = policy["extras"]
    cases = (extra["bothDebug"] if build["swiftDebug"] else []) + extra[name]
    require(len({v[0] for v in cases}) == len(cases), "duplicate additional case")
    entries = itertools.chain(historical(policy, build), (v[1:] for v in cases))
    inputs, expected, keys = [], [], set()
    for ordinal, (base, changes, mask, cell) in enumerate(entries, 1):
        facts, continuity = fixture(policy, build, base, changes)
        case_id = f"H{ordinal:04d}" if ordinal <= 3888 else f"E{ordinal - 3888:04d}"
        trial = dict(version=policy["version"], ordinal=ordinal, caseID=case_id,
                     build=dict(name=name, swiftDebug=build["swiftDebug"], optimized=build["optimized"]),
                     input=facts, continuity=continuity)
        key = sha(encode(trial))
        require(key not in keys, "duplicate trial key")
        keys.add(key)
        record = dict(key=key, trial=trial)
        inputs.append(encode(record) + b"\n")
        decision = expectation(policy, index, build, mask, cell, changes.get("path", "host"))
        record.update(compiled=compiled, decision=decision)
        require(set(record) == set(w["row"]) and set(trial) == set(w["trial"]) and
                set(compiled) == set(w["compiled"]), "row schema")
        expected.append(encode(record) + b"\n")
    require(len(expected) == 3888 + len(cases), "expanded count")
    return b"".join(inputs), b"".join(expected)


def compare(expected, actual):
    """Every byte-derived value must agree, including full echoed trial and order."""
    for ordinal, (want, got) in enumerate(itertools.zip_longest(expected, actual), 1):
        require(want is not None and got is not None, f"row count at {ordinal}")
        require(got.endswith(b"\n"), f"unterminated row {ordinal}")
        try:
            obj = load(got)
        except ValueError as error:
            raise Mismatch(f"invalid JSON at {ordinal}: {error}") from error
        if encode(obj) + b"\n" == want:
            continue
        reference = load(want)
        require(isinstance(obj, dict) and obj.keys() == reference.keys(), f"fields at {ordinal}")
        for key in reference:
            if encode(reference[key]) != encode(obj[key]):
                if isinstance(obj[key], dict) and isinstance(reference[key], dict):
                    for field in reference[key].keys() | obj[key].keys():
                        if (field not in obj[key] or field not in reference[key] or
                                encode(reference[key][field]) != encode(obj[key][field])):
                            raise Mismatch(f"row {ordinal} differs at {key}.{field}")
                raise Mismatch(f"row {ordinal} differs at {key}")
        raise Mismatch(f"row {ordinal} mismatch")


def negative_controls(inputs, oracle, pins, debug):
    rows = oracle.splitlines(keepends=True)
    controls = []

    def reject(label, check, *args):
        try:
            check(*args)
        except Mismatch:
            controls.append(label)
            return
        raise Mismatch(f"accepted negative control: {label}")

    def alter(i, transform):
        obj = load(rows[i])
        transform(obj)
        return encode(obj) + b"\n"

    # The full comparator is used for the set and order mutations.
    reject("deleted", compare, rows, rows[1:])
    reject("duplicate", compare, rows, [rows[0]] + rows)
    reject("permutation", compare, rows, [rows[1], rows[0]] + rows[2:])
    reject("extra", compare, rows, rows + rows[:1])
    reject("duplicateJSON", compare, rows[:1], [b'{"key":"extra",' + rows[0][1:]])
    reject("truncated", compare, rows[:1], [rows[0][:-1]])
    reject("nonfinite", compare, rows[:1], [b'{"trial":NaN}\n'])
    reject("policyFile", pinned, POLICY.read_bytes() + b" ", POLICY_SHA256, "policy")
    reject("inputFile", pinned, inputs[:-1], pins[0], "input")
    reject("expectedFile", pinned, oracle[:-1], pins[1], "oracle")
    reject("expectedHash", pinned, oracle, "0" * 64, "oracle")

    def single(label, i, change):
        reject(label, compare, [rows[i]], [alter(i, change)])

    single("missingField", 0, lambda v: v["decision"].pop("forbidden"))
    single("extraField", 0, lambda v: v["decision"].update(fallback=True))
    single("otherRejection", 0, lambda v: v["decision"].update(reason="wrongPrincipal"))
    single("otherBarrier", 0, lambda v: v["decision"].update(barrier="permit"))
    single("wrongFlags", 0, lambda v: v["compiled"].update(swiftDebug=not debug))
    single("numericBool", 0, lambda v: v["compiled"].update(swiftDebug=int(debug)))
    single("ordinal", 0, lambda v: v["trial"].update(ordinal=2))
    single("changedKey", 0, lambda v: v.update(key="0" * 64))
    single("changedSource", 0, lambda v: v["trial"]["input"].update(delivery="missing"))
    # Always exercise a swap of two distinct answers, even in the build
    # whose first 3,888 rows all stop at product designation.
    first = load(rows[0])["decision"]
    j = next(i for i, r in enumerate(rows) if load(r)["decision"] != first)
    x, y = load(rows[0]), load(rows[j])
    x["decision"], y["decision"] = y["decision"], x["decision"]
    reject("swappedAnswers", compare, [rows[0], rows[j]], [encode(x) + b"\n", encode(y) + b"\n"])
    if debug:
        i = next(i for i, r in enumerate(rows[:3888]) if load(r)["decision"]["outcome"] == "admitted")
        require(load(rows[62])["decision"]["reason"] == "benchProfileConflict", "expected H0063")
        reject("lostPositive", compare, rows, rows[:i] + rows[i+1:])
        single("liveConflict", 62, lambda v: v["decision"].update(
            outcome="admitted", role="live", allowed=["workingSession", "workingLock"]))
        single("lostGrant", i, lambda v: v["decision"].update(allowed=[]))
        single("wrongProfile", i, lambda v: v["decision"]["profile"].update(generation=6))
        single("missingIntent", i, lambda v: v["decision"].update(intent="plain"))
        single("eventOrder", i, lambda v: v["decision"]["required"].reverse())
        single("stageOrder", i, lambda v: v["decision"]["steps"].reverse())
        single("extraAuthority", i, lambda v: v["decision"]["allowed"].append("engine"))
    return controls


def run():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=("prepare", "verify"))
    parser.add_argument("build", choices=tuple(PINS))
    parser.add_argument("directory", type=Path)
    args = parser.parse_args()
    raw = POLICY.read_bytes()
    pinned(raw, POLICY_SHA256, "policy")
    policy = load(raw)
    require(set(policy["builds"]) == set(PINS), "build set")
    name = args.build
    pins = PINS[name]
    inputs, oracle = expand(policy, name)
    for data, digest, label in zip((inputs, oracle), pins, ("input", "oracle")):
        pinned(data, digest, label)
    directory = args.directory.resolve(strict=True)
    require(directory.is_dir() and directory.stat().st_mode & 0o077 == 0, "private scratch directory required")
    stream = directory / (name + ".input.jsonl")
    reference = directory / (name + ".expected.jsonl")
    actual = directory / (name + ".actual.jsonl")
    total = inputs.count(b"\n")
    report = dict(build=name, policySHA256=POLICY_SHA256, inputSHA256=pins[0], expectedSHA256=pins[1],
                  historical=3888, extra=total - 3888, total=total)
    if args.mode == "prepare":
        require(not any(p.exists() or p.is_symlink() for p in (stream, reference, actual)), "used directory")
        for dest, data in ((stream, inputs), (reference, oracle)):
            with dest.open("xb") as f:
                f.write(data)
            dest.chmod(0o400)
    for file, digest in ((stream, pins[0]), (reference, pins[1])):
        require(file.is_file() and not file.is_symlink(), "missing or redirected stream")
        pinned(file.read_bytes(), digest, file.name)
    if args.mode == "verify":
        require(actual.is_file() and not actual.is_symlink(), "missing or redirected output")
        output = actual.read_bytes()
        rows = output.splitlines(keepends=True)
        compare(oracle.splitlines(keepends=True), rows)
        controls = negative_controls(inputs, oracle, pins, policy["builds"][name]["swiftDebug"])
        report.update(actualSHA256=sha(output), rejectedControls=controls,
                      historicalReasons=Counter(load(x)["decision"]["reason"] for x in rows[:3888]),
                      extraOutcomes=Counter(load(x)["decision"]["outcome"] for x in rows[3888:]))
    print(json.dumps(report, sort_keys=True))


if __name__ == "__main__":
    try:
        run()
    except (Mismatch, OSError, KeyError, IndexError, TypeError, ValueError) as error:
        sys.exit(f"verification stopped: {error}")
