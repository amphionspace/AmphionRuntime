#!/usr/bin/env python3
"""Offline, read-only release check. No private key, signing, device or claims output."""
import argparse
import base64
from datetime import date, datetime, timezone
import io
import json
from pathlib import Path
import re
import subprocess
import tempfile
import zipfile


APP = 'com.amphion.dingqiao.demo'
ASSET = 'assets/amphion-license.lic'


class Rejected(Exception):
    """Only constant, non-sensitive messages may reach the caller."""


def require(ok, message):
    if not ok:
        raise Rejected(message)


def java_constants(aar):
    # Inspect the actual class in the public AAR, not gradle.properties in another tree.
    with zipfile.ZipFile(aar) as outer:
        with zipfile.ZipFile(io.BytesIO(outer.read('classes.jar'))) as classes:
            bytecode = classes.read('com/amphion/asr/BuildConfig.class')
    with tempfile.TemporaryDirectory() as directory:
        target = Path(directory) / 'BuildConfig.class'
        target.write_bytes(bytecode)
        text = subprocess.run(['javap', '-constants', str(target)], check=True,
                              capture_output=True, text=True).stdout
    strings = dict(re.findall(r'public static final java\.lang\.String (\w+) = "([^"\n]*)";', text))
    major = re.search(r'public static final int SDK_MAJOR = (\d+);', text)
    require(major and strings.get('LICENSE_PUBLIC_KEY_B64'), 'AAR trust root or SDK identity missing')
    return strings['LICENSE_PUBLIC_KEY_B64'], int(major[1]), date.fromisoformat(strings['SDK_RELEASE_DATE'])


def check_trial(license_bytes, roots, signer, sdk_major, release_date, today):
    from cryptography.exceptions import InvalidSignature
    from cryptography.hazmat.primitives import hashes, serialization
    from cryptography.hazmat.primitives.asymmetric import ec

    env = json.loads(license_bytes)
    payload = base64.b64decode(env['payload_b64'], validate=True)
    signature = base64.b64decode(env['sig_b64'], validate=True)
    for encoded in roots.split(','):
        try:
            public = serialization.load_der_public_key(base64.b64decode(encoded.strip(), validate=True))
            if not isinstance(public, ec.EllipticCurvePublicKey):
                continue
            public.verify(signature, payload, ec.ECDSA(hashes.SHA256()))
            break
        except (ValueError, TypeError, InvalidSignature):
            continue
    else:
        raise Rejected('trial signature not trusted by the AAR')

    c = json.loads(payload)
    require(c.get('applicationId') == APP, 'not a Demo trial')
    mode = c.get('applicationBindingMode', '').strip().lower()
    require(mode in ('', 'none', 'record-only', 'bound') or
            (mode == 'allowlist' and APP in c.get('applicationIds', [])), 'trial application policy mismatch')
    bound = (c.get('signingCertDigest') or c.get('certSha256') or '').replace(':', '').lower()
    require(re.fullmatch(r'[a-f0-9]{64}', bound) and signer == bound, 'trial/APK signer mismatch')
    require(date.fromisoformat(c['issuedAt']) <= today <= date.fromisoformat(c['expiresAt']),
            'trial outside its validity period')
    require({f.strip().upper() for f in c['features']} == {'ASR'}, 'trial is not ASR-only')
    require(not c.get('authorizedDeviceHashes') and not c.get('deviceSha256'), 'device-bound trial not allowed')
    major = c.get('sdkMajor', -1)
    require(major <= 0 or major == sdk_major, 'trial SDK major mismatch')
    require(not c.get('maintenanceUntil') or date.fromisoformat(c['maintenanceUntil']) >= release_date,
            'trial maintenance does not cover SDK release')


def verify(aar, apk, asset):
    result = subprocess.run(['apksigner', 'verify', '--print-certs', str(apk)],
                            check=True, capture_output=True, text=True)
    digests = re.findall(r'^Signer #\d+ certificate SHA-256 digest: ([a-f0-9]{64})\s*$',
                         result.stdout, flags=re.I | re.M)
    require(len(digests) == 1, 'expected one verified APK signer')
    manifest = subprocess.run(['aapt2', 'dump', 'badging', str(apk)], check=True,
                              capture_output=True, text=True).stdout
    require(re.search(r"^package: name='com\.amphion\.dingqiao\.demo'", manifest, re.M), 'APK package mismatch')
    require(not re.search(r"^uses-permission[^:]*: name='android\.permission\.INTERNET'", manifest, re.M),
            'Demo has network permission')
    with zipfile.ZipFile(apk) as z:
        require(z.namelist().count(ASSET) == 1, 'expected exactly one embedded Demo trial')
        blob = z.read(ASSET)
    require(asset.is_file() and blob == asset.read_bytes(), 'embedded and selected trial differ')
    roots, major, release = java_constants(aar)
    check_trial(blob, roots, digests[0].lower(), major, release, datetime.now(timezone.utc).date())


def main():
    p = argparse.ArgumentParser(description=__doc__)
    for key in ('aar', 'apk', 'asset'):
        p.add_argument('--' + key, type=Path, required=True)
    args = p.parse_args()
    try:
        verify(args.aar, args.apk, args.asset)
    except Rejected as exc:
        p.exit(1, f'[ERROR] {exc}\n')
    except ImportError:
        p.exit(1, '[ERROR] preinstalled license verifier dependency unavailable\n')
    except Exception:
        # Parser and tool exception messages can include credential values. Never relay them.
        p.exit(1, '[ERROR] invalid trial, AAR/APK identity, or verification tool failure\n')
    print('[OK] signed offline Demo trial matches selected asset, APK signer and AAR trust policy')


if __name__ == '__main__':
    main()
