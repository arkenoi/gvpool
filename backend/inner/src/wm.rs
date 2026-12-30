//! The X side of a session: a window manager for exactly one Qubes window.
//!
//! The X screen always has the size of the window that dom0 shows. Main
//! windows fill it, the newest on top; dialogs are centred above them. Menus
//! and other override-redirect windows are left alone. So the whole screen
//! is the window's content, and nothing outside has to know X windows.

use crate::panel::{Click, Panel};
use proto::Msg;
use std::error::Error;
use std::os::fd::{AsRawFd, RawFd};
use x11rb::connection::{Connection, RequestConnection};
use x11rb::protocol::damage::{self, ConnectionExt as _};
use x11rb::protocol::randr::{self, ConnectionExt as _};
use x11rb::protocol::xfixes::{self, ConnectionExt as _};
use x11rb::protocol::xproto::*;
use x11rb::protocol::xtest::ConnectionExt as _;
use x11rb::protocol::Event;
use x11rb::rust_connection::RustConnection;
use x11rb::wrapper::ConnectionExt as _;
use x11rb::{COPY_DEPTH_FROM_PARENT, COPY_FROM_PARENT, CURRENT_TIME, NONE};

pub type Res<T> = Result<T, Box<dyn Error>>;

x11rb::atom_manager! {
    Atoms: AtomsCookie {
        UTF8_STRING, TARGETS, TEXT, CLIPBOARD, GVP_CLIPBOARD, INCR,
        TEXT_UTF8: b"text/plain;charset=utf-8",
        WM_S0, WM_PROTOCOLS, WM_DELETE_WINDOW, WM_TAKE_FOCUS, WM_STATE, WM_CHANGE_STATE,
        _NET_SUPPORTED, _NET_SUPPORTING_WM_CHECK, _NET_ACTIVE_WINDOW, _NET_WM_NAME,
        _NET_WM_STATE, _NET_WM_STATE_FULLSCREEN, _NET_WM_STATE_DEMANDS_ATTENTION, _NET_FRAME_EXTENTS,
        _NET_WM_WINDOW_TYPE, _NET_WM_WINDOW_TYPE_DIALOG, _NET_WM_WINDOW_TYPE_UTILITY,
        _NET_WM_WINDOW_TYPE_SPLASH, _NET_WM_WINDOW_TYPE_NORMAL,
    }
}

const FLAG_FULLSCREEN: u32 = 1;
const FLAG_ATTENTION: u32 = 2;
const FLAG_MINIMIZE: u32 = 4;
/// more damaged rectangles than this at once are reported as one
const MAX_RECTS: usize = 16;

struct Win {
    id: Window,
    dialog: bool,
    owner: Window,
    w: u16,
    h: u16,
    take_focus: bool,
    delete: bool,
    input: bool,
}

pub struct Wm {
    c: RustConnection,
    a: Atoms,
    root: Window,
    /// 1x1, never seen: owns selections and marks the window manager
    helper: Window,
    /// 1x1, put under the pointer while it is outside the Qubes window
    stub: Window,
    max: (u16, u16),
    size: (u16, u16),
    mode: Option<randr::Mode>,
    /// bottom to top
    wins: Vec<Win>,
    sized: bool,
    focused: bool,
    damage: damage::Damage,
    region: xfixes::Region,
    pub damaged: bool,
    ready: bool,
    title: Vec<u8>,
    /// stands before the title
    pub note: Option<&'static str>,
    cursor: u32,
    clip: Vec<u8>,
    time: Timestamp,
    /// messages for the bridge
    pub out: Vec<Msg>,
    pub panel: Panel,
    pub clicks: Vec<Click>,
}

