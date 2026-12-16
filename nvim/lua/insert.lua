local EV = require('events')
local core = require('core')
local options = require('options')
local ERRORS = require('error_handling')

local mode_before_disconnected = nil

local M = {}
local is_editing = false
local timer_id = nil

local start_insert = function(force, bang)
    -- if options.workflow == 'tmux' and not force then
    --     return
    -- end
    if timer_id ~= nil then
        vim.fn.timer_stop(timer_id)
    end
    timer_id = ERRORS.defer(25, function()
        local cmd = 'startinsert'
        if bang then
            cmd = cmd .. '!'
        end
        vim.api.nvim_command(cmd)
    end)
end

EV.persistent_on({
    'UserInputPrompt', 'UserInput', 'RemoteDisconnected', 'PaneClosed', 'Edit',
    'VesperStarted', 'FloatOpened', 'RemoteReconnected', 'TabCreated', 'CommandSet',
    'WinIdSet', 'ConfigReloaded', 'VesperConnected', 'LayoutRestored',
    'UndoFinished', 'FullscreenToggled', 'DirectoryChanged', 'RemoteStartedScroll',
    'CommandPaletteClosed',
}, start_insert)

ERRORS.on_error(start_insert)

EV.persistent_on('TerminalAdded', function()
    if options.workflow ~= 'zellij' then
        return
    end
    core.enter_mode('t')
end)

EV.persistent_on({'MouseClick', 'RemoteEndedScroll'}, function()
    start_insert(true)
end)

EV.persistent_on('LayoutSaved', function(args)
    if args[2] == true then
        return
    end
    start_insert()
end)

EV.persistent_on('ModeChanged', function(args)
    local new_mode = args[2]
    if new_mode ~= 't' and new_mode ~= 'P' then
        return
    end
    ERRORS.defer(50, function()
        start_insert(true)
    end)
end)

EV.persistent_on('EnterDisconnectedPane', function()
    mode_before_disconnected = core.current_mode()
    if mode_before_disconnected == 'n' or mode_before_disconnected == 'a' or (options.workflow == 'vesper' and options.auto_scroll) or mode_before_disconnected == 'M' then
        return
    end
    ERRORS.defer(1, function()
        core.enter_mode(mode_before_disconnected)
    end)
end)

EV.persistent_on('LeaveDisconnectedPane', function()
    if mode_before_disconnected ~= 't' then
        return
    end

    start_insert()
end)

EV.persistent_on('UserInputPrompt', function()
    is_editing = true
end)

EV.persistent_on({'UserInput'}, function()
    is_editing = false
end)

ERRORS.on_error(function()
    is_editing = false
end)

ERRORS.on_unhandled_error(function()
    is_editing = false
end)

M.is_editing = function()
    return is_editing
end

M.start_insert = start_insert

return M
