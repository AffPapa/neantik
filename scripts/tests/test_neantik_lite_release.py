from __future__ import annotations

import importlib.util
import os
import plistlib
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path


SCRIPT = Path(__file__).resolve().parents[1] / "neantik_lite_release.py"
SPEC = importlib.util.spec_from_file_location("neantik_lite_release", SCRIPT)
assert SPEC and SPEC.loader
MODULE = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = MODULE
SPEC.loader.exec_module(MODULE)


def make_app(path: Path, *, bundle_id: str = MODULE.BUNDLE_ID, team: str = MODULE.TEAM_ID,
             version: str = "1.0.3", build: str = "4", source_version: str | None = None) -> None:
    contents = path / "Contents"
    (contents / "MacOS").mkdir(parents=True)
    resources = contents / "Resources"
    resources.mkdir()
    (contents / "MacOS" / "NeAntik").write_bytes(b"manager-binary")
    info = {
        "CFBundleIdentifier": bundle_id,
        "CFBundleName": MODULE.PRODUCT,
        "CFBundleExecutable": "NeAntik",
        "CFBundlePackageType": "APPL",
        "LSMinimumSystemVersion": "14.0",
        "CFBundleShortVersionString": version,
        "CFBundleVersion": build,
        "NeAntikDeveloperTeamIdentifier": team,
        "NeAntikEngineScope": "external-browsers-system-webkit",
        "NeAntikUpdateChannelEnabled": False,
        "NeAntikBrowserDataBackupEnabled": False,
    }
    (contents / "Info.plist").write_bytes(plistlib.dumps(info))
    source_version = source_version or version
    (resources / "Source.txt").write_text(
        f"NeAntik Lite {source_version} (build {build})\n"
        f"Corresponding source under MPL-2.0: https://github.com/AffPapa/neantik/tree/lite-v{source_version}\n"
        "Uses system WebKit. No browser engine is bundled.\n",
        encoding="utf-8",
    )


def make_zip(app: Path, archive: Path) -> None:
    with zipfile.ZipFile(archive, "w", zipfile.ZIP_DEFLATED) as bundle:
        for path in app.rglob("*"):
            bundle.write(path, path.relative_to(app.parent).as_posix())


def signed_display(*, team: str = MODULE.TEAM_ID, flags: str = "0x10000(runtime)",
                   timestamp: bool = True, authority: str = "Developer ID Application: NeAntik (H6VGU2M6JD)") -> str:
    result = f"CodeDirectory v=20500 size=42404 flags={flags} hashes=1318+3 location=embedded\n"
    result += f"Authority={authority}\nTeamIdentifier={team}\n"
    if timestamp:
        result += "Timestamp=2026-12-10 00:00:00\n"
    return result


