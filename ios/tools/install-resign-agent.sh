#!/bin/zsh
# 自動署名の仕組み（スクリプトと LaunchAgent）を Mac に入れる／入れ直す。何度実行してもよい。
set -eu
HERE="${0:A:h}"
WORK="$HOME/Library/Application Support/MyMoneyResign"
AGENT="$HOME/Library/LaunchAgents/com.fujiiyuuki.mymoney.resign.plist"
mkdir -p "$WORK" "$HOME/Library/Logs/MyMoney" "$HOME/Library/LaunchAgents"
cp "$HERE/mymoney-resign.sh" "$WORK/mymoney-resign.sh"; chmod +x "$WORK/mymoney-resign.sh"
cp "$HERE/com.fujiiyuuki.mymoney.resign.plist" "$AGENT"
launchctl bootout "gui/$(id -u)" "$AGENT" 2>/dev/null || true
launchctl bootstrap "gui/$(id -u)" "$AGENT"
print "入れました。状態："; zsh "$WORK/mymoney-resign.sh" --status
