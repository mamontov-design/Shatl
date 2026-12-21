# SPDX-FileCopyrightText: 2026 Mamontov Design
# SPDX-License-Identifier: GPL-3.0-only
"""Construct one disposable arm64 Debug host from the audited Git object."""
from __future__ import annotations

from dataclasses import dataclass
import io
import json
import os
from pathlib import Path
import plistlib
import re
import stat
import tarfile
import xml.etree.ElementTree as ET

from verify_results import BASE, METHODS, SENTINEL, Incomplete, inventory, require, sha

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[2]
REVISION = "c59880b35b70b3eff5521dd70abcb83786740502"
ROLE = "Hosted-XCTest-Debug-NoNetwork"
TEST_ID = "mamontov.design.shatl.tests"
BUNDLE = "Debug/Shatl.app"
PLUGIN = "Contents/PlugIns/ShatlTests.xctest"
SANDBOX = "com.apple.security.app-sandbox"
READ = "com.apple.security.temporary-exception.files.absolute-path.read-only"
WRITE = "com.apple.security.temporary-exception.files.absolute-path.read-write"
MACH = "com.apple.security.temporary-exception.mach-lookup.global-name"
SERVICES = ["com.apple.testmanagerd", "com.apple.dt.testmanagerd.runner"]
CANARY = b"artificial sibling under S00, outside the one signed exception\n"
SESSION = b'{"s00_sentinel":true,"fixture":1}\n'
TEST_SOURCE = "Tests/ShatlLaunchModeTests.swift"


@dataclass(frozen=True)
class Probe:
    root: Path
    identifier: str
    candidate: bool = False

    def __post_init__(self):
        require(re.fullmatch(r"local\.shatls00\.probe[0-9a-f]{32}", self.identifier), "invalid probe ID")
        pattern = r"Shatl-S00-2\.[a-z0-9_]{8}" if self.candidate else r"Shatl-S00-1\.[a-z0-9_]+"
        require(self.root.parent == Path("/private/tmp") and re.fullmatch(pattern, self.root.name),
                "invalid probe root")

    @property
    def suite(self):
        return self.identifier + ".settings"

    @property
    def source(self):
        return self.root / "source"

    @property
    def derived(self):
        return self.root / "DerivedData"

    @property
    def products(self):
        return self.derived / "Build/Products"

    @property
    def app(self):
        return self.products / BUNDLE

    @property
    def profile(self):
        return self.root / "Profile"

    @property
    def info(self):
        return dict(S00Role=ROLE, S00Run=self.identifier, S00Profile=str(self.profile), S00Suite=self.suite)

    @property
    def environment(self):
        return dict(SHATL_TEST_STORAGE_ROOT=str(self.profile), SHATL_TEST_USER_DEFAULTS_SUITE=self.suite,
                    S00_RUN_ID=self.identifier, TERM="dumb")

    @property
    def rights(self):
        return {SANDBOX: True, MACH: list(SERVICES), WRITE: [str(self.profile) + "/"]}


def identity(path, *, directory=False, private=False):
    try:
        info = path.lstat()
    except FileNotFoundError as error:
        raise Incomplete("missing " + path.name) from error
    kind = stat.S_ISDIR(info.st_mode) if directory else stat.S_ISREG(info.st_mode) and info.st_nlink == 1
    require(kind and info.st_uid == os.getuid() and path.resolve() == path,
            f"unsafe path, owner or link: {path.name}")
    require(not private or not info.st_mode & 0o077, f"not private: {path.name}")
    return info.st_dev, info.st_ino, info.st_mode


def snapshot(folder, private=False):
    """No untrusted manifest paths. Check each entry before reading its contents."""
    device = identity(folder, directory=True, private=private)[0]
    result = {}

    def visit(parent):
        for path in parent.iterdir():
            directory = stat.S_ISDIR(path.lstat().st_mode)
            stamp = identity(path, directory=directory, private=private)
            require(stamp[0] == device, "unexpected mount")
            key = str(path.relative_to(folder))
            if directory:
                visit(path)
            else:
                result[key] = (*stamp, sha(path.read_bytes()))

    visit(folder)
    return result


def unpack(probe, archive):
    require(BASE["revision"] == REVISION and sha(archive) == BASE["archiveSHA256"] ==
            "091cf29a137ffcbae54d6be92b4e93b18acff5f303496d2c7b106704eeb00a53",
            "unreviewed source archive")
    identity(probe.source, directory=True, private=True)
    require(not any(probe.source.iterdir()), "used source folder")
    originals = {}
    with tarfile.open(fileobj=io.BytesIO(archive), mode="r:") as tar:
        for item in tar:
            path = probe.source / item.name
            require(probe.source in path.parents and ".." not in path.parts and
                    (item.isfile() or item.isdir()), "unexpected archive entry")
            if item.isdir():
                path.mkdir()
            else:
                body = tar.extractfile(item).read()
                # Never put the ordinary tests in the synchronized test folder.
                if item.name.startswith("Tests/"):
                    if path.stem in {m.split("/")[1] for m in METHODS[8:]}:
                        originals[path.stem] = body.decode()
                    continue
                with path.open("xb") as output:
                    output.write(body)
                require(path.read_bytes() == body, "archive extraction mismatch")
    return originals


def configure_project(source):
    project = source / "Shatl.xcodeproj"
    pbx = project / "project.pbxproj"
    text = pbx.read_text()
    start = text.index("/* Begin XCRemoteSwiftPackageReference section */")
    end = "/* End XCSwiftPackageProductDependency section */"
    text = text[:start] + text[text.index(end) + len(end):]
    text = "".join(line for line in text.splitlines(True) if "Sparkle" not in line)
    require(not any(key in text for key in ("50B0000", "XCRemoteSwift", "PBXShellScript", "Sparkle")),
            "external code in temporary project")
    pbx.write_text(text)
    (project / "project.xcworkspace/xcshareddata/swiftpm/Package.resolved").unlink()
    scheme = project / "xcshareddata/xcschemes/Shatl.xcscheme"
    tree = ET.parse(scheme)
    tree.find("BuildAction").set("parallelizeBuildables", "NO")
    tree.find("TestAction").set("shouldUseLaunchSchemeArgsEnv", "NO")
    testables = tree.find("TestAction/Testables")
    for test in list(testables):
        if test.find("BuildableReference").get("BlueprintName") == "ShatlTests":
            test.set("parallelizable", "NO")
        else:
            testables.remove(test)
    require(len(testables) == 1, "testable count")
    tree.write(scheme, encoding="UTF-8", xml_declaration=True)


