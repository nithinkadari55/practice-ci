#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C
umask 077
step=${1:-}
case $step in fetch | stage | seal) ;; *) exit 2 ;; esac
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
q=$RUNNER_TEMP/quiet
b=$q/bundle
n='?'
mkdir -p "$b"
log=$b/$step.log
if [ "$step" = seal ]; then log=$q/seal.log; fi
exec 3>&1 >>"$log" 2>&1
os=$(uname -s)
ssl=openssl
if [ "$os" = Darwin ]; then
  ssl=/opt/homebrew/opt/openssl@3/bin/openssl
  export COPYFILE_DISABLE=1
fi

report() {
  code=$?
  trap - EXIT
  for v in GITHUB_ENV GITHUB_OUTPUT GITHUB_PATH GITHUB_STATE GITHUB_STEP_SUMMARY; do
    if [ -n "${!v:-}" ]; then : >"${!v}"; fi
  done
  if [ "$code" -ne 0 ]; then
    echo "stage $n: failed" >&3
    exit 1
  fi
  if [ "$step" = stage ]; then echo "stage $n: ok" >&3; fi
}
trap report EXIT

inputs() {
  REF=$(jq -er .inputs.ref "$GITHUB_EVENT_PATH")
  STAGE=$(jq -er .inputs.stage "$GITHUB_EVENT_PATH")
  export REF STAGE
  [[ $STAGE =~ ^[0-9]{1,2}$ ]]
  n=$STAGE
  [[ $REF =~ ^[A-Za-z0-9][A-Za-z0-9._/-]{0,99}$ ]]
  git check-ref-format "refs/heads/$REF"
}

fetch() {
  "$ssl" x509 -in "$here/cert.pem" -noout -checkend 0
  [ -n "${SRC_TOKEN:-}" ]
  [[ ${SRC_URL:-} =~ ^https://[A-Za-z0-9.-]+/[A-Za-z0-9._/-]+$ ]]
  printf '%s\n' '#!/bin/sh' 'case $1 in Username*) echo x-access-token ;; *) printf "%s\n" "$SRC_TOKEN" ;; esac' >"$q/ask"
  chmod 700 "$q/ask"
  export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_TERMINAL_PROMPT=0
  git init -q "$q/src"
  GIT_ASKPASS="$q/ask" git -C "$q/src" -c credential.helper= -c http.followRedirects=false \
    fetch -q --depth 1 --no-tags -- "$SRC_URL" "$REF"
  unset SRC_TOKEN SRC_URL
  rm "$q/ask"
  git -C "$q/src" checkout -q --detach FETCH_HEAD
  git -C "$q/src" rev-parse HEAD
  rm -rf "$q/src/.git"
}

asstage() {
  sudo launchctl asuser "$uid" sudo -u stage "$@"
}

mac() {
  echo "image ${ImageVersion:-unknown}"
  h=/Users/stage
  j=/private/var/root/stage
  d=/Library/LaunchDaemons/stage.plist
  chmod 700 "$HOME"
  sudo sysadminctl -addUser stage -password "$("$ssl" rand -hex 32)" -home "$h" -shell /bin/bash
  sudo createhomedir -c -u stage
  sudo dseditgroup -o edit -a stage -t user _developer
  uid=$(id -u stage)
  sudo launchctl bootstrap "user/$uid" || true
  [ "$(asstage launchctl manageruid)" = "$uid" ]
  if asstage id -Gn | tr ' ' '\n' | grep -qx -e admin -e wheel; then return 1; fi
  if asstage sudo -n true; then return 1; fi
  if asstage test -x "$HOME"; then return 1; fi
  if asstage test -r /etc/kcpassword; then return 1; fi
  sudo mv "$q/src" "$h/src"
  sudo mkdir "$h/out"
  sudo chown -hR stage: "$h/src" "$h/out"
  sudo chmod 700 "$h"
  sudo mkdir "$j"
  sudo tee "$j/job" >/dev/null <<EOF
cd "$h" || exit 1
result=0
[ "\$(launchctl asuser "$uid" sudo -u stage launchctl manageruid)" = "$uid" ] &&
  launchctl asuser "$uid" sudo -u stage env -i HOME="$h" USER=stage LOGNAME=stage \\
    PATH=/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin LANG=en_US.UTF-8 CI=true \\
    /usr/bin/perl -e 'alarm shift; exec @ARGV; exit 127' 2700 /bin/bash "$h/src/ci/run" "$STAGE" "$h/out" </dev/null || result=\$?
echo "\$result" >"$j/part"
mv "$j/part" "$j/code"
EOF
  sudo tee "$d" >/dev/null <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>stage</string>
  <key>ProgramArguments</key><array><string>/bin/bash</string><string>$j/job</string></array>
  <key>RunAtLoad</key><true/>
  <key>SessionCreate</key><true/>
  <key>ProcessType</key><string>Interactive</string>
  <key>StandardOutPath</key><string>$j/log</string>
  <key>StandardErrorPath</key><string>$j/log</string>
</dict>
</plist>
EOF
  sudo launchctl bootstrap system "$d"
  result=124
  for _ in $(seq 560); do
    if sudo test -e "$j/code"; then
      result=$(sudo cat "$j/code")
      break
    fi
    sleep 5
  done
  sudo launchctl bootout system/stage || true
  sudo launchctl bootout "user/$uid" || true
  sudo crontab -u stage -r || true
  for _ in $(seq 20); do
    sudo pkill -KILL -u stage || true
    sudo pkill -KILL -U stage || true
    sleep 1
    if ! pgrep -u stage && ! pgrep -U stage; then break; fi
  done
  sudo cat "$j/log" || true
  echo "exit $result"
  if pgrep -u stage || pgrep -U stage; then result=1; fi
  sudo cp -RPX "$h/out" "$b/out"
  sudo chown -hR "$(id -u)" "$b/out"
  chmod -R u+rwX "$b/out"
  return "$result"
}

stage() {
  if [ "$os" = Darwin ]; then
    mac
    return
  fi
  echo "image ${ImageVersion:-unknown}"
  t=$(mktemp -d)
  h=$t/home
  chmod 711 "$t"
  sudo useradd -m -d "$h" stage
  if getent group kvm; then sudo usermod -aG kvm stage; fi
  sudo mv "$q/src" "$h/src"
  sudo mkdir "$h/out"
  sudo chown -hR stage: "$h/src" "$h/out"
  cd "$t"
  result=0
  sudo -u stage env -i HOME="$h" PATH="$h/.cargo/bin:/usr/local/bin:/usr/bin:/bin" LANG=C.UTF-8 CI=true \
    timeout -k 30 45m bash "$h/src/ci/run" "$STAGE" "$h/out" 3>&- </dev/null || result=$?
  sudo pkill -KILL -u stage || true
  echo "exit $result"
  sudo cp -RP "$h/out" "$b/out"
  sudo chown -hR "$(id -u)" "$b/out"
  return "$result"
}

seal() {
  rm -f "$q/part" "$q/result.cms"
  tar -C "$q" -czf - bundle | "$ssl" cms -encrypt -binary -aes-256-gcm -outform DER -out "$q/part" \
    -recip "$here/cert.pem" -keyopt rsa_padding_mode:oaep -keyopt rsa_oaep_md:sha256
  mv "$q/part" "$q/result.cms"
}

if [ "$step" != seal ]; then inputs; fi
"$step"
