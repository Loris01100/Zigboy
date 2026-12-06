//! Options de l'émulateur, lues au lancement dans zigboy.ini (dossier
//! courant). Sans dépendance à SDL : testé par `zig build test`.
//!
//! Format INI : des sections `[nom]`, des lignes `clé = valeur`, des
//! commentaires sur leur propre ligne (`#` ou `;`). Une option absente
//! garde sa valeur par défaut. Une ligne fautive est signalée (numéro et
//! raison) puis ignorée : le jeu démarre quand même.
//!
//! Si le fichier manque, main.zig le crée avec `write(.{})` : chaque
//! option, décrite, à sa valeur par défaut. Il le réécrit à chaque
//! changement fait depuis le bandeau de menus (menu.zig).
//!
//! Les noms de touches restent du texte ici : main.zig les convertit en
//! codes avec SDL (`SDL_GetKeyFromName`), qui seul connaît la disposition
//! du clavier.

const std = @import("std");
const palette = @import("palette.zig");
const keymap = @import("keymap.zig");
const Action = keymap.Action;

pub const file_name = "zigboy.ini";

/// Option `modele` : le modèle de console à émuler.
pub const ModelChoice = enum {
    /// D'après l'octet 0x0143 du jeu : Game Boy Color pour les jeux qui
    /// la connaissent, Game Boy pour les autres.
    auto,
    /// Toujours une Game Boy, même pour un jeu compatible GBC.
    dmg,
};

pub const Config = struct {
    model: ModelChoice = .auto,
    /// De 0 à 100 % du volume d'audio.zig (`audio.gain`).
    volume: u8 = 100,
    /// Démarrer sans le son (M le rétablit).
    muted: bool = false,
    /// Facteur d'agrandissement de la fenêtre, de 1 à 10.
    scale: u8 = 4,
    fullscreen: bool = false,
    /// Vitesse de l'accéléré : 0 pour « au plus vite », sinon ×2 à ×20.
    turbo: u8 = 0,
    /// true : l'accéléré dure tant que la touche est maintenue ; false :
    /// un appui l'active, un autre le désactive.
    turbo_hold: bool = true,
    /// Jeux Game Boy Color : couleurs adoucies comme sur l'écran de la
    /// console (true), ou brutes et plus vives (voir `palette.colorRgba`).
    color_correction: bool = true,
    palette: palette.Palette = .gris,
    /// Les couleurs de la palette `perso`.
    custom: palette.Colors = .{ palette.rgb(0xE0F8D0), palette.rgb(0x88C070), palette.rgb(0x346856), palette.rgb(0x081820) },
    /// Noms SDL des touches, par action. Ceux lus dans le fichier pointent
    /// dans son texte, qui doit donc vivre aussi longtemps que la config.
    key_names: std.EnumArray(Action, []const u8) = .init(.{
        .right = "Right",
        .left = "Left",
        .up = "Up",
        .down = "Down",
        .a = "X",
        .b = "Z",
        .select = "Backspace",
        .start = "Return",
        .turbo = "Tab",
        .mute = "M",
        .volume_down = "-",
        .volume_up = "=",
        .palette = "F1",
        .fullscreen = "F11",
        .save_state = "F5",
        .load_state = "F9",
    }),
};

/// Le nom de chaque action dans la section [touches].
pub const key_options: std.EnumArray(Action, []const u8) = .init(.{
    .right = "droite",
    .left = "gauche",
    .up = "haut",
    .down = "bas",
    .a = "a",
    .b = "b",
    .select = "select",
    .start = "start",
    .turbo = "turbo",
    .mute = "muet",
    .volume_down = "volume_moins",
    .volume_up = "volume_plus",
    .palette = "palette",
    .fullscreen = "plein_ecran",
    .save_state = "sauver_etat",
    .load_state = "charger_etat",
});

