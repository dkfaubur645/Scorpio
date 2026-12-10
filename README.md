# Scorpio

PandaTv 的 HarmonyOS NEXT（API 26）手机 / 平板客户端。
只提供原生外壳，页面与播放逻辑来自 PandaTv 移动端前端；**前端产物不随本仓库分发**。

- 上游：[7788dev/PandaTv](https://github.com/7788dev/PandaTv)（MIT）
- 与上游作者无隶属关系，属非官方移植
- 个人自用，不上架应用市场

## 环境

- DevEco Studio 26.0.1.450（API 26）
- Node.js 24（用 DevEco 自带即可）
- 已开启开发者模式并完成授权的模拟器或真机

## 使用

### 1. 构建前端

```powershell
cd <PandaTv 源码目录>
$env:PATH = 'C:\Program Files\Huawei\DevEco Studio\tools\node;' + $env:PATH
$env:ELECTRON_SKIP_BINARY_DOWNLOAD = '1'
npm install --ignore-scripts
node .\node_modules\vite\bin\vite.js build --config vite.mobile.config.ts
```

产物在 `PandaTv\dist-mobile`。

### 2. 同步进本工程

```powershell
cd <本仓库目录>
powershell -ExecutionPolicy Bypass -File .\tools\sync-web.ps1
```

上游不在同级目录时加 `-Source D:\path\to\PandaTv\dist-mobile`。

### 3. 生成本地调试签名（只需一次）

```powershell
powershell -ExecutionPolicy Bypass -File .\tools\gen-debug-signing.ps1
```

生成到 `signing/`，同时写好 `.sign/sign-config.json5`。之后 DevEco 里点 Run 也能直接安装。

### 4. 编译、签名、安装

```powershell
powershell -ExecutionPolicy Bypass -File .\tools\build.ps1 -Install
```

产物：`entry\build\default\outputs\default\entry-default-signed.hap`。

### 5. 导入片源

打开应用 →「设置 → 线路 → 线路管理 → 导入 JSON 文件」，选择本地 JSON 即可。

## 片源格式

本项目格式：

```json
{
  "sources": [
    { "name": "示例", "api": "https://example.com/api.php/provide/vod/", "enabled": true, "priority": 1 }
  ]
}
```

TVBox / OmniBox 格式（`type 2` 会归一化为 `1`，`type 3` 的 JS / JAR 源跳过）：

```json
{
  "sites": [
    { "name": "示例", "api": "https://example.com/api.php/provide/vod/", "type": 1 }
  ]
}
```

同名线路再次导入会覆盖。

## 常用命令

| 目的 | 命令 |
|---|---|
| 在电脑浏览器里调前端 | `node .\tools\dev-server.mjs 8787`，打开 <http://127.0.0.1:8787/> |
| 换个设备后重建签名 | `.\tools\gen-debug-signing.ps1 -Force` |
| 覆盖安装（换过签名材料） | `.\tools\build.ps1 -Install -Reinstall` |
| 只编译不签名 | `.\tools\build.ps1 -NoSign` |
| 撤销前端补丁 | `node .\tools\revert-source-patches.cjs` |
| 导出可公开的干净副本 | `powershell -File .\tools\export-github.ps1 -Dest ..\Scorpio -Force` |
| 改版本号 | `AppScope/app.json5` 里的 `versionCode` / `versionName` |

## 已知限制

- **不内置任何片源**，线路需自行导入；失效源请自行删除或设为 `"enabled": false`。
- **投屏不可用**：`/__panda/cast/*` 返回 400。
- **应用内更新不可用**：`/__panda/update/*` 返回 501，升级请重新构建安装。
- **只支持 JSON / JS 源**：鸿蒙没有 JVM，`.jar` 爬虫不可用。
- 未签名 HAP 不能直接安装；聚合影视类应用也无法上架华为应用市场。

## 来源与许可

- 本项目（原生壳、工具、文档）采用 **MIT**，全文见 [`LICENSE`](LICENSE)。
- 上游 [PandaTv](https://github.com/7788dev/PandaTv) 同为 MIT。许可证、复用范围与第三方组件见
  [`third_party/PandaTv/`](third_party/PandaTv/)。
- 本仓库**不包含** PandaTv 的前端构建产物、片源清单和商标素材。前端产物内含 AGPL-3.0
  的弹幕组件，如需再分发，请自行履行 AGPL 的对应源码义务。
- 本项目不托管、不内置、不分发任何影视内容；导入的线路由使用者自行负责。
