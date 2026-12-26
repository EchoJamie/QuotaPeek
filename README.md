# QuotaPeek · 量见

轻量的 macOS 菜单栏额度工具，支持 Codex、MiniMax Token Plan、DeepSeek API 余额与 Antigravity 配额。

把关心的服务商固定到菜单栏，直接查看剩余百分比或余额；点击即可查看各平台额度与重置时间。

| 浅色 | 深色 |
| --- | --- |
| <img src="website/assets/menu-light.png" alt="QuotaPeek 浅色额度面板" width="380"> | <img src="website/assets/menu-dark.png" alt="QuotaPeek 深色额度面板" width="380"> |

预览使用演示数据，不代表真实账号额度。

## 功能

- 菜单栏显示服务商图标与剩余额度，支持随时切换或取消固定。
- 面板仅显示已连接的服务商卡片，可拖动调整顺序；全部未连接时显示引导。
- 每 5 分钟自动刷新，也可手动刷新；查询失败时保留上次结果并显示状态。
- 支持低额度提醒和开机启动。
- 原生 SwiftUI 界面，支持深浅外观与简体中文、繁体中文、English，默认跟随系统语言。
- 服务商 Key 保存在本机钥匙串。

## 安装与使用

从 [GitHub Releases](https://github.com/EchoJamie/QuotaPeek/releases) 获取 DMG，将 `QuotaPeek.app` 拖入“应用程序”后打开。常驻菜单栏时隐藏 Dock 图标；打开设置窗口时临时显示，关闭后自动隐藏。

当前安装包面向 Apple Silicon，最低系统要求为 macOS 14；已在 macOS 15.7.9 验证。

首次打开遇到 macOS 提示时，关闭提示框，进入“系统设置 → 隐私与安全性”，找到 QuotaPeek 并点击“仍要打开”，按系统提示完成验证，再点击“打开”。

在设置中连接服务商：

| 服务商 | 配置方式 |
| --- | --- |
| Codex | 自动寻找本机 Codex 可执行文件并复用其 ChatGPT 订阅登录；未找到时可手动指定路径。 |
| MiniMax | 选择订阅站点，填写 Token Plan 订阅 Key。 |
| DeepSeek | 填写官方 API Key，查看账户余额。 |
| Antigravity | 安装官方 Antigravity CLI（`agy`）并登录，读取 Google AI 套餐的 5 小时与每周配额。 |

点击额度旁的图钉，即可在菜单栏显示该指标；再次点击可取消。语言和开机启动位于“设置 → 通用”，低额度通知位于“设置 → 提醒”。

## 从源码构建

需要 macOS、Swift 5.9 或更高版本。运行测试需要完整 Xcode。

```sh
./scripts/test.sh
./scripts/build-app.sh
./scripts/build-dmg.sh
```

应用与安装包输出到 `dist/`，DMG 按版本命名，例如 `QuotaPeek-0.1.2.dmg`。脚本不会安装或启动应用。如本机没有维护者签名证书，可执行 `QUOTAPEEK_SIGNING_IDENTITY=- ./scripts/build-app.sh` 完成本地检查构建。

## 开发文档

- [开发与验证](docs/开发与验证.md)：构建配置、界面检查、内存检查与真实账号测试。
- [自动化与发布](docs/自动化与发布.md)：CI、版本标签、DMG 与 GitHub Release。
- [服务商扩展约定](docs/服务商扩展约定.md)：新增服务商的接入约定。
- [图标来源与致谢](docs/图标来源.md)：第三方图标与许可证。
