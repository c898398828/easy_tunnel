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
```

版本目录中的安装包和校验文件不应覆盖。发布新版本时新增 `releases/v<version>/`，最后再更新根目录的 `latest.json` 和 `index.html`。

## 客户端下载行为

- 安装包：从下载页或 `latest.json` 手动下载；GitHub Releases 为备用地址。
- `cloudflared.exe`：优先从 `https://tunnel.0uu0.xyz/bin/cloudflared.exe` 下载，失败后回退 Cloudflare 官方源。
- `ngrok.exe`：优先从 `https://tunnel.0uu0.xyz/bin/ngrok.exe` 下载，失败后回退 ngrok 官方压缩包。
- 已有依赖直接复用；离线环境可提前把两个 exe 放入程序数据目录的 `bin` 文件夹。
- 当前版本尚未加入应用内自动更新器。`latest.json` 为后续版本提供稳定接口。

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
flutter build windows --release --no-pub
cd ..
powershell -NoProfile -ExecutionPolicy Bypass -File installer/build_installer.ps1
```

输出为 `dist\EasyTunnel-Setup-v<version>.exe`。

## 准备依赖镜像

从官方来源获取当前 Windows x64 依赖，并用系统签名检查确认来源：

```powershell
$deps = "app\build\release_inputs\v1.2.0"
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
  -Version 1.2.0 `
  -Channel rc `
  -CloudflaredPath "app\build\release_inputs\v1.2.0\cloudflared.exe" `
  -NgrokPath "app\build\release_inputs\v1.2.0\ngrok.exe" `
  -DryRun
```

文件生成在 `app\build\release_artifacts\v1.2.0\`。检查 `latest.json`、`index.html` 和 `SHA256SUMS.txt` 后再上传。正式版把 `-Channel rc` 改为 `-Channel stable`。

## 上传到 R2

使用 R2 API 令牌时，可以交互输入凭据，避免写入 PowerShell 历史：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File installer/publish_release.ps1 `
  -Version 1.2.0 `
  -Channel rc `
  -CloudflaredPath "app\build\release_inputs\v1.2.0\cloudflared.exe" `
  -NgrokPath "app\build\release_inputs\v1.2.0\ngrok.exe" `
  -Upload -PromptForCredentials
```

也可以提前把 `R2_ACCESS_KEY_ID` 和 `R2_SECRET_ACCESS_KEY` 设置为当前 PowerShell 会话的环境变量，再执行 `-Upload`。

脚本使用 Windows 自带 `curl.exe` 的 AWS Signature V4 支持上传，顺序为：

1. `bin/` 依赖和校验文件。
2. 版本目录中的安装包和校验文件。
3. 版本说明。
4. `latest.json`。
5. `index.html`。

因此安装包上传失败时，根目录的 `latest.json` 不会提前指向不完整的版本。

## 验证

```powershell
curl.exe -fsS "https://tunnel.0uu0.xyz/health.txt"
curl.exe -fsS "https://tunnel.0uu0.xyz/latest.json"
curl.exe -fsSI "https://tunnel.0uu0.xyz/releases/v1.2.0/EasyTunnel-Setup-v1.2.0.exe"
curl.exe -fsSI "https://tunnel.0uu0.xyz/bin/cloudflared.exe"
curl.exe -fsSI "https://tunnel.0uu0.xyz/bin/ngrok.exe"
```

上传脚本会在写入 `latest.json` 和 `index.html` 后自动执行这些检查。

## 手动上传

没有 API 令牌时，先运行 `-DryRun`，再把 `app\build\release_artifacts\v1.2.0\` 中的文件按原相对路径上传到 R2 存储桶。`health.txt` 保留在根目录。

## GitHub 备用源

发布 GitHub Release 时使用标签 `v<version>` 和相同安装包文件名。备用下载地址为：

```text
https://github.com/c898398828/easy_tunnel/releases/download/v<version>/EasyTunnel-Setup-v<version>.exe
```

当前 GitHub Actions 受计费锁定影响时，需要在 GitHub 网页手动创建 Release 并上传安装包；本地 R2 发布不依赖 Actions。

## 回归检查

```powershell
cd app
flutter test --no-pub test/dependency_service_test.dart
cd ..
powershell -NoProfile -ExecutionPolicy Bypass -File installer/tests/publish_release_test.ps1
```
