local M = {}

-------------------------------------------------------------------------------
-- Configuration
-------------------------------------------------------------------------------

local defaults = {
	enabled = true,
	python_executable = "python",
	match_pattern = ".sync.py",
	auto_write = true,
	default_mappings = true,
	timeout = 10000,
	keymap_prefix = "<space><space>",
	command_prefix = "Jupyter",
	notebook_command = { "jupyter", "notebook" },
}

M.config = vim.deepcopy(defaults)

-------------------------------------------------------------------------------
-- Helper Functions
-------------------------------------------------------------------------------

-- Check if plugin is enabled
--- @return boolean
local function check_enabled()
	if not M.config.enabled then
		vim.notify("[JupyterAscending] Plugin is currently disabled", vim.log.levels.WARN)
		return false
	end
	return true
end

-- Check if current file matches and return paired .ipynb notebook file
--- @return string|nil
local function get_paired_notebook_file()
	local py_file = vim.fn.expand("%:p")
	if not py_file:find(M.config.match_pattern) then
		vim.notify(
			"[JupyterAscending] Current file does not match the expected pattern: " .. M.config.match_pattern,
			vim.log.levels.WARN
		)
		return nil
	end

	local ipynb_file = py_file:gsub("%.py$", ".ipynb")
	if not vim.uv.fs_stat(ipynb_file) then
		vim.notify(
			"[JupyterAscending] Paired notebook file not found: "
				.. ipynb_file
				.. ". Create it with: python -m jupyter_ascending.scripts.make_pair --base "
				.. vim.fn.fnamemodify(py_file, ":t:r:r"),
			vim.log.levels.ERROR
		)
		return nil
	end
	return ipynb_file
end

-- Execute a request to the Jupyter server with the given action and arguments
--- @param action string The action to perform (e.g., "sync", "execute")
--- @param extra_args? string[] Additional arguments for the request
--- @param start_msg? string Message to display when starting the request
--- @param success_msg? string Message to display upon successful completion
local function run_request(action, extra_args, start_msg, success_msg)
	if not check_enabled() then
		return
	end

	local cmd = {
		M.config.python_executable,
		"-m",
		"jupyter_ascending.requests." .. action,
		"--filename",
		vim.fn.expand("%:p"),
	}

	if extra_args then
		vim.list_extend(cmd, extra_args)
	end

	vim.system(
		cmd,
		{ text = true, timeout = M.config.timeout },
		vim.schedule_wrap(function(obj)
			if obj.stderr and obj.stderr ~= "" then
				vim.notify("[JupyterAscending] " .. obj.stderr, vim.log.levels.ERROR)
			end

			for line in (obj.stdout or ""):gmatch("[^\r\n]+") do
				if not line:match("^Logging Jupyter Ascending") then
					vim.api.nvim_echo({ { "[JupyterAscending] " .. line, "Normal" } }, false, {})
				end
			end

			if obj.code ~= 0 then
				vim.notify(
					string.format(
						"[JupyterAscending] Command failed with (code %d): %s",
						obj.code,
						table.concat(cmd, " ")
					),
					vim.log.levels.ERROR
				)
			elseif success_msg then
				vim.api.nvim_echo({ { "[JupyterAscending] " .. success_msg, "Normal" } }, false, {})
			end
		end)
	)

	if start_msg then
		vim.api.nvim_echo({ { "[JupyterAscending] " .. start_msg, "Normal" } }, false, {})
	end
end

-- Build the notebook server command from config
---@param ipynb_file string Path to the paired notebook
---@return string[]
local function build_server_command(ipynb_file)
	local cmd = vim.list_extend({ M.config.python_executable, "-m" }, vim.deepcopy(M.config.notebook_command))
	table.insert(cmd, ipynb_file)
	return cmd
end

-------------------------------------------------------------------------------
-- Core Functionality
-------------------------------------------------------------------------------

-- Sync the current file with its corresponding Jupyter notebook
function M.sync()
	run_request("sync", nil, "Syncing Jupyter Notebook ...", "Synced with Jupyter successfully")
end

-- Execute the current cell in Jupyter
function M.execute()
	local line = tostring(vim.api.nvim_win_get_cursor(0)[1])
	run_request(
		"execute",
		{ "--linenumber", line },
		"Executing current cell at line: " .. line .. "...",
		"Executed cell at line: " .. line .. " successfully"
	)
end

-- Execute all cells in the current file
function M.execute_all()
	run_request("execute_all", nil, "Executing all cells...", "Executed all cells successfully")
end

-- Interrupt the Jupyter kernel
function M.interrupt()
	run_request("interrupt", nil, "Interrupting the kernel ...", "Kernel interrupted successfully")
