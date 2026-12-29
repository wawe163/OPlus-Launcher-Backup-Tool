// weiwei牛 手机助手 —— KSU WebUI 前端（冻结 / 备份 / 恢复）
// 兼容层：不用静态 import（旧版/衍生管理器若没有 pm、io 导出，整个模块加载失败会表现为闪退/白屏），
// 统一动态 import('kernelsu') + window.ksu 兜底，所有桥接调用 try/catch，出错直接显示在页面上。
(async () => {
function showErr(msg) {
  try {
    const el = document.getElementById('statsFreeze');
    if (el) el.textContent = '出错：' + msg;
    const lg = document.getElementById('log');
    if (lg) lg.textContent += '[错误] ' + msg + '\n';
  } catch (e) { }
}
window.addEventListener('error', (e) => { showErr((e && e.message) || '脚本错误'); });
window.addEventListener('unhandledrejection', (e) => { showErr(String((e && e.reason && (e.reason.message || e.reason)) || 'Promise 错误')); });

let KSU = null;
try { KSU = await import('kernelsu'); } catch (e) { console.warn('import kernelsu 失败：', e); }
const G = (typeof globalThis !== 'undefined' && globalThis.ksu) || window.ksu || null;

function toast(msg) {
  try {
    if (KSU && typeof KSU.toast === 'function') { KSU.toast(String(msg)); return; }
    if (G && typeof G.toast === 'function') { G.toast(String(msg)); return; }
  } catch (e) { }
  try {
    const el = document.getElementById('log');
    if (el) { el.textContent += '· ' + msg + '\n'; el.scrollTop = el.scrollHeight; }
  } catch (e) { }
}

// ---------- shell 桥接：兼容各管理器的调用约定 ----------
// 各家差异：有的 exec(cmd) 直接返回字符串 / Promise；有的必须传回调 exec(cmd,(errno,out,err)=>{}).
// 旧实现只试“第一种”，遇到必须传回调的管理器会当场抛错 → 所有命令静默返回空，
// 页面表现就是“桥接：可用”但点什么都 0 结果。这里逐个候选 × 两种约定试，成功一个就记住。
let execHit = null;   // { cand, style }

function bridgeCands() {
  const out = [];
  const add = (obj, label) => {
    try {
      if (!obj || typeof obj.exec !== 'function') return;
      out.push({ obj, label, fn: obj.exec });
    } catch (e) { }
  };
  add(KSU, 'kernelsu.exec');
  add(KSU && KSU.default, 'kernelsu.default.exec');
  add(G, 'globalThis.ksu.exec');
  try { if (window.ksu && window.ksu !== G) add(window.ksu, 'window.ksu.exec'); } catch (e) { }
  return out;
}

function normExec(r) {
  if (r === undefined || r === null) return null;
  if (typeof r === 'string') return { errno: 0, stdout: r, stderr: '' };
  if (typeof r === 'object') return { errno: (r.errno == null ? 0 : r.errno), stdout: r.stdout || '', stderr: r.stderr || '' };
  return { errno: 0, stdout: String(r), stderr: '' };
}

const EXEC_STYLES = ['direct', 'cb', 'opt', 'optcb'];   // 四种常见调用约定

function execByStyle(cand, cmd, style, timeoutMs) {
  const fn = cand.fn.bind(cand.obj);
  const withCb = (style === 'cb' || style === 'optcb');
  const withOpt = (style === 'opt' || style === 'optcb');
  if (!withCb) {
    return new Promise((resolve) => {
      let done = false;
      const fin = (v) => { if (!done) { done = true; resolve(normExec(v)); } };
      try {
        const r = withOpt ? fn(cmd, {}) : fn(cmd);
        if (r && typeof r.then === 'function') r.then(fin).catch(() => fin(null));
        else fin(r);
      } catch (e) { fin(null); }
      setTimeout(() => { if (!done) { done = true; resolve(null); } }, timeoutMs);
    });
  }
  return new Promise((resolve) => {
    let done = false;
    const fin = (v) => { if (!done) { done = true; resolve(normExec(v)); } };
    const cb = (errno, stdout, stderr) => {
      if (done) return;
      done = true;
      resolve({ errno: errno || 0, stdout: stdout || '', stderr: stderr || '' });
    };
    try {
      const r = withOpt ? fn(cmd, {}, cb) : fn(cmd, cb);
      if (r && typeof r.then === 'function') r.then(fin).catch(() => { });
      else if (r !== undefined && r !== null) fin(r);
    } catch (e) { if (!done) { done = true; resolve(null); } }
    setTimeout(() => { if (!done) { done = true; resolve(null); } }, timeoutMs);
  });
}

async function exec(cmd) {
  const cands = bridgeCands();
  if (!cands.length) return { errno: -1, stdout: '', stderr: '无可用 shell 桥接' };
  const plan = [];
  const seen = {};
  const push = (c, s) => {
    const k = c.label + '#' + s;
    if (seen[k]) return;
    seen[k] = 1;
    plan.push([c, s]);
  };
  if (execHit) for (const c of cands) if (c.obj === execHit.cand.obj) push(c, execHit.style);
  for (const c of cands) for (const st of EXEC_STYLES) push(c, st);
  let fallback = null;
  for (const [c, s] of plan) {
    const hit = !!(execHit && execHit.cand.obj === c.obj && execHit.style === s);
    const r = await execByStyle(c, cmd, s, hit ? 120000 : 5000);
    if (!r) continue;
    execHit = { cand: c, style: s };
    if (r.stdout !== '' || !r.stderr) return r;
    fallback = fallback || r;
  }
  if (fallback) return fallback;
  return { errno: -1, stdout: '', stderr: '桥接没有返回任何内容（可能未授权 root）' };
}

function getPm() {
  const p = (KSU && KSU.pm) || (KSU && KSU.default && KSU.default.pm) || (G && G.pm) || null;
  if (!p || p.support === false) return null;
  if (typeof p.listPackages !== 'function' && typeof p.getPackagesInfo !== 'function') return null;
  return p;
}
async function pmCall(fn, arg) {
  try { let r = fn(arg); if (r && typeof r.then === 'function') r = await r; return r; } catch (e) { return null; }
}
// 分批调用 getPackagesInfo，避免一次传几百个包名超出 Binder 事务上限把管理器拖崩
async function pmInfos(pkgs) {
  const p = getPm();
  if (!p || typeof p.getPackagesInfo !== 'function') return null;
  const out = [];
  for (let i = 0; i < pkgs.length; i += 40) {
    const r = await pmCall(p.getPackagesInfo.bind(p), pkgs.slice(i, i + 40));
    if (!Array.isArray(r)) return out.length ? out : null;
    for (const x of r) out.push(x);
  }
  return out;
}

// ---------- 加载辅助：点击才加载 + 超时 + 防重复 ----------
const busy = {};
function setStats(id, txt) { const el = $(id); if (el) el.textContent = txt; }

// 进度条：setProg('Freeze', 40) 显示，setProg('Freeze', null) 隐藏
function setProg(which, pct) {
  const wrap = $('barWrap' + which), inner = $('bar' + which);
  if (!wrap || !inner) return;
  if (pct == null) { wrap.classList.add('hidden'); return; }
  wrap.classList.remove('hidden');
  inner.style.width = Math.max(2, Math.min(100, pct)) + '%';
}
function withTimeout(p, ms, label) {
  return new Promise((resolve, reject) => {
    let done = false;
    const t = setTimeout(() => {
      if (done) return;
      done = true;
      reject(new Error((label || '操作') + '超时（' + Math.round(ms / 1000) + ' 秒）'));
    }, ms);
    Promise.resolve(p).then(
      (v) => { if (!done) { done = true; clearTimeout(t); resolve(v); } },
      (e) => { if (!done) { done = true; clearTimeout(t); reject(e); } }
    );
  });
}
function showIdleHints() {
  if (!apps.length) setStats('statsFreeze', '未读取 · 点「刷新列表」');
  if (!backupApps.length) setStats('statsBackup', '未读取 · 点「加载列表」');
  if (!restoreApps.length) setStats('statsRestore', '未读取 · 点「读取备份」');
}

// ---------- 常量 ----------
const MOD_DIR = '/data/adb/modules/weiwei.froze';
const BK_ROOT = '/storage/emulated/0/backup';
const GUARD = ['com.oplus.appdetail', 'com.coloros.phonemanager', 'com.oplus.phonemanagerlite'];
const SYSTEM_RE = /^(android|com\.android|com\.oplus|com\.oppo|com\.coloros|com\.heytap|com\.realme|oplus\.|cn\.coloros)/;

// ---------- 分级规则（与 PC 端一致） ----------
const CRITICAL = /systemui|launcher|\.home$|callservice|incallui|dialer|telecom|telephony|carrierdefault|mms|messaging|sms|blockednumber|providers.contacts|contactspicker|bluetooth|inputmethod|keyboard|keychain|credential|account|unlock|fingerprint|faceunlock|keyguard|security|cardigitalkey|framework|overlay|packageinstaller|certinstaller|externalstorage|location.fused|location.provider|providers.settings|devicepolicy|appops|permission|providers\.|core|sim|esim/i;
const CAUTION = /wallpaper|themestore|theme|font|calendar|clock|alarm|note|calculator|compass|weather|translate|gallery|camera|audio|music|video|sound|recorder|backup|cloud|browser|email|bookmark|provision|setupwizard|widget|tips|feedback|gamecenter|game|search|assistant|voice|share|health|wallet|transport|navigation|store|market|scan|record|demo|heytap|oppo|coloros|oplus/i;

function tierOf(pkg, isSystem) {
  if (CRITICAL.test(pkg)) return 'critical';
  if (!isSystem) return 'safe';
  return 'caution';
}
const TIER_TEXT = { safe: '可安全冻', caution: '谨慎', critical: '勿冻' };

// ---------- 知名应用中文用途说明（离线兜底） ----------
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

// 列表项中段：名称 + 包名（+ 有意义的用途说明，没意义就不显示）
function midHtml(a) {
  const d = descOf(a.pkg, a.isSystem);
  return `<div class="name">${esc(a.label)}</div><div class="pkg">${esc(a.pkg)}</div>` +
    (d ? `<div class="desc">${esc(d)}</div>` : '');
}

// ---------- 工具 ----------
let apps = [];
let backupApps = [];
let restoreApps = [];
let keyword = '';
let backupKeyword = '';
let sortMode = 'timeDesc';
let currentStamp = '';

const $ = (id) => document.getElementById(id);

function log(msg) {
  const el = $('log');
  el.textContent += msg + '\n';
  el.scrollTop = el.scrollHeight;
}

function esc(s) {
  return String(s == null ? '' : s).replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
}

function colorHash(s) {
  let h = 0;
  for (let i = 0; i < s.length; i++) h = (h * 31 + s.charCodeAt(i)) >>> 0;
  return `hsl(${h % 360}, 55%, 55%)`;
}

// ---------- 输出通道 ----------
// 有的管理器 exec 只把「最后一行」交回页面（实测 echo A; id -u 只回 0），
// 所以默认走「单行 base64」通道：把整段输出压成一行再传，回来再解。
let b64Mode = null;          // null=未知 / true=可用 / false=不可用
function b64Decode(b64) {
  const s = String(b64).replace(/\s+/g, '');
  const bin = atob(s);
  const bytes = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
  return new TextDecoder('utf-8').decode(bytes);
}

// 原样调用（不包 base64）：需要写文件 / heredoc 时用
async function shRaw(cmd) {
  const r = await exec(cmd);
  return r || { errno: 0, stdout: '', stderr: '' };
}

async function sh(cmd) {
  if (b64Mode !== false) {
    const r = await exec('{ ' + cmd + ' ; } 2>&1 | base64 -w0');
    const raw = String((r && r.stdout) || '').trim();
    if (raw && /^[A-Za-z0-9+/=]+$/.test(raw)) {
      try {
        const txt = b64Decode(raw);
        b64Mode = true;
        return txt;
      } catch (e) { }
    }
    if (b64Mode !== true) b64Mode = false;
  }
  const r2 = await exec(cmd);
  if (!r2) return '';
  if (!r2.stdout && r2.stderr) log('[shell] ' + cmd.slice(0, 60) + ' → ' + String(r2.stderr).trim().slice(0, 200));
  else if (r2.errno && r2.errno !== 0 && r2.stderr) log('[shell] 退出码 ' + r2.errno + '：' + String(r2.stderr).trim().slice(0, 160));
  return r2.stdout || '';
}

function stampNow() {
  const d = new Date();
  const p = (n) => String(n).padStart(2, '0');
  return `${d.getFullYear()}${p(d.getMonth() + 1)}${p(d.getDate())}-${p(d.getHours())}${p(d.getMinutes())}${p(d.getSeconds())}`;
}

// ---------- 图标：管理器图标协议 → APK 内取图标 → 中文名首字 ----------
let iconObserver = null;
const ICON_SCHEMES = ['ksu://icon/', 'mui://icon/'];
let unzipOK = null;                       // APK 取图标是否可行（本机有无 unzip）
const iconCache = Object.create(null);    // pkg -> 图标地址（'' 表示确认取不到）

function probeImage(src, timeoutMs) {
  return new Promise((resolve) => {
    const im = new Image();
    let done = false;
    const fin = (v) => { if (done) return; done = true; im.onload = im.onerror = null; resolve(v); };
    im.onload = () => fin(im.naturalWidth > 1);
    im.onerror = () => fin(false);
    setTimeout(() => fin(false), timeoutMs || 900);
    try { im.src = src; } catch (e) { fin(false); }
  });
}

async function apkIconUrl(pkg) {
  if (unzipOK === false) return '';
  try {
    if (unzipOK === null) {
      unzipOK = !!(await sh('command -v unzip 2>/dev/null')).trim();
      if (!unzipOK) return '';
    }
    const pth = (await sh('pm path ' + pkg + ' 2>/dev/null')).trim();
    const m = pth.match(/package:(\S+\.apk)/);
    if (!m) return '';
    const apk = m[1];
    const lst = (await sh('unzip -l "' + apk + '" 2>/dev/null | grep -iE "ic_launcher[^/]*\\.(png|webp)$"')).trim();
    if (!lst) return '';
    // 从清单里挑一张大小合适的：优先 xxhdpi/xxxhdpi，其次体积 <40KB 的最大一张
    let entry = '';
    const rows = lst.split(/\r?\n/).map((l) => {
      const m = l.trim().match(/^(\d+)\s+\S+\s+\S+\s+(.+)$/);
      return m ? { size: parseInt(m[1], 10), name: m[2] } : null;
    }).filter(Boolean)
      .filter((r) => /\.(png|webp)$/i.test(r.name) && !/_foreground|_monochrome|_background/i.test(r.name));
    if (!rows.length) return '';
    let pool = [];
    for (const d of ['xxhdpi', 'xhdpi', 'xxxhdpi', 'hdpi']) {
      pool = rows.filter((r) => r.name.toLowerCase().includes(d));
      if (pool.length) break;
    }
    if (!pool.length) pool = rows.filter((r) => r.size < 40000);
    if (!pool.length) pool = rows;
    entry = pool.sort((a, b) => b.size - a.size)[0].name;
    if (!entry) return '';
    const b64 = (await sh('unzip -p "' + apk + '" "' + entry + '" 2>/dev/null | base64 -w0')).replace(/\s+/g, '');
    if (b64.length < 200 || b64.length > 400000) return '';
    return 'data:image/' + (/\.webp$/i.test(entry) ? 'webp' : 'png') + ';base64,' + b64;
  } catch (e) { return ''; }
}

function makeIcon(pkg, label) {
  const icon = document.createElement('div');
  icon.className = 'icon';
  const letter = String(label || pkg).replace(/^[^\u4e00-\u9fa5A-Za-z0-9]+/, '').slice(0, 1).toUpperCase() || '?';
  const fallback = () => {
    if (icon.dataset.imgOk === '1') return;
    icon.innerHTML = '';
    icon.textContent = letter;
    icon.style.background = colorHash(pkg);
  };
  const showImg = (src) => {
    const im = document.createElement('img');
    im.alt = '';
    im.onload = () => { icon.dataset.imgOk = '1'; icon.style.background = 'transparent'; };
    im.onerror = () => { icon.dataset.imgOk = ''; fallback(); };
    im.src = src;
    icon.innerHTML = '';
    icon.appendChild(im);
  };
  const start = async () => {
    if (started) return;
    started = true;
    if (pkg in iconCache) { if (iconCache[pkg]) showImg(iconCache[pkg]); return; }
    for (const sc of ICON_SCHEMES) {
      if (await probeImage(sc + pkg, 900)) { iconCache[pkg] = sc + pkg; showImg(sc + pkg); return; }
    }
    const b64 = await apkIconUrl(pkg);
    iconCache[pkg] = b64 || '';
    if (b64) showImg(b64);
  };
  let started = false;
  fallback();
  if (typeof IntersectionObserver === 'undefined') { start(); return icon; }
  icon.__start = start;
  if (!iconObserver) {
    iconObserver = new IntersectionObserver((entries) => {
      for (const en of entries) {
        if (!en.isIntersecting) continue;
        iconObserver.unobserve(en.target);
        try { en.target.__start && en.target.__start(); } catch (e) { }
      }
    }, { rootMargin: '300px 0px' });
  }
  iconObserver.observe(icon);
  return icon;
}

function checkedIn(ulId) {
  return [...document.querySelectorAll(`${ulId} input[type=checkbox]:checked`)].map((c) => c.dataset.pkg);
}

// ---------- 全量 dumpsys package 解析（一次读取，安装时间 / 版本号 / 版本名 共用缓存） ----------
let dumpMetaCache = null;
async function loadDumpMeta() {
  if (dumpMetaCache) return dumpMetaCache;
  const map = {};
  // 只让手机端 shell 过滤出需要的 4 类行再回传：整份 dumpsys package 有数 MB，过桥容易卡死甚至闪退
  const out = await sh("dumpsys package 2>/dev/null | grep -E '^[[:space:]]*(Package \\[|firstInstallTime=|versionCode=|versionName=)'");
  let cur = null;
  for (const line of (out || '').split(/\r?\n/)) {
    let mm = line.match(/^\s*Package \[([^\]]+)\]/);
    if (mm) { cur = mm[1]; if (!map[cur]) map[cur] = { time: '', vc: null, vn: '' }; continue; }
    if (!cur) continue;
    const e = map[cur];
    if (!e.time && (mm = line.match(/firstInstallTime=(\d{4}-\d{2}-\d{2})/))) { e.time = mm[1]; continue; }
    if (e.vc == null && (mm = line.match(/^\s*versionCode=(\d+)/))) { e.vc = parseInt(mm[1], 10); continue; }
    if (!e.vn && (mm = line.match(/^\s*versionName=([^\s]+)/))) { e.vn = mm[1]; continue; }
  }
  dumpMetaCache = map;
  return map;
}

async function loadInstallTimes() {
  const meta = await loadDumpMeta();
  const map = {};
  for (const k in meta) { if (meta[k].time) map[k] = meta[k].time; }
  return map;
}

// ---------- 读取全量应用（冻结 / 备份共用元信息，结果缓存一次） ----------
let allAppsCache = null;
let appsGen = 0;
async function readAllApps(prog) {
  if (allAppsCache) { if (prog) prog(100); return allAppsCache.map((a) => ({ ...a })); }
  return (await buildAllApps(appsGen, prog)).map((a) => ({ ...a }));
}
async function buildAllApps(gen, prog) {
  const tick = (p) => { if (prog) prog(p); };
  let pkgs = [];
  const pmApi = getPm();
  if (pmApi && typeof pmApi.listPackages === 'function') {
    const r = await pmCall(pmApi.listPackages.bind(pmApi), 'all');
    if (Array.isArray(r)) pkgs = r.filter((x) => typeof x === 'string' && x);
  }
  if (!pkgs.length) {
    const out = await sh('pm list packages -u');
    pkgs = out.split(/\r?\n/).map((s) => s.replace('package:', '').trim()).filter(Boolean);
  }
  tick(20);

  const info = {};
  if (pmApi && typeof pmApi.getPackagesInfo === 'function') {
    const infos = await pmInfos(pkgs);
    if (infos) infos.forEach((i) => {
      if (!i || !i.packageName || i.error) return;
      const old = info[i.packageName];
      info[i.packageName] = {
        label: i.appLabel || (old && old.label) || '',
        isSystem: typeof i.isSystem === 'boolean' ? i.isSystem : (old ? old.isSystem : null),
        versionName: i.versionName || (old && old.versionName) || ''
      };
    });
  }

  let sysSet = new Set();
  if (Object.keys(info).length < pkgs.length) {
    const so = await sh('pm list packages -s -u');
    so.split(/\r?\n/).forEach((s) => { const p = s.replace('package:', '').trim(); if (p) sysSet.add(p); });
  }
  tick(45);

  const times = await loadInstallTimes();
  tick(75);
  const dout = await sh('pm list packages -d');
  const disabled = new Set(dout.split(/\r?\n/).map((s) => s.replace('package:', '').trim()).filter(Boolean));
  tick(90);

  const result = pkgs.map((p) => {
    const inf = info[p] || {};
    const isSystem = inf.isSystem != null ? inf.isSystem : sysSet.has(p);
    let label = inf.label || '';
    if (!label) label = nameOf(p);
    return {
      pkg: p, label, isSystem,
      versionName: inf.versionName || '',
      installTime: times[p] || '',
      tier: tierOf(p, isSystem),
      state: disabled.has(p) ? 'disabled' : 'enabled'
    };
  });
  if (gen == null || gen === appsGen) allAppsCache = result;
  return result;
}

// ================= 冻结管理 =================
const TIER_RANK = { safe: 0, caution: 1, critical: 2 };

function sortApps(list) {
  const arr = [...list];
  if (sortMode === 'timeDesc') arr.sort((a, b) => (b.installTime || '').localeCompare(a.installTime || ''));
  else if (sortMode === 'timeAsc') arr.sort((a, b) => (a.installTime || '').localeCompare(b.installTime || ''));
  else if (sortMode === 'safeFirst') {
    // 推荐冻结（可安全冻）置顶，同档内仍按安装时间新→旧
    arr.sort((a, b) => (TIER_RANK[a.tier] - TIER_RANK[b.tier]) ||
      (b.installTime || '').localeCompare(a.installTime || ''));
  } else arr.sort((a, b) => a.label.localeCompare(b.label, 'zh'));
  return arr;
}

const SORT_TEXT = { timeDesc: '排序：时间↓', safeFirst: '排序：推荐优先', timeAsc: '排序：时间↑', name: '排序：名称' };
const SORT_NEXT = { timeDesc: 'safeFirst', safeFirst: 'timeAsc', timeAsc: 'name', name: 'timeDesc' };

function renderFreeze() {
  const ul = $('freezeList');
  ul.innerHTML = '';
  const kw = keyword.trim().toLowerCase();
  const list = sortApps(apps.filter((a) => !kw || a.pkg.toLowerCase().includes(kw) || a.label.toLowerCase().includes(kw)));
  const frag = document.createDocumentFragment();
  list.forEach((a) => {
    const li = document.createElement('li');
    li.className = 'app-item' + (a.state === 'disabled' ? ' disabled-item' : '');
    const critical = a.tier === 'critical';

    const cb = document.createElement('input');
    cb.type = 'checkbox'; cb.dataset.pkg = a.pkg; cb.disabled = critical;

    const mid = document.createElement('div');
    mid.className = 'mid';
    mid.innerHTML = midHtml(a);

    const badges = document.createElement('div');
    badges.className = 'badges';
    badges.innerHTML = `<span class="tag ${a.tier}">${TIER_TEXT[a.tier]}</span><span class="state">${a.state === 'disabled' ? '已冻结' : '启用'}</span><span class="time">${esc(a.installTime || '—')}</span>`;

    li.append(cb, makeIcon(a.pkg, a.label), mid, badges);
    frag.appendChild(li);
  });
  ul.appendChild(frag);
}

function refreshFreezeStats() {
  const c = { safe: 0, caution: 0, critical: 0 };
  apps.forEach((a) => c[a.tier]++);
  $('statsFreeze').textContent = `共 ${apps.length} 个 · 可安全冻 ${c.safe} · 谨慎 ${c.caution} · 勿冻 ${c.critical}`;
}

async function loadApps() {
  if (busy.apps) { toast('正在读取，请稍等'); return; }
  busy.apps = true;
  const gen = ++appsGen;
  allAppsCache = null; dumpMetaCache = null; installedMetaCache = null;
  setStats('statsFreeze', '读取中：包列表…');
  setProg('Freeze', 3);
  $('freezeList').innerHTML = '';
  try {
    const built = await withTimeout(buildAllApps(gen, (p) => {
      setProg('Freeze', p);
      if (p === 20) setStats('statsFreeze', '读取中：包列表…');
      else if (p === 45) setStats('statsFreeze', '读取中：系统包…');
      else if (p === 75) setStats('statsFreeze', '读取中：安装时间…');
      else if (p === 90) setStats('statsFreeze', '读取中：冻结状态…');
    }), 45000, '读取应用列表');
    if (gen !== appsGen) return;
    apps = built;
    setProg('Freeze', 96);
    setStats('statsFreeze', '渲染列表…');
    renderFreeze();
    refreshFreezeStats();
    if (!apps.length) setStats('statsFreeze', '读到 0 个 · 检查 Root 授权后重试');
  } catch (e) {
    setStats('statsFreeze', '读取失败：' + ((e && e.message) || e) + ' · 可再点「刷新列表」');
    log('[失败] 读取应用列表：' + ((e && e.message) || e));
  } finally {
    setProg('Freeze', null);
    busy.apps = false;
  }
}

function applyLocalState(pkgs, state) {
  apps.forEach((a) => { if (pkgs.includes(a.pkg)) a.state = state; });
  renderFreeze();
}

async function apply(action) {
  const sel = checkedIn('#freezeList');
  if (!sel.length) { toast('请先勾选应用'); return; }
  const cmd = action === 'disable' ? 'pm disable-user --user 0' : 'pm enable';
  const actText = action === 'disable' ? '冻结' : '解冻';
  // 一次 shell 循环批量执行（旧版逐个 exec，桥接往返 N 次很慢）
  const out = await sh(`for p in ${sel.join(' ')}; do printf '%s\\t' "$p"; ${cmd} "$p" 2>&1 | tr '\\n' ' '; echo; done`);
  (out || '').split(/\r?\n/).forEach((line) => {
    const s = line.trim(); if (!s) return;
    const i = s.indexOf('\t');
    const p = i > 0 ? s.slice(0, i) : s;
    const msg = i > 0 ? s.slice(i + 1).trim() : '';
    log(`${actText} ${p}: ${msg || 'ok'}`);
  });
  toast(`${actText}完成 ${sel.length} 个`);
  applyLocalState(sel, action === 'disable' ? 'disabled' : 'enabled');
}

// ---------- 分组 Profile ----------
function getProfiles() { try { return JSON.parse(localStorage.getItem('wf_profiles') || '{}'); } catch (e) { return {}; } }
function setProfiles(p) { localStorage.setItem('wf_profiles', JSON.stringify(p)); refreshCombo(); }
function refreshCombo() {
  const c = $('cmbProfile');
  c.innerHTML = '';
  Object.keys(getProfiles()).forEach((n) => {
    const o = document.createElement('option');
    o.value = n; o.textContent = n; c.appendChild(o);
  });
}

function saveProfile() {
  const sel = checkedIn('#freezeList');
  if (!sel.length) { toast('请先勾选要存入分组的应用'); return; }
  const ps = getProfiles();
  const name = `分组${Object.keys(ps).length + 1}`;
  ps[name] = sel;
  setProfiles(ps);
  toast(`已保存分组「${name}」（${sel.length} 个）`);
  log(`保存分组 ${name}: ${sel.length} 个`);
}

function loadProfile() {
  const name = $('cmbProfile').value;
  const ps = getProfiles();
  if (!name || !ps[name]) { toast('请先选择分组'); return; }
  const pkgs = ps[name];
  document.querySelectorAll('#freezeList input[type=checkbox]').forEach((cb) => {
    const a = apps.find((x) => x.pkg === cb.dataset.pkg);
    cb.checked = !!(a && a.tier !== 'critical' && pkgs.includes(a.pkg));
  });
  toast(`已载入分组「${name}」`);
}

// ---------- 清单导出 / 导入 ----------
async function exportList() {
  if (!apps.length) { toast('请先刷新列表'); return; }
  const dir = '/sdcard/weiwei-froze';
  await sh(`mkdir -p ${dir}`);
  const data = apps.filter((a) => a.tier !== 'critical').map((a) => ({ pkg: a.pkg, name: a.label, tier: a.tier, isSystem: a.isSystem, desc: descOf(a.pkg, a.isSystem) }));
  const stamp = new Date().toISOString().replace(/[:.]/g, '-').slice(0, 19);
  const json = JSON.stringify({ tool: 'weiwei牛 冻结清单', exported: new Date().toLocaleString(), packages: data }, null, 2);
  const txt = data.map((e) => `${e.pkg}\t${e.name}\t${e.tier}\t${e.desc}`).join('\n');
  const b64j = btoa(unescape(encodeURIComponent(json)));
  const b64t = btoa(unescape(encodeURIComponent(txt)));
  await sh(`echo '${b64j}' | base64 -d > ${dir}/freeze-${stamp}.json`);
  await sh(`echo '${b64t}' | base64 -d > ${dir}/freeze-${stamp}.txt`);
  toast(`清单已导出到 ${dir}`);
  log(`导出清单 ${data.length} 个 -> ${dir}`);
}

async function importList() {
  if (!apps.length) { toast('请先刷新列表'); return; }
  const out = await sh('cat /sdcard/weiwei-froze/import.txt 2>/dev/null');
  let pkgs = [];
  if (out.trim().startsWith('{')) {
    try { const j = JSON.parse(out); pkgs = (j.packages || []).map((x) => x.pkg || x); } catch (e) { }
  } else {
    pkgs = out.split(/\r?\n/).map((s) => s.trim()).filter((x) => x && !x.startsWith('#'));
  }
  if (!pkgs.length) { toast('未识别到包名，请把清单放到 /sdcard/weiwei-froze/import.txt'); return; }
  document.querySelectorAll('#freezeList input[type=checkbox]').forEach((cb) => {
    const a = apps.find((x) => x.pkg === cb.dataset.pkg);
    cb.checked = !!(a && a.tier !== 'critical' && pkgs.includes(a.pkg));
  });
  toast(`导入 ${pkgs.length} 个包，已匹配勾选`);
  log(`导入清单 ${pkgs.length} 个包`);
}

// ================= 应用备份 =================
function renderBackup() {
  const ul = $('backupList');
  ul.innerHTML = '';
  const withSys = $('chkBackupSystem').checked;
  const kw = backupKeyword.trim().toLowerCase();
  const list = backupApps.filter((a) =>
    (withSys || !a.isSystem) &&
    (!kw || a.pkg.toLowerCase().includes(kw) || a.label.toLowerCase().includes(kw))
  );
  const frag = document.createDocumentFragment();
  list.forEach((a) => {
    const li = document.createElement('li');
    li.className = 'app-item';
    const cb = document.createElement('input');
    cb.type = 'checkbox'; cb.dataset.pkg = a.pkg;
    const mid = document.createElement('div');
    mid.className = 'mid';
    mid.innerHTML = midHtml(a);
    const badges = document.createElement('div');
    badges.className = 'badges';
    badges.innerHTML = `<span class="state">${esc(a.versionName || '')}</span><span class="time">${esc(a.installTime || '—')}</span>`;
    li.append(cb, makeIcon(a.pkg, a.label), mid, badges);
    frag.appendChild(li);
  });
  ul.appendChild(frag);
  $('statsBackup').textContent = `已选 ${checkedIn('#backupList').length} / ${list.length}`;
}

async function loadBackupApps() {
  if (busy.bk) { toast('正在读取，请稍等'); return; }
  busy.bk = true;
  setStats('statsBackup', '读取中…');
  setProg('Backup', 3);
  try {
    if (!backupApps.length) {
      backupApps = await withTimeout(readAllApps((p) => {
        setProg('Backup', p);
        if (p === 20) setStats('statsBackup', '读取中：包列表…');
        else if (p === 45) setStats('statsBackup', '读取中：系统包…');
        else if (p === 75) setStats('statsBackup', '读取中：安装时间…');
      }), 45000, '读取应用列表');
    }
    renderBackup();
  } catch (e) {
    setStats('statsBackup', '读取失败：' + ((e && e.message) || e) + ' · 可再点「加载列表」');
    log('[失败] 备份页读取列表：' + ((e && e.message) || e));
  } finally {
    setProg('Backup', null);
    busy.bk = false;
  }
}

async function doBackup() {
  const sel = checkedIn('#backupList');
  if (!sel.length) { toast('请先勾选要备份的应用'); return; }
  const stamp = stampNow();
  currentStamp = stamp;
  const env = [];
  if ($('chkBkOnlyApk').checked) env.push('WF_NODATA=1');
  if ($('chkBkNoCache').checked) env.push('WF_NOCACHE=1');
  const envPrefix = env.length ? env.join(' ') + ' ' : '';
  log(`开始备份 ${sel.length} 个 -> ${BK_ROOT}/${stamp}  [${$('chkBkOnlyApk').checked ? '只备APK' : ($('chkBkNoCache').checked ? '含数据·排除缓存' : '含全部数据')}]`);
  toast(`备份中 ${sel.length} 个，请勿关闭页面`);
  let ok = 0;
  setProg('Backup', 2);
  $('pathBackup').textContent = '本次备份目录：内部存储/backup/' + stamp + '/';
  for (let i = 0; i < sel.length; i++) {
    const p = sel[i];
    log(`备份 ${p} …`);
    setStats('statsBackup', `备份中 ${i + 1}/${sel.length} · ${p}`);
    setProg('Backup', ((i + 1) / sel.length) * 100);
    const out = await sh(`${envPrefix}sh ${MOD_DIR}/scripts/backup.sh ${stamp} ${p}`);
    log((out || '').trim());
    if (/^OK /.test((out || '').trim())) ok++;
  }
  setProg('Backup', null);
  log(`备份完成：成功 ${ok}/${sel.length}，目录 ${BK_ROOT}/${stamp}`);
  toast(`备份完成 ${ok}/${sel.length}`);
  await refreshBackupStamps();
  setStats('statsBackup', `上次备份 ${ok}/${sel.length} · ${stamp}`);
  updateRestorePath(stamp);
}

$('chkBkOnlyApk').addEventListener('change', () => {
  $('chkBkNoCache').disabled = $('chkBkOnlyApk').checked;
});

// ================= 应用恢复 =================
function updateRestorePath(stamp) {
  const el = $('pathRestore');
  if (!el) return;
  el.textContent = stamp
    ? '备份位置：内部存储/backup/' + stamp + '/  （每个包一个文件夹，内含 APK、data、meta.json）'
    : '备份位置：内部存储/backup/';
}

async function refreshBackupStamps() {
  const out = await sh(`mkdir -p ${BK_ROOT} 2>/dev/null; ls -1 ${BK_ROOT} 2>/dev/null`);
  const stamps = out.split(/\r?\n/).map((s) => s.trim()).filter(Boolean);
  const c = $('cmbBackupStamp');
  const keep = currentStamp || c.value;
  c.innerHTML = '';
  if (!stamps.length) {
    const o = document.createElement('option'); o.value = ''; o.textContent = '（暂无备份）'; c.appendChild(o);
    updateRestorePath('');
    return;
  }
  stamps.forEach((s) => {
    const o = document.createElement('option'); o.value = s; o.textContent = s + (s === keep ? '（已选）' : ''); c.appendChild(o);
  });
  const pickFrom = stamps.includes(keep) ? keep : stamps[0];
  c.value = pickFrom;
  updateRestorePath(pickFrom);
}

// 读取已装应用的版本号（复用 loadDumpMeta 的全量解析缓存，不再重复 dumpsys）
let installedMetaCache = null;
async function loadInstalledMeta() {
  if (installedMetaCache) return installedMetaCache;
  const meta = await loadDumpMeta();
  const map = {};
  for (const k in meta) map[k] = { vc: meta[k].vc, vn: meta[k].vn };
  installedMetaCache = map;
  return map;
}

const RESTORE_TEXT = { missing: '未安装', older: '备份更新', same: '同版本', newer: '现装更新', unknown: '已装' };
const RESTORE_TAG = { missing: 'safe', older: 'caution', same: 'dim', newer: 'dim', unknown: 'dim' };

// 三档恢复建议：未安装/备份更新 → 建议恢复；同版本/现装更新 → 无需恢复；已装版本未知 → 不建议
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
  setStats('statsRestore', '读取中：备份目录…');
  setProg('Restore', 3);
  updateRestorePath(stamp);
  try {
    await withTimeout(loadRestoreListInner(stamp), 60000, '读取备份清单');
    setProg('Restore', 100);
  } catch (e) {
    setStats('statsRestore', '读取失败：' + ((e && e.message) || e) + ' · 可再点「读取备份」');
    log('[失败] 读取备份清单：' + ((e && e.message) || e));
  } finally {
    setProg('Restore', null);
    busy.rs = false;
  }
}

