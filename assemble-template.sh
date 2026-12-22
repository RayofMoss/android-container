#!/bin/bash
# assemble-template.sh — 安卓容器插件 1.0.1
# 步骤：装 SDK（缺失时）→ swift build ContainerTemplate → 组装 Template.app。
# Template.app 放在工程根目录；打包时 package.sh 再把它放进 framework 内。
# java-runtime 是二进制运行环境资产（SPEC §1）：先按 SHA256SUMS.txt 全量校验，
# 校验不通过不准组装；libANGLE/shizuku/cacert 的 sha256 记进 ASSETS-SHA256.txt。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
SWIFT_BIN="${SWIFT_BIN:-$(dirname "$(command -v swiftc)")}"
XTOOL="${XTOOL:-xtool}"
SDK_SRC="${SDK_SRC:-./darwin.xtoolsdk}"
PRODUCT="ContainerTemplate"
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
# w71：纯净版与插件同口径隔离（ObjC 类改名 + 独立 scratch；
# 模板在客进程独立运行，改名主要为与插件二进制一致性）。
if [ "$VARIANT" = "clean" ]; then
    export ANDROID_CLEAN=1
    SCRATCH=".build-clean"
    DEFS=(-Xcc -DHuskWeb=AndroidContainerCleanHuskWeb
          -Xcc -DHuskCookieWatch=AndroidContainerCleanHuskCookieWatch
          -Xcc -DTLHttpNoRedirect=AndroidContainerCleanTLHttpNoRedirect)
else
    export ANDROID_CLEAN=0
    SCRATCH=".build"
    DEFS=(-Xswiftc -DANDROID_GEEK -Xcc -DANDROID_GEEK)
fi
echo "== variant: $VARIANT =="
swift build --swift-sdk darwin --triple arm64-apple-ios \
    --build-system native -c release --product "$PRODUCT" \
    --scratch-path "$SCRATCH" \
    "${DEFS[@]}"

BUILT=""
for cand in \
    "$SCRATCH/arm64-apple-ios/release/$PRODUCT" \
    "$SCRATCH/release/$PRODUCT" \
    "$SCRATCH/arm64-apple-ios-appleios/release/$PRODUCT" ; do
    if [ -f "$cand" ]; then BUILT="$cand"; break; fi
done
if [ -z "$BUILT" ]; then
    echo "找不到编出的 $PRODUCT（$SCRATCH 下搜索）："
    find "$SCRATCH" -maxdepth 4 -name "$PRODUCT" -type f 2>/dev/null || true
    exit 1
fi
echo "编出：$BUILT"

# ---- java-runtime 全量校验（SHA256SUMS.txt，容忍其 3 空格分隔符） ----
echo "== 校验 java-runtime（SHA256SUMS.txt） =="
python3 - "$ROOT/Template/java-runtime" <<'PY'
import hashlib, os, sys
rt = sys.argv[1]
ok = fail = 0
for line in open(os.path.join(rt, "SHA256SUMS.txt")):
    line = line.rstrip("\n")
    if not line.strip():
        continue
    h, p = line.split(None, 1)
    p = p.strip()
    if p.startswith("./"):
        p = p[2:]
    full = os.path.join(rt, p)
    if not os.path.isfile(full):
        print(f"缺文件：{p}")
        fail += 1
        continue
    d = hashlib.sha256(open(full, "rb").read()).hexdigest()
    if d == h:
        ok += 1
    else:
        print(f"不匹配：{p}")
        fail += 1
listed = set()
for line in open(os.path.join(rt, "SHA256SUMS.txt")):
    p = line.split(None, 1)[1].strip()
    if p.startswith("./"):
        p = p[2:]
    listed.add(p)
extra = []
for dp, _dn, fn in os.walk(rt):
    for f in fn:
        rel = os.path.relpath(os.path.join(dp, f), rt)
        if rel != "SHA256SUMS.txt" and rel not in listed:
            extra.append(rel)
print(f"java-runtime：OK={ok} FAIL={fail} 未列入清单={extra}")
if fail or extra:
    sys.exit(1)
PY

# ---- 组装 Template.app ----
APP="$ROOT/Template.app"
rm -rf "$APP"
mkdir -p "$APP"
cp "$BUILT" "$APP/$PRODUCT"
# 瘦身：去符号表（不动代码段），与插件二进制同口径。
LLVM_OBJCOPY="$SWIFT_BIN/llvm-objcopy"
if [ -x "$LLVM_OBJCOPY" ]; then
    "$LLVM_OBJCOPY" --discard-all "$APP/$PRODUCT"
fi
chmod +x "$APP/$PRODUCT"

if [ "$VARIANT" = "clean" ]; then
    TEMPLATE_STAMP="android-container-1.0.1-52259de0-clean"
else
    TEMPLATE_STAMP="android-container-1.0.1-52259de0"
