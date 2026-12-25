"""Writes the town list of Joseph.QuickAnswers.Places from GeoNames' files.

    python3 -I convert.py <folder with the sources> <folder to write to>

update.sh fetches the sources and runs this. It writes two files, both
tab-separated with a comment line at the top:

towns.txt, one town a line, the most people first:
    |key|key|    every way of saying its name, folded as Places.fold/1 does
    name         as it is said in an answer, the English one if there is one
    country      GeoNames' codes: country, region (admin1) and, for the
    region       British Isles alone, county (admin2)
    county
    latitude     to two decimal places, about a kilometre
    longitude
    capital      c for a country's capital
    people       those of its keys, like |key|key|, that may be a person or a
                 saint's church or school: Jackson, Kennedy, St Mary's

regions.txt, one country, region or county a line:
    |key|key|    every way of saying it
    code         US, US.TX or GB.ENG.I5
    name         as it is said in an answer
"""

import collections
import io
import itertools
import re
import sys
import unicodedata
import zipfile

SOURCES, OUT = sys.argv[1], sys.argv[2]

# Gone, abandoned, destroyed or historical: nowhere anyone asks about.
GONE = {"PPLH", "PPLQ", "PPLW", "PPLCH"}

# Counties are said in the British Isles ("Boston, Lincolnshire").
COUNTIES = {"GB", "IE"}

# What people call a country besides GeoNames' name for it.
CALLED = {
    "US": ["usa", "us", "america", "united states of america", "the united states", "the states"],
    "GB": ["uk", "the uk", "britain", "great britain"],
    "NL": ["netherlands", "holland"],
    "AE": ["uae", "emirates"],
    "CZ": ["czech republic", "the czech republic"],
    "IE": ["republic of ireland"],
    "KR": ["korea"],
    "CI": ["cote d'ivoire"],
    "TR": ["turkiye"],
}

# Short names GeoNames has as slang or not at all.
SHORT = {("Rio de Janeiro", "BR"): "rio", ("Las Vegas", "US"): "vegas"}

# "Newcastle upon Tyne", "Southend-on-Sea" and "Barrow-in-Furness" are said
# without the river or the coast, whatever else has the short name.
RIVER = re.compile(r"(.+?)[ -](?:upon|on|under|in)[ -].+", re.IGNORECASE)

# Two letters are a town when it is called by them. The rest are words
# ("as", "of", "us") more often than they are the towns As and Of.
LETTERS = {"dc", "hk", "kl", "la", "ny", "sf"}

# The Census lists are of 1990 and of the United States. Of its surnames
# the commonest count: further down it has most towns there are.
SURNAMES = 1000
MORE_NAMES = """aisha alec alfie amelie arlo aston brooklyn callum chelsea clemence dakota eliza ellie
ethan evie finn fraser freya george harry imogen isla jamal jayden kenya kylie lydia
lyle maisie maya megan mohammed muhammad niamh oscar paris poppy priya rhys rory ruby siena sienna
skye sofia sophie zara zoe""".split()


def fold(name):
    """The same as Joseph.QuickAnswers.Places.fold/1; a test compares the two."""
    name = "".join(c for c in unicodedata.normalize("NFD", name) if not unicodedata.category(c).startswith("M"))
    name = re.sub(r"['’‘ʼ`.]", "", name.lower())
    words = "".join(c if unicodedata.category(c).startswith("L") else " " for c in name).split()
    folded = " ".join("saint" if word == "st" else word for word in words)
    # "D.C." is heard as two letters.
    return re.sub(r"(?<!\S)(\S) (?=\S(?!\S))", r"\1", folded)


def lines(name):
    with open(f"{SOURCES}/{name}", encoding="utf-8") as file:
        for line in file:
            if not line.startswith("#"):
                yield line.rstrip("\n").split("\t")


def zipped(name, member):
    with zipfile.ZipFile(f"{SOURCES}/{name}") as archive, archive.open(member) as file:
        for line in io.TextIOWrapper(file, encoding="utf-8"):
            yield line.rstrip("\n").split("\t")


def shown(name):
    """A name fit to be shown and read out: letters and what joins them, and no longer than a name is."""
    return bool(re.fullmatch(r"[^\W\d_](?:[^\W\d_]|[ '’.,()/-])*", name)) and len(name) <= 50


def keys(names):
    folded = dict.fromkeys(fold(name) for name in names)
    return [key for key in folded if len(key) > 2 or key in LETTERS]


def joined(names):
    return "|" + "|".join(names) + "|" if names else ""