async function loadRestoreListInner(stamp) {
  currentStamp = stamp;
  updateRestorePath(stamp);
  const dirs = (await sh(`ls -1 ${BK_ROOT}/${stamp} 2>/dev/null`)).split(/\r?\n/).map((s) => s.trim()).filter(Boolean);
  setProg('Restore', 18);
  setStats('statsRestore', '读取中：已装应用…');

  // 已装集合（用于对比）
  const instOut = await sh('pm list packages -u');
  const installed = new Set(instOut.split(/\r?\n/).map((s) => s.replace('package:', '').trim()).filter(Boolean));
  setProg('Restore', 35);

  // 已装应用的版本号（dumpsys 一次解析，带缓存）
  setStats('statsRestore', '读取中：版本信息…');
  const meta = await loadInstalledMeta();
  setProg('Restore', 62);

  // 已装应用的显示名（可用时取真实名称）
  const labels = {};
  {
    const list = dirs.filter((d) => installed.has(d));
    if (list.length) {
      const infos = await pmInfos(list);
      if (infos) infos.forEach((i) => { if (i && i.packageName && i.appLabel) labels[i.packageName] = i.appLabel; });
    }
  }
  setProg('Restore', 78);

  restoreApps = [];
  // 一次 shell 读完全部 meta.json（旧版逐包 cat 要 N 次桥接往返，200+ 个包能省十几秒）
  const rawMeta = await sh(`for d in ${BK_ROOT}/${stamp}/*/; do printf '%s\\t' "$(basename "$d")"; tr -d '\\n' < "$d/meta.json" 2>/dev/null; printf '\\n'; done`);
  const metaMap = {};
  (rawMeta || '').split(/\r?\n/).forEach((line) => {
    const i = line.indexOf('\t');
    if (i <= 0) return;
    const p = line.slice(0, i); const mj = line.slice(i + 1).trim();
    try { if (mj.startsWith('{')) metaMap[p] = JSON.parse(mj); } catch (e) { }
  });
  for (const d of dirs) {
    const j = metaMap[d] || {};
    const versionName = j.versionName || '';
    const versionCode = parseInt(j.versionCode || '0', 10) || 0;
    restoreApps.push({
      pkg: d,
      label: labels[d] || nameOf(d),
      versionName, versionCode,
      installed: installed.has(d),
      isSystem: SYSTEM_RE.test(d)
    });
  }
  setProg('Restore', 92);
  setStats('statsRestore', '渲染列表…');
  classifyRestore(meta);
  renderRestore();
  const c = { missing: 0, older: 0, same: 0, newer: 0, unknown: 0 };
  restoreApps.forEach((a) => { c[a.verdict]++; });
  log(`备份 ${stamp}：共 ${restoreApps.length} · 未安装 ${c.missing} · 备份更新 ${c.older} · 同版本 ${c.same} · 现装更新 ${c.newer}`);
}

