# MotionTrans 工作文档

> 个人自用存档，文档由 AI 生成，可能滞后于代码或存在偏差，请以源代码为准。涉及照片库操作，导入前请先备份。

## 项目目标

MotionTrans 是一个 macOS 工具，用于把 Android / OPPO / Google / Samsung / Xiaomi 风格的 Motion Photo 转成 Apple Photos 可识别的 Live Photo。

核心目标：

- 原始输入文件永不修改。
- 静态图像 scan data 不重压。
- Android UltraHDR gain map 尽量保留。
- 视频优先不转码，只做容器和 Live Photo metadata 修复。
- 导入 Apple Photos 后显示为 Live Photo，而不是普通照片加普通视频。
- 静态照片和普通视频可以直接导入 Photos，不做多余处理。

## 当前形态

项目包含三个入口：

- CLI：`motiontrans`（macOS）
- macOS GUI App：`MotionTrans.app`
- iOS App：`iOS/MotionTrans.xcodeproj`（仅导入方向）

> 注意：本节写于项目早期，后续演进见文末「更新记录」。例如相册命名、媒体识别策略、GUI 交互、iOS 版、EXIF 时间补齐等均已更新，本节未全部同步。

GUI 支持：

- 拖拽照片或文件夹。
- 点击选择照片或文件夹。
- 直接导入 Apple Photos。
- GUI 导入模式不暴露输出目录，也不会在源文件夹旁边留下 `_LivePhoto` 输出文件夹；中间 Live Photo pair 只写入系统临时目录，导入完成后清理。
- 导入结果默认加入带日期编号的相册 `motiontrans_MMdd_N`（如 `motiontrans_0706_1`），同日多次导入自动递增；用户可在 CLI 用 `--album` 指定固定名称（原样使用、不加编号）。
- 从 iCloud / Photos 图库选择一张或多张照片，导出为本地 OPPO / Android 风格 Motion Photo。
- 导出目录默认是 `~/Pictures/motiontrans_export`，可在 App 内修改并记住。
- 导入前预览：总数、实况照片数、静态图数、视频数、跳过数；按来源（文件夹/单文件）展示。

打包脚本：

```bash
./scripts/build_dmg.sh
```

输出：

```text
dist/MotionTrans.app
dist/MotionTrans.dmg
```

## 参考项目分工

本项目不是把几个项目拼起来，而是分别借鉴它们的格式经验：

- MotionFlow：参考 Android Motion Photo 的拆包思路，尤其是从 JPEG 后部定位内嵌 MP4。
- LimitPoint/LivePhoto：参考 Apple Live Photo 必需 metadata 结构。
- Apple-photo-to-UltraHDR-motion-photo：参考 Apple HDR、Android UltraHDR、motion photo 之间的格式边界。

## 转换流程

### 1. 输入识别

支持的主要输入：

- `.jpg`
- `.jpeg`
- `.heic`
- `.heif`

当前已重点验证 OPPO JPG Motion Photo。

识别顺序：

1. XMP `GContainer:Directory`
2. XMP `MicroVideo` / `MediaDataOffset`
3. 从文件尾部扫描 MP4 `ftyp`

如果 XMP 中存在：

```text
Item:Semantic="MotionPhoto"
Item:Mime="video/mp4"
```

则按 Motion Photo 处理。

如果只有：

```text
Primary, GainMap
```

则按静态 UltraHDR 图片处理。

### 2. 静态图处理

Android Motion Photo 的原始 JPG 通常是：

```text
Primary JPEG + GainMap JPEG + embedded MP4
```

转换后 still 输出为：

```text
Primary JPEG + GainMap JPEG
```

处理动作：

- 移除 Android Motion Photo XMP 声明。
- 保留 `hdrgm:Version`。
- 保留 `Primary, GainMap`。
- 保留 MPF 中的 gain map JPEG。
- 写入 Apple MakerNote tag `17`，值为 asset identifier。
- 校验 JPEG scan data hash，避免重压。

注意：

- 转换后的 still 文件不可能和原 Motion Photo JPG 一样大，因为内嵌 MP4 被拆出去了。
- 这不是画质损失。

### 3. 视频处理

内嵌 MP4 通过 byte slicing 提取。

默认视频路径：

```bash
ffmpeg -i input.mp4 -c copy output.mov
```

随后用 AVFoundation 写入 Apple Live Photo metadata：

- QuickTime `com.apple.quicktime.content.identifier`
- timed metadata track `com.apple.quicktime.still-image-time`

关键修复：

`still-image-time` timed metadata 的 sample duration 必须是一帧时长。

错误写法：

```text
SampleDuration: 0.00s
```

正确写法：

```text
SampleDuration: 0.03s
```

之前 Apple Photos 拒绝导入的根因就是这里。修复后 OPPO 样例可以不转码导入 Photos。

### 4. PhotoKit 导入

Live Photo 导入使用：

```swift
PHAssetCreationRequest.forAsset()
addResource(with: .pairedVideo, fileURL: movieURL)
addResource(with: .photo, fileURL: imageURL)
```

静态照片导入使用：

```swift
addResource(with: .photo, fileURL: imageURL)
```

