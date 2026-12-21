# SPDX-FileCopyrightText: 2026 Mamontov Design
# SPDX-License-Identifier: GPL-3.0-only
"""Admission for the *built* S00 host. Never accept an arbitrary app to sign."""
from __future__ import annotations

from dataclasses import dataclass
import json
from pathlib import Path
import plistlib
import re
import shlex
import struct

from prepare_host import (BUNDLE, MACH, PLUGIN, READ, SERVICES, TEST_ID, TEST_SOURCE,
                          declarations, identity, snapshot)
from verify_results import BASE, METHODS, XCODE, decode, inventory, require, same, sha

BUILD_SETTINGS = dict(ENABLE_APP_SANDBOX="YES", ENABLE_USER_SELECTED_FILES="none",
                      ENABLE_FILE_ACCESS_DOWNLOADS_FOLDER="none", ENABLE_INCOMING_NETWORK_CONNECTIONS="NO",
                      ENABLE_OUTGOING_NETWORK_CONNECTIONS="NO", CODE_SIGN_IDENTITY="-", CODE_SIGN_STYLE="Manual",
                      CODE_SIGN_INJECT_BASE_ENTITLEMENTS="NO")
HOST = "__TESTROOT__/" + BUNDLE
PLAN = "Shatl_macosx27.0-arm64.xctestrun"
SEALED = "S00.xctestrun"
TRIPLE = "arm64-apple-macos26.0"
SWIFT = XCODE + "/Toolchains/XcodeDefault.xctoolchain/usr/bin/swiftc"
HARDENING = "-D_LIBCPP_HARDENING_MODE=_LIBCPP_HARDENING_MODE_DEBUG"
DISPATCH = "-DOBJC_OLD_DISPATCH_PROTOTYPES=0"
# Mach-O file types and load paths in both G and H, including the preview image.
IMAGES = {
    "Contents/MacOS/Shatl": (2, ["@executable_path", "@executable_path/../Frameworks"]),
    "Contents/MacOS/Shatl.debug.dylib": (6, ["@executable_path/../Frameworks"]),
    "Contents/MacOS/__preview.dylib": (6, []),
    PLUGIN + "/Contents/MacOS/ShatlTests": (8, ["@loader_path/../Frameworks", "@executable_path/../Frameworks"]),
}


class UniqueKeys(dict):
    def __setitem__(self, key, value):
        require(key not in self, "duplicate plist key")
        super().__setitem__(key, value)


def plist(raw):
    return plistlib.loads(raw, dict_type=UniqueKeys)


def build_args(p):
    return [
        *(["-jobs", "1"] if p.candidate else []),
        "-project", "Shatl.xcodeproj", "-scheme", "Shatl", "-configuration", "Debug",
        "-destination", "platform=macOS,arch=arm64", "-derivedDataPath", str(p.derived),
        "-disableAutomaticPackageResolution", "-skipPackageUpdates", "-parallel-testing-enabled", "NO",
        "-only-testing:ShatlTests", "SHATL_APP_BUNDLE_IDENTIFIER=" + p.identifier,
        "SHATL_APP_INFO_PLIST=" + str(p.root / "Probe.plist"),
        "SHATL_APP_ENTITLEMENTS=" + str(p.root / "Probe.entitlements"),
        *(k + "=" + v for k, v in BUILD_SETTINGS.items()), "DEVELOPMENT_TEAM=",
        "COMPILER_INDEX_STORE_ENABLE=NO", "ENABLE_CODE_COVERAGE=NO", "-enableCodeCoverage", "NO",
    ]


def option(args, flag):
    require(args.count(flag) == 1 and args[-1] != flag, "missing or repeated option " + flag)
    return args[args.index(flag) + 1]


def check_flags(args, swift):
    require(option(args, "-target") == TRIPLE, "wrong deployment target")
    language, imported = [], []
    it = iter(args)
    for item in it:
        if swift and item == "-Xcc":
            value = next(it, None)
            require(value, "empty Clang importer option")
            imported.append(value)
        else:
            language.append(item)

    def defines(items):
        return [v for v in items if v.startswith(("-D", "-U", "-O", "@", "-Xcc="))]

    require(defines(language) == (["-Onone", "-DDEBUG"] if swift else [HARDENING, "-O0", "-DDEBUG=1", DISPATCH]),
            "unexpected Swift flags" if swift else "unexpected Clang flags")
    require(not swift or defines(imported) == [HARDENING, "-DDEBUG=1"], "unexpected Swift importer flags")


