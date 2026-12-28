#!/bin/zsh
# doctor の節5(認識の選択)と節6(Haas-ja の speech.cpp とモデル)の回帰テスト。使い捨ての defaults のドメインに設定を書いて doctor を走らせ、終わったら消す。
# 使い方: scripts/test-doctor.sh
emulate -L zsh
setopt pipe_fail

ROOT=${0:A:h:h}
export TSUZURI_DEFAULTS_DOMAIN="work.ameku.Tsuzuri.doctor-test.$$"
FAKE_HOME=$(mktemp -d)
trap 'defaults delete "$TSUZURI_DEFAULTS_DOMAIN" >/dev/null 2>&1; rm -rf "$FAKE_HOME"' EXIT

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

# 引数: 説明・期待する節6の状態・詳細に含まれる語・speech が --version ですること・モデルの大きさ(空なら置かない)
# 使い捨ての HOME に、見せかけの speech と穴あきのモデルを置く
MODEL_DIR=Library/Caches/speech.cpp/models/sakasegawa--Haas-ja-v1.5-GGUF/33e969d6609e7f511b2bdadbbe32630ce86ec68f179c9d8ee51639d07aea294b
check_haas() {
  local name=$1 want=$2 want_detail=$3 version=$4 size=$5 got
  rm -rf "$FAKE_HOME/.local" "$FAKE_HOME/Library"
  mkdir -p "$FAKE_HOME/.local/bin" "$FAKE_HOME/$MODEL_DIR"
  print -l '#!/bin/sh' "$version" > "$FAKE_HOME/.local/bin/speech"
  chmod +x "$FAKE_HOME/.local/bin/speech"
  [[ -n $size ]] && truncate -s "$size" "$FAKE_HOME/$MODEL_DIR/Haas-629M-ja-v1.5-Q8_0.gguf"
  defaults write "$TSUZURI_DEFAULTS_DOMAIN" localEngine -string haas
  got=$(HOME=$FAKE_HOME "$ROOT/scripts/doctor.sh" --json | python3 -c '
import json, sys
c = next(c for c in json.load(sys.stdin)["checks"] if c["id"] == "haas-model")
print(c["status"] + "|" + c["detail"])')
  if [[ $got == "$want|"*"$want_detail"* ]]; then
    print "ok   $name"
  else
    print "FAIL $name: got '$got', want '$want|…$want_detail…'"
    (( failures++ ))
  fi
}

says() { print -r -- "echo 'speech.cpp $1, C API 4.9'" }
FULL=683840800
check_haas "前の版のまま(speech.cpp が古く、v1.5 のモデルも無い)" outdated 0.10.1 "$(says 0.10.1)" ""
check_haas "0.9 は 0.20 より古い" outdated 0.9.4 "$(says 0.9.4)" $FULL
check_haas "モデルだけ v1.5 にした" outdated 0.19.0 "$(says 0.19.0)" $FULL
check_haas "版を読めない" outdated "unknown version" "echo unknown" $FULL
check_haas "版を書いても失敗で終わった" outdated "unknown version" "$(says 0.20.3); exit 1" $FULL
check_haas "speech の子が標準出力を持ち続けても待たない" ok 0.20.3 "sleep 20 & $(says 0.20.3)" $FULL
started=$SECONDS
TSUZURI_SPEECH_TIMEOUT=2 check_haas "speech が終わらない" outdated "unknown version" "$(says 0.20.3); exec sleep 60" $FULL
if (( SECONDS - started > 30 )); then print "FAIL 期限で戻らない"; (( failures++ )); fi
check_haas "speech.cpp だけ上げた" missing "env -u SPEECH_MODEL_DIR '$FAKE_HOME/.local/bin/speech' pull haas-ja-v1.5" "$(says 0.20.3)" ""
check_haas "モデルが空" missing "env -u SPEECH_MODEL_DIR '$FAKE_HOME/.local/bin/speech' rm haas-ja-v1.5" "$(says 0.20.3)" 0
check_haas "モデルが途中まで" missing "damaged" "$(says 0.20.3)" $(( FULL - 1 ))
check_haas "読める最初の版と v1.5" ok 0.20.0 "$(says 0.20.0)" $FULL
check_haas "両方を上げた" ok 0.20.3 "$(says 0.20.3)" $FULL

(( failures == 0 ))
