# 发布与下载源

Easy Tunnel 使用 Cloudflare R2 作为主下载源，GitHub Releases 作为备用源，避免部分机器无法访问 GitHub 时无法下载安装包或依赖程序。

## 公网入口

- 下载页：`https://tunnel.0uu0.xyz/index.html`
- 版本清单：`https://tunnel.0uu0.xyz/latest.json`
- 健康检查：`https://tunnel.0uu0.xyz/health.txt`
- R2 存储桶：`easy-tunnel-r2`
- 自定义域：`tunnel.0uu0.xyz`

R2 设置页的 `https://<account>.r2.cloudflarestorage.com/easy-tunnel-r2` 是 S3 API 地址，只用于上传，不提供给客户端下载。公共存储桶不会自动把目录根路径映射到 `index.html`，因此下载页应使用 `/index.html`。

## 存储布局

```text
index.html
latest.json
health.txt
releases/v1.2.0/EasyTunnel-Setup-v1.2.0.exe
releases/v1.2.0/SHA256SUMS.txt
changelog/v1.2.0.md
bin/cloudflared.exe
bin/ngrok.exe
bin/SHA256SUMS.txt
channels/rc/index.html
channels/rc/latest.json
channels/rc/health.txt
releases/v1.2.1-rc.1/EasyTunnel-Setup-v1.2.1-rc.1.exe
releases/v1.2.1-rc.1/SHA256SUMS.txt
releases/v1.2.1-rc.1/CHANGELOG.md
releases/v1.2.1-rc.1/release.json
releases/v1.2.1-rc.1/bin/cloudflared.exe
releases/v1.2.1-rc.1/bin/ngrok.exe
releases/v1.2.1-rc.1/bin/SHA256SUMS.txt
```

版本目录中的对象采用不可变地址，上传后回读核对大小与 SHA256。候选版在 `channels/rc/` 切换下载入口，测试版使用 `channels/beta/`。稳定版更新根目录下载入口。GitHub 同步沿用已发布的安装包，已有 bin/ 依赖供客户端下载。

## 客户端下载行为

- 安装包：从下载页或 `latest.json` 手动下载；GitHub Releases 为备用地址。
- `cloudflared.exe`：优先从 `https://tunnel.0uu0.xyz/bin/cloudflared.exe` 下载，失败后回退 Cloudflare 官方源。
- `ngrok.exe`：优先从 `https://tunnel.0uu0.xyz/bin/ngrok.exe` 下载，失败后回退 ngrok 官方压缩包。
- 已有依赖直接复用；离线环境可提前把两个 exe 放入程序数据目录的 `bin` 文件夹。
- 应用内版本检查支持稳定、候选和测试频道，校验清单身份并在 R2 失败后查询 GitHub Releases。安装包通过详情页下载入口手动获取，自动下载、包校验和自动安装仍待实现。

## R2 准备

1. 在 R2 存储桶的“设置”中为 `easy-tunnel-r2` 绑定自定义域 `tunnel.0uu0.xyz`，等待状态为 Active。
2. 在 `0uu0.xyz` 的“重定向规则”中创建单一重定向：自定义筛选表达式为 `(http.host eq "tunnel.0uu0.xyz" and http.request.uri.path eq "/")`，目标为 `https://tunnel.0uu0.xyz/index.html`，状态码 `301`，并保留查询字符串。
3. 在存储桶根目录上传 `health.txt`，内容为 `EasyTunnel OK`。
4. 创建仅允许 Object Read & Write、且只作用于 `easy-tunnel-r2` 的 R2 API 令牌。
5. 保管 Access Key ID 和 Secret Access Key，不写入仓库、聊天记录或截图。

验证公网入口：

```powershell
curl.exe -fsS --connect-timeout 8 --max-time 20 "https://tunnel.0uu0.xyz/health.txt"
curl.exe -fsSI --connect-timeout 8 --max-time 20 "https://tunnel.0uu0.xyz/"
curl.exe -fsSL --connect-timeout 8 --max-time 20 --output NUL --write-out "%{http_code}\n" "https://tunnel.0uu0.xyz/"
```

预期分别返回 `EasyTunnel OK`、`301` 且 `Location` 指向 `/index.html`，以及最终 HTTP `200`。

## 构建安装包

```powershell
cd app
flutter analyze --no-pub
flutter test --no-pub
flutter build windows --release --no-pub `
  --build-name 1.2.1 --build-number 5 `
  --dart-define=EASY_TUNNEL_VERSION=1.2.1-rc.1 `
  --dart-define=EASY_TUNNEL_CHANNEL=rc `
  --dart-define=EASY_TUNNEL_BUILD_NUMBER=5
cd ..
powershell -NoProfile -ExecutionPolicy Bypass -File installer/build_installer.ps1 `
  -Version 1.2.1-rc.1 `
  -OutputDirectory "app\build\release_artifacts\v1.2.1-rc.1-package"
```

该命令从本次 Windows Release 构建结果打包，核对实际 Dart 版本和构建号。输出为 `app\build\release_artifacts\v1.2.1-rc.1-package\EasyTunnel-Setup-v1.2.1-rc.1.exe`。版本、构建号与频道参数须同 `pubspec.yaml` 对应。

