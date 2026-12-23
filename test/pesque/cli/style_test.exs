defmodule Pesque.Cli.StyleTest do
  use ExUnit.Case, async: false

  alias Pesque.Cli.Style

  setup do
    previous_ansi = Application.get_env(:elixir, :ansi_enabled)
    Style.put_color(nil)

    on_exit(fn ->
      Style.put_color(nil)

      if previous_ansi == nil do
        Application.delete_env(:elixir, :ansi_enabled)
      else
        Application.put_env(:elixir, :ansi_enabled, previous_ansi)
      end
    end)

    :ok
  end

  describe "color_enabled?/1" do
    test "requires ANSI support and a terminal" do
      Application.put_env(:elixir, :ansi_enabled, true)

      assert Style.color_enabled?(env: %{}, tty: true)
      refute Style.color_enabled?(env: %{}, tty: false)
    end

    test "NO_COLOR and TERM=dumb disable color" do
      Application.put_env(:elixir, :ansi_enabled, true)

      refute Style.color_enabled?(env: %{"NO_COLOR" => "1"}, tty: true)
      assert Style.color_enabled?(env: %{"NO_COLOR" => ""}, tty: true)
      refute Style.color_enabled?(env: %{"TERM" => "dumb"}, tty: true)
      assert Style.color_enabled?(env: %{"TERM" => "xterm"}, tty: true)
    end

    test "FORCE_COLOR enables color without a terminal, except for zero" do
      Application.put_env(:elixir, :ansi_enabled, true)

      assert Style.color_enabled?(env: %{"FORCE_COLOR" => "1"}, tty: false)
      assert Style.color_enabled?(env: %{"FORCE_COLOR" => "yes"}, tty: false)
      refute Style.color_enabled?(env: %{"FORCE_COLOR" => "0"}, tty: false)
      refute Style.color_enabled?(env: %{"FORCE_COLOR" => ""}, tty: false)
    end

    test "NO_COLOR wins over FORCE_COLOR" do
      Application.put_env(:elixir, :ansi_enabled, true)

      refute Style.color_enabled?(
               env: %{"NO_COLOR" => "1", "FORCE_COLOR" => "1"},
               tty: true
             )
    end

    test "put_color overrides auto-detection and nil restores it" do
      Application.put_env(:elixir, :ansi_enabled, false)

      Style.put_color(true)
      assert Style.color_enabled?(env: %{}, tty: false)

      Style.put_color(false)
      refute Style.color_enabled?(env: %{}, tty: true)

      assert Style.color_enabled?(color: true, env: %{}, tty: false)
      refute Style.color_enabled?(color: false, env: %{}, tty: true)

      Style.put_color(nil)
      refute Style.color_enabled?(env: %{}, tty: false)
    end
  end

  describe "semantic helpers" do
    test "wrap text with the matching ANSI style when enabled" do
      Style.put_color(true)
      reset = IO.ANSI.reset()

      assert Style.ok("ok") == IO.ANSI.green() <> "ok" <> reset
      assert Style.warn("warn") == IO.ANSI.yellow() <> "warn" <> reset
      assert Style.fail("fail") == IO.ANSI.bright() <> IO.ANSI.red() <> "fail" <> reset
      assert Style.error("error") == IO.ANSI.bright() <> IO.ANSI.red() <> "error" <> reset
      assert Style.heading("heading") == IO.ANSI.bright() <> "heading" <> reset
      assert Style.dim("dim") == IO.ANSI.faint() <> "dim" <> reset
    end

    test "answer plain text when color is disabled" do
      Style.put_color(false)

      for helper <- [
            &Style.ok/1,
            &Style.warn/1,
            &Style.fail/1,
            &Style.error/1,
            &Style.heading/1,
            &Style.dim/1
          ] do
        assert helper.("plain") == "plain"
      end
    end
  end

  describe "human_bytes/1" do
    test "uses the largest binary unit with one decimal place" do
      assert Style.human_bytes(0) == "0 B"
      assert Style.human_bytes(1023) == "1023 B"
      assert Style.human_bytes(1024) == "1.0 KiB"
      assert Style.human_bytes(1536) == "1.5 KiB"
      assert Style.human_bytes(1024 * 1024) == "1.0 MiB"
      assert Style.human_bytes(1536 * 1024) == "1.5 MiB"
      assert Style.human_bytes(1024 * 1024 * 1024) == "1.0 GiB"
      assert Style.human_bytes(3 * 1024 * 1024 * 1024) == "3.0 GiB"
    end
  end
end
