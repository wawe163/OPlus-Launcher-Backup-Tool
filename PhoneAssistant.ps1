# =====================================================================
# 手机助手 PhoneAssistant —— 备份 / 恢复 / 桌面整理（Windows 端）
# 启动：同目录 `启动助手.bat`（自动绕过执行策略）
# 依赖：adb（PATH）、本机 tar(bsdtar, libzstd)；手机需 root + USB 调试
# =====================================================================

$ErrorActionPreference = 'Stop'
$rootDir = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $rootDir 'engine\Engine.ps1')

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

# ---------- 全局状态 ----------
$script:Busy = $false
# 备份落点（以后备份存到这里）
$script:BackupDir = 'D:\GHOST\phone\13T\备份\新备份'
# 恢复源目录：自动探测已存在的备份目录（旧 BackupToolkit 优先，其次新备份）
function Resolve-RestoreDir {
    $candidates = @(
        'D:\GHOST\phone\13T\备份\BackupToolkit',
        'D:\GHOST\phone\13T\备份\新备份'
    )
    foreach ($c in $candidates) { if (Test-Path -LiteralPath $c) { return $c } }
    return $candidates[0]
}
$script:RestoreDir = Resolve-RestoreDir

# ---------- 窗体 ----------
$form = New-Object System.Windows.Forms.Form
$form.Text = '手机助手 · 备份 / 恢复 / 桌面整理'
$form.Size = New-Object System.Drawing.Size(940, 680)
$form.StartPosition = 'CenterScreen'
$form.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)

# 顶部状态条
$lblDev = New-Object System.Windows.Forms.Label
$lblDev.Location = New-Object System.Drawing.Point(12, 10)
$lblDev.Size = New-Object System.Drawing.Size(300, 20)
$form.Controls.Add($lblDev)

$lblRoot = New-Object System.Windows.Forms.Label
$lblRoot.Location = New-Object System.Drawing.Point(320, 10)
$lblRoot.Size = New-Object System.Drawing.Size(200, 20)
$form.Controls.Add($lblRoot)

$btnRefresh = New-Object System.Windows.Forms.Button
$btnRefresh.Text = '刷新状态'
$btnRefresh.Location = New-Object System.Drawing.Point(820, 6)
$btnRefresh.Size = New-Object System.Drawing.Size(90, 26)
$form.Controls.Add($btnRefresh)

# Tab 容器
$tabs = New-Object System.Windows.Forms.TabControl
$tabs.Location = New-Object System.Drawing.Point(12, 38)
$tabs.Size = New-Object System.Drawing.Size(908, 590)
$form.Controls.Add($tabs)

$tabBackup = New-Object System.Windows.Forms.TabPage('备份')
$tabRestore = New-Object System.Windows.Forms.TabPage('恢复')
$tabLauncher = New-Object System.Windows.Forms.TabPage('桌面整理')
$tabFreeze = New-Object System.Windows.Forms.TabPage('冻结管理')
[void]$tabs.TabPages.AddRange(@($tabBackup, $tabRestore, $tabLauncher, $tabFreeze))

# ---------- 通用日志框 ----------
function New-LogBox {
    $box = New-Object System.Windows.Forms.RichTextBox
    $box.Location = New-Object System.Drawing.Point(12, 150)
    $box.Size = New-Object System.Drawing.Size(884, 380)
    $box.ReadOnly = $true
    $box.BackColor = [System.Drawing.Color]::Black
    $box.Font = New-Object System.Drawing.Font('Consolas', 9)
    return $box
}
$logBackup = New-LogBox
$logRestore = New-LogBox
$logLauncher = New-LogBox
$logFreeze = New-LogBox
$tabBackup.Controls.Add($logBackup)
$tabRestore.Controls.Add($logRestore)
$tabLauncher.Controls.Add($logLauncher)
$tabFreeze.Controls.Add($logFreeze)

# 各页日志框布局：列表占上部、日志条贴底；恢复/桌面页无大列表，日志占大面积
$logBackup.Location = New-Object System.Drawing.Point(12, 420)
$logBackup.Size = New-Object System.Drawing.Size(884, 136)
$logRestore.Location = New-Object System.Drawing.Point(12, 370)
$logRestore.Size = New-Object System.Drawing.Size(884, 186)
$logLauncher.Location = New-Object System.Drawing.Point(12, 150)
$logLauncher.Size = New-Object System.Drawing.Size(884, 406)

# 日志回写：当前日志框随活动标签页切换；$script:ActiveLog 指向当前框
function Append-Log {
    param([string]$Msg, [string]$Level, $Box)
    $color = switch ($Level) { 'ok' { [System.Drawing.Color]::LimeGreen } 'warn' { [System.Drawing.Color]::FromArgb(255, 190, 0) } 'err' { [System.Drawing.Color]::Tomato } 'head' { [System.Drawing.Color]::DeepSkyBlue } default { [System.Drawing.Color]::Gainsboro } }
    $Box.SelectionColor = $color
    $Box.AppendText($Msg + "`r`n")
    $Box.ScrollToCaret()
    [System.Windows.Forms.Application]::DoEvents()
}

# 引擎日志委托：按活动标签页写入对应日志框
$script:LogAction = {
    param([string]$Msg, [string]$Level)
    $target = switch ($tabs.SelectedIndex) { 0 { $logBackup } 1 { $logRestore } 2 { $logLauncher } 3 { $logFreeze } default { $logLauncher } }
    if ($form.InvokeRequired) {
        $form.BeginInvoke([Action]{ Append-Log $Msg $Level $target }) | Out-Null
    } else {
        Append-Log $Msg $Level $target
    }
}

# ---------- 备份页控件 ----------
$lblBkDir = New-Object System.Windows.Forms.Label
$lblBkDir.Text = '备份目录'
$lblBkDir.Location = New-Object System.Drawing.Point(12, 16)
$lblBkDir.Size = New-Object System.Drawing.Size(60, 20)
$tabBackup.Controls.Add($lblBkDir)

$txtBkDir = New-Object System.Windows.Forms.TextBox
$txtBkDir.Location = New-Object System.Drawing.Point(78, 13)
$txtBkDir.Size = New-Object System.Drawing.Size(560, 22)
$txtBkDir.Text = $script:BackupDir
$tabBackup.Controls.Add($txtBkDir)

$btnBkBrowse = New-Object System.Windows.Forms.Button
$btnBkBrowse.Text = '浏览…'
$btnBkBrowse.Location = New-Object System.Drawing.Point(648, 11)
$btnBkBrowse.Size = New-Object System.Drawing.Size(70, 26)
$tabBackup.Controls.Add($btnBkBrowse)

$chkBkSystem = New-Object System.Windows.Forms.CheckBox
$chkBkSystem.Text = '包含系统/厂商包'
$chkBkSystem.Location = New-Object System.Drawing.Point(730, 15)
$chkBkSystem.Size = New-Object System.Drawing.Size(150, 20)
$tabBackup.Controls.Add($chkBkSystem)

# 应用勾选列表
$lvApps = New-Object System.Windows.Forms.ListView
$lvApps.Location = New-Object System.Drawing.Point(12, 46)
$lvApps.Size = New-Object System.Drawing.Size(706, 364)
$lvApps.CheckBoxes = $true
$lvApps.View = 'Details'
$lvApps.FullRowSelect = $true
$lvApps.GridLines = $true
[void]$lvApps.Columns.Add('包名', 246)
[void]$lvApps.Columns.Add('名称', 128)
[void]$lvApps.Columns.Add('版本', 92)
[void]$lvApps.Columns.Add('上次备份', 138)
[void]$lvApps.Columns.Add('份数', 48)
$tabBackup.Controls.Add($lvApps)

$btnLoadApps = New-Object System.Windows.Forms.Button
$btnLoadApps.Text = '刷新应用列表'
$btnLoadApps.Location = New-Object System.Drawing.Point(730, 46)
$btnLoadApps.Size = New-Object System.Drawing.Size(166, 26)
$tabBackup.Controls.Add($btnLoadApps)

