'use strict';
// Mock CatPaw bundle for local bootstrap/interface verification only.
const http = require('http');
let server = null;
async function start(config) {
  const handle = (req, res) => {
    let body = '';
    req.on('data', (c) => (body += c));
    req.on('end', () => {
      res.setHeader('content-type', 'application/json');
      const url = req.url;
      if (url === '/config') {
        res.end(JSON.stringify({
          homePageUrl: '/homepage',
          video: { sites: [{ key: 'nodejs_mock', name: 'Mock站', type: 3, api: '/spider/mock/3' }] },
        }));
      } else if (url.endsWith('/home')) {
        res.end(JSON.stringify({ class: [{ type_id: '1', type_name: '电影' }], list: [] }));
      } else if (url.endsWith('/category')) {
        res.end(JSON.stringify({ list: [{ vod_id: 'v1', vod_name: '测试片', vod_pic: '', vod_remarks: 'HD' }] }));
      } else if (url.endsWith('/detail')) {
        res.end(JSON.stringify({ list: [{ vod_id: 'v1', vod_name: '测试片', vod_play_from: '线1', vod_play_url: '第1集$ep1#第2集$ep2' }] }));
      } else if (url.endsWith('/play')) {
        res.end(JSON.stringify({ parse: 0, url: 'https://example.com/a.m3u8', header: { 'User-Agent': 'x' } }));
      } else if (url === '/check') {
        res.end(JSON.stringify({ run: true }));
      } else {
        res.end(JSON.stringify({ ok: true, echo: body ? JSON.parse(body) : null }));
      }
    });
  };
  server = globalThis.catServerFactory(handle);
  await new Promise((resolve) =>
    server.listen({ port: Number(process.env.DEV_HTTP_PORT || 0), host: '127.0.0.1' }, resolve));
  return server;
}
async function stop() { if (server) server.close(); }
module.exports = { start, stop };
