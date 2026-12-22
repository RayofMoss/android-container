#!/bin/bash
# assemble-framework.sh — 安卓容器插件 1.0.1
# 步骤：装 SDK（缺失时）→ swift build → 组装 AndroidContainerPlugin.framework。
# 只产 framework，不打包 zip（打包见 package.sh）。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
SWIFT_BIN="${SWIFT_BIN:-$(dirname "$(command -v swiftc)")}"
XTOOL="${XTOOL:-xtool}"
SDK_SRC="${SDK_SRC:-./darwin.xtoolsdk}"
PRODUCT="AndroidContainerPlugin"
VERSION="1.0.1"

export PATH="$SWIFT_BIN:$PATH"

# VM 重启会清掉已装 SDK（源还在）；缺失就重装。
if [ ! -d /root/.swiftpm/swift-sdks ]; then
    echo "Darwin SDK 未安装，重装：$SDK_SRC"
    "$XTOOL" sdk install "$SDK_SRC"
fi

cd "$ROOT"

echo "== swift build ($PRODUCT) =="
VARIANT="${VARIANT:-geek}"
# w71 双包同装隔离：纯净版 framework/二进制/bundle id/入口类/module
# 全部独立命名，极客版保持原名（已装数据延续）。两版同进程共存时
# ObjC 类名、Swift 类型元数据、dyld 镜像 install_name 互不串台。
if [ "$VARIANT" = "clean" ]; then
    FW="AndroidContainerCleanPlugin"
    ENTRY_CLASS="AndroidContainerCleanPluginEntry"
    BUNDLE_ID="cn.oily.gnoix.plugin.AndroidContainerCleanPlugin"
    PLUGIN_ID="androidcontainer.clean"
    PLUGIN_NAME="安卓容器·纯净版"
    export ANDROID_CLEAN=1
    SCRATCH=".build-clean"
    # HuskEngine 内 3 个 ObjC 类预处理器改名（无字符串引用，安全）。
    DEFS=(-Xcc -DHuskWeb=AndroidContainerCleanHuskWeb
          -Xcc -DHuskCookieWatch=AndroidContainerCleanHuskCookieWatch
          -Xcc -DTLHttpNoRedirect=AndroidContainerCleanTLHttpNoRedirect)
else
    FW="AndroidContainerPlugin"
    ENTRY_CLASS="AndroidContainerPluginEntry"
    BUNDLE_ID="cn.oily.gnoix.plugin.AndroidContainerPlugin"
    PLUGIN_ID="androidcontainer"
    PLUGIN_NAME="安卓容器"
    export ANDROID_CLEAN=0
    SCRATCH=".build"
    DEFS=(-Xswiftc -DANDROID_GEEK -Xcc -DANDROID_GEEK)
fi
echo "== variant: $VARIANT framework: $FW entry: $ENTRY_CLASS =="
swift build --swift-sdk darwin --triple arm64-apple-ios \
    --build-system native -c release --product "$PRODUCT" \
    --scratch-path "$SCRATCH" \
    "${DEFS[@]}"

# 定位编出的 dylib（SwiftPM 动态库产品产出 .dylib，不产 .framework；
# framework 目录由本脚本组装）。按 triple 分目录，也兼容 .build/release。
BUILT=""
for cand in \
    "$SCRATCH/arm64-apple-ios/release/lib$PRODUCT.dylib" \
    "$SCRATCH/release/lib$PRODUCT.dylib" \
    "$SCRATCH/arm64-apple-ios-appleios/release/lib$PRODUCT.dylib" ; do
    if [ -f "$cand" ]; then BUILT="$cand"; break; fi
done
if [ -z "$BUILT" ]; then
    echo "找不到编出的 lib$PRODUCT.dylib（$SCRATCH 下搜索）："
    find "$SCRATCH" -maxdepth 4 -name "lib$PRODUCT.dylib" -type f 2>/dev/null || true
    exit 1
fi
echo "编出：$BUILT"

# 组装：全新 framework 目录，只留二进制 + 自写 Info.plist。
# GnoixPluginKit 绝不打进包（宿主自带，真机用宿主那份）。
rm -rf "$ROOT/$FW.framework"
mkdir -p "$ROOT/$FW.framework"
cp "$BUILT" "$ROOT/$FW.framework/$FW"
# 商店中文简介表随 framework 打包（273 条，ZhDescriptions 按 Bundle 读）。
cp "$ROOT/zh-translations/store-descriptions-zh.json" "$ROOT/$FW.framework/store-descriptions-zh.json"

cat > "$ROOT/$FW.framework/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key>
	<string>en</string>
	<key>CFBundleExecutable</key>
	<string>$FW</string>
	<key>CFBundleIdentifier</key>
	<string>$BUNDLE_ID</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleName</key>
	<string>$FW</string>
	<key>CFBundlePackageType</key>
	<string>FMWK</string>
	<key>CFBundleShortVersionString</key>
	<string>$VERSION</string>
	<key>CFBundleVersion</key>
	<string>$VERSION</string>
	<key>CFBundleSupportedPlatforms</key>
	<array>
		<string>iPhoneOS</string>
	</array>
	<key>MinimumOSVersion</key>
	<string>16.0</string>
	<key>UIDeviceFamily</key>
	<array>
		<integer>1</integer>
		<integer>2</integer>
	</array>
	<key>GnoixPluginID</key>
	<string>$PLUGIN_ID</string>
	<key>GnoixPluginName</key>
	<string>$PLUGIN_NAME</string>
	<key>GnoixPluginEntryClass</key>
	<string>$ENTRY_CLASS</string>
	<key>GnoixPluginAPIVersion</key>
	<integer>1</integer>
	<key>GnoixPluginAuthor</key>
	<string>Muse</string>
	<key>GnoixPluginDescription</key>
	<string>$PLUGIN_NAME $VERSION</string>
	<key>GnoixPluginUpdateURL</key>
	<string>https://api.github.com/repos/RayofMoss/android-container/releases/latest</string>
</dict>
</plist>
EOF

# 去本地符号（只去符号表，不动代码段），与 3.1.9 起的做法一致。
LLVM_OBJCOPY="$SWIFT_BIN/llvm-objcopy"
if [ -x "$LLVM_OBJCOPY" ]; then
    "$LLVM_OBJCOPY" --discard-all "$ROOT/$FW.framework/$FW"
fi

BIN="$ROOT/$FW.framework/$FW"
SIZE=$(stat -c%s "$BIN")
SHA=$(sha256sum "$BIN" | cut -d' ' -f1)
MTIME=$(stat -c '%y' "$BIN")
cat > "$ROOT/build-info.json" <<EOF
{
  "product": "$PRODUCT",
  "variant": "$VARIANT",
  "framework": "$FW",
  "entry_class": "$ENTRY_CLASS",
  "version": "$VERSION",
  "binary_size": $SIZE,
  "binary_sha256": "$SHA",
  "binary_mtime": "$MTIME",
  "built_from": "$BUILT"
}
EOF

echo "== framework 已组装：$ROOT/$FW.framework =="
echo "二进制：$SIZE 字节，sha256 $SHA"
echo "时间戳：$MTIME"
