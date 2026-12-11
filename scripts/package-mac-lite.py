#!/usr/bin/env python3
"""Stage the standalone NeAntik Lite Apple Silicon app for Developer ID signing."""

import argparse
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys


PROJECT = Path(__file__).resolve().parent.parent
IDENTIFIER = "app.neantik.desktop.lite"
PRODUCT = "NeAntik Lite"
VERSION, BUILD = "1.0.10", "11"


def prepare(executable: Path, destination: Path, *, protected: bool = False) -> None:
    if destination.exists() or destination.is_symlink() or destination.name != f"{PRODUCT}.app":
        raise ValueError("Pass an absent NeAntik Lite.app inside a release staging directory")
    if not executable.is_file() or executable.name != "NeAntik":
        raise ValueError("Pass the release SwiftPM NeAntik executable")
    architecture = subprocess.check_output(["/usr/bin/lipo", "-archs", executable], text=True).strip()
    if architecture != "arm64":
        raise ValueError("The Mac Lite release requires an arm64-only manager")

    version, build = ("1.1.0", "12") if protected else (VERSION, BUILD)
    contents = destination / "Contents"
    resources = contents / "Resources"
    binary = contents / "MacOS" / "NeAntik"
    binary.parent.mkdir(parents=True)
    resources.mkdir()
    source = PROJECT / "Resources"
    shutil.copy2(executable, binary)
    subprocess.run([sys.executable, "-B", PROJECT / "scripts/sanitize-manager-rpaths.py", binary], check=True)
    subprocess.run(["/usr/bin/xcrun", "strip", "-S", binary], check=True)

    info = plistlib.loads((source / "Info.plist").read_bytes())
    info.update(CFBundleIdentifier=IDENTIFIER, CFBundleName=PRODUCT, CFBundleDisplayName=PRODUCT,
                CFBundleShortVersionString=version, CFBundleVersion=build,
                NeAntikEngineScope="external-browsers-system-webkit",
                NeAntikUpdateChannelEnabled=False, NeAntikBrowserDataBackupEnabled=False)
    if protected:
        info["NeAntikEngineScope"] = "external-browsers-owned-webkit"
        info["NeAntikWebKitDetachedPresenterV1"] = True
    for key in ("NeAntikUpdateManifestURL", "NeAntikUpdatePublicKeyBase64", "NeAntikUpdatePublicKeyID"):
        info[key] = ""
    info.pop("NeAntikUpdateOwnerContinuityRequired", None)
    (contents / "Info.plist").write_bytes(plistlib.dumps(info))
    (contents / "PkgInfo").write_text("APPLNANT")
    for name in ("NeAntik.icns", "PrivacyInfo.xcprivacy"):
        shutil.copy2(source / name, resources / name)
    for language in ("ru", "en"):
        local = resources / f"{language}.lproj"
        shutil.copytree(source / local.name, local)
        info_strings = local / "InfoPlist.strings"
        subprocess.run(["/usr/bin/plutil", "-convert", "xml1", info_strings], check=True)
        subprocess.run(["/usr/bin/plutil", "-replace", "CFBundleName", "-string", PRODUCT, info_strings], check=True)
        subprocess.run(["/usr/bin/plutil", "-replace", "CFBundleDisplayName", "-string", PRODUCT, info_strings], check=True)

    shutil.copytree(source / "SiteProtection", resources / "SiteProtection")
    subprocess.run([sys.executable, "-B", PROJECT / "scripts/verify_site_protection_package.py",
                    "--project-root", PROJECT, "--app", destination], check=True)
    for name in ("LICENSE", "NOTICE", "THIRD_PARTY_NOTICES.md"):
        shutil.copy2(PROJECT / name, resources / name)
    source_url = f"https://github.com/AffPapa/neantik/tree/lite-v{version}"
    engine_notice = ("Protected profiles use bundled WebKit. See NeAntikRuntimeNotices.md."
                     if protected else "Uses system WebKit. No browser engine is bundled.")
    (resources / "Source.txt").write_text(f"NeAntik Lite {version} (build {build})\n"
        f"Corresponding source under MPL-2.0: {source_url}\n{engine_notice}\n")
    if protected:
        (resources / "NeAntikRuntimeNotices.md").write_text("# NeAntik Lite runtime notices\n")
        notices = resources / "NeAntikRuntimeCompliance"
        notices.mkdir()
        (notices / "THIRD-PARTY-NOTICES.html").write_text(
            '<!doctype html><html lang="en"><head><meta charset="utf-8"><title>Third-party notices</title>'
            '</head><body><h1>NeAntik Lite third-party notices</h1></body></html>\n')



if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("executable", type=Path)
    parser.add_argument("destination", type=Path)
    parser.add_argument("--protected", action="store_true", help="Stage the manager for the separately packaged, signed owned WebKit host")
    arguments = parser.parse_args()
    prepare(arguments.executable, arguments.destination, protected=arguments.protected)
