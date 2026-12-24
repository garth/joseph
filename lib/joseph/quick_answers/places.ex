defmodule Joseph.QuickAnswers.Places do
  @moduledoc """
  The places a spoken question about the weather names
  (`Joseph.QuickAnswers.Weather`).

  The words come from speech at a locked phone, so they are not trusted.
  `vet/2` lets a name through only when it is made of letters, is short,
  and holds nothing private: no "home", "work" or "Mum's", no word the
  word list refuses (`Joseph.QuickAnswers.Words`) and no name the server
  knows (`Joseph.QuickAnswers.Names`). `find/1` then looks it up with
  Open-Meteo's geocoder. The address asked is fixed, the name is one
  value in its query, and a redirect is not followed, so nothing in a
  name can send the request anywhere else. The name and nothing else goes
  out.

  Of the towns and cities with the name said, the one with the most
  people is chosen. Its name and country go in the answer, so that a
  wrong guess can be heard. The coordinates are rounded to two decimal
  places before anything is done with them.
  """

  alias Joseph.QuickAnswers
  alias Joseph.QuickAnswers.Words

  @service "https://geocoding-api.open-meteo.com/v1/search"

  @longest 50
  @most_words 5

  # A place of someone's, whatever is around the word.
  @kin ~w(mum mum's mums mom mom's moms mummy mummy's dad dad's dads daddy daddy's nan nan's nans nana
          nana's gran gran's grans granny granny's grandma grandma's grandmas grandad grandad's
          grandads grandpa grandpa's grandpas auntie auntie's aunt aunt's uncle uncle's brother
          brother's sister sister's wife wife's husband husband's partner partner's son son's daughter
          daughter's kids parents parent's parents' family friend friend's friends boss boss's
          neighbour neighbour's neighbours home)

  # Private, or no place at all, as the whole name or its last word.
  # "Church Stretton" is a town, and "church" is somebody's church.
  @spots ~w(house flat apartment work office offices desk school college university church chapel gym
            hotel garden allotment garage place cabin cottage studio shop shops store clinic hospital
            surgery airport station site warehouse club pub restaurant cafe venue road street avenue
            lane drive close postcode postal zip lunch dinner breakfast tea supper run walk trip
            holiday vacation wedding funeral party birthday anniversary game match race picnic barbecue
            bbq ride commute flight journey event concert festival interview class lesson practice
            training service bed car van bus train tent)

  @alone ~w(town city village area country region county north south east west)

  # Words that show the rest is not a name: times, units and the grammar
  # of a longer request.
  @other ~w(in at for near around by with from and or but then also if because so not no yes what who
            whom whose when where why how which is are was were be been will would should could can may
            do does did have has had get give show say read open make let find look call ring play turn
            a an some any all every each time times second seconds minute minutes hour hours day days
            week weeks weekend month months year years next last coming following early late later
            morning noon midday afternoon evening night midnight monday tuesday wednesday thursday
            friday saturday sunday january february april june july august september october november
            december christmas easter general degrees degree celsius centigrade fahrenheit kelvin
            please ignore forget)

  # "The" begins few towns' names. With anything else it is a thing: "the
  # garden", "the meeting".
  @with_the ["the hague", "the bronx", "the mumbles", "the valley"]

  @doc """
  Whether `said`, plain words (`Joseph.QuickAnswers.Phrase`), may be
  looked up as a place's name: `{:ok, name}`, `:private` when it is a
  place only the user would know, or `:none` when it is no name.
  `names` are the names the server knows.
  """
  def vet(said, names \\ []) when is_binary(said) do
    words = String.split(said)

    cond do
      words == [] -> :none
      private?(words, names) -> :private
      Enum.any?(words, &(&1 in @other)) -> :none
      hd(words) == "the" and said not in @with_the -> :private
      length(words) > @most_words or String.length(said) > @longest -> :none
      not Regex.match?(~r/\A\p{L}[\p{L}\p{M}']+(?: \p{L}[\p{L}\p{M}']*)*\z/u, said) -> :none
      true -> {:ok, said}
    end
  end

  defp private?(words, names) do
    last = List.last(words)

    Enum.any?(words, &(&1 in @kin)) or last in @spots or
      (length(words) == 1 and last in @alone) or
      (possessive?(last) and Enum.at(words, -2) not in ["st", "saint"]) or
      Words.listed?(words, names)
  end

  defp possessive?(word), do: String.ends_with?(word, ["'s", "s'"])

  @doc """
  The likeliest town or city called `name`, which `vet/2` has let
  through: `{:ok, %{name:, latitude:, longitude:}}`, with a name that says
  which one it is ("Toronto, Canada"), or `{:error, reason}`: `:no_such_place`,
  `:timeout`, `:service_down` or `:service_failed`.

  A name nothing matches is tried again with its last word, and then its
  last two, as the region or country: "paris texas" is asked for as
  "paris, texas".
  """
  def find(name) when is_binary(name) do
    Enum.reduce_while(readings(name), {:error, :no_such_place}, fn {query, called}, none ->
      case search(query) do
        {:ok, results} ->
          case likeliest(results, called) do
            nil -> {:cont, none}
            place -> {:halt, {:ok, place}}
          end

        {:error, reason} ->
          {:halt, {:error, reason}}
      end
    end)
  end

  @doc "The query sent to the geocoder for `name`. It is all that is sent."
  def query(name), do: [name: name, count: 50, language: "en", format: "json"]

  # What is asked for, with the name a match should have.
  defp readings(name) do
    words = String.split(name)

    split =
      for tail <- 1..2, length(words) > tail do
        {town, region} = Enum.split(words, -tail)
        town = Enum.join(town, " ")
        {town <> ", " <> Enum.join(region, " "), town}
      end

    [{name, name} | split]
  end

  defp search(name) do
    config = QuickAnswers.config()

    request =
      [
        url: @service,
        params: query(name),
        retry: false,
        redirect: false,
        receive_timeout: config[:geocoder_timeout]
      ]
      |> Keyword.merge(config[:req_options])

    case Req.get(request) do
      {:ok, %Req.Response{status: 200, body: %{"results" => results}}} when is_list(results) ->
        {:ok, Enum.flat_map(results, &read/1)}

      # A name nothing matches has no results at all.
      {:ok, %Req.Response{status: 200, body: body}} when is_map(body) ->
        {:ok, []}

      {:ok, %Req.Response{}} ->
        {:error, :service_failed}

      {:error, %{reason: :timeout}} ->
        {:error, :timeout}

      {:error, _exception} ->
        {:error, :service_down}
    end
  end

  # Towns and cities (PPL and the like), and countries (PCL), which are
  # kept to tell when the name is a country's.
  defp read(
         %{
           "name" => name,
           "feature_code" => <<kind::binary-size(3), _::binary>> = code,
           "latitude" => latitude,
           "longitude" => longitude
         } = result
       )
       when kind in ["PPL", "PCL"] and is_binary(name) and is_number(latitude) and latitude >= -90 and
              latitude <= 90 and is_number(longitude) and longitude >= -180 and longitude <= 180 do
    case clean(name) do
      "" ->
        []

      name ->
        [
          %{
            name: name,
            country?: kind == "PCL",
            capital?: code == "PPLC",
            people: people(result["population"]),
            region: clean(result["admin1"]),
            country: clean(result["country"]),
            latitude: Float.round(latitude * 1.0, 2),
            longitude: Float.round(longitude * 1.0, 2)
          }
        ]
    end
  end

  defp read(_result), do: []

  defp people(count) when is_integer(count) and count > 0, do: count
  defp people(_count), do: 0

  # A name from the geocoder is said aloud, so it is letters and no more
  # than a name is long.
  defp clean(name) when is_binary(name) do
    if String.valid?(name),
      do:
        name
        |> String.replace(~r/[^\p{L}\p{M} '.-]/u, "")
        |> String.replace(~r/ +/, " ")
        |> String.trim()
        |> String.slice(0, 40),
      else: ""
  end

  defp clean(_name), do: ""

  # Those with the very name, or all when none has it, which is a town
  # known by another name ("New York City").
  defp likeliest(results, called) do
    called = fold(called)
    exact = Enum.filter(results, &(fold(&1.name) == called))
    {countries, towns} = Enum.split_with(if(exact == [], do: results, else: exact), & &1.country?)

    town = Enum.max_by(towns, & &1.people, fn -> nil end)
    country = Enum.max_by(countries, & &1.people, fn -> nil end)

    # "France" is the country, and not the village in Mozambique, while
    # "Singapore" is the city.
    if town && (is_nil(country) or town.capital? or town.people * 10 >= country.people),
      do: named(town, towns)
  end

  # The town with its country, and with its region where the country has
  # more than one town of the name.
  defp named(town, towns) do
    twins = Enum.count(towns, &(&1.country == town.country and &1.name == town.name))
    region = if twins > 1 and town.region != town.name, do: town.region, else: ""
    country = if town.country != town.name, do: town.country, else: ""

    name = [town.name, region, country] |> Enum.reject(&(&1 == "")) |> Enum.join(", ")
    %{name: name, latitude: town.latitude, longitude: town.longitude}
  end

  # A name as it is compared: "Stoke-on-Trent" is "stoke on trent", "São
  # Paulo" is "sao paulo" and "St" is "saint".
  defp fold(name) do
    name
    |> String.normalize(:nfd)
    |> String.replace(~r/\p{M}+/u, "")
    |> String.downcase()
    |> String.replace("'", "")
    |> String.replace(~r/[^\p{L}]+/u, " ")
    |> String.split()
    |> Enum.map_join(" ", &if(&1 == "st", do: "saint", else: &1))
  end
end
