# sbx-kit-github-enterprise

A [Docker Sandboxes](https://docs.docker.com/ai/sandboxes/) (sbx) kit for `git` over SSH and the
[GitHub CLI](https://cli.github.com/) `gh` against GitHub Enterprise: Enterprise Cloud with data residency
(`<name>.ghe.com`) or Enterprise Server on your own host. Only public keys and a token placeholder enter the sandbox.

## Why

sbx covers github.com out of the box: it forwards your SSH agent, has a built-in `github` secret for gh, and Docker's
[`sbx/github-ssh`](https://hub.docker.com/r/sbx/github-ssh) kit adds GitHub's host keys. On GitHub Enterprise, the
same setup runs into these problems:

- On Enterprise Cloud, `gh` fails with `401 Bad credentials`. sbx sets `GH_TOKEN` to a placeholder and swaps it for a
  real token only on github.com, but gh sends `GH_TOKEN` to `*.ghe.com` as well. The
  [GHE.com example](examples/ghe-com/sbxenv.yaml) maps that placeholder to your token on your server.
- On Enterprise Server, `gh` has no token at all. The [GHES example](examples/ghe-server/sbxenv.yaml) gives it a
  placeholder in `GH_ENTERPRISE_TOKEN`.
- `git` over SSH stops at "Host key verification failed", because the sandbox doesn't know your server's host keys.
  The kit fetches them from the server's `/meta` API over HTTPS when the sandbox starts.

The kit also sets `GH_HOST` to your server, allows the server in the network policy, and asks sbx to let the forwarded
agent log in only to that server (see [Security](#security)).

Docker tracks GHE.com support in [docker/sbx-releases#39](https://github.com/docker/sbx-releases/issues/39). Once sbx
ships it, the token part of this kit may no longer be needed.

## How it works

| Where | What |
|---|---|
| Host, on every `sbx env run` | `lifecycle.initialize` in your own `sbxenv.yaml` has to load your SSH key into the agent sbx forwards (one `ssh -T` login to the server does that) and store your token in sbx's proxy for this sandbox with `sbx secret set-custom`. [Setup](#setup) shows how. |
| Sandbox start | The kit sets `GH_HOST`, runs `gh api meta` and adds the server's SSH host keys to `~/.ssh/known_hosts`. |
| Crosses into the sandbox | A token placeholder, and with the several-keys add-on your public keys |
| Stays on the host | Your private keys (in the agent) and your GitHub token (the proxy adds it to requests) |

## Use cases

Pick the example for your server and copy its parts into your `sbxenv.yaml`.

| Your origin | Example |
|---|---|
| GitHub Enterprise Cloud, `<name>.ghe.com` | [`examples/ghe-com`](examples/ghe-com/sbxenv.yaml) |
| GitHub Enterprise Server, your own host (untested) | [`examples/ghe-server`](examples/ghe-server/sbxenv.yaml) |
| Add-on: the repository picks one of several SSH keys with `core.sshCommand 'ssh -i …'` | [`examples/several-ssh-keys`](examples/several-ssh-keys/sbxenv.yaml) |

The GHES example follows GitHub's documentation for Enterprise Server but has not been tested against a real server.
If you use it, please report whether it works.

The add-on goes in a second file, which sbx merges after the first:
`sbx env run examples/ghe-com/sbxenv.yaml examples/several-ssh-keys/sbxenv.yaml .`
It copies the public key to `.sbx/github-enterprise/keys/` next to the file and mounts that folder read-only at
`/mnt/sbx/github-enterprise`, where the kit looks for it. The other examples need no mount. This kit keeps no
host-only files, so unlike the other kits it has no `.sbx/host/github-enterprise/` folder.

`gh_token_command` can be any host command that prints a token. The default, `gh auth token -h <server>`, hands over
your own login with all its rights. We recommend a
[fine-grained token](https://docs.github.com/en/authentication/keeping-your-account-and-data-secure/managing-your-personal-access-tokens#creating-a-fine-grained-personal-access-token)
limited to the repository and the permissions the agent needs, stored for example in
[1Password](https://developer.1password.com/docs/cli/) and read with `gh_token_command: op read op://Vault/Item/token`.

## Setup

Clone the kit next to your project, so the paths below find its helper script as
`../sbx-kit-github-enterprise/host/setup.sh`:

```sh
git clone https://github.com/seeebiii/sbx-kit-github-enterprise.git
```

We recommend the helper script only to keep your `sbxenv.yaml` small and simple. A clone is the easiest way to get it
and to track updates. You can also copy the script's content into a script file of your own without cloning the
repository, or put the commands into `sbxenv.yaml` (see [Without the script](#without-the-script)).

Your `sbxenv.yaml` in the project then uses the clone as kit source and runs the helper script in one `initialize`
step. `initialize` runs in the folder of the `sbxenv.yaml`:

```yaml
kits:
  - source: ../sbx-kit-github-enterprise
    args:
      host: example.ghe.com
lifecycle:
  initialize:
    - name: Set up git over SSH and gh on the host
      command: sh ../sbx-kit-github-enterprise/host/setup.sh example.ghe.com
```

The script is short; read it before you run it. Its arguments:

| Argument | Meaning |
|---|---|
| `<host>` | The server, the same as the kit's `host` |
| `--server` | GitHub Enterprise Server: the token goes to `GH_ENTERPRISE_TOKEN`. Without it, the host is on GHE.com. |
| `--token-command "<cmd>"` | Host command that prints the token. Default: `gh auth token -h <host>` |
| `--no-ssh` | Skip the `ssh -T` login, e.g. with [sbx-kit-scoped-ssh-agent](#works-with) |

## Without the script

You can also let sbx fetch the kit, pinned to a release. Then the script is not on your disk, and `initialize` runs
the same commands inline:

```yaml
kits:
  - source: git+https://github.com/seeebiii/sbx-kit-github-enterprise?ref=v1.0.0
    args:
      host: "${{ env.args.git_host }}"
lifecycle:
  initialize:
    - name: Load the SSH key into the agent
      command: ssh -T "$(git -C "$SBX_WORKSPACE" remote get-url origin | sed -E 's#^ssh://##; s#[:/].*##')" >/dev/null 2>&1 || true
    - name: Let gh in the sandbox use the host's token for this server
      command: >-
        sbx secret set-custom --sandbox "$SBX_SANDBOX_NAME"
        --host ${{ env.args.git_host }} --host api.${{ env.args.git_host }}
        --header Authorization --placeholder gho_sbxproxymanaged000000000000000000000
        --command "${{ env.args.gh_token_command }}"
```

On GitHub Enterprise Server, the second command is:

```sh
sbx secret set-custom --sandbox "$SBX_SANDBOX_NAME" --host ${{ env.args.git_host }} --env GH_ENTERPRISE_TOKEN \
  --header Authorization --command "${{ env.args.gh_token_command }}"
```

GitHub opens no shell, so `ssh -T` exits with 1 even when the login works; `|| true` keeps `initialize` going.

## Requirements

- Host: macOS or Linux. Windows is not tested.
- Host tools: [sbx](https://docs.docker.com/ai/sandboxes/install/) 0.55 or later, `git`, OpenSSH, and
  [`gh`](https://cli.github.com/) logged in to the server (or another token source).
- `~/.ssh/config` sets `AddKeysToAgent yes`, so the login in `initialize` loads your key into the agent sbx forwards.
  That login can't ask for a passphrase, so on macOS also set `UseKeychain yes`. Otherwise run `ssh-add <key>` after
  each reboot.
- Sandbox image: `git`, `ssh`, `gh`.

## Kit arguments

| Argument | Meaning |
|---|---|
| `host` | GitHub Enterprise server of the repository's origin; also set as `GH_HOST` in the sandbox |

## Check that it works

In the sandbox:

```sh
ssh-add -l               # lists your key
ssh -T git@"$GH_HOST"    # greets you (GHE.com: use the user name of your origin URL)
git fetch
gh auth status
```

## Troubleshooting

- `ssh-add -l` in the sandbox says `communication with agent failed`, though it lists keys on the host: check
  `sbx settings get ssh.agentSocketPath`. A launchd path there (`/var/run/com.apple.launchd.…`) is gone after a
  reboot. Run `sbx settings unset ssh.agentSocketPath` and `sbx daemon restart`.
- `Host key verification failed`: the kit couldn't fetch the host keys. `/var/log/sbx-kit-startup.log` in the sandbox
  says why; usually the token secret is missing or `gh_token_command` failed.

## Security

- The kit uses sbx's standard SSH agent forwarding. sbx forwards the same agent to every sandbox, so every sandbox can
  list all keys loaded in it (`ssh-add -l`) and sign with each of them. Load only the keys the sandboxes need. For one
  agent per sandbox with only its own keys, use [sbx-kit-scoped-ssh-agent](#works-with).
- The kit asks sbx to let the forwarded agent log in only to `host`. sbx merges the agent requests of all kits in the
  sandbox, and the broadest one wins. The `claude` agent asks for the unrestricted agent. So with `agent: claude` and
  sbx's standard forwarding, the sandbox can log in to any server with every key loaded in your host's agent, not only
  to `host`. To avoid that, do one of these:
  - Use [sbx-kit-scoped-ssh-agent](https://github.com/seeebiii/sbx-kit-scoped-ssh-agent) and turn off sbx's forwarding.
    The sandbox then gets only the keys of its own setup.
  - Keep only the key this sandbox needs in your host's agent: `ssh-add -D`, then `ssh-add <key>`.
  - Use `agent: shell`. With it, the restriction holds.

  `./test/e2e-sbx.sh --restriction` shows whether your sbx and agent widen the restriction.
- The token can do whatever its owner can on that server, including through the API. Protect the default branch.
- The GHE.com setup relies on the placeholder sbx sets in `GH_TOKEN` (`gho_sbxproxymanaged000…`). If a future sbx
  changes it, gh in the sandbox gets `401 Bad credentials`.
- The network policy allows `api.<host>`, which GitHub Enterprise Server doesn't use (its API is `/api/v3` on `host`).

## Works with

- [sbx-kit-scoped-ssh-agent](https://github.com/seeebiii/sbx-kit-scoped-ssh-agent) gives each sandbox its own SSH agent
  with only the keys you choose. Run `host/setup.sh` with `--no-ssh` then, so it doesn't load your key into the
  standard agent.
- [sbx-kit-gpg-agent](https://github.com/seeebiii/sbx-kit-gpg-agent) lets git in the sandbox sign commits with your
  GPG key.

## Alternatives

- For github.com, use sbx's built-in `github` secret and agent forwarding, plus Docker's
  [`sbx/github-ssh`](https://hub.docker.com/r/sbx/github-ssh) kit. See
  [Git workflows](https://docs.docker.com/ai/sandboxes/workflows/git/). `sbx/github-ssh` requires sbx's agent
  forwarding. If you turned it off, for example for
  [`sbx-kit-scoped-ssh-agent`](https://github.com/seeebiii/sbx-kit-scoped-ssh-agent), use this kit with
  `host: github.com` for the host keys and keep the built-in `github` secret for gh.
- For GitLab, use Docker's [`sbx/gitlab-ssh`](https://hub.docker.com/r/sbx/gitlab-ssh) kit.

## Tests

`./test/run.sh` runs in CI and locally. It needs Docker with buildx and
[yq](https://github.com/mikefarah/yq). It runs shellcheck on the scripts, lints `spec.yaml` with the kit frontend
(`docker/sandbox-kit:3`, pinned by digest), then runs end-to-end tests in plain Docker with the real commands from
`spec.yaml`, the examples and `host/setup.sh`: an sshd git server, a "host" container with ssh-agent and a test key,
and a "sandbox" container that uses the same agent. An `sbx` shim records the arguments of `sbx secret set-custom`. A
`gh` shim answers `/meta` with the git server's host keys and applies the kit's own `--jq` expression. It checks how
the script turns origin URLs into `user@host` (an `ssh://` URL loses its port), the `sbx secret set-custom` flags for
GHE.com and GHES, `--no-ssh` and `--token-command`, that bad arguments fail, that `ssh -T` loads the key into the
agent, the host keys in `known_hosts` (no duplicates on a rerun, a clear error when gh fails), the public key from the
several-keys add-on, and `git ls-remote` with and without `core.sshCommand 'ssh -i ...'`.

`./test/e2e-sbx.sh` runs locally only and skips without sbx. It reads only from your server: `ssh -T`,
`git ls-remote`, `gh api user` and `gh api meta`.

```sh
GHE_REPO_URL=git@example.ghe.com:org/repo.git ./test/e2e-sbx.sh
GHE_REPO_URL=git@example.ghe.com:org/repo.git ./test/e2e-sbx.sh --restriction
```

It creates a sandbox with agent `shell` from the GHE.com example, whose `initialize` runs `host/setup.sh`, and checks
the startup log, `known_hosts`, `ssh -T`, `git ls-remote` and `gh`. With `--restriction` it also adds a throwaway key
to your agent for 10 minutes, starts an sshd on `127.0.0.1:19878` that accepts it, and expects the sandbox's login
there to fail, for agent `shell` and agent `claude`. The key and the sandboxes are removed afterwards.

Set `VERBOSE=1` to see the output of passing checks.

## License

[MIT](LICENSE)
