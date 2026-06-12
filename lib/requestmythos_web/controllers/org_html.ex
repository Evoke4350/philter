defmodule RequestmythosWeb.OrgHTML do
  @moduledoc """
  This module contains pages rendered by OrgController.

  See the `org_html` directory for all templates available.
  """
  use RequestmythosWeb, :html

  embed_templates "org_html/*"
end
