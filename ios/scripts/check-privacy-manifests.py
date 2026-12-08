#!/usr/bin/env python3
"""Parse each PrivacyInfo.xcprivacy and assert that required-reason API
categories found in that target's sources are declared.

Tracking must be false, tracking domains empty. The app's collected-data
types must match the reviewed 2.0 set; extensions must declare none.
The store manifest (PrivacyManifests/AeroDJ-Store.xcprivacy) collects
nothing and must declare every reason the app target needs.

Extra declared reasons are allowed (so 1C8F.1 can land ahead of #485).
Uses plistlib, so it runs on Linux without plutil.

Usage:
  python3 ios/scripts/check-privacy-manifests.py
  python3 ios/scripts/check-privacy-manifests.py --self-test
"""
from __future__ import annotations

import argparse
import plistlib
import re
import shutil
import sys
import tempfile
from pathlib import Path

SCRIPT = Path(__file__).resolve()
IOS = SCRIPT.parent.parent

USERDEFAULTS = "NSPrivacyAccessedAPICategoryUserDefaults"
FILE_TIMESTAMP = "NSPrivacyAccessedAPICategoryFileTimestamp"
BOOT_TIME = "NSPrivacyAccessedAPICategorySystemBootTime"
DISK_SPACE = "NSPrivacyAccessedAPICategoryDiskSpace"
KEYBOARDS = "NSPrivacyAccessedAPICategoryActiveKeyboards"

# Minimum reasons that must be present even if a branch has not yet grown
# the matching call (widgets / app-group defaults land with #485).
PINNED_REASONS = {
    "AeroDJ": {
        USERDEFAULTS: {"CA92.1", "1C8F.1"},
        FILE_TIMESTAMP: {"C617.1"},
        BOOT_TIME: {"35F9.1"},
    },
    "AeroDJShare": {
        USERDEFAULTS: {"CA92.1"},
        FILE_TIMESTAMP: {"C617.1"},
    },
    "AeroDJWidgets": {
        USERDEFAULTS: {"CA92.1", "1C8F.1"},
        FILE_TIMESTAMP: {"C617.1"},
    },
}

# Source roots scanned for required-reason API use. The share and widgets
# extensions both link AeroDJCore (#485 project.yml), so Core is scanned too.
SCAN_ROOTS = {
    "AeroDJ": ["AeroDJ", "AeroDJCore/Sources"],
    "AeroDJShare": ["AeroDJShare", "AeroDJCore/Sources"],
    "AeroDJWidgets": ["AeroDJWidgets", "AeroDJCore/Sources"],
}

SKIP_DIR_NAMES = {"Tests", "AeroDJCoreTests", "AeroDJUITests", "AeroDJStoreKitTests"}

# Required-reason calls show up in Swift and in the ObjC / C sources the app links.
SOURCE_SUFFIXES = {".swift", ".c", ".m", ".mm", ".h"}

# Copied over the bundled tester manifest only for a plain App Store Release.
STORE_MANIFEST = Path("PrivacyManifests") / "AeroDJ-Store.xcprivacy"

APP_COLLECTED = [
    ("NSPrivacyCollectedDataTypeCoarseLocation", False),
    ("NSPrivacyCollectedDataTypeEmailsOrTextMessages", True),
    ("NSPrivacyCollectedDataTypeOtherUserContent", True),
    ("NSPrivacyCollectedDataTypeDeviceID", False),
    ("NSPrivacyCollectedDataTypeProductInteraction", True),
]

COMMENT_LINE = re.compile(r"//.*?$", re.MULTILINE)
BLOCK_COMMENT = re.compile(r"/\*.*?\*/", re.DOTALL)

SUITE_GROUP = re.compile(
    r"UserDefaults\s*\(\s*suiteName:\s*(?:NowPlayingDisplayStore\.appGroupID|"
    r"\"group\.[^\"]+\"|[A-Za-z0-9_.]*appGroupID)",
    re.MULTILINE,
)