def change(text, anchor, replacement, count=1):
    require(text.count(anchor) == count, "instrumentation anchor: " + anchor[:80])
    return text.replace(anchor, replacement)


def declarations(text):
    pairs = []
    classes = re.findall(r"^final class (\w+): XCTestCase \{(.*?)^\}", text, re.M | re.S)
    for name, body in classes:
        pairs += ["ShatlTests/" + name + "/" + method
                  for method in re.findall(r"^\s*func (test\w+)\(\)", body, re.M)]
    inventory(pairs, "test source")
    require(len(re.findall(r"\bfunc\s+test\w+\(", text)) == len(METHODS) and
            not any(v in text for v in ("XCTSkip", "XCTExpectFailure", "NSOpenPanel", "NSWorkspace", "NWListener")),
            "extra test or uncontrolled operation")
    return pairs


def prepare_tests(source, originals, overlay=None):
    # Read the selected bodies and closures from the unmodified archive.
    def fragment(text, start, end):
        require(text.count(start) == 1, "ambiguous source fragment: " + start)
        i = text.index(start)
        return text[i:text.index(end, i)].rstrip()

    current = "import AppKit\nimport Darwin\nimport SwiftUI\nimport XCTest\n@testable import Shatl\n"
    bodies = []
    for name, original in sorted(originals.items()):
        current += "\n@MainActor\nfinal class " + name + ": XCTestCase {\n"
        for method in METHODS[8:]:
            if method.split("/")[1] == name:
                body = fragment(original, "    func " + method.split("/")[-1] + "() {", "\n    }") + "\n    }"
                current += body + "\n"
                bodies.append(body)
        current += "}\n"
    tests = (HERE / "HostedIsolationTests.swift.in").read_text()
    about = (source / "App/UI/Views/Settings/About/AboutSettingsTab.swift").read_text()
    recovery = (source / "App/UI/Views/Main/SessionLoadBlockingView.swift").read_text()
    desktop = (source / "App/Startup/DesktopApplication.swift").read_text()
    main = (source / "App/UI/Views/Main/MainWindowView.swift").read_text()
    if overlay:
        tests = candidate_tests(source, tests, overlay)
    for key, text, first, last in [
        ("CHECK", about, 'ShatlButton(\n                        localizedTitle: "settings.about.check_updates"', "\n                }"),
        ("AUTO", about, 'SettingsToggleRow(\n                    localizedTitle: "settings.about.check_for_updates_automatically"', "\n\n                SettingsParameterDivider()"),
        ("INSTALL", about, 'SettingsToggleRow(\n                    localizedTitle: "settings.about.install_updates_automatically"', "\n            }"),
        ("RECOVER", recovery, 'MessageBlockPrimaryButton(\n            title: L10n.string("settings.about.check_updates"', "\n    }"),
        ("UPDATER", desktop, "UpdateController(\n                startingUpdater: launchMode == .live", "\n        )"),
        ("APPEAR", main, "            store.bootstrapRuntimeState()", "\n        }\n        .onDisappear"),
        ("PRESENTATION", main, "            guard presentation.isPresented else { return }", "\n        }\n        .onChange(of: currentStage"),
        ("AUTH", main, "    private func requestNativeNotificationAuthorizationIfNeeded() {", "\n\n}"),
    ]:
        if overlay and key == "UPDATER":
            continue
        value = fragment(text, first, last)
        if overlay:
            require(value and text.count(value) == 1, "ambiguous candidate handler " + key)
            overlay.fragments[key] = sha(value.encode())
        tests = change(tests, "@" + key + "@", value)
    current += tests
    require(len(bodies) == 4 and all(current.count(body) == 1 for body in bodies), "original methods")
    declarations(current)
    (source / TEST_SOURCE).write_text(current)


def prepare(probe, archive, overlay=None):
    identity(probe.root, directory=True, private=True)
    require(not probe.derived.exists(), "used DerivedData")
    originals = unpack(probe, archive)
    require(probe.candidate == bool(overlay), "source selection mismatch")
    if overlay:
        overlay.overlay(probe)
    profile = probe.profile
    profile.mkdir(mode=0o700)
    for path in ("ApplicationSupport/Session", "Temp", "Downloads", "Control"):
        (profile / path).mkdir(parents=True, mode=0o700)
    (profile / "seal").write_text(probe.identifier)
    (profile / "events.tsv").touch(mode=0o600)
    (profile / SENTINEL).write_bytes(SESSION)
    (probe.root / "SiblingCanary").write_bytes(CANARY)
    (probe.root / "Probe.plist").write_bytes(plistlib.dumps(probe.info))
    (probe.root / "Probe.entitlements").write_bytes(plistlib.dumps(probe.rights))
    (probe.root / "methods.txt").write_text("\n".join(METHODS) + "\n")
    configure_project(probe.source)
    prepare_tests(probe.source, originals, overlay)
    template = (HERE / "HostObserver.swift.in").read_text()
    if overlay:
        template = candidate_observer(template)
    observer = template
    values = dict(BUNDLE=probe.identifier, ROOT=profile, SUITE=probe.suite,
                  WITNESS=probe.root / "SiblingCanary", ORIGIN=probe.app,
                  INODE=profile.stat().st_ino, DEVICE=profile.stat().st_dev,
                  JOURNAL=(profile / "events.tsv").stat().st_ino)
    for key, value in values.items():
        require("@" + key + "@" in observer, "missing build binding " + key)
        if overlay and type(value) is int:
            value = f"{value:020d}"
        observer = observer.replace("@" + key + "@", str(value))
    instrument(probe.source, observer, overlay)
    if overlay:
        return finish_candidate(probe, overlay, observer, template)
    manifest = snapshot(probe.source)
    # Bind the entire prepared tree, including both templates and all redirected
    # services. Only the per-run literals inside the observer can vary.
    updater = "App/Integrations/UpdateController.swift"
    normalized = {name: value[-1] for name, value in manifest.items()}
    text = change((probe.source / updater).read_text(), observer, template)
    normalized[updater] = sha(text.encode())
    require(sha(json.dumps(normalized, sort_keys=True).encode()) ==
            "03884b3b30207b7a4ee0d3f2b1f91f5cbbf5b35ce6833f856352b5b501742f01",
            "unreviewed instrumented source")
    (probe.root / "inputs.json").write_text(json.dumps(manifest, indent=2, sort_keys=True))
    return manifest


