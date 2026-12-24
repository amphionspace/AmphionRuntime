import { fileIo as fs } from '@kit.CoreFileKit';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';

interface V95AssetEntry { file: string; sizeBytes: number; sha256: string; rawfile?: string; }
// 与 v95-models.manifest.json 绑定，测试校验两份清单一致。
const V95_ASSETS: V95AssetEntry[] = [
  { file: 'decoder.onnx', sizeBytes: 17453064, sha256: '2a73a3e78d8572ef328619bbdb1a059de3eaac50bfca1be1a2da31bddb5be092' },
  { file: 'frontend.onnx', sizeBytes: 1617258, sha256: '9c6e78c17faeab7f05169299fed8005d2b5c0b756c0c88ce3e64f75728ec14a5' },
  { file: 'embed.onnx', sizeBytes: 3094156, sha256: '4564ac7d0dd0aa421d298866fe7ffc5befb7cd598e7897ff033f317cb24bdcc8' },
  { file: 'identity.onnx', sizeBytes: 26544526, sha256: '78da2a4bbea85ace93f2691313d8b23764ce971dbe0a2a0014703c26b6bd48be' },
  { file: 'joiner.onnx', sizeBytes: 17991579, sha256: 'f7baafe201d1a7edcabbd6c2d962bb97645084517996ac7e8584b46aacf7d01f' },
  { file: 'registration.onnx', sizeBytes: 26544526, sha256: '78da2a4bbea85ace93f2691313d8b23764ce971dbe0a2a0014703c26b6bd48be' },
  { file: 'runtime.txt', sizeBytes: 6, sha256: '350b04c47f4e3bc7e75afe515b72f380ea42bde8311d53d63802519590ffec1c' },
  { file: 'sortformer/encoder_layers.onnx', sizeBytes: 69989722, sha256: 'c807e9887f3f419cbe03e3ebece688989d9541d04feed5818d50d3f5b22fdfe6' },
  { file: 'sortformer/melbank.bin', sizeBytes: 131608, sha256: '07f24946db3315226258fc33df256ed91cf13e5efaf5d0e94b683cc4c7da3c3a' },
  { file: 'sortformer/pre_encode.onnx', sizeBytes: 532588, sha256: 'db13f3d311ba3d40cefe27889288656f21e8a28a8993533812858fd69e486045' },
  { file: 'sortformer/silence.bin', sizeBytes: 2064, sha256: 'fa13b85efc3b4bfef18b48b0e8b92e481bc1fc711f6e5ee4dcea9a72ccc26908' },
  { file: 'sortformer/speaker_head.onnx', sizeBytes: 3693229, sha256: '0c9b526e472dfa5206ae06789269eb60e31571ae1b3d3ae59255b361f5d76569' },
  { file: 'sortformer/spkcache_update.onnx', sizeBytes: 474862, sha256: 'c3a589deccb050860ff6c030f64002d6602be0d1888dfe71186ef142b2011bdc' },
  { file: 'sortformer/window.bin', sizeBytes: 1616, sha256: '62182b8a1cd0a37eca8f204a909f9afdc15900b63a89900ed67c70aade3440c5' },
  { file: 'tokens-bytes.txt', sizeBytes: 139624, sha256: '2188567885423777d84ce3fa3ac4f8c6f44ad49ea36c411bb79255b04c2a280e' },
  { file: 'tokens.txt', sizeBytes: 115253, sha256: '1521aa1a13cef2d7e30579aaae39d109648f16af334727a6d95760c767a01e15' },
  { file: 'bounded-memory.flag', sizeBytes: 82, sha256: '04cc30fa31db6cea29a73c07f1f622c697b5a6b3a17b6974bd7dd3442733ce4d' },
  { file: 'local.bin', sizeBytes: 331780, sha256: 'b8c29af51bbd1625657b15afb678e2bfbd3157a2cdb3aebdac748710e4c95bf0' },
  { file: 'bank.bin', sizeBytes: 273408, sha256: 'e89eabe6f672a9009a0591b259893cf805fb00ad0c31173091f7d2df0f21367a' },
  { file: 'alpha.bin', sizeBytes: 4, sha256: 'd82b8adb75f8f953fbf3731a2211f9ec2bcb0e6a45cf3f168d17663f1ca9930c' },
  { file: 'preview.bin', sizeBytes: 196608, sha256: '919b6b73f4a7fd3ae2a7028c15d9787af0f4b9d03bb6217bb003d69011ef8ac5' },
  { file: 'ctc.onnx', sizeBytes: 24608127, sha256: '9b2a3ace6a21c6ed325360b2a11d90c28b808a563b1e8465e60b3b34b108679c' },
  { file: 'encoder-stream.onnx', sizeBytes: 159766965, sha256: '94b3933f83dbdafbf9a7df673f60efd5fd8080a2b537cb50ba12d96d999ac440' },
];
const V95_SHARED_ASSETS: V95AssetEntry[] = [
  { file: 'bbpe.vocab', sizeBytes: 232130, sha256: 'aa7a1b34d6a10e666f32dd7bc34599f16bd7602a3ed67602873c603dae978514', rawfile: 'amphion-models/zh-en/v1/bbpe.vocab' },
  { file: 'campplus.onnx', sizeBytes: 28281138, sha256: 'f682b514c05d947ee3fa91cd6ec6c5c7543479a128373fa29b1faedccd21fd11', rawfile: 'amphion-dingqiao/campplus.onnx' },
  { file: 'silero_vad.onnx', sizeBytes: 643854, sha256: '9e2449e1087496d8d4caba907f23e0bd3f78d91fa552479bb9c23ac09cbb1fd6', rawfile: 'amphion-models/vad/v1/silero_vad.onnx' },
];
export class V95ModelLayout {
  root: string = '';
  registration: string = '';
  identity: string = '';
  frontend: string = '';
  hotwordVocab: string = '';
}

