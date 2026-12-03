import importlib.util
import stat
import struct
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch
from zipfile import ZipFile, ZipInfo


SCRIPT = Path(__file__).resolve().parents[1] / "reuse-qualified-webkit.py"
SPEC = importlib.util.spec_from_file_location("reuse_qualified_webkit", SCRIPT)
REUSE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(REUSE)


class QualifiedWebKitReuseTests(unittest.TestCase):
    def test_wrong_public_archive_hash_is_rejected(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            archive = root / "fixture.zip"
            archive.write_bytes(b"unapproved bytes")
            app = root / "NeAntik.app"
            app.mkdir()
            with self.assertRaisesRegex(REUSE.ReuseError, "archive differs"):
                REUSE.verify_zip_extraction(archive, app, "0" * 64, archive.stat().st_size)

    def test_zip_binding_covers_permissions_and_empty_directories(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            app = root / "NeAntik.app"
            contents = app / "Contents"
            contents.mkdir(parents=True)
            app.chmod(0o755)
            contents.chmod(0o755)
            executable = contents / "fixture"
            executable.write_bytes(b"exact bytes")
            executable.chmod(0o755)
            archive = root / "exact.zip"
            with ZipFile(archive, mode="w") as bundle:
                for filename, mode, payload in (
                    ("NeAntik.app/", stat.S_IFDIR | 0o755, b""),
                    ("NeAntik.app/Contents/", stat.S_IFDIR | 0o755, b""),
                    ("NeAntik.app/Contents/fixture", stat.S_IFREG | 0o755, b"exact bytes"),
                ):
                    entry = ZipInfo(filename)
                    entry.create_system = 3
                    entry.external_attr = mode << 16
                    bundle.writestr(entry, payload)
            args = (archive, app, REUSE.sha256_file(archive), archive.stat().st_size)
            REUSE.verify_zip_extraction(*args)
            executable.chmod(0o644)
            with self.assertRaisesRegex(REUSE.ReuseError, "permissions differ"):
                REUSE.verify_zip_extraction(*args)
            executable.chmod(0o755)
            (contents / "unexpected-empty").mkdir()
            with self.assertRaisesRegex(REUSE.ReuseError, "path set differs"):
                REUSE.verify_zip_extraction(*args)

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

    def test_host_code_comparison_accepts_only_signature_size_and_payload_changes(self):
        def macho(signature):
            signature_at, linkedit_at = 512, 128
            linkedit_size = signature_at + len(signature) - linkedit_at
            header = struct.pack("<8I", 0xfeedfacf, 0x0100000c, 0, 2, 2, 88, 0, 0)
            linkedit = struct.pack("<II16sQQQQIIII", 0x19, 72, b"__LINKEDIT", 0, 16384,
                                   linkedit_at, linkedit_size, 1, 1, 0, 0)
            command = struct.pack("<4I", 0x1d, 16, signature_at, len(signature))
            return (header + linkedit + command).ljust(signature_at, b"\0") + signature

        with tempfile.TemporaryDirectory() as directory:
            first = Path(directory) / "publisher"
            second = Path(directory) / "resigned"
            first.write_bytes(macho(b"first signature"))
            second.write_bytes(macho(b"different, longer signature"))
            saved = REUSE.signed_arm64_code_sha256(first)
            self.assertEqual(REUSE.signed_arm64_code_sha256(second), saved)
            changed = bytearray(second.read_bytes())
            changed[224] ^= 1
            second.write_bytes(changed)
            self.assertNotEqual(REUSE.signed_arm64_code_sha256(second), saved)
            second.write_bytes(macho(b"signature plus malformed tail") + b"unbound tail")
            with self.assertRaisesRegex(REUSE.ReuseError, "outside the final __LINKEDIT range"):
                REUSE.signed_arm64_code_sha256(second)

    def test_adopts_a_separate_verified_donor_and_refuses_symlink_parent(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            source = root / "Donor.app"
            payload = source / "Contents/Frameworks/Example.framework/Example"
            payload.parent.mkdir(parents=True)
            payload.write_bytes(b"owned source image")
            payload.chmod(0o755)
            payload.with_name("Current").symlink_to("Example")
            app = root / "NeAntik.app"
            (app / "Contents").mkdir(parents=True)
            host = REUSE.stage_candidate_host(app, source)
            self.assertEqual(host, app / REUSE.SOURCE_APP_RELATIVE)
            self.assertEqual(REUSE.stable_host_manifest(host), REUSE.stable_host_manifest(source))
            copy = host / payload.relative_to(source)
            copy.chmod(0o644)
            self.assertNotEqual(REUSE.stable_host_manifest(host), REUSE.stable_host_manifest(source))

            bad = root / "Bad.app"
            (bad / "Contents").mkdir(parents=True)
            (bad / "Contents/Helpers").symlink_to(source / "Contents")
            with self.assertRaisesRegex(REUSE.ReuseError, "WebKit parent is unsafe"):
                REUSE.stage_candidate_host(bad, source)
            self.assertFalse((source / "Contents/webkit-v1").exists())

    def test_adoption_never_replaces_a_concurrently_created_host(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            source = root / "Donor.app"
            source.mkdir()
            (source / "signed-payload").write_bytes(b"exact donor")
            app = root / "NeAntik.app"
            (app / "Contents").mkdir(parents=True)
            expected = app / REUSE.SOURCE_APP_RELATIVE
            rename = REUSE._rename_exclusive

            def competing_adoption(*args):
                expected.mkdir()
                return rename(*args)

            with patch.object(REUSE, "_rename_exclusive", side_effect=competing_adoption):
                with self.assertRaisesRegex(REUSE.ReuseError, "appeared during adoption"):
                    REUSE.stage_candidate_host(app, source)
            self.assertTrue(expected.is_dir())
            self.assertEqual(list(expected.iterdir()), [])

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