def instrument(src, observer, overlay=None):
    """Only transform the pinned archive. Do not change LaunchMode or the live decision."""
    def replace(rel, old, new, count=1):
        path = src / rel
        path.write_text(change(path.read_text(), old, new, count))

    def insert(rel, anchor, text, count=1):
        replace(rel, anchor, anchor + "\n" + text, count)

    def region(rel, first, following, substitute):
        path = src / rel
        text = path.read_text()
        require(text.count(first) == text.count(following) == 1, "ambiguous " + first)
        path.write_text(text[:text.index(first)] + substitute + text[text.index(following):])

    def hit(rel, anchor, event, indent=8):
        insert(rel, anchor, " " * indent + f'S00.hit("{event}")')

    def deny(rel, anchor, event):
        insert(rel, anchor, f'        S00.deny("{event}")')

    updater = "App/Integrations/UpdateController.swift"
    replace(updater, "import Sparkle", observer)
    if overlay:
        replace(updater, "    init(configuration: Configuration) {",
                '    let s00Owner: String\n    init(configuration: Configuration, s00Owner: String) {\n'
                '        self.s00Owner = s00Owner\n        S00.hit("controller.init.\\(configuration)", owner: s00Owner)')
        replace(updater, "            userDriverDelegate: nil", "            userDriverDelegate: nil, s00Owner: s00Owner")
    else:
        hit(updater, "    init(startingUpdater: Bool = true) {", r"controller.init.\(startingUpdater)")
        insert(updater, "            standardUpdaterController.startUpdater()\n        }",
               "        S00.installed(self, backend: updater, start: startingUpdater)")
    for prop, label, target in [
        ("canCheckForUpdates", "check", "canCheckForUpdates"),
        ("automaticallyChecksForUpdates", "automatic", "automaticallyChecksForUpdates"),
        ("automaticallyDownloadsUpdates", "downloads", "automaticallyInstallsUpdates"),
        ("allowsAutomaticUpdates", "permits", "allowsAutomaticUpdates"),
    ]:
        read = f"        {target} = updater.{prop}\n"
        replace(updater, read, f'        S00.hit("binding.read.{label}")\n' + read)
        assignment = f"                self?.{target} = value\n"
        subscribe = "            }\n            .store(in: &cancellables)"
        replace(updater, assignment + subscribe,
                assignment + f'                S00.hit("binding.sink.{label}")\n' +
                subscribe + f'\n        S00.hit("binding.subscribed.{label}")')
    hit(updater, "func checkForUpdates() {", "route.check")
    hit(updater, "func setAutomaticallyChecksForUpdates(_ isEnabled: Bool) {", "route.automatic")
    hit(updater, "func setAutomaticallyInstallsUpdates(_ isEnabled: Bool) {", "route.downloads")

    entry = "App/Startup/ApplicationEntryPoint.swift"
    insert(entry, "    static func main() {", "        S00.requireTestHost()")
    hit(entry, "        guard usesSingleInstanceLock(LaunchMode.current) else {", "lock.bypass", 12)
    insert(entry, "        if LaunchMode.current == .performanceBench {", '            S00.deny("bench")')
    replace(entry, "let defaults = UserDefaults.standard", 'let defaults = S00.fakeDefaults("bench.defaults")')
    deny(entry, "    private static func presentUnavailableFolder(_ directory: URL, errorCode: Int32) {",
         "alert.unavailable")
    desktop = "App/Startup/DesktopApplication.swift"
    hit(desktop, "        let launchMode = LaunchMode.current", r"desktop.init.\(launchMode)")
    hit(desktop, "        if launchMode != .live {", "desktop.preview.selected", 12)
    insert(desktop, "        if LaunchMode.current != .unitTestHost && delegate.canStartMainWindow {",
           '            let _ = S00.hit("main.content")')
    replace(desktop, "        } else {\n            Color.clear",
            '        } else {\n            let _ = S00.hit("main.gate.empty")\n            Color.clear')
    runtime = "App/Startup/RuntimeEnvironment.swift"
    live = "notifications: MacNotificationCenterAccess?" if overlay else ""
    deny(runtime, "static func live(" + live + ") -> RuntimeEnvironment {", "runtime.live")
    deny(runtime, "static var liveDirectories: DataDirectories {", "runtime.directories")
    deny(runtime, "static var livePreferencesStore: PreferencesStore {", "runtime.preferences")
    preview = "App/Startup/PreviewEnvironment.swift"
    insert(preview, "        let directories = isolatedDirectories ?? DataDirectories.preview",
           '        S00.scoped(directories.applicationSupportURL, event: isolatedDirectories == nil ? "preview.store" : "preview.control")\n'
           '        S00.scoped(directories.cachesURL, event: "preview.cache")')
    replace(preview, "let baseURL = FileManager.default.temporaryDirectory", "let baseURL = S00.previewBase()")

    # Redirect all implicit inputs exercised by the preview store and offscreen controls.
    replace("App/Core/Preferences/Preferences.swift", "if let homePath = resolvedRealUserHomePath() {",
            "if let homePath = Optional(S00.fakeHome()) {")
    prefs = "App/Core/Preferences/PreferencesStore.swift"
    replace(prefs, "userDefaults: UserDefaults = .standard", 'userDefaults: UserDefaults = S00.fakeDefaults("prefs.standard")')
    hit(prefs, "        self.userDefaults = userDefaults", "prefs.init")
    hit(prefs, "func load() -> Preferences {", "prefs.load")
    hit(prefs, "func save(_ preferences: Preferences) {", "prefs.save")
    hit(prefs, "func acceptFileSharingNotice() {", "prefs.accept")
    replace(prefs, "        userDefaults.bool(forKey: fileSharingNoticeKey)",
            '        S00.hit("prefs.notice")\n        return userDefaults.bool(forKey: fileSharingNoticeKey)')
    accent = "App/UI/Styles/AccentState.swift"
    replace(accent, "defaults: UserDefaults = .standard", 'defaults: UserDefaults = S00.fakeDefaults("accent.standard")')
    replace(accent, '        (defaults.object(forKey: "AppleAccentColor") as? NSNumber)?.intValue == -1',
            '        S00.hit("accent.graphite")\n        return false')
    region(accent, "    private static func resolveIsUsingAppAccent()", "    private static func colorsMatch(",
           """    private static func resolveIsUsingAppAccent() -> Bool {
        S00.hit("accent.app")
        return true
    }
    private static func resolveSystemAccentColor() -> Color {
        S00.hit("accent.system")
        return .blue
    }
""")
    deny("App/Integrations/Dock/DockIconAppearance.swift", "    static func current() -> Self {", "dock.preferences")
    dock = "App/Integrations/Dock/DockSpeedBadgeController.swift"
    deny(dock, "    func connect(to store: AppStore) {", "dock.connect")
    deny(dock, "    func show(_ state: DockSpeedBadgeState) {", "dock.show")
    menu = "App/Integrations/MenuBarSpeedController.swift"
    deny(menu, "    private func installItemIfNeeded() {", "menu.install")
    replace("App/Core/Persistence/DataDirectories.swift", "        let baseURL = fileManager.urls(",
            '        S00.deny("directory.fallback")\n        let baseURL = fileManager.urls(', 2)
    insert("App/Core/Lifecycle/SingleInstanceLock.swift",
           "    static func acquire(in directoryURL: URL, bundlePath: String = Bundle.main.bundlePath) -> AcquireResult {",
           '        S00.scoped(directoryURL, event: "lock.attempt")')

    # Preserve the delegate, main run loop and command routes. Replace OS endpoints.
    delegate = "App/Lifecycle/ApplicationDelegate.swift"
    insert(delegate, "    func applicationDidFinishLaunching(_ notification: Notification) {",
           ('        let s00Owner = S00.owner(self)\n        S00.hit("delegate.finish.begin", owner: s00Owner)'
            if overlay else '        S00.hit("delegate.finish.begin")\n        S00.desktopDelegate = self'))
    hit(delegate, "        NSWindow.allowsAutomaticWindowTabbing = false", r"delegate.noticePassed.\(canStartMainWindow)")
    hit(delegate, "            NSApplication.shared.windows.forEach(Self.configureWindowChrome)", "delegate.chrome.done", 12)
    hit(delegate, "    func requestAutomaticQuit() {", "quit.request")
    hit(delegate, "        TerminationRequestDispatcher.schedule { [weak self] in", "quit.dispatch", 12)
    deny(delegate, "    private func receiveOpened(_ urls: [URL]) -> Bool {", "external.open")
    deny(delegate, "        guard !store.hasAcceptedFileSharingNotice else { return true }", "notice.show")
    if not overlay:
        for path, count in [(delegate, 1), ("App/Integrations/Notifications/MacTorrentUserEventNotifier.swift", 3),
                            ("App/Integrations/Notifications/MacNotificationAuthorizationRequester.swift", 1)]:
            replace(path, "UNUserNotificationCenter.current()", "S00NotificationCenter.current()", count)
    secondary = "App/Startup/SecondaryInstance.swift"
    for path, count in [(delegate, 2), (secondary, 2), (menu, 1)]:
        replace(path, "NSApp.terminate(nil)", 'S00.hit("quit.terminal")', count)
    deny(secondary, "    static func run(handoff: SecondaryInstanceHandoff) -> Never {", "secondary")
    deny("App/Lifecycle/Relauncher.swift", "    static func relaunch() async {", "relaunch")
    replace("App/Core/Filesystem/OriginalTorrent/OriginalTorrentRemoval.swift",
            "        _ = try FileManager.default.trashItem(at: url, resultingItemURL: nil)", '        S00.deny("trash")')
    deny("App/Core/Diagnostics/DiagnosticLogger.swift",
         "    private func appendLine(_ line: String, force: Bool) {", "diagnostic.write")
    region("App/Core/Lifecycle/IdleSleepController.swift", "    static func live() -> IdleSleepController {",
           "    static func needsWakefulness(", """    static func live() -> IdleSleepController {
        S00.hit("power.factory")
        return IdleSleepController {
            S00.hit("power.acquire")
            return IdleSleepLease { S00.hit("power.release") }
        }
    }

""")
    network = "App/Core/Networking/PhysicalNetworkMonitor.swift"
    deny(network, "    func start(onChange: @escaping @Sendable () -> Void) {", "network.monitor")
    deny(network, "    static func readCurrentNetwork() -> PhysicalNetwork? {", "network.registry")
    replace("App/Core/Networking/NetworkReachability.swift", "let monitor = NWPathMonitor()",
            'S00.deny("network.reachability")\n            let monitor = NWPathMonitor()', 2)
    replace("App/Integrations/MacDeviceSymbol.swift", "    static func current() async -> String { await cached.value }",
            '    static func current() async -> String { S00.hit("device.lookup"); return fallback }')

    store = "App/Core/State/AppStore.swift"
    insert(store, "        let resolvedPreferences = preferences ?? preferencesStore?.load() ?? .defaultValue", r"""        S00.hit("store.init.loaded.\(resolvedHasLoadedInitialSession)")
        if preferencesStore != nil { S00.hit("store.hasPreferences") }
        if usageTelemetrySender != nil { S00.hit("store.hasSender") }
        if idleSleepController != nil { S00.hit("store.hasPower") }
        if userEventNotifier != nil || userEventBadgeDisplay != nil { S00.hit("store.hasNotifier") }""")
    insert(store, "        usageTelemetryRuntime.startWeekMonitor()",
           '        if S00.desktopStore == nil { S00.desktopStore = self }\n        S00.hit("store.ready")')
    insert(store, "    func bootstrapRuntimeState() {", "        if S00.stopBootstrap() { return }")
    insert(store, "    func loadAutomaticQuitReceipt() async {", '        if S00.notAllowed("receipt.load") { return }')
    deny(store, "    private func startRuntimeLoop() {", "runtime.loop")
    session = "App/Core/Persistence/Session/SessionStore.swift"
    insert(session, "    func load(expectsExistingSession: Bool = false) async -> SessionLoadResult {",
           '        S00.scoped(directories.applicationSupportURL, event: "session.load")')
    deny(session, "    func reconcileOrphanedArtifacts() async -> SessionSaveOutcome {", "session.cleanup")
    write = "            try writeSessionData(data, directories.sessionSnapshotURL)"
    replace(session, write, '            S00.scoped(directories.sessionSnapshotURL, event: "session.write")\n' + write)
    insert(session, "        self.directories = directories",
           '        S00.scoped(directories.applicationSupportURL, event: "session.init")')
    telemetry = "App/Core/Telemetry/UsageTelemetryRuntimeCoordinator.swift"
    hit(telemetry, "    func recordLaunchIfNeeded() {", "telemetry.consider")
    hit(telemetry, "    func startWeekMonitor() {", "telemetry.checkMonitor")
    hit(telemetry, "        guard usageTelemetryCoordinator != nil, usageTelemetrySender != nil else { return }",
        "telemetry.armMonitor")
    insert(telemetry, "        usageTelemetrySendTask = Task { [weak self, usageTelemetrySender] in",
           '            S00.hit("telemetry.task")\n            defer { S00.hit("telemetry.task.done") }')
    insert(telemetry, "        usageTelemetryWeekMonitorTask = Task { [weak self] in",
           '            S00.hit("telemetry.monitor")\n            defer { S00.hit("telemetry.monitor.done") }')
    hit(telemetry, "    deinit {", "telemetry.deinit")
    for signature, event in [
        ("loadState() throws -> UsageTelemetryState?", "read"),
        ("saveState(_ state: UsageTelemetryState) throws", "write"),
        ("writeInspectablePayload(_ payload: UsageTelemetryPayload) throws", "payload"),
        ("readInspectablePayload() throws -> UsageTelemetryPayload?", "inspect"),
        ("deleteState() throws", "erase"), ("deleteInspectablePayload() throws", "erasePayload"),
    ]:
        insert("App/Core/Telemetry/UsageTelemetryStore.swift", "    func " + signature + " {",
               f'        S00.scoped(telemetryDirectoryURL, event: "telemetry.{event}")')
    region("App/Core/Telemetry/UsageTelemetrySender.swift", "nonisolated struct UsageTelemetryEndpoint {",
           "nonisolated enum UsageTelemetrySendError:", """final class UsageTelemetryHTTPSender: UsageTelemetrySending, @unchecked Sendable {
    nonisolated init() { S00.hit("telemetry.sender") }
    nonisolated func send(_ payload: UsageTelemetryPayload) async throws {
        S00.hit("telemetry.send")
        guard payload.installID == "synthetic-s00" else { S00.deny("unexpected.payload"); return }
    }
}

""")

    # Keep the actual settings-pack builder. Remove boot, including the native
    # session factory and the resource-limit change, before compilation.
    bridge = "App/EngineShim/LibtorrentSessionBridge.mm"
    insert(bridge, '#import "LibtorrentSessionBridge.h"', 'extern "C" void S00BridgeNote(const char *);')
    insert(bridge, "- (instancetype)initWithResumeDataDirectoryURL:(NSURL *)resumeDataDirectoryURL {",
           '    S00BridgeNote("engine.construct");')
    shutdown = "- (void)shutdownWithTimeout:(NSTimeInterval)timeout {"
    boot = "- (BOOL)boot:(NSError * _Nullable __autoreleasing *)error {"
    region(bridge, boot, shutdown, boot + """
    S00BridgeNote("engine.boot.attempt");
    auto pack = LTMakeSessionSettingsPack(_performanceProfile, 4096, _portForwardingEnabled, NO);
    char result[80];
    snprintf(result, sizeof(result), "engine.pack.%d%d%d%d",
             pack.get_bool(lt::settings_pack::enable_dht), pack.get_bool(lt::settings_pack::enable_lsd),
             pack.get_bool(lt::settings_pack::enable_upnp), pack.get_bool(lt::settings_pack::enable_natpmp));
    S00BridgeNote(result);
    if (error != nullptr) *error = LTMakeError(ShatlLibtorrentErrorCodeSessionNotBooted, @"S00: no session");
    S00BridgeNote("engine.boot.refused");
    return NO;
}

""")
    insert(bridge, shutdown, '    S00BridgeNote("engine.shutdown");')
    if overlay:
        instrument_candidate(src, replace, insert, deny)
    compiled = "\n".join(p.read_text() for p in (src / "App").rglob("*") if p.suffix in (".swift", ".mm"))
    for token in ("import Sparkle", "std::make_unique<lt::session>", "UNUserNotificationCenter.current()",
                  "NSApp.terminate(nil)", ".trashItem(at:", "IOPMAssertionCreateWithName(",
                  "shatl-telemetry.mamontov-design.workers.dev", "URLSession.shared", "NWListener("):
        require(token not in compiled, "unsafe backend: " + token)


