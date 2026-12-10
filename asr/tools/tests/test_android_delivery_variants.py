"""Small archives exercise variant selection without models or Gradle builds."""
from pathlib import Path
import io
import os
import shutil
import subprocess
import tempfile
import unittest
import zipfile

ROOT = Path(__file__).resolve().parents[3]
MERGER = ROOT / 'asr/tools/delivery/merge_dingqiao_fat_aar.sh'
PACKER = ROOT / 'asr/tools/delivery/pack_dingqiao_customer_delivery.sh'


def archive_bytes(files):
    data = io.BytesIO()
    with zipfile.ZipFile(data, 'w') as z:
        for name, value in files.items():
            z.writestr(name, value)
    return data.getvalue()


class AndroidDeliveryVariantsTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.ar = self.root / 'asr/android'
        scripts = self.root / 'asr/tools/delivery'
        scripts.mkdir(parents=True)
        shutil.copy2(MERGER, scripts / MERGER.name)
        self.script = scripts / MERGER.name
        # The production checks have their own tests; this fixture isolates which
        # built components reach the customer archive (including no fallback).
        (scripts / 'dingqiao_build_provenance.sh').write_text('''
dingqiao_repo_root_from_script() { printf '%s\\n' "$FIXTURE_ROOT"; }
dingqiao_ar_root_from_repo() { printf '%s/asr/android\\n' "$1"; }
dingqiao_load_git_provenance() { GIT_COMMIT_SHORT=fixture; }
dingqiao_assert_reproducible_build() { :; }
dingqiao_assert_sdk_version_consistent() { SDK_VERSION=0.3.5; GIT_COMMIT_FULL=fixture; }
dingqiao_resolve_delivery_version() { echo 0.3.5; }
dingqiao_embed_aar_build_manifest() { echo "variant=$DINGQIAO_BUILD_VARIANT" > "$1/META-INF/variant"; }
dingqiao_verify_aar_provenance() { :; }
dingqiao_verify_aar_native_libs() { :; }
dingqiao_verify_aar_speaker_model() { :; }
dingqiao_verify_aar_asr_models() { :; }
''')
        (self.root / 'asr/tools/verify_packed_model_assets.py').write_text('')
        for module in ['sdk', 'sdk-police', 'sdk-dingqiao']:
            base = self.ar / module
            (base / 'build/outputs/aar').mkdir(parents=True)
            (base / 'consumer-rules.pro').write_text('-dontwarn java.lang.invoke.StringConcatFactory\n')
            for variant in ['release', 'debug', 'diagnostics']:
                key = f'{module}-{variant}'
                (base / f'build/outputs/aar/{module}-{variant}.aar').write_bytes(archive_bytes({
                    'classes.jar': archive_bytes({f'{module}.class': key}),
                    f'assets/{module}.txt': key,
                    'assets/amphion-models/manifest.json': '{}',
                    'AndroidManifest.xml': key,
                }))
        for variant in ['debug', 'release']:
            jar = self.ar / f'sdk/build/intermediates/compile_library_classes_jar/{variant}/bundleLibCompileToJar{variant.title()}/classes.jar'
            jar.parent.mkdir(parents=True)
            jar.write_bytes(archive_bytes({'sdk.class': f'core-{variant}-unminified'}))
        self.env = dict(os.environ, FIXTURE_ROOT=str(self.root))

    def merge(self, *args):
        return subprocess.run(['bash', str(self.script), *args], env=self.env, text=True, capture_output=True)

    def check_variant(self, diagnostics):
        result = self.merge(*(['--diagnostics'] if diagnostics else []), '0.3.5')
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)
        suffix = '-diagnostics' if diagnostics else ''
        with zipfile.ZipFile(self.ar / f'build/dingqiao-delivery/dingqiao-asr{suffix}-v0.3.5.aar') as z:
            with zipfile.ZipFile(io.BytesIO(z.read('classes.jar'))) as classes:
                core = 'debug' if diagnostics else 'release'
                adapter = 'diagnostics' if diagnostics else 'release'
                self.assertEqual(f'core-{core}-unminified'.encode(), classes.read('sdk.class'))
                self.assertEqual(f'sdk-police-{core}'.encode(), classes.read('sdk-police.class'))
                self.assertEqual(f'sdk-dingqiao-{adapter}'.encode(), classes.read('sdk-dingqiao.class'))
            self.assertEqual(f'sdk-dingqiao-{adapter}'.encode(), z.read('AndroidManifest.xml'))
            self.assertEqual(f'variant={adapter}\n'.encode(), z.read('META-INF/variant'))

    def test_release_keeps_release_components(self):
        self.check_variant(False)

    def test_diagnostics_uses_debug_core_and_tracing_adapter(self):
        self.check_variant(True)

    def test_missing_diagnostics_does_not_silently_use_release(self):
        (self.ar / 'sdk-dingqiao/build/outputs/aar/sdk-dingqiao-diagnostics.aar').unlink()
        result = self.merge('--diagnostics')
        self.assertNotEqual(0, result.returncode)
        self.assertIn('sdk-dingqiao-diagnostics.aar', result.stderr)

    def test_demo_source_contains_only_public_inputs_and_never_issues_a_license(self):
        scripts = self.script.parent
        source = ROOT / 'asr/tools/delivery/pack_dingqiao_demo_source_delivery.sh'
        shutil.copy2(source, scripts / source.name)
        (scripts / 'verify_dingqiao_delivery.sh').write_text('exit 0\n')
        with (scripts / 'dingqiao_build_provenance.sh').open('a') as f:
            f.write('dingqiao_issue_demo_license() { return 99; }\n'
                    'dingqiao_stage_customer_docs() { touch "$1/DINGQIAO_INTEGRATION.md"; }\n')
        demo = self.ar / 'samples/dingqiao-demo'
        main = 'src/main/java/com/amphion/dingqiao/demo/MainActivity.kt'
        for name in [main, 'src/main/AndroidManifest.xml', 'src/main/res/values/strings.xml',
                     'src/main/assets/demo.lic', 'src/main/res/raw/recording.wav',
                     'src/androidTest/assets/test.lic', 'src/debug/java/Internal.kt',
                     'local.properties', 'keystore/test.jks', 'scratch.apk', 'build/intermediates/cached.bin']:
            path = demo / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text('fixture\n')
        for name in ['gradlew', 'gradlew.bat', 'gradle/libs.versions.toml',
                     'gradle/wrapper/gradle-wrapper.jar', 'gradle/wrapper/gradle-wrapper.properties']:
            path = self.ar / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.touch()
        for args in [['init', '-q'], ['add', 'asr/android/samples/dingqiao-demo']]:
            subprocess.run(['git', *args], cwd=self.root, check=True, capture_output=True)
        (demo / 'src/main/java/Local.kt').write_text('untracked fixture')
        out = self.root / 'package'
        public_aar = self.ar / 'sdk/build/outputs/aar/sdk-release.aar'
        result = subprocess.run(['bash', str(scripts / source.name), '0.3.5'], env=dict(self.env,
            DINGQIAO_FAT_AAR=str(public_aar), DINGQIAO_DEMO_SRC_OUT_ROOT=str(out),
            DINGQIAO_DEMO_SRC_SKIP_ZIP='1'), text=True, capture_output=True)
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)
        self.assertTrue((out / 'sample-dingqiao-demo' / main).is_file())
        self.assertEqual([public_aar.read_bytes()], [f.read_bytes() for f in out.rglob('*.aar')])
        actual = [f.relative_to(out).as_posix() for f in out.rglob('*') if f.is_file()]
        for forbidden in ('.apk', '.lic', '.jks', '.wav', '/androidTest/', '/debug/', 'Local.kt', 'local.properties'):
            self.assertFalse(any(forbidden in f and f != 'local.properties.example' for f in actual), forbidden)
        gradle = (out / 'sample-dingqiao-demo/build.gradle.kts').read_text()
        self.assertIn('implementation(files(rootProject.file(sdkAar)))', gradle)
        self.assertNotIn('dingqiaoEvalAudioDir', gradle)
        self.assertNotIn('orElse("demo")', gradle)

    def test_customer_changelog_is_not_an_internal_commit_ledger(self):
        script = PACKER.read_text()
        self.assertNotRegex(script, r'(?m)^\s*changelog\s*\\\\')
        self.assertIn('UPGRADE_', script)

    def test_staging_rejects_preview_or_existing_directory(self):
        for args in [['--preview', '--stage-release', str(self.root / 'new')], ['--stage-release', str(self.root)]]:
            result = subprocess.run(['bash', str(PACKER), *args], text=True, capture_output=True)
            self.assertEqual(2, result.returncode, result.stdout + result.stderr)
            self.assertIn('new absolute directory', result.stderr)


