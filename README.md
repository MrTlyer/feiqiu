# 飞秋 iOS 客户端（feiqiu）

自用侧载的 iOS 飞秋客户端：局域网 / Tailscale 内与 Windows 版飞秋、
已加入同一 TS 网络的 iPhone 互传消息和文件。界面简洁，两页搞定
（联系人 + 聊天）。

Windows 版飞秋官网下载：http://www.feiq18.com/ （官网唯一网站，2013 正式版）。
Tailscale 客户端官网下载：https://tailscale.com/download （iOS / macOS / Windows 均在此下载）。

需求与关键约束见 docs/REQUIREMENTS.md。
协议探针见 tools/feiq_probe.py。

## 安装（SideStore）

1. 在本仓库 Releases 下载最新版 `Feiqiu-vX.Y.Z.ipa`（未签名包）；
2. 用 SideStore 独立安装（占一个免费签名名额，7 天续签）；
3. 首次运行授予「本地网络」权限；
4. 打开后先看底部版本号和日志首行，确认装的是刚下载的版本。

IPA 内不含任何人的 Tailscale 地址、账号或联系人信息：
联系人只保存在各自手机本地，TS 联系人需自己手动添加 IP / MagicDNS 域名。

## 功能

- 联系人：局域网子网单播扫描发现 + 手动添加 IP / MagicDNS 域名；
  同一台设备的 WiFi / TS 两个地址会自动合并为一个联系人，
  WiFi 发不通时自动改走 TS。左滑删除联系人（聊天记录一并删除，
  已接收文件保留；删除后扫描不会带回，对方发消息或手动重新添加则恢复）。
- 文字消息：GBK 编码与 Windows 飞秋互通，送达确认。
  长按消息可复制，拖动选区可只复制部分文字。
- 聊天标题显示当前使用的 IP 及 WiFi / TS 通道。
- 文件发送/接收：IPMSG 拉取模型，带进度、取消、失败重试，
  接收文件存 Documents/Received 并可分享（「文件」App 里也能看到）。
  文件夹传输暂不支持。
- 图片/视频接收：Windows 飞秋粘贴发送的截图（大图、小图均可）
  直接在气泡里显示缩略图，点按全屏预览（双指缩放、拖动平移、
  单击/双击退出）；视频显示缩略图，点按播放。
- 相册发送：聊天页点图片按钮可从相册选照片/视频发送
  （照片自动转 JPEG，Windows 飞秋可直接显示）；回形针按钮
  仍可发送任意文件。
- 主界面底部显示本机内网 IP 与 TS IP。
- WOL 网络唤醒：主界面左上电源图标进入，添加设备（名称 / MAC /
  目标 TS IP、IPv6、域名或局域网广播地址 / 端口默认 9），
  勾选后点 BOOT 发送魔术包，发送后自动探测并显示已唤醒 / 未唤醒；
  域名目标会显示解析后的真实 IP，长按行可复制解析 IP / 域名 / MAC，
  发送与探测过程都记入调试日志（搜「WOL」）。
  导出/导入备份同时涵盖联系人与 WOL 唤醒列表。

## 文件传输的网络条件（重要）

- **局域网直连**：收发文件均正常。
- **原生 Tailscale 客户端**（含蜂窝网络）：收发文件正常。
- **经 Loon 的 Tailscale**：文字消息正常，但文件发送可能失败。
  已实测定位：Loon 会改写出站源 IP / 端口，Windows 飞秋按源 IP
  校验拉取连接时会拒绝（部分 Windows 飞秋版本严格校验，部分不校验）。
  这是 Loon 的 NAT 行为，App 侧无法控制。发文件时请改用局域网，
  或临时关 Loon、用原生 Tailscale 客户端。
  另外 Loon 的 Tailscale 节点需把 2425 加进 `peer-passthrough-ports`
  （如 `peer-passthrough-ports="2425,49152-65535"`），
  否则对方的拉取连接进不了手机。
- 发送文件后保持 App 前台，直到对方接收完成。
- 主界面 TS IP 显示「未检测」是正常现象：经 Loon 的 Tailscale
  是应用层组网，没有系统网络接口，App 枚举不到 TS 地址；
  切换到原生 Tailscale 客户端后回主界面刷新即可显示。
  关闭 Loon 的「出口 Fake IP」对此不起作用，不要关。

## 与 Tailscale App 配合使用

- 推荐组合：手机装原生 Tailscale App 并开启，飞秋即可经 TS
  与异地设备互传消息/文件（v0.6.6 已实测原生 TS 开启时运行正常，
  含 WOL 唤醒）。
- WOL 唤醒异地电脑：目标填域名（解析到公网 IPv6）或 TS IP 均可；
  经 Loon 的 Tailscale 时，IPv6 魔术包可能发不出去（日志显示
  0 次成功），此时关 Loon、改用原生 Tailscale App 再唤醒。
- 被唤醒的 Mac 需在系统设置开启「唤醒以供网络访问」，
  合盖未接电源时可能不唤醒；Mac 睡眠时其 Tailscale 会断开，
  唤醒后不会自动上线，需解锁登录或在 Mac 上运行 Tailscale 的
  up 命令（先经公网 IPv6 SSH 登录 Mac 再执行亦可）。
- Loon 与原生 Tailscale 不能同时开（iOS 只有一个 VPN 槽位），
  按场景切换：日常分流用 Loon，发文件 / WOL 唤醒用原生 TS。

## 构建（GitHub Actions）

推送到 `main` 分支后，`.github/workflows/build.yml` 在 macOS runner 上
用 XcodeGen 生成工程、无签名编译并打包未签名 IPA；
也可以在 Actions 页面手动触发（workflow_dispatch）。
macOS runner 排队超时被取消是 GitHub 容量问题，不是代码问题，Re-run 即可。