class LiteReleaseTests(unittest.TestCase):
    def test_manager_target_requires_one_sonoma_macos_image(self):
        for report in ("platform MACOS\nminos 15.4", "platform IOS\nminos 14.0",
                       "platform MACOS\nsdk 14.0", "platform MACOS\nminos 14.0\nminos 15.4"):
            with self.subTest(report=report), self.assertRaises(MODULE.LiteReleaseError):
                MODULE.verify_manager_target(Path("NeAntik"), lambda _: report)

    def test_rejects_fixture_markers_even_with_lite_bundle_id(self):
        with tempfile.TemporaryDirectory() as temporary:
            app = Path(temporary) / f"{MODULE.PRODUCT}.app"
            make_app(app)
            path = app / "Contents/Info.plist"
            info = plistlib.loads(path.read_bytes())
            info["NeAntikLiteRouteFixture"] = {}
            path.write_bytes(plistlib.dumps(info))
            with self.assertRaisesRegex(MODULE.LiteReleaseError, "fixture"):
                MODULE.app_info(app)

    def test_refuses_direct_bundle_id(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            app = Path(temporary) / f"{MODULE.PRODUCT}.app"
            make_app(app, bundle_id="app.neantik.desktop")
            with self.assertRaisesRegex(MODULE.LiteReleaseError, "CFBundleIdentifier"):
                MODULE.app_info(app)

    def test_refuses_wrong_team_and_missing_hardened_runtime_or_timestamp(self) -> None:
        app = Path("/unused/NeAntik Lite.app")
        executable = Path("/unused/NeAntik Lite.app/Contents/MacOS/NeAntik")

        def runner_for(display: str):
            def runner(command):
                if command[1:3] == ["-archs", str(executable)]:
                    return "arm64"
                if command[1] == "--display":
                    return display
                return "ok"
            return runner

        with self.assertRaisesRegex(MODULE.LiteReleaseError, "pinned Developer ID"):
            MODULE.verify_signature(app, executable, runner_for(signed_display(team="OTHERTEAM1")))
        with self.assertRaisesRegex(MODULE.LiteReleaseError, "Hardened Runtime"):
            MODULE.verify_signature(app, executable, runner_for(signed_display(flags="0x0(none)")))
        with self.assertRaisesRegex(MODULE.LiteReleaseError, "timestamp"):
            MODULE.verify_signature(app, executable, runner_for(signed_display(timestamp=False)))

    def test_refuses_wrong_architecture_and_source_offer_version(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            app = Path(temporary) / f"{MODULE.PRODUCT}.app"
            make_app(app, source_version="1.0.2")
            with self.assertRaisesRegex(MODULE.LiteReleaseError, "source offer"):
                MODULE.app_info(app)
        app = Path("/unused/NeAntik Lite.app")
        executable = Path("/unused/NeAntik Lite.app/Contents/MacOS/NeAntik")

        def runner(command):
            if command[1:3] == ["-archs", str(executable)]:
                return "arm64 x86_64"
            return signed_display()
        with self.assertRaisesRegex(MODULE.LiteReleaseError, "only arm64"):
            MODULE.verify_signature(app, executable, runner)

    def test_refuses_unsafe_archive_paths(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            archive = Path(temporary) / "unsafe.zip"
            with zipfile.ZipFile(archive, "w") as bundle:
                bundle.writestr("../escape", b"bad")
            with self.assertRaisesRegex(MODULE.LiteReleaseError, "only the Lite app"):
                MODULE.verify_archive_members(archive)

    def test_protected_archive_links_match_only_the_signed_tree(self):
        link = "Contents/Frameworks/Example.framework/Versions/Current"
        expected = {link: "A"}
        cases = [
            ([(link, "A")], [], True),
            ([(link, "B")], [], False),
            ([(link, "A"), ("Contents/extra", "A")], [], False),
            ([(link, "A")], [link + "/payload"], False),
            ([], ["Contents/Info.plist"], False),
        ]
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / "protected.zip"
            for symlinks, files, valid in cases:
                with self.subTest(symlinks=symlinks, files=files):
                    with zipfile.ZipFile(path, "w") as archive:
                        for name, target in symlinks:
                            entry = zipfile.ZipInfo(f"{MODULE.PRODUCT}.app/{name}")
                            entry.external_attr = 0o120777 << 16
                            archive.writestr(entry, target)
                        for name in files:
                            archive.writestr(f"{MODULE.PRODUCT}.app/{name}", b"")
                    if valid:
                        MODULE.verify_archive_members(path, expected)
                    else:
                        with self.assertRaises(MODULE.LiteReleaseError):
                            MODULE.verify_archive_members(path, expected)

    def test_full_verification_binds_signature_notary_extraction_and_gatekeeper(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            app = root / f"{MODULE.PRODUCT}.app"
            make_app(app)
            archive = root / "NeAntik-Lite-1.0.3-arm64.zip"
            make_zip(app, archive)
            manifest = root / "release.json"
            calls = []

            def runner(command):
                calls.append(command)
                if command[1:3] == ["vtool", "-show-build"]:
                    return " platform MACOS\n minos 14.0\n sdk 27.2"
                if command[:2] == ["/usr/bin/lipo", "-archs"]:
                    return "arm64"
                if command[:3] == ["/usr/bin/codesign", "--display", "--verbose=4"]:
                    return signed_display()
                if command[:4] == ["/usr/bin/ditto", "-x", "-k", str(archive.resolve())]:
                    with zipfile.ZipFile(command[3]) as bundle:
                        bundle.extractall(command[4])
                        for item in bundle.infolist():
                            mode = item.external_attr >> 16
                            if mode:
                                os.chmod(Path(command[4]) / item.filename, mode & 0o777)
                    return "ok"
                if command[:3] == ["git", "-C", str(SCRIPT.parents[1])]:
                    return "a" * 40 if command[-1] == "HEAD" else ""
                return "ok"

            payload = MODULE.verify_candidate(
                app, archive, manifest,
                notarization_id="207e4786-17de-4cbb-a9fe-ddc853f0c304",
                runner=runner,
            )
            self.assertEqual(payload["checks"]["gatekeeper"], "accepted")
            self.assertEqual(payload["notarizationSubmissionID"], "207e4786-17de-4cbb-a9fe-ddc853f0c304")
            self.assertEqual(payload["archiveSHA256"], MODULE.sha256(archive))
            self.assertTrue(manifest.exists())
            self.assertTrue((root / (archive.name + ".sha256")).exists())
            self.assertTrue(any(command[:3] == ["/usr/sbin/spctl", "--assess", "--type"] for command in calls))
            plan = MODULE.publication_plan(manifest, archive)
            self.assertIn("gh release create lite-v1.0.3", plan)
            self.assertIn("--target " + "a" * 40, plan)

    def test_gatekeeper_failure_prevents_manifest(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            app = root / f"{MODULE.PRODUCT}.app"
            make_app(app)
            archive = root / "NeAntik-Lite-1.0.3-arm64.zip"
            make_zip(app, archive)
            manifest = root / "release.json"

            def runner(command):
                if command[1:3] == ["vtool", "-show-build"]:
                    return " platform MACOS\n minos 14.0\n sdk 27.2"
                if command[:2] == ["/usr/bin/lipo", "-archs"]:
                    return "arm64"
                if command[:3] == ["/usr/bin/codesign", "--display", "--verbose=4"]:
                    return signed_display()
                if command[:4] == ["/usr/bin/ditto", "-x", "-k", str(archive.resolve())]:
                    with zipfile.ZipFile(command[3]) as bundle:
                        bundle.extractall(command[4])
                        for item in bundle.infolist():
                            mode = item.external_attr >> 16
                            if mode:
                                os.chmod(Path(command[4]) / item.filename, mode & 0o777)
                    return "ok"
                if command[:3] == ["git", "-C", str(SCRIPT.parents[1])]:
                    return "a" * 40 if command[-1] == "HEAD" else ""
                if command and command[0] == "/usr/sbin/spctl":
                    raise MODULE.LiteReleaseError("Gatekeeper rejected candidate")
                return "ok"

            with self.assertRaisesRegex(MODULE.LiteReleaseError, "Gatekeeper"):
                MODULE.verify_candidate(
                    app, archive, manifest,
                    notarization_id="207e4786-17de-4cbb-a9fe-ddc853f0c304",
                    runner=runner,
                )
            self.assertFalse(manifest.exists())


if __name__ == "__main__":
    unittest.main()
