// OpenClaw Mobile 伴生 Bridge
//
// 职责（与 iOS 端 BridgeClient 一一对应）：
//   1. Passkey 注册/断言：用 @simplewebauthn/server 校验，签发设备会话
//   2. 用设备会话换取 OpenClaw 网关 Bearer Token（App 不保存主令牌）
//   3. 接收文件并落到 Mac 的 OpenClaw 工作区，返回路径供聊天引用
//
// 只应监听 tailnet（或 127.0.0.1 经 Tailscale Serve），不要暴露到公网。

import crypto from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import express from 'express';
import multer from 'multer';
import {
  generateRegistrationOptions,
  generateAuthenticationOptions,
  verifyRegistrationResponse,
  verifyAuthenticationResponse,
} from '@simplewebauthn/server';

const VERSION = '1.0.0';
const PORT = Number(process.env.BRIDGE_PORT || 18790);
const HOST = process.env.BRIDGE_HOST || '0.0.0.0';

const DATA_DIR = process.env.BRIDGE_DATA_DIR || path.join(process.cwd(), 'data');
const PREFERRED_UPLOAD_DIR =
  process.env.BRIDGE_UPLOAD_DIR ||
  path.join(os.homedir(), '.openclaw', 'workspace', 'mobile-uploads');
const OPENCLAW_CONFIG =
  process.env.OPENCLAW_CONFIG || path.join(os.homedir(), '.openclaw', 'openclaw.json');

const RP_NAME = process.env.RPX_NAME || 'OpenClaw Mobile';
// 必须与 iOS 端「Passkey 域名」一致，并且能通过 HTTPS 访问到本服务的 /.well-known/apple-app-site-association
const RP_ID = process.env.RPX_ID || '';
const ORIGIN = process.env.RPX_ORIGIN || (RP_ID ? `https://${RP_ID}` : '');

const SESSION_TTL_SECONDS = 3600;
const REFRESH_TTL_SECONDS = 30 * 24 * 3600;
const CHALLENGE_TTL_MS = 5 * 60 * 1000;

fs.mkdirSync(DATA_DIR, { recursive: true });

// 上传目录优先落在 OpenClaw 工作区（agent 可直接读取），无写权限时回退到 data 目录
function resolveUploadDir() {
  try {
    fs.mkdirSync(PREFERRED_UPLOAD_DIR, { recursive: true });
    fs.accessSync(PREFERRED_UPLOAD_DIR, fs.constants.W_OK);
    return PREFERRED_UPLOAD_DIR;
  } catch {
    const fallback = path.join(DATA_DIR, 'uploads');
    fs.mkdirSync(fallback, { recursive: true });
    console.warn(`[bridge] 无法写入 ${PREFERRED_UPLOAD_DIR}，回退到 ${fallback}`);
    return fallback;
  }
}

const UPLOAD_DIR = resolveUploadDir();

// ---------------------------------------------------------------- 持久化

function loadJSON(name, fallback) {
  const file = path.join(DATA_DIR, name);
  try {
    return JSON.parse(fs.readFileSync(file, 'utf8'));
  } catch {
    return fallback;
  }
}

function saveJSON(name, value) {
  const file = path.join(DATA_DIR, name);
  const tmp = `${file}.tmp`;
  fs.writeFileSync(tmp, JSON.stringify(value, null, 2), { mode: 0o600 });
  fs.renameSync(tmp, file);
}

const state = {
  devices: loadJSON('devices.json', {}), // deviceId -> {deviceId, name, credential}
  secrets: loadJSON('secrets.json', {}), // {sessionSecret}
};

if (!state.secrets.sessionSecret) {
  state.secrets.sessionSecret = crypto.randomBytes(32).toString('hex');
  saveJSON('secrets.json', state.secrets);
}

const challenges = new Map(); // challengeId -> {challenge, kind, deviceId, expiresAt}

// ---------------------------------------------------------------- 工具

function b64urlEncode(input) {
  return Buffer.from(input).toString('base64url');
}

function signSession(payload) {
  const body = Buffer.from(JSON.stringify(payload)).toString('base64url');
  const sig = crypto
    .createHmac('sha256', state.secrets.sessionSecret)
    .update(body)
    .digest('base64url');
  return `${body}.${sig}`;
}

