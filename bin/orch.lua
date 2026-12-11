-- Entry point: nvim -l bin/orch.lua <args>
local root = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p:h:h')
package.path = root .. '/lua/?.lua;' .. root .. '/lua/?/init.lua;'
  .. package.path
os.exit(require('orch.cli').main(arg))
