# Fills an empty development database and vault with the made-up demo data
# that the README's screenshots show. Run by run.sh with `mix run`, after the
# environment in env.sh is set. Every name, path and address here is
# invented: keep it that way.

alias Joseph.Repo
alias Joseph.Sessions.{Session, Event}
alias Joseph.Workspaces.Workspace

now = DateTime.utc_now()
ago = fn min -> DateTime.add(now, -round(min * 60), :second) end
uuid = &Ecto.UUID.generate/0
fixtures = Path.join(__DIR__, "fixtures")
run_dir = System.fetch_env!("SCREENSHOTS_RUN_DIR")

ws = fn attrs ->
  Repo.insert!(struct(Workspace, Map.merge(%{id: uuid.()}, attrs)))
end

seqs = :ets.new(:seqs, [:public])

ev = fn sid, type, at, payload, sender ->
  n = :ets.update_counter(seqs, sid, 1, {sid, 0})

  Repo.insert!(%Event{
    session_id: sid,
    seq: n,
    type: type,
    sender: sender || "server",
    payload: Jason.decode!(Jason.encode!(payload)),
    inserted_at: at
  })

  n
end

coord_id = uuid.()

Repo.insert!(%Session{
  id: coord_id,
  kind: "coordinator",
  name: "coordinator",
  # Seeded rows skip create_session/1, which numbers conversations: the two
  # earlier ones below are 1 and 2.
  conversation: 3,
  status: "idle",
  harness: "claude-code",
  model: "claude-opus-5-5",
  model_in_use: "claude-opus-5-5",
  effort_in_use: "medium",
  native_session_id: uuid.(),
  started_at: ago.(200),
  created_at: ago.(200),
  updated_at: ago.(1)
})

ev.(coord_id, "status_changed", ago.(200), %{from: "queued", to: "starting"}, nil)
ev.(coord_id, "status_changed", ago.(199), %{from: "starting", to: "idle"}, nil)

task = fn name, status, workspace, start_min, end_min, extra ->
  id = uuid.()

  base = %{
    id: id,
    kind: "worker",
    name: name,
    status: status,
    harness: "claude-code",
    model: "claude-opus-5-5",
    model_in_use: "claude-opus-5-5",
    effort_in_use: "medium",
    native_session_id: uuid.(),
    workspace_id: workspace && workspace.id,
    parent_id: coord_id,
    origin: "session/" <> coord_id,
    started_at: ago.(start_min),
    ended_at: end_min && ago.(end_min),
    created_at: ago.(start_min + 0.1),
    updated_at: ago.(end_min || 0)
  }

  Repo.insert!(struct(Session, Map.merge(base, extra)))
  ev.(id, "input_queued", ago.(start_min), %{body: name, text: name}, "session/" <> coord_id)
  ev.(id, "status_changed", ago.(start_min), %{from: "queued", to: "starting"}, nil)
  ev.(id, "status_changed", ago.(start_min - 0.2), %{from: "starting", to: "running"}, nil)
  if end_min, do: ev.(id, "status_changed", ago.(end_min), %{from: "running", to: status}, nil)
  id
end

repo_ws = fn repo, branch, lane ->
  ws.(%{
    type: "repo",
    repo: repo,
    branch: branch,
    lane: lane,
    path: Path.join(["/var/lib/joseph/workspaces", repo, "worktrees", branch <> "-3f9a1c2e"])
  })
end

# Tasks, oldest first
gen =
  task.(
    "Compare static site generators for the website",
    "completed",
    ws.(%{type: "scratch", path: "/srv/joseph/scratch/ssg-comparison", ttl: 604_800}),
    190,
    172,
    %{}
  )

_archived =
  task.(
    "Try colour palettes for the old landing page",
    "archived",
    nil,
    400,
    380,
    %{archived_at: DateTime.add(DateTime.utc_now(), -86_400, :second)}
  )

run =
  task.(
    "Log this morning's run",
    "completed",
    repo_ws.("training", "main", "direct"),
    11,
    7.5,
    %{}
  )

form =
  task.(
    "Fix the contact form returning a 500",
    "completed",
    repo_ws.("website", "fix-contact-form", "branch"),
    120,
    101,
    %{pr_url: "https://git.example.com/demo/website/pull/42"}
  )

deps =
  task.(
    "Weekly dependency check",
    "completed",
    repo_ws.("website", "weekly-deps-2026-12-07", "branch"),
    98,
    90,
    %{origin: "schedule/weekly-deps", pr_url: "https://git.example.com/demo/website/pull/43"}
  )

pricing =
  task.(
    "Build the new pricing page from the sketch",
    "running",
    repo_ws.("website", "pricing-page", "branch"),
    64,
    nil,
    %{}
  )

recipes =
  task.(
    "Merge duplicate recipes in the notes",
    "waiting_input",
    repo_ws.("notes", "main", "direct"),
    30,
    nil,
    %{}
  )

