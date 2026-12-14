-- oil.nvim adapter for browsing files inside Kubernetes pods.
--
--   oil-k8s://<context>/<namespace>/<pod>[:<container>]/<path>
--
-- Directory listing and file ops reuse oil's ssh shell layer, with `kubectl exec -i ... /bin/sh`
-- as the transport instead of ssh. Reads/writes stream through `kubectl exec cat`, and copies
-- to/from the local filesystem use `kubectl cp` (needs tar in the container).
local config = require("oil.config")
local constants = require("oil.constants")
local files = require("oil.adapters.files")
local fs = require("oil.fs")
local loading = require("oil.loading")
local pathutil = require("oil.pathutil")
local shell = require("oil.shell")
local ssh = require("oil.adapters.ssh")
local SSHConnection = require("oil.adapters.ssh.connection")
local sshfs = require("oil.adapters.ssh.sshfs")
local util = require("oil.util")
local M = {}

local FIELD_NAME = constants.FIELD_NAME

---@class (exact) oil.k8sUrl
---@field scheme string
---@field context string
---@field namespace string
---@field pod string
---@field container nil|string
---@field path string
---@field host nil|string

---@param oil_url string
---@return oil.k8sUrl
M.parse_url = function(oil_url)
	local scheme, url = util.parse_url(oil_url)
	assert(scheme and url, string.format("Malformed input url '%s'", oil_url))
	local context, namespace, target, path = url:match("^([^/]+)/([^/]+)/([^/]+)/(.*)$")
	if not context then
		error(
			string.format(
				"Malformed k8s url (want oil-k8s://<context>/<namespace>/<pod>[:<container>]/<path>): %s",
				oil_url
			)
		)
	end
	local pod, container = target:match("^([^:]+):(.+)$")
	return {
		scheme = scheme,
		context = context,
		namespace = namespace,
		pod = pod or target,
		container = container,
		path = path,
	}
end

---@param url oil.k8sUrl
---@return string
local function url_to_str(url)
	local target = url.container and (url.pod .. ":" .. url.container) or url.pod
	return string.format("%s%s/%s/%s/%s", url.scheme, url.context, url.namespace, target, url.path)
end

---@param url oil.k8sUrl
---@return string
local function url_to_kubectl_cp(url)
	return url.pod .. ":" .. url.path
end

---@param url1 oil.k8sUrl
---@param url2 oil.k8sUrl
---@return boolean
local function url_pods_equal(url1, url2)
	return url1.context == url2.context
		and url1.namespace == url2.namespace
		and url1.pod == url2.pod
		and url1.container == url2.container
end

---@param context string
---@param namespace nil|string
---@return string[]
local function kubectl(context, namespace)
	local cmd = { "kubectl", "--context", context }
	if namespace then
		vim.list_extend(cmd, { "-n", namespace })
	end
	return cmd
end

---@param url oil.k8sUrl
---@param flags string[]
---@param args string[]
---@return string[]
local function exec_cmd(url, flags, args)
	local cmd = kubectl(url.context, url.namespace)
	table.insert(cmd, "exec")
	vim.list_extend(cmd, flags)
	table.insert(cmd, url.pod)
	if url.container then
		vim.list_extend(cmd, { "-c", url.container })
	end
	table.insert(cmd, "--")
	return vim.list_extend(cmd, args)
end

---@param src oil.k8sUrl|string
---@param dest oil.k8sUrl|string
---@param cb fun(err: nil|string)
local function kubectl_cp(src, dest, cb)
	local pod_url = type(src) == "table" and src or dest
	---@cast pod_url oil.k8sUrl
	local cmd = kubectl(pod_url.context, pod_url.namespace)
	table.insert(cmd, "cp")
	if pod_url.container then
		vim.list_extend(cmd, { "-c", pod_url.container })
	end
	table.insert(cmd, type(src) == "table" and url_to_kubectl_cp(src) or src)
	table.insert(cmd, type(dest) == "table" and url_to_kubectl_cp(dest) or dest)
	shell.run(cmd, cb)
end

