// 备份恢复整理 —— KSU WebUI（冻结 / 备份 / 恢复 / 桌面整理）
// 现代管理器：只用 globalThis.ksu.exec（直接返回），所有输出走「base64 单行」回传
(async () => {
'use strict';

const $ = (id) => document.getElementById(id);

function showErr(msg) {
  try { setStats('statsFreeze', '出错：' + msg); log('[错误] ' + msg); } catch (e) { }
}
window.addEventListener('error', (e) => showErr((e && e.message) || '脚本错误'));
window.addEventListener('unhandledrejection', (e) => showErr(String((e && e.reason && (e.reason.message || e.reason)) || 'Promise 错误')));

// ---------- 桥接 ----------
const KSU = (typeof globalThis !== 'undefined' && globalThis.ksu) ||
  (typeof window !== 'undefined' && window.ksu) || null;
const HAS_BRIDGE = !!(KSU && typeof KSU.exec === 'function');

function toast(msg) {
  try { if (KSU && typeof KSU.toast === 'function') { KSU.toast(String(msg)); return; } } catch (e) { }
  log('· ' + msg);
}

function normExec(r) {
  if (r == null) return null;
  if (typeof r === 'string') return { errno: 0, stdout: r, stderr: '' };
  return { errno: r.errno == null ? 0 : r.errno, stdout: r.stdout || '', stderr: r.stderr || '' };
}

function execRaw(cmd) {
  return new Promise((resolve) => {
    if (!HAS_BRIDGE) { resolve(null); return; }
    try {
      const r = KSU.exec(cmd);
      if (r && typeof r.then === 'function') r.then((v) => resolve(normExec(v))).catch(() => resolve(null));
      else resolve(normExec(r));
    } catch (e) { resolve(null); }
    setTimeout(() => resolve(null), 120000);   // 兜底，避免长任务把页面挂死
  });
}

function b64dec(s) {
  const raw = String(s || '').replace(/\s+/g, '');
  try { return decodeURIComponent(escape(atob(raw))); } catch (e) { return atob(raw); }
}
function b64enc(s) { return btoa(unescape(encodeURIComponent(String(s)))); }

// 多行输出统一压缩成单行 base64，回页面解码（管理器只保证单行回传完整）
async function sh(cmd) {
  const r = await execRaw('{ ' + cmd + ' ; } 2>&1 | base64 -w0');
  const raw = String((r && r.stdout) || '').trim();
  if (!raw) return '';
  try { return b64dec(raw); } catch (e) { return raw; }
}
// 需要真正写入文件（heredoc）时用原通道，不做 base64 包装
async function shRaw(cmd) {
  const r = await execRaw(cmd);
  return r || { errno: 0, stdout: '', stderr: '' };
}

// ---------- 基础工具 ----------
const $log = () => $('log');
const LOG_MAX = 2000;

function log(msg) {
  const el = $log();
  if (!el) return;
  el.textContent += String(msg == null ? '' : msg).replace(/\s+$/, '') + '\n';
  const lines = el.textContent.split('\n');
  if (lines.length > LOG_MAX) el.textContent = lines.slice(lines.length - LOG_MAX).join('\n');
  el.scrollTop = el.scrollHeight;
}

function esc(s) {
  return String(s == null ? '' : s).replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
}
function colorHash(s) {
  let h = 0;
  for (let i = 0; i < String(s).length; i++) h = (h * 31 + String(s).charCodeAt(i)) % 360;
  return 'hsl(' + h + ',58%,52%)';
}
function stampNow() {
  const d = new Date(), p = (n) => String(n).padStart(2, '0');
  return `${d.getFullYear()}${p(d.getMonth() + 1)}${p(d.getDate())}-${p(d.getHours())}${p(d.getMinutes())}${p(d.getSeconds())}`;
}
const busy = {};
function setStats(id, txt) { const el = $(id); if (el) el.textContent = txt; }
const PROG_TEXT = { 6: '读取包列表…', 20: '读取包列表…', 25: '读取系统包…', 45: '读取安装时间…',
  60: '读取应用名…', 75: '读取版本信息…', 92: '读取冻结状态…' };

function setProg(which, pct, text) {
  const wrap = $('barWrap' + which), inner = $('bar' + which), lab = $('txt' + which);
  if (!wrap || !inner) return;
  if (pct == null) { wrap.classList.add('hidden'); if (lab) lab.textContent = ''; return; }
  wrap.classList.remove('hidden');
  const v = Math.max(2, Math.min(100, pct));
  inner.style.width = v + '%';
  if (lab) lab.textContent = text || (v >= 100 ? '完成' : v.toFixed(0) + '%');
}
function hideProgSoon(which, ms) {
  setTimeout(() => setProg(which, null), ms || 900);
}

function withTimeout(p, ms, label) {
  return Promise.race([
    p,
    new Promise((_, rej) => setTimeout(() => rej(new Error((label || '操作') + '超时')), ms))
  ]);
}
function tick(ms) {
  return new Promise((r) => setTimeout(r, ms || 16));
}
function debounce(fn, ms) {
  let t = 0;
  return function () { clearTimeout(t); t = setTimeout(() => fn.apply(this, arguments), ms); };
}

// ---------- 常量 ----------
const MOD_DIR = '/data/adb/modules/weiwei.backup';
const BK_ROOT = '/storage/emulated/0/backup';
const EXPORT_DIR = '/storage/emulated/0/备份恢复整理';
const TMP = '/data/local/tmp';
const GUARD = ['com.oplus.appdetail', 'com.coloros.phonemanager', 'com.oplus.phonemanagerlite'];
const SYSTEM_RE = /^(android|com\.android|com\.oplus|com\.oppo|com\.coloros|com\.heytap|com\.realme|oplus\.|cn\.coloros)/;

// ---------- 分级规则 ----------
const CRITICAL = /systemui|launcher|\.home$|callservice|incallui|dialer|telecom|telephony|carrierdefault|mms|messaging|sms|blockednumber|providers.contacts|contactspicker|bluetooth|inputmethod|keyboard|keychain|credential|account|unlock|fingerprint|faceunlock|keyguard|security|cardigitalkey|framework|overlay|packageinstaller|certinstaller|externalstorage|location.fused|location.provider|providers.settings|devicepolicy|appops|permission|providers\.|core|sim|esim/i;
const CAUTION = /wallpaper|themestore|theme|font|calendar|clock|alarm|note|calculator|compass|weather|translate|gallery|camera|audio|music|video|sound|recorder|backup|cloud|browser|email|bookmark|provision|setupwizard|widget|tips|feedback|gamecenter|game|search|assistant|voice|share|health|wallet|transport|navigation|store|market|scan|record|demo|heytap|oppo|coloros|oplus/i;

function tierOf(pkg, isSystem) {
  if (CRITICAL.test(pkg)) return 'critical';
  if (!isSystem) return 'user';          // 自己装的第三方：不进推荐
  if (CAUTION.test(pkg)) return 'caution';
  return 'safe';
}
const TIER_TEXT = { safe: '可安全冻', caution: '谨慎', critical: '勿冻', user: '自装' };

// ---------- 应用名 / 内置名表 ----------
const DESC = {
  'com.tencent.mm': '即时通讯（微信）',
  'com.tencent.mobileqq': '即时通讯（QQ）',
  'com.alibaba.android.rimet': '企业办公沟通（钉钉）',
  'org.telegram.messenger': '即时通讯（Telegram）',
  'com.weico.international': '微博国际版',
  'com.baidu.tieba': '贴吧社区',
  'com.douban.frodo': '豆瓣社区/书影音',
  'com.max.xiaoheihe': '小黑盒游戏社区',
  'tv.danmaku.bili': '弹幕视频（哔哩哔哩）',
  'com.ss.android.ugc.aweme': '短视频（抖音）',
  'com.ss.android.article.video': '短视频（西瓜视频）',
  'com.youku.phone': '长视频（优酷）',
  'com.netflix.mediaclient': '流媒体（Netflix）',
  'com.netease.cloudmusic': '音乐（网易云音乐）',
  'cn.kuwo.player': '音乐（酷我）',
  'com.heytap.music': '音乐（欢太）',
  'com.salt.music': '音乐（汽水）',
  'com.taobao.taobao': '网购（淘宝）',
  'com.tmall.wireless': '网购（天猫）',
  'com.taobao.idlefish': '二手交易（闲鱼）',
  'com.jingdong.app.mall': '网购（京东）',
  'com.xunmeng.pinduoduo': '网购（拼多多）',
  'com.sankuai.meituan': '外卖/生活服务（美团）',
  'com.smzdm.client.android': '消费比价（什么值得买）',
  'com.autonavi.minimap': '导航地图（高德）',
  'com.tongcheng.android': '出行预订（同程）',
  'com.cubic.autohome': '汽车资讯（汽车之家）',
  'com.yiche.autoeasy': '汽车资讯（易车）',
  'com.ss.android.auto': '汽车资讯（懂车帝）',
  'com.eg.android.AlipayGphone': '支付（支付宝）',
  'com.unionpay': '支付（云闪付）',
  'com.icbc': '手机银行（工商银行）',
  'com.ccb.longjiLife': '生活金融（建行生活）',
  'com.chinamworld.bocmbci': '手机银行（中国银行）',
  'com.mybank.android.phone': '手机银行（网商银行）',
  'com.yitong.mbank.psbc': '手机银行（邮储银行）',
  'com.ecitic.bank.mobile': '手机银行（中信银行）',
  'com.gf.client': '手机银行（广发银行）',
  'cn.gov.pbc.dcep': '数字人民币',
  'com.sgcc.wsgw.cn': '电费缴费（网上国网）',
  'org.legado.app.release': '开源阅读（Legado）',
  'com.duolingo': '外语学习（多邻国）',
  'com.deepseek.chat': 'AI 对话（DeepSeek）',
  'com.moonshot.kimichat': 'AI 对话（Kimi）',
  'com.aliyun.tongyi': 'AI 助手（通义）',
  'com.tencent.hunyuan.app.chat': 'AI 对话（腾讯元宝）',
  'com.zhipuai.qingyan': 'AI 对话（智谱清言）',
  'com.iflytek.spark': 'AI 助手（讯飞星火）',
  'cn.wps.moffice_eng': '办公（WPS）',
  'com.android.chrome': '浏览器（Chrome）',
  'com.microsoft.emmx': '浏览器（Edge）',
  'com.tencent.mtt': '浏览器（QQ 浏览器）',
  'com.quark.browser': '浏览器（夸克）',
  'mark.via': '轻量浏览器（Via）',
  'com.baidu.netdisk': '网盘（百度网盘）',
  'com.xunlei.downloadprovider': '下载工具（迅雷）',
  'org.localsend.localsend_app': '局域网互传（LocalSend）',
  'com.coolapk.market': '应用市场（酷安）',
  'com.taptap': '游戏社区/市场（TapTap）',
  'com.valvesoftware.android.steam.community': '游戏平台（Steam）',
  'bin.mt.plus': '文件/修改包管理（MT 管理器）',
  'me.shizuku.privileged.api': '免 Root 权限服务（Shizuku）',
  'org.lsposed.manager': 'Xposed 框架（LSPosed）',
  'me.weishu.kernelsu': 'Root 管理（KernelSU）',
  'com.v2ray.ang': '代理（v2rayNG）',
  'com.github.kr328.clash': '代理（Clash）',
  'org.getlantern.lantern': '代理（Lantern）',
  'com.keramidas.TitaniumBackup': '应用备份（钛备份）',
  'org.swiftapps.swiftbackup': '应用备份（Swift Backup）',
  'me.piebridge.brevent': '应用自启管控（黑域）',
  'com.estrongs.android.pop': '文件管理（ES）',
  'com.speedsoftware.rootexplorer': '文件管理（RE）',
  'com.absinthe.libchecker': '应用信息查看（LibCheck）',
  'com.aefyr.sai': 'Split APK 安装器（SAI）',
  'com.finalwire.aida64': '硬件检测（AIDA64）',
  'li.songe.gkd': '自动点击（GKD）',
  'com.netease.uu': '游戏加速（UU）',
  'com.google.android.youtube': '视频（YouTube）',
  'com.mxtech.videoplayer.ad': '播放器（MX Player）',
  'com.moji.mjweather': '墨迹天气',
  'com.xiachufang': '美食菜谱（下厨房）'
};

// 真实应用名（DESC 里没写中文名的、包名看不出人话的，补在这里）
const NAMES = {
  'dev.izumi.appopsnext': 'AppOpsNext',
  'com.vmos.pro': 'VMOS Pro',
  'com.ss.android.article.video': '西瓜视频',
  'org.lsposed.daemon': 'LSPosed',
  'org.lsposed.manager': 'LSPosed',
  'com.neusoft.smartcity.henan': '智慧河南',
  'com.android.chrome': 'Chrome',
  'com.microsoft.emmx': 'Edge',
  'mark.via': 'Via',
  'bin.mt.plus': 'MT 管理器',
  'me.shizuku.privileged.api': 'Shizuku',
  'me.weishu.kernelsu': 'KernelSU',
  'li.songe.gkd': 'GKD',
  'com.absinthe.libchecker': 'LibChecker',
  'com.aefyr.sai': 'SAI',
  'com.finalwire.aida64': 'AIDA64',
  'org.swiftapps.swiftbackup': 'Swift Backup',
  'com.keramidas.TitaniumBackup': '钛备份',
  'me.piebridge.brevent': '黑域',
  'com.estrongs.android.pop': 'ES 文件浏览器',
  'com.speedsoftware.rootexplorer': 'RE 管理器',
  'com.termux': 'Termux',
  'com.github.android': 'GitHub',
  'org.mozilla.firefox': 'Firefox',
  'com.google.android.gms': '谷歌服务',
  'com.google.android.gsf': '谷歌服务框架',
  'com.android.vending': 'Google Play',
  'com.eg.android.AlipayGphone': '支付宝',
  'com.tencent.mm': '微信',
  'com.tencent.mobileqq': 'QQ',
  'com.taobao.taobao': '淘宝',
  'com.jingdong.app.mall': '京东',
  'com.xunmeng.pinduoduo': '拼多多',
  'com.sankuai.meituan': '美团',
  'com.autonavi.minimap': '高德地图',
  'com.baidu.BaiduMap': '百度地图',
  'com.douban.frodo': '豆瓣',
  'com.sina.weibo': '微博',
  'com.zhihu.android': '知乎',
  'com.ss.android.ugc.aweme': '抖音',
  'com.smile.gifmaker': '快手',
  'tv.danmaku.bili': '哔哩哔哩',
  'com.netease.cloudmusic': '网易云音乐',
  'cn.kuwo.player': '酷我音乐',
  'com.ximalaya.ting.android': '喜马拉雅',
  'cn.wps.moffice_eng': 'WPS Office',
  'com.quark.browser': '夸克',
  'com.UCMobile': 'UC 浏览器',
  'com.baidu.searchbox': '百度',
  'com.tencent.android.qqdownloader': '应用宝',
  'com.coolapk.market': '酷安',
  'com.taptap': 'TapTap',
  'com.luna.music': '汽水音乐',
  'com.kugou.android': '酷狗音乐',
  'com.qiyi.video': '爱奇艺',
  'com.tencent.qqlive': '腾讯视频',
  'com.youku.phone': '优酷',
  'com.hunantv.imgo.activity': '芒果 TV',
  'com.alibaba.android.rimet': '钉钉',
  'com.tencent.wework': '企业微信',
  'com.unionpay': '云闪付',
  'com.icbc': '工商银行',
  'com.chinamworld.main': '建设银行',
  'com.cmbchina.ccd.pluto.cmbActivity': '招商银行',
  'com.achievo.vipshop': '唯品会',
  'com.dianping.v1': '大众点评',
  'com.ctrip.ct': '携程',
  'com.MobileTicket': '铁路 12306',
  'com.Qunar': '去哪儿',
  'com.taobao.trip': '飞猪',
  'com.sdu.didi.psnger': '滴滴出行',
  'com.shizhuang.duapp': '得物',
  'com.xingin.xhs': '小红书',
  'com.lemon.lv': '剪映',
  'com.jianying': '剪映',
  'com.mt.mtxx.mtxx': '美图秀秀',
  'com.gorgeous.lite': '轻颜相机',
  'com.ss.android.ugc.live': '抖音直播',
  'com.dragon.read': '番茄小说',
  'com.qidian.QDReader': '起点读书',
  'com.ophone.reader.ui': '阅读',
  'com.tencent.weread': '微信读书',
  // ColorOS / 系统应用
  'com.oplus.camera': '相机',
  'com.oplus.gallery': '相册',
  'com.oplus.music': '音乐',
  'com.oplus.video': '视频',
  'com.heytap.music': '欢太音乐',
  'com.salt.music': '汽水音乐',
  'com.coloros.alarmclock': '时钟',
  'com.coloros.calculator': '计算器',
  'com.coloros.gallery3d': '相册',
  'com.coloros.filemanager': '文件管理',
  'com.coloros.screenrecorder': '录屏',
  'com.coloros.safecenter': '安全中心',
  'com.coloros.weather2': '天气',
  'com.oplus.themestore': '主题商店',
  'com.heytap.themestore': '主题商店',
  'com.heytap.market': '软件商店',
  'com.oplus.phonemanager': '手机管家',
  'com.coloros.phonemanager': '手机管家',
  'com.oplus.appdetail': '应用详情',
  'com.android.settings': '设置',
  'com.android.dialer': '拨号',
  'com.android.contacts': '联系人',
  'com.android.mms': '信息',
  'com.android.camera': '相机',
  'com.android.camera2': '相机',
  'com.android.gallery3d': '相册',
  'com.android.calculator2': '计算器',
  'com.android.deskclock': '时钟',
  'com.android.calendar': '日历',
  'com.android.documentsui': '文件',
  'com.android.launcher': '桌面',
  'com.android.systemui': '系统界面',
  'com.android.phone': '电话服务',
  'com.android.bluetooth': '蓝牙',
  'com.android.nfc': 'NFC',
  'com.android.providers.media': '媒体存储',
  'com.android.packageinstaller': '安装器',
  'com.android.permissioncontroller': '权限管理',
  'com.android.shell': 'Shell',
  'com.google.android.apps.maps': '谷歌地图',
  'com.google.android.gm': 'Gmail',
  'com.google.android.apps.photos': '谷歌相册',
  'com.google.android.inputmethod.latin': 'Gboard',
  'com.google.android.apps.translate': '谷歌翻译',
  'com.android.printspooler': '打印服务'
};

const GENERIC_SEG = new Set(['com', 'cn', 'org', 'net', 'app', 'apps', 'android', 'mobile', 'client', 'phone',
  'pro', 'plus', 'lite', 'hd', 'pad', 'free', 'dev', 'io', 'me', 'co', 'tv', 'inc', 'game', 'service',
  'services', 'sdk', 'demo', 'release', 'beta', 'test', 'activity', 'main', 'v1', 'v2']);

function nameFromDesc(pkg) {
  const d = DESC[pkg];
  if (!d) return '';
  const m = d.match(/（([^）]+)）/);
  return m ? m[1] : d;
}

function prettyName(pkg) {
  const segs = String(pkg || '').split('.').filter(Boolean);
  const pick = [];
  for (let i = segs.length - 1; i >= 0 && pick.length < 2; i--) {
    const s = segs[i];
    const low = s.toLowerCase();
    if (GENERIC_SEG.has(low) || /^\d+$/.test(s) || s.length < 3) continue;
    pick.unshift(s);
    if (s.length >= 5) break;
  }
  const base = pick.join(' ') || segs[segs.length - 1] || pkg || '';
  return base.replace(/[_.\-]+/g, ' ').replace(/\b[a-z]/g, (c) => c.toUpperCase()).trim();
}

function nameOf(pkg) {
  return NAMES[pkg] || nameFromDesc(pkg) || prettyName(pkg);
}

// 用途说明（空字符串 = 不显示这一行）
function descOf(pkg, isSystem) {
  if (DESC[pkg]) return DESC[pkg];
  if (/camera|gallery|photo|album/.test(pkg)) return '相机/相册';
  if (/music|audio|sound/.test(pkg)) return '音乐/音频';
  if (/video|player|tv|movie/.test(pkg)) return '视频/播放';
  if (/browser|webview|search/.test(pkg)) return '浏览器/搜索';
  if (/bank|pay|wallet|fund|insurance/.test(pkg)) return '金融/支付';
  if (/shop|mall|taobao|jd|pdd|buy/.test(pkg)) return '购物';
  if (/game|emu/.test(pkg)) return '游戏/模拟器';
  if (/health|fit|sports/.test(pkg)) return '健康运动';
  if (/settings|config/.test(pkg)) return '系统设置';
  return '';
}

function midHtml(a) {
  const d = descOf(a.pkg, a.isSystem);
  return `<div class="name">${esc(a.label)}</div><div class="pkg">${esc(a.pkg)}</div>` +
    (d ? `<div class="desc">${esc(d)}</div>` : '');
}

// ---------- 偏好（记住页签 / 排序 / 搜索词） ----------
const PREF = { tab: 'freeze', sort: 'timeDesc', kw: '', bkKw: '', bkOnlyApk: false, bkNoCache: true, restoreSys: false, lbMode: 'learned' };
function loadPrefs() {
  try {
    const o = JSON.parse(localStorage.getItem('br.prefs') || 'null');
    if (o && typeof o === 'object') Object.assign(PREF, o);
  } catch (e) { }
}
function savePrefs() {
  try { localStorage.setItem('br.prefs', JSON.stringify(PREF)); } catch (e) { }
}

// ---------- 图标：APK 批量提取 + IndexedDB 缓存 ----------
const iconCache = new Map();   // pkg -> dataURL（'' 表示取不到）
let idb = null;
function idbOpen() {
  return new Promise((res) => {
    try {
      if (typeof indexedDB === 'undefined') { res(null); return; }
      const req = indexedDB.open('br-icons', 1);
      req.onupgradeneeded = () => { try { req.result.createObjectStore('icons'); } catch (e) { } };
      req.onsuccess = () => res(req.result);
      req.onerror = () => res(null);
    } catch (e) { res(null); }
  });
}
async function idbLoadAll() {
  if (!idb) idb = await idbOpen();
  if (!idb) return;
  await new Promise((res) => {
    try {
      const rq = idb.transaction('icons', 'readonly').objectStore('icons').openCursor();
      rq.onsuccess = () => {
        const c = rq.result;
        if (!c) { res(); return; }
        if (c.value) iconCache.set(String(c.key), String(c.value));
        c.continue();
      };
      rq.onerror = () => res();
    } catch (e) { res(); }
  });
}
function idbPut(k, v) {
  if (!idb) return;
  try { idb.transaction('icons', 'readwrite').objectStore('icons').put(v, k); } catch (e) { }
}
async function idbClear() {
  if (!idb) idb = await idbOpen();
  if (!idb) return;
  await new Promise((res) => {
    try {
      const rq = idb.transaction('icons', 'readwrite').objectStore('icons').clear();
      rq.onsuccess = () => res(); rq.onerror = () => res();
    } catch (e) { res(); }
  });
}

function setIconImg(el, url) {
  el.innerHTML = '';
  const im = document.createElement('img');
  im.alt = '';
  im.onerror = () => { el.style.background = colorHash(el.dataset.pkg); el.textContent = (el.dataset.letter || '?'); };
  im.src = url;
  el.appendChild(im);
  el.style.background = 'transparent';
}

function iconEl(pkg, label) {
  const el = document.createElement('div');
  el.className = 'icon';
  el.dataset.pkg = pkg;
  const letter = String(label || pkg).replace(/^[^\u4e00-\u9fa5A-Za-z0-9]+/, '').slice(0, 1).toUpperCase() || '?';
  el.dataset.letter = letter;
  el.textContent = letter;
  el.style.background = colorHash(pkg);
  const hit = iconCache.get(pkg);
  if (hit) setIconImg(el, hit);
  return el;
}

// ---------- 元信息缓存 / 全量读取 ----------
const META_KEY = 'br.meta.v1';
let dumpMetaCache = null;
async function loadDumpMeta(force) {
  if (dumpMetaCache && !force) return dumpMetaCache;
  if (!force) {
    try {
      const o = JSON.parse(localStorage.getItem(META_KEY) || 'null');
      if (o && o.map && o.t && Date.now() - o.t < 24 * 3600 * 1000) { dumpMetaCache = o.map; return o.map; }
    } catch (e) { }
  }
  const map = {};
  const out = await sh("dumpsys package 2>/dev/null | grep -E '^[[:space:]]*(Package \\[|firstInstallTime=|versionCode=|versionName=)'");
  let cur = null;
  for (const line of String(out || '').split(/\r?\n/)) {
    let m = line.match(/^\s*Package \[([^\]]+)\]/);
    if (m) { cur = m[1]; if (!map[cur]) map[cur] = { time: '', vc: null, vn: '' }; continue; }
    if (!cur) continue;
    const e = map[cur];
    if (!e.time && (m = line.match(/firstInstallTime=(\d{4}-\d{2}-\d{2})/))) { e.time = m[1]; continue; }
    if (e.vc == null && (m = line.match(/^\s*versionCode=(\d+)/))) { e.vc = parseInt(m[1], 10); continue; }
    if (!e.vn && (m = line.match(/^\s*versionName=([^\s]+)/))) { e.vn = m[1]; continue; }
  }
  dumpMetaCache = map;
  try { localStorage.setItem(META_KEY, JSON.stringify({ t: Date.now(), map })); } catch (e) { }
  return map;
}

// ---------- 应用清单 ----------
let apps = [];
let backupApps = [];
let restoreApps = [];
let sortMode = PREF.sort || 'timeDesc';
let currentStamp = '';

async function buildAllApps(prog) {
  if (prog) prog(6);
  await tick();
  const out = await sh('pm list packages -u');
  const pkgs = String(out || '').split(/\r?\n/).map((s) => s.replace('package:', '').trim()).filter(Boolean);
  if (prog) prog(25);
  await tick();
  const sysSet = new Set(String(await sh('pm list packages -s -u') || '').split(/\r?\n/)
    .map((s) => s.replace('package:', '').trim()).filter(Boolean));
  if (prog) prog(45);
  await tick();
  const meta = await loadDumpMeta();
  if (prog) prog(75);
  await tick();
  const disabled = new Set(String(await sh('pm list packages -d') || '').split(/\r?\n/)
    .map((s) => s.replace('package:', '').trim()).filter(Boolean));
  if (prog) prog(92);
  return pkgs.map((p) => {
    const isSystem = sysSet.has(p);
    const m = meta[p] || {};
    return {
      pkg: p, label: nameOf(p), isSystem,
      versionName: m.vn || '', versionCode: m.vc,
      installTime: m.time || '',
      tier: tierOf(p, isSystem),
      state: disabled.has(p) ? 'disabled' : 'enabled'
    };
  });
}

const CHUNK = 80;
const lists = {};

// 图标后台泵：把「已渲染出来的行」逐个补齐，不是只补前 4 个就停
const iconTries = {};
const iconPump = {};
function needIcon(p) {
  if (!p) return false;
  if (iconCache.get(p)) return false;
  return (iconTries[p] || 0) < 2;
}
async function pumpIcons(key) {
  if (iconPump[key]) return;
  const st0 = lists[key];
  if (!st0) return;
  const mySeq = st0.seq || 1;
  iconPump[key] = true;
  let got = 0;
  try {
    for (;;) {
      const st = lists[key];
      if (!st || (st.seq || 1) !== mySeq) break;
      const batch = [];
      for (let i = 0; i < st.idx && batch.length < 5; i++) {
        const a = st.items[i];
        if (!a || !a.pkg || !needIcon(a.pkg) || batch.includes(a.pkg)) continue;
        batch.push(a.pkg);
      }
      if (!batch.length) break;
      batch.forEach((p) => { iconTries[p] = (iconTries[p] || 0) + 1; iconCache.set(p, ''); });
      const n = await fillIcons(batch);
      got += n;
      paintIcons();
      await tick();
      await new Promise((r) => setTimeout(r, 20));
    }
  } catch (e) { } finally { iconPump[key] = false; }
  if (got) log('图标已补 ' + got + ' 个');
}

// 元信息一次查多个，base64 单独按需取；大图分片，避免单行回传过长被截断
const ICON_CHUNK = 12000;
async function fillIcons(list) {
  const p = list.filter(Boolean).slice(0, 6);
  if (!p.length) return 0;
  const meta = await sh('sh ' + MOD_DIR + '/scripts/icons.sh ' + p.join(' '));
  const jobs = [];
  String(meta || '').split(/\r?\n/).forEach((line) => {
    const f = line.split('\t');
    if (f.length < 3) return;
    const pkg = (f[0] || '').trim();
    const ent = (f[1] || '').trim();
    const size = parseInt(f[2], 10) || 0;
    const src = (f[3] || '').trim();
    if (pkg && ent) jobs.push({ pkg, ent, size, src });
    else if (pkg && src === 'none') iconCache.set(pkg, '');
  });
  let got = 0;
  for (const j of jobs) {
    const b64 = await fetchIconB64(j);
    if (!b64 || b64.length < 40) { iconCache.set(j.pkg, ''); continue; }
    const url = 'data:image/' + (b64.startsWith('UklGR') ? 'webp' : (b64.startsWith('/9j') ? 'jpeg' : 'png')) + ';base64,' + b64;
    iconCache.set(j.pkg, url);
    idbPut(j.pkg, url);
    got++;
  }
  return got;
}

async function fetchIconB64(j) {
  const base = 'sh ' + MOD_DIR + '/scripts/icons.sh get "' + j.pkg + '" "' + j.ent + '"';
  const full = Math.ceil((j.size || 0) / 3) * 4 + 16;
  if (full <= ICON_CHUNK) {
    return String(await sh(base) || '').replace(/\s+/g, '');
  }
  let out = '';
  for (let s = 1; s <= full + ICON_CHUNK; s += ICON_CHUNK) {
    const part = String(await sh(base + ' ' + s + ' ' + ICON_CHUNK) || '').replace(/\s+/g, '');
    if (!part) break;
    out += part;
    if (part.length < ICON_CHUNK) break;
  }
  return out;
}

function paintIcons() {
  document.querySelectorAll('.icon[data-pkg]').forEach((el) => {
    const url = iconCache.get(el.dataset.pkg);
    if (url && !el.querySelector('img')) setIconImg(el, url);
  });
}

async function redoIcons() {
  const st = lists.freeze;
  if (!st || !st.items || !st.items.length) { toast('先点「全量重扫」读应用'); return; }
  setProg('Freeze', 10, '正在重取图标…');
  iconCache.clear();
  for (const k of Object.keys(iconTries)) delete iconTries[k];
  for (const k of Object.keys(iconPump)) delete iconPump[k];
  await idbClear();
  setProg('Freeze', 40, '重新读取图标…');
  st.idx = 0;
  renderFreeze();
  setProg('Freeze', 100, '图标已重取');
  hideProgSoon('Freeze');
  toast('已清空图标缓存并重新取图');
}

function renderChunked(key, ulId, items, itemFn, iconPkgs) {
  const ul = $(ulId);
  ul.innerHTML = '';
  lists[key] = { ul, items, idx: 0, itemFn, seq: ((lists[key] && lists[key].seq) || 0) + 1 };
  if (!items.length) {
    const li = document.createElement('li');
    li.className = 'empty-row';
    li.textContent = '这里还没有数据 · 点上面的读取按钮';
    ul.appendChild(li);
    return;
  }
  appendChunk(key, iconPkgs);
  pumpIcons(key);
}

function appendChunk(key, iconPkgs) {
  const st = lists[key];
  if (!st || !st.items) return;
  const end = Math.min(st.items.length, st.idx + CHUNK);
  if (end <= st.idx) return;
  const frag = document.createDocumentFragment();
  const batch = [];
  for (let i = st.idx; i < end; i++) {
    const a = st.items[i];
    if (a && a.pkg) batch.push(a.pkg);
    frag.appendChild(st.itemFn(a));
  }
  st.ul.appendChild(frag);
  st.idx = end;
  pumpIcons(key);
}
function appendMore() {
  for (const key of Object.keys(lists)) {
    const st = lists[key];
    if (!st || st.idx >= st.items.length) continue;
    if (st.ul.offsetParent === null) continue;
    const r = st.ul.getBoundingClientRect();
    if (r.bottom < window.innerHeight + 900) appendChunk(key);
  }
}

const TIER_RANK = { safe: 0, caution: 1, user: 2, critical: 3 };
function byName(a, b) { return a.label.localeCompare(b.label, 'zh'); }
function sortApps(list) {
  const arr = [...list];
  if (sortMode === 'timeDesc') {
    arr.sort((a, b) => (b.installTime || '').localeCompare(a.installTime || '') || byName(a, b));
  } else if (sortMode === 'timeAsc') {
    arr.sort((a, b) => (a.installTime || '').localeCompare(b.installTime || '') || byName(a, b));
  } else if (sortMode === 'safeFirst') {
    arr.sort((a, b) => (TIER_RANK[a.tier] - TIER_RANK[b.tier]) ||
      (b.installTime || '').localeCompare(a.installTime || '') || byName(a, b));
  } else arr.sort(byName);
  return arr;
}
const SORT_TEXT = { timeDesc: '排序：时间↓', safeFirst: '排序：推荐优先', timeAsc: '排序：时间↑', name: '排序：名称' };
const SORT_NEXT = { timeDesc: 'safeFirst', safeFirst: 'timeAsc', timeAsc: 'name', name: 'timeDesc' };

// ---------- 拼音首字母（搜索 wx → 微信） ----------
const PY_GROUP = {
  a: '安爱',
  b: '便保办包博吧哔壁备宝币拔拨播比版瓣百笔表贝',
  c: '传储充册出厨场存尺常查池测潮程菜词财车',
  d: '东代典动单地多大对导帝店度弹得德懂打抖档滴灯点电登短订读调豆贷递钉',
  e: '二儿',
  f: '付份分发复房放服法番翻费飞',
  g: '公共固国工广改攻果格歌沟狗瓜管股谷购馆高',
  h: '乎互会化号幻恢慧护换欢汇河活海火盒红航话黑',
  j: '交京件价健具击剪加即基家局居建景机极架检界简精缴茄计记迹酒金际',
  k: '克卡夸康开快控框款看空酷',
  l: '乐历哩录拉旅李流浏率理略络联落蓝览路邻量雷',
  m: '么买免卖墨媒密幕描模民猫码美芒门面马',
  n: '南哪拟能脑',
  p: '品屏平拼片牌盘票评谱频',
  q: '企全其区去启器奇情权气汽清签起轻钱',
  r: '人入日融软',
  s: '上书什双商士实宿市式手扫摄收数时水湿生省社私算视设试说身输速闪食',
  t: '他体停台同团图天太淘统腾贴通钛铁题',
  w: '位务卫唯外微我文温物玩维网',
  x: '下习享信修喜学小心性息戏携星汐洗消相秀系线虚行西讯详迅选闲限险',
  y: '业义云仪优元印压员园域应影易映月游源演牙用硬艺言译语运遥邮银阅隐雅音预颜鱼',
  z: '专中主之众值助噪子字座招指支整智桌桩照猪直知租紫纸置自装证账质资载针钟长'
};
let PY_MAP = null;
function pyOf(ch) {
  if (!PY_MAP) {
    PY_MAP = {};
    for (const k of Object.keys(PY_GROUP)) for (const c of PY_GROUP[k]) PY_MAP[c] = k;
  }
  return PY_MAP[ch] || '';
}
function initialsOf(text) {
  let out = '';
  for (const ch of String(text || '')) {
    const p = pyOf(ch);
    if (p) out += p;
    else if (/[A-Za-z0-9]/.test(ch)) out += ch.toLowerCase();
    if (out.length > 40) break;
  }
  return out;
}
function matchKw(a, kw) {
  if (!kw) return true;
  const k = kw.toLowerCase();
  if (a.pkg.toLowerCase().includes(k)) return true;
  if (a.label.toLowerCase().includes(k)) return true;
  if (a._py === undefined) a._py = initialsOf(a.label);
  return a._py.includes(k);
}

// ================= 冻结管理 =================
function freezeItem(a) {
  const li = document.createElement('li');
  li.className = 'app-item' + (a.state === 'disabled' ? ' disabled-item' : '');
  const cb = document.createElement('input');
  cb.type = 'checkbox'; cb.dataset.pkg = a.pkg; cb.checked = !!a.checked;
  cb.addEventListener('change', () => {
    const x = apps.find((y) => y.pkg === a.pkg);
    if (x) x.checked = cb.checked;
    refreshFreezeStats();
  });
  const mid = document.createElement('div');
  mid.className = 'mid';
  mid.innerHTML = midHtml(a);
  const badges = document.createElement('div');
  badges.className = 'badges';
  badges.innerHTML = `<span class="tag ${a.tier}">${TIER_TEXT[a.tier]}</span>` +
    `<span class="state">${a.state === 'disabled' ? '已冻结' : '启用'}</span>` +
    `<span class="time">${esc(a.installTime || '—')}</span>`;
  li.append(cb, iconEl(a.pkg, a.label), mid, badges);
  return li;
}

function currentFreezeList() {
  const kw = (PREF.kw || '').trim();
  return sortApps(apps.filter((a) => matchKw(a, kw)));
}

function renderFreeze() {
  renderChunked('freeze', 'freezeList', currentFreezeList(), freezeItem);
  refreshFreezeStats();
}

function refreshFreezeStats() {
  const c = { safe: 0, caution: 0, critical: 0, user: 0 };
  apps.forEach((a) => c[a.tier]++);
  const sel = checkedIn('#freezeList').length;
  setStats('statsFreeze', apps.length
    ? `共 ${apps.length} 个 · 可安全冻 ${c.safe} · 谨慎 ${c.caution} · 勿冻 ${c.critical} · 自装 ${c.user}` + (sel ? ` · 已勾选 ${sel}` : '')
    : '未读取 · 点「全量重扫」');
}

async function loadApps(force) {
  if (busy.apps) { toast('正在读取，请稍等'); return; }
  busy.apps = true;
  setStats('statsFreeze', '读取中…');
  setProg('Freeze', 4);
  try {
    const built = await withTimeout(buildAllApps((p) => {
      setProg('Freeze', p, PROG_TEXT[p] || '读取中 ' + p + '%');
      if (p === 25) setStats('statsFreeze', '读取中：包列表…');
      else if (p === 45) setStats('statsFreeze', '读取中：系统包…');
      else if (p === 75) setStats('statsFreeze', '读取中：安装时间…');
      else if (p === 92) setStats('statsFreeze', '读取中：冻结状态…');
    }), 90000, '读取应用列表');
    apps = built;
    setProg('Freeze', 100, '已读取 ' + apps.length + ' 个');
    renderFreeze();
    log(`应用清单：${apps.length} 个`);
  } catch (e) {
    setStats('statsFreeze', '读取失败：' + ((e && e.message) || e));
    log('[失败] 读取应用列表：' + ((e && e.message) || e));
  } finally {
    setProg('Freeze', null);
    busy.apps = false;
  }
}

// 只刷状态：一次 pm list packages -d，几百毫秒
async function refreshStateOnly() {
  if (!apps.length) { loadApps(); return; }
  if (busy.state) return;
  busy.state = true;
  setProg('Freeze', 30, '读取冻结状态…');
  try {
    await tick();
    const disabled = new Set(String(await sh('pm list packages -d') || '').split(/\r?\n/)
      .map((s) => s.replace('package:', '').trim()).filter(Boolean));
    apps.forEach((a) => { a.state = disabled.has(a.pkg) ? 'disabled' : 'enabled'; });
    renderFreeze();
    setProg('Freeze', 100, '状态已刷新');
    setTimeout(() => setProg('Freeze', null), 700);
    toast('状态已刷新');
  } catch (e) {
    setProg('Freeze', null);
    toast('刷新失败：' + ((e && e.message) || e));
  }
  busy.state = false;
}

let armApply = { t: 0, action: '', list: '' };
async function applyFreeze(action) {
  const sel = checkedIn('#freezeList');
  if (!sel.length) { toast('先勾选应用'); return; }
  const act = action === 'disable' ? '冻结' : '解冻';
  const key = action + '|' + sel.join(',');
  if (Date.now() - armApply.t > 8000 || armApply.key !== key) {
    armApply = { t: Date.now(), key };
    $('btnDisable').textContent = action === 'disable' ? '再点确认冻结' : '冻结勾选';
    $('btnEnable').textContent = action === 'enable' ? '再点确认解冻' : '解冻勾选';
    const risk = apps.filter((a) => sel.includes(a.pkg) && a.tier === 'critical').length;
    setStats('statsFreeze', `再点一次确认${act} ${sel.length} 个（8 秒内）` + (risk ? ` · 含 ${risk} 个勿冻项，可能影响装机/调试` : ''));
    setTimeout(() => {
      armApply.t = 0;
      $('btnDisable').textContent = '冻结勾选';
      $('btnEnable').textContent = '解冻勾选';
    }, 8200);
    return;
  }
  armApply.t = 0;
  $('btnDisable').textContent = '冻结勾选';
  $('btnEnable').textContent = '解冻勾选';
  busy.apply = true;
  const cmd = action === 'disable' ? 'pm disable-user --user 0' : 'pm enable';
  const CHA = 12;
  let out = '';
  for (let i = 0; i < sel.length; i += CHA) {
    const part = sel.slice(i, i + CHA);
    setProg('Freeze', ((i + part.length) / sel.length) * 100,
      `${act} ${Math.min(i + part.length, sel.length)}/${sel.length}`);
    setStats('statsFreeze', `正在${act} ${i + 1}-${i + part.length}/${sel.length}…`);
    await tick();
    out += String(await sh('for p in ' + part.join(' ') + '; do if ' + cmd + ' "$p" >/dev/null 2>&1; then printf "OK\\t%s\\n" "$p"; else printf "FAIL\\t%s\\n" "$p"; fi; done') || '') + '\n';
  }
  const okSet = new Set(), badSet = new Set();
  String(out || '').split(/\r?\n/).forEach((line) => {
    const f = line.split('\t');
    if (f.length < 2) return;
    if (f[0] === 'OK') okSet.add(f[1].trim());
    else if (f[0] === 'FAIL') badSet.add(f[1].trim());
  });
  apps.forEach((a) => {
    if (okSet.has(a.pkg)) a.state = action === 'disable' ? 'disabled' : 'enabled';
    if (okSet.has(a.pkg)) a.checked = false;
  });
  renderFreeze();
  setProg('Freeze', null);
  busy.apply = false;
  const bad = [...badSet];
  log(`${act}完成：成功 ${okSet.size} · 失败 ${bad.length}` + (bad.length ? '：' + bad.join(', ') : ''));
  setStats('statsFreeze', `${act}完成 · 成功 ${okSet.size} · 失败 ${bad.length}` + (bad.length ? ' · 见日志' : ''));
  toast(`${act} ${okSet.size}/${sel.length}`);
}

function checkedIn(ulId) {
  return [...document.querySelectorAll(`${ulId} input[type=checkbox]:checked`)].map((c) => c.dataset.pkg);
}

function pickTier(tier) {
  document.querySelectorAll('#freezeList input[type=checkbox]').forEach((cb) => {
    const a = apps.find((x) => x.pkg === cb.dataset.pkg);
    cb.checked = !!a && tier !== 'none' && a.tier === tier;
    if (a) a.checked = cb.checked;
  });
  refreshFreezeStats();
  if (tier !== 'none') toast('已勾选「' + (TIER_TEXT[tier] || tier) + '」');
}

// ================= 分组 / 清单 =================
function getProfiles() {
  try { return JSON.parse(localStorage.getItem('br.profiles') || '{}'); } catch (e) { return {}; }
}
function setProfiles(p) {
  try { localStorage.setItem('br.profiles', JSON.stringify(p)); } catch (e) { }
  refreshCombo();
}
function refreshCombo() {
  const c = $('cmbProfile');
  if (!c) return;
  const ps = getProfiles();
  const keep = c.value;
  c.innerHTML = '';
  const names = Object.keys(ps);
  if (!names.length) {
    const o = document.createElement('option'); o.value = ''; o.textContent = '（无分组）'; c.appendChild(o);
    return;
  }
  names.forEach((n) => {
    const o = document.createElement('option'); o.value = n; o.textContent = n; c.appendChild(o);
  });
  if (names.includes(keep)) c.value = keep;
}
function saveProfile() {
  const sel = checkedIn('#freezeList');
  if (!sel.length) { toast('先勾选应用'); return; }
  const ps = getProfiles();
  const name = '分组' + (Object.keys(ps).length + 1);
  ps[name] = sel;
  setProfiles(ps);
  toast(`已存为「${name}」（${sel.length} 个）`);
}
function loadProfile() {
  const name = $('cmbProfile').value;
  const ps = getProfiles();
  if (!name || !ps[name]) { toast('请先选择分组'); return; }
  const want = new Set(ps[name]);
  document.querySelectorAll('#freezeList input[type=checkbox]').forEach((cb) => {
    cb.checked = want.has(cb.dataset.pkg);
  });
  apps.forEach((a) => { a.checked = want.has(a.pkg); });
  refreshFreezeStats();
  toast(`已载入「${name}」`);
}

async function exportList() {
  if (!apps.length) { toast('先读应用列表'); return; }
  await sh('mkdir -p "' + EXPORT_DIR + '"');
  const data = apps.filter((a) => a.tier !== 'critical')
    .map((a) => ({ pkg: a.pkg, name: a.label, tier: a.tier, isSystem: a.isSystem, desc: descOf(a.pkg, a.isSystem) }));
  const stamp = stampNow();
  const json = JSON.stringify({ tool: '备份恢复整理', exported: new Date().toLocaleString(), packages: data }, null, 1);
  const txt = data.map((e) => `${e.pkg}\t${e.name}\t${e.tier}\t${e.desc}`).join('\n');
  const jf = `"${EXPORT_DIR}/freeze-${stamp}.json"`;
  const tf = `"${EXPORT_DIR}/freeze-${stamp}.txt"`;
  await sh(`echo '${b64enc(json)}' | base64 -d > ${jf}`);
  await sh(`echo '${b64enc(txt)}' | base64 -d > ${tf}`);
  log(`清单已导出 ${data.length} 个 → ${EXPORT_DIR}  （freeze-${stamp}.json / .txt）`);
  toast('清单已导出');
}

async function openImport() {
  const row = $('importRow');
  row.classList.remove('hidden');
  const out = await sh('ls -1 "' + EXPORT_DIR + '" 2>/dev/null | grep -iE "^freeze-.*\\.(json|txt)$" | tail -20');
  const files = String(out || '').split(/\r?\n/).map((s) => s.trim()).filter(Boolean);
  const c = $('cmbImportFile');
  c.innerHTML = '';
  if (!files.length) {
    const o = document.createElement('option'); o.value = ''; o.textContent = '（还没有导出的清单）'; c.appendChild(o);
    return;
  }
  files.reverse().forEach((f) => {
    const o = document.createElement('option'); o.value = f; o.textContent = f; c.appendChild(o);
  });
}

async function doImport() {
  const f = $('cmbImportFile').value;
  if (!f) { toast('没有可导入的清单'); return; }
  if (!apps.length) { toast('先读应用列表'); return; }
  const out = await sh('cat "' + EXPORT_DIR + '/' + f + '" 2>/dev/null');
  let pkgs = [];
  const txt = String(out || '').trim();
  if (txt.startsWith('{')) {
    try { const j = JSON.parse(txt); pkgs = (j.packages || []).map((x) => x.pkg || x); } catch (e) { }
  } else {
    pkgs = txt.split(/\r?\n/).map((s) => s.split('\t')[0].trim()).filter((x) => x && !x.startsWith('#'));
  }
  if (!pkgs.length) { toast('清单为空或格式不对'); return; }
  const want = new Set(pkgs);
  document.querySelectorAll('#freezeList input[type=checkbox]').forEach((cb) => {
    cb.checked = want.has(cb.dataset.pkg);
  });
  apps.forEach((a) => { a.checked = want.has(a.pkg); });
  refreshFreezeStats();
  $('importRow').classList.add('hidden');
  toast(`导入 ${pkgs.length} 个，已勾选`);
}

// ================= 应用备份 =================
function backupItem(a) {
  const li = document.createElement('li');
  li.className = 'app-item';
  const cb = document.createElement('input');
  cb.type = 'checkbox'; cb.dataset.pkg = a.pkg; cb.checked = !!a.checked;
  cb.addEventListener('change', () => {
    const x = backupApps.find((y) => y.pkg === a.pkg);
    if (x) x.checked = cb.checked;
    updateBackupStats();
  });
  const mid = document.createElement('div');
  mid.className = 'mid';
  mid.innerHTML = midHtml(a);
  const badges = document.createElement('div');
  badges.className = 'badges';
  badges.innerHTML = `<span class="state">${esc(a.versionName || '')}</span><span class="time">${esc(a.installTime || '—')}</span>`;
  li.append(cb, iconEl(a.pkg, a.label), mid, badges);
  return li;
}

function currentBackupList() {
  const withSys = $('chkBackupSystem').checked;
  const kw = (PREF.bkKw || '').trim();
  return backupApps.filter((a) => (withSys || !a.isSystem) && matchKw(a, kw));
}

function renderBackup() {
  renderChunked('backup', 'backupList', currentBackupList(), backupItem);
  updateBackupStats();
}

function updateBackupStats() {
  const list = currentBackupList();
  const sel = checkedIn('#backupList').length;
  setStats('statsBackup', list.length ? `已选 ${sel} / ${list.length}` : '未读取 · 点「加载列表」');
}

async function loadBackupApps() {
  if (busy.bk) { toast('正在读取，请稍等'); return; }
  busy.bk = true;
  setProg('Backup', 4);
  setStats('statsBackup', '读取中…');
  try {
    if (!backupApps.length) {
      backupApps = await withTimeout(buildAllApps((p) => {
        setProg('Backup', p);
        if (p === 25) setStats('statsBackup', '读取中：包列表…');
        else if (p === 75) setStats('statsBackup', '读取中：安装时间…');
      }), 90000, '读取应用列表');
    }
    renderBackup();
  } catch (e) {
    setStats('statsBackup', '读取失败：' + ((e && e.message) || e));
    log('[失败] 备份页读取列表：' + ((e && e.message) || e));
  } finally {
    setProg('Backup', null);
    busy.bk = false;
  }
}

// 最新一次备份里各包的 versionCode（用于增量跳过）
async function recentBackupMap() {
  const out = await sh(`s=$(ls -1 ${BK_ROOT} 2>/dev/null | sort -r | head -1); [ -n "$s" ] && for d in ${BK_ROOT}/$s/*/; do printf '%s\\t' "$(basename "$d")"; tr -d '\\n' < "$d/meta.json" 2>/dev/null; printf '\\n'; done`);
  const map = {};
  String(out || '').split(/\r?\n/).forEach((line) => {
    const i = line.indexOf('\t');
    if (i <= 0) return;
    const p = line.slice(0, i).trim();
    const j = line.slice(i + 1).trim();
    if (!p || !j.startsWith('{')) return;
    try { map[p] = parseInt(JSON.parse(j).versionCode || '0', 10) || 0; } catch (e) { }
  });
  return map;
}

async function freeSpaceMB() {
  const out = await sh('df -k /storage/emulated/0 2>/dev/null | tail -1');
  const f = String(out || '').trim().split(/\s+/);
  const n = parseInt(f[3], 10);
  return isFinite(n) ? Math.round(n / 1024) : null;
}

async function doBackup() {
  const sel = checkedIn('#backupList');
  if (!sel.length) { toast('先勾选要备份的应用'); return; }
  if (busy.bk2) { toast('正在备份'); return; }
  const stamp = stampNow();
  const meta = await loadDumpMeta(true);
  const recent = await recentBackupMap();
  const todo = [], skipped = [];
  for (const p of sel) {
    const vc = meta[p] ? meta[p].vc : null;
    if (vc && recent[p] === vc) skipped.push(p); else todo.push(p);
  }
  const freeMB = await freeSpaceMB();
  if (freeMB != null && freeMB < 300) { toast(`剩余空间只有 ${freeMB}MB，先清点空间`); return; }
  if (!todo.length) {
    setStats('statsBackup', `全部 ${sel.length} 个都已是最新备份，无需再备`);
    toast('无需备份'); return;
  }
  busy.bk2 = true;
  const env = [];
  if ($('chkBkOnlyApk').checked) env.push('WF_NODATA=1');
  if ($('chkBkNoCache').checked) env.push('WF_NOCACHE=1');
  const pre = env.length ? env.join(' ') + ' ' : '';
  $('pathBackup').textContent = `本次备份：内部存储/backup/${stamp}/` + (freeMB != null ? ` · 剩余空间 ${freeMB}MB` : '');
  log(`备份开始：${todo.length} 个${skipped.length ? '（跳过已备 ' + skipped.length + '）' : ''} → ${BK_ROOT}/${stamp}`);
  setProg('Backup', 2);
  let ok = 0;
  const failed = [];
  const CH = 4;
  for (let i = 0; i < todo.length; i += CH) {
    const chunk = todo.slice(i, i + CH);
    const doneN = Math.min(i + chunk.length, todo.length);
    setStats('statsBackup', `备份中 ${i + 1}-${doneN}/${todo.length} · ${chunk[0]}`);
    setProg('Backup', (doneN / todo.length) * 100, `备份 ${doneN}/${todo.length} · ${nameOf(chunk[0])}`);
    await tick();
    const out = await sh(`${pre}sh ${MOD_DIR}/scripts/backup.sh ${stamp} ${chunk.join(' ')}`);
    const lines = String(out || '').trim().split(/\r?\n/).filter(Boolean);
    chunk.forEach((p) => { if (lines.some((l) => l.startsWith('OK ' + p + ' '))) ok++; else failed.push(p); });
    if (lines.length) log(lines.join('\n'));
  }
  // 失败的再试一次
  if (failed.length) {
    log(`重试 ${failed.length} 个：` + failed.join(', '));
    const out = await sh(`${pre}sh ${MOD_DIR}/scripts/backup.sh ${stamp} ${failed.join(' ')}`);
    log(String(out || '').trim());
    const doneSet = new Set();
    String(out || '').split(/\r?\n/).forEach((l) => { const m = /^OK (\S+)/.exec(l); if (m) doneSet.add(m[1]); });
    const rest = failed.filter((p) => !doneSet.has(p));
    ok += failed.length - rest.length;
    failed.length = 0; failed.push(...rest);
  }
  setProg('Backup', null);
  busy.bk2 = false;
  setStats('statsBackup', `备份完成 成功 ${ok}/${sel.length}` + (skipped.length ? ` · 跳过 ${skipped.length}` : '') + (failed.length ? ` · 失败 ${failed.length}` : ''));
  log(`备份完成：成功 ${ok} · 跳过 ${skipped.length} · 失败 ${failed.length}${failed.length ? '（' + failed.join(', ') + '）' : ''}`);
  toast(`备份完成 ${ok}/${sel.length}`);
  await refreshBackupStamps();
}

// ================= 应用恢复 =================
const RESTORE_TEXT = { missing: '未安装', older: '备份更新', same: '同版本', newer: '现装更新', unknown: '已装' };
const RESTORE_TAG = { missing: 'safe', older: 'caution', same: 'dim', newer: 'dim', unknown: 'dim' };

function updateRestorePath(stamp) {
  const el = $('pathRestore');
  if (!el) return;
  el.textContent = stamp
    ? '备份位置：内部存储/backup/' + stamp + '/'
    : '备份位置：内部存储/backup/';
}

async function refreshBackupStamps() {
  const out = await sh(`mkdir -p ${BK_ROOT} 2>/dev/null; ls -1 ${BK_ROOT} 2>/dev/null`);
  const stamps = String(out || '').split(/\r?\n/).map((s) => s.trim()).filter(Boolean);
  const c = $('cmbBackupStamp');
  const keep = currentStamp || c.value;
  c.innerHTML = '';
  if (!stamps.length) {
    const o = document.createElement('option'); o.value = ''; o.textContent = '（暂无备份）'; c.appendChild(o);
    updateRestorePath(''); return;
  }
  stamps.forEach((s) => {
    const o = document.createElement('option'); o.value = s; o.textContent = s; c.appendChild(o);
  });
  const pick = stamps.includes(keep) ? keep : stamps[0];
  c.value = pick;
  currentStamp = pick;
  updateRestorePath(pick);
}

function classifyRestore(meta) {
  for (const a of restoreApps) {
    const cur = meta[a.pkg];
    a.curVc = cur ? cur.vc : null;
    a.curVn = cur ? cur.vn : '';
    if (!a.installed) { a.verdict = 'missing'; a.suggest = true; }
    else if (cur == null || cur.vc == null) { a.verdict = 'unknown'; a.suggest = false; }
    else if (cur.vc > (a.versionCode || 0)) { a.verdict = 'newer'; a.suggest = false; }
    else if (cur.vc === (a.versionCode || 0)) { a.verdict = 'same'; a.suggest = false; }
    else { a.verdict = 'older'; a.suggest = true; }
    a.checked = a.suggest;
  }
}

async function loadRestoreList() {
  if (busy.rs) { toast('正在读取，请稍等'); return; }
  const stamp = $('cmbBackupStamp').value;
  if (!stamp) { toast('还没有备份：先到「应用备份」页备份一次'); return; }
  busy.rs = true;
  setProg('Restore', 4);
  setStats('statsRestore', '读取中：备份目录…');
  updateRestorePath(stamp);
  try {
    await withTimeout(loadRestoreListInner(stamp), 90000, '读取备份清单');
    setProg('Restore', 100);
  } catch (e) {
    setStats('statsRestore', '读取失败：' + ((e && e.message) || e));
    log('[失败] 读取备份清单：' + ((e && e.message) || e));
  } finally {
    setProg('Restore', null);
    busy.rs = false;
  }
}

async function loadRestoreListInner(stamp) {
  currentStamp = stamp;
  const dirs = String(await sh(`ls -1 ${BK_ROOT}/${stamp} 2>/dev/null`)).split(/\r?\n/).map((s) => s.trim()).filter(Boolean);
  setProg('Restore', 20);
  setStats('statsRestore', '读取中：已装应用…');
  const installed = new Set(String(await sh('pm list packages -u') || '').split(/\r?\n/)
    .map((s) => s.replace('package:', '').trim()).filter(Boolean));
  setProg('Restore', 40);
  setStats('statsRestore', '读取中：版本信息…');
  const meta = await loadDumpMeta();
  setProg('Restore', 65);
  const rawMeta = await sh(`for d in ${BK_ROOT}/${stamp}/*/; do printf '%s\\t' "$(basename "$d")"; tr -d '\\n' < "$d/meta.json" 2>/dev/null; printf '\\n'; done`);
  const metaMap = {};
  String(rawMeta || '').split(/\r?\n/).forEach((line) => {
    const i = line.indexOf('\t');
    if (i <= 0) return;
    const p = line.slice(0, i); const j = line.slice(i + 1).trim();
    try { if (j.startsWith('{')) metaMap[p] = JSON.parse(j); } catch (e) { }
  });
  setProg('Restore', 85);
  const sizes = {};
  const duOut = await sh(`du -sk ${BK_ROOT}/${stamp}/*/ 2>/dev/null`);
  String(duOut || '').split(/\r?\n/).forEach((line) => {
    const m = /^(\d+)\s+(.+?)\/?$/.exec(line.trim());
    if (m) sizes[m[2].split('/').pop()] = parseInt(m[1], 10) || 0;
  });
  restoreApps = dirs.map((d) => {
    const j = metaMap[d] || {};
    return {
      pkg: d, label: nameOf(d),
      versionName: j.versionName || '',
      versionCode: parseInt(j.versionCode || '0', 10) || 0,
      installed: installed.has(d),
      isSystem: SYSTEM_RE.test(d),
      sizeKB: sizes[d] || 0
    };
  });
  classifyRestore(meta);
  setStats('statsRestore', '渲染列表…');
  renderRestore();
  const c = { missing: 0, older: 0, same: 0, newer: 0, unknown: 0 };
  restoreApps.forEach((a) => c[a.verdict]++);
  log(`备份 ${stamp}：共 ${restoreApps.length} · 未安装 ${c.missing} · 备份更新 ${c.older} · 同版本 ${c.same} · 现装更新 ${c.newer}`);
}

function restoreItem(a) {
  const li = document.createElement('li');
  li.className = 'app-item' + (a.verdict === 'newer' || a.verdict === 'same' || a.verdict === 'unknown' ? ' dim-item' : '');
  const cb = document.createElement('input');
  cb.type = 'checkbox'; cb.dataset.pkg = a.pkg; cb.checked = !!a.checked;
  cb.addEventListener('change', () => {
    const x = restoreApps.find((y) => y.pkg === a.pkg);
    if (x) x.checked = cb.checked;
    updateRestoreStats();
  });
  const mid = document.createElement('div');
  mid.className = 'mid';
  mid.innerHTML = midHtml(a);
  const badges = document.createElement('div');
  badges.className = 'badges';
  const bk = a.versionName || ('VC ' + a.versionCode);
  const cur = a.installed ? (a.curVn || (a.curVc != null ? 'VC ' + a.curVc : '已装')) : '—';
  badges.innerHTML = `<span class="tag ${RESTORE_TAG[a.verdict]}">${RESTORE_TEXT[a.verdict]}</span>` +
    `<span class="state">备份 ${esc(bk)}${a.sizeKB ? ' · ' + fmtSize(a.sizeKB) : ''}</span><span class="time">现装 ${esc(cur)}</span>`;
  li.append(cb, iconEl(a.pkg, a.label), mid, badges);
  return li;
}

function currentRestoreList() {
  const withSys = $('chkRestoreSystem').checked;
  return restoreApps.filter((a) => withSys || !a.isSystem);
}

function renderRestore() {
  renderChunked('restore', 'restoreList', currentRestoreList(), restoreItem);
  updateRestoreStats();
}

function restoreCounts() {
  const c = { missing: 0, older: 0, same: 0, newer: 0, unknown: 0 };
  restoreApps.forEach((a) => c[a.verdict]++);
  return c;
}

function updateRestoreStats() {
  if (!restoreApps.length) { setStats('statsRestore', '未读取 · 点「读取备份」'); return; }
  const list = currentRestoreList();
  const c = restoreCounts();
  const selPkgs = checkedIn('#restoreList');
  const sel = selPkgs.length;
  const sizeKB = restoreApps.filter((a) => selPkgs.includes(a.pkg)).reduce((n, a) => n + (a.sizeKB || 0), 0);
  const sizeTxt = sizeKB ? ' · 约 ' + fmtSize(sizeKB) : '';
  setStats('statsRestore', `已选 ${sel}/${list.length}${sizeTxt} · 未安装 ${c.missing} · 备份更新 ${c.older} · 同版本 ${c.same} · 现装更新 ${c.newer}` +
    (c.unknown ? ` · 未识别 ${c.unknown}` : ''));
}

function pickRestore(mode) {
  document.querySelectorAll('#restoreList input[type=checkbox]').forEach((cb) => {
    const a = restoreApps.find((x) => x.pkg === cb.dataset.pkg);
    if (!a) { cb.checked = false; return; }
    if (mode === 'missing') cb.checked = a.verdict === 'missing';
    else if (mode === 'older') cb.checked = a.verdict === 'older';
    else if (mode === 'all') cb.checked = true;
    else cb.checked = false;
    a.checked = cb.checked;
  });
  updateRestoreStats();
}

function fmtSize(kb) {
  if (!kb) return '';
  if (kb < 1024) return kb + 'KB';
  if (kb < 1024 * 1024) return (kb / 1024).toFixed(kb < 10240 ? 1 : 0) + 'MB';
  return (kb / 1024 / 1024).toFixed(1) + 'GB';
}

function classifyInstallError(text) {
  const t = String(text || '');
  if (/-99|code 82/.test(t)) return 'ColorOS 安装校验拦截（-99）';
  if (/INSTALL_FAILED_VERSION_DOWNGRADE/i.test(t)) return '降级安装被拒';
  if (/INSTALL_FAILED_INSUFFICIENT_STORAGE|No space left/i.test(t)) return '空间不足';
  if (/INSTALL_FAILED_UPDATE_INCOMPATIBLE|signatures do not match/i.test(t)) return '签名不一致';
  if (/INSTALL_FAILED_OLDER_SDK|low-target/i.test(t)) return '目标 SDK 过低';
  if (/INSTALL_FAILED_INVALID_APK/i.test(t)) return 'APK 损坏';
  return '';
}

async function doRestore() {
  const sel = checkedIn('#restoreList');
  if (!sel.length) { toast('先勾选要恢复的应用'); return; }
  if (!currentStamp) { toast('请先读取备份'); return; }
  if (busy.rs2) { toast('正在恢复'); return; }
  busy.rs2 = true;
  const freeMB = await freeSpaceMB();
  if (freeMB != null && freeMB < 300) { setStats('statsRestore', `剩余空间 ${freeMB}MB，先清空间再恢复`); busy.rs2 = false; return; }
  const rmode = ($('cmbRMode') && $('cmbRMode').value) || 'all';
  const RMODE_TEXT = { all: 'APK+数据', apk: '只 APK', data: '只数据' };
  const preR = rmode === 'all' ? '' : 'WF_RMODE=' + rmode + ' ';
  if (rmode === 'data' && !restoreApps.filter((a) => sel.includes(a.pkg)).every((a) => a.installed)) {
    toast('「只恢复数据」要求应用已安装，未安装的会被跳过');
  }
  log(`恢复开始：${sel.length} 个 ← ${BK_ROOT}/${currentStamp} · 方式 ${RMODE_TEXT[rmode]}` + (freeMB != null ? ` · 剩余 ${freeMB}MB` : ''));
  await sh('for g in ' + GUARD.join(' ') + '; do pm disable-user "$g" >/dev/null 2>&1; done');
  setProg('Restore', 2);
  let ok = 0;
  const failed = [];
  const CH = 4;
  for (let i = 0; i < sel.length; i += CH) {
    const chunk = sel.slice(i, i + CH);
    const doneN = Math.min(i + chunk.length, sel.length);
    setStats('statsRestore', `恢复中 ${i + 1}-${doneN}/${sel.length} · ${chunk[0]}`);
    setProg('Restore', (doneN / sel.length) * 100, `恢复 ${doneN}/${sel.length} · ${nameOf(chunk[0])}`);
    await tick();
    const out = await sh(`${preR}sh ${MOD_DIR}/scripts/restore.sh ${currentStamp} ${chunk.join(' ')}`);
    log(String(out || '').trim());
    const done = new Set();
    String(out || '').split(/\r?\n/).forEach((l) => { const m = /^RESTORED (\S+)/.exec(l); if (m) done.add(m[1]); });
    chunk.forEach((p) => { if (done.has(p)) ok++; else failed.push(p); });
  }
  if (failed.length) {
    log(`重试 ${failed.length} 个：` + failed.join(', '));
    const out = await sh(`${preR}sh ${MOD_DIR}/scripts/restore.sh ${currentStamp} ${failed.join(' ')}`);
    log(String(out || '').trim());
    const done = new Set();
    String(out || '').split(/\r?\n/).forEach((l) => { const m = /^RESTORED (\S+)/.exec(l); if (m) done.add(m[1]); });
    const rest = failed.filter((p) => !done.has(p));
    ok += failed.length - rest.length;
    failed.length = 0; failed.push(...rest);
  }
  setProg('Restore', null);
  await sh('for g in ' + GUARD.join(' ') + '; do pm enable "$g" >/dev/null 2>&1; done');
  // 恢复后复核：装了哪些、版本对不对
  const check = sel.slice(0, 40);
  const vout = await sh(check.map((p) => `printf '%s\\t' "${p}"; dumpsys package "${p}" 2>/dev/null | grep -m1 versionCode= || echo MISSING`).join('; '));
  const bad = [];
  String(vout || '').split(/\r?\n/).forEach((line) => {
    const i = line.indexOf('\t');
    if (i <= 0) return;
    const p = line.slice(0, i).trim();
    const rest = line.slice(i + 1);
    if (/MISSING/.test(rest)) { bad.push(p + '（没装上）'); return; }
    const m = /versionCode=(\d+)/.exec(rest);
    const a = restoreApps.find((x) => x.pkg === p);
    if (m && a && a.versionCode && parseInt(m[1], 10) !== a.versionCode) bad.push(p + '（版本不符）');
  });
  busy.rs2 = false;
  log(`恢复完成：成功 ${ok}/${sel.length} · 失败 ${failed.length}` + (bad.length ? ' · 复核异常：' + bad.join(', ') : ''));
  const hints = [...new Set(failed.map((p) => classifyInstallError(String(vout || ''))))].filter(Boolean);
  const doneMsg = `恢复完成（${RMODE_TEXT[rmode]}）成功 ${ok}/${sel.length}` + (failed.length ? ` · 失败 ${failed.length}${hints.length ? '（' + hints.join('；') + '）' : ''}` : '') + (bad.length ? ' · 复核异常 ' + bad.length : '');
  toast(`恢复 ${ok}/${sel.length}`);
  await loadRestoreList();
  setStats('statsRestore', doneMsg);
}

const LB_SH = MOD_DIR + '/scripts/launcher.sh';
const LB_ORDER = ['social', 'video', 'shop', 'music', 'travel', 'read', 'finance', 'office', 'photo',
  'net', 'game', 'mkt', 'file', 'home', 'device', 'util', 'core', 'other'];
const LB_LABEL = {
  social: '社交', video: '视频', shop: '购物', music: '音乐', travel: '出行', read: '阅读学习',
  finance: '金融', office: '办公', photo: '摄影', net: '网络加速', game: '游戏', mkt: '应用市场',
  file: '文件下载', home: '家电遥控', device: '设备检测', util: '日常工具', core: '玩机调试', other: '其他'
};
// 分类规则（顺序优先命中，与 PC 端 CategoryRules 一致；包名小写子串）
const LB_RULES = [
  ['social', ['tencent.mm', 'wechat', 'com.qq.', 'tencent.mobileqq', 'tencent.qt.sns', 'telegram', 'challegram', 'whatsapp', 'weibo', 'weico.international', 'tieba', 'xingin', 'discord', 'signal', 'line.', 'kakao', 'dingtalk', 'rimet', 'work.weixin', 'reddit', 'oneplus.bbs', 'oneplus.member']],
  ['video', ['youtube', 'youku', 'bilibili', 'danmaku.bili', 'bilibilas', 'ugc.aweme', 'douyin', 'kuaishou', 'kwai', 'gifmaker', 'iqiyi', 'mgtv', 'qqlive', 'vimeo', 'video', 'netflix', 'primevideo', 'hbo', 'cntv', 'mytv', 'tclplus', 'lizongying', 'moviepro', 'biliroaming', 'tvd1', 'weishi']],
  ['music', ['cloudmusic', 'kuwo', 'toside.music', 'music', 'audio', 'player', 'song', 'kuaihou', 'kugou', 'qmusic', 'ximalaya', 'kwaiching.dj']],
  ['shop', ['taobao', 'tmall', 'idlefish', 'sankuai.meituan', 'jd.', 'jingdong', 'pdd', 'pinduoduo', 'alibaba', 'eleme', 'meituan', 'shopping', 'shop.', 'buy', 'taoxu', 'beijinglife', 'smzdm', 'fanli', 'kaoshibaodian', 'mall', 'xiaomi.youpin', 'kwaiching.tao']],
  ['read', ['reader', 'novel', 'book', 'read', 'zhihu', 'literature', 'mang', 'comic', 'cimoc', 'rss', 'feed', 'shanbay', 'dict', 'recite', 'sentence', 'listen', 'study', 'xdf', 'news', 'english', 'vocab', 'duolingo', 'liulishuo', 'maimemo', 'langeasy', 'zikao', 'chsi', 'college.search', 'douban', 'legado', 'tongyi', 'deepseek.chat', 'bard', 'kimichat', 'hunyuan', 'grok', 'classroom', 'edu', 'exam8', 'aitutor', 'compiler', 'vopen', 'woodenletter', 'search', 'sticktoit', 'abctime']],
  ['travel', ['map', 'navi', 'ride', 'taxi', 'flight', 'train', 'changan', 'cvim', 'vehicle', 'car', '12306', 'didi', 'amap', 'baidu.map', 'yiche', 'motorfans', 'tongcheng', 'beidou', 'motocircle', 'smartcity']],
  ['finance', ['bank', 'pay', 'wallet', 'fund', 'stock', 'finance', 'insurance', 'alipay', 'cmb', 'icbc', 'ccb', 'psbc']],
  ['office', ['wps', 'office', 'doc', 'mail', 'calendar', 'note', 'translate', 'docs', 'sheet', 'slides', 'moffice', 'kingsoft', 'qtranslator', 'gtext', 'translator', 'contacts', 'contact']],
  ['photo', ['camera', 'gallery', 'photo', 'edit', 'snapseed', 'gcam', 'agc', 'image', 'picture', 'picfolder', 'lightroom', 'kdraw']],
  ['net', ['vpn', 'v2ray', 'shadow', 'proxy', 'clash', 'trojan', 'sing-box', 'surfboard', 'rocket', 'accelerator', '.uu', 'netease.uu', 'box.vpn', 'lantern', 'network.xf', 'vnet.tech', 'flix', 'topwave', 'androil', 'hook.ads']],
  ['game', ['game', 'minecraft', 'puzzle', 'rpg', 'taptap', 'steam', 'playgames', 'netease.gl', '7723', 'noodlecake', 'paninbros', 'zeptolab', 'altosa', 'crazyword', 'emu', 'yuzu', 'glng', 'ctr2', 'klotski', 'geometrydash', 'geometryjump', 'angrybirds', 'rovio', 'zynga', 'gogogo', 'balatro', 'gofree', 'gj2x', 'heimalou', 'paixu', 'guangdiu', 'lltskb', 'cellular_z', 'abouu']],
  ['mkt', ['coolapk', 'apkpure', 'liteapks', 'stores', 'market', 'vending', 'themestore', 'googleinstaller', 'packageinstall', 'privacyspace', 'gspace', 'launcher', 'nova', 'appstore']],
  ['file', ['filemanager', 'estrongs', 'rootexplorer', 'speedsoftware', 'netdisk', 'ctfile', 'pan', 'networkdisk', 'downloader', 'xunlei', 'utorrent', 'download', 'localsend', 'mfiles', 'cloudcalculate']],
  ['home', ['uhome', 'smarthome', 'mitv', 'tvassistant', 'kookong', 'remotecontroller', 'duokan', 'consumerir', 'cctvviewer']],
  ['device', ['accubattery', 'aida64', 'ampere', 'batteryinfo', 'socmark', 'nativetest', 'devcheck', 'soundmeter', 'speedometer', 'perfmon', 'ludashi', 'ainas', 'probe']],
  ['util', ['calculator', 'calc', 'weather', 'mjweather', 'ocr', 'asr', 'screenshot', 'ruler', 'fakelocation', 'xlocation', 'rotation', 'clean', 'sms.forwarder', 'voicer', 'inputmethod', 'browser', 'mtt', 'emmx', 'via', 'chrome', 'wifilocating', 'wifimanager', 'router', 'health', 'earphone', 'brickmode', 'setting', 'shortcuts', 'alarmclock', 'compass', 'soundrecorder', 'aipaper', 'tips', 'perception', 'bigbang', 'xiachufang', 'idormy', 'fobwifi', 'mms', 'rotate', 'roaming']],
  ['core', ['toolbox', 'libchecker', 'mt.plus', 'vtools', 'brevent', 'lsposed', 'anywhere', 'cleaner', 'cpu', 'root', 'superuser', 'kernel', 'adjust', 'customiuizer', 'where', 'dcdimming', 'forwarder', 'guise', 'hidebllist', 'installer', 'gnirehtet', 'captive', 'xposed', 'tcg', 'vmos', 'vmbox', 'omutools', 'mutools', 'luckytool', 'hyperceiler', 'mihelper', 'hyperstar', 'konabess', 'applistdetector', 'appops', 'shizuku', 'hook', 'sai', 'system', 'shell', 'sposed', 'locker', 'freezeit', 'freeform', 'panel', 'superlist', 'titaniumbackup', 'swiftbackup', 'toolkit', 'shortcutcreator', 'mahoshojo', 'backuprestore', 'digitalwellbeing', 'familyguard', 'mobilesecurity', 'thermal_test', 'zlib', 'wan.tools', 'ksuwebui', 'sideloader']]
];
const LB_POP_TOP = ['tencent.mm', 'tencent.mobileqq', 'work.weixin', 'rimet', 'dingtalk', 'telegram', 'tieba', 'weibo',
  'ugc.aweme', 'douyin', 'kuaishou', 'smile.gifmaker', 'danmaku.bili', 'bilibili', 'youku', 'iqiyi', 'mgtv', 'qqlive',
  'cloudmusic', 'qmusic', 'kugou', 'kuwo', 'salt.music', 'toside.music',
  'taobao', 'tmall', 'idlefish', 'jd.', 'jingdong', 'pdd', 'pinduoduo', 'meituan', 'eleme', 'alipay', 'unionpay', 'smzdm',
  'amap', 'autonavi', 'baidu.map', 'didi', '12306', 'tongcheng',
  'weread', 'netdisk', 'baidu.search', 'wps', 'kingsoft', 'legado',
  'tongyi', 'kimichat', 'deepseek.chat', 'hunyuan', 'grok', 'bard', 'wechat'];
const LB_POP_CAT = { social: 2, video: 2, music: 2, shop: 2, travel: 2, read: 2, photo: 2, office: 1, util: 1, file: 1, home: 1, device: 1 };

const LB_COLS = 4, LB_ROWS = 6, LB_FCOLS = 3, LB_PER_SCREEN = LB_COLS * LB_ROWS;

let lbEnv = null;    // 环境自检结果
let lbRows = null;   // 当前桌面行
let lbPlan = null;   // 生成的方案
let lbArm = 0;       // 二次确认
let lbDefault = null;                    // 默认分组（内部存储/backup/wf_learned_plan.json）
let lbMode = 'learned';                  // learned=沿用布局（默认分组/当前桌面）/ auto=按 18 类重排
const LB_PLAN_FILE = BK_ROOT + '/wf_learned_plan.json';

function lbPkgOf(intent) {
  const m = /component=([^\/;]+)\//.exec(intent || '');
  return m ? m[1] : '';
}
function lbClassify(pkg) {
  const low = String(pkg || '').toLowerCase();
  for (const [key, ms] of LB_RULES) for (const m of ms) if (low.includes(m)) return key;
  return 'other';
}
function lbTier(pkg, cat) {
  const low = String(pkg || '').toLowerCase();
  for (const m of LB_POP_TOP) if (low.includes(m)) return 3;
  return LB_POP_CAT[cat] != null ? LB_POP_CAT[cat] : 1;
}
function lbQ(s) { return String(s == null ? '' : s).replace(/'/g, "''"); }

function lbParseRows(text) {
  const out = [];
  for (const line of String(text || '').split('\n')) {
    if (!line || !line.trim()) continue;
    const f = line.split('\t');
    if (f.length < 9) continue;
    const id = parseInt(f[0], 10);
    if (!isFinite(id)) continue;
    out.push({
      id, type: parseInt(f[1], 10) || 0, cont: parseInt(f[2], 10),
      screen: parseInt(f[3], 10) || 0,
      x: f[4] === '' ? null : parseInt(f[4], 10),
      y: f[5] === '' ? null : parseInt(f[5], 10),
      rank: parseInt(f[6], 10) || 0,
      title: f[7] || '', intent: f[8] || '', pkg: lbPkgOf(f[8])
    });
  }
  return out;
}

// 从当前桌面学出「文件夹名 + 成员顺序」（当前位置/归属）
function lbLearnFolders(rows) {
  const icons = rows.filter((r) => r.type === 0);
  const out = [];
  for (const f of rows.filter((r) => r.type === 3)) {
    const name = String(f.title || '').replace(/\xa0/g, ' ').trim();
    const mem = icons.filter((r) => r.cont === f.id && r.pkg);
    mem.sort((a, b) => (a.rank - b.rank) || ((a.y ?? 0) - (b.y ?? 0)) || ((a.x ?? 0) - (b.x ?? 0)));
    const pkgs = [];
    for (const m of mem) if (pkgs.indexOf(m.pkg) < 0) pkgs.push(m.pkg);
    out.push({ name: name || ('文件夹' + f.id), members: pkgs, id: f.id, screen: f.screen });
  }
  out.sort((a, b) => (a.screen - b.screen) || (a.id - b.id));
  return out;
}

async function lbLoadDefault() {
  const txt = await sh('cat ' + LB_PLAN_FILE + ' 2>/dev/null');
  if (!txt || !String(txt).trim()) { lbDefault = null; return null; }
  try {
    const j = JSON.parse(String(txt));
    if (j && Array.isArray(j.folders)) {
      lbDefault = {
        updatedAt: j.updatedAt || 0,
        folders: j.folders.filter((f) => f && f.name && Array.isArray(f.members))
          .map((f) => ({ name: String(f.name).replace(/\xa0/g, ' ').trim(), members: f.members.filter(Boolean) }))
      };
      return lbDefault;
    }
  } catch (e) { log('[默认分组] 解析失败：' + ((e && e.message) || e)); }
  lbDefault = null;
  return null;
}

async function lbSaveDefault() {
  if (!lbRows) { toast('先点「读取当前桌面」'); return; }
  const folders = lbLearnFolders(lbRows).filter((f) => f.members.length);
  if (!folders.length) { setStats('statsDesktop', '当前桌面没有文件夹，没什么可学的（可以直接按 18 类重排）'); return; }
  const doc = { updatedAt: Date.now(), source: 'current-layout', folders: folders.map((f) => ({ name: f.name, members: f.members })) };
  await sh('mkdir -p ' + BK_ROOT + ' 2>/dev/null');
  await shRaw('cat > ' + LB_PLAN_FILE + " <<'WFJ'\n" + JSON.stringify(doc, null, 1) + '\nWFJ');
  lbDefault = { updatedAt: doc.updatedAt, folders: doc.folders };
  setStats('statsDesktop', '已存为默认分组：' + folders.length + ' 个文件夹 · 以后「沿用布局」就用它（随时可清除）');
  log('默认分组已保存：' + LB_PLAN_FILE);
}

async function lbClearDefault() {
  await sh('rm -f ' + LB_PLAN_FILE);
  lbDefault = null;
  setStats('statsDesktop', '已清除默认分组 · 「沿用布局」将改用当前桌面上的现成归属');
  log('默认分组已删除');
}

function lbBuildPlan(rows, learnedFolders) {
  const icons = rows.filter((r) => r.type === 0);
  const foldersOld = rows.filter((r) => r.type === 3);
  let maxId = 0;
  for (const r of rows) if (r.id > maxId) maxId = r.id;

  const pkgIds = {};        // 包名 → 图标行 _id 列表（同包多入口）
  const dockIds = {};       // Dock 行 _id（保持原位）
  const titleOf = {};
  for (const r of icons) {
    if (r.cont === -101) dockIds[r.id] = 1;
    if (!r.pkg) continue;
    (pkgIds[r.pkg] = pkgIds[r.pkg] || []).push(r.id);
    if (r.cont !== -101 && r.title && !titleOf[r.pkg]) titleOf[r.pkg] = r.title.replace(/\xa0/g, ' ').trim();
  }

  const learned = (learnedFolders || []).filter((f) => f && f.name && f.members && f.members.length);
  const covered = {};
  for (const f of learned) for (const m of f.members) covered[m] = 1;

  const byCat = {};
  for (const pkg of Object.keys(pkgIds)) {
    const ids = pkgIds[pkg];
    if (!ids.some((id) => !dockIds[id])) continue;   // 只有 Dock 入口的包不归文件夹
    if (covered[pkg]) continue;                      // 已由布局指定归属，不再按规则动它
    const cat = lbClassify(pkg);
    (byCat[cat] = byCat[cat] || []).push({ pkg, title: titleOf[pkg] || pkg.split('.').pop(), tier: lbTier(pkg, cat) });
  }
  for (const k of Object.keys(byCat)) {
    byCat[k].sort((a, b) => (b.tier - a.tier) || a.title.localeCompare(b.title, 'zh'));
  }

  const cats = [];
  const nameSeen = {};
  for (const f of learned) {
    let label = f.name;
    if (nameSeen[label]) { let n = 2; while (nameSeen[label + n]) n++; label = label + n; }
    nameSeen[label] = 1;
    const items = [];
    for (const p of f.members) if (pkgIds[p]) items.push({ pkg: p, title: titleOf[p] || p.split('.').pop() });
    if (items.length) cats.push({ key: 'learned:' + label, label, items, fromLayout: true });
  }
  for (const key of LB_ORDER) {
    if (!byCat[key] || !byCat[key].length) continue;
    const label = LB_LABEL[key];
    const same = cats.filter((c) => c.label === label)[0];
    const mapped = byCat[key].map((x) => ({ pkg: x.pkg, title: x.title }));
    if (same) same.items = same.items.concat(mapped);   // 同名：并进已有文件夹，不覆盖原归属与顺序
    else { cats.push({ key, label, items: mapped }); nameSeen[label] = 1; }
  }

  const ms = Date.now();
  const sql = [];
  sql.push('BEGIN;');
  sql.push('DELETE FROM singledesktopitems WHERE itemType=3;');
  const movedIds = {};
  const movedPkgs = {};
  let fid = maxId;
  cats.forEach((c, ci) => {
    fid += 1;
    const screen = ci < LB_PER_SCREEN ? 1 : 2;
    const idx = ci < LB_PER_SCREEN ? ci : ci - LB_PER_SCREEN;
    const cx = idx % LB_COLS;
    const cy = Math.floor(idx / LB_COLS) % LB_ROWS;
    sql.push('INSERT INTO singledesktopitems ' +
      '(_id,title,intent,container,screen,cellX,cellY,vCellX,vCellY,spanX,spanY,itemType,' +
      'appWidgetId,iconPackage,iconResource,icon,appWidgetProvider,modified,restored,' +
      'profileId,rank,options,appWidgetSource,user_id,iconType,card_type,card_host_id,' +
      'service_id,card_category,editable_attributes,theme_card_identification,recommendId) VALUES (' +
      fid + ",char(160)||'" + lbQ(c.label) + "',NULL,-100," + screen + ',' + cx + ',' + cy + ',NULL,NULL,1,1,3,' +
      '-1,NULL,NULL,NULL,NULL,' + ms + ',0,0,' + ci + ',0,-1,0,NULL,-1,1,NULL,-1,0,0,-1);');
    let rank = 0;
    let any = false;
    for (const it of c.items) {
      for (const id of (pkgIds[it.pkg] || [])) {
        if (dockIds[id]) continue;
        sql.push('UPDATE singledesktopitems SET container=' + fid + ',screen=0,rank=' + rank +
          ',cellX=' + (rank % LB_FCOLS) + ',cellY=' + Math.floor(rank / LB_FCOLS) +
          ',modified=' + ms + ' WHERE _id=' + id + ';');
        movedIds[id] = 1;
        rank += 1;
        any = true;
      }
      if (any) movedPkgs[it.pkg] = 1;
    }
    c.folderId = fid;
    c.count = rank;
    c.screen = screen;
  });
  // 未归类的图标留在根；原文件夹行已删，成员自动落回根
  sql.push('UPDATE singledesktopitems SET container=-100 WHERE itemType=0 AND container NOT IN ' +
    '(SELECT _id FROM singledesktopitems WHERE itemType=3) AND container<>-101;');

  // 根图标紧凑重排：文件夹占前 N 格，其余图标紧随，4×6 折屏
  const rootIcons = icons.filter((r) => !movedIds[r.id] && r.cont !== -101);
  rootIcons.sort((a, b) => (a.screen - b.screen) || ((a.y ?? 0) - (b.y ?? 0)) || ((a.x ?? 0) - (b.x ?? 0)) || (a.rank - b.rank));
  let slot = cats.length;
  for (const r of rootIcons) {
    const cx = slot % LB_COLS;
    const cy = Math.floor(slot / LB_COLS) % LB_ROWS;
    const sc = Math.floor(slot / LB_PER_SCREEN);
    sql.push('UPDATE singledesktopitems SET screen=' + sc + ',cellX=' + cx + ',cellY=' + cy +
      ',modified=' + ms + ' WHERE _id=' + r.id + ';');
    slot += 1;
  }
  sql.push('COMMIT;');
  return {
    cats,
    sql: sql.join('\n'),
    folders: cats.length,
    moved: Object.keys(movedPkgs).length,
    rootLeft: rootIcons.length,
    oldFolders: foldersOld.length,
    pages: Math.ceil((cats.length + rootIcons.length) / LB_PER_SCREEN)
  };
}

function lbRenderPlan() {
  const ul = $('desktopList');
  if (!ul) return;
  ul.innerHTML = '';
  if (!lbPlan) return;
  const frag = document.createDocumentFragment();
  lbPlan.cats.forEach((c) => {
    const li = document.createElement('li');
    li.className = 'app-item';
    const mid = document.createElement('div');
    mid.className = 'mid';
    const items = c.items || [];
    const names = items.slice(0, 8).map((x) => esc(x.title)).join(' · ');
    const more = items.length > 8 ? ' 等' : '';
    mid.innerHTML = '<div class="name">' + esc(c.label) + '（' + c.count + '）' +
      (c.fromLayout ? ' <span class="tag">沿用</span>' : '') + '</div>' +
      '<div class="pkg">' + (c.screen != null ? '桌面第 ' + c.screen + ' 屏' : '') + (c.folderId ? ' · 第 ' + c.folderId + ' 号文件夹' : '') + '</div>' +
      '<div class="desc">' + names + more + '</div>';
    li.appendChild(mid);
    frag.appendChild(li);
  });
  ul.appendChild(frag);
}

async function lbEnvCheck() {
  if (busy.lb) { toast('正在检查，请稍等'); return; }
  busy.lb = true;
  setStats('statsDesktop', '正在自检环境…');
  setProg('Desktop', 8, '自检：sqlite3 / 桌面库');
  try {
    await tick();
    const out = await withTimeout(sh('sh ' + LB_SH + ' check 2>&1'), 30000, '环境自检');
    setProg('Desktop', 100, '自检完成');
    const env = {};
    for (const line of String(out || '').split('\n')) {
      const i = line.indexOf('=');
      if (i > 0) env[line.slice(0, i).trim()] = line.slice(i + 1).trim();
    }
    lbEnv = env;
    log('—— 桌面环境自检 ——');
    log((out || '').trim());
    if (!env.OK) {
      setStats('statsDesktop', env.ERR ? ('不可用：' + env.ERR) : '自检未通过 · 看日志');
      await lbLoadDefault();
    } else {
      setStats('statsDesktop', '就绪 · 文件夹 ' + (env.FOLDERS || 0) + ' · 图标 ' + (env.ICONS || 0) +
        ' · Dock ' + (env.DOCK || 0) +
        (lbDefault && lbDefault.folders.length ? ' · 默认分组 ' + lbDefault.folders.length + ' 个' : ''));
    }
  } catch (e) {
    setStats('statsDesktop', '自检失败：' + ((e && e.message) || e));
    log('[失败] 环境自检：' + ((e && e.message) || e));
  }
  hideProgSoon('Desktop');
  busy.lb = false;
}

async function lbRead() {
  if (busy.lb) { toast('正在读取，请稍等'); return; }
  busy.lb = true;
  setStats('statsDesktop', '正在读取当前桌面布局…（最长 30 秒）');
  setProg('Desktop', 10, '读取桌面库…');
  try {
    await tick();
    const out = await withTimeout(sh('sh ' + LB_SH + ' read 2>&1'), 30000, '读取桌面');
    setProg('Desktop', 100, '读取完成');
    const rows = lbParseRows(out);
    if (!rows.length) {
      setStats('statsDesktop', '没读到内容 · 先点「环境自检」');
      busy.lb = false;
      return;
    }
    lbRows = rows;
    const icons = rows.filter((r) => r.type === 0).length;
    const folders = rows.filter((r) => r.type === 3).length;
    const widgets = rows.filter((r) => r.type === 107 || r.type === 100).length;
    setStats('statsDesktop', '已读取 · 图标 ' + icons + ' · 文件夹 ' + folders + ' · 部件 ' + widgets);
    log('已读取桌面布局：' + rows.length + ' 行');
  } catch (e) {
    setStats('statsDesktop', '读取失败：' + ((e && e.message) || e) + ' · 可再点「读取当前桌面」重试');
    log('[失败] 读取桌面：' + ((e && e.message) || e));
  }
  hideProgSoon('Desktop');
  busy.lb = false;
}

async function lbPreview() {
  if (!lbRows) { toast('先点「读取当前桌面」'); setStats('statsDesktop', '先点「读取当前桌面」读取布局'); return; }
  setProg('Desktop', 20, '生成方案…');
  await tick();
  if (lbMode === 'newonly') {
    lbPlan = lbBuildPlanNewOnly(lbRows);
    lbPlan.cats = [{ label: '新应用归位', count: lbPlan.moved }];
    lbRenderPlan();
    setStats('statsDesktop', '方案 · ' + lbDiffText(lbPlan) + ' · 现有图标和文件夹位置一律不动');
    log('方案已生成：' + lbDiffText(lbPlan) + (lbPlan.added.length ? ' / ' + lbPlan.added.slice(0, 10).join(' ') : ''));
    setProg('Desktop', 100, '方案已生成');
    hideProgSoon('Desktop');
    return;
  }
  const fromDefault = lbMode === 'learned' && lbDefault && lbDefault.folders && lbDefault.folders.length;
  const learned = lbMode === 'learned'
    ? (fromDefault ? lbDefault.folders : lbLearnFolders(lbRows))
    : null;
  lbPlan = lbBuildPlan(lbRows, learned);
  lbPlan.learnedCount = learned ? learned.filter((f) => f.members && f.members.length).length : 0;
  lbPlan.source = learned
    ? (fromDefault ? '默认分组（' + new Date(lbDefault.updatedAt || Date.now()).toLocaleString() + ' 学习）' : '当前桌面布局')
    : '18 类规则';
  lbRenderPlan();
  setStats('statsDesktop', '方案 · 文件夹 ' + lbPlan.folders + '（沿用 ' + lbPlan.learnedCount + '）· 归入 ' +
    lbPlan.moved + ' · 桌面留 ' + lbPlan.rootLeft + ' · ' + lbPlan.pages + ' 屏 · ' + lbPlan.source);
  log('方案已生成：来源 ' + lbPlan.source + ' / 文件夹 ' + lbPlan.folders + ' / 归入 ' + lbPlan.moved +
    ' / 桌面残留 ' + lbPlan.rootLeft + ' / 原文件夹 ' + lbPlan.oldFolders);
  setProg('Desktop', 100, '方案已生成');
  hideProgSoon('Desktop');
}

async function lbWriteSql(sql) {
  const lines = String(sql).split('\n');
  const step = 150;
  await sh('rm -f /data/local/tmp/wf_plan.sql');
  for (let i = 0; i < lines.length; i += step) {
    setProg('Desktop', 5 + (i / lines.length) * 55, `写入方案 SQL ${Math.min(i + step, lines.length)}/${lines.length} 行`);
    await tick();
    const part = lines.slice(i, i + step).join('\n');
    const op = i === 0 ? '>' : '>>';
    const out = (await shRaw('cat ' + op + ' /data/local/tmp/wf_plan.sql <<\'WFSQL\'\n' + part + '\nWFSQL')).stdout || '';
    if (out && /error|denied|not found/i.test(out)) { log('[写方案] ' + out.trim()); }
  }
  const chk = await sh('wc -l < /data/local/tmp/wf_plan.sql');
  log('方案 SQL 已写入：' + String(chk || '').trim() + ' 行');
}

async function lbApply() {
  if (!lbPlan) { toast('先点「生成并预览」'); return; }
  if (!lbEnv || !lbEnv.OK) { toast('先点「环境自检」确认可用'); setStats('statsDesktop', '先点「环境自检」'); return; }
  const now = Date.now();
  if (!lbArm || now - lbArm > 10000) {
    lbArm = now;
    $('btnLbApply').textContent = '确认写入（10 秒内再点）';
    setStats('statsDesktop', (lbDiffText(lbPlan) ? lbDiffText(lbPlan) + ' · ' : '') + '再点一次「确认写入」即改桌面库（会先自动备份，可回滚）');
    setTimeout(() => { lbArm = 0; const b = $('btnLbApply'); if (b) b.textContent = '应用整理'; }, 10500);
    return;
  }
  lbArm = 0;
  $('btnLbApply').textContent = '应用整理';
  if (busy.lb) { toast('正在执行，请稍等'); return; }
  busy.lb = true;
  setStats('statsDesktop', '正在写入…停桌面进程 + 写库（约 5–20 秒）');
  setProg('Desktop', 3, '准备写入桌面库');
  try {
    await tick();
    await lbWriteSql(lbPlan.sql);
    setProg('Desktop', 65, '停桌面进程 + 写库…');
    await tick();
    const out = await withTimeout(sh('sh ' + LB_SH + ' apply /data/local/tmp/wf_plan.sql 2>&1'), 90000, '写入桌面库');
    log((out || '').trim());
    if (/^OK /m.test(out || '')) {
      setProg('Desktop', 88, '校验结果…');
      const expectFolders = lbMode === 'newonly' ? null : lbPlan.folders;
      await lbVerify(expectFolders);
      setProg('Desktop', 100, '已写入');
      setStats('statsDesktop', '已写入 · 按 Home 键回桌面看效果；若还是旧布局，再点一次「应用整理」（首次常被残留进程回写）');
      toast('已写入，回桌面看效果');
      lbRows = null; lbPlan = null;
      $('desktopList').innerHTML = '';
    } else {
      setStats('statsDesktop', '写入没成功 · 看日志（原库已自动备份，可点「回滚上次」）');
    }
  } catch (e) {
    setStats('statsDesktop', '写入失败：' + ((e && e.message) || e) + ' · 原库已自动备份，可「回滚上次」');
    log('[失败] 写入桌面库：' + ((e && e.message) || e));
  }
  hideProgSoon('Desktop', 1200);
  busy.lb = false;
}

async function lbRollback() {
  if (busy.lb) { toast('正在执行，请稍等'); return; }
  const now = Date.now();
  if (!lbArm || now - lbArm > 10000) {
    lbArm = now;
    $('btnLbRollback').textContent = '确认回滚（10 秒内再点）';
    setStats('statsDesktop', '再点一次「确认回滚」用最近一次备份还原桌面库');
    setTimeout(() => { lbArm = 0; const b = $('btnLbRollback'); if (b) b.textContent = '回滚上次'; }, 10500);
    return;
  }
  lbArm = 0;
  $('btnLbRollback').textContent = '回滚上次';
  busy.lb = true;
  setStats('statsDesktop', '正在回滚…');
  setProg('Desktop', 15, '还原最近备份…');
  try {
    await tick();
    const out = await withTimeout(sh('sh ' + LB_SH + ' rollback 2>&1'), 60000, '回滚桌面库');
    log((out || '').trim());
    setProg('Desktop', 100, '已回滚');
    setStats('statsDesktop', /^OK /m.test(out || '') ? '已回滚到最近备份 · 按 Home 键看桌面' : '回滚没成功 · 看日志');
    lbRows = null; lbPlan = null;
    $('desktopList').innerHTML = '';
  } catch (e) {
    setStats('statsDesktop', '回滚失败：' + ((e && e.message) || e));
  }
  hideProgSoon('Desktop');
  busy.lb = false;
}

// ================= 桌面整理 · 只补新应用 =================
function lbBuildPlanNewOnly(rows) {
  const icons = rows.filter((r) => r.type === 0);
  const foldersOld = rows.filter((r) => r.type === 3);
  let maxId = 0;
  for (const r of rows) if (r.id > maxId) maxId = r.id;

  const inFolder = {};
  const folderMaxRank = {};
  const holders = {};
  foldersOld.forEach((f) => {
    folderMaxRank[f.id] = 0;
    holders[String(f.title || '').replace(/\xa0/g, ' ').trim()] = f.id;
  });
  const dockPkgs = {};
  for (const r of icons) {
    if (r.cont === -101 && r.pkg) dockPkgs[r.pkg] = 1;
    if (r.cont > 0 && r.pkg) inFolder[r.pkg] = r.cont;
    if (r.cont > 0 && folderMaxRank[r.cont] != null) folderMaxRank[r.cont] = Math.max(folderMaxRank[r.cont], (r.rank || 0) + 1);
  }

  const seen = {};
  const pending = [];
  for (const r of icons) {
    if (r.cont !== -100 || !r.pkg || dockPkgs[r.pkg] || inFolder[r.pkg] || seen[r.pkg]) continue;
    seen[r.pkg] = 1;
    pending.push(r);
  }
  const byCat = {};
  pending.forEach((r) => { const c = lbClassify(r.pkg); (byCat[c] = byCat[c] || []).push(r); });

  const ms = Date.now();
  const sql = ['BEGIN;'];
  let newFolders = 0, moved = 0;
  const added = [];
  for (const cat of LB_ORDER) {
    const list = byCat[cat];
    if (!list || !list.length) continue;
    const label = LB_LABEL[cat];
    let fid = holders[label];
    if (!fid) {
      maxId += 1;
      fid = maxId;
      const idx = foldersOld.length + newFolders;
      const sc = Math.floor(idx / LB_PER_SCREEN);
      const cx = idx % LB_COLS;
      const cy = Math.floor(idx / LB_COLS) % LB_ROWS;
      sql.push('INSERT INTO singledesktopitems ' +
        '(_id,title,intent,container,screen,cellX,cellY,vCellX,vCellY,spanX,spanY,itemType,' +
        'appWidgetId,iconPackage,iconResource,icon,appWidgetProvider,modified,restored,' +
        'profileId,rank,options,appWidgetSource,user_id,iconType,card_type,card_host_id,' +
        'service_id,card_category,editable_attributes,theme_card_identification,recommendId) VALUES (' +
        fid + ",char(160)||'" + lbQ(label) + "',NULL,-100," + sc + ',' + cx + ',' + cy + ',NULL,NULL,1,1,3,' +
        '-1,NULL,NULL,NULL,NULL,' + ms + ',0,0,0,0,-1,0,NULL,-1,1,NULL,-1,0,0,-1);');
      holders[label] = fid;
      folderMaxRank[fid] = 0;
      newFolders++;
    }
    let rank = folderMaxRank[fid] || 0;
    for (const r of list) {
      sql.push('UPDATE singledesktopitems SET container=' + fid + ',screen=0,rank=' + rank +
        ',cellX=' + (rank % LB_FCOLS) + ',cellY=' + Math.floor(rank / LB_FCOLS) +
        ',modified=' + ms + ' WHERE _id=' + r.id + ';');
      rank++; moved++;
      added.push(r.pkg);
    }
    folderMaxRank[fid] = rank;
  }
  sql.push('COMMIT;');
  return {
    cats: [], sql: sql.join('\n'),
    folders: foldersOld.length + newFolders,
    moved, rootLeft: icons.length - moved,
    oldFolders: foldersOld.length,
    newFolders, added,
    pages: null, source: '只补新应用'
  };
}

async function lbExportSql() {
  if (!lbPlan || !lbPlan.sql) { toast('先生成方案'); return; }
  await sh('mkdir -p "' + EXPORT_DIR + '"');
  const f = EXPORT_DIR + '/desktop-plan-' + stampNow() + '.sql';
  await lbWriteSqlTo(lbPlan.sql, f);
  log('方案 SQL 已导出：' + f);
  toast('SQL 已导出到 内部存储/备份恢复整理');
}

async function lbWriteSqlTo(sql, file) {
  const lines = String(sql).split('\n');
  const step = 150;
  await sh('rm -f "' + file + '"');
  for (let i = 0; i < lines.length; i += step) {
    const part = lines.slice(i, i + step).join('\n');
    const op = i === 0 ? '>' : '>>';
    const r = await shRaw('cat ' + op + ' "' + file + '" <<\'WFSQL\'\n' + part + '\nWFSQL');
    if (r && r.stderr && /error|denied/i.test(String(r.stderr))) log('[写 SQL] ' + String(r.stderr).trim());
  }
  return (await sh('wc -l < "' + file + '"')).trim();
}

function lbDiffText(plan) {
  if (!plan) return '';
  if (plan.source === '只补新应用') {
    return `新增文件夹 ${plan.newFolders} · 归位新应用 ${plan.moved} · 未动现有 ${plan.oldFolders} 个文件夹`;
  }
  return `文件夹 ${plan.folders}（原 ${plan.oldFolders}）· 归入 ${plan.moved} · 桌面留 ${plan.rootLeft} · ${plan.pages} 屏`;
}

async function lbVerify(folderExpect) {
  const out = await sh('sh ' + LB_SH + ' read 2>&1');
  const rows = lbParseRows(out);
  if (!rows.length) { log('[复核] 读不回桌面行，无法核对'); return; }
  const folders = rows.filter((r) => r.type === 3).length;
  const icons = rows.filter((r) => r.type === 0).length;
  log(`[复核] 写入后：文件夹 ${folders} · 图标 ${icons}`);
  if (folderExpect != null && folders !== folderExpect) {
    setStats('statsDesktop', `复核不一致：应有 ${folderExpect} 个文件夹，实际 ${folders} · 可「回滚上次」`);
    log('[复核] 数量不一致，建议回滚');
  }
}

// ================= 页签 =================
function switchTab(name) {
  document.querySelectorAll('.tab').forEach((t) => t.classList.toggle('active', t.dataset.tab === name));
  document.querySelectorAll('.panel').forEach((p) => p.classList.add('hidden'));
  const el = $('panel-' + name);
  if (el) el.classList.remove('hidden');
  PREF.tab = name;
  savePrefs();
  appendMore();
  syncRail();
}

// ================= 事件 =================
document.querySelectorAll('.tab').forEach((t) => t.addEventListener('click', () => switchTab(t.dataset.tab)));

$('btnProbe').addEventListener('click', probeBridge);
$('btnRefresh').addEventListener('click', () => {
  const tab = PREF.tab;
  if (tab === 'backup') { backupApps = []; loadBackupApps(); }
  else if (tab === 'restore') loadRestoreList();
  else if (tab === 'desktop') lbRead();
  else loadApps(true);
});

// 冻结页
$('txtSearch').addEventListener('input', debounce((e) => {
  PREF.kw = e.target.value; savePrefs();
  $('btnClearSearch').classList.toggle('hidden', !PREF.kw);
  renderFreeze();
}, 150));
$('btnClearSearch').addEventListener('click', () => {
  PREF.kw = ''; $('txtSearch').value = ''; savePrefs();
  $('btnClearSearch').classList.add('hidden');
  renderFreeze();
});
$('chkAll').addEventListener('change', (e) => {
  document.querySelectorAll('#freezeList input[type=checkbox]').forEach((cb) => { cb.checked = e.target.checked; });
  apps.forEach((a) => { a.checked = e.target.checked; });
  refreshFreezeStats();
});
$('btnIconRedo').addEventListener('click', redoIcons);
$('btnState').addEventListener('click', refreshStateOnly);
$('btnDisable').addEventListener('click', () => applyFreeze('disable'));
$('btnEnable').addEventListener('click', () => applyFreeze('enable'));
$('btnSort').addEventListener('click', () => {
  sortMode = SORT_NEXT[sortMode] || 'timeDesc';
  PREF.sort = sortMode; savePrefs();
  $('btnSort').textContent = SORT_TEXT[sortMode];
  renderFreeze();
});
$('btnPickSafe').addEventListener('click', () => pickTier('safe'));
$('btnPickCaution').addEventListener('click', () => pickTier('caution'));
$('btnPickCritical').addEventListener('click', () => pickTier('critical'));
$('btnPickUser').addEventListener('click', () => pickTier('user'));
$('btnPickNone').addEventListener('click', () => pickTier('none'));
$('btnSaveProfile').addEventListener('click', saveProfile);
$('btnLoadProfile').addEventListener('click', loadProfile);
$('btnExport').addEventListener('click', exportList);
$('btnImportToggle').addEventListener('click', () => {
  const row = $('importRow');
  if (row.classList.contains('hidden')) openImport(); else row.classList.add('hidden');
});
$('btnImportDo').addEventListener('click', doImport);
$('btnImportCancel').addEventListener('click', () => $('importRow').classList.add('hidden'));

// 备份页
$('txtBackupSearch').addEventListener('input', debounce((e) => {
  PREF.bkKw = e.target.value; savePrefs(); renderBackup();
}, 150));
$('chkBackupSystem').addEventListener('change', renderBackup);
$('chkBackupAll').addEventListener('change', (e) => {
  document.querySelectorAll('#backupList input[type=checkbox]').forEach((cb) => { cb.checked = e.target.checked; });
  backupApps.forEach((a) => { a.checked = e.target.checked; });
  updateBackupStats();
});
$('btnLoadBackupApps').addEventListener('click', loadBackupApps);
$('btnBackup').addEventListener('click', doBackup);
$('chkBkOnlyApk').addEventListener('change', () => {
  PREF.bkOnlyApk = $('chkBkOnlyApk').checked; savePrefs();
  $('chkBkNoCache').disabled = $('chkBkOnlyApk').checked;
});
$('chkBkNoCache').addEventListener('change', () => { PREF.bkNoCache = $('chkBkNoCache').checked; savePrefs(); });

// 恢复页
$('btnLoadBackup').addEventListener('click', async () => {
  if (busy.rs) { toast('正在读取'); return; }
  busy.rs = true;
  setStats('statsRestore', '读取备份目录…');
  try { await withTimeout(refreshBackupStamps(), 30000, '读取备份目录'); }
  catch (e) { setStats('statsRestore', '读取失败：' + ((e && e.message) || e)); }
  busy.rs = false;
  await loadRestoreList();
});
$('cmbBackupStamp').addEventListener('change', (e) => {
  currentStamp = e.target.value;
  updateRestorePath(currentStamp);
  restoreApps = [];
  $('restoreList').innerHTML = '';
  setStats('statsRestore', currentStamp ? '已选 ' + currentStamp + ' · 点「读取备份」' : '未读取');
});
$('chkRestoreSystem').addEventListener('change', () => { PREF.restoreSys = $('chkRestoreSystem').checked; savePrefs(); renderRestore(); });
$('btnRestore').addEventListener('click', doRestore);
$('btnPickMissing').addEventListener('click', () => pickRestore('missing'));
$('btnPickOlder').addEventListener('click', () => pickRestore('older'));
$('btnPickAll').addEventListener('click', () => pickRestore('all'));
$('btnPickNone').addEventListener('click', () => pickRestore('none'));

// 桌面整理
$('btnLbCheck').addEventListener('click', lbEnvCheck);
$('btnLbRead').addEventListener('click', lbRead);
$('btnLbPlan').addEventListener('click', lbPreview);
$('btnLbExport').addEventListener('click', lbExportSql);
$('btnLbApply').addEventListener('click', lbApply);
$('btnLbRollback').addEventListener('click', lbRollback);
$('cmbLbMode').addEventListener('change', (e) => {
  lbMode = e.target.value;
  PREF.lbMode = lbMode; savePrefs();
  lbPlan = null;
  $('desktopList').innerHTML = '';
  setStats('statsDesktop', lbMode === 'auto' ? '模式：按 18 类重排'
    : lbMode === 'newonly' ? '模式：只补新应用（不动现有）' : '模式：沿用当前布局');
});
$('btnLbSaveDefault').addEventListener('click', lbSaveDefault);
$('btnLbClearDefault').addEventListener('click', lbClearDefault);

// 日志
$('btnLogCopy').addEventListener('click', async () => {
  const t = ($('log').textContent || '');
  try { await navigator.clipboard.writeText(t); toast('日志已复制'); }
  catch (e) {
    await sh('echo "' + b64enc(t) + '" | base64 -d > "' + EXPORT_DIR + '/log.txt"');
    toast('复制失败，已存到 内部存储/备份恢复整理/log.txt');
  }
});
$('btnLogSave').addEventListener('click', async () => {
  const t = ($('log').textContent || '');
  await sh('mkdir -p "' + EXPORT_DIR + '"');
  const f = EXPORT_DIR + '/log-' + stampNow() + '.txt';
  await sh('echo "' + b64enc(t) + '" | base64 -d > "' + f + '"');
  log('日志已导出：' + f);
  toast('日志已导出');
});
$('btnLogClear').addEventListener('click', () => { $('log').textContent = ''; });

// 滚动到底自动续渲染 + 右侧滑条
let scrollTimer = 0;
window.addEventListener('scroll', () => {
  scheduleRail();
  if (scrollTimer) return;
  scrollTimer = setTimeout(() => { scrollTimer = 0; appendMore(); }, 120);
}, { passive: true });

// ================= 诊断 =================
async function probeBridge() {
  log('—— 诊断 ——');
  log('桥接：' + (HAS_BRIDGE ? '可用' : '不可用（未获授权？）'));
  log('id -u = ' + String(await sh('id -u')).trim());
  log('base64 = ' + String((await sh('command -v base64')) || '').trim());
  log('unzip = ' + String((await sh('command -v unzip')) || '').trim());
  const chk = await sh('sh ' + LB_SH + ' check 2>&1');
  log(String(chk || '').trim());
  log('模块目录：' + String(await sh('ls ' + MOD_DIR + '/scripts')).trim().replace(/\n/g, ' '));
  if (apps.length) {
    const miss = apps.filter((a) => !iconCache.get(a.pkg)).slice(0, 3).map((a) => a.pkg);
    if (miss.length) {
      const m = await sh('sh ' + MOD_DIR + '/scripts/icons.sh ' + miss.join(' '));
      log('—— 图标诊断（包名 / 图标文件 / 字节）——');
      log(String(m || '').trim() || '（元信息为空）');
    }
  }
  setStats('statsFreeze', '诊断完成（结果在下面日志）');
}

// ================= 右侧滑条 =================
let railRaf = 0, railDrag = null;
function scheduleRail() {
  if (railRaf) return;
  railRaf = requestAnimationFrame(() => { railRaf = 0; syncRail(); });
}
function syncRail() {
  const rail = $('rail'), track = $('railTrack'), thumb = $('railThumb');
  if (!rail || !track || !thumb) return;
  const docH = Math.max(document.documentElement.scrollHeight, document.body.scrollHeight);
  const mx = Math.max(0, docH - window.innerHeight);
  if (mx < 240) { rail.classList.add('hidden'); return; }
  rail.classList.remove('hidden');
  const h = track.clientHeight || 1;
  const th = Math.max(44, Math.min(h, h * (window.innerHeight / docH)));
  thumb.style.height = th + 'px';
  thumb.style.top = Math.max(0, Math.min(h - th, (window.scrollY / mx) * (h - th))) + 'px';
}
(function bindRail() {
  const rail = $('rail'), track = $('railTrack'), thumb = $('railThumb'), up = $('railUp'), down = $('railDown');
  if (!rail || !track || !thumb) return;
  const step = (d) => window.scrollBy(0, Math.round(window.innerHeight * 0.8) * d);
  up.addEventListener('click', () => step(-1));
  down.addEventListener('click', () => step(1));
  const jump = (clientY) => {
    const r = track.getBoundingClientRect();
    const th = thumb.offsetHeight || 44;
    const span = Math.max(1, r.height - th);
    const ratio = Math.min(1, Math.max(0, (clientY - r.top - th / 2) / span));
    const docH = Math.max(document.documentElement.scrollHeight, document.body.scrollHeight);
    window.scrollTo(0, ratio * Math.max(0, docH - window.innerHeight));
  };
  thumb.addEventListener('pointerdown', (e) => {
    if (railDrag) return;
    railDrag = e.pointerId;
    try { thumb.setPointerCapture(e.pointerId); } catch (err) { }
    thumb.classList.add('drag');
    rail.classList.add('dragging');
    jump(e.clientY);
    e.preventDefault();
    e.stopPropagation();
  });
  thumb.addEventListener('pointermove', (e) => {
    if (railDrag !== e.pointerId) return;
    jump(e.clientY);
  });
  const end = (e) => {
    if (railDrag == null) return;
    try { thumb.releasePointerCapture(railDrag); } catch (err) { }
    railDrag = null;
    thumb.classList.remove('drag');
    rail.classList.remove('dragging');
  };
  thumb.addEventListener('pointerup', end);
  thumb.addEventListener('pointercancel', end);
  thumb.addEventListener('lostpointercapture', end);
  window.addEventListener('resize', scheduleRail);
})();

function showIdleHints() {
  if (!apps.length) setStats('statsFreeze', '未读取 · 点「全量重扫」');
  if (!backupApps.length) setStats('statsBackup', '未读取 · 点「加载列表」');
  if (!restoreApps.length) setStats('statsRestore', '未读取 · 点「读取备份」');
  if (!lbRows) setStats('statsDesktop', '未读取 · 先点「环境自检」');
}

// ================= 启动 =================
{
  loadPrefs();
  $('txtSearch').value = PREF.kw || '';
  $('txtBackupSearch').value = PREF.bkKw || '';
  $('chkBkOnlyApk').checked = !!PREF.bkOnlyApk;
  $('chkBkNoCache').checked = PREF.bkNoCache !== false;
  $('chkBkNoCache').disabled = !!PREF.bkOnlyApk;
  $('chkRestoreSystem').checked = !!PREF.restoreSys;
  $('btnSort').textContent = SORT_TEXT[PREF.sort] || '排序：时间↓';
  if ($('cmbLbMode')) $('cmbLbMode').value = PREF.lbMode || 'learned';
  lbMode = PREF.lbMode || 'learned';
  showIdleHints();
  updateRestorePath('');
  refreshCombo();
  idbLoadAll().then(() => { log('图标缓存已载入 ' + iconCache.size + ' 个'); });
  switchTab(PREF.tab || 'freeze');
  if (!HAS_BRIDGE) log('桥接不可用：请确认已在管理器里给本模块授权 root');
}
})();
