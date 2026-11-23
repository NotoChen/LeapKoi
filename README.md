# 跃鲤 · LeapKoi

[![macOS CI](https://github.com/NotoChen/LeapKoi/actions/workflows/macos.yml/badge.svg)](https://github.com/NotoChen/LeapKoi/actions/workflows/macos.yml)
[![Latest release](https://img.shields.io/github/v/release/NotoChen/LeapKoi)](https://github.com/NotoChen/LeapKoi/releases/latest)

原生 macOS 钉钉与 GitLab 审批助手。常驻菜单栏，自动接收审批请求，展示每个 MR 的审批、合并结果及发送人头像。SwiftUI + AppKit 提供透明磨砂界面，macOS 26 及以上使用系统 Liquid Glass。「跃鲤」取鲤鱼跃龙门之意：每一条待审批的 MR 都应当越过门槛，抵达合并。

![跃鲤深色工作台，所有请求均为模拟数据](docs/previews/workspace-dark.png)

## 下载与安装

前往 **[GitHub Releases](https://github.com/NotoChen/LeapKoi/releases/latest)**，下载与你的 Mac 匹配的 DMG：

| Mac 类型 | 安装包文件名 |
| --- | --- |
| Apple Silicon（M 系列） | `LeapKoi-版本号-macos-arm64.dmg` |
| Intel | `LeapKoi-版本号-macos-x86_64.dmg` |

要求 **macOS 14 或更新版本**。打开 DMG，将「跃鲤.app」拖入 Applications，然后打开应用。也可以下载同架构的 ZIP，解压后把应用移入 Applications。应用已包含 Python、DWS 和 glab，无需单独安装运行组件。

当前安装包使用临时签名，未经过 Apple 公证。首次下载若被 macOS 拦截，请在「系统设置 → 隐私与安全性」中选择「仍要打开」。

默认启动后只显示菜单栏图标，不弹出工作台，也不在 Dock 常驻。从菜单栏打开设置，完成以下配置：

1. 在「连接与账号」中登录钉钉与 GitLab。已有 DWS/glab 登录状态可直接复用。
2. 在「消息来源」中查询并选择审批请求群和人员来源群，确认 GitLab 地址。
3. 根据需要设置锁屏、暂停、排队、回执和通知策略，然后开始监听。

应用默认自动检查当前账号并开始监听；首次使用尚未登录时，可在设置中完成登录再开始。若已安装旧版，请先退出并从 Applications 中移除「审批台.app」，再安装「跃鲤.app」，避免两个登录项同时存在。首次以跃鲤启动时，会把旧 `ApprovalDesk/settings.json` 自动迁移到 `LeapKoi/settings.json`，账号 Token、群聊和策略保持不变。

## 功能

- **按群与人员筛选**：接收审批群内 @自己的请求，仅处理人员来源群允许成员发送的消息，支持一条消息中的多个 MR。
- **逐个 MR 即时展示结果**：每完成一个 MR 就刷新摘要，不必等整条消息里的其他 MR；保留检查、审批、合并步骤，并明确列出实际审批人、实际合并人以及是否由本机完成，不再用笼统的“已审批、已合并”混淆归属。
- **核验合并结果**：遇到合并接口拒绝或超时时重新检查 MR 状态，已经被他人合并的请求会展示真实合并人；GitLab 正在合并（`locked`）时会等待最终结果，不再把进行中的合并误报为失败。
- **让审批先跑**：审批队列即时唤醒，已读回执和提交数等展示信息不再挡在审批、合并写入前；审批直接调用 GitLab API，引用内容优先使用事件内嵌数据，减少重复状态查询。
- **真实头像**：优先复用来源群成员头像，缺失时通过 DWS 人员检索补齐；钉钉仍未设置头像时，从钉钉 userId（花名拼音.姓名缩写）解析 GitLab 用户名并复用其头像，解析不到时再按姓名/用户名精确匹配。按钉钉身份精确匹配，异步加载和缓存，支持 JPEG、PNG 原图及完整图片地址。
- **监听期间可改群聊**：查找、选择和保存群聊独立于监听。同群重选、只查找后取消不会误报需要重新监听；实际切换会提示下次监听生效。
- **执行引擎可恢复**：运行进程意外退出时会按退避间隔自动重启并重新同步配置，超过重试上限后明确提示；停止监听不会触发重启。
- **完整处理策略**：锁屏、手动暂停、新消息排队或丢弃、队列溢出、并发数、超时、重试与回执条件均可配置。
- **原生桌面体验**：独立设置窗口、原生左上角关闭按钮、深浅色、登录启动、通知定位请求与统一应用图标。

应用图标以米白宣纸为底，用水墨锦鲤、朱砂日点和薄荷鱼鳍表达「鲤鱼跃龙门」的放行与跃迁。菜单栏和侧栏使用从原图提取的单色锦鲤模板；朱砂点随监听、暂停和异常状态变化。[浅色图标](docs/previews/icon-family-light.png) · [深色图标](docs/previews/icon-family-dark.png)。

## 默认行为

| 项目 | 默认值 |
| --- | --- |
| 手动暂停期间的新消息 | 直接丢弃 |
| 锁屏暂停期间的新消息 | 直接丢弃 |
| 锁屏时是否继续处理 | 关闭，可独立开启 |
| 队列已满 | 移除最早尚未开始的消息 |
| 添加「收到」 | 全部成功，且包含本人完成的合并 |
| 登录 Mac 后启动 | 开启 |
| 打开应用后自动监听 | 开启 |
| 打开应用时显示工作台 | 关闭 |

已有自定义设置优先，更新应用不会重置这些选项。账号与消息来源的更改在下一次监听时应用；暂停、锁屏和新消息处置策略即时应用；并发、回执和重试参数在下一条消息开始时读取。

## 配置与运行组件

配置使用普通 JSON，路径为：

```text
~/Library/Application Support/LeapKoi/settings.json
```

应用不使用钥匙串。DWS/glab 继续管理已有登录状态，应用中填写的 Token 默认遮蔽显示，实际内容仍保存在配置文件中。任务历史、队列和运行详情保存在内存；退出后清空，监听停止或引擎重启后不会恢复队列，也不会补做未处理消息。

DWS 的配套运行库会展开到应用支持目录下按版本区分的 Components 中，应用包保持不变。安装包内的 `Contents/Resources/components.json` 记录 Python、DWS 和 glab 版本及来源校验值，第三方组件许可位于同目录下的 `Licenses`。

## 从源码构建

需要 Mac、Swift 工具链和 [uv](https://docs.astral.sh/uv/)。完整 Xcode 建议使用 26.3 或更新版本；Command Line Tools 构建在本机有兼容 SDK 时也可使用。原生发行版本覆盖 Apple Silicon 和 Intel，在对应架构的 Mac 上分别构建。

```sh
uv python install
LEAPKOI_PYTHON="$(uv python find --managed-python)"
"$LEAPKOI_PYTHON" -B scripts/prepare_components.py
"$LEAPKOI_PYTHON" -B scripts/build_app.py --configuration release --zip --dmg \
  --components-dir ".cache/build-components/$(uname -m)"
"$LEAPKOI_PYTHON" -B scripts/check_bundle.py --app dist/跃鲤.app --archives-dir dist
```

构建产物位于 `dist/`。运行组件版本和官方归档校验值固定在 `Resources/components.lock.json`，Python 版本同时由 `.python-version` 指定。

自动检查与模拟界面预览：

```sh
python3 -B -m unittest discover -s Tests/EngineTests -v
python3 -B scripts/check_configuration.py
python3 -B scripts/check_models.py
python3 -B scripts/render_previews.py
```

安装完整 Xcode 后也可运行 `swift test -j 2`。本地测试和 CI 不需要业务账号，不会发送消息、执行审批或合并。详细说明见 [构建与验证](docs/testing.md)。

## 发布新版本

1. 更新 `Resources/Info.plist` 中的版本号和构建号。
2. 在 `CHANGELOG.md` 中加入对应版本的发行说明。
3. 提交并推送源码，再推送与版本号一致的标签，例如 `v0.2.0`。

GitHub Actions 会分别构建和验证两种 Mac 架构。全部通过后，自动公开对应 Release，包含两个 DMG、两个 ZIP 和 `SHA256SUMS.txt`。应用版本、引擎版本、组件清单、文件名与版本标签保持一致；不一致时发布会停止。已公开的同版本安装包不会被覆盖。

更多界面：[浅色工作台](docs/previews/workspace-light.png) · [消息来源](docs/previews/settings-sources-light.png) · [执行与队列](docs/previews/settings-execution-dark.png) · [菜单栏面板](docs/previews/menubar-dark.png)。仓库中的界面截图均为模拟请求预览。