impl Wm {
    pub fn new(display: &str) -> Res<Wm> {
        let (c, n) = RustConnection::connect(Some(display))?;
        let screen = &c.setup().roots[n];
        let (root, max) = (screen.root, (screen.width_in_pixels, screen.height_in_pixels));
        for (name, ext) in [("DAMAGE", damage::X11_EXTENSION_NAME), ("RANDR", randr::X11_EXTENSION_NAME), ("XFIXES", xfixes::X11_EXTENSION_NAME)] {
            c.extension_information(ext)?.ok_or(format!("X server without {name}"))?;
        }
        c.damage_query_version(1, 1)?.reply()?;
        c.randr_query_version(1, 5)?.reply()?;
        c.xfixes_query_version(5, 0)?.reply()?;
        c.xtest_get_version(2, 2)?.reply()?;
        let a = Atoms::new(&c)?.reply()?;
        c.change_window_attributes(root, &ChangeWindowAttributesAux::new().event_mask(EventMask::SUBSTRUCTURE_REDIRECT | EventMask::SUBSTRUCTURE_NOTIFY))?.check()?;

        let ovr = CreateWindowAux::new().override_redirect(1);
        let helper = c.generate_id()?;
        c.create_window(COPY_DEPTH_FROM_PARENT, helper, root, -10, -10, 1, 1, 0, WindowClass::INPUT_OUTPUT, COPY_FROM_PARENT, &ovr.event_mask(EventMask::PROPERTY_CHANGE))?;
        let stub = c.generate_id()?;
        c.create_window(0, stub, root, 0, 0, 1, 1, 0, WindowClass::INPUT_ONLY, COPY_FROM_PARENT, &ovr)?;
        c.set_selection_owner(helper, a.WM_S0, CURRENT_TIME)?;
        for w in [root, helper] {
            c.change_property32(PropMode::REPLACE, w, a._NET_SUPPORTING_WM_CHECK, AtomEnum::WINDOW, &[helper])?;
        }
        c.change_property8(PropMode::REPLACE, helper, a._NET_WM_NAME, a.UTF8_STRING, b"gvp")?;
        let supported = [
            a._NET_SUPPORTING_WM_CHECK, a._NET_ACTIVE_WINDOW, a._NET_WM_NAME, a._NET_WM_STATE, a._NET_WM_STATE_FULLSCREEN,
            a._NET_WM_STATE_DEMANDS_ATTENTION, a._NET_WM_WINDOW_TYPE, a._NET_WM_WINDOW_TYPE_DIALOG, a._NET_WM_WINDOW_TYPE_NORMAL, a._NET_FRAME_EXTENTS,
        ];
        c.change_property32(PropMode::REPLACE, root, a._NET_SUPPORTED, AtomEnum::ATOM, &supported)?;

        // The pointer is drawn by dom0; keys repeat because dom0 repeats them.
        c.xfixes_hide_cursor(root)?;
        c.xfixes_select_cursor_input(root, xfixes::CursorNotifyMask::DISPLAY_CURSOR)?;
        let (damage, region) = (c.generate_id()?, c.generate_id()?);
        c.xfixes_create_region(region, &[])?;
        c.damage_create(damage, root, damage::ReportLevel::NON_EMPTY)?;
        let panel = Panel::new(&c, root)?;
        c.sync()?;
        let mut wm = Wm {
            c, a, root, helper, stub, max, size: max, mode: None, wins: Vec::new(), sized: false, focused: false, damage, region,
            damaged: false, ready: false, title: Vec::new(), note: None, cursor: 0, clip: Vec::new(), time: CURRENT_TIME, out: Vec::new(),
            panel, clicks: Vec::new(),
        };
        wm.keyboard_changed()?;
        Ok(wm)
    }

    pub fn fd(&self) -> RawFd {
        self.c.stream().as_raw_fd()
    }

    pub fn has_windows(&self) -> bool {
        !self.wins.is_empty()
    }

    /// To be called after the keyboard layout was set.
    pub fn keyboard_changed(&mut self) -> Res<()> {
        self.c.change_keyboard_control(&ChangeKeyboardControlAux::new().auto_repeat_mode(AutoRepeatMode::OFF))?;
        Ok(self.c.flush()?)
    }

