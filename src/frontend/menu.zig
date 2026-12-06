//! Bandeau de menus en haut de la fenêtre (Jeu, Son, Ecran, Palette,
//! Touches). Sans dépendance à SDL : testé par `zig build test`.
//!
//! Ce fichier décide de tout ce qui se calcule : où se trouvent le bandeau,
//! l'écran du jeu, chaque titre et chaque entrée (`Layout`), ce que
//! contient chaque menu selon les options (`Ui.items`), et ce que fait un
//! clic (`Ui.mouseDown`, qui renvoie une `Command`). main.zig dessine avec
//! SDL et exécute les commandes ; `apply` modifie les options, que main.zig
//! enregistre alors dans zigboy.ini.
//!
//! Le texte est dessiné avec la police intégrée à SDL
//! (`SDL_RenderDebugText`, 8 × 8 pixels, ASCII seulement : pas d'accents),
//! agrandie d'un facteur entier `Layout.ui` selon la taille de la fenêtre.
//!
//! Tant qu'un menu est ouvert, qu'une touche est attendue (réassignation)
//! ou que la pause est demandée, l'émulation s'arrête (`Ui.busy`).
//!
//! L'accéléré (`Ui.turbo`) se règle dans le menu Ecran : « Turbo » l'allume
//! ou l'éteint, et « Touche turbo » choisit si la touche turbo doit être maintenue
//! ou si un appui l'allume et un autre l'éteint (`Config.turbo_hold`).

const std = @import("std");
const config_mod = @import("config.zig");
const Config = config_mod.Config;
const palette = @import("palette.zig");
const Palette = palette.Palette;
const Action = @import("keymap.zig").Action;

/// Côté d'un caractère de la police de SDL, en pixels, au facteur 1
/// (`SDL_DEBUG_TEXT_FONT_CHARACTER_SIZE`, vérifié par main.zig).
pub const font_size = 8;
/// Marge autour du texte, au facteur 1.
const pad = 2;
/// Hauteur du bandeau et d'une entrée de menu, au facteur 1.
const line_height = font_size + 2 * pad;

/// Un rectangle en pixels de la fenêtre.
pub const Rect = struct {
    x: i32,
    y: i32,
    w: i32,
    h: i32,

    pub fn contains(self: Rect, x: f32, y: f32) bool {
        const fx: f32 = @floatFromInt(self.x);
        const fy: f32 = @floatFromInt(self.y);
        return x >= fx and y >= fy and
            x < fx + @as(f32, @floatFromInt(self.w)) and
            y < fy + @as(f32, @floatFromInt(self.h));
    }
};

pub const Menu = enum {
    jeu,
    son,
    ecran,
    palette,
    touches,

    pub fn title(self: Menu) []const u8 {
        return switch (self) {
            .jeu => "Jeu",
            .son => "Son",
            .ecran => "Ecran",
            .palette => "Palette",
            .touches => "Touches",
        };
    }
};

/// Largeur d'un titre dans le bandeau, en caractères (un espace de chaque côté).
fn titleChars(menu: Menu) i32 {
    return @intCast(menu.title().len + 2);
}

/// Largeur minimale de la fenêtre au facteur 1 : tous les titres tiennent.
pub const min_width: i32 = blk: {
    var w: i32 = 2 * pad;
    for (std.enums.values(Menu)) |m| w += titleChars(m) * font_size;
    break :blk w;
};

