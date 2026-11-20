import importlib.util
import tempfile
import unittest
from pathlib import Path


SCRIPT = Path(__file__).resolve().parents[1] / "reuse-qualified-webkit.py"
SPEC = importlib.util.spec_from_file_location("reuse_qualified_webkit", SCRIPT)
REUSE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(REUSE)


class QualifiedWebKitReuseTests(unittest.TestCase):
    def test_wrong_public_archive_hash_is_rejected(self):
        project = SCRIPT.parents[1]
        source_root = project / "dist/private/source-inputs/v1.1.0-214"
        archive = source_root / "NeAntik-1.1.0-arm64-notarized.zip"
        app = source_root / "extracted/NeAntik.app"
        _record, _path, digest, size = REUSE.release_source(project)
        with self.assertRaisesRegex(REUSE.ReuseError, "archive differs"):
            REUSE.verify_zip_extraction(archive, app, "0" * 64, size)

    def test_wrong_source_version_or_build_is_rejected(self):
        record = {"version": "1.1.0", "build": "214"}
        manager = {
            "CFBundleIdentifier": "app.neantik.desktop",
            "NeAntikEngineScope": "chromium-owned-webkit",
            "CFBundleShortVersionString": "1.1.1",
            "CFBundleVersion": "222",
        }
        host = {
            "CFBundleIdentifier": "app.neantik.desktop.webkit-host",
            "CFBundleExecutable": "NeAntikWebKitHost",
            "CFBundleShortVersionString": "1.1.0",
            "CFBundleVersion": "214",
        }
        with self.assertRaisesRegex(REUSE.ReuseError, "source app version/build"):
            REUSE.verify_source_identity(manager, host, record)
        manager["CFBundleShortVersionString"] = "1.1.0"
        manager["CFBundleVersion"] = "214"
        host["CFBundleVersion"] = "213"
        with self.assertRaisesRegex(REUSE.ReuseError, "source host identity/version"):
            REUSE.verify_source_identity(manager, host, record)

    def test_framework_or_host_payload_tamper_changes_manifest(self):
        with tempfile.TemporaryDirectory() as directory:
            host = Path(directory) / "NeAntikWebKitHost.app"
            framework = host / "Contents/Frameworks/Example.framework"
            framework.mkdir(parents=True)
            payload = framework / "Example"
            payload.write_bytes(b"approved")
            before_framework, _ = REUSE.framework_manifest(host / "Contents/Frameworks")
            before_host = REUSE.stable_host_manifest(host)
            payload.write_bytes(b"tampered")
            after_framework, _ = REUSE.framework_manifest(host / "Contents/Frameworks")
            after_host = REUSE.stable_host_manifest(host)
            self.assertNotEqual(before_framework, after_framework)
            self.assertNotEqual(before_host, after_host)

    def test_unregistered_candidate_root_is_rejected(self):
        project = SCRIPT.parents[1]
        with tempfile.TemporaryDirectory() as directory:
            with self.assertRaises(REUSE.ReuseError):
                REUSE.registered_root(project, Path(directory))

    def test_missing_source_offer_is_rejected(self):
        with tempfile.TemporaryDirectory() as directory:
            missing = Path(directory) / "missing-offer"
            with self.assertRaisesRegex(REUSE.ReuseError, "source offer root"):
                REUSE.offer_manifest(missing, "0" * 64)

    def test_missing_manager_flags_are_set_from_source_receipt(self):
        configured = REUSE.configure_manager_webkit_flags({"CFBundleIdentifier": "app.neantik.desktop"}, True)
        self.assertEqual(configured["NeAntikEngineScope"], "chromium-owned-webkit")
        self.assertIs(configured["NeAntikWebKitRelayOnlyEnabled"], True)
        self.assertIs(configured["NeAntikWebKitDetachedPresenterV1"], True)

    def test_existing_supported_manager_flags_are_preserved(self):
        flags = {
            "NeAntikEngineScope": "chromium-owned-webkit",
            "NeAntikWebKitRelayOnlyEnabled": True,
            "NeAntikWebKitDetachedPresenterV1": True,
        }
        self.assertEqual(REUSE.configure_manager_webkit_flags(flags, True), flags)

    def test_conflicting_or_unsupported_manager_flags_are_rejected(self):
        for key, value in (
            ("NeAntikEngineScope", "chromium-only"),
            ("NeAntikWebKitRelayOnlyEnabled", False),
            ("NeAntikWebKitRelayOnlyEnabled", "true"),
            ("NeAntikWebKitDetachedPresenterV1", False),
            ("NeAntikWebKitDetachedPresenterV1", 1),
        ):
            with self.subTest(key=key, value=value):
                with self.assertRaises(REUSE.ReuseError):
                    REUSE.configure_manager_webkit_flags({key: value}, True)


if __name__ == "__main__":
    unittest.main()
