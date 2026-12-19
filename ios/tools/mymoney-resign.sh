#!/bin/zsh
# My Money 3.0 自動署名更新（Mac の LaunchAgent から15分ごと・ログイン時・iPhone をつないだ時に呼ばれる）
#
# 無料の Apple ID の署名は7日で切れる。人の手をかけずに更新し続けるための流れ：
#   1. 「iPhone に入っている版」の期限を覚えておき、残りが RENEW_HOURS（既定 96 時間＝4日）を切ったら更新に入る
#   2. 先に Mac だけでビルドして、新しい署名の版を「待機版」として用意しておく（iPhone がなくてもできる）
#   3. iPhone が同じ Wi‑Fi かケーブルで見えた瞬間に待機版を入れる（15分ごとに見に行く）
#   4. 入れられない理由（ロック中・見つからない・Xcode のサインイン切れ）は、期限が近いほど強めに通知する
#      通知は種類ごとに間隔を空けて、何度も鳴らさない
#
# 記録：~/Library/Logs/MyMoney/resign.log（要約）と build-last.log（最後のビルドの詳細）
# 手動：mymoney-resign.sh --force（期限に関係なく今すぐ更新） / --status（状態だけ表示）
set -u
export PATH="/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin"

APP_TITLE="${RESIGN_TITLE:-My Money}"
REPO="${MYMONEY_REPO:-$HOME/TodayMoney/today-money}"
DEVICE="${MYMONEY_DEVICE:-00008130-001E692914D2001C}"
BUNDLE="com.example.mymoney.$(id -un | tr -c 'A-Za-z0-9.\n' '-')"
PROJECT_REL="ios/TodayMoney.xcodeproj"
SCHEME="TodayMoney"
PRODUCT="MyMoney.app"
WORK="$HOME/Library/Application Support/MyMoneyResign"
SRC="$WORK/src"
DD="$WORK/DerivedData"
STAGED="$WORK/staged/$PRODUCT"
STATE_DIR="$WORK/state"
LOG_DIR="$HOME/Library/Logs/MyMoney"
LOG="$LOG_DIR/resign.log"
BUILD_LOG="$LOG_DIR/build-last.log"
RENEW_HOURS="${MYMONEY_RENEW_HOURS:-96}"
mkdir -p "$WORK/staged" "$STATE_DIR" "$LOG_DIR"

# 記録が大きくなりすぎないように（2MB で1世代だけ残す）
if [[ -f "$LOG" ]] && (( $(stat -f %z "$LOG") > 2000000 )); then mv -f "$LOG" "$LOG.1"; fi

log() { print -r -- "$(date '+%Y-%m-%d %H:%M:%S') $*" >> "$LOG"; }
NOW=$(date +%s)

# 通知：同じ種類は every 秒より短い間隔では鳴らさない
notify() { # kind every subtitle message
  local stamp="$STATE_DIR/notified-$1" last=0
  [[ -f "$stamp" ]] && last=$(<"$stamp")
  (( NOW - last < $2 )) && return 0
  print "$NOW" > "$stamp"
  /usr/bin/osascript -e "display notification \"$4\" with title \"$APP_TITLE\" subtitle \"$3\" sound name \"Glass\"" >/dev/null 2>&1 || true
}
clear_notify() { rm -f "$STATE_DIR"/notified-"$1"; }

# 同時に2つ動かない（途中で落ちて残った錠は2時間で消す）
LOCK="$WORK/lock"
if ! mkdir "$LOCK" 2>/dev/null; then
  if [[ -n "$(find "$LOCK" -maxdepth 0 -mmin +120 2>/dev/null)" ]]; then rmdir "$LOCK"; mkdir "$LOCK"; else exit 0; fi
fi
trap 'rmdir "$LOCK" 2>/dev/null' EXIT