def span(text, first, last):
    require(text.count(first) == text.count(last) == 1 and text.index(first) < text.index(last),
            "ambiguous block " + first[:60])
    return text[text.index(first):text.index(last)]


def wiring(texts):
    """Exact connections also cover paths forbidden to execute (in particular live())."""
    from candidate import DESKTOP, RUNTIME, MAIN, UPDATER, NOTIFIER, ACCESS, DELEGATE
    desktop, runtime, delegate = texts[DESKTOP], texts[RUNTIME], texts[DELEGATE]

    def expression(text, before, after):
        require(text.count(before) == 1, "missing or ambiguous binding " + before)
        right = text.split(before)[1]
        expr, end, _ = right.partition(after)
        require(end and expr and "\n" not in expr, "wrong expression boundary " + before)
        return expr

    parts = {
        "SERVICES": expression(desktop, "        let services = ", "\n        self.services = services"),
        "UPDATER": expression(desktop, "_updaterController = StateObject(\n            wrappedValue: ", "\n        )"),
        "RUNTIME_INPUT": expression(desktop, "let environment = RuntimeEnvironment.live(notifications: ", ")\n"),
        "NOTIFIER": expression(runtime, "            userEventNotifier: ", ",\n"),
        "BADGE": expression(runtime, "            userEventBadgeDisplay: ", ",\n"),
        "REGISTER": expression(delegate, "self.init(notificationCenter: ", ")\n"),
        "INITIAL_FLAG": "@State private var didRequestNativeNotificationAuthorization = " + expression(
            texts[MAIN], "    @State private var didRequestNativeNotificationAuthorization = ", "\n"),
        "WINDOW": expression(desktop, "private var mainWindowContent: some View {\n        ", "\n            .environment("),
    }
    require(parts == dict(SERVICES="DesktopServices(for: launchMode)",
                          UPDATER="UpdateController(configuration: services.updates)",
                          RUNTIME_INPUT="services.notifications",
                          NOTIFIER="MacTorrentUserEventNotifier(center: notifications)",
                          BADGE="MacTorrentUserEventBadgeDisplay(center: notifications)",
                          REGISTER="services.notifications",
                          INITIAL_FLAG="@State private var didRequestNativeNotificationAuthorization = false",
                          WINDOW="MainWindowView(notificationAuthorization: services.notificationAuthorization)"),
            "unexpected service composition")
    for text, needle, count in [
        (desktop, "let launchMode = LaunchMode.current", 1),
        (desktop, ".environmentObject(updaterController)", 2),
        (desktop, "userEventNotifier: environment.userEventNotifier,", 1),
        (desktop, "userEventBadgeDisplay: environment.userEventBadgeDisplay,", 1),
        (desktop, "@NSApplicationDelegateAdaptor(ApplicationDelegate.self)", 1),
        (delegate, "let services = DesktopServices(for: LaunchMode.current)", 1),
        (delegate, "notificationCenter.current().delegate = receiver", 1),
        (texts[MAIN], "init(notificationAuthorization: MacNotificationAuthorizationRequester? = nil)", 1),
        (texts[MAIN], "requestNativeNotificationAuthorizationIfNeeded()", 3),
        (texts[ACCESS], "UNUserNotificationCenter.current()", 1),
        (texts[NOTIFIER], "guard let center else { return }", 3),
        (texts[NOTIFIER], "center.current()", 3),
        (texts[UPDATER], "SPUStandardUpdaterController(", 1),
        (texts[UPDATER], "standardUpdaterController.startUpdater()", 1),
        (runtime, "case .unitTestHost:\n            updates = .inert\n            notifications = nil", 1),
        (runtime, "case .live:\n            updates = .active\n            notifications = MacNotificationCenterAccess()", 1),
        (runtime, "notifications.map { MacNotificationAuthorizationRequester(center: $0) }", 1),
    ]:
        require(text.count(needle) == count, "missing production connection " + needle)
    return parts


