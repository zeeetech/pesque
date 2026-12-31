import Config

partition =
  case System.get_env("MIX_TEST_PARTITION") do
    value when value in [nil, ""] ->
      "pesque-test-#{System.system_time(:microsecond)}-#{System.unique_integer([:positive])}"

    value ->
      value
  end

test_dir = Path.join(System.tmp_dir!(), partition)

config :pesque, Pesque.Repo,
  database: Path.join(test_dir, "pesque.db"),
  pool: Ecto.Adapters.SQL.Sandbox,
  pool_size: 12

config :pesque, PesqueWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: 4002],
  url: [host: "localhost", port: 4002, scheme: "http"],
  server: false

config :pesque,
  control_socket: false,
  data_dir: test_dir,
  hostname: "localhost",
  port: 4002,
  public_url: "http://localhost:4002",
  handle_domain: "localhost",
  mode: :single,
  registration: :closed,
  crawlers: [],
  plc_directory: "https://plc.directory",
  lexicon_aggregator: nil,
  default_appview: nil,
  blob_max_bytes: 5_242_880,
  repo_import_max_bytes: 52_428_800,
  firehose_replay_max_bytes: 16_777_216,
  firehose_pending_frame_limit: 32,
  firehose_pending_byte_limit: 8_388_608,
  firehose_connection_rate_limit: 5,
  firehose_ip_connection_limit: 4,
  firehose_global_connection_limit: 8,
  proxy_timeout: 15_000,
  proxy_response_limit: 8_388_608,
  admin_dids: [],
  privacy_policy_url: "",
  terms_of_service_url: ""

config :logger, level: :warning

config :pesque, argon2_opts: [t_cost: 1, m_cost: 8]

config :pesque, Pesque.Mailer, adapter: Swoosh.Adapters.Test

config :pesque,
  plc_client: Pesque.Plc.LocalDirectory,
  did_resolver_directory: Pesque.Plc.LocalDirectory,
  space_notifier: false

config :phoenix, :plug_init_mode, :runtime
