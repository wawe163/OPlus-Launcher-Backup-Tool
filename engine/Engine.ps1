# =====================================================================
# PhoneAssistant 引擎层（公共 / 备份 / 恢复 / 桌面分类）
# 被主程序 PhoneAssistant.ps1 点源引用；也可在 CLI 下直接调用函数
# 适配：OPPO / OnePlus（ColorOS / 氧OS），已在 Android 17 / ColorOS 17、KSU Root 上验证；
#       其他带 Root 的安卓设备可参考调整桌面包名与数据路径。
#
# Copyright (C) 2026 weiwei牛
# This program is free software: you can redistribute it and/or modify
# it under the terms of the GNU General Public License as published by
# the Free Software Foundation, either version 3 of the License, or
# (at your option) any later version. See LICENSE for details.
# =====================================================================

$ErrorActionPreference = 'Stop'
$script:Adb = 'adb'

# 校验某个解释器可真正运行标准库（sqlite3/json/re/os），避免命中微软商店占位 stub
function Test-PythonRunnable {
    param([string]$Exe)
    if (-not $Exe) { return $false }
    if (-not ($Exe -match '\\' -or $Exe -match '/')) {
        # 纯命令名：靠 PATH 解析，直接试跑
    } elseif (-not (Test-Path -LiteralPath $Exe)) { return $false }
    try {
        [void](& $Exe -c "import sqlite3,json,re,os" 2>&1)
        return ($LASTEXITCODE -eq 0)
    } catch { return $false }
}

# 解析 Python：优先工具内置便携解释器 lib\python\python.exe，其次 PATH 中非商店 stub 的 python；
# 本机若没装独立 Python，内置解释器可保证桌面布局读写/快照功能离线可用。
$script:Python = $null
$pyCandidates = New-Object System.Collections.Generic.List[string]
$bundledPy = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\lib\python\python.exe'))
$pyCandidates.Add($bundledPy)
$whereExe = Join-Path $env:SystemRoot 'System32\where.exe'
if (-not (Test-Path $whereExe)) { $whereExe = 'where.exe' }
$wherePy = & $whereExe python 2>$null | Where-Object { $_ -match '\.exe$' -and $_ -notmatch 'WindowsApps' }
foreach ($w in $wherePy) { $pyCandidates.Add($w.Trim()) }
foreach ($cand in $pyCandidates) {
    if (Test-PythonRunnable $cand) { $script:Python = $cand; break }
}
if (-not $script:Python) { $script:Python = 'python' }

# 系统/厂商前缀，默认跳过这些包
$script:SystemPrefix = '^(android|com\.android|com\.oplus|com\.oppo|com\.coloros|com\.heytap|com\.realme|oplus\.|cn\.coloros)'

# 数据落盘映射（备份读取 / 恢复写入共用）
$script:TargetMap = @{
    'data'    = '/data/media/0/Android/data'
    'user'    = '/data/user/0'
    'user_de' = '/data/user_de/0'
}

# ColorOS 安装校验 / 安全管家（恢复前临时禁用，结束后恢复）
$script:GuardPkgs = 'com.oplus.appdetail','com.coloros.phonemanager','com.oplus.phonemanagerlite'

# ---------------------------------------------------------------------
# 日志：主程序可覆盖 $script:LogAction 回调（签名: [string]$msg, [string]$level）
# level: info / ok / warn / err / head
# ---------------------------------------------------------------------
$script:LogAction = $null
function Write-Log {
    param([string]$Msg, [string]$Level = 'info')
    if ($null -ne $script:LogAction) {
        try { & $script:LogAction $Msg $Level; return } catch {}
    }
    $color = switch ($Level) { 'ok' {'Green'} 'warn' {'Yellow'} 'err' {'Red'} 'head' {'Cyan'} default {'Gray'} }
    Write-Host $Msg -ForegroundColor $color
}

# ---------------------------------------------------------------------
# 设备 / Root
# ---------------------------------------------------------------------
function Test-DeviceOnline {
    try { $lines = & $script:Adb devices 2>&1 } catch { return $false }
    foreach ($l in $lines) { if ($l -match '(\S+)\s+device$') { return $true } }
    return $false
}

function Ensure-DeviceOnline {
    if (Test-DeviceOnline) { return $true }
    Write-Log '  [设备离线] 重启 adb 等待重连...' 'warn'
    try { [void](& $script:Adb kill-server 2>&1) } catch {}
    Start-Sleep -Seconds 2
    try { [void](& $script:Adb start-server 2>&1) } catch {}
    for ($k = 0; $k -lt 15; $k++) {
        Start-Sleep -Seconds 2
        if (Test-DeviceOnline) { Write-Log '  [设备已重连]' 'ok'; return $true }
    }
    return $false
}

function Test-Root {
    $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try {
        $id = (& $script:Adb shell 'export PATH=/system/bin:/system/xbin:/vendor/bin; /system/bin/su -c id' 2>&1 | Out-String)
        return ($id -match 'uid=0')
    } catch { return $false } finally { $ErrorActionPreference = $prev }
}

# 以 root 执行一条 shell 命令（手机端 PATH 默认为空，先补上）
function Invoke-Root {
    param([string]$Command)
    $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try {
        $inner = "export PATH=/system/bin:/system/xbin:/vendor/bin; " + $Command
        $esc = $inner -replace "'", "'\''"
        $out = & $script:Adb shell "/system/bin/su -c '$esc'" 2>&1 | Out-String
        return $out
    } finally { $ErrorActionPreference = $prev }
}

function Get-InstalledPackageSet {
    $list = & $script:Adb shell 'pm list packages' 2>&1
    $set = New-Object System.Collections.Generic.HashSet[string]
    foreach ($l in $list) { $p = ($l -replace 'package:','').Trim(); if ($p) { [void]$set.Add($p) } }
    return $set
}

# 枚举第三方包（-3）；可选是否保留系统前缀
function Get-ThirdPartyPackages {
    param([switch]$IncludeSystem)
    $list = & $script:Adb shell 'pm list packages -3' 2>&1
    $out = New-Object System.Collections.Generic.List[string]
    foreach ($l in $list) {
        $p = ($l -replace 'package:','').Trim()
        if (-not $p) { continue }
        if (-not $IncludeSystem -and $p -match $script:SystemPrefix) { continue }
        $out.Add($p)
    }
    return $out
}

# 读取包元信息：versionCode / versionName / 显示名；可复用已取到的 dumpsys 文本，避免重复调用
function Get-PackageMeta {
    param([string]$Pkg, [string]$Dumps)
    $vc = $null; $vn = ''
    if (-not $Dumps) { $Dumps = (& $script:Adb shell "dumpsys package $Pkg" 2>&1 | Out-String) }
    if ($Dumps -match 'versionCode=(\d+)') { $vc = [int]$Matches[1] }
    if ($Dumps -match 'versionName=([^\r\n\s]+)') { $vn = $Matches[1] }
    # 显示名优先取 nonLocalizedLabel，其次离线名称表，最后包名末段
    $name = ''
    if ($Dumps -match 'nonLocalizedLabel=([^\r\n\s}]+)') { $name = $Matches[1].Trim('"') }
    if (-not $name -and $script:AppNameTable.ContainsKey($Pkg)) { $name = $script:AppNameTable[$Pkg] }
    if (-not $name) { $name = ($Pkg -split '\.')[-1] }
    # 已授予的运行时/安装权限：重装或单独恢复数据后系统会回落成默认拒绝，
    # 不少应用缺权限启动即崩，所以备份时记录下来，恢复时补回。
    $perms = @()
    foreach ($m in [regex]::Matches($Dumps, '([a-zA-Z0-9_.]+\.permission\.[A-Z0-9_]+): granted=true')) {
        $perm = $m.Groups[1].Value
        if ($perms -notcontains $perm) { $perms += $perm }
    }
    return [pscustomobject]@{ Pkg = $Pkg; VC = $vc; VN = $vn; Name = $name; Perms = $perms }
}

# 批量取元信息：一次全量 dumpsys package 本地解析 versionName/label，替代逐包 su 往返
function Get-PackageMetaBulk {
    param([string[]]$Pkgs)
    $map = @{}
    $dumps = Invoke-Root "dumpsys package"
    if ($dumps) {
        $blocks = [regex]::Split($dumps, "(?m)^\s*Package \[")
        foreach ($b in $blocks) {
            if ($b -match '^([^\]]+)\]') {
                $pk = $Matches[1]
                $vn = ''; $lb = ''; $vc = $null
                if ($b -match 'versionName=([^\r\n\s]+)') { $vn = $Matches[1].Trim('"') }
                if ($b -match 'versionCode=(\d+)') { $vc = [int]$Matches[1] }
                if ($b -match 'nonLocalizedLabel=([^\r\n\s}]+)') { $lb = $Matches[1].Trim('"') }
                $map[$pk] = @{ VN = $vn; Label = $lb; VC = $vc }
            }
        }
    }
    $res = @{}
    foreach ($p in $Pkgs) {
        $lb = ''; $vn = ''; $vc = $null
        if ($map.ContainsKey($p)) { $vn = $map[$p].VN; $lb = $map[$p].Label; $vc = $map[$p].VC }
        if (-not $lb -and $script:AppNameTable.ContainsKey($p)) { $lb = $script:AppNameTable[$p] }
        if (-not $lb) { $lb = ($p -split '\.')[-1] }
        $res[$p] = [pscustomobject]@{ Pkg = $p; Name = $lb; VN = $vn; VC = $vc }
    }
    return $res
}

function Get-InstalledVersionCode {
    param([string]$Pkg)
    $out = (& $script:Adb shell "dumpsys package $Pkg" 2>&1 | Out-String)
    if ($out -match 'versionCode=(\d+)') { return [int]$Matches[1] }
    return $null
}

# 内置 包名 -> 中文显示名（离线兜底，普通 shell 读不到系统 label 时使用）
# 优先用 launcher.db 的桌面标题；取不到再查本表；最后回退包名末段。
$script:AppNameTable = @{
    # 社交 / 通讯
    'com.tencent.mm' = '微信'
    'com.tencent.mobileqq' = 'QQ'
    'com.tencent.qt.sns' = 'QQ空间'
    'com.tencent.weread' = '微信读书'
    'com.xingin.xhs' = '小红书'
    'com.fuck.android.rimet' = '钉钉'
    'org.telegram.messenger' = 'Telegram'
    'org.thunderdog.challegram' = 'Telegram(第三方)'
    'com.weico.international' = '微博国际版'
    'com.baidu.tieba' = '百度贴吧'
    'com.huanchengfly.tieba.post' = '贴吧(第三方)'
    'com.oneplus.bbs' = '一加社区'
    'com.oneplus.member' = '一加会员'
    # 视频 / 短视频
    'tv.danmaku.bili' = '哔哩哔哩'
    'tv.danmaku.bilibilihd' = '哔哩哔哩 HD'
    'me.iacn.biliroaming' = 'B 站助手'
    'com.imcys.bilibilias' = 'B 站 AS 助手'
    'com.ss.android.ugc.aweme' = '抖音'
    'com.ss.android.article.video' = '西瓜视频'
    'com.youku.phone' = '优酷'
    'com.netflix.mediaclient' = 'Netflix'
    'com.sankuai.moviepro' = '美团影视'
    'com.lizongying.mytv1' = 'myTV 影视'
    'com.tcl.tclplus' = 'TCL 影视'
    'cn.cntv' = '央视影音'
    'com.baidu.youavideo' = '好看视频'
    'com.mxtech.videoplayer.ad' = 'MX 播放器'
    # 音乐
    'com.netease.cloudmusic' = '网易云音乐'
    'cn.kuwo.player' = '酷我音乐'
    'com.heytap.music' = '欢太音乐'
    'com.salt.music' = '汽水音乐'
    'cn.toside.music.mobile' = '汁汁音乐'
    'com.shafa.xmusic' = '沙发音乐'
    # 购物 / 外卖 / 生活
    'com.taobao.taobao' = '淘宝'
    'com.tmall.wireless' = '天猫'
    'com.taobao.idlefish' = '闲鱼'
    'com.taobao.etao' = '一淘'
    'com.jingdong.app.mall' = '京东'
    'com.jd.jxj' = '京喜'
    'com.xunmeng.pinduoduo' = '拼多多'
    'com.xiaomi.youpin' = '小米有品'
    'com.sankuai.meituan' = '美团'
    'com.smzdm.client.android' = '值得买'
    'com.fanli.android.apps' = '返利'
    'cn.amazon.mShop.android' = '亚马逊购物'
    # 出行
    'com.autonavi.minimap' = '高德地图'
    'com.tongcheng.android' = '携程/同程'
    'com.yiche.autoeasy' = '易车'
    'cn.com.changan.cvim' = '长安智行'
    'com.jdd.motorfans' = '摩托邦'
    'com.hzmodi.motocircle' = '摩托圈'
    # 金融 / 支付
    'com.eg.android.AlipayGphone' = '支付宝'
    'com.unionpay.tsmservice' = '云闪付'
    'com.finshell.wallet' = '钱包'
    # 阅读 / 学习 / AI
    'com.heytap.reader' = '欢太读书'
    'org.legado.app.release' = 'Legado 阅读'
    'com.hiroshi.cimoc' = 'Cimoc 漫画'
    'com.cimoc.haleydu' = 'Cimoc 漫画'
    'com.JMComic3.app' = 'JM 漫画'
    'com.duolingo' = '多邻国'
    'com.shanbay.listen' = '扇贝听力'
    'com.shanbay.sentence' = '扇贝背词'
    'com.shanbay.news' = '扇贝新闻'
    'com.shanbay.kaoyan' = '扇贝考研'
    'com.maimemo.momolist.android' = '墨墨背单词'
    'cn.com.langeasy.LangEasyLexis' = '乐词背单词'
    'com.liulishuo.vira' = '流利说'
    'com.liulishuo.engzo' = '流利说英语'
    'com.deepseek.chat' = 'DeepSeek'
    'com.moonshot.kimichat' = 'Kimi'
    'com.aliyun.tongyi' = '通义'
    'com.tencent.hunyuan.app.chat' = '腾讯元宝'
    'ai.x.grok' = 'Grok'
    'com.google.android.apps.bard' = 'Gemini'
    'cn.com.chsi.chsiapp' = '学信网'
    'com.exam8.zikao' = '自考题库'
    # 摄影 / 图片
    'com.agc.gcam84' = 'GCam 相机'
    'com.iudesk.android.photo.editor' = '图片编辑'
    'com.one.click.ido.screenshot' = '截图'
    # 办公 / 工具 / 浏览器
    'cn.wps.moffice_eng' = 'WPS'
    'com.kingsoft' = '金山'
    'com.android.email' = '邮件'
    'com.coloros.note' = '便签'
    'com.coloros.calculator' = '计算器'
    'com.miui.calculator' = '小米计算器'
    'com.moji.mjweather' = '墨迹天气'
    'com.coloros.weather2' = '天气'
    'com.xiachufang' = '下厨房'
    'com.baidu.netdisk' = '百度网盘'
    'com.mfcloudcalculate.networkdisk' = '网盘'
    'com.ctfile' = '奶牛快传'
    'org.localsend.localsend_app' = 'LocalSend'
    'com.xunlei.downloadprovider' = '迅雷'
    'com.utorrent.client.pro' = 'uTorrent'
    'com.tencent.mtt' = 'QQ 浏览器'
    'com.quark.browser' = '夸克浏览器'
    'mark.via' = 'Via 浏览器'
    'com.android.chrome' = 'Chrome'
    'com.coloros.filemanager' = '文件管理'
    'com.coloros.translate' = '系统翻译'
    'com.qb.qtranslator' = '翻译'
    'com.iflytek.inputmethod' = '讯飞输入法'
    'com.oplus.keyboard' = '系统输入法'
    'com.wibo.bigbang.ocr' = '大爆炸 OCR'
    'com.coloros.ocrscanner' = '扫一扫'
    'com.ruler.csw' = '尺子'
    'com.coloros.compass2' = '指南针'
    'com.coloros.alarmclock' = '闹钟'
    'com.coloros.soundrecorder' = '录音机'
    'com.heytap.health' = '健康'
    'com.huawei.health' = '华为健康'
    'com.mi.earphone' = '小米耳机'
    'com.heytap.themestore' = '主题商店'
    'com.microsoft.emmx' = 'Edge 浏览器'
    'com.coolapk.market' = '酷安'
    'com.taptap' = 'TapTap'
    'com.valvesoftware.android.steam.community' = 'Steam'
    'com.xiaomi.smarthome' = '米家'
    'com.xiaomi.router' = '小米路由器'
    'com.tencent.android.qqdownloader' = '应用宝'
    'com.estrongs.android.pop' = 'ES 文件'
    'com.speedsoftware.rootexplorer' = 'RE 管理器'
    'com.duokan.phone.remotecontroller' = '万能遥控'
    'com.kookong.app' = '悟空遥控'
    'com.oplus.consumerIRApp' = '红外遥控'
    'com.xiaomi.mitv.phone.tvassistant' = '小米电视助手'
    'com.v2ray.ang' = 'v2rayNG'
    'com.github.kr328.clash' = 'Clash'
    'me.shizuku.privileged.api' = 'Shizuku'
    'org.lsposed.manager' = 'LSPosed'
    'com.absinthe.libchecker' = 'LibCheck'
    'rikka.appops' = 'App Ops'
    'com.netease.gl' = '网易云游戏'
    'com.jd.app.reader' = '京东读书'
}