function renderRestore() {
  const ul = $('restoreList');
  ul.innerHTML = '';
  const withSys = $('chkRestoreSystem').checked;
  const list = restoreApps.filter((a) => withSys || !a.isSystem);
  const frag = document.createDocumentFragment();
  list.forEach((a) => {
    const li = document.createElement('li');
    li.className = 'app-item' + (a.verdict === 'newer' || a.verdict === 'same' || a.verdict === 'unknown' ? ' dim-item' : '');
    const cb = document.createElement('input');
    cb.type = 'checkbox'; cb.dataset.pkg = a.pkg; cb.checked = !!a.checked;
    const mid = document.createElement('div');
    mid.className = 'mid';
    mid.innerHTML = midHtml(a);
    const badges = document.createElement('div');
    badges.className = 'badges';
    const tag = `<span class="tag ${RESTORE_TAG[a.verdict]}">${RESTORE_TEXT[a.verdict]}</span>`;
    const bk = a.versionName || ('VC ' + a.versionCode);
    const cur = a.installed ? (a.curVn || (a.curVc != null ? 'VC ' + a.curVc : '已装')) : '—';
    badges.innerHTML = `${tag}<span class="state">备份 ${esc(bk)}</span><span class="time">现装 ${esc(cur)}</span>`;
    li.append(cb, makeIcon(a.pkg, a.label), mid, badges);
    frag.appendChild(li);
  });
  ul.appendChild(frag);
  updateRestoreStats();
}