/// Disposition de la fenêtre : le bandeau en haut, l'écran du jeu dessous,
/// au plus grand facteur entier qui tient, centré.
pub const Layout = struct {
    /// Facteur d'agrandissement du texte et des marges du bandeau.
    ui: i32,
    /// Largeur de la fenêtre.
    width: i32,
    bar: Rect,
    game: Rect,

    /// Position d'un titre dans le bandeau.
    pub fn titleRect(self: Layout, menu: Menu) Rect {
        var x = pad * self.ui;
        for (std.enums.values(Menu)) |m| {
            const w = titleChars(m) * font_size * self.ui;
            if (m == menu) return .{ .x = x, .y = 0, .w = w, .h = self.bar.h };
            x += w;
        }
        unreachable;
    }

    /// Le titre sous le point (x, y), s'il y en a un.
    pub fn titleAt(self: Layout, x: f32, y: f32) ?Menu {
        for (std.enums.values(Menu)) |m| if (self.titleRect(m).contains(x, y)) return m;
        return null;
    }

    /// Le cadre d'un menu déroulé, sous son titre, sans dépasser la
    /// fenêtre à droite.
    pub fn dropdownRect(self: Layout, menu: Menu, items: []const Item) Rect {
        var chars: usize = 0;
        for (items) |item| chars = @max(chars, item.chars());
        const w = @as(i32, @intCast(chars)) * font_size * self.ui + 2 * pad * self.ui;
        const h = @as(i32, @intCast(items.len)) * line_height * self.ui + 2 * pad * self.ui;
        const x = @max(0, @min(self.titleRect(menu).x, self.width - w));
        return .{ .x = x, .y = self.bar.h, .w = w, .h = h };
    }

    /// Une entrée d'un menu déroulé.
    pub fn itemRect(self: Layout, menu: Menu, items: []const Item, index: usize) Rect {
        const box = self.dropdownRect(menu, items);
        return .{
            .x = box.x,
            .y = box.y + pad * self.ui + @as(i32, @intCast(index)) * line_height * self.ui,
            .w = box.w,
            .h = line_height * self.ui,
        };
    }

    /// La barre d'une entrée `slider` : toute la largeur de l'entrée moins
    /// une marge, un tiers de sa hauteur, centrée.
    pub fn sliderRect(self: Layout, menu: Menu, items: []const Item, index: usize) Rect {
        const r = self.itemRect(menu, items, index);
        const margin = font_size * self.ui;
        const h = @divTrunc(r.h, 3);
        return .{ .x = r.x + margin, .y = r.y + @divTrunc(r.h - h, 2), .w = r.w - 2 * margin, .h = h };
    }

    /// L'entrée sous le point (x, y), s'il y en a une.
    pub fn itemAt(self: Layout, menu: Menu, items: []const Item, x: f32, y: f32) ?usize {
        for (0..items.len) |i| if (self.itemRect(menu, items, i).contains(x, y)) return i;
        return null;
    }
};

/// Facteur du texte pour une fenêtre de `out_w` × `out_h` pixels : ×1
/// jusqu'à 320 × 288 (l'écran ×2), ×2 jusqu'à l'écran ×4, etc.
fn uiScale(out_w: i32, out_h: i32) i32 {
    return @max(1, @min(@divTrunc(out_w, 2 * palette.width), @divTrunc(out_h, 2 * palette.height)));
}

pub fn layout(out_w: i32, out_h: i32) Layout {
    const ui = uiScale(out_w, out_h);
    const bar_h = line_height * ui;
    const avail_h = @max(0, out_h - bar_h);
    const scale = @max(1, @min(@divTrunc(out_w, palette.width), @divTrunc(avail_h, palette.height)));
    const game_w = palette.width * scale;
    const game_h = palette.height * scale;
    return .{
        .ui = ui,
        .width = out_w,
        .bar = .{ .x = 0, .y = 0, .w = out_w, .h = bar_h },
        .game = .{
            .x = @divTrunc(out_w - game_w, 2),
            .y = bar_h + @divTrunc(avail_h - game_h, 2),
            .w = game_w,
            .h = game_h,
        },
    };
}

/// Taille de fenêtre pour l'écran du jeu à l'échelle `scale`, bandeau
/// compris (et assez large pour lui).
pub fn windowSize(scale: u8) [2]i32 {
    const w = @max(palette.width * @as(i32, scale), min_width);
    const ui = @max(1, @divTrunc(w, 2 * palette.width));
    return .{ w, palette.height * @as(i32, scale) + line_height * ui };
}

/// Pas du volume des raccourcis clavier, en points de pourcentage.
pub const volume_step = 10;

/// La valeur (0 à 100, par pas de 5) au point d'abscisse `x` de la barre
/// `track` ; au-delà des bords, 0 ou 100.
pub fn sliderValue(track: Rect, x: f32) u8 {
    const fraction = (x - @as(f32, @floatFromInt(track.x))) / @as(f32, @floatFromInt(@max(1, track.w)));
    const percent = std.math.clamp(fraction, 0, 1) * 100;
    return @intFromFloat(@round(percent / 5) * 5);
}

/// Ce que fait une entrée de menu (ou un raccourci clavier).
pub const Command = union(enum) {
    quit,
    pause,
    mute,
    /// Ajoute (ou retire) des points de volume.
    volume: i8,
    /// Volume choisi sur la barre, de 0 à 100.
    set_volume: u8,
    fullscreen,
    scale: u8,
    turbo: u8,
    /// Allume ou éteint l'accéléré (traité par `Ui.mouseDown`).
    turbo_toggle,
    /// Mode de la touche turbo : maintenir (true) ou appui marche/arrêt.
    turbo_hold: bool,
    /// Correction des couleurs des jeux Game Boy Color : oui ou non.
    color_correction: bool,
    palette: Palette,
    /// Attendre une touche pour cette action.
    rebind: Action,
    /// Sauvegarde d'état : écrire <rom>.state, ou le recharger.
    save_state,
    load_state,
};

