# 飞秋 iOS 客户端（feiqiu）

自用侧载的 iOS 飞秋客户端：局域网 / Tailscale 内与 Windows 版飞秋、
已加入同一 TS 网络的 iPhone 互传消息和文件。界面简洁，两页搞定
（联系人 + 聊天）。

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

## 状态

骨架阶段：联系人页/聊天页占位 UI、UDP 2425 监听与单播探测、
GBK 编解码工具类初步实现。协议地基待探针在真实飞秋主机上验证后写满。
