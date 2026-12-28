#!/bin/bash
# SPDX-FileCopyrightText: 2026 Mamontov Design
# SPDX-License-Identifier: GPL-3.0-only
set -eo pipefail

usage() {
    cat <<'USAGE'
Scripts/release-check.sh                        Тесты ShatlTests, HFS+, отдельное приложение для UI и сборка Release
Scripts/release-check.sh --only Suite[/test]    Один класс тестов или один тест
Scripts/release-check.sh --ui                   Только пользовательские действия в отдельном приложении
Scripts/release-check.sh --performance          Измерения интерфейса в отдельном окне
Scripts/release-check.sh --report ПАПКА         Пересоздать список результатов из завершённого прогона
Scripts/release-check.sh --verify-release ПУТЬ  Проверить готовый Shatl.app без запуска приложения
Scripts/release-check.sh --hosted-probe         Изолированный опыт G/H на ревизии S00, отдельный отчёт
Scripts/release-check.sh --hosted-probe-self-test  Проверка самого опыта без запуска Xcode
Scripts/release-check.sh --hosted-candidate-prepare  Проверить состав кандидата без Xcode
Scripts/release-check.sh --hosted-candidate-build SHA  Проверить сборку без исполнения
Scripts/release-check.sh --hosted-candidate SHA ОПЫТ SHA_ОТЧЁТА  Только после отдельного допуска владельца

Для запуска нужны рабочий стол macOS, Xcode и зависимости проекта закреплённых версий.
Обычные прогоны сохраняют итог в summary.txt, результаты каждого теста в cases.txt,
снимок TestingGuide.md, отчёт по возможностям capabilities.md, журналы Xcode и .xcresult. Команда печатает путь к папке отчёта.
SHATL_CHECK_RESULTS задаёт родительскую папку отчётов. По умолчанию она временная.
SHATL_CHECK_PACKAGES позволяет использовать готовую папку Xcode SourcePackages.
SHATL_CHECK_KEEP_RELEASE=1 сохраняет проверенный Shatl.app в отчёте успешного полного прогона.
Для --hosted-probe эти переменные не используются. Отчёт в /private/tmp содержит
summary.txt и verdict.json. Точное воспроизведение нарушения G/H возвращает 1.
--hosted-probe-self-test печатает результат автономной проверки в терминал.
Коды завершения: 0 — выбранные проверки прошли, 1 — ошибка, 2 — проверка неполная.
USAGE
}