def build_evidence(p):
    build = (p.root / "build.log").read_text()
    settings = decode((p.root / "settings.log").read_bytes())
    require(len(settings) == 2 and {e["target"] for e in settings} == {"Shatl", "ShatlTests"},
            "wrong targets")
    require(build.count("** TEST BUILD SUCCEEDED **") == 1 and
            not any(v in build for v in (" error: ", "ShatlUITests.xctest", "Sparkle.framework", "Test Case ")),
            "failed build or unapproved code")
    main = p.app / "Contents/MacOS/Shatl"
    test = p.app / PLUGIN / "Contents/MacOS/ShatlTests"
    lines = build.splitlines()
    drivers = [shlex.split(line) for line in lines if "builtin-SwiftDriver -- " in line]
    require(len(drivers) == 2, "unexpected Swift driver count")
    intermediate = p.derived / "Build/Intermediates.noindex/Shatl.build/Debug"
    evidence = []
    for entry in settings:
        name, values = entry["target"], entry["buildSettings"]
        application = name == "Shatl"
        expected = dict(BUILD_SETTINGS, ARCHS="arm64", CONFIGURATION="Debug", SDK_NAME="macosx27.0",
                        SWIFT_ACTIVE_COMPILATION_CONDITIONS="DEBUG", SWIFT_OPTIMIZATION_LEVEL="-Onone",
                        GCC_PREPROCESSOR_DEFINITIONS="DEBUG=1", GCC_OPTIMIZATION_LEVEL="0",
                        PRODUCT_BUNDLE_IDENTIFIER=p.identifier if application else TEST_ID,
                        ENABLE_TESTABILITY="YES", DEVELOPER_DIR=XCODE)
        require(all(values[k].strip() == v for k, v in expected.items()), "settings " + name)
        require((Path(values["TARGET_BUILD_DIR"]) / values["EXECUTABLE_PATH"]).resolve() ==
                (main if application else test), "different executable " + name)
        if application:
            require(values["CODE_SIGN_ENTITLEMENTS"] == str(p.root / "Probe.entitlements")
                    and values["INFOPLIST_FILE"] == str(p.root / "Probe.plist"), "profile inputs")
        else:
            require(values["TEST_TARGET_NAME"] == "Shatl" and
                    all(Path(values[k]).resolve() == main for k in ("TEST_HOST", "BUNDLE_LOADER")),
                    "wrong TEST_HOST")
        driver, = [a for a in drivers if option(a, "-module-name") == name]
        require(driver[:3] == ["builtin-SwiftDriver", "--", SWIFT], "unknown compiler")
        folder = intermediate / (name + ".build")
        lst = folder / "Objects-normal/arm64" / (name + ".SwiftFileList")
        identity(lst)
        response, = [a for a in driver if a.startswith("@")]
        require(Path(response[1:]).resolve() == lst, "foreign Swift list")
        check_flags([a for a in driver if a != response], True)
        actual = [Path(line).resolve() for line in lst.read_text().splitlines()]
        sources = list((p.source / "App").rglob("*.swift")) if application else [p.source / TEST_SOURCE]
        require(sorted(actual) == sorted(sources + [folder / "DerivedSources/GeneratedAssetSymbols.swift"]),
                "different Swift inputs " + name)
        evidence.append(lst)

    clang, = [shlex.split(line) for line in lines if " -x objective-c++ " in line and " -c " in line
              and "LibtorrentSessionBridge.mm" in line]
    require(clang[0] == str(Path(SWIFT).with_name("clang")), "unknown Objective-C++ compiler")
    response, = [a for a in clang if a.startswith("@")]
    resp = Path(response[1:]).resolve()
    require(resp.parent == intermediate / "Shatl.build/Objects-normal/arm64"
            and resp.name.endswith("-common-args.resp") and
            Path(option(clang, "-c")).resolve() == p.source / "App/EngineShim/LibtorrentSessionBridge.mm"
            and Path(option(clang, "-o")).resolve() == resp.parent / "LibtorrentSessionBridge.o",
            "foreign Clang input")
    identity(resp)
    index = clang.index(response)
    check_flags(clang[:index] + shlex.split(resp.read_text()) + clang[index+1:], False)
    links = [shlex.split(line) for line in lines if " -Xlinker -reproducible " in line]
    require(sorted(Path(option(a, "-o")).resolve() for a in links) == sorted(p.app / k for k in IMAGES),
            "unexpected linked output")
    loader, = [a for a in links if "-bundle_loader" in a]
    require(Path(option(loader, "-bundle_loader")).resolve() == main and
            Path(option(loader, "-o")).resolve() == test, "wrong linker host")
    native, = [a for a in links if Path(option(a, "-o")).name == "Shatl.debug.dylib"]
    require(all(native.count(key) == 1 for key in ("-ltorrent-rasterbar", "-lcrypto", "-lssl")),
            "unexpected native libraries")
    inventory((p.root / "methods.txt").read_text().splitlines(), "prepared list")
    declarations((p.source / TEST_SOURCE).read_text())
    evidence.extend([resp, intermediate / "Shatl.build/Shatl.app.xcent"])
    for path in evidence:
        identity(path)
        (p.root / path.name).write_bytes(path.read_bytes())


def check_info(info, p):
    values = dict(p.info, CFBundleIdentifier=p.identifier, CFBundlePackageType="APPL",
                  CFBundleExecutable="Shatl", CFBundleShortVersionString="1.0.7", CFBundleVersion="7",
                  DTXcodeBuild="27A266a")
    require(all(info.get(k) == v for k, v in values.items()) and
            not any(k.startswith(("SU", "UT", "CFBundleDocument", "CFBundleURL", "NSServices",
                                  "LSHandler", "LSEnvironment", "NSBonjour", "NSLocalNetwork"))
                    for k in info), "unknown role, profile, service or handler")


