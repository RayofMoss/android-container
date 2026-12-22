#!/usr/bin/env bash
# build-back-guard-overlay.sh — W21：编译根页面返回守卫 overlay dex。
#
# overlay 含 husk.AppRunner（及其合成 lambda 类）+ W36 JobScheduler
# + W41 Choreographer/Display/MessageQueue（帧间隔/刷新率接通 120
# 实验、输入轮询 8->4ms）+ W42 Message/Looper（消息池、lazy
# huskFill，免每帧分配），启动时排在核心
# dex 前加载、影子覆盖核心 dex 的同名类；与 GPU 计数 overlay 分开，
# GPU 开关关闭时本 overlay 仍加载（左划根页面不关应用不能被 GPU
# 开关影响）。源码是 Husk 上游 AppRunner 的副本 + W21 根页面守卫，
# 见 Template/back-guard-overlay/src/husk/AppRunner.java 头注。
#
# 编译方式：overlay 源码排在 sourcepath 首位（husk.AppRunner 取
# overlay 版），其余框架依赖从 Husk 上游源码树（只读引用，不改它）
# 的 src/gen-src/stubs 解析；只把 husk/AppRunner*.class 打进 dex，
# 依赖类仍由核心 dex/framework.jar 提供。
set -euo pipefail
cd "$(dirname "$0")"
ROOT="$PWD"
SRC="$ROOT/Template/back-guard-overlay/src"
OUT_DEX="$ROOT/Template/java-runtime/back-guard-overlay.dex"
UPSTREAM="$ROOT/../husk-upstream/src/java-framework"
JDK="${JDK:-$(dirname "$(dirname "$(command -v javac)")")}"
D8_JAR="${D8_JAR:-./d8.jar}"

[ -x "$JDK/bin/javac" ] || { echo "找不到 JDK：$JDK" >&2; exit 1; }
[ -f "$D8_JAR" ] || { echo "找不到 d8.jar：$D8_JAR" >&2; exit 1; }
[ -d "$UPSTREAM/src" ] || { echo "缺 Husk 上游框架源码：$UPSTREAM/src" >&2; exit 1; }
[ -f "$SRC/husk/AppRunner.java" ] && [ -f "$SRC/husk/SunX509Provider.java" ] && [ -f "$SRC/husk/InputMethods.java" ] || { echo "缺 overlay 源码" >&2; exit 1; }

WORK="$(mktemp -d /tmp/back-guard-overlay.XXXXXX)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/classes" "$WORK/dex" "$WORK/selected/android/animation" "$WORK/selected/android/view/animation" "$WORK/selected/husk" "$WORK/selected/moe/shizuku/server" "$WORK/selected/androidcontainer/shizuku" "$WORK/selected/zed/rainxch/core/data/services/shizuku" "$WORK/selected/android/app/job" "$WORK/selected/android/view" "$WORK/selected/android/os" "$WORK/selected/android/app" "$WORK/selected/android/media" "$WORK/selected/android/location" "$WORK/selected/android/bluetooth/le" "$WORK/selected/android/content" "$WORK/selected/android/speech" "$WORK/selected/android/speech/tts" "$WORK/selected/android/hardware/biometrics" "$WORK/selected/android/hardware/camera2/params" "$WORK/selected/android/provider" "$WORK/stubs"

# 上游 stubs（org.xmlpull 等）先编译成 class 给 javac 当 classpath，不进 dex。
"$JDK/bin/javac" -nowarn --release 8 -encoding UTF-8 -d "$WORK/stubs" $(find "$UPSTREAM/stubs" -name '*.java' | sort)

