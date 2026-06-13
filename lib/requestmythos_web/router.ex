defmodule RequestmythosWeb.Router do
  use RequestmythosWeb, :router

  import RequestmythosWeb.UserAuth

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :put_root_layout, html: {RequestmythosWeb.Layouts, :root}
    plug :protect_from_forgery
    plug :put_secure_browser_headers
    plug :fetch_current_scope_for_user
  end

  pipeline :api do
    plug :accepts, ["json"]
  end

  # Proxy API: no browser/CSRF plugs; ProxyAuth handles authentication.
  pipeline :proxy_api do
    plug :accepts, ["json"]
    plug RequestmythosWeb.Plugs.ProxyAuth
  end

  scope "/proxy", RequestmythosWeb do
    pipe_through :proxy_api

    post "/v1/messages", ProxyController, :messages
  end

  # Passthrough: forwards client's OWN credential to Anthropic; gated off in prod.
  pipeline :passthrough do
    plug RequestmythosWeb.Plugs.PassthroughGate
  end

  scope "/passthrough", RequestmythosWeb do
    pipe_through :passthrough

    post "/v1/messages", PassthroughController, :messages
    post "/v1/messages/count_tokens", PassthroughController, :count_tokens
    match :*, "/v1/*path", PassthroughController, :forward
  end

  scope "/", RequestmythosWeb do
    pipe_through :browser

    get "/", PageController, :home
  end

  # Other scopes may use custom stacks.
  # scope "/api", RequestmythosWeb do
  #   pipe_through :api
  # end

  # Enable LiveDashboard and Swoosh mailbox preview in development
  if Application.compile_env(:requestmythos, :dev_routes) do
    # If you want to use the LiveDashboard in production, you should put
    # it behind authentication and allow only admins to access it.
    # If your application does not have an admins-only section yet,
    # you can use Plug.BasicAuth to set up some basic authentication
    # as long as you are also using SSL (which you should anyway).
    import Phoenix.LiveDashboard.Router

    scope "/dev" do
      pipe_through :browser

      live_dashboard "/dashboard", metrics: RequestmythosWeb.Telemetry
      forward "/mailbox", Plug.Swoosh.MailboxPreview
    end
  end

  ## Authentication routes

  scope "/", RequestmythosWeb do
    pipe_through [:browser, :require_authenticated_user]

    live_session :require_authenticated_user,
      on_mount: [{RequestmythosWeb.UserAuth, :require_authenticated}] do
      live "/users/settings", UserLive.Settings, :edit
      live "/users/settings/confirm-email/:token", UserLive.Settings, :confirm_email
      live "/orgs/:slug/credential", OrgCredentialLive, :edit
    end

    post "/users/update-password", UserSessionController, :update_password

    post "/orgs", OrgController, :create
  end

  scope "/", RequestmythosWeb do
    pipe_through [:browser, :require_authenticated_user]

    live_session :org,
      on_mount: [{RequestmythosWeb.UserAuth, :require_authenticated}, {RequestmythosWeb.OrgScope, :default}] do
      live "/orgs/:slug", DashboardLive, :index
      live "/orgs/:slug/requests", RequestsLive, :index
      live "/orgs/:slug/admin", AdminLive, :index
      live "/orgs/:slug/usage", UsageLive, :index
    end
  end

  scope "/", RequestmythosWeb do
    pipe_through [:browser]

    live_session :current_user,
      on_mount: [{RequestmythosWeb.UserAuth, :mount_current_scope}] do
      live "/users/register", UserLive.Registration, :new
      live "/users/log-in", UserLive.Login, :new
      live "/users/log-in/:token", UserLive.Confirmation, :new
    end

    post "/users/log-in", UserSessionController, :create
    delete "/users/log-out", UserSessionController, :delete
  end
end
