// 本地调试服务器：在电脑浏览器里验证 PandaTv 移动端前端。
// 用法：node tools/dev-server.mjs [端口]
// 它复刻 entry/src/main/ets/net/LocalProxyServer.ets 的 HTTP 契约，
// 只用于调试前端，不参与鸿蒙打包。
import http from 'node:http';
import { readFile, stat } from 'node:fs/promises';
import { extname, join, normalize, resolve } from 'node:path';
import { randomBytes } from 'node:crypto';

const here = resolve(import.meta.dirname, '..');
const webRoot = resolve(process.argv[3] || join(here, '..', 'PandaTv', 'dist-mobile'));
const port = Number(process.argv[2] || 8787);
const token = 'devtoken';

const MIME = {
  '.html': 'text/html; charset=utf-8',
  '.js': 'application/javascript; charset=utf-8',
  '.mjs': 'application/javascript; charset=utf-8',
  '.css': 'text/css; charset=utf-8',
  '.json': 'application/json; charset=utf-8',
  '.svg': 'image/svg+xml',
  '.png': 'image/png',
  '.jpg': 'image/jpeg',
  '.jpeg': 'image/jpeg',
  '.webp': 'image/webp',
  '.woff2': 'font/woff2',
  '.woff': 'font/woff',
  '.ttf': 'font/ttf',
  '.tsv': 'text/tab-separated-values; charset=utf-8',
  '.m3u8': 'application/vnd.apple.mpegurl; charset=utf-8',
};

const DEFAULT_UA = 'Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Mobile Safari/537.36';
const playlists = new Map();
const storage = new Map();

function b64urlDecode(input) {
  if (!input) return '';
  const text = Buffer.from(input.replace(/-/g, '+').replace(/_/g, '/'), 'base64').toString('utf8');
  return text;
}

function cors(res) {
  res.setHeader('Access-Control-Allow-Origin', '*');
  res.setHeader('Access-Control-Allow-Methods', 'GET, POST, PUT, HEAD, OPTIONS');
  res.setHeader('Access-Control-Allow-Headers', 'Content-Type, X-Panda-Token, Range');
  res.setHeader('Access-Control-Expose-Headers', 'Content-Length, Content-Range, Accept-Ranges, X-Upstream-Status');
}

function readBody(req) {
  return new Promise((resolveBody, reject) => {
    const chunks = [];
    req.on('data', chunk => chunks.push(chunk));
    req.on('end', () => resolveBody(Buffer.concat(chunks)));
    req.on('error', reject);
  });
}

async function readJson(req) {
  const body = await readBody(req);
  return JSON.parse(body.toString('utf8'));
}

function json(res, status, value, headers = {}) {
  cors(res);
  res.writeHead(status, { 'Content-Type': 'application/json; charset=utf-8', 'Cache-Control': 'no-store', ...headers });
  res.end(JSON.stringify(value));
}

async function serveFetch(req, res) {
  let payload;
  try {
    payload = await readJson(req);
  } catch {
    cors(res);
    res.writeHead(400, { 'Content-Type': 'text/plain' });
    res.end('Invalid JSON');
    return;
  }
  const headers = {};
  for (const [key, value] of Object.entries(payload.headers || {})) headers[key] = String(value);
  headers['Accept-Encoding'] = 'identity';
  try {
    const upstream = await fetch(payload.url, {
      method: payload.method || 'GET',
      headers,
      body: payload.method === 'POST' ? (payload.body ?? '') : undefined,
      redirect: 'follow',
    });
    const bytes = Buffer.from(await upstream.arrayBuffer());
    const raw = {};
    upstream.headers.forEach((value, key) => { raw[key.toLowerCase()] = value; });
    cors(res);
    res.writeHead(200, {
      'Content-Type': 'application/octet-stream',
      'X-Upstream-Status': String(upstream.status),
      'X-Upstream-Url': upstream.url || payload.url,
      'X-Upstream-Headers': JSON.stringify(raw),
      'Cache-Control': 'no-store',
    });
    res.end(bytes);
  } catch (error) {
    cors(res);
    res.writeHead(200, {
      'Content-Type': 'text/plain; charset=utf-8',
      'X-Upstream-Status': '0',
      'X-Upstream-Url': payload.url,
      'Cache-Control': 'no-store',
    });
    res.end(String(error?.message || error));
  }
}

async function serveSegment(req, res, url) {
  const target = b64urlDecode(url.searchParams.get('u'));
  if (!/^https?:\/\//i.test(target)) {
    cors(res);
    res.writeHead(400, { 'Content-Type': 'text/plain' });
    res.end('Invalid segment URL');
    return;
  }
  const headers = { 'User-Agent': DEFAULT_UA, 'Accept-Encoding': 'identity' };
  const referer = b64urlDecode(url.searchParams.get('r'));
  if (referer) headers.Referer = referer;
  if (url.searchParams.get('a')) headers['User-Agent'] = b64urlDecode(url.searchParams.get('a'));
  if (req.headers.range) headers.Range = req.headers.range;

  try {
    const upstream = await fetch(target, { method: req.method === 'HEAD' ? 'HEAD' : 'GET', headers, redirect: 'follow' });
    cors(res);
    const outHeaders = {
      'Content-Type': upstream.headers.get('content-type') || 'video/mp2t',
      'Accept-Ranges': 'bytes',
      'Cache-Control': 'no-store',
    };
    const length = upstream.headers.get('content-length');
    if (length) outHeaders['Content-Length'] = length;
    const range = upstream.headers.get('content-range');
    if (range) outHeaders['Content-Range'] = range;
    res.writeHead(upstream.status, outHeaders);
    if (req.method === 'HEAD' || upstream.body == null) {
      res.end();
      return;
    }
    const reader = upstream.body.getReader();
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      res.write(Buffer.from(value));
    }
    res.end();
  } catch {
    cors(res);
    res.writeHead(502, { 'Content-Type': 'text/plain' });
    res.end('Upstream segment error');
  }
}

