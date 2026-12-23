# Configured host-side command for the NixOS module. Systemd owns lifecycle;
# this command forwards domain work to the same image and enforces only the
# cold restore precondition.
image=@IMAGE@
container=@CONTAINER@
service=@SERVICE@
data_dir=@DATA_DIR@
config_file=@CONFIG_FILE@
backup_dir=@BACKUP_DIR@
user_spec=@USER_SPEC@
newline=$(printf '\nx')
newline=${newline%x}

require_mount() {
  mountpoint -q "$1" || die 3 "required mount is not available: $1"
}

require_storage() {
  :
@STORAGE_CHECKS@
}

die() {
  code=$1
  shift
  printf 'error: %s\n' "$*" >&2
  exit "$code"
}

usage() {
  cat <<'USAGE'
usage: pesque <command> [arguments]

  backup                            write an archive under the backup directory
  restore ARCHIVE_NAME [--dry-run] [--yes]
                                    restore cold from the backup directory
  health                            inspect the running container's Docker health check
  <domain command>                  run a Pesque CLI command (execs into the running container when up)

Common domain commands:
  doctor [--local] [--json]         deep local and federation preflight
  status [--json]                   server, account and storage report
  account ...                       create, list, show, delete, deactivate, token and app-password commands
  invite ...                        create, list or revoke invite codes
  config ...                        validate settings or print the configuration template
  crawl [--json]                    ask configured relays to crawl this server
  migrate ...                       import an account from another PDS

Domain commands accept --json where supported and --help for usage.
Set PESQUE_DEBUG=1 (or pass --debug) for stderr diagnostics; set NO_COLOR=1 to disable TTY colors.

Lifecycle belongs to systemd:
  sudo systemctl stop pesque
  sudo systemctl start pesque
  journalctl -u pesque -f

Exit codes: 0 ok, 1 domain error, 2 usage, 3 host/environment error.
USAGE
}

need_docker() {
  command -v docker >/dev/null 2>&1 || die 3 "docker is required for this deployment"
  docker info >/dev/null 2>&1 || die 3 "the Docker daemon is not running"
}

strip_trailing_slash() {
  stripped=${1%/}
  if [ -n "$stripped" ]; then
    printf '%s' "$stripped"
  else
    printf '/'
  fi
}

container_ready_for_exec() {
  expected_data_dir=$(strip_trailing_slash "$data_dir")
  expected_backup_dir=$(strip_trailing_slash "$backup_dir")

  inspect_info=$(docker inspect --format \
    'state={{.State.Running}} {{.State.Paused}} {{.State.Restarting}} {{.Config.Image}}{{"\n"}}{{range .Mounts}}mount={{.Destination}}={{.Source}}{{"\n"}}{{end}}' \
    "$container" 2>/dev/null) || return 1

  inspect_state=''
  has_data=0
  has_config=0
  has_backups=0

  while IFS= read -r line; do
    case "$line" in
      state=*) inspect_state=${line#state=} ;;
      "mount=/data=$expected_data_dir") has_data=1 ;;
      "mount=/data/pesque.conf=$config_file") has_config=1 ;;
      "mount=/backups=$expected_backup_dir") has_backups=1 ;;
    esac
  done <<EOF
$inspect_info
EOF

  [ "$inspect_state" = "true false false $image" ] &&
    [ "$has_data" -eq 1 ] &&
    [ "$has_config" -eq 1 ] &&
    [ "$has_backups" -eq 1 ]
}

docker_exec() {
  if [ -t 0 ] && [ -t 1 ]; then
    set -- -it "$@"
  else
    set -- -i "$@"
  fi
  docker exec "$@"
}

docker_run() {
  if [ -t 0 ] && [ -t 1 ]; then
    set -- -it "$@"
  else
    set -- -i "$@"
  fi
  docker run --rm "$@"
}

run_container_direct() {
  if [ "${PESQUE_DEBUG+x}" = x ]; then
    set -- --env PESQUE_DEBUG "$@"
  fi
  if [ "${NO_COLOR+x}" = x ]; then
    set -- --env NO_COLOR "$@"
  fi
  if [ "${PESQUE_LANG+x}" = x ]; then
    set -- --env PESQUE_LANG "$@"
  fi

  docker_run \
    --user "$user_spec" \
    --workdir /data \
    --env PDS_CONFIG=/data/pesque.conf \
    --env HOME=/data \
    --mount "type=bind,source=$data_dir,target=/data" \
    --mount "type=bind,source=$config_file,target=/data/pesque.conf,readonly" \
    --mount "type=bind,source=$backup_dir,target=/backups" \
    --entrypoint /app/bin/cli \
    "$@"
}

run_container() {
  need_docker
  require_storage
  run_container_direct "$@"
}

run_cli() {
  need_docker
  require_storage
  if container_ready_for_exec; then
    set -- "$container" /app/bin/cli "$@"
    if [ "${PESQUE_DEBUG+x}" = x ]; then
      set -- --env PESQUE_DEBUG "$@"
    fi
    if [ "${NO_COLOR+x}" = x ]; then
      set -- --env NO_COLOR "$@"
    fi
    if [ "${PESQUE_LANG+x}" = x ]; then
      set -- --env PESQUE_LANG "$@"
    fi
    docker_exec \
      --user "$user_spec" \
      --workdir /data \
      --env PDS_CONFIG=/data/pesque.conf \
      --env HOME=/data \
      "$@"
  else
    run_container_direct "$image" "$@"
  fi
}