hfs_case=DiskIssueDetectorTests/testReadsDataForkAllocationOnAnIsolatedHFSPlusVolume
audit_cases() {
    /usr/bin/python3 - "$1" "$2" "$3" "$hfs_case" <<'PY'
import json
import re
import sys
from collections import defaultdict
from pathlib import Path

directory, profile, selected, hfs_case = sys.argv[1:]
directory = Path(directory)
unit, ui = "ShatlTests", "ShatlUITests"
phases = {"full": [unit, ui], "ui": [ui], "focused": [unit], "performance": [unit]}
if profile not in phases:
    print(f"НЕ ПРОВЕРЕНО  Неизвестный набор проверок: {profile}")
    sys.exit(2)
# Reports created before the UI phase and map were introduced contain two lines.
recorded_profile = (directory / "profile.txt").read_text().splitlines()
archived = len(recorded_profile) < 3
targets = [unit] if archived else phases[profile]
benches = {
    unit + "/BadgeSlotScrollBenchTests/testMatchedTransitionsDuringScroll",
    unit + "/BadgeSlotScrollBenchTests/testMatchedCardPartsDuringScroll",
    unit + "/CardMotionBenchTests/testCompactCardCatalog",
    unit + "/CardMotionBenchTests/testExpandedCardAndTransitions",
    unit + "/CardMotionBenchTests/testFinishingCard",
    unit + "/CardMotionBenchTests/testManyCardsInTheList",
}
# Version 2 did not save its required UI cases. Keep those reports reproducible.
ui_cases = set(recorded_profile[3:]) if recorded_profile[2:3] == ["3"] else {
    ui + "/DownloadWorkflowTests/testFileSharingNoticeCancelAcceptAndRelaunch",
    ui + "/DownloadWorkflowTests/testAddTorrentFromFileAndRejectInvalidMagnet",
}
labels = {"Passed": "ПРОШЁЛ", "Failed": "ОШИБКА", "Skipped": "ПРОПУЩЕН"}
all_cases = set()
expected = set()
actual = {}
catalogs = set()
missing = []
failures = []
optional = 0

def read_json(filename, key):
    try:
        return json.loads((directory / filename).read_text())[key]
    except (OSError, ValueError, TypeError, KeyError) as exc:
        missing.append(f"Не удалось прочитать {filename}: {exc}")
        return []

def nodes(roots):
    for node in roots:
        yield node
        yield from nodes(node.get("children", []))

for target in targets:
    prefix = "ui-" if target == ui else ""
    filename = prefix + "discovery.json"
    if (directory / filename).exists():
        missing.extend(read_json(filename, "errors"))
    target_expected = set()
    for plan in read_json(filename, "values"):
        for key in ["enabledTests", "disabledTests"]:
            for test in plan[key]:
                case = test["identifier"].removesuffix("()")
                if case.startswith(target + "/") and case.count("/") == 2:
                    all_cases.add(case)
                    if key == "enabledTests":
                        target_expected.add(case)
                    elif profile in {"full", "ui"}:
                        missing.append("Выключен в схеме: " + case)
                elif key == "enabledTests":
                    missing.append("Неожиданный идентификатор в списке тестов: " + case)
    if not target_expected:
        missing.append("Xcode не обнаружил выбранные тесты " + target)
    else:
        catalogs.add(target)
    expected.update(target_expected)
    for test in nodes(read_json(prefix + "tests.json", "testNodes")):
        if test["nodeType"] != "Test Case":
            continue
        selector = test.get("nodeIdentifier", "").removesuffix("()")
        if selector.startswith(target + "/"):
            selector = selector.split("/", 1)[1]
        if selector.count("/") != 1:
            missing.append("Не распознан результат: " + selector)
            continue
        case = target + "/" + selector
        if case in actual:
            missing.append("Повторяющийся результат: " + case)
        status = test.get("result", "Неизвестно")
        reason = " ".join(n["name"] for n in nodes(test.get("children", []))
                          if n["nodeType"] in {"Skip Message", "Failure Message"})
        actual[case] = (status, reason)
        detail = f"{case} — {labels.get(status, status)}. {reason}".rstrip()
        if status == "Skipped" and profile == "full" and case in benches:
            optional += 1
            print("По запросу: " + detail)
        elif status == "Failed":
            failures.append(detail)
        elif status != "Passed":
            missing.append(detail)
if profile == "focused":
    chosen = unit + "/" + selected
    if any(t != chosen and not t.startswith(chosen + "/") for t in expected):
        missing.append("Xcode обнаружил тесты за пределами выбранного набора")
required = set()
if profile in {"full", "performance"}:
    required.update(benches)
if profile == "full":
    required.add(unit + "/" + hfs_case)
if ui in targets:
    required.update(ui_cases)
missing.extend("Xcode не обнаружил: " + t for t in sorted(required - expected))
missing.extend("Отсутствует результат: " + t for t in sorted(expected - actual.keys()))
missing.extend("За пределами выбора: " + t for t in sorted(actual.keys() - expected))

by_suite = defaultdict(list)
for case in expected | actual.keys():
    suite, name = case.rsplit("/", 1)
    status, reason = actual.get(case, ("НЕТ РЕЗУЛЬТАТА", ""))
    by_suite[suite].append((name, labels.get(status, status), reason))
with (directory / "cases.txt").open("w") as report:
    for suite, cases in sorted(by_suite.items()):
        print(f"{suite}  ({sum(label == 'ПРОШЁЛ' for _, label, _ in cases)}/{len(cases)})", file=report)
        for name, label, reason in sorted(cases):
            print(f"  {label}  {name}" + (f" — {reason}" if reason else ""), file=report)
        print(file=report)

def coverage_rows(source):
    """Read feature tables only. Other tables in the guide describe the CLI."""
    section = ""
    in_table = False
    for line in source.splitlines():
        if line.startswith("### "):
            section = line[4:].strip()
        if not line.startswith("|"):
            in_table = False
            continue
        cells = [c.strip() for c in re.split(r"(?<!\\)\|", line.strip().strip("|"))]
        if cells[0] == "Возможность":
            in_table = True
        elif in_table and not cells[0].startswith("---"):
            yield section, cells

def write_capabilities(report):
    print("# Возможности Shatl в этом прогоне\n", file=report)
    snapshot = directory / "TestingGuide.md"
    if not snapshot.is_file():
        print("Снимок карты для этого прогона отсутствует. Отдельные тесты перечислены в cases.txt.", file=report)
        if not archived:
            missing.append("Отсутствует снимок карты TestingGuide.md")
        return

    print("Статус покрытия взят из сохранённой карты. Под каждой возможностью перечислены результаты связанных тестов в этом прогоне.\n", file=report)
    title_pattern = re.compile(r"^\*\*(Проверено|Частично|Нет автотеста)\*\*")
    link_pattern = re.compile(r'\[([^\]]+)\]\((\.\./\.\./(?:Tests|UITests|ShatlUITests)/[^)\s]+)(?:\s+"([^"]+)")?\)')
    previous_section = None
    count = 0
    for section, cells in coverage_rows(snapshot.read_text()):
        name = cells[0]
        count += 1
        if section != previous_section:
            print(f"## {section}\n", file=report)
            previous_section = section
        print(f"### {name}\n", file=report)
        coverage = cells[3] if len(cells) == 4 else ""
        match = title_pattern.match(coverage)
        if not match:
            missing.append("Не указан статус покрытия: " + name)
            print("Статус покрытия в карте не определён.\n", file=report)
            continue
        status = match.group(1)
        links = list(link_pattern.finditer(coverage))
        note = link_pattern.sub("", coverage[match.end():]).strip(" .·—–,")
        print(f"**{status}.**" + (f" {note}." if note else "") + "\n", file=report)
        if not links and status != "Нет автотеста":
            missing.append("В карте отсутствуют ссылки на тесты: " + name)
        if not links:
            print("У этой возможности нет связанного теста.\n", file=report)
            continue
        if status == "Нет автотеста":
            print("Смежные проверки\n", file=report)
        total = len(links)
        verified = 0
        for link in links:
            label, path, selector = link.groups()
            if not selector or not re.fullmatch(r"[\w]+/test[\w]+", selector):
                missing.append(f"{name}: у ссылки «{label}» нет точного идентификатора теста")
                print(f"- {label} — в карте отсутствует точный идентификатор теста.", file=report)
                continue
            target = unit if path.startswith("../../Tests/") else ui
            case = target + "/" + selector
            reason = ""
            if case in actual:
                outcome, reason = actual[case]

                if outcome == "Passed" and case in expected:
                    verified += 1
                outcome = labels.get(outcome, outcome)
                if case not in expected:
                    outcome += " (вне подтверждённого списка)"
            elif target not in targets:
                outcome = "НАБОР НЕ ВЫБРАН"
            elif case in expected:
                outcome = "НЕТ РЕЗУЛЬТАТА"
            elif case in all_cases:
                outcome = "НЕ ВЫБРАН"
            elif target not in catalogs:
                outcome = "НЕТ ДАННЫХ ОБ ОБНАРУЖЕНИИ"
            else:
                outcome = "НЕ ОБНАРУЖЕН"
                if profile == "full":
                    missing.append(f"{name}: тест из карты не обнаружен — {case}")
            print(f"- {label} — **{outcome}** ({case})" + (f". {reason}" if reason else ""), file=report)
        print(f"\nВ этом прогоне прошли {verified} из {total} связанных тестов.\n", file=report)
    if count == 0:
        missing.append("В снимке карты не найдены таблицы возможностей")
    print(f"Возможностей в отчёте: {count}", file=report)

with (directory / "capabilities.md").open("w") as report:
    write_capabilities(report)
for detail in failures:
    print("ОШИБКА  " + detail)
for detail in missing:
    print("НЕ ПРОВЕРЕНО  " + detail)
passed = sum(status == "Passed" for status, _ in actual.values())
print(f"XCTest: выбрано {len(expected)}, прошли {passed}, упали {len(failures)}, "
      f"пропущено необязательных {optional}, замечаний к полноте {len(missing)}.")
print("Все тесты по классам: cases.txt. Возможности и связанные проверки: capabilities.md.")
sys.exit(1 if failures else 2 if missing else 0)
PY
}

