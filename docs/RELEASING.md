# 发布 KongReview

1. 更新 `project.yml` 中的 `MARKETING_VERSION`。在 README 和 CHANGELOG 顶部加入 `## <版本> 标题` 及变更说明。应用的检查更新面板读取 README。
2. 合并到 `main`。GitHub Actions 在 macOS 上运行核心测试和应用测试，构建并验证 Apple 芯片版，将 ZIP 和 SHA-256 清单发布到对应版本的 GitHub Release。发布后，工作流通过公开下载链接再次运行快速更新路径。若发布任务需要重试，可在 `main` 手动运行 Publish KongReview。
3. 应用内点「KongReview → 检查更新… → 立即更新」。核对公开 Release 中的版本与本次发布一致。

应用先取回 `main`，再查找同版本的官方安装包。下载后先检查 SHA-256，再解包并核对应用签名、版本和源码。最终使用本机签名，核对签名一致性、备份学习库、替换旧应用并重新打开。安装包不可用时自动改为本机测试和构建。应用保留「用本地源码重新构建」「回退到上一版」和「更新日志」。

第一次安装或应用打不开时，双击仓库根目录的 `安装KongReview.command`，同样优先使用预编译版。

签名：钥匙串里有「KongReview Local Signing」（或 KongSeek、KongFetch 的同名证书）时，使用该证书签名。否则用本机 ad hoc 签名。

DMG 仍可用 `./Tools/build-dmg.sh` 生成（内部调用 `Tools/build-app.sh`），用于拷到别的 Mac。

## 让更新快：测过、编过的不再重来（6.3.0、6.3.1；6.4.2 改了认法）

`Tools/build-app.sh` 给“会进程序和测试的源码”（`KongReview`、`KongReviewTests`、`Packages`、`Package.swift`、`Package.resolved`、`Tools`、`Web`）算一个指纹。这份源码在本机测过（记在 `~/Library/Caches/KongReview-updates/tested-trees.txt`）就不再测，编过（`builds/` 里）就不再编。所以合并前在作者的 Mac 上跑一遍“测试KongReview.command”（它会测试并打安装包），合并后的更新只要几秒到十几秒。

- 测完之后可以再补说明文档、验证记录、README；**不要再改上面那几个路径里的东西**，改了就要重新跑一遍测试脚本，否则更新时会从头测、从头编（约两分钟）。
- “测试KongReview.command”里算指纹的那一行必须与 `Tools/build-app.sh` 一致。