run_cli_with_env() {
  env_key=$1
  shift
  need_docker
  require_storage
  if container_ready_for_exec; then
    set -- "$container" /app/bin/cli "$@"
    if [ "${PESQUE_DEBUG+x}" = x ]; then
      set -- --env PESQUE_DEBUG "$@"
    fi
    if [ "${NO_COLOR+x}" = x ]; then
      set -- --env NO_COLOR "$@"
    fi
    if [ "${PESQUE_LANG+x}" = x ]; then
      set -- --env PESQUE_LANG "$@"
    fi
    set -- --env "$env_key" "$@"
    docker_exec \
      --user "$user_spec" \
      --workdir /data \
      --env PDS_CONFIG=/data/pesque.conf \
      --env HOME=/data \
      "$@"
  else
    run_container_direct --env "$env_key" "$image" "$@"
  fi
}

run_domain() {
  verb=$1
  shift

  case "$verb" in
    migrate)
      if [ "${MIGRATE_PLC_TOKEN+x}" = x ]; then
        run_cli_with_env MIGRATE_PLC_TOKEN migrate "$@"
      else
        run_cli migrate "$@"
      fi
      ;;
    account)
      run_cli account "$@"
      ;;
    *)
      run_cli "$verb" "$@"
      ;;
  esac
}

check_health() {
  if ! state=$(docker inspect --format '{{.State.Running}} {{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$container" 2>/dev/null); then
    die 3 "$service is not running"
  fi
  running=${state%% *}
  status=${state#* }

  if [ "$running" != true ]; then
    die 3 "$service is not running"
  fi

  case "$status" in
    healthy) printf 'healthy\n' ;;
    none) die 3 "$service container has no Docker HEALTHCHECK configured" ;;
    *) die 3 "$service is not healthy (status: $status)" ;;
  esac
}

assert_stopped() {
  need_docker
  if ! state=$(systemctl show --property=ActiveState --value "$service"); then
    die 3 "could not query $service state; restore was not run"
  fi
  [ "$state" = inactive ] ||
    die 3 "$service is $state; stop it with 'sudo systemctl stop $service' before restore"

  if ! running=$(docker ps --quiet --filter "name=^/${container}$"); then
    die 3 "could not query the service container; restore was not run"
  fi
  [ -z "$running" ] || die 3 "the service container is running; restore was not run"
}

backup() {
  if [ "$#" -eq 0 ]; then
    :
  elif [ "$#" -eq 2 ] && [ "$1" = --out ] && [ "$2" = /backups ]; then
    :
  else
    die 2 "the NixOS module writes backups only to $backup_dir (container path: /backups)"
  fi

  printf 'Backups: %s on host, /backups in container\n' "$backup_dir"
  run_cli backup --out /backups
}

restore() {
  if [ "$#" -eq 1 ] && { [ "$1" = --help ] || [ "$1" = -h ]; }; then
    printf 'usage: pesque restore ARCHIVE_NAME [--dry-run] [--yes]\n'
    return
  fi

  dry_run=0
  yes=0
  archive=''
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --dry-run) dry_run=1 ;;
      --yes) yes=1 ;;
      -*) die 2 "usage: pesque restore ARCHIVE_NAME [--dry-run] [--yes]" ;;
      *)
        [ -z "$archive" ] ||
          die 2 "usage: pesque restore ARCHIVE_NAME [--dry-run] [--yes]"
        archive=$1
        ;;
    esac
    shift
  done
  [ -n "$archive" ] ||
    die 2 "usage: pesque restore ARCHIVE_NAME [--dry-run] [--yes]"
  case "$archive" in
    '' | . | .. | -* | */* | *"$newline"*)
      die 2 "ARCHIVE_NAME must be a filename directly inside $backup_dir"
      ;;
  esac
  [ -f "$backup_dir/$archive" ] || die 1 "backup archive not found: $backup_dir/$archive"
  container_archive=/backups/$archive

  if [ "$dry_run" -eq 0 ]; then
    assert_stopped
    if [ "$yes" -eq 1 ]; then
      run_container "$image" restore --yes "$container_archive" ||
        return $?
    else
      run_container "$image" restore "$container_archive" ||
        return $?
    fi
  else
    if [ "$yes" -eq 1 ]; then
      run_cli restore --dry-run --yes "$container_archive" ||
        return $?
    else
      run_cli restore --dry-run "$container_archive" ||
        return $?
    fi
  fi
}

main() {
  [ "$#" -gt 0 ] || { usage; return 2; }
  command=$1
  shift

  case "$command" in
    --help | -h | help) usage ;;
    backup) backup "$@" ;;
    restore) restore "$@" ;;
    health)
      [ "$#" -eq 0 ] || die 2 "usage: pesque health"
      need_docker
      check_health
      ;;
    *) run_domain "$command" "$@" ;;
  esac
}

main "$@"