/// La case devant une entrée : à cocher, ou un choix parmi plusieurs.
pub const Mark = enum {
    none,
    unchecked,
    checked,
    unselected,
    selected,

    pub fn text(self: Mark) []const u8 {
        return switch (self) {
            .none => "   ",
            .unchecked => "[ ]",
            .checked => "[x]",
            .unselected => "( )",
            .selected => "(*)",
        };
    }
};

pub const Item = struct {
    mark: Mark = .none,
    label: []const u8,
    /// Colonne de droite : raccourci ou valeur. Copiée ici (tronquée),
    /// pour ne dépendre de rien d'autre.
    detail_buf: [16]u8 = undefined,
    detail_len: u8 = 0,
    /// null : une ligne d'information, sans effet au clic.
    command: ?Command = null,
    /// Une barre de 0 à 100 % remplie jusqu'à cette valeur, à la place du
    /// texte : cliquer ou glisser dessus choisit la valeur.
    slider: ?u8 = null,
    /// Un réglage à plusieurs valeurs, affichée à droite : chaque clic
    /// passe à la suivante (`command` y mène) et le menu reste ouvert.
    cycle: bool = false,

    pub fn detail(self: *const Item) []const u8 {
        return self.detail_buf[0..self.detail_len];
    }

    fn withDetail(self: Item, comptime fmt: []const u8, args: anytype) Item {
        var item = self;
        var w: std.Io.Writer = .fixed(&item.detail_buf);
        w.print(fmt, args) catch {}; // tronqué si trop long
        item.detail_len = @intCast(w.buffered().len);
        return item;
    }

    /// Largeur en caractères : case, libellé, deux espaces, détail.
    pub fn chars(self: *const Item) usize {
        return self.mark.text().len + 1 + self.label.len + 2 + self.detail_len;
    }
};

/// Le plus long menu (Touches).
pub const max_items = 16;

/// Libellé de chaque action dans le menu Touches.
pub const action_labels: std.EnumArray(Action, []const u8) = .init(.{
    .right = "Droite",
    .left = "Gauche",
    .up = "Haut",
    .down = "Bas",
    .a = "A",
    .b = "B",
    .select = "Select",
    .start = "Start",
    .turbo = "Turbo",
    .mute = "Muet",
    .volume_down = "Volume -",
    .volume_up = "Volume +",
    .palette = "Palette suivante",
    .fullscreen = "Plein ecran",
    .save_state = "Sauver l'etat",
    .load_state = "Charger l'etat",
});

const scales = [_]u8{ 1, 2, 3, 4, 5, 6 };
const turbo_speeds = [_]u8{ 0, 2, 4, 8 };
const turbo_labels = [_][]const u8{ "Au plus vite", "x2", "x4", "x8" };

/// La valeur qui suit `current` dans `values`, en revenant au début après
/// la dernière (ou la première si `current` n'y est pas).
fn nextOf(values: []const u8, current: u8) u8 {
    const i = std.mem.indexOfScalar(u8, values, current) orelse return values[0];
    return values[(i + 1) % values.len];
}

fn turboLabel(speed: u8) []const u8 {
    const i = std.mem.indexOfScalar(u8, &turbo_speeds, speed) orelse return "?";
    return turbo_labels[i];
}
const palette_labels = std.EnumArray(Palette, []const u8).init(.{
    .gris = "Gris",
    .dmg = "Vert (DMG)",
    .pocket = "Pocket",
    .perso = "Perso (zigboy.ini)",
});

fn check(on: bool) Mark {
    return if (on) .checked else .unchecked;
}

fn radio(on: bool) Mark {
    return if (on) .selected else .unselected;
}