导入权限使用 Photos read/write 授权。导入完成后会把新资源加入指定相簿；默认相簿基名为：

```text
motiontrans_MMdd
```

实际相册会在导入前追加递增编号，如 `motiontrans_0706_1`、`motiontrans_0706_2`（见 `PhotosImporter.nextIndexedAlbumName`）。CLI 用 `--album` 指定固定名称时原样使用、不加编号。GUI（macOS / iOS）均采用此自动编号相册。

## 从 Apple Photos 导出 Android / OPPO Motion Photo

GUI 支持从系统 Photos picker 选择 iCloud / Photos 图库中的一张或多张照片。

导出策略：

- Live Photo 导出为单个 `.jpg` Motion Photo 文件。
- JPEG still 资源直接复用原字节，只插入 Android / OPPO Motion Photo XMP APP1 metadata。
- HEIC still 资源转换为最高质量 JPEG；这是有损步骤，但避免导出为 `HEIC + MOV`。
- pairedVideo 资源导出后通过 `ffmpeg -c copy` remux 为 MP4，不重编码音视频码流。
- 如果资源只是一张静态照片，则导出为 JPEG，不伪造动态照片。

默认导出目录：

```text
~/Pictures/motiontrans_export
```

App 内可以修改该目录，并通过 `UserDefaults` 记住。

当前导出的 Android / OPPO Motion Photo XMP 包含：

```text
GCamera:MotionPhoto
GCamera:MicroVideo
GCamera:MicroVideoOffset
Container:Directory
OpCamera:OLivePhotoVersion
OpCamera:VideoLength
```

这部分参考 MotionFlow 对 Android Motion Photo 的解析路径，以及现有 OPPO 样本中的字段形态。后续仍建议用真实 OPPO 相册做导入识别验证。

## 已验证样例

样例目录：

```text
6 月 8 日导入
```

包含 5 张 OPPO 图片：

- 3 张 Motion Photo
- 2 张静态 UltraHDR JPG

导入结果：

```text
converted 3, copied 2, failed 0
```

3 张 Motion Photo 已作为 Live Photo 导入 Apple Photos。  
2 张静态 HDR 图已作为普通照片导入 Apple Photos。

## 保真验证结果

### 静态 UltraHDR JPG

从 Photos 图库导出静态图原始资源后，与输入文件对比：

```text
byte-identical
```

保留内容：

```text
XMP-hdrgm Version: 1.0
DirectoryItemSemantic: Primary, GainMap
MPF NumberOfImages: 2
GainMap length: unchanged
```

结论：

本批 OPPO 静态 UltraHDR JPG 经 PhotoKit 导入后，图库原始资源逐字节保留，gain map / MPF / hdrgm 未丢失。

### Live Photo pairedVideo

从 Photos 图库导出 pairedVideo 后，与输出目录中的 MOV 对比：

```text
paired-video-byte-identical
```

视频参数保持：

```text
codec: hevc / hvc1
audio: aac / mp4a
video packet bytes: unchanged
audio packet bytes: unchanged
```

结论：

本批 OPPO Motion Photo 的视频在导入 Photos 后，pairedVideo 原始资源逐字节保留。

### 视频 HDR 状态

样例视频检测结果：

```text
codec: hevc / hvc1
pix_fmt: yuvj420p
color_range: pc
color_space: smpte170m
color_transfer: iec61966-2-1
color_primaries: smpte432
```

结论：

这批 OPPO Motion Photo 的视频轨没有检测到标准 HDR10 PQ 或 HLG metadata。它更像 P3 / full-range SDR 视频。工具能保留原有色彩标签和视频码流，但不能宣称该视频本身是 HDR 视频。

## 文件变小的原因

以 `IMG20260601175348.jpg` 为例：

```text
原始文件: 16,101,202 bytes
输出 JPG: 6,879,525 bytes
输出 MOV: 8,473,906 bytes
合计:     15,353,431 bytes
差额:        747,771 bytes
```

视频 payload 对比：

```text
原始内嵌 MP4 video packet bytes: 8,392,245
输出 MOV video packet bytes:     8,392,245

原始内嵌 MP4 audio packet bytes: 76,772
输出 MOV audio packet bytes:     76,772
```

结论：

文件变小来自容器开销、padding、Android/厂商 metadata、`free` box 等包装数据减少。音视频 packet payload 没变，不是转码或画质损失。

## 项目优势

- 针对 Android Motion Photo 到 Apple Live Photo 的真实兼容问题。
- 视频默认不转码。
- 静态图不重压。
- UltraHDR gain map 保留。
- 可直接导入 Apple Photos。
- 导入结果集中到专用相簿，批量失败会列出具体文件名。
- 可从 Apple Photos 反向导出本地 OPPO / Android 风格 Motion Photo。
- 已验证 OPPO 样例可不转码作为 Live Photo 导入。
- GUI 支持拖拽导入、Photos 图库选择导出，适合非命令行用户。

## 失败重试与排查记录

这一段用于保留实现过程中的关键失败路径，避免后续维护时重复踩坑。

### 旧 Python 路线失败

早期 `motion2live.py` 的核心问题：