def strip_comments(src: str) -> str:
    return COMMENT_LINE.sub("", BLOCK_COMMENT.sub("", src))


def source_files(root: Path) -> list[Path]:
    if not root.exists():
        return []
    files = []
    for path in root.rglob("*"):
        if not path.is_file() or path.suffix not in SOURCE_SUFFIXES:
            continue
        if any(part in SKIP_DIR_NAMES for part in path.parts):
            continue
        if path.name.endswith(("Tests.swift", "Test.swift", "Tests.m", "Test.m")):
            continue
        files.append(path)
    return files


# stat/fstat/lstat( only. `\b` keeps status( and isStat( out, and the required
# "(" keeps statfs( and statvfs( out (those are disk space).
FILE_TIMESTAMP_RE = re.compile(
    r"\battributesOfItem\b"
    r"|contentModificationDateKey|\bcreationDateKey\b|\bcontentAccessDateKey\b"
    r"|contentModificationDate|fileModificationDate"
    r"|NSURLContentModificationDateKey|NSURLCreationDateKey"
    r"|\.modificationDate\b|\.creationDate\b"
    r"|\bgetattrlist\b"
    r"|\b[fl]?stat\s*\("
)

# `\s` matches a newline, so `.systemUptime` still counts when the property
# is split across lines. clock_gettime counts only with CLOCK_UPTIME*.
BOOT_TIME_RE = re.compile(
    r"\.\s*systemUptime\b"
    r"|\bmach_absolute_time\b"
    r"|\bkern\.boottime\b"
    r"|\bclock_gettime(?:_nsec_np)?\s*\(\s*CLOCK_UPTIME\w*"
    r"|\bCLOCK_UPTIME\w*"
)

# volumeAvailableCapacity also matches the ForImportantUsage and
# ForOpportunisticUsage key names. statfs/statvfs stay here, not on file timestamps.
DISK_SPACE_RE = re.compile(
    r"\bvolumeAvailableCapacity"
    r"|\bvolumeTotalCapacity\b"
    r"|\bsystemFreeSize\b"
    r"|NSURLVolumeAvailableCapacity"
    r"|\bstatfs\s*\("
    r"|\bstatvfs\s*\("
)

KEYBOARD_RE = re.compile(r"\bactiveInputModes\b|\bUITextInputMode\b")


def scan_categories(roots: list[Path]) -> dict[str, set[str]]:
    """Map accessed API category -> reasons implied by the source."""
    found: dict[str, set[str]] = {}
    text = ""
    for root in roots:
        for path in source_files(root):
            text += "\n" + strip_comments(path.read_text(encoding="utf-8", errors="replace"))

    def add(category: str, reason: str) -> None:
        found.setdefault(category, set()).add(reason)

    if re.search(r"\bUserDefaults\b|@AppStorage\b", text):
        add(USERDEFAULTS, "CA92.1")
    if SUITE_GROUP.search(text) or re.search(
        r"suiteName:\s*NowPlayingDisplayStore\.appGroupID", text
    ):
        add(USERDEFAULTS, "1C8F.1")
    if FILE_TIMESTAMP_RE.search(text):
        add(FILE_TIMESTAMP, "C617.1")
    if BOOT_TIME_RE.search(text):
        add(BOOT_TIME, "35F9.1")
    if DISK_SPACE_RE.search(text):
        add(DISK_SPACE, "E174.1")  # placeholder; a hit must be reviewed before shipping
    if KEYBOARD_RE.search(text):
        add(KEYBOARDS, "54BD.1")  # placeholder; a hit must be reviewed before shipping
    return found


def load_manifest(path: Path) -> dict:
    with path.open("rb") as fh:
        return plistlib.load(fh)


def declared_reasons(manifest: dict) -> dict[str, set[str]]:
    out: dict[str, set[str]] = {}
    for entry in manifest.get("NSPrivacyAccessedAPITypes") or []:
        category = entry.get("NSPrivacyAccessedAPIType")
        reasons = set(entry.get("NSPrivacyAccessedAPITypeReasons") or [])
        if category:
            out[category] = reasons
    return out


