#!/usr/bin/env python3
"""Fail-closed verification and publication planning for NeAntik Mac Lite.

This tool never signs, submits to Apple, pushes tags, or uploads releases.
It verifies a completed signed/notarized candidate and prints a manual plan.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import plistlib
import re
import shlex
import stat
import subprocess
import tempfile
import zipfile
from pathlib import Path

PRODUCT = "NeAntik Lite"
BUNDLE_ID = "app.neantik.desktop.lite"
TEAM_ID = "H6VGU2M6JD"


class LiteReleaseError(RuntimeError):
    pass


def run(command: list[str]) -> str:
    result = subprocess.run(command, text=True, stdout=subprocess.PIPE,
                            stderr=subprocess.STDOUT, check=False)
    if result.returncode:
        raise LiteReleaseError(f"required Lite release check failed: {command[0]}")
    return result.stdout.strip()


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def app_info(app: Path) -> tuple[dict, Path]:
    if app.is_symlink() or not app.is_dir() or app.name != f"{PRODUCT}.app":
        raise LiteReleaseError("candidate must be a real NeAntik Lite.app directory")
    info_path = app / "Contents" / "Info.plist"
    executable = app / "Contents" / "MacOS" / "NeAntik"
    try:
        with info_path.open("rb") as stream:
            info = plistlib.load(stream)
    except (OSError, plistlib.InvalidFileException, ValueError) as error:
        raise LiteReleaseError("Lite Info.plist is unreadable") from error
    required = {
        "CFBundleIdentifier": BUNDLE_ID,
        "CFBundleName": PRODUCT,
        "CFBundleExecutable": "NeAntik",
        "CFBundlePackageType": "APPL",
        "NeAntikDeveloperTeamIdentifier": TEAM_ID,
        "NeAntikEngineScope": "external-browsers-system-webkit",
        "NeAntikUpdateChannelEnabled": False,
        "NeAntikBrowserDataBackupEnabled": False,
    }
    for key, expected in required.items():
        if info.get(key) != expected:
            raise LiteReleaseError(f"Lite bundle contract mismatch: {key}")
    if info.get("LSMinimumSystemVersion") not in ("14.0", "14.0.0"):
        raise LiteReleaseError("Lite Info.plist must retain the macOS 14.0 deployment target")
    fixture_keys = ("NeAntikDevelopmentFixtureRoot", "NeAntikLiteRouteFixture",
                    "NeAntikPrivateQARuntimeVariant", "NeAntikWebKitHostV1")
    if any(key in info for key in fixture_keys) or os.path.lexists(app / "Contents/Helpers/webkit-v1"):
        raise LiteReleaseError("system-WebKit Lite bundle contains a fixture or owned host")
    version, build = str(info.get("CFBundleShortVersionString", "")), str(info.get("CFBundleVersion", ""))
    if not re.fullmatch(r"\d+\.\d+\.\d+", version) or not re.fullmatch(r"[1-9]\d*", build):
        raise LiteReleaseError("Lite version/build metadata is invalid")
    if not executable.is_file() or executable.is_symlink():
        raise LiteReleaseError("Lite manager executable is missing or unsafe")
    source_file = app / "Contents" / "Resources" / "Source.txt"
    try:
        source_text = source_file.read_text(encoding="utf-8")
    except OSError as error:
        raise LiteReleaseError("Lite corresponding-source notice is missing") from error
    expected_source = f"NeAntik Lite {version} (build {build})\n"
    expected_url = f"Corresponding source under MPL-2.0: https://github.com/AffPapa/neantik/tree/lite-v{version}\n"
    if not source_text.startswith(expected_source) or expected_url not in source_text or "Uses system WebKit. No browser engine is bundled." not in source_text:
        raise LiteReleaseError("Lite source offer does not match bundle version or product scope")
    return info, executable


def verify_manager_target(executable: Path, runner=run) -> None:
    settings = runner(["/usr/bin/xcrun", "vtool", "-show-build", str(executable)])
    platforms = re.findall(r"(?m)^\s*platform\s+(\S+)\s*$", settings)
    targets = re.findall(r"(?m)^\s*minos\s+(\S+)\s*$", settings)
    if platforms != ["MACOS"] or targets not in (["14.0"], ["14.0.0"]):
        raise LiteReleaseError("Lite executable must target macOS 14.0")


def verify_signature(app: Path, executable: Path, runner=run) -> str:
    arch = runner(["/usr/bin/lipo", "-archs", str(executable)]).split()
    if arch != ["arm64"]:
        raise LiteReleaseError("Lite executable must contain only arm64")
    runner(["/usr/bin/codesign", "--verify", "--deep", "--strict", "--verbose=2", str(app)])
    details = runner(["/usr/bin/codesign", "--display", "--verbose=4", str(app)])
    if f"TeamIdentifier={TEAM_ID}" not in details or "Authority=Developer ID Application:" not in details:
        raise LiteReleaseError("Lite app is not signed by the pinned Developer ID team")
    flags = re.search(r"(?im)^CodeDirectory\b.*\bflags=0x([0-9a-fA-F]+)", details)
    if not flags or not (int(flags.group(1), 16) & 0x10000):
        raise LiteReleaseError("Lite signature lacks Hardened Runtime")
    timestamp = re.search(r"(?m)^Timestamp=(.+)$", details)
    if not timestamp or timestamp.group(1).strip().lower() in {"", "none"}:
        raise LiteReleaseError("Lite signature lacks a secure timestamp")
    return details


def tree_digest(root: Path) -> str:
    digest = hashlib.sha256()
    for path in sorted(root.rglob("*"), key=lambda item: item.relative_to(root).as_posix()):
        relative = path.relative_to(root).as_posix()
        info = path.lstat()
        if stat.S_ISLNK(info.st_mode):
            raise LiteReleaseError("Lite app contains an unexpected symlink")
        if stat.S_ISDIR(info.st_mode):
            kind, payload = b"D", b""
        elif stat.S_ISREG(info.st_mode):
            kind, payload = b"F", path.read_bytes()
        else:
            raise LiteReleaseError("Lite app contains an unsupported filesystem object")
        digest.update(kind + relative.encode("utf-8") + b"\0")
        digest.update(f"{stat.S_IMODE(info.st_mode):04o}".encode("ascii") + b"\0")
        digest.update(hashlib.sha256(payload).digest())
    return digest.hexdigest()


def verify_archive_members(archive: Path) -> None:
    expected_prefix = f"{PRODUCT}.app/"
    try:
        with zipfile.ZipFile(archive) as bundle:
            names = bundle.namelist()
            if not names or any(not name.startswith(expected_prefix) for name in names):
                raise LiteReleaseError("ZIP must contain only the Lite app at its root")
            for item in bundle.infolist():
                parts = Path(item.filename).parts
                mode = item.external_attr >> 16
                if ".." in parts or item.filename.startswith("/") or stat.S_ISLNK(mode):
                    raise LiteReleaseError("ZIP contains an unsafe path or symlink")
    except (OSError, zipfile.BadZipFile) as error:
        raise LiteReleaseError("Lite release ZIP is unreadable") from error


def verify_candidate(app: Path, archive: Path, manifest: Path, *, notarization_id: str, runner=run) -> dict:
    if app.is_symlink() or archive.is_symlink():
        raise LiteReleaseError("candidate app and archive must not be symlinks")
    app = app.resolve(strict=True)
    archive = archive.resolve(strict=True)
    if manifest.exists() or manifest.is_symlink():
        raise LiteReleaseError("manifest destination must not already exist")
    if not re.fullmatch(r"[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}", notarization_id):
        raise LiteReleaseError("Apple notarization submission ID is invalid")
    info, executable = app_info(app)
    verify_manager_target(executable, runner)
    verify_signature(app, executable, runner)
    runner(["/usr/bin/xcrun", "stapler", "validate", str(app)])
    verify_archive_members(archive)
    expected_name = f"NeAntik-Lite-{info['CFBundleShortVersionString']}-arm64.zip"
    if archive.name != expected_name:
        raise LiteReleaseError(f"Lite archive must be named {expected_name}")
    before = tree_digest(app)
    with tempfile.TemporaryDirectory(prefix="neantik-lite-extract-") as temporary:
        runner(["/usr/bin/ditto", "-x", "-k", str(archive), temporary])
        extracted = Path(temporary) / f"{PRODUCT}.app"
        if not extracted.is_dir() or tree_digest(extracted) != before:
            raise LiteReleaseError("freshly extracted ZIP app differs from the verified app")
        extracted_info, extracted_executable = app_info(extracted)
        if (extracted_info["CFBundleIdentifier"], extracted_info["CFBundleVersion"]) != (BUNDLE_ID, info["CFBundleVersion"]):
            raise LiteReleaseError("extracted Lite bundle identity differs")
        verify_manager_target(extracted_executable, runner)
        verify_signature(extracted, extracted_executable, runner)
        runner(["/usr/bin/xcrun", "stapler", "validate", str(extracted)])
        runner(["/usr/sbin/spctl", "--assess", "--type", "execute", "--verbose=2", str(extracted)])
    commit = runner(["git", "-C", str(Path(__file__).resolve().parents[1]), "rev-parse", "HEAD"]).strip()
    dirty = runner(["git", "-C", str(Path(__file__).resolve().parents[1]), "status", "--porcelain"])
    if not re.fullmatch(r"[0-9a-f]{40}", commit) or dirty:
        raise LiteReleaseError("source checkout must be clean and bound to a Git commit")
    version, build = info["CFBundleShortVersionString"], info["CFBundleVersion"]
    tag = f"lite-v{version}"
    payload = {
        "schema": 1,
        "product": PRODUCT,
        "bundleIdentifier": BUNDLE_ID,
        "version": version,
        "build": build,
        "architecture": "arm64",
        "teamIdentifier": TEAM_ID,
        "sourceCommit": commit,
        "sourceTag": tag,
        "notarizationSubmissionID": notarization_id,
        "archive": archive.name,
        "archiveSHA256": sha256(archive),
        "appTreeSHA256": before,
        "checks": {"codesign": "passed", "hardenedRuntime": "passed", "timestamp": "passed",
                   "notarizationStaple": "validated", "freshExtraction": "matched",
                   "gatekeeper": "accepted"},
    }
    manifest.parent.mkdir(parents=True, exist_ok=True)
    descriptor = os.open(manifest, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o400)
    with os.fdopen(descriptor, "w", encoding="utf-8") as stream:
        json.dump(payload, stream, sort_keys=True, indent=2)
        stream.write("\n")
        stream.flush()
        os.fsync(stream.fileno())
    checksum = manifest.with_name(archive.name + ".sha256")
    fd = os.open(checksum, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o444)
    with os.fdopen(fd, "w", encoding="utf-8") as stream:
        stream.write(f"{payload['archiveSHA256']}  {archive.name}\n")
        stream.flush()
        os.fsync(stream.fileno())
    return payload


def publication_plan(manifest_path: Path, archive: Path) -> str:
    try:
        payload = json.loads(manifest_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as error:
        raise LiteReleaseError("verified Lite manifest is unreadable") from error
    if (payload.get("schema") != 1 or payload.get("product") != PRODUCT or
            payload.get("bundleIdentifier") != BUNDLE_ID or payload.get("teamIdentifier") != TEAM_ID or
            payload.get("checks", {}).get("gatekeeper") != "accepted" or
            payload.get("checks", {}).get("notarizationStaple") != "validated" or
            not re.fullmatch(r"[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}",
                             str(payload.get("notarizationSubmissionID", "")))):
        raise LiteReleaseError("manifest lacks the required Lite release checks")
    archive = archive.resolve(strict=True)
    if archive.name != payload.get("archive") or sha256(archive) != payload.get("archiveSHA256"):
        raise LiteReleaseError("archive bytes do not match the verified manifest")
    tag = payload["sourceTag"]
    if tag != f"lite-v{payload['version']}":
        raise LiteReleaseError("Lite source tag does not match bundle version")
    commit = payload["sourceCommit"]
    checksum = manifest_path.with_name(archive.name + ".sha256")
    if not checksum.is_file() or checksum.read_text(encoding="utf-8").split()[0] != sha256(archive):
        raise LiteReleaseError("Lite archive checksum sidecar is missing or invalid")
    commands = [
        f"git tag -a {shlex.quote(tag)} {shlex.quote(commit)} -m {shlex.quote('NeAntik Lite ' + payload['version'])}",
        f"git push origin refs/tags/{shlex.quote(tag)}",
        "gh release create " + " ".join(shlex.quote(str(path)) for path in (tag, archive, checksum, manifest_path)) +
        f" --target {shlex.quote(commit)} --title {shlex.quote('NeAntik Lite ' + payload['version'])} " +
        f"--notes {shlex.quote('Standalone Apple Silicon NeAntik Lite; signed, notarized, stapled, and Gatekeeper-verified. SHA-256 is attached.')}",
    ]
    return "\n".join(commands)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    subparsers = parser.add_subparsers(dest="command", required=True)
    verify = subparsers.add_parser("verify")
    verify.add_argument("--app", type=Path, required=True)
    verify.add_argument("--archive", type=Path, required=True)
    verify.add_argument("--manifest", type=Path, required=True)
    verify.add_argument("--notarization-id", required=True)
    plan = subparsers.add_parser("publish-plan")
    plan.add_argument("--manifest", type=Path, required=True)
    plan.add_argument("--archive", type=Path, required=True)
    args = parser.parse_args()
    try:
        if args.command == "verify":
            payload = verify_candidate(args.app, args.archive, args.manifest,
                                       notarization_id=args.notarization_id)
            print(json.dumps(payload, sort_keys=True, indent=2))
        else:
            print(publication_plan(args.manifest, args.archive))
    except (LiteReleaseError, OSError, subprocess.SubprocessError) as error:
        print(f"Lite release check refused: {error}", file=__import__("sys").stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
