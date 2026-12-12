defmodule Joseph.Widgets.Spec do
  @moduledoc """
  What a widget may say, and the checks on it.

  A widget's spec is JSON: a title and a few settings, the data slots it
  declares (`data.values`, a map from a slot's name to its type), and a
  `body`, one node of the layout. A node is an object with a `type` from
  `@nodes`, and each of its fields has a kind that says what it takes. The
  checks (`validate/1`) and the JSON Schema that agents are given
  (`json_schema/0`) are both made from that one table, so they cannot
  disagree.

  Wherever a node takes a value, it takes a literal of the right type or a
  binding to a declared slot, `{"$value": "eaten"}`. Nothing else is
  allowed: an unknown key, an unknown type, a binding to a slot that is not
  declared or is of the wrong type, or a string over its length is a
  problem, reported with its JSON path. No field takes HTML, CSS, a class
  name or a colour. Icons come from `icons/0`, because `<.icon>` turns
  the name into a class; the names are written out in full here so that
  Tailwind finds them (`assets/css/app.css` reads this folder).

  A spec that passes comes back with only the keys it may have, and
  `size` filled in.
  """

  @value_types ~w(number string boolean instant markdown)
  @tones ~w(ok warn bad info neutral)
  @formats ~w(number integer percent duration bytes currency)
  @gaps ~w(s m l)

  @icons ~w(
    hero-academic-cap hero-arrow-trending-down hero-arrow-trending-up hero-banknotes
    hero-battery-0 hero-battery-50 hero-battery-100 hero-beaker hero-bell hero-bolt
    hero-book-open hero-briefcase hero-bug-ant hero-building-office hero-cake
    hero-calendar hero-calendar-days hero-camera hero-chart-bar hero-chart-pie
    hero-check-circle hero-circle-stack hero-clipboard-document-check hero-clock
    hero-cloud hero-cloud-arrow-up hero-code-bracket hero-cog-6-tooth hero-command-line
    hero-cpu-chip hero-credit-card hero-currency-pound hero-document-text hero-envelope
    hero-exclamation-triangle hero-face-smile hero-film hero-fire hero-flag hero-gift
    hero-globe-alt hero-hand-thumb-up hero-heart hero-home hero-inbox
    hero-information-circle hero-light-bulb hero-link hero-list-bullet hero-lock-closed
    hero-map-pin hero-moon hero-musical-note hero-newspaper hero-pause hero-play
    hero-presentation-chart-line hero-rocket-launch hero-scale hero-server
    hero-server-stack hero-shield-check hero-shopping-cart hero-signal hero-sparkles
    hero-squares-2x2 hero-star hero-sun hero-ticket hero-trophy hero-truck hero-user
    hero-users hero-wifi hero-wrench-screwdriver hero-x-circle
  )

  @id ~r/\A[a-z0-9][a-z0-9-]{0,47}\z/
  @slot ~r/\A[a-z][a-z0-9_]{0,31}\z/
  @duration ~r/\A([1-9][0-9]{0,3})([smhdw])\z/
  @currency ~r/\A[A-Z]{3}\z/

  @max_children 20
  @max_slots 50
  @max_string 500
  @max_markdown 8 * 1024

  # Field kinds:
  #   :nodes             a list of nodes
  #   {:value, types}    a literal of one of `types`, or a binding to a slot of one
  #   {:text, max}       a line of plain text, at most `max` characters
  #   {:enum, choices}
  #   {:integer, min, max}
  #   :currency          an ISO 4217 code
  #   :tones             a map from a value to a tone
  #   :thresholds        [{"at": fraction, "tone": tone}]
  @label {:text, 60}
  @unit {:text, 16}

  @nodes %{
    "stack" => %{
      required: ["children"],
      doc: "Nodes one above the other.",
      fields: %{"children" => :nodes, "gap" => {:enum, @gaps}}
    },
    "row" => %{
      required: ["children"],
      doc: "Nodes side by side, wrapping onto more lines when narrow.",
      fields: %{
        "children" => :nodes,
        "gap" => {:enum, @gaps},
        "align" => {:enum, ~w(start centre end)}
      }
    },
    "markdown" => %{
      required: ["text"],
      doc:
        "Text, lists, tables and links, as Markdown. Links go only to http, https and " <>
          "mailto addresses, and any HTML is shown as written.",
      fields: %{"text" => {:value, ~w(markdown string)}}
    },
    "stat" => %{
      required: ["value"],
      doc: "One figure, large, with an optional change beside it.",
      fields: %{
        "value" => {:value, ~w(number string)},
        "label" => @label,
        "format" => {:enum, @formats},
        "decimals" => {:integer, 0, 6},
        "currency" => :currency,
        "unit" => @unit,
        "delta" => {:value, ~w(number)},
        "good" => {:enum, ~w(up down)}
      }
    },
    "progress" => %{
      required: ["value", "max"],
      doc: "A figure against a target, as a bar.",
      fields: %{
        "value" => {:value, ~w(number)},
        "max" => {:value, ~w(number)},
        "label" => @label,
        "format" => {:enum, @formats},
        "decimals" => {:integer, 0, 6},
        "currency" => :currency,
        "unit" => @unit,
        "show" => {:enum, ~w(value percent remaining)},
        "over" => {:enum, @tones},
        "thresholds" => :thresholds
      }
    },
    "status" => %{
      required: ["value"],
      doc:
        "A state in words, with an icon and a colour from tones, which maps each value " <>
          "to ok, warn, bad, info or neutral. A value not in tones shows as unknown.",
      fields: %{
        "value" => {:value, ~w(string boolean)},
        "label" => @label,
        "tones" => :tones
      }
    },
    "timestamp" => %{
      required: ["value"],
      doc:
        "An instant, shown in the reader's time zone: relative (in 3 d 4 h, 2 h ago), " <>
          "absolute (the date and time), or countdown (3 d 4 h to go).",
      fields: %{
        "value" => {:value, ~w(instant)},
        "label" => @label,
        "style" => {:enum, ~w(relative absolute countdown)}
      }
    }
  }

  @top %{
    "title" => {:text, 80},
    "description" => {:text, 280},
    "icon" => {:enum, @icons},
    "size" => {:enum, ~w(half full)},
    "tz" => :zone,
    "stale_after" => :duration,
    "data" => :data,
    "body" => :node
  }

  def node_types, do: @nodes |> Map.keys() |> Enum.sort()
  def value_types, do: @value_types
  def icons, do: @icons
  def tones, do: @tones
  def max_markdown, do: @max_markdown

  @doc "Whether `id` may name a widget."
  def id?(id) when is_binary(id), do: Regex.match?(@id, id)
  def id?(_id), do: false

  @doc """
  A duration such as `30m` or `2h` in seconds, or `nil`. The units are
  `s`, `m`, `h`, `d` and `w`.
  """
  def seconds(text) when is_binary(text) do
    case Regex.run(@duration, text) do
      [_, n, unit] -> String.to_integer(n) * unit_seconds(unit)
      nil -> nil
    end
  end

  def seconds(_text), do: nil

  defp unit_seconds("s"), do: 1
  defp unit_seconds("m"), do: 60
  defp unit_seconds("h"), do: 3600
  defp unit_seconds("d"), do: 86_400
  defp unit_seconds("w"), do: 604_800

  @doc """
  Checks a spec. Returns `{:ok, spec}` with the spec as it will be kept, or
  `{:error, problems}`, a list of `%{path: json_pointer, message: text}`.

  `limits` may give `:max_nodes` (60) and `:max_depth` (6).
  """
  def validate(spec, limits \\ []) do
    max_nodes = Keyword.get(limits, :max_nodes, 60)
    max_depth = Keyword.get(limits, :max_depth, 6)

    if is_map(spec) do
      slots = declared(spec["data"])

      problems =
        unknown_keys(spec, Map.keys(@top), "") ++
          required(spec, ["title", "body"], "") ++
          Enum.flat_map(@top, fn {key, kind} ->
            if Map.has_key?(spec, key),
              do: check_top(kind, spec[key], "/" <> key, slots),
              else: []
          end)

      count = count_nodes(spec["body"])

      problems =
        problems ++
          if(count > max_nodes,
            do: [
              problem("/body", "the body has #{count} nodes; at most #{max_nodes} are allowed")
            ],
            else: []
          ) ++
          if(depth(spec["body"]) > max_depth,
            do: [problem("/body", "the body is nested more than #{max_depth} levels deep")],
            else: []
          )

      if problems == [] do
        {:ok,
         spec
         |> Map.take(Map.keys(@top))
         |> Map.put_new("size", "half")
         |> Map.put("data", %{"values" => slots})}
      else
        {:error, problems}
      end
    else
      {:error, [problem("", "the spec must be a JSON object")]}
    end
  end

  @doc """
  Checks a change to a widget's values against the slots `declared` (a
  map from name to type). `nil` for a value removes it. Returns
  `{:ok, values}` or `{:error, problems}`.
  """
  def validate_values(values, declared) when is_map(values) do
    problems =
      Enum.flat_map(values, fn {name, value} ->
        path = "/values/" <> to_string(name)

        case declared[name] do
          nil ->
            [problem(path, "the widget declares no value #{inspect(name)}#{choices(declared)}")]

          _type when is_nil(value) ->
            []

          type ->
            if literal?(value, type),
              do: [],
              else: [problem(path, "expected #{article(type)}, got #{describe(value)}")]
        end
      end)

    if problems == [],
      do: {:ok, Map.new(values, fn {k, v} -> {k, normal(v, declared[k])} end)},
      else: {:error, problems}
  end

  def validate_values(_values, _declared),
    do: {:error, [problem("/values", "values must be an object of name to value")]}

  defp choices(declared) when map_size(declared) == 0, do: "; it declares none"

  defp choices(declared),
    do: "; it has: " <> (declared |> Map.keys() |> Enum.sort() |> Enum.join(", "))

  # An instant is kept in UTC, so that the file reads the same whatever
  # offset the agent gave.
  defp normal(value, "instant") do
    {:ok, at, _offset} = DateTime.from_iso8601(value)
    at |> DateTime.truncate(:second) |> DateTime.to_iso8601()
  end

  defp normal(value, _type), do: value

  @doc "Whether `value` is a literal of the value type `type`."
  def literal?(value, "number"), do: is_number(value)

  def literal?(value, "string"),
    do: is_binary(value) and String.length(value) <= @max_string

  def literal?(value, "boolean"), do: is_boolean(value)

  def literal?(value, "instant"),
    do: is_binary(value) and match?({:ok, _at, _offset}, DateTime.from_iso8601(value))

  def literal?(value, "markdown"), do: is_binary(value) and byte_size(value) <= @max_markdown
  def literal?(_value, _type), do: false

  # The slots a spec declares, as far as they are well formed. A bad one
  # is reported by check_top(:data, ...).
  defp declared(%{"values" => %{} = values}) do
    for {name, type} <- values,
        is_binary(name),
        Regex.match?(@slot, name),
        type in @value_types,
        into: %{},
        do: {name, type}
  end

  defp declared(_data), do: %{}

  defp check_top({:text, max}, value, path, _slots), do: text(value, max, path)
  defp check_top({:enum, choices}, value, path, _slots), do: enum(value, choices, path)

  defp check_top(:zone, value, path, _slots) do
    if is_binary(value) and Joseph.Schedules.Zone.valid?(value),
      do: [],
      else: [problem(path, "expected an IANA time zone such as Europe/London")]
  end

  defp check_top(:duration, value, path, _slots) do
    if seconds(value),
      do: [],
      else: [problem(path, "expected a length of time such as 30m, 2h or 1d")]
  end

  defp check_top(:data, %{} = data, path, _slots) do
    unknown_keys(data, ["values"], path) ++
      case data["values"] do
        nil ->
          []

        %{} = values when map_size(values) > @max_slots ->
          [problem(path <> "/values", "at most #{@max_slots} values may be declared")]

        %{} = values ->
          Enum.flat_map(values, fn {name, type} ->
            slot_path = path <> "/values/" <> name

            cond do
              not Regex.match?(@slot, name) ->
                [
                  problem(
                    slot_path,
                    "a value's name is a lower-case letter, then letters, digits and _, " <>
                      "at most 32 characters"
                  )
                ]

              type not in @value_types ->
                [problem(slot_path, "the type must be one of " <> Enum.join(@value_types, ", "))]

              true ->
                []
            end
          end)

        _other ->
          [problem(path <> "/values", "expected an object of name to type")]
      end
  end

  defp check_top(:data, _data, path, _slots), do: [problem(path, "expected an object")]
  defp check_top(:node, node, path, slots), do: check_node(node, path, slots)

  defp check_node(%{"type" => type} = node, path, slots) when is_map_key(@nodes, type) do
    %{fields: fields, required: required} = @nodes[type]

    unknown_keys(node, ["type" | Map.keys(fields)], path) ++
      required(node, required, path) ++
      Enum.flat_map(fields, fn {key, kind} ->
        if Map.has_key?(node, key),
          do: check_field(kind, node[key], path <> "/" <> key, slots),
          else: []
      end)
  end

  defp check_node(%{"type" => type}, path, _slots),
    do: [
      problem(
        path <> "/type",
        "unknown node type #{inspect(type)}; the types are " <> Enum.join(node_types(), ", ")
      )
    ]

  defp check_node(%{}, path, _slots), do: [problem(path, "a node needs a type")]
  defp check_node(_node, path, _slots), do: [problem(path, "expected a node, an object")]

  defp check_field(:nodes, children, path, slots) when is_list(children) do
    if length(children) > @max_children do
      [problem(path, "at most #{@max_children} children are allowed")]
    else
      children
      |> Enum.with_index()
      |> Enum.flat_map(fn {child, i} -> check_node(child, "#{path}/#{i}", slots) end)
    end
  end

  defp check_field(:nodes, _children, path, _slots),
    do: [problem(path, "expected a list of nodes")]

  defp check_field({:value, types}, %{"$value" => name} = binding, path, slots) do
    cond do
      map_size(binding) != 1 ->
        [problem(path, "a binding has $value alone")]

      not is_binary(name) ->
        [problem(path <> "/$value", "expected the name of a declared value")]

      not Map.has_key?(slots, name) ->
        [problem(path <> "/$value", "unknown value #{inspect(name)}#{choices(slots)}")]

      slots[name] not in types ->
        [
          problem(
            path <> "/$value",
            "the value #{name} is #{article(slots[name])}, and this takes " <>
              Enum.map_join(types, " or ", &article/1)
          )
        ]

      true ->
        []
    end
  end

  defp check_field({:value, types}, value, path, _slots) do
    if Enum.any?(types, &literal?(value, &1)),
      do: [],
      else: [
        problem(
          path,
          "expected #{Enum.map_join(types, " or ", &article/1)}, or a binding such as " <>
            ~s({"$value": "name"}) <> ", got #{describe(value)}"
        )
      ]
  end

  defp check_field({:text, max}, value, path, _slots), do: text(value, max, path)
  defp check_field({:enum, choices}, value, path, _slots), do: enum(value, choices, path)

  defp check_field({:integer, min, max}, value, path, _slots) do
    if is_integer(value) and value in min..max,
      do: [],
      else: [problem(path, "expected a whole number from #{min} to #{max}")]
  end

  defp check_field(:currency, value, path, _slots) do
    if is_binary(value) and Regex.match?(@currency, value),
      do: [],
      else: [problem(path, "expected an ISO 4217 code such as GBP")]
  end

  defp check_field(:tones, %{} = tones, path, _slots) do
    if map_size(tones) > 20 do
      [problem(path, "at most 20 tones are allowed")]
    else
      Enum.flat_map(tones, fn {value, tone} ->
        text(value, 60, path) ++ enum(tone, @tones, path <> "/" <> value)
      end)
    end
  end

  defp check_field(:tones, _tones, path, _slots),
    do: [problem(path, "expected an object of value to tone")]

  defp check_field(:thresholds, list, path, _slots) when is_list(list) and length(list) <= 5 do
    list
    |> Enum.with_index()
    |> Enum.flat_map(fn
      {%{"at" => at, "tone" => tone} = item, i} when is_number(at) and at >= 0 and at <= 10 ->
        unknown_keys(item, ["at", "tone"], "#{path}/#{i}") ++
          enum(tone, @tones, "#{path}/#{i}/tone")

      {_item, i} ->
        [
          problem(
            "#{path}/#{i}",
            ~s(expected {"at": a fraction of max from 0 to 10, "tone": a tone})
          )
        ]
    end)
  end

  defp check_field(:thresholds, _list, path, _slots),
    do: [problem(path, "expected a list of at most 5 thresholds")]

  # A line of text: no control characters, at most `max` characters.
  defp text(value, max, path) do
    cond do
      not is_binary(value) ->
        [problem(path, "expected text")]

      String.length(value) > max ->
        [problem(path, "at most #{max} characters are allowed")]

      String.match?(value, ~r/[\x00-\x1f\x7f]/) ->
        [problem(path, "a line of text cannot hold control characters or line breaks")]

      true ->
        []
    end
  end

  defp enum(value, choices, path) do
    if value in choices,
      do: [],
      else: [problem(path, "expected one of " <> Enum.join(choices, ", "))]
  end

  defp unknown_keys(map, allowed, path) do
    for key <- Map.keys(map), key not in allowed do
      problem(
        path <> "/" <> to_string(key),
        "unknown key #{inspect(key)}; allowed here: " <> Enum.join(Enum.sort(allowed), ", ")
      )
    end
  end

  defp required(map, keys, path) do
    for key <- keys, not Map.has_key?(map, key), do: problem(path <> "/" <> key, "is required")
  end

  defp count_nodes(%{"type" => _} = node) do
    1 + (node |> children() |> Enum.map(&count_nodes/1) |> Enum.sum())
  end

  defp count_nodes(_node), do: 0

  defp depth(%{"type" => _} = node) do
    1 + (node |> children() |> Enum.map(&depth/1) |> Enum.max(fn -> 0 end))
  end

  defp depth(_node), do: 0

  defp children(%{"children" => children}) when is_list(children), do: children
  defp children(_node), do: []

  defp problem(path, message), do: %{path: path, message: message}

  defp article("instant"), do: "an instant"
  defp article(type), do: "a " <> type

  defp describe(value) when is_binary(value), do: "text"
  defp describe(value) when is_number(value), do: "a number"
  defp describe(value) when is_boolean(value), do: "true or false"
  defp describe(nil), do: "null"
  defp describe(value) when is_list(value), do: "a list"
  defp describe(value) when is_map(value), do: "an object"

  # The JSON Schema --------------------------------------------------------

  @doc """
  The JSON Schema of a spec, made from the same table as the checks. The
  checks also count the nodes and their depth, which the schema cannot.
  """
  def json_schema do
    %{
      "$schema" => "https://json-schema.org/draft/2020-12/schema",
      "type" => "object",
      "additionalProperties" => false,
      "required" => ["title", "body"],
      "properties" => %{
        "title" => schema({:text, 80}),
        "description" => schema({:text, 280}),
        "icon" => schema({:enum, @icons}),
        "size" =>
          Map.put(
            schema({:enum, ~w(half full)}),
            "description",
            "The width it takes. half by default."
          ),
        "tz" => %{
          "type" => "string",
          "description" => "The IANA time zone its days are counted in, such as Europe/London."
        },
        "stale_after" => %{
          "type" => "string",
          "pattern" => "^[1-9][0-9]{0,3}[smhdw]$",
          "description" =>
            "How long the data stays fresh, such as 2h. After that the card shows as stale."
        },
        "data" => %{
          "type" => "object",
          "additionalProperties" => false,
          "properties" => %{
            "values" => %{
              "type" => "object",
              "maxProperties" => @max_slots,
              "propertyNames" => %{"pattern" => "^[a-z][a-z0-9_]{0,31}$"},
              "additionalProperties" => %{"enum" => @value_types},
              "description" => "The values the widget holds, by name, with their types."
            }
          }
        },
        "body" => %{"$ref" => "#/$defs/node"}
      },
      "$defs" =>
        %{
          "node" => %{"oneOf" => Enum.map(node_types(), &%{"$ref" => "#/$defs/" <> &1})},
          "binding" => %{
            "type" => "object",
            "additionalProperties" => false,
            "required" => ["$value"],
            "properties" => %{"$value" => %{"type" => "string"}}
          }
        }
        |> Map.merge(Map.new(@nodes, fn {type, node} -> {type, node_schema(type, node)} end))
    }
  end

  @doc "The JSON Schema of the values given to set_widget_data."
  def values_schema do
    %{
      "type" => "object",
      "description" =>
        "Values by name, each of the type the spec declares: number, string (at most " <>
          "#{@max_string} characters), boolean, instant (ISO 8601 with an offset) or " <>
          "markdown (at most #{div(@max_markdown, 1024)} KB). null removes a value.",
      "additionalProperties" => %{"type" => ["number", "string", "boolean", "null"]}
    }
  end

  defp node_schema(type, %{fields: fields, required: required, doc: doc}) do
    %{
      "type" => "object",
      "description" => doc,
      "additionalProperties" => false,
      "required" => ["type" | required],
      "properties" =>
        fields
        |> Map.new(fn {key, kind} -> {key, schema(kind)} end)
        |> Map.put("type", %{"const" => type})
    }
  end

  defp schema(:nodes),
    do: %{"type" => "array", "maxItems" => @max_children, "items" => %{"$ref" => "#/$defs/node"}}

  defp schema({:value, types}) do
    %{"anyOf" => Enum.map(types, &literal_schema/1) ++ [%{"$ref" => "#/$defs/binding"}]}
  end

  defp schema({:text, max}), do: %{"type" => "string", "maxLength" => max}
  defp schema({:enum, choices}), do: %{"enum" => choices}

  defp schema({:integer, min, max}),
    do: %{"type" => "integer", "minimum" => min, "maximum" => max}

  defp schema(:currency), do: %{"type" => "string", "pattern" => "^[A-Z]{3}$"}

  defp schema(:tones),
    do: %{
      "type" => "object",
      "maxProperties" => 20,
      "additionalProperties" => %{"enum" => @tones}
    }

  defp schema(:thresholds) do
    %{
      "type" => "array",
      "maxItems" => 5,
      "items" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["at", "tone"],
        "properties" => %{
          "at" => %{"type" => "number", "minimum" => 0, "maximum" => 10},
          "tone" => %{"enum" => @tones}
        }
      }
    }
  end

  defp literal_schema("number"), do: %{"type" => "number"}
  defp literal_schema("string"), do: %{"type" => "string", "maxLength" => @max_string}
  defp literal_schema("boolean"), do: %{"type" => "boolean"}
  defp literal_schema("instant"), do: %{"type" => "string", "format" => "date-time"}

  defp literal_schema("markdown"),
    do: %{"type" => "string", "maxLength" => @max_markdown}
end
