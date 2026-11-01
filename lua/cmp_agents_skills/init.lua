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

function source:_scan()
	local seen = {}
	self.skills = {}
	self.skill_names = {}

	local roots = self.opts.roots
	if not roots then
		local git_root = vim.fn.systemlist("git rev-parse --show-toplevel")[1]
		if vim.v.shell_error == 0 and git_root and #git_root > 0 then
			roots = { git_root }
		else
			roots = { vim.fn.getcwd() }
		end
	end

	local function read_file(path)
		local fd = vim.loop.fs_open(path, "r", 438)
		if not fd then
			return nil
		end
		local stat = vim.loop.fs_fstat(fd)
		local content = stat and vim.loop.fs_read(fd, stat.size, 0)
		vim.loop.fs_close(fd)
		return content
	end

	local function add(name, desc, path, dir_label)
		if seen[name] then
			return
		end
		seen[name] = true
		self.skills[#self.skills + 1] = {
			name = name,
			description = desc or "",
			path = path,
			dir = dir_label,
		}
		self.skill_names[#self.skill_names + 1] = name
	end

	local function scan_dir(skills_dir, dir_label)
		local handle = vim.loop.fs_scandir(skills_dir)
		if not handle then
			return
		end
		while true do
			local entry_name, entry_type = vim.loop.fs_scandir_next(handle)
			if not entry_name then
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
		local handle = vim.loop.fs_scandir(dir)
		if not handle then
			return
		end
		while true do
			local entry_name, entry_type = vim.loop.fs_scandir_next(handle)
			if not entry_name then
				break
			end
			local path = dir .. "/" .. entry_name
			if entry_type == "link" then
				local stat = vim.loop.fs_stat(path)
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
		for _, dir in ipairs(self.opts.dirs) do
			scan_dir(root .. "/" .. dir, dir)
		end
	end

	for _, abs_dir in ipairs(self.opts.absolute_dirs) do
		scan_dir(abs_dir, abs_dir)
	end

	for _, root in ipairs(roots) do
		for _, dir in ipairs(self.opts.command_dirs) do
			scan_commands(root .. "/" .. dir, dir, "")
		end
	end

	for _, abs_dir in ipairs(self.opts.absolute_command_dirs) do
		scan_commands(abs_dir, abs_dir, "")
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
