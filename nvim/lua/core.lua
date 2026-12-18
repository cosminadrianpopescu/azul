local cmd = vim.api.nvim_create_autocmd
local funcs = require('functions')
local ERRORS = require('error_handling')
local FILES = require('files')
local H = require('history')
local TABS = require('tab_vars')
local EV = require('events')
local options = require('options')

local M = {}

--- @type boolean Whether vesper operations are suspended
local is_suspended = false
--- @type boolean Whether user is currently editing input
local is_user_editing = false
--- @type boolean Whether vesper has been started
local is_vesper_started = false

--- @type boolean Whether title updates are enabled
local updating_titles = true
--- @type number Counter for terminal access order
local last_access = 0
--- @type table[] Terminals that closed but need processing
local dead_terminals = {}
--- @type table[] Terminals closed during suspension
local closed_during_suspend = {}

--- @class remote_info
--- @field host string The host
--- @field proto 'tmux'|'vesper'|'zellij'|'dtach'|'abduco' The type of the remote connection
--- @field bin string The binary to be executed
--- @field cmd string The command to be executed
--- @field uid string The UID of the remote connection

--- @class terminals
--- @field is_current boolean If true, it means that this is the current terminal
--- @field cwd string The current working dir
--- @field buf number The corresponding nvim buffer number
--- @field overriding_buf number If the current terminal is being overriden by another buffer, this is the buffer overriding it
--- @field overriding_term_id number The job id of the overriding job
--- @field tab_page number The corresponding neovim tab
--- @field win_id number The current neovim window id
--- @field term_id number The current neovim channel id
--- @field panel_id number The panel assigned number (to be used for session restore)
--- @field tab_id number The tab assigned number (to be used for session restore)
--- @field vesper_win_id string The custom vesper windows id
--- @field win_config table The current neovim window config
--- @field _win_config table The current neovim window config before a full screen
--- @field current_selected_pane boolean If a tab contains more than one embedded pane, this will be true for the currently selected pane
--- @field remote_info remote_info The terminal's info about the remote connection
--- @field group string The float current group, if the terminal is a float
--- @field is_scroll boolean Set to true if a remote pane is in scroll mode

--- @type terminals[] List of all active terminals
local terminals = {}
--- @type number Global tab ID counter
local tab_id = 0
--- @type number Global vesper window ID counter
local vesper_win_id = 0
--- @type table<number, {out: string, err: string}> Channel output buffers
local chan_buffers = {}
--- @type number Global panel ID counter
local panel_id = 0

--- @type table<string, {location: string, buffer: number, lines: string[], autocmd: number}> Active logging sessions
local loggers = {}

--- @type string|nil Current vesper mode
local mode = nil
--- @type table[] Key mappings configuration
local mode_mappings = {}
--- @type string Current workflow type
local workflow = 'vesper'
--- @type string|nil Modifier key
local mod = nil
--- @type number|nil Saved laststatus value
local global_last_status = nil
--- @type boolean Whether to quit when last terminal closes
local quit_on_last = true

--- @type table Local utility functions
local L = {}

--- Exits vesper by stopping all terminal channels
local do_exit = function()
    M.suspend()
    local channels = vim.tbl_filter(function(c) return c.mode == 'terminal' end, vim.api.nvim_list_chans())
    for _, c in ipairs(channels) do
        vim.fn.jobstop(c.id)
    end
    EV.trigger_event('ExitVesper')
end

--- Removes a terminal from the terminals list by buffer ID
--- @param buf number Buffer ID to remove
M.do_remove_term_buf = function(buf)
    terminals = vim.tbl_filter(function(t) return t.buf ~= buf end, terminals)
end

--- Gives the space of a closed embedded pane to its neighbours.
--- @param closed terminals The closed pane (its win_config still holds its last geometry)
--- @return boolean true if the space was redistributed
local fill_closed_pane = function(closed)
    if closed == nil or closed.win_config == nil or funcs.is_float(closed) then
        return false
    end

    local pad = (M.get_border() ~= 'none' and 2) or 0

    local num = function(v)
        if type(v) == 'table' then
            return v[false]
        end
        return v
    end

    -- outer rectangle (including border), end exclusive
    local rect = function(cfg)
        local col, row = num(cfg.col), num(cfg.row)
        return {x1 = col, y1 = row, x2 = col + cfg.width + pad, y2 = row + cfg.height + pad}
    end

    local c = rect(closed.win_config)
    local cw, ch = c.x2 - c.x1, c.y2 - c.y1

    local panes = vim.tbl_filter(function(t)
        return t ~= closed and t.tab_id == closed.tab_id and not funcs.is_float(t)
            and t.win_config ~= nil and t.win_id ~= nil and vim.api.nvim_win_is_valid(t.win_id)
    end, terminals)

    local sides = {
        { -- left neighbours grow to the right
            touches = function(r) return r.x2 == c.x1 end, s1 = 'y1', s2 = 'y2',
            grow = function(cfg) cfg.width = cfg.width + cw end,
        },
        { -- upper neighbours grow down
            touches = function(r) return r.y2 == c.y1 end, s1 = 'x1', s2 = 'x2',
            grow = function(cfg) cfg.height = cfg.height + ch end,
        },
        { -- right neighbours grow to the left
            touches = function(r) return r.x1 == c.x2 end, s1 = 'y1', s2 = 'y2',
            grow = function(cfg) cfg.col = c.x1; cfg.width = cfg.width + cw end,
        },
        { -- lower neighbours grow up
            touches = function(r) return r.y1 == c.y2 end, s1 = 'x1', s2 = 'x2',
            grow = function(cfg) cfg.row = c.y1; cfg.height = cfg.height + ch end,
        },
    }

    for _, side in ipairs(sides) do
        local candidates = {}
        local covered = 0
        local valid = true
        for _, t in ipairs(panes) do
            local r = rect(t.win_config)
            -- touches the edge and overlaps the closed pane along it
            if side.touches(r) and r[side.s1] < c[side.s2] and r[side.s2] > c[side.s1] then
                if r[side.s1] < c[side.s1] or r[side.s2] > c[side.s2] then
                    valid = false -- sticks out past the closed pane; growing it would overlap
                    break
                end
                covered = covered + (r[side.s2] - r[side.s1])
                table.insert(candidates, t)
            end
        end

        if valid and #candidates > 0 and covered == c[side.s2] - c[side.s1] then
            for _, t in ipairs(candidates) do
                local cfg = vim.tbl_extend('force', {}, t.win_config)
                cfg.col, cfg.row = num(cfg.col), num(cfg.row)
                side.grow(cfg)
                vim.api.nvim_win_set_config(t.win_id, {
                    relative = 'editor', row = cfg.row, col = cfg.col,
                    width = cfg.width, height = cfg.height,
                })
                M.refresh_win_config(t)
            end
            return true
        end
    end

    return false
end

