# QuotaPeek 产品站

中文静态产品站，包含功能介绍、深浅色应用预览、服务商配置说明、常见问题、下载入口与资源致谢。支持窄屏布局、键盘导航和减少动画偏好；不接收账号或 Key，不使用分析 SDK、外部字体或第三方 npm 依赖。

## 本地运行

在项目仓库根目录执行，需要 Node.js 20 或更高版本：

```sh
npm --prefix website ci --ignore-scripts
npm --prefix website run dev
```

打开终端打印的地址，默认为 `http://127.0.0.1:4173`。修改源码后重启命令。可用 `PORT=4174 npm --prefix website run dev` 切换端口。

```sh
npm --prefix website test
npm --prefix website run build
```

构建产物位于 `website/dist/`，已被 Git 忽略。版本号直接读取应用的 `Resources/Info.plist`，无需为网页再维护一份版本号。

## GitHub → Vercel

1. 将整个 QuotaPeek 项目推送到自己的 GitHub 仓库。
2. 在 Vercel 中导入该仓库，**Root Directory 保持仓库根目录 `.`，不要选择 `website`**。
3. Framework Preset 使用 Other。根目录的 `vercel.json` 已配置安装命令、构建命令和输出目录，无需手动重复填写；Node.js 选择 20 或更高的受支持版本。
4. 部署后，后续 Git 提交通过 Vercel Git 集成自动构建站点。

配置依据：[Vercel 项目配置](https://vercel.com/docs/project-configuration)、[Git 集成](https://vercel.com/docs/git)。站点构建只运行 Node，不会在 Vercel 上构建 macOS 应用。

## 下载与仓库链接

默认使用 Vercel 提供的 `VERCEL_GIT_REPO_OWNER` 和 `VERCEL_GIT_REPO_SLUG`，自动生成 GitHub 仓库及 Releases 页面链接。若这些变量不可用，可检查 Vercel 的系统环境变量暴露设置，或手动设置 `QUOTAPEEK_REPOSITORY`。参见 [Vercel 系统环境变量](https://vercel.com/docs/environment-variables/system-environment-variables)。

| 环境变量 | 用途 |
| --- | --- |
| `QUOTAPEEK_REPOSITORY` | 可选；填写 `owner/repo` 或 GitHub 仓库 HTTPS 地址，优先于自动识别。 |
| `QUOTAPEEK_DOWNLOAD_URL` | 可选；填写已发布的安装包 HTTPS 地址，下载按钮将直达该地址。 |

未配置安装包直链时，按钮指向 GitHub Releases 列表，页面会说明以实际发布版本为准。仓库信息也不可用时显示“安装包准备中”，不生成虚构地址。环境变量在构建时读取，更改后需重新部署；这些值会进入公开页面，请不要填写密钥、含凭据或私有签名的链接。脚本不自动加载 `.env`。

应用已配置 GitHub Actions 发版：推送与应用版本一致的标签（例如 `v0.1.0`），检查通过后自动构建 DMG、生成说明并发布 GitHub Release，参见[自动化与发布](../docs/自动化与发布.md)。也可在自己的 Mac 上执行 `./scripts/build-dmg.sh` 手动打包。**普通网页提交不会触发应用 Release。**

网页 FAQ 和下载区域提供 macOS 首次打开帮助：引导用户通过“系统设置 → 隐私与安全性 → 仍要打开”，按系统提示完成验证并打开应用。文案与仓库 README、自动生成的 Release 安装说明保持一致，不展示账号、指纹或私钥配置。

## 资源与维护

- `website/src`：网页模板、样式和交互。
- `website/assets`：站点与 README 共用的深浅色面板演示图。
- `website/tests`：构建配置和静态产物检查。
- `website/dist`：生成的静态站点，不提交。

构建复用仓库中的应用图标、服务商 SVG 与 MIT 许可证，并从 `website/assets/` 复制两张面板演示图。截图为演示数据，不读取真实账号。运行 `python3 scripts/smoke-app.py` 会在 `.build/previews/` 生成各语言的新预览；需要更新站点时，将其中简体中文的深浅色菜单图分别复制为 `website/assets/menu-light.png` 和 `menu-dark.png`，确认后提交。

测试覆盖链接配置、模板替换、页面内部锚点和本地资源完整性；浏览器外观与交互需在部署预览中验收。
