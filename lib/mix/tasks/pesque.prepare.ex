defmodule Mix.Tasks.Pesque.Prepare do
  use Mix.Task

  @shortdoc "Prepares storage, keys and the database"

  @requirements ["app.config"]

  @impl true
  def run([]) do
    previous_level = Logger.level()

    # Test preparation is not the system under test. Keep genuine errors, but
    # do not print every migration and query before ExUnit starts capturing logs.
    if Mix.env() == :test, do: Logger.configure(level: :error)

    try do
      {:ok, _apps} = Application.ensure_all_started(:crypto)
      Pesque.Release.prepare()
    after
      if Mix.env() != :test, do: Logger.configure(level: previous_level)
    end
  end

  def run(_args) do
    Mix.raise("usage: mix pesque.prepare")
  end
end
