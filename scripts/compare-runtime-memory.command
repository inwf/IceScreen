#!/bin/bash
set -euo pipefail
export LC_ALL=C
cd "$(dirname "$0")"

[[ $(uname -s) == Darwin ]] || { echo "请在 Mac 上运行。"; exit 1; }
if pgrep -x -u "$(id -u)" IceScreen >/dev/null; then
    echo "请先退出正在运行的 IceScreen，再打开本脚本。"
    exit 1
fi
for bundle in Before/IceScreen.app After/IceScreen.app; do
    codesign --verify --strict "$bundle"
    codesign --verify --strict "$bundle/Contents/Frameworks/libIceMediaBridge.dylib"
done
codesign --verify --strict sample-process-memory
for bundle in PanelChecks.app Foreground.app; do codesign --verify --strict "$bundle"; done
shasum -a 256 -c SHA256SUMS
umask 077
report=$(mktemp -d "$PWD/MemoryReport.XXXXXXXX")
raw="$report/samples.csv"
pid=""
stop_app() {
    if [[ -n $pid ]]; then
        kill -TERM "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
        pid=""
    fi
}
finish() {
    stop_app
    (cd "$(dirname "$report")" && /usr/bin/zip -qr "$report.zip" "$(basename "$report")")
    echo "回传报告文件 $report.zip"
}
trap finish EXIT
trap 'exit 130' INT TERM
printf 'macOS=%s\narch=%s\n' "$(sw_vers -productVersion)" "$(uname -m)" > "$report/system.txt"
cp BUILD.txt "$report/"
echo 'revision,stage,sample,footprint_bytes,lifetime_peak_bytes,rss_bytes' > "$raw"
echo "请为两版使用同一个持续更新的来源窗口、相同的浮窗尺寸、帧率、媒体与检测设置。"
read -r -p "请填入来源、尺寸、帧率和设置（仅存本地报告）：" workload
printf '%s\n' "$workload" > "$report/workload.txt"

measure() {
    local stage=$1 prompt=$2 sample values
    read -r -p "$prompt 完成后按回车，画面异常时按 Ctrl-C 结束。 " _
    sleep 5
    for sample in 1 2 3 4 5 6 7; do
        values=$(./sample-process-memory "$pid")
        printf '%s,%s,%s,%s\n' "$revision" "$stage" "$sample" "$values" >> "$raw"
        sleep 1
    done
}
for revision in Before After; do
    echo "正在启动 $revision。缺少权限时请按应用提示授权；若需要重启，请重跑此脚本。"
    "$revision/IceScreen.app/Contents/MacOS/IceScreen" > /dev/null 2>&1 &
    pid=$!
    sleep 2
    ./sample-process-memory "$pid" >/dev/null
    measure idle "关闭设置与全部浮窗，保持菜单栏待机。"
    measure panel "捕获约定的来源窗口，关闭对比度增强，确认浮窗持续更新且颜色、方向正常。"
    measure enhanced "用浮窗菜单开启对比度增强，确认画面持续更新。"
    measure restored "关闭增强，确认普通画面恢复。"
    measure closed "关闭全部浮窗，让 IceScreen 回到菜单栏。"
    stop_app
done

summary="$report/summary.csv"
echo 'stage,before_median_MiB,after_median_MiB,saved_MiB,before_over_after' > "$summary"
for stage in idle panel enhanced restored closed; do
    medians=()
    for revision in Before After; do
        value=$(awk -F, -v r="$revision" -v s="$stage" '$1==r && $2==s {print $4}' "$raw" |
            sort -n | sed -n '4p')
        [[ -n $value && $value -gt 0 ]]
        medians+=("$value")
    done
    awk -v s="$stage" -v a="${medians[0]}" -v b="${medians[1]}" \
        'BEGIN {printf "%s,%.2f,%.2f,%.2f,%.3f\n",s,a/1048576,b/1048576,(a-b)/1048576,a/b}' >> "$summary"
done
cat "$summary"
bash run-panel-check-groups.sh "$PWD/PanelChecks.app" "$PWD/Foreground.app" "$PWD" "$report" \
    > "$report/graphics.log" 2>&1 || { echo "原生图形检查有失败，详见报告 graphics.log。"; exit 1; }