function restoreCounts() {
  const c = { missing: 0, older: 0, same: 0, newer: 0, unknown: 0 };
  restoreApps.forEach((a) => { c[a.verdict]++; });
  return c;
}

function updateRestoreStats() {
  const withSys = $('chkRestoreSystem').checked;
  const list = restoreApps.filter((a) => withSys || !a.isSystem);
  const c = restoreCounts();
  $('statsRestore').textContent = `已选 ${checkedIn('#restoreList').length}/${list.length} · 未安装 ${c.missing} · 备份更新 ${c.older} · 同版本 ${c.same} · 现装更新 ${c.newer}`;
}

function pickRestore(mode) {
  const cbs = [...document.querySelectorAll('#restoreList input[type=checkbox]')];
  cbs.forEach((cb) => {
    const a = restoreApps.find((x) => x.pkg === cb.dataset.pkg);
    if (!a) { cb.checked = false; return; }
    if (mode === 'missing') cb.checked = (a.verdict === 'missing');
    else if (mode === 'older') cb.checked = (a.verdict === 'older');
    else if (mode === 'all') cb.checked = true;
    else cb.checked = false;
    a.checked = cb.checked;
  });
  updateRestoreStats();
}

async function doRestore() {
  const sel = checkedIn('#restoreList');
  if (!sel.length) { toast('请先勾选要恢复的应用'); return; }
  if (!currentStamp) { toast('请先读取备份'); return; }
  log(`开始恢复 ${sel.length} 个 <- ${BK_ROOT}/${currentStamp}`);
  // 临时禁用 ColorOS 安装校验 / 安全管家（一次 shell 批量执行）
  await sh(`for g in ${GUARD.join(' ')}; do pm disable-user "$g" >/dev/null 2>&1; done`);
  let ok = 0;
  setProg('Restore', 2);
  for (let i = 0; i < sel.length; i++) {
    const p = sel[i];
    log(`恢复 ${p} …`);
    setStats('statsRestore', `恢复中 ${i + 1}/${sel.length} · ${p}`);
    setProg('Restore', ((i + 1) / sel.length) * 100);
    const out = await sh(`sh ${MOD_DIR}/scripts/restore.sh ${currentStamp} ${p}`);
    log((out || '').trim());
    if (/^RESTORED /.test((out || '').trim())) ok++;
  }
  setProg('Restore', null);
  // 恢复管家
  await sh(`for g in ${GUARD.join(' ')}; do pm enable "$g" >/dev/null 2>&1; done`);
  log(`恢复完成：成功 ${ok}/${sel.length}`);
  toast(`恢复完成 ${ok}/${sel.length}`);
  updateRestoreStats();
}

