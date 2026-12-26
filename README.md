# 飞秋 iOS 客户端（feiqiu）

自用侧载的 iOS 飞秋客户端：局域网 / Tailscale 内与 Windows 版飞秋、
已加入同一 TS 网络的 iPhone 互传消息和文件。界面简洁，两页搞定
（联系人 + 聊天）。

Windows 版飞秋官网下载：[http://www.feiq18.com/](http://www.feiq18.com/)
（官网唯一网站，2013 正式版）。

需求与关键约束见 [docs/REQUIREMENTS.md](docs/REQUIREMENTS.md)。
协议探针见 [tools/feiq_probe.py](tools/feiq_probe.py)。

## 构建（GitHub Actions）

推送到 `main` 分支后，`.github/workflows/build.yml` 在 macOS runner 上：

1. 用 XcodeGen 按 `project.yml` 生成 Xcode 工程；
2. `xcodebuild` 无签名编译（`CODE_SIGNING_ALLOWED=NO`）；
3. 把 `.app` 打包成未签名 `Feiqiu.ipa` 并上传为 workflow artifact。

也可以在 Actions 页面手动触发（workflow_dispatch）。

## 安装（SideStore）

> 占位：首个可用 IPA 构建成功后补全步骤。

1. 从 GitHub Actions 下载 `Feiqiu-unsigned-ipa` artifact，解出 `Feiqiu.ipa`；
2. 用 SideStore 安装（独立安装，占一个免费签名名额，7 天续签）；
3. 首次运行授予「本地网络」权限。

## 功能

- 联系人：局域网子网单播扫描发现 + 手动添加 IP / MagicDNS 域名；
  左滑删除联系人（聊天记录一并删除，已接收文件保留；删除后扫描
  不会带回，对方发消息或手动重新添加则恢复）。
- 文字消息：GBK 编码与 Windows 飞秋互通，送达确认。
- 文件发送/接收：IPMSG 拉取模型。发送方用 UDP SENDMSG
  （FILEATTACHOPT）通知，接收方点「接收」后用 TCP 2425 发
  GETFILEDATA 拉取；带进度、取消、失败重试，接收文件存
  Documents/Received 并可分享（「文件」App 里也能看到）。
  文件夹传输暂不支持。

## 文件传输的网络条件（重要）

- **收文件**：先要收到对方的 UDP 通知包，拉取本身是手机主动外连
  TCP，一般没问题。TS 场景下若 UDP 入站被 Loon 挡住（已知待验证
  问题），文件通知同样收不到。
- **发文件**：对方要 TCP 连进手机的 2425 拉取。局域网直连没问题；
  Tailscale + Loon 场景下，Loon 的 Tailscale 节点必须把 2425 加进
  `peer-passthrough-ports`（如 `peer-passthrough-ports="2425,49152-65535"`），
  否则对方拉取连接进不了手机。发送后保持 App 前台直到对方接收完。

## 状态

文字消息已实测可发；TS 场景入站接收待调试日志验证（怀疑 Loon
UDP 入站不透传）。文件收发与左滑删除为 0.2.0 新增，待实测。

## TS 场景 Windows 飞秋不认手机在线：排查（2026-12-24）

已确认：Loon 1035 起 UDP 入站透传生效，Windows 的包能进手机，
App 也回复了 ANSENTRY（源端口 2425），但 Windows 诊断仍判失败。
0.2.5 修了 ANSENTRY/BR_ENTRY 的 extra 格式（`昵称\0分组\0`，
此前缺结尾空字节），并对诊断的 NOOPERATION 探测也回 ANSENTRY。

若仍不认在线，怀疑回复的**源 IP** 不是手机的 Tailscale IP：
经 Loon TUN 出站时源地址可能被改写成 TUN/局域网地址，Windows
按源 IP 匹配联系人就会忽略。App 侧无法控制出站源 IP。验证方法：
在 Windows 上用 Wireshark 抓 UDP 2425，看 ANSENTRY 包的源 IP:端口
是否为手机的 TS IP:2425；调试日志里「新入站连接」的本地端点和
ANSENTRY 全包 hex 可对照。若源 IP 不对，是 Loon UDP 透传的源地址
翻译问题，需反馈 Loon 开发者。