$chkBkAll = New-Object System.Windows.Forms.CheckBox
$chkBkAll.Text = '勾选全部'
$chkBkAll.Location = New-Object System.Drawing.Point(730, 80)
$chkBkAll.Size = New-Object System.Drawing.Size(166, 20)
$tabBackup.Controls.Add($chkBkAll)

# 备份体积控制
$chkBkOnlyApk = New-Object System.Windows.Forms.CheckBox
$chkBkOnlyApk.Text = '只备份 APK（不备数据）'
$chkBkOnlyApk.Location = New-Object System.Drawing.Point(730, 104)
$chkBkOnlyApk.Size = New-Object System.Drawing.Size(166, 20)
$tabBackup.Controls.Add($chkBkOnlyApk)

$chkBkExcludeCache = New-Object System.Windows.Forms.CheckBox
$chkBkExcludeCache.Text = '排除缓存（cache 等）'
$chkBkExcludeCache.Checked = $true
$chkBkExcludeCache.Location = New-Object System.Drawing.Point(730, 128)
$chkBkExcludeCache.Size = New-Object System.Drawing.Size(166, 20)
$tabBackup.Controls.Add($chkBkExcludeCache)

$btnBackup = New-Object System.Windows.Forms.Button
$btnBackup.Text = '开始备份'
$btnBackup.Location = New-Object System.Drawing.Point(730, 156)
$btnBackup.Size = New-Object System.Drawing.Size(166, 28)
$btnBackup.BackColor = [System.Drawing.Color]::FromArgb(60, 130, 230)
$btnBackup.ForeColor = [System.Drawing.Color]::White
$tabBackup.Controls.Add($btnBackup)

$lblBkNote = New-Object System.Windows.Forms.Label
$lblBkNote.Text = '安装包 + 数据（排除 cache）'
$lblBkNote.Location = New-Object System.Drawing.Point(730, 190)
$lblBkNote.Size = New-Object System.Drawing.Size(166, 40)
$lblBkNote.ForeColor = [System.Drawing.Color]::Gray
$tabBackup.Controls.Add($lblBkNote)

# ---------- 恢复页控件 ----------
$lblRsDir = New-Object System.Windows.Forms.Label
$lblRsDir.Text = '备份目录'
$lblRsDir.Location = New-Object System.Drawing.Point(12, 16)
$lblRsDir.Size = New-Object System.Drawing.Size(60, 20)
$tabRestore.Controls.Add($lblRsDir)

$txtRsDir = New-Object System.Windows.Forms.TextBox
$txtRsDir.Location = New-Object System.Drawing.Point(78, 13)
$txtRsDir.Size = New-Object System.Drawing.Size(560, 22)
$txtRsDir.Text = $script:RestoreDir
$tabRestore.Controls.Add($txtRsDir)

$btnRsBrowse = New-Object System.Windows.Forms.Button
$btnRsBrowse.Text = '浏览…'
$btnRsBrowse.Location = New-Object System.Drawing.Point(648, 11)
$btnRsBrowse.Size = New-Object System.Drawing.Size(70, 26)
$tabRestore.Controls.Add($btnRsBrowse)

# 恢复方式：全部 / 只装 APK / 只回写数据（数据需 Root）
$cmbRsMode = New-Object System.Windows.Forms.ComboBox
$cmbRsMode.DropDownStyle = 'DropDownList'
$cmbRsMode.Location = New-Object System.Drawing.Point(78, 44)
$cmbRsMode.Size = New-Object System.Drawing.Size(196, 24)
[void]$cmbRsMode.Items.AddRange(@('全部恢复（APK + 数据）', '只恢复 APK（不带数据）', '只恢复数据（保留现装 APK）'))
$cmbRsMode.SelectedIndex = 0
$tabRestore.Controls.Add($cmbRsMode)

$chkRsSystem = New-Object System.Windows.Forms.CheckBox
$chkRsSystem.Text = '包含系统/厂商包'
$chkRsSystem.Location = New-Object System.Drawing.Point(284, 46)
$chkRsSystem.Size = New-Object System.Drawing.Size(140, 20)
$tabRestore.Controls.Add($chkRsSystem)

$btnRsReport = New-Object System.Windows.Forms.Button
$btnRsReport.Text = '读取备份列表'
$btnRsReport.Location = New-Object System.Drawing.Point(430, 42)
$btnRsReport.Size = New-Object System.Drawing.Size(120, 28)
$tabRestore.Controls.Add($btnRsReport)

# 批量勾选（钛备份式）：按对比结果批量选中
$btnRsPickMissing = New-Object System.Windows.Forms.Button
$btnRsPickMissing.Text = '勾选未安装'
$btnRsPickMissing.Location = New-Object System.Drawing.Point(12, 78)
$btnRsPickMissing.Size = New-Object System.Drawing.Size(110, 28)
$tabRestore.Controls.Add($btnRsPickMissing)

$btnRsPickOlder = New-Object System.Windows.Forms.Button
$btnRsPickOlder.Text = '勾选备份更新'
$btnRsPickOlder.Location = New-Object System.Drawing.Point(128, 78)
$btnRsPickOlder.Size = New-Object System.Drawing.Size(120, 28)
$tabRestore.Controls.Add($btnRsPickOlder)

$btnRsPickAll = New-Object System.Windows.Forms.Button
$btnRsPickAll.Text = '全选'
$btnRsPickAll.Location = New-Object System.Drawing.Point(254, 78)
$btnRsPickAll.Size = New-Object System.Drawing.Size(64, 28)
$tabRestore.Controls.Add($btnRsPickAll)

$btnRsPickNone = New-Object System.Windows.Forms.Button
$btnRsPickNone.Text = '取消全选'
$btnRsPickNone.Location = New-Object System.Drawing.Point(324, 78)
$btnRsPickNone.Size = New-Object System.Drawing.Size(84, 28)
$tabRestore.Controls.Add($btnRsPickNone)

$btnRestore = New-Object System.Windows.Forms.Button
$btnRestore.Text = '开始恢复勾选'
$btnRestore.Location = New-Object System.Drawing.Point(714, 78)
$btnRestore.Size = New-Object System.Drawing.Size(182, 28)
$btnRestore.BackColor = [System.Drawing.Color]::FromArgb(60, 130, 230)
$btnRestore.ForeColor = [System.Drawing.Color]::White
$tabRestore.Controls.Add($btnRestore)

# 备份清单（对比本机已装情况）
$lvRestore = New-Object System.Windows.Forms.ListView
$lvRestore.Location = New-Object System.Drawing.Point(12, 112)
$lvRestore.Size = New-Object System.Drawing.Size(884, 250)
$lvRestore.CheckBoxes = $true
$lvRestore.View = 'Details'
$lvRestore.FullRowSelect = $true
$lvRestore.GridLines = $true
[void]$lvRestore.Columns.Add('对比', 78)
[void]$lvRestore.Columns.Add('应用', 128)
[void]$lvRestore.Columns.Add('说明', 140)
[void]$lvRestore.Columns.Add('包名', 196)
[void]$lvRestore.Columns.Add('备份版本', 82)
[void]$lvRestore.Columns.Add('现装版本', 82)
[void]$lvRestore.Columns.Add('备份日期', 100)
[void]$lvRestore.Columns.Add('大小', 62)
$tabRestore.Controls.Add($lvRestore)

# 恢复页控件置顶，避免被日志框遮挡
foreach ($c in @($lblRsDir, $txtRsDir, $btnRsBrowse, $cmbRsMode, $chkRsSystem, $btnRsReport,
                 $btnRsPickMissing, $btnRsPickOlder, $btnRsPickAll, $btnRsPickNone, $btnRestore, $lvRestore)) {
    $tabRestore.Controls.SetChildIndex($c, 0)
}

# ---------- 桌面整理页控件 ----------
$lblLaNote = New-Object System.Windows.Forms.Label
$lblLaNote.Location = New-Object System.Drawing.Point(12, 14)
$lblLaNote.Size = New-Object System.Drawing.Size(700, 36)
$lblLaNote.Text = '按类别生成分组方案（先本地预览，再写回手机）。写回前会自动备份原布局库；Dock 拨号/信息/相机保持原位。'
$tabLauncher.Controls.Add($lblLaNote)

