-- The git panel: a folder's version control as Unity Version Control shows it, in tabs: the changes to commit, as a tree of folders,
-- what a pull would bring and a push would send, the history and the branches; the conflicts that a pull or a switch stops on; and the
-- repository's settings, its remotes, identity, branch, submodules and options. It runs the git program with process, so git's own
-- settings, logins and keys work as in a terminal, and nothing it runs blocks the tool. It knows nothing of the tool that uses it: the
-- tool names the folder and gives handlers that say which of its files are unsaved, save them, and merge those that it knows. It marks the
-- files panel's tiles with each file's change (DESIGN 35).

local ecs = require("ecs")
local ui = require("ui")
local fs = require("fs")
local process = require("process")
local files = require("files")

local STYLES = ui.styles()
local STATE_VERSION = 1
local HISTORY_LIMIT = 200 -- the most commits that History, To pull and To push list
local FILES_LIMIT = 300 -- the most files that To pull and To push list, under their commits
local TABS = { "Changes", "Remote", "History", "Branches" }
local TAB_HEIGHT = 130 -- the least height of what a tab shows, in layout units
local NOTICE_HEIGHT = 60 -- what a merge's notice adds to it
local CONFLICTS_HEIGHT = 160 -- the most height of the conflicts' rows
local VALUE_LENGTH = 24 -- the most characters that a button shows of a value that both sides changed
local isWindows = package.config:sub(1, 1) == "\\"

-- git never asks for a password where no one sees it: its credential helper answers, or the command fails and says why; a refresh
-- takes no optional lock, so reading the repository writes nothing into it
local ENVIRONMENT = { "GIT_TERMINAL_PROMPT=0", "GIT_OPTIONAL_LOCKS=0" }
-- the message of the stash that a switch keeps the uncommitted changes in, after which comes the branch it left
local STASH = "git panel: switching from "
-- each commit of a log: a record separator, then its hash, subject, author and date between unit separators
local FORMAT = "--format=%x1e%H%x1f%s%x1f%an%x1f%ad"
local DATE = "--date=format:%Y-%m-%d %H:%M"
-- each branch, of the repository and of its remotes: its whole name; its commit; the branch that it stands for, as a remote's HEAD does; the
-- branch that it follows, with that one's remote and its name there; the branch that git push sends it to, if git knows one, and its remote
local BRANCH_FORMAT = "--format=%(refname)%1f%(objectname)%1f%(symref)"
  .. "%1f%(upstream)%1f%(upstream:remotename)%1f%(upstream:remoteref)%1f%(push)%1f%(push:remotename)"

-- the colour of each change's letter, in the panel and on the files panel's tiles: changed, added, deleted, new, and a conflict
local COLORS = { M = "warning", A = "accent", D = "error", ["?"] = "textDim", U = "error" }

-- what each letter of git submodule status says of a submodule
local SUBMODULE_STATES = {
  [" "] = { text = "Up to date", color = "textDim" },
  ["-"] = { text = "Not set up", color = "warning" },
  ["+"] = { text = "At another commit", color = "warning" },
  U = { text = "Has conflicts", color = "error" },
}

-- the common options that Settings shows, each a key of git's config with the values it takes
local OPTIONS = {
  { key = "core.autocrlf", label = "Line endings", values = { "true", "input", "false" },
    tooltip = "true: CRLF in files on disk, LF in the repository. input: LF in the repository, files left as they are. false: no change." },
  { key = "core.fileMode", label = "Track file permissions", values = { "true", "false" }, tooltip = "Whether a change to a file's executable bit is a change." },
  { key = "core.ignoreCase", label = "Ignore case in names", values = { "true", "false" }, tooltip = "Whether names that differ only in case are the same file." },
  { key = "fetch.prune", label = "Prune on fetch", values = { "true", "false" }, tooltip = "Whether a fetch forgets remote branches that the remote deleted." },
  { key = "commit.gpgSign", label = "Sign commits", values = { "true", "false" }, tooltip = "Whether each commit is signed with your key." },
}

-- the tick of a folder whose files are ticked in part: a dash as wide as ui's done, so the marks of every row line up
ui.registerIcon("git.partly", [[<svg xmlns="http://www.w3.org/2000/svg" width="16" height="16" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="2"><path d="M3 8h10"/></svg>]])

ecs.event.declare("changed", "The folder's repository was read again, or a command of the git panel started or ended")

local folder = "" -- the folder, ending with a slash, or empty for none
local handlers = {} -- the tool's unsaved, save and open
local merger = nil ---@type function? the tool's merger of the files that it knows (setMerger)
local merges = {} -- what the merger gave of each conflict, by its path: the sides it read, the clashes, and the side chosen of each, picks
local repo = {} -- what the last read of the repository found (read)
local unticked = {} -- the changed files that the next commit leaves out, by path
local message = "" -- the commit's message, as typed
local notice = nil -- the outcome of the last action, { kind, text }, which the console shows, kept for a test
local busy = nil -- what the long command that runs does, such as "Fetching", for the panel
local stopped = false -- Cancel stopped it, which fail says
local fetchedAt = nil -- when the last fetch of the folder's repository ended, as hours and minutes
local commitFiles = {} -- the files of each commit that History showed, by hash, false while they are read
local logs = {} -- the commits that the last read listed, and what they were listed from, so they are read again only when that changes
local settingsShown = {} -- the panels that show Settings, whose part of the repository is read only while one does
local watches = {} -- the watch of the folder, and those of git's own files, which the folder's does not enter, by the path they watch
local soon = nil -- the timer that reads the repository a moment after the last change of its files
local late = nil -- the timer that reads it while changes keep coming

local function changed()
  ecs.event.emit("git.changed")
end

-- a URL's user and password, such as https://me:token@example.com/, which a notice never shows: only what follows the @ is kept
local function redact(text)
  return (text:gsub("(%a[%w+.-]*://)[^/@%s]+@", "%1"))
end

-- an action's outcome goes to the log, which the console shows with the plugin as its source, as every plugin's does, so it does not push
-- the panel's rows down (OpenECS-std DESIGN 35)
local LOG = { error = ecs.log.error, warning = ecs.log.warn, done = ecs.log.info, info = ecs.log.info }

local function say(kind, text)
  notice = text and { kind = kind, text = redact(text:gsub("^%s+", ""):gsub("%s+$", "")) } or nil
  if notice then
    LOG[kind](notice.text)
  end
  changed()
end

-- Tasks: each action is a function that runs in a coroutine and waits for each git it runs, one task after another, so two commands never
-- change the repository at once. A timer reads what the running gits wrote, and the task goes on when they exited.

local tasks = {} -- the tasks that wait, oldest first
local running = nil ---@type thread? the coroutine of the task that runs
local taskFolder = "" -- the folder that the running task works in, the folder when it started
local calls = nil -- the gits that the task waits for: each its program, what it wrote to its output and errors, and its code once it exited

-- resumes the task that runs, or starts the next one, until one waits for git or none is left
local function step()
  while true do
    if not running then
      local fn = table.remove(tasks, 1)
      if not fn then
        return
      end
      running, taskFolder = coroutine.create(fn), folder
    end
    local ok, problem = coroutine.resume(running)
    if not ok then
      ecs.log.error("A task of the git panel failed: " .. tostring(problem))
      calls, busy = nil, nil
    end
    if coroutine.status(running) == "dead" then
      running = nil
    elseif calls then
      return
    end
  end
end

