import Foundation
import Network
import UIKit
import WebKit

// ============================================================================
// 离线兜底（补齐远程壳唯一缺的一条：断网冷启动不白屏，还能翻单 / 查价）
//
// 为什么不直接让离线页读 localStorage：
//   WKWebView.loadHTMLString(_:baseURL:) 注入的文档，在 iOS 上经常是 opaque origin，
//   localStorage 会抛 SecurityError；baseURL 只影响相对资源解析，并不保证同源。
//   所以这里不赌它：联网时由 Swift 在**真实页面上下文**把网页写好的快照抄进 App 沙盒，
//   断网时把这份数据内联进离线页。好处是即使 iOS 把网站缓存 / SW 全清了，
//   App 沙盒里仍有一份（只要没卸载 App），断网照样能看。
//
// 数据流：
//   联网加载成功 -> capture(from:) 读 st_cache_rows / st_cache_prices / st_offline_q /
//                   st_user_cache -> 写 Library/Application Support/mz_offline_snapshot.json
//   主文档加载失败 -> html(snapshot:) 生成自包含页面 -> loadHTMLString(baseURL: 线上域名)
//   网络恢复 -> NWPathMonitor / didBecomeActive / 页面「重新加载」按钮 -> 重新加载首页
//
// 边界（诚实说明）：离线页只做只读，不写 st_offline_q。
//   录单/改单仍依赖网页自带的离线队列（需 SW 缓存层在），乱写队列会造成重复提交。
// ============================================================================

// MARK: - 沙盒快照

struct MZSnapshot: Codable {
    var savedAt: String
    var rowsRaw: String
    var pricesRaw: String
    var queueRaw: String
    var userRaw: String
}

enum OfflineSnapshot {

    static let keys = ["st_cache_rows", "st_cache_prices", "st_offline_q", "st_user_cache"]

