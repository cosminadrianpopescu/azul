import { readFileSync, writeFileSync } from "fs";
import { test } from "./test";

const DEFAULT_OPTIONS = {show_welcome_message: false, autosave: 'none'}

const get_options = (opts: Object) => Object.assign({}, DEFAULT_OPTIONS, (opts || {}))

const get_config_path = (base_path: string) => `${base_path}/config/config.ini`;

const build_config = (base_path: string, options: {[key: string]: any}) => {
        let config = `
[Options]

${Object.keys(options).filter(k => k != 'shortcuts').map(k => `${k} = ${options[k]}`).join("\n")}
    `;

        if (!!options.shortcuts) {
            const ss = options.shortcuts;
            config = `
${config}

[Shortcuts]

${Object.keys(ss).map(k => `${k} = ${ss[k]}`).join("\n")}
`
        }
        console.log(config)
        writeFileSync(get_config_path(base_path), config);
}

function test_factory(test_case: string, options: {[key: string]: any} = {}, which = test) {
    options.shell = 'bash';
    which(test_case, (base_path: string) => {
        build_config(base_path, get_options(options));
        return {};
    });
}

// test('test-started');
const do_floats = () => {
    test_factory('floats', {workflow: 'vesper'})
    test_factory('floats', {workflow: 'vesper', auto_scroll: 'true'});
    test_factory('floats', {workflow: 'tmux'});
    test_factory('floats', {workflow: 'zellij', shortcuts: {'terminal.enter_mode.m': '<C-x>', 'pane.create_float': 'F'}});
    test_factory('floats', {workflow: 'emacs'});
    test_factory('floats', {workflow: 'vesper', use_cheatsheet: 'false'});
    test_factory('floats', {workflow: 'vesper', use_cheatsheet: 'false', auto_scroll: 'true'});
    test_factory('floats', {workflow: 'zellij', use_cheatsheet: 'false', shortcuts: {'terminal.enter_mode.m': '<C-x>', 'pane.create_float': 'F'}});
}

const expand_test = (which: string, without_modes = true) => {
    test_factory(which, {workflow: 'vesper'})
    test_factory(which, {workflow: 'vesper', auto_scroll: 'true'});
    test_factory(which, {workflow: 'zellij', shortcuts: {'pane.create_float': 'F'}});
    if (without_modes) {
        test_factory(which, {workflow: 'emacs'});
        test_factory(which, {workflow: 'tmux'})
    }
    test_factory(which, {workflow: 'vesper', use_cheatsheet: 'false'});
    test_factory(which, {workflow: 'vesper', auto_scroll: 'true', use_cheatsheet: 'false'});
    test_factory(which, {workflow: 'zellij', use_cheatsheet: 'false', shortcuts: {'pane.create_float': 'F'}});
}

const do_splits = () => {
    expand_test('splits');
}

const do_modes = () => {
    expand_test('modes', false);
}

const do_commands_pallette = () => {
    expand_test('commands-palette');
}

const do_tabs = () => {
    expand_test('tabs');
}

const do_tab_titles = () => {
    const tab_title = ':tab_n: :tab_name::is_current:';
    test_factory('custom-tab-titles', {workflow: 'vesper', tab_title: tab_title})
    test_factory('custom-tab-titles', {workflow: 'vesper', auto_scroll: 'true', tab_title: tab_title});
    test_factory('custom-tab-titles', {workflow: 'zellij', tab_title: tab_title});
    test_factory('custom-tab-titles', {workflow: 'emacs', tab_title: tab_title});
    test_factory('custom-tab-titles', {workflow: 'tmux', tab_title: tab_title});
    test_factory('custom-tab-titles', {workflow: 'vesper', tab_title: tab_title, use_cheatsheet: 'false'});
    test_factory('custom-tab-titles', {workflow: 'vesper', auto_scroll: 'true', tab_title: tab_title, use_cheatsheet: 'false'});
    test_factory('custom-tab-titles', {workflow: 'zellij', tab_title: tab_title, use_cheatsheet: 'false'});
}

const do_misc = () => {
    test_factory('custom-titles');
    test_factory('reload-config');
    test_factory('reload-config', {workflow: 'vesper', auto_scroll: 'true'});
    test('remotes', (base_path: string) => {
        build_config(base_path, get_options({shell: 'bash'}));
        return {
            VESPER_REMOTE_CONNECTION: `vesper://${base_path}/bin/vesper`,
            SHELL: 'bash'
        }
    });
}

const do_layout = () => {
    expand_test('layout');
}

const do_undo = () => {
    expand_test('undo');
}

const do_cheatsheet = (which = test) => {
    test_factory('cheatsheet', {workflow: 'vesper'}, which);
    test_factory('cheatsheet', {workflow: 'vesper', auto_scroll: 'true'}, which);
    test_factory('cheatsheet', {workflow: 'tmux'}, which);
    test_factory('cheatsheet', {workflow: 'vesper', use_cheatsheet: 'false'}, which);
    test_factory('cheatsheet', {workflow: 'vesper', auto_scroll: 'true', use_cheatsheet: 'false'}, which);
    test_factory('cheatsheet', {workflow: 'tmux', use_cheatsheet: 'false'}, which);
}

const do_panic_test = (callback: (content: string) => string, options: {[key: string]: any}) => {
    test('panic-handler', (base_path: string) => {
        build_config(base_path, options);
        const content = callback(readFileSync(get_config_path(base_path)).toString());
        writeFileSync(get_config_path(base_path), content);
        return {};
    });
}

do_floats();
// do_splits();
do_modes();
do_commands_pallette();
do_tabs();
// do_tab_titles();
do_misc();
// do_undo();
do_cheatsheet();
// do_panic_test(content => content, {shell: 'abc'});
// do_layout();