verify_release() {
    /usr/bin/python3 -I -B - "$1" "$root" <<'PY'
import json
import plistlib
import subprocess
import sys
from pathlib import Path

app = Path(sys.argv[1]).absolute()
root = Path(sys.argv[2])
source = plistlib.loads((root / "Shatl-Info.plist").read_bytes())
built = plistlib.loads((app / "Contents/Info.plist").read_bytes())
for key in ("CFBundleDocumentTypes", "CFBundleURLTypes", "UTImportedTypeDeclarations", "SUFeedURL", "SUPublicEDKey"):
    if not source.get(key) or built.get(key) != source[key]:
        sys.exit(f"Release: значение {key} отличается от Shatl-Info.plist")
# Trust the update channel embedded in the shipped 1.0.7 (8), independently of this checkout.
if built["SUPublicEDKey"] != "Th5kTuhRtDy2XHntqyQPT+MvcYHi6nuslgaGjbLYzEo=":
    sys.exit("Release: изменился публичный ключ обновлений")
if built["SUFeedURL"] != "https://mamontov-design.github.io/shatl-updates/appcast.xml":
    sys.exit("Release: изменился адрес ленты обновлений")
for key in ("SUVerifyUpdateBeforeExtraction", "SURequireSignedFeed"):
    if built.get(key) is not True:
        sys.exit(f"Release: отсутствует обязательная защита {key}")
if (built.get("CFBundleIdentifier") != "mamontov.design.shatl" or built.get("CFBundleExecutable") != "Shatl" or
        "ShatlUITestStorageRoot" in built or "ShatlOriginalRemovalDiagnostics" in built):
    sys.exit("Release: проверьте идентификатор, имя программы и отсутствие настроек тестового приложения")

sparkle = app / "Contents/Frameworks/Sparkle.framework"
if subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", str(app)]).returncode:
    sys.exit("Release: не пройдена проверка подписи приложения и его компонентов")
# Deep verification checks signatures, but does not inspect each helper's entitlements.
for item in (app, sparkle, sparkle / "Autoupdate", sparkle / "Updater.app",
             sparkle / "XPCServices/Installer.xpc", sparkle / "XPCServices/Downloader.xpc"):
    result = subprocess.run(["/usr/bin/codesign", "-d", "--entitlements", "-", "--xml", str(item)],
                            capture_output=True)
    if result.returncode:
        sys.exit(f"Release: не удалось проверить права {item.name}")
    rights = plistlib.loads(result.stdout) if result.stdout else {}
    if rights.get("com.apple.security.get-task-allow"):
        sys.exit(f"Release: {item.name} содержит отладочное право get-task-allow")

lock = root / "Shatl.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
pins = json.loads(lock.read_text())["pins"]
versions = [pin["state"]["version"] for pin in pins if pin["identity"] == "sparkle"]
version = plistlib.loads((sparkle / "Resources/Info.plist").read_bytes())["CFBundleShortVersionString"]
if versions != [version]:
    sys.exit(f"Release: версия встроенного Sparkle {version} отличается от Package.resolved")

binary = (app / "Contents/MacOS/Shatl").read_bytes()
# OpenSSL is statically linked. Match its version string in the executable,
# not just the header used by the last compilation.
metadata = root / "Vendor/Artifacts/openssl/macos-arm64/BUILD-METADATA.md"
openssl = next((line.removeprefix("- Version: ") for line in metadata.read_text().splitlines()
                if line.startswith("- Version: ")), "")
if not openssl or f"OpenSSL {openssl} ".encode() not in binary:
    sys.exit("Release: не удалось подтвердить версию OpenSSL в приложении")
for marker in (b"DiagnosticsBridge", b"Diagnostics.log", b"mamontov.design.shatl.file-logger",
               b"Shatl.log", b"download-queue.jsonl", b"Shatl Original Removal.log"):
    if marker in binary:
        sys.exit(f"Release: обнаружен признак файловой диагностики {marker.decode()}")
print(f"Release {built['CFBundleShortVersionString']} ({built['CFBundleVersion']}), Sparkle {version}, OpenSSL {openssl}. "
      "Проверены подпись, права, настройки приложения, канал обновлений и маркеры диагностики.")
PY
}