def candidate_tests(source, original, overlay):
    from candidate import SOURCES
    parts = wiring({k: (source / k).read_text() for k in SOURCES})
    overlay.fragments.update({k: sha(v.encode()) for k, v in parts.items()})
    start = original[:original.index("    private func exercise(")].rstrip()
    start = change(start, 'case "un.delegate":', 'case "un.current": totals["center",default:0] += 1\n'
                   '            case let x where x.hasPrefix("binding.sink."): totals["delivery",default:0] += 1\n'
                   '            case "un.delegate":')
    start = change(start, '("un.delegate","systemDelegate"),',
                   '("un.delegate","systemDelegate"),\n            ("un.current","center"),("binding.sink.check","delivery"),')
    start = change(start, 'XCTAssertNotNil(S00.desktopUpdate,"No SwiftUI controller observed")',
                   'inert(try XCTUnwrap(S00.desktopUpdate))\n        XCTAssertFalse(delegate.s00Registered)\n'
                   '        XCTAssertEqual(S00.count("controller.attached"), 1)')
    start = change(start, "    private func model(_ launchMode: LaunchMode) -> UpdateController {\n        @UPDATER@",
                   "    private func model(_ launchMode: LaunchMode) -> UpdateController {\n"
                   '        let services = ' + parts["SERVICES"] + '\n'
                   '        return S00.installed(' + parts["UPDATER"][:-1] + ', s00Owner: "live"))')
    start = change(start, "PreferencesStore(userDefaults: suite)", 'PreferencesStore(userDefaults: suite, s00Owner: "session")')
    start = change(start, "PreferencesStore(userDefaults: cold)", 'PreferencesStore(userDefaults: cold, s00Owner: "session")')
    power = span(original, "        let lease = IdleSleepController.live()", "\n    }\n\n    func test05")
    power = change(power, "IdleSleepController.live()", 'IdleSleepController.live(s00Owner: "system")')
    other = span(original, "    func test05", "    func test08").rstrip()
    other = change(other, "sender: UsageTelemetryHTTPSender(),", 'sender: UsageTelemetryHTTPSender(s00Owner: "stats"),')
    other = change(other, "weekCheckInterval: .seconds(3600))", 'weekCheckInterval: .seconds(3600), s00Owner: "stats")')
    other = change(other, "        for _ in 0..<2 {", '        inert(host)\n        for _ in 0..<2 {\n'
                   '            let reached = S00.count("about.bound")')
    other = change(other, '            S00.hit("view.about.measured")',
                   '            XCTAssertGreaterThan(S00.count("about.bound"), reached)\n            S00.hit("view.about.measured")')
    other = change(other, '        S00.hit("view.recovery.measured")',
                   '        XCTAssertGreaterThan(S00.count("recovery.bound"), 0)\n        S00.hit("view.recovery.measured")')
    tests = (HERE / "CandidateIsolationTests.swift.in").read_text()
    for key, value in {"PROLOGUE": start, "POWER_AND_QUIT": power, "TELEMETRY_ENGINE_VIEWS": other,
                       "INITIAL_FLAG": parts["INITIAL_FLAG"].removeprefix("@State "),
                       "RUNTIME_INPUT": "let notifications = " + parts["RUNTIME_INPUT"],
                       **{k: parts[k] for k in ("NOTIFIER", "BADGE", "REGISTER", "WINDOW")}}.items():
        tests = change(tests, "@" + key + "@", value)
    return tests