# 包名 -> 桌面显示名缓存（来自 launcher.db 图标行 title）；取不到时回退包名末段
$script:AppNameMap = @{}
function Get-AppDisplayName {
    param([string]$Pkg)
    if (-not $Pkg) { return '' }
    if ($script:AppNameTable.ContainsKey($Pkg) -and $script:AppNameTable[$Pkg]) { return [string]$script:AppNameTable[$Pkg] }
    if ($script:AppNameMap.ContainsKey($Pkg) -and $script:AppNameMap[$Pkg]) { return [string]$script:AppNameMap[$Pkg] }
    return ($Pkg -split '\.')[-1]
}

# 包名 -> 一句中文用途说明（知名应用离线兜底；系统包由下方规则归类，未收录的第三方留空）
$script:AppDescTable = @{
    # 社交 / 通讯
    'com.tencent.mm' = '即时通讯（微信）'
    'com.tencent.mobileqq' = '即时通讯（QQ）'
    'com.alibaba.android.rimet' = '企业办公沟通（钉钉）'
    'org.telegram.messenger' = '即时通讯（Telegram）'
    'org.thunderdog.challegram' = 'Telegram 第三方客户端'
    'com.weico.international' = '微博国际版'
    'com.baidu.tieba' = '贴吧社区'
    'com.huanchengfly.tieba.post' = '贴吧第三方客户端'
    'com.douban.frodo' = '豆瓣社区/书影音'
    'com.max.xiaoheihe' = '小黑盒游戏社区'
    # 视频 / 短视频 / 音乐
    'tv.danmaku.bili' = '弹幕视频（哔哩哔哩）'
    'tv.danmaku.bilibilihd' = '哔哩哔哩 HD'
    'com.ss.android.ugc.aweme' = '短视频（抖音）'
    'com.ss.android.article.video' = '短视频（西瓜视频）'
    'com.youku.phone' = '长视频（优酷）'
    'com.netflix.mediaclient' = '流媒体（Netflix）'
    'com.netease.cloudmusic' = '音乐（网易云音乐）'
    'cn.kuwo.player' = '音乐（酷我）'
    'com.heytap.music' = '音乐（欢太）'
    'com.salt.music' = '音乐（汽水）'
    # 购物 / 生活 / 出行
    'com.taobao.taobao' = '网购（淘宝）'
    'com.tmall.wireless' = '网购（天猫）'
    'com.taobao.idlefish' = '二手交易（闲鱼）'
    'com.jingdong.app.mall' = '网购（京东）'
    'com.xunmeng.pinduoduo' = '网购（拼多多）'
    'com.sankuai.meituan' = '外卖/生活服务（美团）'
    'com.smzdm.client.android' = '消费比价（什么值得买）'
    'com.autonavi.minimap' = '导航地图（高德）'
    'com.tongcheng.android' = '出行预订（同程）'
    'com.anjuke.android.app' = '房产（安居客）'
    'com.cubic.autohome' = '汽车资讯（汽车之家）'
    'com.yiche.autoeasy' = '汽车资讯（易车）'
    # 金融 / 支付
    'com.eg.android.AlipayGphone' = '支付（支付宝）'
    'com.unionpay' = '支付（云闪付）'
    'com.unionpay.tsmservice' = '云闪付安全组件'
    'com.icbc' = '手机银行（工商银行）'
    'com.ccb.longjiLife' = '生活金融（建行生活）'
    'com.chinamworld.bocmbci' = '手机银行（中国银行）'
    'com.mybank.android.phone' = '手机银行（网商银行）'
    'com.yitong.mbank.psbc' = '手机银行（邮储银行）'
    'com.ecitic.bank.mobile' = '手机银行（中信银行）'
    'com.gf.client' = '手机银行（广发银行）'
    'cn.gov.pbc.dcep' = '数字人民币'
    'com.sgcc.wsgw.cn' = '电费缴费（网上国网）'
    # 阅读 / 学习 / AI
    'com.heytap.reader' = '电子书（欢太读书）'
    'org.legado.app.release' = '开源阅读（Legado）'
    'com.hiroshi.cimoc' = '漫画（Cimoc）'
    'com.cimoc.haleydu' = '漫画（Cimoc 分支）'
    'com.duolingo' = '外语学习（多邻国）'
    'com.maimemo.momolist.android' = '背单词（墨墨）'
    'com.liulishuo.engzo' = '英语口语（流利说）'
    'com.deepseek.chat' = 'AI 对话（DeepSeek）'
    'com.moonshot.kimichat' = 'AI 对话（Kimi）'
    'com.aliyun.tongyi' = 'AI 助手（通义）'
    'com.tencent.hunyuan.app.chat' = 'AI 对话（腾讯元宝）'
    'ai.x.grok' = 'AI 对话（Grok）'
    'com.google.android.apps.bard' = 'AI 对话（Gemini）'
    'com.zhipuai.qingyan' = 'AI 对话（智谱清言）'
    'com.iflytek.spark' = 'AI 助手（讯飞星火）'
    'cn.com.chsi.chsiapp' = '学历查询（学信网）'
    # 办公 / 工具 / 浏览器 / 下载
    'cn.wps.moffice_eng' = '办公（WPS）'
    'com.android.chrome' = '浏览器（Chrome）'
    'com.microsoft.emmx' = '浏览器（Edge）'
    'com.tencent.mtt' = '浏览器（QQ 浏览器）'
    'com.quark.browser' = '浏览器（夸克）'
    'mark.via' = '轻量浏览器（Via）'
    'com.baidu.netdisk' = '网盘（百度网盘）'
    'com.xunlei.downloadprovider' = '下载工具（迅雷）'
    'org.localsend.localsend_app' = '局域网互传（LocalSend）'
    'com.coolapk.market' = '应用市场（酷安）'
    'com.taptap' = '游戏社区/市场（TapTap）'
    'com.apkpure.aegon' = '应用市场（APKPure）'
    'com.valvesoftware.android.steam.community' = '游戏平台（Steam）'
    # 玩机 / 框架 / 加速 / 备份
    'bin.mt.plus' = '文件/修改包管理（MT 管理器）'
    'me.shizuku.privileged.api' = '免 Root 权限服务（Shizuku）'
    'org.lsposed.manager' = 'Xposed 框架（LSPosed）'
    'me.weishu.kernelsu' = 'Root 管理（KernelSU）'
    'com.v2ray.ang' = '代理（v2rayNG）'
    'com.github.kr328.clash' = '代理（Clash）'
    'in.zhaoj.shadowsocksrr' = '代理（ShadowSocksR）'
    'com.keramidas.TitaniumBackup' = '应用备份（钛备份）'
    'org.swiftapps.swiftbackup' = '应用备份（Swift Backup）'
    'me.piebridge.brevent' = '应用自启管控（黑域）'
    # 系统 / 厂商工具
    'com.coloros.alarmclock' = '系统闹钟'
    'com.coloros.calculator' = '系统计算器'
    'com.coloros.calendar' = '系统日历'
    'com.coloros.compass2' = '系统指南针'
    'com.coloros.filemanager' = '文件管理'
    'com.coloros.note' = '系统便签'
    'com.coloros.ocrscanner' = '扫一扫/文字识别'
    'com.coloros.shortcuts' = '快捷方式'
    'com.coloros.soundrecorder' = '系统录音机'
    'com.coloros.translate' = '系统翻译'
    'com.coloros.weather2' = '系统天气'
    'com.miui.calculator' = '小米计算器'
    'com.miui.system' = '小米系统组件'
    'com.duokan.phone.remotecontroller' = '万能遥控'
    'com.kookong.app' = '悟空遥控'
    'com.oplus.consumerIRApp' = '红外遥控'
    'com.xiaomi.mitv.phone.tvassistant' = '小米电视助手'
    'com.heytap.themestore' = '主题商店'
    'com.huawei.health' = '华为健康'
    'com.mi.earphone' = '小米耳机'
    'com.midea.ai.appliances' = '美的家电'
    'com.xiaomi.smarthome' = '米家智能家居'
    'com.xiaomi.router' = '小米路由器'
    'com.xiaomi.youpin' = '小米有品'
    'com.haier.uhome.uplus' = '海尔智家'
    'com.tplink.cardv' = 'TP-Link 路由管理'
    'com.iflytek.inputmethod' = '讯飞输入法'
    'com.oplus.keyboard' = '系统输入法'
    'com.wibo.bigbang.ocr' = '大爆炸文字识别'
    'com.ruler.csw' = '尺子工具'
    'com.moji.mjweather' = '墨迹天气'
    'com.xiachufang' = '美食菜谱（下厨房）'
    'com.ctfile' = '文件互传（奶牛快传）'
    'com.mfcloudcalculate.networkdisk' = '网盘'
    'com.estrongs.android.pop' = '文件管理（ES）'
    'com.speedsoftware.rootexplorer' = '文件管理（RE）'
    # 安全 / 检测 / 玩机工具
    'com.absinthe.libchecker' = '应用信息查看（LibCheck）'
    'com.aefyr.sai' = 'Split APK 安装器（SAI）'
    'com.coderstory.toolkit' = '开发者工具集'
    'com.omarea.vtools' = '性能工具箱（Scene）'
    'com.sevtinge.hyperceiler' = '系统增强（HyperCeiler）'
    'dev.lackluster.mihelper' = 'MIUI 助手'
    'com.daxiaamu.oplusmutools' = '一加工具箱'
    'com.yifeplayte.maxfreeform' = '自由窗口增强'
    'com.keramidas.TitaniumBackupAddon' = '钛备份插件'
    'rikka.appops' = '应用权限管理（App Ops）'
    'com.tencent.android.tiancity.mobilesecurity' = '手机管家（腾讯）'
    'com.idanodan.clean.master' = '清理大师'
    'com.finalwire.aida64' = '硬件检测（AIDA64）'
    'com.nasoft.socmark' = '验机工具'
    'com.liming.batteryinfo' = '电池信息'
    'com.digibites.accubattery' = '电池校准（AccuBattery）'
    'com.gombosdev.ampere' = '电流检测（Ampere）'
    'com.hengha.soundmeter' = '噪音计'
    'io.github.a13e300.ksuwebui' = 'KernelSU 网页管理'
    'li.songe.gkd' = '自动点击（GKD）'
    'com.tsng.applistdetector' = '应用列表检测'
    # 代理 / 加速 / 备份
    'be.mygod.vpnhotspot' = 'VPN 热点共享'
    'com.ehawk.proxy.freevpn' = '代理工具'
    'com.fast.free.unblock.secure.vpn' = '代理工具'
    'com.waves.tempovpn' = '代理工具'
    'com.wrongchao.v2vpn' = '代理工具'
    'me.xhss.tomvpn' = '代理工具'
    'com.v2cross.vpn.helper' = '代理助手'
    'org.getlantern.lantern' = '代理（Lantern）'
    'com.nn.accelerator.box' = '网络加速器'
    'com.tm.jiasuqi.gameboost' = '游戏加速'
    # 游戏 / 模拟器
    'com.ea.game.pvzfree_row' = '游戏（植物大战僵尸）'
    'com.rovio.baba' = '游戏（愤怒的小鸟）'
    'com.rovio.angrybirdsfriends' = '游戏（愤怒的小鸟朋友版）'
    'com.robtopx.geometryjumplite' = '游戏（几何冲刺）'
    'com.robtopx.geometrydashsubzero' = '游戏（几何冲刺：零度）'
    'com.noodlecake.altosadventure' = '游戏（阿尔托的冒险）'
    'com.zeptolab.ctr.ads' = '游戏（割绳子）'
    'com.zeptolab.ctr2.f2p.google' = '游戏（割绳子2）'
    'com.zynga.livepoker' = '游戏（德州扑克）'
    'com.epicgames.portal' = '游戏平台（Epic）'
    'com.netease.gl' = '云游戏（网易）'
    'com.netease.uu' = '游戏加速（UU）'
    'org.yuzu.yuzu_emu.ea' = 'Switch 模拟器（Yuzu）'
    'com.vmos.pro' = '安卓虚拟机（VMOS）'
    'com.sigma_rt.tcg' = '云手机/投屏（TC Games）'
    'com.excean.gspace' = '谷歌空间（GSpace）'
    # 视频 / 音乐 / 阅读
    'com.google.android.youtube' = '视频（YouTube）'
    'com.netease.vopen' = '公开课（网易）'
    'com.ss.android.auto' = '汽车资讯（懂车帝）'
    'com.lizongying.mytv1' = '影视（myTV）'
    'com.tcl.tclplus' = '影视（TCL）'
    'cn.cntv' = '央视影音'
    'com.baidu.youavideo' = '短视频（好看视频）'
    'com.mxtech.videoplayer.ad' = '播放器（MX Player）'
    'com.listendown.music.plus' = '音乐下载工具'
    'cn.toside.music.mobile' = '音乐（汁汁）'
    'com.shafa.xmusic' = '音乐（沙发）'
    'com.imcys.bilibilias' = 'B站助手'
    'me.iacn.biliroaming' = 'B站漫游插件'
    'com.JMComic3.app' = '漫画（JMComic）'
    # 学习 / 背单词 / AI
    'cn.timevalue.english.recite' = '背单词'
    'com.ihuman.recite' = '背单词（知米）'
    'com.xdf.recite' = '背单词（新东方）'
    'com.fenbi.android.zenglish' = '英语学习（粉笔）'
    'com.liulishuo.vira' = '英语口语（流利说）'
    'cn.com.langeasy.LangEasyLexis' = '背单词（乐词）'
    'com.shanbay.listen' = '英语听力（扇贝）'
    'com.shanbay.sentence' = '背单词（扇贝）'
    'com.shanbay.news' = '英语阅读（扇贝）'
    'com.shanbay.kaoyan' = '考研（扇贝）'
    'com.exam8.zikao' = '自考题库'
    'com.xiongmaozikao.XiongmaoProject' = '自考题库'
    'com.zmzx.college.search' = '考研搜索'
    'com.aitutor.hippo' = 'AI 家教'
    # 生活 / 出行 / 政务金融
    'com.taobao.etao' = '导购返利（一淘）'
    'com.jd.jxj' = '网购（京喜）'
    'com.fanli.android.apps' = '返利导购'
    'com.chinamworld.main' = '手机银行（中国银行）'
    'com.tmri.app.main' = '交管服务（12123）'
    'com.sinovatech.unicom.ui' = '中国联通'
    'cn.com.changan.cvim' = '长安汽车'
    'com.jdd.motorfans' = '摩托骑行社区（摩托邦）'
    'com.hzmodi.motocircle' = '摩托骑行社区'
    'com.lerist.fakelocation' = '虚拟定位'
    'zorro.xlocation' = '虚拟定位'
    'cn.geektang.privacyspace' = '隐私空间'
    'gallery.hidepictures.photovault.lockgallery' = '私密相册'
}

