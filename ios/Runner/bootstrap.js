'use strict';
/*
 * CatPaw shell bootstrap: runs inside embedded NodeMobile.
 * argv: [node, bootstrap.js, dataDir, bundleDir, port]
 * Sets up the host contract the CatPaw bundle expects
 * (globalThis.catServerFactory / catDartServerPort), then starts it.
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

globalThis.catServerFactory = (handle) => {
  const server = http.createServer((req, res) => handle(req, res));
  server.on('listening', () => {
    try {
      const addr = server.address();
      console.log('[shell] node listening on ' + (addr && addr.port));
      fs.writeFileSync(path.join(dataDir, 'port.txt'), String(addr.port));
    } catch (e) {}
  });
  server.on('error', (e) => console.error('[shell] server error', e && e.message));
  return server;
};
globalThis.catDartServerPort = () => 0;

process.on('uncaughtException', (e) => {
  console.error('[shell] uncaughtException', e && e.stack || e);
});
process.on('unhandledRejection', (e) => {
  console.error('[shell] unhandledRejection', e && e.stack || e);
});

async function main() {
  const indexPath = path.join(bundleDir, 'index.js');
  const configPath = path.join(bundleDir, 'index.config.js');
  let config = {};
  try {
    const cfg = require(configPath);
    config = (cfg && cfg.default) || cfg || {};
  } catch (e) {
    console.error('[shell] config load failed, using {}', e && e.message);
  }
  const bundle = require(indexPath);
  if (!bundle || typeof bundle.start !== 'function') {
    throw new Error('bundle does not export start()');
  }
  await bundle.start(config);
  console.log('[shell] bundle started');
}

main().catch((e) => {
  console.error('[shell] start failed', e && e.stack || e);
  try {
    fs.writeFileSync(path.join(dataDir, 'node-error.txt'), String(e && e.stack || e));
  } catch (_) {}
});