    /// Handles all pending X events. An error of a single request (a window
    /// that has just gone) is no reason to stop; a lost connection is.
    pub fn events(&mut self) -> Res<()> {
        loop {
            // Flushing can read events, too: ask again afterwards.
            self.c.flush()?;
            let Some(ev) = self.c.poll_for_event()? else { return Ok(()) };
            let r = self.event(ev);
            self.tolerate(r)?;
        }
    }

    /// To be called when the lines of the panel or the screen have changed.
    pub fn show_panel(&mut self) -> Res<()> {
        self.panel.show(&self.c, self.size)?;
        Ok(self.c.flush()?)
    }

    fn tolerate(&self, r: Res<()>) -> Res<()> {
        match r {
            Err(e) if e.downcast_ref::<x11rb::errors::ReplyError>().is_some_and(|e| matches!(e, x11rb::errors::ReplyError::X11Error(_))) => Ok(()),
            r => r,
        }
    }

    fn event(&mut self, ev: Event) -> Res<()> {
        match ev {
            Event::MapRequest(e) => self.manage(e.window)?,
            Event::ConfigureRequest(e) => self.configure_request(&e)?,
            Event::UnmapNotify(e) if e.event == self.root => self.forget(e.window)?,
            Event::DestroyNotify(e) => self.forget(e.window)?,
            Event::DamageNotify(_) => self.damaged = true,
            Event::Expose(e) if e.window == self.panel.win => self.panel.draw(&self.c)?,
            Event::ButtonPress(e) if e.event == self.panel.win && e.detail == 1 => self.clicks.extend(self.panel.click(e.event_x, e.event_y)),
            Event::XfixesCursorNotify(e) => {
                let name = if e.name == NONE { Vec::new() } else { self.c.get_atom_name(e.name)?.reply()?.name };
                let id = crate::cursors::id(std::str::from_utf8(&name).unwrap_or(""));
                if id != self.cursor {
                    self.cursor = id;
                    self.out.push(Msg::words(proto::CURSOR, &[id]));
                }
            }
            Event::PropertyNotify(e) => {
                self.time = e.time;
                if e.atom == self.a.WM_PROTOCOLS || e.atom == u32::from(AtomEnum::WM_HINTS) {
                    self.read_hints(e.window)?;
                } else if e.atom == self.a._NET_WM_NAME || e.atom == u32::from(AtomEnum::WM_NAME) {
                    self.update_title()?;
                }
            }
            Event::ClientMessage(e) => self.client_message(&e)?,
            Event::SelectionRequest(e) => self.selection_request(&e)?,
            Event::SelectionNotify(e) if e.requestor == self.helper => self.selection_arrived(&e)?,
            Event::SelectionClear(e) if e.selection == self.a.CLIPBOARD => self.clip.clear(),
            _ => {}
        }
        Ok(())
    }

    /// Reports what was painted since the last call.
    pub fn report_damage(&mut self) -> Res<()> {
        if !std::mem::take(&mut self.damaged) {
            return Ok(());
        }
        self.c.damage_subtract(self.damage, NONE, self.region)?;
        let r = self.c.xfixes_fetch_region(self.region)?.reply()?;
        let one = [r.extents];
        let rects = if r.rectangles.len() > MAX_RECTS { &one[..] } else { &r.rectangles[..] };
        for r in rects.iter().filter(|r| r.width > 0 && r.height > 0) {
            self.out.push(Msg::words(proto::SHMIMAGE, &[r.x as i32 as u32, r.y as i32 as u32, u32::from(r.width), u32::from(r.height)]));
        }
        if !self.ready && self.has_windows() {
            self.ready = true;
            self.out.push(Msg::new(proto::READY, vec![]));
        }
        Ok(())
    }

    // ---- windows ----

    fn prop32(&self, w: Window, p: Atom, ty: AtomEnum) -> Res<Vec<u32>> {
        Ok(self.c.get_property(false, w, p, Atom::from(ty), 0, 64)?.reply()?.value32().map(|v| v.collect()).unwrap_or_default())
    }