/// L'état du bandeau.
pub const Ui = struct {
    open: ?Menu = null,
    /// L'entrée survolée du menu ouvert.
    hover: ?usize = null,
    /// L'action dont on attend la nouvelle touche.
    rebinding: ?Action = null,
    paused: bool = false,
    /// Le bouton de la souris est tenu sur une barre : elle suit la souris.
    dragging: bool = false,
    /// L'accéléré est en marche.
    turbo: bool = false,
    /// Le jeu tourne en mode Game Boy Color : il choisit ses couleurs, le
    /// menu Palette est grisé et sans effet.
    color: bool = false,

    /// Faut-il arrêter l'émulation ?
    pub fn busy(self: *const Ui) bool {
        return self.paused or self.open != null or self.rebinding != null;
    }

    /// Un menu grisé : il s'ouvre, mais ses entrées ne font rien.
    pub fn disabled(self: *const Ui, menu: Menu) bool {
        return self.color and menu == .palette;
    }

    /// Les entrées de `menu`, d'après les options et l'état du bandeau.
    pub fn items(self: *const Ui, menu: Menu, config: *const Config, buf: *[max_items]Item) []Item {
        var n: usize = 0;
        const add = struct {
            fn f(b: *[max_items]Item, count: *usize, item: Item) void {
                b[count.*] = item;
                count.* += 1;
            }
        }.f;
        const keys = &config.key_names;
        switch (menu) {
            .jeu => {
                add(buf, &n, .{ .mark = check(self.paused), .label = "Pause", .command = .pause });
                add(buf, &n, (Item{ .label = "Sauver l'etat", .command = .save_state }).withDetail("{s}", .{keys.get(.save_state)}));
                add(buf, &n, (Item{ .label = "Charger l'etat", .command = .load_state }).withDetail("{s}", .{keys.get(.load_state)}));
                add(buf, &n, (Item{ .label = "Quitter", .command = .quit }).withDetail("Echap", .{}));
            },
            .son => {
                add(buf, &n, (Item{ .mark = check(config.muted), .label = "Muet", .command = .mute }).withDetail("{s}", .{keys.get(.mute)}));
                add(buf, &n, (Item{ .label = "Volume" }).withDetail("{d} %", .{config.volume}));
                add(buf, &n, .{ .label = "", .command = .{ .set_volume = config.volume }, .slider = config.volume });
            },
            .ecran => {
                add(buf, &n, (Item{ .mark = check(config.fullscreen), .label = "Plein ecran", .command = .fullscreen }).withDetail("{s}", .{keys.get(.fullscreen)}));
                add(buf, &n, (Item{ .label = "Taille", .command = .{ .scale = nextOf(&scales, config.scale) }, .cycle = true })
                    .withDetail("x{d}", .{config.scale}));
                add(buf, &n, (Item{ .mark = check(self.turbo), .label = "Turbo", .command = .turbo_toggle }).withDetail("{s}", .{keys.get(.turbo)}));
                add(buf, &n, (Item{ .label = "Touche turbo", .command = .{ .turbo_hold = !config.turbo_hold }, .cycle = true })
                    .withDetail("{s}", .{if (config.turbo_hold) "Maintenir" else "Marche/arret"}));
                add(buf, &n, (Item{ .label = "Vitesse turbo", .command = .{ .turbo = nextOf(&turbo_speeds, config.turbo) }, .cycle = true })
                    .withDetail("{s}", .{turboLabel(config.turbo)}));
                add(buf, &n, (Item{ .label = "Couleurs GBC", .command = .{ .color_correction = !config.color_correction }, .cycle = true })
                    .withDetail("{s}", .{if (config.color_correction) "Ecran GBC" else "Brutes"}));
            },
            .palette => {
                // Grisé : des lignes d'information, sans commande.
                const enabled = !self.disabled(.palette);
                for (std.enums.values(Palette)) |p| add(buf, &n, .{
                    .mark = radio(config.palette == p),
                    .label = palette_labels.get(p),
                    .command = if (enabled) .{ .palette = p } else null,
                });
                add(buf, &n, (Item{ .label = "Suivante" }).withDetail("{s}", .{keys.get(.palette)}));
                if (!enabled) add(buf, &n, .{ .label = "Jeux Game Boy seulement" });
            },
            .touches => for (std.enums.values(Action)) |action| {
                const item: Item = .{ .label = action_labels.get(action), .command = .{ .rebind = action } };
                add(buf, &n, if (self.rebinding == action) item.withDetail("...", .{}) else item.withDetail("{s}", .{keys.get(action)}));
            },
        }
        return buf[0..n];
    }

    /// La souris a bougé : on suit l'entrée survolée, et, un menu étant
    /// ouvert, survoler un autre titre ouvre celui-là. Pendant qu'on fait
    /// glisser une barre, renvoie la nouvelle valeur à appliquer.
    pub fn mouseMove(self: *Ui, l: Layout, config: *const Config, x: f32, y: f32) ?Command {
        const open = self.open orelse return null;
        if (self.dragging) {
            var buf: [max_items]Item = undefined;
            const list = self.items(open, config, &buf);
            for (list, 0..) |item, i| if (item.slider != null)
                return .{ .set_volume = sliderValue(l.sliderRect(open, list, i), x) };
            return null;
        }
        if (l.titleAt(x, y)) |menu| if (menu != open) {
            self.open = menu;
            self.hover = null;
            return null;
        };
        var buf: [max_items]Item = undefined;
        const list = self.items(open, config, &buf);
        self.hover = if (l.itemAt(open, list, x, y)) |i| (if (list[i].command != null) i else null) else null;
        return null;
    }

    /// Bouton gauche relâché : une barre qu'on faisait glisser s'arrête.
    pub fn mouseUp(self: *Ui) void {
        self.dragging = false;
    }

    /// Clic gauche en (x, y). Renvoie la commande à exécuter, s'il y en a
    /// une ; la pause et la réassignation sont traitées ici.
    pub fn mouseDown(self: *Ui, l: Layout, config: *const Config, x: f32, y: f32) ?Command {
        self.rebinding = null;
        if (l.titleAt(x, y)) |menu| {
            self.open = if (self.open == menu) null else menu;
            self.hover = null;
            return null;
        }
        const open = self.open orelse return null;
        var buf: [max_items]Item = undefined;
        const list = self.items(open, config, &buf);
        const index = l.itemAt(open, list, x, y) orelse {
            // Clic hors du menu : on le ferme.
            self.open = null;
            self.hover = null;
            return null;
        };
        const command = list[index].command orelse return null;
        // Sur la barre : la valeur sous la souris, et elle suit tant que
        // le bouton reste enfoncé. Le menu reste ouvert.
        if (list[index].slider != null) {
            self.dragging = true;
            return .{ .set_volume = sliderValue(l.sliderRect(open, list, index), x) };
        }
        // Une valeur qui défile : le menu reste ouvert pour cliquer encore.
        if (list[index].cycle) return command;
        self.open = null;
        self.hover = null;
        switch (command) {
            .pause => self.paused = !self.paused,
            .turbo_toggle => self.turbo = !self.turbo,
            .rebind => |action| self.rebinding = action,
            else => return command,
        }
        return null;
    }

    /// Échap : ferme le menu ou annule la réassignation. Renvoie false
    /// s'il n'y avait rien à fermer (Échap quitte alors l'émulateur).
    pub fn escape(self: *Ui) bool {
        if (self.open == null and self.rebinding == null) return false;
        self.open = null;
        self.hover = null;
        self.rebinding = null;
        self.dragging = false;
        return true;
    }
};