// ================= 页签切换 =================
function switchTab(name) {
  document.querySelectorAll('.tab').forEach((t) => t.classList.toggle('active', t.dataset.tab === name));
  document.querySelectorAll('.panel').forEach((p) => p.classList.add('hidden'));
  $(`panel-${name}`).classList.remove('hidden');
}

// ---------- 事件绑定 ----------
document.querySelectorAll('.tab').forEach((t) => t.addEventListener('click', () => switchTab(t.dataset.tab)));

$('btnProbe').addEventListener('click', probeBridge);
$('btnRefresh').addEventListener('click', () => {
  if (!$('panel-backup').classList.contains('hidden')) loadBackupApps();
  else loadApps();
});
$('btnDisable').addEventListener('click', () => apply('disable'));
$('btnEnable').addEventListener('click', () => apply('enable'));
$('btnSort').addEventListener('click', () => {
  sortMode = SORT_NEXT[sortMode] || 'timeDesc';
  $('btnSort').textContent = SORT_TEXT[sortMode] || '排序';
  renderFreeze();
});
$('btnSaveProfile').addEventListener('click', saveProfile);
$('btnLoadProfile').addEventListener('click', loadProfile);
$('btnExport').addEventListener('click', exportList);
$('btnImport').addEventListener('click', importList);

