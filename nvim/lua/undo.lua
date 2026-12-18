local vim_cmd = vim.api.nvim_create_autocmd
local core = require('core')
local funcs = require('functions')
local EV = require('events')
local H = require('history')
local FILES = require('files')
local TABS = require('tab_vars')
local options = require('options')
local F = require('floats')
local R = require('remote')
local ERRORS = require('error_handling')

local record_undo = true
local undo_list = {}
local M = {}

local buffer_lines = {}

local retrieve_lines = function(rec)
    if rec.term.remote_info ~= nil then
        return {}
    end
    local lines = (rec and rec.lines) or {}
    local i = #lines
    while i > 1 do
        if lines[i] == '' then
            table.remove(lines, i)
            i = i - 1
        else
            i = 0
        end
    end

    return lines
end

local create_restore_script = function(rec)
    local lines = retrieve_lines(rec)
    local file1 = os.tmpname()
    local file2 = os.tmpname()

    local script_lines = {}
    local remote_cmd = R.get_remote_command(rec.term.remote_info)

    if #lines > 0 and options.undo_restore_cmd ~= nil and options.undo_restore_cmd ~= '' and remote_cmd == nil then
        FILES.write_file(file1, funcs.join(lines, '\n') .. '\n')
        table.insert(script_lines, options.undo_restore_cmd .. ' ' .. file1)
    end

    table.insert(script_lines, remote_cmd or (vim.o.shell))
    FILES.write_file(file2, funcs.join(script_lines, '\n'))

    return file2
end

local finish = function()
    core.start_updating_titles()
    EV.trigger_event('UndoFinished')
end

local find_create = function(pane_id, tab_id)
    for _, h in ipairs(funcs.reverse(H.get_history())) do
        if h.tab_id == tab_id and h.to == pane_id then
            return h
        end
    end

    return nil
end

local restore_pane = function(which, buf, rec, opts)
    if opts == nil then
        opts = {}
    end
    local x = create_restore_script(rec)
    local _opts = vim.tbl_extend('keep', opts, {
        command = vim.o.shell .. ' ' .. create_restore_script(rec),
        on_exit = function()
            os.remove(x)
        end
    })
    if which == 'tab' then
        core.open(buf, _opts)
    elseif which == 'split' then
        core.split(_opts)
    elseif which == 'float' then
        F.open_float(_opts)
    end
end

local undo_tab = function(rec)
    EV.single_shot('PaneChanged', function(args)
        core.copy_terminal_properties(rec.term, args[1])
        ERRORS.defer(1, function()
            for k, _ in pairs(rec.tab_vars) do
                TABS.set_var(0, k, rec.tab_vars[k])
            end

            finish()
        end)
    end)
    core.stop_updating_titles()
    local buf
    if rec.term.tab_page ~= 1 then
        vim.api.nvim_command('tabn' .. (rec.term.tab_page - 1))
        buf = core.new_pane_buf('tabnew')
    else
        buf = core.new_pane_buf('0tabnew')
    end
    restore_pane('tab', buf, rec, {cwd = rec.term.cwd, remote_command = R.get_remote_command(rec.term.remote_info)})
end

local undo_split = function(rec)
    local t = funcs.term_by_panel_id(rec.create.from, core.get_terminals())
    if t == nil then
        finish()
        ERRORS.warning("The terminal from which to split could not be found")
        return
    end

    local on_pane_selected = function()
        EV.single_shot('PaneChanged', function(args)
            core.copy_terminal_properties(rec.term, args[1], true)
            ERRORS.defer(1, function()
                local history = H.get_history()
                if #history > 0 then
                    history[#history].to = rec.create.to
                end
                finish()
            end)
        end)
        restore_pane('split', nil, rec, {dir = rec.create.params[1], remote_command = R.get_remote_command(rec.term.remote_info)})
    end
    local c = core.get_current_terminal()
    if (c.buf ~= t.buf) then
        EV.single_shot('PaneChanged', on_pane_selected)
        core.select_pane(t.buf)
    else
        on_pane_selected()
    end
end

local undo_float = function(rec)
    EV.single_shot('FloatOpened', function(args)
        core.copy_terminal_properties(rec.term, args[1])
        finish()
    end)
    core.stop_updating_titles()
    restore_pane('float', nil, rec, {
        group = rec.term.group, win_config = rec.term.win_config, remote_command = R.get_remote_command(rec.term.remote_info),
        cwd = rec.term.cwd
    })
end

vim_cmd('BufUnload', {
    pattern = "*", callback = function(ev)
        buffer_lines[ev.buf .. ""] = vim.api.nvim_buf_get_lines(ev.buf, 0, -1, false)
    end
})

EV.persistent_on('HistoryChanged', function(args)
    local el = args[1]
    if el.operation ~= 'close' or not record_undo or #core.get_terminals() <= 1 then
        return
    end
    local t = core.term_by_buf_id(el.buf)
    local lines = buffer_lines[el.buf .. ""]
    if lines == nil and vim.api.nvim_buf_is_valid(el.buf) then
        lines = vim.api.nvim_buf_get_lines(el.buf, 0, -1, false)
    end
    local create = find_create(el.from, el.tab_id)
    local tab_vars = {}
    if (create and create.operation) == 'create' then
        local tab_id = t.vim_tab_id
        tab_vars = {
            vesper_placeholders = TABS.get_var(tab_id, 'vesper_placeholders'),
            vesper_tab_title_overriden = TABS.get_var(tab_id, 'vesper_tab_title_overriden'),
            vesper_tab_title = TABS.get_var(tab_id, 'vesper_tab_title'),
            float_group = TABS.get_var(tab_id, 'float_group'),
        }
    end
    table.insert(undo_list, {
        term = t,
        is_float = false,
        history = el,
        lines = lines,
        create = create,
        tab_vars = tab_vars,
    })
end)

EV.persistent_on('FloatsHistoryChanged', function(args)
    local el = args[1]
    if el.operation ~= 'close' or not record_undo then
        return
    end
    local t = el.term
    local lines = vim.api.nvim_buf_get_lines(t.buf, 0, -1, false)
    table.insert(undo_list, {
        term = t,
        is_float = true,
        lines = lines,
    })
end)

M.debug = function()
    print("UNDO LIST IS " .. vim.inspect(undo_list))
end

M.undo = function()
    local rec = table.remove(undo_list, #undo_list)
    core.enter_mode('t')
    if rec == nil then
        ERRORS.warning("Nothing to undo")
        return
    end
    rec.term.remote_info = rec.term._remote_info
    if rec.is_float then
        return undo_float(rec)
    elseif (rec and rec.create and rec.create.operation) == 'create' then
        return undo_tab(rec)
    elseif (rec and rec.create and rec.create.operation) == 'split' then
        return undo_split(rec)
    end
end

EV.persistent_on({'LayoutRestoringStarted', 'LayoutPanic'}, function()
    record_undo = false
end)

EV.persistent_on({'LayoutRestored', 'LayoutRestored'}, function()
    record_undo = true
end)

return M
