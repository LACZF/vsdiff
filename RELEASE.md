# TwinDiff 发布信息

发布相关配置、构建方式与版本历史的统一归档。日常使用说明见 [README.md](README.md)。

## 应用标识

| 项目 | 值 | 说明 |
| --- | --- | --- |
| 应用名称 | TwinDiff | 曾用名 VsDiff、Diffly，桌面图标与页头均已更名 |
| bundleName | `com.example.VsDiff` | 与 AGC 发布 Profile 匹配，**不要修改**，否则发布签名失败 |
| 版本号 | 1.0.0（versionCode 1000000） | 定义在 `AppScope/app.json5`，发布前递增 |
| 目标 SDK | HarmonyOS 6.1.0(23) | 见 `build-profile.json5` |
| 运行环境 | 完全离线，无存储权限 | 文件访问全部走系统选择器的临时授权 |

## 构建与产物

```sh
./BuildHarmonyOS.sh              # 调试签名 HAP（默认）
./BuildHarmonyOS.sh debug run    # 构建 + 安装到本机并启动
./BuildHarmonyOS.sh release      # AGC 发布签名 HAP + APP
```

| 模式 | 产物路径 |
| --- | --- |
| debug | `entry/build/default/outputs/default/entry-default-signed.hap` |
| release | `entry/build/release/outputs/default/entry-default-signed.hap`、`build/outputs/release/vsdiff-release-signed.app` |

- `/release` 目录为历史发布产物归档，已在 `.gitignore` 中忽略。
- 日常开发也可直接用 `devecocli build`（等价于脚本的 debug 模式）。

## 签名

- 签名配置在 `build-profile.json5`：
  - `default`：本机调试证书（自动生成），仅供本地安装测试；
  - `release`：AGC 发布证书与 Profile，用于 AppGallery 上传。
- 签名材料位于 `~/.ohos/config/`，**证书、p12、p7b 与密码一律不得提交进仓库**。
- 发布 Profile 绑定 bundleName `com.example.VsDiff`，改包名必须先在 AGC 重新生成 Profile。

## 发布流程（AppGallery）

1. 确认 `AppScope/app.json5` 的 `versionCode`/`versionName` 已递增。
2. `./BuildHarmonyOS.sh release` 生成发布签名产物。
3. 校验产物存在（HAP + APP，路径见上表）。
4. 登录 AppGallery Connect，按 bundleName `com.example.VsDiff` 上传 APP 包。
5. 在本文件“版本历史”补充该版本的变更说明，并提交归档。

## 版本历史

### 1.0.0（待发布）

首个版本：HarmonyOS 上的文件 / 目录 / 空白文件差异比较工具，视觉与交互参考 VS Code。

**功能**

- 文件比较、目录比较、新建空白文件对比；最近比较历史（文件 / 目录 / 文本）。
- 并排视图两侧可直接编辑，支持行内词级高亮、差异块合并箭头、整文件同步。
- 统一视图、仅差异过滤、上一处 / 下一处跳转、自动换行、字号调节。
- 二进制文件识别与字节级对比；预留空位斜线底纹（VS Code 风格）。

**迭代改进（按提交归档）**

- `build`：添加 `BuildHarmonyOS.sh` 构建脚本；构建模板增加 release 签名配置；忽略 `/release` 产物目录。
- `fix`：bundleName 对齐 AGC 发布 Profile。
- `fix`：对比编辑器垂直滚动同步重写——跳转按补齐行位置同时滚两侧，回声识别改用近期目标记录，消除快速拖动时的相互回拉。
- `feat`：对比标签默认全屏打开，全屏只留文件与功能标签，隐藏统计等其他信息。
- `fix`：同一对文件重复打开时复用已有标签，不再重复新增。
- `perf`：差异计算（Myers）改为整数 id 驻留比较；编辑器填充合并连续同样式行，大幅减少 span 数。
- `ui`：工具栏上移至顶栏，与“退出全屏”同行对齐。
- `chore`：应用定名 **TwinDiff**（曾用名 VsDiff、Diffly；显示名，bundleName 不变）。
- `chore`：发布归档按新名整理——归档目录更名 `TwinDiff-v1.0.0`，重新生成发布签名 HAP / APP 与源码包，重算 SHA256 校验和。
- `feat`：文件比较、目录比较改为可多开的工作标签，取消“历史”固定功能标签（首页即历史记录），通过“＋ 新建”菜单按需打开；页头与标签栏合并为一条应用栏，标签与“＋ 新建”按钮同行对齐。
- `fix`：从历史打开目录比较时直接开始扫描并进入结果页——标签创建时主动应用重放参数（`@Prop` 初始赋值不触发 `@Watch`，此前停留在目录选择页）。
