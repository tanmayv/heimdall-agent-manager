package main

// macOS tray: an NSStatusItem in the menu bar of an Accessory (no Dock icon)
// NSApplication. The status bar classes are not wrapped by core:sys/darwin/Foundation,
// so they are messaged through the Objective-C runtime directly. Each menu
// entry's tag is its Tray_Action; the action selector is registered on NSObject,
// so the NSApplication (nil target -> responder chain) receives it.
//
// The menu is a lean native NSMenu:
//
//   [app icon] Ninjy Bridge         >   Restart Bridge / Re-enroll... / View Logs / - / Uninstall...
//              * Connected
//   ---
//   Ninjy Bridge  0.5.156          Cmd-C  (copies version, bridge id, hub, status)
//   ---
//   Update to 0.5.157                     (only while a newer release is offered)
//   Open Ninjy
//   ---
//   Close Ninjy Tray               Cmd-Q
//
// Icons: a monochrome rings glyph per level (scripts/brand/gen-icons.sh) is
// embedded and made into a template NSImage of 18 pt, so macOS tints it like
// the other menu-bar icons (light/dark/tinted bars, highlighted state). Status
// is a shape badge: none (ok), hollow (warning), filled (error). A level whose
// image cannot be made shows the SF Symbol instead, with the reason logged.

import "base:intrinsics"
import "core:fmt"
import "core:strings"
import "core:time"
import NS "core:sys/darwin/Foundation"
import bridgesvc "odin_test:lib/bridgesvc"

@(objc_class = "NSStatusBar")
Tray_NS_Status_Bar :: struct {using _: NS.Object}
@(objc_class = "NSStatusItem")
Tray_NS_Status_Item :: struct {using _: NS.Object}
@(objc_class = "NSStatusBarButton")
Tray_NS_Button :: struct {using _: NS.Object}
@(objc_class = "NSAlert")
Tray_NS_Alert :: struct {using _: NS.Object}
@(objc_class = "NSMutableAttributedString")
Tray_NS_Attributed :: struct {using _: NS.Object}
@(objc_class = "NSFont")
Tray_NS_Font :: struct {using _: NS.Object}
@(objc_class = "NSColor")
Tray_NS_Color :: struct {using _: NS.Object}
@(objc_class = "NSPasteboard")
Tray_NS_Pasteboard :: struct {using _: NS.Object}

// Tag of "copy version details"; Tray_Action tags are 0 ..< len(Tray_Action).
@(private = "file")
TRAY_COPY_TAG :: 1000
// macOS wording of the entries (title case, as in the system menus).
@(private = "file")
TRAY_MAC_LABELS := [bridgesvc.Tray_Action]string {
	.Open_Heimdall = "Open Ninjy",
	.Update        = "Update",
	.Restart       = "Restart Bridge",
	.Reenroll      = "Re-enroll…",
	.View_Logs     = "View Logs",
	.Uninstall     = "Uninstall…",
	.Quit          = "Close Ninjy Tray",
}

@(private = "file")
tray_app: ^NS.Application
@(private = "file")
tray_item: ^Tray_NS_Status_Item
@(private = "file")
tray_header_item: ^NS.MenuItem // icon, "Ninjy Bridge", status; opens the bridge submenu
@(private = "file")
tray_version_item: ^NS.MenuItem
@(private = "file")
tray_items: [bridgesvc.Tray_Action]^NS.MenuItem
@(private = "file")
tray_clicked: Maybe(bridgesvc.Tray_Action)
@(private = "file")
tray_copy_clicked: bool
@(private = "file")
tray_details: string // heap; what the version entry copies
@(private = "file")
tray_have_ui: bool

// 36 px template glyphs drawn at 18 pt: pixel-exact on @2x displays.
@(private = "file")
TRAY_LOGO_PNG := [bridgesvc.Tray_Level][]byte {
	.Ok      = #load("assets/tray/tray-mac-ok.png"),
	.Warning = #load("assets/tray/tray-mac-warning.png"),
	.Error   = #load("assets/tray/tray-mac-error.png"),
}
@(private = "file")
tray_logo: [bridgesvc.Tray_Level]^NS.Image
@(private = "file")
TRAY_APP_PNG := #load("assets/tray/tray-mac-app.png")
@(private = "file")
tray_app_icon: ^NS.Image

// tray_png_image: a retained NSImage of size pt from embedded PNG bytes; nil on failure.
@(private = "file")
tray_png_image :: proc(png: []byte, size: f64, template: bool) -> ^NS.Image {
	data := NS.Data_initWithBytes(NS.Data_alloc(), png)
	if data == nil do return nil
	image := intrinsics.objc_send(^NS.Image, NS.Image_alloc(), "initWithData:", data)
	intrinsics.objc_send(nil, data, "release")
	if image == nil do return nil
	intrinsics.objc_send(nil, image, "setSize:", NS.Size{NS.Float(size), NS.Float(size)})
	intrinsics.objc_send(nil, image, "setTemplate:", NS.BOOL(template))
	return image
}

