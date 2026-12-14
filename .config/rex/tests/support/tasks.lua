-- Shared fixtures for the Tasks busted specs: where the plugin lives. The
-- store itself is the Python backend, tested in backend/tests.
local root = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/tests/support/")
return { root = root, plugin = root .. "/plugins/tasks" }
