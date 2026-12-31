defmodule Pesque.ConfigTest do
  @moduledoc """
  The config file is a small grammar, and the ways it can be wrong are a typo,
  a missing setting and a value the server cannot use. All of them fail boot
  rather than being ignored, so they are tested as errors naming the line.
  """

  use ExUnit.Case, async: false

  alias Pesque.Config

  describe "parse/1" do
    test "reads keys, values, comments and blank lines" do
      text = """
      # a comment
      url_scheme = https
      hostname = pds.example.com

      port = 4000
      """

      assert {:ok, values} = Config.parse(text)

      assert values == %{
               "url_scheme" => {"https", 2},
               "hostname" => {"pds.example.com", 3},
               "port" => {"4000", 5}
             }
    end

    test "keeps a value that contains an equals sign" do
      assert {:ok, %{"plc_directory" => {"https://x/?a=b", 1}}} =
               Config.parse("plc_directory = https://x/?a=b")
    end

    test "names the line of an unknown key" do
      assert {:error, {:unknown_key, "hostnmae", 2}} =
               Config.parse("port = 1\nhostnmae = x")
    end

    test "names the line of a repeated key" do
      assert {:error, {:duplicate_key, "port", 2}} = Config.parse("port = 1\nport = 2")
    end

    test "refuses a line with no equals sign" do
      assert {:error, {:invalid_line, 1}} =
               Config.parse("url_scheme https")
    end

    test "refuses a key with no value" do
      assert {:error, {:missing_value, 1}} = Config.parse("url_scheme =")
    end
  end

  describe "effective/1" do
    test "resolves the required settings and the defaults" do
      path = file()
      assert {:ok, settings} = Config.effective(path)

      assert settings.url_scheme == :https
      assert settings.hostname == "pds.example.com"
      assert settings.port == 4000
      assert settings.data_dir == "/data"
      assert settings.mode == :single
      assert settings.registration == :closed
      assert settings.handle_domain == "pds.example.com"
      assert settings.handle_domains == ["pds.example.com"]
      assert settings.crawler == []
      assert settings.admin_dids == []
      assert settings.repo_import_limit == 52_428_800
      assert settings.sync_blocks_limit == 16_777_216
      assert Config.source_config!(path)[:sync_blocks_max_bytes] == 16_777_216
      assert settings.firehose_replay_limit == 16_777_216
      assert settings.firehose_pending_frame_limit == 32
      assert settings.firehose_pending_byte_limit == 8_388_608
      assert settings.firehose_connection_rate_limit == 5
      assert settings.firehose_ip_connection_limit == 4
      assert settings.firehose_global_connection_limit == 8
      assert settings.proxy_response_limit == 8_388_608
      assert settings.default_appview == nil
      assert Config.source_config!(path)[:default_appview] == nil
      assert settings.trusted_proxies == [{127, 0, 0, 1}, {0, 0, 0, 0, 0, 0, 0, 1}]

      assert Keyword.take(Config.settings(settings), [:trusted_proxies]) == [
               trusted_proxies: ["127.0.0.1", "::1"]
             ]
    end

    test "configures a default appview as a did and service id" do
      path =
        file("""
        url_scheme = https
        hostname = pds.example.com
        port = 4000
        data_dir = /data
        default_appview = did:web:api.bsky.app#bsky_appview
        """)

      assert {:ok, effective} = Config.effective(path)
      assert effective.default_appview == "did:web:api.bsky.app#bsky_appview"

      assert Config.source_config!(path)[:default_appview] ==
               "did:web:api.bsky.app#bsky_appview"

      assert Config.settings(effective)[:default_appview] ==
               "did:web:api.bsky.app#bsky_appview"
    end

    test "rejects a default appview that is not a did and service id" do
      path =
        file("""
        url_scheme = https
        hostname = pds.example.com
        port = 4000
        data_dir = /data
        default_appview = https://api.bsky.app
        """)

      assert {:error, errors} = Config.effective(path)
      assert errors.default_appview =~ "line 5"
    end

    test "parses trusted proxy addresses and CIDRs" do
      path =
        file("""
        url_scheme = https
        hostname = pds.example.com
        port = 4000
        data_dir = /data
        trusted_proxies = 127.0.0.1, ::1, 172.16.0.0/12, fd00::/8
        """)

      expected = [
        {127, 0, 0, 1},
        {0, 0, 0, 0, 0, 0, 0, 1},
        {{172, 16, 0, 0}, 12},
        {{0xFD00, 0, 0, 0, 0, 0, 0, 0}, 8}
      ]

      assert {:ok, effective} = Config.effective(path)
      assert effective.trusted_proxies == expected
      assert Config.source_config!(path)[:trusted_proxies] == expected

      assert Keyword.take(Config.settings(effective), [:trusted_proxies]) == [
               trusted_proxies: ["127.0.0.1", "::1", "172.16.0.0/12", "fd00::/8"]
             ]
    end

    test "rejects invalid trusted proxy addresses and prefix lengths" do
      for bad <- ["not-an-ip", "172.16.0.0/33", "fd00::/129", "10.0.0.0/-1", "10.0.0.0/+8"] do
        path =
          file("""
          url_scheme = https
          hostname = pds.example.com
          port = 4000
          data_dir = /data
          trusted_proxies = 127.0.0.1, #{bad}
          """)

        assert {:error, errors} = Config.effective(path)
        assert errors.trusted_proxies =~ "line 5"
      end
    end

    test "configures the firehose replay byte budget" do
      path =
        file(
          "url_scheme = https\nhostname = pds.example.com\nport = 4000\ndata_dir = /data\nfirehose_replay_limit = 1234\n"
        )

      assert Config.source_config!(path)[:firehose_replay_max_bytes] == 1234
    end

    test "configures the sync blocks byte budget" do
      path =
        file("""
        url_scheme = https
        hostname = pds.example.com
        port = 4000
        data_dir = /data
        sync_blocks_limit = 67890
        """)

      assert Config.source_config!(path)[:sync_blocks_max_bytes] == 67890

      {:ok, effective} = Config.effective(path)

      assert Keyword.take(Config.settings(effective), [:sync_blocks_limit]) == [
               sync_blocks_limit: 67890
             ]
    end

    test "configures live firehose pending budgets" do
      path =
        file("""
        url_scheme = https
        hostname = pds.example.com
        port = 4000
        data_dir = /data
        firehose_pending_frame_limit = 12
        firehose_pending_byte_limit = 3456
        """)

      settings = Config.source_config!(path)

      assert Keyword.take(settings, [
               :firehose_pending_frame_limit,
               :firehose_pending_byte_limit
             ]) == [
               firehose_pending_frame_limit: 12,
               firehose_pending_byte_limit: 3456
             ]
    end

    test "configures firehose connection limits" do
      path =
        file("""
        url_scheme = https
        hostname = pds.example.com
        port = 4000
        data_dir = /data
        firehose_connection_rate_limit = 9
        firehose_ip_connection_limit = 3
        firehose_global_connection_limit = 20
        """)

      settings = Config.source_config!(path)

      assert Keyword.take(settings, [
               :firehose_connection_rate_limit,
               :firehose_ip_connection_limit,
               :firehose_global_connection_limit
             ]) == [
               firehose_connection_rate_limit: 9,
               firehose_ip_connection_limit: 3,
               firehose_global_connection_limit: 20
             ]
    end

    test "firehose connection accessors read runtime application settings" do
      keys = [
        firehose_connection_rate_limit: 8,
        firehose_ip_connection_limit: 2,
        firehose_global_connection_limit: 10
      ]

      previous =
        Enum.map(keys, fn {key, _value} -> {key, Application.fetch_env(:pesque, key)} end)

      on_exit(fn ->
        Enum.each(previous, fn
          {key, {:ok, value}} -> Application.put_env(:pesque, key, value)
          {key, :error} -> Application.delete_env(:pesque, key)
        end)
      end)

      Enum.each(keys, fn {key, value} -> Application.put_env(:pesque, key, value) end)

      assert Pesque.firehose_connection_rate_limit() == 8
      assert Pesque.firehose_ip_connection_limit() == 2
      assert Pesque.firehose_global_connection_limit() == 10
    end

    test "firehose pending budget accessors read runtime application settings" do
      keys = [
        firehose_pending_frame_limit: 8,
        firehose_pending_byte_limit: 4096
      ]

      previous =
        Enum.map(keys, fn {key, _value} -> {key, Application.fetch_env(:pesque, key)} end)

      on_exit(fn ->
        Enum.each(previous, fn
          {key, {:ok, value}} -> Application.put_env(:pesque, key, value)
          {key, :error} -> Application.delete_env(:pesque, key)
        end)
      end)

      Enum.each(keys, fn {key, value} -> Application.put_env(:pesque, key, value) end)

      assert Pesque.firehose_pending_frame_limit() == 8
      assert Pesque.firehose_pending_byte_limit() == 4096
    end

    test "sync blocks accessor reads runtime application settings" do
      previous = Application.fetch_env(:pesque, :sync_blocks_max_bytes)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:pesque, :sync_blocks_max_bytes, value)
          :error -> Application.delete_env(:pesque, :sync_blocks_max_bytes)
        end
      end)

      Application.delete_env(:pesque, :sync_blocks_max_bytes)
      assert Pesque.sync_blocks_max_bytes() == 16_777_216

      Application.put_env(:pesque, :sync_blocks_max_bytes, 1234)

      assert Pesque.sync_blocks_max_bytes() == 1234
    end

    test "refuses non-positive firehose connection limits" do
      for key <-
            ~w(firehose_connection_rate_limit firehose_ip_connection_limit firehose_global_connection_limit) do
        field = String.to_existing_atom(key)

        path =
          file("""
          url_scheme = https
          hostname = pds.example.com
          port = 4000
          data_dir = /data
          #{key} = 0
          """)

        assert {:error, errors} = Config.effective(path)
        assert Map.has_key?(errors, field)
        assert Map.fetch!(errors, field) =~ "greater than 0"
      end
    end

    test "refuses non-positive live firehose pending budgets" do
      for key <- ~w(firehose_pending_frame_limit firehose_pending_byte_limit) do
        field = String.to_existing_atom(key)

        path =
          file("""
          url_scheme = https
          hostname = pds.example.com
          port = 4000
          data_dir = /data
          #{key} = 0
          """)

        assert {:error, errors} = Config.effective(path)
        assert Map.has_key?(errors, field)
        assert Map.fetch!(errors, field) =~ "greater than 0"
      end
    end

    test "refuses a non-positive sync blocks byte budget" do
      path =
        file("""
        url_scheme = https
        hostname = pds.example.com
        port = 4000
        data_dir = /data
        sync_blocks_limit = 0
        """)

      assert {:error, errors} = Config.effective(path)
      assert Map.has_key?(errors, :sync_blocks_limit)
      assert errors.sync_blocks_limit =~ "greater than 0"
    end

    test "stores hostname and handle domain as strings while accepting URL forms" do
      path =
        file(
          "url_scheme = https\nhostname = https://pds.example.com/path\nhandle_domain = https://handles.example.com/path\nport = 4000\ndata_dir = /data\n"
        )

      assert {:ok, settings} = Config.effective(path)
      assert settings.hostname == "pds.example.com"
      assert settings.handle_domain == "handles.example.com"
      assert settings.handle_domains == ["handles.example.com"]
    end

    test "reads multiple handle domains and keeps the first as the primary" do
      path =
        file("""
        url_scheme = https
        hostname = pds.example.com
        handle_domains = Example.COM, https://handles.example.net/path, example.com
        port = 4000
        data_dir = /data
        """)

      assert {:ok, settings} = Config.effective(path)
      assert settings.handle_domain == "example.com"
      assert settings.handle_domains == ["example.com", "handles.example.net"]
      assert Config.source_config!(path)[:handle_domain] == "example.com"

      assert Config.source_config!(path)[:handle_domains] == [
               "example.com",
               "handles.example.net"
             ]
    end

    test "the legacy handle_domain populates the domain list" do
      path =
        file("""
        url_scheme = https
        hostname = pds.example.com
        handle_domain = handles.example.com
        port = 4000
        data_dir = /data
        """)

      assert {:ok, settings} = Config.effective(path)
      assert settings.handle_domains == ["handles.example.com"]
    end

    test "refuses ambiguous or empty handle domain configuration" do
      for setting <- [
            "handle_domain = one.example.com\nhandle_domains = two.example.com",
            "handle_domains ="
          ] do
        path =
          file("""
          url_scheme = https
          hostname = pds.example.com
          #{setting}
          port = 4000
          data_dir = /data
          """)

        if setting == "handle_domains =" do
          assert {:error, {:missing_value, 3}} = Config.parse(File.read!(path))
        else
          assert {:error, errors} = Config.effective(path)
          assert errors.handle_domains =~ "cannot be combined"
        end
      end
    end

    test "rejects a hostname the previous URI type could not cast" do
      path = file("url_scheme = https\nhostname = not a uri\nport = 4000\ndata_dir = /data\n")

      assert {:error, errors} = Config.effective(path)
      assert errors.hostname =~ "line 2"
    end

    test "refuses a missing file" do
      path = Path.join(System.tmp_dir!(), "pesque-missing-#{unique()}.conf")

      assert {:error, {:missing_file, ^path}} = Config.effective(path)
    end

    test "names the setting and line of a value it cannot use" do
      path =
        file("""
        url_scheme = ftp
        hostname = pds.example.com
        port = 0
        data_dir = /data
        """)

      assert {:error, errors} = Config.effective(path)
      assert errors.url_scheme =~ "line 1"
      assert errors.port =~ "line 3"
    end

    test "raises a config error with the file and the setting" do
      path =
        file("""
        url_scheme = https
        hostname = pds.example.com
        port = 0
        data_dir = /data
        """)

      error = assert_raise Pesque.Config.Error, fn -> Config.effective!(path) end

      assert Exception.message(error) =~ path
      assert Exception.message(error) =~ "port"
    end
  end

  describe "advertised origin" do
    test "uses the scheme's default port on a public hostname" do
      settings = Config.source_config!(file())

      assert settings[:public_url] == "https://pds.example.com"

      assert settings[PesqueWeb.Endpoint][:url] == [
               host: "pds.example.com",
               scheme: "https",
               port: 443
             ]
    end

    test "keeps the listening port for loopback development" do
      path = file("url_scheme = http\nhostname = localhost\nport = 4000\ndata_dir = data\n")

      settings = Config.source_config!(path)

      assert settings[:public_url] == "http://localhost:4000"

      assert settings[PesqueWeb.Endpoint][:url] == [
               host: "localhost",
               scheme: "http",
               port: 4000
             ]
    end

    test "keeps the listening port on a private host" do
      path = file("url_scheme = http\nhostname = 192.168.1.10\nport = 4000\ndata_dir = data\n")

      assert Config.source_config!(path)[:public_url] == "http://192.168.1.10:4000"
    end
  end

  describe "email delivery" do
    test "defaults to operator-delivered tokens" do
      settings = Config.source_config!(file())

      assert settings[:email_delivery] == :log
    end

    test "configures a verified STARTTLS SMTP relay" do
      path =
        file("""
        url_scheme = https
        hostname = pds.example.com
        port = 4000
        data_dir = /data
        email_delivery = smtp
        email_from = pds@example.com
        smtp_host = smtp.example.com
        smtp_port = 587
        smtp_username = pds@example.com
        smtp_password = secret
        smtp_tls = starttls
        """)

      settings = Config.source_config!(path)

      assert settings[:email_delivery] == :smtp
      assert settings[:email_from] == "pds@example.com"
      assert settings[Pesque.Mailer][:adapter] == Swoosh.Adapters.SMTP
      assert settings[Pesque.Mailer][:relay] == "smtp.example.com"
      assert settings[Pesque.Mailer][:port] == 587
      assert settings[Pesque.Mailer][:username] == "pds@example.com"
      assert settings[Pesque.Mailer][:password] == "secret"
      assert settings[Pesque.Mailer][:tls] == :always
      refute settings[Pesque.Mailer][:ssl]
    end

    test "reads the SMTP password from a file without displaying it" do
      password = secret(" smtp-secret\n")

      path =
        file("""
        url_scheme = https
        hostname = pds.example.com
        port = 4000
        data_dir = /data
        email_delivery = smtp
        email_from = pds@example.com
        smtp_host = smtp.example.com
        smtp_username = pds@example.com
        smtp_password_file = #{password}
        """)

      assert {:ok, effective} = Config.effective(path)
      settings = Config.source_config!(path)

      assert settings[Pesque.Mailer][:password] == " smtp-secret"
      refute Keyword.has_key?(Config.settings(effective), :smtp_password)
      refute inspect(Config.settings(effective)) =~ "smtp-secret"
    end

    test "rejects duplicate, missing and empty SMTP password sources" do
      empty = secret("")

      for extra <- [
            "smtp_password = one\nsmtp_password_file = #{secret("two")}\n",
            "smtp_password_file = /definitely/missing/pesque-password\n",
            "smtp_password_file = #{empty}\n"
          ] do
        path =
          file(
            "url_scheme = https\nhostname = pds.example.com\nport = 4000\ndata_dir = /data\n" <>
              "email_delivery = smtp\nemail_from = pds@example.com\nsmtp_host = smtp.example.com\n" <>
              extra
          )

        assert {:error, errors} = Config.effective(path)
        assert Map.has_key?(errors, :smtp_password_file)
      end
    end

    test "SMTP requires a sender and relay and refuses unsafe TLS" do
      for extra <- [
            "email_delivery = smtp\n",
            "email_delivery = smtp\nemail_from = pds@example.com\nsmtp_host = smtp.example.com\nsmtp_tls = never\n"
          ] do
        path =
          file(
            "url_scheme = https\nhostname = pds.example.com\nport = 4000\ndata_dir = /data\n" <>
              extra
          )

        assert {:error, _errors} = Config.effective(path)
      end
    end
  end

  describe "init/1" do
    test "carries the PDS_CONFIG lookup into the boot" do
      assert Config.init({:system, "PDS_CONFIG"}) == {:system, "PDS_CONFIG"}
    end
  end

  describe "template/0" do
    test "the committed example is the template" do
      assert File.read!("pesque.conf.example") == Config.template()
    end

    test "the template parses as the required settings" do
      assert {:ok, values} = Config.parse(Config.template())

      assert values == %{
               "url_scheme" => {"https", 4},
               "hostname" => {"pds.example.com", 5},
               "port" => {"4000", 8},
               "data_dir" => {"/data", 11}
             }
    end
  end

  defp file(
         text \\ "url_scheme = https\nhostname = pds.example.com\nport = 4000\ndata_dir = /data\n"
       ) do
    path = Path.join(System.tmp_dir!(), "pesque-#{unique()}.conf")
    File.write!(path, text)
    on_exit(fn -> File.rm(path) end)
    path
  end

  defp unique, do: System.unique_integer([:positive])

  defp secret(text) do
    path = Path.join(System.tmp_dir!(), "pesque-secret-#{unique()}")
    File.write!(path, text)
    on_exit(fn -> File.rm(path) end)
    path
  end
end
