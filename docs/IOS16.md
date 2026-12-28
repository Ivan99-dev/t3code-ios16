# iOS 16 适配（T3 Code 移动端）

本仓库基于上游 [pingdotgg/t3code](https://github.com/pingdotgg/t3code)（分支 `main`，提交 `c7403f2`，版本 2.6.3）的 `apps/mobile` 增加 iOS 16 兼容修改，保留上游提交历史与 MIT 许可（见 `LICENSE`）。适配目标为 iOS 16.2 及以上，目标设备为 iPhone 14 Pro（`iPhone15,2`，iOS 16.2 / 20C65）。

修改只调整部署目标、可用性判断和依赖补丁，仍然使用官方 Expo prebuild 生成的原生工程（主程序 + `ExpoWidgetsTarget` + `expo-sharing-extension` 两个扩展），没有改成网页套壳，连接、配对、会话等主流程保持上游实现。

## 问题与根因

上游移动端使用 Expo SDK 58 / React Native 0.88，最低支持 iOS 18（`expo-build-properties` 的 `ios.deploymentTarget = "18.0"`）。降到 iOS 16 需要处理以下问题：

1. **deployment target 与预编译模块**：`expo-build-properties` 拒绝低于 16.4 的部署目标（`ios.deploymentTarget needs to be at least version 16.4`）；Expo 模块默认使用按 16.4 构建的预编译 XCFramework，无法在 iOS 16 加载；CocoaPods 会因 podspec 的 `:ios => '16.4'` 拒绝解析。需要把部署目标写到 Expo 配置顶层 `ios.deploymentTarget`，关闭预编译模块（`usePrecompiledModules: false`），并在 `postinstall` 中把 node_modules 里高于目标版本的 podspec 降到目标版本。
2. **SceneDelegate 类名不一致**：模板 `SceneDelegate.swift` 带 `@objc(SceneDelegate)`，会覆盖 Swift 模块前缀；而 `Info.plist` 的 `UISceneDelegateClassName` 是 `$(PRODUCT_MODULE_NAME).SceneDelegate`，iOS 16 找不到场景代理。
3. **`Task.immediate` 运行时崩溃**：`expo-modules-jsi` 的 `immediate_polyfill` 依赖 `#available(iOS 26.0, *)` 选择 `Task.immediate`。该包在 Xcode 27 下因 C++ `jsi` 引用类型需要 `-Xfrontend -disable-availability-checking`，而该参数会把 `#available` 折叠为恒真；iOS 16 上会调用 iOS 26 才有的符号导致崩溃。需要再加运行时主版本号判断。
4. **Clerk 原生组件要求 iOS 17**：`@clerk/expo-native-components` 的 podspec 为 `:ios => '17.0'`，并依赖 `clerk-ios 1.8.1`（`Package.swift` 为 `.iOS(.v17)`），无法在 iOS 16 编译。未配置 `EXPO_PUBLIC_CLERK_PUBLISHABLE_KEY` 时，`hasCloudPublicConfig()` 为 false，`CloudAuthProvider` 直接渲染 children，所有 `useAuth` 调用点都有该守卫；因此在 `expo.autolinking.ios.exclude` 中排除该原生模块，保留其余 Clerk 配置插件（其部署目标会被适配插件覆盖回 16.2）。
5. **自研模块使用 iOS 16.4+/17 API**：
   - `T3TunnelWebView.swift`：`WKWebView.isInspectable` 需要 iOS 16.4；`WKWebsiteDataStore.proxyConfigurations` / `ProxyConfiguration` 需要 iOS 17。
   - `T3LayoutMetricsView.swift`：`registerForTraitChanges` / `UITraitHorizontalSizeClass` 需要 iOS 17。
   - `T3ScrollEdgeBleedView.swift`：`UITraitChangeRegistration` / `unregisterForTraitChanges` 需要 iOS 17（属性类型改为 `AnyObject?`，注销代码放进 `#available(iOS 27.1, *)`）。
6. **`@expo/ui` 的 iOS 16.4 API**：`presentationBackground`、`presentationCornerRadius` 在 `@expo/ui` 中未做可用性判断，按 16.2 编译报错，用 `#available(iOS 16.4, tvOS 16.4, *)` 包住，旧系统走原来的 `content`。
7. **`expo-widgets` 的 Live Activity 需要 iOS 16.2**：`expo-widgets` 的 Swift 代码直接使用 `Activity`（16.1）、`ActivityContent` / `update` / `end`（16.2）等 ActivityKit API，没有可用性判断。它随主程序和 `ExpoWidgetsTarget` 扩展一起编译，因此整个 App 的最低系统定为 **16.2**（本机目标设备正是 iOS 16.2），不再兼容 16.0/16.1。

## 修改内容

| 位置                                                                       | 作用                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              |
| -------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `apps/mobile/app.config.ts`                                                | `ios.deploymentTarget = "16.2"`，由内置 prebuild 插件写入主工程与 `Podfile.properties.json`；把 `./plugins/withIos16Compat.cjs` 放在 `plugins` 数组最前（mod 逆序执行，最先列出最后运行，能覆盖其他插件写入的部署目标）；`expo-build-properties` 的 `ios` 移除 `deploymentTarget: "18.0"`，改为 `usePrecompiledModules: false`，让 Expo 模块按 16.2 从源码编译。                                                                                                                                                                                                                                  |
| `apps/mobile/plugins/withIos16Compat.cjs`                                  | 本地 config plugin：移除 `SceneDelegate.swift` 的 `@objc(SceneDelegate)`；在 `Podfile` 的 `post_install` 中把所有 pod target 的 `IPHONEOS_DEPLOYMENT_TARGET` 设为 16.2 并修正 `platform :ios` 兜底值；把主工程、widget、分享扩展的 `IPHONEOS_DEPLOYMENT_TARGET` 与 `Podfile.properties.json` 的 `ios.deploymentTarget` 统一为 16.2。                                                                                                                                                                                                                                                              |
| `scripts/patch-ios16-deps.mjs`                                             | 根 `postinstall` 脚本，幂等修改 `node_modules`（由 pnpm 安装、不进版本库）：扫描 `.pnpm` 下所有 podspec，把高于 16.2 的 iOS 部署目标降到 16.2；把 `expo-modules-jsi` 的 `Package.swift` 统一到 `.iOS("16.2")` 并加入 `-Xfrontend -disable-availability-checking`；给 `Task+immediate.swift` 增加 `import Foundation` 与运行时 `ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 26` 判断，仅在 iOS 26+ 调用 `Task.immediate`；给 `@expo/ui` 的 `BottomSheetView.swift`、`Modifiers/PresentationModifiers.swift` 中 3 处 iOS 16.4 API 加 `#available(iOS 16.4, tvOS 16.4, *)` 守卫。 |
| `package.json`                                                             | 根 `scripts.postinstall` 追加 `node scripts/patch-ios16-deps.mjs`，保证干净检出安装依赖后自动应用以上依赖补丁。                                                                                                                                                                                                                                                                                                                                                                                                                                                                                   |
| `apps/mobile/package.json`                                                 | `expo.autolinking.ios.exclude` 追加 `@clerk/expo-native-components`。                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                             |
| `apps/mobile/modules/*/**.podspec`（7 个）                                 | `t3-composer-editor`、`t3-native-controls`、`t3-preview-tunnel`、`t3-review-diff`、`t3-terminal`、`t3-voice-transcription`、`t3-web-socket` 的 iOS 部署目标从 16.4/16.1/18.0 改为 16.2。                                                                                                                                                                                                                                                                                                                                                                                                          |
| `apps/mobile/modules/t3-native-controls/ios/T3LayoutMetricsView.swift`     | `registerForTraitChanges` 放进 `if #available(iOS 17.0, *)`，新增 `traitCollectionDidChange` 在 iOS 16 上发布尺寸类别变化。                                                                                                                                                                                                                                                                                                                                                                                                                                                                       |
| `apps/mobile/modules/t3-native-controls/ios/T3ScrollEdgeBleedView.swift`   | `windowTraitRegistration` 改存 `AnyObject?`，注销逻辑放进 `#available(iOS 27.1, *)`。                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                             |
| `apps/mobile/modules/t3-preview-tunnel/ios/T3TunnelWebView.swift`          | `isInspectable` 加 `#available(iOS 16.4, *)`；`proxyConfigurations` 加 `#available(iOS 17.0, *)`，iOS 16 上保持无代理数据存储（页面加载失败交给 `onLoadError`）。                                                                                                                                                                                                                                                                                                                                                                                                                                 |
| `.github/workflows/sync-upstream.yml` + `.github/scripts/sync-upstream.sh` | 每 5 分钟（`cron: "*/5 * * * *"`，GitHub 可能延迟）及 `workflow_dispatch` 把 `pingdotgg/t3code` 的 `main` 增量合并进 `ios16`；冲突时不改分支并开/评论 issue；合并成功或无新提交时关闭 issue。不推送上游，不触发上游发布流程，也不自动发包。                                                                                                                                                                                                                                                                                                                                                       |

`apps/mobile/ios/`、`node_modules/`、`Pods/` 都是生成或缓存目录，不提交进仓库；上述修改会在 `pnpm install` 与 `expo prebuild` 时自动重建。

## 从干净检出构建

要求：macOS、Xcode（验证版本 27.2 / iOS SDK 27.2）、CocoaPods、Node.js（本机 v26.8.1；仓库 engines 写 26.15.x，版本不一致时 pnpm 只告警）。

```bash
# 1. 安装依赖（postinstall 自动应用 node_modules 补丁）
npx --yes pnpm@12.26.0 install

# 2. 生成 iOS 工程并安装 Pods
cd apps/mobile
npx expo prebuild --platform ios --clean
cd ../..

# 3. Release 归档（未签名，用于 TrollStore 安装）
xcodebuild \
  -workspace apps/mobile/ios/T3Code.xcworkspace \
  -scheme T3Code \
  -configuration Release \
  -destination 'generic/platform=iOS' \
  -archivePath build/T3Code.xcarchive \
  -derivedDataPath build/DerivedData \
  CODE_SIGNING_ALLOWED=NO \
  archive

# 4. 打包未签名 IPA
mkdir -p build/Payload
cp -R build/T3Code.xcarchive/Products/Applications/T3Code.app build/Payload/
(cd build && zip -qry ../T3Code-2.6.3-iOS16.2-TrollStore.ipa Payload)
shasum -a 256 T3Code-2.6.3-iOS16.2-TrollStore.ipa
```

- 使用 Apple 开发者证书正常签名时，去掉 `CODE_SIGNING_ALLOWED=NO`，配置自己的 Team / Provisioning Profile（`app.config.ts` 里的 `appleTeamId`、`bundleIdentifier` 以及 widget / 分享扩展的 App Group 标识需按上游环境变量或自己的账号调整）后执行同样的 `archive`，再导出签名 IPA 即可；本仓库未改动签名配置。
- 内网或离线环境可用 `ENTERPRISE_REPOSITORY=http://127.0.0.1:<port>` 指向本地 Maven 镜像目录（需包含 React Native 0.88.1 与 Hermes 对应版本的 debug/release 预编译包），再执行 `expo prebuild`。

## 验证要点

以下为本机实际验证结果（iPhone 14 Pro 模拟器/真机均未运行，见“真实环境边界”）：

- `expo prebuild --platform ios --clean` 与 CocoaPods 安装退出码 0；`ios/Podfile.properties.json` 含 `"ios.deploymentTarget": "16.2"` 与 `"EXPO_USE_PRECOMPILED_MODULES": "false"`；主工程、widget、分享扩展共 8 处 `IPHONEOS_DEPLOYMENT_TARGET = 16.2`，`Pods.xcodeproj` 396 处 pod target 均为 16.2；`Podfile.lock` 不含 `ClerkExpo`；`SceneDelegate.swift` 不含 `@objc(SceneDelegate)`。
- `xcodebuild archive` 输出 `** ARCHIVE SUCCEEDED **`，退出码 0。
- 归档产物 `T3Code.app/Info.plist`：`CFBundleIdentifier = com.t3tools.t3code`，`CFBundleShortVersionString = 2.6.3`，`MinimumOSVersion = 16.2`；`ExpoWidgetsTarget.appex`、`expo-sharing-extension.appex` 的 `MinimumOSVersion` 均为 16.2。
- 产物内共 7 个 Mach-O：主程序 `T3Code`、`ExpoWidgetsTarget.appex/ExpoWidgetsTarget`、`expo-sharing-extension.appex/expo-sharing-extension`、`ExpoModulesJSI.framework/ExpoModulesJSI` 的 `minos` 为 16.2；`React.framework` 15.0、`hermesvm.framework` 15.1、`ReactNativeDependencies.framework` 12.0，均不高于 16.2；主程序与两个扩展均为 arm64，未签名（`codesign -dv` 报 `code object is not signed at all`，无 `_CodeSignature` 目录）。
- `ExpoModulesJSI.framework/ExpoModulesJSI` 的 `immediate_polyfill` 反汇编中，在 `operatingSystemVersion` 之后有 `cmp x27, #0x1a`（26）与 `b.lt` 分支：系统主版本 < 26 走普通 `Task` 初始化器，≥ 26 才走 `Task.immediate`。

## 真实环境边界

- **未在真机验证**：以上是构建与静态检查结果；实际启动、连接服务器、扫码配对、会话、通知、widget 等交互需要在 iOS 16.2 设备上用 TrollStore 安装 IPA 后确认。
- **T3 Connect / Clerk 云登录（Settings 里的云相关页面、Connect 启动页）**：本构建未配置 `EXPO_PUBLIC_CLERK_PUBLISHABLE_KEY` 且排除了要求 iOS 17 的 Clerk 原生组件，因此不提供云账号登录；本地/局域网/Tailscale 直连服务器与扫码配对不受影响。自行配置 Clerk key 的构建在 iOS 16 上无法使用这些云端页面。
- **预览隧道（preview tunnel）**：依赖 `WKWebsiteDataStore.proxyConfigurations`（iOS 17+），iOS 16 上 WebView 不启用代理，隧道预览不可用并走加载失败回调；其余会话与终端功能不经此路径。
- **Live Activity / 灵动岛**：随 `ExpoWidgetsTarget` 编译，需要 iOS 16.2+（本构建的最低版本即来源于此）。
- **OTA 更新**：`updates.enabled` 保持上游默认配置（`T3CODE_MOBILE_UPDATES_ENABLED=0` 可关闭），未做改动。