--- Removes a terminal buffer and quits if it's the last one
--- @param buf number Buffer ID to remove
local remove_term_buf = function(buf)
    M.do_remove_term_buf(buf)
    if quit_on_last and (#terminals == 0 or #vim.tbl_filter(function(t) return funcs.is_float(t) == false end, terminals) == 0) then
        do_exit()
        vim.api.nvim_command('quitall!')
    end
end

local get_tab_geometry = function()
    local b = M.get_border()
    local border_pad = (b ~= 'none' and 2) or 0
    return {
        width = vim.o.columns - border_pad, height = vim.o.lines - options.cmdheight - border_pad - 1, col = 0, row = 0,
        focusable = true, zindex = 1, border = b, relative = 'editor', style = 'minimal'
    }
end

--- Debug function to inspect internal state
M.debug = function()
    -- print(vim.inspect(vim.tbl_filter(function(t) return funcs.is_float(t) end, M.get_terminals())))
    -- print(vim.inspect(vim.tbl_map(function(m) return m.ls end, vim.tbl_filter(function(x) return x.m == ev end, mode_mappings))))
    -- print("OPTIONS ARE " .. vim.inspect(options))
    -- print("LOGGERS ARE " .. vim.inspect(loggers))
    -- print("EV IS " .. vim.inspect(ev))
    -- print("WIN IS " .. vim.fn.winnr())
    -- print("WIN ID IS " .. vim.fn.win_getid(vim.fn.winnr()))
    -- print("TITLE IS ALREADY" .. vim.b.term_title)
    -- print("JOB ID IS " .. vim.b.terminal_job_id)
    print("MAPPINGS ARE" .. vim.inspect(mode_mappings))
    -- print("MAPPINGS ARE" .. vim.inspect(vim.tbl_filter(function(m) return m.m == 'n' end, mode_mappings)))
    -- print("MODE IS" .. mode)
    -- print("HISTORY IS " .. vim.inspect(history))
end

--- Refreshes window configuration for a terminal
--- @param t terminals Terminal to refresh
M.refresh_win_config = function(t)
    local old_config = t.win_config
    t.win_config = vim.api.nvim_win_get_config(t.win_id)
    M.refresh_tab_page(t)
    if t.win_config['height'] == nil then
        t.win_config.height = vim.api.nvim_win_get_height(t.win_id)
    end
    if t.win_config['width'] == nil then
        t.win_config.width = vim.api.nvim_win_get_width(t.win_id)
    end
    if old_config == nil or old_config.col ~= t.win_config.col or old_config.height ~= t.win_config.height
        or old_config.row ~= t.win_config.row or old_config.width ~= t.win_config.width then
        ERRORS.defer(1, function()
            EV.trigger_event('WinConfigChanged', {t})
        end)
    end
end

--- Refreshes buffer information and optionally window ID
--- @param buf number Buffer number
--- @param with_win_id boolean|nil Whether to refresh window ID (default true)
--- @return terminals|nil Terminal object or nil if not found
M.refresh_buf = function(buf, with_win_id)
    local t = funcs.find(function(t) return funcs.get_real_buffer(t) == buf end, terminals)
    if t == nil then
        return nil
    end
    if with_win_id == nil or with_win_id == true then
        t.win_id = vim.fn.win_getid(vim.fn.bufwinnr(funcs.get_real_buffer(t)))
        M.refresh_win_config(t)
    end
    return t
end

--- Selects the current pane in a tab
--- @param tab_id number The tab ID
M.select_current_pane = function(tab_id)
    local t = funcs.find(function(t) return t.current_selected_pane end, L.terms_by_tab_id(tab_id))
    if t == nil then
        t = L.terms_by_tab_id(tab_id)[1]
        for _, t2 in ipairs(L.terms_by_tab_id(tab_id)) do
            local v1 = (t.last_access ~= nil and t.last_access) or 0
            local v2 = (t2.last_access ~= nil and t2.last_access) or 0
            if v1 > v2 then
                t = t2
            end
        end
    end
    if t == nil then
        return
    end
    vim.api.nvim_command(vim.fn.bufwinnr(t.buf) .. "wincmd w")
end

--- Sets the current selected panel for a tab
--- @param tab_id number The tab ID
local set_current_panel = function(tab_id)
    for _, t in ipairs(L.terms_by_tab_id(tab_id)) do
        t.current_selected_pane = false
    end

    local t = M.get_current_terminal()
    if t == nil then
        return
    end
    t.current_selected_pane = true
end

--- Returns the current selected terminal
---
---@return terminals|nil
M.get_current_terminal = function()
    return funcs.find(function(t) return t.is_current end, terminals)
end

local OnEnter = function(ev)
    if is_suspended then
        return
    end
    if #dead_terminals > 0 then
        for _, dt in ipairs(dead_terminals) do
            dt.callback({buf = dt.term.buf})
        end
        dead_terminals = {}
    end
    local crt = M.refresh_buf(ev.buf)
    if crt == nil then
        return
    end

    crt.last_access = last_access
    last_access = last_access + 1

    local is_current_terminal = (M.get_current_terminal() and M.get_current_terminal().buf) or nil
    local old = funcs.find(function(t) return t.is_current end, M.get_terminals())

    for _, b in ipairs(vim.api.nvim_list_bufs()) do
        vim.api.nvim_set_option_value('buflisted', false, {buf = b})
    end

    for _, t in ipairs(terminals) do
        vim.api.nvim_set_option_value('buflisted', t.win_id == crt.win_id, {buf = t.buf})
        t.is_current = funcs.get_real_buffer(t) == ev.buf
        if t.is_current and funcs.get_real_buffer(t) ~= is_current_terminal then
            EV.trigger_event('PaneChanged', {t, old})
        end
        if t.is_current and options.auto_start_logging and not L.is_logging_started(t.buf) then
            M.start_logging(os.tmpname())
        end
    end
end

local on_chan_input = function(callback, which, chan_id, data)
    local t = funcs.find(function(x) return x.term_id == chan_id end, terminals)
    if t == nil then
        return
    end

    if chan_buffers[t.term_id] == nil then
        chan_buffers[t.term_id] = {out = "", err = ""}
    end

    local b = chan_buffers[t.term_id]

    for _, s in ipairs(data) do
        for c in s:gmatch(".") do
            if c == "\r" or c == "\n" then
                callback(which, b[which], t)
                b[which] = ''
            else
                b[which] = b[which] .. c
            end
        end
    end
end

--- @class open_options
--- @field cwd? string The current working directory of the new terminal
--- @field env? table A list of key/values to represent the environment variables to be set fo the new terminal
--- @field callback? function If set, then the callback will be called everytime for a new line in the terminal
--- @field remote_command? string If set, then open the tab remotely by using the command indicated
--- @field command? string If set, the terminal will be opened running the indicated command
--- @field on_exit? function If set the callback to be called when the pane finishes running

--- Opens a new terminal in the current window
---
---@param buf number The buffer in which to open the terminal
---@param opts open_options The options for the terminal to open
M.open = function(buf, opts)
    local current = M.get_current_terminal()
    if opts == nil then
        opts = {}
    end
    local do_on_enter = buf == nil
    local _buf = buf
    if M.term_by_buf_id(vim.fn.bufnr('%')) ~= nil and _buf == nil then
        _buf = M.new_pane_buf('$tabnew')
    elseif _buf == nil then
        _buf = M.new_pane_buf()
    end
    local environment = require('environment').get_environment()
    environment['VIM'] = ''
    environment['VIMRUNTIME'] = ''
    environment['VESPER_PANEL_ID'] = panel_id
    local cwd = opts.cwd or (current ~= nil and current.cwd) or vim.fn.getcwd()
    if not FILES.dir_exists(cwd) then
        cwd = ''
    end
    ERRORS.try_execute(function()
        vim.api.nvim_command("silent lcd " .. cwd)
    end, function(_, _)
        cwd = ''
    end)
    local _opts = {
        cwd = cwd,
        env = environment,
        on_exit = opts.on_exit
    }

    if opts.callback ~= nil then
        _opts['on_stdout'] = function(chan, data, _)
            on_chan_input(opts.callback, 'out', chan, data)
        end
        _opts['on_stderr'] = function(chan, data, _)
            on_chan_input(opts.callback, 'err', chan, data)
        end
    end

    local do_open = function()
        local cmd = (opts.remote_command == nil and opts.command or {vim.o.shell}) or opts.remote_command
        if not is_vesper_started and opts.remote_command == nil then
            ERRORS.try_execute(function()
                vim.fn.termopen(cmd, _opts)
            end, ERRORS.panic_handler, 'There seem to be an issue initializing the first terminal. Check your shell setting in your config.ini')
        else
            vim.fn.termopen(cmd, _opts)
        end
        if do_on_enter then
            OnEnter({buf = _buf})
        end
    end
    vim.api.nvim_buf_call(_buf, do_open)
end

local OnTermClose = function(ev)
    if is_suspended then
        table.insert(closed_during_suspend, ev)
        return
    end
    local t = funcs.find(function(t) return t.buf == ev.buf end, terminals)
    if t == nil then
        return
    end
    if t.remote_info ~= nil then
        EV.trigger_event('RemoteDisconnected', {t})
        ERRORS.defer(1, function()
            M.refresh_buf(t.buf, false)
        end)
        return
    end
    H.add_to_history(M.term_by_buf_id(ev.buf), "close", nil, t.tab_id)
    remove_term_buf(ev.buf)

    if not funcs.is_float(t) then
        fill_closed_pane(t)
    end

    if #terminals == 0 then
        return
    end

    local tab_is_empty = function(tab_id)
        return funcs.find(function(t2)
            return t2.tab_id == tab_id and not funcs.is_float(t2)
        end, terminals) == nil
    end

    if t ~= nil then
        if funcs.find(function(t2) return t2.win_id == t.win_id end, terminals) == nil then
            funcs.safe_close_window(t.win_id)
            if not funcs.is_float(t) and tab_is_empty(t.tab_id) then
                for _, id in ipairs(vim.api.nvim_tabpage_list_wins(t.vim_tab_id)) do
                    funcs.safe_close_window(id)
                end
            end
            -- local tab_id = vim.api.nvim_list_tabpages()[t.tab_page]
            -- if funcs.find(function(t2) return not t2.vim_tab_id == tab_id end, terminals) == nil then
            --   vim.fn.win_getid(vim.fn.bufwinnr(funcs.get_real_buffer(t)))
            --   funcs.safe_close_window(vim.fn.win_getid())
            -- end
        else
            vim.api.nvim_command('bnext')
        end
    end
    if vim.api.nvim_buf_is_valid(ev.buf) then
        vim.api.nvim_buf_delete(ev.buf, {force = true})
    end
    EV.trigger_event("PaneClosed", {t})
    ERRORS.defer(1, function()
        if not funcs.are_floats_hidden(funcs.current_float_group(), terminals) then
            return
        end
        M.select_current_pane(TABS.get_var(0, 'vesper_tab_id'))
        -- ev.buf = vim.fn.bufnr()
        -- OnEnter(ev)
    end)
end

--- Refreshes tab page information for a terminal
--- @param t terminals Terminal to refresh
M.refresh_tab_page = function(t)
    if funcs.is_float(t) then
        return
    end
    if not vim.api.nvim_win_is_valid(t.win_id) then
        ERRORS.warning("There is an invalid window: " .. t.win_id)
        OnTermClose({buf = t.buf})
        return
    end
    t.tab_page = vim.api.nvim_tabpage_get_number(vim.api.nvim_win_get_tabpage(t.win_id))
    t.vim_tab_id = vim.api.nvim_list_tabpages()[t.tab_page]
end

local try_recover_layout = function()
    if is_suspended then
        return
    end
    -- Step 1: Remove terminals without valid channels that are not remote
    terminals = vim.tbl_filter(function(t)
        local has_valid_channel = t.term_id ~= nil and vim.api.nvim_get_chan_info(t.term_id).id ~= nil
        local is_remote = t.remote_info ~= nil
        return has_valid_channel or is_remote
    end, terminals)

    -- Step 2: Check if any remaining terminals have invalid buffers or windows
    local layout_panic = false
    for _, t in pairs(terminals) do
        local buf = funcs.get_real_buffer(t)
        if not vim.api.nvim_buf_is_valid(buf) or (t.win_id ~= nil and not vim.api.nvim_win_is_valid(t.win_id)) then
            layout_panic = true
            break
        end
    end

    if layout_panic then
        EV.trigger_event('LayoutPanic')
    end
end

--- Enters a custom mode. Use this function for changing custom modes
--- @param new_mode 'p'|'r'|'s'|'m'|'T'|'n'|'t'|'v'|'P'|'M'|'a'
M.enter_mode = function(new_mode)
    if is_suspended then
        return
    end
    local accepted_mode = new_mode == 'n' or new_mode == 'a' or new_mode == 't' or new_mode == 'i' or new_mode == 'c'
    if workflow == 'tmux' then
        accepted_mode = accepted_mode or new_mode == 'M'
    end
    if (workflow == 'tmux' or workflow == 'emacs') and not accepted_mode then
        ERRORS.warning('Modes are not available for ' .. workflow .. ' workflow')
        return
    end
    local old_mode = mode
    if mode == 'P' then
        if options.hide_in_passthrough then
            vim.o.laststatus = global_last_status
        end
    end
    mode = new_mode
    if mode == 'P' then
        ERRORS.defer(1, function()
            if options.hide_in_passthrough then
                global_last_status = vim.o.laststatus
                vim.o.laststatus = 0
            end
        end)
    end
    if old_mode ~= new_mode then
        EV.trigger_event('ModeChanged', {old_mode, new_mode})
    end
end

cmd({'VimResized'}, {
    pattern = "*", callback = function()
        if funcs.is_marionette() then
            return
        end
        for _, t in ipairs(terminals) do
            if not funcs.is_float(t) then
                local geometry = get_tab_geometry()
                local config = vim.tbl_extend('keep', geometry, t.win_config)
                vim.api.nvim_win_set_config(t.win_id, config)
            end
        end
    end
})

cmd({'UIEnter'}, {
    pattern = "*", callback = function()
        ERRORS.try_execute(function()
            if not is_vesper_started then
                return
            end
            EV.trigger_event('VesperConnected')
        end, try_recover_layout)
    end
})

cmd({'TabNew', 'VimEnter'}, {
    pattern = "*", callback = function()
        ERRORS.try_execute(function()
            TABS.set_var(0, 'vesper_tab_id', tab_id)
            tab_id = tab_id + 1
        end, try_recover_layout)
    end
})

local get_tab_title = function(t)
    local overriden_title = TABS.get_var(t, 'vesper_tab_title_overriden')
    return overriden_title or options.tab_title
end

local get_default_placeholders = function(t)
    local vesper_win_id = (t and t.vesper_win_id) or ''
    local vesper_cmd = (t and t.vesper_cmd) or ''
    local term_title = ''
    if t ~= nil then
        term_title = funcs.safe_get_buf_var(t.buf, 'term_title') or ''
    end

    if type(term_title) ~= 'string' then
        term_title = term_title[1][1]
    end

    return {
        term_title = term_title,
        vesper_win_id = vesper_win_id,
        vesper_cmd = vesper_cmd,
        vesper_cmd_or_win_id = (vesper_cmd ~= '' and vesper_cmd ~= nil and vesper_cmd) or vesper_win_id,
        cwd = (t and t.cwd),
    }
end

local update_title_for_tabs = function(i, tab_pages, when_finished, me)
    if i > #tab_pages then
        when_finished()
        return
    end
    local current_tab_page = vim.fn.tabpagenr()
    local t = tab_pages[i]
    local tab_placeholders = TABS.get_var(t, 'vesper_placeholders')
    local current_pane = funcs.find(function(t) return t.tab_page == i and t.current_selected_pane end, M.get_terminals())
    local default_placeholders = get_default_placeholders(current_pane)
    local placeholders = vim.tbl_extend(
        'keep', {
            tab_n = i, is_current = (i == current_tab_page and '*') or '',
        },
        default_placeholders, tab_placeholders or {}
    )
    M.parse_custom_title(
        get_tab_title(t),
        placeholders,
        'for tab ' .. i,
        function(title, placeholders)
            local trigger = false
            if TABS.get_var(t, 'vesper_tab_title') ~= title then
                trigger = true
            end
            TABS.set_var(t, 'vesper_placeholders', placeholders)
            TABS.set_var(t, 'vesper_tab_title', title)
            if trigger then
                EV.trigger_event('TabTitleChanged', {t, title})
            end
            me(i + 1, tab_pages, when_finished, me)
        end
    )
end

local update_title_for_panes = function(i, floats, when_finished, me)
    if i > #floats then
        when_finished()
        return
    end
    local f = floats[i]
    local float_placeholders = f.vesper_placeholders
    local default_placeholders = get_default_placeholders(f)
    local placeholders = vim.tbl_extend(
        'keep', default_placeholders, float_placeholders or {}
    )
    M.parse_custom_title(
        funcs.get_float_title(f),
        placeholders,
        'for pane with ' .. placeholders.term_title,
        function(title, placeholders)
            local trigger = false
            if f.win_config.title ~= title then
                trigger = true
            end
            f.vesper_placeholders = placeholders
            f.win_config.title = title
            if f.win_id ~= nil then
                vim.api.nvim_win_set_config(f.win_id, f.win_config)
            end
            if trigger then
                EV.trigger_event('FloatTitleChanged', {f})
            end
            me(i + 1, floats, when_finished, me)
        end
    )
end

M.update_titles = function(callback)
    if updating_titles or not is_vesper_started or funcs.is_marionette() then
        return
    end

    local finished = function()
        updating_titles = false
        if callback ~= nil then
            callback()
        end
    end
    updating_titles = true
    update_title_for_tabs(1, vim.api.nvim_list_tabpages(), function()
        update_title_for_panes(1, terminals, finished, update_title_for_panes)
    end, update_title_for_tabs)
end

cmd({"VimLeave"},{
    desc = "launch ExitVesper event",
    callback = do_exit,
})

cmd({'TabNew', 'TermClose', 'TabEnter'}, {
    pattern= '*', callback = function()
        ERRORS.try_execute(function()
            ERRORS.defer(1, function()
                M.update_titles()
            end)
        end, try_recover_layout)
    end
})

cmd('TermOpen',{
    pattern = "*", callback = function(ev)
        ERRORS.try_execute(function()
            if not is_vesper_started then
                is_vesper_started = true
                ERRORS.defer(1, function()
                    EV.trigger_event('VesperStarted')
                end)
            end
            if is_suspended or #vim.tbl_filter(function(x) return x.term_id == vim.b.terminal_job_id end, terminals) > 0 then
                return
            end
            local new_terminal = {
                is_current = false,
                buf = ev.buf,
                win_id = vim.fn.win_getid(vim.fn.winnr()),
                term_id = vim.b.terminal_job_id,
                tab_id = TABS.get_var(0, 'vesper_tab_id'),
                panel_id = panel_id,
                vesper_win_id = vesper_win_id,
            }
            table.insert(terminals, new_terminal)
            EV.trigger_event('TerminalAdded', {new_terminal})
            OnEnter(ev)
            local history = H.get_history()
            if #history > 0 and history[#history].to == -1 then
                history[#history].to = panel_id
            else
                local t = M.term_by_buf_id(ev.buf)
                if t and not funcs.is_float(t) then
                    H.add_to_history(M.term_by_buf_id(ev.buf), "create", {}, t.tab_id)
                end
            end
            panel_id = panel_id + 1
            vesper_win_id = vesper_win_id + 1
        end, try_recover_layout)
    end
})

cmd({'TabClosed'}, {
    pattern = '*', callback = function(ev)
        ERRORS.try_execute(function()
            local t = M.term_by_buf_id(ev.buf)
            if t == nil then
                return
            end
            vim.fn.jobstop(t.term_id)
            table.insert(dead_terminals, {callback = OnTermClose, term = t})
        end, try_recover_layout)
    end
})

cmd('TermClose', {
    pattern = "*", callback = function(ev)
        ERRORS.try_execute(function()
            OnTermClose(ev)
        end, try_recover_layout)
    end
})

cmd('TermEnter', {
    pattern = "*", callback = function(ev)
        ERRORS.try_execute(function()
            OnEnter(ev)
        end, try_recover_layout)
    end
})

EV.persistent_on('UserInputPrompt', function()
    is_user_editing = true
end)

EV.persistent_on('UserInput', function()
    is_user_editing = false
end)

cmd({'FileType', 'BufEnter'}, {
    pattern = "*", callback = function()
        ERRORS.defer(1, function()
            is_user_editing = vim.o.filetype == 'TelescopePrompt'
        end)
    end
})

cmd({'TabEnter', 'WinResized', 'VimResized'}, {
    pattern = "*", callback = function()
        ERRORS.try_execute(function()
            ERRORS.defer(1, function()
                vim.o.cmdheight = 0
            end)
        end, try_recover_layout)
    end
})

cmd({'TabLeave'}, {
    pattern = "*", callback = function()
        ERRORS.try_execute(function()
            if is_suspended then
                return
            end
            TABS.set_var(0, 'current_buffer', vim.fn.bufnr())
        end, try_recover_layout)
    end
})

cmd({'WinEnter'}, {
    pattern = "*", callback = function(ev)
        ERRORS.try_execute(function()
            if is_suspended or is_user_editing then
                return
            end

            ERRORS.defer(1, function()
                if vim.api.nvim_win_get_config(0).relative == '' and vim.o.filetype ~= 'VesperRemoteTerm' then
                    vim.cmd('wincmd w')
                    return
                end

                ev.buf = vim.fn.bufnr('%')
                local buftype = vim.api.nvim_get_option_value('buftype', {buf = ev.buf})
                local filetype = vim.api.nvim_get_option_value('filetype', {buf = ev.buf})
                if buftype == 'terminal' or filetype == 'VesperRemoteTerm' then
                    OnEnter(ev)
                end
            end)
        end, try_recover_layout)
    end
})

cmd({'BufLeave', 'BufEnter'}, {
    pattern = {'*'}, callback = function(ev)
        ERRORS.try_execute(function()
            local t = M.term_by_buf_id(ev.buf)
            if t == nil then
                return
            end
            if funcs.remote_state(t) == 'disconnected' then
                EV.trigger_event((ev.event == 'BufLeave' and 'LeaveDisconnectedPane') or 'EnterDisconnectedPane', {t})
            end
        end, try_recover_layout)
    end
})

cmd({'ModeChanged'}, {
    pattern = {'*'}, callback = function(ev)
        ERRORS.try_execute(function()
            if is_suspended then
                return
            end
            local to = string.gsub(ev.match, '^[^:]+:(.*)', '%1'):sub(1, 1)
            local from = string.gsub(ev.match, '^([^:]+):.*', '%1'):sub(1, 1)
            if funcs.remote_state(M.get_current_terminal()) == 'disconnected' and not is_user_editing then
                -- Block insert or visual mode for a disconnected buffer
                if to == 'i' or to == 'v' then
                    ERRORS.defer(1, function()
                        vim.api.nvim_command('stopinsert')
                    end)

                    return
                end
            end
            if to ~= from and mode ~= 'P' then
                local t = M.get_current_terminal()
                if not is_user_editing and (t == nil or funcs.remote_state(t) ~= 'disconnected') then
                    M.enter_mode(to)
                end
            end
        end, try_recover_layout)
    end
})

--- Feeds keys to neovim
--- @param what string The keys to feed
--- @param mode string The mode in which to feed the keys
M.feedkeys = function(what, mode)
    local codes = vim.api.nvim_replace_termcodes(what, true, false, true)
    vim.api.nvim_feedkeys(codes, mode, false)
end

L.is_vim_mode = function(m)
    return (m:match("^[nvxoitc]") and true) or false
end

L.get_real_mode = function(m)
    return (L.is_vim_mode(m) and m) or (workflow == 'vesper' and options.auto_scroll == true and 'n') or 't'
end

local do_set_key_map = function(map_mode, ls, rs, options)
    local map = funcs.find(function(m)
        return m.m == map_mode and funcs.compare_shortcuts(m.ls, ls)
    end, mode_mappings)
    local _mode = L.get_real_mode(map_mode)
    if map == nil then
        table.insert(mode_mappings, {
            m = map_mode, ls = ls, rs = rs, options = options, real_mode = _mode, action = options.action
        })
    else
        map.m = map_mode
        map.ls = ls
        map.rs = rs
        map.options = options
        map.real_mode = _mode
        map.action = options.action
    end
end

--- Removes a key mapping
--- @param m string The mode
--- @param ls string The left side of the mapping
M.remove_key_map = function(m, ls)
    mode_mappings = vim.tbl_filter(function(_m) return _m.m ~= m or not funcs.compare_shortcuts(_m.ls, ls) end, mode_mappings)
end

--- Sets a new keymap
--- Sets a new keymap
--- @param mode string|table The mode for which to set the shortcut
--- @param ls string The left side of the mapping
--- @param rs string the right side of the mapping
--- @param options table the options of the mapping
--- @see vim.api.nvim_set_keymap
M.set_key_map = function(mode, ls, rs, options)
    local modes = mode
    if type(mode) == "string" then
        modes = {mode}
    end

    for _, m in ipairs(modes) do
        do_set_key_map(m, ls, rs, options)
    end
end

--- Returns the list of all active terminals
---@return table terminals
M.get_terminals = function()
    return terminals
end

--- Selects a pane by buffer ID
--- @param buf number Buffer ID to select
M.select_pane = function(buf)
    vim.api.nvim_command(vim.fn.bufwinnr(buf) .. "wincmd w")
end

local get_row_or_col = function(t, check)
    if t == nil then
        return nil
    end
    local result = t.win_config[check]
    if type(result) ~= 'number' then
        return t.win_config[check][false]
    end

    return result
end

--- Selects the next pane in the given direction
--- @param dir string Direction (left, right, up, down)
--- @param group string|nil Float group
M.select_next_pane = function(dir, group)
    -- if funcs.are_floats_hidden(group, terminals) then
    --     local which = (dir == "left" and 'h') or (dir == 'right' and 'l') or (dir == 'up' and 'k') or (dir == 'down' and 'j') or ''
    --     ERRORS.defer(1, function()
    --         vim.api.nvim_command('wincmd ' .. which)
    --         ERRORS.defer(1, function()
    --             M.update_titles()
    --         end)
    --     end)
    --     return
    -- end

    local crt = M.get_current_terminal()
    local found = nil

    local check1 = ((dir == "left" or dir == "right") and 'col') or 'row'
    local check2 = (check1 == 'col' and 'row') or 'col'
    local factor = ((dir == "left" or dir == "up") and 1) or -1
    local c1 = get_row_or_col(crt, check1) * factor
    local c2 = get_row_or_col(crt, check2)
    local terms
    if funcs.are_floats_hidden(group, terminals) then
        terms = vim.tbl_filter(function(t) return t.tab_id == crt.tab_id and not funcs.is_float(t) and t.win_id ~= nil end, terminals)
    else
        terms = vim.tbl_filter(function(t) return t ~= crt and funcs.is_float(t) and t.win_id ~= nil end, terminals)
    end
    for _, t in ipairs(terms) do
        local t1 = get_row_or_col(t, check1) * factor
        local t2 = get_row_or_col(t, check2)
        if found == nil and t1 >= c1 then
            goto continue
        end
        local f1 = get_row_or_col(found, check1)
        if f1 ~= nil then
            f1 = f1 * factor
        end
        local f2 = get_row_or_col(found, check2)
        if found == nil or (t1 < c1 and (t1 > f1 or (t1 == f1 and math.abs(t2 - c2) < math.abs(f2 - c2)))) then
            found = t
        end
        ::continue::
    end

    if found == nil then
        return
    end

    ERRORS.defer(1, function()
        M.select_pane(funcs.get_real_buffer(found))
        ERRORS.defer(1, function()
            M.update_titles()
        end)
    end)
end

--- Returns the current mode
--- @return string Current mode
M.current_mode = function()
    local t = M.get_current_terminal()
    if t ~= nil and (mode == 'i' or mode == 'n' or mode == 'a') and funcs.remote_state(t) == 'disconnected' then
        return 't'
    end
    return mode
end

--- Sends data to a buffer's terminal
--- @param buf number Buffer ID
--- @param data string Data to send
--- @param escape boolean Whether to escape the data
M.send_to_buf = function(buf, data, escape)
    local t = funcs.find(function(t) return t.buf == buf end, terminals)
    if t == nil then
        return
    end

    local _data = data
    if escape then
        _data = vim.api.nvim_replace_termcodes(data, true, false, true)
    end
    vim.api.nvim_chan_send(t.term_id, _data)
end

--- Sends data to the current terminal
--- @param data string Data to send
--- @param escape boolean Whether to escape the data
M.send_to_current = function(data, escape)
    local t = M.get_current_terminal()
    M.send_to_buf(t.buf, data, escape)
end

M.new_pane_buf = function(cmd, geometry)
    if cmd ~= nil then
        vim.api.nvim_command(cmd)
    end
    if geometry == nil then
        geometry = get_tab_geometry()
    end
    local config = vim.tbl_extend('keep', geometry, {title = '...'})
    local buf = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_open_win(buf, true, config)
    vim.bo[buf].filetype = 'vesper_terminal'
    return buf
end


--- Creates a split window
--- @param t terminals Terminal context
--- @param dir string Direction (left, right, up, down)
M.create_split = function(t, dir)
    local g = vim.tbl_extend('keep', {}, t.win_config)
    local new_g = {}

    local pad = (M.get_border() ~= 'none' and 2) or 0

    if dir == 'left' or dir == 'right' then
        g.width = math.ceil((g.width - pad) / 2)
        if pad ~= 0 then
            g.width = g.width - 1
        end
        new_g.width = t.win_config.width - g.width - pad
        new_g.height = g.height
        if dir == 'right' then
            new_g.col = g.col + g.width + pad
        else
            new_g.col = g.col
            g.col = new_g.col + new_g.width + pad
        end
        new_g.row = g.row
    else
        g.height = math.ceil(g.height / 2)
        if pad ~= 0 then
            g.height = g.height - 1
        end
        new_g.height = t.win_config.height - g.height - pad
        new_g.width = g.width
        if dir == 'down' then
            new_g.row = g.row + g.height + pad
        else
            new_g.row = g.row
            g.row = new_g.row + new_g.height + pad
        end
        new_g.col = g.col
    end

    t.win_config = vim.tbl_extend('keep', g, t.win_config)
    return vim.tbl_extend('keep', new_g, get_tab_geometry())
end

--- @class split_options
--- @field dir string Direction (left, right, up, down)
--- @field remote_command string|nil Remote command to execute
--- @field cwd string|nil Current working directory
--- @field command string If set, the command to open in the new split
---
--- Splits the current pane in the given direction
--- @param opts split_options If set, the command to open in the new split
M.split = function(opts)
    if opts == nil then
        opts = {}
    end
    local t = M.get_current_terminal()
    if funcs.is_float(t) then
        ERRORS.warning("You can only split an embeded pane")
        return
    end
    H.add_to_history(M.term_by_buf_id(vim.fn.bufnr("%")), "split", {opts.dir}, t.tab_id)
    local new_g = M.create_split(t, opts.dir)
    local buf = M.new_pane_buf(nil, new_g)
    M.open(buf, {remote_command = opts.remote_command, cwd = opts.cwd or vim.fn.getcwd(), command = opts.command})
    ERRORS.defer(1, function()
        M.update_titles()
    end)
end

--- Redraws the terminal
M.redraw = function()
    local lines = vim.o.lines
    vim.api.nvim_command('set lines=' .. (lines - 1))
    ERRORS.defer(100, function()
        vim.api.nvim_command('set lines=' .. lines)
    end)
end

--- Sets the workflow and modifier
--- @param w string Workflow type
--- @param m string|nil Modifier key
M.set_workflow = function(w, m)
    mod = m or '<C-s>'
    workflow = w
end

--- Suspends vesper operations
M.suspend = function()
    is_suspended = true
end

--- Resumes vesper operations
M.resume = function()
    is_suspended = false
    for _, ev in ipairs(closed_during_suspend) do
        OnTermClose(ev)
    end
    closed_during_suspend = {}
end

--- Resizes a pane in the given direction
--- @param direction string Direction to resize (left, right, up, down)
M.resize = function(direction)
    local t = M.get_current_terminal()
    if not is_suspended then
        H.add_to_history(M.term_by_buf_id(vim.fn.bufnr('%')), "resize", {direction}, t.tab_id)
    end
    local args = {
        left = 'vert res -5',
        right = 'vert res +5',
        up = 'res -5',
        down = 'res +5',
    }
    vim.api.nvim_command(args[direction])
    M.refresh_win_config(t)
    EV.trigger_event('PaneResized', {t, direction})
end

--- Disconnects the current session.
M.disconnect = function()
    vim.api.nvim_command('detach')
end

--- Returns a terminal by buffer ID
--- @param id number Buffer ID
--- @return terminals|nil
M.term_by_buf_id = function(id)
    return funcs.find(function(t) return t.buf == 1 * id end, terminals)
end

L.terms_by_tab_id = function(id)
    return vim.tbl_filter(function(x) return x.tab_id == id end, M.get_terminals())
end

--- Sets a custom window ID for the current terminal
--- @param id string The window ID to set
M.set_win_id = function(id)
    local t = M.term_by_buf_id(vim.fn.bufnr('%'))
    t.vesper_win_id = id
    M.update_titles()
    EV.trigger_event('WinIdSet', {id})
end

--- Sets a tab variable
--- @param key string Variable key
--- @param value any Variable value
M.set_tab_variable = function(key, value)
    vim.t[key] = value
end

--- Sets a command for the current terminal
--- @param cmd string The command to set
M.set_cmd = function(cmd)
    local t = M.term_by_buf_id(vim.fn.bufnr('%'))
    t.vesper_cmd = cmd
    M.update_titles()
    EV.trigger_event('CommandSet', {cmd})
end

--- Returns the current workflow
--- @return string Current workflow
M.get_current_workflow = function()
    return workflow
end

--- Pastes from clipboard to current terminal
M.paste_from_clipboard = function()
    M.send_to_current(vim.fn.getreg("+"))
end

local snapshot = function(buf)
    local t = M.term_by_buf_id(buf)
    local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    local height = vim.fn.winheight(t.win_id)
    if #lines <= height then
        return {}
    end
    local length = #lines - height

    while #lines > length do
        table.remove(lines, #lines)
    end

    return lines
end

local snapshot_equals = function(new_lines, existing_lines)
    local i = 1
    while i <= #new_lines do
        if new_lines[i] ~= existing_lines[i] then
            return false
        end
        i = i + 1
    end

    return true
end

local function diff(new_lines, existing_lines)
    if snapshot_equals(new_lines, existing_lines) then
        local result = {}
        local j = #new_lines + 1
        while j <= #existing_lines do
            table.insert(result, existing_lines[j])
            j = j + 1
        end

        return result
    end

    if #new_lines == 0 then
        return existing_lines
    end

    table.remove(new_lines, 0)
    return diff(new_lines, existing_lines)
end

L.is_logging_started = function(buf)
    return loggers[buf .. ''] ~= nil
end

local append_log = function(buf)
    if not L.is_logging_started(buf) then
        return
    end
    local logger = loggers[buf .. '']
    local lines = snapshot(buf)
    if #lines == 0 then
        return
    end
    local to_write = diff(logger.lines, lines)
    logger.lines = lines
    if #to_write == 0 then
        return
    end
    local where = logger.location
    local f = io.open(where, 'a+')
    if f == nil then
        return
    end
    for _, line in ipairs(to_write) do
        f:write(line .. "\n")
    end
    f:close()

end

--- Starts logging the current terminal scrollback buffer
--- @param where string File path to log to
M.start_logging = function(where)
    local t = M.get_current_terminal()
    if t == nil then
        return
    end
    local id = cmd({'TextChangedT'}, {
        buffer = t.buf, callback = function(ev)
            append_log(ev.buf)
        end
    })
    loggers[t.buf .. ''] = {
        location = where,
        buffer = t.buf,
        lines = snapshot(t.buf),
        autocmd = id,
    }
end

--- Stops logging the current terminal
M.stop_logging = function()
    local t = M.get_current_terminal()
    if t == nil or not L.is_logging_started(t.buf) then
        return
    end

    vim.api.nvim_del_autocmd(loggers[t.buf .. ''].autocmd)
    loggers[t.buf .. ''] = nil
end

--- Rotates the current panel
M.rotate_panel = function()
    local t = M.get_current_terminal()
    if not is_suspended then
        H.add_to_history(M.term_by_buf_id(vim.fn.bufnr("%")), "rotate_panel", nil, t.tab_id)
    end
    vim.api.nvim_command('wincmd x')
end

--- Returns all mode mappings
--- @return table[] Mode mappings
M.get_mode_mappings = function()
    if is_suspended then
        return {}
    end
    return mode_mappings
end

--- Prompts user for input
--- @param opts table Input options
--- @param callback function Callback function
--- @param force boolean|nil Force callback even if input is empty
M.user_input = function(opts, callback, force)
    vim.ui.input(opts, function(input)
        if (input ~= nil and input ~= '') or force then
            callback(input)
        end
    end)
end

--- Prompts user to select a file
--- @param callback function Callback function with selected file
M.get_file = function(callback)
    M.user_input({title = "Select a file:", completion = "file"}, callback);
end

L.get_all_vars = function(vars, idx, placeholders, resulted_placeholders, prompt_ctx, when_finished)
    if idx > #vars then
        when_finished()
        return
    end

    local advance = function()
        L.get_all_vars(vars, idx + 1, placeholders, resulted_placeholders, prompt_ctx, when_finished)
    end

    local which = vars[idx]
    if placeholders[which] ~= nil then
        resulted_placeholders[which] = placeholders[which]
        advance()
    else
        M.user_input({title = 'Value for ' .. which .. ' (' .. prompt_ctx .. ')'}, function(response)
            resulted_placeholders[which] = (response == nil and '_') or response
            advance()
        end, true)
    end

end

local replace_placeholder = function(placeholders, which, where)
    if placeholders[which] == nil then
        return where
    end

    return where:gsub(':' .. which .. ':', placeholders[which])
end

--- Parses custom title with placeholders
--- @param title string Title template
--- @param placeholders table Placeholder values
--- @param prompt_ctx string Context for prompts
--- @param callback function Callback with parsed title
M.parse_custom_title = function(title, placeholders, prompt_ctx, callback)
    local result = title or ''
    local p = ':([a-z_%-A-Z]+):'
    local vars = {}
    for m in result:gmatch(p) do
        if not vim.tbl_contains(vars, m) then
            table.insert(vars, m)
        end
    end

    local _placeholders = {}
    L.get_all_vars(vars, 1, placeholders, _placeholders, prompt_ctx, function()
        for p, _ in pairs(_placeholders) do
            result = replace_placeholder(_placeholders, p, result)
        end
        callback(result, _placeholders)
    end)
end

--- Renames a tab
--- @param tab number Tab number to rename
M.rename_tab = function(tab)
    local tab_id = vim.api.nvim_list_tabpages()[tab]
    local def = get_tab_title(tab)
    M.user_input({title = "Tab new name: ", default = def}, function(result)
        if result == '' then
            TABS.del_var(tab_id, 'vesper_tab_title_overriden')
        elseif result ~= nil then
            TABS.del_var(tab_id, 'vesper_placeholders')
            TABS.set_var(tab_id, 'vesper_tab_title_overriden', result)
        end
        M.update_titles()
    end, true)
end

--- Renames the current tab
M.rename_current_tab = function()
    M.rename_tab(vim.fn.tabpagenr())
end

--- Overrides a terminal with a custom command
--- @param t terminals Terminal to override
--- @param cmd string|table Command to execute
--- @param on_finish function|nil Callback when finished
--- @return number Job ID
M.override_terminal = function(t, cmd, on_finish)
    if t.overriding_buf ~= nil then
        ERRORS.throw('The current terminal is already overriden')
    end
    M.suspend()
    local buf = vim.api.nvim_create_buf(false, true)
    t.overriding_buf = buf
    vim.api.nvim_set_option_value('filetype', 'vesper_override', {buf = buf})
    vim.api.nvim_win_set_buf(t.win_id, buf)
    local on_exit = function()
        M.suspend()
        t.overriding_buf = nil
        vim.api.nvim_win_set_buf(t.win_id, t.buf)
        ERRORS.defer(10, function()
            M.resume()
            M.refresh_buf(t.buf)
            if on_finish ~= nil then
                on_finish()
            end
        end)
    end
    local opts = {
        cdw = vim.fn.getcwd(),
        on_exit = on_exit,
        env = require('environment').get_environment(),
    }
    local result = nil
    local safe, err = pcall(function()
        result = vim.fn.termopen(cmd, opts)
    end)
    if not safe then
        on_exit()
        ERRORS.throw("The EDITOR variable does not seem to be set properly. " .. vim.inspect(err))
    end
    M.resume()
    return result
end

--- Edits a file in the current terminal
--- @param t terminals Terminal to use
--- @param file string File path to edit
--- @param on_finish function|nil Callback when finished
M.edit = function(t, file, on_finish)
    M.override_terminal(t, {options.editor or os.getenv('EDITOR'), file}, on_finish)
    EV.trigger_event('Edit', {t, file})
end

--- Fetches scrollback content from a terminal
--- @param t terminals|nil Terminal to fetch from (defaults to current)
--- @return string Scrollback content
M.fetch_scrollback = function(t)
    if t == nil then
        t = M.get_current_terminal()
    end

    return table.concat(vim.api.nvim_buf_get_lines(t.buf, 0, -1, false), "\n")
end

--- Edits scrollback content in editor
--- @param t terminals Terminal to edit
M.edit_scrollback = function(t)
    local file = os.tmpname()
    FILES.write_file(file, M.fetch_scrollback(t))
    M.edit(t, file, function()
        os.remove(file)
    end)
end

--- Edits scrollback log in editor
--- @param t terminals Terminal to edit
M.edit_scrollback_log = function(t)
    if not L.is_logging_started(t.buf) then
        ERRORS.throw("The current buffer is not being logged", nil)
    end
    M.edit(t, loggers[t.buf .. ''].location)
end

--- Edits current terminal's scrollback
--- Edits current terminal's scrollback
--- Edits current terminal's scrollback
--- Edits current terminal's scrollback
M.edit_current_scrollback = function()
    M.edit_scrollback(M.get_current_terminal())
end

M.edit_current_scrollback_log = function()
    M.edit_scrollback_log(M.get_current_terminal())
end

M.get_current_modifier = function()
    return mod
end

M.run_map = function(m)
    if m.options.callback ~= nil then
        ERRORS.try_execute(function()
            m.options.callback()
        end)
    elseif m.rs ~= nil then
        M.feedkeys(m.rs, m.real_mode)
    end
    if m.action ~= nil then
        EV.trigger_event('ActionRan', {m.action})
        if funcs.find(function(a) return a == m.action end, {'select_terminal', 'select_session', 'create_tab', 'tab_select', 'toggle_floats', 'create_float', 'rename_tab', 'edit_scrollback', 'edit_scrollback_log', 'remote_scroll'}) then
            M.enter_mode('t')
        end
    end
end

M.is_modifier_mode = function(m)
    if workflow ~= 'vesper' then
        return false
    end

    return (options.auto_scroll == true and (m == 'n' or m == 'a')) or (options.auto_scroll == false and m == 't')
end

local just_close_windows = function(floats)
    M.suspend()
    for _, f in ipairs(floats) do
        funcs.safe_close_window(f.win_id)
        f.win_id = nil
    end
    M.resume()
end

local just_open_windows = function(floats)
    M.suspend()
    table.sort(floats, function(a, b) return a.last_access < b.last_access end)
    for _, f in ipairs(floats) do
        f.win_id = vim.api.nvim_open_win(f.buf, true, f.win_config)
    end
    M.resume()
end

M.select_tab = function(n)
    local hidden = funcs.are_floats_hidden(funcs.current_float_group(), terminals)
    local floats = funcs.get_visible_panes(terminals)
    if not hidden then
        just_close_windows(floats)
    end
    local safe, result = pcall(function()
        vim.api.nvim_command('tabn ' .. n)
    end)
    if not safe then
        ERRORS.throw(result)
        return
    end
    floats = vim.tbl_filter(function(t) return funcs.is_float(t) and t.group == funcs.current_float_group() end, terminals)
    if not hidden then
        just_open_windows(floats)
    else
        M.select_current_pane(TABS.get_var(0, 'vesper_tab_id'))
    end
end

M.clear_mappings = function()
    mode_mappings = {}
end

M.create_tab = function()
    M.open()
    ERRORS.defer(1, function()
        EV.trigger_event('TabCreated')
    end)
end

M.remote_enter_scroll_mode = function()
    M.send_to_current('<C-\\><C-n>', true)
end

M.stop_updating_titles = function()
    updating_titles = true
end

M.start_updating_titles = function()
    updating_titles = false
end

M.set_global_panel_id = function(id)
    panel_id = id
end

M.get_global_panel_id = function()
    return panel_id
end

M.set_global_tab_id = function(id)
    tab_id = id
end

M.get_global_tab_id = function()
    return tab_id
end

M.get_global_vesper_win_id = function()
    return vesper_win_id
end

M.set_global_vesper_win_id = function(id)
    vesper_win_id = id
end

M.copy_terminal_properties = function (src, dest, with_ids)
    local props = {'tab_page', 'win_config', 'vesper_placeholders', 'group', 'overriden_title', 'vesper_win_id', 'vesper_cmd', 'remote_info'}
    if with_ids == true then
        local ids = {'panel_id', 'tab_id'}
        for _, id in ipairs(ids) do
            table.insert(props, id)
        end
    end

    for _, k in ipairs(props) do
        dest[k] = src[k]
    end
end

M.cd = function(new_cwd, t)
    local _t = t or M.get_current_terminal()
    if _t == nil then
        return
    end
    local when_done = function(dir)
        _t.cwd = dir
        M.update_titles(function()
            EV.trigger_event('DirectoryChanged', {dir, _t})
        end)
    end
    if new_cwd == nil then
        M.get_file(when_done)
    else
        when_done(new_cwd)
    end
end

M.find_key_map = function(m, ls)
    return funcs.find(function(_m) return _m.m == m and funcs.compare_shortcuts(_m.ls, ls) end, mode_mappings)
end

M.rename_pane = function(pane)
    if pane == nil then
        return
    end
    local def = funcs.get_float_title(pane)
    M.user_input({title = "Pane new name: ", default = def}, function(result)
        if result == '' then
            pane.overriden_title = nil
            TABS.del_var(M.get_global_tab_id(), 'vesper_tab_title_overriden')
        elseif result ~= nil then
            pane.vesper_placeholders = nil
            pane.overriden_title = result
        end
        M.update_titles()
    end, true)
end

M.rename_current_pane = function()
    local buf = vim.fn.bufnr()
    M.rename_pane(funcs.find(function(t) return funcs.get_real_buffer(t) == buf end, M.get_terminals()))
end

M.get_border = function()
    local f = options.pane_frame
    if f == 'single' or f == 'double' or f == 'rounded' or f == 'solid' or f == 'shadow' then
        return f
    end

    return 'none'
end

EV.persistent_on('PaneChanged', function(args)
    local t = args[1]
    local old = args[2]
    if funcs.is_float(old) or funcs.is_float(t) then
        return
    end

    set_current_panel(t.tab_id)
end)

local on_error = function()
    if is_suspended then
        M.resume()
    end
    try_recover_layout()
end

ERRORS.on_unhandled_error(function(_)
    on_error()
end)

EV.persistent_on('TerminalAdded', function(args)
    local t = args[1]
    t.cwd = vim.fn.getcwd()
end)

EV.persistent_on('RemoteQuit', function(args)
    OnTermClose({buf = args[1].buf})
end)

EV.persistent_on('ModeChanged', function(args)
    if is_user_editing or (args[2] ~= 't' and args[2] ~= 'i') then
        return
    end
    try_recover_layout()
end)

return M

