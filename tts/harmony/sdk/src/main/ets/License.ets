import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { util } from '@kit.ArkTS';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { applicationMatches } from './RuntimePackagePolicy';
import {
  effectiveToday,
  QuotaChainError,
  QuotaContext,
  QuotaDeviceKey,
  quotaErrorName,
  verifyQuotaChain,
} from './QuotaChain';
import { HarmonyQuotaCrypto, HuksQuotaDeviceKey } from './QuotaDeviceKey';

// License policy error codes, aligned 1:1 with the Android Lits TTS TtsErrorCode LICENSE_* values
// so Harmony TTS and Android TTS report identical license error codes. verify() returns these directly.
class AsrErrorCode {
  static readonly OK: number = 0;
  static readonly LICENSE_MISSING: number = 1002300012;
  static readonly LICENSE_MALFORMED: number = 1002300013;
  static readonly LICENSE_SIGNATURE_INVALID: number = 1002300014;
  static readonly LICENSE_APP_MISMATCH: number = 1002300015;
  static readonly LICENSE_CERT_MISMATCH: number = 1002300016;
  static readonly LICENSE_EXPIRED: number = 1002300017;
  static readonly LICENSE_DEVICE_MISMATCH: number = 1002300018;
  static readonly LICENSE_SDK_MAJOR_MISMATCH: number = 1002300019;
  static readonly LICENSE_MAINTENANCE_EXPIRED: number = 1002300020;
  static readonly LICENSE_FEATURE_MISSING: number = 1002300021;
  static readonly SDK_NOT_INITIALIZED: number = 1002300034;
}

// Offline-license trust set (comma-separated X.509 SubjectPublicKeyInfo DER base64 values).
// The original delivery key remains trusted while the AWS KMS Enterprise key signs newly issued licenses.
const LICENSE_PUBLIC_KEY_B64: string = 'MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEc5BCEdeeELgXa3tTXeM6i49o+2NslcH9FrgpAMn3o61kFEv1Xlv7fD/kYA5NnXi2eLM8l+w4wEUvPgsbiM9tCQ==,MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEyUsVYVWDZxAsS7QufuJSzp8+3uMJmCQiQAaUxloGYBSY3sCtEHnDdAuwXPjai4KnJzc85JgsnOTGmDsl941/jA==';

export enum AmphionLicenseState {
  NOT_INITIALIZED = 'NOT_INITIALIZED',
  DEV_UNLICENSED = 'DEV_UNLICENSED',
  LICENSED = 'LICENSED',
  INVALID = 'INVALID'
}

export interface LicenseClockWatermark {
  read(): string;
  write(day: string): void;
}

export class AmphionLicenseStatus {
  state: AmphionLicenseState = AmphionLicenseState.NOT_INITIALIZED;
  message: string = 'license not checked';
  valid: boolean = false;
  errorCode: number = AsrErrorCode.SDK_NOT_INITIALIZED;
  licenseId: string = '';
  customer: string = '';
  applicationId: string = '';
  bundleName?: string;
  signingCertDigest?: string;
  deviceIdHashAlg: string = '';
  deviceIdSaltId: string = '';
  authorizedDeviceCount: number = 0;
  issuedAt?: string;
  maintenanceUntil?: string;
  expiresAt?: string;
  installTier: string = '';
  features: string[] = [];
  /** 额度证书链授权：本机序号与额度总数；白名单授权为 0。 */
  quotaSeq: number = 0;
  quotaMaxDevices: number = 0;

  hasFeature(feature: string): boolean {
    return this.features.includes(feature);
  }

  static notInitialized(): AmphionLicenseStatus {
    return new AmphionLicenseStatus();
  }
}