profile=full
filter=
case "$1" in
    '') [ "$#" -eq 0 ] || { usage; exit 2; } ;;
    --help|-h) usage; exit 0 ;;
    --verify-release)
        [ "$#" -eq 2 ] && [ -r "$2/Contents/Info.plist" ] || {
            echo "Укажите путь к готовому Shatl.app." >&2; exit 2;
        }
        root=$(cd "$(dirname "$0")/.." && pwd -P)
        verify_release "$2"
        exit $?
        ;;
    --hosted-probe|--hosted-probe-self-test)
        [ "$#" -eq 1 ] || { usage; exit 2; }
        # Replace the shell. The probe holds the same ShatlReleaseCheck.lock
        # through preflight, both launches, result extraction and cleanup.
        root=$(cd "$(dirname "$0")/.." && pwd -P)
        exec /usr/bin/python3 -I -B "$root/Scripts/Diagnostics/HostedXCTest/hosted_xctest.py" "$1"
        ;;
    --hosted-candidate-prepare|--hosted-candidate-build|--hosted-candidate)
        case "$1" in
            --hosted-candidate-prepare) [ "$#" -eq 1 ] || exit 2 ;;
            --hosted-candidate-build) [ "$#" -eq 2 ] && [[ "$2" =~ ^[0-9a-f]{64}$ ]] || exit 2 ;;
            --hosted-candidate) [ "$#" -eq 4 ] && [[ "$2" =~ ^[0-9a-f]{64}$ &&
                "$3" =~ ^Shatl-S00-2\.[a-z0-9_]{8}$ && "$4" =~ ^[0-9a-f]{64}$ ]] || exit 2 ;;
        esac
        root=$(cd "$(dirname "$0")/.." && pwd -P)
        exec /usr/bin/python3 -I -B "$root/Scripts/Diagnostics/HostedXCTest/hosted_xctest.py" "$@"
        ;;
    --report)
        [ "$#" -eq 2 ] && [ -r "$2/profile.txt" ] || {
            echo "Укажите папку прогона, в которой есть profile.txt." >&2; exit 2;
        }
        audit_cases "$2" "$(sed -n '1p' "$2/profile.txt")" "$(sed -n '2p' "$2/profile.txt")"
        exit $?
        ;;
    --only)
        [ "$#" -eq 2 ] && [[ "$2" =~ ^[A-Za-z][A-Za-z0-9_]*(/test[A-Za-z0-9_]+)?$ ]] || { usage; exit 2; }
        profile=focused
        filter=$2
        ;;
    --ui) [ "$#" -eq 1 ] || { usage; exit 2; }; profile=ui ;;
    --performance) [ "$#" -eq 1 ] || { usage; exit 2; }; profile=performance ;;
    *) usage; exit 2 ;;
