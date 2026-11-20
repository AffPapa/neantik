#!/usr/bin/env python3
"""Reuse the signed WebKit payload from the exact prior NeAntik release.

The manager-only path is deliberately separate from fresh WebKit packaging.
It verifies the downloaded release archive and its extracted app, binds the
source offer, changes only the nested host app's version/build metadata, and
requires the complete signed Frameworks tree to remain byte-identical.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import plistlib
import re
import shutil
import stat
import subprocess
import sys
import tempfile
from zipfile import BadZipFile, ZipFile


REUSE_SCHEMA = 1
IDENTITY_SHA1 = "474F7C78F33EE324C24F6F5AE0443EB713E85E60"
SOURCE_APP_RELATIVE = Path("Contents/Helpers/webkit-v1/NeAntikWebKitHost.app")
RUNTIME_RELATIVE = SOURCE_APP_RELATIVE / "Contents/Frameworks"


class ReuseError(RuntimeError):
    pass


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def sha256_stream(stream) -> tuple[str, int]:
    digest = hashlib.sha256()
    size = 0
    for block in iter(lambda: stream.read(1024 * 1024), b""):
        size += len(block)
        digest.update(block)
    return digest.hexdigest(), size


def physical_dir(path: Path, label: str) -> Path:
    if path.is_symlink() or not path.is_dir():
        raise ReuseError(f"{label} must be a physical directory")
    return path.resolve(strict=True)


def regular_file(path: Path, label: str) -> Path:
    if path.is_symlink() or not path.is_file():
        raise ReuseError(f"{label} must be a regular file")
    return path.resolve(strict=True)


def read_plist(path: Path, label: str) -> dict:
    try:
        value = plistlib.loads(regular_file(path, label).read_bytes())
    except (OSError, plistlib.InvalidFileException, ValueError) as error:
        raise ReuseError(f"{label} is invalid") from error
    if not isinstance(value, dict):
        raise ReuseError(f"{label} must be a dictionary")
    return value


def app_metadata(app: Path, *, host: bool = False) -> tuple[dict, Path]:
    app = physical_dir(app, "source app" if not host else "candidate app")
    contents = app / "Contents"
    if not contents.is_dir() or contents.is_symlink():
        raise ReuseError("app Contents path is missing or unsafe")
    info = read_plist(contents / "Info.plist", "app Info.plist")
    return info, app


def framework_manifest(root: Path) -> tuple[dict[str, dict[str, str | int]], str]:
    root = physical_dir(root, "WebKit Frameworks")
    records: dict[str, dict[str, str | int]] = {}

    def walk(directory: Path, prefix: PurePosixPath) -> None:
        try:
            entries = sorted(os.scandir(directory), key=lambda item: item.name)
        except OSError as error:
            raise ReuseError("cannot enumerate the WebKit Frameworks tree") from error
        for entry in entries:
            relative = prefix / entry.name
            name = relative.as_posix()
            if relative.is_absolute() or ".." in relative.parts:
                raise ReuseError("unsafe Frameworks path")
            try:
                if entry.is_symlink():
                    target = os.readlink(entry.path)
                    records[name] = {"kind": "symlink", "target": target}
                elif entry.is_dir(follow_symlinks=False):
                    walk(Path(entry.path), relative)
                elif entry.is_file(follow_symlinks=False):
                    path = Path(entry.path)
                    records[name] = {"kind": "file", "bytes": path.stat(follow_symlinks=False).st_size,
                                     "sha256": sha256_file(path)}
                else:
                    raise ReuseError(f"unsupported filesystem object in Frameworks: {name}")
            except OSError as error:
                raise ReuseError(f"cannot inspect Frameworks entry: {name}") from error

    walk(root, PurePosixPath())
    encoded = (json.dumps(records, sort_keys=True, separators=(",", ":")) + "\n").encode()
    return records, hashlib.sha256(encoded).hexdigest()


def stable_host_manifest(root: Path, *, allow_resigned_executable: bool = False) -> dict[str, dict[str, str | int]]:
    """All host payload except the two paths the reuse flow must replace."""
    root = physical_dir(root, "WebKit host")
    records: dict[str, dict[str, str | int]] = {}

    def walk(directory: Path, prefix: PurePosixPath) -> None:
        for entry in sorted(os.scandir(directory), key=lambda item: item.name):
            relative = prefix / entry.name
            name = relative.as_posix()
            if (name == "Contents/Info.plist" or name == "Contents/_CodeSignature"
                    or name.startswith("Contents/_CodeSignature/")
                    or (allow_resigned_executable and name == "Contents/MacOS/NeAntikWebKitHost")):
                continue
            if entry.is_symlink():
                records[name] = {"kind": "symlink", "target": os.readlink(entry.path)}
            elif entry.is_dir(follow_symlinks=False):
                walk(Path(entry.path), relative)
            elif entry.is_file(follow_symlinks=False):
                path = Path(entry.path)
                records[name] = {"kind": "file", "bytes": path.stat(follow_symlinks=False).st_size,
                                 "sha256": sha256_file(path)}
            else:
                raise ReuseError(f"unsupported filesystem object in WebKit host: {name}")

    walk(root, PurePosixPath())
    return records


def verify_zip_extraction(archive: Path, app: Path, expected_sha256: str,
                          expected_size: int) -> None:
    archive = regular_file(archive, "published source app archive")
    app = physical_dir(app, "extracted source app")
    if archive.stat().st_size != expected_size or sha256_file(archive) != expected_sha256:
        raise ReuseError("source app archive differs from the published v1.1.0 ZIP")
    seen: set[str] = set()
    actual: set[str] = set()
    total_uncompressed = 0
    try:
        with ZipFile(archive) as bundle:
            infos = bundle.infolist()
            if len(infos) > 100_000:
                raise ReuseError("source archive has too many entries")
            for info in infos:
                raw_name = info.filename
                if "\\" in raw_name:
                    raise ReuseError("source archive contains a non-POSIX path")
                relative = PurePosixPath(raw_name.rstrip("/"))
                if (not relative.parts or relative.is_absolute() or ".." in relative.parts
                        or relative.parts[0] != app.name):
                    raise ReuseError("source archive contains an unsafe or unexpected path")
                tail = relative.parts[1:]
                if not tail:
                    if not info.is_dir():
                        raise ReuseError("source archive app root is not a directory")
                    continue
                name = PurePosixPath(*tail).as_posix()
                if name in seen:
                    raise ReuseError("source archive contains duplicate app paths")
                target = app.joinpath(*tail)
                if info.is_dir():
                    if target.is_symlink() or not target.is_dir():
                        raise ReuseError(f"source app directory differs from archive: {name}")
                    continue
                seen.add(name)
                total_uncompressed += info.file_size
                if total_uncompressed > 20 * 1024 * 1024 * 1024:
                    raise ReuseError("source archive exceeds its extraction size limit")
                mode = info.external_attr >> 16
                if stat.S_ISLNK(mode):
                    if not target.is_symlink():
                        raise ReuseError(f"source app symlink differs from archive: {name}")
                    with bundle.open(info) as stream:
                        target_bytes = stream.read(1_000_001)
                    if len(target_bytes) > 1_000_000:
                        raise ReuseError("source archive symlink target is too long")
                    try:
                        archived_target = target_bytes.decode("utf-8")
                    except UnicodeDecodeError as error:
                        raise ReuseError("source archive symlink target is invalid") from error
                    if os.readlink(target) != archived_target:
                        raise ReuseError(f"source app symlink target differs from archive: {name}")
                else:
                    if (target.is_symlink() or not target.is_file()
                            or not stat.S_ISREG(target.stat(follow_symlinks=False).st_mode)):
                        raise ReuseError(f"source app file differs from archive: {name}")
                    with bundle.open(info) as archived, target.open("rb") as extracted:
                        archived_hash, archived_size = sha256_stream(archived)
                        extracted_hash, extracted_size = sha256_stream(extracted)
                    if archived_size != info.file_size or extracted_size != info.file_size or archived_hash != extracted_hash:
                        raise ReuseError(f"source app bytes differ from archive: {name}")
    except (OSError, BadZipFile) as error:
        raise ReuseError("source app archive cannot be read") from error

    def collect(directory: Path, prefix: PurePosixPath = PurePosixPath()) -> None:
        for entry in sorted(os.scandir(directory), key=lambda item: item.name):
            relative = prefix / entry.name
            if entry.is_symlink():
                actual.add(relative.as_posix())
            elif entry.is_dir(follow_symlinks=False):
                collect(Path(entry.path), relative)
            elif entry.is_file(follow_symlinks=False):
                actual.add(relative.as_posix())
            else:
                raise ReuseError("source app contains an unsupported filesystem object")

    collect(app)
    if seen != actual:
        raise ReuseError("extracted source app path set differs from the published ZIP")


def release_source(project_root: Path) -> tuple[dict, Path, str, int]:
    record_path = project_root / "releases/v1.1.0.json"
    record = json.loads(regular_file(record_path, "v1.1.0 release record").read_text())
    if (record.get("version") != "1.1.0" or str(record.get("build")) != "214"
            or record.get("tag") != "v1.1.0" or record.get("releaseQualified") is not True):
        raise ReuseError("the pinned source release record is not qualified v1.1.0/214")
    item = next((x for x in record.get("artifacts", [])
                 if x.get("name") == "NeAntik-1.1.0-arm64-notarized.zip"), None)
    if not isinstance(item, dict):
        raise ReuseError("qualified source release record omits its app ZIP")
    digest = item.get("sha256")
    size = item.get("size")
    if (not isinstance(digest, str) or re.fullmatch(r"[0-9a-f]{64}", digest) is None
            or type(size) is not int or size <= 0):
        raise ReuseError("qualified source app ZIP pin is invalid")
    return record, record_path, digest, size


def registered_root(project: Path, root: Path) -> Path:
    root = physical_dir(root, "registered candidate root")
    validator = project / "scripts/release_candidate_location.py"
    result = run_checked([sys.executable, "-B", str(validator), "--project-root", str(project),
                          "--validate", str(root)], capture=True)
    if Path((result.stdout or "").strip()).resolve() != root:
        raise ReuseError("candidate location validator returned a different path")
    return root


def verify_source_identity(source_info: dict, source_host: dict, record: dict) -> None:
    version = record.get("version")
    build = str(record.get("build"))
    if (source_info.get("CFBundleIdentifier") != "app.neantik.desktop"
            or source_info.get("NeAntikEngineScope") != "chromium-owned-webkit"
            or source_info.get("CFBundleShortVersionString") != version
            or source_info.get("CFBundleVersion") != build):
        raise ReuseError("source app version/build differs from the pinned public release")
    if (source_host.get("CFBundleIdentifier") != "app.neantik.desktop.webkit-host"
            or source_host.get("CFBundleExecutable") != "NeAntikWebKitHost"
            or source_host.get("CFBundleShortVersionString") != version
            or source_host.get("CFBundleVersion") != build):
        raise ReuseError("source host identity/version does not match the signed manager")


def run_checked(argv: list[str], *, capture: bool = False) -> subprocess.CompletedProcess:
    try:
        result = subprocess.run(argv, check=False, text=True,
                                stdout=subprocess.PIPE if capture else None,
                                stderr=subprocess.PIPE if capture else None)
    except OSError as error:
        raise ReuseError(f"could not run {Path(argv[0]).name}") from error
    if result.returncode:
        detail = (result.stderr or result.stdout or "").strip() if capture else ""
        raise ReuseError(f"{Path(argv[0]).name} failed" + (f": {detail[-600:]}" if detail else ""))
    return result


def offer_manifest(root: Path, expected: str) -> Path:
    root = physical_dir(root, "WebKit source offer root")
    manifest = regular_file(root / "manifest.json", "WebKit source offer manifest")
    if re.fullmatch(r"[0-9a-f]{64}", expected) is None or sha256_file(manifest) != expected:
        raise ReuseError("WebKit source offer manifest SHA-256 mismatch")
    return manifest


def runtime_notices(project: Path, app: Path, offer_root: Path, digest: str, *, install: bool) -> None:
    frameworks = app / RUNTIME_RELATIVE
    command = [sys.executable, "-B", str(project / "scripts/webkit_runtime_notices.py"),
               "--install" if install else "--verify", "--app", str(app),
               "--runtime-frameworks", str(frameworks), "--source-offer-root", str(offer_root),
               "--source-offer-manifest-sha256", digest, "--project-root", str(project)]
    run_checked(command)


def app_and_host(project: Path, source_app: Path) -> tuple[dict, dict, Path, Path, int, int]:
    source_info, source_app = app_metadata(source_app)
    source_version = source_info.get("CFBundleShortVersionString")
    source_build = source_info.get("CFBundleVersion")
    if (source_info.get("CFBundleIdentifier") != "app.neantik.desktop"
            or source_info.get("NeAntikEngineScope") != "chromium-owned-webkit"
            or not isinstance(source_version, str) or re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", source_version) is None
            or not isinstance(source_build, str)
            or not source_build.isdigit()):
        raise ReuseError("source app identity or owned-WebKit marker is invalid")
    source_host_path = source_app / SOURCE_APP_RELATIVE
    source_host, _ = app_metadata(source_host_path, host=True)
    if (source_host.get("CFBundleIdentifier") != "app.neantik.desktop.webkit-host"
            or source_host.get("CFBundleExecutable") != "NeAntikWebKitHost"
            or source_host.get("CFBundleShortVersionString") != source_version
            or source_host.get("CFBundleVersion") != source_build):
        raise ReuseError("source host identity/version does not match the signed manager")
    target_info = read_plist(project / "Resources/Info.plist", "candidate Resources/Info.plist")
    target_version = target_info.get("CFBundleShortVersionString")
    target_build = target_info.get("CFBundleVersion")
    if (target_info.get("CFBundleIdentifier") != "app.neantik.desktop"
            or not isinstance(target_version, str) or re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", target_version) is None
            or not isinstance(target_build, str)
            or not target_build.isdigit()):
        raise ReuseError("candidate manager identity/version is invalid")
    if tuple(map(int, target_version.split("."))) <= tuple(map(int, source_version.split("."))):
        raise ReuseError("candidate version must be newer than the source app")
    if int(target_build) <= int(source_build):
        raise ReuseError("candidate build must be newer than the source app")
    return source_info, source_host, source_app, source_host_path, int(target_build), int(source_build)


def read_receipt(path: Path) -> dict:
    path = regular_file(path, "reuse preflight receipt")
    try:
        receipt = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, UnicodeError, json.JSONDecodeError) as error:
        raise ReuseError("reuse preflight receipt is invalid JSON") from error
    if receipt.get("schemaVersion") != REUSE_SCHEMA or receipt.get("status") != "PASS_REUSED_WEBKIT_SOURCE_PREFLIGHT":
        raise ReuseError("reuse preflight receipt is not an accepted source binding")
    return receipt


def preflight(args: argparse.Namespace) -> dict:
    project = physical_dir(args.project_root, "project root")
    candidate_root = registered_root(project, args.candidate_root)
    source_app = physical_dir(args.source_app, "source app")
    archive = regular_file(args.source_archive, "source app archive")
    offer_root = physical_dir(args.source_offer_root, "WebKit source offer root")
    manifest = offer_manifest(offer_root, args.source_offer_manifest_sha256)
    record, record_path, archive_sha, archive_size = release_source(project)
    source_info, source_host, source_app, source_host_path, target_build, source_build = app_and_host(project, source_app)
    verify_source_identity(source_info, source_host, record)
    verify_zip_extraction(archive, source_app, archive_sha, archive_size)
    run_checked(["/usr/bin/codesign", "--verify", "--deep", "--strict", str(source_app)])
    frameworks = source_app / RUNTIME_RELATIVE
    _, framework_hash = framework_manifest(frameworks)
    runtime_notices(project, source_app, offer_root, args.source_offer_manifest_sha256, install=False)
    manager_relay = source_info.get("NeAntikWebKitRelayOnlyEnabled", False)
    if type(manager_relay) is not bool:
        raise ReuseError("source manager relay-only capability must be a boolean")
    candidate_info = read_plist(project / "Resources/Info.plist", "candidate Resources/Info.plist")
    receipt = {
        "schemaVersion": REUSE_SCHEMA,
        "status": "PASS_REUSED_WEBKIT_SOURCE_PREFLIGHT",
        "releaseQualified": False,
        "projectRoot": str(project),
        "candidateRoot": str(candidate_root),
        "sourceApp": str(source_app),
        "sourceReleaseRecord": str(record_path),
        "sourceReleaseRecordSHA256": sha256_file(record_path),
        "sourceArchive": str(archive),
        "sourceArchiveSHA256": sha256_file(archive),
        "sourceAppVersion": record["version"],
        "sourceAppBuild": record["build"],
        "sourceHostVersion": source_host["CFBundleShortVersionString"],
        "sourceHostBuild": source_host["CFBundleVersion"],
        "sourceFrameworkManifestSHA256": framework_hash,
        "sourceOfferRoot": str(offer_root),
        "sourceOfferManifest": str(manifest),
        "sourceOfferManifestSHA256": args.source_offer_manifest_sha256,
        "targetVersion": candidate_info["CFBundleShortVersionString"],
        "targetBuild": candidate_info["CFBundleVersion"],
        "relayOnly": manager_relay,
    }
    receipt_path = Path(args.receipt)
    if receipt_path.exists() or receipt_path.is_symlink():
        raise ReuseError("reuse preflight receipt already exists")
    receipt_path.parent.mkdir(parents=True, exist_ok=True)
    with receipt_path.open("x", encoding="utf-8") as stream:
        stream.write(json.dumps(receipt, sort_keys=True, indent=2) + "\n")
    return receipt


def update_host_version(host: Path, version: str, build: str) -> None:
    info_path = host / "Contents/Info.plist"
    info = read_plist(info_path, "candidate WebKit host Info.plist")
    info["CFBundleShortVersionString"] = version
    info["CFBundleVersion"] = build
    original_mode = info_path.stat(follow_symlinks=False).st_mode & 0o777
    with tempfile.NamedTemporaryFile(prefix=".reused-webkit-host-info-", dir=info_path.parent,
                                     delete=False) as stream:
        temporary = Path(stream.name)
        os.fchmod(stream.fileno(), original_mode)
        stream.write(plistlib.dumps(info, fmt=plistlib.FMT_XML, sort_keys=True))
        stream.flush()
        os.fsync(stream.fileno())
    try:
        os.replace(temporary, info_path)
    finally:
        temporary.unlink(missing_ok=True)


def configure_manager_webkit_flags(info: dict, relay_only: bool) -> dict:
    if type(relay_only) is not bool:
        raise ReuseError("preflight relay-only capability must be a boolean")
    expected = {
        "NeAntikEngineScope": "chromium-owned-webkit",
        "NeAntikWebKitRelayOnlyEnabled": relay_only,
        "NeAntikWebKitDetachedPresenterV1": True,
    }
    for key, value in expected.items():
        if key not in info:
            continue
        existing = info[key]
        if key == "NeAntikEngineScope":
            if existing != value:
                raise ReuseError("candidate manager has a conflicting WebKit engine scope")
        elif type(existing) is not bool or existing is not value:
            raise ReuseError(f"candidate manager has a conflicting {key} capability")
    configured = dict(info)
    configured.update(expected)
    return configured


def write_manager_info(info_path: Path, info: dict) -> None:
    original_mode = info_path.stat(follow_symlinks=False).st_mode & 0o777
    with tempfile.NamedTemporaryFile(prefix=".reused-webkit-manager-info-", dir=info_path.parent,
                                     delete=False) as stream:
        temporary = Path(stream.name)
        os.fchmod(stream.fileno(), original_mode)
        stream.write(plistlib.dumps(info, fmt=plistlib.FMT_XML, sort_keys=True))
        stream.flush()
        os.fsync(stream.fileno())
    try:
        os.replace(temporary, info_path)
    finally:
        temporary.unlink(missing_ok=True)


def apply(args: argparse.Namespace) -> dict:
    project = physical_dir(args.project_root, "project root")
    receipt = read_receipt(Path(args.receipt))
    candidate_root = registered_root(project, args.candidate_root)
    source_app = physical_dir(args.source_app, "source app")
    archive = regular_file(args.source_archive, "source app archive")
    offer_root = physical_dir(args.source_offer_root, "WebKit source offer root")
    manifest = offer_manifest(offer_root, args.source_offer_manifest_sha256)
    if (str(project) != receipt.get("projectRoot")
            or str(candidate_root) != receipt.get("candidateRoot")
            or str(source_app) != receipt.get("sourceApp")
            or str(archive) != receipt.get("sourceArchive")
            or str(offer_root) != receipt.get("sourceOfferRoot")
            or sha256_file(archive) != receipt.get("sourceArchiveSHA256")
            or sha256_file(manifest) != receipt.get("sourceOfferManifestSHA256")
            or args.source_offer_manifest_sha256 != receipt.get("sourceOfferManifestSHA256")):
        raise ReuseError("reuse inputs differ from the preflight receipt")
    record, _, archive_sha, archive_size = release_source(project)
    verify_zip_extraction(archive, source_app, archive_sha, archive_size)
    candidate_app = candidate_root / "NeAntik.app"
    manager, candidate_app = app_metadata(candidate_app)
    manager = configure_manager_webkit_flags(manager, receipt.get("relayOnly"))
    version = manager.get("CFBundleShortVersionString")
    build = manager.get("CFBundleVersion")
    target_info = read_plist(project / "Resources/Info.plist", "candidate Resources/Info.plist")
    if (version != receipt.get("targetVersion") or build != receipt.get("targetBuild")
            or version != target_info.get("CFBundleShortVersionString")
            or build != target_info.get("CFBundleVersion")
            or not isinstance(build, str) or not build.isdigit()
            or manager.get("CFBundleIdentifier") != "app.neantik.desktop"
            or manager.get("NeAntikEngineScope") != "chromium-owned-webkit"
            or manager.get("NeAntikWebKitDetachedPresenterV1") is not True
            or manager.get("NeAntikWebKitRelayOnlyEnabled") is not receipt.get("relayOnly")):
        raise ReuseError("candidate manager metadata does not preserve the qualified WebKit mode")
    write_manager_info(candidate_app / "Contents/Info.plist", manager)
    if args.identity != IDENTITY_SHA1:
        raise ReuseError("WebKit reuse requires the pinned Developer ID identity")
    host = candidate_app / SOURCE_APP_RELATIVE
    host_info, host = app_metadata(host, host=True)
    source_host_info = read_plist(source_app / SOURCE_APP_RELATIVE / "Contents/Info.plist", "source host Info.plist")
    if (host_info.get("CFBundleIdentifier") != "app.neantik.desktop.webkit-host"
            or host_info.get("CFBundleShortVersionString") != receipt.get("sourceHostVersion")
            or host_info.get("CFBundleVersion") != receipt.get("sourceHostBuild")
            or source_host_info.get("CFBundleIdentifier") != host_info.get("CFBundleIdentifier")):
        raise ReuseError("candidate nested host does not match the exact signed source host")
    source_exec = source_app / SOURCE_APP_RELATIVE / "Contents/MacOS/NeAntikWebKitHost"
    candidate_exec = host / "Contents/MacOS/NeAntikWebKitHost"
    if sha256_file(source_exec) != sha256_file(candidate_exec):
        raise ReuseError("candidate host executable differs from the verified source host")
    source_stable_host = stable_host_manifest(source_app / SOURCE_APP_RELATIVE)
    if stable_host_manifest(host, allow_resigned_executable=True) != stable_host_manifest(
            source_app / SOURCE_APP_RELATIVE, allow_resigned_executable=True):
        raise ReuseError("candidate WebKit host payload differs from the verified signed source host")
    frameworks = host / "Contents/Frameworks"
    _, before_hash = framework_manifest(frameworks)
    if before_hash != receipt.get("sourceFrameworkManifestSHA256"):
        raise ReuseError("candidate WebKit Frameworks differ from the verified source payload")
    run_checked(["/usr/bin/codesign", "--verify", "--deep", "--strict", str(host)])

    update_host_version(host, version, build)
    run_checked(["/usr/bin/codesign", "--force", "--options", "runtime", "--timestamp",
                 "--preserve-metadata=entitlements,requirements,flags", "--sign", args.identity,
                 str(host)])
    run_checked(["/usr/bin/codesign", "--verify", "--deep", "--strict", str(host)])
    _, after_hash = framework_manifest(frameworks)
    if after_hash != before_hash:
        raise ReuseError("WebKit Frameworks changed while updating the host version")
    if stable_host_manifest(host) != source_stable_host:
        raise ReuseError("WebKit host payload changed beyond its version metadata and outer signature")
    host_info = read_plist(host / "Contents/Info.plist", "updated WebKit host Info.plist")
    if host_info.get("CFBundleShortVersionString") != version or host_info.get("CFBundleVersion") != build:
        raise ReuseError("updated WebKit host version/build does not match the manager")

    run_checked([sys.executable, "-B", str(project / "scripts/verify-webkit-host-pin.py"),
                 str(candidate_app), "--refresh-pin"])
    runtime_notices(project, candidate_app, offer_root, args.source_offer_manifest_sha256, install=True)
    run_checked([sys.executable, "-B", str(project / "scripts/verify-webkit-host-pin.py"),
                 str(candidate_app), "--require-network-sandbox-pin", "--require-detached-presenter"])
    runtime_notices(project, candidate_app, offer_root, args.source_offer_manifest_sha256, install=False)
    _, final_hash = framework_manifest(frameworks)
    if final_hash != receipt.get("sourceFrameworkManifestSHA256"):
        raise ReuseError("final candidate WebKit Frameworks differ from the v1.1.0 source payload")
    output = {
        "schemaVersion": REUSE_SCHEMA,
        "status": "PASS_REUSED_WEBKIT_PAYLOAD_EXACT",
        "releaseQualified": False,
        "candidateApp": str(candidate_app),
        "sourceArchiveSHA256": receipt["sourceArchiveSHA256"],
        "sourceOfferManifestSHA256": args.source_offer_manifest_sha256,
        "sourceFrameworkManifestSHA256": receipt["sourceFrameworkManifestSHA256"],
        "candidateFrameworkManifestSHA256": final_hash,
        "candidateVersion": version,
        "candidateBuild": build,
        "sourceHostVersion": receipt["sourceHostVersion"],
        "sourceHostBuild": receipt["sourceHostBuild"],
        "candidateHostVersion": version,
        "candidateHostBuild": build,
    }
    output_path = candidate_root / "reused-webkit-payload-receipt.json"
    if output_path.exists() or output_path.is_symlink():
        raise ReuseError("reused WebKit payload receipt already exists")
    with output_path.open("x", encoding="utf-8") as stream:
        stream.write(json.dumps(output, sort_keys=True, indent=2) + "\n")
    return output


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    subparsers = parser.add_subparsers(dest="command", required=True)
    pre = subparsers.add_parser("preflight")
    pre.add_argument("--project-root", type=Path, required=True)
    pre.add_argument("--candidate-root", type=Path, required=True)
    pre.add_argument("--source-app", type=Path, required=True)
    pre.add_argument("--source-archive", type=Path, required=True)
    pre.add_argument("--source-offer-root", type=Path, required=True)
    pre.add_argument("--source-offer-manifest-sha256", required=True)
    pre.add_argument("--receipt", type=Path, required=True)
    app = subparsers.add_parser("apply")
    app.add_argument("--project-root", type=Path, required=True)
    app.add_argument("--candidate-root", type=Path, required=True)
    app.add_argument("--source-app", type=Path, required=True)
    app.add_argument("--source-archive", type=Path, required=True)
    app.add_argument("--source-offer-root", type=Path, required=True)
    app.add_argument("--source-offer-manifest-sha256", required=True)
    app.add_argument("--receipt", type=Path, required=True)
    app.add_argument("--identity", required=True)
    args = parser.parse_args()
    try:
        result = preflight(args) if args.command == "preflight" else apply(args)
    except (OSError, ReuseError, ValueError, KeyError, TypeError) as error:
        print(f"FAIL: {error}", file=sys.stderr)
        return 1
    print(json.dumps(result, ensure_ascii=False, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
