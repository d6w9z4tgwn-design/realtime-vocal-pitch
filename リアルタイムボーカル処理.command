#!/bin/zsh

cd -- "${0:A:h}" || exit 1
python="$PWD/.venv/bin/python"

if [[ ! -x "$python" ]]; then
    print -u2 -- "Python 環境が見つかりません。README.md のセットアップ手順を確認してください。"
    if [[ -t 0 ]]; then
        read -r '?Enter で閉じます。'
    fi
    exit 1
fi

if (( $# )); then
    exec "$python" realtime.py "$@"
fi

print -- '1: ボーカル分離＋ピッチ変更'
print -- '2: ピッチ変更のみ'
read -r 'mode?モード [1]: ' || exit 0
typeset -a launch_args
case "$mode" in
    ''|1) ;;
    2) launch_args+=(--pitch-only) ;;
    *) print -u2 -- '1 または 2 を入力してください。'
       read -r '?Enter で閉じます。'
       exit 1 ;;
esac

if ! "$python" realtime.py --list-devices; then
    read -r '?Enter で閉じます。'
    exit 1
fi
print -- '楽曲の分離には BlackHole などを入力に、スピーカーやヘッドホンを出力に選びます。'
read -r 'input_device?入力デバイスの番号: ' || exit 0
read -r 'output_device?出力デバイスの番号: ' || exit 0
if [[ "$input_device" != <-> || "$output_device" != <-> ]]; then
    print -u2 -- '一覧に表示されたデバイス番号を入力してください。'
    read -r '?Enter で閉じます。'
    exit 1
fi
read -r 'cents?初期ピッチ（セント） [0]: ' || exit 0

"$python" realtime.py "${launch_args[@]}" --input "$input_device" --output "$output_device" --cents "${cents:-0}"
result=$?
if (( result )); then
    read -r '?Enter で閉じます。'
fi
exit "$result"