/// Écrit `config` au format de zigboy.ini, chaque option précédée d'un
/// commentaire qui la décrit. Sert à créer le fichier (avec `.{}`) et à
/// l'enregistrer après un changement fait dans le bandeau de menus.
pub fn write(config: *const Config, w: *std.Io.Writer) std.Io.Writer.Error!void {
    const yes_no = struct {
        fn f(b: bool) []const u8 {
            return if (b) "oui" else "non";
        }
    }.f;
    try w.print(
        \\# Options de Zigboy, lues au lancement et réécrites à chaque
        \\# changement fait depuis le bandeau de menus (les commentaires
        \\# ajoutés à la main sont alors perdus). Supprimer ce fichier remet
        \\# les valeurs par défaut.
        \\
        \\[systeme]
        \\# auto : Game Boy Color pour les jeux qui la connaissent, Game Boy
        \\# pour les autres ; dmg : toujours une Game Boy. Lu au lancement.
        \\modele = {s}
        \\
        \\[son]
        \\# Volume, de 0 à 100.
        \\volume = {d}
        \\# oui : démarrer sans le son (la touche « muet » le rétablit).
        \\muet = {s}
        \\
        \\[affichage]
        \\# Taille de la fenêtre : 160 × 144 pixels fois ce facteur (1 à 10).
        \\echelle = {d}
        \\plein_ecran = {s}
        \\# Vitesse de l'accéléré : 0 pour « au plus vite », ou de 2 à 20 (×2 à ×20).
        \\turbo = {d}
        \\# oui : maintenir la touche turbo accélère ; non : un appui active
        \\# l'accéléré, un autre appui le désactive.
        \\turbo_maintenir = {s}
        \\# oui : couleurs des jeux Game Boy Color adoucies, comme sur l'écran
        \\# de la console ; non : couleurs brutes, plus vives.
        \\correction_couleurs = {s}
        \\
        \\[palette]
        \\# Pour les jeux Game Boy (les jeux Game Boy Color ont leurs couleurs).
        \\# gris, dmg (vert du premier Game Boy), pocket, ou perso.
        \\nom = {s}
        \\# Les couleurs de perso, de la plus claire à la plus foncée (RRGGBB).
        \\perso =
    , .{ @tagName(config.model), config.volume, yes_no(config.muted), config.scale, yes_no(config.fullscreen), config.turbo, yes_no(config.turbo_hold), yes_no(config.color_correction), @tagName(config.palette) });
    for (config.custom) |color| try w.print(" {X:0>2}{X:0>2}{X:0>2}", .{ color[0], color[1], color[2] });
    try w.writeAll(
        \\
        \\
        \\[touches]
        \\# Noms de touches SDL : X, Z, Return, Backspace, Space, Tab, Up, Down,
        \\# Left, Right, Left Shift, F1… C'est la lettre inscrite sur la touche
        \\# qui compte : en AZERTY, Z est la touche marquée Z.
        \\
    );
    for (config.key_names.values, key_options.values, 0..) |name, option, i| {
        if (std.EnumArray(Action, []const u8).Indexer.keyForIndex(i) == .turbo)
            try w.writeAll("# Raccourcis de l'émulateur. Turbo accélère (voir turbo_maintenir) ;\n# maintenir volume_moins ou volume_plus fait défiler le volume.\n");
        try w.print("{s} = {s}\n", .{ option, name });
    }
}

pub const Warning = struct {
    /// Numéro de la ligne, à partir de 1.
    line: usize,
    message: []const u8,
};

/// Les problèmes rencontrés en lisant le fichier. On garde les `max`
/// premiers ; `count` les compte tous.
pub const Warnings = struct {
    pub const max = 16;

    items: [max]Warning = undefined,
    count: usize = 0,

    fn add(self: *Warnings, line: usize, message: []const u8) void {
        if (self.count < max) self.items[self.count] = .{ .line = line, .message = message };
        self.count += 1;
    }

    pub fn slice(self: *const Warnings) []const Warning {
        return self.items[0..@min(self.count, max)];
    }
};

const Section = enum { systeme, son, affichage, palette, touches };

/// Lit `text`, le contenu de zigboy.ini.
pub fn parse(text: []const u8, warnings: *Warnings) Config {
    var config: Config = .{};
    // null avant la première section, ou dans une section inconnue
    // (déjà signalée : ses lignes sont ignorées sans autre message).
    var section: ?Section = null;
    var unknown_section = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var number: usize = 0;
    while (lines.next()) |raw| {
        number += 1;
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#' or line[0] == ';') continue;

        if (line[0] == '[') {
            section = null;
            unknown_section = true;
            if (line[line.len - 1] != ']') {
                warnings.add(number, "section sans « ] »");
                continue;
            }
            section = std.meta.stringToEnum(Section, std.mem.trim(u8, line[1 .. line.len - 1], " \t"));
            if (section == null) warnings.add(number, "section inconnue");
            continue;
        }

        const eq = std.mem.indexOfScalar(u8, line, '=') orelse {
            warnings.add(number, "ligne sans « = »");
            continue;
        };
        const s = section orelse {
            if (!unknown_section) warnings.add(number, "option avant la première section");
            continue;
        };
        const key = std.mem.trim(u8, line[0..eq], " \t");
        const value = std.mem.trim(u8, line[eq + 1 ..], " \t");
        if (setOption(&config, s, key, value)) |message| warnings.add(number, message);
    }
    return config;
}

