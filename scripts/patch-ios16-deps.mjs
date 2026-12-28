// iOS 16 适配：pnpm 安装后修改 node_modules 的 podspec / Expo Swift 源码（见 docs/IOS16.md）。
import * as NodeFS from "node:fs";
import * as NodePath from "node:path";
import * as NodeURL from "node:url";

const root = NodePath.resolve(NodePath.dirname(NodeURL.fileURLToPath(import.meta.url)), "..");
const pnpmDir = NodePath.join(root, "node_modules", ".pnpm");
const IOS_DEPLOYMENT_TARGET = "16.2";
const IOS_TARGET_PATTERNS = [
  // s.platforms = { :ios => '16.4' }
  /(:ios\s*=>\s*['"])(\d+(?:\.\d+)?)(['"])/g,
  // s.platform = :ios, '18.0'
  /(platform\s*=\s*:ios\s*,\s*['"])(\d+(?:\.\d+)?)(['"])/g,
  // s.ios.deployment_target = '16.4'
  /(ios\.deployment_target\s*=\s*['"])(\d+(?:\.\d+)?)(['"])/g,
];

function listPackageDirs() {
  if (!NodeFS.existsSync(pnpmDir)) {
    throw new Error("[ios16] node_modules/.pnpm not found; run pnpm install first");
  }
  const dirs = [];
  for (const entry of NodeFS.readdirSync(pnpmDir, { withFileTypes: true })) {
    if (!entry.isDirectory()) continue;
    const modulesDir = NodePath.join(pnpmDir, entry.name, "node_modules");
    if (!NodeFS.existsSync(modulesDir)) continue;
    for (const item of NodeFS.readdirSync(modulesDir, { withFileTypes: true })) {
      if (!item.isDirectory() || item.name.startsWith(".")) continue;
      if (item.name.startsWith("@")) {
        const scopeDir = NodePath.join(modulesDir, item.name);
        for (const child of NodeFS.readdirSync(scopeDir, { withFileTypes: true })) {
          if (!child.isDirectory()) continue;
          const dir = NodePath.join(scopeDir, child.name);
          if (NodeFS.existsSync(NodePath.join(dir, "package.json"))) {
            dirs.push({ name: `${item.name}/${child.name}`, dir });
          }
        }
      } else {
        const dir = NodePath.join(modulesDir, item.name);
        if (NodeFS.existsSync(NodePath.join(dir, "package.json"))) {
          dirs.push({ name: item.name, dir });
        }
      }
    }
  }
  return dirs;
}

function findFiles(dir, filename, depth = 0) {
  if (depth > 5) return [];
  const results = [];
  for (const entry of NodeFS.readdirSync(dir, { withFileTypes: true })) {
    if (
      entry.name === "node_modules" ||
      entry.name === "__tests__" ||
      entry.name === "tests" ||
      entry.name === ".git"
    ) {
      continue;
    }
    const full = NodePath.join(dir, entry.name);
    if (entry.isDirectory()) results.push(...findFiles(full, filename, depth + 1));
    else if (
      entry.isFile() &&
      (filename instanceof RegExp ? filename.test(entry.name) : entry.name === filename)
    ) {
      results.push(full);
    }
  }
  return results;
}

function isAboveTarget(version) {
  return Number.parseFloat(version) > Number.parseFloat(IOS_DEPLOYMENT_TARGET);
}

function lowerIosTargets(source) {
  let changed = false;
  let next = source;
  for (const pattern of IOS_TARGET_PATTERNS) {
    next = next.replace(pattern, (match, prefix, version, suffix) => {
      if (!isAboveTarget(version)) return match;
      changed = true;
      return `${prefix}${IOS_DEPLOYMENT_TARGET}${suffix}`;
    });
  }
  return { next, changed };
}

function patchPodspecs(packages) {
  let patched = 0;
  for (const pkg of packages) {
    for (const file of findFiles(pkg.dir, /\.podspec$/)) {
      const source = NodeFS.readFileSync(file, "utf8");
      const { next, changed } = lowerIosTargets(source);
      if (!changed) continue;
      const check = lowerIosTargets(next);
      if (check.changed) {
        throw new Error(`[ios16] failed to lower iOS deployment target in ${file}`);
      }
      NodeFS.writeFileSync(file, next);
      patched += 1;
    }
  }
  return patched;
}

function patchJsiPackageSwift(jsiDir) {
  const file = NodePath.join(jsiDir, "apple", "Package.swift");
  if (!NodeFS.existsSync(file)) throw new Error(`[ios16] ${file} not found`);
  let source = NodeFS.readFileSync(file, "utf8");
  // 统一到目标版本：原值高于目标要降下来，之前已降到更低版本（如 16.0）的也抬到目标，
  // 与 expo-widgets 等需要 16.2 的模块保持一致。
  source = source.replace(/\.iOS\("(\d+(?:\.\d+)?)"\)/g, (match, version) =>
    Number.parseFloat(version) === Number.parseFloat(IOS_DEPLOYMENT_TARGET)
      ? match
      : `.iOS("${IOS_DEPLOYMENT_TARGET}")`,
  );
  if (!source.includes(`.iOS("${IOS_DEPLOYMENT_TARGET}")`)) {
    throw new Error("[ios16] expo-modules-jsi Package.swift has no iOS platform declaration");
  }
  if (!source.includes("-disable-availability-checking")) {
    const anchor = '          "-Werror", "NoUsage",\n';
    if (!source.includes(anchor)) {
      throw new Error("[ios16] expo-modules-jsi Package.swift has no swiftSettings anchor");
    }
    const flags =
      "          // Xcode 27 会把从 jsi 导入的 C++ 引用类型当作 iOS 16.4+ API，并折叠 #available；\n" +
      "          // 以 iOS 16.2 编译，同时把 Task.immediate 的可用性判断留给运行时。\n" +
      '          "-Xfrontend",\n' +
      '          "-disable-availability-checking",\n';
    source = source.replace(anchor, `${anchor}${flags}`);
  }
  NodeFS.writeFileSync(file, source);
}

function patchJsiTaskImmediate(jsiDir) {
  const file = NodePath.join(
    jsiDir,
    "apple",
    "Sources",
    "ExpoModulesJSI",
    "Extensions",
    "Task+immediate.swift",
  );
  if (!NodeFS.existsSync(file)) throw new Error(`[ios16] ${file} not found`);
  let source = NodeFS.readFileSync(file, "utf8");
  if (!source.includes("\nimport Foundation\n")) {
    const header = "// swift-format-ignore-file: AlwaysUseLowerCamelCase\n\n";
    if (!source.startsWith(header)) {
      throw new Error("[ios16] Task+immediate.swift has an unexpected header");
    }
    source = `${header}import Foundation\n\n${source.slice(header.length)}`;
  }
  const originalCheck = "    if #available(macOS 26.0, iOS 26.0, watchOS 26.0, tvOS 26.0, *) {";
  const runtimeCheck =
    "    if ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 26,\n" +
    "      #available(macOS 26.0, iOS 26.0, watchOS 26.0, tvOS 26.0, *)\n" +
    "    {";
  if (source.includes(originalCheck)) {
    source = source.replace(
      originalCheck,
      "    // `#available` 在 `-disable-availability-checking` 下会被折叠为恒真，\n" +
        "    // 因此再用运行时系统版本判断，避免 iOS 16 调用不存在的 `Task.immediate`。\n" +
        runtimeCheck,
    );
  } else if (!source.includes("operatingSystemVersion.majorVersion >= 26")) {
    throw new Error("[ios16] Task+immediate.swift has no expected #available check");
  }
  NodeFS.writeFileSync(file, source);
}

function patchExpoUiIos16(uiDir) {
  const patches = [
    {
      file: NodePath.join(uiDir, "ios", "BottomSheetView.swift"),
      from:
        '    if let background = props.children?.slot("presentationBackground") {\n' +
        "      sheetContent.presentationBackground { background }\n",
      to:
        "    // iOS 16 适配：presentationBackground 需要 iOS 16.4+，旧系统忽略背景。\n" +
        '    if #available(iOS 16.4, tvOS 16.4, *), let background = props.children?.slot("presentationBackground") {\n' +
        "      sheetContent.presentationBackground { background }\n",
      marker: "#available(iOS 16.4, tvOS 16.4, *), let background = props.children?.slot",
    },
    {
      file: NodePath.join(uiDir, "ios", "Modifiers", "PresentationModifiers.swift"),
      from:
        "  func body(content: Content) -> some View {\n" +
        "    content.presentationCornerRadius(cornerRadius.map { CGFloat($0) })\n" +
        "  }",
      to:
        "  func body(content: Content) -> some View {\n" +
        "    // iOS 16 适配：presentationCornerRadius 需要 iOS 16.4+。\n" +
        "    if #available(iOS 16.4, tvOS 16.4, *) {\n" +
        "      content.presentationCornerRadius(cornerRadius.map { CGFloat($0) })\n" +
        "    } else {\n" +
        "      content\n" +
        "    }\n" +
        "  }",
      marker: "content.presentationCornerRadius(cornerRadius.map { CGFloat($0) })\n    } else {",
    },
    {
      file: NodePath.join(uiDir, "ios", "Modifiers", "PresentationModifiers.swift"),
      from:
        "  func body(content: Content) -> some View {\n" +
        "    if let shapeStyle = style?.toAnyShapeStyle() {\n" +
        "      content.presentationBackground(shapeStyle)\n" +
        "    } else {\n" +
        "      content\n" +
        "    }\n" +
        "  }",
      to:
        "  func body(content: Content) -> some View {\n" +
        "    if let shapeStyle = style?.toAnyShapeStyle() {\n" +
        "      // iOS 16 适配：presentationBackground 需要 iOS 16.4+。\n" +
        "      if #available(iOS 16.4, tvOS 16.4, *) {\n" +
        "        content.presentationBackground(shapeStyle)\n" +
        "      } else {\n" +
        "        content\n" +
        "      }\n" +
        "    } else {\n" +
        "      content\n" +
        "    }\n" +
        "  }",
      marker: "content.presentationBackground(shapeStyle)\n      } else {",
    },
  ];
  for (const patch of patches) {
    let source = NodeFS.readFileSync(patch.file, "utf8");
    if (source.includes(patch.marker)) continue;
    if (!source.includes(patch.from)) {
      throw new Error(`[ios16] unexpected @expo/ui source in ${patch.file}`);
    }
    source = source.replace(patch.from, patch.to);
    NodeFS.writeFileSync(patch.file, source);
  }
}

const packages = listPackageDirs();
if (packages.length === 0) {
  throw new Error("[ios16] no packages found in node_modules/.pnpm");
}
const patchedPodspecs = patchPodspecs(packages);
const jsi = packages.find((pkg) => pkg.name === "expo-modules-jsi");
if (!jsi) throw new Error("[ios16] expo-modules-jsi not found in node_modules/.pnpm");
patchJsiPackageSwift(jsi.dir);
patchJsiTaskImmediate(jsi.dir);
const expoUiDirs = packages.filter((pkg) => pkg.name === "@expo/ui");
if (expoUiDirs.length === 0) throw new Error("[ios16] @expo/ui not found in node_modules/.pnpm");
for (const ui of expoUiDirs) patchExpoUiIos16(ui.dir);
console.log(`[ios16] Expo iOS 16 patches applied (${patchedPodspecs} podspec file(s) changed)`);