/// L'état de l'accéléré après un appui (`down`) ou un relâchement de la
/// touche turbo. Mode maintien (`hold`) : actif tant qu'elle est enfoncée.
/// Mode appui : chaque appui inverse l'état, le relâchement ne change rien.
pub fn turboKey(hold: bool, on: bool, down: bool) bool {
    if (hold) return down;
    return if (down) !on else on;
}

/// Applique aux options une commande qui les concerne. Renvoie true si
/// elles ont changé (il faut alors les appliquer et les enregistrer).
pub fn apply(command: Command, config: *Config) bool {
    const before = config.*;
    switch (command) {
        .mute => config.muted = !config.muted,
        .volume => |delta| config.volume = @intCast(std.math.clamp(@as(i16, config.volume) + delta, 0, 100)),
        .set_volume => |v| config.volume = @min(v, 100),
        .fullscreen => config.fullscreen = !config.fullscreen,
        .scale => |s| config.scale = s,
        .turbo => |s| config.turbo = s,
        .turbo_hold => |hold| config.turbo_hold = hold,
        .color_correction => |on| config.color_correction = on,
        .palette => |p| config.palette = p,
        .quit, .pause, .turbo_toggle, .rebind, .save_state, .load_state => {},
    }
    return config.volume != before.volume or config.muted != before.muted or
        config.fullscreen != before.fullscreen or config.scale != before.scale or
        config.turbo != before.turbo or config.turbo_hold != before.turbo_hold or
        config.color_correction != before.color_correction or config.palette != before.palette;
}

const testing = std.testing;

test "windowSize : le jeu tient à l'échelle demandée sous le bandeau, de x1 à x10" {
    for (1..11) |s| {
        const size = windowSize(@intCast(s));
        const l = layout(size[0], size[1]);
        try testing.expectEqual(@as(i32, palette.width * @as(i32, @intCast(s))), l.game.w);
        try testing.expect(l.game.y >= l.bar.h);
        try testing.expectEqual(size[1], l.game.y + l.game.h);
        // Les titres tiennent dans la largeur.
        const last = l.titleRect(.touches);
        try testing.expect(last.x + last.w <= size[0]);
    }
}