$btnLaPlan = New-Object System.Windows.Forms.Button
$btnLaPlan.Text = '生成并预览分组'
$btnLaPlan.Location = New-Object System.Drawing.Point(12, 56)
$btnLaPlan.Size = New-Object System.Drawing.Size(180, 28)
$tabLauncher.Controls.Add($btnLaPlan)

$btnLaWrite = New-Object System.Windows.Forms.Button
$btnLaWrite.Text = '确认写回桌面'
$btnLaWrite.Location = New-Object System.Drawing.Point(330, 56)
$btnLaWrite.Size = New-Object System.Drawing.Size(240, 28)
$btnLaWrite.BackColor = [System.Drawing.Color]::FromArgb(190, 70, 70)
$btnLaWrite.ForeColor = [System.Drawing.Color]::White
$tabLauncher.Controls.Add($btnLaWrite)

# 恢复备份布局：下拉选择历史备份库 -> 写回手机
$lblLaBackup = New-Object System.Windows.Forms.Label
$lblLaBackup.Text = '布局备份：'
$lblLaBackup.Location = New-Object System.Drawing.Point(12, 94)
$lblLaBackup.Size = New-Object System.Drawing.Size(72, 26)
$tabLauncher.Controls.Add($lblLaBackup)

$cmbLaBackup = New-Object System.Windows.Forms.ComboBox
$cmbLaBackup.Location = New-Object System.Drawing.Point(90, 92)
$cmbLaBackup.Size = New-Object System.Drawing.Size(300, 26)
$cmbLaBackup.DropDownStyle = 'DropDownList'
$tabLauncher.Controls.Add($cmbLaBackup)

$btnLaRestore = New-Object System.Windows.Forms.Button
$btnLaRestore.Text = '恢复备份布局'
$btnLaRestore.Location = New-Object System.Drawing.Point(404, 92)
$btnLaRestore.Size = New-Object System.Drawing.Size(150, 28)
$btnLaRestore.BackColor = [System.Drawing.Color]::FromArgb(60, 130, 230)
$btnLaRestore.ForeColor = [System.Drawing.Color]::White
$tabLauncher.Controls.Add($btnLaRestore)

$btnLaBackup = New-Object System.Windows.Forms.Button
$btnLaBackup.Text = '备份当前桌面'
$btnLaBackup.Location = New-Object System.Drawing.Point(564, 92)
$btnLaBackup.Size = New-Object System.Drawing.Size(130, 28)
$btnLaBackup.BackColor = [System.Drawing.Color]::FromArgb(60, 150, 90)
$btnLaBackup.ForeColor = [System.Drawing.Color]::White
$tabLauncher.Controls.Add($btnLaBackup)

# 位置快照：记录应用/文件夹位置与顺序，换机后一键摆回
$lblSnap = New-Object System.Windows.Forms.Label
$lblSnap.Text = '位置快照：'
$lblSnap.Location = New-Object System.Drawing.Point(12, 126)
$lblSnap.Size = New-Object System.Drawing.Size(72, 26)
$tabLauncher.Controls.Add($lblSnap)

$cmbSnap = New-Object System.Windows.Forms.ComboBox
$cmbSnap.Location = New-Object System.Drawing.Point(90, 124)
$cmbSnap.Size = New-Object System.Drawing.Size(230, 26)
$cmbSnap.DropDownStyle = 'DropDownList'
$tabLauncher.Controls.Add($cmbSnap)

$btnSnapRestore = New-Object System.Windows.Forms.Button
$btnSnapRestore.Text = '按快照还原'
$btnSnapRestore.Location = New-Object System.Drawing.Point(328, 122)
$btnSnapRestore.Size = New-Object System.Drawing.Size(124, 28)
$btnSnapRestore.BackColor = [System.Drawing.Color]::FromArgb(60, 130, 230)
$btnSnapRestore.ForeColor = [System.Drawing.Color]::White
$tabLauncher.Controls.Add($btnSnapRestore)

$btnSnapSave = New-Object System.Windows.Forms.Button
$btnSnapSave.Text = '学习当前布局'
$btnSnapSave.Location = New-Object System.Drawing.Point(458, 122)
$btnSnapSave.Size = New-Object System.Drawing.Size(118, 28)
$btnSnapSave.BackColor = [System.Drawing.Color]::FromArgb(60, 150, 90)
$btnSnapSave.ForeColor = [System.Drawing.Color]::White
$tabLauncher.Controls.Add($btnSnapSave)

$btnLaSaveLearned = New-Object System.Windows.Forms.Button
$btnLaSaveLearned.Text = '替换默认分组'
$btnLaSaveLearned.Location = New-Object System.Drawing.Point(582, 122)
$btnLaSaveLearned.Size = New-Object System.Drawing.Size(128, 28)
$btnLaSaveLearned.BackColor = [System.Drawing.Color]::FromArgb(150, 90, 170)
$btnLaSaveLearned.ForeColor = [System.Drawing.Color]::White
$tabLauncher.Controls.Add($btnLaSaveLearned)

# ---------- 冻结管理页控件 ----------
$script:FreezeApps = @()
$script:FreezeFiltered = @()
$script:FreezeKeyword = ''
$script:FreezeSortDesc = $true

$btnFreezeLoad = New-Object System.Windows.Forms.Button
$btnFreezeLoad.Text = '刷新全部应用'
$btnFreezeLoad.Location = New-Object System.Drawing.Point(12, 10)
$btnFreezeLoad.Size = New-Object System.Drawing.Size(140, 26)
$tabFreeze.Controls.Add($btnFreezeLoad)

$btnFreezeSort = New-Object System.Windows.Forms.Button
$btnFreezeSort.Text = '安装时间：新→旧'
$btnFreezeSort.Location = New-Object System.Drawing.Point(158, 10)
$btnFreezeSort.Size = New-Object System.Drawing.Size(160, 26)
$tabFreeze.Controls.Add($btnFreezeSort)

$lblFreezeSearch = New-Object System.Windows.Forms.Label
$lblFreezeSearch.Text = '搜索'
$lblFreezeSearch.Location = New-Object System.Drawing.Point(326, 14)
$lblFreezeSearch.Size = New-Object System.Drawing.Size(34, 20)
$tabFreeze.Controls.Add($lblFreezeSearch)

$txtFreezeSearch = New-Object System.Windows.Forms.TextBox
$txtFreezeSearch.Location = New-Object System.Drawing.Point(362, 10)
$txtFreezeSearch.Size = New-Object System.Drawing.Size(180, 26)
$tabFreeze.Controls.Add($txtFreezeSearch)

$chkFreezeAll = New-Object System.Windows.Forms.CheckBox
$chkFreezeAll.Text = '全选'
$chkFreezeAll.Location = New-Object System.Drawing.Point(556, 14)
$chkFreezeAll.Size = New-Object System.Drawing.Size(70, 20)
$tabFreeze.Controls.Add($chkFreezeAll)

$btnFreezeDisable = New-Object System.Windows.Forms.Button
$btnFreezeDisable.Text = '冻结勾选'
$btnFreezeDisable.Location = New-Object System.Drawing.Point(12, 38)
$btnFreezeDisable.Size = New-Object System.Drawing.Size(104, 28)
$btnFreezeDisable.BackColor = [System.Drawing.Color]::FromArgb(190, 70, 70)
$btnFreezeDisable.ForeColor = [System.Drawing.Color]::White
$tabFreeze.Controls.Add($btnFreezeDisable)

$btnFreezeEnable = New-Object System.Windows.Forms.Button
$btnFreezeEnable.Text = '解冻勾选'
$btnFreezeEnable.Location = New-Object System.Drawing.Point(122, 38)
$btnFreezeEnable.Size = New-Object System.Drawing.Size(104, 28)
$btnFreezeEnable.BackColor = [System.Drawing.Color]::FromArgb(60, 150, 90)
$btnFreezeEnable.ForeColor = [System.Drawing.Color]::White
$tabFreeze.Controls.Add($btnFreezeEnable)

