// 手機版面檢查：node tests/mobile-layout.mjs
// 1. 靜態檢查：全頁或全螢幕畫面不能「寫死一個螢幕高再置中」（內容一長，頂端就被推出畫面、捲不回去）。
// 2. 實際打開：本機伺服器提供 web/，把連線換成假資料（大量名單、長文字），用無頭瀏覽器以 320、375 寬度打開，
//    檢查：不能橫向超出、捲到頂端時沒有內容在畫面上方外面、確認視窗內容太長能捲到最下面的按鈕。
// 不連正式資料庫、不需要登入。無頭瀏覽器：環境變數 CHROME，或 Playwright 快取裡的 chrome-headless-shell。
// WEB_DIR 可指定別的網頁資料夾（用來確認舊版會被抓到）。
import { createServer } from 'node:http';
import { readFile, readdir, mkdtemp, realpath } from 'node:fs/promises';
import { existsSync, readdirSync } from 'node:fs';
import { execFile } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { dirname, join, extname, sep } from 'node:path';
import { homedir, tmpdir } from 'node:os';

const web = await realpath(process.env.WEB_DIR || join(dirname(fileURLToPath(import.meta.url)), '..', 'web'));
let fails = 0;
const fail = (m) => { fails++; console.log('FAIL ' + m); };
const pass = (m) => console.log('ok   ' + m);