class DemoTrialAndSourceBoundaryTest(unittest.TestCase):
    def test_trial_requires_trusted_signature_match_and_limited_current_scope(self):
        import base64
        import json
        from datetime import date
        from cryptography.hazmat.primitives import hashes, serialization
        from cryptography.hazmat.primitives.asymmetric import ec
        from asr.tools.delivery.verify_dingqiao_demo_trial import APP, Rejected, check_trial

        # Ephemeral synthetic trust root and signed bytes never leave process memory.
        key = ec.generate_private_key(ec.SECP256R1())
        roots = base64.b64encode(key.public_key().public_bytes(
            serialization.Encoding.DER, serialization.PublicFormat.SubjectPublicKeyInfo)).decode()
        cert = 'ab' * 32
        today = date(2026, 1, 15)
        def trial(**change):
            c = dict(applicationId=APP, signingCertDigest=cert, issuedAt='2026-01-01',
                     expiresAt='2026-02-01', features=['ASR'], sdkMajor=1)
            c.update(change)
            p = json.dumps(c).encode()
            return json.dumps(dict(payload_b64=base64.b64encode(p).decode(), sig_b64=base64.b64encode(
                key.sign(p, ec.ECDSA(hashes.SHA256()))).decode())).encode()
        def check(value, trust=roots, signer=cert):
            return check_trial(value, trust, signer, 1, today, today)
        check(trial())
        for change in [dict(issuedAt='2026-01-16'), dict(expiresAt='2026-01-14'),
                       dict(features=['ASR', 'TTS']), dict(sdkMajor=2),
                       dict(maintenanceUntil='2026-01-14'), dict(signingCertDigest=''),
                       dict(authorizedDeviceHashes=['synthetic']), dict(applicationId='other'),
                       dict(applicationBindingMode='allowlist', applicationIds=['other'])]:
            with self.subTest(field=next(iter(change))), self.assertRaises(Rejected):
                check(trial(**change))
        with self.assertRaises(Rejected):
            check(trial(), signer='cd' * 32)
        with self.assertRaises(Rejected):
            check(trial(), trust='')
        env = json.loads(trial())
        env['sig_b64'] = base64.b64encode(b'invalid signature').decode()
        with self.assertRaises(Rejected):
            check(json.dumps(env))

    def test_thermal_instrumentation_is_debug_only(self):
        import xml.etree.ElementTree as ET
        module = ROOT / 'asr/android/samples/dingqiao-demo/src'
        name = '{http://schemas.android.com/apk/res/android}name'
        for source, expected in [('main', False), ('debug', True)]:
            manifest = ET.parse(module / source / 'AndroidManifest.xml')
            self.assertEqual(expected, any(s.get(name) == '.ThermalQualificationService'
                                          for s in manifest.findall('.//service')))
            self.assertEqual(expected, bool(list((module / source).rglob('ThermalQualificationService.kt'))))
            permissions = {p.get(name) for p in manifest.findall('uses-permission')}
            for perm in ('FOREGROUND_SERVICE', 'FOREGROUND_SERVICE_DATA_SYNC', 'WAKE_LOCK'):
                self.assertEqual(expected, 'android.permission.' + perm in permissions)


class AndroidItnVerbalizerTest(unittest.TestCase):
    def test_approved_small_rules_pass_and_truncated_or_padded_rules_fail(self):
        from asr.tools.delivery.verify_android_itn_verbalizer import ENTRY, verify
        import hashlib
        approved = b'optimized-fst' * 100
        expected = hashlib.sha256(approved).hexdigest()
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'sdk.aar'
            for payload in [approved, approved[:-1], approved + bytes(200_000)]:
                path.write_bytes(archive_bytes({ENTRY: payload}))
                if payload == approved:
                    verify(path, expected_sha256=expected)
                else:
                    with self.assertRaisesRegex(ValueError, 'approved rules'):
                        verify(path, expected_sha256=expected)
            path.write_bytes(archive_bytes({'unrelated': approved}))
            with self.assertRaises(KeyError):
                verify(path, expected_sha256=expected)