    fn manage(&mut self, id: Window) -> Res<()> {
        if self.wins.iter().any(|w| w.id == id) {
            self.c.map_window(id)?;
            return Ok(());
        }
        let geo = self.c.get_geometry(id)?.reply()?;
        let owner = self.prop32(id, AtomEnum::WM_TRANSIENT_FOR.into(), AtomEnum::WINDOW)?.first().copied().unwrap_or(NONE);
        let types = self.prop32(id, self.a._NET_WM_WINDOW_TYPE, AtomEnum::ATOM)?;
        let small = [self.a._NET_WM_WINDOW_TYPE_DIALOG, self.a._NET_WM_WINDOW_TYPE_UTILITY, self.a._NET_WM_WINDOW_TYPE_SPLASH];
        let dialog = self.has_windows() && (owner != NONE || types.first().is_some_and(|t| small.contains(t)));
        let mut w = Win { id, dialog, owner, w: geo.width, h: geo.height, take_focus: false, delete: false, input: true };
        if !dialog {
            if !self.sized {
                // The browser chose this size from the full screen; from now
                // on the screen is what its first window shows.
                self.sized = true;
                self.set_screen(geo.width, geo.height)?;
                self.report_size(None);
            }
            (w.w, w.h) = self.size;
        }
        self.wins.push(w);
        self.c.change_window_attributes(id, &ChangeWindowAttributesAux::new().event_mask(EventMask::PROPERTY_CHANGE))?;
        self.c.change_property32(PropMode::REPLACE, id, self.a._NET_FRAME_EXTENTS, AtomEnum::CARDINAL, &[0, 0, 0, 0])?;
        self.c.change_property32(PropMode::REPLACE, id, self.a.WM_STATE, self.a.WM_STATE, &[1, NONE])?;
        self.read_hints(id)?;
        self.place(self.wins.len() - 1)?;
        self.c.map_window(id)?;
        self.raise(id)?;
        Ok(())
    }

    fn read_hints(&mut self, id: Window) -> Res<()> {
        let protocols = self.prop32(id, self.a.WM_PROTOCOLS, AtomEnum::ATOM)?;
        let hints = self.prop32(id, AtomEnum::WM_HINTS.into(), AtomEnum::WM_HINTS)?;
        let (take, del) = (protocols.contains(&self.a.WM_TAKE_FOCUS), protocols.contains(&self.a.WM_DELETE_WINDOW));
        if let Some(w) = self.wins.iter_mut().find(|w| w.id == id) {
            (w.take_focus, w.delete) = (take, del);
            w.input = !(hints.len() > 1 && hints[0] & 1 != 0 && hints[1] == 0);
        }
        Ok(())
    }

    /// Main windows fill the screen, dialogs sit in its middle.
    fn place(&mut self, i: usize) -> Res<()> {
        let (sw, sh) = self.size;
        let w = &mut self.wins[i];
        (w.w, w.h) = if w.dialog { (w.w.min(sw), w.h.min(sh)) } else { (sw, sh) };
        let (x, y) = (i32::from(sw - w.w) / 2, i32::from(sh - w.h) / 2);
        let aux = ConfigureWindowAux::new().x(x).y(y).width(u32::from(w.w)).height(u32::from(w.h)).border_width(0);
        self.c.configure_window(w.id, &aux)?;
        // ICCCM 4.1.5: tell the client even if nothing changed
        let ev = ConfigureNotifyEvent {
            response_type: CONFIGURE_NOTIFY_EVENT, sequence: 0, event: w.id, window: w.id, above_sibling: NONE,
            x: x as i16, y: y as i16, width: w.w, height: w.h, border_width: 0, override_redirect: false,
        };
        self.c.send_event(false, w.id, EventMask::STRUCTURE_NOTIFY, ev)?;
        Ok(())
    }