- 依赖 `exiftool` 简单写 `ContentIdentifier`，但 Apple Live Photo 不只是普通 QuickTime tag。
- MOV 还必须有 `com.apple.quicktime.still-image-time` timed metadata track。
- still image 需要 Apple MakerNote tag `17`，不能只写普通 XMP/QuickTime tag。
- 直接用 `exiftool -MakerApple:ContentIdentifier=...` 写 OPPO JPG 会失败，提示 tag 不存在或不可写。

结论：

不能把 exiftool 当成 Live Photo 配对器。必须自己处理 Apple MakerNote 和 MOV timed metadata。

### Apple MakerNote 写入试错

第一次尝试写 Apple MakerNote 时，只写了裸 IFD：

```text
tag 0x0011 -> asset identifier
```

结果：

- 自己的解析器能读。
- ImageIO 读不到 `kCGImagePropertyMakerAppleDictionary`。
- 这意味着 Photos 也很可能不认。

随后用 ImageIO 生成一张最小 Apple MakerNote 样本反查结构，发现 Apple MakerNote 不是裸 IFD，而是：

```text
Apple iOS\0\0\1MM + big-endian IFD
```

修复后：

- `exiftool` 显示 `[Apple] ContentIdentifier`
- ImageIO 可读出 MakerApple 字典：

```text
{
    17 = "...";
}
```

### Android Motion Photo XMP 残留问题

第一次输出 still 时，虽然拆掉了内嵌 MP4，但仍保留 Android Motion Photo XMP：

```text
MotionPhoto=1
Item:Semantic="MotionPhoto"
Item:Mime="video/mp4"
```

问题：

输出 JPG 已经不再包含 embedded MP4 trailer，但 XMP 仍声明后面有 video/mp4。这会让 Photos 或其他解析器看到一个自相矛盾的文件。

修复：

- 删除 MotionPhoto / MicroVideo / OPPO motion 相关 XMP。
- 删除 `Container:Item` 中的 `MotionPhoto` / `video/mp4` 项。
- 保留 `hdrgm:Version`。
- 保留 `Primary, GainMap`。

修复后 still XMP 示例：

```text
DirectoryItemSemantic: Primary, GainMap
DirectoryItemMime: image/jpeg, image/jpeg
hdrgm Version: 1.0
```

### PhotoKit 3302 错误排查

多次导入 Live Photo pair 时，PhotoKit 返回：

```text
PHPhotosErrorDomain Code=3302
```

当时已经确认：

- still 有 Apple MakerNote tag `17`
- MOV 有 `com.apple.quicktime.content.identifier`
- MOV 有 `com.apple.quicktime.still-image-time` track
- still / movie identifier 匹配

尝试过的失败路径：

1. 调整 PhotoKit resource 添加顺序：

```swift
pairedVideo first, photo second
```

结果：仍然 3302。

2. 显式设置 UTI：

```text
public.jpeg
com.apple.quicktime-movie
```

结果：仍然 3302。

3. 用 primary-only / clean SDR JPEG 搭配同一个 MOV 做诊断。

结果：仍然 3302。说明问题不在 UltraHDR gain map still。

4. 改 MOV track 顺序：

```text
Video, Audio, Metadata
```

结果：仍然 3302。

5. 尝试不转码 MOV 兼容变体：

- 原始 MP4 直接 AVFoundation passthrough 写 Live Photo metadata
- video-only passthrough
- HEVC VUI metadata-only rewrite

结果：仍然 3302。

### 曾经误判为必须转码

在 `still-image-time` 根因定位前，曾实现过导入专用 H.264 fallback：

- 输出目录仍保留 stream-copy MOV。
- 导入 Photos 时如果 stream-copy 被拒绝，则临时生成 H.264/AAC MOV。

这个 fallback 可以导入成功，因此一度看起来像“Photos 必须转码才接受 Android 视频”。

后续证明这是误判。

### 最终根因：still-image-time sample duration

真正根因是 `still-image-time` timed metadata sample duration 写得太短。

失败版本：

```text
SampleDuration: 0.00 s
```

实际内部只有约 1 微秒。虽然 `StillImageTime` tag 存在，但 Photos 不接受这种 metadata sample。

修复：

把 `still-image-time` metadata group 的 duration 改成一帧时长：

```text
SampleDuration: 0.03 s
StillImageTime: 0
```

修复后：

- OPPO 样例 stream-copy MOV 可直接作为 `.pairedVideo` 导入。
- 不触发 H.264 fallback。
- 视频保持 HEVC / AAC 原码流。

验证：

```text
codec_name=hevc
codec_tag_string=hvc1
video packet bytes unchanged
pairedVideo exported from Photos is byte-identical
```

结论：

主流软件常转码不代表必须转码。对这批 OPPO 样例，关键是写对 Apple timed metadata 的 duration。

### 文件变小的误解排查

用户观察到：

```text
原始 16.1 MB -> 输出 JPG 6.9 MB + MOV 8.5 MB
```

排查后发现：

- 输出 JPG 变小是因为 embedded MP4 被拆出去了。
- 输出 MOV 比原始内嵌 MP4 小，是因为去掉 Android MP4 容器 padding / free box / 厂商包装数据。
- 音视频 packet payload 完全一致。

验证示例：

