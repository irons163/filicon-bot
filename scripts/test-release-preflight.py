#!/usr/bin/env python3
"""Exercise release preflight in an isolated copy without building or signing."""
import base64
import hashlib
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parent.parent
FIXTURE_PUBLIC_KEY = "O2onvM62pC1io6jQKm8Nc2UyFXcd4kOmOsBIoYtZ2ik="


class ReleaseURLPreflightTests(unittest.TestCase):
    def setUp(self):
        self.fixture = tempfile.TemporaryDirectory(prefix="filicon-release-preflight-")
        self.addCleanup(self.fixture.cleanup)
        self.root = Path(self.fixture.name)
        scripts = self.root / "scripts"
        scripts.mkdir()
        shutil.copy2(ROOT / "scripts/release-macos.sh", scripts / "release-macos.sh")
        shutil.copy2(ROOT / "scripts/generate-update-feed.swift", scripts / "generate-update-feed.swift")
        support = self.root / "Support"
        support.mkdir()
        shutil.copy2(ROOT / "Support/Info.plist", support / "Info.plist")
        validator = ROOT / "scripts/validate-release-url.py"
        if validator.exists():
            shutil.copy2(validator, scripts / validator.name)
        derive = scripts / "derive-update-public-key.swift"
        derive.write_text("#!/bin/sh\nprintf '%s' \"$#\" > \"$TEST_DERIVE_ARG_COUNT\"\n"
                          "printf '%s' \"${FILICON_UPDATE_PRIVATE_KEY_BASE64+present}\" > \"$TEST_DERIVE_ENV\"\n"
                          "cat > \"$TEST_DERIVE_INPUT\"\nprintf '%s\\n' '" + FIXTURE_PUBLIC_KEY + "'\n")
        derive.chmod(0o700)
        key_reader = scripts / "read-update-feed-key.swift"
        key_reader.write_text("#!/bin/sh\nprintf '%s\\n' reached > \"$TEST_KEYCHAIN_MARKER\"\nexit 1\n")
        key_reader.chmod(0o700)
        package = scripts / "package-app.sh"
        package.write_text("#!/bin/sh\nprintf '%s\\n' reached > \"$TEST_PACKAGE_MARKER\"\n"
                           "printf '%s' \"${FILICON_UPDATE_PRIVATE_KEY_BASE64+present}\" > \"$TEST_PACKAGE_ENV\"\nexit 97\n")
        package.chmod(0o700)
        self.marker = self.root / "package-reached"
        self.keychain_marker = self.root / "keychain-reached"
        self.derive_count = self.root / "derive-arg-count"
        self.derive_input = self.root / "derive-input"
        self.derive_env = self.root / "derive-env"
        self.package_env = self.root / "package-env"

    def run_preflight(self, feed, notes="", signing_key=True, extra_env=None, trace=False, arguments=()):
        env = os.environ.copy()
        env.update({
            "VERSION": "99.99.99", "BUILD_NUMBER": "1", "RELEASE_TIER": "local",
            "SIGN_IDENTITY": "-", "NOTARY_PROFILE": "", "UPDATE_CHANNEL": "stable",
            "CONFIGURATION": "release", "MINIMUM_SYSTEM_VERSION": "",
            "FEED_BASE_URL": feed, "ARTIFACT_BASE_URL": "", "RELEASE_NOTES_URL": notes,
            "PREVIOUS_RELEASE_APP": "",
            "FILICON_UPDATE_PRIVATE_KEY_BASE64": base64.b64encode(bytes(32)).decode(),
            "TEST_PACKAGE_MARKER": str(self.marker), "TEST_KEYCHAIN_MARKER": str(self.keychain_marker),
            "TEST_DERIVE_ARG_COUNT": str(self.derive_count), "TEST_DERIVE_INPUT": str(self.derive_input),
            "TEST_DERIVE_ENV": str(self.derive_env),
            "TEST_PACKAGE_ENV": str(self.package_env),
            "TMPDIR": str(self.root),
        })
        if not signing_key:
            env.pop("FILICON_UPDATE_PRIVATE_KEY_BASE64", None)
        if extra_env:
            env.update(extra_env)
        shell = ["/bin/zsh", "-x"] if trace else ["/bin/zsh"]
        return subprocess.run([*shell, str(self.root / "scripts/release-macos.sh"), *arguments],
                              env=env, input="", capture_output=True, text=True, timeout=15)

    def signed_predecessor(self, public_key=FIXTURE_PUBLIC_KEY):
        app = self.root / "Previous Filicon.app"
        executable = app / "Contents/MacOS/Filicon"
        executable.parent.mkdir(parents=True)
        shutil.copyfile("/usr/bin/true", executable)
        executable.chmod(0o755)
        (app / "Contents/Info.plist").write_bytes(plistlib.dumps({
            "CFBundleIdentifier": "com.filicon.app", "CFBundleExecutable": "Filicon",
            "CFBundlePackageType": "APPL", "FiliconUpdateFeedURL": "https://example.com/releases/v1/stable.json",
            "FiliconUpdatePublicKeyBase64": public_key,
        }))
        subprocess.run(["/usr/bin/codesign", "--force", "--sign", "-", str(app)],
                       check=True, capture_output=True, timeout=15)
        return app

    def test_matching_predecessor_key_reaches_packaging(self):
        app = self.signed_predecessor()
        result = self.run_preflight("https://example.com/releases/latest", extra_env={"PREVIOUS_RELEASE_APP": str(app)})
        self.assertEqual(result.returncode, 97, result.stderr)
        self.assertTrue(self.marker.is_file())
        self.assertEqual(self.package_env.read_text(), "")

    def test_different_predecessor_key_fails_before_packaging(self):
        app = self.signed_predecessor(public_key=base64.b64encode(bytes([1]) * 32).decode())
        result = self.run_preflight("https://example.com/releases/latest", extra_env={"PREVIOUS_RELEASE_APP": str(app)})
        self.assertEqual(result.returncode, 2, result.stderr)
        self.assertIn("does not match the public key", result.stderr)
        self.assertFalse(self.marker.exists())
        self.assertFalse((self.root / "dist").exists())

    def test_modified_predecessor_fails_before_keychain_lookup(self):
        app = self.signed_predecessor()
        plist = app / "Contents/Info.plist"
        values = plistlib.loads(plist.read_bytes())
        values["FiliconUpdateFeedURL"] = "https://example.com/other/stable.json"
        plist.write_bytes(plistlib.dumps(values))
        result = self.run_preflight("https://example.com/releases/latest", signing_key=False,
                                    extra_env={"PREVIOUS_RELEASE_APP": str(app)})
        self.assertEqual(result.returncode, 2, result.stderr)
        self.assertIn("invalid code signature", result.stderr)
        self.assertFalse(self.keychain_marker.exists())
        self.assertFalse((self.root / "dist").exists())

    def test_predecessor_requires_a_feed(self):
        app = self.signed_predecessor()
        result = self.run_preflight("", signing_key=False, extra_env={"PREVIOUS_RELEASE_APP": str(app)})
        self.assertEqual(result.returncode, 2, result.stderr)
        self.assertIn("requires FEED_BASE_URL", result.stderr)
        self.assertFalse(self.keychain_marker.exists())
        self.assertFalse((self.root / "dist").exists())

    def test_resume_requires_a_production_release(self):
        app = self.signed_predecessor()
        result = self.run_preflight("", arguments=("--resume-from", str(app)))
        self.assertEqual(result.returncode, 2, result.stderr)
        self.assertIn("--resume-from requires RELEASE_TIER=production", result.stderr)
        self.assertFalse(self.marker.exists())
        self.assertFalse((self.root / "dist").exists())

    def test_resume_rejects_missing_or_symlinked_apps_before_key_lookup(self):
        missing = self.root / "Missing.app"
        link = self.root / "Link.app"
        link.symlink_to(self.signed_predecessor(), target_is_directory=True)
        for app in (missing, link):
            with self.subTest(app=app.name):
                result = self.run_preflight("https://example.com/releases", signing_key=False,
                                            extra_env={"RELEASE_TIER": "production"},
                                            arguments=("--preflight", "--resume-from", str(app)))
                self.assertEqual(result.returncode, 2, result.stderr)
                self.assertIn("existing, non-symlinked .app bundle", result.stderr)
                self.assertFalse(self.keychain_marker.exists())
                self.assertFalse((self.root / "dist").exists())

    def test_invalid_feed_and_notes_urls_fail_before_artifact_creation(self):
        invalid = ("https://:443", "https://example.com:bad", "https://example.com:65536", "https://example.com:0",
                   "https://[::1", "https://[::1]garbage", "https://.", "https://example.com/a%zz",
                   "https://user:secret@example.com/", "https://example.com/path?query=1",
                   "https://example.com/#fragment", "https://example.com\\path", "https://example.com/line\nnext")
        for value in invalid:
            for field in ("feed", "notes"):
                with self.subTest(value=value, field=field):
                    try:
                        result = self.run_preflight(value if field == "feed" else "https://example.com/releases",
                                                    value if field == "notes" else "")
                        self.assertEqual(result.returncode, 2, result.stderr)
                        self.assertFalse(self.marker.exists())
                        self.assertFalse((self.root / "dist").exists())
                    finally:
                        self.marker.unlink(missing_ok=True)
                        if (self.root / "dist").exists():
                            shutil.rmtree(self.root / "dist")  # Only this owned fixture.

    def test_valid_https_urls_reach_the_stubbed_packaging_step(self):
        result = self.run_preflight("https://example.com:443/releases", "https://[::1]:8443/notes")
        self.assertEqual(result.returncode, 97, result.stderr)
        self.assertTrue(self.marker.is_file())
        self.assertEqual(self.derive_count.read_text(), "0")
        self.assertEqual(self.derive_input.read_text(), base64.b64encode(bytes(32)).decode())
        self.assertEqual(self.derive_env.read_text(), "")
        self.assertEqual(self.package_env.read_text(), "")

    def test_url_preflight_does_not_inherit_the_signing_key(self):
        validator = self.root / "scripts/validate-release-url.py"
        validator.write_text("import os\nassert 'FILICON_UPDATE_PRIVATE_KEY_BASE64' not in os.environ\n")
        result = self.run_preflight("https://example.com/releases")
        self.assertEqual(result.returncode, 97, result.stderr)
        self.assertTrue(self.marker.is_file())

    def test_keychain_signing_key_is_not_inherited_by_packaging(self):
        test_key = base64.b64encode(bytes(32)).decode()
        key_reader = self.root / "scripts/read-update-feed-key.swift"
        key_reader.write_text("#!/bin/sh\nprintf '%s\\n' '" + test_key + "'\n")
        result = self.run_preflight("https://example.com/releases", signing_key=False)
        self.assertEqual(result.returncode, 97, result.stderr)
        self.assertEqual(self.derive_input.read_text(), test_key)
        self.assertEqual(self.derive_env.read_text(), "")
        self.assertEqual(self.package_env.read_text(), "")

    def test_only_feed_signer_receives_signing_key(self):
        # All artifacts and command stubs belong to the temporary fixture.
        scripts = self.root / "scripts"
        package = scripts / "package-app.sh"
        package.write_text("#!/bin/sh\n[ -z \"${FILICON_UPDATE_PRIVATE_KEY_BASE64+x}\" ] || exit 91\n"
                           "printf '%s' \"$FILICON_UPDATE_FEED_URL\" > \"$TEST_FIXTURE_ROOT/package-feed-url\"\n"
                           "mkdir -p \"$BUNDLE_PATH\"\n")
        package.chmod(0o700)
        signer = scripts / "generate-update-feed.swift"
        test_key = base64.b64encode(bytes(32)).decode()
        signer.write_text("#!/bin/sh\n[ -z \"${FILICON_UPDATE_PRIVATE_KEY_BASE64+x}\" ] || exit 92\n"
                          "if [ \"$1\" = --resolve-minimum-system ]; then exec \"$TEST_REAL_FEED_TOOL\" \"$@\"; fi\n"
                          "[ \"$1\" = --sign-from-stdin ] || exit 92\nshift\n"
                          "[ \"$(cat)\" = '" + test_key + "' ] || exit 92\n"
                          "printf '{}' > \"$7\"\nprintf '%s' \"$5\" > \"$TEST_SIGNER_MARKER\"\n")
        signer.chmod(0o700)
        for name in ("verify-package.sh", "verify-release-artifacts.sh"):
            stub = scripts / name
            stub.write_text("#!/bin/sh\n[ -z \"${FILICON_UPDATE_PRIVATE_KEY_BASE64+x}\" ]\n")
            stub.chmod(0o700)
        verifier = scripts / "verify-release-artifacts.sh"
        verifier.write_text(
            "#!/bin/sh\n[ -z \"${FILICON_UPDATE_PRIVATE_KEY_BASE64+x}\" ] || exit 91\n"
            "if [ \"${TEST_VERIFY_FAIL:-}\" = 1 ]; then exit 95; fi\n"
            "if [ \"${TEST_COMPETING_RELEASE:-}\" = 1 ]; then\n"
            "  output=\"$TEST_FIXTURE_ROOT/dist/release-99.99.99-1\"\n"
            "  mkdir \"$output\" && printf '%s' already-published > \"$output/marker\"\n"
            "fi\n")
        bindir = self.root / "bin"
        bindir.mkdir()
        hdiutil = bindir / "hdiutil"
        hdiutil.write_text("#!/bin/sh\n[ -z \"${FILICON_UPDATE_PRIVATE_KEY_BASE64+x}\" ] || exit 93\n"
                           "while [ \"$1\" != -srcfolder ]; do shift; done\n"
                           "[ \"$(/usr/bin/readlink \"$2/Applications\")\" = /Applications ] || exit 94\n"
                           "for last do :; done\n: > \"$last\"\n")
        hdiutil.chmod(0o700)
        codesign = bindir / "codesign"
        codesign.write_text("#!/bin/sh\n[ -z \"${FILICON_UPDATE_PRIVATE_KEY_BASE64+x}\" ]\n")
        codesign.chmod(0o700)
        marker = self.root / "signer-reached"
        extra_env = {
            "PATH": str(bindir) + os.pathsep + os.environ["PATH"],
            "TEST_FIXTURE_ROOT": str(self.root), "TEST_SIGNER_MARKER": str(marker),
            "TEST_REAL_FEED_TOOL": str(ROOT / "scripts/generate-update-feed.swift"),
            "ARTIFACT_BASE_URL": "https://download.example.com/releases/v99.99.99",
        }
        dist = self.root / "dist"
        release = dist / "release-99.99.99-1"
        failed = self.run_preflight("https://example.com/releases", extra_env={**extra_env, "TEST_VERIFY_FAIL": "1"})
        self.assertEqual(failed.returncode, 95, failed.stderr)
        self.assertEqual(list(dist.iterdir()), [])

        # A different run can finish between the initial check and finalization.
        collision = self.run_preflight("https://example.com/releases",
                                       extra_env={**extra_env, "TEST_COMPETING_RELEASE": "1"})
        self.assertEqual(collision.returncode, 2, collision.stderr)
        self.assertEqual([path.name for path in release.iterdir()], ["marker"])
        self.assertEqual((release / "marker").read_text(), "already-published")
        self.assertEqual(list(dist.iterdir()), [release])
        (release / "marker").unlink()

        result = self.run_preflight("https://example.com/releases", trace=True, extra_env=extra_env)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn(test_key, result.stdout + result.stderr)
        self.assertEqual(marker.read_text(), "https://download.example.com/releases/v99.99.99")
        self.assertEqual((self.root / "package-feed-url").read_text(), "https://example.com/releases/stable.json")
        self.assertEqual(list(dist.iterdir()), [release])
        self.assertEqual({path.name for path in release.iterdir()}, {
            "Filicon.app", "Filicon-99.99.99-1.zip", "Filicon-99.99.99-1.dmg", "stable.json", "SHA256SUMS",
        })

    def test_invalid_url_is_rejected_before_keychain_lookup(self):
        result = self.run_preflight("https://:443", signing_key=False)
        self.assertEqual(result.returncode, 2, result.stderr)
        self.assertFalse(self.keychain_marker.exists())
        self.assertFalse((self.root / "dist").exists())

    def test_preflight_resolves_bundle_minimum_and_rejects_a_lower_override(self):
        feed = "https://example.com/releases"
        plist = self.root / "Support/Info.plist"
        plist.write_bytes(plistlib.dumps({"LSMinimumSystemVersion": "14.2"}))
        resolved = self.run_preflight(feed, arguments=("--preflight",))
        self.assertEqual(resolved.returncode, 0, resolved.stderr)
        self.assertIn("macOS 14.2 or later", resolved.stdout)
        rejected = self.run_preflight(feed, signing_key=False, extra_env={"MINIMUM_SYSTEM_VERSION": "14.1.9"})
        self.assertEqual(rejected.returncode, 2, rejected.stderr)
        self.assertIn("below the app's LSMinimumSystemVersion", rejected.stderr)
        self.assertFalse(self.marker.exists())
        self.assertFalse(self.keychain_marker.exists())
        self.assertFalse((self.root / "dist").exists())

    def test_production_refuses_debug_configuration_before_keychain_lookup(self):
        result = self.run_preflight("https://example.com/releases", signing_key=False,
                                    extra_env={"CONFIGURATION": "debug", "RELEASE_TIER": "production"})
        self.assertEqual(result.returncode, 2, result.stderr)
        self.assertIn("production releases require CONFIGURATION=release", result.stderr)
        self.assertFalse(self.keychain_marker.exists())
        self.assertFalse((self.root / "dist").exists())


    def test_artifact_url_is_validated_before_keychain_lookup(self):
        for feed, artifact in (
            ("https://example.com/updates", "https://example.com/v1?redirect=1"),
            ("", "https://example.com/releases/v1"),
        ):
            with self.subTest(feed=feed, artifact=artifact):
                result = self.run_preflight(feed, signing_key=False, extra_env={"ARTIFACT_BASE_URL": artifact})
                self.assertEqual(result.returncode, 2, result.stderr)
                self.assertFalse(self.keychain_marker.exists())
                self.assertFalse((self.root / "dist").exists())