esac

# Keep the lock in this shell while its child runs the checks. Xcode and its
# long-lived helpers must not inherit it and hold up the next run.
echo "Ожидание свободного тестового сеанса на этом Mac"
exec 9>>"$(getconf DARWIN_USER_TEMP_DIR)ShatlReleaseCheck.lock"
/usr/bin/lockf 9
(
exec 9>&-
root=$(cd "$(dirname "$0")/.." && pwd -P)
cd "$root"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
reports="${SHATL_CHECK_RESULTS:-${TMPDIR:-/tmp}}"
mkdir -p "$reports"
reports=$(cd "$reports" && pwd -P)
run=$(mktemp -d "$reports/ShatlReleaseCheck.XXXXXXXX")
echo "Папка отчёта: $run"
printf '%s\n' "$profile" "$filter" 3 \
    ShatlUITests/DownloadWorkflowTests/testFirstConsentRestoresSavedDownload \
    ShatlUITests/DownloadWorkflowTests/testFirstFileSharingConsentOpensMainWindowAndPersists \
    ShatlUITests/DownloadWorkflowTests/testRejectsInvalidMagnetAndOpensTorrentPicker > "$run/profile.txt"
cp Docs/Development/TestingGuide.md "$run/TestingGuide.md"
summary="$run/summary.txt"
say() { echo "$*" | tee -a "$summary"; }
failed=0
incomplete=0
derived=$(mktemp -d "${TMPDIR:-/tmp}/ShatlCheckBuild.XXXXXXXX")
mount="$run/hfs-mount"
mounted=0
cleanup() {
    if [ "$mounted" -eq 1 ]; then
        if ! hdiutil detach "$mount" >> "$run/hfs.log" 2>&1; then
            say "НЕ ПРОВЕРЕНО  Не удалось отключить тестовый образ $mount. Подробности в hfs.log."
            return 1
        fi
        mounted=0
    fi
    rm -f "$run/allocation.dmg"
    rm -rf "$derived"
}
finish() {
    local status=$?
    if ! cleanup && [ "$status" -eq 0 ]; then status=2; fi
    case "$status" in
        0) say "ПРОЙДЕНО  Выбранные проверки ($profile)" ;;
        1) say "ОШИБКА  Выбранные проверки ($profile)" ;;
        *) say "НЕ ПРОВЕРЕНО  Выбранные проверки ($profile)" ;;
    esac
    exit "$status"
}
trap finish EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP

case "$profile" in
    full) say "Проверки: ShatlTests с HFS+, ShatlUITests в отдельном приложении и сборка Release" ;;
    ui) say "Проверки: ShatlUITests в отдельном приложении" ;;
    focused) say "Проверки: $filter" ;;
    performance) say "Проверки: замеры интерфейса при открытом окне" ;;
esac
say "Git: $(git rev-parse HEAD)"
git status --short > "$run/worktree.txt"
if [ -s "$run/worktree.txt" ]; then say "В рабочем дереве есть изменения, список в worktree.txt"; else say "Рабочее дерево чистое"; fi
say "macOS: $(sw_vers -productVersion) ($(sw_vers -buildVersion)), $(uname -m)"
if ! xcodebuild -version >> "$summary"; then say "НЕ ПРОВЕРЕНО  Xcode недоступен"; exit 2; fi
if [ "$(id -u)" -eq 0 ]; then say "НЕ ПРОВЕРЕНО  Запускайте тесты рабочего стола от обычного пользователя"; exit 2; fi
unset SHATL_APP_BUNDLE_IDENTIFIER SHATL_APP_INFO_PLIST SHATL_APP_ENTITLEMENTS
base=(-project Shatl.xcodeproj -scheme Shatl -destination 'platform=macOS,arch=arm64' -jobs 1
      -derivedDataPath "$derived" -disableAutomaticPackageResolution -skipPackageUpdates)