# 关键系统包（critical / 勿冻）：冻结可能导致通话/桌面/通讯/安全/框架异常，禁止勾选
$script:CriticalPkgMatch = 'systemui|launcher|\.home$|callservice|incallui|dialer|telecom|telephony|carrierdefault|mms|messaging|sms|blockednumber|providers.contacts|contactspicker|bluetooth|inputmethod|keyboard|keychain|credential|account|unlock|fingerprint|faceunlock|keyguard|security|cardigitalkey|framework|overlay|packageinstaller|certinstaller|externalstorage|location.fused|location.provider|providers.settings|devicepolicy|appops|permission|providers\.|core|systemui|telephony|sim|esim'

# 谨慎档（caution）：系统次要/可替换组件，冻了可能丢功能，需人工判断
$script:CautionPkgMatch = 'wallpaper|themestore|theme|font|calendar|clock|alarm|note|calculator|compass|weather|translate|gallery|camera|audio|music|video|sound|recorder|backup|cloud|browser|email|bookmark|provision|setupwizard|widget|tips|feedback|gamecenter|game|search|assistant|voice|share|health|wallet|transport|navigation|store|market|scan|record|demo|heytap|oppo|coloros|oplus'

# 冻结风险三档：critical=勿冻(禁止勾选) / caution=谨慎(系统次要组件) / safe=可安全冻
function Get-AppTier {
    param([string]$Pkg, [bool]$IsSystem)
    if ($Pkg -match $script:CriticalPkgMatch) { return 'critical' }
    if (-not $IsSystem) { return 'safe' }
    return 'caution'
}

# 取一句中文用途说明：知名应用查说明表；系统包按包名关键词归类；第三方未收录返回空
function Get-AppDesc {
    param([string]$Pkg, [bool]$IsSystem)
    if ($script:AppDescTable.ContainsKey($Pkg)) { return [string]$script:AppDescTable[$Pkg] }
    if (-not $IsSystem) { return '' }
    $rules = @(
        @('systemui|launcher|themestore|wallpaper|font', '系统界面/桌面组件'),
        @('callservice|incallui|dialer|telephony|carrierdefault', '通话/电话组件'),
        @('mms|messaging|sms|blockednumber', '短信/骚扰拦截'),
        @('providers.contacts|contactspicker', '联系人存储'),
        @('bluetooth', '蓝牙服务'),
        @('wifi|network|connectivity|radio|cne|proxyhandler', '网络/连接服务'),
        @('location|uimremote|gps', '定位服务'),
        @('account|keychain|credential|unlock|fingerprint|face|security|lock|cardigitalkey', '账号/锁屏/安全'),
        @('camera|gallery|media|audio|video|music|sound|recorder|picture|pscanvas', '多媒体组件'),
        @('calendar|bookmark|email|clock|alarm|note|calculator|compass|weather|translate|ocr', '系统工具'),
        @('backup|sharedstorage|cloud|nas', '备份/云服务'),
        @('overlay|framework|provider|service|tts|accessibility|print|shell|provider', '系统框架/服务')
    )
    $desc = '系统组件'
    foreach ($r in $rules) { if ($Pkg -match $r[0]) { $desc = $r[1]; break } }
    if ($Pkg -match $script:CriticalPkgMatch) { $desc = '【勿冻结】' + $desc }
    return $desc
}

# 取手机端安装包路径（base + splits）
function Get-ApkRemotePaths {
    param([string]$Pkg)
    $lines = Invoke-Root "pm path $Pkg"
    $paths = @($lines | Where-Object { $_ -match 'package:(/[^ ]+\.apk)' } | ForEach-Object { $Matches[1] })
    return $paths
}

# =====================================================================
# 备份模块
# =====================================================================
function Write-BackupMetaJson {
    param([string]$DestDir, [string]$Pkg, $Meta, [int64]$Stamp, [string[]]$Perms)
    $jsonPath = Join-Path $DestDir ("!BackupInfo!" + $Pkg + ".json")
    # 钛备份式多版本：同包保留最近 3 份备份记录（不同时间戳的 tar 文件并存）
    $list = @()
    if (Test-Path -LiteralPath $jsonPath) {
        try {
            $old = [IO.File]::ReadAllText($jsonPath, [Text.UTF8Encoding]::new($false)) | ConvertFrom-Json
            if ($old.backupList) { $list = @($old.backupList) }
        } catch { $list = @() }
    }
    $list = @($list | Where-Object { $null -ne $_ -and [string]$_.backupTime -ne [string]$Stamp })
    $list = @([pscustomobject]@{
        backupTime  = $Stamp
        name        = $Meta.Name
        versionCode = $Meta.VC
        versionName = $Meta.VN
        perms       = @($Perms)
    }) + $list
    $list = @($list | Select-Object -First 3)
    $json = [pscustomobject]@{
        backupList = $list
        pkg        = $Pkg
    } | ConvertTo-Json -Compress -Depth 5
    [IO.File]::WriteAllText($jsonPath, $json, [Text.UTF8Encoding]::new($false))
}

# 备份单个包的 APK（base + splits）到 <stamp>-apk.tar.zst
function Backup-Apk {
    param([string]$Pkg, [string]$DestDir, [int64]$Stamp, [string]$WorkDir)
    $remote = Get-ApkRemotePaths $Pkg
    if ($remote.Count -eq 0) { return '跳过:取不到安装包路径' }

    $tmp = Join-Path $WorkDir ('apk_' + ($Pkg -replace '[^\w.]', '_'))
    if (Test-Path $tmp) { Remove-Item $tmp -Recurse -Force }
    New-Item -ItemType Directory -Force $tmp | Out-Null

    foreach ($apk in $remote) {
        $name = Split-Path $apk -Leaf
        [void](& $script:Adb pull $apk (Join-Path $tmp $name) 2>&1)
    }
    $apkZst = Join-Path $DestDir ("$Stamp-apk.tar.zst")
    & tar -c --zstd -f $apkZst -C $tmp .
    if ($LASTEXITCODE -ne 0) { throw 'apk.tar.zst 打包失败' }
    Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
    return ("已备份 {0} 个安装包" -f $remote.Count)
}

# 备份单个数据目录：手机端普通 tar -> pull 到电脑 -> Python 流式重压成 tar.zst（顶层为 <pkg>/，与旧格式一致；不在 Windows 上解包）
# -ExcludeCache: 打包时排除 cache/、code_cache/、*.clog（手机端 tar 与电脑端重压都排除一次）
# 返回: 跳过原因 / 已打包说明；无数据目录返回 $null 表示该 kind 无内容
function Backup-DataKind {
    param([string]$Pkg, [string]$Kind, [string]$DestDir, [int64]$Stamp, [string]$WorkDir, [switch]$ExcludeCache)
    $parent = $script:TargetMap[$Kind]
    $remoteDir = "$parent/$Pkg"
    $exists = Invoke-Root "[ -e `"$remoteDir`" ] && echo yes || echo no"
    if ($exists -notmatch 'yes') { return $null }

    # 目录内是否有文件（空目录不备份）
    $cnt = Invoke-Root "find `"$remoteDir`" -type f 2>/dev/null | head -1"
    if ([string]::IsNullOrWhiteSpace(($cnt | Out-String).Trim())) { return $null }

    $safe = $Pkg -replace '[^\w.]', '_'
    $remoteTar = "/data/local/tmp/bk_$safe`_$Kind.tar"
    $workTar = Join-Path $WorkDir "$safe`_$Kind.tar"
    $exRemote = ''
    if ($ExcludeCache) {
        # 手机端 toybox tar 的成员名形如 <pkg>/cache/...，排除模式必须带包名前缀，且用目录本身才能整棵剪掉（少拉一截缓存，省时省盘）
        $exRemote = "--exclude '$Pkg/cache' --exclude '$Pkg/code_cache' --exclude '*.clog'"
    }
    Invoke-Root "rm -f $remoteTar; tar -cf $remoteTar $exRemote -C `"$parent`" `"$Pkg`" 2>/dev/null; chmod 666 $remoteTar" | Out-Null
    [void](& $script:Adb pull $remoteTar $workTar 2>&1)
    Invoke-Root "rm -f $remoteTar" | Out-Null

    # 不在 Windows 上解包再打包：手机里的中文/异常文件名（如应用自己存下的乱码目录）经 bsdtar 代码页转换会报
    # "Invalid empty pathname" 失败或变成乱码。改为用 Python 直接对 tar 流换壳压成 zst，文件名/属主/权限原样保留。
    $zst = Join-Path $DestDir ("$Stamp-$Kind.tar.zst")
    $pyFile = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\lib\repack_tar.py'))
    $argsList = @($pyFile, 'tozst', $workTar, $zst, '--pkg', $Pkg)
    if ($ExcludeCache) { $argsList += '--exclude-cache' }
    $rpOut = (& $script:Python @argsList 2>&1 | Out-String).Trim()
    $rpCode = $LASTEXITCODE
    Remove-Item $workTar -Force -ErrorAction SilentlyContinue
    if ($rpCode -ne 0 -or -not (Test-Path -LiteralPath $zst)) {
        Remove-Item $zst -Force -ErrorAction SilentlyContinue
        throw "$Kind 转存 tar.zst 失败: $rpOut"
    }

    $mb = [math]::Round((Get-Item $zst).Length / 1MB, 1)
    $flag = if ($ExcludeCache) { '（已排除缓存）' } else { '' }
    return "已打包 $Kind ($mb MB)$flag"
}

# 主备份流程：$Packages 为包名数组（GUI 勾选后传入）；$DestDir 为备份落点目录
# -SkipData: 只备份安装包，不备份私有数据（微信这类大应用省空间）
# -ExcludeCache: 备份数据时排除 cache/、code_cache/、*.clog
function Start-Backup {
    param(
        [string]$DestDir,
        [string[]]$Packages,
        [switch]$IncludeSystem,
        [int64]$Stamp = 0,
        [switch]$SkipData,
        [switch]$ExcludeCache,
        [scriptblock]$OnProgress
    )
    if (-not (Test-DeviceOnline)) { throw '设备未连接，先接好 USB 调试' }
    if (-not (Test-Root) -and -not $SkipData) { throw '未获取 Root，无法备份私有数据（可勾选「只备份 APK」跳过数据）' }
    New-Item -ItemType Directory -Force $DestDir | Out-Null

    if ($Stamp -eq 0) { $Stamp = [DateTimeOffset]::Now.ToUnixTimeMilliseconds() }
    $workDir = Join-Path $env:TEMP 'pa_backup'
    if (Test-Path $workDir) { Remove-Item $workDir -Recurse -Force }
    New-Item -ItemType Directory -Force $workDir | Out-Null

    if (-not $Packages -or $Packages.Count -eq 0) {
        $Packages = @(Get-ThirdPartyPackages -IncludeSystem:$IncludeSystem)
    }
    $mode = @()
    if ($SkipData) { $mode += '仅安装包' } else { $mode += '安装包+私有数据' }
    if ($ExcludeCache -and -not $SkipData) { $mode += '排除缓存' }
    Write-Log ("备份模式: {0}" -f ($mode -join ' / ')) 'head'
    $total = $Packages.Count
    $i = 0
    if ($OnProgress) { & $OnProgress 2 }
    foreach ($pkg in $Packages) {
        $i++
        if ($OnProgress) { & $OnProgress ([int](100 * ($i - 1) / [Math]::Max($total, 1))) }
        if (-not (Ensure-DeviceOnline)) { Write-Log "[$i/$total] $pkg 设备离线，跳过" 'err'; continue }
        $meta = Get-PackageMeta $pkg
        Write-Log ("[{0}/{1}] {2}  {3}" -f $i, $total, $meta.Name, $pkg) 'head'
        try {
            Write-Log ("  APK: " + (Backup-Apk $pkg $DestDir $Stamp $workDir))
            if (-not $SkipData) {
                # 先在手机上停掉应用再打包：运行中打包会把 sqlite / SharedPreferences 拷成半状态，恢复后一开就闪退
                [void](Invoke-Root "am force-stop $pkg")
                foreach ($k in 'data','user','user_de') {
                    $r = Backup-DataKind $pkg $k $DestDir $Stamp $workDir -ExcludeCache:$ExcludeCache
                    if ($null -ne $r) { Write-Log "  $k : $r" }
                }
            }
            Write-BackupMetaJson $DestDir $pkg $meta $Stamp -Perms $meta.Perms
            Write-Log "  元信息已写入" 'ok'
        } catch {
            Write-Log "  备份失败: $($_.Exception.Message)" 'err'
        }
    }
    Remove-Item $workDir -Recurse -Force -ErrorAction SilentlyContinue
    if ($OnProgress) { & $OnProgress 100 }
    Write-Log "备份完成，目录: $DestDir" 'ok'
}