class ReleaseKeyDerivationTests(unittest.TestCase):
    def test_known_test_key_is_read_from_stdin_without_arguments(self):
        test_key = base64.b64encode(bytes(32)).decode()
        result = subprocess.run([str(ROOT / "scripts/derive-update-public-key.swift")], input=test_key,
                                capture_output=True, text=True, timeout=30)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), FIXTURE_PUBLIC_KEY)

    def test_arguments_and_oversized_input_are_rejected(self):
        script = str(ROOT / "scripts/derive-update-public-key.swift")
        for args, data in ((["not-a-key"], ""), ([], "x" * 129), ([], "not-a-key")):
            with self.subTest(args=args, length=len(data)):
                result = subprocess.run([script, *args], input=data, capture_output=True, text=True, timeout=30)
                self.assertEqual(result.returncode, 2)
                self.assertEqual(result.stdout, "")


    def test_manifest_verifies_exact_zip_using_both_packaged_update_configurations(self):
        script = str(ROOT / "scripts/generate-update-feed.swift")
        feed_url = "https://example.test/updates/stable.json"
        artifact_base = "https://example.test/releases/v1.2.3"
        public_key = FIXTURE_PUBLIC_KEY
        with tempfile.TemporaryDirectory(prefix="filicon-test-update-verifier-") as directory:
            root = Path(directory)
            archive, manifest = root / "Filicon.zip", root / "stable.json"
            zip_plist, dmg_plist = root / "ZipInfo.plist", root / "DmgInfo.plist"
            zip_bytes = b"archive fixture for the update signature"
            archive.write_bytes(zip_bytes)
            plist = {"FiliconUpdateFeedURL": feed_url, "FiliconUpdatePublicKeyBase64": public_key,
                     "LSMinimumSystemVersion": "14.0.0"}
            for path in (zip_plist, dmg_plist):
                path.write_bytes(plistlib.dumps(plist))
            parameters = ["stable", "1.2.3", "15", "14.0", artifact_base, str(archive), str(manifest)]
            signing_env = {**os.environ, "FILICON_UPDATE_PRIVATE_KEY_BASE64": "unused test value"}
            signing_env.pop("RELEASE_NOTES_URL", None)
            generated = subprocess.run([script, "--sign-from-stdin", *parameters],
                input="\n" + base64.b64encode(bytes(32)).decode() + "\n", env=signing_env,
                capture_output=True, text=True, timeout=30)
            self.assertEqual(generated.returncode, 0, generated.stderr)
            env = {key: value for key, value in os.environ.items() if key != "FILICON_UPDATE_PRIVATE_KEY_BASE64"}
            verify = [script, "--verify", *parameters, feed_url, str(zip_plist), str(dmg_plist)]

            def run_verifier():
                return subprocess.run(verify, env=env, capture_output=True, text=True, timeout=30)

            valid = run_verifier()
            self.assertEqual(valid.returncode, 0, valid.stderr)
            dmg_plist.write_bytes(plistlib.dumps({**plist, "LSMinimumSystemVersion": "14.0.1"}))
            self.assertIn("below the app's LSMinimumSystemVersion", run_verifier().stderr)
            dmg_plist.write_bytes(plistlib.dumps(plist))
            with archive.open("wb") as file:
                file.truncate(512 * 1024 * 1024 + 1)
            self.assertIn("at most 512 MiB", run_verifier().stderr)
            archive.write_bytes(zip_bytes[::-1])
            self.assertIn("SHA-256", run_verifier().stderr)
            archive.write_bytes(zip_bytes)
            dmg_plist.write_bytes(plistlib.dumps({**plist, "FiliconUpdateFeedURL": "https://example.test/other/stable.json"}))
            self.assertIn("must embed", run_verifier().stderr)
            dmg_plist.write_bytes(plistlib.dumps(plist))
            feed = json.loads(manifest.read_text())
            feed["releases"][0]["artifact"]["url"] = "https://example.test/other.zip"
            manifest.write_text(json.dumps(feed))
            self.assertIn("does not describe", run_verifier().stderr)
            feed["releases"][0]["artifact"]["url"] = f"{artifact_base}/Filicon.zip"
            feed["releases"][0]["artifact"]["ed25519Signature"] = base64.b64encode(bytes(64)).decode()
            manifest.write_text(json.dumps(feed))
            self.assertIn("signature does not verify", run_verifier().stderr)

    def test_manifest_generation_requires_bounded_nonempty_archive(self):
        script = str(ROOT / "scripts/generate-update-feed.swift")
        env = {key: value for key, value in os.environ.items() if key != "FILICON_UPDATE_PRIVATE_KEY_BASE64"}
        with tempfile.TemporaryDirectory(prefix="filicon-invalid-update-size-") as directory:
            root = Path(directory)
            archive, manifest = root / "Filicon.zip", root / "stable.json"
            for size in (0, 512 * 1024 * 1024 + 1):
                with self.subTest(size=size):
                    with archive.open("wb") as file:
                        file.truncate(size)
                    result = subprocess.run([script, "stable", "1.2.3", "15", "14.0",
                        "https://example.test/releases/v1.2.3", str(archive), str(manifest)],
                        env=env, capture_output=True, text=True, timeout=30)
                    self.assertEqual(result.returncode, 2, result.stderr)
                    self.assertIn("non-empty regular file of at most 512 MiB", result.stderr)
                    self.assertFalse(manifest.exists())

    def test_malformed_signing_key_creates_no_manifest(self):
        script = str(ROOT / "scripts/generate-update-feed.swift")
        with tempfile.TemporaryDirectory(prefix="filicon-invalid-signing-key-") as directory:
            root = Path(directory)
            archive, manifest = root / "Filicon.zip", root / "stable.json"
            archive.write_bytes(b"test artifact")
            for key in ("invalid", base64.b64encode(bytes(31)).decode()):
                with self.subTest(encoded_length=len(key)):
                    env = {**os.environ, "FILICON_UPDATE_PRIVATE_KEY_BASE64": key}
                    result = subprocess.run([script, "stable", "1.2.3", "15", "14.0",
                        "https://example.test/releases/v1.2.3", str(archive), str(manifest)],
                        env=env, capture_output=True, text=True, timeout=30)
                    self.assertEqual(result.returncode, 2)
                    self.assertIn("invalid Ed25519 update signing key", result.stderr)
                    self.assertFalse(manifest.exists())

    def test_required_stdin_key_does_not_fall_back_to_the_environment(self):
        script = str(ROOT / "scripts/generate-update-feed.swift")
        with tempfile.TemporaryDirectory(prefix="filicon-invalid-signing-stdin-") as directory:
            root = Path(directory)
            archive, manifest = root / "Filicon.zip", root / "stable.json"
            archive.write_bytes(b"test artifact")
            env = {**os.environ, "FILICON_UPDATE_PRIVATE_KEY_BASE64": base64.b64encode(bytes(32)).decode()}
            for raw in ("", "x" * 129):
                with self.subTest(length=len(raw)):
                    result = subprocess.run([script, "--sign-from-stdin", "stable", "1.2.3", "15", "14.0",
                        "https://example.test/releases/v1.2.3", str(archive), str(manifest)],
                        input=raw, env=env, capture_output=True, text=True, timeout=30)
                    self.assertEqual(result.returncode, 2, result.stderr)
                    self.assertIn("invalid Ed25519 update signing key", result.stderr)
                    self.assertFalse(manifest.exists())