$('txtSearch').addEventListener('input', (e) => { keyword = e.target.value; renderFreeze(); });
$('chkAll').addEventListener('change', (e) => {
  document.querySelectorAll('#freezeList input[type=checkbox]').forEach((cb) => {
    const a = apps.find((x) => x.pkg === cb.dataset.pkg);
    if (a && a.tier !== 'critical') cb.checked = e.target.checked;
  });
});

// 备份
$('btnLoadBackupApps').addEventListener('click', loadBackupApps);
$('btnBackup').addEventListener('click', doBackup);
$('txtBackupSearch').addEventListener('input', (e) => { backupKeyword = e.target.value; renderBackup(); });
$('chkBackupSystem').addEventListener('change', renderBackup);
$('chkBackupAll').addEventListener('change', (e) => {
  document.querySelectorAll('#backupList input[type=checkbox]').forEach((cb) => { cb.checked = e.target.checked; });
});

// 恢复
$('btnLoadBackup').addEventListener('click', async () => {
  if (busy.rs) { toast('正在读取，请稍等'); return; }
  busy.rs = true;
  setStats('statsRestore', '正在读取备份目录…（最长 20 秒）');
  try {
    await withTimeout(refreshBackupStamps(), 20000, '读取备份目录');
  } catch (e) {
    setStats('statsRestore', '读取失败：' + ((e && e.message) || e) + ' · 可再点「读取备份」重试');
    log('[失败] 读取备份目录：' + ((e && e.message) || e));
    busy.rs = false;
    return;
  }
  busy.rs = false;
  await loadRestoreList();
});
$('btnRestore').addEventListener('click', doRestore);
$('chkRestoreSystem').addEventListener('change', renderRestore);
$('btnPickMissing').addEventListener('click', () => pickRestore('missing'));
$('btnPickOlder').addEventListener('click', () => pickRestore('older'));
$('btnPickAll').addEventListener('click', () => pickRestore('all'));
$('btnPickNone').addEventListener('click', () => pickRestore('none'));
$('restoreList').addEventListener('change', (e) => {
  const cb = e.target;
  if (cb && cb.type === 'checkbox' && cb.dataset.pkg) {
    const a = restoreApps.find((x) => x.pkg === cb.dataset.pkg);
    if (a) a.checked = cb.checked;
  }
  updateRestoreStats();
});
$('backupList').addEventListener('change', () => {
  $('statsBackup').textContent = `已选 ${checkedIn('#backupList').length} / ${$('backupList').children.length}`;
});