test "layout : x4 (640 x 600), texte x2, jeu centré dans une fenêtre élargie" {
    const l = layout(640, 600);
    try testing.expectEqual(@as(i32, 2), l.ui);
    try testing.expectEqual(@as(i32, 24), l.bar.h);
    try testing.expectEqual(Rect{ .x = 0, .y = 24, .w = 640, .h = 576 }, l.game);
    const wide = layout(1000, 600);
    try testing.expectEqual(Rect{ .x = 180, .y = 24, .w = 640, .h = 576 }, wide.game);
}

test "titleAt : chaque titre à sa place, rien à côté" {
    const l = layout(640, 600);
    for (std.enums.values(Menu)) |m| {
        const r = l.titleRect(m);
        try testing.expectEqual(m, l.titleAt(@floatFromInt(r.x + 1), 5).?);
    }
    try testing.expectEqual(@as(?Menu, null), l.titleAt(639, 5));
    try testing.expectEqual(@as(?Menu, null), l.titleAt(10, 100));
}

test "mouseDown : ouvrir, choisir une entrée, fermer" {
    var ui: Ui = .{};
    var config: Config = .{};
    const l = layout(640, 600);
    const title = l.titleRect(.palette);
    try testing.expectEqual(@as(?Command, null), ui.mouseDown(l, &config, @floatFromInt(title.x + 2), 5));
    try testing.expectEqual(Menu.palette, ui.open.?);
    try testing.expect(ui.busy());

    var buf: [max_items]Item = undefined;
    const list = ui.items(.palette, &config, &buf);
    const dmg = l.itemRect(.palette, list, 1);
    const command = ui.mouseDown(l, &config, @floatFromInt(dmg.x + 2), @floatFromInt(dmg.y + 2)).?;
    try testing.expectEqual(Command{ .palette = .dmg }, command);
    try testing.expectEqual(@as(?Menu, null), ui.open);
    try testing.expect(!ui.busy());
    try testing.expect(apply(command, &config));
    try testing.expectEqual(Palette.dmg, config.palette);
    try testing.expect(!apply(command, &config)); // déjà la bonne
}

test "mode GBC : le menu Palette s'ouvre mais ne fait rien" {
    var ui: Ui = .{ .color = true };
    var config: Config = .{};
    const l = layout(640, 600);
    try testing.expect(ui.disabled(.palette));
    try testing.expect(!ui.disabled(.ecran));
    const title = l.titleRect(.palette);
    _ = ui.mouseDown(l, &config, @floatFromInt(title.x + 2), 5);
    try testing.expectEqual(Menu.palette, ui.open.?);

    var buf: [max_items]Item = undefined;
    const list = ui.items(.palette, &config, &buf);
    for (list) |item| try testing.expectEqual(@as(?Command, null), item.command);
    // La palette choisie reste cochée.
    try testing.expectEqual(Mark.selected, list[0].mark);
    const dmg = l.itemRect(.palette, list, 1);
    try testing.expectEqual(@as(?Command, null), ui.mouseDown(l, &config, @floatFromInt(dmg.x + 2), @floatFromInt(dmg.y + 2)));
    try testing.expectEqual(Menu.palette, ui.open.?);
    try testing.expectEqual(Palette.gris, config.palette);
}

test "Couleurs GBC : chaque clic inverse la correction, le menu reste ouvert" {
    var ui: Ui = .{ .open = .ecran };
    var config: Config = .{};
    const l = layout(640, 600);
    var buf: [max_items]Item = undefined;
    const list = ui.items(.ecran, &config, &buf);
    const i = for (list, 0..) |item, i| {
        if (std.mem.eql(u8, item.label, "Couleurs GBC")) break i;
    } else return error.TestUnexpectedResult;
    try testing.expectEqualStrings("Ecran GBC", list[i].detail());
    const r = l.itemRect(.ecran, list, i);
    const command = ui.mouseDown(l, &config, @floatFromInt(r.x + 2), @floatFromInt(r.y + 2)).?;
    try testing.expectEqual(Command{ .color_correction = false }, command);
    try testing.expectEqual(Menu.ecran, ui.open.?);
    try testing.expect(apply(command, &config));
    try testing.expect(!config.color_correction);
    try testing.expectEqualStrings("Brutes", ui.items(.ecran, &config, &buf)[i].detail());
}