"$JDK/bin/javac" --release 8 -encoding UTF-8 -nowarn \
  -cp "$WORK/stubs" \
  -sourcepath "$SRC:$UPSTREAM/src:$UPSTREAM/gen-src" \
  -d "$WORK/classes" \
  "$SRC/husk/AppRunner.java" "$SRC/husk/ViewRoot.java" "$SRC/husk/DecorView.java" "$SRC/husk/SunX509Provider.java" "$SRC/husk/InputMethods.java" "$SRC/husk/Permissions.java" \
  "$SRC/husk/ContextImpl.java" "$SRC/android/app/Activity.java" \
  "$SRC/android/app/NotificationManager.java" "$SRC/android/media/AudioRecord.java" \
  "$SRC/android/location/LocationManager.java" "$SRC/android/app/job/JobScheduler.java" \
  "$SRC/android/view/Choreographer.java" "$SRC/android/view/Display.java" \
  "$SRC/android/view/ViewAnimationUtils.java" \
  "$SRC/android/animation/AnimatorInflater.java" \
  "$SRC/android/animation/FloatArrayEvaluator.java" \
  "$SRC/android/animation/IntArrayEvaluator.java" \
  "$SRC/android/animation/PropertyValuesHolder.java" \
  "$SRC/android/animation/ObjectAnimator.java" \
  "$SRC/android/animation/Keyframe.java" \
  "$SRC/android/view/animation/AnimationUtils.java" \
  "$SRC/android/os/MessageQueue.java" "$SRC/android/os/Message.java" \
  "$SRC/android/os/Looper.java" "$SRC/android/os/Handler.java" \
  "$SRC/husk/Bluetooth.java" \
  "$SRC/android/bluetooth/BluetoothAdapter.java" \
  "$SRC/android/bluetooth/BluetoothDevice.java" \
  "$SRC/android/bluetooth/BluetoothGatt.java" \
  "$SRC/android/bluetooth/BluetoothGattCallback.java" \
  "$SRC/android/bluetooth/BluetoothGattCharacteristic.java" \
  "$SRC/android/bluetooth/BluetoothGattDescriptor.java" \
  "$SRC/android/bluetooth/BluetoothGattService.java" \
  "$SRC/android/bluetooth/BluetoothManager.java" \
  "$SRC/android/bluetooth/le/BluetoothLeScanner.java" \
  "$SRC/android/bluetooth/le/BluetoothLeAdvertiser.java" \
  "$SRC/android/bluetooth/le/AdvertiseData.java" \
  "$SRC/android/bluetooth/le/AdvertiseSettings.java" \
  "$SRC/android/bluetooth/le/ScanResult.java" \
  "$SRC/android/bluetooth/le/ScanRecord.java" \
  "$SRC/android/bluetooth/le/ScanFilter.java" \
  "$SRC/android/os/ParcelUuid.java" \
  "$SRC/husk/Contacts.java" \
  "$SRC/android/content/ContentResolver.java" \
  "$SRC/android/content/ContentProviderOperation.java" \
  "$SRC/android/content/ContentProviderResult.java" \
  "$SRC/husk/Full.java" \
  "$SRC/android/app/Notification.java" \
  "$SRC/android/speech/SpeechRecognizer.java" \
  "$SRC/android/speech/tts/TextToSpeech.java" \
  "$SRC/android/hardware/biometrics/BiometricPrompt.java" \
  "$SRC/android/hardware/biometrics/BiometricManager.java" \
  "$SRC/android/hardware/camera2/CameraManager.java" \
  "$SRC/android/hardware/camera2/CameraCharacteristics.java" \
  "$SRC/android/hardware/camera2/CaptureRequest.java" \
  "$SRC/android/hardware/camera2/CameraCaptureSession.java" \
  "$SRC/android/hardware/camera2/params/StreamConfigurationMap.java" \
  "$SRC/android/media/ImageReader.java" \
  "$SRC/android/media/MediaRecorder.java" \
  "$SRC/android/bluetooth/BluetoothGattServer.java" \
  "$SRC/android/content/ClipboardManager.java" \
  "$SRC/android/provider/CalendarContract.java" \
  "$SRC/husk/Privilege.java" \
  "$SRC/android/os/Binder.java" \
  "$SRC/android/os/SystemProperties.java" \
  "$SRC/android/os/IServiceCallback.java" \
  "$SRC/android/os/IClientCallback.java" \
  "$SRC/android/os/ConnectionInfo.java" \
  "$SRC/android/os/ServiceDebugInfo.java" \
  "$SRC/android/os/ServiceNotFoundException.java" \
  "$SRC/android/os/IServiceManager.java" \
  "$SRC/android/os/ServiceManager.java" \
  "$SRC/moe/shizuku/server/IRemoteProcess.java" \
  "$SRC/moe/shizuku/server/IShizukuApplication.java" \
  "$SRC/moe/shizuku/server/IShizukuService.java" \
  "$SRC/moe/shizuku/server/IShizukuServiceConnection.java" \
  "$SRC/androidcontainer/shizuku/ShizukuCompatService.java" \
  "$SRC/androidcontainer/shizuku/ShizukuInstallerService.java" \
  "$SRC/androidcontainer/shizuku/RemoteProcess.java" \
  "$SRC/zed/rainxch/core/data/services/shizuku/IShizukuInstallerService.java"