function verifySession(token) {
  if (typeof token !== 'string' || !token.includes('.')) return null;
  const [body, sig] = token.split('.');
  const expected = crypto
    .createHmac('sha256', state.secrets.sessionSecret)
    .update(body)
    .digest('base64url');
  const a = Buffer.from(sig || '');
  const b = Buffer.from(expected);
  if (a.length !== b.length || !crypto.timingSafeEqual(a, b)) return null;
  let payload;
  try {
    payload = JSON.parse(Buffer.from(body, 'base64url').toString('utf8'));
  } catch {
    return null;
  }
  if (payload.exp && payload.exp * 1000 < Date.now()) return null;
  return payload;
}

function issueSession(deviceId) {
  const now = Math.floor(Date.now() / 1000);
  const sessionToken = signSession({
    sub: deviceId,
    typ: 'session',
    iat: now,
    exp: now + SESSION_TTL_SECONDS,
  });
  const refreshToken = signSession({
    sub: deviceId,
    typ: 'refresh',
    iat: now,
    exp: now + REFRESH_TTL_SECONDS,
  });
  return { sessionToken, refreshToken, expiresIn: SESSION_TTL_SECONDS };
}

function newChallengeId() {
  return crypto.randomUUID();
}

function requireGatewayConfig() {
  try {
    const config = JSON.parse(fs.readFileSync(OPENCLAW_CONFIG, 'utf8'));
    const gateway = config.gateway || {};
    return {
      endpoint: `http://${process.env.GATEWAY_HOST || '127.0.0.1'}:${gateway.port || 18789}`,
      token: process.env.GATEWAY_TOKEN || gateway.auth?.token || gateway.auth?.password || '',
    };
  } catch {
    return { endpoint: 'http://127.0.0.1:18789', token: process.env.GATEWAY_TOKEN || '' };
  }
}

function authMiddleware(req, res, next) {
  const header = req.get('authorization') || '';
  const token = header.startsWith('Bearer ') ? header.slice(7) : '';
  const payload = verifySession(token);
  if (!payload || payload.typ !== 'session') {
    res.status(401).json({ error: { message: '会话无效或已过期', type: 'unauthorized' } });
    return;
  }
  req.deviceId = payload.sub;
  next();
}

// ---------------------------------------------------------------- WebAuthn 存储适配

function toSimpleWebAuthnCredential(record, forVerification = true) {
  const base = {
    id: record.credentialID,
    publicKey: Buffer.from(record.publicKey, 'base64'),
    counter: record.counter,
    transports: record.transports,
  };
  if (!forVerification) return base;
  return base;
}

// ---------------------------------------------------------------- 应用

const app = express();
app.disable('x-powered-by');
app.use(express.json({ limit: '1mb' }));

const upload = multer({
  storage: multer.diskStorage({
    destination: (_req, _file, cb) => cb(null, UPLOAD_DIR),
    filename: (_req, file, cb) => {
      const safe = path.basename(file.originalname).replace(/[^\w.\-一-龥]/g, '_');
      cb(null, `${Date.now()}-${crypto.randomUUID().slice(0, 8)}-${safe}`);
    },
  }),
  limits: { fileSize: 25 * 1024 * 1024, files: 1 },
});

app.get('/health', async (_req, res) => {
  const gateway = requireGatewayConfig();
  let reachable = false;
  try {
    const response = await fetch(`${gateway.endpoint}/health`, {
      signal: AbortSignal.timeout(2500),
    });
    reachable = response.ok;
  } catch {
    reachable = false;
  }
  res.json({
    ok: true,
    version: VERSION,
    gatewayReachable: reachable,
    gatewayEndpoint: gateway.endpoint,
    rpId: RP_ID || null,
  });
});

app.get('/.well-known/apple-app-site-association', (_req, res) => {
  // 上架/真机 Passkey 需要把此文件以 https://<RP_ID>/.well-known/... 暴露，
  // 并用 TEAMID.bundleId 替换下面的占位值。
  const teamId = process.env.APPLE_TEAM_ID || 'TEAMID';
  const bundleId = process.env.APP_BUNDLE_ID || 'com.openclaw.mobile';
  res.type('application/json').json({
    webcredentials: { apps: [`${teamId}.${bundleId}`] },
  });
});

