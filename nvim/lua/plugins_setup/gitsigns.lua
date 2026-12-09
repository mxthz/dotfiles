local gitsigns = require('gitsigns')

gitsigns.setup({
  -- VSCode-style gutter: thin bars for add/change, triangles for deletions
  signs = {
    add          = { text = '▎' },
    change       = { text = '▎' },
    delete       = { text = '▸' },
    topdelete    = { text = '▸' },
    changedelete = { text = '▎' },
    untracked    = { text = '▎' },
  },
  signs_staged = {
    add          = { text = '▎' },
    change       = { text = '▎' },
    delete       = { text = '▸' },
    topdelete    = { text = '▸' },
    changedelete = { text = '▎' },
    untracked    = { text = '▎' },
  },
  signs_staged_enable = true,
  signcolumn = true,  -- Toggle with `:Gitsigns toggle_signs`
  numhl      = false, -- Toggle with `:Gitsigns toggle_numhl`
  linehl     = false, -- Toggle with `:Gitsigns toggle_linehl`
  word_diff  = false, -- Toggle with `:Gitsigns toggle_word_diff`
  watch_gitdir = {
    follow_files = true
  },
  auto_attach = true,
  attach_to_untracked = false,
  current_line_blame = false, -- Toggle with `:Gitsigns toggle_current_line_blame`
  current_line_blame_opts = {
    virt_text = true,
    virt_text_pos = 'eol', -- 'eol' | 'overlay' | 'right_align'
    delay = 1000,
    ignore_whitespace = false,
    virt_text_priority = 100,
  },
  current_line_blame_formatter = '<author>, <author_time:%Y-%m-%d> - <summary>',
  sign_priority = 6,
  update_debounce = 100,
  status_formatter = nil, -- Use default
  max_file_length = 40000, -- Disable if file is longer than this (in lines)
  preview_config = {
    -- Options passed to nvim_open_win
    border = 'single',
    style = 'minimal',
    relative = 'cursor',
    row = 0,
    col = 1
  },

  on_attach = function(bufnr)
    local gs = package.loaded.gitsigns

    local function map(mode, l, r, opts)
      opts = opts or {}
      opts.buffer = bufnr
      vim.keymap.set(mode, l, r, opts)
    end

    -- Navigation
    map('n', '<Space>gn', function()
      if vim.wo.diff then return '<Space>gn' end
      vim.schedule(function() gs.nav_hunk('next') end)
      return '<Ignore>'
    end, {expr=true, desc="Next git hunk"})

    map('n', '<Space>gp', function()
      if vim.wo.diff then return '<Space>gp' end
      vim.schedule(function() gs.nav_hunk('prev') end)
      return '<Ignore>'
    end, {expr=true, desc="Previous git hunk"})

    -- Actions
    map('n', '<Space>gs', gs.stage_hunk, {desc="Stage hunk"})
    map('n', '<Space>gr', gs.reset_hunk, {desc="Reset hunk"})
    map('v', '<Space>gs', function() gs.stage_hunk {vim.fn.line('.'), vim.fn.line('v')} end, {desc="Stage hunk (visual)"})
    map('v', '<Space>gr', function() gs.reset_hunk {vim.fn.line('.'), vim.fn.line('v')} end, {desc="Reset hunk (visual)"})
    map('n', '<Space>gS', gs.stage_buffer, {desc="Stage buffer"})
    map('n', '<Space>gR', gs.reset_buffer, {desc="Reset buffer"})
    map('n', '<Space>gv', gs.preview_hunk_inline, {desc="Preview hunk inline"})
    map('n', '<Space>gV', gs.preview_hunk, {desc="Preview hunk (popup)"})
    map('n', '<Space>gb', function() gs.blame_line{full=true} end, {desc="Blame line"})
    map('n', '<Space>gB', gs.toggle_current_line_blame, {desc="Toggle line blame"})
    map('n', '<Space>gd', gs.diffthis, {desc="Diff this"})
    map('n', '<Space>gD', function() gs.diffthis('~') end, {desc="Diff this ~"})
    map('n', '<Space>gt', gs.preview_hunk_inline, {desc="Show deleted lines inline"})

    -- Text object
    map({'o', 'x'}, 'ih', ':<C-U>Gitsigns select_hunk<CR>', {desc="Select hunk"})
  end
})
-- VSCode Dark+ gutter colors. Re-applied on ColorScheme since `:colorscheme`
-- clears highlights and runs after this file is loaded.
local function set_vscode_colors()
  vim.api.nvim_set_hl(0, 'GitSignsAdd',    { fg = '#587c0c' })
  vim.api.nvim_set_hl(0, 'GitSignsChange', { fg = '#0c7d9d' })
  vim.api.nvim_set_hl(0, 'GitSignsDelete', { fg = '#94151b' })
end

set_vscode_colors()
vim.api.nvim_create_autocmd('ColorScheme', { callback = set_vscode_colors })
