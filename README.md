# 手机助手 · OPlus Root 应用备份 / 恢复 + 桌面分组整理

面向 **OPPO / OnePlus（ColorOS / 氧 OS）带 Root 的安卓设备** 的双端工具：**Windows 桌面端** 负责批量备份 / 恢复与离线整理桌面分组，**手机端 KernelSU WebUI 模块（weiwei-froze）** 脱离电脑即可冻结应用、备份与恢复。已在 OnePlus 13T（Android 17 / ColorOS 17，KernelSU Root）上验证。

> 本项目按 **GPL-3.0-or-later** 协议开源，修改与再分发须同样开源并保留版权声明。详见 [LICENSE](LICENSE)。

**作者：weiwei牛**　·　PC 端说明：[使用说明.md](使用说明.md)　·　手机端刷入包：`ksu-module/weiwei-froze-v1.2.0.zip`

---

## 一、功能概览

### PC 端（Windows · PowerShell WinForms）

**1. 应用备份（需 Root）**
- 逐包导出 base + splits 安装包，并打包三类私有数据：`user`（`/data/user/0/<包名>`）、`user_de`（`/data/user_de/0/<包名>`）、`data`（`/data/media/0/Android/data/<包名>`），归档为 `<时间戳>-<类型>.tar.zst`，元信息写入 `!BackupInfo!<包名>.json`（同包保留最近 3 份记录）。
- **备份体积控制**：`只备份 APK（不备数据）`、`排除缓存（cache / code_cache / *.clog）`（默认勾选）。
- **上次备份 / 份数**列：直接看出每个应用最近备份时间与已有份数。
- 备份流程**不在 Windows 上解包**：手机端普通 tar → 电脑端 Python 流式重压成 `tar.zst`，中文 / emoji / 异常字符文件名原样保留，不会乱码或解压失败。

**2. 应用恢复（钛备份式对比清单）**
- 「读取备份列表」：本地清单 + 手机现装版本对比，列出 **对比结论 / 应用 / 中文说明 / 包名 / 备份版本 / 现装版本 / 备份日期 / 大小**。
- 结论分档：`未安装`、`备份更新`（默认勾选，建议恢复）、`同版本`、`现装更新`（默认不勾）、`备份缺APK`；支持批量勾选（勾选未安装 / 勾选备份更新 / 全选 / 取消全选）。
- 多版本回滚：同一应用多份备份分行列出（新→旧），勾选互斥，可精确回滚旧版。
- 会话式安装 APK（`pm install-create/write/commit`），现装版本 ≥ 备份版本则只还原数据；恢复前临时禁用并随后恢复 ColorOS 安装校验 / 安全管家。
- 私有数据回写走「zst → tar.gz（电脑端只换壳不解包）→ 推到手机 → 手机端 tar 解包 → chown / restorecon」，中文文件名原样保留。

**3. 桌面整理（需 Root）**
- 读取 `launcher.db`（`/data/user_de/0/com.android.launcher/databases/launcher.db`），按规则生成分组方案，本地预览确认后再写回；写回前自动备份原库。
- 内置 18 个分类文件夹，并按固定优先级排列：社交、视频、购物、音乐、出行、阅读学习、金融、办公、摄影 … 工具 / 玩机 / 其他在后。
- 文件夹内按综合分排序：本机使用频次（UsageStats，权重 0.6）+ 内置流行度档位（近似下载量 / 用户量，权重 0.4）。
- **位置快照 / 换机还原**：「学习当前布局」把每个应用 / 文件夹所在屏、格位、顺序存成与机型无关的快照；新机装好同款应用后可「按快照还原」摆回原位。
- **默认分组归属**：「学习当前布局」只存快照、不改默认分组；确认后点「替换默认分组」才会把快照归属写进 `learned_plan.json`；「生成并预览分组」即按该归属与顺序摆放。
- 支持手动备份桌面布局、从历史布局库一键回滚。