export class HarmonyLicenseVerifier {
  /**
   * License 字段与 Android 对齐；只有显式 allowlist/bound 策略才限制应用包，旧 license 继续仅记录。
   * 当前实现只解析占位字段，真正签名验签由交付期注入公钥后补齐。
   */
  static verify(
    licenseText: string | undefined,
    bundleName: string | undefined,
    signingCertDigest: string | undefined,
    deviceSerial: string | undefined,
    publicKeyB64: string = '',
    sdkMajor: number = 0,
    sdkReleaseDate: string = ''
  ): AmphionLicenseStatus {
    const status = new AmphionLicenseStatus();
    status.bundleName = bundleName;
    if (publicKeyB64.trim().length === 0 && (licenseText === undefined || licenseText.trim().length === 0)) {
      status.state = AmphionLicenseState.DEV_UNLICENSED;
      status.valid = true;
      status.errorCode = AsrErrorCode.OK;
      status.message = 'license public key is not injected; development build is unlicensed';
      return status;
    }
    if (licenseText === undefined || licenseText.trim().length === 0) {
      status.state = AmphionLicenseState.INVALID;
      status.errorCode = AsrErrorCode.LICENSE_MISSING;
      status.message = 'license missing';
      return status;
    }
    const claims = HarmonyLicenseVerifier.parseClaims(licenseText);
    if (claims === undefined) {
      status.state = AmphionLicenseState.INVALID;
      status.errorCode = AsrErrorCode.LICENSE_MALFORMED;
      status.message = 'license payload missing or unsupported';
      return status;
    }
    status.licenseId = HarmonyLicenseVerifier.stringValue(claims, 'licenseId');
    status.customer = HarmonyLicenseVerifier.stringValue(claims, 'customer');
    status.applicationId = HarmonyLicenseVerifier.stringValue(claims, 'applicationId');
    status.bundleName = HarmonyLicenseVerifier.stringValue(claims, 'bundleName') || bundleName;
    status.signingCertDigest = HarmonyLicenseVerifier.stringValue(claims, 'signingCertDigest');
    status.deviceIdHashAlg = HarmonyLicenseVerifier.stringValue(claims, 'deviceIdHashAlg');
    status.deviceIdSaltId = HarmonyLicenseVerifier.stringValue(claims, 'deviceIdSaltId');
    status.issuedAt = HarmonyLicenseVerifier.stringValue(claims, 'issuedAt');
    status.maintenanceUntil = HarmonyLicenseVerifier.stringValue(claims, 'maintenanceUntil');
    status.expiresAt = HarmonyLicenseVerifier.stringValue(claims, 'expiresAt');
    status.installTier = HarmonyLicenseVerifier.stringValue(claims, 'installTier');
    status.features = HarmonyLicenseVerifier.stringArray(claims, 'features');
    status.authorizedDeviceCount = HarmonyLicenseVerifier.stringArray(claims, 'authorizedDeviceHashes').length;

    if (!applicationMatches(
      HarmonyLicenseVerifier.stringValue(claims, 'applicationBindingMode'),
      HarmonyLicenseVerifier.stringValue(claims, 'bundleName'),
      HarmonyLicenseVerifier.stringArray(claims, 'bundleNames'),
      bundleName ?? '')) {
      status.state = AmphionLicenseState.INVALID;
      status.errorCode = AsrErrorCode.LICENSE_APP_MISMATCH;
      status.message = 'license application policy rejected host bundle';
      return status;
    }

    const boundCert = HarmonyLicenseVerifier.normalizeHex(HarmonyLicenseVerifier.stringValue(claims, 'signingCertDigest'));
    const hostCert = HarmonyLicenseVerifier.normalizeHex(signingCertDigest ?? '');
    if (boundCert.length > 0 && boundCert !== hostCert) {
      status.state = AmphionLicenseState.INVALID;
      status.errorCode = AsrErrorCode.LICENSE_CERT_MISMATCH;
      status.message = 'license signingCertDigest mismatch';
      return status;
    }
    const normalizedFeatures = status.features.map((feature: string): string => feature.trim().toUpperCase());
    // fail-closed:空/缺失的 features 也必须被拒(与 ASR verifier 一致)。原先的 `length > 0 &&` 让一张
    // 签名合法但 features 为空的 license 直接跳过特征门被当作 TTS 授权接受——per-feature 授权边界失效。
    if (!normalizedFeatures.includes('TTS')) {
      status.state = AmphionLicenseState.INVALID;
      status.errorCode = AsrErrorCode.LICENSE_FEATURE_MISSING;
      status.message = 'license feature TTS missing';
      return status;
    }
    if (status.authorizedDeviceCount > 0 && (deviceSerial === undefined || deviceSerial.trim().length === 0)) {
      status.state = AmphionLicenseState.INVALID;
      status.errorCode = AsrErrorCode.LICENSE_DEVICE_MISMATCH;
      status.message = 'device SN unavailable';
      return status;
    }
    const claimSdkMajor = HarmonyLicenseVerifier.numberValue(claims, 'sdkMajor');
    if (claimSdkMajor > 0 && sdkMajor > 0 && claimSdkMajor !== sdkMajor) {
      status.state = AmphionLicenseState.INVALID;
      status.errorCode = AsrErrorCode.LICENSE_SDK_MAJOR_MISMATCH;
      status.message = `license sdkMajor=${claimSdkMajor} runtime=${sdkMajor}`;
      return status;
    }
    const maintenanceUntil = status.maintenanceUntil ?? '';
    if (sdkReleaseDate.length > 0 && maintenanceUntil.length > 0 && sdkReleaseDate > maintenanceUntil) {
      status.state = AmphionLicenseState.INVALID;
      status.errorCode = AsrErrorCode.LICENSE_MAINTENANCE_EXPIRED;
      status.message = `license maintenanceUntil=${maintenanceUntil} runtimeRelease=${sdkReleaseDate}`;
      return status;
    }
    const expiresAt = status.expiresAt ?? '';
    if (expiresAt.length > 0 && HarmonyLicenseVerifier.today() > expiresAt) {
      status.state = AmphionLicenseState.INVALID;
      status.errorCode = AsrErrorCode.LICENSE_EXPIRED;
      status.message = `license expired at ${expiresAt}`;
      return status;
    }
    status.state = publicKeyB64.trim().length === 0
      ? AmphionLicenseState.DEV_UNLICENSED
      : AmphionLicenseState.LICENSED;
    status.valid = true;
    status.errorCode = AsrErrorCode.OK;
    status.message = publicKeyB64.trim().length === 0
      ? 'license parsed without signature verification; public key is not injected'
      : 'license accepted; signature verification is expected in delivery build';
    return status;
  }

