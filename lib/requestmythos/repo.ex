defmodule Requestmythos.Repo do
  use Ecto.Repo,
    otp_app: :requestmythos,
    adapter: Ecto.Adapters.Postgres
end
