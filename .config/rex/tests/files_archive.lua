-- rex do .config/rex/tests/files_archive.lua [ssh=test-host]
local dir = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/tests/") .. "/plugins/files/"
local fs = dofile(dir .. "location.lua")
local ops = dofile(dir .. "operations.lua").new(fs)
dofile(dir .. "archive.lua").attach(fs, ops)
local function temp(host)
  local path = assert(fs.run({ path = "/", host = host }, { "mktemp", "-d" })):gsub("\n$", "")
  assert(path:sub(1, 1) == "/")
  return { path = path, host = host }
end
local function at(loc, name) return { host = loc.host, path = loc.path .. "/" .. name } end
local src, dst = temp(), temp(rex.args.ssh)
local function test()
  assert(fs.run(src, { "sh", "-ec", [[
    cd "$1"
    mkdir "a dir"
    printf 'hello\000archive\377' > "a dir/-binary"
    printf '%s' 'regular dot file' > "a dir/._-binary"
    ln -s './a dir/-binary' link
  ]], "test", src.path }))
  local archive, contents = at(dst, "bundle.tar.gz"), at(src, "unpacked")
  assert(ops.archive({ at(src, "a dir"), at(src, "link") }, archive))
  local members = assert(ops.members(archive))
  assert(members:find("a dir/-binary", 1, true) and members:find("link", 1, true))
  assert(ops.extract(archive, contents))
  assert(fs.run(src, { "cmp", at(src, "a dir/-binary").path, at(contents, "a dir/-binary").path }))
  assert(fs.run(src, { "cmp", at(src, "a dir/._-binary").path, at(contents, "a dir/._-binary").path }))
  assert(fs.run(src, { "test", "-L", at(contents, "link").path }))
  assert(not ops.archive({ at(src, "a dir") }, archive))
  assert(not ops.extract(archive, contents))
  local broken, absent = at(src, "broken"), at(dst, "should not exist")
  assert(fs.run(src, { "sh", "-c", [[printf '%s' 'invalid archive' > "$1"]], "test", broken.path }))
  assert(not ops.extract(broken, absent))
  assert(not fs.run(dst, { "test", "-e", absent.path }))
  local rows = assert(fs.list(dst))
  assert(#rows == 1 and rows[1].name == "bundle.tar.gz", "Unexpected staging files left at destination")
  local nested, nested_contents = at(dst, "nested.tar.gz"), at(src, "nested-unpacked")
  assert(ops.archive({ at(src, "a dir/-binary"), at(src, "link") }, nested))
  assert(ops.extract(nested, nested_contents))
  assert(fs.run(src, { "cmp", at(src, "a dir/-binary").path, at(nested_contents, "a dir/-binary").path }))
  assert(fs.run(src, { "test", "-L", at(nested_contents, "link").path }))
  if fs.run(src, { "sh", "-c", "command -v bsdtar" }) and fs.run(dst, { "sh", "-c", "command -v bsdtar" }) then
    local zip = at(src, "sample.zip")
    assert(fs.run(src, { "bsdtar", "--format", "zip", "-cf", zip.path, "-C", src.path, "a dir" }))
    local expanded = at(dst, "from zip")
    assert(ops.extract(zip, expanded))
    local bytes = assert(fs.run(expanded, { "od", "-An", "-tx1", at(expanded, "a dir/-binary").path }))
    assert(bytes:gsub("%s", "") == "68656c6c6f0061726368697665ff")
  end
end
local ok, err = pcall(test)
local clean_src, err_src = ops.remove(src)
local clean_dst, err_dst = ops.remove(dst)
assert(ok, err)
assert(clean_src, err_src)
assert(clean_dst, err_dst)
return "Archive creation, extraction, collisions, failure cleanup and byte fidelity passed"