ev.(
  pricing,
  "progress",
  ago.(40),
  %{message: "Pricing grid and plan cards are in; working on the annual/monthly toggle."},
  "session/" <> pricing
)

ev.(
  pricing,
  "progress",
  ago.(6),
  %{
    message:
      "Toggle works and the tests pass. Checking the layout on narrow screens before opening a pull request."
  },
  "session/" <> pricing
)

ev.(
  recipes,
  "progress",
  ago.(15.5),
  %{
    message:
      "Found 4 pairs of duplicate recipes; 3 are identical and merged. One pair differs, so I've asked which to keep."
  },
  "session/" <> recipes
)

ev.(recipes, "status_changed", ago.(14.2), %{from: "running", to: "waiting_input"}, nil)

for {id, note, min} <- [
      {gen, "Report and screenshots are in the files folder.", 173},
      {form, "Pull request #42 is open with the fix and a regression test.", 102},
      {run, "Added the run and pushed.", 8},
      {deps, "Two patch updates; tests pass; PR #43 opened.", 91}
    ] do
  ev.(id, "progress", ago.(min), %{message: note}, "session/" <> id)
end

# Files for the generator comparison. The pricing page's draft picture is
# drawn by shots.mjs from fixtures/pricing-draft.html.
File.cp_r!(Path.join(fixtures, "files/ssg"), Joseph.Files.dir(gen))
Joseph.Files.dir(pricing)

# The conversation
u = fn min, text ->
  ev.(coord_id, "input_queued", ago.(min), %{body: text, text: text, input_seq: 0}, "user")
end

j = fn min, text, extra ->
  ev.(
    coord_id,
    "user_notified",
    ago.(min),
    Map.merge(%{message: text}, extra),
    "session/" <> coord_id
  )
end

q_ssg = u.(
  192,
  "Could you compare a few static site generators for the website? Something fast to build, with good image handling."
)

j.(
  171,
  "I compared **Hugo**, **Eleventy** and **Astro** on a copy of the website. Astro builds it in 2.1 s and handles responsive images out of the box; Hugo is fastest at 0.4 s but its image pipeline needs more setup.\n\nThe full report is here: [comparison.html](/files/#{gen}/comparison.html)",
  %{projects: [], tasks: [gen], topics: ["Site generators"], answers: [q_ssg]}
)

q_form = u.(121, "The contact form on the website is throwing a 500 again. Can you look?")

j.(
  100,
  "Fixed. The mailer settings were read before the config was loaded, so every send failed. The fix and a regression test are in [pull request #42](https://git.example.com/demo/website/pull/42).",
  %{projects: ["website"], tasks: [form], topics: ["Contact form"], answers: [q_form]}
)

j.(
  89,
  "The weekly dependency check found two patch updates for the website. The tests pass with both, and they're in [pull request #43](https://git.example.com/demo/website/pull/43).",
  %{projects: ["website"], tasks: [deps], topics: ["Dependencies"]}
)

q_pricing = u.(
  65,
  "Next, please build the new pricing page from the sketch I sent yesterday. Three plans, with a monthly/annual switch."
)

j.(
  63,
  "Started a task on the website for the pricing page. I'll send you a preview before it opens a pull request.",
  %{projects: ["website"], tasks: [pricing], topics: ["Pricing page"], answers: [q_pricing]}
)

q_recipes = u.(31, "Also, the recipes in my notes have a few duplicates. Can you merge them?")

j.(
  20,
  "Here's the pricing page so far, from the task's files:\n\n![Draft of the pricing page](/files/#{pricing}/pricing-draft.png)\n\nThe layout on narrow screens is next, then the pull request.",
  %{projects: ["website"], tasks: [pricing], topics: ["Pricing page"]}
)

lentils = j.(
  14,
  "Three of the four duplicate recipes were identical and are merged. The two **Lentil soup** recipes differ: one has cumin and smoked paprika, the other ginger and turmeric. What should I do with them?",
  %{
    projects: ["notes"],
    tasks: [recipes],
    topics: ["Recipes"],
    answers: [q_recipes],
    stands_for: ["task:" <> recipes],
    reactions: [
      %{emoji: "🔀", label: "Merge them"},
      %{emoji: "📚", label: "Keep both"},
      %{emoji: "1️⃣", label: "Keep the first"}
    ]
  }
)

# The question is a row of the "Needs you" list, which the server writes
# as it logs a message. Seeded events skip that, so the row is written here.
Repo.insert!(%Joseph.Needs.Need{
  session_id: coord_id,
  seq: lentils,
  title: "Two lentil soups: merge or keep both?",
  task_id: recipes,
  waits: true,
  inserted_at: ago.(14)
})

m = u.(11.5, "Add this morning's run to the fitness log: 5.2 km in 27:40, easy pace.")

ev.(
  coord_id,
  "reacted_to_user",
  ago.(11.4),
  %{
    message: m,
    emoji: "👍",
    quote: "Add this morning's run",
    topics: ["Fitness log"],
    topics_source: "joseph"
  },
  "session/" <> coord_id
)