def collected_tuples(manifest: dict) -> list[tuple[str, bool, bool, list[str]]]:
    rows = []
    for entry in manifest.get("NSPrivacyCollectedDataTypes") or []:
        rows.append(
            (
                entry.get("NSPrivacyCollectedDataType"),
                bool(entry.get("NSPrivacyCollectedDataTypeLinked")),
                bool(entry.get("NSPrivacyCollectedDataTypeTracking")),
                list(entry.get("NSPrivacyCollectedDataTypePurposes") or []),
            )
        )
    return rows


def check_target(target: str, ios: Path, errors: list[str]) -> None:
    path = ios / target / "PrivacyInfo.xcprivacy"
    try:
        manifest = load_manifest(path)
    except (OSError, plistlib.InvalidFileException) as exc:
        errors.append(f"{path}: {exc}")
        return

    if manifest.get("NSPrivacyTracking") is not False:
        errors.append(f"{path}: NSPrivacyTracking must be false")
    if manifest.get("NSPrivacyTrackingDomains") not in ([], None):
        errors.append(f"{path}: NSPrivacyTrackingDomains must be empty")

    declared = declared_reasons(manifest)
    pinned = PINNED_REASONS[target]
    for category, reasons in pinned.items():
        have = declared.get(category, set())
        missing = reasons - have
        if missing:
            errors.append(f"{path}: {category} missing reasons {sorted(missing)} (have {sorted(have)})")

    roots = [ios / rel for rel in SCAN_ROOTS[target]]
    scanned = scan_categories(roots)
    for category, reasons in scanned.items():
        have = declared.get(category, set())
        missing = reasons - have
        if missing:
            errors.append(
                f"{path}: grep found {category} reasons {sorted(reasons)} but the manifest has {sorted(have)}"
            )

    collected = collected_tuples(manifest)
    if target == "AeroDJ":
        expected = [
            (name, linked, False, ["NSPrivacyCollectedDataTypePurposeAppFunctionality"])
            for name, linked in APP_COLLECTED
        ]
        if collected != expected:
            errors.append(f"{path}: collected data types {collected} != reviewed {expected}")
    elif collected:
        errors.append(f"{path}: NSPrivacyCollectedDataTypes must be empty (extension does not collect)")


def check_store_manifest(ios: Path, errors: list[str]) -> None:
    """App Store manifest: no tracking, no collected data, every app-target reason."""
    path = ios / STORE_MANIFEST
    try:
        manifest = load_manifest(path)
    except (OSError, plistlib.InvalidFileException) as exc:
        errors.append(f"{path}: {exc}")
        return

    if manifest.get("NSPrivacyTracking") is not False:
        errors.append(f"{path}: NSPrivacyTracking must be false")
    if manifest.get("NSPrivacyTrackingDomains") != []:
        errors.append(f"{path}: NSPrivacyTrackingDomains must be empty")
    if manifest.get("NSPrivacyCollectedDataTypes") != []:
        errors.append(f"{path}: NSPrivacyCollectedDataTypes must be empty (store manifest collects nothing)")

    # Same reasons check_target requires for AeroDJ: pinned reasons, plus the
    # scan of the AeroDJ scan roots.
    declared = declared_reasons(manifest)
    pinned = PINNED_REASONS["AeroDJ"]
    for category, reasons in pinned.items():
        have = declared.get(category, set())
        missing = reasons - have
        if missing:
            errors.append(f"{path}: {category} missing reasons {sorted(missing)} (have {sorted(have)})")

    roots = [ios / rel for rel in SCAN_ROOTS["AeroDJ"]]
    scanned = scan_categories(roots)
    for category, reasons in scanned.items():
        have = declared.get(category, set())
        missing = reasons - have
        if missing:
            errors.append(
                f"{path}: grep found {category} reasons {sorted(reasons)} but the manifest has {sorted(have)}"
            )


def run(ios: Path) -> list[str]:
    errors: list[str] = []
    for target in PINNED_REASONS:
        check_target(target, ios, errors)
    check_store_manifest(ios, errors)
    return errors