end

-- Restart the Jupyter kernel
function M.restart()
	run_request("restart", nil, "Restarting the kernel ...", "Kernel restarted successfully")
end

-- Start a jupyter notebook server for the paired notebook of the current file
function M.start_server()
	if not check_enabled() then
		return
	end

	local ipynb_file = get_paired_notebook_file()
	if not ipynb_file then
		return
	end

	if M._server then
		vim.notify(
			"[JupyterAscending] Notebook server is already running for " .. M._server.notebook,
			vim.log.levels.INFO
		)
		return
	end

	local bufname = "jupyter-server://" .. vim.fs.basename(ipynb_file)
	local bufnr = vim.api.nvim_create_buf(true, true)
	vim.api.nvim_buf_set_name(bufnr, bufname)
	vim.bo[bufnr].bufhidden = "wipe"
	vim.cmd("tab sbuffer " .. bufnr)

	vim.api.nvim_create_autocmd({ "BufWipeout", "BufDelete" }, {
		group = vim.api.nvim_create_augroup("JupyterAscendingServer", { clear = true }),
		buffer = bufnr,
		callback = function()
			if M._server and M._server.bufnr == bufnr then
				pcall(vim.fn.jobstop, M._server.job_id)
			end
		end,
		desc = "Stop Jupyter server when the tab/buffer is closed",
	})

	local notified = false
	local function handle_output(_, data)
		if not data then
			return
		end

		-- mirror logs to buffer
		local lines = vim.tbl_filter(function(line)
			return line ~= ""
		end, data)
		if #lines > 0 and vim.api.nvim_buf_is_valid(bufnr) then
			vim.api.nvim_buf_set_lines(bufnr, -1, -1, false, lines)
		end

		-- parse port from either stdout or stderr
		for _, line in ipairs(data) do
			local port = line:match("http://localhost:(%d+)") or line:match("http://127%.0%.0%.1:(%d+)")
			if port and not notified then
				notified = true
				vim.notify(
					string.format("[JupyterAscending] Notebook server started at http://localhost:%s", port),
					vim.log.levels.INFO
				)
				if tonumber(port) ~= 8888 then
					vim.notify(
						string.format(
							"[JupyterAscending] Note: The server is running on a non-default port (%s). You may need to adjust your Jupyter configuration accordingly.",
							port
						),
						vim.log.levels.WARN
					)
				end
				break
			end
		end
	end

	local job_id = vim.fn.jobstart(build_server_command(ipynb_file), {
		cwd = vim.fs.dirname(ipynb_file),
		env = { PYTHONUNBUFFERED = "1" }, -- Ensure unbuffered output for real-time logging
		on_stdout = handle_output,
		on_stderr = handle_output,
		on_exit = function(_, exit_code)
			if exit_code == 0 or exit_code == 15 or exit_code == 130 or exit_code == 137 or exit_code == 143 then
				vim.notify("[JupyterAscending] Notebook server stopped", vim.log.levels.INFO)
			else
				vim.notify(
					string.format("[JupyterAscending] Notebook server exited with code %d", exit_code),
					vim.log.levels.ERROR
				)
			end
			if vim.api.nvim_buf_is_valid(bufnr) then
				vim.api.nvim_buf_delete(bufnr, { force = true })
			end
			M._server = nil
		end,
	})

	if job_id <= 0 then
		vim.api.nvim_buf_delete(bufnr, { force = true })
		if job_id == -1 then
			vim.notify(
				"[JupyterAscending] Failed to start notebook server: '"
					.. M.config.python_executable
					.. "' is not executable.",
				vim.log.levels.ERROR
			)
		else
			vim.notify("[JupyterAscending] Failed to start notebook server process", vim.log.levels.ERROR)
		end
		return
	end

	M._server = { job_id = job_id, bufnr = bufnr, notebook = ipynb_file }
	vim.api.nvim_echo({ { "[JupyterAscending] Starting notebook server ...", "Normal" } }, false, {})

	-- jump back, keep server tab in background
	-- vim.defer_fn(function()
	-- 	if vim.api.nvim_win_is_valid(currwin) then
	-- 		vim.api.nvim_set_current_win(currwin)
	-- 	end
	-- end, 3000)
end

-- Stop the running jupyter server
function M.stop_server()
	if not M._server then
		vim.notify("[JupyterAscending] No running Jupyter server to stop", vim.log.levels.INFO)
		return
	end

	if vim.fn.jobstop(M._server.job_id) == 0 then
		-- Job was already dead and on_exit may not fire
		M._server = nil
	end