j.(
  7,
  "Logged: **5.2 km in 27:40** (5:19 per km) for Friday. That's 18.4 km this week, 3 km more than last week.",
  %{projects: ["training"], tasks: [run], topics: ["Fitness log"], answers: [m]}
)

# The events above were written straight to the log, so the topics they
# file messages under are written from it here, as the server would have.
Joseph.Topics.rebuild(coord_id)

# Two earlier conversations, ended by resets, for the History page.
past = fn number, start_min, end_min, messages ->
  id = uuid.()

  Repo.insert!(%Session{
    id: id,
    kind: "coordinator",
    name: "coordinator",
    conversation: number,
    status: "cancelled",
    harness: "claude-code",
    model: "claude-opus-5-5",
    native_session_id: uuid.(),
    started_at: ago.(start_min),
    ended_at: ago.(end_min),
    created_at: ago.(start_min),
    updated_at: ago.(end_min)
  })

  ev.(id, "status_changed", ago.(start_min), %{from: "queued", to: "starting"}, nil)

  for {min, kind, text, extra} <- messages do
    case kind do
      :user ->
        ev.(id, "input_queued", ago.(min), %{body: text, text: text, input_seq: 0}, "user")

      :joseph ->
        ev.(id, "user_notified", ago.(min), Map.merge(%{message: text}, extra), "session/" <> id)

      :compacted ->
        ev.(id, "compacted", ago.(min), %{trigger: "manual"}, nil)
    end
  end

  ev.(
    id,
    "status_changed",
    ago.(end_min),
    %{from: "idle", to: "cancelled", reason: "new conversation"},
    "user"
  )

  id
end

day = 24 * 60

first_past =
  past.(1, 3 * day + 300, 3 * day, [
    {3 * day + 290, :user, "Set up a nightly backup of the photo library to the NAS.", %{}},
    {3 * day + 270, :joseph,
     "Started a task for the backup. It will use **restic** with a 30-day retention.",
     %{projects: ["homelab"]}},
    {3 * day + 200, :joseph,
     "The backup runs at 02:00 every night. The first run copied 48 GB in 41 minutes.",
     %{projects: ["homelab"]}},
    {3 * day + 190, :user, "Great, thanks!", %{}},
    {3 * day + 120, :joseph, "Should the backup also cover the music folder?",
     %{
       projects: ["homelab"],
       reactions: [%{emoji: "👍", label: "Yes"}, %{emoji: "👎", label: "No"}]
     }}
  ])

ev.(
  first_past,
  "input_queued",
  ago.(3 * day + 100),
  %{body: "{}", reaction: %{message: 6, emoji: "👍", label: "Yes"}},
  "user"
)

past.(2, day + 400, day, [
  {day + 390, :user, "What did the photo backup cost in disk space this week?", %{}},
  {day + 380, :joseph,
   "The repository grew by 2.3 GB this week, to 52 GB. Pruning keeps 30 daily snapshots.",
   %{projects: ["homelab"]}},
  {day + 300, :compacted, nil, nil},
  {day + 120, :user, "Draft a short note for the newsletter about the new website.", %{}},
  {day + 110, :joseph,
   "Here is a draft:\n\n> The new website is live. It loads twice as fast and works offline.\n\nShall I shorten it?",
   %{projects: ["website"]}}
])

# run.sh paging: sixty finished tasks newer than the one that waits for
# an answer, so that it sits on a later page of the list.
if System.get_env("SEED_PAGING") do
  for n <- 1..60 do
    if rem(n, 15) == 0 do
      task.("Demo task #{n}", "running", nil, 29 - n * 0.4, nil, %{})
    else
      task.("Demo task #{n}", "completed", nil, 29 - n * 0.4, 28.9 - n * 0.4, %{})
    end
  end
end

# run.sh pager: 45 tasks over three pages, with tasks that wait and tasks
# that run on both sides of the middle page.
if System.get_env("SEED_PAGER") do
  states = %{
    3 => {if(System.get_env("SEED_PAGER") == "blue", do: "running", else: "waiting_input"), %{}},
    9 => {"running", %{}},
    27 => {"running", %{}},
    43 => {if(System.get_env("SEED_PAGER") == "blue", do: "running", else: "waiting_input"), %{}},
    44 => {"running", %{}}
  }

  for n <- 1..45 do
    {status, extra} = Map.get(states, n, {"completed", %{}})
    start = 10 + n * 0.4

    id =
      task.(
        "Pager task #{n}",
        status,
        nil,
        start,
        (status == "completed" && start - 0.2) || nil,
        extra
      )

    # A running task needs an agent in tmux, or the server finds it gone.
    if status == "running" do
      File.write!(Path.join(run_dir, "running.txt"), id <> "\n", [:append])
    end
  end
end

# The blue-only picture has no task that waits for the user.
if System.get_env("SEED_PAGER") == "blue" do
  import Ecto.Query

  Repo.update_all(
    from(s in Session, where: not like(s.name, "Pager task%") and s.kind == "worker"),
    set: [status: "completed", attention: nil]
  )
