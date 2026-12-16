// WORKS 已改用排班通（2026-12-16）：每頁頂端提示新網址。舊系統只能看，寫入會被資料庫擋下。
(function () {
  var NEW = 'https://paibantong.vercel.app';
  var page = (location.pathname.split('/').pop() || 'index.html');
  var staff = page === '' || page === 'index.html';
  var q = new URLSearchParams(location.search), href;
  if (staff) {
    var n = new URLSearchParams({ c: 'cangkg93' }), j = q.get('join');
    if (j && /^[A-Za-z0-9_-]{1,64}$/.test(j)) n.set('join', j);
    href = NEW + '/staff?' + n.toString();
  } else {
    href = NEW + '/admin';
  }
  var bar = document.createElement('div');
  bar.id = 'moved-bar';
  bar.setAttribute('role', 'status');
  bar.style.cssText = 'box-sizing:border-box;width:100%;padding:12px 16px;background:#1d1c1a;color:#fff;font:15px/1.5 system-ui,-apple-system,"PingFang TC","Noto Sans TC",sans-serif;display:flex;flex-wrap:wrap;gap:8px 12px;align-items:center;justify-content:center;text-align:center';
  var t = document.createElement('span');
  t.textContent = staff ? '沃克思已改用新系統「排班通」，報名、簽到、看薪資請到新網址；這裡只能查看舊資料。'
    : '沃克思已改用「排班通」，這裡只能查看，不能再修改。';
  var a = document.createElement('a');
  a.href = href; a.textContent = staff ? '前往排班通' : '前往排班通後台';
  a.style.cssText = 'display:inline-block;min-height:44px;line-height:44px;padding:0 18px;border-radius:10px;background:#fff;color:#1d1c1a;font-weight:600;text-decoration:none;white-space:nowrap';
  bar.appendChild(t); bar.appendChild(a);
  var st = document.createElement('style');
  st.textContent = '@media print{#moved-bar{display:none!important}}';
  document.head.appendChild(st);
  var put = function () { if (!document.getElementById('moved-bar')) document.body.insertBefore(bar, document.body.firstChild); };
  if (document.body) put(); else document.addEventListener('DOMContentLoaded', put);
})();