  static async evaluateQuotaChain(
    licenseText: string,
    bundleName: string | undefined,
    deviceSerial: string | undefined,
    publicKeyB64: string = LICENSE_PUBLIC_KEY_B64,
    sdkMajor: number = 0,
    sdkReleaseDate: string = '',
    deviceKey: QuotaDeviceKey = new HuksQuotaDeviceKey(),
    clock?: LicenseClockWatermark,
  ): Promise<AmphionLicenseStatus> {
    const status = new AmphionLicenseStatus();
    status.bundleName = bundleName;
    status.installTier = 'quota';
    const watermark = clock === undefined ? '' : clock.read();
    const today = effectiveToday(HarmonyLicenseVerifier.today(), watermark);
    const ctx: QuotaContext = {
      serial: deviceSerial ?? '',
      bundleName: bundleName ?? '',
      sdkMajor: sdkMajor,
      sdkReleaseDate: sdkReleaseDate,
      requiredFeature: 'TTS',
      today: today,
      deviceKey: deviceKey,
    };
    try {
      const r = await verifyQuotaChain(licenseText, publicKeyB64, ctx, new HarmonyQuotaCrypto());
      if (clock !== undefined && today !== watermark) {
        clock.write(today);
      }
      status.licenseId = `${r.quotaId}#${r.seq}`;
      status.customer = r.customer;
      status.features = r.features;
      status.expiresAt = r.licenseExpiresAt;
      status.maintenanceUntil = r.maintenanceUntil;
      status.deviceIdSaltId = r.deviceIdSaltId;
      status.deviceIdHashAlg = 'SHA-256';
      status.quotaSeq = r.seq;
      status.quotaMaxDevices = r.maxDevices;
      status.authorizedDeviceCount = r.maxDevices;
      status.state = AmphionLicenseState.LICENSED;
      status.valid = true;
      status.errorCode = AsrErrorCode.OK;
      status.message = `quota license accepted; seq ${r.seq}/${r.maxDevices}`;
      return status;
    } catch (e) {
      const code = e instanceof QuotaChainError ? (e as QuotaChainError).code : 'MALFORMED';
      status.state = AmphionLicenseState.INVALID;
      status.valid = false;
      status.errorCode = HarmonyLicenseVerifier.quotaErrorCode(code);
      status.message = `quota license rejected: ${code}`;
      return status;
    }
  }

