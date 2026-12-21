#!/bin/bash
# build-gpu-count-overlay.sh — W20 计数 + W22 GPU 合成 + W23 根画布
# 硬件加速 overlay dex。只含 android.graphics.Canvas（W23：根屏幕
# 画布报硬件加速，Compose 才把根图层交给 drawRenderNode）、带钩子
# 的 android.graphics.RenderNode（影子核心 dex 同名类，启动顺序在
# 核心 dex 前）与 husk.GpuCount native 声明。
#
# 编译方式（W23 起，与 build-back-guard-overlay.sh 同款）：overlay
# 源码排在 sourcepath 首位（Canvas/RenderNode 取 overlay 版），其余
# 框架依赖从 Husk 框架源码树（只读引用，不改它；出厂
# husk-framework-core.dex 与该树 Vendor 副本逐字节一致）的
# src/gen-src 解析，stubs 先编译成 classpath。这样 Canvas 副本的
# 每个成员签名都与出厂核心 dex 对齐，只挑三个类（含嵌套类）进
# dex，依赖类仍由核心 dex/framework.jar 提供。
# 产物：Template/java-runtime/gpu-count-overlay.dex，并更新
# java-runtime/SHA256SUMS.txt 中对应一行（组装时全量校验）。
# 用法：./build-gpu-count-overlay.sh [输出 dex，默认 runtime 资产]
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
JDK="${JDK:-$(dirname "$(dirname "$(command -v javac)")")}"
D8_JAR="${D8_JAR:-./d8.jar}"
SRC="$ROOT/Template/gpu-count-overlay/src"
FW="$ROOT/../aot-plugin-v4/Vendor/java-framework"
OUT="${1:-$ROOT/Template/java-runtime/gpu-count-overlay.dex}"

[ -x "$JDK/bin/javac" ] || { echo "找不到 JDK：$JDK"; exit 1; }
[ -f "$D8_JAR" ] || { echo "找不到 d8.jar：$D8_JAR"; exit 1; }
[ -d "$FW/src" ] || { echo "缺 Husk 框架源码：$FW/src"; exit 1; }
[ -f "$SRC/android/graphics/Canvas.java" ] || { echo "缺 overlay Canvas 源码"; exit 1; }
[ -f "$SRC/android/graphics/RenderNode.java" ] || { echo "缺 overlay RenderNode 源码"; exit 1; }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/stubs" "$TMP/classes" "$TMP/dex" "$TMP/selected"

# 上游 stubs（org.xmlpull 等）先编译成 class 给 javac 当 classpath，不进 dex。
"$JDK/bin/javac" -nowarn --release 8 -encoding UTF-8 \
    -d "$TMP/stubs" $(find "$FW/stubs" -name '*.java' | sort)

"$JDK/bin/javac" --release 8 -encoding UTF-8 -nowarn \
    -cp "$TMP/stubs" \
    -sourcepath "$SRC:$FW/src:$FW/gen-src" \
    -d "$TMP/classes" \
    "$SRC/android/graphics/Canvas.java" \
    "$SRC/android/graphics/RenderNode.java" \
    "$SRC/husk/GpuCount.java"

# dex 里只许 Canvas（含嵌套类）、RenderNode（含嵌套类）与 GpuCount。
mkdir -p "$TMP/selected/android/graphics" "$TMP/selected/husk"
cp "$TMP/classes/android/graphics/Canvas.class" \
   "$TMP/classes/android/graphics/Canvas\$EdgeType.class" \
   "$TMP/classes/android/graphics/Canvas\$VertexMode.class" \
   "$TMP/classes/android/graphics/RenderNode.class" \
   "$TMP/classes/android/graphics/RenderNode\$AnimationHost.class" \
   "$TMP/classes/android/graphics/RenderNode\$PositionUpdateListener.class" \
   "$TMP/selected/android/graphics/"
cp "$TMP/classes/husk/GpuCount.class" "$TMP/selected/husk/"
echo "overlay classes:"
(cd "$TMP/selected" && find . -name '*.class' | sort)
(cd "$TMP/selected" && "$JDK/bin/jar" cf "$TMP/overlay.jar" .)
"$JDK/bin/java" -cp "$D8_JAR" com.android.tools.r8.D8 \
    --min-api 26 --output "$TMP/dex" "$TMP/overlay.jar"

mkdir -p "$(dirname "$OUT")"
cp "$TMP/dex/classes.dex" "$OUT"
SHA=$(sha256sum "$OUT" | cut -d' ' -f1)
SIZE=$(stat -c%s "$OUT")
echo "gpu-count-overlay.dex：$SIZE 字节，sha256 $SHA"

# 更新 runtime 哈希清单（只动 gpu-count-overlay.dex 一行）。
SUMS="$ROOT/Template/java-runtime/SHA256SUMS.txt"
if [ "$OUT" = "$ROOT/Template/java-runtime/gpu-count-overlay.dex" ]; then
    python3 - "$SUMS" "$SHA" <<'PY'
import sys
path, sha = sys.argv[1], sys.argv[2]
lines = open(path).read().splitlines()
lines = [ln for ln in lines if not ln.rstrip().endswith("./gpu-count-overlay.dex")]
lines.append(f"{sha}   ./gpu-count-overlay.dex")
open(path, "w").write("\n".join(lines) + "\n")
print(f"SHA256SUMS.txt 已更新：{len(lines)} 行")
PY
fi