```text
原始内嵌 MP4 video packet bytes: 8,392,245
输出 MOV video packet bytes:     8,392,245

原始内嵌 MP4 audio packet bytes: 76,772
输出 MOV audio packet bytes:     76,772
```

结论：

文件变小不等于画质损失。实际音视频 payload 没变。

### HDR 保留验证

静态 UltraHDR JPG：

- 从 Photos 导出原始资源后，与输入文件 `cmp`。
- 结果逐字节一致。
- `hdrgm:Version`、`Primary/GainMap`、MPF 均保留。

Live Photo pairedVideo：

- 从 Photos 导出 pairedVideo。
- 与输出 MOV `cmp`。
- 结果逐字节一致。

视频 HDR 状态：

样例视频没有标准 HDR10 PQ 或 HLG metadata：

```text
color_transfer: iec61966-2-1
color_primaries: smpte432
```

结论：

- 静态图 UltraHDR gain map 在本批样例中经 PhotoKit 导入后原始资源层面保留。
- Live Photo 视频原始资源层面逐字节保留。
- 本批视频轨更像 P3 / full-range SDR，不应宣称视频本身是 HDR。

## 当前限制

- 重点验证了 OPPO JPG Motion Photo。
- HEIC Motion Photo 解析尚未充分验证；Live Photo 配对所需的 Apple still MakerNote 仍主要是 JPEG 路径，HEIC Motion Photo 仍不能视为完整支持。静态 HEIC/HEIF 的 EXIF 时间补齐已接入统一入口，但只编辑已有、可定位的 Exif item，不创建新的 HEIC Exif item。
- OPPO 相册里对 Motion Photo 手动选帧/更换封面后，主图观感可能比导入 iOS Photos 后的 Live Photo 封面更清楚；当前只确认转换后视频码流未变，具体差异原因未知，可能与 OPPO/iOS 的封面帧选择、预览代理、锐化或 HDR/tone mapping 策略有关。
- Google Pixel / Samsung / Xiaomi 需要更多真实样本测试。
- Apple Photos 是否按 HDR 显示 Android UltraHDR gain map，取决于系统和 Photos 支持；当前验证的是原始资源层面保留。
- HEIC Live Photo 反向导出到 Android / OPPO Motion Photo 时 still 必须转 JPEG，目前采用最高质量 JPEG 编码；pairedVideo 保持 stream copy。
- 反向导出的 OPPO / Android Motion Photo 需要继续用真实 OPPO 相册验证兼容性。
- 目前 App 需要本机安装 `ffmpeg`。
- App 是 ad-hoc 签名，未做 Developer ID notarization。
- GUI 已经有导入前预览统计，但仍需完善：
  - 已有：总照片数、实况照片数、静态图数、视频数、忽略数。
  - 缺少：其他可导入媒体数。
  - 当前普通视频会被预览计入；GUI 纯导入模式下直接把原视频文件交给 PhotoKit 作为普通视频导入 Photos。
  - GUI 预览和实际导入都按递归文件夹处理。

## 源码审计补充记录

这一段来自逐文件阅读当前源码后的补充，用来记录工作文档此前没有写清楚的实现细节和偏差。

### CLI 仍保留导出 pair 模式

虽然当前 GUI 目标已经改成“直接导入 Photos，不提供两个选项”，但 CLI 仍然支持：

```text
--export-pair
--no-export-pair
verify --image ... --movie ...
```

CLI 默认 `--export-pair` 开启，方便命令行调试和 `verify` 检查。命令行直接运行：

```text
motiontrans convert <input>
```

仍会输出 pair 到默认目录，例如：

```text
<导入文件夹名>_LivePhoto
```

GUI 导入模式现在调用：

```text
convert <path> --import --no-export-pair --recursive --album motiontrans -v
```

在这个模式下：

- Motion Photo 转换所需的 JPG/MOV pair 写入系统临时目录。
- PhotoKit 导入完成后临时目录会被删除。
- 静态照片和普通视频直接用原文件导入 Photos，不复制到输出目录。
- 源文件夹旁边不会留下 `_LivePhoto` 文件夹。

### 普通视频直接导入 Photos

源码中 `main.swift` 当前对媒体分类是黑名单策略：

```swift
明确非媒体扩展名 -> skip
已知视频扩展名 -> video
其他有扩展名文件 -> image
```

但当前处理逻辑中：

- Motion Photo 图片：转换为 Live Photo，可导入 Photos。
- 非 Motion Photo 图片：在 GUI 纯导入模式下直接把原文件作为静态照片导入 Photos；CLI 导出 pair 模式下才会复制到输出目录。
- 普通视频：在 GUI 纯导入模式下直接把原文件作为普通视频导入 Photos；CLI 导出 pair 模式下才会复制到输出目录。

因此普通视频不需要转码、不需要写 Live Photo metadata，也不需要特殊兼容处理；它只需要作为 `.video` 资源交给 PhotoKit。

### GUI 预览和实际导入范围

GUI 预览函数 `expandMediaURLs` 会递归枚举拖入文件夹里的所有文件。

GUI 调用 CLI 时也传入递归参数：

```text
convert <path> --import --no-export-pair --recursive --album motiontrans -v
```