if [ -n "${SHATL_CHECK_PACKAGES:-}" ]; then
    if [ ! -d "$SHATL_CHECK_PACKAGES/checkouts" ]; then say "НЕ ПРОВЕРЕНО  Указанная папка SourcePackages не содержит checkouts"; exit 2; fi
    base+=(-clonedSourcePackagesDirPath "$SHATL_CHECK_PACKAGES")
fi

# A hosted run is inert. Never inherit optional bench switches or an unrelated HFS mount.
unset TEST_RUNNER_SHATL_TEST_HFS_DIRECTORY SHATL_TEST_HFS_DIRECTORY
unset TEST_RUNNER_SHATL_BENCH TEST_RUNNER_SHATL_BADGE_SLOT_EXPERIMENT TEST_RUNNER_SHATL_BADGE_SCROLL_BENCH
unset TEST_RUNNER_SHATL_CARD_PARTS_BENCH TEST_RUNNER_SHATL_CARD_PARTS_START_FILE
unset SHATL_BENCH SHATL_BADGE_SLOT_EXPERIMENT SHATL_BADGE_SCROLL_BENCH SHATL_CARD_PARTS_BENCH SHATL_CARD_PARTS_START_FILE
unset TEST_RUNNER_SHATL_QUICK_ADD_BENCH TEST_RUNNER_SHATL_QUICK_ADD_LIST_BENCH TEST_RUNNER_SHATL_QUICK_ADD_PREVIEW_DIR
unset SHATL_QUICK_ADD_BENCH SHATL_QUICK_ADD_LIST_BENCH SHATL_QUICK_ADD_PREVIEW_DIR
export TEST_RUNNER_SHATL_TEST_STORAGE_ROOT="$derived/host-session"
export TEST_RUNNER_SHATL_TEST_USER_DEFAULTS_SUITE="ShatlCheck.$(basename "$run")"
test_args=(-configuration Debug -parallel-testing-enabled NO -only-testing:ShatlTests)
if [ "$profile" = focused ]; then
    test_args=(-configuration Debug -parallel-testing-enabled NO "-only-testing:ShatlTests/$filter")
elif [ "$profile" = performance ]; then
    # The optimized test host needs the same DEBUG-only bridge API as its Swift callers.
    test_args=(-configuration Release -parallel-testing-enabled NO -only-testing:ShatlTests/CardMotionBenchTests
               -only-testing:ShatlTests/BadgeSlotScrollBenchTests ENABLE_TESTABILITY=YES SWIFT_ACTIVE_COMPILATION_CONDITIONS=DEBUG
               'GCC_PREPROCESSOR_DEFINITIONS=$(inherited) DEBUG=1')
    export TEST_RUNNER_SHATL_BENCH=1 TEST_RUNNER_SHATL_BADGE_SLOT_EXPERIMENT=1
    export TEST_RUNNER_SHATL_BADGE_SCROLL_BENCH=1 TEST_RUNNER_SHATL_CARD_PARTS_BENCH=1
fi

if [ "$profile" = full ] || [ "$filter" = DiskIssueDetectorTests ] || [ "$filter" = "$hfs_case" ]; then
    mkdir "$mount"
    if hdiutil create -size 32m -fs HFS+ -volname ShatlAllocation "$run/allocation.dmg" > "$run/hfs.log" 2>&1 &&
       hdiutil attach -nobrowse -mountpoint "$mount" "$run/allocation.dmg" >> "$run/hfs.log" 2>&1; then
        mounted=1
        export TEST_RUNNER_SHATL_TEST_HFS_DIRECTORY="$mount"
    else
        say "НЕ ПРОВЕРЕНО  Не удалось подготовить временный том HFS+. Подробности в hfs.log."
        incomplete=1
    fi
fi

