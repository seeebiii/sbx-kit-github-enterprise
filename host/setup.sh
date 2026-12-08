#!/bin/sh
# Host side of the github-enterprise kit. Run it from lifecycle.initialize in sbxenv.yaml:
#   sh path/to/sbx-kit-github-enterprise/host/setup.sh <host> [--server] [--token-command "<cmd>"] [--no-ssh]
# It logs in to <host> once with ssh -T as the user of the workspace's origin, so that ssh with AddKeysToAgent loads
# your key into the agent sbx forwards (--no-ssh skips this). Then it stores the token for gh in sbx's proxy for this
# sandbox only. --server is for GitHub Enterprise Server; without it the host is on GHE.com.
set -eu
usage() { echo 'usage: setup.sh <host> [--server] [--token-command "<cmd>"] [--no-ssh]' >&2; exit 2; }
[ $# -ge 1 ] || usage
host=$1
shift
case $host in '' | -* | *[!a-z0-9.-]*) usage ;; esac
server=''
ssh_login=yes
token_command="gh auth token -h $host"
while [ $# -gt 0 ]; do
  case $1 in
    --server) server=yes ;;
    --no-ssh) ssh_login='' ;;
    --token-command) [ $# -ge 2 ] || usage; token_command=$2; shift ;;
    *) usage ;;
  esac
  shift
done

if [ -n "$ssh_login" ]; then
  origin=$(git -C "$SBX_WORKSPACE" remote get-url origin)
  target=$(echo "$origin" | sed -E 's#^ssh://##; s#[:/].*##')
  # GitHub opens no shell, so ssh -T exits 1 even when the login works.
  ssh -T "$target" >/dev/null 2>&1 || true
fi

if [ -n "$server" ]; then
  # gh reads GH_ENTERPRISE_TOKEN for this host; sbx sets it to a placeholder that its proxy swaps for the token.
  sbx secret set-custom --sandbox "$SBX_SANDBOX_NAME" --host "$host" --env GH_ENTERPRISE_TOKEN \
    --header Authorization --command "$token_command"
else
  # gh sends GH_TOKEN to *.ghe.com too, and sbx sets GH_TOKEN to this placeholder.
  sbx secret set-custom --sandbox "$SBX_SANDBOX_NAME" --host "$host" --host "api.$host" \
    --header Authorization --placeholder gho_sbxproxymanaged000000000000000000000 --command "$token_command"
fi
