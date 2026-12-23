defmodule Joseph.Secrets.Rule do
  @moduledoc """
  One compiled rule of `Joseph.Secrets.RuleSet`: a gitleaks rule
  (`source: :gitleaks`) or one of Joseph's (`source: :joseph`, see
  `Joseph.Secrets.Rules`).
  """

  defstruct [
    :id,
    :source,
    :regex,
    :names,
    :secret,
    :secret_group,
    :entropy,
    :extend,
    :require,
    :reject,
    :near,
    :record,
    :prose,
    :query,
    :allow,
    :gate,
    prefix: 0,
    keywords: [],
    allowlists: [],
    marker: :plain
  ]
end