# =====================================================================
# 恢复模块（移植自已验证的 restore.ps1）
# =====================================================================
# 备份时间戳（unix 毫秒/秒字符串）-> 本地可读日期
function Format-BackupStamp {
    param([string]$Stamp)
    $n = 0L
    if (-not [int64]::TryParse([string]$Stamp, [ref]$n) -or $n -le 0) { return '-' }
    if ($n -lt 100000000000) { $n = $n * 1000 }   # 秒级兼容
    try { return ([DateTimeOffset]::FromUnixTimeMilliseconds($n).ToLocalTime()).ToString('yyyy-MM-dd HH:mm') }
    catch { return '-' }
}

function Get-BackupManifest {
    param([string]$Dir, [switch]$LatestOnly)
    if (-not (Test-Path -LiteralPath $Dir)) { throw "备份目录不存在: $Dir" }
    $rows = New-Object System.Collections.ArrayList
    Get-ChildItem -LiteralPath $Dir -Filter '!BackupInfo!*.json' | ForEach-Object {
        $raw = [IO.File]::ReadAllText($_.FullName, [Text.UTF8Encoding]::new($false))
        $j = $raw | ConvertFrom-Json
        $entries = @($j.backupList) | Where-Object { $null -ne $_ }
        # 备份文件里条目顺序不保证，一律按时间戳倒序（最新在前）
        $entries = @($entries | Sort-Object -Property @{ Expression = { $v = 0L; [void][int64]::TryParse([string]$_.backupTime, [ref]$v); $v }; Descending = $true })
        if ($LatestOnly) { $entries = @($entries | Select-Object -First 1) }
        foreach ($b in $entries) {
            if ($null -eq $b) { continue }
            $stamp = [string]$b.backupTime
            $f = { param($kind) $p = Join-Path $Dir "$stamp-$kind.tar.zst"; if (Test-Path $p) { (Get-Item $p).FullName } else { $null } }
            $apk = & $f 'apk'; $data = & $f 'data'; $user = & $f 'user'; $userde = & $f 'user_de'
            $size = { param($p) if ($p) { [math]::Round((Get-Item $p).Length/1MB,1) } else { 0 } }
            [void]$rows.Add([pscustomobject]@{
                Pkg        = $j.pkg
                Name       = $b.name
                Version    = $b.versionName
                VC         = $b.versionCode
                Stamp      = $stamp
                BackupDate = Format-BackupStamp $stamp
                ApkFile    = $apk
                DataFile   = $data
                UserFile   = $user
                UserDeFile = $userde
                ApkMB      = & $size $apk
                DataMB     = & $size $data
                UserMB     = & $size $user
                UserDeMB   = & $size $userde
                IsSystem   = ($j.pkg -match $script:SystemPrefix)
                Perms      = @($b.perms | Where-Object { $_ })
            })
        }
    }
    return $rows
}

# 恢复对比清单：把备份清单与本机已装情况逐项比对，给出建议（类似钛备份的恢复页）
# Verdict: 未安装 / 备份更新 / 同版本 / 现装更新 / 已装(版本未知) / 备份缺APK
function Get-RestorePlan {
    param([string]$Dir, [switch]$IncludeSystem)
    if (-not (Test-Path -LiteralPath $Dir)) { throw "备份目录不存在: $Dir" }
    $rows = @(Get-BackupManifest $Dir)
    if (-not $IncludeSystem) {
        $rows = @($rows | Where-Object { -not ($_.Pkg -match $script:SystemPrefix) })
    }
    if ($rows.Count -eq 0) { return @() }

    $installed = Get-InstalledPackageSet
    $instPkgs = @($rows | Where-Object { $installed.Contains($_.Pkg) } | ForEach-Object { $_.Pkg })
    $bulk = @{}
    if ($instPkgs.Count -gt 0) {
        try { $bulk = Get-PackageMetaBulk $instPkgs } catch { $bulk = @{} }
    }

    $out = New-Object System.Collections.ArrayList
    foreach ($r in $rows) {
        $inst = $installed.Contains($r.Pkg)
        $curVC = $null; $curVN = ''
        if ($inst -and $bulk.ContainsKey($r.Pkg)) { $curVC = $bulk[$r.Pkg].VC; $curVN = $bulk[$r.Pkg].VN }
        $bkVC = 0; [void][int]::TryParse([string]$r.VC, [ref]$bkVC)

        if (-not $r.ApkFile)              { $verdict = '备份缺APK';    $suggest = $false }
        elseif (-not $inst)               { $verdict = '未安装';       $suggest = $true }
        elseif ($null -eq $curVC)         { $verdict = '已装/版本未知'; $suggest = $false }
        elseif ($curVC -gt $bkVC)         { $verdict = '现装更新';     $suggest = $false }
        elseif ($curVC -eq $bkVC)         { $verdict = '同版本';       $suggest = $false }
        else                              { $verdict = '备份更新';     $suggest = $true }

        $dataMB = [double]$r.DataMB + [double]$r.UserMB + [double]$r.UserDeMB
        # 名称：批量标签 > 备份时记录名 > 名称表 > 包名末段（避免全被显示成末段）
        $tail = ($r.Pkg -split '\.')[-1]
        $disp = ''
        if ($inst -and $bulk.ContainsKey($r.Pkg) -and $bulk[$r.Pkg].Name) { $disp = [string]$bulk[$r.Pkg].Name }
        if (-not $disp -or $disp -eq $tail) {
            if ($r.Name -and [string]$r.Name -ne $tail) { $disp = [string]$r.Name }
        }
        if (-not $disp -or $disp -eq $tail) { $disp = Get-AppDisplayName $r.Pkg }
        if (-not $disp) { $disp = $tail }

        [void]$out.Add([pscustomobject]@{
            Pkg        = $r.Pkg
            Name       = $disp
            Desc       = (Get-AppDesc $r.Pkg ([bool]$r.IsSystem))
            Version    = $r.Version
            VC         = $bkVC
            BackupDate = $r.BackupDate
            Installed  = $inst
            CurVC      = $curVC
            CurVN      = $curVN
            Verdict    = $verdict
            Suggest    = $suggest
            ApkMB      = [double]$r.ApkMB
            DataMB     = [math]::Round($dataMB, 1)
            IsSystem   = $r.IsSystem
            Row        = $r
        })
    }
    # 排序：同一应用的多份备份相邻且最新在前；应用之间按最新备份时间倒序
    $ordered = $out | Group-Object Pkg | ForEach-Object {
        $s = @($_.Group | Sort-Object -Property @{ Expression = { [int64]$_.Row.Stamp }; Descending = $true })
        [pscustomobject]@{ Max = [int64]$s[0].Row.Stamp; Items = $s }
    } | Sort-Object -Property Max -Descending | ForEach-Object { $_.Items }
    return @($ordered)
}

# 读取备份目录清单并写入日志（纯本地，不连手机）；供恢复页「读取备份列表」按钮调用
function Write-BackupReport {
    param([string]$Dir)
    if (-not (Test-Path -LiteralPath $Dir)) { Write-Log "备份目录不存在: $Dir" 'err'; return }
    $rows = @(Get-BackupManifest $Dir)
    if ($rows.Count -eq 0) { Write-Log '该目录没有找到备份元信息（!BackupInfo!*.json）' 'warn'; return }

    $apkMB = 0.0; $dataMB = 0.0
    foreach ($r in $rows) {
        $apkMB += [double]$r.ApkMB
        $dataMB += [double]$r.DataMB + [double]$r.UserMB + [double]$r.UserDeMB
    }
    Write-Log ("备份清单：{0} 个应用，安装包 {1} MB，私有数据 {2} MB" -f $rows.Count, [math]::Round($apkMB,1), [math]::Round($dataMB,1)) 'head'

    $i = 0
    foreach ($r in $rows) {
        $i++
        $disp = Get-AppDisplayName $r.Pkg
        if (-not $disp -or $disp -eq ($r.Pkg -split '\.')[-1]) { $disp = $r.Name }
        $ver = if ($r.Version) { [string]$r.Version } else { '-' }
        $sys = if ($r.IsSystem) { ' [系统]' } else { '' }
        $dataParts = @()
        if ([double]$r.DataMB -gt 0)  { $dataParts += "data $($r.DataMB)MB" }
        if ([double]$r.UserMB -gt 0)  { $dataParts += "user $($r.UserMB)MB" }
        if ([double]$r.UserDeMB -gt 0){ $dataParts += "user_de $($r.UserDeMB)MB" }
        $dataStr = if ($dataParts.Count) { $dataParts -join ' / ' } else { '无数据' }
        $missing = @()
        if (-not $r.ApkFile) { $missing += '缺APK' }
        if (-not $r.DataFile -and -not $r.UserFile -and -not $r.UserDeFile) { $missing += '缺数据' }
        $line = "[{0}/{1}] {2}（{3}） 版本 {4}  备份于 {5}  安装包 {6}MB  {7}{8}" -f $i, $rows.Count, $disp, $r.Pkg, $ver, $r.BackupDate, $r.ApkMB, $dataStr, $sys
        if ($missing.Count) { Write-Log ($line + '  [' + ($missing -join ', ') + ']') 'warn' } else { Write-Log $line }
    }
}

function Expand-BackupArchive {
    param([string]$Archive, [string]$Dest)
    if (Test-Path $Dest) { Remove-Item $Dest -Recurse -Force }
    New-Item -ItemType Directory -Force $Dest | Out-Null
    $exclude = @('--exclude=*__MACOSX*', '--exclude=*/._*', '--exclude=._*')
    try { $err = & tar -xf $Archive -C $Dest $exclude 2>&1 } catch { $err = "$($_.Exception.Message)" }
    return ($err | Out-String)
}

function Remove-TempDir {
    param([string]$Dir)
    if (-not (Test-Path -LiteralPath $Dir)) { return }
    try { Remove-Item -LiteralPath ('\\?\' + $Dir) -Recurse -Force -ErrorAction Stop }
    catch { Remove-Item -LiteralPath $Dir -Recurse -Force -ErrorAction SilentlyContinue }
}

# 丢弃末尾带点号的目录/文件（Linux 合法、Windows 无法枚举/推送，多为 SDK 缓存）
function Remove-TrailingDotEntries {
    param([string]$Root)
    $long = '\\?\' + $Root
    $stack = New-Object System.Collections.Stack
    $stack.Push($long)
    while ($stack.Count -gt 0) {
        $cur = $stack.Pop()
        $items = @(Get-ChildItem -LiteralPath $cur -Force -ErrorAction SilentlyContinue)
        foreach ($it in $items) {
            if ($it.Name.EndsWith('.')) {
                Remove-Item -LiteralPath $it.FullName -Recurse -Force -ErrorAction SilentlyContinue
            } elseif ($it.PSIsContainer) {
                $stack.Push($it.FullName)
            }
        }
    }
}

function Get-PkgUid {
    param([string]$Pkg)
    $out = Invoke-Root "stat -c %u /data/data/$Pkg"
    if ($out -match '(\d+)') { return $Matches[1] }
    return $null
}

function Disable-OplusGuard {
    Write-Log '关闭 ColorOS 安装校验/安全管家（root）...' 'warn'
    foreach ($p in $script:GuardPkgs) { [void](Invoke-Root "pm disable-user $p") }
}

function Enable-OplusGuard {
    Write-Log '重新启用 ColorOS 安全管家/校验器...' 'warn'
    foreach ($p in $script:GuardPkgs) { [void](Invoke-Root "pm enable $p") }
}

function Install-ApkRow {
    param($Row, [string]$WorkDir)
    if (-not $Row.ApkFile) { return '跳过:无APK' }
    $tmp = Join-Path $WorkDir ($Row.Pkg -replace '[^\w.]', '_')
    Expand-BackupArchive $Row.ApkFile $tmp | Out-Null
    $apks = @(Get-ChildItem $tmp -Filter *.apk -File)
    if (-not $apks) { return '跳过:无apk条目' }

    $remoteDir = '/data/local/tmp/restore_apk'
    Invoke-Root "rm -rf $remoteDir; mkdir -p $remoteDir; chmod 777 $remoteDir" | Out-Null
    foreach ($a in $apks) { [void](& $script:Adb push $a.FullName "$remoteDir/" 2>&1) }
    $remoteApks = ($apks | ForEach-Object { "$remoteDir/$($_.Name)" }) -join ' '

    $flags = '-r -t -d -i com.android.vending --bypass-low-target-sdk-block'
    if ($apks.Count -eq 1) {
        $r = Invoke-Root "pm install $flags $remoteApks"
    } else {
        # 本机 ROM 无 install-multiple，split 包走 install-create/write/commit 会话
        $create = Invoke-Root "pm install-create $flags"
        if ($create -match '\[(\d+)\]') { $sid = $Matches[1] } else { return "会话创建失败: $($create -join ' ')" }
        foreach ($a in $apks) {
            [void](Invoke-Root "pm install-write $sid $($a.Name) $remoteDir/$($a.Name)")
        }
        $r = Invoke-Root "pm install-commit $sid"
    }
    Invoke-Root "rm -rf $remoteDir" | Out-Null
    return ($r -join ' ')
}

# 按备份记录补回运行时权限：重装/只恢复数据后系统会把权限回落成默认拒绝，缺权限的 App 启动即崩。
# 一次 shell 调用批量 grant，失败的（非 runtime 权限、未声明权限）静默忽略。
function Grant-RowPerms {
    param($Row)
    $perms = @($Row.Perms | Where-Object { $_ })
    if ($perms.Count -eq 0) { return 0 }
    $script = ($perms | ForEach-Object { "pm grant --user 0 $($Row.Pkg) $_ >/dev/null 2>&1 && echo G" }) -join '; '
    $out = Invoke-Root $script
    return (@($out | Where-Object { $_ -match '^G$' }).Count)
}

function Restore-DataKind {
    param($Row, [string]$Kind, [string]$WorkDir)
    $file = $Row."${Kind}File"
    if (-not $file) { return '跳过:无备份' }
    if (-not (Test-Path -LiteralPath $file)) { return '跳过:备份文件不存在' }
    $parent = $script:TargetMap[$Kind]
    $target = "$parent/$($Row.Pkg)"

    # 电脑上不解包（中文/异常文件名会被 Windows 代码页转坏甚至解压失败）：
    # zst -> tar.gz 用 Python 换壳（文件名/属主/权限原样），推到手机后由手机端 tar 解包（原生 UTF-8）。
    $pkg = [string]$Row.Pkg
    $safe = $pkg -replace '[^\w.]', '_'
    $tgz = Join-Path $WorkDir ("$safe`_$Kind.tar.gz")
    Remove-Item -LiteralPath $tgz -Force -ErrorAction SilentlyContinue
    $pyFile = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\lib\repack_tar.py'))
    $rpOut = (& $script:Python $pyFile togz $file $tgz 2>&1 | Out-String).Trim()
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $tgz)) { throw "解包失败: $rpOut" }

    $remoteDir = '/data/local/tmp/restore'
    $remoteTgz = "$remoteDir/$safe`_$Kind.tar.gz"
    $remoteEx = "$remoteDir/ex_$safe`_$Kind"
    Invoke-Root "mkdir -p $remoteDir; chmod 777 $remoteDir; rm -rf `"$remoteEx`" `"$remoteTgz`"" | Out-Null
    [void](& $script:Adb push $tgz $remoteTgz 2>&1)
    Remove-Item -LiteralPath $tgz -Force -ErrorAction SilentlyContinue

    $uid = Get-PkgUid $pkg
    if (-not $uid) { return '跳过:取不到uid（应用未安装）' }

    # 回写要点（否则恢复后一开就闪退）：
    #   1) 目录原有 SELinux 上下文要原样还原 —— restorecon 会把每应用的 category 抹掉，应用随即被拒访问自己的数据；
    #   2) 属主指向当前 uid，顶层目录 700；
    #   3) 外部存储目录归 media_rw，不要改成应用 uid。
    if ($Kind -eq 'data') {
        $owner = 'media_rw:media_rw'
    } else {
        $owner = "${uid}:${uid}"
    }
    $sh = "export PATH=/system/bin:/system/xbin:/vendor/bin`n" +
          "am force-stop $pkg`n" +
          "rm -rf `"$remoteEx`"; mkdir -p `"$remoteEx`"`n" +
          "if ! tar -xzf `"$remoteTgz`" -C `"$remoteEx`" 2>/dev/null; then echo UNTAR_FAIL; rm -rf `"$remoteEx`" `"$remoteTgz`"; exit 0; fi`n" +
          "if [ ! -d `"$remoteEx/$pkg`" ]; then echo NO_PKG_DIR; rm -rf `"$remoteEx`" `"$remoteTgz`"; exit 0; fi`n" +
          "if [ -z `"`$(find `"$remoteEx/$pkg`" -type f 2>/dev/null | head -1)`" ]; then echo EMPTY; rm -rf `"$remoteEx`" `"$remoteTgz`"; exit 0; fi`n" +
          "CTX=`"`$(ls -Zd `"$target`" 2>/dev/null | awk '{print `$1}')`"`n" +
          "[ -d `"$target`" ] && mv `"$target`" `"${target}_old`"`n" +
          "mkdir -p `"$target`"`n" +
          "cp -a `"$remoteEx/$pkg/.`" `"$target`"/`n" +
          "chown -R $owner `"$target`" 2>/dev/null || chown -R 1023:1023 `"$target`" 2>/dev/null`n" +
          "chmod 700 `"$target`" 2>/dev/null`n" +
          "if [ -n `"`$CTX`" ]; then chcon -R `"`$CTX`" `"$target`" 2>/dev/null || restorecon -RF `"$target`" 2>/dev/null; " +
          "else restorecon -RF `"$target`" 2>/dev/null; fi`n" +
          "rm -rf `"${target}_old`" `"$remoteEx`" `"$remoteTgz`"`n" +
          "am force-stop $pkg`n" +
          "echo RESTORED"
    $shPath = Join-Path $WorkDir 'rst.sh'
    Set-Content -LiteralPath $shPath -Value $sh -Encoding ASCII
    [void](& $script:Adb push $shPath /data/local/tmp/rst.sh 2>&1)
    $r = Invoke-Root 'sh /data/local/tmp/rst.sh'
    Invoke-Root "rm -rf `"$remoteEx`" `"$remoteTgz`" /data/local/tmp/rst.sh" | Out-Null
    $txt = ($r -join ' ').Trim()
    if ($txt -match 'UNTAR_FAIL') { return '失败:手机端解压 tar.gz 失败' }
    if ($txt -match 'NO_PKG_DIR') { return '失败:压缩包内无应用目录' }
    if ($txt -match 'EMPTY') { return '跳过:空备份(无数据文件)' }
    if ($txt -notmatch 'RESTORED') { return "失败:$txt" }
    return '已恢复'
}