# Ordinary hosted tests build the unchanged application. The UI runner needs
# its own app bundle and plist so Launch Services and Sparkle stay isolated.
ui_id=mamontov.design.shatl.uitestapp
ui_configuration() {
    /usr/bin/python3 - "$1" "$run" "$derived" "$ui_id" <<'PLIST'
import hashlib
import json
import plistlib
import subprocess
import sys
from pathlib import Path

action, folder, derived, bundle_id = sys.argv[1:]
folder = Path(folder)
storage = (folder / "UIData").resolve()
handlers = ("CFBundleDocumentTypes", "CFBundleURLTypes")
sandbox = "com.apple.security.app-sandbox"
exception = "com.apple.security.temporary-exception.files.absolute-path.read-write"
disabled_feed = "http://127.0.0.1/disabled.xml"
if action == "prepare":
    storage.mkdir(mode=0o700)
    # Completed onboarding implies a previously saved session. Give the returning
    # user a real, empty primary restore bundle. The first-launch case starts blank.
    session = storage / "Returning" / "ApplicationSupport" / "Session"
    for name in ("Torrents", "Bookmarks", "ResumeData"):
        (session / name).mkdir(parents=True)
    (session / "session.json").write_text(json.dumps({"schemaVersion": 5, "savedAt": 0, "torrents": []}))
    # A synthetic schema-5 session using fields written by Shatl 1.0.6.
    saved = storage / "SavedDownload"
    saved_session = saved / "ApplicationSupport" / "Session"
    for name in ("Torrents", "Bookmarks", "ResumeData"):
        (saved_session / name).mkdir(parents=True)
    destination = saved / "Downloads"
    destination.mkdir()
    title = "Saved release fixture"
    torrent_id = "ADB24B43-88F9-4295-9E87-19E268CBABA0"
    archive = torrent_id + ".torrent"
    info_dict = (b"d6:lengthi1e4:name%d:" % len(title) + title.encode()
                 + b"12:piece lengthi16384e6:pieces20:" + hashlib.sha1(b"x").digest() + b"7:privatei1ee")
    (saved_session / "Torrents" / archive).write_bytes(b"d4:info" + info_dict + b"e")
    record = dict(torrentID=torrent_id, attemptID="F15C9333-35BE-4363-ABED-84449CD5C01E",
                  originalName=title, infoHash=hashlib.sha1(info_dict).hexdigest(), status="stopped",
                  progress=0, canonicalSavePath=str(destination), stopAfterDownload=True,
                  selectedFileIndices=[0], selectedFileCount=1, totalFileCount=1, savedForLater=True,
                  savedByChoice=True, selectedFileRelativePaths=[title], archivedTorrentRelativePath=archive)
    (saved_session / "session.json").write_text(json.dumps({"schemaVersion": 5, "savedAt": 0, "torrents": [record]}))
    info = plistlib.loads(Path("Shatl-Info.plist").read_bytes())
    for key in handlers:
        info.pop(key, None)
    # Keep the passive UTImportedTypeDeclarations mapping for the open panel.
    info.update(ShatlUITestStorageRoot=str(storage), SUFeedURL=disabled_feed,
                SUEnableAutomaticChecks=False, SUAutomaticallyUpdate=False)
    (folder / "QA-Info.plist").write_bytes(plistlib.dumps(info))
    entitlements = {sandbox: True, exception: [str(storage) + "/"]}
    (folder / "QA.entitlements").write_bytes(plistlib.dumps(entitlements))
else:
    app = Path(derived) / "Build/Products/Debug/Shatl.app"
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    if not (info.get("CFBundleIdentifier") == bundle_id and info.get("ShatlUITestStorageRoot") == str(storage)
            and all(key not in info for key in handlers) and info.get("SUFeedURL") == disabled_feed
            and info.get("SUEnableAutomaticChecks") is False and info.get("SUAutomaticallyUpdate") is False):
        sys.exit("Info.plist собранного приложения не подтверждает изоляцию UI-тестов.")
    signature = subprocess.run(["/usr/bin/codesign", "-d", "--entitlements", "-", "--xml", str(app)],
                               check=True, stdout=subprocess.PIPE)
    entitlements = plistlib.loads(signature.stdout)
    (folder / "UI-signed-entitlements.plist").write_bytes(signature.stdout)
    forbidden = ("com.apple.security.network.client", "com.apple.security.network.server",
                 "com.apple.security.files.downloads.read-write", "com.apple.security.files.downloads.read-only")
    if not (entitlements.get(sandbox) is True and entitlements.get(exception) == [str(storage) + "/"]
            and not any(entitlements.get(key) for key in forbidden)):
        sys.exit("Подпись UI-сборки не подтверждает песочницу, запрет сети и исключение тестовой папки.")
PLIST
}

