defmodule Joseph.Workspaces.IconSvg do
  @moduledoc """
  The check on an SVG icon, for `Joseph.Workspaces.IconImage`.

  The file is read with a real XML parser (`:xmerl_sax_parser`, which
  comes with Erlang), so what is checked is the document the browser
  builds: namespace prefixes are resolved and character references
  (`&#104;`) decoded before anything is looked at, and a file that is not
  well-formed XML is refused, as a browser refuses to draw it. The checks
  are allow-lists, so whatever they do not name is refused:

    * The root is `svg` in the SVG namespace, and the file declares no
      encoding but UTF-8.
    * Every element is one of `@elements`, in the SVG namespace, or is in
      one of the namespaces drawing programs keep their notes in
      (`@metadata_namespaces`, such as Inkscape's), which a browser never
      draws or runs. No other namespace (XHTML, MathML, none) is taken, so
      there is no `script`, `foreignObject`, `a` or `iframe` under any
      prefix.
    * Every attribute of an SVG element is one of `@attributes`, `data-*`
      or `aria-*`, or `xlink:href`, `xml:space` or `xml:lang`. An event
      attribute (`on...`) is refused anywhere. An animation may not change
      a link or an event attribute.
    * A link (`href`, in any namespace) leads to a place in the file
      (`#id`) or is a PNG, JPEG, GIF or WebP picture written into it
      (`data:`), which must pass `Joseph.Workspaces.IconImage`'s checks,
      size limit included.
    * Style, in a `style` element or attribute and in any attribute's
      value (presentation attributes are read as CSS), has no CSS escape
      (`\\`), no at-rule but `@media`, `@supports` and `@keyframes`, and
      no function but those in `@css_functions`; a `url()` must lead to a
      place in the file or be a picture written into it, as a link must.
    * There is no DOCTYPE (so no entity), no processing instruction (so
      no `xml-stylesheet`), and nothing after the root element.
    * The references draw no more than `@max_drawn` elements beyond the
      file's own. A reference is a link or a `url()` to a place in the
      file, on any element and in any attribute, read as a browser reads
      it (`#%61` leads to `a`). Each counts one and then the elements of
      what it leads to, with that part's own references followed in turn,
      and from the second level down everything counts `@nested` times.
      So a `use`, a mask, a clip path, a marker, a pattern or a filter
      inside another is counted at every level. A reference to a gradient
      counts one and is not followed, because a gradient draws no
      elements. A reference in a style sheet counts for every element a
      selector of the sheets could name.

  A side the root gives that is over `@max_side` counts as not given.

  ## What the count is for

  The count is a guard against a file that is slow by accident or by
  simple design: a drawing program's export that repeats a part far too
  often, or references nested level upon level. It is not a promise that
  every file it passes draws quickly. It counts elements and the
  references between them, and leaves out the rest of what drawing costs:

    * how long a path is, and how large a blur or another filter is;
    * that a marker is drawn at each point of its path, where the count
      takes it once;
    * a reference an element inherits from the group or the root it is
      in, or is given through a variable, which the count takes once
      where it is written.

  A file built on purpose to be slow can therefore still pass. That is
  accepted. An icon comes from a repository the user chose to work in,
  the cost of a slow one is a slow page, which the user mends by setting
  another icon, and each further rule has refused honest icons before.
  The allow-lists above are what keep a file from doing harm, and they
  do not depend on the count.

  A deny-list of patterns, as the first version had, misses what it does
  not foresee: `<s:script>` under another prefix, `&#104;ref`, `u\\72l()`,
  `image-set()`. Turning the SVG into a PNG on the way in would be the
  strongest guard, but it needs a renderer on the host and loses the
  sharpness an SVG favicon is chosen for. The parser's events carry names
  only as strings, so a file cannot fill the runtime's atom table.
  """

  alias Joseph.Workspaces.IconImage

  @svg_ns "http://www.w3.org/2000/svg"
  @xlink_ns "http://www.w3.org/1999/xlink"
  @xml_ns "http://www.w3.org/XML/1998/namespace"

  @metadata_namespaces MapSet.new([
                         "http://www.w3.org/1999/02/22-rdf-syntax-ns#",
                         "http://purl.org/dc/elements/1.1/",
                         "http://purl.org/dc/dcmitype/",
                         "http://creativecommons.org/ns#",
                         "http://web.resource.org/cc/",
                         "http://sodipodi.sourceforge.net/DTD/sodipodi-0.dtd",
                         "http://inkscape.sourceforge.net/DTD/sodipodi-0.dtd",
                         "http://www.inkscape.org/namespaces/inkscape",
                         "http://www.bohemiancoding.com/sketch/ns",
                         "http://www.serif.com/",
                         "http://ns.adobe.com/AdobeIllustrator/10.0/",
                         "http://ns.adobe.com/AdobeSVGViewerExtensions/3.0/",
                         "http://ns.adobe.com/Extensibility/1.0/",
                         "http://ns.adobe.com/Flows/1.0/",
                         "http://ns.adobe.com/Graphs/1.0/",
                         "http://ns.adobe.com/ImageReplacement/1.0/",
                         "http://ns.adobe.com/SaveForWeb/1.0/",
                         "http://ns.adobe.com/Variables/1.0/",
                         "http://ns.adobe.com/GenericCustomNamespace/1.0/",
                         "http://ns.adobe.com/XPath/1.0/"
                       ])

  @elements MapSet.new(~w(
    svg g defs symbol use switch view title desc metadata
    path rect circle ellipse line polyline polygon
    text tspan textPath
    linearGradient radialGradient stop pattern clipPath mask marker image style
    filter feBlend feColorMatrix feComponentTransfer feComposite feConvolveMatrix
    feDiffuseLighting feDisplacementMap feDistantLight feDropShadow feFlood
    feFuncA feFuncB feFuncG feFuncR feGaussianBlur feImage feMerge feMergeNode
    feMorphology feOffset fePointLight feSpecularLighting feSpotLight feTile
    feTurbulence
    animate animateTransform animateMotion mpath
  ))

  @animations ~w(animate animateTransform animateMotion)
  @gradients ~w(linearGradient radialGradient)

  @attributes MapSet.new(~w(
    id class style lang tabindex role focusable version baseProfile zoomAndPan
    transform viewBox preserveAspectRatio x y x1 y1 x2 y2 cx cy r rx ry fx fy fr
    width height d points pathLength
    alignment-baseline baseline-shift clip clip-path clip-rule color
    color-interpolation color-interpolation-filters color-profile color-rendering
    cursor direction display dominant-baseline enable-background fill fill-opacity
    fill-rule filter flood-color flood-opacity font font-family font-size
    font-size-adjust font-stretch font-style font-variant font-weight
    glyph-orientation-horizontal glyph-orientation-vertical image-rendering kerning
    letter-spacing lighting-color marker marker-start marker-mid marker-end mask
    mask-type opacity overflow paint-order pointer-events shape-rendering stop-color
    stop-opacity stroke stroke-dasharray stroke-dashoffset stroke-linecap
    stroke-linejoin stroke-miterlimit stroke-opacity stroke-width text-anchor
    text-decoration text-rendering transform-origin transform-box unicode-bidi
    vector-effect visibility word-spacing writing-mode mix-blend-mode isolation
    gradientUnits gradientTransform spreadMethod offset patternUnits
    patternContentUnits patternTransform clipPathUnits maskUnits maskContentUnits
    markerUnits markerWidth markerHeight refX refY orient
    dx dy rotate textLength lengthAdjust startOffset method spacing side
    filterUnits primitiveUnits filterRes in in2 result mode type values tableValues
    slope intercept amplitude exponent operator k1 k2 k3 k4 stdDeviation edgeMode
    order kernelMatrix divisor bias targetX targetY preserveAlpha surfaceScale
    diffuseConstant specularConstant specularExponent kernelUnitLength azimuth
    elevation z pointsAtX pointsAtY pointsAtZ limitingConeAngle scale
    xChannelSelector yChannelSelector radius baseFrequency numOctaves seed
    stitchTiles
    attributeName attributeType begin dur end min max restart repeatCount
    repeatDur calcMode keyTimes keySplines from to by additive accumulate path
    keyPoints origin
    media title requiredFeatures requiredExtensions systemLanguage viewTarget
  ))

  @xlink_attributes ~w(href title type show actuate role arcrole)
  @xml_attributes ~w(space lang)

  @css_functions MapSet.new(~w(
    url rgb rgba hsl hsla hwb lab lch oklab oklch color color-mix var calc min max
    clamp
    matrix matrix3d translate translatex translatey translatez translate3d scale
    scalex scaley scalez scale3d rotate rotatex rotatey rotatez rotate3d skew skewx
    skewy perspective
    blur brightness contrast drop-shadow grayscale hue-rotate invert opacity
    saturate sepia
    cubic-bezier steps linear
    linear-gradient radial-gradient conic-gradient repeating-linear-gradient
    repeating-radial-gradient repeating-conic-gradient
    rect inset circle ellipse polygon path
    not is where has nth-child nth-last-child nth-of-type nth-last-of-type lang dir
  ))
  @at_rules ~w(media supports keyframes -webkit-keyframes)

  # A function call in CSS: a name and the bracket straight after it. An
  # at-rule's name (`@media(`) is not a function.
  @css_function ~r/(?<![@\w-])(-?[a-zA-Z_][\w-]*)\(/u
  @css_at_rule ~r/@([\w-]*)/u
  # The quantifiers are possessive, so that a value which matches nowhere
  # is given up in one pass over it.
  @css_url ~r/url\(\s*+(?:"([^"]*+)"|'([^']*+)'|([^\s"'()]*+))\s*+\)/iu
  @css_url_start ~r/url\(/iu

  # A word of a style sheet, as a selector may name an element by, and
  # the signs of a selector that names none.
  @css_word ~r/[-\w\x{80}-\x{10FFFF}]+/u
  @css_any ~r/[*\[&]|(?:^|[^-\w\x{80}-\x{10FFFF})\]]):/u

  @script_address ~r/(?:java|vb)script\s*:/i

  @inline_raster ~r/\Adata:image\/(?:png|jpeg|gif|webp);base64,([A-Za-z0-9+\/=\s]*)\z/i

  # The encoding the XML declaration names, when it names one. The prolog
  # is short, so it is looked at in the first bytes only. Those bytes can
  # end part way through a character, so the pattern reads bytes.
  @encoding ~r/\A(?:\xEF\xBB\xBF)?\s*<\?xml\s[^>]*?\bencoding\s*=\s*["']([^"']*)["']/

  # How many elements the references of a file may make a browser draw,
  # beyond the elements the file holds, and how many times one counts
  # from the second level of references down. Measured on 27 December
  # 2026: files just under the limit took Chromium, Firefox and WebKit
  # from 0.05 to 1.3 seconds to draw, and of 2,386 SVG files on one
  # machine the largest count was 35,190.
  @max_drawn 100_000
  @nested 20

  # The longest side an SVG may say it has. A browser scales an SVG, so
  # the number is only kept for choosing between icons.
  @max_side 1_000_000

  @doc """
  Checks `text` as an SVG icon: `{:ok, %{width:, height:}}`, with the size
  the root says (either may be `nil`), `{:error, why}` for an SVG that is
  refused, the words saying why, or `:not_svg` for text that is no SVG.
  """
  def check(text) when is_binary(text) do
    cond do
      not String.valid?(text) ->
        :not_svg

      not xml_like?(text) ->
        :not_svg

      true ->
        with :ok <- encoding(text), do: parse(text)
    end
  end

  defp xml_like?(text) do
    text |> String.trim_leading("﻿") |> String.trim_leading() |> String.starts_with?("<")
  end

  defp encoding(text) do
    head = binary_part(text, 0, min(byte_size(text), 512))

    case Regex.run(@encoding, head, capture: :all_but_first) do
      [name] ->
        if String.downcase(name) in ["utf-8", "utf8", "us-ascii"],
          do: :ok,
          else: {:error, "an encoding other than UTF-8"}

      _ ->
        :ok
    end
  end

  defp parse(text) do
    state = %{stack: [], size: nil, css: [], parts: %{}, sheets: [], elements: 0}

    case :xmerl_sax_parser.stream(text, event_fun: &event/3, event_state: state) do
      {:ok, %{size: size} = state, rest} when is_binary(rest) ->
        cond do
          String.trim(rest) != "" -> {:error, "something after the root element"}
          too_much?(state) -> {:error, "references that draw too much"}
          true -> {:ok, size}
        end

      {:ok, _state, _rest} ->
        {:error, "something after the root element"}

      {:refuse, _location, :not_svg, _tags, _state} ->
        :not_svg

      {:refuse, _location, why, _tags, _state} ->
        {:error, why}

      {:fatal_error, _location, _reason, [], _state} ->
        :not_svg

      {:fatal_error, _location, reason, _tags, _state} ->
        {:error, "XML that is not well-formed (#{to_string(reason)})"}

      _other ->
        {:error, "XML that cannot be read"}
    end
  rescue
    _error -> {:error, "XML that cannot be read"}
  catch
    _kind, _value -> {:error, "XML that cannot be read"}
  end

  defp refuse(why), do: throw({:refuse, why})

  # The parser's events ------------------------------------------------------

  defp event({:startElement, uri, local, _qname, attributes}, _location, state) do
    uri = to_string(uri)
    local = to_string(local)

    attributes =
      Enum.map(attributes, fn {a_uri, _prefix, name, value} ->
        {to_string(a_uri), to_string(name), to_string(value)}
      end)

    state =
      if state.stack == [] do
        if uri != @svg_ns or local != "svg", do: refuse(:not_svg)
        %{state | size: size(attributes)}
      else
        state
      end

    element(uri, local, attributes)
    id = id(attributes)
    part = part(state, id)
    names = [local, id | classes(attributes)]
    kind = if uri == @svg_ns and local in @gradients, do: :gradient, else: :drawn

    %{
      state
      | stack: [{uri, local, part} | state.stack],
        elements: state.elements + 1,
        parts: count(state, part, kind, names, targets(attributes))
    }
  end

  defp event({:endElement, _uri, _local, _qname}, _location, state) do
    case state.stack do
      [{@svg_ns, "style", _part} | rest] ->
        text = state.css |> Enum.reverse() |> IO.iodata_to_binary()
        css(text)
        %{state | stack: rest, css: [], sheets: [text | state.sheets]}

      [_ | rest] ->
        %{state | stack: rest}
    end
  end

  defp event({:characters, chars}, _location, %{stack: [{@svg_ns, "style", _part} | _]} = state),
    do: %{state | css: [to_string(chars) | state.css]}

  defp event({:startDTD, _name, _public, _system}, _location, _state),
    do: refuse("a DOCTYPE or an entity")

  defp event({:processingInstruction, target, _data}, _location, _state),
    do: refuse("a processing instruction (<?#{target}?>), such as a style sheet")

  defp event(_event, _location, state), do: state

  # The id as it is written: a browser takes ` a` and `a` for two names.
  defp id(attributes) do
    Enum.find_value(attributes, fn
      {"", "id", value} -> value
      _ -> nil
    end)
  end

  # What references draw ------------------------------------------------------
  #
  # The file is kept as parts: each element with an id is one, with the
  # elements inside it that belong to no nearer one, and the rest of the
  # file is the part `:root`. A part knows how many elements it has, the
  # places their references lead to, the parts inside it and whether the
  # element that began it is a gradient.

  # The part a new element belongs to: its own when it has an id no part
  # has yet (a browser takes the first of two), or else its parent's.
  defp part(state, id) do
    cond do
      state.stack == [] -> :root
      id not in [nil, ""] and not is_map_key(state.parts, id) -> id
      true -> parent(state)
    end
  end

  defp parent(%{stack: [{_uri, _local, part} | _]}), do: part

  defp count(state, part, kind, names, targets) do
    parts =
      if is_map_key(state.parts, part) do
        state.parts
      else
        parts =
          Map.put(state.parts, part, %{kind: kind, elements: [], targets: [], inside: []})

        if part == :root,
          do: parts,
          else: Map.update!(parts, parent(state), &%{&1 | inside: [part | &1.inside]})
      end

    Map.update!(
      parts,
      part,
      &%{&1 | elements: [names | &1.elements], targets: targets ++ &1.targets}
    )
  end

  defp classes(attributes) do
    for {"", "class", value} <- attributes, class <- String.split(value), do: class
  end

  # Every place in the file that an element's attributes lead to: a link,
  # or a `url()` in any other attribute. They are read as a browser reads
  # them: a tab or a line break inside one is dropped, and `%61` is `a`.
  defp targets(attributes) do
    Enum.flat_map(attributes, fn
      {uri, "href", value} when uri in ["", @xlink_ns] -> target(value)
      {_uri, _name, value} -> css_targets(value)
    end)
  end

  defp css_targets(text) do
    for found <- Regex.scan(@css_url, text, capture: :all_but_first),
        target <- found |> Enum.find("", &(&1 != "")) |> target(),
        do: target
  end

  defp target(value) do
    case value |> String.replace(["\t", "\n", "\r"], "") |> String.trim() do
      "#" <> name -> Enum.uniq([name, URI.decode(name)])
      _other -> []
    end
  end

  # Whether the references make a browser draw more than `@max_drawn`
  # elements beyond the file's own. The count stops as soon as it is over,
  # and every step of it counts at least one, so it takes no longer than
  # the limit allows however the file is built.
  defp too_much?(state) do
    drawn(:root, MapSet.new(), 0, sized(state), state.elements + @max_drawn)
    false
  catch
    :too_much -> true
  end

  # Each part with the number of its elements, and of those a style sheet
  # may give a reference to. Which elements a rule applies to is not worked
  # out: an element counts when a selector says its name, its id or one of
  # its classes, and every element counts when a selector needs no name
  # (`*`, `[...]`, `&`, or `:` at the start of one). Such an element counts
  # as taking every reference the sheets hold.
  defp sized(state) do
    css = Enum.join(state.sheets, "\n")
    # What a `url()` holds is no selector, and nor is a block of
    # declarations, which is a pair of brackets with none inside. A quote
    # or a comment could hide a bracket, so with one every element counts.
    selectors = Regex.replace(~r/\{[^{}]*\}/, Regex.replace(@css_url, css, " "), " ")
    any? = String.contains?(css, ["\"", "'", "/*"]) or Regex.match?(@css_any, selectors)

    said =
      for [word] <- Regex.scan(@css_word, selectors),
          into: MapSet.new(),
          do: String.downcase(word)

    parts =
      Map.new(state.parts, fn {name, part} ->
        styled =
          Enum.count(part.elements, fn names ->
            any? or Enum.any?(names, &(&1 != nil and String.downcase(&1) in said))
          end)

        {name, %{part | elements: length(part.elements)} |> Map.put(:styled, styled)}
      end)

    %{parts: parts, sheet: css_targets(css)}
  end

  # What is left of the allowance once the part `name` is drawn: its
  # elements, what the style sheets may add to them, the parts inside it,
  # and what its own references lead to. `open` holds the parts being
  # drawn, and `depth` says how many references led here.
  defp drawn(name, open, depth, state, left) do
    part = Map.fetch!(state.parts, name)
    open = MapSet.put(open, name)
    left = spend(left, part.elements * weight(depth))

    left =
      if part.styled > 0 and state.sheet != [] do
        each = left - follow(state.sheet, open, depth, state, left)
        spend(left, part.styled * each)
      else
        left
      end

    left = Enum.reduce(part.inside, left, &drawn(&1, open, depth, state, &2))
    follow(part.targets, open, depth, state, left)
  end

  # A reference counts one, and then what it leads to, unless that is
  # missing or is being drawn already: a browser draws nothing for a
  # reference that leads back to where it is. A gradient is a paint and
  # draws no elements, so a reference to one counts one and is followed
  # no further, however the gradients share their stops.
  defp follow(targets, open, depth, state, left) do
    Enum.reduce(targets, left, fn target, left ->
      left = spend(left, weight(depth + 1))

      case state.parts do
        %{^target => %{kind: :gradient}} ->
          left

        %{^target => _part} ->
          if MapSet.member?(open, target),
            do: left,
            else: drawn(target, open, depth + 1, state, left)

        _missing ->
          left
      end
    end)
  end

  # The file itself and what it refers to count once. What that refers to
  # in turn, and so on down, counts `@nested` times: it is there that the
  # numbers multiply, and there that browsers are slowest.
  defp weight(depth), do: if(depth > 1, do: @nested, else: 1)

  defp spend(left, count) when count > left, do: throw(:too_much)
  defp spend(left, count), do: left - count

  # Elements and attributes ----------------------------------------------------

  defp element(@svg_ns, local, attributes) do
    if not MapSet.member?(@elements, local), do: refuse(article(local) <> " element")

    for {uri, name, value} <- attributes, do: attribute(uri, name, value)

    if local in @animations do
      for {"", "attributeName", value} <- attributes do
        target = value |> String.split(":") |> List.last() |> String.downcase()

        if target == "href" or String.starts_with?(target, "on"),
          do: refuse("an animation of a link or an event attribute")
      end
    end

    :ok
  end

  defp element(uri, local, attributes) do
    if not MapSet.member?(@metadata_namespaces, uri) do
      refuse(article(local) <> " element in " <> namespace(uri))
    end

    # A drawing program's notes: the browser neither draws nor runs them,
    # but an event attribute or a link is still refused.
    for {a_uri, name, value} <- attributes do
      cond do
        event_attribute?(name) -> refuse("an event attribute such as onload")
        name == "href" and a_uri in ["", @xlink_ns] -> link(value)
        true -> :ok
      end
    end

    :ok
  end

  defp attribute("", name, value) do
    cond do
      event_attribute?(name) -> refuse("an event attribute such as onload")
      name == "href" -> link(value)
      String.starts_with?(name, ["data-", "aria-"]) -> :ok
      MapSet.member?(@attributes, name) -> value(name, value)
      true -> refuse("the attribute #{name}")
    end
  end

  defp attribute(@xlink_ns, "href", value), do: link(value)
  defp attribute(@xlink_ns, name, _value) when name in @xlink_attributes, do: :ok
  defp attribute(@xml_ns, name, _value) when name in @xml_attributes, do: :ok

  defp attribute(uri, name, _value) do
    if MapSet.member?(@metadata_namespaces, uri) do
      if event_attribute?(name), do: refuse("an event attribute such as onload")
      :ok
    else
      refuse("the attribute #{name} in " <> namespace(uri))
    end
  end

  defp event_attribute?(name), do: name |> String.downcase() |> String.starts_with?("on")

  defp value("style", value), do: css(value)
  defp value(_name, value), do: css_value(value)

  defp article(name),
    do: if(String.match?(name, ~r/\A[aeiouAEIOU]/), do: "an #{name}", else: "a #{name}")

  defp namespace(""), do: "no namespace"
  defp namespace(uri), do: "the namespace #{uri}"

  # Links and style -------------------------------------------------------------

  # A link leads to a place in the file, or is a raster picture written
  # into it that passes the checks any icon does.
  defp link(value) do
    value = String.trim(value)

    cond do
      String.starts_with?(value, "#") ->
        :ok

      match = Regex.run(@inline_raster, value, capture: :all_but_first) ->
        [data] = match

        case data |> String.replace(~r/\s+/, "") |> Base.decode64() do
          {:ok, bytes} ->
            case IconImage.check_raster(bytes) do
              {:ok, _image} -> :ok
              {:error, text} -> refuse("a picture written into it that fails: " <> text)
            end

          :error ->
            refuse("a picture written into it that cannot be read")
        end

      true ->
        refuse("a link to another file or address")
    end
  end

  # A style sheet: only harmless at-rules, and values as `css_value/1`.
  defp css(text) do
    for [name] <- Regex.scan(@css_at_rule, text, capture: :all_but_first) do
      if String.downcase(name) not in @at_rules,
        do: refuse("a style rule @#{name}, such as one that imports another file")
    end

    css_value(text)
  end

  # CSS with no escape, and no function but the harmless ones, `url()`
  # leading only to a place in the file or a picture written into it.
  defp css_value(text) do
    if String.contains?(text, "\\"), do: refuse("a CSS escape (\\)")
    if Regex.match?(@script_address, text), do: refuse("a script address")

    for [name] <- Regex.scan(@css_function, text, capture: :all_but_first) do
      if not MapSet.member?(@css_functions, String.downcase(name)),
        do: refuse("the CSS function #{name}()")
    end

    urls = Regex.scan(@css_url, text, capture: :all_but_first)

    if length(urls) != length(Regex.scan(@css_url_start, text)),
      do: refuse("a url() that cannot be read")

    for parts <- urls, do: parts |> Enum.find("", &(&1 != "")) |> link()
    :ok
  end

  # Size -------------------------------------------------------------------------

  # The size the root element gives: its viewBox, or else its width and
  # height when they are plain numbers.
  defp size(attributes) do
    get = fn name ->
      Enum.find_value(attributes, fn
        {"", ^name, value} -> value
        _ -> nil
      end)
    end

    view_box =
      case get.("viewBox") do
        nil -> []
        box -> box |> String.split(~r/[\s,]+/, trim: true) |> Enum.map(&number/1)
      end

    case view_box do
      [_x, _y, w, h]
      when is_number(w) and is_number(h) and w > 0 and h > 0 and w <= @max_side and
             h <= @max_side ->
        %{width: round(w), height: round(h)}

      _ ->
        %{width: side(get.("width")), height: side(get.("height"))}
    end
  end

  defp side(nil), do: nil

  defp side(value) do
    value = value |> String.trim() |> String.replace_suffix("px", "")

    case number(value) do
      n when is_number(n) and n > 0 and n <= @max_side -> round(n)
      _ -> nil
    end
  end

  defp number(text) do
    case Float.parse(text) do
      {n, ""} -> n
      _ -> nil
    end
  end
end