$btnFreezeSaveProfile = New-Object System.Windows.Forms.Button
$btnFreezeSaveProfile.Text = '存为分组'
$btnFreezeSaveProfile.Location = New-Object System.Drawing.Point(232, 38)
$btnFreezeSaveProfile.Size = New-Object System.Drawing.Size(100, 28)
$tabFreeze.Controls.Add($btnFreezeSaveProfile)

$cmbFreezeProfile = New-Object System.Windows.Forms.ComboBox
$cmbFreezeProfile.Location = New-Object System.Drawing.Point(338, 38)
$cmbFreezeProfile.Size = New-Object System.Drawing.Size(150, 28)
$cmbFreezeProfile.DropDownStyle = 'DropDownList'
$tabFreeze.Controls.Add($cmbFreezeProfile)

$btnFreezeLoadProfile = New-Object System.Windows.Forms.Button
$btnFreezeLoadProfile.Text = '载入勾选'
$btnFreezeLoadProfile.Location = New-Object System.Drawing.Point(494, 38)
$btnFreezeLoadProfile.Size = New-Object System.Drawing.Size(90, 28)
$tabFreeze.Controls.Add($btnFreezeLoadProfile)

$btnFreezeExport = New-Object System.Windows.Forms.Button
$btnFreezeExport.Text = '导出清单'
$btnFreezeExport.Location = New-Object System.Drawing.Point(590, 38)
$btnFreezeExport.Size = New-Object System.Drawing.Size(90, 28)
$tabFreeze.Controls.Add($btnFreezeExport)

$btnFreezeImport = New-Object System.Windows.Forms.Button
$btnFreezeImport.Text = '导入清单'
$btnFreezeImport.Location = New-Object System.Drawing.Point(686, 38)
$btnFreezeImport.Size = New-Object System.Drawing.Size(90, 28)
$tabFreeze.Controls.Add($btnFreezeImport)

$lvFreeze = New-Object System.Windows.Forms.ListView
$lvFreeze.Location = New-Object System.Drawing.Point(12, 72)
$lvFreeze.Size = New-Object System.Drawing.Size(700, 348)
$lvFreeze.CheckBoxes = $true
$lvFreeze.View = 'Details'
$lvFreeze.FullRowSelect = $true
[void]$lvFreeze.Columns.Add('包名', 150)
[void]$lvFreeze.Columns.Add('名称', 90)
[void]$lvFreeze.Columns.Add('类型', 48)
[void]$lvFreeze.Columns.Add('分级', 74)
[void]$lvFreeze.Columns.Add('说明', 156)
[void]$lvFreeze.Columns.Add('安装时间', 104)
[void]$lvFreeze.Columns.Add('状态', 64)
$tabFreeze.Controls.Add($lvFreeze)

# 冻结页日志框压到下方 30% 高度（列表占约 70%）
$logFreeze.Location = New-Object System.Drawing.Point(12, 430)
$logFreeze.Size = New-Object System.Drawing.Size(884, 126)

$lblFreezeWarn = New-Object System.Windows.Forms.Label
$lblFreezeWarn.Text = "冻结=停用应用（不卸载，可解冻）。`n分级：可安全冻(绿)/谨慎(橙)/勿冻(红，禁止勾选)。`n勿冻桌面、电话、短信、输入法、启动器等关键项。"
$lblFreezeWarn.Location = New-Object System.Drawing.Point(722, 72)
$lblFreezeWarn.Size = New-Object System.Drawing.Size(166, 110)
# 白底上用深橙棕字并加粗，避免纯黄字看不清
$lblFreezeWarn.ForeColor = [System.Drawing.Color]::FromArgb(176, 78, 0)
$lblFreezeWarn.Font = New-Object System.Drawing.Font('Microsoft YaHei', 9, [System.Drawing.FontStyle]::Bold)
$tabFreeze.Controls.Add($lblFreezeWarn)

# ---------- 底部进度条 ----------
$bar = New-Object System.Windows.Forms.ProgressBar
$bar.Location = New-Object System.Drawing.Point(12, 628)
$bar.Size = New-Object System.Drawing.Size(908, 16)
$form.Controls.Add($bar)
# 进度条控制：-1 = 不确定进度（Marquee），0-100 = 确定进度
function Set-Bar {
    param([int]$Percent)
    if ($null -eq $bar) { return }
    if ($Percent -lt 0) { $bar.Style = 'Marquee'; return }
    if ($Percent -gt 100) { $Percent = 100 }
    if ($bar.Style -ne 'Blocks') { $bar.Style = 'Blocks' }
    $bar.Value = $Percent
    [System.Windows.Forms.Application]::DoEvents()
}

# ---------- 设备状态刷新 ----------
function Refresh-DeviceState {
    if (Test-DeviceOnline) {
        $lblDev.Text = '设备: 已连接'
        $lblDev.ForeColor = [System.Drawing.Color]::LimeGreen
        if (Test-Root) {
            $lblRoot.Text = 'Root: 已获取 (uid=0)'
            $lblRoot.ForeColor = [System.Drawing.Color]::LimeGreen
        } else {
            $lblRoot.Text = 'Root: 未获取'
            $lblRoot.ForeColor = [System.Drawing.Color]::FromArgb(176, 78, 0)
        }
    } else {
        $lblDev.Text = '设备: 未连接'
        $lblDev.ForeColor = [System.Drawing.Color]::Tomato
        $lblRoot.Text = ''
    }
}
$btnRefresh.Add_Click({ Refresh-DeviceState })

# ---------- 浏览目录 ----------
function Pick-Folder($TextBox) {
    $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
    $dlg.Description = '选择文件夹'
    if ($TextBox.Text) { $dlg.SelectedPath = $TextBox.Text }
    if ($dlg.ShowDialog() -eq 'OK') { $TextBox.Text = $dlg.SelectedPath }
}
$btnBkBrowse.Add_Click({ Pick-Folder $txtBkDir; Update-BackupColumns $txtBkDir.Text.Trim() })
$btnRsBrowse.Add_Click({ Pick-Folder $txtRsDir })

# ---------- 加载应用列表 ----------
# 备份目录索引：包名 -> @{ Count; Latest; LatestStamp; LatestVer }（同一应用多份备份取最新那份）
function Get-BackupIndex {
    param([string]$Dir)
    $idx = @{}
    if (-not $Dir -or -not (Test-Path -LiteralPath $Dir)) { return $idx }
    try { $rows = @(Get-BackupManifest $Dir) } catch { return $idx }
    foreach ($r in $rows) {
        $st = 0L; [void][int64]::TryParse([string]$r.Stamp, [ref]$st)
        if (-not $idx.ContainsKey($r.Pkg)) {
            $idx[$r.Pkg] = @{ Count = 1; Latest = $r.BackupDate; LatestStamp = $st; LatestVer = [string]$r.Version }
        } else {
            $e = $idx[$r.Pkg]; $e.Count = [int]$e.Count + 1
            if ($st -gt [int64]$e.LatestStamp) { $e.LatestStamp = $st; $e.Latest = $r.BackupDate; $e.LatestVer = [string]$r.Version }
        }
    }
    return $idx
}

# 把「上次备份 / 份数」写回备份页列表（已备份的还标出备份版本）
function Update-BackupColumns {
    param([string]$Dir)
    if ($lvApps.Columns.Count -lt 5) { return }
    $idx = Get-BackupIndex $Dir
    $lvApps.BeginUpdate()
    foreach ($it in $lvApps.Items) {
        $pkg = $it.Text
        if ($idx.ContainsKey($pkg)) {
            $e = $idx[$pkg]
            $it.SubItems[3].Text = [string]$e.Latest
            $it.SubItems[4].Text = [string]$e.Count
        } else {
            $it.SubItems[3].Text = '未备份'
            $it.SubItems[4].Text = '0'
        }
    }
    $lvApps.EndUpdate()
}