  private static quotaErrorCode(code: string): number {
    switch (quotaErrorName(code)) {
      case 'LICENSE_SIGNATURE_INVALID':
        return AsrErrorCode.LICENSE_SIGNATURE_INVALID;
      case 'LICENSE_FEATURE_MISSING':
        return AsrErrorCode.LICENSE_FEATURE_MISSING;
      case 'LICENSE_EXPIRED':
        return AsrErrorCode.LICENSE_EXPIRED;
      case 'LICENSE_SDK_MAJOR_MISMATCH':
        return AsrErrorCode.LICENSE_SDK_MAJOR_MISMATCH;
      case 'LICENSE_MAINTENANCE_EXPIRED':
        return AsrErrorCode.LICENSE_MAINTENANCE_EXPIRED;
      case 'LICENSE_APP_MISMATCH':
        return AsrErrorCode.LICENSE_APP_MISMATCH;
      case 'LICENSE_DEVICE_MISMATCH':
        return AsrErrorCode.LICENSE_DEVICE_MISMATCH;
      default:
        return AsrErrorCode.LICENSE_MALFORMED;
    }
  }

  /** Injected offline-license public key (empty on a development/unarmed build). */
  static publicKey(): string {
    return LICENSE_PUBLIC_KEY_B64;
  }

  /**
   * True when a real public key is embedded (armed build). A release/delivery build MUST be armed —
   * on an unarmed build verifySignature() returns true for ANY license (fail-open). The delivery
   * self-test asserts isArmed() so an accidentally-blanked key is caught before shipping.
   */
  static isArmed(): boolean {
    return LICENSE_PUBLIC_KEY_B64.trim().length > 0;
  }

  /**
   * Real ECDSA P-256 (ECC256|SHA256) signature verification over the raw license payload bytes.
   * Mirrors tools/license/issue_license.py (SHA256withECDSA over the decoded UTF-8 payload) and the TTS
   * Harmony verifier. Returns true on an unarmed build (empty public key) so development keeps working;
   * otherwise a forged or tampered license (e.g. an edited expiresAt) fails signature verification here.
   */
  static async verifySignature(licenseText: string | undefined, publicKeyB64: string): Promise<boolean> {
    if (publicKeyB64.trim().length === 0) {
      return true;
    }
    if (licenseText === undefined || licenseText.trim().length === 0) {
      return false;
    }
    let payloadBytes: Uint8Array;
    let sigBytes: Uint8Array;
    try {
      const envelope = JSON.parse(licenseText) as Record<string, Object>;
      const payloadB64 = envelope['payload_b64'];
      const sigB64 = envelope['sig_b64'];
      if (typeof payloadB64 !== 'string' || typeof sigB64 !== 'string') {
        return false;
      }
      payloadBytes = HarmonyLicenseVerifier.base64ToBytes(payloadB64 as string);
      sigBytes = HarmonyLicenseVerifier.base64ToBytes(sigB64 as string);
    } catch (_e) {
      return false;
    }
    return await HarmonyLicenseVerifier.verifyBytes(payloadBytes, sigBytes, publicKeyB64);
  }