因此当前 GUI 的预览统计和实际导入范围是一致的：拖入文件夹时包含子文件夹里的支持媒体。

### 其他媒体统计目前不单独拆分

用户提出的“其他文件/其他可导入媒体”统计，目前源码里没有单独类别。

当前 GUI 只有：

```swift
livePhoto
still
video
unsupported
```

拖拽和文件夹扫描会按黑名单策略把非黑名单、非视频文件归为静态图候选。Photos 拒绝导入的文件会进入失败清单，而不是静默忽略。如果未来要在 UI 上区分“常见图片”和“其他可导入媒体”，需要新增 `otherImportableMedia` 类别；当前只按 `still/video/live/skipped` 展示。

### HEIC 支持边界

Motion Photo 转 Live Photo 的 Apple still identifier 写入仍使用 `JPEGAppleMetadata`，它要求：

- 文件是 JPEG SOI 开头。
- 存在 Exif 和 ExifIFD。
- 如果已有 MakerNote，则原有空间必须足够写入 Apple MakerNote。
- 如果没有 MakerNote，则需要能在 ExifIFD 中新增 Apple MakerNote 条目。

所以 HEIC Motion Photo 目前最多只能被解析尝试，不能视为完整支持。静态 HEIC/HEIF 直接导入 Photos 时会按文件扩展名设置 UTType；EXIF 时间补齐也已走统一入口，但只编辑已有可定位的 Exif item，不创建新的 HEIC Exif item。

### ftyp fallback 不是完全无 metadata 扫描

目标里曾写“metadata 缺失时 fallback scan embedded MP4 box”。

当前 `MotionPhotoParser` 会先判断文本中是否存在 Motion Photo 候选字段：

```text
MotionPhoto="1"
MicroVideo="1"
MicroVideoOffset
MediaDataOffset
Item:Semantic="MotionPhoto"
Item:Mime="video/mp4"
```

只有先命中这些候选字段，才会继续做 `ftyp` 扫描。因此当前 fallback 是“有 Motion Photo 迹象但 offset 解析失败时扫描 ftyp”，不是“完全没有 metadata 时盲扫 ftyp”。

### JPEG 不重压写入 Apple MakerNote

当前策略不是重建 Exif，也不是用 ImageIO 重新编码 JPEG。

`JPEGAppleMetadata` 会优先查找现有 Exif MakerNote tag，并在原有 MakerNote 存储区内替换为 Apple MakerNote。这样可以避免移动 scan data 和重压图片。

如果没有 MakerNote tag，但存在 ExifIFD，则会在 ExifIFD 中新增 Apple MakerNote 条目，只移动 JPEG metadata segment，不重压 scan data。

限制是：

- MakerNote 空间不够时会失败。
- 如果既没有可用 MakerNote 空间，也没有可编辑的 ExifIFD，则会失败。
- 这是有意的保守策略，目的是不为了写 Apple metadata 去重压图像。

新发现：

- OPPO 相册里手动选帧/更换封面后导出的 Motion Photo 样本 `IMG_20260615_005203.jpg` 有 ExifIFD，但没有 Exif MakerNote tag。
- 修复前因此报错：

```text
JPEG Exif MakerNote tag not found; cannot write Apple asset identifier without re-encoding
```

- 现在已支持在已有 ExifIFD 中新增 Apple MakerNote 条目，并只移动 JPEG metadata segment，不重压 scan data。该样本已验证可输出 Live Photo pair。

### 输出目录同名文件会被覆盖

`copyMedia` 发现输出目录里已有同名文件时，会先删除目标再复制。

这不会修改原始输入文件，但会覆盖输出目录里的旧结果。发布前如果希望更稳妥，可以改成自动生成 `-1`, `-2` 后缀，避免覆盖历史输出。

### DMG 构建细节

`scripts/build_dmg.sh` 当前做了这些事：

- `swift build -c release`
- 把 CLI 复制进 `.app/Contents/Resources/motiontrans`
- 用 `swiftc` 单独编译 SwiftUI app
- 写入 `Info.plist`
- ad-hoc codesign
- 用 `hdiutil create` 生成 `dist/MotionTrans.dmg`

当前没有：

- Developer ID 签名
- notarization
- 内置 ffmpeg

所以 GitHub 发布时要注明：首次运行可能需要用户在系统设置里允许打开，并且机器上需要安装 ffmpeg。

## 发布到 GitHub 前建议

### README 应突出

- 解决什么问题。
- 为什么不是普通拖进 Photos。
- 为什么不是简单拆 JPG + MOV。
- 不转码导入成功的关键：`still-image-time` timed metadata sample duration。
- HDR/gain map 的验证结论。

### 建议增加测试样本矩阵

按设备分类：

- OPPO / OnePlus
- Google Pixel
- Xiaomi
- Samsung

按格式分类：

- JPG Motion Photo
- HEIC Motion Photo
- UltraHDR JPG Motion Photo
- 静态 UltraHDR JPG
- 普通 MP4 / MOV

### 建议增加验证命令

验证 still：

```bash
exiftool -G1 -s -a -ContentIdentifier -XMP-hdrgm:all -DirectoryItemSemantic -MPF:all image.jpg
```