---@return boolean
local function kubectl_missing()
	if vim.fn.executable("kubectl") == 1 then
		return false
	end
	vim.notify(
		"oil-k8s: kubectl is not on PATH (under sbx nvim it needs a [host-tools] kubectl grant)",
		vim.log.levels.ERROR
	)
	return true
end

local _connections = {}
---@param url string
---@param allow_retry nil|boolean
---@return oil.sshFs
local function get_connection(url, allow_retry)
	local res = M.parse_url(url)
	res.scheme = config.adapter_to_scheme.k8s
	res.path = ""
	local key = url_to_str(res)
	local conn = _connections[key]
	if not conn or (allow_retry and conn:get_connection_error()) then
		-- SSHConnection.new builds its transport through the module-level create_ssh_command, so
		-- swap in kubectl exec just for the duration of the (synchronous) spawn.
		res.host = res.pod
		local create_ssh_command = SSHConnection.create_ssh_command
		-- no -t: like `ssh host cmd`, the remote shell must be non-interactive (no prompt or echo)
		SSHConnection.create_ssh_command = function()
			return exec_cmd(res, { "-i" }, {})
		end
		local ok, new_conn = pcall(sshfs.new, res)
		SSHConnection.create_ssh_command = create_ssh_command
		if not ok then
			error(new_conn)
		end
		conn = new_conn
		_connections[key] = conn
	end
	return conn
end

---@param name string
---@return nil|oil.ColumnDefinition
M.get_column = function(name)
	local column = ssh.get_column(name)
	if column and column.perform_action then
		column = vim.tbl_extend("force", column, {
			perform_action = function(action, callback)
				get_connection(action.url):chmod(action.value, M.parse_url(action.url).path, callback)
			end,
		})
	end
	return column
end

---For debugging
M.open_terminal = function()
	local conn = get_connection(vim.api.nvim_buf_get_name(0))
	if conn then
		conn:open_terminal()
	end
end

---@param bufname string
---@return string
M.get_parent = function(bufname)
	local res = M.parse_url(bufname)
	res.path = pathutil.parent(res.path)
	return url_to_str(res)
end

---@param url string
---@param callback fun(url: string)
M.normalize_url = function(url, callback)
	local res = M.parse_url(url)
	local conn = get_connection(url, true)

	local path = res.path
	if path == "" then
		path = "."
	end

	conn:realpath(path, function(err, abspath)
		if err then
			vim.notify(string.format("Error normalizing url %s: %s", url, err), vim.log.levels.WARN)
			callback(url)
		else
			res.path = abspath
			callback(url_to_str(res))
		end
	end)
end

---@param url string
---@param column_defs string[]
---@param callback fun(err?: string, entries?: oil.InternalEntry[], fetch_more?: fun())
M.list = function(url, column_defs, callback)
	local res = M.parse_url(url)
	get_connection(url):list_dir(url, res.path, callback)
end

---@param bufnr integer
---@return boolean
M.is_modifiable = function(bufnr)
	local bufname = vim.api.nvim_buf_get_name(bufnr)
	local conn = get_connection(bufname)
	local dir_meta = conn:get_dir_meta(bufname)
	if not dir_meta then
		-- Directories that don't exist yet are modifiable
		return true
	end
	local meta = conn:get_meta()
	if not meta.user or not meta.groups then
		return false
	end
	if meta.user == "0" then
		return true
	end
	local rwx
	if dir_meta.user == meta.user then
		rwx = bit.rshift(dir_meta.mode, 6)
	elseif vim.tbl_contains(meta.groups, dir_meta.group) then
		rwx = bit.rshift(dir_meta.mode, 3)
	else
		rwx = dir_meta.mode
	end
	return bit.band(rwx, 2) ~= 0
end