$btnLoadApps.Add_Click({
    if (-not (Test-DeviceOnline)) { [System.Windows.Forms.MessageBox]::Show('设备未连接') | Out-Null; return }
    $lvApps.Items.Clear()
    $includeSys = $chkBkSystem.Checked
    $pkgs = @(Get-ThirdPartyPackages -IncludeSystem:$includeSys)
    $meta = Get-PackageMetaBulk $pkgs
    foreach ($p in $pkgs) {
        $m = $meta[$p]
        $item = New-Object System.Windows.Forms.ListViewItem($p)
        [void]$item.SubItems.Add($m.Name)
        [void]$item.SubItems.Add($m.VN)
        [void]$item.SubItems.Add('')
        [void]$item.SubItems.Add('')
        $item.Checked = $true
        [void]$lvApps.Items.Add($item)
    }
    Update-BackupColumns $txtBkDir.Text.Trim()
    $lblBkNote.Text = "已加载 $($pkgs.Count) 个应用"
})

$chkBkAll.Add_Click({
    foreach ($it in $lvApps.Items) { $it.Checked = $chkBkAll.Checked }
})

# 勾了「只备份 APK」时缓存开关无意义，置灰；同时更新说明文字
function Update-BkModeNote {
    $chkBkExcludeCache.Enabled = -not $chkBkOnlyApk.Checked
    if ($chkBkOnlyApk.Checked) { $lblBkNote.Text = '仅安装包（不备数据）' }
    elseif ($chkBkExcludeCache.Checked) { $lblBkNote.Text = '安装包 + 数据（排除 cache）' }
    else { $lblBkNote.Text = '安装包 + 全部私有数据' }
}
$chkBkOnlyApk.Add_CheckedChanged({ Update-BkModeNote })
$chkBkExcludeCache.Add_CheckedChanged({ Update-BkModeNote })

# ---------- 后台任务执行器 ----------
# 说明：PS5.1 下裸线程/线程池里无法直接跑 PS 脚本块（无 Runspace 会闪退），
# 因此这里在 UI 线程同步执行，靠 DoEvents 即时刷新日志；执行期间禁用按钮防重复点击。
function Get-ActiveLogBox {
    switch ($tabs.SelectedIndex) { 0 { return $logBackup } 1 { return $logRestore } 2 { return $logLauncher } 3 { return $logFreeze } default { return $logLauncher } }
}
function Invoke-Background {
    param([ScriptBlock]$Job)
    if ($script:Busy) { [System.Windows.Forms.MessageBox]::Show('任务进行中，请稍候') | Out-Null; return }
    $script:Busy = $true
    $bar.Style = 'Marquee'
    $btnBackup.Enabled = $false; $btnRestore.Enabled = $false; $btnRsReport.Enabled = $false
    $btnRsPickMissing.Enabled = $false; $btnRsPickOlder.Enabled = $false
    $btnRsPickAll.Enabled = $false; $btnRsPickNone.Enabled = $false
    $btnLaPlan.Enabled = $false; $btnLaWrite.Enabled = $false
    $btnLaRestore.Enabled = $false; $cmbLaBackup.Enabled = $false; $btnLaBackup.Enabled = $false
    $btnSnapSave.Enabled = $false; $btnSnapRestore.Enabled = $false; $cmbSnap.Enabled = $false; $btnLaSaveLearned.Enabled = $false
    $btnFreezeLoad.Enabled = $false; $btnFreezeSort.Enabled = $false
    $btnFreezeDisable.Enabled = $false; $btnFreezeEnable.Enabled = $false; $chkFreezeAll.Enabled = $false
    $btnFreezeSaveProfile.Enabled = $false; $cmbFreezeProfile.Enabled = $false; $btnFreezeLoadProfile.Enabled = $false
    $btnFreezeExport.Enabled = $false; $btnFreezeImport.Enabled = $false
    [System.Windows.Forms.Application]::DoEvents()
    try {
        & $Job
    } catch {
        Append-Log ("任务失败: " + $_.Exception.Message) 'err' (Get-ActiveLogBox)
    } finally {
        $script:Busy = $false
        $bar.Style = 'Blocks'
        $bar.Value = 0
        $btnBackup.Enabled = $true; $btnRestore.Enabled = $true; $btnRsReport.Enabled = $true
        $btnRsPickMissing.Enabled = $true; $btnRsPickOlder.Enabled = $true
        $btnRsPickAll.Enabled = $true; $btnRsPickNone.Enabled = $true
        $btnLaPlan.Enabled = $true; $btnLaWrite.Enabled = $true
        $btnLaRestore.Enabled = $true; $cmbLaBackup.Enabled = $true; $btnLaBackup.Enabled = $true
        $btnSnapSave.Enabled = $true; $btnSnapRestore.Enabled = $true; $cmbSnap.Enabled = $true; $btnLaSaveLearned.Enabled = $true
        $btnFreezeLoad.Enabled = $true; $btnFreezeSort.Enabled = $true
        $btnFreezeDisable.Enabled = $true; $btnFreezeEnable.Enabled = $true; $chkFreezeAll.Enabled = $true
        $btnFreezeSaveProfile.Enabled = $true; $cmbFreezeProfile.Enabled = $true; $btnFreezeLoadProfile.Enabled = $true
        $btnFreezeExport.Enabled = $true; $btnFreezeImport.Enabled = $true
        [System.Windows.Forms.Application]::DoEvents()
    }
}

# ---------- 备份 ----------
$btnBackup.Add_Click({
    $dir = $txtBkDir.Text.Trim()
    if (-not $dir) { [System.Windows.Forms.MessageBox]::Show('请选择备份目录') | Out-Null; return }
    if ($lvApps.Items.Count -eq 0) {
        [System.Windows.Forms.MessageBox]::Show('请先点「刷新应用列表」勾选要备份的应用') | Out-Null; return
    }
    $selected = @($lvApps.Items | Where-Object { $_.Checked } | ForEach-Object { $_.Text })
    $onlyApk = $chkBkOnlyApk.Checked
    $noCache = $chkBkExcludeCache.Checked
    Invoke-Background {
        Set-Bar 0
        Start-Backup -DestDir $dir -Packages $selected -IncludeSystem:$chkBkSystem.Checked -SkipData:$onlyApk -ExcludeCache:$noCache -OnProgress { param($p) Set-Bar $p }
        Update-BackupColumns $dir
    }
})

# ---------- 恢复 ----------
# 读取备份列表：与本机已装对比，填表并自动勾选建议恢复项（未安装 / 备份更新）
$script:RsPlan = @()
$btnRsReport.Add_Click({
    $dir = $txtRsDir.Text.Trim()
    if (-not (Test-Path -LiteralPath $dir)) { [System.Windows.Forms.MessageBox]::Show('备份目录不存在') | Out-Null; return }
    if (-not (Test-DeviceOnline)) { [System.Windows.Forms.MessageBox]::Show('手机未连接，无法对比已装情况。接好 USB 后重试。') | Out-Null; return }
    Invoke-Background {
        $plan = @(Get-RestorePlan -Dir $dir -IncludeSystem:$chkRsSystem.Checked)
        $script:RsPlan = $plan
        Fill-RestoreList
        if ($plan.Count -eq 0) { Write-Log '该目录没有可恢复的备份项（!BackupInfo!*.json）' 'warn'; return }
        $miss = @($plan | Where-Object { $_.Verdict -eq '未安装' }).Count
        $older = @($plan | Where-Object { $_.Verdict -eq '备份更新' }).Count
        $newer = @($plan | Where-Object { $_.Verdict -eq '现装更新' }).Count
        $same = @($plan | Where-Object { $_.Verdict -eq '同版本' }).Count
        $noApk = @($plan | Where-Object { $_.Verdict -eq '备份缺APK' }).Count
        Write-Log ("备份清单：{0} 个应用 · 未安装 {1} · 备份更新 {2} · 同版本 {3} · 现装更新 {4} · 缺APK {5}" -f $plan.Count, $miss, $older, $same, $newer, $noApk) 'head'
        Write-Log '已按对比结果自动勾选「未安装」与「备份更新」项；已是最新版的默认不勾选。' 
    }
})

