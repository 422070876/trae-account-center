/**
 * 从本机 Trae CN 的 storage.json 解密登录态，导出远程签到所需的 credentials.json
 * - 只读本机文件，不联网
 * - 输出含 token，请勿提交到公开仓库
 * 依赖：Trae CN 自带的 Electron Node 运行时（ELECTRON_RUN_AS_NODE=1）
 */
const fs = require('fs');
const path = require('path');
const crypto = require('crypto');

const STORAGE_CANDIDATES = ['Trae CN', 'TRAE SOLO CN']
  .map(d => path.join(process.env.APPDATA || '', d, 'User', 'globalStorage', 'storage.json'));
// 支持多开实例：通过 TRAE_USER_DATA_DIR 指向自定义 --user-data-dir
const STORAGE_PATH = process.env.TRAE_USER_DATA_DIR
  ? path.join(process.env.TRAE_USER_DATA_DIR, 'User', 'globalStorage', 'storage.json')
  : (STORAGE_CANDIDATES.find(p => fs.existsSync(p)) || STORAGE_CANDIDATES[0]);
const AUTH_KEY = 'iCubeAuthInfo://icube.cloudide';
const OUT_PATH = process.env.TRAE_EXPORT_OUT || path.join(__dirname, 'credentials.json');

function log(msg) { console.log(msg); }

// ---------- 登录态解密（AES-128-CBC，与 checkin.js 相同） ----------
const Em = 6, Rv = 32, rh = 64, VP = 64, KEY_LEN = 16, IV_LEN = 16;
const ure = Uint8Array.from([82,9,106,213,48,54,165,56,191,64,163,158,129,243,215,251,124,227,57,130,155,47,255,135,52,142,67,68,196,222,233,203,84,123,148,50,166,194,35,61,238,76,149,11,66,250,195,78,8,46,161,102,40,217,36,178,118,91,162,73,109,139,209,37]);
const dre = Uint8Array.from([31,221,168,51,136,7,199,49,177,18,16,89,39,128,236,95,96,81,127,169,25,181,74,13,45,229,122,159,147,201,156,239,160,224,59,77,174,42,245,176,200,235,187,60,131,83,153,97,23,43,4,126,186,119,214,38,225,105,20,99,85,33,12,125]);

async function sha512(data) { return new Uint8Array(await crypto.subtle.digest('SHA-512', data)); }
function xorArrays(a, b, n) { const r = new Uint8Array(n); for (let i = 0; i < n; i++) r[i] = a[i] ^ b[i]; return r; }

async function decryptAuth(b64) {
  const t = new Uint8Array(Buffer.from(b64, 'base64'));
  const encKey = t.slice(Em, Em + Rv);
  const sha = await sha512(encKey);
  const xor = xorArrays(ure, dre, VP);
  const comb = new Uint8Array(rh + VP);
  comb.set(sha, 0);
  comb.set(xor, rh);
  const hash = await sha512(comb);
  const aesKey = hash.slice(0, KEY_LEN);
  const iv = hash.slice(KEY_LEN, KEY_LEN + IV_LEN);
  const ct = t.slice(Rv + Em);
  const ck = await crypto.subtle.importKey('raw', aesKey, { name: 'AES-CBC' }, false, ['decrypt']);
  const dec = new Uint8Array(await crypto.subtle.decrypt({ name: 'AES-CBC', iv }, ck, ct));
  return JSON.parse(new TextDecoder().decode(dec.slice(rh)));
}

// 真实 device_id 保存于 storage.json 的键名 iCubeAuthInfo://icube-dc:<device_id>
// telemetry.devDeviceId 只是 Electron 的 UUID，与接口要求的 device_id 不同
function resolveDeviceId(storage) {
  const key = Object.keys(storage).find(k => /^iCubeAuthInfo:\/\/icube-dc:\d+$/.test(k));
  if (key) return key.slice(key.lastIndexOf(':') + 1);
  return storage['telemetry.devDeviceId'] || '';
}

function jwtExpireAt(token) {
  try {
    const p = token.split('.')[1];
    if (!p) return null;
    const json = Buffer.from(p.replace(/-/g, '+').replace(/_/g, '/'), 'base64').toString('utf8');
    const exp = JSON.parse(json).exp;
    return exp ? new Date(exp * 1000) : null;
  } catch (_) { return null; }
}

(async () => {
  if (!fs.existsSync(STORAGE_PATH)) {
    log(`ERROR: 找不到 storage.json: ${STORAGE_PATH}`);
    log('请先打开 Trae CN 并登录一次，再运行本脚本。');
    process.exit(1);
  }
  const storage = JSON.parse(fs.readFileSync(STORAGE_PATH, 'utf8'));
  const enc = storage[AUTH_KEY];
  if (!enc) {
    log('ERROR: storage.json 中未找到登录态，请登录 Trae CN 后重试');
    process.exit(1);
  }

  const auth = await decryptAuth(enc);
  if (!auth.token) {
    log('ERROR: 登录态中无 token，请重新登录 Trae CN');
    process.exit(1);
  }

  const exp = jwtExpireAt(auth.token);
  const out = {
    token: auth.token,
    region: auth.userRegion?.region || '',
    machineId: storage['telemetry.machineId'] || '',
    deviceId: resolveDeviceId(storage),
    exportedAt: new Date().toISOString(),
    estimatedExpiresAt: exp ? exp.toISOString() : null,
  };
  fs.writeFileSync(OUT_PATH, JSON.stringify(out, null, 2), { encoding: 'utf8', mode: 0o600 });

  log(`已生成: ${OUT_PATH}`);
  log(`token 长度: ${auth.token.length}（内容不打印）`);
  log(`登录态预计失效时间: ${exp ? exp.toISOString() : '未知（凭据中无 exp 字段）'}`);
  if (!process.env.TRAE_EXPORT_NO_HINT) {
    log('');
    log('下一步：把 credentials.json 的完整内容填入 GitHub 仓库 Secret "TRAE_CREDENTIALS"。');
  }
})().catch(e => { log('Fatal: ' + e.message); process.exit(1); });