def scan_named_files(files: dict[str, str]) -> dict[str, set[str]]:
    """Scan an isolated set of sources. Used by --self-test fixtures."""
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        for name, body in files.items():
            path = root / name
            path.write_text(body, encoding="utf-8")
        return scan_categories([root])


def _require_reason(errors: list[str], label: str, files: dict[str, str], category: str, reason: str) -> None:
    found = scan_named_files(files)
    have = found.get(category, set())
    if reason not in have:
        have_text = {key: sorted(value) for key, value in found.items()}
        errors.append(f"self-test: {label} did not catch {category} {reason} (have {have_text})")


def _forbid_category(errors: list[str], label: str, files: dict[str, str], category: str) -> None:
    found = scan_named_files(files)
    if category in found:
        errors.append(f"self-test: {label} falsely counted {category} {sorted(found[category])}")


def check_pattern_fixtures(errors: list[str]) -> None:
    """New required-reason patterns must match, including systemUptime split across lines.

    status( and isStat( are not stat(. statfs( and statvfs( are disk space, not file timestamps.
    clock_gettime(CLOCK_REALTIME) is not boot time.
    """
    _require_reason(
        errors,
        "systemUptime split across lines",
        {"SplitUptime.swift": "let t = ProcessInfo.processInfo\n    .systemUptime\n"},
        BOOT_TIME,
        "35F9.1",
    )
    _require_reason(
        errors,
        "clock_gettime CLOCK_UPTIME in a header",
        {"Clock.h": "clock_gettime(CLOCK_UPTIME_RAW, &ts);\n"},
        BOOT_TIME,
        "35F9.1",
    )
    _require_reason(
        errors,
        ".modificationDate in ObjC",
        {"Stamp.m": "NSDate *d = attrs.modificationDate;\n"},
        FILE_TIMESTAMP,
        "C617.1",
    )
    _require_reason(
        errors,
        ".creationDate in ObjC++",
        {"Stamp.mm": "NSDate *d = attrs.creationDate;\n"},
        FILE_TIMESTAMP,
        "C617.1",
    )
    _require_reason(
        errors,
        "contentAccessDateKey",
        {"Access.swift": "let key = URLResourceKey.contentAccessDateKey\n"},
        FILE_TIMESTAMP,
        "C617.1",
    )
    _require_reason(
        errors,
        "stat/fstat/lstat/getattrlist",
        {"Stamp.c": "stat(path, &st);\nfstat(fd, &st);\nlstat(path, &st);\ngetattrlist(path, &a, buf, n, 0);\n"},
        FILE_TIMESTAMP,
        "C617.1",
    )
    _require_reason(
        errors,
        "volumeAvailableCapacity and systemFreeSize",
        {"Disk.swift": "let n = values.volumeAvailableCapacityForImportantUsage\nlet f = attrs.systemFreeSize\n"},
        DISK_SPACE,
        "E174.1",
    )
    _require_reason(
        errors,
        "statfs/statvfs",
        {"Disk.c": "statfs(path, &buf);\nstatvfs(path, &vbuf);\n"},
        DISK_SPACE,
        "E174.1",
    )
    _forbid_category(
        errors,
        "statfs/statvfs",
        {"Disk.c": "statfs(path, &buf);\nstatvfs(path, &vbuf);\n"},
        FILE_TIMESTAMP,
    )
    _require_reason(
        errors,
        "activeInputModes",
        {"Keys.m": "id modes = UITextInputMode.activeInputModes;\n"},
        KEYBOARDS,
        "54BD.1",
    )
    _forbid_category(
        errors,
        "status( and isStat(",
        {"FalseStat.c": "int status(void);\nint isStat(void);\nstatus();\nisStat();\n"},
        FILE_TIMESTAMP,
    )
    _forbid_category(
        errors,
        "clock_gettime CLOCK_REALTIME",
        {"Realtime.c": "clock_gettime(CLOCK_REALTIME, &ts);\n"},
        BOOT_TIME,
    )


