#!/bin/bash
set -euo pipefail
export LC_ALL=C
cd "$(dirname "$0")"
[[ $(uname -s) == Darwin ]] || { echo "请在 Mac 上运行。"; exit 1; }
if ! shasum -a 256 -c SHA256SUMS > /dev/null; then
    echo "文件校验失败。请重新解压 IceScreen-Memory-v2.zip。"; exit 1
fi
for app in "IceScreen Before" "IceScreen After" MemoryClock PanelChecks Foreground; do
    codesign --verify --strict "$app.app"
done
umask 077
report=$(mktemp -d "$PWD/MemoryReport.XXXXXXXX")
clock_pid=""
finish() {
    if [[ -n $clock_pid ]]; then kill "$clock_pid" 2>/dev/null || true; fi
    (cd "$(dirname "$report")" && /usr/bin/zip -qr "$report.zip" "$(basename "$report")")
    echo "请把这个报告拖进对话：$report.zip"
    open -R "$report.zip" || true
}
trap finish EXIT
trap 'exit 130' INT TERM
printf 'macOS=%s\narch=%s\n' "$(sw_vers -productVersion)" "$(uname -m)" > "$report/system.txt"
cp BUILD.txt "$report/"

for revision in Before After; do
    name="IceScreen $revision"
    app="$PWD/$name.app"
    code_id="org.icescreen.memory.$(echo "$revision" | tr '[:upper:]' '[:lower:]')"
    [[ $(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$app/Contents/Info.plist") == "$code_id" ]]
    code_info=$(codesign -dv --verbose=2 "$app" 2>&1)
    [[ $code_info == *"Identifier=$code_id"$'\n'* ]]
    mkdir "$report/$revision"
    reply="$report/$revision/recording.txt"
    echo "正在检查 $name 的屏幕录制权限。"
    while true; do
        rm -f "$reply"
        if ! open -W -n "$app" --args --check-recording "$reply" || [[ ! -f $reply ]]; then
            echo "启动 $name 失败。请在 Finder 打开 $app 并按 macOS 提示确认打开，然后重新运行 Run.command。"
            exit 1
        fi
        [[ $(cat "$reply") != allowed ]] || break
        echo "请在接下来的系统弹窗点击「打开系统设置」或「允许」。"
        open -W -n "$app" --args --request-recording "$reply" || true
        open 'x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture'
        echo "1. 在「隐私与安全性 → 屏幕与系统音频录制」（部分系统叫「屏幕录制」）打开 $name。"
        echo "2. 列表里没有 $name 时，点「+」，按 Command+Shift+G，粘贴下一行路径，按回车，再点「打开」。"
        echo "$app"
        echo "3. 如果出现「退出并重新打开」，请点击它。然后回到这个终端窗口。"
        read -r -p "打开 $name 的开关后，只按一次回车，脚本会用新进程复查：" _
    done
    echo "$name 已确认有屏幕录制权限。"
done

echo "权限检查完成。请保留时钟窗口并让 Mac 保持唤醒，接下来脚本会自动操作两版浮窗。"
open -n "$PWD/MemoryClock.app" --args "$report/clock.txt"
for ((i=0; i<150; i++)); do [[ ! -s $report/clock.txt ]] || break; sleep 0.1; done
if [[ ! -s $report/clock.txt ]]; then echo "测试时钟未启动，请检查 macOS 的打开提示。"; exit 1; fi
read -r clock_pid window_id < "$report/clock.txt"
[[ $clock_pid =~ ^[1-9][0-9]*$ && $window_id =~ ^[1-9][0-9]*$ ]]
for revision in Before After; do
    out="$report/$revision"
    echo "正在测 $revision，约 1 分钟：待机 → 捕获时钟 → 开启增强 → 关闭增强 → 关闭浮窗。"
    open -W -n --stdout "$out/stdout.txt" --stderr "$out/stderr.txt" "$PWD/IceScreen $revision.app" \
        --args --measure-memory "$out" "$window_id"
    if [[ ! -f $out/status || $(cat "$out/status") != passed ]]; then
        echo "$revision 采样中断。"
        if [[ -f $out/error.txt ]]; then cat "$out/error.txt"; fi
        exit 1
    fi
done
summary="$report/summary.csv"
echo 'stage,before_median_MiB,after_median_MiB,saved_MiB,before_over_after' > "$summary"
for stage in idle panel enhanced restored closed; do
    medians=()
    for revision in Before After; do
        samples=$(awk -F, -v s="$stage" '$1==s && $3>0 {print $3}' "$report/$revision/samples.csv" | sort -n)
        [[ $(echo "$samples" | wc -w) -eq 7 ]]
        medians+=("$(echo "$samples" | sed -n '4p')")
    done
    awk -v s="$stage" -v a="${medians[0]}" -v b="${medians[1]}" \
        'BEGIN {printf "%s,%.2f,%.2f,%.2f,%.3f\n",s,a/1048576,b/1048576,(a-b)/1048576,a/b}' >> "$summary"
done
cat "$summary"
echo "内存采样完成。正在运行浮窗图形检查，结束时 Finder 会选中报告 ZIP。"
bash run-panel-check-groups.sh "$PWD/PanelChecks.app" "$PWD/Foreground.app" "$PWD" "$report" \
    > "$report/graphics.log" 2>&1 || { echo "图形检查有失败，日志已随报告保存。"; exit 1; }
