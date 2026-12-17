# Mac 复制工具（原 ClipFlow）

连续复制多条内容，在目标输入框按 **⌘1、⌘2、⌘3** 依次粘贴最近三条。默认按最新到最早排列，可固定常用内容，也能从历史中搜索文字、图片和文件。

**[下载 Mac 复制工具 0.10.2 · Apple Silicon](https://github.com/lrc839-tech/ClipFlow/releases/download/v0.10.2/mac-copy-tool-0.10.2-macOS-arm64.dmg)** · [版本说明](https://github.com/lrc839-tech/ClipFlow/releases/tag/v0.10.2) · [SHA-256 校验文件](https://github.com/lrc839-tech/ClipFlow/releases/download/v0.10.2/SHA256SUMS.txt) · [安装与排障](docs/INSTALL.md)

适用于 M 系列 Mac，要求 macOS 14 或以上。此安装包使用临时签名，尚未经过 Apple Developer ID 签名和公证。

## 0.10.2 新界面

- **切换皮肤**。点击菜单栏的「复制」，再点击主窗口右上角的调色板，在 **简洁白** 和 **简洁黑** 之间切换。首次使用默认简洁白。选择保存在本机，悬浮窗同步换色，无需联网。
- **预览历史**。点击左侧记录，在右侧滚动查看文字和图片。点击图片可放大。点行尾的复制图标可以直接复制，预览下方还可固定快捷键、移到第 1 条或删除。
- **查找内容**。搜索和格式筛选可以与日期组合使用。点「全部日期」选择日期，左右箭头逐日切换，× 清除日期筛选。每页至多 20 条，输入页码后按回车跳转。

## 安装与升级

1. **升级时先退出旧版**。旧版名称为 `mac复制工具.app`，访达可能保留两个副本。请将新版放在原安装目录，仅保留一个运行副本。新版沿用原有历史与偏好设置。
2. 下载 `mac-copy-tool-0.10.2-macOS-arm64.dmg`，按[安装指南](docs/INSTALL.md)核对 SHA-256。双击 DMG，将 `Mac 复制工具.app` 拖到 Applications（应用程序），从安装目录打开。DMG 内附 HTML 和纯文本安装说明。
3. **首次打开若提示无法验证开发者**，先关闭提示。确认来源可信后到「系统设置 → 隐私与安全性」，在「安全性」区域找到 Mac 复制工具，点「仍要打开」，按提示验证身份并确认「打开」。如果看不到此选项，重新尝试打开一次，再返回设置。若提示「已损坏」或「将损坏你的电脑」，请停止打开，参阅[安装排障](docs/INSTALL.md)和 [Apple 官方说明](https://support.apple.com/zh-cn/102445)。
4. **允许跨应用粘贴**。点工具顶部的「去授权」，在「隐私与安全性 → 辅助功能」中添加并启用刚安装的应用。升级后旧授权可能失效，需先移除本工具的旧条目，再添加新版。回到工具点「退出并重新打开」，重开后确认「已授权」及高级设置中快捷键注册数量为 12/12。

## 日常使用

| 操作 | 效果 |
| --- | --- |
| ⌘C 复制、⌘X 剪切 | 收录来源写入系统剪贴板的内容。新复制的内容排在最前 |
| ⌘ 加 `1 2 3 4 5 6 7 8 9 0 - =` 中任一键 | 粘贴对应的第 1 至 12 槽。以记录旁的快捷键为准，粘贴不改变顺序 |
| ⌘V | 快捷粘贴后再次粘贴所选内容。期间若有新复制，以新内容为准 |
| Control + Shift + C | 显示或隐藏悬浮窗。先聚焦目标输入框，再点浮窗里的记录即可粘贴 |
| 固定当前快捷键 | 选中带快捷键的记录，在预览下方点击此操作。固定槽不随新复制滚动，可在高级设置解除 |
| 移到第1条 | 移到普通历史首位，固定槽保持不变。后续新复制会排在它前面 |

**快捷键冲突**。Command 模式会占用浏览器切标签、缩放等组合，空槽也占用快捷键。在「高级设置 → 快捷键模式」中可换用 Option，或按应用排除。被排除的应用在前台时释放 12 键，切换应用后重新检测。暂停监听只停止新内容收录。系统保留组合、安全输入、其他全局快捷键和切换窗口的时机都可能影响粘贴。

**启动与存储**。关闭主窗口后工具仍在后台运行，点击菜单栏「复制」或程序坞图标可重新打开。登录 Mac 时默认自动启动，可在高级设置关闭。历史条数可选 100、500、1000、5000 或不限，默认不限。固定记录计入上限且不会被自动清理。降低上限并确认清理时，会先备份索引，再移除最旧的未固定记录。旧数据文件仍可能占用磁盘空间。

## 格式与兼容性

- 支持纯文本、Markdown、RTF、HTML、图片、PDF、文件引用和可读取的自定义格式。Markdown 依赖来源提供源码。短纯文本可使用快速输入，其余内容经系统剪贴板依次粘贴。若连续粘贴出现串行错位，可在高级设置中延长等待时间。
- 常见图片文件会保存图像数据。其他文件保留引用，历史显示文件名与类型图标。移动或删除原文件可能导致旧记录失效，目标应用也需支持文件粘贴。
- 钉钉文档图文会自动补全图片。等待记录显示已保存的图片数量后，重新选择该条记录粘贴。新安装默认「整图兼容」，将整条内容合成 PNG，文字无法单独编辑。「可编辑图文」通过 RTFD 附件和内嵌图片 HTML 提供文字与独立图片，接收效果取决于目标应用。请先在空白草稿里测试。
- 自动补全仅下载复制内容中 `dingtalk.com` 及其子域的 HTTPS 图片，不读取浏览器登录信息。最多 12 张，单张下载 8 MiB，合计 PNG 24 MiB，输出快照 64 MiB。补全不会覆盖当前系统剪贴板，链接过期时请回到钉钉重新复制。

## 数据与隐私

历史保存在本机，无云同步或遥测。历史窗口不会执行剪贴板中的 HTML。历史内容没有应用级加密。工具会跳过已识别的敏感剪贴板标记、文件承诺及超过 64 MiB 的快照，但无法可靠识别未标记的密码。复制敏感信息前可暂停监听，恢复后不会补录暂停期间的内容。

| 内容 | 默认位置 |
| --- | --- |
| 历史索引 | `~/Library/Application Support/ClipFlow/history.sqlite3` |
| 二进制内容 | `~/Library/Application Support/ClipFlow/blobs/` |
| 诊断摘要 | `~/Library/Logs/ClipFlow/diagnostics.json` |

请退出工具后再备份整个历史目录，以保持索引和二进制内容一致。删除记录只移除索引，数据文件及数据库空闲页仍可能保留内容。请勿将历史数据库、剪贴板文件或原始诊断日志提交到公开 Issue。

## 从源码构建

需要 macOS 和 Swift 6 工具链（Xcode 或 Command Line Tools）。如果未安装开发工具，先执行 `xcode-select --install` 并完成安装。

```sh
git clone https://github.com/lrc839-tech/ClipFlow.git
cd ClipFlow
./scripts/test.sh
./scripts/build.sh
```

构建脚本默认安装到 `~/Applications/Mac 复制工具.app`，并生成 `dist/Mac 复制工具-0.10.2.zip`。如需隔离安装，运行构建脚本前设置 `CLIPFLOW_INSTALL_DIR`。重新构建可能改变临时签名，请为实际运行的副本授权。

使用合成记录和模拟授权状态验证界面与换肤，可运行以下命令。截图写入本地输出目录。

```sh
swift scripts/test-themes.swift Sources/ClipFlowApp/HistoryUI output/ThemeQA
```

在 Apple Silicon 上，可用已签名的应用生成 DMG 及 `SHA256SUMS.txt`。安装说明取自 [docs/INSTALL.md](docs/INSTALL.md)。

```sh
python3 scripts/package_dmg.py --public-release --app "$HOME/Applications/Mac 复制工具.app"
```

## 测试边界与开发资料

快捷键注册成功只说明工具可以接收组合键。`posted-unconfirmed` 表示工具已发送输入事件，仍需在目标应用核对实际内容。请使用独立测试输入区和临时目录，分别验证连续按键、文件粘贴、混合格式、目标应用切换和系统重启。极短时间内被覆盖的复制内容可能无法收录。

- [手工验收](docs/manual-acceptance.md)涵盖按键、目标焦点和粘贴顺序。运行 `python3 scripts/test_crash.py` 可在隔离数据库中验证崩溃恢复。实验脚本 `test_general.sh` 和 `test_external_copy.sh` 会使用真实系统剪贴板，请先阅读脚本说明。
- `Sources/ClipFlowCore` 包含监听、存储与粘贴服务。`Sources/ClipFlowApp` 包含主程序和历史页面。`Tests/ClipFlowCoreTests` 包含自动化测试。运行 `./scripts/build.sh m0` 可单独构建早期原型和接收窗口，请避免与正式应用同时占用相同组合。
- 历史资料包括[原始需求](ClipFlow_Codex_开发需求.md)、[M0 结果](docs/M0-results.md)、[M1 结果](docs/M1-results.md)、[多格式与历史管理](docs/v0.2-results.md)、[Command 模式](docs/v0.3-command-mode.md)、[文件粘贴修复](docs/v0.6.2-file-paste.md)和[剪贴板可靠性](docs/v0.9.0-clipboard-reliability.md)。各阶段记录仅代表当时版本。
