-- The compositor under the login screen (default.nix): one full-screen
-- surface, no key bindings, so there is nothing to reach without logging in.
-- Input matches home/files/hypr/hyprland.lua, so a password types the same.
hl.monitor({ output = "", mode = "highrr", position = "auto", scale = 1 })
hl.config({
	input = {
		kb_layout = "us",
		kb_variant = "dvorak",
		touchpad = { natural_scroll = true, tap_to_click = true, clickfinger_behavior = true },
	},
	cursor = { hide_on_key_press = true, inactive_timeout = 3 },
	misc = {
		disable_hyprland_logo = true,
		force_default_wallpaper = 0,
		disable_splash_rendering = true,
		background_color = "rgb(000000)",
	},
	animations = { enabled = false },
	xwayland = { enabled = false },
	ecosystem = { no_update_news = true, no_donation_nag = true },
})
hl.on("hyprland.start", function()
	hl.exec_cmd(os.getenv("LOGIN_UI"))
end)
