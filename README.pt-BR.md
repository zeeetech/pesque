# pesque

[English](README.md) | [Português (BR)](README.pt-BR.md)

![CI](https://github.com/zeeetech/pesque/actions/workflows/ci.yml/badge.svg)
![License: WTFPL](https://img.shields.io/badge/license-WTFPL-blue.svg)
![Elixir](https://img.shields.io/badge/elixir-1.20%20%7C%20OTP%2029-purple.svg)

Oi! Se você quer operar um PDS seu no ATProto, o Pesque é um servidor em
Elixir para criar contas, assinar repositórios e servir dados públicos,
blobs e firehose. O nome lembra PDS e faz o convite: “vai pescar”.

O servidor guarda estado em um SQLite e num diretório de blobs; não há
cluster. Ele atende uma ou poucas contas, ou uma comunidade pequena, não
hospedagem multi-tenant agressiva. Não inclui painel administrativo nem
assistente de configuração; use seu próprio proxy TLS ou ative o perfil
opcional do Caddy no Docker Compose.

## Deploy

### Docker Compose

Baixe o bundle e o `SHA256SUMS` do
[release mais recente](https://github.com/zeeetech/pesque/releases/latest):

```bash
sha256sum -c SHA256SUMS
tar -xzf pesque-compose-<version>.tar.gz && cd pesque
./pesque init
$EDITOR pesque.conf                  # ajuste hostname público e esquema da URL
docker compose up --detach --wait
./pesque account create --handle pds.example.com --email alice@example.com
```

Quer TLS junto? Descomente `trusted_proxies` no `pesque.conf`, revise o
`Caddyfile` e suba com o perfil opcional do Caddy (usa TLS sob demanda via
`/xrpc/_tls-check`):

```bash
docker compose --profile caddy up --detach --wait
```

A primeira conta usa `single`, o modo padrão. O registro é fechado por padrão:
cadastros pelo navegador precisam de convite, a menos que você o abra, mas o
CLI permite criar contas diretamente. Cadastro pelo navegador e migração exigem
`multi`; `crawler` permite anunciar o servidor a relays. Veja o
[guia de instalação](docs/installation.md).

### NixOS

O módulo de flake roda a mesma imagem OCI sob systemd
(`services.beam.containers.pesque` e `services.pesque`) e instala o comando
`pesque` já configurado: [instalação NixOS](docs/installation.md#nixos).

## No dia a dia

`./pesque` (Compose) e `sudo pesque` (NixOS) rodam os comandos do CLI dentro
do container em execução via `exec`, caindo para um container avulso quando o
serviço estiver parado:

```bash
./pesque doctor                 # verificação profunda local + federação
./pesque status --json
./pesque health
./pesque invite list
./pesque backup
./pesque restore ARCHIVE_NAME   # pare o servidor antes; confirma antes de sobrescrever
./pesque migrate --old-pds https://bsky.social \
  --handle alice.example.com --email alice@example.com
```

`doctor` verifica configuração, integridade do banco e migrações,
armazenamento e chaves, DNS, OAuth, firehose, handles, PLC e relays. `--local`
mantém a checagem offline; `--json` gera um relatório legível por máquina.
`health` consulta o health check do container em execução no Compose e no NixOS.
`restore` recusa servidor ativo, pede confirmação e aceita `--dry-run` para
inspecionar um arquivo ou `--yes` para pular a confirmação. Também há
`config validate`, `config template`, `crawl` e `invite create|list|revoke`;
comandos de relatório aceitam `--json` onde houver suporte.

Use `--debug` ou `PESQUE_DEBUG=1` para diagnósticos em stderr, e `NO_COLOR=1`
para desativar cores no TTY.

O comando de migração só vale para instalações em `multi`. Os guias de
[instalação](docs/installation.md) e [operação](docs/operations.md) cobrem
configuração, proxy TLS, contas, backup e restauração, migração, atualizações
e limites (mantidos em inglês).

## Rodar da fonte

Rodar da fonte serve para desenvolvimento, não é um caminho suportado de
implantação. Você precisa de Elixir 1.19+ com OTP 28+ e um toolchain de C
(ou `nix develop`):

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

Em outro terminal:

```bash
curl http://localhost:4000/xrpc/_health
```

## Contribuindo

Consulte [CONTRIBUTING.md](CONTRIBUTING.md) para o setup de desenvolvimento e o
gate `mix precommit`.

## Patrocinadores

### Patrocinadores Bronze

<p align="center">
  <a href="https://www.coderabbit.ai/?utm_source=oss&utm_medium=github&utm_campaign=zoedsoupe">
    <img src="https://avatars.githubusercontent.com/u/132028505?s=200&v=4" alt="CodeRabbit" width="80" height="80" />
    <br />
    <sub><b>CodeRabbit</b></sub>
  </a>
</p>

### Apoiadores

<p align="center">
  <a href="https://github.com/sponsors/zoedsoupe">
    <img src="https://raw.githubusercontent.com/zoedsoupe/zoedsoupe/master/sponsorkit/sponsors.community.svg" alt="Apoiadores" />
  </a>
</p>

## Licença

[WTFPL](LICENSE).
