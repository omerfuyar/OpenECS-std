-- The git panel: a folder's version control as Unity Version Control shows it, in tabs: the changes to commit, what a pull would bring
-- and a push would send, the history and the branches; and the conflicts that a pull or a switch stops on. It runs the git program with
-- process, so git's own settings, logins and keys work as in a terminal, and nothing it runs blocks the tool. It knows nothing of the
-- tool that uses it: the tool names the folder and gives handlers that say which of its files are unsaved and save them. It marks the
-- files panel's tiles with each file's change (DESIGN 35).

local ecs = require("ecs")
local ui = require("ui")
local fs = require("fs")
local process = require("process")
local files = require("files")

local STYLES = ui.styles()
local STATE_VERSION = 1
local HISTORY_LIMIT = 200 -- the most commits that History lists
local TABS = { "Changes", "Incoming", "History", "Branches" }
local isWindows = package.config:sub(1, 1) == "\\"

-- git never asks for a password where no one sees it: its credential helper answers, or the command fails and says why; a refresh
-- takes no optional lock, so reading the repository writes nothing into it
local ENVIRONMENT = { "GIT_TERMINAL_PROMPT=0", "GIT_OPTIONAL_LOCKS=0" }
-- the message of the stash that a switch keeps the uncommitted changes in, after which comes the branch it left
local STASH = "git panel: switching from "
-- each commit of a log: a record separator, then its hash, subject, author and date between unit separators
local FORMAT = "--format=%x1e%H%x1f%s%x1f%an%x1f%ad"
local DATE = "--date=format:%Y-%m-%d %H:%M"

-- the colour of each change's letter, in the panel and on the files panel's tiles: changed, added, deleted, new, and a conflict
local COLORS = { M = "warning", A = "accent", D = "error", ["?"] = "textDim", U = "error" }

ecs.event.declare("changed", "The folder's repository was read again, or a command of the git panel started or ended")

local folder = "" -- the folder, ending with a slash, or empty for none
local handlers = {} -- the tool's unsaved, save and open
local repo = {} -- what the last read of the repository found (read)
local unticked = {} -- the changed files that the next commit leaves out, by path
local message = "" -- the commit's message, as typed
local notice = nil -- the outcome of the last action, { kind, text }, which the console shows, kept for a test
local busy = nil -- what the long command that runs does, such as "Fetching", for the panel
local fetchedAt = nil -- when the last fetch of the folder's repository ended, as hours and minutes
local commitFiles = {} -- the files of each commit that History showed, by hash
local watching = nil -- the watch of the folder
local soon = nil -- the timer that reads the repository after its files changed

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
-- change the repository at once. A timer reads what the running git wrote, and the task goes on when it exits.

local tasks = {} -- the tasks that wait, oldest first
local running = nil ---@type thread? the coroutine of the task that runs
local taskFolder = "" -- the folder that the running task works in, the folder when it started
local call = nil -- the git that the task waits for: its program, and what it wrote to its output and errors
local timer = nil

local step