// tray_load_logo makes the per-level logo images (retained for the process); a
// level that fails keeps nil (SF Symbol) and is logged.
@(private = "file")
tray_load_logo :: proc() {
	for png, level in TRAY_LOGO_PNG {
		tray_logo[level] = tray_png_image(png, 18, true)
		if tray_logo[level] == nil do fmt.eprintfln("ham-bridge tray: %v logo icon unavailable (NSImage from PNG failed); using the SF Symbol", level)
	}
	tray_app_icon = tray_png_image(TRAY_APP_PNG, 32, false)
	if tray_app_icon == nil do fmt.eprintln("ham-bridge tray: app icon unavailable (NSImage from PNG failed); the menu shows no icon")
}

// tray_ns_string: an autoreleased NSString copy of s.
@(private = "file")
tray_ns_string :: proc(s: string) -> ^NS.String {
	c := strings.clone_to_cstring(s, context.temp_allocator)
	return intrinsics.objc_send(^NS.String, NS.String, "stringWithUTF8String:", c)
}

// tray_text: an autoreleased attributed string of s in font, colored color.
@(private = "file")
tray_text :: proc(s: string, font: ^Tray_NS_Font, color: ^Tray_NS_Color) -> ^Tray_NS_Attributed {
	text := intrinsics.objc_send(^Tray_NS_Attributed, intrinsics.objc_send(^Tray_NS_Attributed, Tray_NS_Attributed, "alloc"), "initWithString:", tray_ns_string(s))
	whole := NS.Range{0, intrinsics.objc_send(NS.UInteger, text, "length")}
	// The values of AppKit's NSFontAttributeName / NSForegroundColorAttributeName.
	if font != nil do intrinsics.objc_send(nil, text, "addAttribute:value:range:", tray_ns_string("NSFont"), font, whole)
	if color != nil do intrinsics.objc_send(nil, text, "addAttribute:value:range:", tray_ns_string("NSColor"), color, whole)
	return intrinsics.objc_send(^Tray_NS_Attributed, text, "autorelease")
}

@(private = "file")
tray_font :: proc(size: f64, bold := false) -> ^Tray_NS_Font {
	if bold do return intrinsics.objc_send(^Tray_NS_Font, Tray_NS_Font, "boldSystemFontOfSize:", NS.Float(size))
	return intrinsics.objc_send(^Tray_NS_Font, Tray_NS_Font, "systemFontOfSize:", NS.Float(size))
}

@(private = "file")
Tray_Color :: enum {Secondary, Green, Orange, Red}

// tray_color: a dynamic system color (adapts to light/dark and the highlight).
@(private = "file")
tray_color :: proc(c: Tray_Color) -> ^Tray_NS_Color {
	switch c {
	case .Secondary: return intrinsics.objc_send(^Tray_NS_Color, Tray_NS_Color, "secondaryLabelColor")
	case .Green:     return intrinsics.objc_send(^Tray_NS_Color, Tray_NS_Color, "systemGreenColor")
	case .Orange:    return intrinsics.objc_send(^Tray_NS_Color, Tray_NS_Color, "systemOrangeColor")
	case .Red:       return intrinsics.objc_send(^Tray_NS_Color, Tray_NS_Color, "systemRedColor")
	}
	return nil
}

// tray_set_title sets item's title from parts joined in one attributed string.
@(private = "file")
tray_set_title :: proc(item: ^NS.MenuItem, parts: ..^Tray_NS_Attributed) {
	all := intrinsics.objc_send(^Tray_NS_Attributed, intrinsics.objc_send(^Tray_NS_Attributed, Tray_NS_Attributed, "alloc"), "init")
	for p in parts do intrinsics.objc_send(nil, all, "appendAttributedString:", p)
	intrinsics.objc_send(nil, item, "setAttributedTitle:", all)
	intrinsics.objc_send(nil, all, "release")
}

@(private = "file")
tray_on_action :: proc "c" (unused: rawptr, name: NS.SEL, sender: ^NS.Object) {
	tag := NS.MenuItem_tag((^NS.MenuItem)(sender))
	if tag == TRAY_COPY_TAG do tray_copy_clicked = true
	else if tag >= 0 && int(tag) < len(bridgesvc.Tray_Action) do tray_clicked = bridgesvc.Tray_Action(tag)
}

