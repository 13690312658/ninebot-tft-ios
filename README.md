# 九号 TFT —— iOS 版仪表刷写 / 主题工具

`miosflasher`（安卓版）的 iOS 移植版：SwiftUI 原生界面，纯 Swift 协议实现，不用电脑，iPhone 直连车机。

## 功能

| 模块 | 能力 |
| --- | --- |
| 设备 | BLE 扫描九号车辆（按车型码过滤）、连接、Encryption2 握手与认证、配对（按车把按键确认）、读取 DIS / TFT 版本 |
| 车机 Wi-Fi | 通过 BLE 读车机 Wi-Fi 的 SSID / 密码 / IP / 端口（寄存器 0xE3 / 0xEB / 0xEF / 0xF3），一键加入（NEHotspotConfiguration）或复制后手动连接 |
| 刷机 | 导入 D2X5 完整 4 分区 A/B 固件包 → 校验（D2X5 头、ZIP 内 4 分区 + 各自 MD5、BES 魔数）→ TCP 16868 IAP：BEGIN → 128B 分片（批量 ACK，断点续传）→ CRC32 → RESET |
| 主题 | 通过 TCP 16869 MTH1 协议：读目录（8 槽位）、上传 `.ntm`（NTM1 校验 + 384B 分片 + commit）、激活、删除；内置 6 套主题包（小米澎湃 OS·光域 / EVA 战术蜂窝 / BMW iDrive 8 / KTM 赛道·大数字 / 鸣潮·爱弥斯 星海唱片·隧者装甲），点一下直接加载 |
| 日志 | 全程日志，可复制 |

## 装到手机（没有 Mac 的做法）

这个工程交付的是**完整 Xcode 工程源码**，ipa 由 GitHub 云端 macOS 免费编译：

1. 在 GitHub 新建一个仓库（**公开 / Public**，公开仓库的 macOS 构建额度免费）。
2. 把本文件夹里的全部内容上传到仓库根目录（`project.yml`、`NinebotTFT/`、`.github/` 要在根目录）。
   - 网页端直接拖拽上传也行；命令行：`git init && git add -A && git commit -m "init" && git branch -M main && git remote add origin <你的仓库地址> && git push -u origin main`
3. 打开仓库的 **Actions** 页面，等 "Build Unsigned IPA" 跑完（约 3–5 分钟）。
4. 点开那次运行，最下面 **Artifacts** 里下载 `NinebotTFT-unsigned-ipa.zip`，解压得到 `NinebotTFT-unsigned.ipa`。
5. 打开 **全能签** → 导入 ipa → 用你自己的证书签名 → 安装。
   - iOS 需在 设置 → 通用 → VPN与设备管理 里信任对应证书描述文件。

也可以手动触发：Actions → Build Unsigned IPA → Run workflow。

## 使用流程

1. 打开车辆电源（仪表亮起），手机蓝牙打开，App 停在「设备」页。
2. 点「扫描车辆」，选中自己的车（名字一般以 NB / Ninebot 开头，列表里也显示车型）。
3. 连上后：
   - 车辆存过密钥且本机有 → 自动登录。
   - 否则点「开始配对（需按车把按键确认）」，60 秒内按一下车把上的按键。配对成功后密钥存钥匙串，下次自动登录。