// ---- 注册

app.post('/auth/register/options', async (req, res) => {
  if (!RP_ID) {
    res.status(400).json({ error: { message: '服务端未配置 RPX_ID（Passkey 域名）' } });
    return;
  }
  const deviceName = String(req.body?.deviceName || 'iPhone').slice(0, 64);
  const deviceId = crypto.randomUUID();
  const userId = crypto.randomBytes(16);
  const userName = `openclaw-${deviceId.slice(0, 8)}`;

  let options;
  try {
    options = await generateRegistrationOptions({
      rpName: RP_NAME,
      rpID: RP_ID,
      userID: userId,
      userName,
      userDisplayName: deviceName,
      timeout: CHALLENGE_TTL_MS,
      attestationType: 'none',
      excludeCredentials: [],
      authenticatorSelection: {
        residentKey: 'preferred',
        userVerification: 'preferred',
      },
    });
  } catch (error) {
    res.status(500).json({ error: { message: `生成注册挑战失败：${error.message}` } });
    return;
  }

  const challengeId = newChallengeId();
  challenges.set(challengeId, {
    challenge: options.challenge,
    kind: 'register',
    deviceId,
    deviceName,
    expiresAt: Date.now() + CHALLENGE_TTL_MS,
  });

  res.json({
    challengeId,
    rpId: options.rp.id,
    challenge: options.challenge,
    userId: b64urlEncode(userId),
    userName,
    displayName: deviceName,
    timeout: options.timeout,
    userVerification: options.authenticatorSelection?.userVerification,
    excludeCredentials: (options.excludeCredentials || []).map((c) => ({
      id: c.id,
      type: c.type,
      transports: c.transports,
    })),
  });
});

app.post('/auth/register/verify', async (req, res) => {
  const { challengeId, credential, deviceName } = req.body || {};
  const pending = challenges.get(challengeId);
  if (!pending || pending.kind !== 'register' || pending.expiresAt < Date.now()) {
    res.status(400).json({ error: { message: '注册挑战无效或已过期' } });
    return;
  }

  try {
    const verification = await verifyRegistrationResponse({
      response: credential,
      expectedChallenge: pending.challenge,
      expectedOrigin: ORIGIN || 'https://localhost',
      expectedRPID: RP_ID,
      requireUserVerification: false,
    });
    if (!verification.verified || !verification.registrationInfo) {
      throw new Error('注册校验未通过');
    }
    const info = verification.registrationInfo;
    const credentialID =
      info.credentialID instanceof Uint8Array
        ? b64urlEncode(info.credentialID)
        : Buffer.from(info.credentialID).toString('base64url');

    state.devices[pending.deviceId] = {
      deviceId: pending.deviceId,
      name: String(deviceName || pending.deviceName || 'iPhone').slice(0, 64),
      createdAt: new Date().toISOString(),
      credential: {
        credentialID,
        publicKey: Buffer.from(info.credentialPublicKey).toString('base64'),
        counter: info.counter || 0,
        transports: credential?.response?.transports || [],
      },
    };
    saveJSON('devices.json', state.devices);
    challenges.delete(challengeId);

    const session = issueSession(pending.deviceId);
    res.json({ deviceId: pending.deviceId, ...session });
  } catch (error) {
    res.status(400).json({ error: { message: `注册失败：${error.message}` } });
  }
});

// ---- 登录

app.post('/auth/login/options', (req, res) => {
  if (!RP_ID) {
    res.status(400).json({ error: { message: '服务端未配置 RPX_ID（Passkey 域名）' } });
    return;
  }
  const requested = req.body?.deviceId;
  const candidates = requested && state.devices[requested]
    ? [state.devices[requested]]
    : Object.values(state.devices);
  if (candidates.length === 0) {
    res.status(404).json({ error: { message: '未找到已注册设备，请先注册 Passkey' } });
    return;
  }
  const device = candidates[0];

  generateAuthenticationOptions({
    rpID: RP_ID,
    timeout: CHALLENGE_TTL_MS,
    userVerification: 'preferred',
    allowCredentials: candidates.map((item) => ({
      id: item.credential.credentialID,
      type: 'public-key',
      transports: item.credential.transports || [],
    })),
  })
    .then((options) => {
      const challengeId = newChallengeId();
      challenges.set(challengeId, {
        challenge: options.challenge,
        kind: 'login',
        deviceId: device.deviceId,
        expiresAt: Date.now() + CHALLENGE_TTL_MS,
      });
      res.json({
        challengeId,
        rpId: RP_ID,
        challenge: options.challenge,
        timeout: options.timeout,
        userVerification: 'preferred',
        allowCredentials: options.allowCredentials.map((c) => ({
          id: c.id,
          type: c.type,
          transports: c.transports,
        })),
      });
    })
    .catch((error) => {
      res.status(500).json({ error: { message: `生成登录挑战失败：${error.message}` } });
    });
});

