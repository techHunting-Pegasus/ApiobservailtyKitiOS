#!/bin/bash
# lab/run.sh <net|app|sim>
set -u
LAB="$(cd "$(dirname "$0")" && pwd)"; REPO="$(dirname "$LAB")"; W="$(mktemp -d)"; cd "$W"
cp -R "$REPO/APIObservabilityKit" now; cp -R now trial; python3 "$LAB/URLProtocolV2.py" trial || exit 1
cat "$REPO/Tests/Support/DeviceInfo.swift" > Device.swift
printf 'extension APIObservabilityDeviceInfo { static let modelIdentifier = "test"; static let deviceName = "test" }\n' >> Device.swift
rm -rf now/Device trial/Device
SDK=""; TARGET=(); RUN=()
if [ "$1" = sim ]; then
  ID=$(xcrun simctl list devices available -j | python3 -c 'import json,sys; print([d["udid"] for r in json.load(sys.stdin)["devices"].values() for d in r if "iPhone" in d["name"]][-1])')
  xcrun simctl boot "$ID"; xcrun simctl bootstatus "$ID" >/dev/null; xcrun simctl list devices booted | grep iPhone; xcrun simctl list runtimes | tail -3
  SDK="-sdk iphonesimulator"; TARGET=(-target "$(uname -m)-apple-ios17.6-simulator"); RUN=(xcrun simctl spawn booted)
fi
MAIN=NetLab; [ "$1" = app ] && MAIN=AppLab
for v in now trial; do
  FILES=$(find $v -name '*.swift'); FLAGS=(-O -swift-version 5 -parse-as-library); [ $v = trial ] && FLAGS+=(-D TRIAL)
  # -Onone for the app lab: the optimizer would turn the endless recursion into a loop.
  [ $MAIN = AppLab ] && FLAGS[0]=-Onone
  if [ "$1" = sim ]; then FILES=$(find $v -name '*.swift' | grep -Ev 'Player/|Performance/|APIAnalytics.swift|ScreenTracking|EventStore'); fi
  xcrun $SDK swiftc "${FLAGS[@]}" ${TARGET[@]+"${TARGET[@]}"} $FILES Device.swift "$LAB/$MAIN.swift" -o lab-$v 2>&1 | grep -E 'error' ; [ -f lab-$v ] || exit 1
done
openssl req -x509 -newkey rsa:2048 -nodes -keyout k.pem -out c.pem -days 90 -subj /CN=127.0.0.1 -addext "subjectAltName=IP:127.0.0.1" 2>/dev/null
serve() { [ -n "${SRV:-}" ] && kill $SRV; python3 "$LAB/server.py" c.pem k.pem > ports & SRV=$!; sleep 1; read -r H S < ports; }
# go <title> <binary> <env...> -- <args>
go() {
  local title="$1" bin="$2"; shift 2; local e=() ; while [ "$1" != -- ]; do e+=("$1"); shift; done; shift
  rm -rf home tmp; mkdir -p home tmp
  echo "=== $title"
  if [ ${#RUN[@]} -gt 0 ]; then
    local s=(); for x in ${e[@]+"${e[@]}"}; do s+=("SIMCTL_CHILD_$x"); done
    env ${s[@]+"${s[@]}"} perl -e 'alarm 150; exec @ARGV' "${RUN[@]}" "$W/$bin" "$@" 2>&1 >/dev/null | grep -aE '^R\||sender:|Fatal' | cut -c1-230
  else
    env CFFIXED_USER_HOME="$W/home" TMPDIR="$W/tmp/" ${e[@]+"${e[@]}"} perl -e 'alarm 150; exec @ARGV' "./$bin" "$@" 2>&1 >/dev/null | grep -aE '^R\||sender:|Fatal' | cut -c1-230
  fi
}
if [ "$1" = net ] || [ "$1" = sim ]; then
  CASES="cookies login certificate redirect post307 cache"
  for c in $CASES connections; do
    serve; go "$c | without SDK" lab-now -- none http://127.0.0.1:$H https://127.0.0.1:$S $c
    serve; go "$c | SDK today" lab-now -- sdk http://127.0.0.1:$H https://127.0.0.1:$S $c
    serve; go "$c | trial, direct" lab-trial CHALLENGE=direct -- sdk http://127.0.0.1:$H https://127.0.0.1:$S $c
    case $c in cookies|cache) serve; go "$c | trial, simple .default" lab-trial FORWARD=default -- sdk http://127.0.0.1:$H https://127.0.0.1:$S $c;; esac
    case $c in login|certificate) serve; go "$c | trial, client challenge" lab-trial CHALLENGE=client -- sdk http://127.0.0.1:$H https://127.0.0.1:$S $c;; esac
  done
  for b in now trial; do serve; go "misc | $b" lab-$b CHALLENGE=direct -- sdk http://127.0.0.1:$H https://127.0.0.1:$S misc; done