end

File.write!(Path.join(run_dir, "ids.env"), """
COORDINATOR_ID=#{coord_id}
PRICING_ID=#{pricing}
GENERATORS_ID=#{gen}
RECIPES_ID=#{recipes}
""")

mem = [
  {"british-english.md", "british-english", "Write in British English", "feedback", "user",
   "Write everything in British English.\n\n**Why:** the website's readers are in the UK.\n**How to apply:** spelling, dates as day/month/year, prices in pounds."},
  {"website-stack.md", "website-stack", "The website is Astro, deployed from main", "project",
   "task",
   "The website moved to Astro after the generator comparison. Pushes to `main` deploy it, so every change goes through a pull request."},
  {"fitness-log-format.md", "fitness-log-format", "How runs are written in the fitness log",
   "reference", "inferred",
   "One line per run in `log/2026.md`: date, distance in km, time, pace per km, and a short note."},
  {"user-profile.md", "user-profile", "Runs a small design studio; prefers short answers", "user",
   "user", "Runs a small design studio. Prefers short answers with a link to the details."}
]

for {file, name, desc, type, source, body} <- mem do
  content =
    "---\nname: #{name}\ndescription: #{desc}\ntype: #{type}\nsource: #{source}\n---\n\n#{body}\n"

  {:ok, _} = Joseph.Memory.write(:joseph, file, content)
end

index =
  Enum.map_join(mem, "\n", fn {file, _n, desc, _t, _s, _b} -> "- [#{desc}](#{file})" end) <> "\n"

{:ok, _} = Joseph.Memory.write(:joseph, "MEMORY.md", index)

# The schedules are files in the vault, as on a real server.
schedules = Path.join(System.fetch_env!("JOSEPH_VAULT_DIR"), "schedules")
File.mkdir_p!(schedules)

for file <- Path.wildcard(Path.join(fixtures, "schedules/*.md")) do
  File.cp!(file, Path.join(schedules, Path.basename(file)))
end

# Plan usage, as the collector would have recorded it.
later = fn min -> now |> DateTime.add(round(min * 60), :second) |> DateTime.truncate(:second) end

usage = fn harness, source, observed, windows, extra ->
  Joseph.Usage.record(
    Map.merge(
      %{
        harness: harness,
        source: source,
        observed_at: ago.(observed),
        windows:
          Enum.map(windows, fn {window, label, minutes, percent, resets} ->
            %{
              window: window,
              label: label,
              model: nil,
              minutes: minutes,
              percent: percent,
              resets_at: later.(resets)
            }
          end)
      },
      extra
    )
  )
end

usage.(
  "claude-code",
  "usage_api",
  6,
  [
    {"model:fable:10080", "Fable weekly", 10_080, 82.0, 76 * 60},
    {"model:opus:10080", "Opus weekly", 10_080, 23.0, 76 * 60}
  ],
  %{account: "demo-claude", plan: "Max 20x"}
)

usage.(
  "claude-code",
  "status_line",
  1,
  [
    {"five_hour", "5-hour", 300, 34.0, 130},
    {"seven_day", "Weekly", 10_080, 58.0, 76 * 60}
  ],
  %{}
)

usage.(
  "codex",
  "app_server",
  3,
  [
    {"five_hour", "5-hour", 300, 12.0, 241},
    {"seven_day", "Weekly", 10_080, 47.0, 97 * 60}
  ],
  %{account: "demo-codex", plan: "Plus", allowed: true}
)

# Widgets, as Joseph would have made them: a fitness tracker, a fortnight of
# calories, the website's CI and a countdown. The figures are invented.
alias Joseph.Widgets

day_start = fn days_ago ->
  now |> DateTime.to_date() |> Date.add(-days_ago) |> Date.to_iso8601()
end

{:ok, _} =
  Widgets.create(
    "fitness",
    %{
      "title" => "Fitness",
      "description" => "Calories today and weight against the goal of 78 kg by March",
      "icon" => "hero-heart",
      "size" => "full",
      "stale_after" => "1d",
      "tz" => "Europe/London",
      "data" => %{
        "values" => %{"eaten" => "number", "aim" => "number", "state" => "string"},
        "series" => %{
          "weight" => %{"unit" => "kg", "label" => "Weight"},
          "target" => %{"unit" => "kg", "label" => "Target trend"}
        }
      },
      "body" => %{
        "type" => "stack",
        "children" => [
          %{
            "type" => "progress",
            "label" => "Calories today",
            "value" => %{"$value" => "eaten"},
            "max" => %{"$value" => "aim"},
            "format" => "integer",
            "unit" => "kcal",
            "show" => "remaining",
            "over" => "bad"
          },
          %{
            "type" => "row",
            "children" => [
              %{
                "type" => "stat",
                "label" => "Weight",
                "value" => %{"$series" => "weight"},
                "decimals" => 1,
                "unit" => "kg",
                "delta" => %{"series" => "weight", "over" => "7d"},
                "good" => "down"
              },
              %{
                "type" => "status",
                "label" => "Against the trend",
                "value" => %{"$value" => "state"},
                "tones" => %{"on target" => "ok", "off target" => "warn"}
              }
            ]
          },
          %{
            "type" => "chart",
            "label" => "Weight, 90 days",
            "kind" => "line",
            "window" => "90d",
            "decimals" => 1,
            "unit" => "kg",
            "series" => [
              %{"series" => "weight", "label" => "Weight"},
              %{"series" => "target", "label" => "Target trend", "line" => "dashed"}
            ]
          }
        ]
      }
    },
    notes: "Fed by the schedule fitness-refresh every 30 minutes, from the training repository.",
    by: "joseph"
  )