end

-------------------------------------------------------------------------------
-- Setup Function
-------------------------------------------------------------------------------

local COMMANDS = {
	{ "Sync", "Sync current file with Jupyter notebook", M.sync },
	{ "Execute", "Execute current Jupyter cell", M.execute },
	{ "ExecuteAll", "Execute all Jupyter cells", M.execute_all },
	{ "Interrupt", "Interrupt Jupyter kernel", M.interrupt },
	{ "Restart", "Restart Jupyter kernel", M.restart },
	{ "StartServer", "Start Jupyter notebook server for the current notebook", M.start_server },
	{ "StopServer", "Stop the running Jupyter notebook server", M.stop_server },
}

local KEYMAPS = {
	{ "x", "Execute current Jupyter cell", M.execute },
	{ "X", "Execute all Jupyter cells", M.execute_all },
	{ "i", "Interrupt Jupyter kernel", M.interrupt },
	{ "r", "Restart Jupyter kernel", M.restart },
}

---@param bufnr integer Buffer number to set up keymaps for
local function setup_keymaps_for_buffer(bufnr)
	local prefix = M.config.keymap_prefix
	for _, km in ipairs(KEYMAPS) do
		vim.keymap.set("n", prefix .. km[1], km[3], { silent = true, buffer = bufnr, desc = km[2] })
	end
end

local function setup_autocmds()
	local group = vim.api.nvim_create_augroup("JupyterAscending", { clear = true })

	if M.config.auto_write then
		vim.api.nvim_create_autocmd("BufWritePost", {
			pattern = "*" .. M.config.match_pattern,
			group = group,
			callback = vim.schedule_wrap(M.sync),
			desc = "Sync Jupyter notebook on save",
		})
	end

	if M.config.default_mappings then
		vim.api.nvim_create_autocmd({ "BufReadPost", "BufEnter", "BufNewFile" }, {
			pattern = "*" .. M.config.match_pattern,
			group = group,
			callback = function(args)
				setup_keymaps_for_buffer(args.buf)
			end,
			desc = "Set Up Jupyter Ascending keymaps for *.sync.py files",
		})
	end
end

local function clear_autocmds()
	pcall(vim.api.nvim_del_augroup_by_name, "JupyterAscending")
	pcall(vim.api.nvim_del_augroup_by_name, "JupyterAscendingServer")
end

local function register_commands()
	local prefix = M.config.command_prefix

	for _, cmd in ipairs(COMMANDS) do
		vim.api.nvim_create_user_command(prefix .. cmd[1], cmd[3], { desc = cmd[2] })
	end

	vim.api.nvim_create_user_command(prefix .. "Enable", function()
		if M.config.enabled then
			vim.notify("[JupyterAscending] Plugin is already enabled", vim.log.levels.INFO)
			return
		end

		M.config.enabled = true
		setup_autocmds()
		vim.api.nvim_exec_autocmds("BufEnter", { group = "JupyterAscending", buffer = 0 })
		vim.notify("[JupyterAscending] Plugin enabled", vim.log.levels.INFO)
	end, { desc = "Enable Jupyter Ascending plugin" })

	vim.api.nvim_create_user_command(prefix .. "Disable", function()
		if not M.config.enabled then
			vim.notify("[JupyterAscending] Plugin is already disabled", vim.log.levels.INFO)
			return
		end

		M.config.enabled = false
		if M.config.default_mappings then
			local keymap_prefix = M.config.keymap_prefix
			for _, buf in ipairs(vim.api.nvim_list_bufs()) do
				if vim.api.nvim_buf_get_name(buf):find(M.config.match_pattern) then
					for _, km in ipairs(KEYMAPS) do
						pcall(vim.keymap.del, "n", keymap_prefix .. km[1], { buffer = buf })
					end
				end
			end
		end

		clear_autocmds()
		vim.notify("[JupyterAscending] Plugin disabled", vim.log.levels.INFO)
	end, { desc = "Disable Jupyter Ascending plugin" })
end

---@param opts table? Optional configuration table to override defaults
function M.setup(opts)
	-- Clear autocmds if exist
	clear_autocmds()

	-- Merge user config with defaults
	M.config = vim.tbl_deep_extend("force", {}, defaults, opts or {})

	-- Register user commands
	register_commands()

	-- Run setup only if current buffer matches the match_pattern and enabled == true
	if not M.config.enabled then
		return
	end

	setup_autocmds()

	-- If in a matching buffer, trigger BufEnter once
	vim.api.nvim_exec_autocmds("BufEnter", { group = "JupyterAscending", buffer = 0 })
end

return M