def candidate_observer(original):
    common = original[:original.index("    static func stopBootstrap()")]
    common = change(common, 'static var events: [String] { journal.withLock { $0 } }',
                    'static var events: [String] { journal.withLock { $0 }.map { String($0.drop(while: { $0 != "." }).dropFirst()) } }')
    common = change(common, "static func hit(_ event: String) {",
                    'static func hit(_ name: String, owner: String = "base") {\n        let event = owner + "." + name')
    common = change(common, '        hit(event)\n        if !isScoped',
                    '        hit(event, owner: scopedOwner(url.path))\n        if !isScoped')
    for key, type_, count in [("DEVICE", "Int32", 3), ("INODE", "UInt64", 1), ("JOURNAL", "UInt64", 1)]:
        common = change(common, "@" + key + "@", type_ + '("S002' + key + ':@' + key + '@".suffix(20))!', count)
    fake = span(original, "@MainActor\nfinal class S00Sparkle:", "@MainActor\nfinal class SPUStandardUpdaterController")
    fake = change(fake, "    private var ready", "    let owner: String\n    init(owner: String) {\n"
                  "        self.owner = owner\n        super.init()\n    }\n    private var ready")
    fake, n = re.subn(r'S00\.hit\(("spu\.[^"]+")\)', r'S00.hit(\1, owner: owner)', fake)
    require(n == 8, "unattributed Sparkle properties")
    return common + change((HERE / "CandidateObserver.swift.in").read_text(), "@SPARKLE@", fake.rstrip())


