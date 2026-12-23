# 安全政策 (Security Policy)

## 适用版本

目前受安全支持的版本如下：

| 版本 | 是否支持安全更新 |
| :--- | :--- |
| `v1.1.x` | :white_check_mark: 当前支持 |
| `< v1.1.0` | :x: 不再支持 |

---

## 本地凭据与安全设计原则

Easy Tunnel 在设计上严格遵循以下本地数据与安全规范：
1. **本地存储与明文提醒**：用户的 Cloudflare API Token、Tunnel Token、ngrok Authtoken 等凭据仅保存在本机 `%APPDATA%\dev.easytunnel\config.json` 或便携目录 `data/config.json` 中，**绝不上报至任何远程服务器或分析平台**。当前版本仍为本地 JSON 明文持久化，请妥善保管本地及便携目录权限，切勿将 `data/config.json` 提交到公共仓库或随意共享。
2. **界面脱敏展示**：所有界面在展示凭证信息时均强制进行掩码脱敏（例如 `cfat****cc28`）。
3. **跨设备复制提醒**：若整包复制便携目录到另一台电脑，软件会自动校验本机 `device.json` 标识与隧道 `ownerDeviceId` 并在界面提示归属差异，避免多设备误复用同一独立 Tunnel。
4. **子进程生命周期受控**：主进程退出时执行级联树终止（`taskkill /F /T`），并在停止单个隧道时校验终止结果，避免遗留无守护的隧道子进程导致公网暴露风险。

---

## 报告安全漏洞

如果你发现了 Easy Tunnel 中的安全隐患或潜在漏洞（如凭据泄露风险、越权端口接管等）：
- **请勿** 直接在公共 GitHub Issues 提出安全漏洞；
- 请通过 GitHub 的 **Security Advisory (Report a vulnerability)** 渠道私密提交；
- 收到报告后，维护团队将在 48 小时内确认并评估影响范围，并在发布安全补丁后适时公布致谢。
