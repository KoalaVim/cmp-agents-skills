local backends = require("fuzzy_nvim.backends")

local home = vim.loop.os_homedir() or os.getenv("HOME") or "~"

local defaults = {
	dirs = {
		".claude/skills",
		".agents/skills",
	},
	absolute_dirs = {
		home .. "/.cursor/skills-cursor",
		home .. "/.cursor/skills",
	},
	-- Command directories (each *.md file is a command, name derived from its path).
	-- Subdirectories are namespaced with ":" (e.g. opsx/apply.md -> opsx:apply).
	command_dirs = {
		".claude/commands",
		".cursor/commands",
	},
	absolute_command_dirs = {
		home .. "/.claude/commands",
		home .. "/.cursor/commands",
	},
	roots = nil, -- list of root paths to scan, nil = auto-detect via git
	trigger = "/",
	fuzzy_backend = nil,
	max_items = 15,
	fuzzy_extra_arg = 0,
}

local source = {}

source.new = function(opts)
	local self = setmetatable({}, { __index = source })
	self.opts = vim.tbl_deep_extend("keep", opts or {}, defaults)
	self.skills = {} -- { name = string, description = string, path = string }
	self.skill_names = {} -- flat list for fuzzy matching
	self:_scan()
	return self
end

local function parse_frontmatter(content)
	local fm = content:match("^%-%-%-\r?\n(.-)\r?\n%-%-%-")
	if not fm then
		return nil, nil
	end

	local fm_lines = {}
	for line in (fm .. "\n"):gmatch("(.-)\n") do
		fm_lines[#fm_lines + 1] = line
	end

	local name
	local desc
	local i = 1
	while i <= #fm_lines do
		local line = fm_lines[i]

		if not name then
			local n = line:match("^name:%s*(.+)")
			if n then
				name = n:gsub("%s+$", "")
			end
		end

		if not desc then
			local d = line:match("^description:%s*(.*)")
			if d then
				d = d:gsub("%s+$", "")
				if d == ">-" or d == ">" or d == "|" or d == "|-" then
					-- Block scalar: collect indented continuation lines
					local parts = {}
					local j = i + 1
					while j <= #fm_lines do
						local cont = fm_lines[j]:match("^%s%s(.*)")
						if cont then
							parts[#parts + 1] = cont
							j = j + 1
						else
							break
						end
					end
					desc = table.concat(parts, " ")
					i = j - 1
				elseif #d > 0 then
					desc = d:gsub("^[\"']", ""):gsub("[\"']$", "")
				end
			end
		end

		i = i + 1
	end

	if desc and #desc == 0 then
		desc = nil
	end

	return name, desc
end

-- Resume filesystem work on the main loop so publishing results and invoking
-- completion callbacks remain safe for Neovim APIs.
local function await_fs(method, ...)
	local thread = coroutine.running()
	local args = { ... }
	args[#args + 1] = vim.schedule_wrap(function(err, result)
		local ok, failure = coroutine.resume(thread, err, result)
		if not ok then
			error(failure)
		end
	end)
	vim.loop[method](unpack(args))
	return coroutine.yield()
end

function source:_scan()
	self._scan_id = (self._scan_id or 0) + 1
	local scan_id = self._scan_id
	local opts = vim.deepcopy(self.opts)
	local cwd = vim.fn.getcwd()
	-- Resolve configured relative paths before yielding: a later :cd must not
	-- change which directories this discovery request reads.
	if opts.roots then
		for i, root in ipairs(opts.roots) do
			opts.roots[i] = vim.fn.fnamemodify(root, ":p")
		end
	end
	for _, key in ipairs({ "absolute_dirs", "absolute_command_dirs" }) do
		for i, dir in ipairs(opts[key]) do
			opts[key][i] = vim.fn.fnamemodify(dir, ":p")
		end
	end
	self._scanning = true
	self._scan_waiters = self._scan_waiters or {}

	local function scan(roots)
		if scan_id ~= self._scan_id then
			return
		end
		coroutine.wrap(function()
			local seen, skills, names = {}, {}, {}
			local function superseded()
				return scan_id ~= self._scan_id
			end

			local function read_file(path)
				local _, fd = await_fs("fs_open", path, "r", 438)
				if not fd then
					return nil
				end
				local _, stat = await_fs("fs_fstat", fd)
				local content
				if stat and stat.type == "file" then
					local err, data = await_fs("fs_read", fd, stat.size, 0)
					if not err then
						content = data
					end
				end
				await_fs("fs_close", fd)
				return content
			end

			local function add(name, desc, path, dir_label)
				if seen[name] then
					return
				end
				seen[name] = true
				skills[#skills + 1] = {
					name = name,
					description = desc or "",
					path = path,
					dir = dir_label,
				}
				names[#names + 1] = name
			end

			local function scan_dir(skills_dir, dir_label)
				local _, handle = await_fs("fs_scandir", skills_dir)
				if not handle then
					return
				end
				while true do
					local entry_name, entry_type = vim.loop.fs_scandir_next(handle)
					if not entry_name or superseded() then
						break
					end
					if entry_type == "directory" or entry_type == "link" then
						local skill_file = skills_dir .. "/" .. entry_name .. "/SKILL.md"
						local content = read_file(skill_file)
						if content then
							local name, desc = parse_frontmatter(content)
							add(name or entry_name, desc, skill_file, dir_label)
						end
					end
				end
			end

			-- Commands: the command name comes from the file path, not the frontmatter
			-- (Claude's `name:` is a display title, Cursor's may carry a leading "/").
			local function scan_commands(dir, dir_label, prefix)
				local _, handle = await_fs("fs_scandir", dir)
				if not handle then
					return
				end
				while true do
					local entry_name, entry_type = vim.loop.fs_scandir_next(handle)
					if not entry_name or superseded() then
						break
					end
					local path = dir .. "/" .. entry_name
					if entry_type == "link" then
						local _, stat = await_fs("fs_stat", path)
						entry_type = stat and stat.type or entry_type
					end
					if entry_type == "directory" then
						scan_commands(path, dir_label, prefix .. entry_name .. ":")
					elseif entry_type == "file" and entry_name:match("%.md$") then
						local content = read_file(path)
						if content then
							local _, desc = parse_frontmatter(content)
							add(prefix .. entry_name:gsub("%.md$", ""), desc, path, dir_label)
						end
					end
				end
			end

			for _, root in ipairs(roots) do
				for _, dir in ipairs(opts.dirs) do
					scan_dir(root .. "/" .. dir, dir)
				end
			end
			for _, dir in ipairs(opts.absolute_dirs) do
				scan_dir(dir, dir)
			end
			for _, root in ipairs(roots) do
				for _, dir in ipairs(opts.command_dirs) do
					scan_commands(root .. "/" .. dir, dir, "")
				end
			end
			for _, dir in ipairs(opts.absolute_command_dirs) do
				scan_commands(dir, dir, "")
			end
			if superseded() then
				return
			end
			-- Publish a complete snapshot; keep the previous results usable during
			-- rescans and ignore results from superseded discovery requests.
			self.skills, self.skill_names = skills, names
			self._scanning = false
			local waiters = self._scan_waiters
			self._scan_waiters = {}
			for _, waiter in ipairs(waiters) do
				waiter()
			end
		end)()
	end

	if opts.roots then
		scan(opts.roots)
	else
		-- Use an argument list: no shell startup or synchronous Git wait.
		local ok = pcall(vim.system, { "git", "rev-parse", "--show-toplevel" }, {
			cwd = cwd,
			text = true,
			timeout = 2000,
		}, vim.schedule_wrap(function(result)
			local root = result.code == 0 and (result.stdout or ""):match("([^\r\n]+)")
			scan({ root or cwd })
		end))
		if not ok then
			vim.schedule(function()
				scan({ cwd })
			end)
		end
	end
end

function source:get_trigger_characters()
	return { self.opts.trigger }
end

function source:get_keyword_pattern()
	local t = vim.pesc(self.opts.trigger)
	return t .. [[[[:keyword:]:-]*]]
end

function source:complete(params, callback)
	local before = params.context.cursor_before_line
	local trigger = self.opts.trigger

	local trigger_pos = before:find(vim.pesc(trigger) .. "[%w_:-]*$")
	if not trigger_pos or (trigger_pos > 1 and not before:sub(trigger_pos - 1, trigger_pos - 1):match("%s")) then
		callback({ items = {}, isIncomplete = false })
		return
	end
	local pattern = before:sub(trigger_pos + #trigger)

	if #self.skill_names == 0 and self._scanning then
		self._scan_waiters[#self._scan_waiters + 1] = function()
			self:complete(params, callback)
		end
		return
	end

	if #self.skill_names == 0 then
		callback({ items = {}, isIncomplete = false })
		return
	end

	vim.schedule(function()
		local matcher = backends.get(self.opts.fuzzy_backend)
		local items

		if #pattern == 0 then
			-- No filter yet, return all skills
			items = {}
			for i, name in ipairs(self.skill_names) do
				if i > self.opts.max_items then
					break
				end
				local skill
				for _, s in ipairs(self.skills) do
					if s.name == name then
						skill = s
						break
					end
				end
				items[#items + 1] = {
					label = trigger .. name,
					detail = skill and skill.description or nil,
					filterText = trigger .. name,
					sortText = name,
					data = { score = 0, path = skill and skill.path, description = skill and skill.description },
					dup = 0,
				}
			end
			callback({ items = items, isIncomplete = true })
			return
		end

		local matches = matcher:filter(pattern, self.skill_names, self.opts.fuzzy_extra_arg)

		local completions = {}
		local set = {}

		for _, result in ipairs(matches) do
			local name, _, score = unpack(result)
			if not set[name] then
				set[name] = true
				local skill
				for _, s in ipairs(self.skills) do
					if s.name == name then
						skill = s
						break
					end
				end
				table.insert(completions, {
					label = trigger .. name,
					detail = skill and skill.description or nil,
					filterText = trigger .. name,
					sortText = name,
					data = {
						score = score,
						path = skill and skill.path or nil,
						description = skill and skill.description or nil,
					},
					dup = 0,
				})
			end
		end

		table.sort(completions, function(a, b)
			return a.data.score > b.data.score
		end)
		completions = { unpack(completions, 1, self.opts.max_items) }

		callback({
			items = completions,
			isIncomplete = true,
		})
	end)
end

function source.resolve(_, completion_item, callback)
	local data = completion_item.data
	if data and data.description and #data.description > 0 then
		completion_item.documentation = {
			kind = "markdown",
			value = data.description,
		}
	end
	callback(completion_item)
end

source.rescan = function(self, opts)
	self.opts = vim.tbl_deep_extend("force", self.opts, opts or {})
	self:_scan()
end

return source
