// 生成 hvigor / DevEco 能读懂的本地签名配置。
//
// hvigor 不认明文密码：它用 <storeFile 所在目录>/material 下的密钥材料，
// 以 PBKDF2 + AES-128-GCM 解密 .sign/sign-config.json5 里的 hex 密码。
// 这个脚本按同样的格式自己生成 material 和密文，于是 DevEco 点 Run 也能直接签名。
//
// 用法：
//   node tools/gen-signing-config.cjs <项目根目录> <密钥口令> <p12> <cer> <p7b>
const crypto = require('node:crypto');
const fs = require('node:fs');
const path = require('node:path');

const [root, password, storeFile, certFile, profileFile] = process.argv.slice(2);
if (!root || !password || !storeFile || !certFile || !profileFile) {
  console.error('usage: node gen-signing-config.cjs <root> <password> <p12> <cer> <p7b>');
  process.exit(2);
}

// 与 hvigor DecipherUtil.component 完全一致，不能改。
const COMPONENT = Buffer.from([49, 243, 9, 115, 214, 175, 91, 184, 211, 190, 177, 88, 101, 131, 192, 119]);
const IV_LEN = 12;

function writeKeyFile(dir, bytes) {
  fs.mkdirSync(dir, { recursive: true });
  fs.writeFileSync(path.join(dir, 'key'), bytes);
}

function encryptGcm(key, plain) {
  const iv = crypto.randomBytes(IV_LEN);
  const cipher = crypto.createCipheriv('aes-128-gcm', key, iv);
  const body = Buffer.concat([cipher.update(plain), cipher.final()]);
  const tag = cipher.getAuthTag();
  const header = Buffer.alloc(4);
  // hvigor 的解析是：i = total - 4 - e 当作 IV 长度，所以 e 要包含 16 字节 tag。
  header.writeUInt32BE(body.length + tag.length, 0);
  return Buffer.concat([header, iv, body, tag]);
}

// 按 hvigor 的解析方式还原一遍，确保格式没错。
function decryptGcm(key, raw) {
  const len = raw.readUInt32BE(0);
  const ivLen = raw.length - 4 - len;
  const iv = raw.subarray(4, 4 + ivLen);
  const tag = raw.subarray(raw.length - 16);
  const body = raw.subarray(4 + ivLen, raw.length - 16);
  const decipher = crypto.createDecipheriv('aes-128-gcm', key, iv);
  decipher.setAuthTag(tag);
  return Buffer.concat([decipher.update(body), decipher.final()]);
}

const materialDir = path.join(path.dirname(storeFile), 'material');
fs.rmSync(materialDir, { recursive: true, force: true });

const fd = [];
for (const name of ['a', 'b', 'c']) {
  const bytes = crypto.randomBytes(16);
  writeKeyFile(path.join(materialDir, 'fd', name), bytes);
  fd.push(bytes);
}
const salt = crypto.randomBytes(16);
writeKeyFile(path.join(materialDir, 'ac'), salt);

const seed = Buffer.alloc(16);
for (const part of [fd[0], fd[1], fd[2], COMPONENT]) {
  for (let i = 0; i < 16; i++) seed[i] ^= part[i];
}
// hvigor 里是 pbkdf2Sync(xorBytes.toString(), ...)，Buffer.toString() 默认按 utf8
// 解码（有损），必须原样复刻，否则派生出的 root key 对不上。
const rootKey = crypto.pbkdf2Sync(seed.toString('utf8'), salt, 10000, 16, 'sha256');
const workKey = crypto.randomBytes(16);
const ceBytes = encryptGcm(rootKey, workKey);
if (decryptGcm(rootKey, ceBytes).compare(workKey) !== 0) {
  console.error('自检失败：CE 密钥解密不一致');
  process.exit(1);
}
writeKeyFile(path.join(materialDir, 'ce'), ceBytes);

const encrypted = encryptGcm(workKey, Buffer.from(password, 'utf8')).toString('hex');
if (decryptGcm(workKey, Buffer.from(encrypted, 'hex')).toString('utf8') !== password) {
  console.error('自检失败：口令解密不一致');
  process.exit(1);
}

const signConfig = {
  signingConfigs: [
    {
      name: 'default',
      type: 'HarmonyOS',
      material: {
        certpath: certFile,
        keyAlias: 'debugKey',
        keyPassword: encrypted,
        profile: profileFile,
        signAlg: 'SHA256withECDSA',
        storeFile: storeFile,
        storePassword: encrypted
      }
    }
  ]
};
const signConfigPath = path.join(root, '.sign', 'sign-config.json5');
fs.mkdirSync(path.dirname(signConfigPath), { recursive: true });
fs.writeFileSync(signConfigPath, JSON.stringify(signConfig, null, 2) + '\n', 'utf8');

const buildProfilePath = path.join(root, 'build-profile.json5');
const profile = JSON.parse(fs.readFileSync(buildProfilePath, 'utf8'));
const products = profile?.app?.products || [];
const product = products.find((p) => p.name === 'default') || products[0];
if (!product) {
  console.error('build-profile.json5 里没有 products');
  process.exit(1);
}
product.signingConfig = 'default';
fs.writeFileSync(buildProfilePath, JSON.stringify(profile, null, 2) + '\n', 'utf8');

console.log(`material: ${materialDir}`);
console.log(`sign config: ${signConfigPath}`);
console.log(`signingConfig: ${product.signingConfig}`);
