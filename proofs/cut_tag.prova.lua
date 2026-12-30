-- Proofs for scripts/cut-tag.sh, the logic of the action's "Cut Tag" step.
--
-- Each proof builds a bare "origin" and a clone of it (the workflow's checkout), runs the script
-- in the clone with a fake `mvn` first on PATH, and reads the outcome from origin: the commits and
-- tags it holds are what the action's callers see.
--
-- CUT_TAG_SCRIPT points the suite at another copy of the script (to see a proof go red against a
-- stub or a mutant).

local SCRIPT = os.getenv("CUT_TAG_SCRIPT") or (prova.root .. "/scripts/cut-tag.sh")
local C = "docs/design/cut-tag.md#"

-- Hermetic git: no user or system config (signing, hooks, default branch), a fixed identity.
local GIT_ENV = {
  GIT_CONFIG_GLOBAL = "/dev/null",
  GIT_CONFIG_NOSYSTEM = "1",
  GIT_AUTHOR_NAME = "prova",
  GIT_AUTHOR_EMAIL = "prova@example.invalid",
  GIT_COMMITTER_NAME = "prova",
  GIT_COMMITTER_EMAIL = "prova@example.invalid",
}

-- The fake mvn. Each call appends its arguments to $FAKE_LOG, joined by the unit separator (\31).
--   exec:exec     prints the first <version> in ./pom.xml, as `-q exec:exec` with
--                 ${project.version} does; FAKE_EXEC_OUTPUT (printf %b) replaces that output and
--                 FAKE_EXEC_EXIT sets the exit code
--   versions:set  rewrites the <version> of every pom.xml below the working directory, target/
--                 included, and appends a line to extra.txt when there is one, so a proof can see
--                 what the script stages
local FAKE = [=[#!/usr/bin/env bash
( IFS=$'\037'; printf '%s\n' "$*" ) >> "$FAKE_LOG"
case " $* " in
  *" exec:exec "*)
    if [ -n "${FAKE_EXEC_OUTPUT+x}" ]; then
      printf '%b' "$FAKE_EXEC_OUTPUT"
      exit "${FAKE_EXEC_EXIT:-0}"
    fi
    sed -n 's|.*<version>\(.*\)</version>.*|\1|p' pom.xml | head -n 1
    exit "${FAKE_EXEC_EXIT:-0}"
    ;;
  *" versions:set "*)
    new=""
    for a in "$@"; do case "$a" in -DnewVersion=*) new="${a#-DnewVersion=}" ;; esac; done
    find . -name pom.xml | while read -r f; do
      sed "s|<version>[^<]*</version>|<version>$new</version>|" "$f" > "$f.tmp" && mv "$f.tmp" "$f"
    done
    [ -f extra.txt ] && echo "touched by versions:set" >> extra.txt
    exit 0
    ;;
esac
exit 0
]=]

local function pom(version)
  return "<project>\n  <modelVersion>4.0.0</modelVersion>\n  <version>" .. version .. "</version>\n</project>\n"
end

local function trim(s) return (s:gsub("%s+$", "")) end