/** 只在 V95 初始化时调用；不改变旧模型与实时路径。返回前逐一校验磁盘资产。 */
export class V95ModelAssets {
  static async ensureInstalled(context: Context): Promise<V95ModelLayout> {
    const root = `${context.filesDir}/amphion-models/v155-local24-ac329`;
    if (!fs.accessSync(root)) fs.mkdirSync(root, true);
    const assets = V95_ASSETS.concat(V95_SHARED_ASSETS);
    for (let i = 0; i < assets.length; i++) {
      const entry = assets[i];
      const target = `${root}/${entry.file}`;
      if (await V95ModelAssets.validFile(target, entry)) continue;
      const bytes = context.resourceManager.getRawFileContentSync(
        entry.rawfile !== undefined ? entry.rawfile : `amphion-dingqiao/v95/${entry.file}`);
      if (!(await V95ModelAssets.validBytes(bytes, entry))) throw new Error('V95_BUNDLED_ASSET_INVALID: ' + entry.file);
      const parent = target.substring(0, target.lastIndexOf('/'));
      if (!fs.accessSync(parent)) fs.mkdirSync(parent, true);
      // 每次安装独立临时名，避免并行初始化覆盖正在写入的文件。
      const temp = `${target}.${Date.now()}-${i}-${Math.random().toString(16).slice(2)}.tmp`;
      try {
        const fp = fs.openSync(temp, fs.OpenMode.WRITE_ONLY | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
        try {
          const raw = new ArrayBuffer(bytes.byteLength);
          new Uint8Array(raw).set(bytes);
          if (fs.writeSync(fp.fd, raw) !== raw.byteLength) throw new Error('V95_ASSET_SHORT_WRITE');
          fs.fsyncSync(fp.fd);
        } finally { fs.closeSync(fp.fd); }
        if (!(await V95ModelAssets.validFile(temp, entry))) throw new Error('V95_INSTALLED_ASSET_INVALID');
        fs.renameSync(temp, target);
      } finally { if (fs.accessSync(temp)) fs.unlinkSync(temp); }
    }
    const layout = new V95ModelLayout();
    layout.root = root;
    layout.registration = `${root}/registration.onnx`;
    layout.identity = `${root}/identity.onnx`;
    layout.frontend = `${root}/frontend.onnx`;
    layout.hotwordVocab = `${root}/bbpe.vocab`;
    return layout;
  }

  private static async validFile(path: string, entry: V95AssetEntry): Promise<boolean> {
    if (!fs.accessSync(path)) return false;
    const fp = fs.openSync(path);
    try {
      if (fs.statSync(fp.fd).size !== entry.sizeBytes) return false;
      const raw = new ArrayBuffer(entry.sizeBytes);
      if (fs.readSync(fp.fd, raw) !== entry.sizeBytes) return false;
      return await V95ModelAssets.validBytes(new Uint8Array(raw), entry);
    } finally { fs.closeSync(fp.fd); }
  }

  private static async validBytes(bytes: Uint8Array, entry: V95AssetEntry): Promise<boolean> {
    if (bytes.length !== entry.sizeBytes) return false;
    const md = cryptoFramework.createMd('SHA256');
    await md.update({ data: bytes });
    const digest = await md.digest();
    let hex = '';
    for (let i = 0; i < digest.data.length; i++) hex += digest.data[i].toString(16).padStart(2, '0');
    return hex === entry.sha256;
  }
}