# 把对比结果填入列表，默认勾选建议恢复项（同一应用多版本只勾最新那份）
function Fill-RestoreList {
    $lvRestore.BeginUpdate()
    $lvRestore.Items.Clear()
    $seen = New-Object System.Collections.Generic.HashSet[string]
    foreach ($p in $script:RsPlan) {
        $isNewest = $seen.Add([string]$p.Pkg)
        $curText = if ($p.Installed) { if ($p.CurVN) { [string]$p.CurVN } elseif ($null -ne $p.CurVC) { "VC $($p.CurVC)" } else { '已装' } } else { '—' }
        $bkText = if ($p.Version) { [string]$p.Version } else { "VC $($p.VC)" }
        if (-not $isNewest) { $bkText += ' (旧份)' }
        $sizeText = "{0} MB" -f [math]::Round(([double]$p.ApkMB + [double]$p.DataMB), 1)
        $it = New-Object System.Windows.Forms.ListViewItem($p.Verdict)
        [void]$it.SubItems.Add([string]$p.Name)
        [void]$it.SubItems.Add([string]$p.Desc)
        [void]$it.SubItems.Add([string]$p.Pkg)
        [void]$it.SubItems.Add($bkText)
        [void]$it.SubItems.Add($curText)
        [void]$it.SubItems.Add([string]$p.BackupDate)
        [void]$it.SubItems.Add($sizeText)
        $it.Tag = $p
        $it.Checked = ([bool]$p.Suggest -and $isNewest)
        switch ($p.Verdict) {
            '未安装'     { $it.ForeColor = [System.Drawing.Color]::FromArgb(0, 110, 200) }
            '备份更新'   { $it.ForeColor = [System.Drawing.Color]::FromArgb(180, 110, 0) }
            '同版本'     { $it.ForeColor = [System.Drawing.Color]::DimGray }
            '现装更新'   { $it.ForeColor = [System.Drawing.Color]::DimGray }
            '备份缺APK'  { $it.ForeColor = [System.Drawing.Color]::Firebrick }
        }
        [void]$lvRestore.Items.Add($it)
    }
    $lvRestore.EndUpdate()
}

# 同一应用的多个备份版本互斥勾选：勾一个自动取消同包其它版本
$lvRestore.Add_ItemChecked({
    param($sender, $e)
    if (-not $e.IsChecked -or -not $e.Item) { return }
    $pkg = [string]$e.Item.Tag.Pkg
    foreach ($other in $sender.Items) {
        if ($other -ne $e.Item -and $other.Tag -and [string]$other.Tag.Pkg -eq $pkg -and $other.Checked) {
            $other.Checked = $false
        }
    }
})

# 按对比结果批量勾选（同一应用只勾最新的那一份）
function Set-RestoreChecks {
    param([string]$Mode)
    $seen = New-Object System.Collections.Generic.HashSet[string]
    foreach ($it in $lvRestore.Items) {
        if (-not $it.Tag) { continue }
        $p = $it.Tag
        $isNewest = $seen.Add([string]$p.Pkg)
        switch ($Mode) {
            'missing' { $it.Checked = ($isNewest -and $p.Verdict -eq '未安装') }
            'older'   { $it.Checked = ($isNewest -and $p.Verdict -eq '备份更新') }
            'all'     { $it.Checked = ($isNewest -and $p.Verdict -ne '备份缺APK') }
            'none'    { $it.Checked = $false }
        }
    }
}

$btnRsPickMissing.Add_Click({ Set-RestoreChecks 'missing' })
$btnRsPickOlder.Add_Click({ Set-RestoreChecks 'older' })
$btnRsPickAll.Add_Click({ Set-RestoreChecks 'all' })
$btnRsPickNone.Add_Click({ Set-RestoreChecks 'none' })

# 只恢复勾选的应用（同一应用多版本时按所选备份时间精确定位）
function Get-RestoreCheckedPkgs {
    $out = New-Object System.Collections.Generic.List[string]
    foreach ($it in $lvRestore.Items) {
        if ($it.Checked -and $it.Tag) { $out.Add(("{0}@{1}" -f $it.Tag.Pkg, $it.Tag.Row.Stamp)) }
    }
    return $out
}

$btnRestore.Add_Click({
    $dir = $txtRsDir.Text.Trim()
    if (-not (Test-Path -LiteralPath $dir)) { [System.Windows.Forms.MessageBox]::Show('备份目录不存在') | Out-Null; return }
    $pkgs = @(Get-RestoreCheckedPkgs)
    if ($pkgs.Count -eq 0) {
        [System.Windows.Forms.MessageBox]::Show('请先点「读取备份列表」并在列表里勾选要恢复的应用。') | Out-Null
        return
    }
    $mode = [int]$cmbRsMode.SelectedIndex
    $dataOnly = ($mode -eq 2)
    $modeTxt = @('安装包 + 私有数据', '只安装包（不动数据）', '只回写私有数据（保留现装 APK）')[$mode]
    if ($mode -eq 2) {
        $r2 = [System.Windows.Forms.MessageBox]::Show(
            '只恢复数据会保留手机上的现装版本，要求应用已安装；版本差得太多仍可能闪退。继续？',
            '只恢复数据', 'OKCancel', 'Warning')
        if ($r2 -ne [System.Windows.Forms.DialogResult]::OK) { return }
    }
    $r = [System.Windows.Forms.MessageBox]::Show(
        ("将恢复勾选的 {0} 个应用（{1}），期间会临时关闭 ColorOS 安装校验。确认开始？" -f $pkgs.Count, $modeTxt),
        '确认恢复', 'OKCancel', 'Warning')
    if ($r -ne [System.Windows.Forms.DialogResult]::OK) { return }
    Invoke-Background {
        Set-Bar 0
        Start-Restore -BackupDir $dir -Packages $pkgs -IncludeSystem:$chkRsSystem.Checked -RestoreData:($mode -ne 1) -SkipApk:$dataOnly -OnProgress { param($p) Set-Bar $p }
    }
})

# ---------- 桌面整理 ----------
$btnLaPlan.Add_Click({
    Invoke-Background { Set-Bar 0; Start-OrganizeLauncher -OnProgress { param($p) Set-Bar $p } }
})
$btnLaWrite.Add_Click({
    if (-not $script:LastPlanDb -or -not (Test-Path -LiteralPath $script:LastPlanDb)) {
        [System.Windows.Forms.MessageBox]::Show('请先点「生成并预览分组」生成预览库。') | Out-Null
        Invoke-Background { Set-Bar 0; Start-OrganizeLauncher -OnProgress { param($p) Set-Bar $p } }
        return
    }
    $r = [System.Windows.Forms.MessageBox]::Show(
        '将按当前分组方案重排桌面并重启桌面进程；原 launcher.db 会先自动备份。确认写回？',
        '确认写回桌面', 'OKCancel', 'Warning')
    if ($r -ne [System.Windows.Forms.DialogResult]::OK) { return }
    Invoke-Background { Set-Bar 0; Push-LauncherLayout $script:LastPlanDb -OnProgress { param($p) Set-Bar $p } }
})

# 刷新布局备份下拉列表
function Refresh-LaBackupList {
    $cmbLaBackup.Items.Clear()
    $cmbLaBackup.DisplayMember = 'Label'
    $list = @(Get-LauncherBackupList)
    foreach ($b in $list) {
        $size = [math]::Round($b.Length / 1KB, 0)
        $label = "{0}   ({1} KB)" -f $b.TimeText, $size
        $cmbLaBackup.Items.Add([pscustomobject]@{ Label = $label; FullPath = $b.FullPath }) | Out-Null
    }
    if ($cmbLaBackup.Items.Count -gt 0) { $cmbLaBackup.SelectedIndex = 0 }
}

$btnLaRestore.Add_Click({
    if ($cmbLaBackup.Items.Count -eq 0) {
        [System.Windows.Forms.MessageBox]::Show('没有可恢复的布局备份。') | Out-Null; return
    }
    if (-not $cmbLaBackup.SelectedItem) {
        [System.Windows.Forms.MessageBox]::Show('请先选择要恢复的备份布局。') | Out-Null; return
    }
    $path = $cmbLaBackup.SelectedItem.FullPath
    $r = [System.Windows.Forms.MessageBox]::Show(
        '将把所选备份布局写回手机，当前桌面会被替换（写回前会再自动备份当前库）。确认恢复？',
        '确认恢复布局备份', 'OKCancel', 'Warning')
    if ($r -ne [System.Windows.Forms.DialogResult]::OK) { return }
    Invoke-Background { Restore-LauncherBackup $path }
})

