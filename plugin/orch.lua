if vim.g.loaded_orch then
  return
end
vim.g.loaded_orch = true

vim.api.nvim_create_user_command('Orch', function(o)
  require('orch').command(o.args)
end, {
  nargs = '*',
  complete = function()
    return require('orch').complete()
  end,
  desc = 'orch: :Orch [task] | all | stack | note | init | uninit | doctor',
})