weights =
  for d <- 90..0//-1 do
    wobble = :math.sin(d / 3) * 0.35 + :math.cos(d / 7) * 0.2
    %{"t" => day_start.(d), "v" => Float.round(85.6 - (90 - d) * 0.045 + wobble, 1)}
  end

{:ok, _} =
  Widgets.set_data("fitness", %{"eaten" => 1840, "aim" => 2300, "state" => "on target"},
    series: %{
      "weight" => weights,
      "target" => [%{"t" => day_start.(95), "v" => 86}, %{"t" => "2027-03-01", "v" => 78}]
    },
    by: "schedule fitness-refresh"
  )

{:ok, _} =
  Widgets.create(
    "calories-fortnight",
    %{
      "title" => "Calories, two weeks",
      "icon" => "hero-fire",
      "stale_after" => "1d",
      "tz" => "Europe/London",
      "data" => %{
        "values" => %{"aim" => "number"},
        "series" => %{"daily" => %{"unit" => "kcal", "label" => "Eaten"}}
      },
      "body" => %{
        "type" => "chart",
        "kind" => "bar",
        "window" => "14d",
        "format" => "integer",
        "series" => [%{"series" => "daily", "label" => "Eaten"}],
        "reference" => [%{"value" => %{"$value" => "aim"}, "label" => "Aim"}]
      }
    },
    by: "joseph"
  )

eaten = [2210, 2450, 1980, 2290, 2105, 2600, 2380, 2190, 2050, 2320, 2240, 1960, 2275, 1840]

{:ok, _} =
  Widgets.set_data("calories-fortnight", %{"aim" => 2300},
    series: %{
      "daily" =>
        eaten
        |> Enum.with_index()
        |> Enum.map(fn {v, i} -> %{"t" => day_start.(13 - i), "v" => v} end)
    },
    by: "schedule fitness-refresh"
  )

{:ok, _} =
  Widgets.create(
    "website-ci",
    %{
      "title" => "Website CI",
      "icon" => "hero-check-circle",
      "stale_after" => "2h",
      "data" => %{
        "values" => %{"state" => "string", "since" => "instant", "prs" => "markdown"}
      },
      "body" => %{
        "type" => "stack",
        "children" => [
          %{
            "type" => "row",
            "children" => [
              %{
                "type" => "status",
                "label" => "main",
                "value" => %{"$value" => "state"},
                "tones" => %{"passing" => "ok", "failing" => "bad", "running" => "info"}
              },
              %{"type" => "timestamp", "label" => "Since", "value" => %{"$value" => "since"}}
            ]
          },
          %{"type" => "markdown", "text" => %{"$value" => "prs"}}
        ]
      }
    },
    by: "joseph"
  )

{:ok, _} =
  Widgets.set_data(
    "website-ci",
    %{
      "state" => "passing",
      "since" => ago.(95) |> DateTime.truncate(:second) |> DateTime.to_iso8601(),
      "prs" =>
        "**Open pull requests**\n\n- [#41 Pricing page](https://example.com/website/pull/41)\n" <>
          "- [#39 Faster images](https://example.com/website/pull/39)"
    },
    by: "schedule ci-check"
  )

{:ok, _} =
  Widgets.create(
    "holiday",
    %{
      "title" => "Holiday",
      "icon" => "hero-sun",
      "data" => %{"values" => %{"leave" => "instant"}},
      "body" => %{
        "type" => "timestamp",
        "label" => "Flight to Lisbon",
        "value" => %{"$value" => "leave"},
        "style" => "countdown"
      }
    },
    by: "joseph"
  )

{:ok, _} =
  Widgets.set_data(
    "holiday",
    %{"leave" => later.(60 * 24 * 12 + 300) |> DateTime.to_iso8601()},
    by: "Joseph"
  )