$btnLaBackup.Add_Click({
    Invoke-Background {
        Backup-LauncherLayout | Out-Null
        Refresh-LaBackupList
    }
})

# ---------- 位置快照（跨手机还原位置与顺序） ----------
function Refresh-SnapList {
    $cmbSnap.Items.Clear()
    $cmbSnap.DisplayMember = 'Label'
    $list = @(Get-LauncherSnapshotList)
    foreach ($s in $list) {
        $label = "{0}   ({1} KB)" -f $s.TimeText, [math]::Round($s.Length / 1KB, 0)
        $cmbSnap.Items.Add([pscustomobject]@{ Label = $label; FullPath = $s.FullPath; FileName = $s.FileName }) | Out-Null
    }
    if ($cmbSnap.Items.Count -gt 0) { $cmbSnap.SelectedIndex = 0 }
}

$btnSnapSave.Add_Click({
    Invoke-Background {
        Backup-LauncherSnapshot | Out-Null
        Refresh-SnapList
    }
})

# 从快照下拉项解析绝对路径（旧版引擎没填 FullPath 时按目录+文件名兜底）
function Resolve-SnapItemPath {
    param($Item)
    if (-not $Item) { return '' }
    $p = [string]$Item.FullPath
    if (-not $p -and $Item.FileName) { $p = Join-Path (Get-LauncherSnapshotDir) ([string]$Item.FileName) }
    return $p
}

$btnSnapRestore.Add_Click({
    if ($cmbSnap.Items.Count -eq 0) { [System.Windows.Forms.MessageBox]::Show('没有位置快照，请先点「学习当前布局」。') | Out-Null; return }
    if (-not $cmbSnap.SelectedItem) { [System.Windows.Forms.MessageBox]::Show('请先选择快照。') | Out-Null; return }
    $path = Resolve-SnapItemPath $cmbSnap.SelectedItem
    if (-not $path -or -not (Test-Path -LiteralPath $path)) { [System.Windows.Forms.MessageBox]::Show('快照文件不存在（可能已被删除），请重新「学习当前布局」。') | Out-Null; return }
    $r = [System.Windows.Forms.MessageBox]::Show(
        '将按所选快照把应用/文件夹位置摆回当前手机；快照里有、本机未安装的应用会跳过。确认还原？',
        '确认按快照还原', 'OKCancel', 'Warning')
    if ($r -ne [System.Windows.Forms.DialogResult]::OK) { return }
    Invoke-Background { Restore-LauncherSnapshot $path }
})

# 主动把所选快照的分组归属写为软件默认分组（覆盖 learned_plan.json）；学习快照本身不再自动写入
$btnLaSaveLearned.Add_Click({
    if ($cmbSnap.Items.Count -eq 0) { [System.Windows.Forms.MessageBox]::Show('没有位置快照，请先点「学习当前布局」。') | Out-Null; return }
    if (-not $cmbSnap.SelectedItem) { [System.Windows.Forms.MessageBox]::Show('请先选择要设为默认分组的快照。') | Out-Null; return }
    $path = Resolve-SnapItemPath $cmbSnap.SelectedItem
    if (-not $path -or -not (Test-Path -LiteralPath $path)) { [System.Windows.Forms.MessageBox]::Show('快照文件不存在（可能已被删除），请重新「学习当前布局」。') | Out-Null; return }
    $r = [System.Windows.Forms.MessageBox]::Show(
        '将把所选快照里的“应用→文件夹/根/Dock”归属写为软件默认分组，覆盖现有默认归属。之后生成分组时，命中的应用按此归属摆放。确认替换？',
        '替换默认分组', 'OKCancel', 'Warning')
    if ($r -ne [System.Windows.Forms.DialogResult]::OK) { return }
    Invoke-Background {
        $learnedPath = Save-LearnedPlanFromSnapshot $path
        Append-Log ("默认分组归属已替换: " + $learnedPath) 'ok' (Get-ActiveLogBox)
    }
})

# ---------- 冻结管理 ----------
function Get-FreezeTierText {
    param([string]$Tier)
    switch ($Tier) { 'safe' { '可安全冻' } 'caution' { '谨慎' } 'critical' { '勿冻' } default { '—' } }
}
function Get-FreezeTierColor {
    param([string]$Tier)
    switch ($Tier) {
        'safe' { [System.Drawing.Color]::FromArgb(40, 140, 70) }
        'caution' { [System.Drawing.Color]::FromArgb(190, 120, 0) }
        'critical' { [System.Drawing.Color]::FromArgb(190, 60, 60) }
        default { [System.Drawing.Color]::Gray }
    }
}
function Get-FreezeAppByPkg {
    param([string]$Pkg)
    foreach ($a in $script:FreezeApps) { if ($a.Pkg -eq $Pkg) { return $a } }
    return $null
}

function Refresh-FreezeList {
    $lvFreeze.BeginUpdate()
    try {
    $lvFreeze.Items.Clear()
    $kw = $script:FreezeKeyword.Trim().ToLower()
    foreach ($a in $script:FreezeApps) {
        if ($kw) {
            if (-not $a.Pkg.ToLower().Contains($kw) -and -not $a.Name.ToLower().Contains($kw)) { continue }
        }
        $stateText = if ($a.State -eq 'disabled') { '已冻结' } else { '启用' }
        $typeText = if ($a.IsSystem) { '系统' } else { '第三方' }
        $descText = Get-AppDesc -Pkg $a.Pkg -IsSystem $a.IsSystem
        if (-not $descText) { $descText = '—' }
        $item = New-Object System.Windows.Forms.ListViewItem($a.Pkg)
        [void]$item.SubItems.Add($a.Name)
        [void]$item.SubItems.Add($typeText)
        [void]$item.SubItems.Add((Get-FreezeTierText $a.Tier))
        [void]$item.SubItems.Add($descText)
        [void]$item.SubItems.Add($a.InstallText)
        [void]$item.SubItems.Add($stateText)
        $item.Tag = $a.Pkg
        $item.ForeColor = Get-FreezeTierColor $a.Tier
        if ($a.Tier -eq 'critical') { $item.Checked = $false }
        [void]$lvFreeze.Items.Add($item)
    }
    } finally { $lvFreeze.EndUpdate() }
}

# 刷新 Profile 下拉
function Refresh-FreezeProfileCombo {
    $cmbFreezeProfile.Items.Clear()
    foreach ($n in (Get-FreezeProfileNames)) { [void]$cmbFreezeProfile.Items.Add($n) }
    if ($cmbFreezeProfile.Items.Count -gt 0) { $cmbFreezeProfile.SelectedIndex = 0 }
}

function Load-FreezeApps {
    Append-Log '正在扫描全部应用（系统 + 第三方），一次批量读取安装信息，请稍候…' 'head' (Get-ActiveLogBox)
    $list = @(Get-SystemAppList)
    if ($script:FreezeSortDesc) { $script:FreezeApps = @($list | Sort-Object InstallText -Descending) }
    else { $script:FreezeApps = @($list | Sort-Object InstallText) }
    Refresh-FreezeList
    Refresh-FreezeProfileCombo
    $dirText = if ($script:FreezeSortDesc) { '新→旧' } else { '旧→新' }
    $sysCount = @($script:FreezeApps | Where-Object { $_.IsSystem }).Count
    $thirdCount = @($script:FreezeApps | Where-Object { -not $_.IsSystem }).Count
    $safeCount = @($script:FreezeApps | Where-Object { $_.Tier -eq 'safe' }).Count
    $cautionCount = @($script:FreezeApps | Where-Object { $_.Tier -eq 'caution' }).Count
    $critCount = @($script:FreezeApps | Where-Object { $_.Tier -eq 'critical' }).Count
    Append-Log ("应用 {0} 个（系统 {1} / 第三方 {2}）；可安全冻 {3} / 谨慎 {4} / 勿冻 {5}，已按安装时间{6}排序" -f $script:FreezeApps.Count, $sysCount, $thirdCount, $safeCount, $cautionCount, $critCount, $dirText) 'head' (Get-ActiveLogBox)
}