验证 MOV：

```bash
exiftool -ee -G1 -s -a -ContentIdentifier -StillImageTime movie.mov
ffprobe -v error -show_streams movie.mov
```

验证 packet payload：

```bash
ffprobe -v error -select_streams v -show_entries packet=size -of csv=p=0 movie.mov | awk '{s+=$1} END{print s}'
```

## 后续路线

1. ~~完善 GUI 预览统计和导入汇总。~~（已完成，见「更新记录 2026-07-06」）
2. ~~支持更多媒体类型直接导入。~~（已完成，改为黑名单跳过 + 尝试全部导入）
3. 增加内置 ffmpeg 或提示安装流程。
4. 增加测试 fixture 和自动验证脚本。
5. 做 Developer ID 签名和 notarization。
6. 收集 Pixel / Samsung / Xiaomi 样本，补齐解析兼容性。

## 更新记录

### 2026-07-06 —— 媒体识别、导入汇总、相册命名

> 注意：以下改动已编译通过（CLI `swift build` + GUI `swiftc -typecheck`），但**尚未实机测试**导入 Photos 的行为，需后续验证。

**背景**：一次 216 个文件的导入里，1 个 `.png` 被静默丢弃（旧逻辑用扩展名白名单 `jpg/heic` 过滤，`.other` 在进循环前就被剔除，既不计数也不报错）。

1. **媒体识别改为黑名单**（`Sources/.../main.swift`）
   - 删除白名单过滤。除黑名单扩展名（`.txt/.zip/.pdf/...`）、无扩展名、隐藏文件外，**其余一律尝试导入**。
   - 已知视频扩展名走视频导入，其余当作图片（动态照片→Live Photo，否则→静态）。Photos 拒绝的算失败，不再静默忽略。

2. **绝不回退**（硬约束）
   - 判定为动态照片但内嵌视频提取/转换失败 → 直接报错并带文件名进失败列表，**禁止降级成静态**。`invalidMotionPhoto` 走通用 catch 计入失败，只有 `notMotionPhoto` 才走正常静态路径。
   - 注意：Live Photo 导入时那串 no-transcode / H.264 fallback 变体不算「回退」——产物仍是 Live Photo，只是换编码让 Photos 接受。

3. **结构化导入汇总**（CLI 结尾输出，GUI 解析）
   - 机器可读行：`[stats] total=.. live=.. still=.. video=.. failed=.. skipped=.. hdr=..`
   - 人读汇总 + HDR 提示 + **失败/跳过清单（每条带文件名+原因）** + 结论行。
   - 失败才 exit 1；仅有跳过时 exit 0。
   - GUI：`runCLI` 不再因非零退出码吞掉整批统计；`parseImportTotals` 改读 `[stats]`；新增 `skipped` 统计。

4. **GUI 预览分类器修复**（`AppSources/.../main.swift`）
   - `classify()` 旧用严格 `String(data:encoding:.utf8)`，遇 JPEG 二进制返回 nil → 全部误判为静态。改为有损 `String(decoding:as:UTF8.self)`（与 CLI 解析器一致）并补齐动态照片标记；扩展名分类与 CLI 黑名单对齐。

5. **相册命名带日期 + 递增编号**
   - 默认相册从 `motiontrans` 改为 `motiontrans_MMdd_N`（如 `motiontrans_0706_1`）。
   - `PhotosImporter.nextIndexedAlbumName(base:)` 授权后扫描已有 `motiontrans_0706_*` 取最大编号 +1，导入前解析一次。
   - CLI 输出 `[album] xxx` 标记；GUI 首个 root 让 CLI 自动生成、解析后传给后续 root 复用，保证「一次导入操作 = 一个相册」。
   - 用户 `--album 自定义名` 时原样使用、不加编号（`Config.albumAutoIndex` 标记区分）。

**待验证**：png/其他新格式实际导入 Photos 是否被接受；相册编号在真实照片库里递增是否正确；多文件夹一次拖入是否共用同一相册。

### 2026-07-06（补）—— GUI 交互重构：待导入列表 / 进度条 / 结果卡片 / 历史

> 同样**尚未实机测试**，仅编译通过。

1. **CLI 支持多输入 + 进度标记**：`Config.input` 改为 `inputs: [URL]`，`convert` 可接多个路径；跨输入去重合并。循环里输出 `[total] N` 和每项 `[progress] done/total name`。另加 `[failed] name\treason`、`[skipped] name\treason` 机器可读行，供 GUI 构建结果面板。
2. **GUI 待导入列表按"来源"展示**（`ImportSource`）：列表行对应用户实际添加的东西 —— 拖入一个文件夹就是**一行文件夹**，副标题显示扫描出的统计（`N 个媒体（实况 x 静态 y 视频 z）· 跳过 w`）；拖入单个/多个文件则每个文件一行（带类型标签）。每行「−」仅从队列移除、不删原文件（文件夹整行移除即移出整个文件夹）。列表上方显示合计（共 N 个媒体 + 实况/静态/视频/跳过分项）。导入时把这些来源路径一次性传给 CLI（带 `--recursive` 递归展开，单进程、单相册、单汇总）。
   - 早期实现曾用逐文件的 `SelectableItem`（把文件夹展开成几百行），因太混乱改为按来源聚合。
