# pesque

[English](README.md) | [Português (BR)](README.pt-BR.md)

![CI](https://github.com/zeeetech/pesque/actions/workflows/ci.yml/badge.svg)
![License: WTFPL](https://img.shields.io/badge/license-WTFPL-blue.svg)
![Elixir](https://img.shields.io/badge/elixir-1.20%20%7C%20OTP%2029-purple.svg)

An ATProto Personal Data Server in Elixir with account creation, OAuth (PAR,
PKCE, DPoP), legacy sessions, signed repositories, public reads, blobs, and a firehose.

The name sounds like PDS and means “go fish” in Portuguese.

State is one SQLite database and a blob directory; there is no cluster. Pesque
fits a few accounts or a small community, not aggressive multi-tenant hosting.
There is no admin UI or setup wizard; bring your own TLS proxy or enable the
opt-in Caddy profile in Docker Compose.

## Deploy

### Docker Compose

Download the [latest release](https://github.com/zeeetech/pesque/releases/latest)
with its `SHA256SUMS` file, verify it, then start the server:

```bash
sha256sum -c SHA256SUMS
tar -xzf pesque-compose-<version>.tar.gz && cd pesque
./pesque init
$EDITOR pesque.conf                  # set the public hostname and URL scheme
docker compose up --detach --wait
./pesque account create --handle pds.example.com --email alice@example.com
```

Need TLS too? Uncomment `trusted_proxies` in `pesque.conf`, review `Caddyfile`,
and start with the opt-in Caddy profile (uses on-demand TLS via `/xrpc/_tls-check`):

```bash
docker compose --profile caddy up --detach --wait
```

The first account uses the default `single` mode with registration closed
(browser signups need an invite unless opened, while the CLI can always create
accounts). Browser signup and account migration require `multi`; set `crawler`
to announce to relays. See the [installation guide](docs/installation.md).

### NixOS

The flake module runs the same pinned OCI image under systemd (`services.beam.containers.pesque`
and `services.pesque`) and installs a configured `pesque` CLI:
[NixOS installation](docs/installation.md#nixos).

## Operate

`./pesque` (Compose) and `sudo pesque` (NixOS) run CLI verbs inside the running
container via `exec` and fall back to a one-off container when stopped:

```bash
./pesque doctor                 # deep local + federation preflight
./pesque status --json
./pesque health
./pesque invite list
./pesque backup
./pesque restore ARCHIVE_NAME   # stop the server first; prompts before overwriting
./pesque migrate --old-pds https://bsky.social \
  --handle alice.example.com --email alice@example.com
```

`doctor` checks configuration, database integrity and migrations, storage and
keys, DNS, OAuth, firehose, handles, PLC and relays. `--local` keeps it offline;
`--json` prints a machine-readable report. `health` inspects the running
container's Docker health check in both wrappers. Restore refuses a live server,
asks for confirmation, and accepts `--dry-run` to inspect an archive or `--yes`
to skip the prompt. `config validate`, `config template`, `crawl`, and
`invite create|list|revoke` are also available; reporting commands accept
`--json` where supported.

Use `--debug` or `PESQUE_DEBUG=1` for diagnostics on stderr, and `NO_COLOR=1`
to disable TTY colors.

Migration requires `multi`. [Operations](docs/operations.md) covers accounts,
backups, migration, upgrades, and limits; [Installation](docs/installation.md)
covers configuration, TLS proxy setup, account modes, and verification.

## Run from source

For development, not a supported deployment path. Requires Elixir 1.19+ on
OTP 28+ and a C toolchain (or `nix develop`):

```bash
cat > pesque.conf <<'EOF'
url_scheme = http
hostname = localhost
port = 4000
data_dir = data
EOF
mix setup
mix phx.server
```

In another terminal:

```bash
curl http://localhost:4000/xrpc/_health
```

## Contributing

Read [CONTRIBUTING.md](CONTRIBUTING.md) for development setup and the
`mix precommit` gate.

## Sponsors

### Bronze Sponsors

<p align="center">
  <a href="https://www.coderabbit.ai/?utm_source=oss&utm_medium=github&utm_campaign=zoedsoupe">
    <img src="https://avatars.githubusercontent.com/u/132028505?s=200&v=4" alt="CodeRabbit" width="80" height="80" />
    <br />
    <sub><b>CodeRabbit</b></sub>
  </a>
</p>

### Backers & Supporters

<p align="center">
  <a href="https://github.com/sponsors/zoedsoupe">
    <img src="https://raw.githubusercontent.com/zoedsoupe/zoedsoupe/master/sponsorkit/sponsors.community.svg" alt="Sponsors" />
  </a>
</p>

## License

[WTFPL](LICENSE).