app.post('/auth/login/verify', async (req, res) => {
  const { challengeId, credential } = req.body || {};
  const pending = challenges.get(challengeId);
  if (!pending || pending.kind !== 'login' || pending.expiresAt < Date.now()) {
    res.status(400).json({ error: { message: '登录挑战无效或已过期' } });
    return;
  }
  const device = state.devices[pending.deviceId];
  if (!device) {
    res.status(404).json({ error: { message: '设备记录不存在' } });
    return;
  }

  try {
    const verification = await verifyAuthenticationResponse({
      response: credential,
      expectedChallenge: pending.challenge,
      expectedOrigin: ORIGIN || 'https://localhost',
      expectedRPID: RP_ID,
      authenticator: {
        credentialID: Buffer.from(device.credential.credentialID, 'base64url'),
        credentialPublicKey: Buffer.from(device.credential.publicKey, 'base64'),
        counter: device.credential.counter,
      },
      requireUserVerification: false,
    });
    if (!verification.verified) throw new Error('断言校验未通过');

    device.credential.counter = verification.authenticationInfo.newCounter;
    saveJSON('devices.json', state.devices);
    challenges.delete(challengeId);

    const session = issueSession(device.deviceId);
    res.json({ deviceId: device.deviceId, ...session });
  } catch (error) {
    res.status(400).json({ error: { message: `登录失败：${error.message}` } });
  }
});

// ---- 续期

app.post('/auth/refresh', (req, res) => {
  const payload = verifySession(req.body?.refreshToken);
  if (!payload || payload.typ !== 'refresh' || !state.devices[payload.sub]) {
    res.status(401).json({ error: { message: '刷新令牌无效' } });
    return;
  }
  res.json({ deviceId: payload.sub, ...issueSession(payload.sub) });
});

// ---- 网关令牌

app.get('/gateway/token', authMiddleware, (req, res) => {
  const gateway = requireGatewayConfig();
  if (!gateway.token) {
    res.status(503).json({ error: { message: '未能从 openclaw.json 读取网关令牌' } });
    return;
  }
  res.set('Cache-Control', 'no-store');
  res.json({ token: gateway.token, expiresIn: 0, deviceId: req.deviceId });
});

// ---- 文件上传

app.post('/files', authMiddleware, upload.single('file'), (req, res) => {
  if (!req.file) {
    res.status(400).json({ error: { message: '缺少文件字段 file' } });
    return;
  }
  res.json({
    id: path.basename(req.file.filename),
    name: req.file.originalname,
    path: req.file.path,
    size: req.file.size,
    mimeType: req.file.mimetype,
  });
});

app.use((error, _req, res, _next) => {
  if (error?.code === 'LIMIT_FILE_SIZE') {
    res.status(413).json({ error: { message: '文件超过 25MB 上限' } });
    return;
  }
  res.status(500).json({ error: { message: error?.message || '服务内部错误' } });
});

app.listen(PORT, HOST, () => {
  const gateway = requireGatewayConfig();
  console.log(`[bridge] v${VERSION} listening on http://${HOST}:${PORT}`);
  console.log(`[bridge] gateway: ${gateway.endpoint} (token ${gateway.token ? '已读取' : '缺失'})`);
  console.log(`[bridge] uploads: ${UPLOAD_DIR}`);
  console.log(`[bridge] passkey RP: ${RP_ID || '未配置（设置 RPX_ID 后启用）'}`);
  if (!RP_ID) {
    console.log('[bridge] 未配置 RPX_ID 时仅可用于手动令牌模式与文件中转');
  }
});