# For `run.sh charts`: a ring and a gauge, meals logged one by one and drawn
# as daily totals, and nights of sleep as a stacked area. Left out of the
# README's pictures. The figures are invented.
if System.get_env("WIDGETS_CHARTS") do
  {:ok, _} =
    Widgets.create(
      "meals-today",
      %{
        "title" => "Today",
        "icon" => "hero-fire",
        "tz" => "Europe/London",
        "stale_after" => "6h",
        "data" => %{
          "values" => %{
            "eaten" => "number",
            "target" => "number",
            "standard" => "number",
            "protein" => "number"
          }
        },
        "body" => %{
          "type" => "row",
          "children" => [
            %{
              "type" => "progress",
              "style" => "ring",
              "label" => "Calories",
              "value" => %{"$value" => "eaten"},
              "max" => %{"$value" => "standard"},
              "format" => "integer",
              "unit" => "kcal",
              "marks" => [%{"at" => %{"$value" => "target"}, "label" => "Target"}],
              "segments" => [
                %{"to" => %{"$value" => "target"}, "tone" => "ok"},
                %{"to" => %{"$value" => "standard"}, "tone" => "warn"},
                %{"tone" => "bad"}
              ]
            },
            %{
              "type" => "progress",
              "style" => "gauge",
              "label" => "Protein",
              "value" => %{"$value" => "protein"},
              "max" => 140,
              "unit" => "g",
              "show" => "remaining",
              "thresholds" => [%{"at" => 0, "tone" => "info"}, %{"at" => 1, "tone" => "ok"}]
            }
          ]
        }
      },
      by: "joseph"
    )

  {:ok, _} =
    Widgets.set_data(
      "meals-today",
      %{"eaten" => 1985, "target" => 1830, "standard" => 2424, "protein" => 96},
      by: "schedule meals-refresh"
    )

  {:ok, _} =
    Widgets.create(
      "meals-daily",
      %{
        "title" => "Calories a day",
        "icon" => "hero-chart-bar",
        "tz" => "Europe/London",
        "data" => %{
          "values" => %{"target" => "number"},
          "series" => %{"meals" => %{"unit" => "kcal", "label" => "Eaten"}}
        },
        "body" => %{
          "type" => "chart",
          "kind" => "bar",
          "label" => "Daily totals, two weeks",
          "window" => "14d",
          "format" => "integer",
          "bucket" => %{"every" => "1d", "op" => "sum"},
          "series" => [%{"series" => "meals", "label" => "Eaten"}],
          "reference" => [%{"value" => %{"$value" => "target"}, "label" => "Target"}]
        }
      },
      by: "joseph"
    )

  # Four meals a day at local times, up to now, with a day missed.
  meals =
    for d <- 13..0//-1,
        d != 5,
        {hour, base} <- [{8, 420}, {13, 640}, {19, 760}, {21, 180}],
        at =
          now |> DateTime.to_date() |> Date.add(-d) |> NaiveDateTime.new!(Time.new!(hour, 15, 0)),
        [utc | _] = Joseph.Schedules.Zone.instants(at, "Europe/London"),
        DateTime.compare(utc, now) == :lt do
      %{"t" => DateTime.to_iso8601(utc), "v" => base + round(:math.sin(d * 1.7 + hour) * 120)}
    end

  {:ok, _} =
    Widgets.set_data("meals-daily", %{"target" => 1830},
      series: %{"meals" => meals},
      by: "schedule meals-refresh"
    )

  {:ok, _} =
    Widgets.create(
      "sleep",
      %{
        "title" => "Sleep",
        "icon" => "hero-moon",
        "tz" => "Europe/London",
        "data" => %{
          "series" => %{
            "deep" => %{"unit" => "h", "label" => "Deep"},
            "rem" => %{"unit" => "h", "label" => "REM"},
            "light" => %{"unit" => "h", "label" => "Light"}
          }
        },
        "body" => %{
          "type" => "chart",
          "kind" => "area",
          "stack" => true,
          "label" => "Hours a night, three weeks",
          "window" => "21d",
          "decimals" => 1,
          "series" => [
            %{"series" => "deep", "label" => "Deep"},
            %{"series" => "rem", "label" => "REM"},
            %{"series" => "light", "label" => "Light"}
          ]
        }
      },
      by: "joseph"
    )

  night = fn base, spread, phase ->
    for d <- 20..0//-1,
        do: %{
          "t" => day_start.(d),
          "v" => Float.round(base + :math.sin(d * 0.9 + phase) * spread, 1)
        }
  end

  {:ok, _} =
    Widgets.set_data("sleep", %{},
      series: %{
        "deep" => night.(1.4, 0.3, 0),
        "rem" => night.(1.7, 0.35, 1),
        "light" => night.(3.9, 0.5, 2)
      },
      by: "schedule sleep-refresh"
    )
end