def check_target(target, p):
    expected = dict(TestHostBundleIdentifier=p.identifier, BlueprintName="ShatlTests",
                    BundleIdentifiersForCrashReportEmphasis=[p.identifier, TEST_ID],
                    IsAppHostedTestBundle=True, ProductModuleName="ShatlTests",
                    InProcessParallelizationEnabled=False, CommandLineArguments=[],
                    DependentProductPaths=[HOST, HOST + "/" + PLUGIN],
                    TestHostPath=HOST, TestBundlePath="__TESTHOST__/" + PLUGIN)
    require(same({k: target.get(k) for k in expected}, expected) and
            "SkipTestIdentifiers" not in target and "IsUITestBundle" not in target,
            "wrong host, module, paths or execution mode")


def check_plan(plan, p):
    require(set(plan) == {"__xctestrun_metadata__", "ShatlTests"}, "unexpected test target")
    target = plan["ShatlTests"]
    check_target(target, p)
    require(target.get("EnvironmentVariables") == p.environment, "profile or inherited environment")
    require(target.get("OnlyTestIdentifiers") == [m.split("/", 1)[1] for m in METHODS],
            "wrong plan selectors")


def checked_plist(path, key, p):
    raw = path.read_bytes()
    data = plist(raw)
    # Pin even the remaining, Xcode-generated fields (including DYLD overrides).
    # Never normalize a foreign run's ID or path to the current one.
    canonical = plistlib.dumps(data).replace(p.identifier.encode(), b"__ID__").replace(
        str(p.profile).encode(), b"__PROFILE__")
    require(sha(canonical) == BASE["normalizedPlistSHA256"][key], "unexpected " + key)
    return data


def build_plan(p):
    original = checked_plist(p.products / PLAN, "actual.xctestrun", p)
    target = original["ShatlTests"]
    check_target(target, p)
    target.update(EnvironmentVariables=p.environment, SystemAttachmentLifetime="deleteAlways",
                  UserAttachmentLifetime="keepAlways", TestTimeoutsEnabled=True,
                  DefaultTestExecutionTimeAllowance=60,
                  OnlyTestIdentifiers=[m.split("/", 1)[1] for m in METHODS])
    check_plan(original, p)
    return original


def signing_action(actual, p):
    if same(actual, p.rights):
        return "unchanged"
    # This is the complete observed Xcode 27A266a injection, including duplicates.
    # Any other difference is a refusal, never a generic re-sign operation.
    injected = {**p.rights, READ: ["/"], MACH: SERVICES * 2 + ["com.apple.coresymbolicationd"]}
    require(same(actual, injected), "unknown injected entitlements")
    return "restrict"


def check_rights(actual, p):
    require(same(actual, p.rights), "unapproved effective entitlements")


def check_images(paths, sealed, folder=None):
    expected = set(BASE["productPaths"])
    if not sealed:
        expected.remove(SEALED)
    require(set(paths) == expected, "unexpected product or missing output")
    executable = {name for name, stamp in paths.items() if stamp[2] & 0o111}
    require(executable == {BUNDLE + "/" + name for name in IMAGES}, "unexpected executable")
    if folder is not None:
        # A dylib need not carry the executable bit. Reject other thin/fat
        # images even if a resource in the expected inventory was overwritten.
        magic = {0xFEEDFACE, 0xFEEDFACF, 0xCAFEBABE, 0xCAFEBABF}
        for name in expected - executable:
            with (folder / name).open("rb") as stream:
                header = stream.read(4)
            require(all(int.from_bytes(header, order) not in magic for order in ("big", "little")),
                    "image outside executable inventory")


def check_macho(data, relative):
    kind, expected_paths = IMAGES[relative]
    magic, cpu, _, file_type, count, size = struct.unpack_from("<6I", data)
    require((magic, cpu, file_type) == (0xFEEDFACF, 0x0100000C, kind), "wrong Mach-O kind or CPU")
    offset, paths, sections = 32, [], {}
    for _ in range(count):
        command, length = struct.unpack_from("<II", data, offset)
        require(8 <= length <= 32 + size - offset, "invalid Mach-O load command")
        if command == 0x8000001C:  # LC_RPATH
            start = struct.unpack_from("<I", data, offset + 8)[0]
            paths.append(data[offset+start:offset+length].rstrip(b"\0").decode())
        if command == 0x19 and kind == 8:  # LC_SEGMENT_64 in the XCTest bundle
            nsects = struct.unpack_from("<I", data, offset + 64)[0]
            require(72 + nsects * 80 <= length, "invalid section count")
            for i in range(nsects):
                section = offset + 72 + i * 80
                key = data[section:section+16].rstrip(b"\0")
                if key in (b"__objc_methname", b"__objc_classname"):
                    amount, index = struct.unpack_from("<QI", data, section + 40)
                    require(key not in sections and index + amount <= len(data), "invalid Objective-C section")
                    sections[key] = data[index:index+amount].split(b"\0")
        offset += length
    require(offset == 32 + size and paths == expected_paths, "unexpected library search path")
    if kind == 8:
        names = [v.decode() for v in sections[b"__objc_methname"] if v.startswith(b"test")]
        expected = [m.split("/")[-1] + ("WithCompletionHandler:" if "/M35Tests/" in m else "") for m in METHODS]
        classes = [v.decode() for v in sections[b"__objc_classname"] if v.endswith(b"Tests")]
        wanted = {m.split("/")[1] for m in METHODS}
        require(sorted(names) == sorted(expected) and
                sorted(classes) == sorted(f"_TtC10ShatlTests{len(v)}{v}" for v in wanted),
                "unexpected compiled test names or classes")
    if relative.endswith("Shatl.debug.dylib"):
        for marker in (b"_S00BridgeNote", b"S00NotificationCenter", b"S00Sparkle", b"engine.boot.refused",
                       b"entry.entitlements.checked", b"entry.profile.checked", b"reject."):
            require(marker in data, "missing compiled safety boundary " + marker.decode())
        for marker in (b"_OBJC_CLASS_$_UNUserNotificationCenter", b"_OBJC_CLASS_$_SPUStandardUpdaterController",
                       b"URLSession", b"IOPMAssertionCreateWithName", b"trashItem", b"libtorrent7sessionC",
                       b"shatl-telemetry.mamontov-design.workers.dev"):
            require(marker not in data, "external backend present " + marker.decode())