    fn configure_request(&mut self, e: &ConfigureRequestEvent) -> Res<()> {
        let Some(i) = self.wins.iter().position(|w| w.id == e.window) else {
            self.c.configure_window(e.window, &ConfigureWindowAux::from_configure_request(e))?;
            return Ok(());
        };
        let w = &mut self.wins[i];
        let mut want = (w.w, w.h);
        if e.value_mask.contains(ConfigWindow::WIDTH) {
            want.0 = e.width;
        }
        if e.value_mask.contains(ConfigWindow::HEIGHT) {
            want.1 = e.height;
        }
        if w.dialog {
            (w.w, w.h) = want;
            return self.place(i);
        }
        if want == self.size {
            return self.place(i);
        }
        self.resize(want.0, want.1)?;
        self.report_size(None);
        Ok(())
    }

    fn forget(&mut self, id: Window) -> Res<()> {
        let Some(i) = self.wins.iter().position(|w| w.id == id) else { return Ok(()) };
        self.wins.remove(i);
        self.focus()?;
        self.update_title()
    }

    fn raise(&mut self, id: Window) -> Res<()> {
        let mut order = vec![id];
        order.extend(self.wins.iter().filter(|w| w.dialog && w.owner == id).map(|w| w.id));
        for id in order {
            if let Some(i) = self.wins.iter().position(|w| w.id == id) {
                let w = self.wins.remove(i);
                self.wins.push(w);
                self.c.configure_window(id, &ConfigureWindowAux::new().stack_mode(StackMode::ABOVE))?;
            }
        }
        self.show_panel()?;
        self.focus()?;
        self.update_title()
    }

    fn focus(&mut self) -> Res<()> {
        let target = self.wins.last().filter(|_| self.focused);
        let id = target.map_or(NONE, |w| w.id);
        match target {
            Some(w) => {
                if w.input {
                    self.c.set_input_focus(InputFocus::POINTER_ROOT, w.id, CURRENT_TIME)?;
                }
                if w.take_focus {
                    self.protocol(w.id, self.a.WM_TAKE_FOCUS)?;
                }
            }
            None => {
                self.c.set_input_focus(InputFocus::NONE, NONE, CURRENT_TIME)?;
            }
        }
        self.c.change_property32(PropMode::REPLACE, self.root, self.a._NET_ACTIVE_WINDOW, AtomEnum::WINDOW, &[id])?;
        Ok(())
    }

    fn protocol(&self, w: Window, what: Atom) -> Res<()> {
        let ev = ClientMessageEvent::new(32, w, self.a.WM_PROTOCOLS, [what, self.time, 0, 0, 0]);
        self.c.send_event(false, w, EventMask::NO_EVENT, ev)?;
        Ok(())
    }

    pub fn set_note(&mut self, note: Option<&'static str>) -> Res<()> {
        if self.note == note {
            return Ok(());
        }
        self.note = note;
        self.update_title()
    }

    fn update_title(&mut self) -> Res<()> {
        let mut t;
        if let Some(w) = self.wins.iter().rev().find(|w| !w.dialog) {
            t = self.c.get_property(false, w.id, self.a._NET_WM_NAME, self.a.UTF8_STRING, 0, 256)?.reply()?.value;
            if t.is_empty() {
                t = self.c.get_property(false, w.id, AtomEnum::WM_NAME, AtomEnum::ANY, 0, 256)?.reply()?.value;
            }
        } else if self.note.is_some() {
            t = b"Tor Browser".to_vec();
        } else {
            return Ok(());
        }
        if let Some(note) = self.note {
            t = [note.as_bytes(), b" - ", &t].concat();
        }
        if t != self.title {
            self.title.clone_from(&t);
            let text = String::from_utf8_lossy(&t);
            let mut end = text.len().min(127);
            while !text.is_char_boundary(end) {
                end -= 1;
            }
            let mut body = text.as_bytes()[..end].to_vec();
            body.resize(128, 0);
            self.out.push(Msg::new(proto::WMNAME, body));
        }
        Ok(())
    }

