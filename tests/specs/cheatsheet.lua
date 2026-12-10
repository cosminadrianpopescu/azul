local t = require('test-env')
local vesper = require('vesper')
local options = require('options')
local ERRORS = require('error_handling')

local TIMEOUT = 250

local cheatsheet_visible = function()
    for _, win in ipairs(vim.api.nvim_list_wins()) do
        local buf = vim.api.nvim_win_get_buf(win)
        if vim.api.nvim_get_option_value('filetype', {buf = buf}) == 'vesper_cheatsheet' then
            return true
        end
    end
    return false
end

t.wait_events({TabTitleChanged = 1}, function()
    -- The prefix alone shows the cheatsheet only if use_cheatsheet is true
    t.simulate_keys(options.modifier, {ModeChanged = 1}, function()
        ERRORS.defer(TIMEOUT, function()
            t.assert(vesper.current_mode() == 'M', "The prefix should enter the modifier mode")
            t.assert(cheatsheet_visible() == options.use_cheatsheet, "The cheatsheet visibility after the prefix should follow use_cheatsheet")
            t.simulate_keys("<esc>", {ModeChanged = 1}, function()
                ERRORS.defer(TIMEOUT, function()
                    t.assert(not cheatsheet_visible(), "The cheatsheet should be closed after <esc>")
                    local key = t.action_shortcut('show_mode_cheatsheet')
                    -- this leaves us in scroll mode
                    if options.auto_scroll and options.use_cheatsheet then
                        -- so, we switch back to terminal mode
                        key = key .. ' i'
                    end
                    t.simulate_keys(key, {ModeChanged = 1}, function()
                        ERRORS.defer(TIMEOUT, function()
                            t.assert(cheatsheet_visible() == not options.use_cheatsheet, "show_mode_cheatsheet should show the cheatsheet if use_cheatsheet is false")
                            t.simulate_keys(t.action_shortcut('create_tab', nil, nil, options.use_cheatsheet), {PaneChanged = 1}, function()
                                ERRORS.defer(TIMEOUT, function()
                                    t.assert(not cheatsheet_visible(), "The cheatsheet should be closed after the next key")
                                    t.assert(#vesper.get_terminals() == 2, "The key after show_mode_cheatsheet should create a tab")
                                    t.assert(vesper.current_mode() ~= 'M', "Vesper should leave the modifier mode")
                                    t.done()
                                end)
                            end)
                        end)
                    end)
                end)
            end)
        end)
    end)
end)