# 只选 AppRunner 本体与它的合成类；依赖类不进 overlay。
cp "$WORK/classes/husk/"AppRunner*.class "$WORK/selected/husk/"
cp "$WORK/classes/husk/"ViewRoot*.class "$WORK/selected/husk/"
cp "$WORK/classes/husk/"DecorView*.class "$WORK/selected/husk/"
cp "$WORK/classes/husk/"SunX509Provider*.class "$WORK/selected/husk/"
# W49: InputMethods overlay (fresh InputConnection on show + ime-guest proof).
cp "$WORK/classes/husk/"InputMethods*.class "$WORK/selected/husk/"
# W51: permission shadows + bridge (members must cover core dex).
cp "$WORK/classes/husk/"Permissions*.class "$WORK/selected/husk/"
cp "$WORK/classes/husk/"ContextImpl*.class "$WORK/selected/husk/"
cp "$WORK/classes/android/app/"Activity*.class "$WORK/selected/android/app/"
cp "$WORK/classes/android/app/"NotificationManager*.class "$WORK/selected/android/app/"
cp "$WORK/classes/android/media/"AudioRecord*.class "$WORK/selected/android/media/"
cp "$WORK/classes/android/location/"LocationManager*.class "$WORK/selected/android/location/"
# W52: BLE shadows + bridge (members must cover core dex).
cp "$WORK/classes/husk/"Bluetooth*.class "$WORK/selected/husk/"
cp "$WORK/classes/android/bluetooth/"BluetoothAdapter*.class "$WORK/selected/android/bluetooth/"
cp "$WORK/classes/android/bluetooth/"BluetoothDevice*.class "$WORK/selected/android/bluetooth/"
cp "$WORK/classes/android/bluetooth/"BluetoothGatt*.class "$WORK/selected/android/bluetooth/"
cp "$WORK/classes/android/bluetooth/"BluetoothManager*.class "$WORK/selected/android/bluetooth/"
cp "$WORK/classes/android/bluetooth/le/"BluetoothLeScanner*.class "$WORK/selected/android/bluetooth/le/"
cp "$WORK/classes/android/bluetooth/le/"BluetoothLeAdvertiser*.class "$WORK/selected/android/bluetooth/le/"
cp "$WORK/classes/android/bluetooth/le/"AdvertiseData*.class "$WORK/selected/android/bluetooth/le/"
cp "$WORK/classes/android/bluetooth/le/"AdvertiseSettings*.class "$WORK/selected/android/bluetooth/le/"
cp "$WORK/classes/android/bluetooth/le/"ScanResult*.class "$WORK/selected/android/bluetooth/le/"
cp "$WORK/classes/android/bluetooth/le/"ScanRecord*.class "$WORK/selected/android/bluetooth/le/"
cp "$WORK/classes/android/bluetooth/le/"ScanFilter*.class "$WORK/selected/android/bluetooth/le/"
cp "$WORK/classes/android/os/ParcelUuid.class" "$WORK/selected/android/os/"
# W52: contacts shadows + bridge (switch default off).
cp "$WORK/classes/husk/"Contacts*.class "$WORK/selected/husk/"
cp "$WORK/classes/android/content/"ContentResolver*.class "$WORK/selected/android/content/"
cp "$WORK/classes/android/content/"ContentProviderOperation*.class "$WORK/selected/android/content/"
cp "$WORK/classes/android/content/"ContentProviderResult*.class "$WORK/selected/android/content/"
# W36: JobScheduler 节流副本（WM 紧循环洪泛主线程+日志）。
cp "$WORK/classes/android/app/job/"JobScheduler*.class "$WORK/selected/android/app/job/"
# W41: Choreographer/Display/MessageQueue 副本（含嵌套类）。
cp "$WORK/classes/android/view/"Choreographer*.class "$WORK/selected/android/view/"
cp "$WORK/classes/android/view/"ViewAnimationUtils*.class "$WORK/selected/android/view/"
cp "$WORK/classes/android/animation/"AnimatorInflater*.class "$WORK/selected/android/animation/"
cp "$WORK/classes/android/animation/"FloatArrayEvaluator*.class "$WORK/selected/android/animation/"
cp "$WORK/classes/android/animation/"IntArrayEvaluator*.class "$WORK/selected/android/animation/"
cp "$WORK/classes/android/animation/"PropertyValuesHolder*.class "$WORK/selected/android/animation/"
cp "$WORK/classes/android/animation/"ObjectAnimator*.class "$WORK/selected/android/animation/"
cp "$WORK/classes/android/animation/"Keyframe*.class "$WORK/selected/android/animation/"
cp "$WORK/classes/android/view/animation/"AnimationUtils*.class "$WORK/selected/android/view/animation/"
cp "$WORK/classes/android/view/Display.class" \
   "$WORK/classes/android/view/Display\$HdrCapabilities.class" \
   "$WORK/classes/android/view/Display\$Mode.class" \
   "$WORK/selected/android/view/"