## 准备依赖镜像

从官方来源获取当前 Windows x64 依赖，并用系统签名检查确认来源：

```powershell
$deps = "app\build\release_inputs\v1.2.1-rc.1"
New-Item -ItemType Directory -Path $deps -Force | Out-Null

curl.exe -fL -o "$deps\cloudflared.exe" `
  "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-windows-amd64.exe"
curl.exe -fL -o "$deps\ngrok.zip" `
  "https://bin.equinox.io/c/bNyj1mQVY4c/ngrok-v3-stable-windows-amd64.zip"
tar -xf "$deps\ngrok.zip" -C $deps

Get-AuthenticodeSignature "$deps\cloudflared.exe" | Format-List Status, SignerCertificate
Get-AuthenticodeSignature "$deps\ngrok.exe" | Format-List Status, SignerCertificate
```

两个文件的 `Status` 都应为 `Valid`。

## 生成发布文件

先执行 dry run，不访问 R2：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File installer/publish_release.ps1 `
  -Version 1.2.1-rc.1 `
  -Channel rc `
  -InstallerPath "app\build\release_artifacts\v1.2.1-rc.1-package\EasyTunnel-Setup-v1.2.1-rc.1.exe" `
  -CloudflaredPath "app\build\release_inputs\v1.2.1-rc.1\cloudflared.exe" `
  -NgrokPath "app\build\release_inputs\v1.2.1-rc.1\ngrok.exe" `
  -DryRun
```

文件生成在 `app\build\release_artifacts\v1.2.1-rc.1\`。检查 `publish-targets.json`、`channels/rc/` 的下载入口和版本目录中的完整校验文件。稳定预览使用纯版本号、匹配的 `pubspec.yaml` 和 `-Channel stable`。

## 从已发布 GitHub Release 同步到 R2

本地 publish_release.ps1 生成预览文件和 publish-targets.json。R2 同步由已发布的 GitHub Release 驱动。

1. 在仓库 Actions Secrets 设置 R2_ACCESS_KEY_ID 和 R2_SECRET_ACCESS_KEY，使用作用于 easy-tunnel-r2 的对象读写凭据。
2. 发布 GitHub Release 时附上对应版本的 EasyTunnel-Setup 安装包与 SHA256SUMS.txt。安装包的名称、长度和摘要须与发布版本一致。缺少校验文件时，GitHub 资产必须提供可信 SHA256 摘要。
3. Windows 发布工作流成功发布资产后调用 sync-r2。手动发布的 Release 也会触发相同同步流程。
4. 补同步时打开 Sync published release to R2 工作流，选择主分支并填写已发布的完整 Tag。

同步先核对版本目录中的不可变安装包、校验文件、CHANGELOG.md 和 release.json，完成 R2 原站及公网完整回读后切换频道清单，再刷新各频道页面和首页。相同版本内容冲突时保留已有对象，同频道版本回退会中止。首页优先显示稳定版，尚无稳定版时显示版本号最高的预发布版并标明频道。

版本与频道相关的 health.txt 包含 EasyTunnel OK、version 和 channel。公开校验请求带摘要与随机参数，以核对完整返回内容。

历史 v1.2.0 仅在 GitHub 预发布标志和已知安装包摘要匹配时归入 rc。SHA256 为 795587cbaf35bbf43637804ac3b2d69031d8735293338fed5f694f19d17b8676。

[Sync published release to R2](https://github.com/c898398828/easy_tunnel/actions/workflows/sync-r2.yml)
## 验证

```powershell
curl.exe -fsS "https://tunnel.0uu0.xyz/channels/rc/health.txt"
curl.exe -fsS "https://tunnel.0uu0.xyz/channels/rc/latest.json"
curl.exe -fSL --output "EasyTunnel-Setup-v1.2.1-rc.1.downloaded.exe" `
  "https://tunnel.0uu0.xyz/releases/v1.2.1-rc.1/EasyTunnel-Setup-v1.2.1-rc.1.exe"
Get-FileHash -LiteralPath "EasyTunnel-Setup-v1.2.1-rc.1.downloaded.exe" -Algorithm SHA256
```

GitHub 同步会自动下载并核对安装包、校验文件、版本说明和元数据的完整内容。手动验证时将下载包摘要同频道清单及 `SHA256SUMS.txt` 比较。

## 同步补发

为已发布的 Tag 重跑 Sync published release to R2，可修复缺失的下载页与频道入口。已有不可变对象必须同 GitHub 资产的完整内容一致，工作流会重新读取各频道清单后生成页面。
## GitHub 备用源

发布 GitHub Release 时使用标签 `v<version>` 和相同安装包文件名。备用下载地址为：

```text
https://github.com/c898398828/easy_tunnel/releases/download/v<version>/EasyTunnel-Setup-v<version>.exe
```

候选和测试标签对应 GitHub 预发布，稳定标签对应正式发布。GitHub 与 R2 使用同一安装包和摘要。CI 受账号设置阻塞时，可依据完成的本地验收记录创建预发布并上传这些资产。

## 回归检查

```powershell
cd app
flutter test --no-pub test/dependency_service_test.dart
cd ..
powershell -NoProfile -ExecutionPolicy Bypass -File installer/tests/publish_release_test.ps1
```
