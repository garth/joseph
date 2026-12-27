defmodule Joseph.QuickAnswers.Places do
  @moduledoc """
  The towns a spoken question about the weather names
  (`Joseph.QuickAnswers.Weather`), found in a list on the server.

  The words come from speech at a locked phone, and may be a person's name
  or a street, so no word of them is sent anywhere. `find/3` looks them up
  in `priv/towns`, about 70,000 towns and cities of 5,000 people or more
  from GeoNames, with their coordinates. The weather service is sent the
  coordinates of a town on the list and nothing else.

  Only the very name counts, in any case and with or without its accents:
  "mother" is not Motherwell. The town's county, region or country may
  follow it ("Paris, Texas"), and has to be the one it is in. Of the towns
  with the name, the one with the most people is chosen, and its name and
  country go in the answer, so that a wrong guess can be heard.

  Some towns share a name with a person, a street or a church. These wait
  for the unlock:

    * any place with a family word or a title in it ("cousin Tom", "Doctor
      Patel");
    * a name people have ("Jackson", "Paris", "Bradford", "St Mary's")
      after any word but "in", since one is near Jackson the person and in
      Jackson the town;
    * a name that ends as streets and buildings do ("Elm Grove", "Victoria
      Park").

  The last two count as the town when the place it is in follows:
  "near Jackson, Mississippi" and "Menlo Park, California".

  `dev/towns/update.sh` makes the list, and `priv/towns/COPYRIGHT` has its
  licence and its sources.
  """

  alias Joseph.QuickAnswers.Words

  # The most words a country or a region has: "united states of america".
  @region_words 4

  # The countries whose regions are said on their own, as "Kent" is.
  @known_regions ~w(US GB CA AU IE)

  # Somebody, whatever is around the word.
  @kin ~w(mum mum's mums mom mom's moms mummy mummy's mam mam's mother mother's mothers dad dad's dads
          daddy daddy's father father's fathers parent parents parent's parents' nan nan's nans nana
          nana's gran gran's grans granny granny's grandma grandma's grandmas grandmother grandmother's
          grandad grandad's grandads granddad granddad's grandpa grandpa's grandpas grandfather
          grandfather's auntie auntie's aunty aunty's aunt aunt's uncle uncle's cousin cousin's cousins
          niece niece's nephew nephew's brother brother's brothers sister sister's sisters wife wife's
          husband husband's fiance fiancee partner partner's son son's sons daughter daughter's
          daughters grandson granddaughter baby child kid kids children family boyfriend boyfriend's
          girlfriend girlfriend's friend friend's friends mate mate's mates colleague colleague's boss
          boss's neighbour neighbour's neighbours neighbor neighbor's neighbors landlord landlady
          doctor doctor's dr mr mister mrs miss ms mx professor prof reverend rev pastor vicar
          rabbi imam nurse dentist home)

  # As the whole name or its last word: a building, a street, or an
  # occasion.
  @spots ~w(house flat apartment work office offices desk school college university church chapel gym
            hotel garden gardens allotment garage place cabin cottage studio shop shops store clinic
            hospital surgery airport station site warehouse club pub restaurant cafe venue road street
            avenue lane drive close crescent court grove park square terrace way mews row walk parade
            boulevard gate wharf postcode postal zip lunch dinner breakfast tea supper run trip holiday
            vacation wedding funeral party birthday anniversary game match race picnic barbecue bbq ride
            commute flight journey event concert festival interview class lesson practice training
            service bed car van bus train tent)

  # Where the conversation is, or a place it does not name.
  @alone ~w(here there town city village area country region county valley hills north
            south east west)

  # Also a time of the year ("how cold is it in March").
  @seasons ~w(march spring summer autumn fall winter)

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

  @doc """
  The town called `said`, plain words (`Joseph.QuickAnswers.Phrase`) that
  came after `word` ("in", "near") in the question:
  `{:ok, %{name:, latitude:, longitude:}}`, with a name that says which
  town it is ("Toronto, Canada"); `:private` when the words may be about
  somebody or a place only the user would know; or `:unlisted` when no
  town on the list has the name. `names` are the names the server knows,
  and no place may have one of them.
  """
  def find(said, word, names \\ []) when is_binary(said) and is_binary(word) do
    words = String.split(said)

    cond do
      words == [] -> :unlisted
      Enum.any?(words, &(&1 in @kin)) or Words.listed?(without_us(words), names) -> :private
      Enum.any?(words, &(&1 in @other)) -> :unlisted
      true -> look_up(words, word)
    end
  end

  defp look_up(words, word) do
    key = words |> Enum.join(" ") |> fold()

    case in_region(String.split(key)) do
      {:ok, place} ->
        {:ok, place}

      nil ->
        cond do
          own?(words, word) -> :private
          key in @seasons -> :unlisted
          true -> alone(key, word)
        end
    end
  end

  # "Us" is the user and somebody else, but after a town it is a country.
  defp without_us([_, _ | _] = words) do
    if List.last(words) == "us", do: Enum.drop(words, -1), else: words
  end

  defp without_us(words), do: words

  # Words that are a place of somebody's, or no place's name.
  defp own?(words, word) do
    last = List.last(words)

    last in @spots or (words -- ["the"]) in Enum.map(@alone, &[&1]) or
      (String.ends_with?(last, ["'s", "s'"]) and
         not (word == "in" and Enum.at(words, -2) in ["st", "saint"]))
  end

  # A town with the region or the country it is in after it.
  defp in_region(words) do
    Enum.find_value(1..@region_words, fn count ->
      if length(words) > count do
        {town, region} = Enum.split(words, -count)
        codes = region |> Enum.join(" ") |> codes()
        towns = town |> Enum.join(" ") |> towns()
        there = Enum.find(towns, &within?(&1, codes))
        if there, do: {:ok, named(there, towns)}
      end
    end)
  end

  defp alone(key, word) do
    towns = towns(key)

    # A country or a region that is said alone is the town only if the town
    # is in it: "Singapore" is the city, "France" is not a village in
    # Mozambique and "Kent" is not the one in Washington.
    towns =
      case Enum.filter(if(String.length(key) > 2, do: codes(key), else: []), &said_alone?/1) do
        [] -> towns
        codes -> Enum.filter(towns, &(within?(&1, codes) or capital?(&1, codes)))
      end

    cond do
      towns == [] -> :unlisted
      word != "in" and Enum.any?(towns, &(key in &1.people)) -> :private
      true -> {:ok, named(hd(towns), towns)}
    end
  end

  defp said_alone?(code) do
    [country | regions] = String.split(code, ".")
    regions == [] or country in @known_regions
  end

  defp within?(town, codes), do: Enum.any?(town.codes, &(&1 in codes))

  # "Washington" is the capital, and not in the state.
  defp capital?(town, codes) do
    [country | _] = town.codes
    town.capital? and Enum.any?(codes, &String.starts_with?(&1, country <> "."))
  end

  # A town with its country, and with its region where the country has more
  # than one of the name.
  defp named(town, towns) do
    [country, region | _] = town.codes
    twins = Enum.count(towns, &(hd(&1.codes) == country and &1.name == town.name))

    name =
      [town.name, if(twins > 1, do: region_name(region)), region_name(country)]
      |> Enum.reject(&(&1 in [nil, ""]))
      |> Enum.dedup()
      |> Enum.join(", ")

    %{name: name, latitude: town.latitude, longitude: town.longitude}
  end

  # The towns with a folded name, the most people first, as they are in
  # the file. It is read at each question: that takes a few milliseconds,
  # and a question about a town is a rare one.
  defp towns(key) do
    for line <- lines("towns.txt", "|" <> key <> "|") do
      [_keys, name, country, region, county, latitude, longitude, capital, people] =
        String.split(line, "\t")

      %{
        name: name,
        codes: [country, "#{country}.#{region}", "#{country}.#{region}.#{county}"],
        latitude: String.to_float(latitude),
        longitude: String.to_float(longitude),
        capital?: capital == "c",
        people: String.split(people, "|", trim: true)
      }
    end
  end

  # The codes of the countries, regions and counties with a folded name.
  defp codes(key) do
    for line <- lines("regions.txt", "|" <> key <> "|"),
        do: line |> String.split("\t") |> Enum.at(1)
  end

  defp region_name(code) do
    case lines("regions.txt", "\t" <> code <> "\t") do
      [line | _] -> line |> String.split("\t") |> Enum.at(2)
      [] -> nil
    end
  end

  # The lines that hold a text, each once.
  defp lines(file, text) do
    list = File.read!(Application.app_dir(:joseph, Path.join("priv/towns", file)))

    list
    |> :binary.matches(text)
    |> Enum.map(fn {at, _length} -> line_start(list, at) end)
    |> Enum.dedup()
    |> Enum.map(fn start ->
      binary_part(list, start, line_length(list, start))
    end)
  end

  defp line_start(_list, 0), do: 0

  defp line_start(list, at),
    do: if(:binary.at(list, at - 1) == ?\n, do: at, else: line_start(list, at - 1))

  defp line_length(list, start) do
    case :binary.match(list, "\n", scope: {start, byte_size(list) - start}) do
      {stop, _} -> stop - start
      :nomatch -> byte_size(list) - start
    end
  end

  @doc """
  A name as the list has it and as two names are compared: letters and
  single spaces alone, in lower case and without accents, with "St" as
  "saint". `dev/towns/convert.py` folds the list's names the same way.

      iex> Joseph.QuickAnswers.Places.fold("St. John's")
      "saint johns"
      iex> Joseph.QuickAnswers.Places.fold("Stoke-on-Trent")
      "stoke on trent"
  """
  def fold(name) do
    name
    |> String.normalize(:nfd)
    |> String.replace(~r/\p{M}+/u, "")
    |> String.downcase()
    |> String.replace(~r/['’‘ʼ`.]/u, "")
    |> String.replace(~r/[^\p{L}]+/u, " ")
    |> String.split()
    |> Enum.map_join(" ", &if(&1 == "st", do: "saint", else: &1))
    # "D.C." is heard as two letters.
    |> String.replace(~r/(?<!\S)(\S) (?=\S(?!\S))/u, "\\1")
  end
end