    fn client_message(&mut self, e: &ClientMessageEvent) -> Res<()> {
        if e.format != 32 {
            return Ok(());
        }
        let d = e.data.as_data32();
        if e.type_ == self.a._NET_WM_STATE {
            let mut flag = 0;
            for &atom in d[1..3].iter().filter(|&&a| a != NONE) {
                flag |= match atom {
                    a if a == self.a._NET_WM_STATE_FULLSCREEN => FLAG_FULLSCREEN,
                    a if a == self.a._NET_WM_STATE_DEMANDS_ATTENTION => FLAG_ATTENTION,
                    _ => 0,
                };
            }
            let set = match d[0] {
                0 => false,
                1 => true,
                _ => !self.prop32(e.window, self.a._NET_WM_STATE, AtomEnum::ATOM)?.contains(&self.a._NET_WM_STATE_FULLSCREEN),
            };
            if flag != 0 {
                self.out.push(Msg::words(proto::WINDOW_FLAGS, &if set { [flag, 0] } else { [0, flag] }));
            }
        } else if e.type_ == self.a.WM_CHANGE_STATE && d[0] == 3 {
            self.out.push(Msg::words(proto::WINDOW_FLAGS, &[FLAG_MINIMIZE, 0]));
        } else if e.type_ == self.a._NET_ACTIVE_WINDOW && self.wins.iter().any(|w| w.id == e.window) {
            self.raise(e.window)?;
        }
        Ok(())
    }

    // ---- screen size ----

    /// `at`: the position in the message this answers; None if the browser
    /// itself wants the size.
    fn report_size(&mut self, at: Option<(u32, u32)>) {
        let (x, y) = at.unwrap_or_default();
        self.out.push(Msg::words(proto::CONFIGURE, &[x, y, u32::from(self.size.0), u32::from(self.size.1), u32::from(at.is_none())]));
    }

    fn resize(&mut self, w: u16, h: u16) -> Res<()> {
        self.set_screen(w, h)?;
        for i in 0..self.wins.len() {
            let r = self.place(i);
            self.tolerate(r)?;
        }
        self.show_panel()
    }

    /// The server keeps its frame buffer, with rows as long as at the start,
    /// whatever the size: only the upper left part is used.
    fn set_screen(&mut self, w: u16, h: u16) -> Res<()> {
        let new = (w.clamp(1, self.max.0), h.clamp(1, self.max.1));
        if new == self.size {
            return Ok(());
        }
        let c = &self.c;
        let res = c.randr_get_screen_resources_current(self.root)?.reply()?;
        let (crtc, output) = (*res.crtcs.first().ok_or("no CRTC")?, *res.outputs.first().ok_or("no output")?);
        let (mode, fresh) = match res.modes.iter().find(|m| (m.width, m.height) == new) {
            Some(m) => (m.id, false),
            None => {
                let name = format!("{}x{}", new.0, new.1);
                let info = randr::ModeInfo {
                    id: 0, width: new.0, height: new.1, dot_clock: u32::from(new.0) * u32::from(new.1) * 60,
                    hsync_start: new.0, hsync_end: new.0, htotal: new.0, hskew: 0, vsync_start: new.1, vsync_end: new.1, vtotal: new.1,
                    name_len: name.len() as u16, mode_flags: randr::ModeFlag::from(0u32),
                };
                let id = c.randr_create_mode(self.root, info, name.as_bytes())?.reply()?.mode;
                c.randr_add_output_mode(output, id)?;
                (id, true)
            }
        };
        // the screen has to hold the CRTC at every step
        let mm = |px: u16| (u32::from(px) * 254).div_ceil(960);
        let both = (new.0.max(self.size.0), new.1.max(self.size.1));
        c.randr_set_screen_size(self.root, both.0, both.1, mm(both.0), mm(both.1))?;
        let r = c.randr_set_crtc_config(crtc, CURRENT_TIME, res.config_timestamp, 0, 0, mode, randr::Rotation::ROTATE0, &[output])?.reply()?;
        if r.status != randr::SetConfig::SUCCESS {
            return Err(format!("mode {}x{} refused: {:?}", new.0, new.1, r.status).into());
        }
        c.randr_set_screen_size(self.root, new.0, new.1, mm(new.0), mm(new.1))?;
        if let Some(old) = std::mem::replace(&mut self.mode, fresh.then_some(mode)).filter(|&m| m != mode) {
            c.randr_delete_output_mode(output, old)?;
            c.randr_destroy_mode(old)?;
        }
        self.size = new;
        // Everything visible has to be sent again: dom0's picture of an area
        // that was outside is old.
        self.out.push(Msg::words(proto::SHMIMAGE, &[0, 0, u32::from(new.0), u32::from(new.1)]));
        Ok(())
    }