# 主恢复流程
# $Packages 可限定目标：元素可为 "包名"（取该包最新备份）或 "包名@时间戳"（精确到某一版本，钛备份式回滚旧版）
function Start-Restore {
    param(
        [string]$BackupDir,
        [string[]]$Packages,
        [switch]$IncludeSystem,
        [switch]$RestoreData,
        [switch]$SkipApk,
        [scriptblock]$OnProgress
    )
    if (-not (Test-DeviceOnline)) { throw '设备未连接，先接好 USB 调试' }
    $manifest = @(Get-BackupManifest $BackupDir)

    $targets = @()
    if ($Packages -and $Packages.Count -gt 0) {
        foreach ($sel in $Packages) {
            if (-not $sel) { continue }
            $wantPkg = [string]$sel; $wantStamp = ''
            if ($sel -match '^(.+)@([0-9]+)$') { $wantPkg = $Matches[1]; $wantStamp = $Matches[2] }
            $cand = @($manifest | Where-Object { $_.Pkg -eq $wantPkg })
            if ($wantStamp) { $cand = @($cand | Where-Object { [string]$_.Stamp -eq $wantStamp }) }
            if ($cand.Count -gt 0) {
                $cand = @($cand | Sort-Object -Property @{ Expression = { [int64]$_.Stamp }; Descending = $true })
                $targets += $cand[0]
            }
        }
    } else {
        # 未指定则全量：同一应用只恢复最新一份备份
        $seen = New-Object System.Collections.Generic.HashSet[string]
        foreach ($row in $manifest) { if ($seen.Add([string]$row.Pkg)) { $targets += $row } }
    }
    if (-not $IncludeSystem) {
        $targets = @($targets | Where-Object { -not ($_.IsSystem -eq $true -or $_.IsSystem -eq 'True' -or ($_.Pkg -match $script:SystemPrefix)) })
    }
    if ($RestoreData -and -not (Test-Root)) { throw '未获取 Root，无法恢复私有数据' }
    if ($targets.Count -eq 0) { Write-Log '没有匹配到可恢复的备份项。' 'warn'; return }

    $workDir = Join-Path $env:TEMP 'pa_restore'
    if (Test-Path $workDir) { Remove-Item $workDir -Recurse -Force }
    New-Item -ItemType Directory -Force $workDir | Out-Null

    $installed = Get-InstalledPackageSet
    $total = $targets.Count
    $modeTxt = if ($SkipApk) { '只恢复数据（保留现装 APK）' } elseif ($RestoreData) { 'APK + 数据' } else { '只恢复 APK（不带数据）' }
    Write-Log ("目标应用: {0} 个 · 方式: {1}" -f $total, $modeTxt) 'head'
    Disable-OplusGuard

    $i = 0
    if ($OnProgress) { & $OnProgress 2 }
    foreach ($row in $targets) {
        $i++
        if ($OnProgress) { & $OnProgress ([int](100 * ($i - 1) / [Math]::Max($total, 1))) }
        if (-not (Ensure-DeviceOnline)) { Write-Log "[$i/$total] $($row.Pkg) 设备离线，跳过" 'err'; continue }
        Write-Log ("[{0}/{1}] {2}  {3}" -f $i, $total, $row.Name, $row.Pkg) 'head'

        $already = $installed.Contains($row.Pkg)
        $curVC = if ($already) { Get-InstalledVersionCode $row.Pkg } else { $null }
        $backupVC = 0; [void][int]::TryParse([string]$row.VC, [ref]$backupVC)

        # 安装结果决定能不能回写数据：装不上就写数据只会得到一个开不起来的空壳
        $instOk = $already
        if (-not $SkipApk) {
            if (-not $already) {
                try { $r = Install-ApkRow $row $workDir; Write-Log ("  APK: " + $r); $instOk = ($r -match 'Success') }
                catch { Write-Log "  APK 失败: $($_.Exception.Message)" 'err'; $instOk = $false }
                Start-Sleep -Seconds 1
            } elseif ($null -ne $curVC -and $curVC -ge $backupVC) {
                Write-Log "  APK: 现装版本 $curVC >= 备份 $backupVC，跳过安装" 'warn'
                $instOk = $true
            } else {
                Write-Log "  APK: 备份版本 $backupVC 高于现装 $curVC，覆盖安装"
                try { $r = Install-ApkRow $row $workDir; Write-Log ("  APK: " + $r); $instOk = ($r -match 'Success') }
                catch { Write-Log "  APK 失败: $($_.Exception.Message)" 'err'; $instOk = $false }
                Start-Sleep -Seconds 1
            }
        } else {
            # 只恢复数据：必须已安装，否则取不到 uid，写进去也是孤儿目录
            if (-not $already) {
                Write-Log '  跳过: 只恢复数据要求应用已安装（当前未安装）' 'warn'
                continue
            }
            $instOk = $true
        }

        # 权限：装过 APK 或只恢复数据都要补，缺权限的 App 会启动即崩
        try {
            $gotPerm = Grant-RowPerms $row
            if ($gotPerm -gt 0) { Write-Log "  权限: 已补回 $gotPerm 项" }
        } catch { Write-Log "  权限: 补回失败 $($_.Exception.Message)" 'warn' }

        if ($RestoreData) {
            if (-not $instOk) {
                Write-Log '  数据: 跳过（APK 没装上，先修好安装/校验拦截再恢复数据）' 'warn'
            } else {
                foreach ($k in 'data','user','user_de') {
                    try { Write-Log "  $k : $(Restore-DataKind $row $k $workDir)" }
                    catch { Write-Log "  $k 失败: $($_.Exception.Message)" 'err' }
                }
            }
        }
        $pkgTmp = Join-Path $workDir ($row.Pkg -replace '[^\w.]', '_')
        Remove-TempDir $pkgTmp
    }

    Enable-OplusGuard
    Remove-Item $workDir -Recurse -Force -ErrorAction SilentlyContinue
    if ($OnProgress) { & $OnProgress 100 }
    Write-Log '恢复完成。' 'ok'
}

# =====================================================================
# 桌面整理模块：分类引擎 + 方案生成 + 布局探测
# =====================================================================
# 类别规则（按顺序优先命中）；Match 为包名小写子串
$script:CategoryRules = @(
    @{ Key = 'social'; Label = '社交'; Match = @('tencent.mm','wechat','.qq','tencent.mobileqq','tencent.qt.sns','telegram','challegram','whatsapp','weibo','weico.international','tieba','xingin','discord','signal','line.','kakao','dingtalk','rimet','work.weixin','reddit','oneplus.bbs','oneplus.member') }
    @{ Key = 'video';  Label = '视频'; Match = @('youtube','youku','bilibili','danmaku.bili','bilibilas','ugc.aweme','douyin','kuaishou','kwai','gifmaker','iqiyi','mgtv','qqlive','vimeo','video','netflix','primevideo','hbo','cntv','mytv','tclplus','lizongying','moviepro','biliroaming','tvd1') }
    @{ Key = 'music';  Label = '音乐'; Match = @('cloudmusic','kuwo','toside.music','music','audio','player','song','kuaihou','kugou','qmusic','kwaiching.dj') }
    @{ Key = 'shop';   Label = '购物'; Match = @('taobao','tmall','idlefish','sankuai.meituan','jd.','jingdong','pdd','pinduoduo','alibaba','eleme','meituan','shopping','shop.','buy','taoxu','beijinglife','smzdm','fanli','kaoshibaodian','mall','xiaomi.youpin','kwaiching.tao') }
    @{ Key = 'read';   Label = '阅读学习'; Match = @('reader','novel','book','read','zhihu','literature','mang','comic','cimoc','rss','feed','shanbay','dict','recite','sentence','listen','study','xdf','news','english','vocab','duolingo','liulishuo','maimemo','langeasy','zikao','chsi','college.search','douban','legado','tongyi','deepseek.chat','bard','kimichat','hunyuan','grok','classroom','edu','exam8','aitutor','compiler','vopen','woodenletter','search','sticktoit','abctime') }
    @{ Key = 'travel'; Label = '出行'; Match = @('map','navi','ride','taxi','flight','train','changan','cvim','vehicle','car','12306','didi','amap','baidu.map','yiche','motorfans','tongcheng','beidou','motocircle','smartcity') }
    @{ Key = 'finance';Label = '金融'; Match = @('bank','pay','wallet','fund','stock','finance','insurance','alipay','cmb','icbc','ccb','psbc') }
    @{ Key = 'office'; Label = '办公'; Match = @('wps','office','doc','mail','calendar','note','translate','docs','sheet','slides','moffice','kingsoft','qtranslator','gtext','translator','contacts','contact') }
    @{ Key = 'photo';  Label = '摄影'; Match = @('camera','gallery','photo','edit','snapseed','gcam','agc','image','picture','picfolder','lightroom','kdraw') }
    @{ Key = 'net';    Label = '网络加速'; Match = @('vpn','v2ray','shadow','proxy','clash','trojan','sing-box','surfboard','rocket','accelerator','.uu','netease.uu','box.vpn','lantern','network.xf','vnet.tech','flix','topwave','androil','hook.ads') }
    @{ Key = 'game';   Label = '游戏'; Match = @('game','minecraft','puzzle','rpg','taptap','steam','playgames','netease.gl','7723','noodlecake','paninbros','zeptolab','altosa','crazyword','emu','yuzu','glng','ctr2','klotski','geometrydash','geometryjump','angrybirds','rovio','zynga','gogogo','balatro','gofree','gj2x','heimalou','paixu','guangdiu','lltskb','cellular_z','abouu') }
    @{ Key = 'mkt';    Label = '应用市场'; Match = @('coolapk','apkpure','liteapks','stores','market','vending','themestore','googleinstaller','packageinstall','privacyspace','gspace','launcher','nova','appstore') }
    @{ Key = 'file';   Label = '文件下载'; Match = @('filemanager','estrongs','rootexplorer','speedsoftware','netdisk','ctfile','pan','networkdisk','downloader','xunlei','utorrent','download','localsend','mfiles','cloudcalculate') }
    @{ Key = 'home';   Label = '家电遥控'; Match = @('uhome','smarthome','mitv','tvassistant','kookong','remotecontroller','duokan','consumerir','cctvviewer') }
    @{ Key = 'device'; Label = '设备检测'; Match = @('accubattery','aida64','ampere','batteryinfo','socmark','nativetest','devcheck','soundmeter','speedometer','perfmon','ludashi','ainas','probe') }
    @{ Key = 'util';   Label = '日常工具'; Match = @('calculator','calc','weather','mjweather','ocr','asr','screenshot','ruler','fakelocation','xlocation','rotation','clean','sms.forwarder','voicer','inputmethod','browser','mtt','emmx','via','chrome','wifilocating','wifimanager','router','health','earphone','brickmode','setting','shortcuts','alarmclock','compass','soundrecorder','aipaper','tips','perception','bigbang','xiachufang','idormy','fobwifi','mms','rotate','roaming') }
    @{ Key = 'core';   Label = '玩机调试'; Match = @('toolbox','libchecker','mt.plus','vtools','brevent','lsposed','anywhere','cleaner','cpu','root','superuser','kernel','adjust','customiuizer','where','dcdimming','forwarder','guise','hidebllist','installer','gnirehtet','captive','xposed','tcg','vmos','vmbox','omutools','mutools','luckytool','hyperceiler','mihelper','hyperstar','konabess','applistdetector','appops','shizuku','hook','sai','system','shell','sposed','locker','freezeit','freeform','panel','superlist','titaniumbackup','swiftbackup','toolkit','shortcutcreator','brickmode','mahoshojo','backuprestore','digitalwellbeing','familyguard','mobilesecurity','thermal_test','zlib','wan.tools','ksuwebui','sideloader') }
)