local function poll()
  if not call then
    return
  end
  local program = call.program
  call.out[#call.out + 1] = program:read()
  call.err[#call.err + 1] = program:readErrors()
  local exited, code = program:exited()
  if not exited then
    return
  end
  -- what it wrote before it exited can still be read
  repeat
    local out, err = program:read(), program:readErrors()
    call.out[#call.out + 1], call.err[#call.err + 1] = out, err
  until out == "" and err == ""
  call.code = code
  call.done = true
  step()
end

-- resumes the task that runs, or starts the next one, until one waits for git or none is left
step = function()
  while true do
    if not running then
      local fn = table.remove(tasks, 1)
      if not fn then
        if timer then
          timer:stop()
          timer = nil
        end
        return
      end
      running, taskFolder = coroutine.create(fn), folder
    end
    local ok, problem = coroutine.resume(running)
    if not ok then
      ecs.log.error("A task of the git panel failed: " .. tostring(problem))
      call, busy = nil, nil
    end
    if coroutine.status(running) == "dead" then
      running = nil
    elseif call then
      timer = timer or ecs.timer.start(0.02, true, poll)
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

-- Runs git in the task's folder and waits for it, without blocking the tool. Gives whether it succeeded, its output and its errors; an input
-- goes to its input, which is closed after it.
local function git(args, input)
  local command = { "git", "-c", "core.quotePath=false" }
  for _, arg in ipairs(args) do
    command[#command + 1] = arg
  end
  local program, why = process.start(command, taskFolder, ENVIRONMENT)
  if not program then
    return false, "", tostring(why)
  end
  if input and input ~= "" then
    program:write(input)
  end
  program:closeInput()
  call = { program = program, out = {}, err = {} }
  coroutine.yield()
  local done = call
  call = nil
  return done.code == 0, table.concat(done.out), table.concat(done.err)
end

-- a long command, such as a fetch, which the panel shows while it runs, with Cancel
local function long(label, args)
  busy = label
  changed()
  local ok, out, err = git(args)
  busy = nil
  return ok, out, err
end

-- what a failed git said, for the panel: its errors, or its output
local function why(out, err)
  local text = (err ~= "" and err or out):gsub("^%s+", ""):gsub("%s+$", "")
  return text ~= "" and text or "git failed, and said nothing."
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

-- Reads the repository of the task's folder: whether git is there, whether the folder is in a repository, its changes and conflicts, its
-- branch and remotes, what is ahead and behind the branch's remote branch, the history and the branches. A task.
local function read()
  local at = taskFolder
  local found = {}
  if at == "" then
    repo = {}
    mark()
    return changed()
  end
  local ok, out = git({ "--version" })
  if not (ok and out:match("^git version")) then
    found.git = false
  else
    found.git = true
    local inside, prefix = git({ "rev-parse", "--show-prefix" })
    found.found = inside
    if inside then
      prefix = prefix:gsub("[\r\n]+$", "")
      found.changes, found.conflicts = {}, {}
      local _, status = git({ "status", "--porcelain=v1", "-z", "--untracked-files=all", "--no-renames", "--", "." })
      for entry in status:gmatch("([^%z]+)%z") do
        local x, y, path = entry:sub(1, 1), entry:sub(2, 2), inFolder(entry:sub(4), prefix)
        if x == "U" or y == "U" or (x == "A" and y == "A") or (x == "D" and y == "D") then
          found.conflicts[#found.conflicts + 1] = { path = path, x = x, y = y }
        else
          found.changes[#found.changes + 1] = { path = path, letter = letterOf(x, y), x = x, y = y }
        end
      end
      table.sort(found.changes, function(a, b)
        return a.path < b.path
      end)
      local named, branch = git({ "symbolic-ref", "-q", "--short", "HEAD" })
      if named then
        found.branch = branch:gsub("[\r\n]+$", "")
      else
        local _, hash = git({ "rev-parse", "--short", "HEAD" })
        found.detached = hash:gsub("[\r\n]+$", "")
      end
      local _, remotes = git({ "remote" })
      found.remotes = lines(remotes)
      local tracked, upstream = git({ "rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{u}" })
      found.upstream = tracked and upstream:gsub("[\r\n]+$", "") or nil
      found.behind, found.ahead = {}, {}
      if found.upstream then
        local _, behind = git({ "log", FORMAT, DATE, "--name-status", "--no-renames", "HEAD..@{u}" })
        local _, ahead = git({ "log", FORMAT, DATE, "--name-status", "--no-renames", "@{u}..HEAD" })
        found.behind, found.ahead = commitsOf(behind), commitsOf(ahead)
      end
      local _, history = git({ "log", "-n", tostring(HISTORY_LIMIT), FORMAT, DATE })
      found.history = commitsOf(history)
      local _, branches = git({ "for-each-ref", "--format=%(refname:short)", "refs/heads/" })
      found.branches = lines(branches)
      found.merging = (git({ "rev-parse", "-q", "--verify", "MERGE_HEAD" }))
      if found.merging then
        local _, path = git({ "rev-parse", "--git-path", "MERGE_MSG" })
        path = path:gsub("[\r\n]+$", "")
        local absolute = path:sub(1, 1) == "/" or path:match("^%a:[/\\]")
        found.mergeMessage = fs.read(absolute and path or at .. path)
      elseif #found.conflicts > 0 then
        -- conflicts without a merge are a switch's, when the stash that it keeps the changes in is the last one
        local _, last = git({ "stash", "list", "-n", "1", "--format=%gs" })
        found.switching = last:match(STASH .. "(.-)[\r\n]*$")
      end
    end
  end
  -- another folder was named while the repository was read
  if at ~= folder then
    return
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
  mark()
  changed()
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

local function setFolder(path)
  ecs.check(type(path) == "string" and (path == "" or path:sub(-1) == "/" or path:sub(-1) == "\\"), "git.setFolder takes a folder's path that ends with a slash, or an empty text.")
  if path == folder then
    return
  end
  if watching then
    watching:stop()
    watching = nil
  end
  folder, repo, unticked, message, notice, fetchedAt, commitFiles = path, {}, {}, "", nil, nil, {}
  if folder ~= "" then
    -- the folder's files and git's own change outside the panel, such as by an editor or a terminal: the repository is read again a moment
    -- after the last change, so a burst of changes reads it once
    watching = fs.watch(folder, function()
      if soon then
        soon:stop()
      end
      soon = ecs.timer.start(0.3, false, function()
        soon = nil
        refresh()
      end)
    end, true)
  end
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

-- opens a file: with its kind's opener of fs, else the tool's open, else the system's program for it
local function open(path)
  if fs.kindOf(path)?.opens then
    fs.openFile(path)
  elseif handlers.open then
    handlers.open(path)
  else
    local opened, problem = process.openPath(folder .. path)
    if not opened then
      say("error", tostring(problem))
    end
  end
end

-- The actions of the panel's buttons. Each asks what it must first, then queues its task, which reads the repository again at its end.

local function tickedPaths()
  local list = {}
  for _, change in ipairs(repo.changes or {}) do
    if not unticked[change.path] then
      list[#list + 1] = change.path
    end
  end
  return list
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
      -- the ticked files alone, whatever git's staging area held: staging is done behind the button
      local input = table.concat(paths, "\0") .. "\0"
      ok, out, err = git({ "--literal-pathspecs", "add", "-A", "--pathspec-from-file=-", "--pathspec-file-nul" }, input)
      if ok then
        ok, out, err = git({ "--literal-pathspecs", "commit", "-q", "-m", text, "--pathspec-from-file=-", "--pathspec-file-nul" }, input)
      end
    end
    if ok then
      message = ""
      say("done", "Committed: " .. text:match("^[^\n]*"))
    else
      say("error", why(out, err))
    end
    read()
  end)
end

local function discard(change)
  local where = change.x == "?" and "The file goes to the system's trash."
    or change.x == "A" and "No commit holds it, so it goes to the system's trash."
    or "It goes back to its last commit, and its changes are lost."
  if ecs.dialog.showMessage("Discard " .. change.path, ("Discard the changes to %s?\n%s"):format(change.path, where), { "Discard", "Cancel" }) ~= 1 then
    return
  end
  queue(function()
    local ok, out, err = true, "", ""
    if change.x == "A" then
      ok, out, err = git({ "--literal-pathspecs", "rm", "-q", "-f", "--cached", "--", change.path })
    elseif change.x ~= "?" then
      ok, out, err = git({ "--literal-pathspecs", "restore", "--source=HEAD", "--staged", "--worktree", "--", change.path })
    end
    if ok and (change.x == "?" or change.x == "A") and fs.info(taskFolder .. change.path) then
      ok, err = fs.trash(taskFolder .. change.path)
      err = tostring(err)
    end
    if ok then
      say("done", "Discarded " .. change.path .. ".")
    else
      say("error", why(out, err))
    end
    read()
  end)
end

local function fetch()
  queue(function()
    local ok, out, err = long("Fetching", { "fetch", "-q" })
    if ok then
      fetchedAt = os.date("%H:%M")
      say("done", "Fetched.")
    else
      say("error", why(out, err))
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
    read()
    if #(repo.conflicts or {}) > 0 then
      say("warning", "The pull stopped where both sides changed the same lines. Choose a side for each file in Conflicts, then commit the merge.")
    elseif ok then
      say("done", "Pulled.")
    else
      say("error", why(out, err))
    end
  end)
end

local function push()
  local args = { "push", "-q" }
  if not repo.upstream then
    if #(repo.remotes or {}) == 0 then
      return say("warning", "The repository has no remote to push to: add its URL in Incoming first.")
    end
    -- the first push of a branch makes its remote branch, which pulls come from later
    args = { "push", "-q", "-u", repo.remotes[1], "HEAD" }
  end
  queue(function()
    local ok, out, err = long("Pushing", args)
    if ok then
      say("done", "Pushed.")
    else
      say("error", why(out, err))
    end
    read()
  end)
end

local function cancel()
  if call and busy then
    call.program:kill(true)
    say("warning", busy .. " was stopped.")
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
      local _, last = git({ "stash", "list", "-n", "1", "--format=%gs" })
      local stashed = ok and last:find(STASH .. from, 1, true) ~= nil
      if ok then
        ok, out, err = git({ "switch", "-q", "--", name })
        if not ok and stashed then
          git({ "stash", "pop", "-q" })
        elseif ok and stashed then
          local popped, popOut, popErr = git({ "stash", "pop", "-q" })
          read()
          if #(repo.conflicts or {}) > 0 then
            return say("warning", ("Switched to %s, where changes clash with yours. Choose a side for each file in Conflicts."):format(name))
          elseif not popped then
            return say("error", why(popOut, popErr))
          end
        end
      end
    else
      ok, out, err = git({ "switch", "-q", "--", name })
    end
    if ok then
      say("done", "Switched to " .. name .. ".")
    else
      say("error", why(out, err))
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
      say("error", why(out, err))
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
      say("error", why(out, err))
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
      say("error", why(out, err))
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

-- after the last conflict of a switch, its changes are uncommitted changes again, and its stash goes
local function finishSwitch()
  local _, left = git({ "diff", "--name-only", "--diff-filter=U" })
  if left ~= "" or not repo.switching then
    return
  end
  git({ "reset", "-q" })
  local _, last = git({ "stash", "list", "-n", "1", "--format=%gs" })
  if last:find(STASH, 1, true) then
    git({ "stash", "drop", "-q" })
  end
end

local function resolve(conflict, mine)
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
      finishSwitch()
      say("done", conflict.path .. " is resolved.")
    else
      say("error", why(out, err))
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
      ok, out, err = git({ "reset", "-q", "--hard" })
      if ok then
        ok, out, err = git({ "switch", "-q", "--", switching })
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
      say("error", why(out, err))
    end
    read()
  end)
end

-- the files of a commit that History chose, read once
local function readCommitFiles(hash)
  if commitFiles[hash] then
    return
  end
  commitFiles[hash] = {}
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
local RECTS = { "tabs", "commit", "message", "all", "fetch", "pull", "push", "url", "setUrl", "make", "abort", "branchName", "newBranch", "history", "retry", "cancel" }

local function letterText(letter)
  return { text = letter, bold = true, color = COLORS[letter], font = "mono" }
end

-- a file's row of a commit: its letter and path
local function fileRow(file, id)
  return ui.text({ letterText(file.letter), "  ", file.path }, { id = id, color = "textDim" })
end

function Git:changesTab()
  local changes = repo.changes or {}
  local ticked, rows = 0, {}
  for _, change in ipairs(changes) do
    local on = not unticked[change.path]
    ticked += on and 1 or 0
    rows[#rows + 1] = ui.row({ id = "change:" .. change.path, gap = 8, align = "center", padding = 2 }, {
      ui.toggle(on, { id = "tick:" .. change.path, disabled = repo.merging, tooltip = "Include this file in the commit", onChange = function(value)
        unticked[change.path] = not value or nil
      end }),
      ui.text({ letterText(change.letter) }, { width = 14 }),
      ui.text(change.path, { grow = 1, tooltip = change.path }),
      ui.button("Discard", { id = "discard:" .. change.path, tooltip = "Discard changes to this file", onClick = function()
        discard(change)
      end }),
    })
  end
  local children = {
    ui.row({ gap = 6, align = "center" }, {
      ui.field(message, { id = "message", grow = 1, placeholder = "Commit message", tooltip = "Commit message", onChange = function(text)
        message = text
      end, onSubmit = function(text)
        message = text
      end }),
      ui.button("Commit", { id = "commit", tooltip = message:match("^%s*$") and "Write what changed in the message first" or "Commit checked files",
        disabled = (running ~= nil and busy ~= nil) or message:match("^%s*$") ~= nil, onClick = commit }),
    }),
  }
  if repo.merging then
    children[#children + 1] = ui.notice("info", #(repo.conflicts or {}) > 0 and "Merge in progress: resolve conflicts, then commit."
      or "A merge waits for its commit: Commit commits what the pull brought, with the conflicts' resolutions.")
  end
  if #changes == 0 then
    children[#children + 1] = ui.text("Working tree is clean.", { style = STYLES.note })
  else
    children[#children + 1] = ui.toggle(ticked == #changes, { id = "all", disabled = repo.merging, label = ("%d of %d files ticked"):format(ticked, #changes),
      tooltip = "Check or uncheck all files", onChange = function(on)
        unticked = {}
        if not on then
          for _, change in ipairs(changes) do
            unticked[change.path] = true
          end
        end
      end })
    children[#children + 1] = ui.list({ id = "changes", grow = 1, tooltip = "Double-click to open file", onOpen = function(item)
      if changes[item] and changes[item].letter ~= "D" then
        open(changes[item].path)
      end
    end }, rows)
  end
  return children
end

-- a commit of Incoming, with its files under it
local function commitRows(list, out)
  for _, commitInfo in ipairs(list) do
    out[#out + 1] = ui.text({ { text = commitInfo.subject, bold = true }, { text = "   " .. commitInfo.author .. ", " .. commitInfo.date, color = "textDim" } })
    for _, file in ipairs(commitInfo.files) do
      out[#out + 1] = ui.row({ padding = 0 }, { ui.space({ width = 16, grow = 0 }), fileRow(file) })
    end
  end
  return out
end

function Git:incomingTab()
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
  elseif not repo.upstream then
    children[#children + 1] = ui.notice("info", ("%s has no upstream branch yet. Push will create %s."):format(
      repo.branch or "The branch", remotes[1]))
  end
  local behind, ahead = repo.behind or {}, repo.ahead or {}
  children[#children + 1] = ui.scroll({ id = "incoming", grow = 1 }, {
    ui.section(("To pull: %d"):format(#behind), { id = "behind", fold = false }, commitRows(behind, {
      ui.button("Pull", { id = "pull", slot = "heading", disabled = not repo.upstream, tooltip = "Pull remote commits", onClick = pull }),
      #behind == 0 and ui.text(repo.upstream and "Nothing to pull, as of the last fetch." or "Nothing to pull.", { style = STYLES.note }) or nil,
    })),
    ui.section(("To push: %d"):format(#ahead), { id = "ahead", fold = false }, commitRows(ahead, {
      ui.button("Push", { id = "push", slot = "heading", disabled = #remotes == 0, tooltip = "Push local commits", onClick = push }),
      #ahead == 0 and repo.upstream and ui.text("Nothing to push.", { style = STYLES.note }) or nil,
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
    rows[i] = ui.column({ id = "commit:" .. commitInfo.hash, gap = 0, padding = 2 }, {
      ui.text(commitInfo.subject),
      ui.text(commitInfo.author .. ", " .. commitInfo.date, { style = STYLES.note }),
    })
  end
  local children = {
    ui.list({ id = "history", grow = 2, selected = selected, tooltip = "Select a commit to inspect its files", onSelect = function(item)
      self.chosen = history[item].hash
      readCommitFiles(self.chosen)
    end }, rows),
  }
  if self.chosen and commitFiles[self.chosen] then
    local fileRows = {}
    for i, file in ipairs(commitFiles[self.chosen]) do
      fileRows[i] = fileRow(file)
    end
    children[#children + 1] = ui.separator()
    children[#children + 1] = ui.scroll({ id = "commitFiles", grow = 1 }, #fileRows > 0 and fileRows or { ui.text("No files.", { style = STYLES.note }) })
  end
  return children
end

function Git:branchesTab()
  local rows = {}
  for _, name in ipairs(repo.branches or {}) do
    local current = name == repo.branch
    rows[#rows + 1] = ui.row({ id = "branch:" .. name, gap = 8, align = "center", padding = 2 }, {
      ui.text(current and { { text = "● ", color = "accent" }, { text = name, bold = true }, { text = "   current", color = "textDim" } } or { "   ", name }, { grow = 1 }),
      ui.button("Switch", { id = "switch:" .. name, disabled = current, tooltip = "Switch to this branch", onClick = function()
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
    #rows > 0 and ui.list({ id = "branches", grow = 1, tooltip = "Double-click to switch branch", onOpen = function(item)
      switch((repo.branches or {})[item])
    end }, rows) or ui.text("No branches yet until the first commit.", { style = STYLES.note }),
  }
end

-- the conflicts that a pull or a switch stopped on, above the tabs
function Git:conflicts()
  local rows = {
    ui.button("Abort", { id = "abort", slot = "heading", disabled = not (repo.merging or repo.switching),
      tooltip = "Abort the current merge or switch", onClick = abort }),
    ui.text("Choose Keep mine or Take theirs, or edit the file and click Mark resolved.",
      { style = STYLES.note, wrap = true }),
  }
  for _, conflict in ipairs(repo.conflicts) do
    -- the buttons wrap below the path in a narrow panel, as a bar's do
    rows[#rows + 1] = ui.row({ id = "conflict:" .. conflict.path, gap = 6, align = "center", wrap = true }, {
      ui.text({ letterText("U"), "  ", conflict.path }, { grow = 1 }),
      ui.button("Keep mine", { id = "mine:" .. conflict.path, onClick = function()
        resolve(conflict, true)
      end }),
      ui.button("Take theirs", { id = "theirs:" .. conflict.path, onClick = function()
        resolve(conflict, false)
      end }),
      ui.button("Open", { id = "open:" .. conflict.path, onClick = function()
        open(conflict.path)
      end }),
      ui.button("Mark resolved", { id = "resolved:" .. conflict.path, tooltip = "Mark conflict as resolved", onClick = function()
        resolve(conflict, nil)
      end }),
    })
  end
  return ui.section(("Conflicts: %d"):format(#repo.conflicts), { id = "conflicts", fold = false, icon = "warning" }, rows)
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
  return {
    ui.notice("info", "This folder is not a Git repository."),
    ui.property("Remote's URL", { tooltip = "Optional remote repository URL for push and pull" }, {
      ui.field(self.url or "", { id = "url", placeholder = "Optional", onChange = function(text)
        self.url = text
      end }),
    }),
    ui.button("Make a repository", { id = "make", tooltip = "Initialize a Git repository here", onClick = function()
      makeRepository(self.url or "")
      self.url = ""
    end }),
  }
end

function Git:view()
  local children = {}
  if folder == "" then
    children[1] = ui.text("No folder open.", { style = STYLES.note })
  elseif not repo.found then
    children = self:missing()
  else
    local where = repo.branch and { { text = repo.branch, bold = true } } or { { text = "No branch: at " .. (repo.detached or ""), bold = true } }
    local top = {
      ui.text(where, { grow = 1 }),
    }
    if busy then
      top[#top + 1] = ui.text(busy .. "…", { color = "accent" })
      top[#top + 1] = ui.button("Cancel", { id = "cancel", tooltip = "Cancel running Git command", onClick = cancel })
    end
    top[#top + 1] = ui.button("Refresh", { id = "refresh", tooltip = "Refresh repository status", onClick = refresh })
    children[1] = ui.row({ gap = 8, align = "center" }, top)
    if #repo.conflicts > 0 then
      children[#children + 1] = self:conflicts()
    end
    local counts = {
      #repo.changes > 0 and tostring(#repo.changes) or nil,
      (#repo.behind + #repo.ahead > 0) and ("↓%d ↑%d"):format(#repo.behind, #repo.ahead) or nil,
    }
    local labels = {}
    for i, name in ipairs(TABS) do
      labels[i] = counts[i] and { name .. " ", { text = counts[i], bold = true, color = "accent" } } or name
    end
    children[#children + 1] = ui.tabs(self.tab, labels, { id = "tabs", onChange = function(tab)
      self.tab = tab
    end })
    -- the tab's rows scroll below the branch, the conflicts and the tabs, so a short panel reaches them all
    local tab = ({ self.changesTab, self.incomingTab, self.historyTab, self.branchesTab })[self.tab](self)
    children[#children + 1] = ui.scroll({ id = "body", grow = 1 }, { ui.column({ gap = 6, grow = 1 }, tab) })
  end
  return ui.column({ style = STYLES.view, gap = 6 }, children)
end

function Git.create(panel, saved, version)
  local state = setmetatable({ panel = panel, tab = 1 }, Git)
  if version == STATE_VERSION and type(saved) == "table" and TABS[saved.tab] then
    state.tab = saved.tab
  end
  return state
end

-- what the panel reads back when it opens again
function Git:saveState()
  return { tab = self.tab }
end

-- what a test reads of the panel, which the session does not keep (OpenECS DESIGN, test.panel)
function Git:testState()
  local changes, conflicts, branches, rects = {}, {}, {}, {}
  for _, change in ipairs(repo.changes or {}) do
    changes[#changes + 1] = { path = change.path, letter = change.letter, ticked = not unticked[change.path] }
  end
  for _, conflict in ipairs(repo.conflicts or {}) do
    conflicts[#conflicts + 1] = conflict.path
  end
  local ids = {}
  for _, id in ipairs(RECTS) do
    ids[#ids + 1] = id
  end
  for _, change in ipairs(repo.changes or {}) do
    ids[#ids + 1] = "tick:" .. change.path
    ids[#ids + 1] = "discard:" .. change.path
  end
  for _, path in ipairs(conflicts) do
    for _, button in ipairs({ "mine:", "theirs:", "open:", "resolved:" }) do
      ids[#ids + 1] = button .. path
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
  return {
    tab = self.tab, found = repo.found, git = repo.git, branch = repo.branch, changes = changes, conflicts = conflicts, branches = branches,
    history = history, behind = #(repo.behind or {}), ahead = #(repo.ahead or {}), merging = repo.merging == true, switching = repo.switching,
    upstream = repo.upstream, notice = notice and notice.text, busy = busy, idle = running == nil and #tasks == 0, rects = rects,
    files = self.chosen and commitFiles[self.chosen] or nil,
  }
end

ecs.panel.registerType(ui.panelType({
  name = "view",
  title = "Git",
  category = "Project",
  stateVersion = STATE_VERSION,
  redrawOn = { "git.changed" },
  create = Git.create,
  view = Git.view,
  saveState = Git.saveState,
  testState = Git.testState,
}))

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
  refresh = { sig = "void()", doc = "Read the folder's repository again, as the panel does after a change of its files", fn = refresh },
})