3. **真进度条**：`streamCLI` 用 `FileHandle.bytes.lines` 流式读取 CLI stdout，解析 `[progress]` 驱动 `ProgressView`。stdout/stderr 合并到同一 pipe。
4. **结果与日志分离**：结果做成 `SummaryCard`（成功/实况/静态/视频/失败/跳过 + HDR 提示 + 结论 + 可展开的失败/跳过清单）单独展示；原始 CLI 日志收进 `DisclosureGroup`「查看本次日志」默认折叠。删除旧的 `ImportPreview`/`ImportTotals`/`scanImportPreview`/逐 root `runCLI`。
5. **历史记录**：每次导入的 `ImportSummary` 存到 `~/Library/Application Support/MotionTrans/history.json`（上限 200 条），「历史记录」按钮弹出 `HistoryView` 查看过往（时间/相册/计数/失败跳过文件名）。

**待验证（新增）**：流式进度是否顺滑；一次传几百个路径给 CLI 是否有 argv 长度上限问题；历史 JSON 读写与展示；结果卡片在失败/跳过时的展示。

### 2026-07-06（补2）—— 进度条真实化 + 硬性"无重编码" + iOS 版

1. **进度条之前是假的**：CLI 用 `print`，输出被 GUI 管道接收时是块缓冲，`[progress]` 行憋到结束才刷出 → 进度 0 猛跳 100%。修复：CLI 启动加 `setvbuf(stdout, nil, _IOLBF, 0)` 改行缓冲，GUI 流式读取即可实时推进。

2. **硬性原则：视频必须无损（no re-encode），失败即报错**。用户明确"有损导入应该报错让用户核查，必须无重编码"。
   - macOS：删除了 `convertOne` 里最后那个有损 H.264/AAC 兜底（`transcodeWithLivePhotoMetadata`），所有无损直通变体都被拒时**直接抛错**。同时删掉了已无引用的 `transcodeWithLivePhotoMetadata` 和 `transcodeMP4ToImportMOV`。保留的 fallback 都是无损（直通 / video-only / ffmpeg HEVC 元数据重写 `-c copy`）。
   - 该原则已写进记忆 `feedback_no_fallback.md`。

3. **iOS 版（新增，目录 `iOS/`）**——安卓动态照片 → iPhone Live Photo，只做导入方向。
   - **架构**：iOS 不能起子进程、也没有系统 ffmpeg/exiftool。做法是把核心源码改成跨平台（`Utilities` 的 `Shell`、`LivePhotoMovieWriter` 的 3 个 ffmpeg 函数、`Verifier` 的 exiftool 检查都加 `#if os(macOS)` 守卫），iOS 直接复用 `MotionPhotoParser`/`JPEGAppleMetadata`/`AndroidXMPRewriter`/`LivePhotoMovieWriter`/`PhotosImporter`/`Verifier`。
   - **转换**：`iOS/Sources/LivePhotoConverter.swift` 进程内转换 —— 解析 → 写带 Apple 标识的静态图 → `addLivePhotoMetadata`（AVFoundation 样本直通，**无重编码**）→ 校验 → PhotoKit 导入。直通被拒先去音轨再无损试一次，仍失败**直接报错，绝不有损转码**。
   - **UI**：SwiftUI + `UIDocumentPicker`（选文件或文件夹）；按来源展示的待导入列表 + 「−」移除；导入前统计；真进度条（进程内逐个回调）；结果卡片；历史（`~/Library/Application Support/MotionTrans/history.json`）。相册同为 `motiontrans_MMDD_N`。
   - **工程**：`iOS/project.yml`（xcodegen 生成 `.xcodeproj`），复用 `Sources/MotionTrans` 但排除 `CLI.swift`/`main.swift`。
   - **构建**：模拟器 `BUILD SUCCEEDED`；真机未签名构建成功，打包出 `iOS/dist/MotionTrans-unsigned.ipa`。
   - **装机**：ipa 未签名，最省事用 Xcode 打开 `iOS/MotionTrans.xcodeproj`、选 Apple ID team、连真机 Run；或用 Sideloadly/AltStore 签名侧载。

**待验证（iOS）**：真机实跑 —— 动态照片是否真成 Live Photo、UltraHDR 是否保留、失败项是否如期报错（不静音、不有损降级）；安全作用域资源(文件夹)读取是否正常。

### 2026-07-06（补3）—— EXIF 时间补齐（历史记录，已被补4取代）

> 这是早期实现记录。当前状态以“补4”为准：JPEG / PNG / 现有 Exif item 的 HEIC/HEIF 已接入统一入口。

**背景**：醒图（Xingtu）相机导出的照片不写 EXIF `DateTimeOriginal`，导入 Apple Photos 后时间显示成"导入时刻"，丢失拍摄时间。手机照片传到 Mac 后 `creationDate` 经常被 AirDrop/iCloud 重置，`modificationDate` 更可靠。

**当时策略**：当静态 JPEG 缺 `ExifIFD:DateTimeOriginal` 时，用文件 mtime 回填三个字段：
- `IFD0:DateTime` (0x0132)
- `ExifIFD:DateTimeOriginal` (0x9003)
- `ExifIFD:DateTimeDigitized` (0x9004)