class CandidateManifestSigningTests(unittest.TestCase):
    def test_only_verified_candidate_bytes_are_signed_and_published(self):
        with tempfile.TemporaryDirectory(prefix="filicon-candidate-signing-") as directory:
            root = Path(directory)
            tools = root / "tools"
            tools.mkdir()
            for name in ("verify-release-artifacts.sh", "generate-update-feed.swift", "validate-release-url.py"):
                shutil.copy2(ROOT / "scripts" / name, tools / name)

            # Model successful notarization checks without contacting Apple.
            # The archives, ad-hoc signatures, update signature and verifier are real.
            no_secret = 'test -z "${FILICON_UPDATE_PRIVATE_KEY_BASE64+x}" || exit 75\n'
            fixture_key = base64.b64encode(bytes(32)).decode()
            stubs = {
                "verify-package.sh": no_secret + 'exec /usr/bin/codesign --verify --deep --strict "$2"\n',
                "xcrun": 'if [ "$1" != stapler ]; then exec /usr/bin/xcrun "$@"; fi\n' + no_secret,
                "spctl": no_secret + 'if [ "${TEST_FILICON_CHANGED_CANDIDATE:-}" ] && [ "$3" = open ]; then\n'
                '  printf "changed candidate" >> "$TEST_FILICON_CHANGED_CANDIDATE"\nfi\n',
                "read-update-feed-key.swift": no_secret + 'test "$1" = --for-release || exit 76\n'
                'printf "%s" reached > "$TEST_KEYCHAIN_MARKER"\n'
                f'printf "%s" "{fixture_key}"\n',
            }
            for name, contents in stubs.items():
                stub = tools / name
                stub.write_text("#!/bin/sh\n" + contents)
                stub.chmod(0o700)

            staging = root / "staging"
            app = staging / "Filicon.app"
            executable = app / "Contents/MacOS/Filicon"
            executable.parent.mkdir(parents=True)
            shutil.copyfile("/usr/bin/true", executable)
            executable.chmod(0o755)
            feed_url = "https://example.test/updates/stable.json"
            (app / "Contents/Info.plist").write_bytes(plistlib.dumps({
                "CFBundleIdentifier": "com.filicon.app", "CFBundleExecutable": "Filicon",
                "CFBundlePackageType": "APPL", "CFBundleShortVersionString": "1.2.3", "CFBundleVersion": "15",
                "FiliconUpdateFeedURL": feed_url, "FiliconUpdatePublicKeyBase64": FIXTURE_PUBLIC_KEY,
                "LSMinimumSystemVersion": "14.0",
            }))
            archive, image, manifest = root / "Filicon.zip", root / "Filicon.dmg", root / "stable.json"
            for command in (
                ["/usr/bin/codesign", "--force", "--sign", "-", str(app)],
                ["/usr/bin/ditto", "-c", "-k", "--keepParent", str(app), str(archive)],
                ["/usr/bin/hdiutil", "create", "-fs", "HFS+", "-srcfolder", str(staging), "-format", "UDZO", str(image)],
                ["/usr/bin/codesign", "--force", "--sign", "-", str(image)],
            ):
                subprocess.run(command, check=True, capture_output=True, timeout=30)

            base_url = "https://example.test/releases/v1.2.3"
            command = ["/bin/zsh", "-x", str(tools / "verify-release-artifacts.sh"), "--sign-feed", "--zip", str(archive),
                       "--dmg", str(image), "--version", "1.2.3", "--build", "15", "--feed", str(manifest),
                       "--feed-url", feed_url, "--artifact-base-url", base_url, "--channel", "stable",
                       "--minimum-system", "14.0"]
            keychain_marker = root / "keychain-reached"
            env = {**os.environ, "PATH": f"{tools}:{os.environ['PATH']}", "TMPDIR": str(root),
                   "FILICON_UPDATE_PRIVATE_KEY_BASE64": fixture_key,
                   "TEST_KEYCHAIN_MARKER": str(keychain_marker)}
            env.pop("RELEASE_NOTES_URL", None)
            env.pop("TEST_FILICON_CHANGED_CANDIDATE", None)
            archive_bytes, image_bytes = archive.read_bytes(), image.read_bytes()

            def finalize(*, keychain=False, **overrides):
                args = list(command)
                if keychain:
                    args[args.index("--sign-feed")] = "--sign-feed-from-keychain"
                return subprocess.run(args, env={**env, **overrides}, capture_output=True, text=True, timeout=60)

            missing_link = subprocess.run(
                [*command, "--require-applications-link"], env=env, capture_output=True, text=True, timeout=60
            )
            self.assertEqual(missing_link.returncode, 2, missing_link.stderr)
            self.assertIn("DMG Applications shortcut must point to /Applications", missing_link.stderr)
            self.assertFalse(manifest.exists())

            # Two independently valid bundles with the same build and update
            # configuration must be rejected before asking for the key.
            resources = app / "Contents/Resources"
            resources.mkdir()
            (resources / "Extra.txt").write_text("different candidate")
            image.rename(root / "original.dmg")
            for arguments in (
                ["/usr/bin/codesign", "--force", "--sign", "-", str(app)],
                ["/usr/bin/hdiutil", "create", "-fs", "HFS+", "-srcfolder", str(staging), "-format", "UDZO", str(image)],
                ["/usr/bin/codesign", "--force", "--sign", "-", str(image)],
            ):
                subprocess.run(arguments, check=True, capture_output=True, timeout=30)
            different = finalize(keychain=True)
            self.assertEqual(different.returncode, 2, different.stderr)
            self.assertIn("different Filicon.app bundles", different.stderr)
            self.assertFalse(keychain_marker.exists())
            self.assertFalse(manifest.exists())
            (root / "original.dmg").replace(image)

            mismatch = finalize(FILICON_UPDATE_PRIVATE_KEY_BASE64=base64.b64encode(bytes([1]) * 32).decode())
            self.assertEqual(mismatch.returncode, 2, mismatch.stderr)
            self.assertIn("signature does not verify", mismatch.stderr)
            self.assertFalse(manifest.exists())

            changed = finalize(TEST_FILICON_CHANGED_CANDIDATE=str(archive))
            self.assertEqual(changed.returncode, 2, changed.stderr)
            self.assertIn("candidate files changed", changed.stderr)
            self.assertFalse(manifest.exists())
            archive.write_bytes(archive_bytes)

            signed = finalize(keychain=True, FILICON_UPDATE_PRIVATE_KEY_BASE64="ignored fixture environment")
            self.assertEqual(signed.returncode, 0, signed.stderr)
            self.assertEqual(keychain_marker.read_text(), "reached")
            self.assertNotIn(fixture_key, signed.stdout + signed.stderr)
            signed_bytes = manifest.read_bytes()
            artifact = json.loads(signed_bytes)["releases"][0]["artifact"]
            self.assertEqual(artifact["url"], f"{base_url}/Filicon.zip")
            self.assertEqual(artifact["sha256"], hashlib.sha256(archive_bytes).hexdigest())
            self.assertEqual(archive.read_bytes(), archive_bytes)
            self.assertEqual(image.read_bytes(), image_bytes)

            existing = finalize()
            self.assertEqual(existing.returncode, 2, existing.stderr)
            self.assertEqual(manifest.read_bytes(), signed_bytes)

            (staging / "Applications").symlink_to("/Applications")
            # Restore the identical bundled app used by the signed ZIP.
            # The earlier negative test added this one resource to the DMG.
            extracted = root / "verified-zip"
            subprocess.run(["/usr/bin/ditto", "-x", "-k", str(archive), str(extracted)],
                           check=True, capture_output=True, timeout=30)
            shutil.rmtree(app)
            shutil.move(extracted / "Filicon.app", app)
            subprocess.run(["/usr/bin/hdiutil", "create", "-fs", "HFS+", "-srcfolder", str(staging),
                            "-format", "UDZO", "-ov", str(image)], check=True, capture_output=True, timeout=30)
            subprocess.run(["/usr/bin/codesign", "--force", "--sign", "-", str(image)],
                           check=True, capture_output=True, timeout=30)

            published = root / "published"
            published.mkdir()
            checksums = []
            for path in (archive, image, manifest):
                body = path.read_bytes()
                (published / path.name).write_bytes(body)
                checksums.append(f"{hashlib.sha256(body).hexdigest()}  {path.name}\n")
            (published / "SHA256SUMS").write_text("".join(checksums))
            curl = tools / "curl"
            curl.write_text("""#!/usr/bin/env python3
import os
from pathlib import Path
import sys
from urllib.parse import urlsplit

arguments = sys.argv[1:]
assert arguments[0] == "--disable"
assert arguments[arguments.index("--proto-redir") + 1] == "=https"
assert "FILICON_UPDATE_PRIVATE_KEY_BASE64" not in os.environ
asset = Path(urlsplit(arguments[-1]).path).name
with open(os.environ["TEST_DOWNLOAD_LOG"], "a") as log:
    log.write(asset + "\\n")
data = (Path(os.environ["TEST_RELEASE_FIXTURES"]) / asset).read_bytes()
assert len(data) <= int(arguments[arguments.index("--max-filesize") + 1])
Path(arguments[arguments.index("--output") + 1]).write_bytes(data)
print("200", end="")
""")
            curl.chmod(0o700)
            downloads = root / "downloads"
            public_args = list(command)
            public_args[public_args.index("--sign-feed")] = "--verify-published"
            public_env = {**env, "TEST_DOWNLOAD_LOG": str(downloads), "TEST_RELEASE_FIXTURES": str(published)}
            verified = subprocess.run(public_args, env=public_env, capture_output=True, text=True, timeout=60)
            self.assertEqual(verified.returncode, 0, verified.stderr)
            self.assertIn("Verified the public update manifest, ZIP, DMG and SHA256SUMS", verified.stdout)
            self.assertEqual(downloads.read_text().splitlines(), ["stable.json", "Filicon.zip", "Filicon.dmg", "SHA256SUMS"])

            (published / manifest.name).write_text("{}")
            downloads.write_text("")
            stale = subprocess.run(public_args, env=public_env, capture_output=True, text=True, timeout=60)
            self.assertEqual(stale.returncode, 2, stale.stderr)
            self.assertIn("public update manifest differs", stale.stderr)
            self.assertEqual(downloads.read_text().splitlines(), ["stable.json"])


if __name__ == "__main__":
    unittest.main()