cp "$WORK/classes/android/os/"MessageQueue*.class "$WORK/selected/android/os/"
# W42: Message/Looper 副本（消息池 + dispatch 后 recycle，含嵌套类）。
cp "$WORK/classes/android/os/"Message.class "$WORK/classes/android/os/"Message\$*.class "$WORK/selected/android/os/"
cp "$WORK/classes/android/os/"Looper.class "$WORK/classes/android/os/"Looper\$*.class "$WORK/selected/android/os/"
# W43: Handler 副本（异步消息真生效，配合同步屏障）。
cp "$WORK/classes/android/os/"Handler.class "$WORK/classes/android/os/"Handler\$*.class "$WORK/selected/android/os/"
# w54: full-feature shadows + bridge (members must cover core dex).
cp "$WORK/classes/husk/"Full*.class "$WORK/selected/husk/"
cp "$WORK/classes/android/app/"Notification.class "$WORK/classes/android/app/"Notification\$*.class "$WORK/selected/android/app/"
cp "$WORK/classes/android/speech/"SpeechRecognizer*.class "$WORK/selected/android/speech/"
cp "$WORK/classes/android/speech/tts/"TextToSpeech*.class "$WORK/selected/android/speech/tts/"
cp "$WORK/classes/android/hardware/biometrics/"BiometricPrompt*.class "$WORK/selected/android/hardware/biometrics/"
cp "$WORK/classes/android/hardware/biometrics/"BiometricManager*.class "$WORK/selected/android/hardware/biometrics/"
cp "$WORK/classes/android/hardware/camera2/"CameraManager*.class "$WORK/selected/android/hardware/camera2/"
cp "$WORK/classes/android/hardware/camera2/"CameraCharacteristics*.class "$WORK/selected/android/hardware/camera2/"
cp "$WORK/classes/android/hardware/camera2/"CaptureRequest*.class "$WORK/selected/android/hardware/camera2/"
cp "$WORK/classes/android/hardware/camera2/"CameraCaptureSession*.class "$WORK/selected/android/hardware/camera2/"
cp "$WORK/classes/android/hardware/camera2/params/"StreamConfigurationMap*.class "$WORK/selected/android/hardware/camera2/params/"
cp "$WORK/classes/android/media/"ImageReader*.class "$WORK/selected/android/media/"
cp "$WORK/classes/android/media/"MediaRecorder*.class "$WORK/selected/android/media/"
cp "$WORK/classes/android/bluetooth/"BluetoothGattServer*.class "$WORK/selected/android/bluetooth/"
cp "$WORK/classes/android/content/"ClipboardManager*.class "$WORK/selected/android/content/"
cp "$WORK/classes/android/provider/"CalendarContract*.class "$WORK/selected/android/provider/"
# w61: Shizuku/root simulation + ServiceManager/Binder shadows.
cp "$WORK/classes/husk/"Privilege*.class "$WORK/selected/husk/"
cp "$WORK/classes/android/os/"Binder.class "$WORK/classes/android/os/"Binder\$*.class "$WORK/selected/android/os/"
cp "$WORK/classes/android/os/"SystemProperties.class "$WORK/classes/android/os/"SystemProperties\$*.class "$WORK/selected/android/os/"
cp "$WORK/classes/android/os/"IServiceCallback.class "$WORK/selected/android/os/"
cp "$WORK/classes/android/os/"IClientCallback.class "$WORK/selected/android/os/"
cp "$WORK/classes/android/os/"ConnectionInfo*.class "$WORK/selected/android/os/"
cp "$WORK/classes/android/os/"ServiceDebugInfo*.class "$WORK/selected/android/os/"
cp "$WORK/classes/android/os/"ServiceNotFoundException.class "$WORK/selected/android/os/"
cp "$WORK/classes/android/os/"IServiceManager.class "$WORK/classes/android/os/"IServiceManager\$*.class "$WORK/selected/android/os/"
cp "$WORK/classes/android/os/"ServiceManager.class "$WORK/classes/android/os/"ServiceManager\$*.class "$WORK/selected/android/os/"
cp "$WORK/classes/moe/shizuku/server/"*.class "$WORK/selected/moe/shizuku/server/"
cp "$WORK/classes/androidcontainer/shizuku/"*.class "$WORK/selected/androidcontainer/shizuku/"
cp "$WORK/classes/zed/rainxch/core/data/services/shizuku/"*.class "$WORK/selected/zed/rainxch/core/data/services/shizuku/"
COUNT="$(find "$WORK/selected" -name '*.class' | wc -l)"
[ "$COUNT" -ge 1 ] || { echo "没有选出 AppRunner class" >&2; exit 1; }