已有 EXIF 时间绝不覆盖。原文件永不修改（exportPair=true 时覆盖 output 副本；exportPair=false 时写 temp；iOS 永远写 temp）。

**开关**：默认开，可关。
- CLI：`--no-file-time-fallback`
- macOS app：`@AppStorage("fileTimeFallback") = true` + importActionBar checkbox Toggle
- iOS app：同上

**实现**：
1. **JPEG 路径（已验证）** — `JPEGAppleMetadata.ensureEXIFDateTime`：
   - 定位 EXIF APP1 段，在 ExifIFD 内原地插入 IFD entry
   - value 数据追加到 APP1 末尾
   - 同步更新 APP1 长度字段（16-bit）
   - scan hash 校验保证 image scan 字节不动
   - 端到端测过：抹时间的 JPG → 输出含 `DateTimeOriginal` = mtime；已有时间不被覆盖；`--no-file-time-fallback` 关闭有效；原文件未动

2. **HEIC 路径（当时记录：骨架阶段）** — `HEICExifMetadata.ensureEXIFDateTime`：
   - 解析 ISO BMFF box 树，找 `meta`/`iinf`/`iloc`
   - 找 type 为 `Exif` 的 item ID
   - 从 `iloc` 找该 item 数据位置（construction_method=0 文件偏移 / =1 idat 索引）
   - 提取 TIFF data，用 `TIFFDateTimeEditor` 编辑
   - 新 TIFF data 追加到文件末尾，包成 `free` box
   - 更新 `iloc` 该 item 的 offset/length 指向新位置
   - **不动 mdat**（图像数据）
   - 当时已编译通过，**未端到端测试**（需要真实 HEIC 样本）；当前已接入统一入口，仍待真实 HEIC 样本端到端验证

3. **TIFFDateTimeEditor.swift**（当时新增）：纯 TIFF 编辑器，从 JPEGAppleMetadata 抽出来的 IFD 编辑逻辑。原本计划让 JPEG/HEIC 共用，但 JPEG 路径需要同步更新 APP1 长度字段（容器相关），TIFF 编辑器是容器无关的，所以 JPEG 路径回滚到内嵌实现。当前 `TIFFDateTimeEditor` 服务 HEIC/HEIF Exif item 与 PNG `eXIf` chunk。

**当前状态**：见补4。HEIC 已接入统一入口；PNG 已新增 `eXIf` 写入；iOS 和 CLI 都已改用统一入口。真实 HEIC 样本端到端验证仍待补。

**深层防御**：`applyFileTimeFallbackIfEnabled` 在 exportPair=true 覆盖 importURL 前断言 `input != importURL`，防止未来 `copyMedia` 行为变了把数据写回用户原文件。

### 2026-07-06（补4）—— EXIF 时间补齐接入 JPEG / HEIC / PNG 统一入口

**背景**：图片导入范围已经是黑名单外全部尝试导入，当前问题不是“支持哪些图片导入”，而是缺少拍摄时间时如何按格式写 EXIF。

**实现**：

- 新增 `ImageEXIFDateTimeWriter` 作为统一入口，按真实文件头/扩展名分派到 JPEG、PNG、HEIC/HEIF。
- JPEG 继续走 `JPEGAppleMetadata.ensureEXIFDateTime`，保持 scan data hash 校验；只要 IFD0 / ExifIFD / GPS IFD 里已有常见时间 tag，或 EXIF/TIFF payload 内已有 `yyyy:MM:dd HH:mm:ss` 风格日期时间字符串，就零修改。
- HEIC/HEIF 接入已有 `HEICExifMetadata.ensureEXIFDateTime`；当前仍只编辑已有、可定位的 Exif item，不创建新的 HEIF metadata item；同样已有任意常见 EXIF 时间字段或日期时间字符串就零修改。
- PNG 新增 `PNGExifMetadata.ensureEXIFDateTime`，无 `eXIf` 时插入最小 TIFF EXIF chunk；已有任意常见 EXIF 时间字段或日期时间字符串时零修改；不触碰 `IDAT` 图像数据。
- CLI 静态图路径、Motion Photo still 时间补齐路径、iOS `LivePhotoConverter` 都改为调用统一入口。
- `iOS/project.yml` 重新生成 `.xcodeproj`，共享源码里的 HEIC/TIFF/PNG/统一入口文件已进入 iOS target。

**验证**：

- `swift build` 通过。
- `swift test` 新增 PNG 单元测试：插入 `eXIf`、二次调用不重复写、已有 IFD0 DateTime 不写、已有 DateTimeDigitized 不写、已有私有日期时间字符串不写、统一入口分派 PNG。
- `xcodebuild ... generic/platform=iOS CODE_SIGNING_ALLOWED=NO` 通过；同时修复 iOS 既有编译问题：`model.fileTimeFallback` 作用域错误、`.toggleStyle(.checkbox)` 在 iOS 不可用。
- `./scripts/build_dmg.sh` 通过，`dist/MotionTrans.app` 和 `dist/MotionTrans.dmg` 已更新。
