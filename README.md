# 墨栈 InkStack — KOReader 插件分发仓

本仓库存放 **KOReader 版墨栈 InkStack 插件**的安装包、在线更新清单和下载首页，不包含插件源码。

- **下载首页（GitHub Pages）**：https://imyounge.github.io/inkstack-koreader-releases/
- **源码仓库（公开，含 README、源码与开发说明）**：https://github.com/imyounge/inkstack-koreader-plugin
- **历史正式版归档（GitHub Releases）**：https://github.com/imyounge/inkstack-koreader-plugin/releases

## 分支说明：不要往 `main` 放安装包

| 分支 | 内容 | 谁维护 |
| --- | --- | --- |
| `main` | 只有这份说明和 [LICENSE](LICENSE)（AGPL-3.0-or-later），方便直接浏览仓库主页 | 人工维护 |
| `gh-pages` | GitHub Pages 站点根目录、稳定版与 Nightly 插件包、`latest.json` 清单 | GitHub Actions 自动构建发布，请勿手工改动 |

源码仓的 CI（`pages.yml` 与 `release.yml`）通过 SSH deploy key 把文件**叠加推送到 `gh-pages`**：普通 `main` 提交只更新 Nightly，只有推送正式 `v*` tag 的稳定发布工作流才更新稳定版目录。`main` 分支上的 README 不会覆盖下载首页。

## 下载与在线更新地址

| 通道 | 更新清单 `latest.json` | 插件压缩包 zip |
| --- | --- | --- |
| 稳定版（默认） | `https://imyounge.github.io/inkstack-koreader-releases/koreader/latest.json` | `https://imyounge.github.io/inkstack-koreader-releases/koreader/kavitabooks-koreader-plugin.zip` |
| Nightly（尝鲜） | `https://imyounge.github.io/inkstack-koreader-releases/koreader-nightly/latest.json` | `https://imyounge.github.io/inkstack-koreader-releases/koreader-nightly/kavitabooks-koreader-plugin.zip` |

目录名与压缩包名 `kavitabooks-koreader-plugin.zip` 为兼容老版本保留固定命名。

## 安装与更新提示

1. 解压 zip，将得到的 `kavitabooks.koplugin` 文件夹放入 KOReader 的 `plugins/` 目录后重启 KOReader。设置文件 `settings/kavitabooks.lua` 不会被覆盖。
2. 也可以在 KOReader 插件设置里选择「稳定」或「Nightly」通道，插件检查更新只提示、不静默安装。
3. **版本码与旧版本**：当前稳定版 `v0.1.6` 仍是旧版 `version_code=9`；从下一个稳定版起打包脚本改用单调递增时间码，Nightly 用户之后可直接通过应用内提示升级回稳定版。更早的 `1.x` 客户端与早期 `0.x`（`0.1.0` 以及 `0.1.1`–`0.1.3`）缺少 `version_code` 或更新地址已失效，需要手动下载最新稳定版 zip 覆盖安装一次；`v1.6.1` 是为该过渡保留的桥接版，完整说明见 [CHANGELOG](https://github.com/imyounge/inkstack-koreader-plugin/blob/main/CHANGELOG.md)。
4. 安装说明与 AI 一键安装提示词见 [源码仓 README](https://github.com/imyounge/inkstack-koreader-plugin#readme)，数据契约与兼容标识见 [CONTRIBUTING.md](https://github.com/imyounge/inkstack-koreader-plugin/blob/main/CONTRIBUTING.md)。