# 文件夹在桌面上的固定排列优先级（越靠前越先放）；高频/消费/社交类在前，工具/玩机/其他在后
$script:CategoryOrder = @(
    'social', 'video', 'shop', 'music', 'travel', 'read', 'finance', 'office', 'photo',
    'net', 'game', 'mkt', 'file', 'home', 'device', 'util', 'core', 'other'
)
# Key -> 显示名（兜底，避免依赖规则对象）
$script:CategoryLabelMap = @{
    social='社交'; video='视频'; shop='购物'; music='音乐'; travel='出行'; read='阅读学习'
    finance='金融'; office='办公'; photo='摄影'; net='网络加速'; game='游戏'; mkt='应用市场'
    file='文件下载'; home='家电遥控'; device='设备检测'; util='日常工具'; core='玩机调试'; other='其他'
}

function Get-PackageCategory {
    param([string]$Pkg)
    $low = $Pkg.ToLower()
    foreach ($rule in $script:CategoryRules) {
        foreach ($m in $rule.Match) {
            if ($low.Contains($m)) { return $rule }
        }
    }
    return @{ Key = 'other'; Label = '其他'; Match = @() }
}

# ---------------------------------------------------------------------
# 多维度排序：内置流行度档位（离线近似“下载量 / 用户量”）+ 本机使用频次
# ---------------------------------------------------------------------
# 极高频国民级应用（包名小写子串命中即给最高档位）；离线无法联网取市场数据，
# 此表为启发式近似，可按个人习惯增删。
$script:PopularTop = @(
    # 社交 / 通讯
    'tencent.mm','tencent.mobileqq','work.weixin','rimet','dingtalk',
    'telegram','tieba','weibo','weico.international',
    # 视频 / 短视频
    'ugc.aweme','douyin','kuaishou','smile.gifmaker','article.video',
    'danmaku.bili','bilibili','youku','iqiyi','mgtv','qqlive',
    # 音乐
    'cloudmusic','qmusic','kugou','kuwo','salt.music','toside.music',
    # 购物 / 外卖 / 支付
    'taobao','tmall','idlefish','jd.','jingdong','pdd','pinduoduo',
    'meituan','eleme','xingin','alipay','unionpay','xiaomi.youpin','smzdm',
    # 出行
    'amap','autonavi','baidu.map','didi','12306','tongcheng',
    # 阅读 / 常用工具
    'weread','netdisk','baidu.search','wps','kingsoft','legado',
    # AI 助手
    'tongyi','kimichat','deepseek.chat','hunyuan','grok','bard',
    # 兼容别名
    'wechat'
)

# 类别默认流行档位：内容/消费/社交类偏高，工具/玩机/市场类偏低
$script:PopularByCat = @{
    social = 2; video = 2; music = 2; shop = 2; travel = 2; read = 2; photo = 2
    office = 1; util = 1; file = 1; home = 1; device = 1
    net = 0; mkt = 0; core = 0; other = 0
}

function Get-PopularityTier {
    param([string]$Pkg, [string]$CatKey)
    $low = if ($Pkg) { $Pkg.ToLower() } else { '' }
    foreach ($m in $script:PopularTop) { if ($low.Contains($m)) { return 3 } }
    if ($CatKey -and $script:PopularByCat.ContainsKey($CatKey)) { return [int]$script:PopularByCat[$CatKey] }
    return 1
}

# 读取本机使用频次（UsageStats）；root 不可用或无数据时返回空哈希表，调用方回退流行度排序
# ColorOS 的用量统计放在 CE 用户目录 /data/system_ce/<userId>/usagestats，旧版/部分 ROM 在 /data/system/usagestats
function Get-UsageHeat {
    $heat = @{}
    if (-not (Test-Root)) { return $heat }

    # 候选用量目录（按优先级）；探测哪一个目录里确实有文件
    $bases = @('/data/system_ce/0/usagestats', '/data/system_de/0/usagestats', '/data/system/usagestats')
    $base = $null
    foreach ($b in $bases) {
        $chk = Invoke-Root "[ -d `"$b`" ] && echo yes || echo no"
        if ($chk -match 'yes') {
            $cnt = Invoke-Root "find `"$b`" -type f 2>/dev/null | head -5 | wc -l"
            if ($cnt.Trim() -match '^[1-9]') { $base = $b; break }
        }
    }
    if (-not $base) { return $heat }

    $tmp = Join-Path $env:TEMP 'pa_usagestats'
    New-Item -ItemType Directory -Force $tmp | Out-Null
    try {
        # 优先取 SQLite 库；没有再打包整个用量目录（含 daily/weekly 等文件）
        $dbLines = Invoke-Root "find `"$base`" -name '*.db' 2>/dev/null | head -10"
        $dbs = @($dbLines -split "`r?`n" | Where-Object { $_ -match '\.db' })
        if ($dbs.Count -gt 0) {
            foreach ($d in $dbs) {
                $name = Split-Path $d.Trim() -Leaf
                if (-not $name) { continue }
                Invoke-Root "cp `"$($d.Trim())`" /data/local/tmp/us.db; chmod 666 /data/local/tmp/us.db" | Out-Null
                [void](& $script:Adb pull /data/local/tmp/us.db (Join-Path $tmp $name) 2>&1)
            }
        } else {
            Invoke-Root "tar czf /data/local/tmp/us.tgz -C `"$base`" . 2>/dev/null; chmod 666 /data/local/tmp/us.tgz" | Out-Null
            $tgz = Join-Path $tmp 'us.tgz'
            [void](& $script:Adb pull /data/local/tmp/us.tgz $tgz 2>&1)
            if (Test-Path -LiteralPath $tgz) {
                tar -xzf $tgz -C $tmp 2>$null
            }
        }
        # 兜底：文本用量清单 package-usage.list（含最近使用时间戳）
        $puList = '/data/system/package-usage.list'
        $puChk = Invoke-Root "[ -e `"$puList`" ] && echo yes || echo no"
        if ($puChk -match 'yes') {
            Invoke-Root "cp `"$puList`" /data/local/tmp/pa_usage.list; chmod 666 /data/local/tmp/pa_usage.list" | Out-Null
            [void](& $script:Adb pull /data/local/tmp/pa_usage.list (Join-Path $tmp 'package-usage.list') 2>&1)
        }
        Invoke-Root "rm -f /data/local/tmp/us.db /data/local/tmp/us.tgz /data/local/tmp/pa_usage.list" | Out-Null

        $py = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\lib\usage_stats.py'))
        $json = & $script:Python $py $tmp 2>&1 | Out-String
        $o = $json.IndexOf('{'); $c = $json.LastIndexOf('}')
        if ($o -ge 0 -and $c -gt $o) {
            $parsed = $json.Substring($o, $c - $o + 1) | ConvertFrom-Json
            foreach ($prop in $parsed.PSObject.Properties) {
                $heat[$prop.Name] = [pscustomobject]@{
                    Launches = [int]$prop.Value.launches
                    LastUsed = [int64]$prop.Value.lastUsed
                    TotalTime = [int64]$prop.Value.totalTime
                }
            }
        }
    } catch {
        Write-Log ("使用统计读取失败（已回退流行度排序）: " + $_.Exception.Message) 'warn'
    } finally {
        Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
    return $heat
}

# 综合评分：0.6 本机使用频次（对数归一 + 最近使用）+ 0.4 流行度档位；分数越高越靠前
function Get-PackageScore {
    param([string]$Pkg, [string]$CatKey, $Heat)
    $tier = Get-PopularityTier -Pkg $Pkg -CatKey $CatKey
    $pop = $tier / 3.0
    if ($null -ne $Heat -and $Heat.ContainsKey($Pkg)) {
        $h = $Heat[$Pkg]
        $u = [Math]::Min(1.0, [Math]::Log10(1 + [double]$h.Launches) / 3.0)
        # 最近使用（7 天内用过额外加分已含在 launches 维度；这里保留 lastUsed 供日志参考）
        return [math]::Round(0.6 * $u + 0.4 * $pop, 4)
    }
    return [math]::Round($pop, 4)
}

# 已学习布局（软件默认归属）：命中学习记录的应用按学习到的文件夹摆放；
# 没学习到的应用仍走下面的内置分类规则。
function Get-LearnedPlanPath {
    return [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\learned_plan.json'))
}

function Get-LearnedPlan {
    $path = Get-LearnedPlanPath
    $empty = [pscustomobject]@{ updatedAt = 0; folders = @(); root = @(); dock = @() }
    if (-not (Test-Path -LiteralPath $path)) { return $empty }
    try { return (Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json) }
    catch { return $empty }
}

# 从位置快照蓝图写入已学习归属（覆盖更新；可在软件里反复学习刷新默认）
function Save-LearnedPlanFromSnapshot {
    param([string]$SnapshotFile)
    $snap = Get-Content -LiteralPath $SnapshotFile -Raw -Encoding UTF8 | ConvertFrom-Json
    $plan = [pscustomobject]@{
        updatedAt = [DateTimeOffset]::Now.ToUnixTimeMilliseconds()
        folders   = @($snap.folders | ForEach-Object { [pscustomobject]@{ name = $_.title; members = @($_.members | ForEach-Object { $_.pkg }) } })
        root      = @($snap.root | ForEach-Object { $_.pkg })
        dock      = @($snap.dock | ForEach-Object { $_.pkg })
    }
    $path = Get-LearnedPlanPath
    [IO.File]::WriteAllText($path, ($plan | ConvertTo-Json -Depth 5), [Text.UTF8Encoding]::new($false))
    return $path
}

# 生成桌面分组方案：返回有序字典 类别Label -> 已排序包名数组
# 优先采用已学习归属：学习到的应用按学习到的文件夹与顺序摆放；未学习到的走内置分类规则。
# 规则文件夹内按 综合分(使用频次0.6 + 流行度0.4) 降序；学习文件夹内保持学习顺序。
function Build-LauncherPlan {
    param([string[]]$Packages, [switch]$IncludeSystem)
    if (-not $Packages -or $Packages.Count -eq 0) {
        $Packages = @(Get-ThirdPartyPackages -IncludeSystem:$IncludeSystem)
    }

    # 已学习归属：包名 -> 文件夹名；文件夹名 -> 有序成员列表
    $learned = Get-LearnedPlan
    $pkgFolder = @{}
    $folderMembers = [ordered]@{}
    foreach ($f in $learned.folders) {
        if (-not $f.name) { continue }
        $folderMembers[$f.name] = New-Object System.Collections.Generic.List[string]
        foreach ($m in $f.members) {
            if ($m) { $pkgFolder[$m] = $f.name; $folderMembers[$f.name].Add($m) }
        }
    }

    # 未命中学习记录的包，走内置规则分类桶
    $byKey = @{}
    $pkgCat = @{}
    foreach ($pkg in $Packages) {
        if (-not $pkg) { continue }
        if ($pkgFolder.ContainsKey($pkg)) { continue }
        $cat = Get-PackageCategory $pkg
        if (-not $byKey.ContainsKey($cat.Key)) { $byKey[$cat.Key] = New-Object System.Collections.Generic.List[string] }
        $byKey[$cat.Key].Add($pkg)
        $pkgCat[$pkg] = $cat.Key
    }

    # 规则桶内按综合分降序稳定排序
    $heat = Get-UsageHeat
    $script:LastHeat = $heat
    foreach ($key in @($byKey.Keys)) {
        $list = $byKey[$key]
        if ($list.Count -le 1) { continue }
        $ranked = for ($i = 0; $i -lt $list.Count; $i++) {
            $pkg = $list[$i]
            $tier = Get-PopularityTier -Pkg $pkg -CatKey $key
            $pop = $tier / 3.0
            $launches = 0; $lastUsed = [int64]0
            if ($null -ne $heat -and $heat.ContainsKey($pkg)) {
                $launches = [int]$heat[$pkg].Launches
                $lastUsed = [int64]$heat[$pkg].LastUsed
            }
            $u = [Math]::Min(1.0, [Math]::Log10(1 + [double]$launches) / 3.0)
            $score = [math]::Round(0.6 * $u + 0.4 * $pop, 4)
            [pscustomobject]@{ Pkg = $pkg; Score = $score; LastUsed = $lastUsed; Idx = $i }
        }
        $sorted = $ranked | Sort-Object `
            @{ Expression = 'Score'; Descending = $true }, `
            @{ Expression = 'LastUsed'; Descending = $true }, `
            @{ Expression = 'Idx'; Ascending = $true }
        $list.Clear()
        foreach ($r in $sorted) { $list.Add($r.Pkg) }
    }

    # 输出：学习文件夹在前（保持学习顺序），规则分类文件夹在后（按固定优先级）。
    # 规则桶若与学习文件夹同名，追加到学习文件夹末尾（不覆盖学习归属与顺序）。
    $plan = [ordered]@{}
    foreach ($name in $folderMembers.Keys) {
        if ($folderMembers[$name].Count -gt 0) { $plan[$name] = $folderMembers[$name] }
    }
    foreach ($k in $script:CategoryOrder) {
        if ($byKey.ContainsKey($k)) {
            $label = if ($script:CategoryLabelMap.ContainsKey($k)) { $script:CategoryLabelMap[$k] } else { $k }
            if ($plan.Contains($label)) {
                foreach ($p in $byKey[$k]) { if ($p -notin $plan[$label]) { $plan[$label].Add($p) } }
            } else { $plan[$label] = $byKey[$k] }
        }
    }
    foreach ($k in ($byKey.Keys | Sort-Object)) {
        if ($script:CategoryOrder -notcontains $k) {
            $label = if ($script:CategoryLabelMap.ContainsKey($k)) { $script:CategoryLabelMap[$k] } else { $k }
            if ($plan.Contains($label)) {
                foreach ($p in $byKey[$k]) { if ($p -notin $plan[$label]) { $plan[$label].Add($p) } }
            } else { $plan[$label] = $byKey[$k] }
        }
    }
    return $plan
}

# OHOME/OnePlus 桌面布局库真实路径（com.android.launcher，数据目录在 user_de）
$script:LauncherDbPath = '/data/user_de/0/com.android.launcher/databases/launcher.db'
$script:LauncherPkg = 'com.android.launcher'

function Get-LauncherDbPath { return $script:LauncherDbPath }

