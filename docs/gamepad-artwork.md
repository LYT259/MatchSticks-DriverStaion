# 手柄实机素材与标定

## 使用规则

- PlayStation 全系列（DualShock 3、DualShock 4、DualSense）统一使用 PS5 DualSense 外观；真实输入映射仍按实际型号。
- Xbox 360、Xbox One、Xbox Series 统一使用 Xbox Series 外观；真实输入映射仍按实际型号。
- 罗技 F310、Extreme 3D Pro 与飞智冰原狼 4 使用各自标准版外观；Extreme 3D Pro 使用飞行摇杆专用输入与指示布局。冰原狼 4 正式界面只使用官方 `direwolf4-reference.png`，历史重建图不再被运行时外观目录引用。
- 当前仅用于私有仓库和本机应用。厂商图片的公开再分发授权未据此视为已获批准；任何公开发布前必须重新审查素材条款。
- 所有图片离线打包，不在运行时请求远程 URL。现有图片保持原比例，不做拉伸或透视变形。

## 素材来源与校验

| 资源 | 型号/外观 | 来源 | 入库尺寸 | SHA-256 |
|---|---|---|---|---|
| `dualsense.png` | PS5 DualSense 白黑标准版 | [PlayStation 官方原生透明正面图](https://gmedia.playstation.com/is/image/SIEPDC/dualsense-controller-product-thumbnail-01-en-14sep21?wid=1920&fmt=png-alpha)，原始资源 `dualsense-controller-product-thumbnail-01-en-14sep21` | 1920×1080 → 透明裁切 1192×848 | `ff36ad0ee119e719dd2afd5368c16094b08683a557ad682bf829018a248462ba` |
| `xbox-series.png` | Xbox Wireless Controller Carbon Black | [Xbox Gallery 0_4](https://assets.xboxservices.com/assets/fa/b8/fab86afd-63d6-45a9-862f-798e5e45cda2.jpg?n=111101_Gallery-0_4_1350x759.jpg) | 1023×736 | `f891dadc1eb03656ec14613abdd311b72827abaf55ae3ee2a9b9265c92d9a2b0` |
| `f310.png` | Logitech F310 黑蓝标准版 | [Logitech F310](https://www.logitechg.com/en-us/shop/p/f310-gamepad)，原始资源 `f310-gallery-1.png` | 755×556 | `d10490917e3125deeff5fadc9dc5ba7421bdc4557a3fbc900cf9f146ad0d0253` |
| `direwolf4-reference.png` | 飞智冰原狼 4 标准版 | 飞智官方 Space Station 4.2.3.1 内 `.vite/build/assets/images/product/Controller/fp4/132/main.png`，[官方软件页](https://www.flydigi.com/index/down?nav_id=2) | 原生 492×341，不重绘或放大 | `1bcbad60aaf2e37c2e8d9c9733346b4421bce0ab2268437e9b3af740493dfd69` |
| `extreme3dpro.png` | Logitech Extreme 3D Pro 飞行摇杆 | [Logitech Extreme 3D Pro](https://www.logitechg.com/en-us/shop/p/extreme-3d-pro-joystick)，原始资源 `3dpro-gallery-1.png` | 1510×1112 | `e1db5800a95963e771f8606b175579a4eebee181ab32cb8b52fb12956c976dc3` |

Xbox 图片做过边缘白底透明化与透明边界裁切，再用 `scripts/clean-artwork-edges.swift --dark-shell` 去掉肩线以下残留的不透明抠图底色（握把尖端的碎点与地面反光、握把之间的细横线）。画布尺寸与坐标不变，顶沿、肩键顶面和肩部倒角的反光保留；手柄本体、按钮、颜色和标志未重绘。其他图片仅做格式转换或保持原始文件。所有入库 PNG 均已确认带 alpha 通道。

`--dark-shell` 只适用于这张黑色壳体的照片：它依赖「肩线以下的壳体没有亮边、任何位置没有比 0.62 更亮的真实像素」这两个事实，浅色壳体不能用。默认模式的行为与之前一致。

## 标定方法与主要锚点

其他素材使用 `.build/grid-overlay.swift` 辅助标定。DualSense 清晰版使用归一化相关的局部模板匹配定位主体与摇杆帽，逐像素复核相关性；肩键从 alpha>128 且亮度<96 的真实连通区域提取。生产坐标表位于 `Sources/MatchSticksDriverStaion/Views/GamepadArtwork/GamepadArtwork.swift`，渲染时统一使用 `GamepadArtworkSpec.region(_:in:)` 的 aspect-fit 变换，全部锚点由 `GamepadArtworkTests` 固定回归。

当前 DualSense 使用 1920×1080 原生图（不是 1600×900 缩放副本），alpha 前景边界为 `(380,151,1160×816)`；增加 16 像素边界后裁切为 `(364,135,1192×848)`。原标定坐标通过 `x'=1.2x−364`、`y'=1.2y−135` 转换，宽高同乘 1.2。图片不重绘、不锐化，渲染显式使用高质量插值。

| 资源 | 左摇杆井（x,y,w,h） | 右摇杆井（x,y,w,h） | 方向键区（x,y,w,h） | 触控板 / 中央标志区（x,y,w,h） |
|---|---|---|---|---|
| DualSense | 317.6,311.4,177.6,177.6 | 696.8,306.6,177.6,177.6 | 125.6,129,225.6,225.6 | 360.8,28.2,456,254.4 |
| Xbox Series | 190,135,140,145 | 565,290,145,150 | 310,295,145,150 | 465,75,90,90 |
| F310 | 210,290,135,140 | 405,290,135,140 | 110,165,145,145 | 340,185,80,65 |
| Direwolf 4 | 83.87,55.40,86.77,85.50 | 265.56,135.41,76.17,79.66 | 148.87,130.52,71.83,75.39 | 230.46,33.47,29.08,35.97 |
| Extreme 3D Pro | 300,0,400,600（方向指示区） | 300,0,400,600（Z 扭转指示区） | 400,120,120,140 | 1120,760,120,200（Slider） |

## 按键键形

按下高亮画在键面上，不画标定框。各款键形存放在 `GamepadKeyShapes.swift`，坐标是素材像素，由 `scripts/calibrate-gamepad-keys.swift` 从图片里量出来（漫水找键面、沿暗缝描轮廓、按亮度的低谷找扳机接缝）；`swift scripts/calibrate-gamepad-keys.swift --review <目录>` 会把量出的键形叠画到素材上，供人眼核对。方向键四个方向各占一块、互不重叠；Xbox 扳机只亮正面可见的弧面，由素材的透明通道裁掉被壳体挡住的部分。没有键形的外观退回标定框。`GamepadKeyFeedbackTests` 固定键形的几何位置与实际渲染，`ArtworkIntegrityTests` 固定 Xbox 外轮廓的清理结果。

摇杆帽使用独立 `leftStickCap` / `rightStickCap` 区域。可移动行程逐款由「井区域与帽区域之差」计算，不手写统一行程；`GamepadArtworkTests` 对 aspect-fit 留白、零值回中、超量程钳制和系列资源映射做回归。

Extreme 3D Pro 的握把、掌托和扳机根据原厂俯视与侧视照片建模。俯仰和横滚共用座圈中心，按圆形行程限制到 17°。Z 轴绕底座杆轴扭转，最大显示角为 22°。角度用于可视化，输入值沿用原有映射。