---@param action oil.Action
---@return string
M.render_action = function(action)
	if action.type == "create" then
		local ret = string.format("CREATE %s", action.url)
		if action.link then
			ret = ret .. " -> " .. action.link
		end
		return ret
	elseif action.type == "delete" then
		return string.format("DELETE %s", action.url)
	elseif action.type == "move" or action.type == "copy" then
		local src = action.src_url
		local dest = action.dest_url
		if config.get_adapter_by_scheme(src) == M then
			local _, path = util.parse_url(dest)
			assert(path)
			dest = files.to_short_os_path(path, action.entry_type)
		else
			local _, path = util.parse_url(src)
			assert(path)
			src = files.to_short_os_path(path, action.entry_type)
		end
		return string.format("  %s %s -> %s", action.type:upper(), src, dest)
	else
		error(string.format("Bad action type: '%s'", action.type))
	end
end

---@param action oil.Action
---@param cb fun(err: nil|string)
M.perform_action = function(action, cb)
	if action.type == "create" then
		local res = M.parse_url(action.url)
		local conn = get_connection(action.url)
		if action.entry_type == "directory" then
			conn:mkdir(res.path, cb)
		elseif action.entry_type == "link" and action.link then
			conn:mklink(res.path, action.link, cb)
		else
			conn:touch(res.path, cb)
		end
	elseif action.type == "delete" then
		local res = M.parse_url(action.url)
		get_connection(action.url):rm(res.path, cb)
	elseif action.type == "move" then
		local src_adapter = assert(config.get_adapter_by_scheme(action.src_url))
		local dest_adapter = assert(config.get_adapter_by_scheme(action.dest_url))
		if src_adapter ~= M or dest_adapter ~= M then
			return cb("We should never attempt to move across adapters")
		end
		local src_res = M.parse_url(action.src_url)
		local dest_res = M.parse_url(action.dest_url)
		if not url_pods_equal(src_res, dest_res) then
			return cb("Moving between different pods is not supported; copy then delete instead")
		end
		get_connection(action.src_url):mv(src_res.path, dest_res.path, cb)
	elseif action.type == "copy" then
		local src_adapter = assert(config.get_adapter_by_scheme(action.src_url))
		local dest_adapter = assert(config.get_adapter_by_scheme(action.dest_url))
		if src_adapter == M and dest_adapter == M then
			local src_res = M.parse_url(action.src_url)
			local dest_res = M.parse_url(action.dest_url)
			if not url_pods_equal(src_res, dest_res) then
				return cb("Copying between different pods is not supported; copy through a local dir instead")
			end
			get_connection(action.src_url):cp(src_res.path, dest_res.path, cb)
		elseif src_adapter == M then
			local _, path = util.parse_url(action.dest_url)
			assert(path)
			kubectl_cp(M.parse_url(action.src_url), fs.posix_to_os_path(path), cb)
		else
			local _, path = util.parse_url(action.src_url)
			assert(path)
			kubectl_cp(fs.posix_to_os_path(path), M.parse_url(action.dest_url), cb)
		end
	else
		cb(string.format("Bad action type: %s", action.type))
	end
end

M.supported_cross_adapter_actions = { files = "copy" }