def self_test(ios: Path) -> list[str]:
    """Copy the tree's manifests, drop CA92.1 from the app, and expect a failure.

    Also put a collected-data type in the store manifest and expect that to fail,
    and require the file-timestamp, boot-time, disk-space, and keyboard patterns.
    """
    errors: list[str] = []
    baseline = run(ios)
    if baseline:
        errors.append("self-test: baseline check failed, not mutating:\n  " + "\n  ".join(baseline))
        return errors
    check_pattern_fixtures(errors)
    with tempfile.TemporaryDirectory() as tmp:
        dest = Path(tmp) / "ios"
        shutil.copytree(ios, dest, ignore=shutil.ignore_patterns(".build", "*.xcodeproj"))
        path = dest / "AeroDJ" / "PrivacyInfo.xcprivacy"
        manifest = load_manifest(path)
        for entry in manifest.get("NSPrivacyAccessedAPITypes") or []:
            if entry.get("NSPrivacyAccessedAPIType") == USERDEFAULTS:
                entry["NSPrivacyAccessedAPITypeReasons"] = ["1C8F.1"]
        with path.open("wb") as fh:
            plistlib.dump(manifest, fh)
        mutated = run(dest)
        if not any("CA92.1" in item for item in mutated):
            errors.append(
                "self-test: expected a CA92.1 failure after removing it from the app manifest, got: "
                + (repr(mutated) if mutated else "no errors")
            )

        store_path = dest / STORE_MANIFEST
        store = load_manifest(store_path)
        store["NSPrivacyCollectedDataTypes"] = [
            {
                "NSPrivacyCollectedDataType": "NSPrivacyCollectedDataTypeDeviceID",
                "NSPrivacyCollectedDataTypeLinked": False,
                "NSPrivacyCollectedDataTypeTracking": False,
                "NSPrivacyCollectedDataTypePurposes": [
                    "NSPrivacyCollectedDataTypePurposeAppFunctionality"
                ],
            }
        ]
        with store_path.open("wb") as fh:
            plistlib.dump(store, fh)
        store_mutated = run(dest)
        if not any(
            "AeroDJ-Store.xcprivacy" in item and "NSPrivacyCollectedDataTypes must be empty" in item
            for item in store_mutated
        ):
            errors.append(
                "self-test: expected a store-manifest failure on a non-empty collected list, got: "
                + (repr(store_mutated) if store_mutated else "no errors")
            )

        (dest / "AeroDJ" / "PrivacyPatternFixture.swift").write_text(
            "let n = values.volumeAvailableCapacityForOpportunisticUsage\n"
            "let free = attrs.systemFreeSize\n"
            "let modes = UITextInputMode.activeInputModes\n",
            encoding="utf-8",
        )
        (dest / "AeroDJ" / "PrivacyPatternFixture.c").write_text(
            "statfs(path, &buf);\nstatvfs(path, &vbuf);\n",
            encoding="utf-8",
        )
        enforced = run(dest)
        if not any("E174.1" in item for item in enforced):
            errors.append(
                "self-test: disk-space fixture did not fail the manifest check, got: "
                + (repr(enforced) if enforced else "no errors")
            )
        if not any("54BD.1" in item for item in enforced):
            errors.append(
                "self-test: activeInputModes fixture did not fail the manifest check, got: "
                + (repr(enforced) if enforced else "no errors")
            )
    return errors


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--self-test", action="store_true")
    parser.add_argument("--ios-root", type=Path, default=IOS)
    args = parser.parse_args()
    ios = args.ios_root.resolve()
    errors = self_test(ios) if args.self_test else run(ios)
    for item in errors:
        print(f"error: {item}", file=sys.stderr)
    if errors:
        return 1
    if args.self_test:
        print("privacy manifest self-test OK")
    else:
        print("privacy manifests OK: " + ", ".join(PINNED_REASONS) + ", AeroDJ-Store")
    return 0


if __name__ == "__main__":
    sys.exit(main())