def instrument_candidate(src, replace, insert, deny):
    from candidate import DESKTOP, RUNTIME, MAIN, UPDATER, NOTIFIER, ACCESS, DELEGATE, ABOUT, RECOVERY

    def attribute(path, event, owner="s00Owner", n=1):
        anchor = f'S00.hit("{event}")'
        replace(path, anchor, anchor[:-1] + ", owner: " + owner + ")", n)

    # This expression stays inside StateObject's escaping autoclosure.
    replace(DESKTOP, "UpdateController(configuration: services.updates)",
            'S00.installed(UpdateController(configuration: services.updates, s00Owner: "host"))')
    replace(DESKTOP, "wrappedValue: RuntimeEnvironment.previewStore()",
            "wrappedValue: S00.attached(RuntimeEnvironment.previewStore())")
    insert(DESKTOP, "        self.services = services",
           '        S00.hit("services.\\(services.updates).\\(services.notifications != nil)", owner: "host")')
    for label in ("check", "automatic", "downloads", "permits"):
        for event in ("read", "subscribed", "sink"):
            attribute(UPDATER, "binding." + event + "." + label)
        if label != "permits":
            attribute(UPDATER, "route." + label)
    insert(ABOUT, "    var body: some View {\n        VStack(spacing: 8) {\n            aboutWordmarkContainer",
           '            let _ = S00.hit("about.bound", owner: updaterController.s00Owner)')
    insert(RECOVERY, "        guard case .unsupportedVersion = issue else { return openEmptyListButton }",
           '        S00.hit("recovery.bound", owner: updaterController.s00Owner)')
    insert(MAIN, "struct MainWindowView: View {",
           "    var s00Authorization: MacNotificationAuthorizationRequester? { notificationAuthorization }")
    for path in (MAIN, TEST_SOURCE):
        source = '"host"' if path == MAIN else "origin"
        insert(path, "    private func requestNativeNotificationAuthorizationIfNeeded() {",
               f'        let source = {source}\n'
               '        S00.hit("window.handler", owner: source)')
        replace(path, "            _ = await notificationAuthorization.requestNativeAuthorization()",
                '            S00.hit("window.task.begin", owner: source)\n'
                '            defer { S00.hit("window.task.done", owner: source) }\n'
                '            _ = await notificationAuthorization.requestNativeAuthorization()')

    insert(DELEGATE, "        self.init(notificationCenter: services.notifications)",
           "        S00.attachDelegate(self)")
    insert(DELEGATE, "    private var notificationCenterDelegate: UserNotificationCenterDelegate?",
           """    var s00Registered: Bool { notificationCenterDelegate != nil || notificationCenter != nil }
    func s00Owns(_ center: S00NotificationCenter) -> Bool {
        center.hasDelegate && notificationCenterDelegate === center.delegate
    }""")
    insert(DELEGATE, "    func requestAutomaticQuit() {", "        let s00Owner = S00.owner(self)")
    for event in ("delegate.chrome.done", r"delegate.noticePassed.\(canStartMainWindow)",
                  "quit.request", "quit.dispatch"):
        attribute(DELEGATE, event)
    replace(DELEGATE, '            S00.hit("quit.terminal")\n        }\n    }\n    private var isPreparing',
            '            S00.hit("quit.terminal", owner: s00Owner)\n        }\n    }\n    private var isPreparing')
    replace(DELEGATE, "            sender.activate(ignoringOtherApps: true)",
            '            S00.hit("reopen.activate", owner: S00.owner(self))')
    replace(DELEGATE, "            sender.windows.first?.makeKeyAndOrderFront(nil)",
            '            S00.hit("reopen.front", owner: S00.owner(self))')
    deny(DELEGATE, "    private func leaveScreen() {", "quit.leave")
    deny(DELEGATE, "    private func deliverHeldOpens() {", "quit.deliverHeld")
    replace(DELEGATE, "            sender?.reply(toApplicationShouldTerminate: shouldTerminate)",
            '            _ = sender\n            S00.deny("quit.reply")')
    insert(DELEGATE, "            let receiver = notificationCenterDelegate ?? UserNotificationCenterDelegate()",
           '            S00.hit("receiver.live", owner: s00Owner)')

    # Only replace the platform type and the final factory call. In particular
    # retain the selected Optional, all guards, the original tasks and timeout.
    insert(ACCESS, "struct MacNotificationCenterAccess {", "    let s00Center = S00NotificationCenter()")
    replace(ACCESS, "func current() -> UNUserNotificationCenter {", "func current() -> S00NotificationCenter {")
    replace(ACCESS, "        UNUserNotificationCenter.current()", "        s00Center.current()")
    for method, event in [
        ("func notify(_ notification: TorrentUserNotification, badgeCount: Int) {", "notify"),
        ("func notifyBeforeTermination(_ notification: TorrentUserNotification, badgeCount: Int) async {", "exit"),
        ("func setBadgeCount(_ count: Int) {", "badge"),
    ]:
        insert(NOTIFIER, method, '        let source = center?.s00Center.owner ?? "inert"\n'
               f'        S00.hit("delivery.{event}", owner: source)')
    replace(NOTIFIER, "            let completion = Completion(continuation)",
            "            let completion = Completion(continuation, owner: source)")
    replace(NOTIFIER, "        init(_ continuation: CheckedContinuation<Void, Never>) { self.continuation = continuation }",
            """        let owner: String
        init(_ continuation: CheckedContinuation<Void, Never>, owner: String) {
            self.continuation = continuation
            self.owner = owner
        }""")
    replace(NOTIFIER, "        func finish() { continuation?.resume(); continuation = nil }",
            """        func finish() {
            if continuation != nil { S00.hit("exit.resume", owner: owner) }
            continuation?.resume()
            continuation = nil
        }""")
    replace(NOTIFIER, "\n                    completion.finish()",
            '\n                    S00.hit("exit.response", owner: source)\n                    completion.finish()')
    insert(NOTIFIER, "                try? await Task.sleep(for: .seconds(2))",
           '                S00.hit("exit.timer", owner: source)')
    for signature, event in [
        ("try await center.current().setBadgeCount(count)", "badge"),
        ("Self.request(for: notification, badgeCount: badgeCount)\n                )", "notify"),
    ]:
        insert(NOTIFIER, signature, f'                S00.hit("delivery.{event}.done", owner: source)')

    store = "App/Core/State/AppStore.swift"
    replace(store, '        if S00.desktopStore == nil { S00.desktopStore = self }\n        S00.hit("store.ready")',
            '        S00.hit("store.ready", owner: s00Origin)')
    replace(store, "if S00.stopBootstrap()", "if S00.stopBootstrap(self)")
    replace(store, "        self.usageTelemetryRuntime = UsageTelemetryRuntimeCoordinator(",
            "        let s00Origin = S00.scopedOwner(torrentArchiveStore.directories.applicationSupportURL.path)\n"
            "        self.usageTelemetryRuntime = UsageTelemetryRuntimeCoordinator(")
    replace(store, "            weekCheckInterval: usageTelemetryWeekCheckInterval\n",
            "            weekCheckInterval: usageTelemetryWeekCheckInterval, s00Owner: s00Origin\n")
    attribute(store, r"store.init.loaded.\(resolvedHasLoadedInitialSession)", "s00Origin")

    prefs = "App/Core/Preferences/PreferencesStore.swift"
    replace(prefs, '    init(userDefaults: UserDefaults = S00.fakeDefaults("prefs.standard")) {',
            '    private let s00Owner: String\n'
            '    init(userDefaults: UserDefaults = S00.fakeDefaults("prefs.standard"), s00Owner: String = "host") {\n'
            '        self.s00Owner = s00Owner')
    for name in ("init", "notice", "load", "save", "accept"):
        attribute(prefs, "prefs." + name)
    idle = "App/Core/Lifecycle/IdleSleepController.swift"
    replace(idle, "static func live() -> IdleSleepController {", 'static func live(s00Owner: String = "host") -> IdleSleepController {')
    for kind in ("factory", "acquire", "release"):
        attribute(idle, "power." + kind)

    telemetry = "App/Core/Telemetry/UsageTelemetryRuntimeCoordinator.swift"
    insert(telemetry, "final class UsageTelemetryRuntimeCoordinator {", "    nonisolated let s00Owner: String")
    replace(telemetry, "        weekCheckInterval: Duration\n    ) {",
            '        weekCheckInterval: Duration, s00Owner: String = "unknown"\n    ) {\n        self.s00Owner = s00Owner')
    for capture in ("[weak self, usageTelemetrySender]", "[weak self]"):
        replace(telemetry, "Task { " + capture + " in", "Task { " + capture[:-1] + ", s00Owner] in")
    for kind in ("consider", "checkMonitor", "armMonitor", "task", "task.done", "monitor", "monitor.done", "deinit"):
        attribute(telemetry, "telemetry." + kind)
    sender = "App/Core/Telemetry/UsageTelemetrySender.swift"
    replace(sender, '    nonisolated init() { S00.hit("telemetry.sender") }',
            '    nonisolated let s00Owner: String\n    nonisolated init(s00Owner: String = "host") {\n'
            '        self.s00Owner = s00Owner\n        S00.hit("telemetry.sender", owner: s00Owner)\n    }')
    attribute(sender, "telemetry.send")

    bridge = "App/EngineShim/LibtorrentSessionBridge.mm"
    replace(bridge, 'extern "C" void S00BridgeNote(const char *);',
            'extern "C" void S00BridgeNote(const char *, const char *);')
    for event in ('"engine.construct"', '"engine.boot.attempt"', 'result', '"engine.boot.refused"', '"engine.shutdown"'):
        url = "resumeDataDirectoryURL" if event == '"engine.construct"' else "_resumeDataDirectoryURL"
        replace(bridge, 'S00BridgeNote(' + event + ');', 'S00BridgeNote(' + event + ', ' + url + '.fileSystemRepresentation);')


