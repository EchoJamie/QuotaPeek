# QuotaPeek

macOS 菜单栏额度查看工具，支持 Codex、MiniMax Token Plan 与 DeepSeek API 余额。

通过一个菜单栏入口查看关注指标，点击后展示三平台总览、重置时间和更新时间。

项目目录、Swift Package 与应用可执行文件统一命名为 `QuotaPeek`，核心模块为 `QuotaPeekCore`。Bundle ID 为 `com.jamie.quotapeek`，钥匙串服务名为 `com.jamie.quotapeek.credentials`。早期开发版的偏好设置与钥匙串凭据不自动迁移；升级后需重新配置服务商连接、提醒和开机启动。

## 功能

- 原生 Swift + SwiftUI 应用，保持精简界面，跟随 macOS 语言偏好。
- Codex 通过本机 App Server 读取订阅额度。
- MiniMax 通过订阅 Key 查询 Token Plan。
- DeepSeek 通过官方 API Key 查询账户余额。
- 状态栏可固定服务商图标与剩余额度，支持低额度提醒。

## 使用

从仓库 Releases 获取安装包，或按下方说明自行构建。应用常驻菜单栏，不显示 Dock 图标。DMG 按版本命名，例如 `QuotaPeek-0.1.0.dmg`，打开后将 QuotaPeek.app 拖入 Applications。

1. Codex 自动寻找已有 CLI，复用其当前 ChatGPT 订阅登录；若未找到，在“设置”指定可执行文件。
2. MiniMax 在“设置”选择订阅站点，填写 Token Plan 订阅 Key。
3. DeepSeek 填写官方 API Key；两家的 Key 都保存在本机钥匙串。
4. 点击指标旁的图钉，选中项会标明「正在状态栏显示」。屏幕顶部直接显示对应服务商图标与剩余百分比（如 `42%`），DeepSeek 显示余额金额。默认关注 Codex 主额度窗口。再次点击已选中的图钉可取消，状态栏恢复为只显示图标；取消状态也会保存。
5. 低额度通知与开机启动可在设置中开启。开机启动建议在将应用移入“应用程序”目录后启用。

每 5 分钟自动刷新，支持手动刷新、打开面板与唤醒后按需更新。读取失败保留旧值并标明状态；切换配置时丢弃旧请求结果。订阅额度按窗口展示，DeepSeek 只展示各币种总余额；存在部分赠金时补充「其中赠金」，不再重复折叠展示充值余额。额度面板按实际内容高度伸缩，超过屏幕可用高度时保留滚动。

## 语言

在「设置 → 通用 → 界面语言」中选择跟随系统、简体中文、繁体中文或 English，切换立即生效并自动保存。默认跟随 macOS 首选语言，未支持的系统语言回退到英文。应用名称统一为 QuotaPeek。菜单、设置、已有额度名称及错误提示随选择更新，无需重新查询服务商；金额显示保留系统区域格式。语言选择独立保存，不覆盖已有服务商连接或提醒配置。

设置采用左侧分类导航与右侧独立内容页：通用（语言、开机启动）、服务商下的 Codex／MiniMax／DeepSeek、提醒。点击类别后只显示对应设置；切换页面保留尚未保存的路径、Key 和账号备注。

关闭设置窗口会释放界面与未保存的输入草稿；再次打开时读取已保存配置。

## 构建与验证

需要 macOS、Swift 5.9 或更高版本。测试需要完整 Xcode；脚本优先使用本机 `/Applications/Xcode.app`，也可通过 `DEVELOPER_DIR` 指定其他安装位置，不修改系统全局工具链。

```sh
./scripts/test.sh
./scripts/build-app.sh
python3 scripts/smoke-app.py
./scripts/build-dmg.sh
```

`build-dmg.sh` 会完成发布构建、应用签名、DMG 打包及镜像校验，输出 `dist/QuotaPeek-<版本号>.dmg`。版本号读取自打包应用的 `CFBundleShortVersionString`；发布新版本时修改 `Resources/Info.plist` 中该字段，并递增 `CFBundleVersion` 构建号。设置页同步显示包内版本。重复打包会覆盖同版本 DMG，不同版本的 DMG 分别保留；镜像内应用名称仍为 `QuotaPeek.app`。脚本不会安装或启动应用。

常驻资源检查（约 4 分钟，独立演示进程，不读取真实账号）：

```sh
python3 scripts/memory-check.py
```

检查反复创建、绘制和关闭窗口后的弱引用释放，采样 RSS，运行 macOS `leaks` 与 `vmmap`。日志保存在 `.build/memory-check/`；短时检查不能代替数天运行、睡眠唤醒和真实网络场景的验证。演示启动脚本生成的多语言预览保存在 `.build/previews/`，这些检查产物不提交到仓库。

显式检查当前 Codex 真实账号的只读额度（不启动模型任务）：

```sh
TOKEN_PLAN_LIVE_CODEX=1 ./scripts/test.sh --filter LiveCodexTests
```

应用使用本机 ad-hoc 签名，尚未做公开分发签名和公证。当前验证平台为 Apple Silicon、macOS 15.7.9；最低部署目标为 macOS 14，其他系统和芯片尚未实机验证。

## 界面预览

以下使用演示数据，不代表真实账号额度。

![菜单栏展开面板](./website/assets/menu-light.png)

[深色预览](./website/assets/menu-dark.png)

## 文档

产品站位于 `website/`，使用应用真实演示预览，支持 GitHub → Vercel 自动部署。部署与下载入口配置见 [产品站说明](./website/README.md)。

GitHub Actions 会在提交与 PR 时自动检查；推送与应用版本一致的 `v0.1.0` 格式标签后，自动打包 DMG、生成变更记录并公开 Release。操作与失败重跑说明见[自动化与发布](./docs/自动化与发布.md)。

- [服务商图标来源](./docs/图标来源.md)
- [服务商扩展约定](./docs/服务商扩展约定.md)

## 目录说明

- `.github/workflows`：GitHub 自动检查与应用发布。

- `Sources/QuotaPeekCore`：额度模型、平台接入、刷新协调和通知去重逻辑。
- `Sources/QuotaPeek`：菜单栏界面、设置、钥匙串和系统集成。
- `Tests`：解析、并发、子进程与提醒测试，以及显式启用的真实 Codex 检查。
- `Resources`：应用元信息。
- `scripts`：构建、测试与应用启动检查工具。
- `docs`：发布操作、服务商扩展约定与资源来源。
- `website`：产品展示站、静态构建与站点验证。
- `dist`：本机构建的应用产物。