test "mouseDown : clic hors du menu ou sur son titre, il se ferme" {
    var ui: Ui = .{ .open = .son };
    const config: Config = .{};
    const l = layout(640, 600);
    try testing.expectEqual(@as(?Command, null), ui.mouseDown(l, &config, 600, 500));
    try testing.expectEqual(@as(?Menu, null), ui.open);
    ui.open = .son;
    const title = l.titleRect(.son);
    _ = ui.mouseDown(l, &config, @floatFromInt(title.x + 2), 5);
    try testing.expectEqual(@as(?Menu, null), ui.open);
}

test "mouseDown : une ligne d'information ne fait rien et laisse le menu ouvert" {
    var ui: Ui = .{ .open = .son };
    const config: Config = .{};
    const l = layout(640, 600);
    var buf: [max_items]Item = undefined;
    const volume = l.itemRect(.son, ui.items(.son, &config, &buf), 1);
    try testing.expectEqual(@as(?Command, null), ui.mouseDown(l, &config, @floatFromInt(volume.x + 2), @floatFromInt(volume.y + 2)));
    try testing.expectEqual(Menu.son, ui.open.?);
}

test "sliderValue : bords, milieu, pas de 5, hors de la barre" {
    const track: Rect = .{ .x = 100, .y = 0, .w = 200, .h = 4 };
    try testing.expectEqual(@as(u8, 0), sliderValue(track, 100));
    try testing.expectEqual(@as(u8, 50), sliderValue(track, 200));
    try testing.expectEqual(@as(u8, 100), sliderValue(track, 300));
    try testing.expectEqual(@as(u8, 35), sliderValue(track, 171)); // 35,5 %
    try testing.expectEqual(@as(u8, 0), sliderValue(track, 20));
    try testing.expectEqual(@as(u8, 100), sliderValue(track, 900));
}

test "barre du volume : cliquer choisit, glisser suit, relâcher arrête" {
    var ui: Ui = .{ .open = .son };
    var config: Config = .{};
    const l = layout(640, 600);
    var buf: [max_items]Item = undefined;
    const list = ui.items(.son, &config, &buf);
    try testing.expectEqual(@as(?u8, 100), list[2].slider);
    const track = l.sliderRect(.son, list, 2);
    const y: f32 = @floatFromInt(track.y + 1);
    const quarter: f32 = @floatFromInt(track.x + @divTrunc(track.w, 4));
    const command = ui.mouseDown(l, &config, quarter, y).?;
    try testing.expectEqual(Command{ .set_volume = 25 }, command);
    try testing.expect(apply(command, &config));
    try testing.expectEqual(Menu.son, ui.open.?);
    // Glisser tout à gauche, même hors du menu : 0 %.
    try testing.expectEqual(Command{ .set_volume = 0 }, ui.mouseMove(l, &config, 0, 500).?);
    ui.mouseUp();
    try testing.expectEqual(@as(?Command, null), ui.mouseMove(l, &config, 0, 500));
}

test "Touches : cliquer une action attend sa touche, Échap annule" {
    var ui: Ui = .{ .open = .touches };
    const config: Config = .{};
    const l = layout(640, 600);
    var buf: [max_items]Item = undefined;
    const start = l.itemRect(.touches, ui.items(.touches, &config, &buf), @backingInt(Action.start));
    try testing.expectEqual(@as(?Command, null), ui.mouseDown(l, &config, @floatFromInt(start.x + 2), @floatFromInt(start.y + 2)));
    try testing.expectEqual(Action.start, ui.rebinding.?);
    try testing.expect(ui.busy());
    try testing.expectEqualStrings("...", ui.items(.touches, &config, &buf)[@backingInt(Action.start)].detail());
    try testing.expect(ui.escape());
    try testing.expect(!ui.busy());
    try testing.expect(!ui.escape()); // plus rien à fermer : Échap quittera
}

test "mouseMove : survoler un autre titre change de menu ouvert" {
    var ui: Ui = .{ .open = .son };
    const config: Config = .{};
    const l = layout(640, 600);
    const title = l.titleRect(.ecran);
    _ = ui.mouseMove(l, &config, @floatFromInt(title.x + 2), 5);
    try testing.expectEqual(Menu.ecran, ui.open.?);
    // Menu fermé : survoler ne l'ouvre pas.
    ui.open = null;
    _ = ui.mouseMove(l, &config, @floatFromInt(title.x + 2), 5);
    try testing.expectEqual(@as(?Menu, null), ui.open);
}