/// Applique une option. Renvoie le message d'erreur, ou null si tout va bien.
fn setOption(config: *Config, section: Section, key: []const u8, value: []const u8) ?[]const u8 {
    const eql = std.mem.eql;
    switch (section) {
        .systeme => if (eql(u8, key, "modele")) {
            config.model = std.meta.stringToEnum(ModelChoice, value) orelse return "modele : auto ou dmg";
        } else return "option inconnue dans [systeme]",

        .son => if (eql(u8, key, "volume")) {
            config.volume = parseRange(value, 0, 100) orelse return "volume : un nombre de 0 à 100";
        } else if (eql(u8, key, "muet")) {
            config.muted = parseBool(value) orelse return "muet : oui ou non";
        } else return "option inconnue dans [son]",

        .affichage => if (eql(u8, key, "echelle")) {
            config.scale = parseRange(value, 1, 10) orelse return "echelle : un nombre de 1 à 10";
        } else if (eql(u8, key, "plein_ecran")) {
            config.fullscreen = parseBool(value) orelse return "plein_ecran : oui ou non";
        } else if (eql(u8, key, "turbo")) {
            const speed = parseRange(value, 0, 20) orelse return "turbo : 0, ou un nombre de 2 à 20";
            if (speed == 1) return "turbo : 0, ou un nombre de 2 à 20";
            config.turbo = speed;
        } else if (eql(u8, key, "turbo_maintenir")) {
            config.turbo_hold = parseBool(value) orelse return "turbo_maintenir : oui ou non";
        } else if (eql(u8, key, "correction_couleurs")) {
            config.color_correction = parseBool(value) orelse return "correction_couleurs : oui ou non";
        } else return "option inconnue dans [affichage]",

        .palette => if (eql(u8, key, "nom")) {
            config.palette = std.meta.stringToEnum(palette.Palette, value) orelse return "nom : gris, dmg, pocket ou perso";
        } else if (eql(u8, key, "perso")) {
            const message = "perso : quatre couleurs RRGGBB séparées par des espaces";
            var colors: palette.Colors = undefined;
            var words = std.mem.tokenizeAny(u8, value, " \t,");
            for (&colors) |*color| {
                color.* = palette.parseRgb(words.next() orelse return message) catch return message;
            }
            if (words.next() != null) return message;
            config.custom = colors;
        } else return "option inconnue dans [palette]",

        .touches => {
            const action = for (key_options.values, 0..) |name, i| {
                if (eql(u8, key, name)) break std.EnumArray(Action, []const u8).Indexer.keyForIndex(i);
            } else return "touche inconnue dans [touches]";
            if (value.len == 0) return "nom de touche vide";
            config.key_names.set(action, value);
        },
    }
    return null;
}

fn parseRange(text: []const u8, min: u8, max: u8) ?u8 {
    // parseInt accepterait un signe ou des « _ » : chiffres seulement.
    if (text.len == 0) return null;
    for (text) |ch| if (!std.ascii.isDigit(ch)) return null;
    const n = std.fmt.parseInt(u8, text, 10) catch return null;
    return if (n >= min and n <= max) n else null;
}

fn parseBool(text: []const u8) ?bool {
    for ([_][]const u8{ "oui", "true", "1" }) |yes| if (std.ascii.eqlIgnoreCase(text, yes)) return true;
    for ([_][]const u8{ "non", "false", "0" }) |no| if (std.ascii.eqlIgnoreCase(text, no)) return false;
    return null;
}

const testing = std.testing;

fn expectConfigEqual(expected: Config, actual: Config) !void {
    try testing.expectEqual(expected.model, actual.model);
    try testing.expectEqual(expected.volume, actual.volume);
    try testing.expectEqual(expected.muted, actual.muted);
    try testing.expectEqual(expected.scale, actual.scale);
    try testing.expectEqual(expected.fullscreen, actual.fullscreen);
    try testing.expectEqual(expected.turbo, actual.turbo);
    try testing.expectEqual(expected.turbo_hold, actual.turbo_hold);
    try testing.expectEqual(expected.color_correction, actual.color_correction);
    try testing.expectEqual(expected.palette, actual.palette);
    try testing.expectEqual(expected.custom, actual.custom);
    for (expected.key_names.values, actual.key_names.values) |e, a| try testing.expectEqualStrings(e, a);
}

fn writeToBuffer(config: *const Config, buf: []u8) ![]const u8 {
    var w: std.Io.Writer = .fixed(buf);
    try write(config, &w);
    return w.buffered();
}

test "write : les valeurs par défaut se relisent sans avertissement" {
    var buf: [4096]u8 = undefined;
    var warnings: Warnings = .{};
    const config = parse(try writeToBuffer(&.{}, &buf), &warnings);
    try testing.expectEqual(@as(usize, 0), warnings.count);
    try expectConfigEqual(.{}, config);
}

