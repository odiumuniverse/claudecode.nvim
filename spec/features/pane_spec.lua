--- Tests for terminal.claude_in_pane: whether Claude runs in a multiplexer pane beside Neovim (rex, ghostty).
local terminal = require("claudecode.terminal")

describe("terminal.claude_in_pane", function()
  -- A provider table that runs nothing. `send_text` makes it a pane provider, as rex and ghostty are.
  local function provider(with_send_text)
    local fake = {}
    for _, name in ipairs({ "setup", "open", "close", "simple_toggle", "focus_toggle", "get_active_bufnr" }) do
      fake[name] = function() end
    end
    function fake.is_available()
      return true
    end
    if with_send_text then
      function fake.send_text()
        return true
      end
    end
    return fake
  end

  after_each(function()
    terminal.setup({ provider = "native" }, nil, {})
  end)

  it("is true for a provider that types into a pane", function()
    terminal.setup({ provider = provider(true) }, nil, {})

    assert.is_true(terminal.claude_in_pane())
  end)

  it("is false for a provider that runs Claude in a Neovim buffer", function()
    terminal.setup({ provider = provider(false) }, nil, {})

    assert.is_false(terminal.claude_in_pane())
  end)
end)
