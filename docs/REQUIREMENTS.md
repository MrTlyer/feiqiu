# 飞秋 iOS 客户端 — 需求文档

日期：2026-12-23（立项）
定位：局域网 / Tailscale 内实时消息与文件互传，界面简洁，微信/QQ 的轻量替代。
与 Windows 版飞秋互通。自用侧载版。

## 使用场景（已确认）

- 互传对象：本人 Tailscale 账号下的 Windows 主机、已加入同一 TS 网络的
  其他人的 iPhone。
- 发布方式：自用侧载，SideStore 独立安装（占一个免费签名名额，
  7 天续签走现有自动化）。
- 构建路线：GitHub Actions macOS runner 云构建未签名 IPA，
  SideStore 签名安装。不依赖本地 Mac。

## 关键约束：iOS 广播发现走不通

- iOS 上发送/接收 UDP 广播（和组播）需要 Apple 单独批准的
  `com.apple.developer.networking.multicast` entitlement，须由付费开发者
  账号持有人向 Apple 申请。免费账号 SideStore 签名基本拿不到。
- 替代方案（MVP 采用）：
  1. **子网单播扫描**：对当前 Wi-Fi 的 /24 网段逐个 IP 单播发送
     IPMSG BR_ENTRY 探测包（UDP 2425），在线的飞秋会单播回复 ANSENTRY，
     据此建联系人列表。254 个探测包，局域网内几秒完成，不需要广播
     权限，只需要「本地网络」权限。
  2. **手动添加**：IP / MagicDNS 域名存为常用联系人，Tailscale 场景
     走这条（TS 下广播本来也过不去）。
  3. 扫描结果与手动联系人合并去重，按 IP 标识，显示昵称/主机名/在线状态。
- 若将来走付费开发者账号 + 申请 multicast entitlement，可再补真广播发现。

## 协议要点（IP Messenger，飞秋兼容）

- 端口：UDP 2425 消息与发现；TCP 2425 文件传输。
- 包格式：`版本:包号:发送者名:主机名:命令字:附加信息`，命令字低 8 位为
  命令、高 24 位为选项标志（如送达确认 SEND_CHECKOPT、附件
  FILEATTACHOPT、UTF8OPT）。
- **编码**：Windows 飞秋按 GBK/CP936 收发。iOS 端发送默认编码 GBK，
  含 GBK 外字符（如 emoji）时改 UTF-8 并置 UTF8OPT；接收按 UTF8OPT 位
  判断，无此位按 GB18030 解码。否则中文必乱码。
- **文件是拉取模型**：发送方先发带附件信息（文件名/大小/修改时间）的
  消息，接收方再用 TCP 连发送方 2425 发 GETFILEDATA 拉取。发送方必须
  在接收方拉取期间保持在线、App 在前台（或至少未被系统挂起）。
- 送达确认：发送带 SEND_CHECKOPT，对方回 RECVMSG 后显示已送达。

## MVP 范围

1. 联系人页：子网单播扫描发现 + 手动添加（IP / MagicDNS），在线状态，
   常用联系人持久化。
2. 一对一文字消息：发送/接收、送达确认、本地聊天记录保存。
3. 文件发送/接收：系统文件选择器选文件、图片；接收存到 App 沙盒并可
   分享/保存到相册；传输进度、取消。
4. 界面两页：联系人页 + 聊天页。设置页只放昵称、端口（默认 2425）、
   扫描网段开关。
5. 首次运行引导授予「本地网络」权限；权限被拒时给出明确提示。

## 明确不做（MVP）

群聊、语音/视频、离线消息与推送（无服务器做 APNs，后台收不到消息，
打开 App 才收）、账号体系、朋友圈类功能、文件夹传输、消息加密
（飞秋/IPMSG 的 RSA+AES 加密后续版本再评估）。

## 平台与发布约束

- **构建**：GitHub Actions macOS runner + XcodeGen 生成工程，
  `xcodebuild` 无签名编译 `.app`，打包未签名 IPA 为 artifact。
- **安装**：SideStore 独立安装，7 天续签。
- **Loon 共存**：Loon VPN 开着时 UDP 2425 流量可能进 TUN 被规则接管。
  需实测：局域网单播扫描、TS 单播在 Loon 开/关两种状态下是否都通；
  必要时在 Loon 加局域网网段 / 2425 端口 DIRECT 规则。
- **后台**：App 切后台后收不到新消息、文件拉取会中断，这是无服务器
  方案的固有边界，MVP 接受并在界面上明示。

## 验收标准（MVP）

1. 同一 Wi-Fi：iPhone 扫描能发现 Windows 飞秋联系人，双向文字消息
   中文不乱码，送达确认正确。
2. 同一 Wi-Fi：双向各传一个文件（含中文文件名、≥10MB），进度与
   完整性正确。
3. Tailscale：手动添加对方 TS IP/MagicDNS 后，异地双向消息与文件
   互传成功（Loon 开着的状态下测）。
4. 杀掉 App 重开：常用联系人与聊天记录还在。

## 立项前待验证（协议探针）

`tools/feiq_probe.py` 在装有飞秋的 Windows 主机旁验证三个地基假设：
单播 BR_ENTRY 能否收到 ANSENTRY、GBK 中文消息显示与 RECVMSG 确认、
飞秋发来的中文解码是否乱码。探针通过后再按此协议写满 iOS 端；
文件拉取（TCP GETFILEDATA）探针待消息三步通了再加。

## 2026-12-23 追加：左滑删除与文件收发（0.2.0）

- 联系人行左滑删除：手动与扫描发现的联系人都可删；删除同时清聊天
  记录，已接收文件保留在 Documents/Received。被删地址记入抑制名单
  并持久化，子网扫描/ANSENTRY 不再带回；对方主动发消息或手动重新
  添加时恢复。
- 文件发送/接收按 IPMSG 拉取模型实现：SENDMSG + FILEATTACHOPT
  （附件信息 `fileID:文件名:大小:修改时间:属性:`，hex 字段，GBK
  文件名，GBK 外字符走 UTF8OPT），接收方 TCP 2425 发 GETFILEDATA
  （`packetID:fileID:offset`，hex）拉取原始字节；RELEASEFILES 撤销
  待发。支持文件选择器、进度、取消、失败重试、接收后分享；待发
  文件复制到 Documents/Outgoing，App 重开后仍可被拉取。文件夹
  附件暂不支持，收到时记录日志并忽略。
- 网络条件：收文件依赖 UDP 通知入站（TS 下 Loon UDP 入站问题同
  文字消息）；发文件依赖 TCP 2425 入站，TS + Loon 场景需
  `peer-passthrough-ports` 放行 2425（TCP 透传）。
