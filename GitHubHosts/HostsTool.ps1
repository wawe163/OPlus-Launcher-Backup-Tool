# =====================================================================
# GitHub hosts 连接工具 —— 一键配置 / 一键恢复 hosts、刷新 DNS、连通测试
# 启动：同目录 `启动.bat`（自动绕过执行策略）
# 仅改写本机 hosts 中由本工具管理的段落，不影响其它条目。
#
# Copyright (C) 2026 weiwei牛
# This program is free software: you can redistribute it and/or modify
# it under the terms of the GNU General Public License as published by
# the Free Software Foundation, either version 3 of the License, or
# (at your option) any later version. See LICENSE for details.
# =====================================================================

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

# ---------- 路径与常量 ----------
$script:HostsPath = Join-Path $env:SystemRoot 'System32\drivers\etc\hosts'
$script:BackupDir = Join-Path $PSScriptRoot 'hosts_backup'
$script:MarkStart = '# >>> GitHub hosts 工具开始（HostsTool 管理，勿手改本段）<<<'
$script:MarkEnd   = '# <<< GitHub hosts 工具结束 <<<'

# 内置默认域名 -> IP（本机实测稳定节点；可在界面文本框里修改）
$script:DefaultEntries = @(
    [pscustomobject]@{ Host = 'github.com';          IP = '20.169.109.160' }
    [pscustomobject]@{ Host = 'api.github.com';      IP = '20.205.243.168' }
    [pscustomobject]@{ Host = 'codeload.github.com'; IP = '20.6.7.16' }
)

# ---------- 基础函数 ----------
function Test-IsAdmin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $prin = New-Object Security.Principal.WindowsPrincipal($id)
    return $prin.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Read-HostFile {
    if (-not (Test-Path $script:HostsPath)) { return @() }
    return @(Get-Content $script:HostsPath -Encoding UTF8)
}

function Test-HasToolSection {
    $lines = Read-HostFile
    return [bool]($lines -contains $script:MarkStart)
}

# 备份当前 hosts（最多保留 10 份），返回备份路径
function Backup-Hosts {
    if (-not (Test-Path $script:BackupDir)) { New-Item -ItemType Directory -Force $script:BackupDir | Out-Null }
    $stamp = [DateTimeOffset]::Now.ToString('yyyyMMdd_HHmmss')
    $bak = Join-Path $script:BackupDir ("hosts_{0}" -f $stamp)
    Copy-Item $script:HostsPath $bak -Force
    Get-ChildItem $script:BackupDir -Filter 'hosts_*' -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending | Select-Object -Skip 10 | Remove-Item -Force
    return $bak
}

# 从行数组中移除本工具管理的段落
function Remove-ToolSection {
    param([string[]]$Lines)
    $out = New-Object System.Collections.Generic.List[string]
    $in = $false
    foreach ($ln in $Lines) {
        if ($ln -eq $script:MarkStart) { $in = $true; continue }
        if ($ln -eq $script:MarkEnd)   { $in = $false; continue }
        if (-not $in) { $out.Add($ln) }
    }
    return $out
}

# 解析界面文本框（每行 `域名 = IP`）
function Parse-HostTable {
    param([string]$Text)
    $list = New-Object System.Collections.Generic.List[object]
    foreach ($raw in ($Text -split "`r?`n")) {
        $line = $raw.Trim()
        if (-not $line -or $line.StartsWith('#')) { continue }
        $parts = $line -split '='
        if ($parts.Count -eq 2) {
            $h = $parts[0].Trim(); $ip = $parts[1].Trim()
            if ($h -and $ip) { $list.Add([pscustomobject]@{ Host = $h; IP = $ip }) }
        }
    }
    return $list
}

function Build-Section {
    param($Entries)
    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add($script:MarkStart)
    foreach ($e in $Entries) { $lines.Add(("{0}  {1}" -f $e.IP, $e.Host)) }
    $lines.Add($script:MarkEnd)
    return $lines
}

# 写入（先备份，再替换工具段）
function Apply-Hosts {
    param($Entries)
    $bak = Backup-Hosts
    $lines = Read-HostFile
    $clean = Remove-ToolSection $lines
    $section = Build-Section $Entries
    $new = @($clean) + @('') + @($section)
    [IO.File]::WriteAllLines($script:HostsPath, $new, [Text.UTF8Encoding]::new($false))
    return $bak
}

# 恢复：优先用最新备份整体还原；无备份则仅移除工具段
function Restore-Hosts {
    $latest = Get-ChildItem $script:BackupDir -Filter 'hosts_*' -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if ($latest) {
        Copy-Item $latest.FullName $script:HostsPath -Force
        return $latest.FullName
    }
    $lines = Read-HostFile
    $clean = Remove-ToolSection $lines
    [IO.File]::WriteAllLines($script:HostsPath, $clean, [Text.UTF8Encoding]::new($false))
    return $null
}

function Invoke-FlushDns {
    $p = Start-Process ipconfig -ArgumentList '/flushdns' -NoNewWindow -Wait -PassThru
    return $p.ExitCode
}

function Test-GitHub {
    param($Entries)
    $res = New-Object System.Collections.Generic.List[object]
    foreach ($e in $Entries) {
        $u = 'https://' + $e.Host
        $r = & curl.exe -s -o NUL -w "%{http_code} %{time_total}s" --max-time 8 $u 2>&1 | Out-String
        $res.Add([pscustomobject]@{ Host = $e.Host; Result = $r.Trim() })
    }
    return $res
}

# ---------- 界面 ----------
$form = New-Object System.Windows.Forms.Form
$form.Text = 'GitHub hosts 连接工具'
$form.Size = New-Object System.Drawing.Size(720, 560)
$form.StartPosition = 'CenterScreen'
$form.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)