def object_header(data):
    require(len(data) >= 32 and struct.unpack_from("<II4xI", data) == (0xFEEDFACF, 0x0100000C, 1),
            "not a thin arm64 object file")


def inspect(p, command):
    """Check signatures separately. The test bundle and both dylibs get no rights."""
    hashes = {}
    rights = None
    for relative in IMAGES:
        path = p.app / relative
        obj, identifier = path, None
        if path.name == "Shatl":
            obj, identifier = p.app, p.identifier
        if path.name == "ShatlTests":
            obj, identifier = p.app / PLUGIN, TEST_ID
        command("/usr/bin/codesign", "--verify", "--strict", "--deep", obj)
        signature = command("/usr/bin/codesign", "-d", "-vvv", obj, stderr=True).decode()
        require("Signature=adhoc\n" in signature and "(arm64)" in signature and
                (not identifier or f"Identifier={identifier}\n" in signature), "signature " + path.name)
        hashes[path.name], = re.findall(r"^CDHash=([a-f0-9]{40})$", signature, re.M)
        raw = command("/usr/bin/codesign", "-d", "--entitlements", "-", "--xml", obj)
        if obj == p.app:
            rights = plist(raw)
        else:
            require(not raw or same(plist(raw), {}), "nested entitlements")
        check_macho(path.read_bytes(), relative)
        links = command("/usr/bin/otool", "-L", path).decode().splitlines()[1:]
        require(sha("\n".join(sorted(links)).encode()) == BASE["linksSHA256"][path.name],
                "changed load dependencies " + path.name + ": " +
                ", ".join(line.strip().split(" (")[0] for line in sorted(links)))
        if path.name == "ShatlTests":
            symbols = command("/usr/bin/nm", "-jU", path).decode().splitlines()
            # Bind selector names to their actual classes, including async thunks.
            thunks = [s for s in symbols if s.startswith("_$s10ShatlTests") and "test" in s and s.endswith("FTo")]
            require(len(thunks) == 12 and sha("\n".join(sorted(thunks)).encode()) ==
                    "d5c6260925f623bfce6bc2d310752c5bab91fba0a22d85b67370974db9e039ab",
                    "compiled selector/class pairs differ from G/H")
    return rights, hashes


def validate_inputs(p):
    info = checked_plist(p.app / "Contents/Info.plist", "Info.plist", p)
    check_info(info, p)
    plugin = checked_plist(p.app / PLUGIN / "Contents/Info.plist", "TestInfo.plist", p)
    require(plugin["CFBundleIdentifier"] == TEST_ID and plugin["CFBundlePackageType"] == "BNDL"
            and plugin["CFBundleExecutable"] == "ShatlTests", "not the approved test bundle")
    check_rights(plist((p.root / "Probe.entitlements").read_bytes()), p)
    require(plist((p.root / "Probe.plist").read_bytes()) == p.info, "builder profile")
    return build_plan(p)


@dataclass(frozen=True)
class Seal:
    files: dict
    signatures: dict
    plan: bytes


def seal(p, command):
    paths = snapshot(p.products)
    check_images(paths, False, p.products)
    build_evidence(p)
    plan = validate_inputs(p)
    actual, signatures = inspect(p, command)
    require(same(actual, plist((p.root / "Shatl.app.xcent").read_bytes())), "signed vs generated entitlements")
    action = signing_action(actual, p)
    (p.root / "before-signing.plist").write_bytes(plistlib.dumps(actual))
    require(snapshot(p.products) == paths, "product changed during admission")
    if action == "restrict":
        command("/usr/bin/codesign", "--force", "--sign", "-", "--timestamp=none",
                "--generate-entitlement-der", "--entitlements", p.root / "Probe.entitlements", p.app)
        actual, after = inspect(p, command)
        require(all(after[k] == v for k, v in signatures.items() if k != "Shatl"), "nested signature changed")
        signatures = after
    check_rights(actual, p)
    (p.root / "effective.plist").write_bytes(plistlib.dumps(actual))
    encoded = plistlib.dumps(plan)
    with (p.products / SEALED).open("xb") as output:
        output.write(encoded)
    files = snapshot(p.products)
    check_images(files, True, p.products)
    allowed = {BUNDLE + "/Contents/MacOS/Shatl", BUNDLE + "/Contents/_CodeSignature/CodeResources"}
    require(all(files[k] == v for k, v in paths.items() if k not in allowed),
            "unexpected change during signing")
    (p.root / "product.json").write_text(json.dumps(files, indent=2, sort_keys=True))
    (p.root / SEALED).write_bytes(encoded)
    (p.root / PLAN).write_bytes((p.products / PLAN).read_bytes())
    return Seal(files, signatures, encoded)