# .app（本体とウィジェットの中で一番早い期限）か .mobileprovision の期限（UNIX 秒、なければ 0）
profile_expiry() {
  [[ -f "$1" ]] || { print 0; return; }
  local d; d=$(security cms -D -i "$1" 2>/dev/null | plutil -extract ExpirationDate raw -o - - 2>/dev/null) || { print 0; return; }
  date -j -u -f "%Y-%m-%dT%H:%M:%SZ" "$d" +%s 2>/dev/null || print 0
}
expiry_of() {
  local f="$1"
  [[ -f "$f" ]] && { profile_expiry "$f"; return; }
  [[ -d "$f" ]] || { print 0; return; }
  local min; min=$(profile_expiry "$f/embedded.mobileprovision")
  (( min == 0 )) && { print 0; return; }
  local p e
  for p in "$f"/PlugIns/*.appex(N); do
    e=$(profile_expiry "$p/embedded.mobileprovision")
    (( e > 0 && e < min )) && min=$e
  done
  print $min
}
hours_left() { print $(( ($1 - NOW) / 3600 )); }
when() { date -r "$1" '+%m月%d日 %H:%M'; }

# iPhone に入っている版の期限（入れ直すたびに記録する。初回は手元で最後に入れた版から推定）
INSTALLED_FILE="$STATE_DIR/installed-expiry"
if [[ -f "$INSTALLED_FILE" ]]; then
  INSTALLED=$(<"$INSTALLED_FILE")
else
  INSTALLED=$(expiry_of "$REPO/ios/build/device/Build/Products/Release-iphoneos/$PRODUCT")
fi
LEFT=-1; (( INSTALLED > 0 )) && LEFT=$(hours_left "$INSTALLED")
STAGED_EXP=$(expiry_of "$STAGED")

device_state() { # available / locked / missing
  local line; line=$(xcrun devicectl list devices 2>/dev/null | grep "$DEVICE")
  if print -r -- "$line" | grep -qE "available|connected"; then print available; else print missing; fi
}

if [[ "${1:-}" == "--status" ]]; then
  print "iPhone の版の期限：$( (( INSTALLED > 0 )) && when $INSTALLED || print 不明)（残り ${LEFT} 時間）"
  print "待機版の期限：$( (( STAGED_EXP > 0 )) && when $STAGED_EXP || print なし)"
  print "iPhone：$(device_state)"
  exit 0
fi

FORCE=0; [[ "${1:-}" == "--force" ]] && FORCE=1

# ---------- 0. Xcode の Apple ID を毎回確かめる ----------
# サインインが外れていると署名を取り直せない。期限よりずっと前（気づいた時点）から知らせておく
has_account() {
  defaults read com.apple.dt.Xcode DVTDeveloperAccountManagerAppleIDLists 2>/dev/null | grep -qE '@|identifier = '
}
if has_account; then
  clear_notify account
else
  [[ -f "$STATE_DIR/no-account-logged" ]] || { log "Xcode に Apple ID がない（サインインを待つ）"; touch "$STATE_DIR/no-account-logged"; }
  notify account $(( LEFT < 48 ? 10800 : 43200 )) "Xcode にサインインしてください" "Xcode ▸ 設定 ▸ Apple Accounts に Apple ID を追加すると、あとは自動で署名を更新します"
  exit 0
fi
rm -f "$STATE_DIR/no-account-logged"

if (( FORCE == 0 && INSTALLED > 0 && LEFT > RENEW_HOURS )); then
  # 余裕があるときは記録も6時間に1行だけ
  last=0; [[ -f "$STATE_DIR/last-ok-log" ]] && last=$(<"$STATE_DIR/last-ok-log")
  if (( NOW - last > 21600 )); then log "まだ大丈夫（残り ${LEFT} 時間・期限 $(when $INSTALLED)）"; print "$NOW" > "$STATE_DIR/last-ok-log"; fi
  exit 0
fi

# ---------- 2. 待機版をつくる（iPhone は要らない） ----------
# 待機版が「今入っている版より1日以上長く使える」なら作り直さない
if (( FORCE == 1 || STAGED_EXP <= INSTALLED + 86400 || STAGED_EXP - NOW < 5 * 86400 )); then
  log "待機版をつくる（iPhone の版の残り ${LEFT} 時間）"
  if [[ ! -d "$SRC/.git" ]]; then
    git clone --quiet "$(git -C "$REPO" remote get-url origin)" "$SRC" >> "$LOG" 2>&1 \
      || { log "ソースの取得に失敗"; notify source 10800 "署名の更新に失敗" "ソースを取得できませんでした"; exit 1; }
  fi
  if git -C "$SRC" fetch --quiet origin main >> "$LOG" 2>&1 && git -C "$SRC" checkout --quiet -B main FETCH_HEAD >> "$LOG" 2>&1; then
    log "GitHub main $(git -C "$SRC" rev-parse --short HEAD) をビルドする"
  else
    log "main の取得に失敗（手元にある版でビルドする）"
  fi
  [[ -f "$REPO/ios/Config/Local.xcconfig" ]] && cp "$REPO/ios/Config/Local.xcconfig" "$SRC/ios/Config/Local.xcconfig"

  # 期限まで5日を切った署名ファイル（本体・ウィジェット）を退けて、Xcode に取り直させる
  BACKUP="$WORK/old-profiles"; mkdir -p "$BACKUP"
  MOVED=()
  for dir in "$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles" "$HOME/Library/MobileDevice/Provisioning Profiles"; do
    [[ -d "$dir" ]] || continue
    for f in "$dir"/*.mobileprovision(N); do
      if security cms -D -i "$f" 2>/dev/null | grep -q "$BUNDLE"; then
        e=$(profile_expiry "$f")
        if (( e - NOW < 5 * 86400 )); then mv -f "$f" "$BACKUP/" && MOVED+=("$dir/${f:t}") && log "古い署名を退けた：${f:t}"; fi
      fi
    done
  done
  ls -t "$BACKUP"/*.mobileprovision(N) 2>/dev/null | tail -n +21 | while read -r old; do rm -f "$old"; done

  # 端末を指定しない（generic）ので、iPhone がスリープ中でもビルドできる
  if ! xcodebuild -project "$SRC/$PROJECT_REL" -scheme "$SCHEME" -configuration Release -destination "generic/platform=iOS" \
        -derivedDataPath "$DD" -allowProvisioningUpdates build > "$BUILD_LOG" 2>&1; then
    log "ビルドに失敗（詳細：build-last.log）"
    for f in "${MOVED[@]}"; do mv "$BACKUP/${f:t}" "$f" 2>/dev/null && log "署名を元に戻した：${f:t}"; done
    if grep -qE "No Accounts|No account for team|Unable to log in|requires a development team|session has expired" "$BUILD_LOG"; then
      log "Xcode の Apple ID のサインインが必要"
      notify account 10800 "Xcode にサインインしてください" "Xcode ▸ 設定 ▸ Apple Accounts で Apple ID を確認（残り ${LEFT} 時間）"
    else
      notify build 10800 "署名の更新に失敗" "ビルドできませんでした。記録：~/Library/Logs/MyMoney/build-last.log"
    fi
    exit 1
  fi
  clear_notify account; clear_notify build
  BUILT="$DD/Build/Products/Release-iphoneos/$PRODUCT"
  rm -rf "$STAGED.tmp"; /usr/bin/ditto "$BUILT" "$STAGED.tmp" && rm -rf "$STAGED" && mv "$STAGED.tmp" "$STAGED"
  STAGED_EXP=$(expiry_of "$STAGED")
  log "待機版ができた（新しい署名の期限 $(when $STAGED_EXP)）"
fi

# ---------- 3. iPhone が見えたら入れる ----------
if [[ "$(device_state)" != available ]]; then
  log "iPhone が見えない（15分後にもう一度）"
  if (( LEFT <= 0 )); then
    notify missing 3600 "アプリが使えない状態です" "iPhone のロックを外して、Mac と同じ Wi‑Fi にするかケーブルでつないでください"
  elif (( LEFT < 24 )); then
    notify missing 10800 "署名の期限まで ${LEFT} 時間" "iPhone のロックを外して、Mac と同じ Wi‑Fi にしてください。自動で入れ直します"
  elif (( LEFT < 72 )); then
    notify missing 43200 "署名の更新を待っています" "次に iPhone が Mac の近くに来たら自動で入れ直します（残り ${LEFT} 時間）"
  fi
  exit 0
fi

OUT=$(xcrun devicectl device install app --device "$DEVICE" "$STAGED" 2>&1); RC=$?
print -r -- "$OUT" >> "$BUILD_LOG"
if (( RC != 0 )); then
  if print -r -- "$OUT" | grep -qiE "locked|passcode"; then
    log "iPhone がロック中（15分後にもう一度）"
    notify locked $(( LEFT < 24 ? 1800 : 10800 )) "iPhone のロックを外してください" "署名の更新を入れようとしています（残り ${LEFT} 時間）"
  else
    log "インストールに失敗：$(print -r -- "$OUT" | grep -iE 'error' | head -1)"
    notify install 10800 "署名の更新に失敗" "iPhone に入れられませんでした。次の回にもう一度ためします"
  fi
  exit 0
fi

print "$STAGED_EXP" > "$INSTALLED_FILE"
for k in missing locked install account build; do clear_notify $k; done
log "入れ直した（新しい署名の期限 $(when $STAGED_EXP)）"
/usr/bin/osascript -e "display notification \"次の期限：$(when $STAGED_EXP)\" with title \"$APP_TITLE\" subtitle \"署名を更新しました\"" >/dev/null 2>&1 || true
