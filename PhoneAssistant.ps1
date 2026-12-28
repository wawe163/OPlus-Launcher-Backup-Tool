# =====================================================================
# 手机助手 PhoneAssistant —— 备份 / 恢复 / 桌面整理（Windows 端）
# 启动：同目录 `启动助手.bat`（自动绕过执行策略）
# 依赖：adb（PATH）、本机 tar(bsdtar, libzstd)；手机需 root + USB 调试
#
# Copyright (C) 2026 weiwei牛
# This program is free software: you can redistribute it and/or modify
# it under the terms of the GNU General Public License as published by
# the Free Software Foundation, either version 3 of the License, or
# (at your option) any later version. See LICENSE for details.
# =====================================================================

$ErrorActionPreference = 'Stop'
$rootDir = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $rootDir 'engine\Engine.ps1')

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

# ---------- 全局状态 ----------
$script:Busy = $false
# 备份落点：默认工具目录下的「备份」文件夹，可在界面浏览修改
$script:BackupDir = Join-Path $rootDir '备份'
# 恢复源目录：默认与备份落点相同，可在界面浏览选择其他已有备份目录
function Resolve-RestoreDir {
    $candidate = Join-Path $rootDir '备份'
    if (Test-Path -LiteralPath $candidate) { return $candidate }
    return $candidate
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
[void]$tabs.TabPages.AddRange(@($tabBackup, $tabRestore, $tabLauncher))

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
$tabBackup.Controls.Add($logBackup)
$tabRestore.Controls.Add($logRestore)
$tabLauncher.Controls.Add($logLauncher)

# 日志回写：当前日志框随活动标签页切换；$script:ActiveLog 指向当前框
function Append-Log {
    param([string]$Msg, [string]$Level, $Box)
    $color = switch ($Level) { 'ok' { [System.Drawing.Color]::LimeGreen } 'warn' { [System.Drawing.Color]::Yellow } 'err' { [System.Drawing.Color]::Tomato } 'head' { [System.Drawing.Color]::DeepSkyBlue } default { [System.Drawing.Color]::Gainsboro } }
    $Box.SelectionColor = $color
    $Box.AppendText($Msg + "`r`n")
    $Box.ScrollToCaret()
    [System.Windows.Forms.Application]::DoEvents()
}

# 引擎日志委托：按活动标签页写入对应日志框
$script:LogAction = {
    param([string]$Msg, [string]$Level)
    $target = switch ($tabs.SelectedIndex) { 0 { $logBackup } 1 { $logRestore } default { $logLauncher } }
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
$lvApps.Size = New-Object System.Drawing.Size(706, 92)
$lvApps.CheckBoxes = $true
$lvApps.View = 'Details'
$lvApps.FullRowSelect = $true
[void]$lvApps.Columns.Add('包名', 360)
[void]$lvApps.Columns.Add('名称', 180)
[void]$lvApps.Columns.Add('版本', 150)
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

$btnBackup = New-Object System.Windows.Forms.Button
$btnBackup.Text = '开始备份'
$btnBackup.Location = New-Object System.Drawing.Point(730, 112)
$btnBackup.Size = New-Object System.Drawing.Size(166, 28)
$btnBackup.BackColor = [System.Drawing.Color]::FromArgb(60, 130, 230)
$btnBackup.ForeColor = [System.Drawing.Color]::White
$tabBackup.Controls.Add($btnBackup)

$lblBkNote = New-Object System.Windows.Forms.Label
$lblBkNote.Text = '含安装包 + 私有数据'
$lblBkNote.Location = New-Object System.Drawing.Point(12, 116)
$lblBkNote.Size = New-Object System.Drawing.Size(200, 20)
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

$chkRsData = New-Object System.Windows.Forms.CheckBox
$chkRsData.Text = '恢复私有数据（需 Root）'
$chkRsData.Checked = $true
$chkRsData.Location = New-Object System.Drawing.Point(78, 46)
$chkRsData.Size = New-Object System.Drawing.Size(180, 20)
$tabRestore.Controls.Add($chkRsData)

$chkRsSystem = New-Object System.Windows.Forms.CheckBox
$chkRsSystem.Text = '包含系统/厂商包'
$chkRsSystem.Location = New-Object System.Drawing.Point(270, 46)
$chkRsSystem.Size = New-Object System.Drawing.Size(150, 20)
$tabRestore.Controls.Add($chkRsSystem)

$btnRsReport = New-Object System.Windows.Forms.Button
$btnRsReport.Text = '读取备份日志'
$btnRsReport.Location = New-Object System.Drawing.Point(430, 42)
$btnRsReport.Size = New-Object System.Drawing.Size(110, 28)
$tabRestore.Controls.Add($btnRsReport)

$btnRestore = New-Object System.Windows.Forms.Button
$btnRestore.Text = '开始恢复'
$btnRestore.Location = New-Object System.Drawing.Point(648, 42)
$btnRestore.Size = New-Object System.Drawing.Size(166, 28)
$btnRestore.BackColor = [System.Drawing.Color]::FromArgb(60, 130, 230)
$btnRestore.ForeColor = [System.Drawing.Color]::White
$tabRestore.Controls.Add($btnRestore)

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

# ---------- 底部进度条 ----------
$bar = New-Object System.Windows.Forms.ProgressBar
$bar.Location = New-Object System.Drawing.Point(12, 628)
$bar.Size = New-Object System.Drawing.Size(908, 16)
$form.Controls.Add($bar)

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
            $lblRoot.ForeColor = [System.Drawing.Color]::Yellow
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
$btnBkBrowse.Add_Click({ Pick-Folder $txtBkDir })
$btnRsBrowse.Add_Click({ Pick-Folder $txtRsDir })

# ---------- 加载应用列表 ----------
$btnLoadApps.Add_Click({
    if (-not (Test-DeviceOnline)) { [System.Windows.Forms.MessageBox]::Show('设备未连接') | Out-Null; return }
    $lvApps.Items.Clear()
    $includeSys = $chkBkSystem.Checked
    $pkgs = @(Get-ThirdPartyPackages -IncludeSystem:$includeSys)
    foreach ($p in $pkgs) {
        $meta = Get-PackageMeta $p
        $item = New-Object System.Windows.Forms.ListViewItem($p)
        [void]$item.SubItems.Add($meta.Name)
        [void]$item.SubItems.Add($meta.VN)
        $item.Checked = $true
        [void]$lvApps.Items.Add($item)
    }
    $lblLaNote.Text = "已加载 $($pkgs.Count) 个应用"
})

$chkBkAll.Add_Click({
    foreach ($it in $lvApps.Items) { $it.Checked = $chkBkAll.Checked }
})

# ---------- 后台任务执行器 ----------
# 说明：PS5.1 下裸线程/线程池里无法直接跑 PS 脚本块（无 Runspace 会闪退），
# 因此这里在 UI 线程同步执行，靠 DoEvents 即时刷新日志；执行期间禁用按钮防重复点击。
function Get-ActiveLogBox {
    switch ($tabs.SelectedIndex) { 0 { return $logBackup } 1 { return $logRestore } default { return $logLauncher } }
}
function Invoke-Background {
    param([ScriptBlock]$Job)
    if ($script:Busy) { [System.Windows.Forms.MessageBox]::Show('任务进行中，请稍候') | Out-Null; return }
    $script:Busy = $true
    $bar.Style = 'Marquee'
    $btnBackup.Enabled = $false; $btnRestore.Enabled = $false; $btnRsReport.Enabled = $false
    $btnLaPlan.Enabled = $false; $btnLaWrite.Enabled = $false
    $btnLaRestore.Enabled = $false; $cmbLaBackup.Enabled = $false; $btnLaBackup.Enabled = $false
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
        $btnLaPlan.Enabled = $true; $btnLaWrite.Enabled = $true
        $btnLaRestore.Enabled = $true; $cmbLaBackup.Enabled = $true; $btnLaBackup.Enabled = $true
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
    Invoke-Background {
        Start-Backup -DestDir $dir -Packages $selected -IncludeSystem:$chkBkSystem.Checked
    }
})

# ---------- 恢复 ----------
$btnRsReport.Add_Click({
    $dir = $txtRsDir.Text.Trim()
    if (-not (Test-Path -LiteralPath $dir)) { [System.Windows.Forms.MessageBox]::Show('备份目录不存在') | Out-Null; return }
    Write-BackupReport $dir
})

$btnRestore.Add_Click({
    $dir = $txtRsDir.Text.Trim()
    if (-not (Test-Path -LiteralPath $dir)) { [System.Windows.Forms.MessageBox]::Show('备份目录不存在') | Out-Null; return }
    Invoke-Background {
        Start-Restore -BackupDir $dir -IncludeSystem:$chkRsSystem.Checked -RestoreData:$chkRsData.Checked
    }
})

# ---------- 桌面整理 ----------
$btnLaPlan.Add_Click({
    Invoke-Background { Start-OrganizeLauncher }
})
$btnLaWrite.Add_Click({
    if (-not $script:LastPlanDb -or -not (Test-Path -LiteralPath $script:LastPlanDb)) {
        [System.Windows.Forms.MessageBox]::Show('请先点「生成并预览分组」生成预览库。') | Out-Null
        Invoke-Background { Start-OrganizeLauncher }
        return
    }
    $r = [System.Windows.Forms.MessageBox]::Show(
        '将按当前分组方案重排桌面并重启桌面进程；原 launcher.db 会先自动备份。确认写回？',
        '确认写回桌面', 'OKCancel', 'Warning')
    if ($r -ne [System.Windows.Forms.DialogResult]::OK) { return }
    Invoke-Background { Push-LauncherLayout $script:LastPlanDb }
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

# ---------- 启动 ----------
Refresh-DeviceState
Refresh-LaBackupList
[void]$form.ShowDialog()