local function queue(fn)
  tasks[#tasks + 1] = fn
  if not running then
    step()
  end
end

local SOON = 0.004 -- the seconds until the first look at the running gits, as a read's take a few milliseconds

-- Looks at the running gits after the given seconds: takes what they wrote, and goes on with the task when the last of them exited, else looks
-- again, a little later each time that none wrote, as a fetch takes seconds.
local function look(wait)
  ecs.timer.start(wait, false, function()
    local left = 0
    for _, call in ipairs(calls or {}) do
      if not call.code then
        local exited, code = call.program:exited()
        -- what it wrote before it exited can still be read
        repeat
          local out, err = call.program:read(), call.program:readErrors()
          call.out[#call.out + 1], call.err[#call.err + 1] = out, err
          wait = (out ~= "" or err ~= "") and SOON or wait
        until not exited or (out == "" and err == "")
        call.code = exited and code or nil
        left += exited and 0 or 1
      end
    end
    if left > 0 then
      look(math.min(wait * 1.5, 0.05))
    else
      step()
    end
  end)
end

-- Runs gits at once in the task's folder, as those that only read may, and waits for them all without blocking the tool. Each is a list of
-- arguments, which may name an input, which that git reads to its end, and an index, the file that it works on in place of the repository's.
-- Gives for each whether it succeeded, its output and its errors, and whether it started. Once one did not start, as on a computer without git,
-- the others are not tried, since process warns of each.
local function gits(list)
  calls = {}
  local started, reason = true, nil
  for i, args in ipairs(list) do
    local command = { "git", "-c", "core.quotePath=false" }
    for _, arg in ipairs(args) do
      command[#command + 1] = arg
    end
    local environment = args.index and { ENVIRONMENT[1], ENVIRONMENT[2], "GIT_INDEX_FILE=" .. args.index } or ENVIRONMENT
    local program
    if started then
      program, reason = process.start(command, taskFolder, environment)
      started = program ~= nil
    end
    calls[i] = { program = program, out = {}, err = {} }
    if program then
      if args.input and args.input ~= "" then
        program:write(args.input)
      end
      program:closeInput()
    else
      calls[i].code, calls[i].err[1] = -1, tostring(reason)
    end
  end
  look(SOON)
  coroutine.yield()
  local results = {}
  for i, call in ipairs(calls or {}) do
    results[i] = { ok = call.code == 0, out = table.concat(call.out), err = table.concat(call.err), started = call.program ~= nil }
  end
  calls = nil
  return results
end

-- runs one git as gits does, and gives whether it succeeded, its output and its errors
local function git(args, input, index)
  args.input, args.index = input, index
  local result = gits({ args })[1]
  return result.ok, result.out, result.err
end

-- a long command, such as a fetch, which the panel shows while it runs, with Cancel
local function long(label, args)
  busy, stopped = label, false
  changed()
  local ok, out, err = git(args)
  busy, stopped = nil, stopped and not ok
  return ok, out, stopped and label .. " was stopped." or err
end

-- the whole path of a file that git names, which may be from the task's folder, and ends with a new line
local function wholePath(path)
  path = path:gsub("[\r\n]+$", "")
  return (path:sub(1, 1) == "/" or path:match("^%a:[/\\]")) and path or taskFolder .. path
end

-- the branch that a switch of the panel left, as its stash says when that is the last one; nil otherwise
local function switchedFrom()
  local _, last = git({ "stash", "list", "-n", "1", "--format=%gs" })
  return last:match(STASH .. "(.-)[\r\n]*$")
end

-- what a failed git said: its errors, or its output
local function why(out, err)
  local text = (err ~= "" and err or out):gsub("^%s+", ""):gsub("%s+$", "")
  return text ~= "" and text or "git failed, and said nothing."
end

-- says why a git failed, which is no error when Cancel stopped it
local function fail(out, err)
  say(stopped and "warning" or "error", why(out, err))
  stopped = false
end

-- the lines of a text
local function lines(text)
  local list = {}
  for line in text:gmatch("[^\r\n]+") do
    list[#list + 1] = line
  end
  return list
end

-- the commits of a log in FORMAT, each with the files that its --name-status lines name
local function commitsOf(out)
  local list = {}
  for record in out:gmatch("\30([^\30]*)") do
    local head, rest = record:match("^([^\n]*)\n?(.*)$")
    local hash, subject, author, date = head:match("^([^\31]*)\31([^\31]*)\31([^\31]*)\31([^\31]*)$")
    if hash then
      local changedFiles = {}
      for _, line in ipairs(lines(rest)) do
        local letter, path = line:match("^(%a)%d*\t(.*)$")
        if letter then
          changedFiles[#changedFiles + 1] = { letter = letter, path = path }
        end
      end
      list[#list + 1] = { hash = hash, subject = subject, author = author, date = date, files = changedFiles }
    end
  end
  return list
end

-- one letter for a change of git's status, from its two letters, the index's and the working tree's: ? new, D deleted, A added, M changed
local function letterOf(x, y)
  if x == "?" then
    return "?"
  elseif x == "D" or y == "D" then
    return "D"
  elseif x == "A" then
    return "A"
  end
  return "M"
end

-- Gives the files panel a mark for each changed file, its letter in its colour, by its full path, so a folder that holds one shows a dot
-- (OpenECS-std DESIGN 29).
local function mark()
  local marks = {}
  if folder ~= "" then
    for _, change in ipairs(repo.changes or {}) do
      marks[folder .. change.path] = { letter = change.letter, color = COLORS[change.letter] }
    end
    for _, conflict in ipairs(repo.conflicts or {}) do
      marks[folder .. conflict.path] = { letter = "U", color = COLORS.U }
    end
  end
  files.setMarks("git", marks)
end

-- the path of a file in the folder, from its path in the repository
local function inFolder(path, prefix)
  return path:sub(1, #prefix) == prefix and path:sub(#prefix + 1) or path
end

-- the entries of git's config from a list that --list -z or --get-regexp -z gives: each its key, a new line and its value; git gives a key's
-- section and name in small letters
local function configEntries(out)
  local list = {}
  for entry in out:gmatch("([^%z]+)%z") do
    local key, value = entry:match("^([^\n]*)\n?(.*)$")
    list[#list + 1] = { key = key, value = value }
  end
  return list
end

-- the submodules that .gitmodules names, in its order, with what git submodule status says of each; an entry without a path names no folder,
-- so it is left out, as git does. A part of readSettings.
local function readSubmodules(top)
  local list, byName, byPath = {}, {}, {}
  local _, modules = git({ "config", "--file", top .. ".gitmodules", "--list", "-z" })
  for _, entry in ipairs(configEntries(modules)) do
    local name, field = entry.key:match("^submodule%.(.+)%.(%a+)$")
    if name and (field == "path" or field == "url") then
      byName[name] = byName[name] or { name = name, state = SUBMODULE_STATES[" "] }
      byName[name][field] = entry.value
      if field == "path" and not byPath[entry.value] then
        list[#list + 1], byPath[entry.value] = byName[name], byName[name]
      end
    end
  end
  if #list > 0 then
    local _, status = git({ "-C", top, "submodule", "status" })
    for _, line in ipairs(lines(status)) do
      local letter, hash, rest = line:match("^(.)(%x+) (.+)$")
      local sub = rest and (byPath[rest] or byPath[rest:gsub(" %(.*%)$", "")])
      if sub then
        sub.state, sub.commit = SUBMODULE_STATES[letter] or SUBMODULE_STATES[" "], hash:sub(1, 7)
      end
    end
  end
  return list
end

-- what Settings shows beside the branches: the repository's own config, the global identity, and the submodules, by their paths from the
-- repository's top folder. A part of read, while a panel shows Settings.
local function readSettings(top)
  local own, global = table.unpack(gits({
    { "config", "--local", "--list", "-z" },
    { "config", "--global", "-z", "--get-regexp", "^user\\.(name|email)$" },
  }))
  local identity = {}
  for _, entry in ipairs(configEntries(global.out)) do
    identity[entry.key] = entry.value
  end
  return { config = configEntries(own.out), global = identity, submodules = readSubmodules(top) }
end

-- the changes and the conflicts of a status in --porcelain=v2 -z, by their paths in the folder, and its headers, by name. A part of read.
local function statusOf(out, prefix)
  local changes, conflicts, headers, byPath = {}, {}, {}, {}
  for entry in out:gmatch("([^%z]+)%z") do
    local kind, rest = entry:sub(1, 1), entry:sub(3)
    if kind == "#" then
      local name, value = rest:match("^(%S+) (.*)$")
      headers[name or rest] = value
    elseif kind == "u" then
      -- u XY sub m1 m2 m3 mW h1 h2 h3 path: the hashes are the files' of the three sides, the base's, git's ours and its theirs
      local x, y, base, ours, theirs, path = rest:match("^(.)(.) " .. ("%S+ "):rep(5) .. "(%S+) (%S+) (%S+) (.*)$")
      conflicts[#conflicts + 1] = { path = inFolder(path, prefix), x = x, y = y, base = base, ours = ours, theirs = theirs }
    else
      -- 1 XY sub mH mI mW hH hI path, or ? path
      local x, y, path = rest:match("^(.)(.) " .. ("%S+ "):rep(6) .. "(.*)$")
      if kind == "?" then
        x, y, path = "?", "?", rest
      end
      path = inFolder(path, prefix)
      -- a file that the index removes and that is still on the disk, such as one that Add to .gitignore took out of the repository, is
      -- listed twice, removed and new: it is one change, a removal
      local twice = byPath[path]
      if twice and (x == "D" or twice.x == "D") then
        twice.x, twice.y, twice.letter = "D", "?", "D"
      else
        byPath[path] = { path = path, letter = letterOf(x, y), x = x, y = y }
        changes[#changes + 1] = byPath[path]
      end
    end
  end
  table.sort(changes, function(a, b)
    return a.path < b.path
  end)
  return changes, conflicts, headers
end

-- Reads the branches into found, from for-each-ref in BRANCH_FORMAT: the repository's own, the remotes', each remote's default branch, the
-- branch that the shown one follows, if it is there, and where Push sends the shown one, as a name and as git push's arguments. Gives the
-- commit of the branch that it follows. A part of read.
local function branchesOf(found, out)
  local commits, own = {}, nil
  found.branches, found.remoteBranches, found.remoteHeads = {}, {}, {}
  for _, line in ipairs(lines(out)) do
    local ref, commitOf, target, follows, remote, name, pushed, pushRemote = line:match(("([^\31]*)\31"):rep(7) .. "(.*)$")
    local branch, remoteBranch = ref:match("^refs/heads/(.*)$"), ref:match("^refs/remotes/(.*)$")
    commits[ref] = commitOf
    if branch then
      found.branches[#found.branches + 1] = branch
      own = branch == found.branch and { follows = follows, remote = remote, name = name, pushed = pushed, pushRemote = pushRemote } or own
    elseif target ~= "" then
      found.remoteHeads[#found.remoteHeads + 1] = target:match("^refs/remotes/(.*)$")
    else
      found.remoteBranches[#found.remoteBranches + 1] = remoteBranch
    end
  end
  -- a branch without a commit is no branch yet, so there is nothing to push
  if not own then
    return
  end
  found.upstream = commits[own.follows] and own.follows:match("^refs/%a+/(.*)$") or nil
  if not found.upstream or own.remote == "." then
    -- it follows none, or one of this repository's: Push sends it to the remote that git's settings name, else to origin, as git does, else to
    -- the first; one that follows none follows the branch that it makes there
    local there = {}
    for _, each in ipairs(found.remotes) do
      there[each] = each
    end
    local remote = there[own.pushRemote] or there.origin or found.remotes[1]
    if remote then
      found.pushTo = remote .. "/" .. found.branch
      found.pushArgs = found.upstream and { "--", remote, "HEAD" } or { "-u", "--", remote, "HEAD" }
    end
  elseif own.pushed == "" and own.pushRemote == own.remote then
    -- git push alone refuses a remote branch of another name than the branch's, so it is named
    found.pushTo, found.pushArgs = found.upstream, { "--", own.remote, "HEAD:" .. own.name }
  else
    found.pushTo, found.pushArgs = own.pushed:match("^refs/remotes/(.*)$") or own.pushRemote .. "/" .. found.branch, {}
  end
  return commits[own.follows]
end

-- Reads the commits that the tabs list into found: the history, what a pull would bring and what a push would send, each read again only when
-- what it is listed from changed: HEAD, the commit of the branch that is followed, or, when none is, any branch, which branches, the output of
-- for-each-ref, holds, once there is a remote to push to. A part of read.
local function readLogs(found, head, upstreamCommit, branches)
  local list = {}
  if head and logs.head ~= head then
    list[#list + 1] = { "log", "-n", tostring(HISTORY_LIMIT), FORMAT, DATE, keep = "history" }
  end
  local between = head and (upstreamCommit or found.pushTo and branches) or nil
  if head and (logs.head ~= head or logs.between ~= between) then
    logs.behind, logs.ahead, logs.aheadCount = {}, {}, 0
    local short = { "log", "-n", tostring(HISTORY_LIMIT), FORMAT, DATE, "--name-status", "--no-renames" }
    local function each(keep, ...)
      local args = { table.unpack(short) }
      for _, arg in ipairs({ ... }) do
        args[#args + 1] = arg
      end
      args.keep = keep
      list[#list + 1] = args
    end
    if upstreamCommit then
      if found.behindCount > 0 then
        each("behind", "HEAD.." .. upstreamCommit)
      end
      if found.aheadCount > 0 then
        each("ahead", upstreamCommit .. "..HEAD")
      end
    elseif found.pushTo then
      -- a branch that follows no remote branch sends what no remote branch has
      each("ahead", "HEAD", "--not", "--remotes")
      list[#list + 1] = { "rev-list", "--count", "HEAD", "--not", "--remotes" }
    end
  end
  for i, result in ipairs(#list > 0 and gits(list) or {}) do
    if list[i].keep then
      logs[list[i].keep] = commitsOf(result.out)
    else
      logs.aheadCount = tonumber(result.out) or 0
    end
  end
  logs.head, logs.between = head, between
  found.history = head and logs.history or {}
  found.behind, found.ahead = head and logs.behind or {}, head and logs.ahead or {}
  if not upstreamCommit then
    found.behindCount, found.aheadCount = 0, head and logs.aheadCount or 0
  end
end

local follow ---@type fun() watches what a change shows in

-- after the last conflict of a switch, its changes are uncommitted changes again, and its stash goes
local function finishSwitch(switching)
  local _, left = git({ "diff", "--name-only", "--diff-filter=U" })
  if left ~= "" or not switching then
    return
  end
  git({ "reset", "-q" })
  if switchedFrom() then
    git({ "stash", "drop", "-q" })
  end
end

-- whether a file still holds git's marks of a conflict, so no one has mended it by hand
local function hasMarks(path)
  local text = fs.read(taskFolder .. path) or ""
  return ("\n" .. text):find("\n<<<<<<< ", 1, true) ~= nil
end

-- What the tool's merger gives of a conflict with the sides chosen so far, asked once for each choice: its merged text and its clashes,
-- kept in merges, or nil when the tool does not merge the file. A part of read, and of a pick.
local function askMerger(conflict, switching, picks)
  local blobs, kept = conflict.base .. conflict.ours .. conflict.theirs, merges[conflict.path]
  if not kept or kept.blobs ~= blobs then
    local base, ours, theirs = table.unpack(gits({
      { "cat-file", "blob", conflict.base }, { "cat-file", "blob", conflict.ours }, { "cat-file", "blob", conflict.theirs },
    }))
    -- both sides may have made the file, which has no base then; a switch's stash makes the user's changes git's theirs (sideOf)
    local mine, other = switching and theirs or ours, switching and ours or theirs
    kept = { blobs = blobs, base = base.ok and base.out or nil, mine = mine.ok and mine.out, theirs = other.ok and other.out }
    merges[conflict.path] = kept
  end
  if picks or not kept.picks then
    kept.picks, kept.text, kept.clashes = picks or {}, nil, nil
    if merger and kept.mine and kept.theirs then
      local ok, text, clashes = pcall(merger, conflict.path, kept.base, kept.mine, kept.theirs, kept.picks)
      if ok then
        kept.text, kept.clashes = text, clashes or {}
      else
        say("error", ("%s could not be merged: %s"):format(conflict.path, tostring(text)))
      end
    end
  end
  return kept.text and kept
end

-- Merges a conflict with the sides chosen so far, and writes and stages the file when none is left to choose. Gives whether it did. A part of
-- read, and of a pick.
local function mergeFile(conflict, switching, picks)
  local merge = askMerger(conflict, switching, picks)
  conflict.clashes = merge and merge.clashes or nil
  if not merge then
    return false
  end
  for _, clash in ipairs(merge.clashes) do
    if not merge.picks[clash.key] then
      return false
    end
  end
  local ok, problem = fs.write(taskFolder .. conflict.path, merge.text)
  local out, err = "", tostring(problem)
  if ok then
    ok, out, err = git({ "--literal-pathspecs", "add", "-A", "--", conflict.path })
  end
  if not ok then
    fail(out, err)
  end
  return ok
end

-- Merges the conflicts of the files that the tool knows, as a read finds them, whether a pull of the panel or one in a terminal left them,
-- and gives each that has clashes left them to choose from. A file that someone mended by hand, which has none of git's marks, is left as it
-- is. Gives how many are resolved. A part of read.
local function mergeFiles(found)
  local merged, there = 0, {}
  for _, conflict in ipairs(found.conflicts) do
    there[conflict.path] = true
    if merger and conflict.x ~= "D" and conflict.y ~= "D" and hasMarks(conflict.path) and mergeFile(conflict, found.switching) then
      merged += 1
      say("done", conflict.path .. " was merged: both sides' changes are in it.")
    end
  end
  for path in pairs(merges) do
    merges[path] = there[path] and merges[path] or nil
  end
  return merged
end

-- Reads the repository of the task's folder: whether git is there, whether the folder is in a repository, its changes and conflicts, its
-- branches and remotes, the commits to pull and to push, the history, and what Settings shows; and merges the conflicts that the tool can. A task.
---@return integer merged how many conflicts it merged by itself
local function read()
  local at = taskFolder
  local found = {}
  if at == "" then
    repo = {}
    mark()
    changed()
    return 0
  end
  local places, status, branches, remotes = table.unpack(gits({
    { "rev-parse", "--show-prefix", "--show-cdup", "--git-path", "MERGE_HEAD", "--git-path", "MERGE_MSG", "--git-dir", "--git-common-dir" },
    { "status", "--porcelain=v2", "--branch", "-z", "--untracked-files=all", "--no-renames", "--", "." },
    { "for-each-ref", BRANCH_FORMAT, "refs/heads/", "refs/remotes/" },
    { "remote" },
  }))
  found.found, found.git = places.ok, true
  if not places.started then
    found.git = false
  elseif not places.ok then
    local ok, out = git({ "--version" })
    found.git = ok and out:match("^git version") ~= nil
    -- a folder with a repository of its own that git does not read, such as one that another user of the computer owns
    found.refused = found.git and fs.info(at .. ".git") and why(places.out, places.err) or nil
  else
    local prefix, top, mergeHead, mergeText, own, common = places.out:match(("([^\n]*)\n"):rep(6))
    local headers
    found.prefix, found.top, found.own, found.common = prefix, top, wholePath(own) .. "/", wholePath(common) .. "/"
    found.changes, found.conflicts, headers = statusOf(status.out, prefix)
    local head = headers["branch.oid"] ~= "(initial)" and headers["branch.oid"] or nil
    if headers["branch.head"] == "(detached)" then
      found.detached = (head or ""):sub(1, 7)
    else
      found.branch = headers["branch.head"]
    end
    found.remotes = lines(remotes.out)
    local ahead, behind = (headers["branch.ab"] or ""):match("^%+(%d+) %-(%d+)$")
    found.aheadCount, found.behindCount = tonumber(ahead) or 0, tonumber(behind) or 0
    readLogs(found, head, branchesOf(found, branches.out), branches.out)
    found.merging = fs.info(wholePath(mergeHead)) ~= nil
    if found.merging then
      found.mergeMessage = fs.read(wholePath(mergeText))
    elseif #found.conflicts > 0 then
      -- conflicts without a merge are a switch's, when the stash that it keeps the changes in is the last one
      found.switching = switchedFrom()
    end
    -- the settings of the last read show until a panel shows them again
    found.settings = next(settingsShown) and readSettings(top) or repo.settings
  end
  -- another folder was named while the repository was read
  if at ~= folder then
    return 0
  end
  local merged = #(found.conflicts or {}) > 0 and mergeFiles(found) or 0
  if merged > 0 then
    finishSwitch(found.switching)
    return merged + read()
  end
  repo = found
  local still = {}
  for _, change in ipairs(repo.changes or {}) do
    still[change.path] = unticked[change.path]
  end
  unticked = still
  if repo.merging and message == "" and repo.mergeMessage then
    message = (repo.mergeMessage:match("^[^\n]*") or "")
  end
  follow()
  mark()
  changed()
  return 0
end

local reading = false -- a read of the repository waits among the tasks

-- reads the repository again, once for every change that comes before the read starts
local function refresh()
  if not reading then
    reading = true
    queue(function()
      reading = false
      read()
    end)
  end
end

-- lets go of the timers that wait to read the repository
local function settle()
  for _, timer in pairs({ soon, late }) do
    timer:stop()
  end
  soon, late = nil, nil
end

local function readChanges()
  settle()
  refresh()
end

-- something changed outside the panel, such as by an editor or a terminal, or by a command of the panel: the repository is read again a
-- moment after the last change, so a burst of changes reads it once, and every two seconds while changes keep coming, as a build's do
local function filesChanged()
  if soon then
    soon:stop()
  end
  soon = ecs.timer.start(0.3, false, readChanges)
  late = late or ecs.timer.start(2, false, readChanges)
end

-- Watches the folder's files, and git's own, whose folder the folder's watch does not enter: HEAD, the index and a merge's files, which a
-- worktree has in a folder of its own, and the settings and the branches, which it shares with its repository.
function follow()
  local wanted = {} -- whether each watch takes the folders inside too, by its path
  -- without git, no change of a file brings anything new: Look again does, and watches again
  if folder ~= "" and repo.git ~= false then
    wanted[folder] = true
  end
  if repo.found then
    wanted[repo.own], wanted[repo.common] = false, false
    -- git keeps the branches in files of refs, or in a reftable
    for _, name in ipairs({ "refs", "reftable" }) do
      if fs.info(repo.common .. name) then
        wanted[repo.common .. name .. "/"] = true
      end
    end
  end
  for path, watch in pairs(watches) do
    if wanted[path] == nil then
      watch:stop()
      watches[path] = nil
    end
  end
  for path, recursive in pairs(wanted) do
    watches[path] = watches[path] or fs.watch(path, function(_, _, change)
      -- a folder that went may be made again, which the next read then watches
      if change == "gone" then
        watches[path] = nil
      end
      filesChanged()
    end, recursive)
  end
end

local function setFolder(path)
  ecs.check(type(path) == "string" and (path == "" or path:sub(-1) == "/" or path:sub(-1) == "\\"), "git.setFolder takes a folder's path that ends with a slash, or an empty text.")
  if path == folder then
    return
  end
  settle()
  folder, repo, unticked, message, notice, fetchedAt, commitFiles, logs = path, {}, {}, "", nil, nil, {}, {}
  follow()
  mark()
  changed()
  refresh()
end

-- The tool's handlers (DESIGN 35).

-- the tool's files that are not saved, by their paths in the folder
local function unsavedFiles()
  local list = handlers.unsaved and handlers.unsaved() or {}
  return type(list) == "table" and list or {}
end

-- Asks about the tool's unsaved files before a commit, a pull or a switch, whose verb is given: save them, go on without them, or cancel.
-- Gives true to go on.
local function askUnsaved(verb)
  local list = unsavedFiles()
  if #list == 0 then
    return true
  end
  local answer = ecs.dialog.showMessage("Unsaved files", ("These files have changes that are not saved:\n%s\n\nSave them before the %s?"):format(
    table.concat(list, "\n"), verb), { "Save and " .. verb, verb:sub(1, 1):upper() .. verb:sub(2) .. " without them", "Cancel" })
  if answer == 1 then
    local saved, problem = true, nil
    if handlers.save then
      saved, problem = handlers.save()
    end
    if not saved then
      say("error", "The files were not saved: " .. tostring(problem))
      return false
    end
  end
  return answer == 1 or answer == 2
end

-- opens a file as the files panel does (DESIGN 29): with its kind's opener of fs, else with the program that the user chose for its ending, the tool's
-- open, or the system's program for it
local function open(path)
  if fs.kindOf(path)?.opens then
    fs.openFile(path)
  elseif handlers.open and process.programOf(path) == "" then
    handlers.open(path)
  else
    local opened, problem = process.openPath(folder .. path)
    if not opened then
      say("error", tostring(problem))
    end
  end
end

-- The actions of the panel's buttons. Each asks what it must first, then queues its task, which reads the repository again at its end.

-- Whether the commit takes a change: the ticks say, but a merge's commit takes what the pull brought and the resolutions, which git staged, and
-- leaves the user's other changes as they are.
local function isTicked(change)
  if repo.merging then
    return change.x ~= "." and change.x ~= "?"
  end
  return not unticked[change.path]
end

local function tickedPaths()
  local list = {}
  for _, change in ipairs(repo.changes or {}) do
    list[#list + 1] = isTicked(change) and change.path or nil
  end
  return list
end

-- paths as git reads them from its input, with --pathspec-from-file=- and --pathspec-file-nul
local function pathList(paths)
  return table.concat(paths, "\0") .. "\0"
end

-- Commits the ticked files alone, whatever git's staging area holds, so staging is done behind the button, as git commit --only does: in an
-- index of its own, made from the last commit, each file is added as it is on the disk, or taken out where the repository's index takes it
-- out, such as a file that Add to .gitignore took out and that stays on the disk; then the repository's index takes those files from the
-- new commit, and the files left unticked keep their changes. A task.
local function commitPaths(paths, text)
  local added, removed = {}, {}
  local byPath = {}
  for _, change in ipairs(repo.changes or {}) do
    byPath[change.path] = change
  end
  for _, path in ipairs(paths) do
    local list = byPath[path] and byPath[path].x == "D" and removed or added
    list[#list + 1] = path
  end
  local _, index = git({ "rev-parse", "--git-path", "index.git-panel" })
  index = wholePath(index)
  local hasHead = git({ "rev-parse", "-q", "--verify", "HEAD" })
  local ok, out, err = git({ "read-tree", hasHead and "HEAD" or "--empty" }, nil, index)
  if ok and #added > 0 then
    ok, out, err = git({ "--literal-pathspecs", "add", "-A", "--pathspec-from-file=-", "--pathspec-file-nul" }, pathList(added), index)
  end
  if ok and #removed > 0 then
    ok, out, err = git({ "--literal-pathspecs", "rm", "-q", "-r", "--cached", "--ignore-unmatch", "--pathspec-from-file=-", "--pathspec-file-nul" },
      pathList(removed), index)
  end
  if ok then
    ok, out, err = git({ "commit", "-q", "-m", text }, nil, index)
  end
  fs.remove(index)
  if ok then
    git({ "--literal-pathspecs", "reset", "-q", "--pathspec-from-file=-", "--pathspec-file-nul" }, pathList(paths))
  end
  return ok, out, err
end

local function commit()
  if message:match("^%s*$") then
    return say("warning", "Write what changed in the message first.")
  end
  local saving = #unsavedFiles() > 0
  if not askUnsaved("commit") then
    return
  end
  local text = message
  queue(function()
    -- the files that were just saved are read first, so the commit takes them, ticked as every new change is
    if saving then
      read()
    end
    local paths, merging = tickedPaths(), repo.merging
    if not merging and #paths == 0 then
      return say("warning", "Tick the files to commit first.")
    end
    local ok, out, err
    if merging then
      -- a merge commits what the pull brought with the conflicts' resolutions, all at once, as git makes no merge of some files
      ok, out, err = git({ "commit", "-q", "-m", text })
    else
      ok, out, err = commitPaths(paths, text)
    end
    if ok then
      message = ""
      say("done", "Committed: " .. text:match("^[^\n]*"))
    else
      fail(out, err)
    end
    read()
  end)
end

-- Discards the changes of a file, or of every file in a folder of the Changes tree, which what names, after a question: a tracked file goes
-- back to its last commit, and a new or added one goes to the system's trash.
local function discard(list, what)
  local question
  if #list == 1 then
    local change = list[1]
    what = change.path
    question = ("Discard the changes to %s?\n%s"):format(what, change.x == "?" and "The file goes to the system's trash."
      or change.x == "A" and "No commit holds it, so it goes to the system's trash."
      or "It goes back to its last commit, and its changes are lost.")
  else
    question = ("Discard the changes to the %d files in %s?\nChanged files go back to their last commit, and new files go to the system's trash."):format(#list, what)
  end
  if ecs.dialog.showMessage("Discard " .. what, question, { "Discard", "Cancel" }) ~= 1 then
    return
  end
  queue(function()
    local restored, added, trashed = {}, {}, {}
    for _, change in ipairs(list) do
      if change.x == "A" then
        added[#added + 1] = change.path
      elseif change.x ~= "?" then
        restored[#restored + 1] = change.path
      end
      if change.x == "A" or change.x == "?" then
        trashed[#trashed + 1] = change.path
      end
    end
    local ok, out, err = true, "", ""
    if #added > 0 then
      ok, out, err = git({ "--literal-pathspecs", "rm", "-q", "-f", "--cached", "--pathspec-from-file=-", "--pathspec-file-nul" }, pathList(added))
    end
    if ok and #restored > 0 then
      ok, out, err = git({ "--literal-pathspecs", "restore", "--source=HEAD", "--staged", "--worktree", "--pathspec-from-file=-", "--pathspec-file-nul" },
        pathList(restored))
    end
    for _, path in ipairs(trashed) do
      if ok and fs.info(taskFolder .. path) then
        ok, err = fs.trash(taskFolder .. path)
        err = tostring(err)
      end
    end
    if ok then
      say("done", "Discarded " .. what .. ".")
    else
      fail(out, err)
    end
    read()
  end)
end

-- runs one git command as a task: says what it did, or why it failed, and reads the repository again
local function run(args, done, label)
  queue(function()
    local ok, out, err
    if label then
      ok, out, err = long(label, args)
    else
      ok, out, err = git(args)
    end
    if ok then
      say("done", done)
    else
      fail(out, err)
    end
    read()
  end)
end

-- Ignored files (OpenECS-std DESIGN 35). A line of .gitignore, as a pathspec of git's, matches names with a pattern, where *, ? and [ stand for
-- others: brackets keep each as it is, since git for Windows takes a backslash in a pathspec for a folder's end. A backslash, which no name
-- on Windows holds, keeps itself, and a line's last space, which .gitignore leaves out otherwise.
local function patternOf(text)
  return (text:gsub("[*?[]", "[%0]"):gsub("\\", "\\\\"):gsub(" $", "\\ "))
end

-- opens the folder's .gitignore in the code editor, after making it when it is not there
local function editIgnore()
  local path = folder .. ".gitignore"
  if not fs.info(path) then
    local made, problem = fs.write(path, "")
    if not made then
      return say("error", "The .gitignore was not made: " .. tostring(problem))
    end
  end
  open(".gitignore")
end

-- Adds a line to the folder's .gitignore, unless it holds it already. The files that git tracks and that match spec, a pathspec, are
-- not ignored by it: when there are any, a question asks to take them out of the repository, from the next commit on, and they stay on
-- the disk. A task, as the question waits on what git lists.
local function ignore(line, spec)
  queue(function()
    local _, listed = git({ "ls-files", "-z", "--", spec })
    local count = select(2, listed:gsub("%z", ""))
    if count > 0 and ecs.dialog.showMessage("Ignore " .. line, ("%d %s that the repository holds %s %s.\nIgnore %s, and take %s out of the repository at the next commit? The files stay on your disk."):format(
      count, count == 1 and "file" or "files", count == 1 and "matches" or "match", line, count == 1 and "it" or "them", count == 1 and "it" or "them"),
      { "Ignore", "Cancel" }) ~= 1 then
      return
    end
    local path = taskFolder .. ".gitignore"
    local text = fs.read(path) or ""
    local has = false
    for each in (text .. "\n"):gmatch("([^\n]*)\n") do
      has = has or each:gsub("\r$", "") == line
    end
    if not has then
      local written, problem = fs.write(path, text .. ((text == "" or text:sub(-1) == "\n") and "" or "\n") .. line .. "\n")
      if not written then
        say("error", "The .gitignore was not changed: " .. tostring(problem))
        return read()
      end
    end
    if count > 0 then
      local ok, out, err = git({ "rm", "-r", "-q", "--cached", "--", spec })
      if not ok then
        fail(out, err)
        return read()
      end
    end
    say("done", ("Ignored %s%s."):format(line, count > 0 and ", which leaves the repository at the next commit" or ""))
    read()
  end)
end

-- Submodules, whose paths are from the repository's top folder, where their commands run (OpenECS-std DESIGN 35).

-- adds a submodule from its URL at a path in the folder, or where its URL's last part names, as git does
local function addSubmodule(url, path)
  url, path = url:gsub("^%s+", ""):gsub("%s+$", ""), path:gsub("^%s+", ""):gsub("%s+$", ""):gsub("\\", "/"):gsub("/+$", "")
  if url == "" then
    return say("warning", "Type the submodule's URL first.")
  end
  if path == "" then
    path = (url:gsub("[/\\]+$", ""):match("([^/\\:]+)$") or ""):gsub("%.git$", "")
  end
  run({ "-C", repo.top or "", "submodule", "add", "-q", "--", url, (repo.prefix or "") .. path }, "Added the submodule " .. path .. ".", "Adding " .. path)
  return true
end

-- gets the commit that the repository names for one submodule, or for each: downloads it first when it is not set up
local function updateSubmodules(sub)
  local args = { "-C", repo.top or "", "submodule", "update", "--init", "--recursive" }
  if sub then
    args[#args + 1] = "--"
    args[#args + 1] = sub.path
  end
  run(args, sub and ("Updated %s."):format(sub.path) or "Updated the submodules.", "Updating submodules")
end

local function removeSubmodule(sub)
  if ecs.dialog.showMessage("Remove " .. sub.path, ("Remove the submodule %s?\nIts folder and the copy of its repository go, and the next commit removes it from the repository."):format(sub.path),
    { "Remove", "Cancel" }) ~= 1 then
    return
  end
  queue(function()
    local ok, out, err = git({ "-C", repo.top or "", "submodule", "deinit", "-q", "-f", "--", sub.path })
    if ok then
      ok, out, err = git({ "-C", repo.top or "", "rm", "-q", "-f", "--", sub.path })
    end
    if ok then
      -- the submodule's repository, which git keeps in its own folder so that a deinit loses no commits, goes to the system's trash, where
      -- the user gets it back
      local _, kept = git({ "rev-parse", "--git-path", "modules/" .. sub.name })
      kept = wholePath(kept)
      if fs.info(kept) then
        local removed, problem = fs.trash(kept)
        ok, err = removed, tostring(problem)
      end
    end
    if ok then
      say("done", "Removed the submodule " .. sub.path .. ".")
    else
      fail(out, err)
    end
    read()
  end)
end

-- Settings: remotes, config and the branch's upstream (OpenECS-std DESIGN 35). A setting's value never goes to the log, as it may be a
-- secret, and a URL goes there without its user and password.

local function addRemote(name, url)
  name, url = name:gsub("^%s+", ""):gsub("%s+$", ""), url:gsub("^%s+", ""):gsub("%s+$", "")
  if name == "" or url == "" then
    return say("warning", "Type the remote's name and URL first.")
  end
  run({ "remote", "add", "--", name, url }, ("Added the remote %s, at %s."):format(name, url))
  return true
end

local function setRemoteUrl(name, url)
  url = url:gsub("^%s+", ""):gsub("%s+$", "")
  if url == "" then
    return say("warning", "Type the remote's URL first.")
  end
  run({ "remote", "set-url", "--", name, url }, ("The remote %s is %s."):format(name, url))
end

local function removeRemote(name)
  if ecs.dialog.showMessage("Remove " .. name, ("Remove the remote %s?\nIts URL and its remote branches are forgotten; the remote itself does not change."):format(name),
    { "Remove", "Cancel" }) ~= 1 then
    return
  end
  run({ "remote", "remove", "--", name }, "Removed the remote " .. name .. ".")
end

-- sets a key of the repository's own config, or takes it away for an empty value
local function setConfig(key, value)
  key = key:gsub("^%s+", ""):gsub("%s+$", "")
  if key == "" then
    return say("warning", "Type the setting's name first.")
  end
  if value == nil or value == "" then
    queue(function()
      local ok, out, err = git({ "config", "--local", "--unset-all", "--", key })
      -- git's code 5 says that the key was not set, which is what was asked
      if ok or (out == "" and err == "") then
        say("done", "Removed " .. key .. ".")
      else
        fail(out, err)
      end
      read()
    end)
  else
    run({ "config", "--local", "--replace-all", "--", key, value }, "Set " .. key .. ".")
  end
  return true
end

-- takes a key away from the repository's own config, after a question, as every button that removes something asks
local function removeConfig(key)
  if ecs.dialog.showMessage("Remove " .. key, ("Remove the setting %s?\nIts value in this repository is forgotten, and git uses your global one or its own default."):format(key),
    { "Remove", "Cancel" }) == 1 then
    setConfig(key, nil)
  end
end

-- the remote branch that the branch pulls from and pushes to, or none for nil
local function setUpstream(name)
  if name then
    run({ "branch", "--set-upstream-to=" .. name }, ("%s follows %s."):format(repo.branch, name))
  else
    run({ "branch", "--unset-upstream" }, ("%s follows no remote branch."):format(repo.branch))
  end
end

local function fetch()
  queue(function()
    local ok, out, err = long("Fetching", { "fetch", "-q" })
    if ok then
      fetchedAt = os.date("%H:%M")
      say("done", "Fetched.")
    else
      fail(out, err)
    end
    read()
  end)
end

local function pull()
  if not repo.upstream then
    return say("warning", "The branch has no remote branch to pull from yet: Push sends it there first.")
  end
  if not askUnsaved("pull") then
    return
  end
  queue(function()
    local ok, out, err = long("Pulling", { "pull", "-q", "--no-rebase", "--no-edit" })
    fetchedAt = os.date("%H:%M")
    local merged = read()
    if #(repo.conflicts or {}) > 0 then
      say("warning", "The pull stopped where both sides changed the same lines. Choose a side for each file in Conflicts, then commit the merge.")
    elseif merged > 0 then
      say("done", "Pulled. Both sides changed the same files, which are merged now: commit the merge in Changes.")
    elseif ok then
      say("done", "Pulled.")
    else
      fail(out, err)
    end
  end)
end

local function push()
  if not repo.pushTo then
    return say("warning", #(repo.remotes or {}) == 0 and "The repository has no remote to push to: add its URL in Remote first."
      or "There is no branch to push yet: a branch starts with its first commit.")
  end
  queue(function()
    local args = { "push", "-q" }
    for _, arg in ipairs(repo.pushArgs or {}) do
      args[#args + 1] = arg
    end
    local target = repo.pushTo
    local ok, out, err = long("Pushing", args)
    if ok then
      say("done", "Pushed to " .. target .. ".")
    else
      fail(out, err)
    end
    read()
  end)
end

local function cancel()
  if calls and busy then
    stopped = true
    calls[1].program:kill(true)
  end
end

-- the changes that git carries to another branch: every one but the new files, which stay where they are
local function trackedChanges()
  local count = 0
  for _, change in ipairs(repo.changes or {}) do
    count += change.x ~= "?" and 1 or 0
  end
  return count
end

local function switch(name)
  if name == repo.branch then
    return
  end
  local carried, unsaved = trackedChanges(), unsavedFiles()
  local told = {}
  if carried > 0 then
    told[#told + 1] = ("%d changes are not committed. They go along to %s; where one clashes with %s, the files show in Conflicts, to choose a side."):format(
      carried, name, name)
  end
  if #unsaved > 0 then
    told[#told + 1] = "These files have changes that are not saved:\n" .. table.concat(unsaved, "\n")
  end
  if #told > 0 then
    local buttons = #unsaved > 0 and { "Save and switch", "Switch without saving", "Cancel" } or { "Switch", "Cancel" }
    local answer = ecs.dialog.showMessage("Switch to " .. name, table.concat(told, "\n\n"), buttons)
    if answer == #buttons or not answer then
      return
    end
    if #unsaved > 0 and answer == 1 and handlers.save then
      local saved, problem = handlers.save()
      if not saved then
        return say("error", "The files were not saved: " .. tostring(problem))
      end
    end
  end
  local from = repo.branch or repo.detached
  queue(function()
    local ok, out, err
    if carried > 0 then
      -- the changes wait in a stash while the branch is switched, then come back on it; a clash stops there, with the stash kept, so Abort can
      -- bring them back to the branch they came from
      ok, out, err = git({ "stash", "push", "-q", "-m", STASH .. from })
      local stashed = ok and switchedFrom() == from
      if ok then
        ok, out, err = git({ "switch", "-q", "--", name })
        if not ok and stashed then
          git({ "stash", "pop", "-q" })
        elseif ok and stashed then
          local popped, popOut, popErr = git({ "stash", "pop", "-q" })
          read()
          if #(repo.conflicts or {}) > 0 then
            return say("warning", ("Switched to %s, where changes clash with yours. Choose a side for each file in Conflicts."):format(name))
          elseif not popped and switchedFrom() then
            return fail(popOut, popErr)
          end
        end
      end
    else
      ok, out, err = git({ "switch", "-q", "--", name })
    end
    if ok then
      say("done", "Switched to " .. name .. ".")
    else
      fail(out, err)
    end
    read()
  end)
end

local function newBranch(name)
  name = name:gsub("^%s+", ""):gsub("%s+$", "")
  if name == "" then
    return say("warning", "Type the new branch's name first.")
  end
  queue(function()
    local ok, out, err = git({ "switch", "-q", "-c", name })
    if ok then
      say("done", ("Made %s, and switched to it; the changes went along."):format(name))
    else
      fail(out, err)
    end
    read()
  end)
  return true
end

-- adds a remote of the name origin, or gives origin another URL
local function setRemote(url)
  url = url:gsub("^%s+", ""):gsub("%s+$", "")
  if url == "" then
    return say("warning", "Type the remote's URL first.")
  end
  queue(function()
    local has = git({ "remote", "get-url", "origin" })
    local ok, out, err = git({ "remote", has and "set-url" or "add", "--", "origin", url })
    if ok then
      say("done", "The remote origin is " .. url .. ".")
    else
      fail(out, err)
    end
    read()
  end)
  return true
end

local function makeRepository(url)
  url = url:gsub("^%s+", ""):gsub("%s+$", "")
  queue(function()
    -- git init makes no files beside .git, so a .gitignore that the tool keeps in the folder stays as it is
    local ok, out, err = git({ "init", "-q" })
    if ok and url ~= "" then
      ok, out, err = git({ "remote", "add", "--", "origin", url })
    end
    if ok then
      say("done", "Made a repository.")
    else
      fail(out, err)
    end
    read()
  end)
end

-- The conflicts. A merge's side of the branch is git's ours and the pulled side its theirs; a switch's stash, popped on the branch it
-- switched to, makes the uncommitted changes git's theirs. Mine is the user's side: the branch for a pull, the changes for a switch.

local function sideOf(conflict, mine)
  local ours = mine == not repo.switching
  return ours and "--ours" or "--theirs", ours and conflict.x or conflict.y
end

-- takes one side of a clash of a file that the tool merges, or of each one without a key; the last choice resolves the file
local function pick(path, key, side)
  queue(function()
    for _, conflict in ipairs(repo.conflicts or {}) do
      if conflict.path == path and conflict.clashes then
        local picks = {}
        for _, clash in ipairs(conflict.clashes) do
          picks[clash.key] = (not key or key == clash.key) and side or merges[path].picks[clash.key]
        end
        if mergeFile(conflict, repo.switching, picks) then
          finishSwitch(repo.switching)
          say("done", path .. " is resolved.")
          read()
        end
      end
    end
    changed()
  end)
end

local function resolve(conflict, mine)
  if conflict.clashes and mine ~= nil then
    return pick(conflict.path, nil, mine and "mine" or "theirs")
  end
  queue(function()
    local ok, out, err = true, "", ""
    if mine ~= nil then
      local option, letter = sideOf(conflict, mine)
      if letter == "D" then
        -- the side that deleted the file wins
        ok, out, err = git({ "--literal-pathspecs", "rm", "-q", "--", conflict.path })
      else
        ok, out, err = git({ "--literal-pathspecs", "checkout", option, "--", conflict.path })
      end
    end
    if ok then
      ok, out, err = git({ "--literal-pathspecs", "add", "-A", "--", conflict.path })
    end
    if ok then
      finishSwitch(repo.switching)
      say("done", conflict.path .. " is resolved.")
    else
      fail(out, err)
    end
    read()
  end)
end

local function abort()
  local switching = repo.switching
  local what = switching and ("Go back to %s, with the changes as they were before the switch?"):format(switching)
    or "Stop the merge, and go back to the branch as it was before the pull?"
  if ecs.dialog.showMessage("Abort", what, { "Abort", "Cancel" }) ~= 1 then
    return
  end
  queue(function()
    local ok, out, err
    if switching then
      -- a stash made since the last read, such as in a terminal, is not the switch's
      if switchedFrom() ~= switching then
        say("error", "Another stash was made after the switch, so Abort would bring back other changes. Nothing was changed.")
        return read()
      end
      ok, out, err = git({ "reset", "-q", "--hard" })
      if ok then
        -- the switch may have left a commit, not a branch
        local branch = git({ "show-ref", "-q", "--verify", "refs/heads/" .. switching })
        ok, out, err = git(branch and { "switch", "-q", "--", switching } or { "switch", "-q", "--detach", "--", switching })
      end
      if ok then
        ok, out, err = git({ "stash", "pop", "-q" })
      end
    else
      ok, out, err = git({ "merge", "--abort" })
    end
    if ok then
      say("done", "Aborted.")
    else
      fail(out, err)
    end
    read()
  end)
end

-- the files of a commit that History chose, read once
local function readCommitFiles(hash)
  if commitFiles[hash] ~= nil then
    return
  end
  commitFiles[hash] = false
  queue(function()
    local _, out = git({ "diff-tree", "-r", "--no-commit-id", "--name-status", "--no-renames", "--root", "-m", "--first-parent", hash })
    local list = {}
    for _, line in ipairs(lines(out)) do
      local letter, path = line:match("^(%a)%d*\t(.*)$")
      if letter then
        list[#list + 1] = { letter = letter, path = path }
      end
    end
    commitFiles[hash] = list
    changed()
  end)
end

-- The panel. Its state is an object of Git, whose functions are methods.

local Git = {}
Git.__index = Git

-- the ids of the elements whose rectangles the saved state gives, which a test clicks
local RECTS = { "tabs", "commit", "message", "all", "fetch", "pull", "push", "url", "setUrl", "make", "abort", "branchName", "newBranch", "history", "commitFiles", "retry", "cancel",
  "changes", "gitignore", "settings", "back", "remoteName", "remoteUrl", "addRemote", "user.name", "user.email", "upstream", "updateSubmodules", "submoduleUrl",
  "submodulePath", "addSubmodule", "configKey", "configValue", "addConfig", "remotes:heading", "identity:heading", "branch:heading",
  "submodules:heading", "options:heading", "config:heading" }

local function letterText(letter)
  return { text = letter, bold = true, color = COLORS[letter], font = "mono" }
end

-- a file's row of a commit: its letter and path
local function fileRow(file, id)
  return ui.text({ letterText(file.letter), "  ", file.path }, { id = id, color = "textDim" })
end

-- the changes of a node of the tree: a file's own, or every one in a folder
local function changesOf(node)
  return node.change and { node.change } or node.changes
end

-- how many of a list of changes are ticked
local function tickedOf(changes)
  local count = 0
  for _, change in ipairs(changes) do
    count += isTicked(change) and 1 or 0
  end
  return count
end

-- Why Discard waits for a node of the tree, or nil: a merge's commit without a change that the pull brought takes it back for everyone.
local function discardWaits(node)
  return repo.merging and tickedOf(changesOf(node)) > 0
    and "Commit the merge first: these changes came with the pull, and discarding them would undo them for everyone" or nil
end

-- What a node's row shows: a file's letter and name, or a folder's icon, name and count; and at its end Discard and the tick, which shows a
-- dash while a folder's files are ticked in part. A node gives them when ui asks for them, which it does for the rows in view.
local ROW = { __index = function(node, key)
  if key == "label" then
    return node.change and { letterText(node.change.letter), "  ", node.name }
      or { ui.icon("folder", { color = "accent" }), " ", node.name, { text = "  " .. #node.changes, color = "textDim" } }
  elseif key == "marks" then
    local list = changesOf(node)
    local ticked = tickedOf(list)
    return {
      { id = "discard", label = { ui.icon("reset") }, on = false,
        tooltip = discardWaits(node) or node.change and "Discard changes to this file" or "Discard every change in this folder" },
      { id = "tick", label = { ui.icon(ticked > 0 and ticked < #list and "git.partly" or "done") }, on = ticked > 0,
        tooltip = repo.merging and "The merge's commit takes what the pull brought and what you resolved" or "Include in the commit" },
    }
  end
end }

local shownTree = {} -- the tree that changeTree gave last, with its changes

-- The changes as a tree of folders, every folder a node of its own: a folder's id is its path with a slash at its end, and a file's its
-- path, so the two never meet. Folders come before files, each by name, and each folder knows the changes in it, at any depth. It is made once
-- for each read of the repository.
local function changeTree(changes)
  if shownTree.changes == changes then
    return shownTree.nodes, shownTree.byId
  end
  local top = { children = {}, folders = {} }
  local byId = {}
  for _, change in ipairs(changes) do
    local node, at = top, ""
    for part in change.path:gmatch("([^/]+)/") do
      at = at .. part .. "/"
      local inner = node.folders[part]
      if not inner then
        inner = setmetatable({ id = at, name = part, children = {}, folders = {}, changes = {} }, ROW)
        node.folders[part], node.children[#node.children + 1], byId[at] = inner, inner, inner
      end
      inner.changes[#inner.changes + 1] = change
      node = inner
    end
    local leaf = setmetatable({ id = change.path, name = change.path:match("([^/]*)$"), change = change }, ROW)
    node.children[#node.children + 1], byId[change.path] = leaf, leaf
  end
  local function sort(list)
    table.sort(list, function(a, b)
      if (a.change == nil) ~= (b.change == nil) then
        return a.change == nil
      end
      return a.name < b.name
    end)
    for _, node in ipairs(list) do
      if node.children then
        sort(node.children)
      end
    end
  end
  sort(top.children)
  shownTree = { changes = changes, nodes = top.children, byId = byId }
  return top.children, byId
end

-- the folders that the tree shows open: each but those the user closed
local function openFolders(byId, closed)
  local open = {}
  for id, node in pairs(byId) do
    open[id] = node.change == nil and not closed[id] or nil
  end
  return open
end

function Git:changeMenu(node)
  if not node then
    return
  end
  local entries = {}
  if node.change then
    entries[#entries + 1] = { label = "Open", enabled = node.change.letter ~= "D", onClick = function()
      open(node.change.path)
    end }
  end
  local waits = discardWaits(node)
  entries[#entries + 1] = { label = "Discard", enabled = not waits, tooltip = waits, onClick = function()
    discard(changesOf(node), node.id)
  end }
  entries[#entries + 1] = { line = true }
  local ignores = {}
  if node.change then
    local line = "/" .. patternOf(node.id)
    ignores[1] = { label = "This file", tooltip = "Adds " .. line, onClick = function()
      ignore(line, ":(literal)" .. node.id)
    end }
    local ending = node.name:match("^.+(%.[^.]+)$")
    if ending then
      ignores[2] = { label = ("All %s files"):format(ending), tooltip = "Adds *" .. patternOf(ending), onClick = function()
        ignore("*" .. patternOf(ending), "*" .. patternOf(ending))
      end }
    end
  else
    local line = "/" .. patternOf(node.id)
    ignores[1] = { label = "This folder", tooltip = "Adds " .. line, onClick = function()
      ignore(line, ":(literal)" .. node.id)
    end }
  end
  entries[#entries + 1] = { label = "Add to .gitignore", entries = ignores }
  entries[#entries + 1] = { label = "Edit .gitignore", onClick = editIgnore }
  self.panel:openMenu(entries)
end

function Git:changesTab()
  local changes = repo.changes or {}
  local ticked = tickedOf(changes)
  local nodes, byId = changeTree(changes)
  self.closed = self.closed or {}
  -- what Commit waits for, which its tooltip says; the tool's unsaved files can be saved for the commit, so they count as changes
  local waits = nil
  if message:match("^%s*$") then
    waits = "Write what changed in the message first"
  elseif #(repo.conflicts or {}) > 0 then
    waits = "Resolve the conflicts first"
  elseif not repo.merging and ticked == 0 and #unsavedFiles() == 0 then
    waits = #changes == 0 and "There are no changes to commit" or "Tick the files to commit first"
  end
  local children = {
    ui.row({ gap = 6, align = "center" }, {
      ui.field(message, { id = "message", grow = 1, placeholder = "Commit message", onChange = function(text)
        message = text
      end, onSubmit = function(text)
        message = text
      end }),
      ui.button("Commit", { id = "commit", tooltip = waits or "Commit the ticked files", disabled = busy ~= nil or waits ~= nil, onClick = commit }),
    }),
  }
  if repo.merging then
    children[#children + 1] = ui.notice("info", #(repo.conflicts or {}) > 0 and "Merge in progress: resolve conflicts, then commit."
      or "A merge waits for its commit: Commit commits what the pull brought, with the conflicts' resolutions.")
  end
  local editButton = ui.button(".gitignore", { id = "gitignore", tooltip = "Open .gitignore, the list of files that git leaves out, in the code editor", onClick = editIgnore })
  if #changes == 0 then
    children[#children + 1] = ui.row({ gap = 8, align = "center" }, { ui.text("Nothing changed since the last commit.", { style = STYLES.note, grow = 1 }), editButton })
  else
    children[#children + 1] = ui.row({ gap = 8, align = "center", wrap = true }, {
      ui.toggle(ticked == #changes, { id = "all", disabled = repo.merging, label = ("%d of %d files ticked"):format(ticked, #changes),
        tooltip = "Tick or untick every file", onChange = function(on)
          unticked = {}
          if not on then
            for _, change in ipairs(changes) do
              unticked[change.path] = true
            end
          end
        end }),
      ui.space({ grow = 1 }),
      editButton,
    })
    children[#children + 1] = ui.tree(nodes, {
      id = "changes", grow = 1, open = openFolders(byId, self.closed), selected = byId[self.chosenChange or ""] and self.chosenChange or nil,
      tooltip = "Double-click to open a file, right-click for more",
      onToggle = function(id, isOpen)
        self.closed[id] = not isOpen or nil
      end,
      onSelect = function(id)
        self.chosenChange = id
      end,
      onOpen = function(id)
        local node = byId[id]
        if node and node.change and node.change.letter ~= "D" then
          open(node.change.path)
        elseif node and not node.change then
          self.closed[id] = not self.closed[id] or nil
        end
      end,
      onMark = function(id, markId)
        local node = byId[id]
        local list = node and changesOf(node) or {}
        if node and markId == "discard" and not discardWaits(node) then
          discard(list, node.id)
        elseif markId == "tick" and not repo.merging then
          -- a folder ticked in part ticks every file in it; one ticked whole unticks them
          local all = tickedOf(list) == #list
          for _, change in ipairs(list) do
            unticked[change.path] = all or nil
          end
        end
      end,
      onMenu = function(id)
        self:changeMenu(byId[id])
      end,
    })
  end
  return children
end

-- the commits of a list of Remote, each with its files under it; count is how many commits there are, of which the list holds the first
local function commitRows(list, count, out)
  local room = FILES_LIMIT
  for _, commitInfo in ipairs(list) do
    out[#out + 1] = ui.text({ { text = commitInfo.subject, bold = true }, { text = "   " .. commitInfo.author .. ", " .. commitInfo.date, color = "textDim" } })
    local shown = math.min(#commitInfo.files, room)
    room -= shown
    for i = 1, shown do
      out[#out + 1] = ui.row({ padding = 0 }, { ui.space({ width = 16, grow = 0 }), fileRow(commitInfo.files[i]) })
    end
    if shown < #commitInfo.files then
      out[#out + 1] = ui.row({ padding = 0 }, { ui.space({ width = 16, grow = 0 }),
        ui.text(shown > 0 and ("and %d more files"):format(#commitInfo.files - shown) or ("%d files"):format(#commitInfo.files), { style = STYLES.note }) })
    end
  end
  if count > #list then
    out[#out + 1] = ui.text(("and %d more commits"):format(count - #list), { style = STYLES.note })
  end
  return out
end

function Git:remoteTab()
  local remotes = repo.remotes or {}
  local children = {
    ui.row({ gap = 8, align = "center" }, {
      ui.button("Fetch", { id = "fetch", disabled = #remotes == 0, tooltip = "Fetch changes from remote without modifying files", onClick = fetch }),
      ui.text(fetchedAt and ("Fetched at " .. fetchedAt) or "Not fetched yet", { style = STYLES.note }),
    }),
  }
  if #remotes == 0 then
    children[#children + 1] = ui.notice("info", "No remote configured. Add a remote URL to push and pull commits.")
    children[#children + 1] = ui.row({ gap = 6, align = "center" }, {
      ui.field(self.url or "", { id = "url", grow = 1, placeholder = "Remote URL", onChange = function(text)
        self.url = text
      end }),
      ui.button("Add remote", { id = "setUrl", tooltip = "Add URL as remote origin", disabled = (self.url or ""):match("^%s*$") ~= nil, onClick = function()
        if setRemote(self.url or "") then
          self.url = ""
        end
      end }),
    })
  elseif not repo.branch then
    children[#children + 1] = ui.notice("info", "You are at a commit, not on a branch. New branch, in Branches, makes one to push from.")
  elseif repo.pushTo and not repo.upstream then
    children[#children + 1] = ui.notice("info", ("%s follows no remote branch yet. Push sends it to %s, which it then follows."):format(repo.branch, repo.pushTo))
  end
  local behind, ahead = repo.behind or {}, repo.ahead or {}
  children[#children + 1] = ui.scroll({ id = "remote", grow = 1 }, {
    ui.section(("To pull: %d"):format(repo.behindCount), { id = "behind", fold = false }, commitRows(behind, repo.behindCount, {
      ui.button("Pull", { id = "pull", slot = "heading", disabled = not repo.upstream, tooltip = "Fetch, then merge the remote branch's commits into this one", onClick = pull }),
      #behind == 0 and ui.text(repo.upstream and "Nothing to pull, as of the last fetch." or "Nothing to pull.", { style = STYLES.note }) or nil,
    })),
    ui.section(("To push: %d"):format(repo.aheadCount), { id = "ahead", fold = false }, commitRows(ahead, repo.aheadCount, {
      ui.button("Push", { id = "push", slot = "heading", disabled = not repo.pushTo, tooltip = repo.pushTo and "Push local commits to " .. repo.pushTo or nil,
        onClick = push }),
      #ahead == 0 and (repo.upstream or not repo.pushTo) and ui.text("Nothing to push.", { style = STYLES.note }) or nil,
    })),
  })
  return children
end

function Git:historyTab()
  local history = repo.history or {}
  if #history == 0 then
    return { ui.text("No commits yet.", { style = STYLES.note }) }
  end
  local rows, selected = {}, nil
  for i, commitInfo in ipairs(history) do
    selected = commitInfo.hash == self.chosen and i or selected
  end
  local first, last = ui.range(self.panel, "history", #history)
  for i = first, last do
    local commitInfo = history[i]
    rows[#rows + 1] = ui.column({ id = "commit:" .. commitInfo.hash, gap = 0, padding = 2 }, {
      ui.text(commitInfo.subject),
      ui.text(commitInfo.author .. ", " .. commitInfo.date, { style = STYLES.note }),
    })
  end
  local children = {
    ui.list({ id = "history", grow = 2, count = #history, first = first, selected = selected, tooltip = "Select a commit to inspect its files",
      onSelect = function(item)
        self.chosen = history[item].hash
        readCommitFiles(self.chosen)
      end }, rows),
  }
  -- the chosen commit's files stand below the list, in a list of their own, so they show wherever the commit is
  local chosenFiles = selected and commitFiles[self.chosen]
  if chosenFiles then
    local fileRows = {}
    first, last = ui.range(self.panel, "commitFiles", #chosenFiles)
    for i = first, last do
      fileRows[#fileRows + 1] = fileRow(chosenFiles[i])
    end
    children[#children + 1] = ui.separator()
    children[#children + 1] = #chosenFiles > 0 and ui.list({ id = "commitFiles", grow = 1, count = #chosenFiles, first = first }, fileRows)
      or ui.column({ grow = 1 }, { ui.text("No files.", { style = STYLES.note }) })
  end
  return children
end

function Git:branchesTab()
  local rows, branches = {}, repo.branches or {}
  local first, last = ui.range(self.panel, "branches", #branches)
  for i = first, last do
    local name = branches[i]
    local current = name == repo.branch
    rows[#rows + 1] = ui.row({ id = "branch:" .. name, gap = 8, align = "center", padding = 2 }, {
      ui.text(current and { { text = "● ", color = "accent" }, { text = name, bold = true }, { text = "   current", color = "textDim" } } or { "   ", name }, { grow = 1 }),
      ui.button("Switch", { id = "switch:" .. name, disabled = current, onClick = function()
        switch(name)
      end }),
    })
  end
  return {
    ui.row({ gap = 6, align = "center" }, {
      ui.field(self.branchName or "", { id = "branchName", grow = 1, placeholder = "New branch name", onChange = function(text)
        self.branchName = text
      end }),
      ui.button("New branch", { id = "newBranch", tooltip = "Create a new branch from here and switch to it",
        disabled = (self.branchName or ""):match("^%s*$") ~= nil, onClick = function()
        if newBranch(self.branchName or "") then
          self.branchName = ""
        end
      end }),
    }),
    #rows > 0 and ui.list({ id = "branches", grow = 1, count = #branches, first = first, tooltip = "Double-click to switch branch", onOpen = function(item)
      switch(branches[item])
    end }, rows) or ui.text("No branches yet until the first commit.", { style = STYLES.note }),
  }
end

-- the value of a key of the repository's own config, and how many it has; git gives keys' sections and names in small letters
local function configOf(key)
  local lower, value, count = key:lower(), nil, 0
  for _, entry in ipairs(repo.settings?.config or {}) do
    if entry.key:lower() == lower then
      value, count = entry.value, count + 1
    end
  end
  return value, count
end

-- a field of Settings, whose text is kept by its id while it is typed, and is given to set when the user leaves it or presses Return
local function settingField(id, value, placeholder, set)
  return ui.field(value or "", { id = id, placeholder = placeholder, onSubmit = function(text)
    if text ~= (value or "") then
      set(text)
    end
  end })
end

-- the remotes, each with its URL to edit and Remove, and a row that adds one
function Git:remotesSection()
  local rows = {}
  for _, name in ipairs(repo.remotes or {}) do
    rows[#rows + 1] = ui.property(name, { id = "remote:" .. name, tooltip = "The remote's URL. Press Enter to save it." }, {
      settingField("remoteUrl:" .. name, configOf("remote." .. name .. ".url"), "URL", function(text)
        setRemoteUrl(name, text)
      end),
      ui.button("Remove", { id = "removeRemote:" .. name, slot = "end", tooltip = "Forget this remote", onClick = function()
        removeRemote(name)
      end }),
    })
  end
  if #rows == 0 then
    rows[1] = ui.text("No remotes yet.", { style = STYLES.note })
  end
  local name, url = self.remoteName or "", self.remoteUrl or ""
  rows[#rows + 1] = ui.row({ gap = 6, align = "center" }, {
    ui.field(name, { id = "remoteName", width = 90, placeholder = "Name", onChange = function(text)
      self.remoteName = text
    end }),
    ui.field(url, { id = "remoteUrl", grow = 1, placeholder = "URL", onChange = function(text)
      self.remoteUrl = text
    end }),
    ui.button("Add remote", { id = "addRemote", disabled = name:match("^%s*$") ~= nil or url:match("^%s*$") ~= nil,
      onClick = function()
        if addRemote(name, url) then
          self.remoteName, self.remoteUrl = "", ""
        end
      end }),
  })
  return ui.section("Remotes", { id = "remotes" }, rows)
end

-- the name and email of this repository's commits; empty fields take the global ones, which their placeholders show
function Git:identitySection()
  local global = repo.settings.global
  local rows = {
    ui.text("Commits made here use these in place of your global name and email.", { style = STYLES.note, wrap = true }),
  }
  for _, item in ipairs({ { key = "user.name", label = "Name" }, { key = "user.email", label = "Email" } }) do
    rows[#rows + 1] = ui.property(item.label, { tooltip = "Leave it empty to use your global " .. item.label:lower() }, {
      settingField(item.key, configOf(item.key), global[item.key] and (global[item.key] .. " (global)") or "Not set", function(text)
        setConfig(item.key, text)
      end),
    })
  end
  return ui.section("Identity", { id = "identity" }, rows)
end

-- the branch's upstream, which it pulls from and pushes to, and each remote's default branch
function Git:branchSection()
  local choices, selected = { "None" }, 1
  for _, name in ipairs(repo.remoteBranches or {}) do
    choices[#choices + 1] = name
    selected = name == repo.upstream and #choices or selected
  end
  local rows = {
    ui.property("Upstream", { tooltip = "The remote branch that this branch pulls from and pushes to" }, {
      ui.dropdown(selected, choices, { id = "upstream", disabled = repo.branch == nil, folders = "/", onChange = function(index)
        if index ~= selected then
          setUpstream(index > 1 and choices[index] or nil)
        end
      end }),
    }),
    ui.property("Remote's default", { tooltip = "The branch that a clone of the remote starts on, as of the last fetch" }, {
      ui.text(#(repo.remoteHeads or {}) > 0 and table.concat(repo.remoteHeads, ", ") or "Unknown", { style = STYLES.note }),
    }),
  }
  return ui.section(repo.branch and ("Branch " .. repo.branch) or "Branch", { id = "branch" }, rows)
end

-- the submodules: each with its path, URL, commit and state, Update and Remove; Update all, and a row that adds one
function Git:submodulesSection()
  local submodules = repo.settings.submodules
  local rows = {
    ui.button("Update all", { id = "updateSubmodules", slot = "heading", disabled = #submodules == 0,
      tooltip = "Download and check out the commit that the repository names for each submodule", onClick = function()
        updateSubmodules()
      end }),
  }
  for _, sub in ipairs(submodules) do
    rows[#rows + 1] = ui.column({ id = "submodule:" .. sub.path, gap = 0, padding = 2 }, {
      ui.row({ gap = 6, align = "center", wrap = true }, {
        ui.text({ { text = sub.path, bold = true }, { text = "  " .. (sub.commit or ""), mono = true, color = "textDim" },
          { text = "  " .. sub.state.text, color = sub.state.color } }, { grow = 1 }),
        ui.button("Update", { id = "updateSubmodule:" .. sub.path, tooltip = "Download and check out the commit that the repository names", onClick = function()
          updateSubmodules(sub)
        end }),
        ui.button("Remove", { id = "removeSubmodule:" .. sub.path, tooltip = "Remove this submodule from the repository", onClick = function()
          removeSubmodule(sub)
        end }),
      }),
      ui.text(sub.url or "", { style = STYLES.note }),
    })
  end
  if #rows == 1 then
    rows[2] = ui.text("No submodules.", { style = STYLES.note })
  end
  local url, path = self.submoduleUrl or "", self.submodulePath or ""
  rows[#rows + 1] = ui.row({ gap = 6, align = "center" }, {
    ui.field(url, { id = "submoduleUrl", grow = 2, placeholder = "URL", onChange = function(text)
      self.submoduleUrl = text
    end }),
    ui.field(path, { id = "submodulePath", grow = 1, placeholder = "Folder", tooltip = "Where it goes in the folder; its URL's name if empty", onChange = function(text)
      self.submodulePath = text
    end }),
    ui.button("Add submodule", { id = "addSubmodule", tooltip = "Add the repository at this URL as a submodule", disabled = url:match("^%s*$") ~= nil, onClick = function()
      if addSubmodule(url, path) then
        self.submoduleUrl, self.submodulePath = "", ""
      end
    end }),
  })
  return ui.section(("Submodules: %d"):format(#submodules), { id = "submodules" }, rows)
end

-- common options of git's, each Git's default until it is set here
function Git:optionsSection()
  local rows = {}
  for _, option in ipairs(OPTIONS) do
    local value = configOf(option.key)
    local choices, selected = { "Git's default" }, 1
    for _, each in ipairs(option.values) do
      choices[#choices + 1] = each
      selected = value and value:lower() == each and #choices or selected
    end
    rows[#rows + 1] = ui.property(option.label, { tooltip = option.tooltip .. " (" .. option.key .. ")" }, {
      ui.dropdown(selected, choices, { id = "option:" .. option.key, onChange = function(index)
        if index ~= selected then
          setConfig(option.key, index > 1 and choices[index] or nil)
        end
      end }),
    })
  end
  return ui.section("Options", { id = "options" }, rows)
end

-- every key of the repository's own config, each with its value to edit and Remove, and a row that adds one; a key with several values,
-- such as a remote's fetch, shows them, and is changed in a terminal
function Git:configSection()
  local rows, seen, config = {}, {}, repo.settings.config
  for _, entry in ipairs(config) do
    if not seen[entry.key] then
      seen[entry.key] = true
      local value, count = configOf(entry.key)
      local several = count > 1
      if several then
        local values = {}
        for _, other in ipairs(config) do
          values[#values + 1] = other.key == entry.key and other.value or nil
        end
        value = table.concat(values, ", ")
      end
      rows[#rows + 1] = ui.property(entry.key, { id = "config:" .. entry.key, tooltip = several and "This setting has several values; change them in a terminal" or entry.key }, {
        several and ui.text(value, { style = STYLES.note, grow = 1 }) or settingField("configValue:" .. entry.key, value, "Value", function(text)
          -- an emptied field takes the key away, as Remove does
          if text == "" then
            removeConfig(entry.key)
          else
            setConfig(entry.key, text)
          end
        end),
        ui.button("Remove", { id = "removeConfig:" .. entry.key, slot = "end", tooltip = "Remove this setting from the repository", onClick = function()
          removeConfig(entry.key)
        end }),
      })
    end
  end
  local key, value = self.configKey or "", self.configValue or ""
  rows[#rows + 1] = ui.row({ gap = 6, align = "center" }, {
    ui.field(key, { id = "configKey", grow = 1, placeholder = "section.name", onChange = function(text)
      self.configKey = text
    end }),
    ui.field(value, { id = "configValue", grow = 1, placeholder = "Value", onChange = function(text)
      self.configValue = text
    end }),
    ui.button("Add", { id = "addConfig", tooltip = "Set this key in the repository's settings", disabled = key:match("^%s*$") ~= nil or value == "", onClick = function()
      if setConfig(key, value) then
        self.configKey, self.configValue = "", ""
      end
    end }),
  })
  return ui.section("All settings", { id = "config" }, rows)
end

-- the repository's settings, in place of the tabs
function Git:settingsView()
  return {
    self:remotesSection(),
    self:identitySection(),
    self:branchSection(),
    self:submodulesSection(),
    self:optionsSection(),
    self:configSection(),
  }
end

-- what choosing a side of a conflict does, for its tooltip
local function sideText(conflict, mine)
  if conflict.clashes then
    return mine and "Keep yours of each value below, with the rest of both sides" or "Take theirs of each value below, with the rest of both sides"
  end
  local _, letter = sideOf(conflict, mine)
  if letter == "D" then
    return mine and "Your side deleted the file: delete it" or "The other side deleted the file: delete it"
  elseif repo.switching then
    return mine and "Keep your uncommitted version, and drop the branch's" or "Take the branch's version, and drop your uncommitted one"
  end
  return mine and "Keep your branch's version, and drop the pulled one" or "Take the pulled version, and drop your branch's"
end

-- a clash's value as a button shows it: on one line, and no longer than fits beside the other side's
local function shortValue(text)
  local short, count = {}, 0
  for char in text:gsub("%s+", " "):gmatch("[%z\1-\127\194-\244][\128-\191]*") do
    count += 1
    if count > VALUE_LENGTH then
      return table.concat(short) .. "…"
    end
    short[count] = char
  end
  return table.concat(short)
end

-- a clash of a file that the tool merges: what both sides changed, and both values to choose from
function Git:clash(conflict, clash)
  local id = ("clash:%s:%s"):format(conflict.path, clash.key)
  local side = merges[conflict.path]?.picks[clash.key]
  local function value(text, whose)
    return { shortValue(text), { text = "  " .. whose, color = "textDim" } }
  end
  return ui.row({ id = id .. ":row", gap = 6, align = "center", wrap = true }, {
    ui.text("      " .. clash.label, { grow = 1 }),
    ui.selector(side == "mine" and 1 or side == "theirs" and 2 or 0, { value(clash.mine, "yours"), value(clash.theirs, "theirs") }, {
      id = id, tooltips = { "Keep yours: " .. clash.mine, "Take theirs: " .. clash.theirs }, onChange = function(choice)
        pick(conflict.path, clash.key, choice == 1 and "mine" or "theirs")
      end,
    }),
  })
end

-- a conflict's file, with a button for each way to resolve it; those of one that the tool merges take a side of every clash
function Git:conflict(conflict)
  local path, merging = conflict.path, conflict.clashes ~= nil
  -- the buttons wrap below the path in a narrow panel, as a bar's do
  return ui.row({ id = "conflict:" .. path, gap = 6, align = "center", wrap = true }, {
    ui.text({ letterText("U"), "  ", path }, { grow = 1 }),
    ui.button("Keep mine", { id = "mine:" .. path, tooltip = sideText(conflict, true), onClick = function()
      resolve(conflict, true)
    end }),
    ui.button("Take theirs", { id = "theirs:" .. path, tooltip = sideText(conflict, false), onClick = function()
      resolve(conflict, false)
    end }),
    ui.button("Open", { id = "open:" .. path, onClick = function()
      open(path)
    end }),
    not merging and ui.button("Mark resolved", { id = "resolved:" .. path, tooltip = "Keep the file as it is now, with your edits", onClick = function()
      resolve(conflict, nil)
    end }),
  })
end

-- the conflicts that a pull or a switch stopped on, above the tabs, each with the clashes that the tool's merger left; many of them scroll, so
-- what is below them stays near
function Git:conflicts()
  local all, whole, parts = {}, false, false
  for _, conflict in ipairs(repo.conflicts) do
    all[#all + 1] = { conflict = conflict }
    whole, parts = whole or not conflict.clashes, parts or conflict.clashes ~= nil
    for _, clash in ipairs(conflict.clashes or {}) do
      all[#all + 1] = { conflict = conflict, clash = clash }
    end
  end
  local rows = {}
  local first, last = ui.range(self.panel, "conflictRows", #all)
  for i = first, last do
    rows[#rows + 1] = all[i].clash and self:clash(all[i].conflict, all[i].clash) or self:conflict(all[i].conflict)
  end
  return ui.section(("Conflicts: %d"):format(#repo.conflicts), { id = "conflicts", fold = false, icon = "warning" }, {
    ui.button("Abort", { id = "abort", slot = "heading", disabled = not (repo.merging or repo.switching),
      tooltip = "Go back to how everything was before the pull or the switch", onClick = abort }),
    parts and ui.text("Both sides changed these values, and everything else is merged. Click the one to keep of each.", { style = STYLES.note, wrap = true }),
    whole and ui.text(parts and "For the other files, choose Keep mine or Take theirs, or edit the file and click Mark resolved."
      or "Choose Keep mine or Take theirs, or edit the file and click Mark resolved.", { style = STYLES.note, wrap = true }),
    ui.list({ id = "conflictRows", maxHeight = CONFLICTS_HEIGHT, gap = 6, count = #all, first = first }, rows),
  })
end

-- what shows without a repository: git's absence, or Make a repository
function Git:missing()
  if repo.git == false then
    local where = isWindows and "Install Git for Windows, from gitforwindows.org, then look again."
      or "Install git with the system's package manager, or from git-scm.com, then look again."
    return {
      ui.notice("error", "Git executable not found. " .. where),
      ui.button("Look again", { id = "retry", onClick = refresh }),
    }
  end
  if repo.found == nil then
    return { ui.text("Reading the repository…", { style = STYLES.note }) }
  end
  if repo.refused then
    return {
      ui.notice("error", "Git does not read this folder's repository. " .. repo.refused),
      ui.button("Look again", { id = "retry", onClick = refresh }),
    }
  end
  return {
    ui.notice("info", "This folder is not a Git repository."),
    ui.property("Remote's URL", { tooltip = "Optional remote repository URL for push and pull" }, {
      ui.field(self.url or "", { id = "url", placeholder = "Optional", onChange = function(text)
        self.url = text
      end }),
    }),
    ui.button("Make a repository", { id = "make", onClick = function()
      makeRepository(self.url or "")
      self.url = ""
    end }),
  }
end

-- shows the repository's settings in place of the tabs, or the tabs again; what they show is read while a panel shows them
function Git:showSettings(on)
  self.settings, settingsShown[self] = on, on or nil
  if on then
    refresh()
  end
end

function Git:view()
  local children = {}
  if folder == "" then
    children[1] = ui.text("No folder open.", { style = STYLES.note })
  elseif not repo.found then
    children = self:missing()
  else
    local where = repo.branch and { { text = repo.branch, bold = true } } or { { text = "No branch: at " .. (repo.detached or ""), bold = true } }
    local top = {}
    if self.settings then
      top[1] = ui.button("‹ Back", { id = "back", tooltip = "Back to the changes, history and branches", onClick = function()
        self:showSettings(false)
      end })
      where = { { text = "Settings", bold = true } }
    end
    top[#top + 1] = ui.text(where, { grow = 1 })
    if busy then
      top[#top + 1] = ui.text(busy .. "…", { color = "accent" })
      top[#top + 1] = ui.button("Cancel", { id = "cancel", onClick = cancel })
    end
    if not self.settings then
      top[#top + 1] = ui.button("Settings", { id = "settings", tooltip = "The repository's remotes, identity, submodules and options", onClick = function()
        self:showSettings(true)
      end })
    end
    top[#top + 1] = ui.button("Refresh", { id = "refresh", onClick = refresh })
    children[1] = ui.row({ gap = 8, align = "center" }, top)
    if self.settings then
      children[#children + 1] = repo.settings and ui.scroll({ id = "settingsBody", grow = 1 }, { ui.column({ gap = 6, grow = 1 }, self:settingsView()) })
        or ui.text("Reading the settings…", { style = STYLES.note })
      return ui.column({ style = STYLES.view, gap = 6 }, children)
    end
    local counts = {
      #repo.changes > 0 and tostring(#repo.changes) or nil,
      (repo.behindCount + repo.aheadCount > 0) and ("↓%d ↑%d"):format(repo.behindCount, repo.aheadCount) or nil,
    }
    local labels = {}
    for i, name in ipairs(TABS) do
      labels[i] = counts[i] and { name .. " ", { text = counts[i], bold = true, color = "accent" } } or name
    end
    -- a tab's buttons and fields stay in place, and its tree, lists or sections scroll in the room below them; in a panel too short for the
    -- tab's least height, everything below the branch scrolls
    children[#children + 1] = ui.scroll({ id = "body", grow = 1, gap = 6 }, {
      #repo.conflicts > 0 and self:conflicts() or false,
      ui.tabs(self.tab, labels, { id = "tabs", onChange = function(tab)
        self.tab = tab
      end }),
      ui.column({ height = TAB_HEIGHT + (repo.merging and NOTICE_HEIGHT or 0), grow = 1, gap = 6 },
        ({ self.changesTab, self.remoteTab, self.historyTab, self.branchesTab })[self.tab](self)),
    })
  end
  return ui.column({ style = STYLES.view, gap = 6 }, children)
end

function Git.create(panel, saved, version)
  local state = setmetatable({ panel = panel, tab = 1, closed = {}, settings = false }, Git)
  if version == STATE_VERSION and type(saved) == "table" then
    state.tab = TABS[saved.tab] and saved.tab or 1
    for _, id in ipairs(type(saved.closed) == "table" and saved.closed or {}) do
      state.closed[tostring(id)] = true
    end
    if saved.settings == true then
      state:showSettings(true)
    end
  end
  return state
end

function Git:destroy()
  settingsShown[self] = nil
end

-- what the panel reads back when it opens again: its tab, whether it shows Settings, and the folders closed in the Changes tree
function Git:saveState()
  local closed = {}
  for id in pairs(self.closed) do
    closed[#closed + 1] = id
  end
  table.sort(closed)
  return { tab = self.tab, settings = self.settings, closed = closed }
end

-- what a test reads of the panel, which the session does not keep (OpenECS DESIGN, test.panel)
function Git:testState()
  local changes, conflicts, clashes, branches, rects = {}, {}, {}, {}, {}
  for _, change in ipairs(repo.changes or {}) do
    changes[#changes + 1] = { path = change.path, letter = change.letter, ticked = isTicked(change) }
  end
  for _, conflict in ipairs(repo.conflicts or {}) do
    conflicts[#conflicts + 1] = conflict.path
    for _, clash in ipairs(conflict.clashes or {}) do
      clashes[#clashes + 1] = { path = conflict.path, label = clash.label, mine = clash.mine, theirs = clash.theirs, pick = merges[conflict.path]?.picks[clash.key] }
    end
  end
  local settings = repo.settings or { config = {}, global = {}, submodules = {} }
  local ids = {}
  for _, id in ipairs(RECTS) do
    ids[#ids + 1] = id
  end
  -- each node of the Changes tree that shows, in order, as its depth's indent, its letter or a folder's slash, and its name
  local tree = {}
  local nodes = changeTree(repo.changes or {})
  local function walk(list, depth)
    for _, node in ipairs(list) do
      tree[#tree + 1] = ("%s%s %s"):format(("  "):rep(depth), node.change and node.change.letter or "/", node.name)
      ids[#ids + 1] = "changes:" .. node.id
      ids[#ids + 1] = "changes:" .. node.id .. ":tick"
      ids[#ids + 1] = "changes:" .. node.id .. ":discard"
      if node.children then
        ids[#ids + 1] = "changes:" .. node.id .. ":arrow"
      end
      if node.children and not self.closed[node.id] then
        walk(node.children, depth + 1)
      end
    end
  end
  walk(nodes, 0)
  for _, name in ipairs(repo.remotes or {}) do
    ids[#ids + 1] = "remoteUrl:" .. name
    ids[#ids + 1] = "removeRemote:" .. name
  end
  for _, sub in ipairs(settings.submodules) do
    ids[#ids + 1] = "updateSubmodule:" .. sub.path
    ids[#ids + 1] = "removeSubmodule:" .. sub.path
  end
  for _, option in ipairs(OPTIONS) do
    ids[#ids + 1] = "option:" .. option.key
  end
  local seen = {}
  for _, entry in ipairs(settings.config) do
    if not seen[entry.key] then
      seen[entry.key] = true
      ids[#ids + 1] = "configValue:" .. entry.key
      ids[#ids + 1] = "removeConfig:" .. entry.key
    end
  end
  for _, path in ipairs(conflicts) do
    for _, button in ipairs({ "mine:", "theirs:", "open:", "resolved:" }) do
      ids[#ids + 1] = button .. path
    end
  end
  for _, conflict in ipairs(repo.conflicts or {}) do
    for _, clash in ipairs(conflict.clashes or {}) do
      ids[#ids + 1] = ("clash:%s:%s"):format(conflict.path, clash.key)
    end
  end
  for _, name in ipairs(repo.branches or {}) do
    ids[#ids + 1] = "switch:" .. name
    branches[#branches + 1] = name
  end
  for _, id in ipairs(ids) do
    rects[id] = ui.rect(self.panel, id)
  end
  local history = {}
  for i, commitInfo in ipairs(repo.history or {}) do
    history[i] = commitInfo.subject
  end
  local config, remotes, submodules = {}, {}, {}
  for _, entry in ipairs(settings.config) do
    config[entry.key] = entry.value
  end
  for _, name in ipairs(repo.remotes or {}) do
    remotes[name] = configOf("remote." .. name .. ".url")
  end
  for _, sub in ipairs(settings.submodules) do
    submodules[#submodules + 1] = { name = sub.name, path = sub.path, url = sub.url, commit = sub.commit, state = sub.state.text }
  end
  return {
    tab = self.tab, found = repo.found, git = repo.git, branch = repo.branch, changes = changes, conflicts = conflicts, clashes = clashes, branches = branches,
    history = history, behind = repo.behindCount or 0, ahead = repo.aheadCount or 0, merging = repo.merging == true, switching = repo.switching,
    upstream = repo.upstream, pushTo = repo.pushTo, notice = notice and notice.text, busy = busy, idle = running == nil and #tasks == 0, rects = rects,
    files = self.chosen and commitFiles[self.chosen] or nil, tree = tree, settings = self.settings, config = config, remotes = remotes,
    submodules = submodules, remoteBranches = repo.remoteBranches, remoteHeads = repo.remoteHeads, global = settings.global,
  }
end

ecs.panel.registerType(ui.panelType({
  name = "view",
  title = "Git",
  category = "Project",
  stateVersion = STATE_VERSION,
  redrawOn = { "git.changed" },
  create = Git.create,
  destroy = Git.destroy,
  view = Git.view,
  saveState = Git.saveState,
  testState = Git.testState,
}))

-- the tool's merger, or none; what the last one gave of the conflicts goes with it
local function setMerger(merge)
  merger = merge
  merges = {}
  refresh()
end

-- what the tool gave goes with the plugin that gave it, so the panel does what it does without it
ecs.event.subscribe("ecs.pluginsChanged", function()
  for name, handler in pairs(handlers) do
    handlers[name] = not ecs.service.isGone(handler) and handler or nil
  end
  if merger and ecs.service.isGone(merger) then
    setMerger(nil)
  end
end)

ecs.service.register({
  setFolder = {
    sig = "void(string folder)",
    doc = "Show a folder's repository in the Git panels, and mark its changes in the files panel\n@param folder The folder's path, ending with a slash; an empty text shows none",
    fn = setFolder,
  },
  folder = { sig = "string()", doc = "The shown folder\n@return The folder's path, ending with a slash, or an empty text", fn = function()
    return folder
  end },
  setHandlers = {
    sig = "void(keep fn<void(out value<string[]> files)> unsaved, keep fn<bool(out string error)> save, keep fn<void(string path)> open)",
    doc = "Say which of the tool's files are not saved, how to save them, and how to open a file, for the panel's commits, switches and double clicks\n"
      .. "@param unsaved Gives the paths in the folder of the tool's files that have changes not saved; nil for none\n"
      .. "@param save Saves them, and gives false and why when it cannot; nil if the tool saves nothing\n"
      .. "@param open Opens a file of no kind that a plugin opens, by its path in the folder; nil to open it with the system's program",
    fn = function(unsaved, save, openFile)
      handlers = { unsaved = unsaved, save = save, open = openFile }
    end,
  },
  setMerger = {
    sig = "void(keep fn<string(string path, string base, string mine, string theirs, value<git.Picks> picks, out value<git.Clash[]> clashes)> merge)",
    doc = "Say how to merge the files that the tool knows, for the conflicts of a pull or a switch, also one that a terminal left\n"
      .. "@param merge Gets a file's path in the folder, its text before both sides changed it, nil when each made the file, the user's text, the other side's, and the side chosen of each clash; gives the merged text with every clash, chosen or not, or nil when it does not merge the file. Nil for none",
    fn = setMerger,
  },
  refresh = { sig = "void()", doc = "Read the folder's repository again, as the panel does after a change of its files", fn = refresh },
})