# 探测布局库是否存在；返回 [pscustomobject]@{ Writable; Note; LayoutPath }
function Probe-LauncherLayout {
    $ex = Invoke-Root "[ -e `"$($script:LauncherDbPath)`" ] && echo yes || echo no"
    if ($ex -match 'yes') {
        return [pscustomobject]@{
            Writable   = $true
            Note       = '已定位布局库 launcher.db，可读取分组方案；写回前会自动备份原库。'
            LayoutPath = $script:LauncherDbPath
        }
    }
    return [pscustomobject]@{
        Writable = $false
        Note     = '未找到 launcher.db，仅按包名规则生成分组方案。'
        LayoutPath = ''
    }
}

# adb pull 到本地目标文件。adb 对含中文/全角括号/空格的本地路径支持不好（无法创建文件），
# 因此先拉到纯英文 TEMP，再由 PowerShell 复制到最终目标目录。
function Pull-ToLocalFile {
    param([string]$Remote, [string]$Dest)
    $stamp = [DateTimeOffset]::Now.ToUnixTimeMilliseconds()
    $tmp = Join-Path $env:TEMP ("pa_pull_{0}.bin" -f $stamp)
    [void](& $script:Adb pull $Remote $tmp 2>&1)
    if (-not (Test-Path -LiteralPath $tmp)) { return $false }
    Copy-Item -LiteralPath $tmp -Destination $Dest -Force
    Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    return (Test-Path -LiteralPath $Dest)
}

# 把手机端 launcher.db 拉到本地临时副本，返回本地路径
function Pull-LauncherDb {
    $stamp = [DateTimeOffset]::Now.ToUnixTimeMilliseconds()
    $local = Join-Path $env:TEMP ("launcher_{0}.db" -f $stamp)
    Invoke-Root "cp `"$($script:LauncherDbPath)`" /data/local/tmp/launcher.db; chmod 666 /data/local/tmp/launcher.db" | Out-Null
    [void](& $script:Adb pull /data/local/tmp/launcher.db $local 2>&1)
    Invoke-Root "rm -f /data/local/tmp/launcher.db" | Out-Null
    return $local
}

# 调 Python 脚本读取本地布局库，返回解析后的对象
function Read-LauncherLayout {
    param([string]$LocalDb)
    if (-not $LocalDb) { $LocalDb = Pull-LauncherDb }
    $py = Join-Path $PSScriptRoot '..\lib\launcher_db.py'
    $py = [IO.Path]::GetFullPath($py)
    $json = & $script:Python $py read $LocalDb 2>&1 | Out-String
    if (-not $json.Trim()) { throw ("读取 launcher.db 失败（python 输出为空；python=" + $script:Python + "）") }
    return ($json | ConvertFrom-Json)
}

# 按方案整理桌面：读取真实布局 + 生成分类方案；写回前先备份，当前先 dry-run 预览
function Start-OrganizeLauncher {
    param([string[]]$Packages, [switch]$IncludeSystem, [scriptblock]$OnProgress)
    if (-not (Test-DeviceOnline)) { throw '设备未连接，先接好 USB 调试' }
    if ($OnProgress) { & $OnProgress 5 }
    $probe = Probe-LauncherLayout

    # 读取真实桌面布局（若库存在）
    $lay = $null
    if ($probe.Writable) {
        try {
            $localDb = Pull-LauncherDb
            $lay = Read-LauncherLayout $localDb
            Write-Log ("当前桌面: 文件夹 {0} 个，根图标 {1} 个，部件/卡片 {2} 个，Dock {3} 个" -f `
                $lay.folders.Count, `
                @($lay.root | Where-Object { $_.type -eq 0 }).Count, `
                @($lay.root | Where-Object { $_.type -ne 0 }).Count, `
                $lay.dock.Count) 'head'
            foreach ($f in $lay.folders) {
                Write-Log ("  现有文件夹【{0}】 {1} 个应用" -f $f.title, $f.pkgs.Count)
            }
            # 构建 包名 -> 桌面显示名 映射（图标行 title 即应用名）
            $script:AppNameMap = @{}
            foreach ($r in $lay.root) { if ($r.pkg -and $r.title) { $script:AppNameMap[$r.pkg] = $r.title } }
            foreach ($f in $lay.folders) {
                for ($i = 0; $i -lt $f.pkgs.Count; $i++) { if ($f.pkgs[$i] -and $f.titles[$i]) { $script:AppNameMap[$f.pkgs[$i]] = $f.titles[$i] } }
            }
            foreach ($d in $lay.dock) { if ($d.pkg -and $d.title) { $script:AppNameMap[$d.pkg] = $d.title } }
        } catch {
            Write-Log "读取布局库失败: $($_.Exception.Message)" 'warn'
        }
    }

    # 包名分类方案：含已安装应用 + 桌面库内已有图标（系统应用也按规则归类）
    if (-not $Packages -or $Packages.Count -eq 0) {
        $Packages = @(Get-ThirdPartyPackages -IncludeSystem)
    }
    if ($null -ne $lay) {
        $all = New-Object System.Collections.Generic.HashSet[string]
        foreach ($p in $Packages) { if ($p) { [void]$all.Add($p) } }
        foreach ($r in $lay.root) { if ($r.pkg) { [void]$all.Add($r.pkg) } }
        foreach ($f in $lay.folders) { foreach ($p in $f.pkgs) { if ($p) { [void]$all.Add($p) } } }
        $Packages = @($all)
    }
    $plan = Build-LauncherPlan -Packages $Packages

    Write-Log '桌面分组方案（预览；已学习到的应用按保存布局摆放，其余按 使用频次+流行度 综合分降序）：' 'head'
    foreach ($label in $plan.Keys) {
        $list = $plan[$label]
        Write-Log ("  文件夹【{0}】 {1} 个应用" -f $label, $list.Count)
        foreach ($p in $list) {
            $catKey = (Get-PackageCategory $p).Key
            $sc = Get-PackageScore -Pkg $p -CatKey $catKey -Heat $script:LastHeat
            $tier = Get-PopularityTier -Pkg $p -CatKey $catKey
            Write-Log ("      - {0}（{1}） 分:{2} 档:{3}" -f (Get-AppDisplayName $p), $p, $sc, $tier)
        }
    }

    if (-not $probe.Writable) {
        Write-Log $probe.Note 'warn'
        return
    }
    Write-Log ("布局库: " + $probe.LayoutPath) 'ok'

    # 本地 dry-run：按方案生成新库副本，不写入手机
    try {
        $py = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\lib\launcher_db.py'))
        $planFile = Join-Path $env:TEMP 'pa_launcher_plan.json'
        $newDb = Join-Path $env:TEMP 'pa_launcher_new.db'
        if ([string]::IsNullOrWhiteSpace($localDb) -or -not (Test-Path -LiteralPath $localDb)) {
            $localDb = Pull-LauncherDb
        }
        $cats = @()
        foreach ($label in $plan.Keys) {
            if ($plan[$label].Count -gt 0) { $cats += [pscustomobject]@{ name = $label; pkgs = @($plan[$label]) } }
        }
        [IO.File]::WriteAllText($planFile, (@{ categories = $cats } | ConvertTo-Json -Depth 5), [Text.UTF8Encoding]::new($false))
        $srcSize = if (Test-Path -LiteralPath $localDb) { (Get-Item $localDb).Length } else { -1 }
        $planSize = (Get-Item $planFile).Length
        $applyOut = & $script:Python $py apply $localDb $newDb $planFile 2>&1 | Out-String
        $applyCode = $LASTEXITCODE
        $newSize = if (Test-Path -LiteralPath $newDb) { (Get-Item $newDb).Length } else { -1 }
        Write-Log ("诊断: python={0} | 源库={1}B | 方案={2}B | 新库={3}B | applyExit={4} | 类别={5}" -f $script:Python, $srcSize, $planSize, $newSize, $applyCode, $cats.Count) 'info'
        $stat = $null
        try {
            $jsonText = $applyOut
            $o = $jsonText.IndexOf('{'); $c = $jsonText.LastIndexOf('}')
            if ($o -ge 0 -and $c -gt $o) { $jsonText = $jsonText.Substring($o, $c - $o + 1) }
            $parsed = $jsonText | ConvertFrom-Json
            if ($null -ne $parsed -and ($parsed.folders -ne $null -or $parsed.moved -ne $null)) { $stat = $parsed }
        } catch { $stat = $null }
        if ($null -eq $stat) {
            # 回退：从生成的新库现场统计
            if (Test-Path -LiteralPath $newDb) {
                $statOut = & $script:Python $py stats $newDb 2>&1 | Out-String
                try { $stat = $statOut | ConvertFrom-Json } catch { $stat = $null }
            }
        }
        if ($null -eq $stat) {
            $stat = [pscustomobject]@{ folders = 0; moved = 0 }
            Write-Log ("apply 原始输出: " + ($applyOut.Trim())) 'warn'
        }
        $script:LastPlanDb = $newDb
        Write-Log ("本地预览库已生成: {0} 个文件夹，归入 {1} 个应用（未写入手机）" -f $stat.folders, $stat.moved) 'ok'
    } catch {
        Write-Log "本地预览库生成失败: $($_.Exception.Message)" 'warn'
    }
    if ($OnProgress) { & $OnProgress 100 }
}

# 真机写回：备份原库 -> 停桌面 -> 推送新库 -> 修属主/SELinux -> 重启桌面
# 注意：写回前务必保留原库备份；该动作会改动桌面布局，需用户确认后调用。
function Push-LauncherLayout {
    param([string]$NewDb, [scriptblock]$OnProgress)
    if ($OnProgress) { & $OnProgress 5 }
    if (-not (Test-DeviceOnline)) { throw '设备未连接' }
    $remote = $script:LauncherDbPath
    $dbDir = Split-Path $remote -Parent
    # 1. 备份原库（备份目录基于脚本根目录，避免受当前工作目录影响）
    $backupDir = Join-Path $PSScriptRoot '..\桌面布局备份'
    $backupDir = [IO.Path]::GetFullPath($backupDir)
    New-Item -ItemType Directory -Force $backupDir | Out-Null
    $stamp = [DateTimeOffset]::Now.ToUnixTimeMilliseconds()
    $backup = Join-Path $backupDir ("launcher_{0}.db" -f $stamp)
    Invoke-Root "cp `"$remote`" /data/local/tmp/launcher.bak; chmod 666 /data/local/tmp/launcher.bak" | Out-Null
    if (-not (Pull-ToLocalFile '/data/local/tmp/launcher.bak' $backup)) { throw '原布局库备份失败（未拉取到文件）' }
    Write-Log "原布局库已备份: $backup" 'ok'
    if ($OnProgress) { & $OnProgress 25 }

    # 2. 强停桌面：force-stop 后 kill -9，并轮询等待进程彻底退出（残留进程会把旧布局内存回写，导致首次图标分散）
    Invoke-Root "am force-stop $script:LauncherPkg" | Out-Null
    for ($i = 0; $i -lt 10; $i++) {
        Start-Sleep -Milliseconds 200
        $pidOut = Invoke-Root "pidof $script:LauncherPkg"
        $lp = ($pidOut | Out-String).Trim()
        if (-not $lp) { break }
        Invoke-Root "kill -9 $lp" | Out-Null
    }

    if ($OnProgress) { & $OnProgress 45 }
    # 3. 推送新库；先清掉旧库的 WAL/SHM/journal，避免残留事务重放覆盖
    $bak = "$remote.bak$stamp"
    Invoke-Root "cp `"$remote`" `"$bak`"" | Out-Null
    Invoke-Root "rm -f `"$remote`"-wal `"$remote`"-shm `"$remote`"-journal" | Out-Null
    [void](& $script:Adb push $NewDb /data/local/tmp/launcher_new.db 2>&1)
    Invoke-Root "cp /data/local/tmp/launcher_new.db `"$remote`"; rm -f /data/local/tmp/launcher_new.db" | Out-Null

    if ($OnProgress) { & $OnProgress 65 }
    # 4. 属主 + SELinux 标签 + 权限
    $uidOut = Invoke-Root "stat -c %u /data/user_de/0/$script:LauncherPkg"
    $uid = if ($uidOut -match '(\d+)') { $Matches[1] } else { Get-PkgUid $script:LauncherPkg }
    Invoke-Root "chown ${uid}:${uid} `"$remote`"; restorecon `"$remote`"; chmod 660 `"$remote`"" | Out-Null

    # 5. 冷启动桌面，等待加载
    Invoke-Root "am force-stop $script:LauncherPkg" | Out-Null
    Start-Sleep -Milliseconds 300
    Invoke-Root "am start -n $script:LauncherPkg/com.android.launcher.Launcher" | Out-Null
    Start-Sleep -Milliseconds 1500

    if ($OnProgress) { & $OnProgress 85 }
    # 6. 回拉校验文件夹数；少于预期则提示首次可能未刷新（残留进程旧布局回写），可再点一次写回
    $pyScript = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\lib\launcher_db.py'))
    $expFolders = $null
    try {
        $expOut = & $script:Python $pyScript stats $NewDb 2>&1 | Out-String
        if ($expOut -match '\{') { $expFolders = ($expOut.Substring($expOut.IndexOf('{')) | ConvertFrom-Json).folders }
    } catch { $expFolders = $null }
    try {
        $verify = Pull-LauncherDb
        $vOut = & $script:Python $pyScript stats $verify 2>&1 | Out-String
        $actFolders = $null
        if ($vOut -match '\{') { $actFolders = ($vOut.Substring($vOut.IndexOf('{')) | ConvertFrom-Json).folders }
    } catch { $actFolders = $null }
    if ($null -ne $expFolders -and $null -ne $actFolders -and $actFolders -lt $expFolders) {
        Write-Log ("校验: 真机文件夹 {0} 个，少于预期 {1} 个；首次布局可能未刷新，若桌面仍分散请再点一次「确认写回桌面」。" -f $actFolders, $expFolders) 'warn'
    } else {
        Write-Log '桌面已重启，布局写回完成。' 'ok'
    }
    if ($OnProgress) { & $OnProgress 100 }
}

# 布局库备份目录（与 Push-LauncherLayout 同源）
function Get-LauncherBackupDir {
    $dir = Join-Path $PSScriptRoot '..\桌面布局备份'
    return [IO.Path]::GetFullPath($dir)
}

# 主动备份当前真机桌面布局库（只读，不改动桌面）；返回备份文件路径
function Backup-LauncherLayout {
    if (-not (Test-DeviceOnline)) { throw '设备未连接，先接好 USB 调试' }
    $backupDir = Get-LauncherBackupDir
    New-Item -ItemType Directory -Force $backupDir | Out-Null
    $stamp = [DateTimeOffset]::Now.ToUnixTimeMilliseconds()
    $backup = Join-Path $backupDir ("launcher_{0}.db" -f $stamp)
    Invoke-Root "cp `"$script:LauncherDbPath`" /data/local/tmp/launcher.bak; chmod 666 /data/local/tmp/launcher.bak" | Out-Null
    $pullOk = Pull-ToLocalFile '/data/local/tmp/launcher.bak' $backup
    Invoke-Root "rm -f /data/local/tmp/launcher.bak" | Out-Null
    if (-not $pullOk) { throw '桌面布局备份失败（未拉取到文件）' }
    Write-Log ("当前桌面布局已备份: " + $backup) 'ok'
    return $backup
}

