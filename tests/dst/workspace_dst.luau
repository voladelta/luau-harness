--!strict

local real_host = host
local real_json = json

local MIB = 1024 * 1024
local BIG_4_5M = string.rep("A", 4 * MIB + 512 * 1024)
local BIG_3_5M = string.rep("B", 3 * MIB + 512 * 1024)
local BIG_4_0M = string.rep("C", 4 * MIB)
local BIG_OVER_8M = string.rep("D", 8 * MIB + 1)

local M = {}

type Coverage = {
	symlink_rejections: number,
	utf8_rejections: number,
	crash_rollbacks: number,
	cache_hits: number,
	cache_invalidations: number,
	permission_denials: number,
	clip_spills: number,
}

type SeedMetrics = {
	ops: number,
	faults: number,
	virtual_secs: number,
	cov: Coverage,
}

local function new_coverage(): Coverage
	return {
		symlink_rejections = 0,
		utf8_rejections = 0,
		crash_rollbacks = 0,
		cache_hits = 0,
		cache_invalidations = 0,
		permission_denials = 0,
		clip_spills = 0,
	}
end

local function merge_coverage(dst: Coverage, src: Coverage)
	dst.symlink_rejections += src.symlink_rejections
	dst.utf8_rejections += src.utf8_rejections
	dst.crash_rollbacks += src.crash_rollbacks
	dst.cache_hits += src.cache_hits
	dst.cache_invalidations += src.cache_invalidations
	dst.permission_denials += src.permission_denials
	dst.clip_spills += src.clip_spills
end

local function assert_fails(seed: number, label: string, pattern: string, fn: () -> ...any)
	local ok, err = pcall(fn)
	if ok then
		error(("seed=%d [%s]: expected failure matching %q, but succeeded"):format(seed, label, pattern), 0)
	end
	local msg = tostring(err)
	if not msg:find(pattern, 1, true) then
		error(("seed=%d [%s]: expected error containing %q, got: %s"):format(seed, label, pattern, msg), 0)
	end
end

local function find_loop_fn(loop: any, name: string): (...any) -> ...any
	for _, entry in loop.functions do
		if entry.name == name then
			return entry.run
		end
	end
	error("loop function not found: " .. name, 0)
end

local function find_loop_tool(loop: any, name: string): any
	for _, tool in loop.tools do
		if tool.name == name then
			return tool
		end
	end
	error("loop tool not found: " .. name, 0)
end

local function load_overlay(sim: any, overlay_src: string): any
	local chunk: (() -> any)?, err = sim.host.load(overlay_src, "=overlay")
	if not chunk then
		error("failed to load overlay.luau: " .. tostring(err), 0)
	end
	return chunk()
end

local function load_workspace(sim: any, sources: any): any
	local chunk: (() -> any)?, err = sim.host.load(sources.extensions._workspace, "=hx/ext/_workspace")
	if not chunk then
		error("failed to load _workspace.luau: " .. tostring(err), 0)
	end
	return chunk()
end