**4. 冻结管理（需 Root）**
- 一次全量 `dumpsys package` 本地解析 800+ 应用（安装时间 / 名称），列出包名、名称、类型、分级、中文用途说明、安装时间、状态；支持按名称 / 包名搜索、按安装时间或名称排序。
- 三档分级：`可安全冻`（绿）/ `谨慎`（橙）/ `勿冻`（红，禁选，全选自动跳过）。
- 批量冻结 / 解冻（`pm disable-user` / `pm enable`），操作后只刷新本地状态不再全量重扫。
- 分组 Profile 保存 / 载入、冻结清单 JSON+TXT 导入导出。

### 手机端 KernelSU WebUI 模块（`ksu-module/weiwei-froze`，v1.2.0）

不驻留后台的 KSU 模块，管理器里打开 WebUI 即可（原生图标 `ksu://icon/<包名>`）：

- **冻结管理**：全量应用（系统 + 第三方）本地解析、原生图标、三档分级、搜索、安装时间排序、中文用途说明、批量冻结 / 解冻（一次 shell 批量执行）、分组 Profile、清单导入导出。
- **应用备份**：APK + 三类私有数据 `.tar.gz`（手机无 zstd；`tar -cf - … | gzip -1` 速度优先，实测 121MB 数据 5s→2s、包大约 6%，tar 失败因 pipefail 不会留半截包），落点 `/storage/emulated/0/backup/<时间戳>/<包名>/`；工具栏 `只备 APK`、`排除缓存`（默认勾选）两个开关，tar 层级真正剔除 `cache/`、`code_cache/`、`*.clog`。
- **应用恢复**：按备份时间戳读取，对比现装版本给出三档建议（`未安装`、`备份更新` 默认勾选；`同版本`、`现装更新` 置灰不勾），每行同时显示备份版本与现装版本；会话式安装 APK + 回写数据（force-stop → 解包 → chown → restorecon），开始前禁用、结束后恢复 ColorOS 校验 / 安全管家。
- **性能**：一次全量 `dumpsys package` 解析并全局缓存复用（安装时间 + versionCode / versionName）；恢复页一次 shell 读完所有 `meta.json`；冻结 / 解冻与管家开关批量执行；列表 Fragment 渲染。
- **桌面整理**：直接改 ColorOS 桌面库（`/data/user_de/0/<桌面包>/databases/launcher.db` 的 `singledesktopitems` 表），按 18 类建文件夹并固定排序（社交 → 视频 → 购物 → 音乐 → 出行 → 阅读学习 → 金融 → 办公 → 摄影 → 网络加速 → 游戏 → 应用市场 → 文件下载 → 家电遥控 → 设备检测 → 日常工具 → 玩机调试 → 其他），文件夹内按流行度 + 应用名排序；根图标 4×6 紧凑重排压缩页数；Dock、部件、卡片一律不动。流程强制：环境自检 → 读取当前桌面 → 生成并预览 → 应用（先自动备份 `launcherdb-<时间>.db` 到 `内部存储/backup`，再停桌面进程、写库、`integrity_check`、`chown`/`restorecon`/`chmod`）→ 不满意一键回滚。
  - 前提：手机上有可执行的 `sqlite3`（先点「环境自检」，它会报 `SQLITE=` 路径；没有就提示不可用，不会动库）。

---

## 二、环境要求

- Windows 10/11，`adb` 已加入 PATH；PowerShell 5.1 及以上（脚本兼容系统自带 5.1）。
- **Python 3.9+**：桌面布局读写、使用统计解析、归档重压使用 `lib/` 下脚本；需要 `zstandard` 模块（`pip install zstandard`）。本仓库源码不含便携 Python（约 157 MB）；完整整合包内置 `lib\python\python.exe`，无需另装。
- 打包 / 解压 `.tar.zst` 另需系统自带 `tar`（bsdtar，支持 zstd）——Windows 10 1803+ 自带。
- 手机：已开启 USB 调试、已获取 Root（KernelSU / Magisk 等），USB 连接并授权。
- 桌面整理仅在 OPPO / OnePlus 桌面（`com.android.launcher`）上验证过，其他设备需自行调整桌面包名与数据路径。

## 三、使用

### PC 端
1. 下载本仓库源码（或完整整合包）到本地目录。
2. 双击 **`启动助手.bat`**（自动绕过执行策略，优先 pwsh，回退系统 PowerShell）。
3. 顶部确认「设备: 已连接」「Root: 已获取」后，在对应页签操作。详见 [使用说明.md](使用说明.md)。