# 勿冻项禁止勾选（拦截勾选事件，强制取消）
$lvFreeze.Add_ItemCheck({
    $tag = [string]$_.Item.Tag
    if ($tag) {
        $app = Get-FreezeAppByPkg $tag
        if ($app -and $app.Tier -eq 'critical') { $_.NewValue = [System.Windows.Forms.CheckState]::Unchecked }
    }
})

$txtFreezeSearch.Add_TextChanged({
    $script:FreezeKeyword = $txtFreezeSearch.Text
    Refresh-FreezeList
})

$btnFreezeLoad.Add_Click({
    if (-not (Test-DeviceOnline)) { [System.Windows.Forms.MessageBox]::Show('设备未连接') | Out-Null; return }
    Invoke-Background { Load-FreezeApps }
})

$btnFreezeSort.Add_Click({
    $script:FreezeSortDesc = -not $script:FreezeSortDesc
    $btnFreezeSort.Text = if ($script:FreezeSortDesc) { '安装时间：新→旧' } else { '安装时间：旧→新' }
    if ($script:FreezeApps.Count -gt 0) {
        if ($script:FreezeSortDesc) { $script:FreezeApps = @($script:FreezeApps | Sort-Object InstallText -Descending) }
        else { $script:FreezeApps = @($script:FreezeApps | Sort-Object InstallText) }
        Refresh-FreezeList
    }
})

function Get-CheckedFreezeApps {
    $list = New-Object System.Collections.Generic.List[object]
    foreach ($it in $lvFreeze.Items) {
        if ($it.Checked) {
            $app = Get-FreezeAppByPkg ([string]$it.Tag)
            if ($app) { $list.Add($app) }
        }
    }
    return $list.ToArray()
}

# 冻结/解冻后只在本地刷新状态，不重新全量扫描；需要校正时点「刷新全部应用」
function Set-FreezeLocalState {
    param([string[]]$Pkgs, [string]$State)
    foreach ($a in $script:FreezeApps) {
        if ($Pkgs -contains $a.Pkg) { $a.State = $State }
    }
    Refresh-FreezeList
}

$chkFreezeAll.Add_Click({
    foreach ($it in $lvFreeze.Items) {
        $app = Get-FreezeAppByPkg ([string]$it.Tag)
        if ($app -and $app.Tier -eq 'critical') { $it.Checked = $false }
        else { $it.Checked = $chkFreezeAll.Checked }
    }
})

$btnFreezeDisable.Add_Click({
    $sel = @(Get-CheckedFreezeApps | ForEach-Object { $_.Pkg })
    if ($sel.Count -eq 0) { [System.Windows.Forms.MessageBox]::Show('请先勾选要冻结的应用。') | Out-Null; return }
    $r = [System.Windows.Forms.MessageBox]::Show(
        "将冻结 $($sel.Count) 个应用（勿冻项已自动排除）。冻结桌面、电话、短信、输入法等关键系统项可能导致故障。确认冻结？",
        '确认冻结应用', 'OKCancel', 'Warning')
    if ($r -ne [System.Windows.Forms.DialogResult]::OK) { return }
    Invoke-Background {
        Set-Bar 0
        $n = 0
        foreach ($p in $sel) {
            $n++
            Set-Bar ([int](100 * ($n - 1) / [Math]::Max($sel.Count, 1)))
            $out = Disable-App $p
            Append-Log ("冻结 {0}: {1}" -f $p, $out) 'info' (Get-ActiveLogBox)
        }
        Set-FreezeLocalState $sel 'disabled'
        Set-Bar 100
        Append-Log ("冻结完成 {0} 个" -f $sel.Count) 'ok' (Get-ActiveLogBox)
    }
})

$btnFreezeEnable.Add_Click({
    $sel = @(Get-CheckedFreezeApps | ForEach-Object { $_.Pkg })
    if ($sel.Count -eq 0) { [System.Windows.Forms.MessageBox]::Show('请先勾选要解冻的应用。') | Out-Null; return }
    Invoke-Background {
        Set-Bar 0
        $n = 0
        foreach ($p in $sel) {
            $n++
            Set-Bar ([int](100 * ($n - 1) / [Math]::Max($sel.Count, 1)))
            $out = Enable-App $p
            Append-Log ("解冻 {0}: {1}" -f $p, $out) 'info' (Get-ActiveLogBox)
        }
        Set-FreezeLocalState $sel 'enabled'
        Set-Bar 100
        Append-Log ("解冻完成 {0} 个" -f $sel.Count) 'ok' (Get-ActiveLogBox)
    }
})

$btnFreezeSaveProfile.Add_Click({
    $apps = Get-CheckedFreezeApps
    if ($apps.Count -eq 0) { [System.Windows.Forms.MessageBox]::Show('请先勾选要存入分组的应用。') | Out-Null; return }
    Add-Type -AssemblyName Microsoft.VisualBasic
    $name = [Microsoft.VisualBasic.Interaction]::InputBox('输入分组名称：', '存为分组', '我的分组')
    if (-not $name.Trim()) { return }
    $file = Save-FreezeProfile -Name $name -Apps $apps
    Refresh-FreezeProfileCombo
    Append-Log ("分组已保存: {0}（{1} 个应用）" -f $file, $apps.Count) 'ok' (Get-ActiveLogBox)
})

$btnFreezeLoadProfile.Add_Click({
    if (-not $cmbFreezeProfile.SelectedItem) { [System.Windows.Forms.MessageBox]::Show('请先选择一个分组。') | Out-Null; return }
    $pkgs = Read-FreezeProfile ([string]$cmbFreezeProfile.SelectedItem)
    if ($pkgs.Count -eq 0) { return }
    foreach ($it in $lvFreeze.Items) { $it.Checked = $false }
    $hit = 0
    foreach ($it in $lvFreeze.Items) {
        if ($pkgs -contains [string]$it.Tag) {
            $app = Get-FreezeAppByPkg ([string]$it.Tag)
            if ($app -and $app.Tier -ne 'critical') { $it.Checked = $true; $hit++ }
        }
    }
    Append-Log ("已载入分组 {0}，匹配勾选 {1} 个" -f $cmbFreezeProfile.SelectedItem, $hit) 'info' (Get-ActiveLogBox)
})

$btnFreezeExport.Add_Click({
    if ($script:FreezeApps.Count -eq 0) { [System.Windows.Forms.MessageBox]::Show('请先刷新应用列表。') | Out-Null; return }
    Add-Type -AssemblyName Microsoft.VisualBasic
    $name = [Microsoft.VisualBasic.Interaction]::InputBox('清单文件名：', '导出清单', '冻结清单')
    if (-not $name.Trim()) { return }
    $files = Export-FreezeList -Apps $script:FreezeApps -FileName $name
    Append-Log ("清单已导出: " + ($files -join ' ; ')) 'ok' (Get-ActiveLogBox)
})

$btnFreezeImport.Add_Click({
    if ($script:FreezeApps.Count -eq 0) { [System.Windows.Forms.MessageBox]::Show('请先刷新应用列表。') | Out-Null; return }
    $dlg = New-Object System.Windows.Forms.OpenFileDialog
    $dlg.Filter = '清单文件|*.json;*.txt'
    if ($dlg.ShowDialog() -ne [System.Windows.Forms.DialogResult]::OK) { return }
    $pkgs = Import-FreezeList $dlg.FileName
    if ($pkgs.Count -eq 0) { [System.Windows.Forms.MessageBox]::Show('清单里未识别到应用包名。') | Out-Null; return }
    foreach ($it in $lvFreeze.Items) { $it.Checked = $false }
    $hit = 0
    foreach ($it in $lvFreeze.Items) {
        if ($pkgs -contains [string]$it.Tag) {
            $app = Get-FreezeAppByPkg ([string]$it.Tag)
            if ($app -and $app.Tier -ne 'critical') { $it.Checked = $true; $hit++ }
        }
    }
    Append-Log ("导入清单 {0} 个包，本机匹配勾选 {1} 个" -f $pkgs.Count, $hit) 'ok' (Get-ActiveLogBox)
})

# ---------- 启动 ----------
Refresh-DeviceState
Refresh-LaBackupList
Refresh-SnapList
[void]$form.ShowDialog()
