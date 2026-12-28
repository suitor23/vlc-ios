<h3 align="center">
  <a href="https://www.videolan.org/images/vlc-ios/readme_banner.png">
  <img src="https://www.videolan.org/images/vlc-ios/readme_banner.png?raw=true" alt="VLC-iOS banner">
  </a>
</h3>

# VLC for iOS —— 个人定制版（简体中文说明）

本仓库是 [VLC for iOS](https://code.videolan.org/videolan/vlc-ios) 的个人定制分支，用于解决中文字幕显示问题，增加两个国内网盘的数据源，并为英文视频提供实时中文字幕（外挂字幕翻译 + 设备端语音识别）。源码基于上游 `master`，VLCKit 通过 SwiftPM 引用官方预编译二进制（未修改 libvlc 内核）。

- 上游仓库：<https://code.videolan.org/videolan/vlc-ios>
- GitHub 镜像：<https://github.com/videolan/vlc-ios>
- 本分支：`suitor23/vlc-ios`（`master` 分支含全部定制提交）
- 构建方式：GitHub Actions（macOS 运行器）产出**未签名 IPA**，本地用 Sideloadly 自签安装

---

## 一、相对上游的改动

### 1. 字幕文本编码默认值改为 GB18030

VLC 的字幕解码器（`modules/codec/subsdec.c`）按“容器声明 → 用户设置 → 系统码页”的顺序决定字幕编码。上游把默认值设为 `Windows-1252`（西欧编码），于是 GBK/GB2312 编码的中文字幕会被按西欧编码解码，出现“锟斤拷”式乱码。

本分支把默认值改为 `GB18030`（向下兼容 GB2312/GBK，并覆盖繁体常用字）：

| 位置 | 改动 |
|---|---|
| `Sources/Headers/VLCConstants.h` | `kVLCSettingTextEncodingDefaultValue` → `GB18030` |
| `Sources/Headers/VLCTVConstants.h` | 同上（tvOS） |
| `Resources/iOS/Settings.bundle/Root.plist`、`Root.inApp.plist` | 编码选择器 `DefaultValue` → `GB18030` |
| `Resources/tvOS/Settings.bundle/Root.plist`、`Root.inApp.plist` | 同上（tvOS） |

UTF-8 字幕不受影响：libvlc 的 `subsdec-autodetect-utf8`（默认开启）会先判断是否为合法 UTF-8，是则原样使用，只有非 UTF-8 才按设定编码转换。

设置入口：**设置 → 字幕 → 文本编码**，可在 自动（UTF-8）/ 简体中文（GB18030）/ 繁体中文（Big5）/ UTF-8 等之间切换。

### 2. 英文视频实时中文字幕（外挂字幕翻译 + 语音识别）

- 代码：`Sources/Playback/Subtitles/AutoTranslate/`
- **外挂英文字幕（第一期）**：视频同目录存在英文字幕（`影片.en.srt`、`影片.eng.srt`，或无语言标记的 `影片.srt` 且内容非中文）时，边播放边逐句翻译成中文，以独立字幕层叠加显示——libvlc 渲染的英文字幕保持原位不被遮挡，中文显示在上方。
- **内嵌字幕 / 无字幕（第二期）**：同目录没有可用英文字幕时，自动改用**设备端语音识别**：直接从视频文件读取音轨（AVAssetReader，不经 libvlc），用系统 `SFSpeechRecognizer`（强制 on-device，免费、无时长限制、音频不出设备）实时听写英文对白，逐句送翻译，画面同时显示「中文译文 + 正在听写的英文」。
- 翻译通道：必应翻译网页端点（`cn.bing.com`，无需 API Key，国内可达）；多句合并请求，失败自动重试并回退逐句。
- 开关：播放界面右侧中部的气泡按钮，点击开/关，状态自动记忆；关闭后不加载、不识别、不请求网络。
- 保护逻辑：检测到同目录字幕为中文（如 `影片.zh.srt`）时不会启动翻译/识别，避免在已有中文字幕的视频上叠加噪声。

### 3. 新增百度网盘（百度网盘开放平台）

- 代码：`Sources/Cloud/Services/BaiduNetdisk/`
- 协议：百度网盘开放平台 OAuth 2.0 + `xpan` 接口（文件列表、`filemetas` 直链）
- 功能：浏览目录、在线播放、下载到本机
- 登录：需自备开发者应用（见下文），App 内输入 AppKey/SecretKey 后，通过“打开授权页面 → 复制授权码 → 粘贴授权码”完成授权；令牌 30 天有效并自动续期
- 播放：直链请求带 `User-Agent: netdisk`（百度直链的 UA 白名单要求），由 VLC 原生 HTTP 模块跟随 302 跳转播放
- 下载：独立下载队列，写入 App 的“文件”目录，完成后通知媒体库

### 4. 新增天翼云盘（中国电信 e.189.cn）

- 代码：`Sources/Cloud/Services/TianyiCloud/`
- 协议：沿用官方 PC 网页端登录流程（与 OpenList/AList 的 `189pc` 驱动同一套接口）：`unifyLoginForPC` → `appConf` → `getUUID` → 轮询 `qrcodeLoginState` → `getSessionForPC` 换取 `accessToken` / `sessionKey`
- 登录：**扫码登录**，用天翼云盘 App 扫描 App 内二维码即可，不保存账号密码
- 功能：浏览个人云（`-11` 根目录）、在线播放、下载到本机
- 接口签名：`Date` + `SessionKey` + `X-Request-ID` + `Signature`（HMAC-SHA1 大写十六进制），会话失效时自动用 `getSessionForPC` 刷新并重试一次
- 播放/下载：`getFileDownloadUrl` 取得临时直链，请求带浏览器 UA

### 5. 云服务入口

`Sources/Cloud/Services List/VLCCloudServicesTableViewController.m` 在原有 6 个服务（Dropbox、Google Drive、Box、OneDrive、pCloud、iCloud）之后新增“百度网盘”“天翼云盘”两行，图标位于 `Resources/iOS/Images.xcassets/CloudController/`。

### 6. 工程与构建

| 项目 | 说明 |
|---|---|
| Bundle ID 前缀 | `Buildsystem/SharedConfig.xcconfig` 改为 `com.suitor23`，即 App 包名 `com.suitor23.vlc-ios`（与官方 VLC 区分，避免覆盖安装） |
| 新源文件注册 | 4 个 Swift 文件同时加入 `VLC-iOS` 与 `VLC-iOS-no-watch` 两个 target |
| CI | `.github/workflows/build-ipa.yml`：单次 push 自动构建未签名 IPA |

---

## 二、构建（无需 Mac）

推送到本仓库任意分支（或手动 `workflow_dispatch`）即触发 `.github/workflows/build-ipa.yml`：

1. 选择 macOS 运行器上最新的 Xcode；
2. `pod install`（Google/OneDrive/Dropbox/Box 等三方 SDK）；
3. SwiftPM 解析并下载 VLCKit 预编译 xcframework；
4. `xcodebuild -workspace VLC.xcworkspace -scheme VLC-iOS-no-watch -configuration Release -sdk iphoneos CODE_SIGNING_ALLOWED=NO`；
5. 打包 `Payload/VLC-iOS.app` 为 `VLC-iOS-unsigned.ipa`，作为 Artifact 上传（保留 14 天）。

构建产物：Actions 运行页 → Artifacts → `VLC-iOS-unsigned-ipa`。

> 说明：首次构建通常需要 30–60 分钟（VLCKit 依赖约 1 GB）。运行过程中请勿手动取消，取消后需重新触发。

### 本地构建（有 Mac 时）

```bash
pod install
open VLC.xcworkspace
# 选择 VLC-iOS-no-watch scheme，配置自己的开发者证书后 Build and Run
```

---

## 三、安装（Sideloadly 自签）

1. 下载 Actions 产物 `VLC-iOS-unsigned.ipa`；
2. Sideloadly 中拖入 IPA，填写 Apple ID（免费账号即可），开始签名；
3. 首次打开 App 前，在 **设置 → 通用 → VPN与设备管理** 中信任对应描述文件；
4. 免费账号签名 **7 天过期**，过期后重新用 Sideloadly 签一次（数据保留）。

注意事项：

- 本包为**非官方构建**，与 App Store 版本共存时包名不同，不会互相覆盖，但两者共用同一存储目录之外的设置互不影响；
- 自签版本不可使用依赖 App Group / 推送等需要正式证书的能力（如 Wi-Fi 分享、iCloud 同步的容器共享部分功能可能异常）。

---

## 四、使用说明

### 百度网盘

1. 打开 <https://pan.baidu.com/union>，用百度账号注册**个人开发者**并创建应用；
2. 应用回调地址填 `oob`，权限勾选 `basic` 与 `netdisk`，记录 **AppKey / SecretKey**；
3. 打开本 App → 浏览 → 云服务 → 百度网盘 → 登录；
4. 首次会要求输入 AppKey / SecretKey（仅保存在本机 UserDefaults）；
5. 点“打开授权页面”登录百度账号，页面会显示授权码；返回 App 点“粘贴授权码”填入即可。

> 若提示 `errno != 0`，多为应用权限未审核通过或授权码已过期（授权码一次性，10 分钟内有效）。

### 天翼云盘

1. 云服务 → 天翼云盘 → 登录，出现二维码；
2. 用手机上天翼云盘 App 扫码并在手机上确认；
3. 授权成功后自动进入个人云根目录。

> 当前仅支持**个人云**（家庭云、群组未接入）。会话有效期内自动续期，失效时会自动刷新一次，失败则需重新扫码。

### 字幕编码

- 默认已是 `GB18030`，网上下载的 GBK/ANSI 中文字幕可直接正常显示；
- 繁体 Big5 字幕若出现乱码，到 设置 → 字幕 → 文本编码 切换为 `繁体中文（Big5）`。

### 自动挂载规则

播放本地视频时，只会挂载与视频**同名**的字幕，或「同名 + 语言/文种/编码标记」的字幕：

| 视频 | 字幕文件名 | 是否自动挂载 |
|---|---|---|
| `电影.mp4` | `电影.srt` | 是，且默认选中 |
| `电影.mp4` | `电影.zh.srt`、`电影.zh-Hans.srt`、`电影.chs.srt`、`电影.繁体.srt`、`电影.gbk.srt` | 是 |
| `电影.mp4` | `电影-GBK繁体.srt`、`电影-2024重制.srt` | 否，需手动：字幕 → 添加字幕文件 |

内置的模糊匹配已关闭（`sub-autodetect-fuzzy=0`），避免把名字相近、实际不属于该视频的字幕挂上来。天翼/百度是网络直链，不参与此规则，字幕需手动添加。

### 实时中文字幕

1. 播放带**外挂英文字幕**的本地视频：中文译文自动叠加在英文上方，不遮挡原字幕；
2. 播放**内嵌字幕或无字幕**的本地视频：首次会弹出「语音识别」授权（音频仅在设备上处理），同意后画面出现「中文 + 正在听写的英文」双行字幕；
3. 点击播放页右侧的气泡按钮可随时开关，状态自动记忆；
4. 拖动进度条后，字幕会自动从新位置重新识别。

注意：听写与识别均在设备端完成，仅把识别出的英文文本发往必应翻译；无网络或被限流时该句显示 `…` 后跳过。语音识别仅支持**本地文件**，网盘在线播放暂不支持（可先下载到本地再播）。

---

## 五、已知限制

1. **字幕字体**：上游 VLCKit 在 iOS 上把 `setTextRendererFont:` 等字体接口注释掉了（`#warning text renderer API needs to be reimplemented in libvlc (#294)`），因此 App 内的“字幕字体/颜色/字号”设置目前是**无效开关**。本分支基于 VLC 4 内核，其 freetype 渲染器在 Apple 平台改用 CoreText 枚举系统字体并逐字回退，中文方块问题依赖这条路径；如仍出现方块，需要在渲染器层面另做处理。
2. 两个网盘模块为**首版实现**：登录、目录、播放、下载链路已按官方接口实现，但尚未在真机上长时间验证，虚拟号/风控、限速、接口变更都可能导致失败。
3. 百度网盘直链受账号限速影响，高码率视频可能卡顿；非会员账号体验受限。
4. 未接入收藏夹（favorite）与缩略图，网盘条目不参与 `file://` 形式的收藏深链。
5. 天翼云盘仅个人云；百度网盘仅个人网盘。
6. 自签安装 7 天需重签。
7. **CarPlay 在自签版不可用**：工程本身带 CarPlay 场景（`Resources/iOS/Info.plist` 的 `CPTemplateApplicationSceneSessionRoleApplication`）与 `com.apple.developer.carplay-audio` 权限（`Resources/iOS/VLC.entitlements`），但该权限属 Apple 受限授权，需付费开发者账号在后台申请获批；Sideloadly 用免费 Apple ID 签出的描述文件不包含它，CI 也以 `CODE_SIGN_ENTITLEMENTS=""` 构建未签名包，因此侧载版 App 不会出现在车机 CarPlay 中——手机/iPad 端功能不受影响。
   若日后拿到付费证书并获批该权限，签名时需**保留** `Resources/iOS/VLC.entitlements`（不要传空的 `CODE_SIGN_ENTITLEMENTS`），CarPlay 才会恢复。
8. **语音识别字幕为辅助功能**：识别结果受音质、口音、背景音乐影响，个别句子可能漏听或听错；仅支持本地文件播放；首次使用需在系统弹窗中允许语音识别（仅设备端处理）。外挂字幕路线不受此影响，能拿到 srt 时优先用外挂字幕。

---

## 六、许可证与来源

本分支的修改同样遵循上游许可：**GPLv2（或更高版本）与 MPLv2**，详见 [COPYING](./COPYING)。按 GPL 要求，本仓库即修改版对应的完整源码。

- VLC for iOS 上游：<https://code.videolan.org/videolan/vlc-ios>
- VLCKit：<https://code.videolan.org/videolan/VLCKit>
- 天翼云盘接口参考：[OpenList `189pc` 驱动](https://github.com/OpenListTeam/OpenList/tree/main/drivers/189pc)
- 百度网盘接口：<https://pan.baidu.com/union>

上游项目的问题反馈请走 [VideoLAN GitLab](https://code.videolan.org/videolan/vlc-ios/issues)；本分支的定制问题请在本仓库提 Issue。
