-- Run: nvim --headless -u NONE -i NONE -l tests/discovery.lua
vim.opt.rtp:prepend(vim.fn.getcwd())
package.loaded['fuzzy_nvim.backends'] = {
 get = function()
  return { filter = function(_, pattern, names)
   local results = {}
   for _, name in ipairs(names) do
    if name:find(pattern, 1, true) then results[#results + 1] = { name, nil, 1 } end
   end
   return results
  end }
 end,
}
local source = require('cmp_agents_skills')
local root = vim.fn.tempname()
vim.fn.mkdir(root, 'p')
local function skill(base, directory, content)
 local path = base .. '/skills/' .. directory
 vim.fn.mkdir(path, 'p')
 vim.fn.writefile(vim.split(content, '\n', { plain = true }), path .. '/SKILL.md')
end
skill(root .. '/first', 'one', '---\nname: shared\ndescription: >-\n  first line\n  second line\n---\nbody')
skill(root .. '/second', 'two', '---\nname: shared\ndescription: duplicate\n---')
skill(root .. '/second', 'plain', 'no frontmatter')
skill(root .. '/absolute', 'extra', '---\nname: absolute\n---')
vim.fn.mkdir(root .. '/first/skills/no-file', 'p')
local function wait(predicate)
 assert(vim.wait(3000, predicate, 5), 'Discovery timed out')
end
local function complete(instance, text, callback)
 instance:complete({ context = { cursor_before_line = text } }, callback)
end

-- Every filesystem operation that can block must use a callback.
local saved_fs = {}
for _, method in ipairs({ 'fs_scandir', 'fs_open', 'fs_fstat', 'fs_read', 'fs_close', 'fs_stat' }) do
 local original = vim.loop[method]
 saved_fs[method] = original
 vim.loop[method] = function(...)
  local args = { ... }
  assert(type(args[#args]) == 'function', method .. ' was called synchronously')
  return original(...)
 end
end
local system = vim.system
vim.fn.systemlist = function() error('Synchronous Git lookup') end
local pending = {}
vim.system = function(command, opts, callback)
 assert(vim.deep_equal(command, { 'git', 'rev-parse', '--show-toplevel' }))
 assert(opts.cwd == vim.fn.getcwd() and opts.timeout == 2000)
 pending[#pending + 1] = callback
 return { kill = function() end }
end

local instance = source.new({ dirs = { 'skills' }, absolute_dirs = { root .. '/absolute/skills' }, command_dirs = {}, absolute_command_dirs = {} })
assert(instance._scanning and #instance.skills == 0)
local result
complete(instance, '/', function(value) result = value end)
assert(result == nil, 'Initial completion must wait for discovery')
local invalid
complete(instance, 'word/', function(value) invalid = value end)
assert(invalid and #invalid.items == 0)
local tick = false
vim.schedule(function() tick = true end)
wait(function() return tick end)
assert(result == nil, 'Git lookup must not block the event loop')
pending[1]({ code = 0, stdout = root .. '/first\n' })
wait(function() return result ~= nil end)
assert(#result.items == 2)
assert(result.items[1].label == '/shared')
assert(result.items[1].detail == 'first line second line')

-- Keep old results while rescanning; deduplicate using frontmatter names.
instance:rescan({ roots = { root .. '/first', root .. '/second', root .. '/missing' } })
assert(instance._scanning and instance.skill_names[1] == 'shared')
wait(function() return not instance._scanning end)
assert(vim.deep_equal(instance.skill_names, { 'shared', 'plain', 'absolute' }))
assert(instance.skills[1].description == 'first line second line')

-- An older Git discovery cannot replace a more recent rescan.
local stale = source.new({ dirs = { 'skills' }, absolute_dirs = {}, command_dirs = {}, absolute_command_dirs = {} })
local latest
complete(stale, '/pla', function(value) latest = value end)
stale:rescan({ roots = { root .. '/second' } })
wait(function() return latest ~= nil end)
assert(#latest.items == 1 and latest.items[1].label == '/plain')
pending[2]({ code = 0, stdout = root .. '/first\n' })
vim.wait(30, function() return false end)
assert(vim.deep_equal(stale.skill_names, { 'plain', 'shared' }))

-- Failed Git discovery falls back to the captured cwd, even if cwd changes.
local cwd = vim.fn.getcwd()
vim.cmd.cd(root .. '/first')
local fallback = source.new({ dirs = { 'skills' }, absolute_dirs = {}, command_dirs = {}, absolute_command_dirs = {} })
vim.cmd.cd(cwd)
pending[3]({ code = 128, stderr = 'not a git repository' })
wait(function() return not fallback._scanning end)
assert(vim.deep_equal(fallback.skill_names, { 'shared' }))

-- Spawn failures and empty scans still resolve waiting completion callbacks.
vim.system = function() error('Git executable unavailable') end
local empty = source.new({ dirs = { 'missing' }, absolute_dirs = {}, command_dirs = {}, absolute_command_dirs = {} })
local empty_result
complete(empty, '/', function(value) empty_result = value end)
wait(function() return empty_result ~= nil end)
assert(#empty_result.items == 0 and empty_result.isIncomplete == false)

-- Commands are discovered asynchronously too: names come from their paths, subdirectories
-- (also behind symlinks) are namespaced with ":", and skills win over a same-named command.
local cmds = root .. '/cmds'
vim.fn.mkdir(cmds .. '/opsx', 'p')
vim.fn.mkdir(root .. '/linked', 'p')
vim.fn.writefile({ '---', 'name: Apply', 'description: apply a change', '---' }, cmds .. '/opsx/apply.md')
vim.fn.writefile({ 'top' }, cmds .. '/top.md')
vim.fn.writefile({ 'ignored' }, cmds .. '/notes.txt')
vim.fn.writefile({ 'shadowed' }, cmds .. '/absolute.md')
vim.fn.writefile({ 'linked' }, root .. '/linked/deep.md')
assert(vim.uv.fs_symlink(root .. '/linked', cmds .. '/ln'))
local commands = source.new({
 roots = { root .. '/missing' },
 dirs = {},
 absolute_dirs = { root .. '/absolute/skills' },
 command_dirs = {},
 absolute_command_dirs = { cmds },
})
wait(function() return not commands._scanning end)
local found = vim.deepcopy(commands.skill_names)
table.sort(found)
assert(vim.deep_equal(found, { 'absolute', 'ln:deep', 'opsx:apply', 'top' }), vim.inspect(found))
for _, s in ipairs(commands.skills) do
 if s.name == 'opsx:apply' then assert(s.description == 'apply a change') end
end
local cmd_result
complete(commands, '/opsx:', function(value) cmd_result = value end)
wait(function() return cmd_result ~= nil end)
assert(#cmd_result.items == 1 and cmd_result.items[1].label == '/opsx:apply')

vim.system = system
for method, original in pairs(saved_fs) do vim.loop[method] = original end
vim.fn.delete(root, 'rf')
print('Async discovery: nonblocking I/O, completion readiness, precedence, rescans, Git fallbacks and commands passed')