---@param bufnr integer
M.read_file = function(bufnr)
	if kubectl_missing() then
		return
	end
	loading.set_loading(bufnr, true)
	local bufname = vim.api.nvim_buf_get_name(bufnr)
	local url = M.parse_url(bufname)
	local basename = pathutil.basename(bufname)
	local cache_dir = vim.fn.stdpath("cache")
	assert(type(cache_dir) == "string")
	local tmpdir = fs.join(cache_dir, "oil")
	fs.mkdirp(tmpdir)
	local fd, tmpfile = vim.uv.fs_mkstemp(fs.join(tmpdir, "k8s_XXXXXX"))
	if fd then
		vim.uv.fs_close(fd)
	end

	vim.system(exec_cmd(url, {}, { "cat", "--", url.path }), { text = false }, function(obj)
		vim.schedule(function()
			if not vim.api.nvim_buf_is_valid(bufnr) then
				vim.uv.fs_unlink(tmpfile)
				return
			end
			loading.set_loading(bufnr, false)
			vim.bo[bufnr].modifiable = true
			vim.cmd.doautocmd({ args = { "BufReadPre", bufname }, mods = { silent = true } })
			if obj.code ~= 0 then
				local err = string.format("kubectl exec cat failed (exit %d)\n%s", obj.code, obj.stderr or "")
				vim.api.nvim_buf_set_lines(bufnr, 0, -1, true, vim.split(vim.trim(err), "\n"))
			else
				local f = assert(io.open(tmpfile, "wb"))
				f:write(obj.stdout or "")
				f:close()
				local tmp_bufnr = vim.fn.bufadd(tmpfile)
				vim.api.nvim_buf_set_lines(bufnr, 0, -1, true, {})
				vim.api.nvim_buf_call(bufnr, function()
					vim.cmd.read({ args = { tmpfile }, mods = { silent = true } })
				end)
				vim.api.nvim_buf_set_lines(bufnr, 0, 1, true, {})
				vim.api.nvim_buf_delete(tmp_bufnr, { force = true })
			end
			vim.uv.fs_unlink(tmpfile)
			vim.bo[bufnr].modified = false
			local filetype = vim.filetype.match({ buf = bufnr, filename = basename })
			if filetype then
				vim.bo[bufnr].filetype = filetype
			end
			vim.cmd.doautocmd({ args = { "BufReadPost", bufname }, mods = { silent = true } })
			vim.keymap.set("n", "gf", M.goto_file, { buffer = bufnr })
		end)
	end)
end

---@param bufnr integer
M.write_file = function(bufnr)
	if kubectl_missing() then
		return
	end
	local bufname = vim.api.nvim_buf_get_name(bufnr)
	local url = M.parse_url(bufname)
	local cache_dir = vim.fn.stdpath("cache")
	assert(type(cache_dir) == "string")
	local tmpdir = fs.join(cache_dir, "oil")
	fs.mkdirp(tmpdir)
	local fd, tmpfile = vim.uv.fs_mkstemp(fs.join(tmpdir, "k8s_XXXXXXXX"))
	if fd then
		vim.uv.fs_close(fd)
	end
	vim.cmd.doautocmd({ args = { "BufWritePre", bufname }, mods = { silent = true } })
	vim.bo[bufnr].modifiable = false
	vim.cmd.write({ args = { tmpfile }, bang = true, mods = { silent = true, noautocmd = true } })
	local tmp_bufnr = vim.fn.bufadd(tmpfile)
	local f = assert(io.open(tmpfile, "rb"))
	local data = f:read("*a")
	f:close()

	-- cat into the existing file (rather than kubectl cp) so its owner and mode are preserved
	local cmd = exec_cmd(url, { "-i" }, { "/bin/sh", "-c", 'cat > "$1"', "sh", url.path })
	vim.system(cmd, { stdin = data }, function(obj)
		vim.schedule(function()
			vim.bo[bufnr].modifiable = true
			if obj.code ~= 0 then
				vim.notify(string.format("Error writing file: %s", vim.trim(obj.stderr or "")), vim.log.levels.ERROR)
			else
				vim.bo[bufnr].modified = false
				vim.cmd.doautocmd({ args = { "BufWritePost", bufname }, mods = { silent = true } })
			end
			vim.uv.fs_unlink(tmpfile)
			vim.api.nvim_buf_delete(tmp_bufnr, { force = true })
		end)
	end)
end

M.goto_file = function()
	local url = M.parse_url(vim.api.nvim_buf_get_name(0))
	local fname = vim.fn.expand("<cfile>")
	local fullpath = fname
	if not fs.is_absolute(fname) then
		local pardir = vim.fs.dirname(url.path)
		fullpath = fs.join(pardir, fname)
	end
	url.path = vim.fs.dirname(fullpath)
	local parurl = url_to_str(url)

	---@cast M oil.Adapter
	util.adapter_list_all(M, parurl, {}, function(err, entries)
		if err then
			vim.notify(string.format("Error finding file '%s': %s", fname, err), vim.log.levels.ERROR)
			return
		end
		assert(entries)
		local name_map = {}
		for _, entry in ipairs(entries) do
			name_map[entry[FIELD_NAME]] = entry
		end

		local basename = vim.fs.basename(fullpath)
		if name_map[basename] then
			url.path = fullpath
			vim.cmd.edit({ args = { url_to_str(url) } })
			return
		end
		for suffix in vim.gsplit(vim.o.suffixesadd, ",", { plain = true, trimempty = true }) do
			local suffixname = basename .. suffix
			if name_map[suffixname] then
				url.path = fullpath .. suffix
				vim.cmd.edit({ args = { url_to_str(url) } })
				return
			end
		end
		vim.notify(string.format("Can't find file '%s'", fname), vim.log.levels.ERROR)
	end)