def verify(p, command, original, phase):
    require(snapshot(p.products) == original.files, "product changed before " + phase)
    require(same(decode((p.root / "product.json").read_bytes()), original.files) and
            (p.root / SEALED).read_bytes() == original.plan and
            (p.root / "methods.txt").read_text().splitlines() == METHODS, "lost admission evidence")
    plan = validate_inputs(p)
    encoded = (p.products / SEALED).read_bytes()
    check_plan(plist(encoded), p)
    require(encoded == original.plan == plistlib.dumps(plan), "sealed plan changed")
    rights, signatures = inspect(p, command)
    check_rights(rights, p)
    require(signatures == original.signatures, "signature changed")
    device, inode, _ = identity(p.profile, directory=True, private=True)
    proof = dict(role=p.info["S00Role"], host=p.identifier, suite=p.suite,
                 profile=str(p.profile), device=device, inode=inode, rights=rights,
                 signatures=signatures, methods=METHODS,
                 productSHA256=sha(json.dumps(original.files, sort_keys=True).encode()),
                 xctestrunSHA256=sha(encoded))
    stages = ("seal", "discovery", "run", "post")
    require(phase in stages, "unexpected verification stage")
    for stage in stages:
        path = p.root / ("verification-" + stage + ".json")
        if stage == phase:
            with path.open("x") as report:
                report.write(json.dumps(dict(stage=stage, **proof), indent=2) + "\n")
        identity(path, private=True)
        require(same(decode(path.read_bytes()), dict(stage=stage, **proof)), "inconsistent " + stage + " proof")
        if stage == phase:
            break
    require(snapshot(p.products) == original.files, "product changed during " + phase)


# The admission digest describes the linked program, not an ad-hoc signature
# shared between different sandbox profiles. Check every raw signature separately.
def image_tables(data, obj=False):
    if obj:
        object_header(data)
    cursor = 32
    count, total = struct.unpack_from("<II", data, 16)
    sections, commands = {}, {}
    for _ in range(count):
        cmd, size = struct.unpack_from("<II", data, cursor)
        require(8 <= size <= 32 + total - cursor <= len(data) - cursor, "invalid Mach-O table")
        if cmd == 0x19:  # LC_SEGMENT_64
            nsect, = struct.unpack_from("<I", data, cursor + 64)
            require(size == 72 + nsect * 80, "section table")
            for i in range(nsect):
                record = struct.unpack_from("<16s16sQQ8I", data, cursor + 72 + i*80)
                name, segment = [s.split(b"\0")[0].decode() for s in record[:2]]
                key = segment + "/" + name
                require(key not in sections, "duplicate section")
                sections[key] = record[2:]
        elif cmd in (2, 11, 0x80000034, 0x80000033):
            require(cmd not in commands, "duplicate symbol or fixup table")
            commands[cmd] = cursor
        cursor += size
    require(cursor == 32 + total, "truncated Mach-O commands")
    return sections, commands


def view(data, offset, size):
    require(offset + size <= len(data), "out-of-bounds Mach-O data")
    return data[offset:offset+size]


def relocation_name(name, bindings):
    # Swift's local C-string symbols literally contain the string. Only bind
    # exact reviewed literals after verifying their encoded byte count.
    match = re.fullmatch(rb"l_\.str\.(\d+)\.(.*)", name, re.S)
    if match and match[2] in bindings and int(match[1]) == len(match[2]):
        return b"literal:" + match[1] + b":" + bindings[match[2]]
    return name


def object_code(data, bindings=None):
    # The arm64 instructions alone are insufficient: the same branch can refer
    # to a different symbol through its relocation.
    sections, commands = image_tables(data, True)
    table, count, strings, length = struct.unpack_from("<4I", data, commands[2] + 8)
    names = view(data, strings, length)
    result = {}
    for segment, section in sections.items():
        _, size, start, _, reloc, nreloc, flags, *_ = section
        if not flags & 0x80000400:
            continue
        records = bytearray()
        for addr, bits in struct.iter_unpack("<II", view(data, reloc, 8*nreloc)):
            require(addr < size, "invalid arm64 relocation")
            if bits & (1 << 27):  # external symbol index
                index = bits & 0xffffff
                require(index < count, "unknown relocation target")
                at = table + index * 16
                off, = struct.unpack_from("<I", data, at)
                name = names[off:names.index(b"\0", off)]
                records.extend(relocation_name(name, bindings or {}) + b"\0")
                records.extend(view(data, at+4, 12))
                bits &= ~0xffffff
            records.extend(struct.pack("<II", addr, bits))
        result[segment] = [sha(view(data, start, size)), sha(records)]
    require("__TEXT/__text" in result, "no object instructions")
    return result