(cd "$WORK/selected" && "$JDK/bin/jar" cf "$WORK/overlay.jar" .)
"$JDK/bin/java" -cp "$D8_JAR" com.android.tools.r8.D8 \
  --release --min-api 26 --output "$WORK/dex" "$WORK/overlay.jar"

cp "$WORK/dex/classes.dex" "$OUT_DEX"

# 更新 java-runtime/SHA256SUMS.txt 里本 dex 的一行（其余行不动）；
# assemble-template.sh 会对全目录做 sha256sum -c。
SUMS="$ROOT/Template/java-runtime/SHA256SUMS.txt"
HASH="$(sha256sum "$OUT_DEX" | awk '{print $1}')"
python3 - "$SUMS" "$HASH" <<'PYEOF'
import sys
path, sha = sys.argv[1], sys.argv[2]
lines = open(path).read().splitlines()
lines = [ln for ln in lines if not ln.rstrip().endswith("./back-guard-overlay.dex")]
lines.append(f"{sha}   ./back-guard-overlay.dex")
open(path, "w").write("\n".join(lines) + "\n")
print(f"SHA256SUMS.txt 已更新：{len(lines)} 行")
PYEOF

echo "back-guard-overlay.dex: $(stat -c%s "$OUT_DEX") bytes, sha256 $HASH, $COUNT 个 class"