4. 认证成功后会自动读取 DIS / TFT 版本，并可以点「从车辆读取 Wi-Fi 信息」。
5. 点「加入车机 Wi-Fi（一键连接）」；如果系统不给连（见下方说明），就复制 SSID / 密码到系统设置里手动连。
6. 「刷机」页：固件已内置在 App 里（改版 mios-tft.bin + 原厂 2.5.15 回退包），点「内置固件」里对应按钮直接加载 → 填入 IP/端口（可用「从 BLE 读取的 Wi-Fi 信息填入」）→「测试连通」→「开始刷入」。也可以继续用「选择固件包」从文件里导入。
7. 「主题」页：「内置主题」里点一套（不用选文件）→ 填车机 IP →「上传主题」（可勾选上传后立即激活）；也可以「选择 .ntm 文件」从文件导入 → 可切换 / 删除槽位。
   - 内置主题：小米澎湃 OS · 光域（全量版，上游置顶推荐）、EVA 战术蜂窝、BMW iDrive 8、KTM 赛道 · 大数字（来自 `ampm801031-ux/ninebot-tft-miui-firmware`），鸣潮 · 爱弥斯 星海唱片 / 隧者装甲 v1.2.0（来自 `huoranxuanyuan/MiOS-NTM-Aemeath`）。
   - 主题适配 `tft_2.5.15` / `mios-tft`；鸣潮两套 v1.2.0 适配 MiOS v1.6.5 固件（新增氮气加速动效与主题管理入口）。
   - 内置固件与小米主题已同步 v1.7.0（2026-12-26）：新增 SU7 Ultra 赛道测速秒表、四栏功率/电压遥测、车把快捷键短按/长按独立配置（文件经 SHA-256 与上游发布校验一致）；EVA/BMW/KTM 三套主题与 v1.6.5 版一致，鸣潮爱弥斯两套仍为适配 v1.6.5 的 v1.2.0。
   - 重新上传新版主题不会自动覆盖正在启用的旧槽位，更新前先在主题列表里删掉旧槽位。

## 重要说明

- **iOS 没有 Wi-Fi Direct API**。这里用 BLE 读出来的 SSID + 密码走 `NEHotspotConfiguration` 加入车机热点。
  - 为了让「全能签 / 自签」各种证书都能装得上，**默认构建没有加 `HotspotConfiguration` 权限**，所以「一键连接」大概率会提示没权限——这时到 系统设置 → 无线局域网 手动选那个 SSID 并输入密码即可（App 里有复制密码按钮），后面的 TCP 16868 / 16869 完全一样。
  - 如果你的签名证书支持 Hotspot Configuration，想用一键连接：在 `project.yml` 的 `NinebotTFT:` 下加回下面三行，提交后重新跑 Action 即可。
    ```yaml
    entitlements:
      path: NinebotTFT/NinebotTFT.entitlements
      properties:
        com.apple.developer.networking.HotspotConfiguration: true
    ```
- **刷机有风险**：车辆必须静止、通电、不锁车；传输约 8–12 秒，之后仪表重启写 4 个分区约 30–60 秒，期间不能断电。
- 固件包要求：明文 D2X5 头、头版本 0x02050F（2.5.15）、ZIP 内含 `nuttx_ota.bin` / `nuttx_ap.bin` / `nuttx_a7.bin` / `nuttx_a7_psram_xip.bin` 及各自 16 字节 `.md5`，并带 BES 尾部魔数。
- 本工程**只做了代码层的协议对齐**，没有在真车上跑过；第一次上机建议先只做「连接 / 读版本 / 读 Wi-Fi / 读主题目录」这些只读操作，确认链路通了再刷写。
- 不上传任何数据，所有通信都在手机与车辆之间。

## 工程结构

```
project.yml                     XcodeGen 工程描述
.github/workflows/build-ipa.yml 云端构建无签名 ipa
NinebotTFT/
  Bundled/                      打包进 App 的资源（固件 bin + 主题 ntm）:
    mios-tft.bin / Stock_TFT_2.5.15_FullAB_Rollback.bin
    theme_xiaomi_os.ntm / theme_eva_system01.ntm
    theme_bmw_id8.ntm / theme_ktm_track_big.ntm
    theme_aemeath_record.ntm / theme_aemeath_armor.ntm
  App.swift                     入口 + TabView
  DeviceView.swift              设备页
  FlashView.swift               刷机页 + FlashModel
  ThemeView.swift               主题页 + ThemeModel
  LogView.swift                 日志页
  BLEManager.swift              CoreBluetooth：扫描/连接/Encryption2/寄存器
  NinebotCrypto.swift           Encryption2（SHA1 + AES-128-ECB + 计数器流 + MAC）
  PairingKeyStore.swift         配对密钥（钥匙串）
  WiFiLink.swift                NEHotspotConfiguration 加入车机 Wi-Fi
  WifiOtaClient.swift           TCP 16868 刷机 + D2X5 包校验
  MiniZip.swift                 固件包内 ZIP 解析（deflate 解压）
  ThemeClient.swift             TCP 16869 MTH1 主题协议
  TCPSocket.swift               POSIX TCP 封装
  Crc32.swift / Support.swift / Models.swift / AppLog.swift
```