fi
if [ "$1" = net ]; then
  serve; go "delay | without SDK" lab-now -- none http://127.0.0.1:$H x delay
  for b in now trial; do for c in 1 0; do serve; go "delay | $b console=$c" lab-$b CONSOLE=$c -- sdk http://127.0.0.1:$H x delay; done; done
  serve; go "fullbody default" lab-now -- sdk http://127.0.0.1:$H x fullbody
  serve; go "fullbody 100 MB" lab-now MAX_BODY=100000000 -- sdk http://127.0.0.1:$H x fullbody
  serve; go "tempfiles now" lab-now -- sdk http://127.0.0.1:$H x tempfiles
  env CFFIXED_USER_HOME="$W/home" TMPDIR="$W/tmp/" ./lab-now sdk http://127.0.0.1:$H x hold >/dev/null 2>&1 & sleep 2; kill -9 $!; ls -l tmp
  env CFFIXED_USER_HOME="$W/home" TMPDIR="$W/tmp/" ./lab-now sdk http://127.0.0.1:$H x leftover 2>&1 >/dev/null | grep '^R'
  hdiutil create -size 4m -fs HFS+ -volname fulldisk full.dmg >/dev/null; hdiutil attach full.dmg >/dev/null; df -h /Volumes/fulldisk | tail -1
  for v in "none now" "sdk now" "sdk trial"; do set -- $v; serve
    echo "=== disk full | $1 $2"; env CFFIXED_USER_HOME="$W/home" TMPDIR=/Volumes/fulldisk/ ./lab-$2 $1 http://127.0.0.1:$H x disk 2>&1 >/dev/null | grep '^R'; done
  hdiutil detach /Volumes/fulldisk >/dev/null
elif [ "$1" = app ]; then
  for b in now trial; do
    serve; go "nan | $b" lab-$b -- nan http://127.0.0.1:$H
    go "store | $b" lab-$b -- store x; go "wait | $b" lab-$b -- wait x
    for t in main thread; do
      echo "=== overflow $t | $b"; rm -rf tmp; mkdir tmp
      env TMPDIR="$W/tmp/" ./lab-$b overflow-$t x >/dev/null 2>&1; echo "exit $?"
      env TMPDIR="$W/tmp/" ./lab-$b overflow-read "stack overflow on $t" 2>&1 | grep '^R'
    done
    echo "=== freeze + kill | $b"; rm -rf home; mkdir home
    env CFFIXED_USER_HOME="$W/home" ./lab-$b freeze 20 >/dev/null 2>&1 & P=$!; sleep 8; kill -9 $P; wait $P 2>/dev/null
    env CFFIXED_USER_HOME="$W/home" ./lab-$b freeze-read "frozen 5 s, then killed" 2>&1 | grep '^R'
    rm -rf home; mkdir home; env CFFIXED_USER_HOME="$W/home" ./lab-$b freeze 4 >/dev/null 2>&1
    env CFFIXED_USER_HOME="$W/home" ./lab-$b freeze-read "frozen 4 s, then fine again" 2>&1 | grep '^R'
  done
fi
kill $SRV 2>/dev/null; exit 0