async function serveImage(req, res, url) {
  const target = b64urlDecode(url.searchParams.get('u'));
  if (!/^https?:\/\//i.test(target)) {
    res.writeHead(400, { 'Content-Type': 'text/plain' });
    res.end('Invalid image URL');
    return;
  }
  try {
    const upstream = await fetch(target, {
      headers: {
        Referer: 'https://movie.douban.com/',
        'User-Agent': DEFAULT_UA,
        Accept: 'image/webp,image/apng,image/*,*/*;q=0.8',
      },
    });
    const bytes = Buffer.from(await upstream.arrayBuffer());
    res.writeHead(upstream.status, {
      'Content-Type': upstream.headers.get('content-type') || 'image/jpeg',
      'Cache-Control': 'public, max-age=86400',
    });
    res.end(bytes);
  } catch {
    res.writeHead(502, { 'Content-Type': 'text/plain' });
    res.end('Bad Gateway');
  }
}

async function serveStatic(req, res, url) {
  let pathname = decodeURIComponent(url.pathname);
  if (pathname === '/') pathname = '/index.html';
  const clean = normalize(pathname).replace(/^([/\\])+/, '');
  if (clean.includes('..')) {
    res.writeHead(403, { 'Content-Type': 'text/plain' });
    res.end('Forbidden');
    return;
  }
  const file = join(webRoot, clean);
  try {
    const info = await stat(file);
    if (!info.isFile()) throw new Error('not a file');
    const bytes = await readFile(file);
    res.writeHead(200, {
      'Content-Type': MIME[extname(clean).toLowerCase()] || 'application/octet-stream',
      'Content-Length': bytes.length,
      'Cache-Control': clean.startsWith('assets/') ? 'public, max-age=31536000, immutable' : 'no-cache',
    });
    if (req.method === 'HEAD') {
      res.end();
      return;
    }
    res.end(bytes);
  } catch {
    res.writeHead(404, { 'Content-Type': 'text/plain' });
    res.end('Not Found');
  }
}

const server = http.createServer(async (req, res) => {
  const url = new URL(req.url, `http://127.0.0.1:${port}`);
  const path = url.pathname;

  if (req.method === 'OPTIONS') {
    cors(res);
    res.writeHead(204);
    res.end();
    return;
  }

  try {
    if (path === '/__panda/config.json') {
      json(res, 200, { token, platform: 'android', version: '1.2.7', arch: 'arm64', origin: `http://127.0.0.1:${port}` });
      return;
    }
    if (path === '/__panda/fetch' && req.method === 'POST') {
      if (req.headers['x-panda-token'] !== token) { res.writeHead(401); res.end('Unauthorized'); return; }
      await serveFetch(req, res);
      return;
    }
    if (path === `/__panda/img/${token}`) {
      await serveImage(req, res, url);
      return;
    }
    if (path === '/__panda/playlist' && req.method === 'POST') {
      if (req.headers['x-panda-token'] !== token) { res.writeHead(401); res.end('Unauthorized'); return; }
      const body = await readBody(req);
      const id = randomBytes(16).toString('hex');
      playlists.set(id, body.toString('utf8'));
      json(res, 200, { id });
      return;
    }
    if (path.startsWith(`/__panda/playlist/${token}/`)) {
      const id = path.slice(`/__panda/playlist/${token}/`.length).replace(/\.m3u8$/, '');
      const text = playlists.get(id);
      if (text == null) { res.writeHead(404); res.end('Not Found'); return; }
      cors(res);
      res.writeHead(200, { 'Content-Type': 'application/vnd.apple.mpegurl; charset=utf-8', 'Cache-Control': 'no-store' });
      res.end(text);
      return;
    }
    if (path === `/__panda/seg/${token}`) {
      await serveSegment(req, res, url);
      return;
    }
    if (path.startsWith('/__panda/storage/')) {
      if (req.headers['x-panda-token'] !== token) { res.writeHead(401); res.end('Unauthorized'); return; }
      const key = decodeURIComponent(path.slice('/__panda/storage/'.length));
      if (req.method === 'GET') {
        const value = storage.get(key);
        if (value == null) { res.writeHead(404); res.end(); return; }
        cors(res);
        res.writeHead(200, { 'Content-Type': 'application/json; charset=utf-8' });
        res.end(value);
        return;
      }
      if (req.method === 'PUT') {
        storage.set(key, (await readBody(req)).toString('utf8'));
        res.writeHead(204);
        res.end();
        return;
      }
    }
    if (path.startsWith('/__panda/native/') && req.method === 'POST') {
      console.log('[native]', path.slice('/__panda/native/'.length), (await readBody(req)).toString('utf8'));
      res.writeHead(204);
      res.end();
      return;
    }
    if (path.startsWith('/__panda/update/')) {
      json(res, 501, { status: 'unsupported' });
      return;
    }
    if (path.startsWith('/__panda/cast/')) {
      res.writeHead(400);
      res.end();
      return;
    }
    if (req.method === 'GET' || req.method === 'HEAD') {
      await serveStatic(req, res, url);
      return;
    }
    res.writeHead(404, { 'Content-Type': 'text/plain' });
    res.end('Not Found');
  } catch (error) {
    console.error('request failed', req.url, error);
    if (!res.headersSent) {
      res.writeHead(500, { 'Content-Type': 'text/plain' });
    }
    res.end('Internal Error');
  }
});

server.listen(port, '127.0.0.1', () => {
  console.log(`PandaTv dev server: http://127.0.0.1:${port}/`);
  console.log(`web root: ${webRoot}`);
});