### 手机端 KSU 模块
1. 把 `ksu-module/weiwei-froze-v1.2.0.zip` 传到手机。
2. KernelSU 管理器 →「模块 → 从本地安装」选择该 zip → 重启。
3. 模块列表里打开本模块的 WebUI，即可使用冻结 / 备份 / 恢复。

## 四、目录结构

```
├─ 启动助手.bat                  # PC 端启动器
├─ PhoneAssistant.ps1            # WinForms GUI 主程序（备份 / 恢复 / 桌面整理 / 冻结管理）
├─ engine/Engine.ps1             # 公共 / 备份 / 恢复 / 桌面分类 / 快照 / 冻结引擎
├─ lib/
│  ├─ launcher_db.py             # 桌面布局库读写（sqlite）
│  ├─ usage_stats.py             # UsageStats 解析（使用频次 / 最近使用）
│  └─ repack_tar.py              # tar 流重打包（tar → tar.zst / tar.zst → tar.gz，不解包）
├─ ksu-module/weiwei-froze/      # 手机端 KSU WebUI 模块源码
│  ├─ module.prop  customize.sh  service.sh
│  ├─ scripts/backup.sh  scripts/restore.sh
│  └─ webroot/index.html  style.css  app.js
├─ ksu-module/weiwei-froze-v1.2.0.zip   # 手机端刷入包
├─ GitHubHosts/                  # GitHub hosts 连接小工具（独立）
├─ 使用说明.md
├─ LICENSE（GPL-3.0）
└─ 运行后生成（.gitignore 忽略）：备份/、桌面布局备份/、桌面布局快照/、冻结Profiles/、冻结清单/、learned_plan.json
```

## 五、分类规则与排序

- 分类规则集中在 `engine/Engine.ps1` 的 `$script:CategoryRules`（按顺序优先命中，包名小写子串匹配，兜底「其他」）；文件夹优先级在 `$script:CategoryOrder`。
- 文件夹内排序：本机使用频次（UsageStats，对数归一，权重 0.6）+ 内置流行度档位（`$script:PopularTop` 热门应用最高档 3 + 类别默认档位，权重 0.4）；综合分相同则最近使用时间新的靠前，再相同保持原顺序。
- 下载量 / 用户量属于外部市场数据，工具离线运行不联网拉取，用内置表近似，可按需增删。

## 六、GitHub hosts 连接工具（独立小工具）

`GitHubHosts/` 用于 GitHub 访问受 DNS 污染影响时快速切换 hosts：一键备份并写入工具管理的 GitHub 段、一键恢复、刷新 DNS、测试各域名连通与耗时。写 hosts 需管理员权限；hosts 只解决 DNS 指向，不替代线路代理，节点 IP 可能失效。

## 七、注意事项与免责

- 备份 / 恢复私有数据、冻结、桌面整理均需 Root；未授权状态只能看到安装包。
- 大应用（微信等）数据量大，备份时手机端先打普通 tar 再传到电脑重压，期间勿拔线、留足磁盘与手机内部存储空间。
- 桌面整理会改动 `launcher.db`，写回前自动备份原库；请先预览确认无误再写回。
- 「勿冻」项已禁选，谨慎档系统组件仍请确认用途后再冻结；出问题解冻即可恢复。
- 本工具按「现状」提供，使用风险自负；因备份 / 恢复 / 冻结 / 桌面改动造成的数据丢失请自行承担，请先确认重要数据另有备份。

## 八、许可

Copyright (C) 2026 weiwei牛

本项目基于 **GPL-3.0-or-later** 发布。转载、修改、衍生作品须保持相同许可并保留原版权声明。

---

## 更新日志

