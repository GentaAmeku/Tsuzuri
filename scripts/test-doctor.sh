#!/bin/zsh
# doctor の節5(認識の選択)の回帰テスト。使い捨ての defaults のドメインに設定を書いて doctor を走らせ、終わったら消す。
# 使い方: scripts/test-doctor.sh
emulate -L zsh
setopt pipe_fail

ROOT=${0:A:h:h}
export TSUZURI_DEFAULTS_DOMAIN="work.ameku.Tsuzuri.doctor-test.$$"
trap 'defaults delete "$TSUZURI_DEFAULTS_DOMAIN" >/dev/null 2>&1' EXIT

failures=0
# 引数: 説明・期待する節5の状態・期待する詳細・設定(キー 型 値 の並び)
check() {
  local name=$1 want_status=$2 want_detail=$3; shift 3
  defaults delete "$TSUZURI_DEFAULTS_DOMAIN" >/dev/null 2>&1
  while (( $# >= 3 )); do defaults write "$TSUZURI_DEFAULTS_DOMAIN" "$1" "-$2" "$3"; shift 3; done
  local got
  got=$("$ROOT/scripts/doctor.sh" --json | python3 -c '
import json, sys
c = next(c for c in json.load(sys.stdin)["checks"] if c["id"] == "recognizer")
print(c["status"] + "|" + c["detail"])')
  if [[ $got == "$want_status|$want_detail" ]]; then
    print "ok   $name"
  else
    print "FAIL $name: got '$got', want '$want_status|$want_detail'"
    (( failures++ ))
  fi
}

check "何も選んでいない" missing "choose WhisperKit or Haas-ja"
check "WhisperKit を選んだ" ok WhisperKit localEngine string whisperkit
check "Haas-ja を選んだ" ok Haas-ja localEngine string haas
check "旧版の localOnly=1 で認識を保存していない" ok WhisperKit localOnly bool true
check "旧版の localOnly=1 でも保存した Haas-ja を優先する" ok Haas-ja localOnly bool true localEngine string haas
check "旧版の localOnly=0 は選び直す" missing "choose WhisperKit or Haas-ja" localOnly bool false

(( failures == 0 ))
