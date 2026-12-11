-- Unit tests for tabby.lua (tab label extraction).
-- Driven via `nvim --clean -l assets/nvim/test-tabby.lua`.

local N = 0
local function check(cond, msg) N = N + 1; assert(cond, msg) end

-- Guard: tabby.lua calls M.setup() at load and pcall-requires "tabby".
-- Preload a stub so require("tabby") fails cleanly and M.setup() returns early
-- without side effects (timers, autocmds, highlights).
package.loaded["tabby"] = nil
package.preload["tabby"] = function() error("tabby stubbed for test") end

local tabby = loadfile("assets/nvim/lua/user/tabby.lua")()

-- 1. goose buffer with title -> term_title
check(tabby.session_label("my-goose-title", "goose:12345") == "my-goose-title", "goose buffer with title")
check(tabby.session_label("20261104_1", "goose:20261104_1") == "20261104_1", "goose buffer untitled (session id as title)")
check(tabby.session_label("term:///d//1:/nix/store/x/bin/honk chat 1_1", "goose:1_1") == nil, "goose buffer with seeded term:// URI -> nil")

-- 2. goose buffer with empty title -> nil
check(tabby.session_label("", "goose:12345") == nil, "goose buffer with empty string title")
check(tabby.session_label(nil, "goose:12345") == nil, "goose buffer with nil title")

-- 3. non-goose buffer with arbitrary title -> nil (including former OC titles)
check(tabby.session_label("bash", nil) == nil, "non-goose buffer (nil oc_session_id) with arbitrary title")
check(tabby.session_label("zsh", "other:123") == nil, "non-goose buffer (unknown prefix) with arbitrary title")
check(tabby.session_label("OC | my-session", nil) == nil, "former OC prefix without goose sid -> nil")
check(tabby.session_label("OpenCode", nil) == nil, "former OpenCode title without goose sid -> nil")

-- 4. nil oc_session_id -> nil
check(tabby.session_label("random-proc", nil) == nil, "nil oc_session_id with random title")
check(tabby.session_label("", nil) == nil, "nil oc_session_id with empty title")
check(tabby.session_label(nil, nil) == nil, "nil oc_session_id with nil title")

-- 5. stall-watch coordinator goose tabs: strip leading `stallwatch-` and trailing `-<digits>`
check(tabby.session_label("stallwatch-honk-1792619184012", "goose:20261021_40") == "honk", "coordinator single-word program")
check(tabby.session_label("stallwatch-foo-alerts-1792501106112", "goose:20261020_3") == "foo-alerts", "coordinator hyphenated program")
check(tabby.session_label("stallwatch-my-cool-prog-123", "goose:1_1") == "my-cool-prog", "coordinator multi-hyphen program")
check(tabby.session_label("stallwatch-v2-1792619184012", "goose:1_1") == "v2", "coordinator program containing digits")
check(tabby.session_label("stallwatch-2026-1792619184012", "goose:1_1") == "2026", "coordinator numeric program")

-- 6. non-coordinator titles must remain unchanged
check(tabby.session_label("fix-pr-12345", "goose:1_1") == "fix-pr-12345", "goose title ending in -digits without stallwatch- prefix")
check(tabby.session_label("stallwatch-picker", "goose:1_1") == "stallwatch-picker", "goose title starting with stallwatch- without -digits suffix")
check(tabby.session_label("stallwatch-1792619184012", "goose:1_1") == "stallwatch-1792619184012", "degenerate stallwatch-<digits> with no program name")
check(tabby.session_label("stallwatch--12345", "goose:1_1") == "stallwatch--12345", "degenerate stallwatch--<digits> with empty program name")
check(tabby.session_label("stallwatch-honk-1792619184012", nil) == nil, "non-goose buffer with coordinator-like title -> nil")

print("LUA_TEST_OK " .. N)