// tray_copy_details puts the version details on the general pasteboard.
@(private = "file")
tray_copy_details :: proc() {
	NSPasteboardTypeString :: "public.utf8-plain-text"
	pb := intrinsics.objc_send(^Tray_NS_Pasteboard, Tray_NS_Pasteboard, "generalPasteboard")
	if pb == nil do return
	intrinsics.objc_send(NS.Integer, pb, "clearContents")
	if !intrinsics.objc_send(NS.BOOL, pb, "setString:forType:", tray_ns_string(tray_details), tray_ns_string(NSPasteboardTypeString)) {
		fmt.eprintln("ham-bridge tray: could not copy the version details")
	}
}

// tray_menu_item: a new entry (retained by the menu it is added to).
@(private = "file")
tray_menu_item :: proc(menu: ^NS.Menu, title: string, action: NS.SEL, tag: int, key := "") -> ^NS.MenuItem {
	item := NS.MenuItem_initWithTitle(NS.MenuItem_alloc(), tray_ns_string(title), action, tray_ns_string(key))
	NS.MenuItem_setTag(item, NS.Integer(tag))
	NS.Menu_addItem(menu, item)
	intrinsics.objc_send(nil, item, "release")
	return item
}

@(private = "file")
tray_button :: proc() -> ^Tray_NS_Button {
	return intrinsics.objc_send(^Tray_NS_Button, tray_item, "button")
}

bridge_tray_native_init :: proc(title: string) -> (ok: bool, why: string) {
	tray_app = NS.Application_sharedApplication()
	if tray_app == nil do return false, "no NSApplication (not a GUI session)"
	NS.Application_setActivationPolicy(tray_app, .Accessory)
	NS.Application_finishLaunching(tray_app)
	bar := intrinsics.objc_send(^Tray_NS_Status_Bar, Tray_NS_Status_Bar, "systemStatusBar")
	if bar == nil do return false, "no system status bar"
	NSVariableStatusItemLength :: f64(-1)
	tray_item = intrinsics.objc_send(^Tray_NS_Status_Item, bar, "statusItemWithLength:", NSVariableStatusItemLength)
	if tray_item == nil do return false, "statusItemWithLength failed"
	intrinsics.objc_send(nil, tray_item, "retain")
	tray_have_ui = true
	tray_load_logo()

	sel := NS.MenuItem_registerActionCallback("heimdallTrayAction", tray_on_action)
	menu := NS.Menu_init(NS.Menu_alloc())
	NS.Menu_setAutoenablesItems(menu, false)

	// Header: icon, name and status; its submenu holds the bridge's own actions.
	tray_header_item = tray_menu_item(menu, "Ninjy Bridge", nil, -1)
	if tray_app_icon != nil do intrinsics.objc_send(nil, tray_header_item, "setImage:", tray_app_icon)
	tray_set_title(tray_header_item, tray_text("Ninjy Bridge", tray_font(13, true), nil), tray_text("\nChecking…", tray_font(11), tray_color(.Secondary)))
	sub := NS.Menu_init(NS.Menu_alloc())
	NS.Menu_setAutoenablesItems(sub, false)
	for a in ([]bridgesvc.Tray_Action{.Restart, .Reenroll, .View_Logs, .Uninstall}) {
		if a == .Uninstall do NS.Menu_addItem(sub, NS.MenuItem_separatorItem())
		tray_items[a] = tray_menu_item(sub, TRAY_MAC_LABELS[a], sel, int(a))
	}
	intrinsics.objc_send(nil, tray_header_item, "setSubmenu:", sub)
	intrinsics.objc_send(nil, sub, "release")
	NS.Menu_addItem(menu, NS.MenuItem_separatorItem())

	tray_version_item = tray_menu_item(menu, "Ninjy Bridge", sel, TRAY_COPY_TAG, "c")
	intrinsics.objc_send(nil, tray_version_item, "setToolTip:", tray_ns_string("Copy the version details"))
	NS.Menu_addItem(menu, NS.MenuItem_separatorItem())

	tray_items[.Update] = tray_menu_item(menu, TRAY_MAC_LABELS[.Update], sel, int(bridgesvc.Tray_Action.Update))
	intrinsics.objc_send(nil, tray_items[.Update], "setHidden:", NS.BOOL(true))
	tray_items[.Open_Heimdall] = tray_menu_item(menu, TRAY_MAC_LABELS[.Open_Heimdall], sel, int(bridgesvc.Tray_Action.Open_Heimdall), "o")
	NS.Menu_addItem(menu, NS.MenuItem_separatorItem())
	tray_items[.Quit] = tray_menu_item(menu, TRAY_MAC_LABELS[.Quit], sel, int(bridgesvc.Tray_Action.Quit), "q")
	intrinsics.objc_send(nil, tray_item, "setMenu:", menu)
	intrinsics.objc_send(nil, tray_button(), "setTitle:", tray_ns_string("Ninjy"))
	return true, ""
}