$lblState = New-Object System.Windows.Forms.Label
$lblState.Location = New-Object System.Drawing.Point(12, 12)
$lblState.Size = New-Object System.Drawing.Size(680, 20)
$form.Controls.Add($lblState)

$lblTable = New-Object System.Windows.Forms.Label
$lblTable.Location = New-Object System.Drawing.Point(12, 42)
$lblTable.Size = New-Object System.Drawing.Size(680, 18)
$lblTable.Text = '域名 = IP（可修改，每行一条；空行与 # 注释忽略）'
$form.Controls.Add($lblTable)

$txtTable = New-Object System.Windows.Forms.TextBox
$txtTable.Location = New-Object System.Drawing.Point(12, 62)
$txtTable.Size = New-Object System.Drawing.Size(680, 62)
$txtTable.Multiline = $true
$txtTable.ScrollBars = 'Vertical'
$txtTable.Font = New-Object System.Drawing.Font('Consolas', 9)
$txtTable.Text = ($script:DefaultEntries | ForEach-Object { "$($_.Host) = $($_.IP)" }) -join "`r`n"
$form.Controls.Add($txtTable)

$btnApply = New-Object System.Windows.Forms.Button
$btnApply.Text = '一键配置 GitHub hosts'
$btnApply.Location = New-Object System.Drawing.Point(12, 134)
$btnApply.Size = New-Object System.Drawing.Size(170, 30)
$form.Controls.Add($btnApply)

$btnRestore = New-Object System.Windows.Forms.Button
$btnRestore.Text = '一键恢复 hosts'
$btnRestore.Location = New-Object System.Drawing.Point(192, 134)
$btnRestore.Size = New-Object System.Drawing.Size(150, 30)
$form.Controls.Add($btnRestore)

$btnFlush = New-Object System.Windows.Forms.Button
$btnFlush.Text = '刷新 DNS 缓存'
$btnFlush.Location = New-Object System.Drawing.Point(352, 134)
$btnFlush.Size = New-Object System.Drawing.Size(130, 30)
$form.Controls.Add($btnFlush)

$btnTest = New-Object System.Windows.Forms.Button
$btnTest.Text = '测试 GitHub 连通'
$btnTest.Location = New-Object System.Drawing.Point(492, 134)
$btnTest.Size = New-Object System.Drawing.Size(130, 30)
$form.Controls.Add($btnTest)

$log = New-Object System.Windows.Forms.RichTextBox
$log.Location = New-Object System.Drawing.Point(12, 176)
$log.Size = New-Object System.Drawing.Size(680, 340)
$log.ReadOnly = $true
$log.Font = New-Object System.Drawing.Font('Consolas', 9)
$form.Controls.Add($log)

function Add-Log {
    param([string]$Msg, [string]$Color = 'Gray')
    $log.SelectionColor = [System.Drawing.Color]::FromName($Color)
    $log.AppendText($Msg + "`r`n")
    [System.Windows.Forms.Application]::DoEvents()
}

function Refresh-State {
    $admin = Test-IsAdmin
    $has = Test-HasToolSection
    $adminTxt = if ($admin) { '管理员' } else { '普通身份（写 hosts 可能被拦截）' }
    $hasTxt = if ($has) { '已包含 GitHub 段' } else { '未包含 GitHub 段' }
    $lblState.Text = "身份: $adminTxt    |    状态: $hasTxt"
}

# ---------- 事件 ----------
$btnApply.Add_Click({
    try {
        $entries = Parse-HostTable $txtTable.Text
        if ($entries.Count -eq 0) { Add-Log '未解析到有效域名条目。' 'Red'; return }
        $bak = Apply-Hosts $entries
        Add-Log "已备份原 hosts: $bak" 'Green'
        Add-Log "已写入 $($entries.Count) 条 GitHub 记录。" 'Green'
        Invoke-FlushDns | Out-Null
        Add-Log 'DNS 缓存已刷新。' 'Green'
        Refresh-State
    } catch {
        Add-Log "配置失败: $($_.Exception.Message)" 'Red'
        Add-Log '若为权限拒绝，请右键启动.bat 选择“以管理员身份运行”。' 'Yellow'
    }
})

$btnRestore.Add_Click({
    try {
        $from = Restore-Hosts
        if ($from) { Add-Log "已从备份还原: $from" 'Green' }
        else { Add-Log '无备份，已移除本工具管理的 hosts 段。' 'Green' }
        Invoke-FlushDns | Out-Null
        Add-Log 'DNS 缓存已刷新。' 'Green'
        Refresh-State
    } catch {
        Add-Log "恢复失败: $($_.Exception.Message)" 'Red'
        Add-Log '若为权限拒绝，请右键启动.bat 选择“以管理员身份运行”。' 'Yellow'
    }
})

$btnFlush.Add_Click({
    try {
        $code = Invoke-FlushDns
        if ($code -eq 0) { Add-Log 'DNS 缓存已刷新。' 'Green' }
        else { Add-Log "刷新 DNS 返回码 $code（可能需要管理员权限）。" 'Yellow' }
    } catch { Add-Log "刷新失败: $($_.Exception.Message)" 'Red' }
})

$btnTest.Add_Click({
    try {
        $entries = Parse-HostTable $txtTable.Text
        Add-Log '开始测试连通...' 'Gray'
        $res = Test-GitHub $entries
        foreach ($r in $res) {
            $ok = $r.Result -match '^200|^301|^302'
            $color = if ($ok) { 'Green' } else { 'Red' }
            Add-Log ("  {0,-22} {1}" -f $r.Host, $r.Result) $color
        }
    } catch { Add-Log "测试失败: $($_.Exception.Message)" 'Red' }
})

Refresh-State
[void]$form.ShowDialog()
