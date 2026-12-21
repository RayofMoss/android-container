#!/bin/bash
# package.sh — 安卓容器插件 1.0.0（须先组装 Template.app）
# 步骤：取已组装的 framework + Template.app + manifest.json → 打 .gnoixplugin（zip）。
# 用法：./package.sh [framework 路径，默认 ./AndroidContainerPlugin.framework]
# 包里含 Template.app（在 framework 内），不含 GnoixPluginKit。
# 构建顺序：./assemble-framework.sh → ./assemble-template.sh → ./package.sh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
PRODUCT="AndroidContainerPlugin"
VERSION="1.0.0"
TEMPLATE="$ROOT/Template.app"
VARIANT="${VARIANT:-geek}"
# w71 双包同装隔离：纯净版 framework/二进制/入口类独立命名。
if [ "$VARIANT" = "body" ]; then
    # Single body: geek framework + clean template
    # skeleton; runtime/assets/geek template download as
    # packs on first open (EditionPack.swift).
    FW="AndroidContainerPlugin"
    ENTRY_CLASS="AndroidContainerPluginEntry"
    OUT="$ROOT/$PRODUCT-$VERSION.gnoixplugin"
    MANIFEST_NAME="安卓容器"
    MANIFEST_ID="androidcontainer"
elif [ "$VARIANT" = "clean" ]; then
    FW="AndroidContainerCleanPlugin"
    ENTRY_CLASS="AndroidContainerCleanPluginEntry"
    OUT="$ROOT/$PRODUCT-Clean-$VERSION.gnoixplugin"
    MANIFEST_NAME="安卓容器·纯净版"
    MANIFEST_ID="androidcontainer.clean"
else
    FW="AndroidContainerPlugin"
    ENTRY_CLASS="AndroidContainerPluginEntry"
    OUT="$ROOT/$PRODUCT-Geek-$VERSION.gnoixplugin"
    MANIFEST_NAME="安卓容器·极客版"
    MANIFEST_ID="androidcontainer"
fi
FRAMEWORK="${1:-$ROOT/$FW.framework}"

[ -d "$FRAMEWORK" ] || { echo "找不到 framework：$FRAMEWORK，先跑 ./assemble-framework.sh"; exit 1; }
[ -d "$TEMPLATE" ] || { echo "找不到 Template.app：$TEMPLATE，先跑 ./assemble-template.sh"; exit 1; }
[ -f "$TEMPLATE/ContainerTemplate" ] || { echo "Template.app 里没有可执行文件"; exit 1; }
[ -d "$TEMPLATE/java-runtime" ] || { echo "Template.app 里没有 java-runtime"; exit 1; }
[ -f "$ROOT/manifest.json" ] || { echo "找不到 manifest.json"; exit 1; }

STAGE="$ROOT/.package-stage"
rm -rf "$STAGE"
mkdir -p "$STAGE"
trap 'rm -rf "$STAGE"' EXIT
mkdir -p "$STAGE"
cp -R "$FRAMEWORK" "$STAGE/$FW.framework"
cp -R "$TEMPLATE" "$STAGE/$FW.framework/Template.app"
# w71 clean split download: pure package ships without the
# ~76MB java-runtime; it arrives as the verified runtime
# pack on first use (RuntimePack.swift). Geek keeps it all.
if [ "$VARIANT" = "body" ]; then
    # Single body: geek framework + clean template
    # skeleton; runtime/assets/geek template download as
    # packs on first open (EditionPack.swift).
    FW="AndroidContainerPlugin"
    ENTRY_CLASS="AndroidContainerPluginEntry"
    OUT="$ROOT/$PRODUCT-$VERSION.gnoixplugin"
    MANIFEST_NAME="安卓容器"
    MANIFEST_ID="androidcontainer"
elif [ "$VARIANT" = "clean" ]; then
    rm -rf "$STAGE/$FW.framework/Template.app/java-runtime"
fi
if [ "$VARIANT" = "body" ]; then
    rm -rf "$STAGE/$FW.framework/Template.app/java-runtime" \
        "$STAGE/$FW.framework/Template.app/libANGLE-shared.dylib" \
        "$STAGE/$FW.framework/Template.app/cacert.pem" \
        "$STAGE/$FW.framework/Template.app/cacerts" \
        "$STAGE/$FW.framework/Template.app/shizuku-compat.dex"
fi
python3 - "$ROOT/manifest.json" "$STAGE/manifest.json" \
    "$MANIFEST_NAME" "$MANIFEST_ID" "$FW" "$ENTRY_CLASS" <<'PY'
import json, sys
src, dst, name, pid, fw, entry = sys.argv[1:7]
m = json.load(open(src))
m["name"] = name
if "id" in m:
    m["id"] = pid
m["binaryPath"] = f"{fw}.framework/{fw}"
m["entryClass"] = entry
json.dump(m, open(dst, "w"), ensure_ascii=False, indent=2)
PY

# 包里只许这三样：manifest.json + framework（含 Template.app）。
echo "包内容："
(cd "$STAGE" && find . -type f | sort | head -20)
echo "…（共 $(cd "$STAGE" && find . -type f | wc -l) 个文件）"

rm -f "$OUT"
(cd "$STAGE" && zip -rq -9 -X "$OUT" .)
SIZE=$(stat -c%s "$OUT")
SHA=$(sha256sum "$OUT" | cut -d' ' -f1)
echo "== 已打包：$OUT =="
echo "大小：$SIZE 字节，sha256 $SHA"
