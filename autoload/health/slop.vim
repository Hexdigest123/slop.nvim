" LuaRocks puts Lua modules on package.path, but :checkhealth searches only 'runtimepath'.
function! health#slop#check() abort
  lua require("slop.health").check()
endfunction