test "write : chaque option modifiée se relit à l'identique" {
    var original: Config = .{
        .model = .dmg,
        .volume = 7,
        .muted = true,
        .scale = 9,
        .fullscreen = true,
        .turbo = 16,
        .turbo_hold = false,
        .color_correction = false,
        .palette = .pocket,
        .custom = .{ palette.rgb(0x010203), palette.rgb(0xA0B0C0), palette.rgb(0xFFFFFF), palette.rgb(0) },
    };
    original.key_names.set(.a, "Left Shift");
    original.key_names.set(.fullscreen, "=");
    original.key_names.set(.mute, "#");
    var buf: [4096]u8 = undefined;
    var warnings: Warnings = .{};
    const config = parse(try writeToBuffer(&original, &buf), &warnings);
    try testing.expectEqual(@as(usize, 0), warnings.count);
    try expectConfigEqual(original, config);
}

test "parse : fichier vide, valeurs par défaut" {
    var warnings: Warnings = .{};
    try expectConfigEqual(.{}, parse("", &warnings));
    try testing.expectEqual(@as(usize, 0), warnings.count);
}

test "parse : options modifiées, espaces et fins de ligne Windows" {
    var warnings: Warnings = .{};
    const config = parse(
        "[systeme]\nmodele = dmg\n" ++
            "[son]\r\n  volume=35 \r\nmuet = OUI\r\n" ++
            "[ affichage ]\nechelle = 3\nplein_ecran = 1\nturbo = 4\nturbo_maintenir = non\ncorrection_couleurs = non\n" ++
            "[palette]\nnom = perso\nperso = #000000, 111111 222222 FFFFFF\n" ++
            "[touches]\na = Space\nturbo = Left Shift\n",
        &warnings,
    );
    try testing.expectEqual(@as(usize, 0), warnings.count);
    try testing.expectEqual(ModelChoice.dmg, config.model);
    try testing.expectEqual(@as(u8, 35), config.volume);
    try testing.expect(config.muted);
    try testing.expectEqual(@as(u8, 3), config.scale);
    try testing.expect(config.fullscreen);
    try testing.expectEqual(@as(u8, 4), config.turbo);
    try testing.expect(!config.turbo_hold);
    try testing.expect(!config.color_correction);
    try testing.expectEqual(palette.Palette.perso, config.palette);
    try testing.expectEqual(palette.rgb(0x111111), config.custom[1]);
    try testing.expectEqual(palette.rgb(0xFFFFFF), config.custom[3]);
    try testing.expectEqualStrings("Space", config.key_names.get(.a));
    try testing.expectEqualStrings("Left Shift", config.key_names.get(.turbo));
    try testing.expectEqualStrings("Z", config.key_names.get(.b));
}

test "parse : une ligne fautive est signalée et ignorée, le reste s'applique" {
    var warnings: Warnings = .{};
    const config = parse(
        \\volume = 10
        \\[son]
        \\volume = 101
        \\muet = peut-être
        \\[affichage]
        \\echelle = -2
        \\turbo = 1
        \\couleur = rouge
        \\[palette]
        \\nom = sepia
        \\perso = 000000 111111 222222
        \\[inconnue]
        \\x = 1
        \\[touches]
        \\saut = Space
        \\a =
        \\b
        \\[son
        \\volume = 20
    , &warnings);
    const expected = [_]Warning{
        .{ .line = 1, .message = "option avant la première section" },
        .{ .line = 3, .message = "volume : un nombre de 0 à 100" },
        .{ .line = 4, .message = "muet : oui ou non" },
        .{ .line = 6, .message = "echelle : un nombre de 1 à 10" },
        .{ .line = 7, .message = "turbo : 0, ou un nombre de 2 à 20" },
        .{ .line = 8, .message = "option inconnue dans [affichage]" },
        .{ .line = 10, .message = "nom : gris, dmg, pocket ou perso" },
        .{ .line = 11, .message = "perso : quatre couleurs RRGGBB séparées par des espaces" },
        .{ .line = 12, .message = "section inconnue" },
        .{ .line = 15, .message = "touche inconnue dans [touches]" },
        .{ .line = 16, .message = "nom de touche vide" },
        .{ .line = 17, .message = "ligne sans « = »" },
        .{ .line = 18, .message = "section sans « ] »" },
    };
    try testing.expectEqual(expected.len, warnings.count);
    for (expected, warnings.slice()) |e, a| {
        try testing.expectEqual(e.line, a.line);
        try testing.expectEqualStrings(e.message, a.message);
    }
    // Rien n'a été appliqué : ni les valeurs fausses, ni la ligne 19,
    // qui suit une section mal fermée.
    try expectConfigEqual(.{}, config);
}

test "Warnings : au-delà de max, on compte sans garder" {
    var warnings: Warnings = .{};
    const lines: [Warnings.max + 3][2]u8 = @splat("x\n".*);
    _ = parse(std.mem.asBytes(&lines), &warnings);
    try testing.expectEqual(Warnings.max + 3, warnings.count);
    try testing.expectEqual(@as(usize, Warnings.max), warnings.slice().len);
}
