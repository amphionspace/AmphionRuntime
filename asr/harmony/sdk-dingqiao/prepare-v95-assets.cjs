// Hvigor 集成：require('./prepare-v95-assets.cjs').prepareV95Assets();
const fs = require('node:fs');
const path = require('node:path');
const crypto = require('node:crypto');
function prepareV95Assets(sourceDir = process.env.AMPHION_V95_MODELS,
  targetDir = path.join(__dirname, 'src/main/resources/rawfile/amphion-dingqiao/v95')) {
  if (!sourceDir) throw new Error('Set AMPHION_V95_MODELS to the frozen int8/models directory');
  const manifest = JSON.parse(fs.readFileSync(path.join(__dirname, 'v95-models.manifest.json'), 'utf8'));
  const checked = [];
  // 先验证所有源文件，任何失败均不开始写目标。
  for (const e of manifest.files) {
    if (!/^[a-zA-Z0-9_./-]+$/.test(e.file) || e.file.split('/').some(x => x === '..' || x === '') || path.isAbsolute(e.file)) throw new Error('Invalid V95 asset path');
    const data = fs.readFileSync(path.join(sourceDir, e.file));
    if (data.length !== e.sizeBytes || crypto.createHash('sha256').update(data).digest('hex') !== e.sha256) throw new Error('V95 asset SHA/size mismatch: ' + e.file);
    checked.push({ entry: e, data });
  }
  for (const { entry, data } of checked) {
    const target = path.join(targetDir, entry.file);
    fs.mkdirSync(path.dirname(target), { recursive: true });
    if (!fs.existsSync(target) || !fs.readFileSync(target).equals(data)) fs.writeFileSync(target, data);
  }
  // 意外残留不静默打包，也不删除未知文件。
  const expected = new Set(manifest.files.map(e => e.file));
  function verify(dir, prefix = '') {
    for (const name of fs.readdirSync(dir)) {
      const rel = prefix + name;
      if (fs.statSync(path.join(dir, name)).isDirectory()) verify(path.join(dir, name), rel + '/');
      else if (!expected.has(rel)) throw new Error('Unexpected V95 packaged asset: ' + rel);
    }
  }
  verify(targetDir);
  return manifest.files.length;
}
module.exports = { prepareV95Assets };
if (require.main === module) console.log('Verified V95 assets: ' + prepareV95Assets(process.argv[2]));