local function lines(s)
  local out = {}
  for l in (s or ""):gmatch("[^\n]+") do out[#out + 1] = l end
  return out
end

local function split(s, sep)
  local out = {}
  for field in (s .. sep):gmatch("(.-)" .. sep) do out[#out + 1] = field end
  return out
end

local function git(dir, args)
  local argv = { "git", "-C", dir }
  for _, a in ipairs(args) do argv[#argv + 1] = a end
  return shell.run(argv, { env = GIT_ENV, check = true }).stdout
end

-- A repository world: origin, the workflow's checkout, and the fake mvn.
-- opts.version: the root pom.xml's version; opts.files: more files to seed; opts.tags: tags on
-- origin, fetched into the checkout.
local worlds = 0
local function world(t, opts)
  opts = opts or {}
  worlds = worlds + 1
  local root = t:tempdir("world" .. worlds)
  local w = { root = root, origin = root .. "/origin.git", work = root .. "/work", bin = root .. "/bin", log = root .. "/mvn.log" }
  fs.mkdir(w.bin)
  fs.write(w.bin .. "/mvn", FAKE)
  shell.run({ "chmod", "+x", w.bin .. "/mvn" }, { check = true })
  fs.write(w.log, "")

  shell.run({ "git", "init", "-q", "--bare", "-b", "main", w.origin }, { env = GIT_ENV, check = true })
  local seed = root .. "/seed"
  shell.run({ "git", "init", "-q", "-b", "main", seed }, { env = GIT_ENV, check = true })
  fs.write(seed .. "/pom.xml", pom(opts.version or "1.4.2"))
  for path, content in pairs(opts.files or {}) do
    shell.run({ "mkdir", "-p", (seed .. "/" .. path):match("^(.*)/[^/]*$") }, { check = true })
    fs.write(seed .. "/" .. path, content)
  end
  git(seed, { "add", "-A" })
  git(seed, { "commit", "-q", "-m", "seed" })
  git(seed, { "remote", "add", "origin", w.origin })
  git(seed, { "push", "-q", "origin", "main" })
  for _, tag in ipairs(opts.tags or {}) do
    git(seed, { "tag", "-a", tag, "-m", tag })
    git(seed, { "push", "-q", "origin", "refs/tags/" .. tag })
  end

  shell.run({ "git", "clone", "-q", w.origin, w.work }, { env = GIT_ENV, check = true })

  -- Reject pushes to origin of refs matching `pattern`, a shell case pattern (default: every ref).
  function w.reject_pushes(pattern)
    fs.write(w.origin .. "/hooks/pre-receive", "#!/bin/sh\nwhile read old new ref; do\n  case \"$ref\" in " ..
      (pattern or "*") .. ") echo \"rejected $ref\"; exit 1;; esac\ndone\nexit 0\n")
    shell.run({ "chmod", "+x", w.origin .. "/hooks/pre-receive" }, { check = true })
  end

  -- Run the script. env: INPUT_* and FAKE_* overrides; dir: where to run (default the checkout).
  function w.cut(env, dir)
    local output = root .. "/github_output"
    fs.write(output, "")
    local e = {
      PATH = w.bin .. ":" .. (os.getenv("PATH") or "/usr/bin:/bin"),
      GITHUB_OUTPUT = output,
      FAKE_LOG = w.log,
    }
    for k, v in pairs(GIT_ENV) do e[k] = v end
    for k, v in pairs(env or {}) do e[k] = v end
    local r = shell.run({ "bash", SCRIPT }, { cwd = dir or w.work, env = e, merge_stderr = true, timeout = "60s" })
    local out = {}
    for _, l in ipairs(lines(fs.read(output))) do
      local k, v = l:match("^([%w_]+)=(.*)$")
      if k then out[k] = v end
    end
    return { code = r.code, log = r.stdout, out = out }
  end

  -- Every mvn command so far, each a list of its arguments.
  function w.calls()
    local out = {}
    for _, l in ipairs(lines(fs.read(w.log))) do out[#out + 1] = split(l, "\31") end
    return out
  end

  function w.origin_tags() return lines(git(w.origin, { "tag", "-l" })) end
  function w.subjects() return lines(git(w.origin, { "log", "--format=%s", "main" })) end
  function w.main() return trim(git(w.origin, { "rev-parse", "main" })) end
  function w.tag_commit(tag) return trim(git(w.origin, { "rev-parse", tag .. "^{commit}" })) end
  function w.origin_file(path) return git(w.origin, { "show", "main:" .. path }) end

  -- origin unchanged: still the seed commit and the seeded tags.
  function w.untouched(t2, ntags)
    t2:expect(#w.subjects(), "commits on origin's main"):equals(1)
    t2:expect(#w.origin_tags(), "tags on origin"):equals(ntags or 0)
  end

  return w
end

local function opts(covers)
  return { requires = { "bash", "git" }, covers = covers }
end

local function expect_ok(t, r)
  t:expect(r.code, "exit code (log:\n" .. r.log .. ")"):equals(0)
end

-- ── the steps ────────────────────────────────────────────────────────────────────────────────

prova.test("action.yml runs the delegated steps, then the script", opts({ C .. "steps-wired" }), function(t)
  local action = fs.read(prova.root .. "/action.yml")
  local order = {}
  for line in action:gmatch("\n      ([^\n]+)") do
    local uses = line:match("^uses: ([%w%-/]+)@")
    if uses then order[#order + 1] = uses end
    if line:find('scripts/cut-tag.sh"', 1, true) then order[#order + 1] = "script" end
  end
  t:expect(table.concat(order, " ")):equals("p6m-actions/token-exchange actions/setup-java actions/cache script")

  for run in action:gmatch("run: ([^\n]+)") do
    t:expect(run, "a run line interpolates an expression"):never():contains("${{")
  end
  t:expect(action):contains("java-version: '21'\n        distribution: 'temurin'")
  t:expect(action):contains("path: ~/.m2")
  t:expect(action):contains("    - name: Cut Tag\n      id: cut-tag\n      shell: bash\n      env:\n" ..
    "        INPUT_VERSION_LEVEL: ${{ inputs.version-level }}\n")
  t:expect(action):contains("value: ${{ steps.cut-tag.outputs.version }}")
  t:expect(action):contains("value: ${{ steps.cut-tag.outputs.tag }}")
end)

-- ── before anything changes ──────────────────────────────────────────────────────────────────

prova.test("an invalid or empty level is refused before anything runs", opts({ C .. "level-validated" }), function(t)
  local w = world(t)
  for _, level in ipairs({ "huge", "", "Patch" }) do
    local r = w.cut({ INPUT_VERSION_LEVEL = level })
    t:expect(r.code, "level " .. level):equals(1)
    t:expect(r.log):contains("Error: version-level must be 'patch', 'minor', or 'major'")
  end
  t:expect(#w.calls(), "no mvn ran"):equals(0)
  w.untouched(t)
end)

prova.test("outside a git repository the step fails", opts({ C .. "clean-checkout-required" }), function(t)
  local w = world(t)
  local plain = w.root .. "/plain"
  fs.mkdir(plain)
  fs.write(plain .. "/pom.xml", pom("1.0.0"))
  local r = w.cut({ GIT_CEILING_DIRECTORIES = w.root }, plain)
  t:expect(r.code):equals(1)
  t:expect(r.log):contains("Error: Not in a git repository")
  t:expect(#w.calls()):equals(0)
end)

prova.test("uncommitted changes are refused; untracked files are not changes", opts({ C .. "clean-checkout-required" }), function(t)
  local w = world(t, { files = { ["README.md"] = "readme\n" } })
  fs.write(w.work .. "/README.md", "edited\n")
  local r = w.cut({})
  t:expect(r.code):equals(1)
  t:expect(r.log):contains("Error: There are uncommitted changes. Please commit or stash them first.")
  t:expect(#w.calls()):equals(0)
  w.untouched(t)

  git(w.work, { "checkout", "--", "README.md" })
  fs.write(w.work .. "/scratch.txt", "untracked\n")
  expect_ok(t, w.cut({}))
  t:expect(w.origin_tags()):equals({ "v1.4.3" })
end)

-- ── the version ──────────────────────────────────────────────────────────────────────────────

prova.test("the version is the last non-INFO line exec:exec prints", opts({ C .. "version-from-maven" }), function(t)
  local w = world(t)
  local r = w.cut({ FAKE_EXEC_OUTPUT = "2.0.1\n[INFO] Scanning for projects...\n" })
  expect_ok(t, r)
  t:expect(w.calls()[1]):equals({ "-q", "-Dexec.executable=echo", "-Dexec.args=${project.version}", "--non-recursive", "exec:exec" })
  t:expect(r.out.version, "bumped from 2.0.1"):equals("2.0.2")

  local w2 = world(t, { version = "3.1.4" })
  local r2 = w2.cut({})
  expect_ok(t, r2)
  t:expect(r2.log):contains("Current version: 3.1.4")
end)

prova.test("no version, or a failing mvn, fails the step without changing anything", opts({ C .. "version-unreadable-fails" }), function(t)
  local w = world(t)
  t:expect(w.cut({ FAKE_EXEC_OUTPUT = "" }).code, "no output"):never():equals(0)
  t:expect(w.cut({ FAKE_EXEC_OUTPUT = "[INFO] only noise\n" }).code, "only INFO"):never():equals(0)
  t:expect(w.cut({ FAKE_EXEC_OUTPUT = "1.0.0\n", FAKE_EXEC_EXIT = "1" }).code, "mvn failed"):never():equals(0)
  for _, call in ipairs(w.calls()) do
    t:expect(call[1], "only exec:exec ran"):equals("-q")
  end
  w.untouched(t)
end)

prova.test("a snapshot bumps from its base; other shapes are refused", opts({ C .. "version-format", C .. "bump-level" }), function(t)
  local w = world(t, { version = "1.4.2-SNAPSHOT" })
  local r = w.cut({ INPUT_VERSION_LEVEL = "patch" })
  expect_ok(t, r)
  t:expect(r.out.version):equals("1.4.3")

  for _, v in ipairs({ "1.0", "1.0.0-RC1", "v1.0.0" }) do
    local w2 = world(t, { version = v })
    local r2 = w2.cut({})
    t:expect(r2.code, v):equals(1)
    t:expect(r2.log, v):contains("Error: Version format not recognized. Expected format: MAJOR.MINOR.PATCH")
    w2.untouched(t)
  end
end)

prova.describe("the bump", function()
  for _, case in ipairs({
    { level = "patch", want = "1.4.3" },
    { level = "minor", want = "1.5.0" },
    { level = "major", want = "2.0.0" },
  }) do
    prova.test("a " .. case.level .. " bump commits, tags and pushes " .. case.want, opts({
      C .. "bump-level", C .. "versions-set", C .. "bump-commit", C .. "tag-pushed",
    }), function(t)
      local w = world(t, { version = "1.4.2" })
      local r = w.cut({ INPUT_VERSION_LEVEL = case.level })
      expect_ok(t, r)
      t:expect(r.out.version, "version output"):equals(case.want)
      t:expect(r.out.tag, "tag output"):equals("v" .. case.want)
      t:expect(w.calls()[2]):equals({ "versions:set", "-DnewVersion=" .. case.want, "-DgenerateBackupPoms=false" })
      t:expect(w.subjects(), "origin's main"):equals({ "Bump version to " .. case.want, "seed" })
      t:expect(w.origin_file("pom.xml")):contains("<version>" .. case.want .. "</version>")
      t:expect(w.origin_tags()):equals({ "v" .. case.want })
      t:expect(w.tag_commit("v" .. case.want), "the tag marks the bump"):equals(w.main())
      t:expect(trim(git(w.origin, { "cat-file", "-t", "v" .. case.want })), "an annotated tag"):equals("tag")
      t:expect(git(w.origin, { "tag", "-l", "--format=%(contents:subject)", "v" .. case.want }))
          :equals("Release v" .. case.want .. "\n")
    end)
  end
end)

prova.test("an existing tag in the checkout is refused", opts({ C .. "existing-tag-refused" }), function(t)
  local w = world(t, { version = "1.0.0", tags = { "v1.0.1" } })
  local r = w.cut({})
  t:expect(r.code):equals(1)
  t:expect(r.log):contains("Error: Tag v1.0.1 already exists")
  t:expect(#w.calls(), "only the version was read"):equals(1)
  w.untouched(t, 1)
end)

-- ── the release ──────────────────────────────────────────────────────────────────────────────

prova.test("the bump commit holds every pom.xml outside target/, and nothing else", opts({ C .. "bump-commit" }), function(t)
  local w = world(t, { version = "1.0.0", files = {
    ["module-a/pom.xml"] = pom("1.0.0"),
    ["module-a/nested/pom.xml"] = pom("1.0.0"),
    ["target/pom.xml"] = pom("1.0.0"),
    ["extra.txt"] = "extra\n",
  } })
  expect_ok(t, w.cut({}))
  local files = lines(git(w.origin, { "show", "--name-only", "--format=", "main" }))
  table.sort(files)
  t:expect(files):equals({ "module-a/nested/pom.xml", "module-a/pom.xml", "pom.xml" })
  t:expect(w.origin_file("module-a/pom.xml")):contains("<version>1.0.1</version>")
end)

prova.test("a rejected push fails the step and sets no outputs", opts({ C .. "tag-pushed" }), function(t)
  local w = world(t, { version = "1.0.0" })
  w.reject_pushes()
  local r = w.cut({})
  t:expect(r.code):never():equals(0)
  t:expect(r.out.version):equals(nil)
  t:expect(r.out.tag):equals(nil)
  w.untouched(t)
end)

prova.test("a rejected tag push fails the step after the bump commit landed", opts({ C .. "tag-pushed" }), function(t)
  local w = world(t, { version = "1.0.0" })
  w.reject_pushes("refs/tags/*")
  local r = w.cut({})
  t:expect(r.code):never():equals(0)
  t:expect(r.out.tag):equals(nil)
  t:expect(w.subjects()[1], "the commit push went first"):equals("Bump version to 1.0.1")
  t:expect(#w.origin_tags()):equals(0)
end)
