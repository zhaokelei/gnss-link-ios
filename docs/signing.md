# 签名与安装

iOS 不像 Android 可以随便装 APK。没有付费开发者账号时，用「未签名 IPA + 本地重签」这条路；有证书则让 CI 直接签。

CI 会自动判断：仓库 secrets 里配了 `SIGNING_P12_BASE64` 就走签名路径，否则产出未签名 IPA。

## 方式一：未签名 IPA + Sideloadly 重签（免费，推荐）

免费 Apple ID 就能签，代价是 **7 天有效期**，到期重签一次；同时最多签 3 个 App。

1. 在 Actions 里下载 `gnsslink-ipa` artifact，解压得到 `GNSSLink-x.y.z-unsigned.ipa`
2. Windows / macOS 安装 [Sideloadly](https://sideloadly.io/)
3. iPhone 用数据线连电脑，Sideloadly 会自动识别设备
4. 把 IPA 拖进 Sideloadly，`Apple ID` 填自己的账号，点 Start
5. 首次安装后到 iPhone 的 设置 → 通用 → VPN 与设备管理，信任对应开发者描述文件
6. 打开 App，允许「定位」「本地网络」

AltStore 也是同样思路，只是需要电脑端常驻 AltServer，适合长期自动续签。

免费账号的限制都来自 Apple，绕不过去：7 天、3 个 App、无法使用推送等部分能力。

## 方式二：CI 自动签名（需要付费开发者账号 $99/年）

需要准备四个东西：

| 内容 | 怎么拿 |
|---|---|
| `.p12` 证书 | 钥匙串导出开发者证书（含私钥） |
| 描述文件 `.mobileprovision` | 开发者后台创建，类型选 Development 或 Ad-hoc，**必须包含目标设备 UDID** |
| Team ID | 开发者账号的 10 位标识 |
| 描述文件名称 | 创建时填的 Name，不是文件名 |

转成 secrets 需要 base64：

```bash
base64 -i cert.p12 | pbcopy                 # macOS
base64 -w 0 cert.p12 > cert.p12.b64         # Linux / Git Bash
```

在仓库 Settings → Secrets and variables → Actions 里添加：

| Secret | 内容 |
|---|---|
| `SIGNING_P12_BASE64` | `.p12` 的 base64 |
| `SIGNING_P12_PASSWORD` | 导出 `.p12` 时设的密码 |
| `PROVISIONING_PROFILE_BASE64` | `.mobileprovision` 的 base64 |
| `PROVISIONING_PROFILE_NAME` | 描述文件的 Name |
| `APPLE_TEAM_ID` | 10 位 Team ID |

推送后 CI 会导入证书、编译、打包出 `GNSSLink-x.y.z-signed.ipa`，可以直接装到描述文件里登记过的设备。

Ad-hoc 签名的 IPA 只能装在 UDID 列表内的设备上；要给别人用就得先把对方 UDID 加进描述文件。

## 仓库可见性与 Actions 额度

私有仓库跑 macOS runner 会按 10 倍消耗账户额度。编译时临时转公开可以省掉这笔开销：

```bash
gh repo edit zhaokelei/gnss-link-ios --visibility public --accept-visibility-change-consequences
gh repo edit zhaokelei/gnss-link-ios --visibility private --accept-visibility-change-consequences
```

安全提醒：公开期间代码、提交历史、Actions 日志全部对外可见。**绝对不要把证书、密码写进仓库或日志**；secrets 本身不会暴露，但 `echo` 出来就会。

## 装不上时排查

| 现象 | 原因 |
|---|---|
| 提示「无法安装，因为无法验证其完整性」 | IPA 未签名 / 签名已过期，重签 |
| 提示「未受信任的开发者」 | 去 设置 → 通用 → VPN 与设备管理 信任 |
| 装完闪退 | 描述文件不包含这台设备的 UDID |
| 7 天后打不开 | 免费证书过期，重新签一次 |
| 能装但定位不更新 | 权限只给了「使用期间」，改成「始终允许」 |