end

---@param cmd string[]
---@param callback fun(lines: string[])
local function kubectl_lines(cmd, callback)
	vim.system(cmd, { text = true }, function(obj)
		vim.schedule(function()
			if obj.code ~= 0 then
				vim.notify(
					string.format("%s failed: %s", table.concat(cmd, " "), vim.trim(obj.stderr or "")),
					vim.log.levels.ERROR
				)
				return
			end
			callback(vim.split(obj.stdout or "", "\n", { trimempty = true }))
		end)
	end)
end

---@param context string
---@param callback fun(namespace: string)
local function pick_namespace(context, callback)
	kubectl_lines(vim.list_extend(kubectl(context), { "get", "namespaces", "-o", "name" }), function(lines)
		local namespaces = vim.tbl_map(function(line)
			return (line:gsub("^namespace/", ""))
		end, lines)
		vim.ui.select(namespaces, { prompt = string.format("Namespace (%s)", context) }, function(choice)
			if choice then
				callback(choice)
			end
		end)
	end)
end

---@param context string
---@param namespace string
---@param callback fun(pod: string, container: nil|string)
local function pick_pod(context, namespace, callback)
	local jsonpath =
		'{range .items[?(@.status.phase=="Running")]}{.metadata.name}{"\\t"}{.metadata.deletionTimestamp}{"\\t"}{.spec.containers[*].name}{"\\n"}{end}'
	local cmd = vim.list_extend(kubectl(context, namespace), { "get", "pods", "-o", "jsonpath=" .. jsonpath })
	kubectl_lines(cmd, function(lines)
		local pods = {}
		for _, line in ipairs(lines) do
			local name, deleting, containers = unpack(vim.split(line, "\t"))
			if deleting == "" then
				table.insert(pods, { name = name, containers = vim.split(containers or "", " ", { trimempty = true }) })
			end
		end
		if vim.tbl_isempty(pods) then
			vim.notify(string.format("No running pods in %s/%s", context, namespace), vim.log.levels.WARN)
			return
		end
		vim.ui.select(pods, {
			prompt = string.format("Pod (%s/%s)", context, namespace),
			format_item = function(pod)
				return pod.name
			end,
		}, function(pod)
			if not pod then
				return
			end
			if #pod.containers <= 1 then
				return callback(pod.name, nil)
			end
			vim.ui.select(pod.containers, { prompt = "Container" }, function(container)
				if container then
					callback(pod.name, container)
				end
			end)
		end)
	end)
end

---Pick a pod (and container if it has several) and open it in oil.
---@param opts {namespace?: string, pick_context?: boolean}
M.open = function(opts)
	if kubectl_missing() then
		return
	end
	opts = opts or {}
	local function with_context(context)
		local function with_namespace(namespace)
			pick_pod(context, namespace, function(pod, container)
				local target = container and (pod .. ":" .. container) or pod
				require("oil").open(
					string.format("%s%s/%s/%s/", config.adapter_to_scheme.k8s, context, namespace, target)
				)
			end)
		end
		if opts.namespace then
			with_namespace(opts.namespace)
		else
			pick_namespace(context, with_namespace)
		end
	end

	if opts.pick_context then
		kubectl_lines({ "kubectl", "config", "get-contexts", "-o", "name" }, function(contexts)
			vim.ui.select(contexts, { prompt = "Context" }, function(choice)
				if choice then
					with_context(choice)
				end
			end)
		end)
	else
		kubectl_lines({ "kubectl", "config", "current-context" }, function(lines)
			with_context(lines[1])
		end)
	end
end

return M