bridge_tray_native_update :: proc(view: bridgesvc.Tray_View, enabled: Bridge_Tray_Enabled) {
	symbol: string
	switch view.level {
	case .Ok:      symbol = "checkmark.circle"
	case .Warning: symbol = "exclamationmark.triangle"
	case .Error:   symbol = "xmark.octagon"
	}
	button := tray_button()
	image := tray_logo[view.level]
	if image != nil {
		intrinsics.objc_send(nil, image, "setAccessibilityDescription:", tray_ns_string(view.title))
	} else {
		// SF Symbols (macOS 11+); older systems keep the text title.
		image = intrinsics.objc_send(^NS.Image, NS.Image, "imageWithSystemSymbolName:accessibilityDescription:", tray_ns_string(symbol), tray_ns_string(view.title))
		if image != nil do intrinsics.objc_send(nil, image, "setTemplate:", NS.BOOL(true))
	}
	if image != nil {
		intrinsics.objc_send(nil, button, "setImage:", image)
		intrinsics.objc_send(nil, button, "setTitle:", tray_ns_string(""))
	} else {
		intrinsics.objc_send(nil, button, "setTitle:", tray_ns_string(strings.concatenate({"Ninjy: ", view.title}, context.temp_allocator)))
	}
	intrinsics.objc_send(nil, button, "setToolTip:", tray_ns_string(view.tooltip))

	dot: ^Tray_NS_Color
	switch view.level {
	case .Ok:      dot = tray_color(.Green)
	case .Warning: dot = tray_color(.Orange)
	case .Error:   dot = tray_color(.Red)
	}
	small := tray_font(11)
	tray_set_title(tray_header_item,
		tray_text("Ninjy Bridge", tray_font(13, true), nil),
		tray_text("\n●", small, dot),
		tray_text(strings.concatenate({" ", view.title}, context.temp_allocator), small, tray_color(.Secondary)))
	tray_set_title(tray_version_item,
		tray_text("Ninjy Bridge   ", tray_font(12), tray_color(.Secondary)),
		tray_text(view.version if view.version != "" else "unknown", tray_font(12, true), nil))
	delete(tray_details)
	tray_details = strings.clone(view.details)

	NS.MenuItem_setTitle(tray_items[.Update], tray_ns_string(bridgesvc.tray_action_label(.Update, view)))
	intrinsics.objc_send(nil, tray_items[.Update], "setHidden:", NS.BOOL(!enabled[.Update]))
	for a in bridgesvc.Tray_Action do NS.MenuItem_setEnabled(tray_items[a], enabled[a])
}

bridge_tray_native_pump :: proc(wait: time.Duration) -> (action: bridgesvc.Tray_Action, clicked: bool) {
	deadline := time.time_add(time.now(), wait)
	for time.diff(time.now(), deadline) > 0 {
		for {
			ev := NS.Application_nextEventMatchingMask(tray_app, NS.EventMaskAny, NS.Date_dateWithTimeIntervalSinceNow(0.02), NS.DefaultRunLoopMode, true)
			if ev == nil do break
			NS.Application_sendEvent(tray_app, ev)
		}
		if tray_copy_clicked {
			tray_copy_clicked = false
			tray_copy_details()
		}
		if a, ok := tray_clicked.?; ok {
			tray_clicked = nil
			return a, true
		}
	}
	return {}, false
}

bridge_tray_native_confirm :: proc(text: string, ok_label: string) -> bool {
	NSAlertFirstButtonReturn :: NS.Integer(1000)
	NS.Application_activateIgnoringOtherApps(tray_app, true)
	alert := intrinsics.objc_send(^Tray_NS_Alert, intrinsics.objc_send(^Tray_NS_Alert, Tray_NS_Alert, "alloc"), "init")
	if alert == nil do return false
	head, _, rest := strings.partition(text, "\n\n")
	intrinsics.objc_send(nil, alert, "setMessageText:", tray_ns_string(head))
	intrinsics.objc_send(nil, alert, "setInformativeText:", tray_ns_string(rest))
	intrinsics.objc_send(nil, alert, "addButtonWithTitle:", tray_ns_string(ok_label))
	intrinsics.objc_send(nil, alert, "addButtonWithTitle:", tray_ns_string("Cancel"))
	r := intrinsics.objc_send(NS.Integer, alert, "runModal")
	intrinsics.objc_send(nil, alert, "release")
	return r == NSAlertFirstButtonReturn
}

bridge_tray_native_shutdown :: proc() {
	if !tray_have_ui do return
	bar := intrinsics.objc_send(^Tray_NS_Status_Bar, Tray_NS_Status_Bar, "systemStatusBar")
	intrinsics.objc_send(nil, bar, "removeStatusItem:", tray_item)
}