def normalized_stubs(data, sections, commands, section, body):
    # ld can choose either of two adjacent GOT entries for _objc_msgSend.
    # Prove equality of the target nlist AND the chained pointer before
    # substituting the lower of those two offsets. No other instruction masking.
    got = sections.get("__DATA_CONST/__got")
    if not got:
        return body
    base, size, start, _, _, _, _, first, *_ = got
    table, count, strings, length = struct.unpack_from("<4I", data, commands[2] + 8)
    indirect, nindirect = struct.unpack_from("<II", data, commands[11] + 56)
    names = view(data, strings, length)
    slots = []
    for pos in range(size // 8):
        require(first + pos < nindirect, "bad GOT bounds")
        index, = struct.unpack_from("<I", data, indirect + (first + pos) * 4)
        if index & 0xc0000000:
            continue
        require(index < count, "bad GOT index")
        record = view(data, table + index * 16, 16)
        name, = struct.unpack_from("<I", record)
        if names[name:names.index(b"\0", name)] == b"_objc_msgSend":
            slots.append((base + pos*8, record[4:], view(data, start + pos*8, 8)))
    if len(slots) != 2 or slots[0][1:] != slots[1][1:] or slots[1][0] - slots[0][0] != 8:
        return body
    output = bytearray(body)
    for i in range(0, len(body)-11, 4):
        a, load, branch = struct.unpack_from("<III", body, i)
        if a & 0x9f00001f != 0x90000010 or load & 0xffc003ff != 0xf9400210 or branch != 0xd61f0200:
            continue
        # ADRP x16, page; LDR x16, [x16,#imm]; BR x16
        page = ((a >> 5) & 0x7ffff) * 4 + ((a >> 29) & 3)
        if page >= 1 << 20:
            page -= 1 << 21
        offset = (load >> 10) & 0xfff
        target = ((section[0]+i) & ~4095) + 4096*page + 8*offset
        if target == slots[1][0] and offset:
            struct.pack_into("<I", output, i+4, load - (1 << 10))
    return bytes(output)


def load_commands(data):
    """Compare all ordered loader inputs including LC_MAIN and segment protections."""
    count, size = struct.unpack_from("<II", data, 16)
    block = bytearray(view(data, 0, 32 + size))
    pos = 32
    uuids = 0
    for _ in range(count):
        command, length = struct.unpack_from("<II", block, pos)
        require(length >= 8 and pos + length <= len(block), "wrong load command bounds")
        if command == 0x1b:  # LC_UUID, the linker's unique build identifier
            require(length == 24 and any(block[pos+8:pos+24]), "invalid image UUID")
            block[pos+8:pos+24] = bytes(16)
            uuids += 1
        pos += length
    require(uuids == 1 and pos == len(block), "missing or duplicate image UUID")
    return sha(block)


def catalog(data):
    """Compare the two actool BOM layouts emitted here by 27A266a only."""
    require(data[:12] == b"BOMStore\0\0\0\1", "unknown asset catalog")
    offset, = struct.unpack_from(">I", data, 16)
    count, = struct.unpack_from(">I", data, offset)
    require(count in (528, 608), "changed asset inventory")
    blocks = [struct.unpack_from(">II", data, offset+4+8*i) for i in range(count)]
    contents = [view(data, pos, size) for pos, size in blocks]
    out = bytearray(data)
    # Appearance names/values are enumerated in a different order per build.
    # Preserve the ordered logical pairs, including the tree's actual lookup.
    require(contents[6][:12] == b"tree\0\0\0\1\0\0\0\7" and
            contents[7][:12] == b"\0\1\0\4" + bytes(8), "wrong appearance table")
    pairs = list(struct.iter_unpack(">II", contents[7][12:44]))
    require(sorted(pairs) == [(i+1, i) for i in range(8,16,2)], "invalid appearance references")
    for j, (val, key) in enumerate(pairs):
        struct.pack_into(">II", out, blocks[7][0]+12+8*j, 9+j*2, 8+j*2)
        for dest, src in ((8+2*j, key), (9+2*j, val)):
            start, size = blocks[dest]
            raw = contents[src]
            require(start == (16656 if count == 608 else 15968) + j*48 + (32 if dest%2 else 0) and
                    len(raw) <= (16 if dest%2 else 32), "unexpected appearance record")
            struct.pack_into(">I", out, offset+8+8*dest, len(raw))
            end = start + (16 if dest%2 else 32)
            require(not any(data[start+size:end]), "appearance padding")
            out[start:end] = raw.ljust(end-start, b"\0")
    # The facet indexes one of the same compiled variants. Compare ALL the
    # keys and payloads. Only those four icon group selectors may vary.
    icons = {b"AppIconDebug", b"AppIconRelease", b"AppIconReleaseThin", b"DocumentIcon"}
    for i, body in enumerate(contents):
        if body in icons:
            item = contents[i+1]
            require(len(item) == 18 and item[12] in (220, 245) and
                    {k[6] for k in contents if len(k) == 20 and k[4:6] == b"U\0"
                     and k[10:12] == item[-2:]} == {218, 220, 245}, "changed icon group")
            out[blocks[i+1][0]+12] = 0
            icons.remove(body)
        elif body.startswith(b"ISTC") and b"NSAppearanceNameSystem_" in body[40:168]:
            title = body[40:168].rstrip(b"\0")
            token = re.fullmatch(rb"((?:AppIconDebug|AppIconRelease(?:Thin)?|DocumentIcon)\d+x\d+"
                                 rb"_NSAppearanceNameSystem_)[A-F0-9]{8}-(?:[A-F0-9]{4}-){3}"
                                 rb"[A-F0-9]{12}-[1-9]\d{0,5}-[A-F0-9]{16}\.png", title)
            require(token, "unexpected icon rendition")
            start = blocks[i][0]+40
            out[start:start+128] = (token[1] + b"@.png").ljust(128, b"\0")
    require(not icons, "missing icon group")
    return sha(out)


def linked_code(data, bindings):
    sections, commands = image_tables(data)
    result = {"loadCommands": load_commands(data)}
    for key, section in sections.items():
        addr, size, start, _, _, _, flags, *_ = section
        body = b"" if flags & 0xff in (1, 12, 18) else view(data, start, size)
        if key in ("__TEXT/__stubs", "__TEXT/__objc_stubs"):
            body = normalized_stubs(data, sections, commands, section, body)
        if key == "__TEXT/__cstring":
            # Complete C strings only. Never rewrite a byte of executable code.
            body = b"\0".join(bindings.get(s, s) for s in body.split(b"\0"))
        result[key] = [addr, size, flags, sha(body)]
    for tag in (0x80000034, 0x80000033):  # dyld fixups and export trie
        if tag in commands:
            result[str(tag)] = sha(view(data, *struct.unpack_from("<II", data, commands[tag]+8)))
    table, count, strings, length = struct.unpack_from("<4I", data, commands[2] + 8)
    names = view(data, strings, length)
    nlist = bytearray()
    for i in range(count):
        start = table + i*16
        off, kind = struct.unpack_from("<IB", data, start)
        if kind & 0xe0:  # N_STAB records contain paths and object timestamps
            continue
        nlist.extend(names[off:names.index(b"\0", off)+1])
        nlist.extend(view(data, start+4, 12))
    result["symbols"] = sha(nlist)
    indirect, count = struct.unpack_from("<II", data, commands[11] + 56)
    result["indirect"] = sha(view(data, indirect, count * 4))
    require("__TEXT/__text" in result, "missing final instructions")
    return result


def require_linked(marker, obj, image):
    token = marker.encode() + b"\0"
    require(token in obj and token in image, "missing input-specific marker in object or linked image")


def compare_inputs(p, overlay, steps, original):
    from candidate import BUILD_STEPS, SOURCES, digest, read_at

    require(p.candidate and snapshot(p.products) == original.files, "unsealed candidate")
    build = (p.root / "build.log").read_text().splitlines()
    selectors = ("builtin-SwiftDriver -- ", "builtin-Swift-Compilation -- ",
                 "builtin-Swift-Compilation-Requirements -- ", " -Xlinker -reproducible ", " -x objective-c++ ")
    actual = [shlex.split(line) for line in build if any(v in line for v in selectors)]
    compiler = str(Path(SWIFT).with_name("clang"))
    probe = ["ExecuteExternalTool", compiler, "-v", "-E", "-dM", "-arch", "arm64", "-isysroot",
             XCODE + "/Platforms/MacOSX.platform/Developer/SDKs/MacOSX27.0.sdk",
             "-x", "objective-c++", "-c", "/dev/null"]
    require(len(actual) == 12 and actual.count(probe) == 1, "missing or additional compiler and linker commands")
    catalogs = [shlex.split(line) for line in build if line.strip().startswith(XCODE + "/usr/bin/actool ")]
    require(len(catalogs) == 4, "unexpected actool commands")
    drivers = [a for a in actual if a[0] == "builtin-SwiftDriver"]
    links = [a for a in actual if " -Xlinker -reproducible " in " " + " ".join(a) + " "]
    compile_paths = [shlex.split(line) for line in build if line.startswith("SwiftCompile normal arm64 /")]
    inter = p.derived / "Build/Intermediates.noindex/Shatl.build/Debug"

    def relative(text):
        return text.replace(str(p.root), "$PRIVATE").replace(str(p.root)[8:], "$TMP").replace(p.identifier, "$BUNDLE")

    def norm(obj):
        return sha(relative(json.dumps(obj, sort_keys=True)).encode())

    def evidence(path):
        raw, stamp = read_at(p.derived, str(path.relative_to(p.derived)))
        current = (*stamp, sha(raw))
        require(overlay.intermediates.setdefault(str(path), current) == current, "changed " + path.name)
        return raw

    products = {name: (p.app / name).read_bytes() for name in IMAGES}
    app_key = "Contents/MacOS/Shatl.debug.dylib"
    test_key = PLUGIN + "/Contents/MacOS/ShatlTests"
    for marker in (b"_OBJC_CLASS_$_UNUserNotificationCenter", b"_OBJC_CLASS_$_SPUStandardUpdaterController",
                   b"URLSession", b"IOPMAssertionCreateWithName", b"libtorrent7sessionC"):
        require(marker not in products[test_key], "external backend in tests " + marker.decode())
    for literal in overlay.literals:
        require(literal + b"\0" in products[app_key], "unbound runtime profile")
    result = dict(kit=overlay.kit, overlay=overlay.overlaySHA, normalized=overlay.normalized,
                  fragments=digest(overlay.fragments), settings=norm(decode((p.root / "settings.log").read_bytes())),
                  drivers=norm(sorted(actual)), assetCompiler=norm(sorted(catalogs)),
                  flags=norm([steps[k]["args"] for k in BUILD_STEPS]),
                  native={k: v for k, v in overlay.native.items() if k != "products"},
                  plan=norm(plist(original.plan)), preSign=norm(plist((p.root / "before-signing.plist").read_bytes())),
                  effective=norm(p.rights), paths=sorted(original.files), inputs={}, objects={}, images={})
    for name, image_key in [("Shatl", app_key), ("ShatlTests", test_key)]:
        directory = inter / (name + ".build") / "Objects-normal/arm64"
        driver, = [a for a in drivers if option(a, "-module-name") == name]
        link, = [a for a in links if Path(option(a, "-o")).resolve() == p.app / image_key]
        output_file = directory / (name + "-OutputFileMap.json")
        link_file = directory / (name + ".LinkFileList")
        require(Path(option(driver, "-output-file-map")).resolve() == output_file and
                Path(option(link, "-filelist")).resolve() == link_file, "wrong map or link file")
        file_list = evidence(directory / (name + ".SwiftFileList")).decode().splitlines()
        mapping = decode(evidence(output_file))
        linked = evidence(link_file).decode().splitlines()
        require(set(mapping) == set(file_list) | {""} and len(mapping) == len(file_list)+1,
                "different output map sources")
        swift_objects = [str(directory / (Path(path).stem + ".o")) for path in file_list]
        require([str(Path(mapping[path]["object"]).resolve()) for path in file_list] == swift_objects,
                "unexpected Swift object path")
        additional = directory / "LibtorrentSessionBridge.o" if name == "Shatl" else p.app / app_key
        require(sorted(str(Path(v).resolve()) for v in linked) == sorted(swift_objects + [str(additional)]),
                "extra or missing linked object")
        require({str(Path(row[3]).resolve()) for row in compile_paths if row[6] == name}
                == {str(Path(line).resolve()) for line in file_list}, "different primary Swift files")
        require(len([row for row in compile_paths if row[6] == name]) == len(file_list), "duplicate primary")
        result["inputs"][name] = norm([file_list, mapping, linked])
        expected = set(SOURCES) if name == "Shatl" else {TEST_SOURCE}
        objects = []
        for rel in sorted(expected):
            source = p.source / rel
            item, = [line for line in file_list if Path(line).resolve() == source]
            require(item in mapping and "object" in mapping[item], "no output file for " + rel)
            made = Path(mapping[item]["object"]).resolve()
            require(made == directory / (source.stem + ".o") and
                    sum(Path(line).resolve() == made for line in linked) == 1, "unlinked object " + rel)
            matches = [line for line in compile_paths if Path(line[3]).resolve() == source]
            require(len(matches) == 1 and matches[0][4:] == ["(in", "target", name, "from", "project", "Shatl)"],
                    "wrong SwiftCompile target for " + rel)
            obj = evidence(made)
            require_linked(overlay.markers[rel], obj, products[image_key])
            require(all(value.encode() not in obj for path, value in overlay.markers.items() if path != rel),
                    "marker from other object " + rel)
            result["objects"][rel] = object_code(obj, overlay.bindings)
            objects.append(made)
        require(len(set(objects)) == len(expected), "object reused")
    for key, image in products.items():
        result["images"][key] = linked_code(image, overlay.bindings)
    clang, = [a for a in actual if a[0] == compiler and "objective-c++" in a]
    response, = [Path(v[1:]).resolve() for v in clang if v.startswith("@")]
    result["clang"] = norm(shlex.split(evidence(response).decode()))
    result["resources"] = {k: v[-1] for k, v in original.files.items()
                           if ("/Resources/" in k or k.endswith(("PkgInfo", ".abi.json", ".swiftdoc")))
                           and not k.endswith("Assets.car")}
    for k in original.files:
        if k.endswith("/Assets.car"):
            value = catalog((p.products / k).read_bytes())
            expected = ("6f2e92d5c37addfbb8bcbb9c11fd96d6d728a5ad7d4cc684d97c9dc029a93101"
                        if ".xctest/" in k else "ad0775be13bda1ba98ccf587a55348a26d52c4402f94f83456f05a069989833e")
            require(value == expected, "resource payload differs from G/H")
            result["resources"][k] = value
    require(snapshot(p.products) == original.files, "linked outputs changed during comparison")
    return result
