-- Behaviour-preserving migration for Hyprland 0.57.
local colors = dofile(os.getenv("HOME") .. "/.config/hypr/colors.lua")
if os.getenv("DESKTOP_TEST") ~= "1" then
	hl.on("hyprland.start", function()
		hl.exec_cmd("hypr-display-mode auto")
	end)
	hl.on("config.reloaded", function()
		-- --verify-config also emits this event, before any output exists.
		if #hl.get_monitors() > 0 then
			hl.exec_cmd("hypr-display-mode auto")
		end
	end)
	-- The wallpaper daemon keeps no cache, so a screen that appears (a dock, the
	-- tablet's TABLET) starts black, and so does one that comes back from
	-- mirroring, which only the other screen's removal announces. Show the image
	-- again on both, once the layout has settled.
	for _, event in ipairs({ "monitor.added", "monitor.removed" }) do
		hl.on(event, function()
			hl.exec_cmd("hypr-display-mode hotplug")
			hl.exec_cmd("wallpaper-show none 1")
		end)
	end
end
hl.monitor({ output = "", mode = "highrr", position = "auto", scale = 1 })
hl.config({
	input = {
		kb_layout = "us",
		kb_variant = "dvorak",
		follow_mouse = 1,
		sensitivity = 0,
		touchpad = {
			natural_scroll = true,
			tap_to_click = true,
			disable_while_typing = true,
			clickfinger_behavior = true,
			scroll_factor = 0.4,
		},
	},
})
hl.device({
	name = "logitech-usb-receiver",
	sensitivity = -0.2,
	accel_profile = "flat",
})
-- Sunshine's virtual keyboard (hosts/main/tablet-streaming.nix) types what the
-- tablet's own layout already produced, sent as US key positions.
hl.device({ name = "libvirtualhid-keyboard", kb_layout = "us", kb_variant = "" })
-- Its touch and pen land on the tablet's own display while there is one; with
-- no TABLET they fall back to the focused screen.
hl.device({ name = "libvirtualhid-touchscreen", output = "TABLET" })
hl.device({ name = "libvirtualhid-pen-tablet", output = "TABLET" })
hl.gesture({ fingers = 3, direction = "horizontal", action = "workspace" })
-- Up opens the overview; down drops the scratch terminal (SUPER+grave, below).
hl.gesture({ fingers = 3, direction = "up", action = function()
	hl.dispatch(hl.dsp.global("quiet-shell:overview"))
end })
hl.gesture({ fingers = 4, direction = "vertical", action = "fullscreen" })
hl.gesture({ fingers = 4, direction = "horizontal", action = "move" })
-- Pinch with three fingers zooms in around the pointer, and back out.
hl.gesture({ fingers = 3, direction = "pinchout", action = "cursorZoom", zoom_level = 2 })
hl.gesture({ fingers = 3, direction = "pinchin", action = "cursorZoom", zoom_level = 1 })
-- With SUPER held, a sideways swipe scrolls a scrolling desktop's columns instead.
hl.gesture({ fingers = 3, direction = "horizontal", mods = "SUPER", action = "scroll_move" })
-- The pointer hides while typing and after 3 s at rest, in every app.
hl.config({ cursor = { hide_on_key_press = true, inactive_timeout = 3 } })
hl.config({
	general = {
		gaps_in = 8,
		gaps_out = 12,
		border_size = 2,
		col = { active_border = colors.active, inactive_border = colors.inactive },
		-- Any edge of a floating window resizes, as on other desktops; the grab area
		-- reaches 15px past it. follow_border_resize below keeps tiles out of it.
		resize_on_border = true,
		-- Floating windows stick to the screen edge and to each other, a gap apart.
		snap = { enabled = true, window_gap = 8, monitor_gap = 12, respect_gaps = true },
	},
})
hl.config({ master = {
	mfact = 0.5,
	new_status = "slave",
} })
-- Without this a split can turn on its side when a neighbour resizes.
hl.config({ dwindle = { preserve_split = true } })
-- A window alone keeps its gaps and rounding but needs no border to show focus.
hl.workspace_rule({ workspace = "w[tv1]", border_size = 0 })
hl.config({
	decoration = {
		rounding = 12,
		blur = {
			enabled = true,
			size = 4,
			passes = 2,
			new_optimizations = true,
			ignore_opacity = false,
			xray = true,
			vibrancy = 0.17,
			vibrancy_darkness = 0.2,
			noise = 0.012,
		},
		shadow = {
			enabled = true,
			range = 20,
			render_power = 3,
			color = colors.shadow,
		},
	},
})
-- The eDP panel's EDID claims HDR, so by default a fullscreen app that tags its
-- surface (Chromium does) flips the panel into HDR and SDR content turns washed-out grey.
hl.config({ render = { cm_auto_hdr = 0 } })
hl.config({ misc = {
	vrr = 2,
	-- Before the wallpaper unit draws, or while a theme switch restarts it, show the
	-- theme's background instead of a random default wallpaper. After a login that is
	-- the wallpaper itself (modules/nixos/profiles/login-screen).
	disable_hyprland_logo = os.getenv("HYPRLAND_BACKGROUND") == nil,
	force_default_wallpaper = 0,
	disable_splash_rendering = true,
	background_color = colors.background,
	-- A viewer started from kitty (imv, mpv, zathura) takes the terminal's tile and
	-- gives it back on close. Agents run in kitty too, so one opening a viewer hides
	-- its terminal until the viewer closes.
	enable_swallow = true,
	swallow_regex = "^kitty$",
	swallow_exception_regex = "^wev$",
	-- A link opened from kitty brings the browser forward.
	focus_on_activate = true,
} })
hl.config({ animations = {
	enabled = true,
} })
hl.curve("smooth", { type = "bezier", points = { { 0.22, 1.00 }, { 0.36, 1.00 } } })
hl.curve("snappy", { type = "bezier", points = { { 0.16, 1.00 }, { 0.30, 1.00 } } })
hl.curve("spring", { type = "bezier", points = { { 0.18, 0.90 }, { 0.16, 1.05 } } })
hl.curve("momentum", { type = "bezier", points = { { 0.40, 0.00 }, { 0.10, 1.00 } } })
hl.animation({ leaf = "windows", enabled = true, speed = 2.5, bezier = "spring", style = "popin 90%" })
hl.animation({ leaf = "windowsIn", enabled = true, speed = 2.5, bezier = "spring", style = "popin 90%" })
hl.animation({ leaf = "windowsOut", enabled = true, speed = 2.2, bezier = "smooth", style = "popin 95%" })
hl.animation({ leaf = "windowsMove", enabled = true, speed = 2.5, bezier = "smooth" })
hl.animation({ leaf = "border", enabled = true, speed = 6, bezier = "smooth" })
hl.animation({ leaf = "fade", enabled = true, speed = 3.0, bezier = "smooth" })
hl.animation({ leaf = "fadeIn", enabled = true, speed = 3.0, bezier = "smooth" })
hl.animation({ leaf = "fadeOut", enabled = true, speed = 2.5, bezier = "smooth" })
hl.animation({ leaf = "workspaces", enabled = true, speed = 3.0, bezier = "smooth", style = "slidefade 12%" })
hl.animation({ leaf = "specialWorkspace", enabled = true, speed = 3.0, bezier = "momentum", style = "slidevert" })
hl.animation({ leaf = "layers", enabled = true, speed = 3.0, bezier = "smooth", style = "fade" })
-- No zoom when a screen appears: the login screen hands over on a still picture.
hl.animation({ leaf = "monitorAdded", enabled = false })
-- Pinch zoom (gestures above) eases in and out.
hl.animation({ leaf = "zoomFactor", enabled = true, speed = 3, bezier = "smooth" })
-- Desktop mode (SUPER+D) makes windows float, as on macOS or Windows. New windows open
-- in the middle, open ones lift out where they are, and focus follows clicks instead of
-- the pointer. Leaving it tiles everything again except dialogs and tools.
-- It survives a config reload through a file in this compositor's own runtime dir,
-- so a new session starts tiled.
local desktop_state = (os.getenv("XDG_RUNTIME_DIR") or "/tmp")
	.. "/hypr/"
	.. (os.getenv("HYPRLAND_INSTANCE_SIGNATURE") or "")
	.. "/desktop-mode"
local desktop_rule = hl.window_rule({
	name = "desktop-mode",
	enabled = false,
	match = { float = false },
	float = true,
	center = true,
	size = "monitor_w*0.6 monitor_h*0.7",
})
-- Rules declared later win, so the specific ones below override desktop mode.

-- Small tools and dialogs float over the work instead of taking a tile. The keep-float
-- tag leaves them floating when desktop mode ends.
hl.window_rule({
	name = "float-tools",
	match = { class = "^(org\\.pulseaudio\\.pavucontrol|\\.?blueman-manager(-wrapped)?|nm-connection-editor|xdg-desktop-portal-gtk)$" },
	float = true,
	center = true,
	size = "monitor_w*0.45 monitor_h*0.55",
	tag = "+keep-float",
})
-- Notes (SUPER+SHIFT+N) open as a note pad over the work, not a tile.
hl.window_rule({
	name = "float-notes",
	match = { class = "^quiet-notes$" },
	float = true,
	center = true,
	size = "monitor_w*0.4 monitor_h*0.6",
	tag = "+keep-float",
})
hl.window_rule({ name = "float-dialogs", match = { modal = true }, float = true, center = true, tag = "+keep-float" })
hl.window_rule({ name = "float-progress", match = { title = "^File Operation Progress$" }, float = true, tag = "+keep-float" })
-- Picture-in-Picture sits in the corner on every desktop.
hl.window_rule({
	name = "picture-in-picture",
	match = { title = "^Picture-in-Picture$" },
	float = true,
	pin = true,
	keep_aspect_ratio = true,
	size = "monitor_w*0.25 monitor_w*0.140625",
	move = "monitor_w-window_w-24 monitor_h-window_h-24",
	tag = "+keep-float",
})

local function kept_floating(w)
	local tags = type(w.tags) == "table" and table.concat(w.tags, " ") or tostring(w.tags or "")
	return w.pinned or tags:find("keep-float", 1, true) ~= nil
end
-- Floats a window at a comfortable size in the middle of its screen.
local function float_centred(w)
	hl.dispatch(hl.dsp.window.float({ action = "enable", window = w }))
	local m = w.monitor
	if m then
		hl.dispatch(hl.dsp.window.resize({ x = math.floor(m.width / m.scale * 0.6), y = math.floor(m.height / m.scale * 0.7), window = w }))
	end
	hl.dispatch(hl.dsp.window.center({ window = w }))
end

-- Hyprland offers border resizing for every window, so a lone tiled browser showed
-- resize arrows at its edge that do nothing useful. Tiles resize with SUPER+right-drag;
-- the border grab is on only while the window in focus floats (or all of them do, in
-- desktop mode). Focus follows the pointer when tiling, so that is the hovered one.
local border_resize = true
local function follow_border_resize()
	local w = hl.get_active_window()
	local want = desktop_rule:is_enabled() or (w ~= nil and w.floating == true)
	if want ~= border_resize then
		border_resize = want
		hl.config({ general = { resize_on_border = want } })
	end
end
hl.on("window.active", follow_border_resize)
hl.on("window.update_state", follow_border_resize)
hl.on("window.close", follow_border_resize)

local function apply_desktop(on)
	desktop_rule:set_enabled(on)
	hl.config({ input = { follow_mouse = on and 2 or 1 } })
	follow_border_resize()
end
local function xy(v)
	return v.x or v[1], v.y or v[2]
end
local function set_desktop(on)
	apply_desktop(on)
	-- Read every tile before lifting any, since each lift re-tiles the rest.
	local changing = {}
	for _, w in ipairs(hl.get_windows()) do
		if w.floating ~= on and (on or not kept_floating(w)) then
			local x, y = xy(w.at)
			local width, height = xy(w.size)
			changing[#changing + 1] = { w = w, x = x, y = y, width = width, height = height }
		end
	end
	for _, c in ipairs(changing) do
		hl.dispatch(hl.dsp.window.float({ action = on and "enable" or "disable", window = c.w }))
		-- Floating on its own lands at the last floating size, so put it back where it was.
		-- Resize keeps the centre, so it goes first.
		if on then
			hl.dispatch(hl.dsp.window.resize({ x = c.width, y = c.height, window = c.w }))
			hl.dispatch(hl.dsp.window.move({ x = c.x, y = c.y, window = c.w }))
		end
	end
	local f = io.open(desktop_state, "w")
	if f then
		f:write(on and "1" or "0")
		f:close()
	end
	-- Shown on the shell's HUD, like volume: a glance, not a notification to keep.
	hl.exec_cmd("quiet-shell-ipc desktopMode " .. tostring(on))
end
local function desktop_on()
	return desktop_rule:is_enabled()
end
do
	local f = io.open(desktop_state, "r")
	if f then
		apply_desktop(f:read("a") == "1")
		f:close()
	end
end

-- Apps' own minimise buttons and taskbars ask through this event. Hiding the window on
-- the shell's workspace makes the dock show it as minimised, and click brings it back.
hl.on("window.minimize", function(w, minimized)
	if not w then
		return
	end
	if minimized ~= false then
		hl.dispatch(hl.dsp.window.move({ window = w, workspace = "special:minimized", follow = false }))
	elseif w.workspace and w.workspace.name == "special:minimized" then
		hl.dispatch(hl.dsp.window.move({ window = w, workspace = hl.get_active_workspace().id, follow = true }))
	end
end)

hl.bind("SUPER + Return", hl.dsp.exec_cmd("kitty"))
hl.bind("SUPER + apostrophe", hl.dsp.window.close())
hl.bind("SUPER + b", hl.dsp.exec_cmd("firefox"))
hl.bind("SUPER + BackSpace", hl.dsp.exec_cmd("hyprlock"))
hl.bind("SUPER + Escape", hl.dsp.global("quiet-shell:system"))
hl.bind("SUPER + SHIFT + n", hl.dsp.global("quiet-shell:notes"))
hl.bind("SUPER + c", hl.dsp.global("quiet-shell:controls"))
hl.bind("SUPER + W", hl.dsp.global("quiet-shell:pin"))
hl.bind("SUPER + Space", hl.dsp.global("quiet-shell:spotlight"))
hl.bind("SUPER + n", hl.dsp.global("quiet-shell:notifications"))
hl.bind("SUPER + a", hl.dsp.global("quiet-shell:agents"))
hl.bind("SUPER + o", hl.dsp.global("quiet-shell:overview"))
hl.bind("SUPER + Tab", hl.dsp.global("quiet-shell:switcher"))
hl.bind("SUPER + SHIFT + Tab", hl.dsp.global("quiet-shell:switcher-back"))
-- Releasing SUPER ends the switcher. The release bind misses it while Tab is still down,
-- which a quick tap often leaves, and the key event alone missed some long holds, so both
-- send it; a second one does nothing. Transparent, or pressing Tab cancels the release.
-- 133 and 134 are the SUPER keys. The switcher leaves the keyboard here, so Escape (9)
-- cancels it this way too.
hl.bind("SUPER + Super_L", hl.dsp.global("quiet-shell:switcher-done"), { release = true, transparent = true })
hl.on("input.keyboard.key", function(keycode, _, pressed)
	if pressed == 0 and (keycode == 133 or keycode == 134) then
		hl.dispatch(hl.dsp.global("quiet-shell:switcher-done"))
	elseif pressed == 1 and keycode == 9 then
		hl.dispatch(hl.dsp.global("quiet-shell:switcher-cancel"))
	end
end)
hl.bind("SUPER + SHIFT + s", hl.dsp.global("quiet-shell:screenshot"))
hl.bind("SUPER + slash", hl.dsp.global("quiet-shell:shortcuts"))
-- The dock from the keyboard: SUPER+E puts the keyboard on it, SUPER+ALT+1 to 9 go
-- straight to that app, counted from the left.
hl.bind("SUPER + e", hl.dsp.global("quiet-shell:dock"))
for i = 1, 9 do
	hl.bind("SUPER + ALT + " .. i, hl.dsp.global("quiet-shell:dock" .. i))
end
hl.bind("SUPER + minus", hl.dsp.window.move({ workspace = "special:minimized", follow = false }))
hl.layer_rule({ name = "quiet-glass", match = { namespace = "quiet-shell" }, blur = true, ignore_alpha = 0.02 })
-- SUPER+M changes the layout of this desktop only: dwindle, master, scrolling. The
-- choice survives a config reload the way desktop mode does; a new session starts
-- every desktop on dwindle.
local layouts = { "dwindle", "master", "scrolling" }
local layout_state = (os.getenv("XDG_RUNTIME_DIR") or "/tmp")
	.. "/hypr/"
	.. (os.getenv("HYPRLAND_INSTANCE_SIGNATURE") or "")
	.. "/desktop-layouts"
local desktop_layouts = {}
do
	local f = io.open(layout_state, "r")
	if f then
		for id, layout in f:read("a"):gmatch("(%d+)=(%a+)") do
			desktop_layouts[id] = layout
			hl.workspace_rule({ workspace = id, layout = layout })
		end
		f:close()
	end
end
hl.bind("SUPER + M", function()
	local ws = hl.get_active_workspace()
	if not ws or ws.special then
		return
	end
	local next = layouts[1]
	for i, name in ipairs(layouts) do
		if name == ws.tiled_layout then
			next = layouts[i % #layouts + 1]
		end
	end
	local id = tostring(ws.id)
	hl.workspace_rule({ workspace = id, layout = next })
	desktop_layouts[id] = next
	local f = io.open(layout_state, "w")
	if f then
		for k, v in pairs(desktop_layouts) do
			f:write(k, "=", v, "\n")
		end
		f:close()
	end
	hl.exec_cmd("quiet-shell-ipc layout " .. next)
end)
-- Scrolling: step the column's width through 1/3, 1/2, 2/3 and full.
-- Master: swap the focused window into the big spot.
hl.bind("SUPER + ALT + period", hl.dsp.layout("colresize +conf"))
hl.bind("SUPER + ALT + comma", hl.dsp.layout("colresize -conf"))
hl.bind("SUPER + ALT + Return", hl.dsp.layout("swapwithmaster master"))
-- A terminal that drops over whatever is open and keeps running when hidden.
-- SUPER+grave or three fingers down; the first use starts it.
hl.workspace_rule({ workspace = "special:scratch", gaps_out = 60 })
local function scratch()
	if #hl.get_workspace_windows("special:scratch") == 0 then
		hl.dispatch(hl.dsp.exec_cmd("kitty --class scratch", { workspace = "special:scratch" }))
	end
	hl.dispatch(hl.dsp.workspace.toggle_special("scratch"))
end
hl.bind("SUPER + grave", scratch)
hl.gesture({ fingers = 3, direction = "down", action = scratch })
-- Click hints over any app, as Tridactyl does in Firefox: type a label to click what is
-- under it. SUPER+G labels the controls the focused window describes to screen readers
-- (packages/click-hints), SUPER+CTRL+G right-clicks them. SUPER+SHIFT+G does that for
-- every window in view and the bar. An app that describes nothing gets labels on
-- whatever looks clickable in an image of it, and kitty labels its own links. Escape or
-- the same keys again cancel.
--
-- The labels are a still picture over every desktop, so they are only right while the
-- windows stay as they were: anything that moves, resizes, opens, closes or switches
-- them, and any click or scroll, takes the labels away. So does SUPER, which no label
-- uses.
hl.layer_rule({ name = "hints", match = { namespace = "^selection$" }, no_anim = true })
local hints_screen, hints_watch
local hints_up, hints_shut, hints_after = false, false, nil
local hints_pointer = {}
local function screen_now()
	local active = hl.get_active_window()
	local parts = { active and active.address or "" }
	for _, m in ipairs(hl.get_monitors()) do
		for _, ws in ipairs({ m.active_workspace or false, m.active_special_workspace or false }) do
			if ws then
				parts[#parts + 1] = m.name .. ws.name
				for _, w in ipairs(ws:get_windows()) do
					parts[#parts + 1] = string.format("%s %d %d %d %d", w.address, w.at.x, w.at.y, w.size.x, w.size.y)
				end
			end
		end
	end
	return table.concat(parts, "|")
end
local function hints_watching(on)
	if hints_watch then
		hints_watch:set_enabled(on)
	end
	for _, bind in ipairs(hints_pointer) do
		bind:set_enabled(on)
	end
end
local function hints_close()
	hints_watching(false)
	hl.exec_cmd("pkill -x wl-kbptr")
end
for _, button in ipairs({ "mouse:272", "mouse:273", "mouse:274", "mouse_down", "mouse_up" }) do
	hints_pointer[#hints_pointer + 1] = hl.bind(button, hints_close, { non_consuming = true })
end
hints_watching(false)
-- The overlay closes before its own click is sent, so that click never counts as one here.
hl.on("layer.opened", function(layer)
	if layer and layer.namespace == "selection" and hints_screen then
		-- Made here because a timer made while the config loads crashes --verify-config.
		hints_watch = hints_watch
			or hl.timer(function()
				if screen_now() ~= hints_screen then
					hints_close()
				end
			end, { timeout = 50, type = "repeat" })
		hints_up = true
		hints_watching(true)
	end
end)
hl.on("layer.closed", function(layer)
	if layer and layer.namespace == "selection" then
		hints_up = false
		hints_watching(false)
		if hints_after then
			hl.timer(hints_after, { timeout = 1, type = "oneshot" })
			hints_after = nil
		end
	end
end)
hl.on("input.keyboard.key", function(keycode, _, pressed)
	if keycode == 133 or keycode == 134 then
		hints_shut = pressed == 1 and hints_up
		if hints_shut then
			hints_close()
		end
	end
end)
local function hints(cmd)
	return function()
		-- This SUPER already closed them, so the same keys again only cancel.
		if hints_shut then
			hints_shut = false
			return
		end
		hints_screen = screen_now()
		hl.exec_cmd("pkill -x wl-kbptr || exec " .. cmd)
	end
end
hl.bind("SUPER + g", hints("click-hints left"))
hl.bind("SUPER + SHIFT + g", hints("click-hints left --all"))
hl.bind("SUPER + CTRL + g", hints("click-hints right"))
-- Hyprland keeps the focus on the click hints while they are up, and they take a moment
-- to close, so a focus key pressed over them waits for that.
for key, direction in pairs({ h = "left", j = "down", k = "up", l = "right" }) do
	hl.bind("SUPER + " .. key, function()
		local function go()
			hl.dispatch(hl.dsp.focus({ direction = direction }))
		end
		if hints_up then
			hints_after = go
		else
			go()
		end
	end)
end
hl.bind("SUPER + SHIFT + h", hl.dsp.window.move({ direction = "left" }))
hl.bind("SUPER + SHIFT + j", hl.dsp.window.move({ direction = "down" }))
hl.bind("SUPER + SHIFT + k", hl.dsp.window.move({ direction = "up" }))
hl.bind("SUPER + SHIFT + l", hl.dsp.window.move({ direction = "right" }))
hl.bind("SUPER + CTRL + h", hl.dsp.window.resize({ x = -60, y = 0, relative = true }), { repeating = true })
hl.bind("SUPER + CTRL + j", hl.dsp.window.resize({ x = 0, y = 60, relative = true }), { repeating = true })
hl.bind("SUPER + CTRL + k", hl.dsp.window.resize({ x = 0, y = -60, relative = true }), { repeating = true })
hl.bind("SUPER + CTRL + l", hl.dsp.window.resize({ x = 60, y = 0, relative = true }), { repeating = true })
hl.config({ binds = { drag_center_window = false } })
local drag_window = hl.bind("SUPER + mouse:272", hl.dsp.window.drag(), { mouse = true })
-- A sole tile would only lift and drop back into the same place. Keep floating
-- windows draggable and allow rearranging workspaces with two or more tiles.
local function follow_drag_window()
	local w = hl.get_active_window()
	local count = 0
	if w and not w.floating then
		for _, other in ipairs(hl.get_windows()) do
			if not other.floating and other.workspace and w.workspace and other.workspace.id == w.workspace.id then
				count = count + 1
			end
		end
	end
	drag_window:set_enabled(w ~= nil and (w.floating or count > 1))
end
-- Open/close signals can precede the final window list. Read it on the next tick.
for _, event in ipairs({ "window.active", "window.open", "window.close", "window.update_state", "window.move_to_workspace", "workspace.active" }) do
	hl.on(event, function()
		hl.timer(follow_drag_window, { timeout = 1, type = "oneshot" })
	end)
end
follow_drag_window()
hl.bind("SUPER + mouse:273", hl.dsp.window.resize(), { mouse = true })
hl.bind("SUPER + 1", hl.dsp.focus({ workspace = 1 }))
hl.bind("SUPER + 2", hl.dsp.focus({ workspace = 2 }))
hl.bind("SUPER + 3", hl.dsp.focus({ workspace = 3 }))
hl.bind("SUPER + 4", hl.dsp.focus({ workspace = 4 }))
hl.bind("SUPER + 5", hl.dsp.focus({ workspace = 5 }))
hl.bind("SUPER + 6", hl.dsp.focus({ workspace = 6 }))
hl.bind("SUPER + 7", hl.dsp.focus({ workspace = 7 }))
hl.bind("SUPER + 8", hl.dsp.focus({ workspace = 8 }))
hl.bind("SUPER + 9", hl.dsp.focus({ workspace = 9 }))
hl.bind("SUPER + 0", hl.dsp.focus({ workspace = 10 }))
hl.bind("SUPER + SHIFT + 1", hl.dsp.window.move({ workspace = 1 }))
hl.bind("SUPER + SHIFT + 2", hl.dsp.window.move({ workspace = 2 }))
hl.bind("SUPER + SHIFT + 3", hl.dsp.window.move({ workspace = 3 }))
hl.bind("SUPER + SHIFT + 4", hl.dsp.window.move({ workspace = 4 }))
hl.bind("SUPER + SHIFT + 5", hl.dsp.window.move({ workspace = 5 }))
hl.bind("SUPER + SHIFT + 6", hl.dsp.window.move({ workspace = 6 }))
hl.bind("SUPER + SHIFT + 7", hl.dsp.window.move({ workspace = 7 }))
hl.bind("SUPER + SHIFT + 8", hl.dsp.window.move({ workspace = 8 }))
hl.bind("SUPER + SHIFT + 9", hl.dsp.window.move({ workspace = 9 }))
hl.bind("SUPER + SHIFT + 0", hl.dsp.window.move({ workspace = 10 }))
hl.bind("XF86MonBrightnessUp", hl.dsp.global("quiet-shell:brightnessUp"))
hl.bind("XF86MonBrightnessDown", hl.dsp.global("quiet-shell:brightnessDown"))
hl.bind("XF86AudioRaiseVolume", hl.dsp.global("quiet-shell:volumeUp"))
hl.bind("XF86AudioLowerVolume", hl.dsp.global("quiet-shell:volumeDown"))
hl.bind("XF86AudioMute", hl.dsp.global("quiet-shell:mute"))
hl.bind("XF86AudioMicMute", hl.dsp.global("quiet-shell:micMute"))
hl.bind("XF86AudioPlay", hl.dsp.global("quiet-shell:mediaPlayPause"))
hl.bind("XF86AudioPause", hl.dsp.global("quiet-shell:mediaPlayPause"))
hl.bind("XF86AudioNext", hl.dsp.global("quiet-shell:mediaNext"))
hl.bind("XF86AudioPrev", hl.dsp.global("quiet-shell:mediaPrevious"))
-- The touchpad key arrives as Launch8 on this Lenovo.
hl.bind("XF86Launch8", hl.dsp.global("quiet-shell:touchpad"))
hl.bind("XF86TouchpadToggle", hl.dsp.global("quiet-shell:touchpad"))
hl.bind("SUPER + V", hl.dsp.global("quiet-shell:clipboard"))
-- A ringing timer or alarm: stop it, or restart the timer (snooze the alarm).
hl.bind("SUPER + x", hl.dsp.global("quiet-shell:timerStop"))
hl.bind("SUPER + r", hl.dsp.global("quiet-shell:timerRestart"))
-- Floating lifts the window to the middle at a usable size, so the change is visible.
hl.bind("SUPER + T", function()
	local w = hl.get_active_window()
	if not w then
		return
	end
	if w.floating then
		hl.dispatch(hl.dsp.window.float({ action = "disable", window = w }))
	else
		float_centred(w)
	end
end)
hl.bind("SUPER + D", function()
	set_desktop(not desktop_on())
end)
-- Maximise fills the desktop and keeps the shell; fullscreen covers everything.
hl.bind("SUPER + F", hl.dsp.window.fullscreen({ mode = "maximized", action = "toggle" }))
hl.bind("SUPER + SHIFT + F", hl.dsp.window.fullscreen({ mode = "fullscreen", action = "toggle" }))
if os.getenv("DESKTOP_TEST") ~= "1" then
	hl.on("hyprland.start", function()
		hl.exec_cmd(
			"dbus-update-activation-environment --systemd XDG_SESSION_TYPE MOZ_ENABLE_WAYLAND NIXOS_OZONE_WL LIBVA_DRIVER_NAME AQ_DRM_DEVICES __GLX_VENDOR_LIBRARY_NAME"
		)
		-- Hidden on the shell's workspace: the dock shows it as minimised, ready to raise.
		-- The rule covers this launch only, so opening Spotify later still shows it.
		hl.exec_cmd("hypr-spotify-autostart", { workspace = "special:minimized silent" })
	end)
end