    // ---- input and other messages from the bridge ----

    pub fn message(&mut self, m: &Msg) -> Res<()> {
        let r = self.handle(m);
        self.tolerate(r)?;
        Ok(self.c.flush()?)
    }

    fn fake(&self, ty: u8, detail: u8, x: i16, y: i16) -> Res<()> {
        self.c.xtest_fake_input(ty, detail, CURRENT_TIME, self.root, x, y, 0)?;
        Ok(())
    }

    fn motion(&self, x: i32, y: i32) -> Res<()> {
        let x = x.clamp(0, i32::from(self.size.0) - 1) as i16;
        let y = y.clamp(0, i32::from(self.size.1) - 1) as i16;
        self.fake(MOTION_NOTIFY_EVENT, 0, x, y)
    }

    fn handle(&mut self, m: &Msg) -> Res<()> {
        match m.ty {
            proto::KEYPRESS => {
                let (ty, state, key) = (m.u(0) as u8, m.u(3), m.u(4));
                if !(8..=255).contains(&key) || !matches!(ty, KEY_PRESS_EVENT | KEY_RELEASE_EVENT) {
                    return Ok(());
                }
                // Caps Lock may have been switched while another window had the keyboard.
                let now = u32::from(u16::from(self.c.query_pointer(self.root)?.reply()?.mask));
                let lock = u32::from(u16::from(ModMask::LOCK));
                if (now ^ state) & lock != 0 {
                    let map = self.c.get_modifier_mapping()?.reply()?;
                    let per = map.keycodes.len() / 8;
                    if let Some(&caps) = map.keycodes.get(per).filter(|&&k| k != 0) {
                        self.fake(KEY_PRESS_EVENT, caps, 0, 0)?;
                        self.fake(KEY_RELEASE_EVENT, caps, 0, 0)?;
                    }
                }
                self.fake(ty, key as u8, 0, 0)?;
            }
            proto::BUTTON => {
                let (ty, button) = (m.u(0) as u8, m.u(4));
                if (1..=255).contains(&button) && matches!(ty, BUTTON_PRESS_EVENT | BUTTON_RELEASE_EVENT) {
                    self.motion(m.i(1), m.i(2))?;
                    self.fake(ty, button as u8, 0, 0)?;
                }
            }
            proto::MOTION => self.motion(m.i(0), m.i(1))?,
            proto::CROSSING if m.u(4) == 0 => match m.u(0) as u8 {
                ENTER_NOTIFY_EVENT => {
                    self.c.unmap_window(self.stub)?;
                    self.motion(m.i(1), m.i(2))?;
                }
                LEAVE_NOTIFY_EVENT => {
                    // Whatever is under the pointer shall see it leave.
                    let p = self.c.query_pointer(self.root)?.reply()?;
                    let at = ConfigureWindowAux::new().x(i32::from(p.root_x)).y(i32::from(p.root_y)).stack_mode(StackMode::ABOVE);
                    self.c.configure_window(self.stub, &at)?;
                    self.c.map_window(self.stub)?;
                }
                _ => {}
            },
            proto::FOCUS if matches!(m.u(1), 0 | 2) => {
                self.focused = m.u(0) == u32::from(FOCUS_IN_EVENT);
                self.focus()?;
            }
            proto::KEYMAP_NOTIFY => {
                let here = self.c.query_keymap()?.reply()?.keys;
                for k in 8..=255u8 {
                    let bit = |map: &[u8]| map[usize::from(k / 8)] >> (k % 8) & 1 == 1;
                    if bit(&here) && !bit(&m.body) {
                        self.fake(KEY_RELEASE_EVENT, k, 0, 0)?;
                    }
                }
            }
            proto::CONFIGURE => {
                let px = |v: u32| v.clamp(1, 32767) as u16;
                self.sized = true;
                self.resize(px(m.u(2)), px(m.u(3)))?;
                self.report_size(Some((m.u(0), m.u(1)))); // dom0 waits for this answer
            }
            proto::CLOSE => {
                if let Some(w) = self.wins.last() {
                    if w.delete {
                        self.protocol(w.id, self.a.WM_DELETE_WINDOW)?;
                    } else {
                        self.c.kill_client(w.id)?;
                    }
                }
            }
            proto::WINDOW_FLAGS => {
                if let Some(w) = self.wins.iter().rev().find(|w| !w.dialog) {
                    let state = self.prop32(w.id, self.a._NET_WM_STATE, AtomEnum::ATOM)?;
                    let full = self.a._NET_WM_STATE_FULLSCREEN;
                    let mut new: Vec<u32> = state.iter().copied().filter(|&a| a != full || m.u(1) & FLAG_FULLSCREEN == 0).collect();
                    if m.u(0) & FLAG_FULLSCREEN != 0 && !new.contains(&full) {
                        new.push(full);
                    }
                    if new != state {
                        self.c.change_property32(PropMode::REPLACE, w.id, self.a._NET_WM_STATE, AtomEnum::ATOM, &new)?;
                    }
                }
            }
            proto::CLIPBOARD_REQ => {
                if self.c.get_selection_owner(self.a.CLIPBOARD)?.reply()?.owner == NONE {
                    self.out.push(Msg::new(proto::CLIPBOARD_DATA, vec![]));
                } else {
                    self.c.convert_selection(self.helper, self.a.CLIPBOARD, self.a.UTF8_STRING, self.a.GVP_CLIPBOARD, CURRENT_TIME)?;
                }
            }
            proto::CLIPBOARD_DATA => {
                self.clip.clone_from(&m.body);
                self.c.set_selection_owner(self.helper, self.a.CLIPBOARD, CURRENT_TIME)?;
            }
            _ => {}
        }
        Ok(())
    }