test "items : cases cochées selon les options" {
    const ui: Ui = .{};
    const config: Config = .{ .muted = true, .scale = 3, .turbo = 4 };
    var buf: [max_items]Item = undefined;
    const son = ui.items(.son, &config, &buf);
    try testing.expectEqual(Mark.checked, son[0].mark);
    try testing.expectEqualStrings("M", son[0].detail());
    try testing.expectEqualStrings("100 %", son[1].detail());
    const ecran = ui.items(.ecran, &config, &buf);
    try testing.expectEqualStrings("x3", ecran[1].detail());
    try testing.expectEqualStrings("Maintenir", ecran[3].detail());
    try testing.expectEqualStrings("x4", ecran[4].detail());
    for (std.enums.values(Menu)) |m| try testing.expect(ui.items(m, &config, &buf).len <= max_items);
}

test "Ecran : Turbo allume et éteint, les valeurs défilent à chaque clic" {
    var ui: Ui = .{ .open = .ecran };
    var config: Config = .{ .scale = 5, .turbo = 4 };
    const l = layout(640, 600);
    var buf: [max_items]Item = undefined;
    const click = struct {
        fn f(u: *Ui, lay: Layout, cfg: *Config, b: *[max_items]Item, index: usize) ?Command {
            const r = lay.itemRect(.ecran, u.items(.ecran, cfg, b), index);
            const cmd = u.mouseDown(lay, cfg, @floatFromInt(r.x + 2), @floatFromInt(r.y + 2)) orelse return null;
            _ = apply(cmd, cfg);
            return cmd;
        }
    }.f;

    // Taille : x5, x6, puis retour à x1 ; le menu reste ouvert.
    try testing.expectEqual(Command{ .scale = 6 }, click(&ui, l, &config, &buf, 1).?);
    try testing.expectEqual(Menu.ecran, ui.open.?);
    _ = click(&ui, l, &config, &buf, 1);
    try testing.expectEqual(@as(u8, 1), config.scale);
    try testing.expectEqualStrings("x1", ui.items(.ecran, &config, &buf)[1].detail());

    // Touche turbo : maintenir <-> marche/arrêt.
    _ = click(&ui, l, &config, &buf, 3);
    try testing.expect(!config.turbo_hold);
    try testing.expectEqualStrings("Marche/arret", ui.items(.ecran, &config, &buf)[3].detail());
    _ = click(&ui, l, &config, &buf, 3);
    try testing.expect(config.turbo_hold);

    // Vitesse : x4, x8, au plus vite.
    _ = click(&ui, l, &config, &buf, 4);
    _ = click(&ui, l, &config, &buf, 4);
    try testing.expectEqual(@as(u8, 0), config.turbo);
    try testing.expectEqualStrings("Au plus vite", ui.items(.ecran, &config, &buf)[4].detail());

    // Turbo : une case, le clic l'allume et ferme le menu.
    try testing.expectEqual(@as(?Command, null), click(&ui, l, &config, &buf, 2));
    try testing.expect(ui.turbo);
    try testing.expect(!ui.busy());
    try testing.expectEqual(Mark.checked, ui.items(.ecran, &config, &buf)[2].mark);
}

test "turboKey : maintien suit la touche, appui bascule à chaque appui" {
    // Maintien : enfoncer allume, relâcher éteint.
    try testing.expect(turboKey(true, false, true));
    try testing.expect(!turboKey(true, true, false));
    // Appui : un appui allume, le relâchement le laisse allumé...
    var on = turboKey(false, false, true);
    try testing.expect(on);
    on = turboKey(false, on, false);
    try testing.expect(on);
    // ... un second appui éteint, et le relâchement le laisse éteint.
    on = turboKey(false, on, true);
    try testing.expect(!on);
    on = turboKey(false, on, false);
    try testing.expect(!on);
}

test "apply : le volume reste entre 0 et 100" {
    var config: Config = .{ .volume = 95 };
    try testing.expect(apply(.{ .volume = 10 }, &config));
    try testing.expectEqual(@as(u8, 100), config.volume);
    try testing.expect(!apply(.{ .volume = 10 }, &config));
    config.volume = 5;
    try testing.expect(apply(.{ .volume = -10 }, &config));
    try testing.expectEqual(@as(u8, 0), config.volume);
}

test "dropdownRect : ne dépasse pas la fenêtre à droite" {
    const ui: Ui = .{};
    const config: Config = .{};
    const l = layout(320, 300);
    var buf: [max_items]Item = undefined;
    const list = ui.items(.touches, &config, &buf);
    const box = l.dropdownRect(.touches, list);
    try testing.expect(box.x + box.w <= 320);
}