local function rand_ident(rng: any, min_len: number, max_len: number): string
	local alphabet = "abcdefghijklmnopqrstuvwxyz0123456789"
	local len = rng:int(min_len, max_len)
	local chars: { string } = {}
	for i = 1, len do
		local idx = rng:int(1, #alphabet)
		chars[i] = alphabet:sub(idx, idx)
	end
	return table.concat(chars)
end

local function rand_rel_path(rng: any): string
	local depth = rng:int(1, 4)
	local parts: { string } = {}
	for i = 1, depth do
		local seg = rand_ident(rng, 2, 6)
		if i == depth and rng:chance(0.6) then
			seg ..= "." .. rng:pick({ "txt", "luau", "json", "sh" })
		end
		parts[i] = seg
	end
	return table.concat(parts, "/")
end

local function assert_copies_empty(sim: any, seed: number, label: string)
	local entries, err = sim.vfs.list("/sim/copies")
	if not entries then
		error(("seed=%d [%s]: failed to list /sim/copies: %s"):format(seed, label, tostring(err)), 0)
	end
	if #entries ~= 0 then
		error(("seed=%d [%s]: leaked staged dirs in /sim/copies: %s"):format(
			seed, label, table.concat(entries, ", ")), 0)
	end
end

local function run_workspace_scenario(engine: any, sources: any, seed: number): { hash: string, metrics: SeedMetrics }
	local cov = new_coverage()
	local ops = 0
	local faults = 0

	local no_sandbox_sim = engine.new({
		seed = seed + 17,
		sandboxed = false,
		sources = sources,
	})
	no_sandbox_sim.vfs.write("/sim/project/plain.txt", "hello\n", true)
	local ns_ok, ns_err = no_sandbox_sim.run(function()
		local workspace = load_workspace(no_sandbox_sim, sources)
		ops += 1
		assert_fails(seed, "spawn_requires_sandbox", "workspace requires the sandbox", function()
			workspace.spawn("/sim/copies/blocked", { "plain.txt" }, function()
				return "unreachable"
			end)
		end)
		assert(no_sandbox_sim.vfs.stat("/sim/copies/blocked") == nil,
			("seed=%d: unsandboxed spawn created copy dir"):format(seed))
		return true
	end)
	if not ns_ok then
		error(("workspace_dst unsandboxed check failed on seed=%d: %s"):format(seed, tostring(ns_err)), 0)
	end

	local fault_mode: string? = nil
	local chmod_recursive_seen = false
	local rm_recursive_seen = false

	local sim = engine.new({
		seed = seed,
		sandboxed = true,
		sources = sources,
		on_sh = function(_proc: any, command: any, _opts: any, _rng: any): { [string]: any }?
			if type(command) ~= "table" or #command == 0 then
				return nil
			end
			local prog = command[1]
			if prog == "chmod" and command[2] == "-R" then
				chmod_recursive_seen = true
			elseif prog == "rm" and command[2] == "-rf" then
				rm_recursive_seen = true
			end
			if fault_mode == "mkdir_root" and prog == "mkdir" and command[2] == "-m" then
				faults += 1
				return { out = "injected mkdir -m failure", code = 1, latency_ticks = 1 }
			elseif fault_mode == "mkdir_empty" and prog == "mkdir" and command[2] == "-p" then
				faults += 1
				return { out = "injected mkdir -p failure", code = 1, latency_ticks = 1 }
			elseif fault_mode == "chmod_exec" and prog == "chmod" and command[2] == "u+x" then
				faults += 1
				return { out = "injected chmod u+x failure", code = 1, latency_ticks = 1 }
			elseif fault_mode == "rm_cleanup" and prog == "rm" then
				faults += 1
				return { out = "injected rm cleanup failure", code = 1, latency_ticks = 1 }
			end
			return nil
		end,
	})

	local ok, err = sim.run(function()
		local rng = sim.rng
		local workspace = load_workspace(sim, sources)

		assert_fails(seed, "validate_non_table", "expected a list of relative paths", function()
			workspace.validate("a.txt" :: any)
		end)
		assert_fails(seed, "validate_non_string", "invalid workspace path", function()
			workspace.validate({ 123 :: any })
		end)
		ops += 2

		local bad_paths: { string } = {
			"",
			"/abs/path.txt",
			"/" .. rand_ident(rng, 2, 5),
			"a//b.txt",
			rand_ident(rng, 2, 4) .. "//" .. rand_ident(rng, 2, 4),
			"trailing/",
			rand_ident(rng, 2, 4) .. "/",
			".",
			"./file.txt",
			"dir/./file.txt",
			"dir/.",
			"..",
			"../escape.txt",
			"dir/../file.txt",
			"dir/..",
			"nul\0byte.txt",
			rand_ident(rng, 2, 4) .. "\0" .. rand_ident(rng, 2, 4),
		}
		for _, bad in bad_paths do
			ops += 1
			assert_fails(seed, "validate_bad_" .. tostring(#bad), "invalid workspace path", function()
				workspace.validate({ "ok.txt", bad })
			end)
		end

		local sparse_gap: any = { [1] = "a.txt", [3] = "b.txt" }
		assert_fails(seed, "validate_sparse_gap", "list of relative paths", function()
			workspace.validate(sparse_gap)
		end)
		local sparse_offset: any = { [2] = "a.txt" }
		assert_fails(seed, "validate_sparse_offset", "list of relative paths", function()
			workspace.validate(sparse_offset)
		end)
		local keyed: any = { [1] = "a.txt", extra = "b.txt" }
		assert_fails(seed, "validate_keyed", "list of relative paths", function()
			workspace.validate(keyed)
		end)
		ops += 3

		local valid_list: { string } = {}
		local valid_count = rng:int(3, 7)
		for _ = 1, valid_count do
			table.insert(valid_list, rand_rel_path(rng))
		end
		table.insert(valid_list, ".hx/nested/a..b/file.luau")
		workspace.validate({})
		workspace.validate(valid_list)
		workspace.validate(valid_list, table.clone(valid_list))
		ops += 3

		local swapped = table.clone(valid_list)
		swapped[1], swapped[2] = swapped[2], swapped[1]
		if swapped[1] == swapped[2] then
			swapped[1] = swapped[1] .. "_diff"
		end
		assert_fails(seed, "validate_expected_order", "agent paths already set", function()
			workspace.validate(swapped, valid_list)
		end)
		local shorter = table.clone(valid_list)
		table.remove(shorter)
		assert_fails(seed, "validate_expected_shorter", "agent paths already set", function()
			workspace.validate(shorter, valid_list)
		end)
		local longer = table.clone(valid_list)
		table.insert(longer, "extra.txt")
		assert_fails(seed, "validate_expected_longer", "agent paths already set", function()
			workspace.validate(longer, valid_list)
		end)
		ops += 3

		local app_body = ("return %d\n"):format(rng:int(1, 100000))
		local nested_body = "nested-" .. rand_ident(rng, 8, 16) .. "\n"
		local script_body = "#!/bin/sh\necho " .. rand_ident(rng, 4, 8) .. "\n"
		local readme_body = "plain non-exec file\n"

		assert(sim.vfs.write("/sim/project/src/app.luau", app_body, true))
		assert(sim.vfs.write("/sim/project/data/deep/item.txt", nested_body, true))
		assert(sim.vfs.write("/sim/project/bin/script.sh", script_body, true))
		sim.vfs.chmod("/sim/project/bin/script.sh", "u+x")
		assert(sim.vfs.write("/sim/project/bin/readme.txt", readme_body, true))
		sim.vfs.ensure_dir("/sim/project/empty_dir")
		sim.vfs.ensure_dir("/sim/project/nested_empty/inner")

		local orig_script_stat = assert(sim.vfs.stat("/sim/project/bin/script.sh"))
		assert(orig_script_stat.mode == "0755", ("seed=%d: expected 0755 on source script"):format(seed))

		local stage_ok_dir = ("/sim/copies/stage-%d-ok"):format(seed)
		local cid = workspace.spawn(
			stage_ok_dir,
			{ "src", "src/app.luau", "data", "bin", "empty_dir", "nested_empty" },
			function(expected_dir: string, exp_app: string, exp_nested: string, exp_script: string): string
				assert(sim.host.cwd == expected_dir, "child cwd mismatch: " .. tostring(sim.host.cwd))
				assert(assert(sim.host.read("src/app.luau")) == exp_app, "staged app mismatch")
				assert(assert(sim.host.read("data/deep/item.txt")) == exp_nested, "staged nested mismatch")
				assert(assert(sim.host.read("bin/script.sh")) == exp_script, "staged script mismatch")
				local st_exec: any = assert(sim.host.stat("bin/script.sh"))
				assert(st_exec.mode == "0755", "staged script lost execute bit: " .. tostring(st_exec.mode))
				local st_plain: any = assert(sim.host.stat("bin/readme.txt"))
				assert(st_plain.mode == "0644", "staged plain file got wrong mode: " .. tostring(st_plain.mode))
				local st_empty: any = assert(sim.host.stat("empty_dir"))
				assert(st_empty.type == "dir", "empty_dir not staged as dir")
				local empty_list: any = assert(sim.host.list("empty_dir"))
				assert(#empty_list == 0, "empty_dir should be empty")
				local st_inner: any = assert(sim.host.stat("nested_empty/inner"))
				assert(st_inner.type == "dir", "nested_empty/inner not staged")
				assert(sim.host.write("src/app.luau", "return -1\n"))
				assert(sim.host.write("artifacts/out.txt", "child-output\n"))
				return "staged-verified"
			end,
			stage_ok_dir,
			app_body,
			nested_body,
			script_body
		)
		ops += 1

		local reaped, returned, text = sim.host.wait()
		assert(reaped == cid, ("seed=%d: unexpected reaped child %s"):format(seed, tostring(reaped)))
		assert(returned == true and text == "staged-verified",
			("seed=%d: child failed: %s"):format(seed, tostring(text)))
		assert(assert(sim.vfs.read("/sim/project/src/app.luau")) == app_body,
			("seed=%d: child write leaked to project"):format(seed))
		assert(sim.vfs.stat("/sim/project/artifacts/out.txt") == nil,
			("seed=%d: child artifact leaked to project"):format(seed))
		assert(assert(sim.vfs.read(stage_ok_dir .. "/artifacts/out.txt")) == "child-output\n",
			("seed=%d: child artifact missing in staged dir"):format(seed))

		local rm_ok, rm_err = workspace.remove(stage_ok_dir)
		assert(rm_ok and rm_err == nil, ("seed=%d: workspace.remove failed: %s"):format(seed, tostring(rm_err)))
		assert(sim.vfs.stat(stage_ok_dir) == nil, ("seed=%d: staged dir survived remove"):format(seed))
		assert(chmod_recursive_seen and rm_recursive_seen,
			("seed=%d: workspace.remove did not invoke chmod -R and rm -rf"):format(seed))
		assert_copies_empty(sim, seed, "after_normal_remove")
		ops += 1

		local ro_dir = ("/sim/copies/ro-%d"):format(seed)
		assert(sim.vfs.write(ro_dir .. "/a/b/c/locked.txt", "readonly data", true))
		sim.vfs.deny_write(ro_dir .. "/a/b/c/locked.txt", true)
		local ro_ok, ro_err = workspace.remove(ro_dir)
		sim.vfs.deny_write(ro_dir .. "/a/b/c/locked.txt", false)
		assert(ro_ok and ro_err == nil, ("seed=%d: remove nested readonly failed: %s"):format(seed, tostring(ro_err)))
		assert(sim.vfs.stat(ro_dir) == nil, ("seed=%d: readonly tree survived remove"):format(seed))
		assert_copies_empty(sim, seed, "after_ro_remove")
		ops += 1

		assert(sim.vfs.symlink("/sim/project/sym_file.luau", "src/app.luau"))
		assert(sim.vfs.symlink("/sim/project/sym_dir", "src"))
		assert(sim.vfs.write("/sim/project/dir_with_sym/good.txt", "ok", true))
		assert(sim.vfs.symlink("/sim/project/dir_with_sym/bad_link", "../src/app.luau"))

		assert_fails(seed, "spawn_top_symlink", "workspace link: sym_file.luau", function()
			workspace.spawn(("/sim/copies/sym1-%d"):format(seed), { "src/app.luau", "sym_file.luau" }, function()
				return ""
			end)
		end)
		cov.symlink_rejections += 1
		assert_copies_empty(sim, seed, "after_top_symlink")

		assert_fails(seed, "spawn_dir_component_symlink", "workspace link: sym_dir", function()
			workspace.spawn(("/sim/copies/sym2-%d"):format(seed), { "sym_dir/app.luau" }, function()
				return ""
			end)
		end)
		cov.symlink_rejections += 1
		assert_copies_empty(sim, seed, "after_dir_symlink")

		assert_fails(seed, "spawn_nested_symlink", "expected a regular file: dir_with_sym/bad_link", function()
			workspace.spawn(("/sim/copies/sym3-%d"):format(seed), { "dir_with_sym" }, function()
				return ""
			end)
		end)
		cov.symlink_rejections += 1
		assert_copies_empty(sim, seed, "after_nested_symlink")
		ops += 3

		fault_mode = "mkdir_root"
		assert_fails(seed, "spawn_mkdir_root_fault", "mkdir failed", function()
			workspace.spawn(("/sim/copies/f-root-%d"):format(seed), { "src/app.luau" }, function()
				return ""
			end)
		end)
		fault_mode = nil
		assert_copies_empty(sim, seed, "after_mkdir_root_fault")

		fault_mode = "mkdir_empty"
		assert_fails(seed, "spawn_mkdir_empty_fault", "mkdir failed", function()
			workspace.spawn(("/sim/copies/f-empty-%d"):format(seed), { "src/app.luau", "empty_dir" }, function()
				return ""
			end)
		end)
		fault_mode = nil
		assert_copies_empty(sim, seed, "after_mkdir_empty_fault")

		fault_mode = "chmod_exec"
		assert_fails(seed, "spawn_chmod_exec_fault", "chmod failed", function()
			workspace.spawn(("/sim/copies/f-chmod-%d"):format(seed), { "src/app.luau", "bin/script.sh" }, function()
				return ""
			end)
		end)
		fault_mode = nil
		assert_copies_empty(sim, seed, "after_chmod_exec_fault")

		assert_fails(seed, "spawn_host_spawn_bad_fn", "host.spawn: expected function", function()
			workspace.spawn(("/sim/copies/f-badfn-%d"):format(seed), { "src/app.luau" }, ("not-a-fn" :: any))
		end)
		assert_copies_empty(sim, seed, "after_bad_fn_fault")

		local inside_dir = ("/sim/project/.tmp-inside-%d"):format(seed)
		assert_fails(seed, "spawn_inside_project", "cwd must be outside the project", function()
			workspace.spawn(inside_dir, { "src/app.luau" }, function()
				return ""
			end)
		end)
		assert(sim.vfs.stat(inside_dir) == nil, ("seed=%d: failed inside-project stage dir leaked"):format(seed))

		local rm_fail_dir = ("/sim/copies/f-rm-%d"):format(seed)
		fault_mode = "rm_cleanup"
		assert_fails(seed, "spawn_cleanup_rm_fault", "cleanup: injected rm cleanup failure", function()
			workspace.spawn(rm_fail_dir, { "src/app.luau", "sym_file.luau" }, function()
				return ""
			end)
		end)
		fault_mode = nil
		local cleaned, clean_err = workspace.remove(rm_fail_dir)
		assert(cleaned and clean_err == nil, ("seed=%d: manual cleanup failed: %s"):format(seed, tostring(clean_err)))
		assert_copies_empty(sim, seed, "after_rm_cleanup_fault")
		ops += 6

		local utf8_text = "hello café 世界 " .. rand_ident(rng, 5, 10) .. "\n"
		assert(sim.vfs.write("/sim/project/out/a.txt", utf8_text, true))
		assert(sim.vfs.write("/sim/project/out/b.txt", "second\n", true))
		local collected = workspace.collect({ "out/a.txt", "out/b.txt", "out/a.txt", "out/b.txt" })
		assert(collected["out/a.txt"] == utf8_text and collected["out/b.txt"] == "second\n",
			("seed=%d: collect mismatch"):format(seed))
		local key_count = 0
		for _ in collected do
			key_count += 1
		end
		assert(key_count == 2, ("seed=%d: collect failed to deduplicate"):format(seed))
		ops += 1

		local bad_utf8_samples = { "\255\254", "ok\255\254tail", "\192\128bad", "\224\128\128" }
		assert(sim.vfs.write("/sim/project/out/invalid.bin", rng:pick(bad_utf8_samples), true))
		assert_fails(seed, "collect_invalid_utf8", "invalid UTF-8 artifact: out/invalid.bin", function()
			workspace.collect({ "out/a.txt", "out/invalid.bin" })
		end)
		cov.utf8_rejections += 1
		ops += 1

		assert(sim.vfs.write("/sim/home/secret.txt", "top-secret\n", true))
		assert(sim.vfs.symlink("/sim/project/out/esc_abs", "/sim/home/secret.txt"))
		assert(sim.vfs.symlink("/sim/project/out/esc_rel", "../../home/secret.txt"))
		assert_fails(seed, "collect_escape_abs_link", "outside cwd", function()
			workspace.collect({ "out/esc_abs" })
		end)
		cov.symlink_rejections += 1
		assert_fails(seed, "collect_escape_rel_link", "outside cwd", function()
			workspace.collect({ "out/esc_rel" })
		end)
		cov.symlink_rejections += 1
		assert_fails(seed, "collect_escape_dotdot", "outside cwd", function()
			workspace.collect({ "../home/secret.txt" })
		end)
		ops += 3

		assert(sim.vfs.write("/sim/project/out/big_a.txt", BIG_4_5M, true))
		assert(sim.vfs.write("/sim/project/out/big_fit.txt", BIG_3_5M, true))
		assert(sim.vfs.write("/sim/project/out/big_over.txt", BIG_4_0M, true))
		assert(sim.vfs.write("/sim/project/out/big_single.txt", BIG_OVER_8M, true))

		assert_fails(seed, "collect_over_8mib_single", "exceeds max_bytes", function()
			workspace.collect({ "out/big_single.txt" })
		end)
		assert_fails(seed, "collect_over_8mib_pair", "exceeds max_bytes", function()
			workspace.collect({ "out/big_a.txt", "out/big_over.txt" })
		end)
		local exact_col = workspace.collect({ "out/big_a.txt", "out/big_fit.txt", "out/big_a.txt" })
		assert(#exact_col["out/big_a.txt"] == #BIG_4_5M and #exact_col["out/big_fit.txt"] == #BIG_3_5M,
			("seed=%d: exact 8 MiB collect failed"):format(seed))
		assert_fails(seed, "collect_over_8mib_one_byte", "exceeds max_bytes", function()
			workspace.collect({ "out/big_a.txt", "out/big_fit.txt", "out/b.txt" })
		end)
		sim.vfs.remove("/sim/project/out/big_a.txt")
		sim.vfs.remove("/sim/project/out/big_fit.txt")
		sim.vfs.remove("/sim/project/out/big_over.txt")
		sim.vfs.remove("/sim/project/out/big_single.txt")
		ops += 3

		assert(sim.stats().active_children == 0, ("seed=%d: leaked child processes"):format(seed))
		return true
	end)

	if not ok then
		error(("workspace_dst _workspace scenario failed on seed=%d: %s\n%s"):format(seed, tostring(err), sim.dump(40)), 0)
	end

	return {
		hash = no_sandbox_sim.hash() .. ":" .. sim.hash(),
		metrics = {
			ops = ops,
			faults = faults,
			virtual_secs = no_sandbox_sim.now() + sim.now(),
			cov = cov,
		},
	}
end

local function make_relative_target(from_dir: string, to_abs: string): string
	local function split_nonempty(p: string): { string }
		local out: { string } = {}
		for part in p:gmatch("[^/]+") do
			table.insert(out, part)
		end
		return out
	end
	local a = split_nonempty(from_dir)
	local b = split_nonempty(to_abs)
	local same = 0
	while same < #a and same < #b and a[same + 1] == b[same + 1] do
		same += 1
	end
	local rel: { string } = {}
	for _ = same + 1, #a do
		table.insert(rel, "..")
	end
	for i = same + 1, #b do
		table.insert(rel, b[i])
	end
	if #rel == 0 then
		return "."
	end
	return table.concat(rel, "/")
end

local function run_files_scenario(engine: any, sources: any, seed: number): { hash: string, metrics: SeedMetrics }
	local cov = new_coverage()
	local ops = 0
	local faults = 0

	local sim = engine.new({
		seed = seed + 313,
		sources = sources,
	})

	local ok, err = sim.run(function()
		local rng = sim.rng
		local loop = sim.load_loop()
		local files = loop.ext("_files")

		local subdirs = {
			"/sim/project/r0",
			"/sim/project/r0/a",
			"/sim/project/r0/a/b",
			"/sim/project/r1",
			"/sim/project/r1/x",
			"/sim/project/r2/m/n",
		}
		for _, d in subdirs do
			sim.vfs.ensure_dir(d)
		end

		for case_idx = 1, 10 do
			local target_dir = rng:pick(subdirs)
			local target_abs = target_dir .. ("/leaf_%d.txt"):format(case_idx)
			assert(sim.vfs.write(target_abs, ("payload-%d-%d"):format(seed, case_idx), true))

			local chain_len = rng:int(1, 7)
			local chain: { string } = {}
			for h = 1, chain_len do
				local d = rng:pick(subdirs)
				chain[h] = d .. ("/lnk_%d_%d"):format(case_idx, h)
			end
			chain[chain_len + 1] = target_abs

			for h = 1, chain_len do
				local link_path = chain[h]
				local link_dir = link_path:match("^(.*)/[^/]+$") or "/sim/project"
				local next_abs = chain[h + 1]
				local raw_target: string
				if rng:chance(0.45) then
					raw_target = next_abs
				else
					raw_target = make_relative_target(link_dir, next_abs)
					if rng:chance(0.35) then
						raw_target = "./" .. raw_target
					end
				end
				assert(sim.vfs.symlink(link_path, raw_target))
			end

			local resolved, st = files.resolve(chain[1])
			assert(resolved == target_abs and st ~= nil and st.type == "file",
				("seed=%d case=%d: resolve mismatch: got %s expected %s"):format(seed, case_idx, resolved, target_abs))

			local lim = rng:int(0, chain_len - 1)
			local partial, pst = files.resolve(chain[1], lim)
			assert(partial == chain[lim + 1] and pst ~= nil and pst.type == "link",
				("seed=%d case=%d lim=%d: partial resolve mismatch: got %s expected %s"):format(
					seed, case_idx, lim, partial, chain[lim + 1]))

			local exact, est = files.resolve(chain[1], chain_len)
			assert(exact == target_abs and est ~= nil and est.type == "file",
				("seed=%d case=%d: exact limit resolve mismatch"):format(seed, case_idx))
			ops += 3
		end

		assert(sim.vfs.write("/sim/project/deep/a/b/file.txt", "deep-file", true))
		assert(sim.vfs.write("/sim/project/deep/a/sibling.txt", "deep-sibling", true))
		assert(sim.vfs.symlink("/sim/project/shortcut_b", "deep/a/b"))
		assert(sim.vfs.symlink("/sim/project/deep/a/b/up_link", "../sibling.txt"))

		local res_sib, st_sib = files.resolve("/sim/project/shortcut_b/../sibling.txt")
		assert(res_sib == "/sim/project/deep/a/sibling.txt" and st_sib ~= nil and st_sib.type == "file",
			("seed=%d: .. through dir symlink failed: %s"):format(seed, res_sib))

		local res_round, st_round = files.resolve("/sim/project/shortcut_b/../../a/b/./file.txt")
		assert(res_round == "/sim/project/deep/a/b/file.txt" and st_round ~= nil and st_round.type == "file",
			("seed=%d: multi .. through symlink failed: %s"):format(seed, res_round))

		local res_up, st_up = files.resolve("/sim/project/shortcut_b/up_link")
		assert(res_up == "/sim/project/deep/a/sibling.txt" and st_up ~= nil and st_up.type == "file",
			("seed=%d: chained symlink with .. failed: %s"):format(seed, res_up))

		local res_root, st_root = files.resolve("/sim/project/shortcut_b/../../../../../../..")
		assert(res_root == "/" and st_root ~= nil and st_root.type == "dir",
			("seed=%d: root clamp failed: %s"):format(seed, res_root))
		ops += 4

		local hop_target = "/sim/project/hops/h41.txt"
		assert(sim.vfs.write(hop_target, "end-of-41-hops", true))
		for h = 40, 0, -1 do
			local name = ("/sim/project/hops/h%d"):format(h)
			local next_name = if h == 40 then "h41.txt" else ("h%d"):format(h + 1)
			assert(sim.vfs.symlink(name, next_name))
		end

		local ok40, st40 = files.resolve("/sim/project/hops/h1")
		assert(ok40 == hop_target and st40 ~= nil and st40.type == "file",
			("seed=%d: 40-hop chain should resolve, got %s"):format(seed, ok40))

		local fail41, st41 = files.resolve("/sim/project/hops/h0")
		assert(fail41 == "/sim/project/hops/h0" and st41 == nil,
			("seed=%d: 41-hop chain must return absolute, nil; got %s"):format(seed, fail41))

		local explicit41, st_exp41 = files.resolve("/sim/project/hops/h0", 41)
		assert(explicit41 == hop_target and st_exp41 ~= nil and st_exp41.type == "file",
			("seed=%d: explicit limit=41 should resolve 41-hop chain"):format(seed))
		ops += 3

		assert(sim.vfs.symlink("/sim/project/loops/self", "self"))
		local ls_path, ls_stat = files.resolve("/sim/project/loops/self")
		assert(ls_path == "/sim/project/loops/self" and ls_stat == nil,
			("seed=%d: self-loop did not terminate with absolute, nil"):format(seed))

		local cycle_n = rng:int(2, 5)
		for i = 1, cycle_n do
			local cur = ("/sim/project/loops/c%d"):format(i)
			local nxt = if i == cycle_n then 1 else i + 1
			local target = if rng:chance(0.5) then ("/sim/project/loops/c%d"):format(nxt) else ("c%d"):format(nxt)
			assert(sim.vfs.symlink(cur, target))
		end
		local cyc_start = "/sim/project/loops/c1"
		local cyc_path, cyc_stat = files.resolve(cyc_start)
		assert(cyc_path == cyc_start and cyc_stat == nil,
			("seed=%d: %d-cycle did not return absolute, nil"):format(seed, cycle_n))
		ops += 2

		local load = files.loader("dstmod")
		local cfg_path = "data/cfg.json"
		assert(sim.vfs.write("/sim/project/" .. cfg_path, real_json.encode({ version = 1, tag = "init" }), true))

		local parser_a = { kind = "a" }
		local parser_b = { kind = "b" }
		local parse_calls = 0
		local function parse_json(text: string): (any, any)
			parse_calls += 1
			local dec = real_json.decode(text)
			return { decoded = dec, meta = { len = #text } }, { fields = { "version", "tag" } }
		end

		local v1, h1 = load(cfg_path, "cfg", parser_a, parse_json)
		assert(parse_calls == 1, ("seed=%d: first load should parse once"):format(seed))
		assert(v1.decoded.version == 1 and v1.decoded.tag == "init", ("seed=%d: bad parsed value"):format(seed))
		assert(table.isfrozen(v1) and table.isfrozen(v1.decoded) and table.isfrozen(v1.meta),
			("seed=%d: cached value tree not frozen"):format(seed))
		assert(table.isfrozen(h1) and table.isfrozen(h1.fields),
			("seed=%d: cached headers tree not frozen"):format(seed))
		assert_fails(seed, "mutate_frozen_cache", "readonly", function()
			v1.decoded.version = 999
		end)

		local v2, h2 = load(cfg_path, "cfg", parser_a, parse_json)
		assert(parse_calls == 1 and v2 == v1 and h2 == h1,
			("seed=%d: unchanged reload re-parsed instead of hitting cache"):format(seed))
		cov.cache_hits += 1

		local v3, h3 = load(cfg_path, "cfg", parser_b, parse_json)
		assert(parse_calls == 2 and v3 ~= v1 and table.isfrozen(v3) and table.isfrozen(h3),
			("seed=%d: parser identity change did not invalidate cache"):format(seed))
		cov.cache_invalidations += 1

		local v4, h4 = load(cfg_path, "cfg", parser_b, parse_json)
		assert(parse_calls == 2 and v4 == v3 and h4 == h3,
			("seed=%d: second load with parser_b missed cache"):format(seed))
		cov.cache_hits += 1

		assert(sim.vfs.write("/sim/project/" .. cfg_path, real_json.encode({ version = 2, tag = "updated" }), true))
		local v5, _h5 = load(cfg_path, "cfg", parser_b, parse_json)
		assert(parse_calls == 3 and v5.decoded.version == 2 and v5.decoded.tag == "updated" and table.isfrozen(v5),
			("seed=%d: file modification did not invalidate cache"):format(seed))
		cov.cache_invalidations += 1

		local v6 = load(cfg_path, "cfg", parser_b, parse_json)
		assert(parse_calls == 3 and v6 == v5, ("seed=%d: post-update reload missed cache"):format(seed))
		cov.cache_hits += 1

		assert(sim.vfs.symlink("/sim/project/data/cfg_link.json", "cfg.json"))
		local vl1 = load("data/cfg_link.json", "cfg_link", parser_a, parse_json)
		assert(parse_calls == 4 and vl1.decoded.version == 2, ("seed=%d: symlink load failed"):format(seed))
		local vl2 = load("data/cfg_link.json", "cfg_link", parser_a, parse_json)
		assert(parse_calls == 4 and vl2 == vl1, ("seed=%d: symlink load missed cache"):format(seed))
		cov.cache_hits += 1
		assert(sim.vfs.write("/sim/project/" .. cfg_path, real_json.encode({ version = 3, tag = "via-link" }), true))
		local vl3 = load("data/cfg_link.json", "cfg_link", parser_a, parse_json)
		assert(parse_calls == 5 and vl3.decoded.version == 3,
			("seed=%d: target update did not invalidate symlink cache"):format(seed))
		cov.cache_invalidations += 1

		local v_mid = load(cfg_path, "cfg_mid", parser_a, function(text: string): (any, any)
			parse_calls += 1
			assert(sim.vfs.write("/sim/project/" .. cfg_path, real_json.encode({ version = 4, tag = "mid-race" }), true))
			return { decoded = real_json.decode(text) }, { race = true }
		end)
		assert(parse_calls == 6 and v_mid.decoded.version == 3,
			("seed=%d: mid-parse load returned wrong payload"):format(seed))
		assert(not table.isfrozen(v_mid),
			("seed=%d: mid-parse changed file should bypass freeze/cache"):format(seed))
		cov.cache_invalidations += 1

		local v_after_mid = load(cfg_path, "cfg_mid", parser_a, parse_json)
		assert(parse_calls == 7 and v_after_mid.decoded.version == 4 and table.isfrozen(v_after_mid),
			("seed=%d: load after mid-parse race failed to re-parse and cache"):format(seed))
		local v_after_mid2 = load(cfg_path, "cfg_mid", parser_a, parse_json)
		assert(parse_calls == 7 and v_after_mid2 == v_after_mid,
			("seed=%d: cached entry after race did not stick"):format(seed))
		cov.cache_hits += 1

		local cyc_val = load(cfg_path, "cfg_cycle", parser_a, function(_text: string): (any, any)
			parse_calls += 1
			local node: { [string]: any } = { name = "root" }
			node.self = node
			return node, { ok = true }
		end)
		assert(table.isfrozen(cyc_val) and cyc_val.self == cyc_val,
			("seed=%d: cyclic table freeze failed"):format(seed))

		assert_fails(seed, "loader_missing_file", "dstmod.load:", function()
			load("data/missing_file.json", "missing", parser_a, parse_json)
		end)

		sim.vfs.deny_read(cfg_path, true)
		faults += 1
		assert_fails(seed, "loader_denied_file", "Permission denied", function()
			load(cfg_path, "cfg_denied_fresh_key", parser_a, parse_json)
		end)
		cov.permission_denials += 1
		sim.vfs.deny_read(cfg_path, false)
		ops += 13

		return true
	end)

	if not ok then
		error(("workspace_dst _files scenario failed on seed=%d: %s\n%s"):format(seed, tostring(err), sim.dump(40)), 0)
	end

	return {
		hash = sim.hash(),
		metrics = {
			ops = ops,
			faults = faults,
			virtual_secs = sim.now(),
			cov = cov,
		},
	}
end

local function make_structured_file(rng: any, tag: string, use_crlf: boolean): string
	local sep = if use_crlf then "\r\n" else "\n"
	local n_lines = rng:int(3, 8)
	local lines: { string } = {}
	for i = 1, n_lines do
		if i == 1 then
			lines[i] = ("HDR_%s_%d"):format(tag, rng:int(10, 999))
		elseif i % 2 == 0 then
			lines[i] = ("REP_TOKEN line_%d %s"):format(i, rand_ident(rng, 3, 6))
		else
			lines[i] = ("UNIQ_%s_%d %s"):format(tag, i, rand_ident(rng, 3, 8))
		end
	end
	return table.concat(lines, sep) .. sep
end

local function split_lines_no_cr(text: string): { string }
	local out: { string } = {}
	local at = 1
	while at <= #text do
		local nl = text:find("\n", at, true) or (#text + 1)
		local stop = nl - 1
		if stop >= at and text:byte(stop) == 13 then
			stop -= 1
		end
		table.insert(out, text:sub(at, stop))
		at = nl + 1
	end
	return out
end

local function verify_walk_matches_oracle(sim: any, oracle: { [string]: string }, seed: number, label: string)
	local expected_all: { string } = {}
	local expected_txt: { string } = {}
	local expected_depth0: { string } = {}
	for p in oracle do
		table.insert(expected_all, p)
		if p:sub(-4) == ".txt" then
			table.insert(expected_txt, p)
		end
		if not p:find("/", 1, true) then
			table.insert(expected_depth0, p)
		end
	end
	table.sort(expected_all)
	table.sort(expected_txt)
	table.sort(expected_depth0)

	local got_all = assert(sim.host.walk("."))
	assert(table.concat(got_all, "\n") == table.concat(expected_all, "\n"),
		("seed=%d [%s]: walk('.') mismatch\ngot:\n%s\nexpected:\n%s"):format(
			seed, label, table.concat(got_all, "\n"), table.concat(expected_all, "\n")))

	local got_txt = assert(sim.host.walk(".", { glob = "**/*.txt" }))
	assert(table.concat(got_txt, "\n") == table.concat(expected_txt, "\n"),
		("seed=%d [%s]: walk glob mismatch"):format(seed, label))

	local got_d0 = assert(sim.host.walk(".", { depth = 0 }))
	assert(table.concat(got_d0, "\n") == table.concat(expected_depth0, "\n"),
		("seed=%d [%s]: walk depth=0 mismatch"):format(seed, label))

	local root_entries = assert(sim.host.list("."))
	local root_set: { [string]: boolean } = {}
	for _, entry in root_entries do
		root_set[entry] = true
	end
	for _, p in expected_depth0 do
		assert(root_set[p] == true, ("seed=%d [%s]: list('.') missing %s"):format(seed, label, p))
	end
end

local function run_overlay_crash_scenario(
	engine: any,
	sources: any,
	overlay_src: string,
	seed: number
): { hash: string, metrics: SeedMetrics }
	local cov = new_coverage()
	local ops = 0
	local faults = 0

	local sim = engine.new({
		seed = seed + 709,
		sources = sources,
	})

	local ok, err = sim.run(function()
		local rng = sim.rng
		local loop = load_overlay(sim, overlay_src)
		assert(type(loop) == "table" and type(loop.functions) == "table" and type(loop.tools) == "table",
			("seed=%d: overlay did not return a loop module"):format(seed))
		assert(type(loop.Conversation) == "table" and type(loop.ext) == "function",
			("seed=%d: overlay loop missing expected exports"):format(seed))

		local fn_read = find_loop_fn(loop, "read")
		local fn_write = find_loop_fn(loop, "write")
		local fn_edit = find_loop_fn(loop, "edit")
		local lua_tool = find_loop_tool(loop, "lua")

		local function rebind_after_reload()
			loop = load_overlay(sim, overlay_src)
			fn_read = find_loop_fn(loop, "read")
			fn_write = find_loop_fn(loop, "write")
			fn_edit = find_loop_fn(loop, "edit")
			lua_tool = find_loop_tool(loop, "lua")
		end

		local pool: { string } = {
			"alpha.txt",
			"beta.txt",
			"notes.md",
			"sub/gamma.txt",
			"sub/deep/delta.txt",
			"logs/events.txt",
			"crlf.txt",
			"empty.txt",
		}
		local oracle_visible: { [string]: string } = {}
		local oracle_durable: { [string]: string } = {}
		local read_denied: { [string]: boolean } = {}
		local write_denied: { [string]: boolean } = {}

		local function clear_all_denials()
			for _, p in pool do
				if read_denied[p] then
					sim.vfs.deny_read(p, false)
					read_denied[p] = nil
				end
				if write_denied[p] then
					sim.vfs.deny_write(p, false)
					write_denied[p] = nil
				end
			end
		end

		local function do_write(path: string, content: string)
			ops += 1
			if write_denied[path] then
				assert_fails(seed, "write_denied_" .. path, "Permission denied", function()
					fn_write(path, content)
				end)
				cov.permission_denials += 1
				return
			end
			local res = fn_write(path, content)
			assert(res == ("wrote %d bytes to %s"):format(#content, path),
				("seed=%d: unexpected write result: %s"):format(seed, tostring(res)))
			oracle_visible[path] = content
		end

		local function do_read_check(path: string)
			ops += 1
			if read_denied[path] then
				assert_fails(seed, "read_denied_" .. path, "Permission denied", function()
					fn_read(path)
				end)
				cov.permission_denials += 1
				return
			end
			local expected = oracle_visible[path]
			if expected == nil then
				assert_fails(seed, "read_missing_" .. path, "No such file or directory", function()
					fn_read(path)
				end)
				return
			end
			if expected == "" then
				local got = fn_read(path)
				assert(got == "[empty file]", ("seed=%d: expected [empty file], got %s"):format(seed, tostring(got)))
				return
			end
			local lines = split_lines_no_cr(expected)
			if #lines >= 3 and rng:chance(0.5) then
				local offset = rng:int(1, #lines - 1)
				local limit = rng:int(1, math.max(1, #lines - offset))
				local got = fn_read(path, offset, limit)
				local first_expected = ("%d: %s"):format(offset, lines[offset])
				assert(got:find(first_expected, 1, true) ~= nil,
					("seed=%d: paged read missing line %d in %s"):format(seed, offset, path))
				if offset + limit - 1 < #lines then
					assert(got:find("goes on]", 1, true) ~= nil,
						("seed=%d: paged read missing continuation marker"):format(seed))
				end
			else
				local got = fn_read(path)
				local rebuilt: { string } = {}
				for idx, line in lines do
					rebuilt[idx] = ("%d: %s"):format(idx, line)
				end
				assert(got == table.concat(rebuilt, "\n"),
					("seed=%d: full read mismatch on %s"):format(seed, path))
			end
		end

		local function do_edit_op(path: string)
			local current = oracle_visible[path]
			if current == nil or current == "" then
				return
			end
			ops += 1
			if read_denied[path] then
				assert_fails(seed, "edit_read_denied_" .. path, "Permission denied", function()
					fn_edit(path, "HDR_", "EDITED_")
				end)
				cov.permission_denials += 1
				return
			end
			if write_denied[path] then
				local lines = split_lines_no_cr(current)
				if #lines > 0 and lines[1] ~= "" then
					assert_fails(seed, "edit_write_denied_" .. path, "Permission denied", function()
						fn_edit(path, lines[1], lines[1] .. "_DENIED", true)
					end)
					cov.permission_denials += 1
					assert(assert(sim.vfs.read(path)) == current,
						("seed=%d: denied edit mutated file %s"):format(seed, path))
				end
				return
			end

			local mode = rng:int(1, 4)
			if mode == 1 then
				local lines = split_lines_no_cr(current)
				local old_hdr = lines[1]
				local new_hdr = "HDR_ED_" .. rand_ident(rng, 4, 8)
				local msg = fn_edit(path, old_hdr, new_hdr)
				assert(msg == ("replaced 1 occurrence in %s"):format(path),
					("seed=%d: single edit msg mismatch: %s"):format(seed, tostring(msg)))
				local updated = current:gsub(old_hdr:gsub("([^%w])", "%%%1"), new_hdr, 1)
				oracle_visible[path] = updated
				assert(assert(sim.vfs.read(path)) == updated,
					("seed=%d: single edit content mismatch on %s"):format(seed, path))
			elseif mode == 2 and current:find("REP_TOKEN", 1, true) then
				local repl = "REP_" .. rand_ident(rng, 3, 5)
				local updated, expected_count = current:gsub("REP_TOKEN", repl)
				local msg = fn_edit(path, "REP_TOKEN", repl, true)
				assert(msg:find(("replaced %d occurrence"):format(expected_count), 1, true) ~= nil,
					("seed=%d: all=true edit count mismatch: %s"):format(seed, tostring(msg)))
				oracle_visible[path] = updated
				assert(assert(sim.vfs.read(path)) == updated,
					("seed=%d: all=true edit content mismatch on %s"):format(seed, path))
			elseif mode == 3 then
				local lines = split_lines_no_cr(current)
				local old_hdr = lines[1]
				local mid_hdr = "HDR_MID_" .. rand_ident(rng, 3, 6)
				local fin_hdr = "HDR_FIN_" .. rand_ident(rng, 3, 6)
				local msg = fn_edit(path, {
					{ old = old_hdr, new = mid_hdr },
					{ old = mid_hdr, new = fin_hdr },
				})
				assert(msg == ("replaced 2 occurrences in %s"):format(path),
					("seed=%d: multi-edit msg mismatch: %s"):format(seed, tostring(msg)))
				local updated = current:gsub(old_hdr:gsub("([^%w])", "%%%1"), fin_hdr, 1)
				oracle_visible[path] = updated
				assert(assert(sim.vfs.read(path)) == updated,
					("seed=%d: multi-edit content mismatch on %s"):format(seed, path))
			else
				local lines = split_lines_no_cr(current)
				local old_hdr = lines[1]
				assert_fails(seed, "edit_atomic_rollback", "old text not found", function()
					fn_edit(path, {
						{ old = old_hdr, new = "SHOULD_NOT_WRITE" },
						{ old = "MISSING_SENTINEL_" .. tostring(seed), new = "NOPE" },
					})
				end)
				assert(assert(sim.vfs.read(path)) == current,
					("seed=%d: failed multi-edit partially modified %s"):format(seed, path))
			end
		end

		local function do_clip_check()
			ops += 1
			local prev_limit = loop.output_limit
			local test_limit = rng:int(360, 720)
			loop.output_limit = test_limit

			local short_str = "short output " .. rand_ident(rng, 4, 8)
			local sh_head, sh_tail = sim.host.clip(short_str, test_limit)
			assert(sh_head == short_str and sh_tail == nil,
				("seed=%d: host.clip modified short string"):format(seed))

			local row = ("row-%s-0123456789\n"):format(rand_ident(rng, 4, 4))
			local big_str = string.rep(row, 80)
			local c_head, c_tail = sim.host.clip(big_str, test_limit)
			assert(c_tail ~= nil, ("seed=%d: host.clip failed to clip long string"):format(seed))
			assert(#c_head + #(c_tail :: string) <= test_limit,
				("seed=%d: host.clip exceeded limit"):format(seed))
			assert(big_str:sub(1, #c_head) == c_head and big_str:sub(-#(c_tail :: string)) == c_tail,
				("seed=%d: host.clip head/tail mismatch"):format(seed))

			local out_text, failed = lua_tool.run({
				code = ("return string.rep(%q, 80)"):format(row),
			})
			assert(failed == false, ("seed=%d: lua tool clip call failed: %s"):format(seed, out_text))
			assert(#out_text < #big_str, ("seed=%d: lua tool did not clip large output"):format(seed))
			local spill_path = out_text:match("the whole output is in ([^%s%]]+)")
			assert(spill_path ~= nil, ("seed=%d: clipped output missing spill path: %s"):format(seed, out_text))
			local spilled = assert(sim.vfs.read(spill_path :: string))
			assert(spilled == big_str, ("seed=%d: spill file content mismatch"):format(seed))
			cov.clip_spills += 1

			local long_line = string.rep("Z", test_limit + 120)
			assert(sim.vfs.write("/sim/project/.longline.tmp", long_line, true))
			local read_long = fn_read(".longline.tmp")
			assert(read_long:find("only the first", 1, true) ~= nil and read_long:find("are shown", 1, true) ~= nil,
				("seed=%d: read() did not truncate oversized single line"):format(seed))
			sim.vfs.remove("/sim/project/.longline.tmp")

			loop.output_limit = prev_limit
		end

		local function do_sync()
			ops += 1
			sim.vfs.sync()
			oracle_durable = table.clone(oracle_visible)
		end

		local function do_crash_cycle(cycle_tag: string, reload_overlay: boolean)
			clear_all_denials()

			local durable_target = "alpha.txt"
			if oracle_durable[durable_target] == nil then
				do_write(durable_target, make_structured_file(rng, "dur_" .. cycle_tag, false))
				do_sync()
			end
			local overwritten_content = make_structured_file(rng, "unsync_" .. cycle_tag, false)
			if overwritten_content == oracle_durable[durable_target] then
				overwritten_content ..= "extra_unsynced\n"
			end
			do_write(durable_target, overwritten_content)

			local transient_path = ("sub/ephemeral_%s.txt"):format(cycle_tag)
			do_write(transient_path, "unsynced new file " .. cycle_tag .. "\n")
			assert(sim.vfs.stat(transient_path) ~= nil, ("seed=%d: transient file not created"):format(seed))

			sim.vfs.crash()
			faults += 1
			cov.crash_rollbacks += 1
			ops += 1

			assert_fails(seed, "stale_write_after_crash", "has changed since you last read or wrote it", function()
				fn_write(durable_target, "stale overwrite attempt\n")
			end)

			oracle_visible = table.clone(oracle_durable)
			assert(sim.vfs.stat(transient_path) == nil,
				("seed=%d: newly created unsynced file survived crash"):format(seed))
			assert(assert(sim.vfs.read(durable_target)) == oracle_durable[durable_target],
				("seed=%d: durable file did not roll back cleanly"):format(seed))

			for _, p in pool do
				local expected = oracle_durable[p]
				if expected ~= nil then
					local actual = assert(sim.vfs.read(p))
					assert(actual == expected,
						("seed=%d: durable content mismatch after crash on %s"):format(seed, p))
				else
					assert(sim.vfs.stat(p) == nil,
						("seed=%d: unsynced pool file %s survived crash"):format(seed, p))
				end
			end

			verify_walk_matches_oracle(sim, oracle_visible, seed, "post_crash_" .. cycle_tag)
			if reload_overlay then
				rebind_after_reload()
			else
				do_read_check(durable_target)
				do_write(durable_target, oracle_durable[durable_target])
			end
		end

		do_write("alpha.txt", make_structured_file(rng, "init_a", false))
		do_write("sub/gamma.txt", make_structured_file(rng, "init_g", false))
		do_write("crlf.txt", make_structured_file(rng, "init_crlf", true))
		do_write("empty.txt", "")
		do_sync()
		do_read_check("empty.txt")
		do_read_check("crlf.txt")
		do_clip_check()

		local total_steps = 40 + (seed % 17)
		local mid_crash_step = math.floor(total_steps / 2)

		for step = 1, total_steps do
			if step == mid_crash_step then
				do_crash_cycle("mid", true)
				continue
			end

			local roll = rng:int(1, 100)
			local target = rng:pick(pool)

			if roll <= 26 then
				local content = if target == "empty.txt" and rng:chance(0.4)
					then ""
					else make_structured_file(rng, ("s%d"):format(step), target == "crlf.txt")
				do_write(target, content)
			elseif roll <= 48 then
				do_read_check(target)
			elseif roll <= 68 then
				do_edit_op(target)
			elseif roll <= 78 then
				ops += 1
				verify_walk_matches_oracle(sim, oracle_visible, seed, ("step_%d"):format(step))
			elseif roll <= 86 then
				local next_deny = not (read_denied[target] == true)
				sim.vfs.deny_read(target, next_deny)
				read_denied[target] = if next_deny then true else nil
				if next_deny then
					faults += 1
					do_read_check(target)
				end
			elseif roll <= 93 then
				local next_deny = not (write_denied[target] == true)
				sim.vfs.deny_write(target, next_deny)
				write_denied[target] = if next_deny then true else nil
				if next_deny then
					faults += 1
					do_write(target, "denied write probe\n")
				end
			elseif roll <= 97 then
				do_clip_check()
			else
				do_sync()
			end
		end

		do_crash_cycle("final", false)
		clear_all_denials()

		for _, p in pool do
			if oracle_visible[p] ~= nil then
				do_read_check(p)
			end
		end

		return true
	end)

	if not ok then
		error(("workspace_dst overlay_crash scenario failed on seed=%d: %s\n%s"):format(
			seed, tostring(err), sim.dump(40)), 0)
	end

	return {
		hash = sim.hash(),
		metrics = {
			ops = ops,
			faults = faults,
			virtual_secs = sim.now(),
			cov = cov,
		},
	}
end

local function run_seed(engine: any, sources: any, overlay_src: string, seed: number): { hash: string, metrics: SeedMetrics }
	local r_ws = run_workspace_scenario(engine, sources, seed)
	local r_files = run_files_scenario(engine, sources, seed)
	local r_ov = run_overlay_crash_scenario(engine, sources, overlay_src, seed)

	local cov = new_coverage()
	merge_coverage(cov, r_ws.metrics.cov)
	merge_coverage(cov, r_files.metrics.cov)
	merge_coverage(cov, r_ov.metrics.cov)

	return {
		hash = r_ws.hash .. "|" .. r_files.hash .. "|" .. r_ov.hash,
		metrics = {
			ops = r_ws.metrics.ops + r_files.metrics.ops + r_ov.metrics.ops,
			faults = r_ws.metrics.faults + r_files.metrics.faults + r_ov.metrics.faults,
			virtual_secs = r_ws.metrics.virtual_secs + r_files.metrics.virtual_secs + r_ov.metrics.virtual_secs,
			cov = cov,
		},
	}
end

function M.run(engine: any, sources: any, seeds: { number }): {
	passed: number,
	total_ops: number,
	total_faults: number,
	total_virtual_secs: number,
}
	local overlay_src: string? = if type(sources) == "table" and type(sources.overlay) == "string"
		then sources.overlay
		else real_host.read("lua/overlay.luau")
	if not overlay_src then
		error("workspace_dst: cannot read lua/overlay.luau", 0)
	end

	local passed = 0
	local total_ops = 0
	local total_faults = 0
	local total_virtual_secs = 0
	local total_cov = new_coverage()

	for i, seed in seeds do
		local first = run_seed(engine, sources, overlay_src, seed)
		if i <= 3 then
			local replay = run_seed(engine, sources, overlay_src, seed)
			if first.hash ~= replay.hash then
				error(("workspace_dst nondeterministic replay on seed=%d: %s ~= %s"):format(
					seed, first.hash, replay.hash), 0)
			end
		end
		passed += 1
		total_ops += first.metrics.ops
		total_faults += first.metrics.faults
		total_virtual_secs += first.metrics.virtual_secs
		merge_coverage(total_cov, first.metrics.cov)
	end

	if #seeds >= 10 then
		assert(total_cov.symlink_rejections > 0, "workspace_dst coverage: symlink_rejections not exercised")
		assert(total_cov.utf8_rejections > 0, "workspace_dst coverage: utf8_rejections not exercised")
		assert(total_cov.crash_rollbacks > 0, "workspace_dst coverage: crash_rollbacks not exercised")
		assert(total_cov.cache_hits > 0, "workspace_dst coverage: cache_hits not exercised")
		assert(total_cov.cache_invalidations > 0, "workspace_dst coverage: cache_invalidations not exercised")
		assert(total_cov.permission_denials > 0, "workspace_dst coverage: permission_denials not exercised")
		assert(total_cov.clip_spills > 0, "workspace_dst coverage: clip_spills not exercised")
	end

	return {
		passed = passed,
		total_ops = total_ops,
		total_faults = total_faults,
		total_virtual_secs = total_virtual_secs,
	}
end

return M
