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
# 显式解析 python 路径，避免 GUI 进程 PATH 与命令行不一致、或命中 Alias/WindowsApps 占位 stub
$pyCmd = $null
$whereExe = Join-Path $env:SystemRoot 'System32\where.exe'
if (-not (Test-Path $whereExe)) { $whereExe = 'where.exe' }
$wherePy = & $whereExe python 2>$null | Where-Object { $_ -match '\.exe$' -and $_ -notmatch 'WindowsApps' }
if ($wherePy) { $pyCmd = $wherePy | Select-Object -First 1 }
if ($pyCmd) { $script:Python = $pyCmd } else { $script:Python = 'python' }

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

# 读取包元信息：versionCode / versionName / 显示名
function Get-PackageMeta {
    param([string]$Pkg)
    $vc = $null; $vn = ''
    $dumps = (& $script:Adb shell "dumpsys package $Pkg" 2>&1 | Out-String)
    if ($dumps -match 'versionCode=(\d+)') { $vc = [int]$Matches[1] }
    if ($dumps -match 'versionName=([^\r\n\s]+)') { $vn = $Matches[1] }
    # 显示名优先取 nonLocalizedLabel，取不到用包名末段
    $name = ''
    if ($dumps -match 'nonLocalizedLabel=([^\r\n\s}]+)') { $name = $Matches[1].Trim('"') }
    if (-not $name) { $name = ($Pkg -split '\.')[-1] }
    return [pscustomobject]@{ Pkg = $Pkg; VC = $vc; VN = $vn; Name = $name }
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
    param([string]$DestDir, [string]$Pkg, $Meta, [int64]$Stamp)
    $json = [pscustomobject]@{
        backupList = @([pscustomobject]@{
            backupTime  = $Stamp
            name        = $Meta.Name
            versionCode = $Meta.VC
            versionName = $Meta.VN
        })
        pkg = $Pkg
    } | ConvertTo-Json -Compress -Depth 5
    $jsonPath = Join-Path $DestDir ("!BackupInfo!" + $Pkg + ".json")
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

# 备份单个数据目录：手机端普通 tar -> pull 到电脑 -> 解压后压成 tar.zst（顶层为 <pkg>/，与旧格式一致）
# 返回: 跳过原因 / 已打包说明；无数据目录返回 $null 表示该 kind 无内容
function Backup-DataKind {
    param([string]$Pkg, [string]$Kind, [string]$DestDir, [int64]$Stamp, [string]$WorkDir)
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
    $extract = Join-Path $WorkDir "ex_$safe`_$Kind"
    Invoke-Root "rm -f $remoteTar; tar -cf $remoteTar -C `"$parent`" `"$Pkg`" 2>/dev/null; chmod 666 $remoteTar" | Out-Null
    [void](& $script:Adb pull $remoteTar $workTar 2>&1)
    Invoke-Root "rm -f $remoteTar" | Out-Null

    if (Test-Path $extract) { Remove-Item $extract -Recurse -Force }
    New-Item -ItemType Directory -Force $extract | Out-Null
    & tar -xf $workTar -C $extract
    if ($LASTEXITCODE -ne 0) { throw "$Kind 普通 tar 解压失败" }

    $zst = Join-Path $DestDir ("$Stamp-$Kind.tar.zst")
    & tar -c --zstd -f $zst -C $extract $Pkg
    if ($LASTEXITCODE -ne 0) { throw "$Kind.tar.zst 打包失败" }

    Remove-Item $workTar -Force -ErrorAction SilentlyContinue
    Remove-Item $extract -Recurse -Force -ErrorAction SilentlyContinue

    $mb = [math]::Round((Get-Item $zst).Length / 1MB, 1)
    return "已打包 $Kind ($mb MB)"
}

# 主备份流程：$Packages 为包名数组（GUI 勾选后传入）；$DestDir 为备份落点目录
function Start-Backup {
    param(
        [string]$DestDir,
        [string[]]$Packages,
        [switch]$IncludeSystem,
        [int64]$Stamp = 0
    )
    if (-not (Test-DeviceOnline)) { throw '设备未连接，先接好 USB 调试' }
    if (-not (Test-Root)) { throw '未获取 Root，无法备份私有数据' }
    New-Item -ItemType Directory -Force $DestDir | Out-Null

    if ($Stamp -eq 0) { $Stamp = [DateTimeOffset]::Now.ToUnixTimeMilliseconds() }
    $workDir = Join-Path $env:TEMP 'pa_backup'
    if (Test-Path $workDir) { Remove-Item $workDir -Recurse -Force }
    New-Item -ItemType Directory -Force $workDir | Out-Null

    if (-not $Packages -or $Packages.Count -eq 0) {
        $Packages = @(Get-ThirdPartyPackages -IncludeSystem:$IncludeSystem)
    }
    $total = $Packages.Count
    $i = 0
    foreach ($pkg in $Packages) {
        $i++
        if (-not (Ensure-DeviceOnline)) { Write-Log "[$i/$total] $pkg 设备离线，跳过" 'err'; continue }
        $meta = Get-PackageMeta $pkg
        Write-Log ("[{0}/{1}] {2}  {3}" -f $i, $total, $meta.Name, $pkg) 'head'
        try {
            Write-Log ("  APK: " + (Backup-Apk $pkg $DestDir $Stamp $workDir))
            foreach ($k in 'data','user','user_de') {
                $r = Backup-DataKind $pkg $k $DestDir $Stamp $workDir
                if ($null -ne $r) { Write-Log "  $k : $r" }
            }
            Write-BackupMetaJson $DestDir $pkg $meta $Stamp
            Write-Log "  元信息已写入" 'ok'
        } catch {
            Write-Log "  备份失败: $($_.Exception.Message)" 'err'
        }
    }
    Remove-Item $workDir -Recurse -Force -ErrorAction SilentlyContinue
    Write-Log "备份完成，目录: $DestDir" 'ok'
}

# =====================================================================
# 恢复模块（移植自已验证的 restore.ps1）
# =====================================================================
function Get-BackupManifest {
    param([string]$Dir)
    if (-not (Test-Path -LiteralPath $Dir)) { throw "备份目录不存在: $Dir" }
    $rows = New-Object System.Collections.ArrayList
    Get-ChildItem -LiteralPath $Dir -Filter '!BackupInfo!*.json' | ForEach-Object {
        $raw = [IO.File]::ReadAllText($_.FullName, [Text.UTF8Encoding]::new($false))
        $j = $raw | ConvertFrom-Json
        $b = $j.backupList | Select-Object -First 1
        $stamp = [string]$b.backupTime
        function Get-File($kind) {
            $f = Join-Path $Dir "$stamp-$kind.tar.zst"
            if (Test-Path $f) { return (Get-Item $f).FullName } else { return $null }
        }
        $apk = Get-File 'apk'; $data = Get-File 'data'; $user = Get-File 'user'; $userde = Get-File 'user_de'
        $size = { param($f) if ($f) { [math]::Round((Get-Item $f).Length/1MB,1) } else { 0 } }
        [void]$rows.Add([pscustomobject]@{
            Pkg        = $j.pkg
            Name       = $b.name
            Version    = $b.versionName
            VC         = $b.versionCode
            Stamp      = $stamp
            ApkFile    = $apk
            DataFile   = $data
            UserFile   = $user
            UserDeFile = $userde
            ApkMB      = & $size $apk
            DataMB     = & $size $data
            UserMB     = & $size $user
            UserDeMB   = & $size $userde
            IsSystem   = ($j.pkg -match $script:SystemPrefix)
        })
    }
    return $rows
}

# 读取备份目录清单并写入日志（纯本地，不连手机）；供恢复页「读取备份日志」按钮调用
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
        $line = "[{0}/{1}] {2}（{3}） 版本 {4}  安装包 {5}MB  {6}{7}" -f $i, $rows.Count, $disp, $r.Pkg, $ver, $r.ApkMB, $dataStr, $sys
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

function Restore-DataKind {
    param($Row, [string]$Kind, [string]$WorkDir)
    $file = $Row."${Kind}File"
    if (-not $file) { return '跳过:无备份' }
    $parent = $script:TargetMap[$Kind]
    $target = "$parent/$($Row.Pkg)"

    $tmp = Join-Path $WorkDir ($Row.Pkg -replace '[^\w.]', '_')
    [void](Expand-BackupArchive $file $tmp)
    $srcLocal = Join-Path $tmp $Row.Pkg
    if (-not (Test-Path $srcLocal)) { return '跳过:压缩包内无目录' }
    Remove-TrailingDotEntries $srcLocal
    $files = @(Get-ChildItem -LiteralPath $srcLocal -Recurse -File -Force -ErrorAction SilentlyContinue)
    if (-not $files) { return '跳过:空备份(无数据文件)' }

    $remote = "/data/local/tmp/restore/$($Row.Pkg)"
    Invoke-Root "mkdir -p /data/local/tmp/restore; chmod 777 /data/local/tmp/restore; rm -rf $remote" | Out-Null
    [void](& $script:Adb push $srcLocal '/data/local/tmp/restore/' 2>&1)

    $uid = Get-PkgUid $Row.Pkg
    if (-not $uid) { return '跳过:取不到uid（应用未安装）' }

    $sh = "export PATH=/system/bin:/system/xbin:/vendor/bin`n" +
          "am force-stop $($Row.Pkg)`n" +
          "[ -d `"$target`" ] && mv `"$target`" `"${target}_old`"`n" +
          "mkdir -p `"$target`"`n" +
          "cp -a $remote/. `"$target`"/`n" +
          "chown -R ${uid}:${uid} `"$target`"`n" +
          "restorecon -RF `"$target`"`n" +
          "rm -rf `"${target}_old`" $remote"
    $shPath = Join-Path $WorkDir 'rst.sh'
    Set-Content -LiteralPath $shPath -Value $sh -Encoding ASCII
    [void](& $script:Adb push $shPath /data/local/tmp/rst.sh 2>&1)
    $r = Invoke-Root 'sh /data/local/tmp/rst.sh'
    Invoke-Root "rm -rf $remote /data/local/tmp/rst.sh" | Out-Null
    return ($r -join ' ')
}

# 主恢复流程：$Packages 可限定包名；-SkipApk 只恢复数据（已装新版时）
function Start-Restore {
    param(
        [string]$BackupDir,
        [string[]]$Packages,
        [switch]$IncludeSystem,
        [switch]$RestoreData,
        [switch]$SkipApk
    )
    if (-not (Test-DeviceOnline)) { throw '设备未连接，先接好 USB 调试' }
    $manifest = Get-BackupManifest $BackupDir
    $targets = @($manifest)
    if ($Packages -and $Packages.Count -gt 0) {
        $targets = @($targets | Where-Object { $Packages -contains $_.Pkg })
    }
    if (-not $IncludeSystem) {
        $targets = @($targets | Where-Object { -not ($_.IsSystem -eq $true -or $_.IsSystem -eq 'True' -or ($_.Pkg -match $script:SystemPrefix)) })
    }
    if ($RestoreData -and -not (Test-Root)) { throw '未获取 Root，无法恢复私有数据' }

    $workDir = Join-Path $env:TEMP 'pa_restore'
    if (Test-Path $workDir) { Remove-Item $workDir -Recurse -Force }
    New-Item -ItemType Directory -Force $workDir | Out-Null

    $installed = Get-InstalledPackageSet
    $total = $targets.Count
    Write-Log ("目标应用: {0} 个" -f $total) 'head'
    Disable-OplusGuard

    $i = 0
    foreach ($row in $targets) {
        $i++
        if (-not (Ensure-DeviceOnline)) { Write-Log "[$i/$total] $($row.Pkg) 设备离线，跳过" 'err'; continue }
        Write-Log ("[{0}/{1}] {2}  {3}" -f $i, $total, $row.Name, $row.Pkg) 'head'

        $already = $installed.Contains($row.Pkg)
        $curVC = if ($already) { Get-InstalledVersionCode $row.Pkg } else { $null }
        $backupVC = 0; [void][int]::TryParse([string]$row.VC, [ref]$backupVC)

        if (-not $SkipApk) {
            if (-not $already) {
                try { Write-Log ("  APK: " + (Install-ApkRow $row $workDir)) }
                catch { Write-Log "  APK 失败: $($_.Exception.Message)" 'err' }
                Start-Sleep -Seconds 1
            } elseif ($null -ne $curVC -and $curVC -ge $backupVC) {
                Write-Log "  APK: 现装版本 $curVC >= 备份 $backupVC，跳过安装" 'warn'
            } else {
                try { Write-Log ("  APK: 备份版本 $backupVC 高于现装 $curVC，覆盖安装") ; Write-Log ("  APK: " + (Install-ApkRow $row $workDir)) }
                catch { Write-Log "  APK 失败: $($_.Exception.Message)" 'err' }
                Start-Sleep -Seconds 1
            }
        }

        if ($RestoreData) {
            foreach ($k in 'data','user','user_de') {
                try { Write-Log "  $k : $(Restore-DataKind $row $k $workDir)" }
                catch { Write-Log "  $k 失败: $($_.Exception.Message)" 'err' }
            }
        }
        $pkgTmp = Join-Path $workDir ($row.Pkg -replace '[^\w.]', '_')
        Remove-TempDir $pkgTmp
    }

    Enable-OplusGuard
    Remove-Item $workDir -Recurse -Force -ErrorAction SilentlyContinue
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

# 生成桌面分组方案：返回有序字典 类别Label -> 已排序包名数组
# 文件夹之间按 $script:CategoryOrder 固定优先级排列；文件夹内按 综合分(使用频次0.6 + 流行度0.4) 降序，
# 同分/无频次时最近使用时间新的靠前，再同分保持原顺序。
function Build-LauncherPlan {
    param([string[]]$Packages, [switch]$IncludeSystem)
    if (-not $Packages -or $Packages.Count -eq 0) {
        $Packages = @(Get-ThirdPartyPackages -IncludeSystem:$IncludeSystem)
    }

    # 1) 按类别聚合：Key -> List[string]，同时记录每个包的类别
    $byKey = @{}
    $pkgCat = @{}
    foreach ($pkg in $Packages) {
        if (-not $pkg) { continue }
        $cat = Get-PackageCategory $pkg
        if (-not $byKey.ContainsKey($cat.Key)) { $byKey[$cat.Key] = New-Object System.Collections.Generic.List[string] }
        $byKey[$cat.Key].Add($pkg)
        $pkgCat[$pkg] = $cat.Key
    }

    # 2) 拉取本机使用频次，对每个文件夹内应用按综合分降序稳定排序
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

    # 3) 文件夹之间按固定优先级输出；表外类别排在最后
    $plan = [ordered]@{}
    $orderedKeys = @()
    foreach ($k in $script:CategoryOrder) { if ($byKey.ContainsKey($k)) { $orderedKeys += $k } }
    foreach ($k in ($byKey.Keys | Sort-Object)) { if ($orderedKeys -notcontains $k) { $orderedKeys += $k } }
    foreach ($key in $orderedKeys) {
        $label = if ($script:CategoryLabelMap.ContainsKey($key)) { $script:CategoryLabelMap[$key] } else { $key }
        $plan[$label] = $byKey[$key]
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
    param([string[]]$Packages, [switch]$IncludeSystem)
    if (-not (Test-DeviceOnline)) { throw '设备未连接，先接好 USB 调试' }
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

    Write-Log '桌面分组方案（预览，文件夹内按 使用频次+流行度 综合分降序）：' 'head'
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
}

# 真机写回：备份原库 -> 停桌面 -> 推送新库 -> 修属主/SELinux -> 重启桌面
# 注意：写回前务必保留原库备份；该动作会改动桌面布局，需用户确认后调用。
function Push-LauncherLayout {
    param([string]$NewDb)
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
    [void](& $script:Adb pull /data/local/tmp/launcher.bak $backup 2>&1)
    Write-Log "原布局库已备份: $backup" 'ok'

    # 2. 强停桌面：force-stop 后 kill -9，并轮询等待进程彻底退出（残留进程会把旧布局内存回写，导致首次图标分散）
    Invoke-Root "am force-stop $script:LauncherPkg" | Out-Null
    for ($i = 0; $i -lt 10; $i++) {
        Start-Sleep -Milliseconds 200
        $pidOut = Invoke-Root "pidof $script:LauncherPkg"
        $lp = ($pidOut | Out-String).Trim()
        if (-not $lp) { break }
        Invoke-Root "kill -9 $lp" | Out-Null
    }

    # 3. 推送新库；先清掉旧库的 WAL/SHM/journal，避免残留事务重放覆盖
    $bak = "$remote.bak$stamp"
    Invoke-Root "cp `"$remote`" `"$bak`"" | Out-Null
    Invoke-Root "rm -f `"$remote`"-wal `"$remote`"-shm `"$remote`"-journal" | Out-Null
    [void](& $script:Adb push $NewDb /data/local/tmp/launcher_new.db 2>&1)
    Invoke-Root "cp /data/local/tmp/launcher_new.db `"$remote`"; rm -f /data/local/tmp/launcher_new.db" | Out-Null

    # 4. 属主 + SELinux 标签 + 权限
    $uidOut = Invoke-Root "stat -c %u /data/user_de/0/$script:LauncherPkg"
    $uid = if ($uidOut -match '(\d+)') { $Matches[1] } else { Get-PkgUid $script:LauncherPkg }
    Invoke-Root "chown ${uid}:${uid} `"$remote`"; restorecon `"$remote`"; chmod 660 `"$remote`"" | Out-Null

    # 5. 冷启动桌面，等待加载
    Invoke-Root "am force-stop $script:LauncherPkg" | Out-Null
    Start-Sleep -Milliseconds 300
    Invoke-Root "am start -n $script:LauncherPkg/com.android.launcher.Launcher" | Out-Null
    Start-Sleep -Milliseconds 1500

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
    [void](& $script:Adb pull /data/local/tmp/launcher.bak $backup 2>&1)
    Invoke-Root "rm -f /data/local/tmp/launcher.bak" | Out-Null
    if (-not (Test-Path -LiteralPath $backup)) { throw '桌面布局备份失败（未拉取到文件）' }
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
