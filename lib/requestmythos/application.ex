defmodule Requestmythos.Application do
  # See https://elixir.hexdocs.pm/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    children = [
      RequestmythosWeb.Telemetry,
      Requestmythos.Repo,
      Requestmythos.Vault,
      {DNSCluster, query: Application.get_env(:requestmythos, :dns_cluster_query) || :ignore},
      {Finch, name: Requestmythos.Finch, pools: %{:default => [size: 50, count: 1]}},
      {Phoenix.PubSub, name: Requestmythos.PubSub},
      # Start a worker by calling: Requestmythos.Worker.start_link(arg)
      # {Requestmythos.Worker, arg},
      # Start to serve requests, typically the last entry
      RequestmythosWeb.Endpoint
    ]

    # See https://elixir.hexdocs.pm/Supervisor.html
    # for other strategies and supported options
    opts = [strategy: :one_for_one, name: Requestmythos.Supervisor]
    Supervisor.start_link(children, opts)
  end

  # Tell Phoenix to update the endpoint configuration
  # whenever the application is updated.
  @impl true
  def config_change(changed, _new, removed) do
    RequestmythosWeb.Endpoint.config_change(changed, removed)
    :ok
  end
end