### v1.2.0（手机端模块 · 桌面整理）
- 新增「桌面整理」页：读 ColorOS 桌面库 → 按 18 类归文件夹 → 固定文件夹顺序（社交第一，视频/购物/音乐靠前）→ 文件夹内按流行度 + 名称排序 → 根图标 4×6 紧凑重排
- 全流程可回退：应用前自动备份桌面库到 `内部存储/backup/launcherdb-<时间>.db`，页面「回滚上次」一键还原；写库前 `PRAGMA integrity_check`、写后 `chown`/`restorecon`/`chmod 660`，并清 `-wal/-shm/-journal`
- 「应用整理」「回滚上次」都需二次点击确认（10 秒内再点才执行），避免误触
- 「环境自检」先验证 `sqlite3`、桌面库路径、表结构、UID、现有文件夹数；不通过只提示不动库
- 分类修正：`com.tencent.qqlive`（腾讯视频）不再被 `.qq` 规则误判成社交；微视归视频、喜马拉雅归音乐

### v1.1.8（手机端模块）
- 打开模块不再自动读取：进去只显示界面，点「刷新列表」读应用列表、「加载列表」读备份用应用、「读取备份」读备份清单才真正执行（之前启动就跑 dumpsys + 全量包信息，桥接不返回就一直转圈卡住）
- 每个读取动作加超时（应用列表 45 秒、备份清单 60 秒、备份目录 20 秒），超时/失败在状态行直接给提示并可重试，不再无声卡住
- 切页签、切搜索都不触发读取；读取结果本地缓存，重复操作秒出；并发点击只跑一次

### v1.1.7（手机端模块）
- `module.prop` 简介改为只用法的说明，不再堆更新日志
### v1.1.6（手机端模块）
- 修复打开模块闪退/白屏：WebUI 改成普通脚本 + 动态 `import('kernelsu')`，不再静态导入 `pm`/`io`（旧版或衍生管理器没有这些导出时整页加载失败）
- `dumpsys package` 改为手机端 grep 过滤后只回传必要行，`pm.getPackagesInfo` 每 40 个包分批调用，避免大输出过桥把管理器拖崩
- 图标按可视区域懒加载；脚本错误直接显示在页面「出错：…」提示里

### v1.1.5（手机端模块）
- 手机端备份落点改到 `/storage/emulated/0/backup/<时间戳>/<包名>/`（手机「内部存储/backup」，文件管理器直接可见，方便拷到电脑）；旧版 `/data/adb/wf-backup` 的备份下次备份时自动搬迁。
- 修复改路径后装 APK 失败：恢复脚本先把 APK 拷到 `/data/local/tmp/wf_restore_apk/` 再 `pm install`，装完清理。

### v1.1.4（手机端模块）
- 备份压缩改用 `tar -cf - … | gzip -1` 流式管道（开启 pipefail，tar 失败自动清理不留半截包）；实测 121MB 数据 5s → 2s，压缩包约大 6%，恢复端 `tar -xzf` 完全兼容。

### v1.1.3（手机端模块）
- 性能优化：一次 `dumpsys package` 全局缓存复用（安装时间 / versionCode / versionName）；恢复列表改为一次 shell 读取全部 `meta.json`；冻结 / 解冻与安全管家开关改为批量 shell 执行；列表 Fragment 渲染。
- 修复：快照列表路径为空导致「替换默认分组」报 `Cannot bind argument to parameter 'LiteralPath'`。

### 备份 / 恢复归档与体积
- 备份新增「只备份 APK」「排除缓存（cache / code_cache / *.clog）」开关；PC 备份页新增「上次备份 / 份数」列。
- 备份与恢复均不再在 Windows 上解包 tar（Python 流式换壳 / 手机端解包），修复含中文或异常字符文件名时 `data 普通 tar 解压失败` 与恢复文件名乱码问题。
- 手机端恢复升级为按版本号三档建议（未安装 / 备份更新 / 同版本 / 现装更新），每行显示备份与现装版本。

### 备份 / 恢复
- PC 端恢复页升级为钛备份式对比清单：默认只勾未安装 + 备份更新；同包多版本分行互斥回滚；批量勾选按钮。
- 备份元信息支持同包保留最近 3 份记录。

### 桌面整理
- 新增「学习当前布局 / 位置快照」与「按快照还原」跨机还原；「替换默认分组」才覆盖默认归属（学习不自动改默认）。
- 修复快照下拉路径解析；学习后「生成并预览分组」沿用学习的分类归属。