// ================= 桌面整理（OplusLauncher / launcher.db） =================
// 与 PC 端同一套逻辑：读 singledesktopitems → 按 18 类归文件夹 → 根图标 4×6 紧凑重排 →
// 停桌面进程 → 覆盖库 → 校验 → 恢复权限。Dock(-101)、部件(107)、卡片(100) 一律不动。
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
    const names = c.items.slice(0, 8).map((x) => esc(x.title)).join(' · ');
    const more = c.items.length > 8 ? ' 等' : '';
    mid.innerHTML = '<div class="name">' + esc(c.label) + '（' + c.count + '）' +
      (c.fromLayout ? ' <span class="tag">沿用</span>' : '') + '</div>' +
      '<div class="pkg">桌面第 ' + c.screen + ' 屏 · 第 ' + (c.folderId) + ' 号文件夹</div>' +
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
  try {
    const out = await withTimeout(sh('sh ' + LB_SH + ' check 2>&1'), 30000, '环境自检');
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
  busy.lb = false;
}

async function lbRead() {
  if (busy.lb) { toast('正在读取，请稍等'); return; }
  busy.lb = true;
  setStats('statsDesktop', '正在读取当前桌面布局…（最长 30 秒）');
  try {
    const out = await withTimeout(sh('sh ' + LB_SH + ' read 2>&1'), 30000, '读取桌面');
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
  busy.lb = false;
}

async function lbPreview() {
  if (!lbRows) { toast('先点「读取当前桌面」'); setStats('statsDesktop', '先点「读取当前桌面」读取布局'); return; }
  const fromDefault = lbMode === 'learned' && lbDefault && lbDefault.folders && lbDefault.folders.length;
  const learned = lbMode === 'learned'
    ? (fromDefault ? lbDefault.folders : lbLearnFolders(lbRows))
    : null;
  lbPlan = lbBuildPlan(lbRows, learned);
  lbPlan.source = learned
    ? (fromDefault ? '默认分组（' + new Date(lbDefault.updatedAt || Date.now()).toLocaleString() + ' 学习）' : '当前桌面布局')
    : '18 类规则';
  lbPlan.learnedCount = learned ? learned.filter((f) => f.members && f.members.length).length : 0;
  lbRenderPlan();
  setStats('statsDesktop', '方案 · 文件夹 ' + lbPlan.folders + '（沿用 ' + lbPlan.learnedCount + '）· 归入 ' +
    lbPlan.moved + ' · 桌面留 ' + lbPlan.rootLeft + ' · ' + lbPlan.pages + ' 屏 · ' + lbPlan.source);
  log('方案已生成：来源 ' + lbPlan.source + ' / 文件夹 ' + lbPlan.folders + ' / 归入 ' + lbPlan.moved +
    ' / 桌面残留 ' + lbPlan.rootLeft + ' / 原文件夹 ' + lbPlan.oldFolders);
}

async function lbWriteSql(sql) {
  const lines = String(sql).split('\n');
  const step = 150;
  await sh('rm -f /data/local/tmp/wf_plan.sql');
  for (let i = 0; i < lines.length; i += step) {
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
    setStats('statsDesktop', '再点一次「确认写入」即改桌面库（会先自动备份，可回滚）');
    setTimeout(() => { lbArm = 0; const b = $('btnLbApply'); if (b) b.textContent = '应用整理'; }, 10500);
    return;
  }
  lbArm = 0;
  $('btnLbApply').textContent = '应用整理';
  if (busy.lb) { toast('正在执行，请稍等'); return; }
  busy.lb = true;
  setStats('statsDesktop', '正在写入…停桌面进程 + 写库（约 5–20 秒）');
  try {
    await lbWriteSql(lbPlan.sql);
    const out = await withTimeout(sh('sh ' + LB_SH + ' apply /data/local/tmp/wf_plan.sql 2>&1'), 90000, '写入桌面库');
    log((out || '').trim());
    if (/^OK /m.test(out || '')) {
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
  try {
    const out = await withTimeout(sh('sh ' + LB_SH + ' rollback 2>&1'), 60000, '回滚桌面库');
    log((out || '').trim());
    setStats('statsDesktop', /^OK /m.test(out || '') ? '已回滚到最近备份 · 按 Home 键看桌面' : '回滚没成功 · 看日志');
    lbRows = null; lbPlan = null;
    $('desktopList').innerHTML = '';
  } catch (e) {
    setStats('statsDesktop', '回滚失败：' + ((e && e.message) || e));
  }
  busy.lb = false;
}

async function probeBridge() {
  log('—— 桥接诊断 ——');
  log('kernelsu 模块：' + (KSU ? '有' : '无') + ' · globalThis.ksu：' + (G ? '有' : '无'));
  const cands = bridgeCands();
  log('可选 exec：' + (cands.map((c) => c.label).join(' / ') || '无'));
  if (!cands.length) { setStats('statsFreeze', '没有可用的 exec，管理器桥接缺失'); return; }
  const c0 = cands[0];
  for (const st of EXEC_STYLES) {
    const t0 = Date.now();
    const r = await execByStyle(c0, 'echo L1; echo L2; id -u', st, 5000);
    log('· [' + st + '] ' + (Date.now() - t0) + 'ms → ' + (r
      ? ('errno=' + r.errno + ' len=' + String(r.stdout || '').length + ' out=' + JSON.stringify(String(r.stdout || '')))
      : '无返回'));
  }
  const p1 = await exec('printf "A\\nB\\nC\\n"');
  log('多行直传：len=' + String(p1.stdout || '').length + ' ' + JSON.stringify(String(p1.stdout || '')));
  const p2 = await exec('printf "A\\nB\\nC\\n" | tr "\\n" "~"');
  log('换行转~：' + JSON.stringify(String(p2.stdout || '')));
  const p3 = await exec('printf "A\\nB\\nC\\n" | base64 -w0');
  let dec3 = '解码失败';
  try { dec3 = JSON.stringify(b64Decode(p3.stdout || '')); } catch (e) { }
  log('base64直传：' + JSON.stringify(String(p3.stdout || '')) + ' → 解 ' + dec3);
  const t1 = (await exec('command -v base64')).stdout || '';
  const t2 = (await exec('command -v tr')).stdout || '';
  log('工具：base64=' + (t1.trim() || '无') + ' · tr=' + (t2.trim() || '无'));
  const r5 = await sh('id -u; printf "X\\nY\\n"');
  log('sh() 通道（b64Mode=' + b64Mode + '）→ ' + JSON.stringify(String(r5 || '')));
  const r6 = await sh('ls /data/adb/modules/weiwei.froze/scripts');
  log('模块脚本：' + JSON.stringify(String(r6 || '').trim()));
  const uz = (await sh('command -v unzip 2>/dev/null')).trim();
  log('取图标 unzip：' + (uz || '无（图标只能用首字）'));
  const schemeOK = await probeImage('ksu://icon/com.android.settings', 1200);
  log('管理器图标协议 ksu://icon：' + (schemeOK ? '可用' : '不可用'));
  setStats('statsFreeze', '诊断完成 · 把日志区这几行发我即可定位');
}

$('btnLbCheck').addEventListener('click', lbEnvCheck);
$('btnLbRead').addEventListener('click', lbRead);
$('btnLbPlan').addEventListener('click', lbPreview);
$('btnLbApply').addEventListener('click', lbApply);
$('btnLbRollback').addEventListener('click', lbRollback);
$('cmbLbMode').addEventListener('change', (e) => {
  lbMode = e.target.value === 'auto' ? 'auto' : 'learned';
  lbPlan = null;
  $('desktopList').innerHTML = '';
  setStats('statsDesktop', lbMode === 'auto' ? '模式：按 18 类重排' : '模式：沿用当前布局');
});
$('btnLbSaveDefault').addEventListener('click', lbSaveDefault);
$('btnLbClearDefault').addEventListener('click', lbClearDefault);

$('cmbBackupStamp').addEventListener('change', (e) => {
  currentStamp = e.target.value;
  updateRestorePath(currentStamp);
  restoreApps = [];
  $('restoreList').innerHTML = '';
  setStats('statsRestore', currentStamp ? '已选备份 ' + currentStamp + ' · 点「读取备份」' : '未读取 · 点「读取备份」');
});

// ---------- 右侧快速滚动条 ----------
{
  const rail = $('rail'), up = $('railUp'), down = $('railDown');
  const track = $('railTrack'), thumb = $('railThumb');
  if (!rail || !track || !thumb) return;
  const docH = () => Math.max(document.documentElement.scrollHeight, document.body.scrollHeight);
  const maxScroll = () => Math.max(0, docH() - window.innerHeight);
  function sync() {
    const mx = maxScroll();
    if (mx < 240) { rail.classList.add('hidden'); return; }
    rail.classList.remove('hidden');
    const h = track.clientHeight || 1;
    const th = Math.max(44, Math.min(h, h * (window.innerHeight / docH())));
    const top = mx > 0 ? (window.scrollY / mx) * (h - th) : 0;
    thumb.style.height = th + 'px';
    thumb.style.top = Math.max(0, Math.min(h - th, top)) + 'px';
  }
  window.addEventListener('scroll', () => requestAnimationFrame(sync), { passive: true });
  window.addEventListener('resize', sync);
  if (typeof ResizeObserver !== 'undefined') {
    const ro = new ResizeObserver(() => sync());
    try { ro.observe(document.body); } catch (e) { }
  }
  const step = (dir) => window.scrollBy({ top: dir * window.innerHeight * 0.8, behavior: 'smooth' });
  up.addEventListener('click', () => step(-1));
  down.addEventListener('click', () => step(1));
  let dragging = false;
  const moveTo = (clientY) => {
    const r = track.getBoundingClientRect();
    const th = thumb.offsetHeight;
    const span = Math.max(1, r.height - th);
    const ratio = Math.min(1, Math.max(0, (clientY - r.top - th / 2) / span));
    window.scrollTo(0, ratio * maxScroll());
  };
  const begin = (e, y) => { dragging = true; thumb.classList.add('drag'); moveTo(y); e.preventDefault(); };
  thumb.addEventListener('touchstart', (e) => begin(e, e.touches[0].clientY), { passive: false });
  thumb.addEventListener('pointerdown', (e) => begin(e, e.clientY));
  window.addEventListener('touchmove', (e) => { if (dragging) { moveTo(e.touches[0].clientY); e.preventDefault(); } }, { passive: false });
  window.addEventListener('pointermove', (e) => { if (dragging) moveTo(e.clientY); });
  const end = () => { dragging = false; thumb.classList.remove('drag'); };
  window.addEventListener('touchend', end);
  window.addEventListener('pointerup', end);
  window.addEventListener('pointercancel', end);
  setTimeout(sync, 200);
}

// ---------- 启动：只做本地初始化，不读任何东西（点按钮才加载） ----------
{
  const hasExec = !!(KSU && typeof KSU.exec === 'function') || !!(G && typeof G.exec === 'function');
  if (!hasExec) log('桥接不可用 · 模块可能未获 Root 授权');
  refreshCombo();
  showIdleHints();
  updateRestorePath('');
}
})();
