'use strict';
/*
 * CatPaw shell bootstrap: runs inside embedded NodeMobile.
 * argv: [node, bootstrap.js, dataDir, bundleDir, port]
 * Sets up the host contract the CatPaw bundle expects
 * (globalThis.catServerFactory / catDartServerPort), then starts it.
 *
 * Recovery: NodeMobile can only start once per process, so service
 * recovery happens here at bundle level:
 * - listen failure (port taken / socket invalid after backgrounding)
 *   retries on a random port and writes the real port to port.txt;
 * - Dart writes restart.request when health checks fail; we poll it
 *   and re-run bundle.start() (merged bundle stops its old server).
 */
const http = require('http');
const fs = require('fs');
const path = require('path');

const dataDir = path.resolve(process.argv[2] || '.');
const bundleDir = path.resolve(process.argv[3] || '.');
const port = process.argv[4] || '9978';

try { fs.mkdirSync(dataDir, { recursive: true }); } catch (e) {}
process.env.NODE_PATH = dataDir;
process.env.DEV_HTTP_PORT = String(port);
process.chdir(dataDir);

const portFile = path.join(dataDir, 'port.txt');
// 运行日志：console 输出落盘 node.log，壳子日志页增量回读。
// 上限约 512KB，超限截断保留后半，防爆存储。
const nodeLogFile = path.join(dataDir, 'node.log');
let nodeLogBytes = 0;
try { nodeLogBytes = fs.statSync(nodeLogFile).size; } catch (e) {}
function writeNodeLog(level, args) {
  try {
    let msg = args.map((a) => {
      if (a instanceof Error) return a.stack || a.message;
      if (typeof a === 'string') return a;
      try { return JSON.stringify(a); } catch (e) { return String(a); }
    }).join(' ');
    // 网盘登录失效(401)是用户要重新扫码，不是 BUG：降 WARN 只留一行
    if (msg.includes('登录状态失效') || msg.includes('重新配置 Cookie')) {
      level = 'WARN';
      msg = '[fastify] 网盘登录失效，需重新扫码登录';
    }
    const d = new Date();
    const two = (n) => String(n).padStart(2, '0');
    const line = '[' + two(d.getHours()) + ':' + two(d.getMinutes()) + ':' +
      two(d.getSeconds()) + '][' + level + '] ' +
      msg.slice(0, 2000).replace(/\n/g, '\\n') + '\n';
    fs.appendFileSync(nodeLogFile, line);
    nodeLogBytes += Buffer.byteLength(line);
    if (nodeLogBytes > 512 * 1024) {
      const keep = fs.readFileSync(nodeLogFile).slice(-256 * 1024);
      fs.writeFileSync(nodeLogFile, keep);
      nodeLogBytes = keep.length;
    }
  } catch (e) {}
}
for (const [fn, level] of [['log', 'INFO'], ['info', 'INFO'],
    ['warn', 'WARN'], ['error', 'ERROR'], ['debug', 'DEBUG']]) {
  const orig = console[fn].bind(console);
  console[fn] = (...args) => { writeNodeLog(level, args); orig(...args); };
}
const restartFile = path.join(dataDir, 'restart.request');

let bundle = null;
let starting = false;
let lastRestartAt = 0;
let loadedBundleDir = '';
let loadedBundleMtime = 0;
// Dart writes the active subscription's bundle dir here before a restart,
// so switching subscriptions really loads the other package.
const bundlePathFile = path.join(dataDir, 'bundle-path.txt');
// Cookie/token 随订阅同步：Dart 写当前订阅独立数据目录，
// 启动/重启时切 cwd 与 NODE_PATH，切回恢复各自登录态。
const dataPathFile = path.join(dataDir, 'data-path.txt');
let loadedDataDir = '';
function activeDataDir() {
  try {
    const v = fs.readFileSync(dataPathFile, 'utf8').trim();
    if (v) { fs.mkdirSync(v, { recursive: true }); return v; }
  } catch (e) {}
  return dataDir;
}
function activeBundleDir() {
  try {
    const v = fs.readFileSync(bundlePathFile, 'utf8').trim();
    if (v && fs.existsSync(path.join(v, 'index.js'))) return v;
  } catch (e) {}
  return bundleDir;
}

