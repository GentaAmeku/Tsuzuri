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

# 引数: 説明・期待する節6の状態・speech の版・置いておくモデルのファイル名。使い捨ての HOME に見せかけの speech を置く
check_haas() {
  local name=$1 want=$2 version=$3 model=$4 got
  local bin="$FAKE_HOME/.local/bin" models="$FAKE_HOME/Library/Caches/speech.cpp/models/test"
  rm -rf "$bin" "$models"; mkdir -p "$bin" "$models"
  print -l '#!/bin/sh' "echo 'speech.cpp $version, C API 4.9'" > "$bin/speech"
  chmod +x "$bin/speech"
  : > "$models/$model"
  defaults write "$TSUZURI_DEFAULTS_DOMAIN" localEngine -string haas
  got=$(HOME=$FAKE_HOME "$ROOT/scripts/doctor.sh" --json | python3 -c '
import json, sys
print(next(c for c in json.load(sys.stdin)["checks"] if c["id"] == "haas-model")["status"])')
  if [[ $got == "$want" ]]; then
    print "ok   $name"
  else
    print "FAIL $name: got '$got', want '$want'"
    (( failures++ ))
  fi
}

check_haas "前の版のまま(speech.cpp も v1.0 のモデルも古い)" outdated 0.10.1 Haas-616M-ja-v1.0-Q8_0.gguf
check_haas "モデルだけ v1.5 にした" outdated 0.19.0 Haas-629M-ja-v1.5-Q8_0.gguf
check_haas "speech.cpp だけ上げた" missing 0.20.3 Haas-616M-ja-v1.0-Q8_0.gguf
check_haas "読める最初の版と v1.5" ok 0.20.0 Haas-629M-ja-v1.5-Q8_0.gguf
check_haas "両方を上げた" ok 0.20.3 Haas-629M-ja-v1.5-Q8_0.gguf

(( failures == 0 ))