# For `run.sh images`: widgets that show pictures, drawn here as PNGs (a
# made-up landscape and a made-up rain map), so that nothing is fetched.
if System.get_env("WIDGETS_IMAGES") do
  chunk = fn type, data ->
    <<byte_size(data)::32>> <> type <> data <> <<:erlang.crc32(type <> data)::32>>
  end

  png = fn width, height, pixel ->
    rows =
      for y <- 0..(height - 1), into: <<>> do
        <<0>> <>
          for(
            x <- 0..(width - 1),
            into: <<>>,
            do: (fn {r, g, b} -> <<r, g, b>> end).(pixel.(x, y))
          )
      end

    <<0x89, "PNG\r\n", 0x1A, "\n">> <>
      chunk.("IHDR", <<width::32, height::32, 8, 2, 0, 0, 0>>) <>
      chunk.("IDAT", :zlib.compress(rows)) <> chunk.("IEND", "")
  end

  mix = fn {r1, g1, b1}, {r2, g2, b2}, t ->
    t = min(max(t, 0.0), 1.0)
    {round(r1 + (r2 - r1) * t), round(g1 + (g2 - g1) * t), round(b1 + (b2 - b1) * t)}
  end

  # Hills under an evening sky, with a low sun.
  landscape =
    png.(480, 320, fn x, y ->
      far = 190 + 22 * :math.sin(x / 47) + 9 * :math.sin(x / 13)
      near = 238 + 28 * :math.sin(x / 71 + 1.7) + 6 * :math.sin(x / 19)
      sun = :math.sqrt(:math.pow(x - 340, 2) + :math.pow(y - 150, 2))

      cond do
        y > near -> mix.({76, 122, 72}, {38, 70, 44}, (y - near) / 80)
        y > far -> mix.({124, 142, 168}, {92, 118, 132}, (y - far) / 60)
        sun < 26 -> {255, 222, 160}
        sun < 34 -> mix.({255, 214, 150}, {246, 176, 128}, (sun - 26) / 8)
        true -> mix.({58, 92, 168}, {246, 176, 128}, y / 200)
      end
    end)

  # A made-up rain map: a pale land, a coast and bands of rain.
  radar =
    png.(320, 320, fn x, y ->
      coast = 80 + 30 * :math.sin(y / 40)
      rain = :math.sin((x + y) / 28) + :math.sin((x - 2 * y) / 45)

      base = if x < coast, do: {196, 222, 236}, else: {226, 232, 214}

      cond do
        rain > 1.5 -> {38, 72, 170}
        rain > 1.1 -> {72, 120, 210}
        rain > 0.8 -> mix.(base, {128, 170, 230}, 0.7)
        true -> base
      end
    end)

  {:ok, _} =
    Widgets.create(
      "garden-view",
      %{
        "title" => "Garden camera",
        "icon" => "hero-camera",
        "size" => "full",
        "data" => %{"values" => %{"taken" => "instant"}},
        "body" => %{
          "type" => "stack",
          "children" => [
            %{
              "type" => "image",
              "source" => "view.png",
              "alt" => "Hills under an evening sky, with the sun low on the right",
              "caption" => "The view from the back of the garden"
            },
            %{
              "type" => "timestamp",
              "label" => "Taken",
              "value" => %{"$value" => "taken"},
              "style" => "relative"
            }
          ]
        }
      },
      by: "joseph",
      notes: "A made-up picture for the screenshots."
    )

  Widgets.set_data("garden-view", %{"taken" => later.(-35) |> DateTime.to_iso8601()},
    images: %{"view.png" => {:bytes, landscape}},
    by: "schedule garden-camera"
  )

  {:ok, _} =
    Widgets.create(
      "rain-radar",
      %{
        "title" => "Rain radar",
        "icon" => "hero-cloud",
        "data" => %{"values" => %{"radar" => "string", "state" => "string"}},
        "body" => %{
          "type" => "stack",
          "children" => [
            %{
              "type" => "image",
              "source" => %{"$value" => "radar"},
              "alt" => "Rain map of the coast, with bands of heavy rain to the east",
              "caption" => "Darker blue is heavier rain",
              "aspect" => "1:1",
              "fit" => "cover"
            },
            %{
              "type" => "status",
              "label" => "Now",
              "value" => %{"$value" => "state"},
              "tones" => %{"dry" => "ok", "showers" => "warn", "heavy rain" => "bad"}
            }
          ]
        }
      },
      by: "joseph"
    )

  Widgets.set_data("rain-radar", %{"radar" => "latest.png", "state" => "showers"},
    images: %{"latest.png" => {:bytes, radar}},
    by: "schedule rain-radar"
  )

  {:ok, _} =
    Widgets.create(
      "rain-later",
      %{
        "title" => "Rain at six",
        "icon" => "hero-cloud",
        "data" => %{"values" => %{"radar" => "string"}},
        "body" => %{
          "type" => "image",
          "source" => %{"$value" => "radar"},
          "alt" => "Rain map for six o'clock",
          "height" => "s"
        }
      },
      by: "joseph"
    )

  {:ok, _} = Widgets.arrange([{:order, ["garden-view", "rain-radar", "rain-later"]}], by: "user")
end