def finish_candidate(p, overlay, observer, template):
    from candidate import (DESKTOP, RUNTIME, MAIN, UPDATER, ACCESS, NOTIFIER, DELEGATE, SOURCES,
                           digest, read_at)
    anchors = {
        DESKTOP: "        let launchMode = LaunchMode.current",
        RUNTIME: "    init(for mode: LaunchMode) {",
        MAIN: "    init(notificationAuthorization: MacNotificationAuthorizationRequester? = nil) {",
        UPDATER: "    init(configuration: Configuration, s00Owner: String) {",
        DELEGATE: "    init(notificationCenter: MacNotificationCenterAccess?) {",
        ACCESS: "    func requestNativeAuthorization() async -> Bool {",
        NOTIFIER: "    func notify(_ notification: TorrentUserNotification, badgeCount: Int) {",
        TEST_SOURCE: "    func test01ObserveActualHostedLaunch() async throws {",
    }
    # Substitute only exact literals inserted for this run. Read the files
    # back and prove that reverting the substitutions yields the reviewed tree.
    normalized = {}
    bound = {str(value): key for key, value in [
        ("ID", p.identifier), ("SUITE", p.suite), ("ORIGIN", p.app), ("ROOT", p.profile),
        ("SIBLING", p.root / "SiblingCanary"), ("DEVICE", "S002DEVICE:%020d" % p.profile.stat().st_dev),
        ("INODE", "S002INODE:%020d" % p.profile.stat().st_ino),
        ("JOURNAL", "S002JOURNAL:%020d" % (p.profile / "events.tsv").stat().st_ino)]}
    overlay.literals = {k.encode() for k in bound}
    overlay.bindings = {key.encode(): value.encode() for key, value in bound.items()}
    for name in (*overlay.overlaid, TEST_SOURCE):
        # Swift #filePath and Clang __FILE__ may use the exact /tmp alias.
        for base in (str(p.source), str(p.source)[8:]):
            overlay.bindings[(base + "/" + name).encode()] = ("SOURCE/" + name).encode()
    for name, anchor in anchors.items():
        source = read_at(p.source, name)[0].decode()
        value = sha(source.encode()) if name == TEST_SOURCE else overlay.overlaid[name]
        prefix = "S002:" + name + ":" + value + ":"
        marker = prefix + p.identifier
        overlay.markers[name] = marker
        overlay.bindings[marker.encode()] = prefix.encode() + b"@BUNDLE@"
        text = change(source, anchor, anchor + '\n        S00.linked("' + marker + '")')
        (p.source / name).write_text(text)
        checked = read_at(p.source, name)[0].decode()
        if name == UPDATER:
            checked = change(checked, observer, template)
        checked = change(checked, marker, prefix + "@BUNDLE@")
        require(p.identifier not in checked and str(p.root) not in checked and
                not re.search(r"@(CHECK|AUTO|INSTALL|AUTH|UPDATER|RECOVER|WINDOW|PROLOGUE)@", checked),
                "unreviewed substitution " + name)
        normalized[name] = sha(checked.encode())
    actual = snapshot(p.source)
    require(set(overlay.markers) == set(SOURCES) | {TEST_SOURCE}, "missing marker")
    tree = {k: normalized.get(k, v[-1]) for k, v in actual.items()}
    overlay.normalized = digest(tree)
    record = dict(revision=REVISION, tree=overlay.spec["tree"], archive=overlay.spec["archive"],
                  sources=overlay.spec["sources"], kit=overlay.kit,
                  files=actual, normalized=overlay.normalized, prepared=overlay.overlaySHA,
                  fragments=overlay.fragments, canonical=tree, markers=overlay.markers)
    (p.root / "inputs.json").write_text(json.dumps(record, indent=2, sort_keys=True))
    overlay.input_record = sha(read_at(p.root, "inputs.json", private=True)[0])
    require(len(actual) == 2567 and overlay.overlaySHA == overlay.spec["prepared"] and
            overlay.fragments == overlay.spec["fragments"] and overlay.normalized == overlay.spec["normalized"],
            "unreviewed overlay, fragments or instrumented tree (see inputs.json)")
    return actual