  /** Try every configured trust root so existing and newly issued licenses both remain valid. */
  private static async verifyBytes(payloadBytes: Uint8Array, sigBytes: Uint8Array, publicKeyB64: string): Promise<boolean> {
    const trustedKeys = publicKeyB64.split(',');
    for (let i = 0; i < trustedKeys.length; i++) {
      const trustedKey = trustedKeys[i].trim();
      if (trustedKey.length === 0) {
        continue;
      }
      try {
        const keyGenerator = cryptoFramework.createAsyKeyGenerator('ECC256');
        const keyPair = await keyGenerator.convertKey({ data: HarmonyLicenseVerifier.base64ToBytes(trustedKey) }, null);
        const verifier = cryptoFramework.createVerify('ECC256|SHA256');
        await verifier.init(keyPair.pubKey);
        await verifier.update({ data: payloadBytes });
        if (await verifier.verify(null, { data: sigBytes })) {
          return true;
        }
      } catch (_e) {
        // A malformed or non-matching root must not prevent trying the remaining trusted roots.
      }
    }
    return false;
  }

  private static base64ToBytes(b64: string): Uint8Array {
    return new util.Base64Helper().decodeSync(b64.replace(/[\r\n\t ]/g, ''));
  }

  /**
   * SN 白名单校验（对齐 Android LicenseVerifier + DeviceLicenseFingerprint）。
   * 指纹 = SHA-256( 大写去空(SN) + deviceIdSaltId )，大写 hex，对 authorizedDeviceHashes 取成员判定。
   * 返回 true = 未绑 SN 或 SN 在白名单内；false = 需要 SN 但缺失 / 不在白名单。
   */
  static async deviceHashOk(licenseText: string | undefined, deviceSerial: string | undefined): Promise<boolean> {
    if (licenseText === undefined || licenseText.trim().length === 0) {
      return true;
    }
    const claims = HarmonyLicenseVerifier.parseClaims(licenseText);
    if (claims === undefined) {
      return true;
    }
    const hashes = HarmonyLicenseVerifier.stringArray(claims, 'authorizedDeviceHashes')
      .map((h: string): string => HarmonyLicenseVerifier.normalizeHex(h));
    if (hashes.length === 0) {
      return true;
    }
    if (deviceSerial === undefined || deviceSerial.trim().length === 0) {
      return false;
    }
    const saltId = HarmonyLicenseVerifier.stringValue(claims, 'deviceIdSaltId');
    const have = await HarmonyLicenseVerifier.deviceFingerprint(deviceSerial, saltId);
    return hashes.includes(have);
  }

  static async deviceFingerprint(deviceSerial: string, saltId: string): Promise<string> {
    const raw = deviceSerial.trim().toUpperCase() + saltId;
    // UTF-8 编码,与签发端 issue_license.py 及安卓 DeviceLicenseFingerprint 逐字节一致。
    // 旧实现用 charCodeAt & 0xff(非 UTF-8):非 ASCII SN 会与签发端分叉,导致合法 SN license 在鸿蒙被误拒。
    const bytes = new util.TextEncoder().encodeInto(raw);
    const md = cryptoFramework.createMd('SHA256');
    await md.update({ data: bytes });
    const digest = await md.digest();
    return HarmonyLicenseVerifier.bytesToHexUpper(digest.data);
  }

  private static bytesToHexUpper(bytes: Uint8Array): string {
    let out = '';
    for (let i = 0; i < bytes.length; i++) {
      const h = bytes[i].toString(16).toUpperCase();
      out += h.length === 1 ? `0${h}` : h;
    }
    return out;
  }

  private static parseClaims(licenseText: string): Record<string, Object> | undefined {
    try {
      const parsed = JSON.parse(licenseText) as Record<string, Object>;
      // 安全:claims 只能取自「签名覆盖的」payload_b64 解码结果。绝不接受未签名的顶层 payload
      // 或其他顶层字段——否则攻击者可保留一张合法签名,另附未签名 claims,绕过设备/有效期/特征绑定。
      if (parsed['payload'] !== undefined) {
        hilog.warn(0x0000, 'AmphionLicense', '%{public}s',
          'SECURITY: ignoring UNSIGNED top-level "payload"; claims are taken only from signed payload_b64');
      }
      const payloadB64 = parsed['payload_b64'];
      if (typeof payloadB64 !== 'string') {
        hilog.error(0x0000, 'AmphionLicense', '%{public}s', 'license missing payload_b64 (malformed)');
        return undefined;
      }
      const payloadJson = HarmonyLicenseVerifier.decodeBase64Utf8(payloadB64);
      const claims = JSON.parse(payloadJson) as Record<string, Object>;
      hilog.info(0x0000, 'AmphionLicense', 'claims(signed): features=%{public}s expiresAt=%{public}s devices=%{public}s',
        JSON.stringify(claims['features'] ?? []), `${claims['expiresAt'] ?? ''}`,
        JSON.stringify(claims['authorizedDeviceHashes'] ?? []));
      return claims;
    } catch (e) {
      hilog.error(0x0000, 'AmphionLicense', 'parseClaims failed: %{public}s', `${e}`);
      return undefined;
    }
  }

