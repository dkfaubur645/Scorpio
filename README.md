# Scorpio · PandaTv 的 HarmonyOS NEXT 壳

基于 [PandaTv](https://github.com/7788dev/PandaTv)（MIT）的 HarmonyOS NEXT 手机 / 平板客户端。
沿用 PandaTv 移动端「**前端负责业务，原生只提供一个本地 HTTP 代理**」的架构，把 iOS / Android 的原生壳换成了 ArkTS 实现。

- 目标系统：HarmonyOS NEXT 7.0（API 26），`targetSdkVersion "26.0.0"`。
- 设备类型：`phone` + `tablet`，个人自用，不上架。
- 前端：PandaTv 官方移动端构建产物（React + hls.js），**本仓库不包含**，
  由使用者按「构建」一节本地生成；生成后由 `tools/patch-web.cjs` 做少量品牌 / 线路补丁。

## 架构

```
┌───────────────────────────── HarmonyOS App ─────────────────────────────┐
│  Index.ets (ArkWeb Web 组件)                                             │
│    http://127.0.0.1:<随机端口>/                                          │
│         │                                                                │
│         ▼                                                                │
│  LocalProxyServer.ets  ←  @ohos.net.socket 实现的 HTTP/1.1 服务          │
│    ├─ GET  /                     静态文件（rawfile/web，PandaTv 产物）   │
│    ├─ GET  /__panda/config.json  token / platform / origin               │
│    ├─ POST /__panda/fetch        通用上游请求（带自定义头、Cookie 透传）  │
│    ├─ GET  /__panda/img/<token>  豆瓣图片代理                            │
│    ├─ POST /__panda/playlist     注册已改写好的 m3u8                     │
│    ├─ GET  /__panda/playlist/…   返回 m3u8                               │
│    ├─ GET  /__panda/seg/<token>  媒体分片代理（带 Referer / UA / Range）  │
│    ├─ GET/PUT /__panda/storage/… 播放记录等 JSON 数据落盘                 │
│    └─ POST /__panda/native/…     全屏 / 旋转 / 打开链接                   │
│                                                                          │
│  上游请求统一走 @ohos.net.http.requestInStream，补 Referer / UA，          │
│  媒体响应头一到就透传真实状态码与 206 / Content-Range，随后边收边发；      │
│  仅状态码迟迟未返回时才按 8 MB 上限退化，避免内存失控。                    │
└──────────────────────────────────────────────────────────────────────────┘
```

为什么是本地 HTTP 而不是 `WebSchemeHandler`：PandaTv 前端把 m3u8 和分片地址都写成
`http://origin/__panda/seg/...` 的真实 URL 交给 hls.js，hls.js 用 XHR 拉流；
只有真正能响应 Range 的同源 HTTP 服务，才能让这套前端零改动运行。

## 目录

| 路径 | 说明 |
|---|---|
| `entry/src/main/ets/net/LocalProxyServer.ets` | 本地 HTTP 服务 + 全部 PandaTv 端点 |
| `entry/src/main/ets/pages/Index.ets` | ArkWeb 容器、启动服务、全屏 / 旋转 / 返回键 |
| `entry/src/main/ets/web/WebBridge.ets` | 调试用 `window.TVShellNative`（日志、版本） |
| `entry/src/main/resources/rawfile/web/` | PandaTv `dist-mobile` 同步产物（本地生成，**不入库**） |
| `tools/build.ps1` | 命令行编译 / 签名 / 安装 |
| `tools/gen-debug-signing.ps1` | 生成本地调试签名（证书 + profile + hvigor 签名配置） |
| `tools/gen-signing-config.cjs` | 生成 DevEco / hvigor 能读的加密签名配置 |
| `tools/sync-web.ps1` | 把 `PandaTv/dist-mobile` 同步进 rawfile |
| `tools/patch-web.cjs` | 前端品牌补丁（名称 / logo / 隐藏「检查更新」） |
| `tools/revert-source-patches.cjs` | 把旧产物的「源管理」补丁回滚成原生逻辑 |
| `tools/dev-server.mjs` | Node 版同契约调试服务（电脑浏览器里跑前端） |
| `tools/export-github.ps1` | 导出可直接公开的干净副本（剔除签名、前端产物、安装包） |

## 构建

### 1. 前端（PandaTv 侧）

```powershell
cd <PandaTv 源码目录>          # 仓库 7788dev/PandaTv
# Node 用 DevEco Studio 自带的 v24（路径按你的安装位置改）
$nodeDir = 'C:\Program Files\Huawei\DevEco Studio\tools\node'
$env:PATH = "$nodeDir;$env:PATH"
$env:ELECTRON_SKIP_BINARY_DOWNLOAD = '1'   # 不下载 Electron 二进制
npm install --ignore-scripts               # 只做前端，跳过原生依赖的安装脚本
& "$nodeDir\node.exe" .\node_modules\vite\bin\vite.js build --config vite.mobile.config.ts
```

产物为 `PandaTv\dist-mobile`（约 3 MB，含 hls.js）。

> 不需要官方仓库里 `docs/` 下 3 GB 的验收截图；本机只取了 `src/`、`resources/`、`scripts/`
> 和根目录配置，共 190 个文件。

### 2. 同步进鸿蒙工程

```powershell
cd <本仓库目录>
powershell -ExecutionPolicy Bypass -File .\tools\sync-web.ps1
```

### 3. 生成本地调试签名（只需一次）

```powershell
powershell -ExecutionPolicy Bypass -File .\tools\gen-debug-signing.ps1
```

产物在 `signing/`：

| 文件 | 说明 |
|---|---|
| `tvshell-debug.p12` | 应用私钥（临时口令 `tvshell123`，仅本地调试用，不入库） |
| `tvshell-debug.cer` | OpenHarmony 调试证书链（leaf → Application CA → Root CA） |
| `tvshell-debug.p7b` | 已签名的 debug profile，`bundle-name` 取自 `AppScope/app.json5`，`device-ids` 取自当前连接的设备 |
| `material/` | hvigor 解密签名口令用的密钥材料 |

脚本同时会：

- 写 `.sign/sign-config.json5`（口令已按 hvigor 的格式加密，DevEco 能直接读）；
- 给 `build-profile.json5` 的 product 加 `signingConfig: "default"`。

所以 **DevEco Studio 里点 Run 也能直接签名安装**，和 `build.ps1` 用的是同一份证书，不需要
在 Signing Configs 里手动填任何东西，也不需要华为账号。

> 这是 OpenHarmony 社区调试签名，已在 HarmonyOS 模拟器（API 26）上验证可安装。
> 真机如果拒绝，请在 DevEco 里改用「Automatically generate signature」（需要华为账号）。

### 4. 编译、签名并安装

```powershell
powershell -ExecutionPolicy Bypass -File .\tools\build.ps1 -Install
```

流程：hvigor 出未签名 HAP → `hap-sign-tool` 用 `signing/` 材料签名 → `hdc install -r`。

产物：
- `entry\build\default\outputs\default\entry-default-signed.hap`（可安装）
- `entry\build\default\outputs\default\entry-default-unsigned.hap`（未签名，装不上）

不需要签名时用 `-NoSign`；只出未签名包。

### 版本号在哪改

只改 `AppScope/app.json5`：

```json5
"versionCode": 1002006,   // 内部版本号，每次发版必须比已安装的大
"versionName": "1.0.0"    // 「关于」里显示的版本
```

`Index.ets` 的 `versionName()` 通过 `bundleManager` 读它，经 `/__panda/config.json`
传给前端，所以「设置 → 关于」会自动跟着变，前端不用动。

> `versionCode` 不能小于已安装版本，否则 `hdc install -r` 会拒绝（会提示版本更低）。
> 当前的 `1002006` 是历史值；下次发版从 `1002007` 往上加即可。

> `build-profile.json5` 不再配置 `signingConfig`，`.sign/sign-config.json5` 是空的
> `{"signingConfigs": []}`，因此 hvigor 本身不会尝试签名，也不会因为缺少签名材料而失败。

## 调试前端（不装设备）

`tools/dev-server.mjs` 用 Node 复刻了同一套 `/__panda/*` 契约，可以直接在电脑浏览器里看 UI：

```powershell
node .\tools\dev-server.mjs 8787
# 没有全局 Node 时，用 DevEco 自带的：
# & 'C:\Program Files\Huawei\DevEco Studio\tools\node\node.exe' .\tools\dev-server.mjs 8787
# 打开 http://127.0.0.1:8787/
```

已验证：首页能拉到豆瓣真实数据，海报走 `/__panda/img/` 代理显示，控制台无 JS 报错
（仅有的 404 是首次启动时读取本地播放记录，属于正常）。

## 运行到设备

1. DevEco Studio → `File > Open` 本目录 → 等 `Sync` 完成。
2. 模拟器 / 手机开启开发者模式与 USB 调试，首次连接需在设备上点「允许」；`hdc list targets`
   显示 `Unauthorized` 时请解锁屏幕并确认授权弹窗。
3. 命令行一键安装：`.\tools\build.ps1 -Install`（编译 → 签名 → 安装）。

### 在 DevEco Studio 里点 Run

直接点 Run 即可：`gen-debug-signing.ps1` 已经写好 `.sign/sign-config.json5`（加密口令 +
`material/`），并在 `build-profile.json5` 里给 product 指定了 `signingConfig: "default"`。
hvigor 用它签名，和 `build.ps1` 的证书完全一致，覆盖安装不会报 `9568332`。

- 换了模拟器 / 真机（UDID 变了）：`.\tools\gen-debug-signing.ps1 -Force`。
- 项目目录被移动 / 重命名后，`.sign/sign-config.json5` 里的绝对路径会失效，重跑一次
  `gen-debug-signing.ps1` 即可。
- 如果改了签名材料，第一次覆盖安装仍然建议先卸载旧版本：
  `.\tools\build.ps1 -Install -Reinstall`。
- 如果你在 DevEco 的 `Signing Configs` 里另存了配置，会覆盖 `.sign/sign-config.json5`，
  那时要么继续用 DevEco 的那份，要么重跑 `gen-debug-signing.ps1` 恢复一致。

## 已知限制

- **投屏未实现**：`/__panda/cast/*` 返回 400。DLNA 需要额外的 SSDP / SOAP 与中继服务，
  AirPlay 则没有鸿蒙侧等价实现；前端会提示投屏失败，不影响播放。
- **应用内更新不适用**：HarmonyOS 无法安装 APK，`/__panda/update/*` 返回 501。
  应用版本已与当前捆绑前端（1.2.6）对齐，检查更新会显示已是最新；
  如需升级，请重新构建 HAP 覆盖安装，或通过「打开 Release 页面」在浏览器查看。
- **超大直链视频的 Range 支持有限**：HLS 分片与带 `Range` 的响应会在状态码返回后立即
  透传真实的 `206 / Content-Range`；仅当上游长时间不返回状态码时，超过 8 MB 才退化为
  200 透传，拖动进度条可能不准。TVBox 源基本都是 m3u8，影响面很小。
- **brotli 响应无法解码**：鸿蒙 SDK 未提供 brotli 解压接口，所有上游请求强制
  `Accept-Encoding: identity`。绝大多数服务端会返回未压缩内容；若服务端坚持返回 br，
  弹幕等 JSON 接口可能失败。
- **`.jar` 爬虫不可用**：鸿蒙没有 JVM / DexClassLoader，只能用 JSON / JS 源。
- **未签名 HAP 不能直装**，且聚合影视类内容无法上架华为应用市场。
- **模拟器上软键盘首次弹出偏慢**：DevEco 模拟器（尤其平板 2800×1840 横屏）冷启动
  输入法要 2s 以上，ArkWeb 的 1.5s 附加超时必然先失败一次；本壳会自动重试，通常
  3~8s 后键盘稳定出现。真机上一般首按即出。若输入法一直起不来，先在模拟器里
  执行 `aa force-stop com.huawei.hmos.inputmethod` 或重启模拟器。

## 片源：不内置，通过 JSON 文件导入

本项目**不内置任何片源**（官方内置源失效后维护繁琐）。`play-sources.json` 的 `sources`
固定为空数组，`tools/sync-web.ps1` 同步前端产物后也会清空它；原来的 14 个内置源备份在
`exports/play-sources.builtin.json`。

片源通过「设置 → 线路 → 线路管理 → 导入 JSON 文件」导入，支持：

- 本项目的导出格式：`{ "sources": [ { "name", "api", "enabled", "priority" } ] }`
- TVBox / OmniBox 格式：`{ "sites": [ { "name", "api", "type" } ] }`

`type 2` 归一化为 `1`，`type 3`（JS / JAR 爬虫）跳过。导入结果写入
`custom-routes.json`（version 3），同名文件再次导入会覆盖同一条线路。

> 「源管理 / 订阅地址」那一块已移除，只保留文件导入；原生 `import-subscription`
> 端点也已停用。

### 播放耗时相关的取舍

为了让「点击剧集 → 出画面」尽量快，前端补丁**没有**放宽搜索总预算：

- 源搜索总预算保持原生 **9s**，搜索并发 12 → 16（源多时一轮跑完）；
- 自定义线路（type 4）单请求超时 6.5s → 15s（只在单个源很慢时生效，整体仍受 9s 总预算约束）；
- `probeStartup` 每批 3 个候选、整体 9s 上限；切源 alignment 预算 1200ms（`rule-calibration.json`）。

> 注意：如果导入的 JSON 里包含已失效的源，冷启动搜索最多仍会等 9s 才返回结果。
> 想让打开更快，导入前把失效源删掉，或给它们设 `"enabled": false`。

原生侧对公网校验做了 DNS 结论缓存（按 host 缓存 5 分钟），HLS 分片不再每个请求都解析一次；
超过 300ms 的代理请求会在 `TVShell` 里打一条 `[proxy]` 日志，方便继续定位慢源。

## 前端补丁

`tools/patch-web.cjs` 负责两件事：

1. **品牌**：顶栏 / 关于的 logo、关于页名称 `Panda` → `Scorpio`、`index.html` 标题、
   隐藏未接通的「检查更新」按钮。
2. **线路管理**：去掉「内置线路」行、加「导入 JSON 文件」按钮、`routes.refresh()`、
   内网地址放行、缺年份/类型字段的条目匹配、搜索并发 16、播放器「线路」按钮 `> 0` 显示。

> 静态资源统一 `Cache-Control: no-store`：补丁会替换同名文件，缓存会让 WebView 一直用旧内容。
>
> **不要给入口脚本加 `?v=`**。Vite 的 `Player-*.js` 里写的是 `from "./index-xxx.js"`（不带查询串），
> 浏览器按完整 URL 区分模块，入口带查询串会让主包被加载两份（两份 React）。播放器组件用另一份
> React 的 hooks 渲染时，就会报 `Cannot read properties of null (reading 'useContext')`，
> 顶层错误边界闪一下「云朵 + 斜线」错误页，几秒后第二份主包自举才恢复。
> 补丁里留了 `[boot] duplicate index module` 日志，再出现这种重复加载会直接打出来。

顶层错误边界也做了兜底：渲染报错时先把堆栈打到 console（`[boundary]`），黑屏静默重试
最多 3 次（间隔 400ms），仍失败才显示原来的错误页。

补丁全部按精确字符串匹配，前端升级后如有改动会直接报错，不会静默打歪。
需要完全回到官方逻辑时，运行 `node tools/revert-source-patches.cjs`：它直接复用
`patch-web.cjs` 导出的同一份片段表反向执行（含错误边界、主包重复加载探测、
播放器「线路」按钮），来回执行后文件字节完全一致。

## 与 PandaTv 原生壳的对齐

已按 Android / iOS 壳的契约实现：

- 返回键优先交给前端 `window.__pandaHandleBack`，返回 `exit` 时实现「再按一次返回退出」，
  网页全屏时先退出全屏。
- 沉浸式窗口 + 注入 `--android-sat/sab/sal/sar`，并监听 `avoidAreaChange` 重新注入。
- 软键盘使用 `WebKeyboardAvoidMode.OVERLAYS_CONTENT`（浮层，不缩 Web 视口）：
  ArkWeb 默认的 `RESIZE_CONTENT` 会在键盘弹出时重排页面，导致输入框丢焦点、
  键盘随即收起。若以后要改成缩放视口，需要先确认这条路径不再丢焦点。
- 监听 `inputMethod.onAttachmentDidFail`，输入法附加失败时自动重新聚焦输入框再申请一次，
  最多 5 次、每次间隔 2.2s。系统输入法冷启动超过 ArkWeb 1.5s 附加超时（模拟器、
  低配机、首次拉起键盘）时，键盘会「弹一下就消失」，靠这个重试恢复。
- 全屏播放时隐藏系统栏并保持屏幕常亮，退出后恢复。
- 主框架外链交给系统浏览器，`127.0.0.1 / localhost` 留在应用内。
- 只有手机强制方向，平板跟随系统。
- `/__panda/fetch` 支持 `timeoutMs`、`followRedirects`、`publicOnly`（GET 限定、
  请求头白名单、内网地址与 DNS 校验、2 MB 上限），并返回重定向后的最终 URL。
- 自定义线路分片（`public=1`）拒绝 3xx 与 m3u8 响应，禁止重定向。
- `/__panda/native/import-file` 由原生打开系统文件选择器并写入 `custom-routes.json`，
  返回导入结果供前端刷新线路列表；`/import-subscription` 已停用（不再提供订阅 / 源管理）。
- 公网校验按 host 缓存 DNS 结论（5 分钟），HLS 分片不再每个请求都做一次解析；
  慢请求（>300ms）会打一条 `[proxy]` info 日志便于定位。
- 存储写入改为临时文件 + 原子替换；播放列表改为 LRU；会话 token 使用安全随机数。


## 环境（已在本机验证）

| 项 | 值 |
|---|---|
| IDE | DevEco Studio **26.0.1.450**（默认装到 `C:\Program Files\Huawei\DevEco Studio`，可用 `-Ide` 指定） |
| SDK | IDE 内置 API 26 / 26.0.1.130 |
| hvigor | 6.26.22 |
| Node | IDE 自带 v24.14.1（PandaTv 要求 `>=24 <25`） |
| 编译目标 | `targetSdkVersion "26.0.0"`，不写 `compileSdkVersion` |

> API 26 起 `targetSdkVersion` 必须写成 `"26.0.0"`；写成 `"7.0.0(26)"` 报 `00306042`，
> 保留 `compileSdkVersion` 报 `00303313`。

## 发布到 GitHub（可选）

本地工作目录里有签名私钥、构建产物和 PandaTv 前端产物，**不要直接整目录上传**。
先导出干净副本：

```powershell
powershell -ExecutionPolicy Bypass -File .\tools\export-github.ps1 -Dest ..\Scorpio -Force
```

脚本会剔除 `signing/`、`.sign/`、`build/`、`rawfile/web/`、上游片源与 logo，
并检查是否残留私钥 / 安装包。导出目录可直接用 GitHub 网页上传，或：

```powershell
cd ..\Scorpio
git init -b main
git add .
git commit -m "Scorpio: HarmonyOS NEXT shell for PandaTv"
git remote add origin https://github.com/<你的账号>/Scorpio.git
git push -u origin main
```

## 来源、许可与免责声明

- 本项目（原生壳、工具与文档）采用 **MIT**，全文见 [`LICENSE`](LICENSE)，
  版权署名为 `Copyright (c) 2026 WuAdrian`。
- 上游 [PandaTv](https://github.com/7788dev/PandaTv) 同为 **MIT**（`Copyright (c) 2026 7788dev`）。
  其许可证、第三方组件与本项目的复用范围见 [`third_party/PandaTv/`](third_party/PandaTv/)。
  本项目与上游作者**没有隶属或合作关系**，属非官方移植；名称与图标均为独立使用。
- 本仓库**不包含** PandaTv 的前端构建产物、片源清单和商标素材。`rawfile/web` 由你本地构建生成。
  该产物内含 AGPL-3.0 的弹幕组件，**再分发前请自行履行 AGPL 的对应源码义务**。
- 本项目只提供播放器外壳与本地 HTTP 代理，不托管、不内置、不分发任何影视内容或片源；
  线路由使用者自行导入并自行负责。请遵守所在地法律与第三方服务条款。
- 如权利人认为本仓库包含侵权内容，请通过 Issues 联系，会及时处理。