    private static var fileURL: URL = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory,
                                          in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("mz_offline_snapshot.json")
    }()

    static func read() -> MZSnapshot? {
        guard let d = try? Data(contentsOf: fileURL) else { return nil }
        return try? JSONDecoder().decode(MZSnapshot.self, from: d)
    }

    private static func write(_ s: MZSnapshot) {
        guard let d = try? JSONEncoder().encode(s) else { return }
        try? d.write(to: fileURL, options: .atomic)
    }

    // 在真实页面上下文里读 localStorage（这里 origin 正确，100% 可读）。
    // 只有 rows 非空才写盘，避免「刚打开还没拉到数据」时把旧快照覆盖成空的。
    static func capture(from web: WKWebView, completion: (() -> Void)? = nil) {
        let js = #"""
        (function(){
          function g(k){ try { return localStorage.getItem(k) || ''; } catch(e){ return ''; } }
          return JSON.stringify({
            rows:   g('st_cache_rows'),
            prices: g('st_cache_prices'),
            queue:  g('st_offline_q'),
            user:   g('st_user_cache')
          });
        })()
        """#
        web.evaluateJavaScript(js) { result, _ in
            defer { DispatchQueue.main.async { completion?() } }
            guard let s = result as? String,
                  let data = s.data(using: .utf8),
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            else { return }

            let rows = safeJSON(obj["rows"] as? String ?? "")
            guard !rows.isEmpty else { return }   // 没数据就不覆盖旧快照

            let snap = MZSnapshot(
                savedAt: ISO8601DateFormatter().string(from: Date()),
                rowsRaw: rows,
                pricesRaw: safeJSON(obj["prices"] as? String ?? ""),
                queueRaw: safeJSON(obj["queue"] as? String ?? ""),
                userRaw: safeJSON(obj["user"] as? String ?? "")
            )
            write(snap)
        }
    }

    // 只接受合法 JSON；顺手防 </script> 截断和 U+2028/2029 断行
    static func safeJSON(_ raw: String) -> String {
        guard !raw.isEmpty,
              let d = raw.data(using: .utf8),
              (try? JSONSerialization.jsonObject(with: d)) != nil else { return "" }
        return raw
            .replacingOccurrences(of: "</", with: "<\\/")
            .replacingOccurrences(of: "\u{2028}", with: "\\u2028")
            .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
    }

    private static func jsonOrNull(_ raw: String) -> String {
        return raw.isEmpty ? "null" : raw
    }

    static func jsString(_ s: String) -> String {
        var out = "\""
        for ch in s.unicodeScalars {
            switch ch.value {
            case 0x22: out += "\\\""
            case 0x5C: out += "\\\\"
            case 0x0A: out += "\\n"
            case 0x0D: out += "\\r"
            case 0x2028: out += "\\u2028"
            case 0x2029: out += "\\u2029"
            default:
                if ch.value < 0x20 { out += String(format: "\\u%04x", ch.value) }
                else { out.unicodeScalars.append(ch) }
            }
        }
        return out + "\""
    }

    // MARK: - 生成离线页

    static func html(snapshot: MZSnapshot?, homeURL: String) -> String {
        let s = snapshot
        let dataJS = """
        window.__MZ = {
          savedAt: \(jsString(s?.savedAt ?? "")),
          home:    \(jsString(homeURL)),
          rows:    \(jsonOrNull(s?.rowsRaw ?? "")),
          prices:  \(jsonOrNull(s?.pricesRaw ?? "")),
          queue:   \(jsonOrNull(s?.queueRaw ?? "")),
          user:    \(jsonOrNull(s?.userRaw ?? ""))
        };
        """
        return OfflinePage.head
            + "<script>\n" + dataJS + "\n" + OfflinePage.script + "\n</script>\n"
            + "</body></html>"
    }
}

// MARK: - 网络恢复监听（只在「断 -> 通」那一刻回调，避免启动时误重载）

final class MZNetworkMonitor {
    static let shared = MZNetworkMonitor()
    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "mz.network.monitor")
    private var lastSatisfied: Bool?
    private var started = false

    var onRecovered: (() -> Void)?

    func start() {
        guard !started else { return }
        started = true
        monitor.pathUpdateHandler = { [weak self] path in
            let ok = (path.status == .satisfied)
            DispatchQueue.main.async {
                guard let self = self else { return }
                let prev = self.lastSatisfied
                self.lastSatisfied = ok
                if ok, prev == false { self.onRecovered?() }
            }
        }
        monitor.start(queue: queue)
    }
}

// MARK: - 离线页 HTML（自包含，无外链、无网络请求）

enum OfflinePage {

    static let head = #"""
<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
<title>全品类回收统计 · 离线</title>
<style>
:root{
  --bg:#f2f3f5; --card:#fff; --text:#1c1f23; --muted:#7a8290; --line:#e4e7ec;
  --brand:#2f6fed; --warn:#b06a00; --warn-bg:#fff3d6; --bad:#d93025;
  --ok:#12805c; --chip:#eef1f6; --shadow:0 1px 3px rgba(20,30,50,.07);
}
@media (prefers-color-scheme: dark){
  :root{
    --bg:#15181c; --card:#1f2329; --text:#e9edf3; --muted:#98a1af; --line:#31363e;
    --brand:#6b9bff; --warn:#f0b74e; --warn-bg:#3a2d10; --bad:#ff8f88;
    --ok:#5fd0a4; --chip:#2a2f37; --shadow:0 1px 3px rgba(0,0,0,.3);
  }
}
*{box-sizing:border-box;-webkit-tap-highlight-color:transparent}
body{
  margin:0;background:var(--bg);color:var(--text);
  font:15px/1.55 -apple-system,BlinkMacSystemFont,"PingFang SC","Helvetica Neue",sans-serif;
  padding:0 0 calc(28px + env(safe-area-inset-bottom));
}
.top{
  position:sticky;top:0;z-index:9;background:var(--warn-bg);
  padding:calc(10px + env(safe-area-inset-top)) 16px 12px;
  border-bottom:1px solid var(--line);
}
.top-row{display:flex;align-items:center;gap:10px;flex-wrap:wrap}
.dot{width:9px;height:9px;border-radius:50%;background:var(--warn);flex:none}
.tt{font-weight:600;font-size:15px;color:var(--warn)}
.tsub{color:var(--muted);font-size:12px;margin-top:3px;line-height:1.45}
.spacer{flex:1}
.btn{
  border:0;border-radius:9px;background:var(--brand);color:#fff;
  font-size:14px;font-weight:600;padding:9px 16px;cursor:pointer;
}
.btn:active{opacity:.75}
.pending{
  display:none;margin-top:9px;background:rgba(217,48,37,.1);color:var(--bad);
  border-radius:8px;padding:8px 11px;font-size:13px;font-weight:600;
}
.stats{display:flex;gap:10px;padding:14px 16px 4px}
.stat{
  flex:1;background:var(--card);border-radius:12px;padding:12px 10px;
  box-shadow:var(--shadow);min-width:0;
}
.stat .k{font-size:11px;color:var(--muted);white-space:nowrap}
.stat .v{font-size:17px;font-weight:700;margin-top:4px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.tabs{display:flex;gap:8px;padding:12px 16px 4px}
.tab{
  padding:7px 16px;border-radius:20px;background:var(--chip);color:var(--muted);
  font-size:13px;font-weight:600;cursor:pointer;border:1px solid transparent;
}
.tab.on{background:var(--brand);color:#fff}
.search{margin:10px 16px 6px;position:relative}
.search input{
  width:100%;padding:11px 14px 11px 34px;border-radius:11px;border:1px solid var(--line);
  background:var(--card);color:var(--text);font-size:15px;outline:none;
}
.search input:focus{border-color:var(--brand)}
.search .ico{position:absolute;left:12px;top:50%;transform:translateY(-50%);color:var(--muted);font-size:15px}
.list{padding:6px 16px 0}
.card{
  background:var(--card);border-radius:13px;box-shadow:var(--shadow);
  padding:13px 14px;margin-bottom:10px;cursor:pointer;
}
.card .r1{display:flex;align-items:flex-start;gap:8px}
.no{font:600 14px/1.4 ui-monospace,SFMono-Regular,Menlo,monospace;word-break:break-all;flex:1}
.amt{font-weight:700;font-size:16px;white-space:nowrap}
.r2{display:flex;align-items:center;gap:7px;margin-top:7px;flex-wrap:wrap}
.tag{font-size:11px;padding:2px 8px;border-radius:6px;background:var(--chip);color:var(--muted);white-space:nowrap}
.tag.signed{background:rgba(18,128,92,.13);color:var(--ok)}
.tag.problem{background:rgba(217,48,37,.12);color:var(--bad)}
.tag.abn{background:rgba(217,48,37,.16);color:var(--bad);font-weight:600}
.tag.locker{background:rgba(176,106,0,.13);color:var(--warn)}
.tag.part{background:rgba(176,106,0,.13);color:var(--warn)}
.tag.open{background:rgba(47,111,237,.12);color:var(--brand)}
.who{color:var(--muted);font-size:13px}
.item{margin-top:8px;font-size:13px;color:var(--text);opacity:.85;word-break:break-all}
.foot{color:var(--muted);font-size:12px;margin-top:2px}
.subs{margin-top:6px;font:12px/1.7 ui-monospace,Menlo,monospace;color:var(--muted);word-break:break-all}
.subs div::before{content:'↳ ';color:var(--brand)}
.detail{display:none;margin-top:11px;padding-top:11px;border-top:1px dashed var(--line)}
.card.open .detail{display:block}
.kv{display:flex;gap:10px;font-size:13px;padding:3px 0}
.kv .k{color:var(--muted);width:66px;flex:none}
.kv .v{flex:1;word-break:break-all}
.traces{margin-top:9px}
.traces .tr{font-size:12px;color:var(--muted);padding:4px 0;border-left:2px solid var(--line);padding-left:9px}
.traces .tr b{color:var(--text);font-weight:500}
.price{padding:7px 0;border-bottom:1px solid var(--line);display:flex;gap:10px;align-items:baseline}
.price .pn{flex:1;word-break:break-all}
.price .pp{font-weight:700;color:var(--bad);white-space:nowrap}
.price .p2{font-size:12px;color:var(--muted);white-space:nowrap}
.price .hot{font-size:11px;color:var(--bad)}
.pgroup{font-size:12px;color:var(--muted);font-weight:600;margin:14px 0 2px}
.empty{text-align:center;color:var(--muted);padding:56px 24px;font-size:14px;line-height:1.8}
.empty .big{font-size:38px;display:block;margin-bottom:10px}
.note{
  margin:16px 16px 0;padding:11px 13px;border-radius:10px;
  background:var(--chip);color:var(--muted);font-size:12px;line-height:1.65;
}
</style>
</head>
<body>
<div class="top">
  <div class="top-row">
    <span class="dot"></span>
    <span class="tt">当前离线</span>
    <span class="spacer"></span>
    <button class="btn" id="btnRetry">重新加载</button>
  </div>
  <div class="tsub" id="sub"></div>
  <div class="pending" id="pending"></div>
</div>

<div class="stats" id="stats">
  <div class="stat"><div class="k">运单总数</div><div class="v" id="s1">—</div></div>
  <div class="stat"><div class="k">金额合计</div><div class="v" id="s2">—</div></div>
  <div class="stat"><div class="k">未结算余额</div><div class="v" id="s3">—</div></div>
</div>

<div class="tabs">
  <div class="tab on" data-tab="rows">运单</div>
  <div class="tab" data-tab="prices">回收价</div>
</div>
<div class="search"><span class="ico">⌕</span><input id="q" placeholder="搜单号 / 物品 / 客人 / 备注" autocomplete="off"></div>
<div class="list" id="list"></div>
<div class="note" id="note"></div>
"""#

    static let script = #"""
(function(){
  var MZ = window.__MZ || {};

  // 若这个 iOS 版本上 loadHTMLString 的 baseURL 真的给了同源，就优先用更新的缓存；
  // opaque origin 会抛 SecurityError，静默回退到 Swift 注入的沙盒副本。
  try {
    var lr = localStorage.getItem('st_cache_rows');
    if (lr) {
      var o = JSON.parse(lr);
      if (!MZ.rows || (o.ts && (!MZ.rows.ts || String(o.ts) > String(MZ.rows.ts || '')))) MZ.rows = o;
    }
    var lp = localStorage.getItem('st_cache_prices');
    if (lp) {
      var p = JSON.parse(lp);
      if (!MZ.prices || (String(p.ts || '') > String((MZ.prices && MZ.prices.ts) || ''))) MZ.prices = p;
    }
    var lq = localStorage.getItem('st_offline_q');
    if (lq) MZ.queue = JSON.parse(lq);
  } catch (e) {}

  var rows   = (MZ.rows && Array.isArray(MZ.rows.rows)) ? MZ.rows.rows : [];
  var prices = (MZ.prices && Array.isArray(MZ.prices.items)) ? MZ.prices.items : [];
  var queue  = Array.isArray(MZ.queue) ? MZ.queue : [];
  var tab = 'rows', kw = '';

  function esc(s){
    return String(s == null ? '' : s)
      .replace(/&/g,'&amp;').replace(/</g,'&lt;').replace(/>/g,'&gt;')
      .replace(/"/g,'&quot;').replace(/'/g,'&#39;');
  }
  function num(v){ var n = Number(v); return isFinite(n) ? n : 0; }
  function money(v){ return '¥' + num(v).toLocaleString('zh-CN',{minimumFractionDigits:2,maximumFractionDigits:2}); }
  function fmt(ts){
    if (!ts) return '—';
    var d = new Date(ts);
    if (isNaN(d.getTime())) return String(ts);
    // 与网页端一致：created_at 统一按东八区显示
    var s = new Date(d.getTime() + 8*3600*1000).toISOString();
    return s.slice(5,10).replace('-','/') + ' ' + s.slice(11,16);
  }
  // 三态结算口径：与网页 v225/v228 完全一致（必须带 deposit 标记）
  function isPart(r){
    return !!(r.settled && r.deposit && r.settle_amount != null && r.settle_amount !== ''
      && num(r.settle_amount) < num(r.amount) - 0.005);
  }
  function openAmt(r){ return isPart(r) ? num(r.amount) - num(r.settle_amount) : num(r.amount); }
  function isSettled(r){ return !!r.settled && !isPart(r); }
  function isPseudo(r){ return !/^[A-Za-z0-9]/.test(String(r.tracking_no || '')); }
  var STATUS = { transit:'在途', signed:'已签收', problem:'异常', pending:'待更新', locker:'快递柜' };
  function stLabel(r){
    if (r.abnormal) return '异常·未收到';
    if (isPseudo(r)) return '上门回收';
    return STATUS[r.status] || '待更新';
  }
  function stCls(r){
    if (r.abnormal) return 'abn';
    var s = r.status;
    if (s === 'signed') return 'signed';
    if (s === 'problem') return 'problem';
    if (s === 'locker') return 'locker';
    return '';
  }
  function items(r){
    var t = String(r.item_detail || '').replace(/\s+/g,' ').trim();
    if (!t) return '';
    return t.split(/\s*[,，、;；\/|+＋]\s*/).filter(Boolean).join(' / ');
  }
  function subs(r){
    var main = String(r.tracking_no || ''), out = [], seen = {};
    String(r.sub_nos || '').split(/[^A-Za-z0-9]+/).forEach(function(v){
      v = v.trim().toUpperCase();
      if (v.length < 8 || v === main.toUpperCase() || seen[v]) return;
      seen[v] = 1; out.push(v);
    });
    return out;
  }
  function traces(r){
    var t = r.traces;
    if (typeof t === 'string') { try { t = JSON.parse(t); } catch(e){ t = null; } }
    if (!Array.isArray(t)) return [];
    return t.map(function(x){
      return { time: x.time || x.ftime || x.date || '',
               ctx:  x.context || x.desc || x.status || x.content || '' };
    }).filter(function(x){ return x.time || x.ctx; });
  }

  // ---- 顶部信息 ----
  var ts = (MZ.rows && MZ.rows.ts) || MZ.savedAt || '';
  document.getElementById('sub').textContent = ts
    ? '显示的是上次联网时保存的数据（' + fmt(ts) + '），联网后自动恢复'
    : '尚未保存过数据：第一次使用需要先联网打开一次';
  var pd = document.getElementById('pending');
  if (queue.length) {
    pd.style.display = 'block';
    pd.textContent = '待同步 ' + queue.length + ' 条离线记录 · 联网后由网页自动补交';
  }
  document.getElementById('note').innerHTML =
    '离线页只提供<b>查看</b>：运单、金额、结算状态、物品、最近轨迹和回收价都是上次联网时的快照。<br>' +
    '离线期间<b>不能录单或修改</b>；联网后会自动回到最新版，待同步记录由网页自动补交。';

  // ---- 统计（金额合计 = 未结算 + 已结算，精确相等）----
  var total = 0, open = 0, closed = 0;
  rows.forEach(function(r){
    var a = num(r.amount);
    total += a;
    if (isPart(r)) { open += a - num(r.settle_amount); closed += num(r.settle_amount); }
    else if (isSettled(r)) { closed += a; }
    else { open += a; }
  });
  document.getElementById('s1').textContent = rows.length + ' 单';
  document.getElementById('s2').textContent = money(total);
  document.getElementById('s3').textContent = money(open);

  // ---- 渲染 ----
  function match(r){
    if (!kw) return true;
    var hay = [r.tracking_no, r.carrier_name, r.carrier, r.item_detail, r.note,
               r.sub_nos, r.prev_no, r.phone_tail].join(' ').toLowerCase();
    return hay.indexOf(kw) >= 0;
  }
  function renderRows(){
    var hit = rows.filter(match);
    if (!rows.length) {
      return '<div class="empty"><span class="big">📡</span>还没有保存过运单数据<br>联网打开一次 App 之后，断网这里就能翻单了</div>';
    }
    if (!hit.length) return '<div class="empty">没有匹配的运单</div>';
    return hit.map(function(r){
      var sub = subs(r);
      var tr = traces(r);
      var detail =
        '<div class="kv"><div class="k">物品</div><div class="v">' + esc(items(r) || '—') + '</div></div>' +
        '<div class="kv"><div class="k">结算</div><div class="v">' +
          (isPart(r) ? ('部分结算 · 已结 ' + money(r.settle_amount) + '，还差 ' + money(openAmt(r)))
                     : (isSettled(r) ? '已结算' : '未结算')) + '</div></div>' +
        '<div class="kv"><div class="k">结算金额</div><div class="v">' +
          (r.settle_amount == null ? '未填写（按金额计）' : money(r.settle_amount)) + '</div></div>' +
        '<div class="kv"><div class="k">状态</div><div class="v">' + esc(stLabel(r)) + '</div></div>' +
        '<div class="kv"><div class="k">备注</div><div class="v">' + esc(r.note || '—') + '</div></div>' +
        (r.last_trace ? '<div class="kv"><div class="k">最新轨迹</div><div class="v">' + esc(r.last_trace) + '</div></div>' : '') +
        (tr.length ? '<div class="traces">' + tr.slice(0,5).map(function(t){
          return '<div class="tr"><b>' + esc(t.time) + '</b> ' + esc(t.ctx) + '</div>';
        }).join('') + (tr.length > 5 ? '<div class="tr">…仅显示最近 5 段（快照已瘦身）</div>' : '') + '</div>' : '');
      return '<div class="card" data-no="' + esc(r.tracking_no) + '">' +
        '<div class="r1"><div class="no">' + esc(r.tracking_no || '（无单号）') + '</div>' +
        '<div class="amt">' + money(r.amount) + '</div></div>' +
        '<div class="r2">' +
          '<span class="tag ' + stCls(r) + '">' + esc(stLabel(r)) + '</span>' +
          '<span class="tag ' + (isPart(r) ? 'part' : (isSettled(r) ? 'signed' : 'open')) + '">' +
            (isPart(r) ? '部分结算' : (isSettled(r) ? '已结算' : '未结算')) + '</span>' +
          (r.deposit ? '<span class="tag">寄存</span>' : '') +
          '<span class="who">' + esc(r.carrier_name || r.carrier || '—') + '</span>' +
        '</div>' +
        (items(r) ? '<div class="item">' + esc(items(r)) + '</div>' : '') +
        (sub.length ? '<div class="subs">' + sub.map(function(s){ return '<div>' + esc(s) + '</div>'; }).join('') + '</div>' : '') +
        '<div class="foot">录入 ' + fmt(r.created_at) + (r.tracked_at ? ' · 更新 ' + fmt(r.tracked_at) : '') + '</div>' +
        '<div class="detail">' + detail + '</div>' +
      '</div>';
    }).join('');
  }
  function renderPrices(){
    var hit = prices.filter(function(p){
      if (!kw) return true;
      return [p.name, p.shop, p.source].join(' ').toLowerCase().indexOf(kw) >= 0;
    });
    if (!prices.length) return '<div class="empty">还没有保存过回收价数据<br>联网打开一次并进过「回收查价」即可</div>';
    if (!hit.length) return '<div class="empty">没有匹配的商品</div>';
    var groups = {}, order = [];
    hit.forEach(function(p){
      var k = p.shop || '吉尼';
      if (!groups[k]) { groups[k] = []; order.push(k); }
      groups[k].push(p);
    });
    // 吉尼排最前，与网页一致
    order.sort(function(a,b){ return a === '吉尼' ? -1 : (b === '吉尼' ? 1 : a.localeCompare(b,'zh')); });
    return order.map(function(k){
      return '<div class="pgroup">' + esc(k) + ' · ' + groups[k].length + ' 条</div>' +
        groups[k].map(function(p){
          var main = (p.price == null || p.price === '') ? '' : String(p.price);
          var sub  = (p.price2 == null || p.price2 === '') ? '' : String(p.price2);
          return '<div class="price"><div class="pn">' + esc(p.name || '') +
            (p.hot ? ' <span class="hot">昨出货</span>' : '') + '</div>' +
            (main ? '<div class="pp">' + esc(main) + '</div>' : '') +
            (sub ? '<div class="p2">代理 ' + esc(sub) + '</div>' : '') + '</div>';
        }).join('');
    }).join('');
  }
  function render(){
    document.getElementById('list').innerHTML = tab === 'rows' ? renderRows() : renderPrices();
    var cards = document.querySelectorAll('#list .card');
    for (var i = 0; i < cards.length; i++) {
      cards[i].addEventListener('click', function(){
        this.classList.toggle('open');
      });
      (function(el){
        var no = el.querySelector('.no');
        if (no) no.addEventListener('click', function(ev){
          ev.stopPropagation();
          try { window.webkit.messageHandlers.mzCopy.postMessage(el.getAttribute('data-no') || ''); } catch(e){}
        });
      })(cards[i]);
    }
  }

  document.getElementById('q').addEventListener('input', function(e){
    kw = String(e.target.value || '').trim().toLowerCase();
    render();
  });
  var tabs = document.querySelectorAll('.tab');
  for (var i = 0; i < tabs.length; i++) {
    tabs[i].addEventListener('click', function(){
      for (var j = 0; j < tabs.length; j++) tabs[j].classList.remove('on');
      this.classList.add('on');
      tab = this.getAttribute('data-tab');
      render();
    });
  }

  function retry(){
    try { window.webkit.messageHandlers.mzRetry.postMessage({}); }
    catch (e) { location.href = MZ.home || 'https://736918.top/'; }
  }
  document.getElementById('btnRetry').addEventListener('click', retry);
  window.addEventListener('online', function(){ setTimeout(retry, 600); });
  document.addEventListener('visibilitychange', function(){
    if (!document.hidden) setTimeout(retry, 400);
  });

  render();
})();
"""#
}