// ---------- 1. 靜態檢查 ----------
const fixedH = /(^|;)\s*height:\s*(100(%|vh|dvh|svh|lvh)|calc\(\s*100(%|vh|dvh|svh|lvh))/;
const scrolls = (b) => /overflow(-y)?:\s*(auto|scroll)/.test(b);
const centered = (b) => /justify-content:\s*center/.test(b) || /place-(content|items):\s*center/.test(b);
for (const f of (await readdir(web)).filter((n) => n.endsWith('.html'))) {
  const html = await readFile(join(web, f), 'utf8');
  const css = (html.match(/<style>([\s\S]*?)<\/style>/g) || []).join('\n').replace(/\/\*[\s\S]*?\*\//g, '');
  const rules = [...css.matchAll(/([^{}]+)\{([^{}]*)\}/g)].map((m) => ({ sels: m[1].split(',').map((x) => x.trim()), body: m[2] }));
  const bodyFixed = rules.some((r) => r.sels.includes('body') && fixedH.test(r.body));
  const bodyCenter = rules.some((r) => r.sels.includes('body') && centered(r.body));
  if (bodyFixed && bodyCenter) fail(`${f}：body 寫死一個螢幕高又垂直置中，內容長時頂端會被推出畫面`);
  else pass(`${f}：body 沒有寫死高度再置中`);
  for (const r of rules) {
    const full = /position:\s*fixed/.test(r.body) && (/inset:\s*0/.test(r.body) || (/top:\s*0/.test(r.body) && /bottom:\s*0/.test(r.body)));
    if (full && centered(r.body) && !scrolls(r.body)) fail(`${f}：${r.sels.join(',')} 全螢幕置中但不能捲動，內容長時會被切掉`);
    // 一般全頁容器（不只 body）：寫死一個螢幕高又置中、自己不能捲
    else if (!r.sels.includes('body') && !r.sels.includes('html') && fixedH.test(r.body) && centered(r.body) && !scrolls(r.body))
      fail(`${f}：${r.sels.join(',')} 寫死一個螢幕高又置中，內容長時頂端會被推出畫面（改用 min-height）`);
  }
}

// ---------- 2. 實際打開 ----------
const cache = process.env.PLAYWRIGHT_BROWSERS_PATH || join(homedir(), process.platform === 'darwin' ? 'Library/Caches/ms-playwright' : process.platform === 'win32' ? 'AppData/Local/ms-playwright' : '.cache/ms-playwright');
const shells = existsSync(cache) ? readdirSync(cache).filter((d) => d.startsWith('chromium_headless_shell-')).sort().reverse()
  .flatMap((d) => { try { return readdirSync(join(cache, d)).filter((x) => x.startsWith('chrome-headless-shell-')).map((x) => join(cache, d, x, process.platform === 'win32' ? 'chrome-headless-shell.exe' : 'chrome-headless-shell')); } catch { return []; } }) : [];
const chrome = process.env.CHROME || [...shells, '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome'].find((p) => existsSync(p));

const ROWS = 60;
const roster = Array.from({ length: ROWS }, (_, i) => ({
  name: '測試人員名字很長很長很長' + i, sched: '06:00–13:00、13:00–19:00、19:00–23:59', in: '05:4' + (i % 10), out: i % 3 ? '' : '19:0' + (i % 10), state: ['none', 'in', 'done'][i % 3],
}));
const fixtures = {
  payroll_share_checkin_code: { ok: true, event: '測試活動名稱很長很長很長很長很長很長很長很長很長很長（總決賽）', start_date: '2026-12-11', end_date: '2026-12-12', code: 'TESTCODE', refresh_in: 60, expires_at: '2026-12-14T00:00:00+08:00' },
  payroll_share_roster: { ok: true, rows: roster },
};

// 注入在每一頁最前面：假連線＋版面量測（結果寫進 <pre id="__layout">，讓 --dump-dom 帶出來）
const stub = `<script>
(() => {
  const fx = ${JSON.stringify(fixtures)};
  window.fetch = async (url) => {
    const name = String(url).split('/rpc/')[1] || '';
    return new Response(JSON.stringify(fx[name] || { ok: false, error: 'stub' }), { status: 200, headers: { 'Content-Type': 'application/json' } });
  };
  XMLHttpRequest.prototype.open = () => { throw new Error('XHR 不允許'); };
  window.qrcode = () => ({ addData() {}, make() {}, createSvgTag: () => '<svg viewBox="0 0 10 10"><rect width="10" height="10"/></svg>' });
  // 設計上可以橫向捲動的區域（導覽列、表格框）裡的元素不算超出
  const inHScroll = (e) => { for (let p = e.parentElement; p && p !== document.body; p = p.parentElement) { const o = getComputedStyle(p).overflowX; if (o === 'auto' || o === 'scroll') return true; } return false; };
  const shown = (e) => { const s = getComputedStyle(e); return s.visibility !== 'hidden' && s.opacity !== '0' && s.display !== 'none'; };
  setTimeout(() => {
    const W = innerWidth, H = innerHeight, out = { pageWide: document.documentElement.scrollWidth > W + 1, W, H, rows: (document.body.textContent.match(/測試人員名字很長很長很長/g) || []).length, wide: [], above: [], dialog: null };
    scrollTo(0, 0);
    for (const e of document.querySelectorAll('body *')) {
      const r = e.getBoundingClientRect();
      if (!r.width || !r.height || !shown(e)) continue;
      if ((r.right > W + 1 || r.left < -1) && !inHScroll(e)) out.wide.push(e.tagName + '.' + e.className);
      if (r.top + scrollY < -1) out.above.push(e.tagName + '.' + e.className);
    }
    // 確認視窗：用頁面自己的 .ncfm 樣式放一個很長的內容，量得到最下面的按鈕
    if (document.querySelector('style') && /\\.ncfm\\{/.test([...document.querySelectorAll('style')].map((s) => s.textContent).join(''))) {
      const box = document.createElement('div'); box.className = 'ncfm';
      box.innerHTML = '<div class="ncfm-card card pad"><b>標題</b>' + Array.from({ length: 50 }, (_, i) => '<p>第' + i + '行 很長的說明文字很長的說明文字很長的說明文字</p>').join('') + '<button id="__last">確定</button></div>';
      document.body.appendChild(box);
      const c0 = box.querySelector('.ncfm-card').getBoundingClientRect(), top0 = c0.top, fit0 = c0.left >= -1 && c0.right <= W + 1;
      box.scrollTop = 1e6;
      const b = box.querySelector('#__last').getBoundingClientRect();
      box.innerHTML = '<div class="ncfm-card card pad"><b>短</b><button>確定</button></div>';
      const c = box.querySelector('.ncfm-card').getBoundingClientRect();
      out.dialog = { fits: fit0 && c.left >= -1 && c.right <= W + 1, topVisible: top0 >= 0, bottomReachable: b.bottom <= H + 1 && b.top >= 0, shortCentered: Math.abs((c.top + c.bottom) / 2 - H / 2) < 3 };
      box.remove();
    }
    const pre = document.createElement('pre'); pre.id = '__layout'; pre.textContent = JSON.stringify(out); document.body.appendChild(pre);
  }, 2500);
})();
</script>`;

const types = { '.html': 'text/html; charset=utf-8', '.js': 'text/javascript', '.css': 'text/css', '.svg': 'image/svg+xml', '.json': 'application/json' };
const server = createServer(async (req, res) => {
  try {
    const rel = decodeURIComponent(new URL(req.url, 'http://x').pathname).replace(/^\/+/, '') || 'index.html';
    const file = await realpath(join(web, rel));
    if (!file.startsWith(web + sep)) { res.writeHead(403); return res.end(); }
    let body = await readFile(file);
    if (extname(file) === '.html') {
      body = body.toString('utf8')
        .replace(/<script src="https?:\/\/[^>]*><\/script>/g, '')
        .replace(/<link[^>]*href="https?:\/\/[^>]*>/g, '')
        .replace(/<head>/, '<head>' + stub);
    }
    res.writeHead(200, { 'Content-Type': types[extname(file)] || 'application/octet-stream' });
    res.end(body);
  } catch { res.writeHead(404); res.end(); }
});
await new Promise((r) => server.listen(0, '127.0.0.1', r));
const base = `http://127.0.0.1:${server.address().port}/`;

const run = async (url, w) => {
  const profile = await mkdtemp(join(tmpdir(), 'mobile-layout-'));
  return new Promise((resolve) => {
    execFile(chrome, ['--headless', '--disable-gpu', '--no-sandbox', `--user-data-dir=${profile}`, `--window-size=${w},800`, '--hide-scrollbars', '--virtual-time-budget=6000', '--dump-dom', url],
      { timeout: 60000, maxBuffer: 20 * 1024 * 1024 }, (err, stdout) => {
        const m = String(stdout || '').match(/<pre id="__layout">([^<]*)<\/pre>/);
        resolve(m ? JSON.parse(m[1].replace(/&quot;/g, '"').replace(/&lt;/g, '<').replace(/&gt;/g, '>').replace(/&amp;/g, '&')) : { error: err ? err.message : '沒有量測結果' });
      });
  });
};

const pages = [
  ['qr.html#s=' + 'a'.repeat(48), '簽到 QR 頁（60 人名單）', { rows: ROWS }],
  ['index.html', '工讀生登入頁', {}],
  ['admin.html', '後台登入頁＋確認視窗', { dialog: true }],
];
if (!chrome) fail('找不到無頭瀏覽器（設定環境變數 CHROME）');
else {
  for (const [p, label, want] of pages) for (const w of [320, 375]) {
    const r = await run(base + p, w);
    const tag = `${label} ${w}px`;
    if (r.error) { fail(`${tag}：${r.error}`); continue; }
    const bad = [];
    if (r.W !== w) bad.push(`瀏覽器寬度是 ${r.W} 不是 ${w}，這次量測不算`);
    if (want.rows && r.rows < want.rows) bad.push(`假資料沒有顯示出來（只看到 ${r.rows} 人）`);
    if (r.pageWide) bad.push('整頁可以左右滑（有東西撐出畫面寬度）');
    if (r.wide.length) bad.push('橫向超出畫面：' + r.wide.slice(0, 3).join('、'));
    if (r.above.length) bad.push('有內容在畫面上方外面、捲不到：' + r.above.slice(0, 3).join('、'));
    if (want.dialog) {
      if (!r.dialog) bad.push('沒有量到確認視窗');
      else {
        if (!r.dialog.fits) bad.push('確認視窗比螢幕寬');
        if (!r.dialog.topVisible) bad.push('確認視窗內容長時，頂端被推出畫面');
        if (!r.dialog.bottomReachable) bad.push('確認視窗內容長時，捲不到最下面的按鈕');
        if (!r.dialog.shortCentered) bad.push('確認視窗內容短時沒有置中');
      }
    }
    bad.length ? fail(`${tag}：${bad.join('；')}`) : pass(tag);
  }
}
server.close();
console.log(fails ? `FAIL ${fails} 項` : 'PASS 手機版面檢查全部通過');
process.exit(fails ? 1 : 0);