# For `run.sh bars`: nutrients off pace as a bars node with 0, 2 and 5
# bars, and the 5 stood up. The figures are invented.
if System.get_env("WIDGETS_BARS") do
  pace = fn id, title, orientation ->
    {:ok, _} =
      Widgets.create(
        id,
        %{
          "title" => title,
          "icon" => "hero-chart-bar",
          "tz" => "Europe/London",
          "stale_after" => "12h",
          "description" => "Share of what was expected by now",
          "data" => %{"values" => %{"off_pace" => "items", "as_of" => "instant"}},
          "body" => %{
            "type" => "stack",
            "gap" => "s",
            "children" => [
              %{
                "type" => "bars",
                "items" => %{"$value" => "off_pace"},
                "orientation" => orientation,
                "format" => "percent",
                "reference" => [%{"value" => 1, "label" => "On pace"}],
                "empty" => "Everything's on pace"
              },
              %{
                "type" => "timestamp",
                "label" => "As of",
                "value" => %{"$value" => "as_of"},
                "style" => "relative"
              }
            ]
          }
        },
        by: "Joseph"
      )
  end

  item = fn label, value, note ->
    %{"label" => label, "value" => value, "tone" => if(value < 1, do: "info", else: "warn"), "note" => note}
  end

  lists = [
    {"pace-none", "Off pace: none", "horizontal", []},
    {"pace-two", "Off pace: two", "horizontal",
     [item.("Protein", 0.41, "31 of 76 g"), item.("Sodium", 1.62, "1.9 of 1.2 g")]},
    {"pace-five", "Off pace: five", "horizontal",
     [
       item.("Protein", 0.41, "31 of 76 g"),
       item.("Fibre", 0.55, "9 of 16 g"),
       item.("Sodium", 1.62, "1.9 of 1.2 g"),
       Map.put(item.("Added sugar", 3.4, "34 of 10 g"), "tone", "bad"),
       item.("Vitamin D", 0.2, "2 of 10 µg")
     ]},
    {"pace-five-up", "Off pace: five, stood up", "vertical", nil}
  ]

  five = lists |> Enum.find(&(elem(&1, 0) == "pace-five")) |> elem(3)

  for {id, title, orientation, list} <- lists do
    pace.(id, title, orientation)

    {:ok, _} =
      Widgets.set_data(
        id,
        %{"off_pace" => list || five, "as_of" => now |> DateTime.add(-600) |> DateTime.to_iso8601()},
        by: "Joseph"
      )
  end
end

# For `run.sh tabs`: nutrients off pace with a Today and a Last 7 days
# tab, as widget_schema's example has it. The figures are invented.
if System.get_env("WIDGETS_TABS") do
  bars = fn value, empty, reference ->
    %{
      "type" => "bars",
      "items" => %{"$value" => value},
      "format" => "percent",
      "reference" => [%{"value" => 1, "label" => reference}],
      "empty" => empty
    }
  end

  {:ok, _} =
    Widgets.create(
      "pace-tabs",
      %{
        "title" => "Nutrients off pace",
        "icon" => "hero-chart-bar",
        "tz" => "Europe/London",
        "stale_after" => "12h",
        "data" => %{
          "values" => %{
            "off_pace" => "items",
            "off_pace_week" => "items",
            "week_range" => "string",
            "as_of" => "instant"
          }
        },
        "body" => %{
          "type" => "stack",
          "gap" => "s",
          "children" => [
            %{
              "type" => "tabs",
              "label" => "Period",
              "tabs" => [
                %{"label" => "Today", "body" => bars.("off_pace", "Everything's on pace", "On pace")},
                %{
                  "label" => "Last 7 days",
                  "body" => %{
                    "type" => "stack",
                    "gap" => "s",
                    "children" => [
                      bars.("off_pace_week", "Everything was on target over the 7 days", "Target"),
                      %{"type" => "markdown", "text" => %{"$value" => "week_range"}}
                    ]
                  }
                }
              ]
            },
            %{
              "type" => "timestamp",
              "label" => "As of",
              "value" => %{"$value" => "as_of"},
              "style" => "relative"
            }
          ]
        }
      },
      by: "Joseph"
    )

  item = fn label, value, note ->
    %{"label" => label, "value" => value, "tone" => if(value < 1, do: "info", else: "warn"), "note" => note}
  end

  today = Date.utc_today()
  week = "Average a day, #{Calendar.strftime(Date.add(today, -7), "%-d %B")} to #{Calendar.strftime(Date.add(today, -1), "%-d %B")}"

  {:ok, _} =
    Widgets.set_data(
      "pace-tabs",
      %{
        "off_pace" => [item.("Protein", 0.41, "31 of 76 g"), item.("Sodium", 1.62, "1.9 of 1.2 g")],
        "off_pace_week" => [
          item.("Fibre", 0.58, "17 of 30 g a day"),
          item.("Vitamin D", 0.35, "3.5 of 10 µg a day"),
          item.("Saturated fat", 1.34, "27 of 20 g a day")
        ],
        "week_range" => week,
        "as_of" => now |> DateTime.add(-600) |> DateTime.to_iso8601()
      },
      by: "Joseph"
    )
end

# Seen, so that the README's pictures have no dot on the widgets button.
# WIDGETS_UNSEEN=1 leaves the changes unseen, for a picture of the dot.
unless System.get_env("WIDGETS_UNSEEN"), do: Widgets.mark_seen(DateTime.add(now, 60))