  private static stringValue(claims: Record<string, Object>, key: string): string {
    const value = claims[key];
    return typeof value === 'string' ? value : '';
  }

  private static stringArray(claims: Record<string, Object>, key: string): string[] {
    const value = claims[key];
    return Array.isArray(value) ? value.filter((item: Object): boolean => typeof item === 'string') as string[] : [];
  }

  private static numberValue(claims: Record<string, Object>, key: string): number {
    const value = claims[key];
    if (typeof value === 'number') return value;
    if (typeof value === 'string') {
      const parsed = Number(value);
      return Number.isNaN(parsed) ? 0 : parsed;
    }
    return 0;
  }

  private static normalizeHex(value: string): string {
    return value.replace(/[: ]/g, '').toUpperCase();
  }

  private static today(): string {
    return new Date().toISOString().substring(0, 10);
  }

  private static decodeBase64Utf8(value: string): string {
    const alphabet = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
    const clean = value.replace(/[\r\n\t ]/g, '');
    const bytes: number[] = [];
    for (let i = 0; i < clean.length; i += 4) {
      const c0 = alphabet.indexOf(clean.charAt(i));
      const c1 = alphabet.indexOf(clean.charAt(i + 1));
      const c2 = clean.charAt(i + 2) === '=' ? -1 : alphabet.indexOf(clean.charAt(i + 2));
      const c3 = clean.charAt(i + 3) === '=' ? -1 : alphabet.indexOf(clean.charAt(i + 3));
      if (c0 < 0 || c1 < 0 || (c2 < 0 && clean.charAt(i + 2) !== '=') || (c3 < 0 && clean.charAt(i + 3) !== '=')) {
        throw new Error('invalid base64 payload');
      }
      const n = (c0 << 18) | (c1 << 12) | ((c2 < 0 ? 0 : c2) << 6) | (c3 < 0 ? 0 : c3);
      bytes.push((n >> 16) & 0xff);
      if (c2 >= 0) bytes.push((n >> 8) & 0xff);
      if (c3 >= 0) bytes.push(n & 0xff);
    }
    return HarmonyLicenseVerifier.decodeUtf8(bytes);
  }

  private static decodeUtf8(bytes: number[]): string {
    let out = '';
    for (let i = 0; i < bytes.length;) {
      const b0 = bytes[i++];
      if (b0 < 0x80) {
        out += String.fromCharCode(b0);
      } else if (b0 < 0xe0) {
        const b1 = bytes[i++] & 0x3f;
        out += String.fromCharCode(((b0 & 0x1f) << 6) | b1);
      } else if (b0 < 0xf0) {
        const b1 = bytes[i++] & 0x3f;
        const b2 = bytes[i++] & 0x3f;
        out += String.fromCharCode(((b0 & 0x0f) << 12) | (b1 << 6) | b2);
      } else {
        const b1 = bytes[i++] & 0x3f;
        const b2 = bytes[i++] & 0x3f;
        const b3 = bytes[i++] & 0x3f;
        const codePoint = ((b0 & 0x07) << 18) | (b1 << 12) | (b2 << 6) | b3;
        const high = ((codePoint - 0x10000) >> 10) + 0xd800;
        const low = ((codePoint - 0x10000) & 0x3ff) + 0xdc00;
        out += String.fromCharCode(high, low);
      }
    }
    return out;
  }
}