fi
# 占位 Info.plist：安装时 ApkInstaller 按 APK 重写包名、名、版本。
cat > "$APP/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key>
	<string>zh-Hans</string>
	<key>CFBundleDisplayName</key>
	<string>模板</string>
	<key>CFBundleExecutable</key>
	<string>$PRODUCT</string>
	<key>CFBundleIdentifier</key>
	<string>com.husk.guest.placeholder</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleName</key>
	<string>模板</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>CFBundleShortVersionString</key>
	<string>$VERSION</string>
	<key>CFBundleVersion</key>
	<string>$VERSION</string>
	<key>HuskBuildCommit</key>
	<string>$TEMPLATE_STAMP</string>
	<key>HuskBuildDate</key>
	<string>2026-12-21</string>
	<key>NSCameraUsageDescription</key>
	<string>应用需要使用摄像头</string>
	<key>NSMicrophoneUsageDescription</key>
	<string>应用需要使用麦克风</string>
	<key>NSLocationWhenInUseUsageDescription</key>
	<string>应用需要使用位置</string>
	<key>NSLocationAlwaysAndWhenInUseUsageDescription</key>
	<string>应用需要使用位置</string>
	<key>NSPhotoLibraryUsageDescription</key>
	<string>应用需要访问相册</string>
	<key>NSPhotoLibraryAddUsageDescription</key>
	<string>应用需要保存到相册</string>
	<key>NSContactsUsageDescription</key>
	<string>应用需要访问通讯录</string>
	<key>NSCalendarsFullAccessUsageDescription</key>
	<string>应用需要访问日历</string>
	<key>NSCalendarsWriteOnlyAccessUsageDescription</key>
	<string>应用需要写入日历</string>
	<key>NSRemindersFullAccessUsageDescription</key>
	<string>应用需要访问提醒事项</string>
	<key>NSMotionUsageDescription</key>
	<string>应用需要使用运动传感器</string>
	<key>NSBluetoothAlwaysUsageDescription</key>
	<string>应用需要使用蓝牙</string>
	<key>NSLocalNetworkUsageDescription</key>
	<string>应用需要访问本地网络</string>
	<key>NSSpeechRecognitionUsageDescription</key>
	<string>应用需要使用语音识别</string>
	<key>NSFaceIDUsageDescription</key>
	<string>应用需要使用面容 ID</string>
	<key>NSAppleMusicUsageDescription</key>
	<string>应用需要访问媒体库</string>
	<key>NSUserTrackingUsageDescription</key>
	<string>应用需要跟踪活动</string>
	<key>MinimumOSVersion</key>
	<string>16.0</string>
	<key>UIDeviceFamily</key>
	<array>
		<integer>1</integer>
		<integer>2</integer>
	</array>
	<key>UIRequiredDeviceCapabilities</key>
	<array>
		<string>arm64</string>
	</array>
	<key>UIRequiresFullScreen</key>
	<true/>
	<key>CADisableMinimumFrameDurationOnPhone</key>
	<true/>
	<key>UISupportedInterfaceOrientations</key>
	<array>
		<string>UIInterfaceOrientationPortrait</string>
		<string>UIInterfaceOrientationLandscapeLeft</string>
		<string>UIInterfaceOrientationLandscapeRight</string>
	</array>
	<key>UISupportedInterfaceOrientations~ipad</key>
	<array>
		<string>UIInterfaceOrientationPortrait</string>
		<string>UIInterfaceOrientationLandscapeLeft</string>
		<string>UIInterfaceOrientationLandscapeRight</string>
	</array>
</dict>
</plist>
EOF

# 运行环境资产 + ANGLE + shizuku + 证书（只拷，不改）。
cp -R "$ROOT/Template/java-runtime" "$APP/java-runtime"
cp "$ROOT/Template/libANGLE-shared.dylib" "$APP/libANGLE-shared.dylib"
cp "$ROOT/Template/shizuku-compat.dex" "$APP/shizuku-compat.dex"
cp "$ROOT/Template/cacert.pem" "$APP/cacert.pem"
cp -R "$ROOT/Template/cacerts" "$APP/cacerts"
cp "$ROOT/Template/SKIA-LICENSE.txt" "$APP/SKIA-LICENSE.txt" # W26 Skia BSD-3

# 资产哈希清单（verify 脚本核对用）。
{
    echo "# Template.app 资产 SHA-256（assemble-template.sh 生成）"
    sha256sum "$APP/libANGLE-shared.dylib" | sed 's| .*|  libANGLE-shared.dylib|'
    sha256sum "$APP/shizuku-compat.dex" | sed 's| .*|  shizuku-compat.dex|'
    sha256sum "$APP/cacert.pem" | sed 's| .*|  cacert.pem|'
    echo "# java-runtime：见 java-runtime/SHA256SUMS.txt（52 个文件，已全量校验）"
} > "$APP/ASSETS-SHA256.txt"

BIN_SIZE=$(stat -c%s "$APP/$PRODUCT")
BIN_SHA=$(sha256sum "$APP/$PRODUCT" | cut -d' ' -f1)
BIN_MTIME=$(stat -c '%y' "$APP/$PRODUCT")
cat > "$ROOT/template-build-info.json" <<EOF
{
  "product": "$PRODUCT",
  "version": "$VERSION-0a894934",
  "binary_size": $BIN_SIZE,
  "binary_sha256": "$BIN_SHA",
  "binary_mtime": "$BIN_MTIME",
  "built_from": "$BUILT"
}
EOF

echo "== Template.app 已组装：$APP =="
echo "可执行文件：$BIN_SIZE 字节，sha256 $BIN_SHA"
du -sh "$APP"