driver_error=0
run_tests() {
    local target=$1 prefix=$2 bundle=$3 action=$4
    shift 4
    say "Сборка и определение списка $target (${prefix}discovery.log)"
    if ! xcodebuild "$action" "${base[@]}" "$@" -enumerate-tests -test-enumeration-style flat \
        -test-enumeration-format json -test-enumeration-output-path "$run/${prefix}discovery.json" \
        > "$run/${prefix}discovery.log" 2>&1; then
        say "ОШИБКА  Сборка или обнаружение $target. Подробности в ${prefix}discovery.log."
        failed=1
        return
    fi
    say "Выполняются $target (${prefix}tests.log)"
    local status=0
    xcodebuild test-without-building "${base[@]}" "$@" -resultBundlePath "$run/$bundle.xcresult" \
        > "$run/${prefix}tests.log" 2>&1 || status=$?
    if ! xcrun xcresulttool get test-results tests --path "$run/$bundle.xcresult" \
        > "$run/${prefix}tests.json" 2>> "$run/${prefix}tests.log"; then
        say "НЕ ПРОВЕРЕНО  Не удалось прочитать результат $target. Подробности в ${prefix}tests.log."
        incomplete=1
    fi
    if [ "$status" -ne 0 ]; then
        say "Xcode завершил $target с кодом $status. Подробности в ${prefix}tests.log."
        driver_error=1
    fi
}

if [ "$profile" != ui ]; then
    run_tests ShatlTests "" Tests test "${test_args[@]}"
fi
if [ "$profile" = full ] || [ "$profile" = ui ]; then
    ui_args=(-configuration Debug -parallel-testing-enabled NO -only-testing:ShatlUITests
             "SHATL_APP_BUNDLE_IDENTIFIER=$ui_id" "SHATL_APP_INFO_PLIST=$run/QA-Info.plist"
             "SHATL_APP_ENTITLEMENTS=$run/QA.entitlements" ENABLE_APP_SANDBOX=YES
             ENABLE_FILE_ACCESS_DOWNLOADS_FOLDER=none ENABLE_INCOMING_NETWORK_CONNECTIONS=NO
             ENABLE_OUTGOING_NETWORK_CONNECTIONS=NO)
    say "Подготовка отдельной Debug-сборки для действий пользователя (ui-build.log)"
    if ! ui_configuration prepare; then
        say "НЕ ПРОВЕРЕНО  Не удалось подготовить настройки для UI-сборки."
        incomplete=1
    elif ! xcodebuild build-for-testing "${base[@]}" "${ui_args[@]}" > "$run/ui-build.log" 2>&1; then
        say "ОШИБКА  Не удалось собрать приложение для ShatlUITests. Подробности в ui-build.log."
        failed=1
    elif ! ui_configuration verify >> "$run/ui-build.log" 2>&1; then
        say "НЕ ПРОВЕРЕНО  Не подтверждена изоляция UI-сборки. Подробности в ui-build.log."
        incomplete=1
    else
        run_tests ShatlUITests ui- UITests test-without-building "${ui_args[@]}"
    fi
fi

audit_status=0
audit_cases "$run" "$profile" "$filter" | tee -a "$summary" || audit_status=$?
case "$audit_status" in
    0) if [ "$driver_error" -ne 0 ]; then failed=1; fi ;;
    1) failed=1 ;;
    *) incomplete=1 ;;
esac
if [ "$profile" = full ]; then
    say "Собирается приложение в конфигурации Release (release.log)"
    if xcodebuild build "${base[@]}" -configuration Release -resultBundlePath "$run/Release.xcresult" > "$run/release.log" 2>&1; then
        app="$derived/Build/Products/Release/Shatl.app"
        if result=$(verify_release "$app" 2>> "$run/release.log"); then
            say "ПРОЙДЕНО  Собрана $result"
            if [ "${SHATL_CHECK_KEEP_RELEASE:-0}" = 1 ] && [ "$failed" -eq 0 ] && [ "$incomplete" -eq 0 ]; then
                if /usr/bin/ditto "$app" "$run/Shatl.app" >> "$run/release.log" 2>&1 &&
                    verify_release "$run/Shatl.app" >> "$run/release.log" 2>&1; then
                    say "ПРОЙДЕНО  Сохранена и проверена копия $run/Shatl.app"
                else
                    say "ОШИБКА  Не удалось сохранить и проверить копию Release. Подробности в release.log."
                    failed=1
                fi
            fi
        else
            say "ОШИБКА  Настройки Release отличаются от настроек поставки. Подробности в release.log."
            failed=1
        fi
    else
        say "ОШИБКА  Сборка Release. Подробности в release.log."
        failed=1
    fi
fi
if [ "$failed" -ne 0 ]; then exit 1; fi
if [ "$incomplete" -ne 0 ]; then exit 2; fi
)
