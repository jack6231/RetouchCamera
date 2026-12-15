# RetouchCamera（iPhone）

与 `RetouchStudio` 配套的专业数字底片采集相机。底层 XMP 元数据模型（`PhotoXMP`、星级与五色色标）及多核 16 位无损条带编解码、直方图分析（`TIFFCodec`、`Histogram`）直接复用同级目录的 `../RetouchCore` 包。
本工程严格遵守职责边界：**只负责前期光学曝光控制、多帧计算摄影底片采集与快门后极速 100% 像素级验片选片**，绝不内置任何滤镜、调色、美颜或裁剪滑块——所有后期显影与精修均交由 `RetouchStudio`（iPhone / Mac）或 Lightroom 完成。要求 iOS 17 及以上、只支持 iPhone。

## 核心采集模式

- **单帧 Pro RAW**：支持 12MP 纯传感器拜耳原始数据（`BAYER DNG`，零机内锐化与涂抹）、48MP `Apple ProRAW`（Pro 机型）及 `16-bit 无损 Deflate TIFF`；提供 P / ISO 优先 / S 快门优先 / M 全手动档位、ETTR 护高光、13 / 24 / 48 / 120mm 原生光学焦段硬切换、旁轴式无损参考框线（28 / 35 / 50 / 85mm / XPAN 65:24）、分离式 AF 对焦与 AE 点测光、Eye-AF 眼部追焦及中央灰卡点测白平衡锁定
- **长曝光堆栈 + Live Bulb**：内置「丝滑流水（均值 ND）」「车轨星轨（高光最大值）」「慢门去路人（时域中值）」3 种堆栈算法；支持 1s–60s 预设快门与 **Live Bulb 实时显影**（取景器实时呈现堆栈演进，点按快门随时收片），输出 16-bit TIFF
- **曝光包围（AEB）**：支持 3 / 5 / 7 张、±0.7 至 ±3.0 EV 对称曝光步进；可选机内直接合成 16-bit 线性 HDR TIFF，或保留整组原始底片序列文件夹（`_SEQ`）
- **对焦包围（Focus Bracketing）**：标定近点 A 与远点 B 后按景深重叠密度（精细 / 标准 / 快速）规划非线性推焦步进，首帧自动锁定 AE / WB，机内完成焦点呼吸效应尺度补偿与全景深合成（或保留源序列），输出 16-bit TIFF
- **像素位移超分（Pixel Shift）**：采集 8 / 12 / 16 帧序列，结合陀螺仪亚像素位移先验对齐与运动区域鬼影剔除，输出 `1× 真彩免伪色` 或 `2× 超分（4 倍像素）` 16-bit TIFF
- **电子 ND 与深度图附属采集**：诚实展示镜头物理光圈，提供 ND4–ND1024（2–10 档）多帧均值电子减光，并可同步采集 `_depth.tif` 深度图附属文件（不在原片像素焊死假虚化）；配合陀螺仪稳态自动快门、3s / 10s 延时防震触发、实时三通道 RGB 直方图、RAW 斑马纹、峰值对焦、2.5× 调焦放大镜与双轴水平仪

## 极速验片与 RetouchStudio 零导入工作流

- **100% 像素级验片与 XMP 初筛**：拍后点击左下角底片缩略图进入极速验片页，支持双击或 `1:1 100%` 逐像素拖动查验合焦、`CLIP CHECK` 高光溢出（红）/ 死黑截断（蓝）闪烁检查、0–5 星级与五色色标标记（实时写回同名 `.xmp`，与 `RetouchStudio` / Lightroom 无损互通），发现虚焦废片可连同附属文件当场删除
- **共享目录零导入直修**：在「RS 目录」设置中可将底片输出目录直接绑定至「文件」App 里的「我的 iPhone › RetouchStudio › 图库」或 iCloud 云盘共享文件夹——按下快门即落盘共享目录，切到 iPhone 端 `RetouchStudio-iOS` 或 Mac 端 `RetouchStudio` 即可直接修图，无需相册中转或二次拷贝；也可在验片页点「发送至 RetouchStudio 精修」原位打开（`LSSupportsOpeningDocumentsInPlace`）

## 开发

```bash
open RetouchCamera.xcodeproj
./scripts/test.sh                             # 单元测试（模拟器）：跑全部 RetouchCameraTests
./scripts/test.sh FocusBracketingTests        # 只跑指定测试套件
RC_TEST_DESTINATION="platform=iOS,id=<UDID>" ./scripts/test.sh   # 在真机上跑
```

模拟器没有物理摄像头与陀螺仪硬件时会自动启用 `OPTICAL SIM` 光学仿真传感器，可完整运行五大拍摄模式、多帧合成管线、实时直方图与 XMP 落盘；物理 Bayer DNG / Apple ProRAW、硬件多摄切换与深度图采集需在真机上验证。

包名：工程里的包名取自 `RC_BUNDLE_ID`，默认 `com.moatable.RetouchCamera`。`./scripts/test.sh` 跑测试时默认换成 `local.retouchcamera.test`（可用 `RC_TEST_BUNDLE_ID` 覆盖），与设备上日常使用的 App 互不影响。
