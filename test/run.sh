#!/usr/bin/env bash
# Lint and end-to-end tests in plain Docker: an sshd git server, a "host" container with ssh-agent and a test key,
# and a "sandbox" container that shares the agent socket (same uid; ssh-agent refuses other uids). The host runs the
# examples' initialize, which calls the real host/setup.sh; an sbx shim records the arguments of sbx secret set-custom.
# A gh shim answers /meta with the git server's host keys and applies the kit's real --jq expression.
set -uo pipefail
cd "$(dirname "$0")/.." || exit
FRONTEND=docker/sandbox-kit:3@sha256:fcd2684c83ae7b17dd4b757d8ff1ab207908453cd457e013c21cc574fd6e20cd
IMG=kittest-github-enterprise
NET=kt-ghe-net
HOST=gitsrv
KEY=id_ed25519_kittest
temp_dir=$(mktemp -d /tmp/kt.XXXX) && chmod 755 "$temp_dir"
cleanup() {
  docker rm -fv kt-ghe-host kt-ghe-git kt-ghe-sbx >/dev/null 2>&1
  docker network rm "$NET" >/dev/null 2>&1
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

sub() {
  sed -e "s/\${{ kit.args.host }}/$HOST/g; s#\${{ env.fileDir }}#/env#g; s/\${{ env.args.ssh_key }}/$KEY/g" \
    -e "s/\${{ env.args.git_host }}/$HOST/g; s/\${{ env.args.gh_token_command }}/gh auth token -h $HOST/g" \
    -e "s#\.\./sbx-kit-github-enterprise/#/kit/#g"
}
yq '.capabilities[] | select(.type == "com.docker.sandbox/lifecycle@1") | .config.startup[]
  | select(.description | test("^Add the server.s host keys")) | .command' spec.yaml | sub >"$temp_dir/startup.sh"
for example in ghe-com ghe-server; do
  yq '.lifecycle.initialize[] | select(.name == "Set up git over SSH and gh on the host") | .command' "examples/$example/sbxenv.yaml" \
    | sub >"$temp_dir/init-$example.sh"
done
yq '.lifecycle.initialize[] | select(.name | test("^Export the public key")) | .command' examples/several-ssh-keys/sbxenv.yaml | sub >"$temp_dir/keys.sh"
for file in "$temp_dir"/*; do
  if [ ! -s "$file" ] || grep -q '\${{' "$file"; then echo "FAIL extract $(basename "$file")"; exit 1; fi
done
mkdir "$temp_dir/bin" && cat >"$temp_dir/bin/gh" <<'EOF' && chmod 755 "$temp_dir/bin/gh"
#!/bin/sh
[ -z "${GH_FAIL:-}" ] || { echo "HTTP 401: Bad credentials" >&2; exit 1; }
[ "$*" = "api --hostname gitsrv meta --jq $6" ] || { echo "gh shim: unexpected arguments: $*" >&2; exit 2; }
exec jq -r "$6" /t/meta.json
EOF
mkdir "$temp_dir/hostbin" && printf '#!/bin/sh\nprintf "[%%s] " "$@" >/tmp/sbx-args\n' >"$temp_dir/hostbin/sbx" && chmod 755 "$temp_dir/hostbin/sbx"

check shellcheck docker run --rm -v "$PWD:/mnt:ro" -w /mnt koalaman/shellcheck:v0.10.0 host/setup.sh test/run.sh test/e2e-sbx.sh
check lint docker buildx build -q --build-arg BUILDKIT_SYNTAX=$FRONTEND -f spec.yaml --output type=cacheonly .
docker build -q --load -t $IMG test >/dev/null || exit 1

# Runs a command in a fresh "host" container whose workspace has origin $1, with an ssh stub that records its target
# and the sbx shim. Prints the ssh target (or -) and the sbx arguments.
on_host() {
  docker run --rm -e SBX_WORKSPACE=/ws -e SBX_SANDBOX_NAME=kittest-sbx -w /env -v "$temp_dir:/t:ro" -v "$PWD:/kit:ro" "$IMG" sh -c '
    printf "#!/bin/sh\necho \"\$2\" >/tmp/target\n" >/tmp/ssh && chmod +x /tmp/ssh && export PATH=/tmp:/t/hostbin:$PATH
    git init -q /ws && git -C /ws remote add origin "$1" && shift && "$@" || exit
    cat /tmp/target 2>/dev/null || echo -
    cat /tmp/sbx-args' - "$@"
}
url_table() {
  for example in ghe-com ghe-server; do
    while read -r url want; do
      got=$(on_host "$url" sh "/t/init-$example.sh" | head -1)
      echo "$example: $url -> $got"
      [ "$got" = "$want" ] || return 1
    done <<'EOF'
git@h.example.com:o/r.git git@h.example.com
user@h.example.com:o/r.git user@h.example.com
ssh://git@h.example.com/o/r.git git@h.example.com
ssh://git@h.example.com:22/o/r.git git@h.example.com
EOF
  done
}
check 'initialize: origin URL -> user@host (ssh:// port is dropped)' url_table

sbx_args() {
  got=$(on_host "git@$HOST:repo.git" sh "/t/init-$1.sh" | tail -1)
  echo "got:  $got"
  echo "want: $2"
  [ "$got" = "$2 " ]
}
check 'initialize: GHE.com example maps the GH_TOKEN placeholder on host and api.host' sbx_args ghe-com \
  "[secret] [set-custom] [--sandbox] [kittest-sbx] [--host] [$HOST] [--host] [api.$HOST] [--header] [Authorization] [--placeholder] [gho_sbxproxymanaged000000000000000000000] [--command] [gh auth token -h $HOST]"
check 'initialize: GHES example uses GH_ENTERPRISE_TOKEN' sbx_args ghe-server \
  "[secret] [set-custom] [--sandbox] [kittest-sbx] [--host] [$HOST] [--env] [GH_ENTERPRISE_TOKEN] [--header] [Authorization] [--command] [gh auth token -h $HOST]"
no_ssh() {
  out=$(on_host "git@$HOST:repo.git" sh /kit/host/setup.sh "$HOST" --no-ssh --token-command 'op read "op://V/I/t"')
  echo "$out"
  [ "$(echo "$out" | head -1)" = - ] && echo "$out" | grep -qF '[--command] [op read "op://V/I/t"]'
}
check 'setup.sh: --no-ssh skips ssh -T, --token-command stays one argument' no_ssh
bad_args() {
  for args in '' '-x' 'Bad_Host' "$HOST --nope" "$HOST --token-command"; do
    # shellcheck disable=SC2086
    if on_host git@$HOST:repo.git sh /kit/host/setup.sh $args; then echo "accepted: $args"; return 1; fi
  done
}
check 'setup.sh: rejects bad arguments' bad_args

docker network create $NET >/dev/null
docker run -d --name kt-ghe-host --network $NET -e SBX_WORKSPACE=/ws -e SBX_SANDBOX_NAME=kittest-sbx \
  -e SSH_AUTH_SOCK=/agent/sock -e PATH="/t/hostbin:/usr/local/bin:/usr/bin:/bin" -w /env \
  -v /env -v /agent -v "$temp_dir:/t:ro" -v "$PWD:/kit:ro" $IMG sleep infinity >/dev/null
docker exec kt-ghe-host sh -euc "
  install -d -m 700 ~/.ssh && ssh-keygen -q -t ed25519 -N '' -f ~/.ssh/$KEY && cp ~/.ssh/$KEY.pub /env/authorized_keys
  printf 'Host *\n  IdentityFile ~/.ssh/$KEY\n  AddKeysToAgent yes\n' >~/.ssh/config
  ssh-agent -a /agent/sock >/dev/null
  git init -q /ws && git -C /ws remote add origin git@$HOST:repo.git" || exit 1
docker run -d --name kt-ghe-git --network $NET --network-alias $HOST -u 0 --volumes-from kt-ghe-host $IMG sh -c '
  install -o git -m 700 -d /home/git/.ssh && install -o git -m 600 /env/authorized_keys /home/git/.ssh/
  git init -q -b main /tmp/w && git -C /tmp/w -c user.name=t -c user.email=t@t commit -q --allow-empty -m init
  git clone -q --bare /tmp/w /home/git/repo.git && chown -R git /home/git/repo.git
  exec /usr/sbin/sshd -D -e' >/dev/null
docker exec kt-ghe-git sh -c 'cat /etc/ssh/ssh_host_*_key.pub' \
  | jq -R -s '{ssh_keys: split("\n") | map(select(length > 0) | split(" ")[0:2] | join(" "))}' >"$temp_dir/meta.json"

load_key() {
  docker exec kt-ghe-host sh -euc "
    for _ in \$(seq 50); do ssh-keyscan -q $HOST >~/.ssh/known_hosts 2>/dev/null && [ -s ~/.ssh/known_hosts ] && break; sleep 0.1; done
    ! ssh-add -l && sh /t/init-ghe-com.sh && ssh-add -l && cat /tmp/sbx-args && sh /t/keys.sh
    ls -l /env/.sbx/github-enterprise/keys"
}
check 'initialize: setup.sh loads the key into the agent with ssh -T, add-on exports the public key' load_key

docker run -d --name kt-ghe-sbx --network $NET -e SSH_AUTH_SOCK=/agent/sock -e PATH="/t/bin:/usr/local/bin:/usr/bin:/bin" \
  --volumes-from kt-ghe-host $IMG sleep infinity >/dev/null
docker exec -u 0 kt-ghe-sbx sh -c 'mkdir -p /mnt/sbx && ln -s /env/.sbx/github-enterprise /mnt/sbx/github-enterprise'
check 'before startup: host key verification fails' docker exec kt-ghe-sbx sh -c "
  git ls-remote git@$HOST:repo.git 2>&1 | tee /dev/stderr | grep -q 'Host key verification failed'"
check 'startup: gh failure fails the step with the kit message' docker exec -e GH_FAIL=1 kt-ghe-sbx sh -c '
  ! sh /t/startup.sh 2>err; cat err; grep -q "github-enterprise kit: no host keys from gitsrv/meta" err'
check 'startup: known_hosts gets the /meta keys, add-on key installed 600' docker exec kt-ghe-sbx sh -euc "
  sh /t/startup.sh && cat ~/.ssh/known_hosts
  [ \$(grep -c '^$HOST ' ~/.ssh/known_hosts) = \$(jq '.ssh_keys | length' /t/meta.json) ]
  [ \$(stat -c %a ~/.ssh/$KEY) = 600 ] && ! grep -q PRIVATE ~/.ssh/$KEY"
check 'startup: rerun adds no duplicates' docker exec kt-ghe-sbx sh -euc '
  before=$(wc -l <~/.ssh/known_hosts); sh /t/startup.sh
  [ "$(wc -l <~/.ssh/known_hosts)" = "$before" ] && [ -z "$(sort ~/.ssh/known_hosts | uniq -d)" ]'
check 'sandbox: git ls-remote through the agent' docker exec kt-ghe-sbx git ls-remote git@$HOST:repo.git main
check 'sandbox: core.sshCommand -i <public key only> works' docker exec kt-ghe-sbx \
  git -c core.sshCommand="ssh -i ~/.ssh/$KEY -o IdentitiesOnly=yes" ls-remote git@$HOST:repo.git main
check 'sandbox: no private key in ~/.ssh' docker exec kt-ghe-sbx sh -c '! grep -rl PRIVATE ~/.ssh'

exit $failed