def person(key, given):
    """Whether a key may be somebody's name, or a church or a school named after a saint."""
    words = key.split()
    if words[0] == "saint":
        return len(words) == 2 and words[1].removesuffix("s") in given
    return words[0] not in ("san", "santa", "santo") and all(word in given for word in words)


def main():
    given = {line[0].split()[0].lower() for name in ("dist.female.first", "dist.male.first") for line in lines(name)}
    given.update(MORE_NAMES)
    given.update(line[0].split()[0].lower() for line in itertools.islice(lines("dist.all.last"), SURNAMES))

    towns = {f[0]: f for f in zipped("cities5000.zip", "cities5000.txt") if f[7] not in GONE}

    # English names: [preferred, name, historic], without the colloquial ("The Big Apple").
    english = collections.defaultdict(list)
    for f in zipped("alternateNamesV2.zip", "alternateNamesV2.txt"):
        if f[2] in ("en", "abbr") and f[1] in towns and f[6] != "1":
            english[f[1]].append((f[2] == "en" and f[4] == "1", f[3], f[7] == "1"))

    rows = []
    used = set()
    for ident, f in towns.items():
        people = int(f[14] or 0)
        # An old name is still said of a big city: "Bombay", "Kiev".
        names = [(best, name) for best, name, old in english[ident] if not old or people >= 1_000_000]
        best = [name for preferred, name in names if preferred and shown(name)]
        name = best[0] if best else f[1]
        if not shown(name):
            name = f[2]
        if not shown(name):
            continue
        name = re.sub(r"\s*[(/,].*", "", name)
        called = keys([name, f[1], f[2]] + [name for _, name in names] + [SHORT.get((name, f[8]), "")])
        if not called:
            continue
        country, region = f[8], f[10]
        county = f[11] if country in COUNTIES else ""
        used.update({country, f"{country}.{region}", f"{country}.{region}.{county}"})
        capital = "c" if f[7] == "PPLC" else ""
        rows.append([-people, name, int(ident), called, country, region, county, float(f[4]), float(f[5]), capital])

    # A town's own name comes before another's second name, unless that one
    # is three times its size. "St Andrews" is no name for San Andrés in
    # Colombia, but "Bruges" is the Belgian city and not the French town.
    own = {}
    for people, name, *_ in rows:
        own[fold(name)] = min(people, own.get(fold(name), 0))
    for row in rows:
        row[3] = [key for key in row[3] if key == fold(row[1]) or key not in own or own[key] * 3 > row[0]]
        river = RIVER.fullmatch(row[1]) if row[4] == "GB" else None
        if river and fold(river[1]) not in row[3]:
            row[3].append(fold(river[1]))

    rows = [row for row in rows if row[3]]
    rows.sort(key=lambda row: row[:3])
    with open(f"{OUT}/towns.txt", "w", encoding="utf-8") as out:
        out.write("# From GeoNames (geonames.org), CC BY 4.0, changed by dev/towns/convert.py. See COPYRIGHT.\n")
        for _, name, _, called, country, region, county, latitude, longitude, capital in rows:
            persons = joined([key for key in called if person(key, given)])
            place = [country, region, county, f"{latitude:.2f}", f"{longitude:.2f}", capital, persons]
            out.write("\t".join([joined(called), name, *place]) + "\n")

    regions = {}
    for f in lines("countryInfo.txt"):
        name = f[4].removeprefix("The ") if f[0] == "NL" else f[4]
        regions[f[0]] = ([f[4], name] + CALLED.get(f[0], []), name)
    for f in lines("admin1CodesASCII.txt"):
        country, code = f[0].split(".", 1)
        names = [f[1], f[2]]
        # The postal code, which is also said: "Paris, TX", "Washington DC".
        if country == "US":
            names.append(code)
        regions[f[0]] = (names, f[1])
    for f in lines("admin2Codes.txt"):
        if f[0].split(".")[0] in COUNTIES:
            short = re.sub(r"^(?:(?:City and |Royal |Metropolitan )*(?:County|City|District|Borough)(?: of)?) (?=\w)", "", f[1])
            regions[f[0]] = ([f[1], f[2], short], f[1])

    with open(f"{OUT}/regions.txt", "w", encoding="utf-8") as out:
        out.write("# From GeoNames (geonames.org), CC BY 4.0, changed by dev/towns/convert.py. See COPYRIGHT.\n")
        for code in sorted(set(regions) & used):
            names, name = regions[code]
            name = name if shown(name) else ""
            called = dict.fromkeys(fold(name) for name in names)
            out.write("\t".join([joined(called), code, name]) + "\n")


main()