# 列出已备份的布局库（launcher_<时间戳>.db），按时间倒序（最新在前）
function Get-LauncherBackupList {
    param([string]$Dir)
    if (-not $Dir) { $Dir = Get-LauncherBackupDir }
    $list = New-Object System.Collections.Generic.List[object]
    if (Test-Path -LiteralPath $Dir) {
        foreach ($f in Get-ChildItem -LiteralPath $Dir -Filter 'launcher_*.db' -File) {
            $stamp = $f.Name -replace '^launcher_(\d+)\.db$', '$1'
            $ts = $null
            if ([long]::TryParse($stamp, [ref]$null)) { $ts = [long]$stamp }
            $list.Add([pscustomobject]@{
                FileName = $f.Name
                FullPath = $f.FullName
                Length   = $f.Length
                TimeMs   = $ts
                TimeText = $f.LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss')
            })
        }
    }
    return @($list | Sort-Object TimeMs -Descending)
}

# 从备份布局库恢复到手机：复用写回姿势，源为指定备份库（默认最新一份）
function Restore-LauncherBackup {
    param([string]$BackupDb)
    if (-not (Test-DeviceOnline)) { throw '设备未连接，先接好 USB 调试' }
    $list = Get-LauncherBackupList
    if (-not $BackupDb) {
        if ($list.Count -eq 0) { throw '没有可恢复的布局备份' }
        $BackupDb = $list[0].FullPath
    }
    if (-not (Test-Path -LiteralPath $BackupDb)) { throw "备份库不存在: $BackupDb" }
    Push-LauncherLayout $BackupDb
}

# =====================================================================
# 桌面位置快照：记录“哪个应用/文件夹在第几屏第几格、先后顺序”的蓝图，
# 与设备解耦；换新手机装好同款应用后，可按蓝图一键摆回原来熟悉的位置。
# 区别于「桌面布局备份」：后者是整库 db 二进制覆盖；快照是跨设备可读的位置蓝图。
# =====================================================================
function Get-LauncherSnapshotDir {
    $dir = Join-Path $PSScriptRoot '..\桌面布局快照'
    return [IO.Path]::GetFullPath($dir)
}

# 学习并记录当前桌面：导出位置/顺序蓝图 JSON，并附一份可读预览 txt
function Backup-LauncherSnapshot {
    if (-not (Test-DeviceOnline)) { throw '设备未连接，先接好 USB 调试' }
    $dir = Get-LauncherSnapshotDir
    New-Item -ItemType Directory -Force $dir | Out-Null
    $stamp = [DateTimeOffset]::Now.ToUnixTimeMilliseconds()
    $localDb = Pull-LauncherDb
    $py = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\lib\launcher_db.py'))
    $json = Join-Path $dir ("snapshot_{0}.json" -f $stamp)
    $out = & $script:Python $py snapshot $localDb $json 2>&1 | Out-String
    if (-not (Test-Path -LiteralPath $json)) { throw ("快照导出失败: " + $out.Trim()) }

    # 可读预览
    try {
        $snap = Get-Content -LiteralPath $json -Raw -Encoding UTF8 | ConvertFrom-Json
        $lines = New-Object System.Collections.Generic.List[string]
        $lines.Add("桌面位置快照  " + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'))
        $lines.Add(("Dock：{0} 个    根图标：{1} 个    文件夹：{2} 个    部件/卡片：{3} 个" -f `
            $snap.dock.Count, $snap.root.Count, $snap.folders.Count, $snap.widgetCount))
        if ($snap.dock) { $lines.Add(""); $lines.Add("【Dock】"); foreach ($d in $snap.dock) { $lines.Add("  " + (Get-AppDisplayName $d.pkg) + "（" + $d.pkg + "）") } }
        if ($snap.root) { $lines.Add(""); $lines.Add("【根桌面】"); $i = 0; foreach ($r in $snap.root) { $i++; $lines.Add(("  {0}. {1}（{2}） 屏{3} 格[{4},{5}]" -f $i, (Get-AppDisplayName $r.pkg), $r.pkg, $r.screen, $r.cellX, $r.cellY)) } }
        foreach ($f in $snap.folders) {
            $lines.Add(""); $lines.Add(("【{0}】 {1} 个应用" -f $f.title, $f.members.Count))
            $i = 0; foreach ($m in $f.members) { $i++; $lines.Add(("  {0}. {1}（{2}）" -f $i, (Get-AppDisplayName $m.pkg), $m.pkg)) }
        }
        $preview = Join-Path $dir ("snapshot_{0}.txt" -f $stamp)
        [IO.File]::WriteAllLines($preview, $lines, [Text.UTF8Encoding]::new($false))
    } catch { Write-Log ("预览生成失败: " + $_.Exception.Message) 'warn' }

    # 注意：学习快照不再自动覆盖默认分组归属；默认分组由界面「替换默认分组」按钮主动写入。

    Write-Log ("桌面位置快照已保存: " + $json) 'ok'
    return $json
}

# 列出已保存的位置蓝图（snapshot_<时间戳>.json），按时间倒序
function Get-LauncherSnapshotList {
    param([string]$Dir)
    if (-not $Dir) { $Dir = Get-LauncherSnapshotDir }
    $list = New-Object System.Collections.Generic.List[object]
    if (Test-Path -LiteralPath $Dir) {
        foreach ($f in Get-ChildItem -LiteralPath $Dir -Filter 'snapshot_*.json' -File) {
            $stamp = $f.Name -replace '^snapshot_(\d+)\.json$', '$1'
            $ts = $null; [void][long]::TryParse($stamp, [ref]$ts)
            $list.Add([pscustomobject]@{
                FileName = $f.Name; FullPath = $f.FullName; Length = $f.Length
                TimeMs = $ts; TimeText = $f.LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss')
            })
        }
    }
    return @($list | Sort-Object TimeMs -Descending)
}

# 按蓝图把当前手机桌面摆回快照位置（换机后连新机、装好同款应用再调用）
function Restore-LauncherSnapshot {
    param([string]$SnapshotFile)
    if (-not (Test-DeviceOnline)) { throw '设备未连接，先接好 USB 调试' }
    if (-not (Test-Path -LiteralPath $SnapshotFile)) { throw "快照文件不存在: $SnapshotFile" }
    $localDb = Pull-LauncherDb
    $py = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\lib\launcher_db.py'))
    $newDb = Join-Path $env:TEMP ("pa_snap_restore_{0}.db" -f [DateTimeOffset]::Now.ToUnixTimeMilliseconds())
    $out = & $script:Python $py restore-layout $localDb $newDb $SnapshotFile 2>&1 | Out-String
    $stat = $null
    try {
        $o = $out.IndexOf('{'); $c = $out.LastIndexOf('}')
        if ($o -ge 0 -and $c -gt $o) { $stat = $out.Substring($o, $c - $o + 1) | ConvertFrom-Json }
    } catch { $stat = $null }
    if ($null -ne $stat -and $stat.missing) {
        $miss = @($stat.missing)
        Write-Log ("快照中 {0} 个应用本机未安装，已跳过（装好后可再还原一次）: {1}" -f $miss.Count, ($miss -join ', ')) 'warn'
    }
    Push-LauncherLayout $newDb
}

# =====================================================================
# 系统应用冻结（停用）/ 解冻：按安装时间排序，root 下 pm disable-user / pm enable
# =====================================================================

# 枚举全部已安装应用：系统应用（含已停用）+ 第三方应用，去重并标记类型。
# 返回 包名/名称/安装时间/状态/IsSystem；安装时间取自 dumpsys firstInstallTime
function Get-SystemAppList {
    $disabled = @{}
    foreach ($l in (& $script:Adb shell 'pm list packages -d' 2>&1)) {
        $p = ($l -replace 'package:', '').Trim(); if ($p) { $disabled[$p] = $true }
    }
    $systemSet = @{}
    $seen = @{}
    $all = New-Object System.Collections.Generic.List[string]
    foreach ($l in (& $script:Adb shell 'pm list packages -s -u' 2>&1)) {
        $p = ($l -replace 'package:', '').Trim()
        if ($p -and -not $seen.ContainsKey($p)) { $seen[$p] = $true; $systemSet[$p] = $true; $all.Add($p) }
    }
    foreach ($l in (& $script:Adb shell 'pm list packages -3' 2>&1)) {
        $p = ($l -replace 'package:', '').Trim()
        if ($p -and -not $seen.ContainsKey($p)) { $seen[$p] = $true; $all.Add($p) }
    }

    # 一次拉全量 dumpsys package，本地按段解析安装时间/显示名，替代逐包 su 往返（806 次 -> 1 次）
    $info = @{}
    $dumps = Invoke-Root "dumpsys package"
    if ($dumps) {
        $blocks = [regex]::Split($dumps, "(?m)^\s*Package \[")
        foreach ($b in $blocks) {
            if ($b -match '^([^\]]+)\]') {
                $pk = $Matches[1]
                $t = ''; $lb = ''
                if ($b -match 'firstInstallTime=([0-9\-: ]+)') { $t = $Matches[1].Trim() }
                if ($b -match 'nonLocalizedLabel=([^\r\n\s}]+)') { $lb = $Matches[1].Trim('"') }
                $info[$pk] = @{ Time = $t; Label = $lb }
            }
        }
    }

    $result = New-Object System.Collections.Generic.List[object]
    foreach ($p in $all) {
        $time = ''; $label = ''
        if ($info.ContainsKey($p)) { $time = $info[$p].Time; $label = $info[$p].Label }
        $state = if ($disabled.ContainsKey($p)) { 'disabled' } else { 'enabled' }
        $isSys = $systemSet.ContainsKey($p)
        $name = $label
        if (-not $name -and $script:AppNameTable.ContainsKey($p)) { $name = $script:AppNameTable[$p] }
        if (-not $name) { $name = ($p -split '\.')[-1] }
        $tier = Get-AppTier -Pkg $p -IsSystem $isSys
        $result.Add([pscustomobject]@{
            Pkg = $p; Name = $name; InstallText = $time; State = $state; IsSystem = $isSys; Tier = $tier
        })
    }
    return $result.ToArray()
}

# 冻结（停用）应用；返回命令输出
function Disable-App {
    param([string]$Pkg)
    return (Invoke-Root "pm disable-user --user 0 $Pkg" | Out-String).Trim()
}

# 解冻（恢复启用）应用；返回命令输出
function Enable-App {
    param([string]$Pkg)
    return (Invoke-Root "pm enable $Pkg" | Out-String).Trim()
}

# ---------- 冻结 Profile / 清单导入导出 ----------
function Get-FreezeProfileDir {
    $d = Join-Path $PSScriptRoot '..\冻结Profiles'
    return [IO.Path]::GetFullPath($d)
}
function Get-FreezeListDir {
    $d = Join-Path $PSScriptRoot '..\冻结清单'
    return [IO.Path]::GetFullPath($d)
}
function ConvertTo-SafeFileName {
    param([string]$s)
    if (-not $s) { return '未命名' }
    return ($s -replace '[\\/:\*\?"<>\|]', '_')
}

# 保存一组勾选为 Profile（JSON，可复用/分享给同款机型）
function Save-FreezeProfile {
    param([string]$Name, $Apps)
    $dir = Get-FreezeProfileDir
    New-Item -ItemType Directory -Force $dir | Out-Null
    $safe = ConvertTo-SafeFileName $Name
    $payload = [pscustomobject]@{
        tool    = 'weiwei牛 冻结助手'
        version = 1
        created = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
        name    = $Name.Trim()
        packages = @($Apps | ForEach-Object {
            [pscustomobject]@{ pkg = $_.Pkg; name = $_.Name; tier = $_.Tier }
        })
    }
    $file = Join-Path $dir ($safe + '.json')
    $payload | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $file -Encoding UTF8
    return $file
}

# 列出全部 Profile 文件名（不含扩展名）
function Get-FreezeProfileNames {
    $dir = Get-FreezeProfileDir
    $names = New-Object System.Collections.Generic.List[string]
    if (Test-Path -LiteralPath $dir) {
        foreach ($f in (Get-ChildItem -LiteralPath $dir -Filter '*.json')) { $names.Add($f.BaseName) }
    }
    return $names.ToArray()
}

# 读取某个 Profile 的包名列表
function Read-FreezeProfile {
    param([string]$Name)
    $dir = Get-FreezeProfileDir
    $file = Join-Path $dir ((ConvertTo-SafeFileName $Name) + '.json')
    $pkgs = New-Object System.Collections.Generic.List[string]
    if (-not (Test-Path -LiteralPath $file)) { return $pkgs.ToArray() }
    try {
        $json = Get-Content -LiteralPath $file -Raw -Encoding UTF8 | ConvertFrom-Json
        foreach ($x in $json.packages) {
            if ($x.pkg) { $pkgs.Add([string]$x.pkg) }
        }
    } catch { }
    return $pkgs.ToArray()
}

# 导出可冻清单（JSON 结构化 + TXT 可读）；只导出非 critical 项
function Export-FreezeList {
    param($Apps, [string]$FileName)
    $dir = Get-FreezeListDir
    New-Item -ItemType Directory -Force $dir | Out-Null
    $safe = ConvertTo-SafeFileName $FileName
    $export = @($Apps | Where-Object { $_.Tier -ne 'critical' } | ForEach-Object {
        [pscustomobject]@{ pkg = $_.Pkg; name = $_.Name; tier = $_.Tier; isSystem = $_.IsSystem; desc = (Get-AppDesc -Pkg $_.Pkg -IsSystem $_.IsSystem) }
    })
    $jsonFile = Join-Path $dir ($safe + '.json')
    [pscustomobject]@{
        tool = 'weiwei牛 冻结助手'; version = 1; exported = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
        packages = $export
    } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $jsonFile -Encoding UTF8
    $txtFile = Join-Path $dir ($safe + '.txt')
    $lines = @('# weiwei牛 冻结清单  导出时间 ' + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), '# 分级：safe=可安全冻  caution=谨慎  critical=勿冻(已剔除)')
    foreach ($e in $export) { $lines += ("{0}`t{1}`t{2}`t{3}" -f $e.pkg, $e.name, $e.tier, $e.desc) }
    Set-Content -LiteralPath $txtFile -Value $lines -Encoding UTF8
    return @($jsonFile, $txtFile)
}

# 导入清单（JSON 或纯文本），返回包名数组；兼容 Profile 与清单两种 JSON
function Import-FreezeList {
    param([string]$Path)
    $pkgs = New-Object System.Collections.Generic.List[string]
    if (-not (Test-Path -LiteralPath $Path)) { return $pkgs.ToArray() }
    $ext = [IO.Path]::GetExtension($Path).ToLower()
    if ($ext -eq '.json') {
        try {
            $json = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json
            $arr = $json.packages
            if ($null -ne $arr) {
                foreach ($x in $arr) {
                    if ($x.pkg) { $pkgs.Add([string]$x.pkg) } elseif ($x -is [string]) { $pkgs.Add([string]$x) }
                }
            }
        } catch { }
    } else {
        foreach ($line in (Get-Content -LiteralPath $Path -Encoding UTF8)) {
            $t = $line.Trim()
            if ($t -and -not $t.StartsWith('#')) {
                $pk = ($t -split "`t")[0]
                if ($pk) { $pkgs.Add($pk) }
            }
        }
    }
    return $pkgs.ToArray()
}