globalThis.catServerFactory = (handle) => {
  const server = http.createServer((req, res) => handle(req, res));
  let listenArgs = null;
  const origListen = server.listen.bind(server);
  server.listen = (...args) => {
    listenArgs = args;
    return origListen(...args);
  };
  server.on('listening', () => {
    try {
      const addr = server.address();
      console.log('[shell] node listening on ' + (addr && addr.port));
      if (addr && addr.port) fs.writeFileSync(portFile, String(addr.port));
    } catch (e) {}
  });
  server.on('error', (e) => {
    console.error('[shell] server error', e && e.message);
    // Port taken or socket died (e.g. after long backgrounding):
    // re-listen on a random port; Dart syncs via port.txt.
    if (!server.listening && listenArgs) {
      const cb = listenArgs.find((a) => typeof a === 'function');
      setTimeout(() => {
        try { origListen({ port: 0, host: '127.0.0.1' }, cb); } catch (err) {
          console.error('[shell] re-listen failed', err && err.message);
        }
      }, 500);
    }
  });
  return server;
};
globalThis.catDartServerPort = () => 0;

async function startBundle() {
  if (starting) return;
  starting = true;
  try {
    const dir = activeBundleDir();
    const subData = activeDataDir();
    const dataChanged = loadedDataDir !== '' && subData !== loadedDataDir;
    if (subData !== loadedDataDir) {
      process.env.NODE_PATH = subData;
      try { process.chdir(subData); } catch (e) {}
      loadedDataDir = subData;
    }
    const indexPath = path.join(dir, 'index.js');
    let mtime = 0;
    try { mtime = fs.statSync(indexPath).mtimeMs; } catch (e) {}
    if (bundle && (dir !== loadedBundleDir || mtime !== loadedBundleMtime || dataChanged)) {
      // Subscription switched or package updated: drop cached modules
      // from both bundle dirs so the new package actually loads.
      for (const k of Object.keys(require.cache)) {
        if (k.startsWith(dir) || (loadedBundleDir && k.startsWith(loadedBundleDir))) {
          delete require.cache[k];
        }
      }
      bundle = null;
    }
    const configPath = path.join(dir, 'index.config.js');
    let config = {};
    try {
      delete require.cache[require.resolve(configPath)];
      const cfg = require(configPath);
      config = (cfg && cfg.default) || cfg || {};
    } catch (e) {
      console.error('[shell] config load failed, using {}', e && e.message);
    }
    if (!bundle) {
      bundle = require(indexPath);
      loadedBundleDir = dir;
      loadedBundleMtime = mtime;
    }
    if (!bundle || typeof bundle.start !== 'function') {
      throw new Error('bundle does not export start()');
    }
    // Merged bundle start() stops its previous server first.
    await bundle.start(config);
    console.log('[shell] bundle started');
  } finally {
    starting = false;
  }
}

async function restartBundle(reason) {
  const now = Date.now();
  if (starting || now - lastRestartAt < 5000) return;
  lastRestartAt = now;
  console.log('[shell] restarting bundle:', reason);
  try {
    if (bundle && typeof bundle.stop === 'function') {
      await Promise.race([
        Promise.resolve(bundle.stop()).catch(() => {}),
        new Promise((r) => setTimeout(r, 3000)),
      ]);
    }
  } catch (e) {}
  try {
    await startBundle();
  } catch (e) {
    console.error('[shell] restart failed', e && e.stack || e);
    try {
      fs.writeFileSync(path.join(dataDir, 'node-error.txt'), String(e && e.stack || e));
    } catch (_) {}
  }
}

// Poll Dart's restart request flag.
let lastRestartMtime = 0;
try { lastRestartMtime = fs.statSync(restartFile).mtimeMs; } catch (e) {}
setInterval(() => {
  try {
    const m = fs.statSync(restartFile).mtimeMs;
    if (m > lastRestartMtime) {
      lastRestartMtime = m;
      restartBundle('dart-request');
    }
  } catch (e) {}
}, 1500);

process.on('uncaughtException', (e) => {
  console.error('[shell] uncaughtException', e && e.stack || e);
});
process.on('unhandledRejection', (e) => {
  const stack = String(e && e.stack || e);
  // iOS NodeMobile 没有 WebAssembly，undici 加载必失败；源包已切换
  // node-fetch，这个 rejection 无害，降为一行警告别刷 ERROR 栈。
  if (stack.includes('WebAssembly is not defined') && stack.includes('undici')) {
    console.warn('[shell] undici 不可用(iOS 无 WebAssembly)，已忽略，请求走 node-fetch');
    return;
  }
  console.error('[shell] unhandledRejection', stack);
});
process.on('warning', (w) => {
  // ES module 提示等 Node 警告每个蜘蛛刷一条，合并成一行警告
  console.warn('[shell] node warning:', String(w && w.message || w).slice(0, 160));
});

startBundle().catch((e) => {
  console.error('[shell] start failed', e && e.stack || e);
  try {
    fs.writeFileSync(path.join(dataDir, 'node-error.txt'), String(e && e.stack || e));
  } catch (_) {}
});
