# 第三方来源与许可

本目录记录本项目引用的上游项目与素材。发布或再分发前请完整阅读。

## PandaTv（上游）

- 仓库：<https://github.com/7788dev/PandaTv>
- 许可：MIT，`Copyright (c) 2026 7788dev`（全文见同目录 `LICENSE`）
- 关系：本项目是**非官方**的 HarmonyOS NEXT 外壳，与上游作者没有隶属、合作或授权关系。

### 复用了什么

- 复刻了其移动端（Android / iOS）外壳与前端之间的 HTTP 契约：
  `/__panda/fetch`、`/__panda/img`、`/__panda/playlist`、`/__panda/seg`、`/__panda/storage`
  等端点及参数语义。原生实现为 ArkTS 重写，未直接复制上游 Kotlin / Swift 源码。
- `tools/patch-web.cjs` 会对上游 `dist-mobile` 产物做少量构建后补丁（品牌、线路按钮、
  错误边界兜底）。补丁中出现的短小代码片段来自该产物，随上游 MIT 许可使用。

### 没有包含什么

- **不包含** PandaTv 的 `dist-mobile` 构建产物。需要按 README 从上游源码自行构建。
  原因：该产物内含改编自 `huangxd-/danmu_api` 的弹幕模块，采用 **AGPL-3.0**；
  公开分发会触发 AGPL 的「提供完整对应源码」义务，上游是通过 Release 附带源码归档来履行的。
- **不包含** 上游的片源清单（`resources/play-sources.json`）。
- **不包含** Panda / PandaTv 的名称、图标、Logo 等商标或品牌素材；本项目使用独立名称与图标。

### 如果你要再分发前端产物

除保留上游 MIT 许可证与 `THIRD_PARTY_NOTICES.md` 外，还必须满足 AGPL-3.0：随二进制提供
完整对应源码（或法律允许的书面要约）。请自行评估，最省事的做法是让使用者自己构建。

## 其他

- 字体、图标等第三方组件若随前端产物一起构建，其许可由上游
  [`THIRD_PARTY_NOTICES.md`](https://github.com/7788dev/PandaTv/blob/master/THIRD_PARTY_NOTICES.md)
  统一声明（含 Inter / Noto Sans SC 的 SIL OFL、Lucide 等）。