    // ---- clipboard ----

    fn selection_arrived(&mut self, e: &SelectionNotifyEvent) -> Res<()> {
        let mut text = Vec::new();
        if e.property != NONE {
            let p = self.c.get_property(true, self.helper, e.property, AtomEnum::ANY, 0, proto::MAX_CLIPBOARD as u32 / 4 + 1)?.reply()?;
            // INCR: larger than what dom0 takes
            if p.format == 8 && p.type_ != self.a.INCR && p.bytes_after == 0 && p.value.len() <= proto::MAX_CLIPBOARD {
                text = p.value;
            }
        }
        self.out.push(Msg::new(proto::CLIPBOARD_DATA, text));
        Ok(())
    }

    fn selection_request(&mut self, e: &SelectionRequestEvent) -> Res<()> {
        let texts = [self.a.UTF8_STRING, self.a.TEXT_UTF8, self.a.TEXT, AtomEnum::STRING.into()];
        let mut property = if e.property == NONE { e.target } else { e.property };
        if e.target == self.a.TARGETS {
            let all = [&[self.a.TARGETS][..], &texts].concat();
            self.c.change_property32(PropMode::REPLACE, e.requestor, property, AtomEnum::ATOM, &all)?;
        } else if texts.contains(&e.target) {
            self.c.change_property8(PropMode::REPLACE, e.requestor, property, e.target, &self.clip)?;
        } else {
            property = NONE;
        }
        let ev = SelectionNotifyEvent { response_type: SELECTION_NOTIFY_EVENT, sequence: 0, time: e.time, requestor: e.requestor, selection: e.selection, target: e.target, property };
        self.c.send_event(false, e.requestor, EventMask::NO_EVENT, ev)?;
        Ok(())
    }
}
