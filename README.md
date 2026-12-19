# 墨栈 InkStack for KOReader — 更新分发（Releases）

本仓库 **只托管墨栈 InkStack KOReader 插件的构建产物与更新清单**（由 `gh-pages` 分支通过 GitHub Pages 提供），**不含仓库源码、CI 或脚本**。

- 源码维护在公开仓库 [`imyounge/inkstack-koreader-plugin`](https://github.com/imyounge/inkstack-koreader-plugin) 中，由其 GitHub Actions 构建后推送到本仓库的 `gh-pages` 分支。
- 本仓库为公开只读分发通道：插件匿名读取更新清单与安装包，不需要也不携带任何凭据。
- 请不要向本仓库提交 PR 或修改文件；内容会在下次发布时被覆盖。

## 更新通道

| 通道 | 更新清单 | 安装包 |
| --- | --- | --- |
| 稳定（Stable） | https://imyounge.github.io/inkstack-koreader-releases/koreader/latest.json | https://imyounge.github.io/inkstack-koreader-releases/koreader/kavitabooks-koreader-plugin.zip |
| Nightly（尝鲜） | https://imyounge.github.io/inkstack-koreader-releases/koreader-nightly/latest.json | https://imyounge.github.io/inkstack-koreader-releases/koreader-nightly/kavitabooks-koreader-plugin.zip |

- 站点首页：https://imyounge.github.io/inkstack-koreader-releases/
- 清单同目录下的 `files/<版本>/...` 为逐文件分发地址（插件自更新按清单逐文件校验 SHA-256）。
- `gh-pages` 分支由公开源码仓库 [`imyounge/inkstack-koreader-plugin`](https://github.com/imyounge/inkstack-koreader-plugin) 的 GitHub Actions 自动推送（`main` 推送 / 每日 Nightly / 正式发布 tag）；历史版本的发布记录保存在该公开源码仓库的 GitHub Release 中。