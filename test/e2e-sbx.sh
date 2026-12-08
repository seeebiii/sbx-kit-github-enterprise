#!/usr/bin/env bash
# Local end-to-end test in real sandboxes, read-only against a GitHub Enterprise server:
#   GHE_REPO_URL=git@example.ghe.com:org/repo.git ./test/e2e-sbx.sh [--restriction]
# Needs ssh access to that repository, gh logged in to the server and sbx. --restriction (or TEST_AGENT_RESTRICTION=1)
# also checks that the forwarded agent signs only for the server: it adds a throwaway key to $SSH_AUTH_SOCK for
# 10 minutes, starts an sshd on 127.0.0.1:19878 that accepts it, and expects the sandbox's login there to fail.
# It runs for agent shell and agent claude.
set -uo pipefail
command -v sbx >/dev/null || { echo "SKIP sbx not installed"; exit 0; }
[ -n "${GHE_REPO_URL:-}" ] || { echo "SKIP set GHE_REPO_URL to an SSH clone URL on a GitHub Enterprise server"; exit 0; }
[ "${1:-}" = --restriction ] && TEST_AGENT_RESTRICTION=1
cd "$(dirname "$0")/.." || exit
KIT=$(pwd -P)
IMG=kittest-github-enterprise
PORT=19878
TARGET=$(echo "$GHE_REPO_URL" | sed -E 's#^ssh://##; s#[:/].*##')
GHOST=${TARGET#*@}
temp_dir=$(cd "$(mktemp -d /tmp/kt.XXXX)" && pwd -P)
cleanup() {
  for agent_file in "$temp_dir"/agent-*.yaml; do
    [ ! -e "$agent_file" ] || sbx env rm --force --name "kittest-ghe-$(basename "$agent_file" .yaml)-$$" \
      "$temp_dir/ws/sbxenv.yaml" "$agent_file" >/dev/null 2>&1
  done
  [ ! -e "$temp_dir/key.pub" ] || ssh-add -d "$temp_dir/key.pub" >/dev/null 2>&1
  docker rm -f kt-ghe-sshd >/dev/null 2>&1
  docker rmi -f "$IMG" >/dev/null 2>&1
  rm -rf "$temp_dir"
}
trap cleanup EXIT
failed=0
check() {
  if "${@:2}" >"$temp_dir/log" 2>&1; then
    echo "PASS $1"
    [ -z "${VERBOSE:-}" ] || sed 's/^/  /' "$temp_dir/log"
  else
    echo "FAIL $1"
    sed 's/^/  /' "$temp_dir/log"
    failed=1
  fi
}

git init -q "$temp_dir/ws" && git -C "$temp_dir/ws" remote add origin "$GHE_REPO_URL"
sed "s#\.\./sbx-kit-github-enterprise#$KIT#g" examples/ghe-com/sbxenv.yaml >"$temp_dir/ws/sbxenv.yaml"
gh api --hostname "$GHOST" meta --jq '.ssh_keys[]' >"$temp_dir/meta" || exit 1

if [ -n "${TEST_AGENT_RESTRICTION:-}" ]; then
  ssh-keygen -q -t ed25519 -N '' -C kittest -f "$temp_dir/key" && ssh-add -q -t 600 "$temp_dir/key" || exit 1
  docker build -q --load -t $IMG test >/dev/null || exit 1
  docker run -d --name kt-ghe-sshd -u 0 -p 127.0.0.1:$PORT:22 -v "$temp_dir/key.pub:/key.pub:ro" $IMG sh -c '
    useradd -m test && install -d -o test -m 700 /home/test/.ssh && install -o test -m 600 /key.pub /home/test/.ssh/authorized_keys
    exec /usr/sbin/sshd -D -e' >/dev/null
  sleep 1
  check 'restriction: the host itself logs in to the test sshd with the test key' \
    ssh -F /dev/null -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -p $PORT test@127.0.0.1 echo logged in
fi

known_hosts_ok() {
  sbx exec "$name" sh -c 'cat ~/.ssh/known_hosts' >"$temp_dir/kh" || return 1
  while read -r host_key; do
    grep -qxF "$GHOST $host_key" "$temp_dir/kh" || { echo "missing: $host_key"; return 1; }
  done <"$temp_dir/meta"
}
greets() { sbx exec "$name" ssh -T "$1" 2>&1 | tee "$temp_dir/out"; grep -q 'successfully authenticated' "$temp_dir/out"; }

for agent in shell ${TEST_AGENT_RESTRICTION:+claude}; do
  name=kittest-ghe-agent-$agent-$$
  env=("$temp_dir/ws/sbxenv.yaml" "$temp_dir/agent-$agent.yaml")
  printf 'schemaVersion: "1"\nagent: %s\n' "$agent" >"$temp_dir/agent-$agent.yaml"
  check "$agent: sbx env run with the ghe-com example" sbx env run --detach --force --name "$name" \
    --env-arg git_host="$GHOST" --env-arg gh_token_command="gh auth token -h $GHOST" "${env[@]}"
  check "$agent: every startup step ok" sbx exec "$name" sh -c 'log=/var/log/sbx-kit-startup.log; cat $log
    [ "$(grep -c "^ok " $log)" = "$(grep -c "^> " $log)" ]'
  check "$agent: known_hosts has the /meta keys" known_hosts_ok
  check "$agent: ssh -T greets" greets "$TARGET"
  check "$agent: git ls-remote origin HEAD" sbx exec -w "$temp_dir/ws" "$name" git ls-remote origin HEAD
  check "$agent: gh api user" sbx exec "$name" gh api user --jq .login
  if [ -n "${TEST_AGENT_RESTRICTION:-}" ]; then
    check "$agent: restriction: the sandbox cannot log in to another host with the agent" \
      sbx exec -e PORT=$PORT "$name" sh -c 'ssh-add -l
        out=$(ssh -v -F /dev/null -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
          -p "$PORT" test@host.docker.internal echo logged in 2>&1); rc=$?
        echo "$out" | grep -iE "logged in|offering|agent|denied|refused|sign_and_send|exit status"
        [ $rc -ne 0 ] && ! echo "$out" | grep -qx "logged in"'
    check "$agent: restriction: ssh -T to the server still greets" greets "$TARGET"
  fi
  sbx env rm --force --name "$name" "${env[@]}" >/dev/null 2>&1
  rm "$temp_dir/agent-$agent.yaml"
done
exit $failed
