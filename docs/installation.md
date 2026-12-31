# Installation

Pesque supports two deployments of the same pinned OCI image: the Compose bundle on a Docker host and the NixOS module. Running from source is for development.

## Requirements and mode

- Docker is required for both deployment paths; Compose also needs Compose v2.
- Public federation needs a hostname and HTTPS. Pesque serves plain HTTP; terminate TLS with your own proxy or the opt-in Caddy Compose profile ([TLS proxy](#behind-a-tls-proxy)).
- Source development needs Elixir 1.19+, OTP 28+ and a C toolchain for SQLite.

The server DID is always `did:web:<hostname>`. `mode` controls account topology:

| | `single` (default) | `multi` |
| --- | --- | --- |
| Accounts | One | Multiple, for a small community or a few accounts |
| Handle | Bare domain | `alice.example.com` |
| Default account DID | Server `did:web` | `did:plc` |
| Browser signup and migration pages | No | Yes |

Use `single` for one account on your domain. Choose `multi` for a small community, browser signups, or importing an account from another PDS. Accounts in `multi` use `did:plc`; `did:web` subdomain accounts are not supported. `account create --identity web|plc` chooses the DID method where allowed: `web` is the `single` default, `plc` the `multi` default, and `web` is rejected in `multi`. A `did:web` identity depends on your hostname; `did:plc` survives a hostname move but depends on the PLC directory and a rotation key in the data directory. Back up that directory.

## Docker Compose

Download `pesque-compose-<version>.tar.gz` and `SHA256SUMS` from the [latest release](https://github.com/zeeetech/pesque/releases/latest), verify, then unpack:

```bash
sha256sum -c SHA256SUMS
tar -xzf pesque-compose-<version>.tar.gz
cd pesque
./pesque init
$EDITOR pesque.conf
docker compose up --detach --wait
./pesque account create --handle pds.example.com --email alice@example.com
```

The bundle contains a release-pinned `compose.yaml`, the host command `pesque`, `pesque.conf.example`, and `Caddyfile.example`. `init` writes `pesque.conf` and `Caddyfile` and creates `backups/`, without overwriting existing files. State is in the `pesque-data` volume at `/data`; the config is mounted read-only. The service publishes `127.0.0.1:4000:4000` for a local proxy. If changing the host-side port, keep the container port equal to `port` in the config. The image runs non-root and includes a health check.

To include an automatic TLS reverse proxy in the same Compose stack, uncomment `trusted_proxies = 127.0.0.1, ::1, 172.16.0.0/12` in `pesque.conf`, review `Caddyfile` (optional ACME `email`), point DNS at the host, and enable the `caddy` profile:

```bash
docker compose --profile caddy up --detach --wait
```

Without `--profile caddy`, Caddy is not started and ports 80 and 443 stay untouched.

Run lifecycle commands in the bundle directory:

```bash
docker compose stop pesque
docker compose restart pesque
docker compose logs -f pesque
```

Updates are manual: unpack the new bundle over the deployment directory or change the image tag, then run `docker compose up --detach --wait` (add `--profile caddy` if enabled). The data volume and existing config remain. When the service is running, `./pesque` executes operator verbs inside the running container via `docker compose exec` and falls back to a one-off container when stopped (`config` always validates in a fresh container against disk, and `restore` remains cold):

```bash
./pesque doctor                 # deep local + federation preflight
./pesque doctor --local --json
./pesque status --json
./pesque health
./pesque account list
./pesque invite create --json
./pesque invite list
./pesque invite revoke --code CODE
./pesque config validate --json
./pesque crawl --json
./pesque backup                 # writes to ./backups
./pesque restore ARCHIVE_NAME   # server must be stopped; prompts unless --yes
```

`doctor` runs local and data-integrity checks plus OAuth metadata, firehose,
handle, PLC and relay checks. `--local` skips all network checks and `--json`
prints a structured report. `health` inspects the running container's Docker
health check. `restore` checks that the server is stopped and asks before
overwriting; `--yes` skips the prompt and `--dry-run` only inspects the archive.
`config validate [--json]` prints effective settings, and
`config template [--out PATH]` prints or writes the example configuration.
`invite list [--include-used] [--json]` shows unused codes by default;
`invite revoke --code CODE` removes one. `crawl [--json]` asks the configured
relays to crawl this server.

Use `--debug` or `PESQUE_DEBUG=1` for diagnostics on stderr, and `NO_COLOR=1`
to disable TTY colors. Wrapper exit codes are `0` success, `1` domain error,
`2` usage, and `3` host or environment error.

Every verb accepts `--help`. Account creation and migration prompt for a no-echo password or read it from stdin; they do not accept a password flag or environment variable.

## NixOS

The flake module runs the same pinned image under systemd, generates `pesque.conf`, and provides a configured `pesque` command:

```nix
{
  imports = [ pesque.nixosModules.default ];

  services.beam.containers.pesque = {
    enable = true;
    image = "ghcr.io/zeeetech/pesque:1.15.6";
    port = 4000;
    uid = 33333;
    gid = 33333;
  };

  services.pesque = {
    scheme = "https";
    hostname = "pds.example.com";
    mode = "multi";
    handleDomains = ["example.com" "example.net"];
    crawler = [ "https://bsky.network" ];
    settings = {
      blob_upload_limit = "104857600";
      default_appview = "did:web:api.bsky.app#bsky_appview";
    };
  };
}
```

Set an explicit image tag or digest; `latest` is refused. `scheme`, `hostname`, `mode`, `handleDomains`, `registration` and `crawler` become configuration keys; `handleDomain` remains available for one domain. `settings` passes other Pesque settings through, including limits, legal links, `admin_dids`, `trusted_proxies` and `default_appview`. Set `crawler` to relay base URLs to announce the server at boot. Run `sudo pesque doctor` as a federation preflight.

For SMTP on NixOS, put the non-secret relay settings in `settings` and pass a
sops-nix runtime path through `smtpPasswordFile`. Do not use
`settings.smtp_password`: module-owned configuration is stored in the Nix
store, and the module rejects that key.

```nix
sops.secrets."pesque/smtp-password" = {
  owner = "pesque";
  group = "pesque";
  mode = "0400";
};

services.pesque = {
  smtpPasswordFile = config.sops.secrets."pesque/smtp-password".path;
  settings = {
    email_delivery = "smtp";
    email_from = "pds@example.com";
    smtp_host = "smtp.example.com";
    smtp_username = "pds@example.com";
  };
};
```

The secret file should contain only the password, optionally followed by a
newline. It is mounted read-only at `/run/pesque/smtp-password` in the
container.

`sudo pesque health` checks the Docker health status of the running container.
`sudo pesque crawl --json` asks every configured relay to crawl the server.

`services.beam.containers` (from `beam-overlay`) owns the image, UID/GID, storage, published port and systemd lifecycle. Docker is enabled by default. `port` is the container and host port, not the public port. With a public hostname, the origin uses the scheme's default port, so a proxy on 443 forwarding to port 4000 advertises `https://pds.example.com`. A loopback or private hostname includes the port.

`services.beam.containers.pesque.dataDir` defaults to `/var/lib/pesque` on the host and is mounted at `/data`; the container config always uses `/data`. `services.pesque.backupDir` defaults to `dataDir/backups`. `uid` and `gid` have no defaults; when adopting existing data, set them to its owner. The module does not chown existing state. `requiredMounts` lists paths that must already be mountpoints, such as a ZFS dataset; the service and one-off commands check them before touching data. Pesque does not mount or chown them.

```bash
sudo systemctl start pesque
sudo systemctl stop pesque
journalctl -u pesque -f
sudo pesque account create --handle alice.example.com --email alice@example.com
sudo pesque backup
sudo systemctl start pesque-backup
```

The `pesque` command needs Docker access. When the `pesque` container is running and matches the current generation's image and mounts, `pesque` executes commands inside it via `docker exec`; when stopped or during a generation mismatch it falls back to a one-off `docker run --rm` container (`restore` always requires the service to be stopped). Updates are manual: set a new pinned image and run `nixos-rebuild switch`. The default `listenAddress` is `127.0.0.1`; the server still needs an operator-managed TLS proxy (if your proxy connects from a non-loopback address, set `services.pesque.settings.trusted_proxies`).

## From source

For development only:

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

Startup does not create state. `mix setup` fetches dependencies, runs `mix pesque.prepare` (which creates the data directory, secret, signing and OAuth keys, and database, reusing existing material), and compiles. No `mix ecto.create` or manually generated secret is needed. Operator verbs run with `mix run -e 'Pesque.Cli.main()' account create ...`; this boots the endpoint too, then exits when the verb finishes. Development and test configs use a local PLC directory. Releases and browser flows use the public PLC directory.

## Behind a TLS proxy

Federation requires HTTPS. Rate limits read `x-forwarded-for` only from peers listed in `trusted_proxies` (default: `127.0.0.1, ::1`). When running a reverse proxy in another container or host—such as the opt-in Compose `caddy` profile—add its IP or subnet (for example `trusted_proxies = 127.0.0.1, ::1, 172.16.0.0/12`). See [rate limits](operations.md#rate-limits-and-proxy).

In `multi`, handles use subdomains. Caddy can issue certificates on demand and check each requested name against Pesque before issuance. `GET /xrpc/_tls-check?domain=<name>` returns 200 for the server hostname and hosted handles, otherwise 403. This endpoint is public by design, reveals only whether a name is hosted and uses the read budget. Point the hostname and wildcard DNS for every configured handle domain at the server.

Docker Compose ships this setup as an opt-in profile (`Caddyfile.example`, started with `docker compose --profile caddy up --detach --wait`). For a standalone host Caddy forwarding to `127.0.0.1:4000`, use:

```caddyfile
{
  on_demand_tls {
    ask http://127.0.0.1:4000/xrpc/_tls-check
  }
}

pds.example.com, *.pds.example.com {
  encode zstd gzip
  tls {
    on_demand
  }
  reverse_proxy 127.0.0.1:4000
}
```

nginx needs HTTP/1.1, `Upgrade`/`Connection` headers, `proxy_read_timeout 3600s` and `proxy_buffering off` for the long-lived firehose. Define `$connection_upgrade` with a `map` in the `http` block. nginx does not issue certificates on demand; `multi` needs wildcard DNS and a certificate covering every configured handle domain.

## Configuration

`PDS_CONFIG` selects the config file. Containers use `/data/pesque.conf`; otherwise the working directory's `pesque.conf` is used. There are no per-setting environment variables. Unknown or retired keys fail boot.

The file is `key = value`, with `#` comments. These four keys are required:

```ini
url_scheme = https
hostname = pds.example.com
port = 4000
data_dir = /data
```

`hostname` and `url_scheme` define the public origin. `port` is the listener port; behind a proxy it is not advertised. For local development, use `url_scheme = http`, `hostname = localhost`, `port = 4000`, and `data_dir = data`. Unset handle domains default to `hostname`. Set `handle_domains = example.com, example.net` to mint handles such as `alice.example.com` and `bob.example.net`; the signup form offers a domain selector when more than one is configured. The legacy `handle_domain` configures one domain and cannot be combined with `handle_domains`. In `single`, the first domain is also the account's handle.

| Key | Default | Purpose |
| --- | --- | --- |
| `url_scheme` | required | `http` or `https`; client-facing scheme |
| `hostname` | required | Public hostname for DID, DID document and advertised URLs |
| `port` | required | Listener port; public only for loopback/private hosts |
| `data_dir` | required | Database, keys, blobs and secret |
| `mode` | `single` | `single` or `multi`; see [mode](#requirements-and-mode) |
| `handle_domains` | `[hostname]` | Comma-separated domains for account handles |
| `handle_domain` | `hostname` | Legacy single-domain alternative; mutually exclusive with `handle_domains` |
| `registration` | `closed` | `open` allows signup; `closed` requires an invite |
| `crawler` | empty | Comma-separated relay base URLs announced at boot |
| `plc_directory` | `https://plc.directory` | Directory for newly minted `did:plc` accounts |
| `lexicon_aggregator` | empty | HTTPS base URL for non-vendored permission sets |
| `default_appview` | empty | AppView `did#serviceId` for unproxied `app.bsky.*` calls; an explicit `atproto-proxy` header wins |
| `blob_upload_limit` | `5242880` (5 MiB) | Max `uploadBlob` size; advertised by `describeServer` |
| `repo_import_limit` | `52428800` (50 MiB) | Max `importRepo` request body |
| `sync_blocks_limit` | `16777216` (16 MiB) | Max combined `getBlocks` payload |
| `firehose_replay_limit` | `16777216` (16 MiB) | Max replay event payload per connection |
| `firehose_pending_frame_limit` | `32` | Pending live frames plus incoming frame per connection |
| `firehose_pending_byte_limit` | `8388608` (8 MiB) | Pending live bytes plus incoming frame per connection |
| `firehose_connection_rate_limit` | `5` | New `subscribeRepos` connections per IP per minute |
| `firehose_ip_connection_limit` | `4` | Concurrent firehose connections per IP |
| `firehose_global_connection_limit` | `8` | Concurrent firehose connections on the server |
| `proxy_timeout` | `15000` | Proxy call timeout before 504, in milliseconds |
| `proxy_response_limit` | `8388608` (8 MiB) | Max proxied response body |
| `admin_dids` | empty | Comma-separated DIDs allowed to call `createInviteCodes` in `multi` |
| `privacy_policy_url` | empty | Privacy page advertised by `describeServer`; unset omits it |
| `terms_of_service_url` | empty | Terms page advertised by `describeServer`; unset omits it |
| `trusted_proxies` | `127.0.0.1, ::1` | Comma-separated proxy IPs or CIDRs trusted for `X-Forwarded-For` |
| `email_delivery` | `log` | `log` for operator-assisted codes; `smtp` to email account holders |
| `email_from` | empty | Sender address; required for SMTP |
| `smtp_host` | empty | SMTP relay hostname; required for SMTP |
| `smtp_port` | `587` | SMTP relay port |
| `smtp_username` | empty | Optional SMTP authentication username |
| `smtp_password` | empty | Optional SMTP authentication password |
| `smtp_password_file` | empty | Runtime file containing only the password; mutually exclusive with `smtp_password` |
| `smtp_tls` | `starttls` | `starttls` or `tls`; certificate verification is required |

For direct delivery, configure `email_delivery = smtp`, `email_from` and the
relay settings. `starttls` requires an encrypted, verified connection rather
than silently falling back to plaintext; `tls` uses implicit TLS. Protect the
configuration file when it contains `smtp_password`; prefer
`smtp_password_file` for a secret mounted at runtime. SMTP delivery is
synchronous: authenticated token requests fail rather than claiming success
when the relay refuses a message. Anonymous password-reset responses do not
reveal whether an address has an account.

Do not change `hostname` on a server with accounts: `did:web` is bound to it. Changing `handle_domain` or `handle_domains` does not rewrite stored handles. Run `pesque config validate [--json]` after config edits or release swaps; it uses the provider's validation and prints effective values. Use `pesque config template [--out PATH]` to print the example configuration or write it to a file.

The release's `rel/vm.args.eex` favors low RAM for personal deployments: one scheduler of each type, aggressive carrier reclamation and full-sweep garbage collection. Production uses two SQLite connections with a 1 MiB page cache each. Raise these limits or relax the VM flags if larger repositories, more firehose consumers or heavier concurrency need more headroom.

## Create an account and verify

The operator can create accounts directly even when registration is closed:

```bash
./pesque account create --handle alice.example.com --email alice@example.com
```

Later browser signups need a one-use invite from `./pesque invite create`, unless `registration = open`. `./pesque invite list [--include-used] [--json]` shows unused codes by default, and `./pesque invite revoke --code CODE` removes one. `createInviteCodes` is operator-only in `multi`; add your DID to `admin_dids`. Passwords use a no-echo prompt or stdin.

Check the server and federation in order:

```bash
./pesque doctor
curl -s http://localhost:4000/xrpc/_health
curl -s http://localhost:4000/xrpc/com.atproto.server.describeServer
curl -s https://pds.example.com/.well-known/did.json
curl -s "https://pds.example.com/xrpc/com.atproto.identity.resolveHandle?handle=alice.example.com"
```

`doctor` is the deep preflight: by default it checks local configuration,
SQLite integrity, pending migrations and writeability, storage and keys, OAuth
metadata, firehose, handles, PLC and relays. `--local` runs only local and
data-integrity checks without network access; `--json` prints a structured
report. Configure `crawler` to announce the server to relays, then run `pesque
crawl [--json]` when you want to request a crawl. `_health` is a lightweight
liveness/read check: 200 means the app can read an account, not that migrations
are current, writes work, keys are intact, OAuth and firehose are reachable, or
federation resolves. If `did` is `localhost`, set the public hostname. Set legal
URLs before using a real domain ([legal pages](operations.md#legal-pages)).

For an authenticated write and firehose smoke test, replace the handle and password below. This uses `jq` and `websocat`; the session response supplies both the token and the correct DID for `single` or `multi`:

```bash
SESSION=$(curl -s -X POST https://pds.example.com/xrpc/com.atproto.server.createSession \
  -H "content-type: application/json" \
  -d '{"identifier":"pds.example.com","password":"secret123"}')
ACCESS_JWT=$(printf '%s' "$SESSION" | jq -r .accessJwt)
DID=$(printf '%s' "$SESSION" | jq -r .did)
curl -s -X POST https://pds.example.com/xrpc/com.atproto.repo.createRecord \
  -H "authorization: Bearer $ACCESS_JWT" -H "content-type: application/json" \
  -d "{\"repo\":\"$DID\",\"collection\":\"app.bsky.feed.post\",\"record\":{\"\$type\":\"app.bsky.feed.post\",\"text\":\"hello from pesque\",\"createdAt\":\"2026-01-01T00:00:00Z\"}}"
```

Run `websocat "wss://pds.example.com/xrpc/com.atproto.sync.subscribeRepos"` in another terminal and write another record; a `#commit` frame should appear. A silent firehose usually means proxy buffering; identity that resolves locally only usually points to proxy or firewall configuration.

`did:web` needs a public HTTPS DID document. A `did:plc` document is served by the PLC directory, not Pesque.
