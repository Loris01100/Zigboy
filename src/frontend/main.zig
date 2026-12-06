//! Frontend SDL3 : une fenêtre qui affiche l'écran du Game Boy.
//!
//! Boucle : on exécute des instructions jusqu'à la fin d'une image
//! (`frame_ready`), on convertit le framebuffer en RGBA (palette.zig :
//! la palette choisie en mode Game Boy, les couleurs du jeu en mode Game
//! Boy Color), on l'envoie dans une texture agrandie à l'échelle entière
//! sous le bandeau de menus, puis on attend l'échéance de l'image suivante (59,73 Hz, voir
//! pacing.zig). Les FPS mesurés s'affichent dans le titre de la fenêtre.
//! Tab maintenu accélère.
//!
//! Options : zigboy.ini, dans le dossier courant, lu au lancement et créé
//! avec les valeurs par défaut s'il manque (config.zig). Le bandeau en haut
//! de la fenêtre (menu.zig : Jeu, Son, Ecran, Palette, Touches) et les
//! raccourcis (M : son, - et = : volume, F1 : palette, F11 : plein
//! écran, réglables) les changent ; chaque changement réécrit le fichier.
//! En mode Game Boy Color, le menu Palette est grisé et F1 sans effet. Menu ouvert, le jeu
//! est en pause.
//!
//! Cartouche à pile : la RAM est rechargée depuis <rom>.sav au démarrage
//! et réécrite ~2 s après chaque modification et à la fermeture (save.zig).
//! L'horloge d'une cartouche MBC3 (Pokémon Or, Argent, Cristal) y est
//! enregistrée avec l'heure du PC, et rattrape au chargement le temps
//! passé depuis.
//!
//! Sauvegarde d'état : F5 fige toute la machine dans <rom>.state, F9 la
//! recharge (réglables, aussi dans le menu Jeu).
//!
//! Son : après chaque image, les échantillons produits par l'APU sont
//! poussés dans un flux audio SDL à 48 kHz (audio.zig). Sans périphérique
//! audio, le jeu tourne muet.
//!
//! Seul cet exécutable dépend de SDL (`c`, les en-têtes traduits par
//! translate-c) ; le cœur `gb` reste sans dépendance.

const std = @import("std");
const gb = @import("gb");
const c = @import("c");
const palette = @import("palette.zig");
const keymap = @import("keymap.zig");
const pacing = @import("pacing.zig");
const save = @import("save.zig");
const audio = @import("audio.zig");
const config = @import("config.zig");
const menu = @import("menu.zig");

// keymap.zig recopie les codes SDL pour rester testable sans SDL :
// on vérifie ici qu'ils n'ont pas dérivé.
comptime {
    const k = keymap.keys;
    for ([_][2]keymap.Keycode{
        .{ k.right, c.SDLK_RIGHT },      .{ k.left, c.SDLK_LEFT },
        .{ k.up, c.SDLK_UP },            .{ k.down, c.SDLK_DOWN },
        .{ k.x, c.SDLK_X },              .{ k.z, c.SDLK_Z },
        .{ k.@"return", c.SDLK_RETURN }, .{ k.backspace, c.SDLK_BACKSPACE },
        .{ k.tab, c.SDLK_TAB },          .{ k.m, c.SDLK_M },
        .{ k.minus, c.SDLK_MINUS },      .{ k.equals, c.SDLK_EQUALS },
        .{ k.f1, c.SDLK_F1 },            .{ k.f11, c.SDLK_F11 },
        .{ k.f5, c.SDLK_F5 },            .{ k.f9, c.SDLK_F9 },
    }) |pair| if (pair[0] != pair[1]) @compileError("keymap.zig : code de touche différent de SDL");
    if (menu.font_size != c.SDL_DEBUG_TEXT_FONT_CHARACTER_SIZE) @compileError("menu.zig : taille de police différente de SDL");
}

/// Une image dure 70 224 dots, soit 17 556 M-cycles (~16,74 ms).
const m_cycles_per_frame = gb.ppu.dots_per_frame / 4;
const ns_per_s = 1_000_000_000;

/// Le modèle à émuler pour ce jeu, d'après l'option `modele`.
fn chooseModel(choice: config.ModelChoice, cgb_flag: u8) gb.Model {
    return switch (choice) {
        .dmg => .dmg,
        .auto => gb.Model.detect(cgb_flag),
    };
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    if (args.len < 2) {
        std.debug.print("usage : {s} <rom.gb>\n", .{args[0]});
        // 2 : erreur d'utilisation, comme la plupart des outils en ligne de commande.
        std.process.exit(2);
    }

    const path = args[1];
    const rom = std.Io.Dir.cwd().readFileAlloc(init.io, path, arena, .limited(max_rom_size + 1)) catch |err| {
        switch (err) {
            error.StreamTooLong => std.debug.print("{s} : ROM trop grosse ({d} Mio au plus)\n", .{ path, max_rom_size / (1024 * 1024) }),
            else => std.debug.print("impossible de lire {s} : {s}\n", .{ path, @errorName(err) }),
        }
        std.process.exit(1);
    };
    // Deux banques de 16 Kio : la plus petite cartouche réelle.
    if (rom.len < min_rom_size) {
        std.debug.print("{s} : ROM trop petite ({d} octets, {d} Kio au moins)\n", .{ path, rom.len, min_rom_size / 1024 });
        std.process.exit(1);
    }

    // L'en-tête se lit quel que soit le contrôleur : on l'affiche même
    // pour une cartouche que l'émulateur ne gère pas encore.
    const header = gb.cartridge.Header.parse(rom) catch |err| {
        std.debug.print("{s} : en-tête invalide ({s})\n", .{ path, @errorName(err) });
        std.process.exit(1);
    };
    std.debug.print("Titre : {s}\n", .{header.title});
    std.debug.print("Type  : {s} (0x{X:0>2})\n", .{ header.typeName(), header.cartridge_type });

    const cart = gb.Cartridge.init(rom) catch |err| {
        std.debug.print("cartouche non prise en charge ({s})\n", .{@errorName(err)});
        std.process.exit(1);
    };
    // Seulement une fois la ROM acceptée : une commande fautive ne laisse
    // pas de zigboy.ini dans le dossier courant.
    const options = loadOptions(init.io, arena);

    // Plusieurs dizaines de Kio : sur le tas plutôt que sur la pile.
    const gameboy = try arena.create(gb.GameBoy);
    const model = chooseModel(options.model, header.cgb_flag);
    gameboy.* = gb.GameBoy.initModel(cart, model);
    std.debug.print("Modèle : {s}\n", .{switch (model) {
        .dmg => "Game Boy",
        .cgb => "Game Boy Color",
    }});

    // Sans pile, ou sans rien à garder (ni RAM ni horloge), pas de .sav.
    var saver: ?Saver = null;
    if (gameboy.bus.cart.hasBattery() and gameboy.bus.cart.saveSize() > 0) {
        const sav_path = try save.savePath(arena, path);
        const loaded = save.load(init.io, std.Io.Dir.cwd(), sav_path, arena, &gameboy.bus.cart, save.unixNow(init.io)) catch |err| {
            // On s'arrête plutôt que de jouer sans : la première
            // sauvegarde automatique écraserait ce fichier.
            switch (err) {
                error.SaveSizeMismatch => std.debug.print(
                    "{s} refusé : sa taille ne correspond pas à la RAM de la cartouche ({d} octets{s})\n",
                    .{ sav_path, gameboy.bus.cart.ram().len, if (gameboy.bus.cart.hasRtc()) ", plus 44 ou 48 pour l'horloge" else "" },
                ),
                else => std.debug.print("impossible de lire {s} : {s}\n", .{ sav_path, @errorName(err) }),
            }
            std.process.exit(1);
        };
        std.debug.print("Sauvegarde : {s}{s}\n", .{ sav_path, if (loaded) " (chargée)" else " (nouvelle)" });
        if (gameboy.bus.cart.hasRtc()) std.debug.print("Horloge de la cartouche : rattrape le temps passé console éteinte\n", .{});
        saver = .{
            .io = init.io,
            .path = sav_path,
            .cart = &gameboy.bus.cart,
            .buffer = try arena.alloc(u8, gameboy.bus.cart.saveSize()),
        };
    }
    // À la fermeture, quelle que soit la sortie de `run` : Échap, croix
    // de la fenêtre ou erreur.
    defer if (saver) |*s| if (s.auto.pending(s.cart)) s.write();

    const states: States = .{
        .io = init.io,
        .gpa = init.gpa,
        .path = try save.statePath(arena, path),
        .gameboy = gameboy,
    };

    try run(gameboy, header.title, if (saver) |*s| s else null, states, options, init.io, arena);
}

/// Lit zigboy.ini, ou le crée avec les valeurs par défaut. Un fichier
/// illisible ou des lignes fautives sont signalés sans arrêter le jeu.
fn loadOptions(io: std.Io, arena: std.mem.Allocator) config.Config {
    const text = std.Io.Dir.cwd().readFileAlloc(io, config.file_name, arena, .limited(64 * 1024)) catch |err| {
        if (err != error.FileNotFound) {
            std.debug.print("impossible de lire {s} ({s}) : options par défaut\n", .{ config.file_name, @errorName(err) });
        } else if (saveOptions(io, &.{})) {
            std.debug.print("Options : {s} (créé, valeurs par défaut)\n", .{config.file_name});
        }
        return .{};
    };
    var warnings: config.Warnings = .{};
    const options = config.parse(text, &warnings);
    for (warnings.slice()) |w| std.debug.print("{s}, ligne {d} : {s} (ligne ignorée)\n", .{ config.file_name, w.line, w.message });
    if (warnings.count > warnings.slice().len)
        std.debug.print("{s} : {d} autres lignes ignorées\n", .{ config.file_name, warnings.count - warnings.slice().len });
    std.debug.print("Options : {s}\n", .{config.file_name});
    return options;
}

/// Écrit les options dans zigboy.ini (de façon atomique, comme le .sav).
/// Un échec est signalé sans arrêter le jeu.
fn saveOptions(io: std.Io, options: *const config.Config) bool {
    var buf: [8 * 1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    config.write(options, &w) catch {
        std.debug.print("{s} non enregistré : noms de touches trop longs\n", .{config.file_name});
        return false;
    };
    save.write(io, std.Io.Dir.cwd(), config.file_name, w.buffered()) catch |err| {
        std.debug.print("impossible d'écrire {s} : {s}\n", .{ config.file_name, @errorName(err) });
        return false;
    };
    return true;
}

/// Les codes des touches choisies dans les options. Un nom que SDL ne
/// connaît pas est signalé, et l'action garde sa touche par défaut.
/// Après SDL_Init : la conversion dépend de la disposition du clavier.
fn resolveKeys(options: *const config.Config) keymap.Keymap {
    var map: keymap.Keymap = .{};
    for (options.key_names.values, &map.codes.values, config.key_options.values) |name, *code, option| {
        var buf: [64]u8 = undefined;
        const key = if (std.fmt.bufPrintSentinel(&buf, "{s}", .{name}, 0)) |z| c.SDL_GetKeyFromName(z) else |_| c.SDLK_UNKNOWN;
        if (key == c.SDLK_UNKNOWN) {
            std.debug.print("{s} : touche « {s} » inconnue pour {s}, touche par défaut gardée\n", .{ config.file_name, name, option });
            continue;
        }
        code.* = key;
    }
    return map;
}

/// Le .sav d'une cartouche à pile et sa sauvegarde automatique.
const Saver = struct {
    io: std.Io,
    path: []const u8,
    cart: *gb.Cartridge,
    /// De quoi préparer le contenu du fichier (`saveSize` octets).
    buffer: []u8,
    auto: save.AutoSave = .{},

    /// Écrit le fichier. Un échec est signalé sans arrêter le jeu : la RAM
    /// reste en attente et sera réessayée à la prochaine échéance.
    fn write(self: *Saver) void {
        const bytes = self.cart.saveFile(save.unixNow(self.io), self.buffer);
        save.write(self.io, std.Io.Dir.cwd(), self.path, bytes) catch |err| {
            std.debug.print("impossible d'écrire {s} : {s}\n", .{ self.path, @errorName(err) });
            return;
        };
        self.auto.saved(self.cart);
    }
};

/// Taille maximale d'un fichier d'état : l'état pèse ~40 Kio, plus la RAM
/// de la cartouche (128 Kio au plus).
const max_state_size = 1024 * 1024;

/// Sauvegarde d'état : un seul emplacement, <rom>.state, à côté de la ROM.
const States = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    path: []const u8,
    gameboy: *gb.GameBoy,

    /// Écrit l'état (de façon atomique, comme le .sav). Renvoie le
    /// message à afficher.
    fn store(self: *const States) []const u8 {
        var out: std.Io.Writer.Allocating = .init(self.gpa);
        defer out.deinit();
        self.gameboy.saveState(&out.writer) catch return "etat non sauve : memoire pleine";
        save.write(self.io, std.Io.Dir.cwd(), self.path, out.written()) catch |err| {
            std.debug.print("impossible d'écrire {s} : {s}\n", .{ self.path, @errorName(err) });
            return "etat non sauve";
        };
        std.debug.print("État sauvegardé : {s}\n", .{self.path});
        return "etat sauve";
    }

    /// Recharge l'état. En cas d'échec, la partie continue telle quelle.
    fn restore(self: *const States) []const u8 {
        const bytes = std.Io.Dir.cwd().readFileAlloc(self.io, self.path, self.gpa, .limited(max_state_size)) catch |err| {
            if (err == error.FileNotFound) return "aucun etat sauve";
            std.debug.print("impossible de lire {s} : {s}\n", .{ self.path, @errorName(err) });
            return "etat illisible";
        };
        defer self.gpa.free(bytes);
        self.gameboy.loadState(self.gpa, bytes) catch |err| {
            std.debug.print("{s} refusé : {s}\n", .{ self.path, @errorName(err) });
            return switch (err) {
                error.WrongRom => "etat d'une autre ROM",
                error.UnsupportedVersion => "etat d'une autre version",
                error.WrongModel => "etat d'un autre modele",
                else => "etat invalide",
            };
        };
        std.debug.print("État chargé : {s}\n", .{self.path});
        return "etat charge";
    }
};

/// Les options en cours, modifiables depuis le bandeau ou les raccourcis,
/// et ce qui en découle (touches, couleurs, volume, fenêtre).
const Live = struct {
    io: std.Io,
    arena: std.mem.Allocator,
    window: *c.SDL_Window,
    audio_stream: ?*c.SDL_AudioStream,
    options: config.Config,
    keys: keymap.Keymap,
    colors: palette.Colors,
    states: States,
    /// Jusqu'à quand (SDL_GetTicksNS) le titre affiche le volume, après
    /// un changement.
    volume_shown_until: u64 = 0,
    /// Message affiché dans le titre (sauvegarde d'état) jusqu'à
    /// `notice_until`.
    notice: []const u8 = "",
    notice_until: u64 = 0,
    /// Le titre est à refaire tout de suite, sans attendre la seconde.
    title_dirty: bool = false,

    /// Exécute une commande du bandeau ou d'un raccourci. Renvoie true
    /// pour quitter.
    fn execute(self: *Live, command: menu.Command) bool {
        switch (command) {
            .quit => return true,
            .save_state => return self.notify(self.states.store()),
            .load_state => return self.notify(self.states.restore()),
            else => {},
        }
        const before = self.options;
        if (menu.apply(command, &self.options)) self.changed(before);
        return false;
    }

    /// Affiche `text` dans le titre pendant quelques secondes. Renvoie
    /// false (ne quitte pas), pour `execute`.
    fn notify(self: *Live, text: []const u8) bool {
        self.notice = text;
        self.notice_until = c.SDL_GetTicksNS() + notice_shown_ns;
        self.title_dirty = true;
        return false;
    }

    /// Les options ont changé depuis `before` : on applique, on enregistre.
    fn changed(self: *Live, before: config.Config) void {
        const now = &self.options;
        if (now.volume != before.volume or now.muted != before.muted) {
            if (self.audio_stream) |stream| setVolume(stream, now.volume, now.muted);
            self.volume_shown_until = c.SDL_GetTicksNS() + volume_shown_ns;
            self.title_dirty = true;
        }
        if (now.palette != before.palette) self.colors = now.palette.colors(now.custom);
        if (now.fullscreen != before.fullscreen) _ = c.SDL_SetWindowFullscreen(self.window, now.fullscreen);
        if (now.scale != before.scale and !now.fullscreen) {
            const size = menu.windowSize(now.scale);
            _ = c.SDL_SetWindowSize(self.window, size[0], size[1]);
        }
        _ = saveOptions(self.io, now);
    }

    /// Nouvelle touche pour `action`, choisie depuis le menu Touches.
    fn rebind(self: *Live, action: keymap.Action, key: keymap.Keycode) void {
        const name = std.mem.span(c.SDL_GetKeyName(key));
        if (name.len == 0) {
            std.debug.print("cette touche n'a pas de nom pour SDL : choisis-en une autre\n", .{});
            return;
        }
        // Le nom rendu par SDL est temporaire : on le copie.
        const copy = self.arena.dupe(u8, name) catch return;
        self.options.key_names.set(action, copy);
        self.keys.codes.set(action, key);
        _ = saveOptions(self.io, &self.options);
    }
};

fn run(
    gameboy: *gb.GameBoy,
    title: []const u8,
    saver: ?*Saver,
    states: States,
    options: config.Config,
    io: std.Io,
    arena: std.mem.Allocator,
) !void {
    if (!c.SDL_Init(c.SDL_INIT_VIDEO)) return sdlError("SDL_Init");
    defer c.SDL_Quit();

    var title_buf: [96]u8 = undefined;
    const window_title = std.fmt.bufPrintSentinel(&title_buf, "Zigboy - {s}", .{title}, 0) catch "Zigboy";

    var window: ?*c.SDL_Window = null;
    var renderer: ?*c.SDL_Renderer = null;
    const size = menu.windowSize(options.scale);
    if (!c.SDL_CreateWindowAndRenderer(window_title, size[0], size[1], c.SDL_WINDOW_RESIZABLE, &window, &renderer))
        return sdlError("SDL_CreateWindowAndRenderer");
    defer c.SDL_DestroyWindow(window);
    defer c.SDL_DestroyRenderer(renderer);
    const min_size = menu.windowSize(1);
    _ = c.SDL_SetWindowMinimumSize(window, min_size[0], min_size[1]);
    if (options.fullscreen) _ = c.SDL_SetWindowFullscreen(window, true);

    const texture = c.SDL_CreateTexture(
        renderer,
        c.SDL_PIXELFORMAT_RGBA32,
        c.SDL_TEXTUREACCESS_STREAMING,
        palette.width,
        palette.height,
    ) orelse return sdlError("SDL_CreateTexture");
    defer c.SDL_DestroyTexture(texture);
    // Agrandissement sans lissage : des pixels nets.
    if (!c.SDL_SetTextureScaleMode(texture, c.SDL_SCALEMODE_NEAREST)) return sdlError("SDL_SetTextureScaleMode");
    // Pas de synchronisation verticale : c'est notre horloge qui cadence
    // les images, pas la fréquence de l'écran (60, 144 Hz…).
    _ = c.SDL_SetRenderVSync(renderer, 0);

    const audio_stream = openAudio(&gameboy.bus.apu);
    defer if (audio_stream) |stream| c.SDL_DestroyAudioStream(stream);
    if (audio_stream) |stream| setVolume(stream, options.volume, options.muted);

    var live: Live = .{
        .io = io,
        .arena = arena,
        .window = window.?,
        .audio_stream = audio_stream,
        .options = options,
        .keys = resolveKeys(&options),
        .colors = options.palette.colors(options.custom),
        .states = states,
    };
    const color = gameboy.bus.model == .cgb;
    var ui: menu.Ui = .{ .color = color };

    var pixels: palette.Pixels = undefined;
    var deadline = c.SDL_GetTicksNS();
    var fps_start = deadline;
    var fps_frames: u32 = 0;
    var fps: f64 = 0;
    // Dernier état connu de l'accéléré et de son mode, pour réagir quand
    // ils changent (touche ou menu).
    var turbo = false;
    var turbo_hold = live.options.turbo_hold;
    // CPU bloqué par un opcode illégal, tel qu'affiché dans le titre.
    var locked = false;
    var frame_count: u64 = 0;
    while (true) {
        var event: c.SDL_Event = undefined;
        while (c.SDL_PollEvent(&event)) {
            switch (event.type) {
                c.SDL_EVENT_QUIT => return,
                // Plein écran quitté ou demandé hors de F11 (par le
                // système) : on suit, pour que F11 bascule dans le bon sens.
                c.SDL_EVENT_WINDOW_ENTER_FULLSCREEN, c.SDL_EVENT_WINDOW_LEAVE_FULLSCREEN => {
                    const fullscreen = event.type == c.SDL_EVENT_WINDOW_ENTER_FULLSCREEN;
                    if (live.options.fullscreen != fullscreen) {
                        const before = live.options;
                        live.options.fullscreen = fullscreen;
                        live.changed(before);
                    }
                },
                c.SDL_EVENT_MOUSE_MOTION => {
                    _ = c.SDL_ConvertEventToRenderCoordinates(renderer, &event);
                    if (ui.mouseMove(currentLayout(renderer.?), &live.options, event.motion.x, event.motion.y)) |command|
                        _ = live.execute(command);
                },
                c.SDL_EVENT_MOUSE_BUTTON_UP => if (event.button.button == c.SDL_BUTTON_LEFT) ui.mouseUp(),
                c.SDL_EVENT_MOUSE_BUTTON_DOWN => if (event.button.button == c.SDL_BUTTON_LEFT) {
                    _ = c.SDL_ConvertEventToRenderCoordinates(renderer, &event);
                    if (ui.mouseDown(currentLayout(renderer.?), &live.options, event.button.x, event.button.y)) |command|
                        if (live.execute(command)) return;
                },
                c.SDL_EVENT_KEY_DOWN, c.SDL_EVENT_KEY_UP => {
                    const down = event.type == c.SDL_EVENT_KEY_DOWN;
                    const key = event.key.key;
                    // Échap ferme d'abord le menu ou annule la
                    // réassignation ; sinon, il quitte.
                    if (down and key == c.SDLK_ESCAPE) {
                        if (ui.escape()) continue;
                        return;
                    }
                    // Répétition automatique du clavier : la touche est
                    // déjà enfoncée, ce n'est pas un nouvel appui. Seul le
                    // volume en profite : maintenir la touche le fait défiler.
                    const bound = live.keys.action(key);
                    if (event.key.repeat and !(ui.rebinding == null and bound != null and bound.?.repeats())) continue;
                    if (down) if (ui.rebinding) |action| {
                        live.rebind(action, key);
                        ui.rebinding = null;
                        continue;
                    };
                    const action = bound orelse continue;
                    // Les relâchements passent toujours, même menu ouvert :
                    // sinon un bouton resterait enfoncé pour le jeu.
                    if (action.button()) |button| {
                        gameboy.bus.setButton(button, down);
                        continue;
                    }
                    switch (action) {
                        .turbo => ui.turbo = menu.turboKey(live.options.turbo_hold, ui.turbo, down),
                        .mute => if (down) {
                            _ = live.execute(.mute);
                        },
                        .volume_down => if (down) {
                            _ = live.execute(.{ .volume = -menu.volume_step });
                        },
                        .volume_up => if (down) {
                            _ = live.execute(.{ .volume = menu.volume_step });
                        },
                        // En couleur, le jeu choisit ses couleurs.
                        .palette => if (down and !ui.color) {
                            _ = live.execute(.{ .palette = live.options.palette.next() });
                        },
                        .fullscreen => if (down) {
                            _ = live.execute(.fullscreen);
                        },
                        .save_state => if (down) {
                            _ = live.execute(.save_state);
                        },
                        .load_state => if (down) {
                            _ = live.execute(.load_state);
                        },
                        else => unreachable, // les boutons, traités plus haut
                    }
                },
                else => {},
            }
        }

        // Changer de mode éteint l'accéléré : sinon, allumé en mode
        // « appui », il resterait en marche jusqu'au prochain relâchement.
        if (live.options.turbo_hold != turbo_hold) {
            turbo_hold = live.options.turbo_hold;
            ui.turbo = false;
        }
        if (ui.turbo != turbo) {
            turbo = ui.turbo;
            // L'échéance repart de maintenant : sinon, restée loin dans le
            // passé (ou calée sur l'autre vitesse), elle ferait enchaîner
            // des images (ou se recaler) au hasard.
            deadline = c.SDL_GetTicksNS();
            live.title_dirty = true;
        }

        // Menu ouvert, touche attendue ou pause : le jeu s'arrête, mais la
        // fenêtre continue d'être dessinée.
        const running = !ui.busy();
        const turbo_speed: pacing.Turbo = .{ .speed = live.options.turbo };
        if (running) {
            runFrame(gameboy);
            frame_count += 1;
            fps_frames += 1;
            if (audio_stream) |stream| pushAudio(stream, &gameboy.bus.apu, turbo);
        }
        if (saver) |s| if (s.auto.update(s.cart, c.SDL_GetTicksNS())) s.write();

        if (!running or !turbo or frame_count % turbo_speed.presentEvery() == 0) {
            if (color)
                palette.toRgbaColor(&gameboy.bus.ppu.color_framebuffer, live.options.color_correction, &pixels)
            else
                palette.toRgba(&gameboy.bus.ppu.framebuffer, &live.colors, &pixels);
            if (!c.SDL_UpdateTexture(texture, null, &pixels, palette.width * @sizeOf(palette.Rgba)))
                return sdlError("SDL_UpdateTexture");
            draw(renderer.?, texture, &ui, &live.options);
        }

        var now = c.SDL_GetTicksNS();
        if (now - fps_start >= ns_per_s) {
            const elapsed: f64 = @floatFromInt(now - fps_start);
            fps = @as(f64, @floatFromInt(fps_frames)) * ns_per_s / elapsed;
            fps_start = now;
            fps_frames = 0;
            live.title_dirty = true;
        }
        // Le message expiré disparaît sans attendre la seconde suivante.
        if (live.notice.len > 0 and now >= live.notice_until) {
            live.notice = "";
            live.title_dirty = true;
        }
        // Opcode illégal : le CPU est figé (l'écran aussi), le son et la
        // fenêtre continuent. Un chargement d'état peut le débloquer.
        if (gameboy.cpu.locked != locked) {
            locked = gameboy.cpu.locked;
            if (locked) std.debug.print("CPU bloqué par un opcode illégal (PC={X:0>4})\n", .{gameboy.cpu.pc});
            live.title_dirty = true;
        }
        if (live.title_dirty) {
            live.title_dirty = false;
            setTitle(window.?, title, fps, &live.options, now < live.volume_shown_until, live.notice, running, turbo, locked);
        }

        // FPS ci-dessus : images *émulées*, affichées ou non.
        const step = if (turbo and running) turbo_speed.step() orelse continue else pacing.frame_ns;
        deadline = pacing.nextDeadline(deadline, now, step);
        now = c.SDL_GetTicksNS();
        if (deadline > now) c.SDL_DelayNS(deadline - now);
    }
}

/// Combien de temps le titre affiche le volume après un changement.
const volume_shown_ns = 2 * ns_per_s;
/// Combien de temps le titre affiche un message (sauvegarde d'état).
const notice_shown_ns = 2 * ns_per_s;

/// Titre de la fenêtre : le jeu, les FPS, puis l'état du son, le message
/// en cours, le blocage du CPU, l'accéléré et la pause.
fn setTitle(window: *c.SDL_Window, title: []const u8, fps: f64, options: *const config.Config, show_volume: bool, notice: []const u8, running: bool, turbo: bool, locked: bool) void {
    var volume_buf: [24]u8 = undefined;
    const sound = if (options.muted)
        " - muet"
    else if (show_volume)
        std.fmt.bufPrint(&volume_buf, " - volume {d} %", .{options.volume}) catch ""
    else
        "";
    var buf: [160]u8 = undefined;
    const t = std.fmt.bufPrintSentinel(&buf, "Zigboy - {s} - {d:.1} FPS{s}{s}{s}{s}{s}{s}", .{
        title,
        fps,
        sound,
        if (notice.len > 0) " - " else "",
        notice,
        if (locked) " - CPU bloqué" else "",
        if (turbo) " - turbo" else "",
        if (running) "" else " - pause",
    }, 0) catch return;
    _ = c.SDL_SetWindowTitle(window, t);
}

fn currentLayout(renderer: *c.SDL_Renderer) menu.Layout {
    var w: c_int = 0;
    var h: c_int = 0;
    _ = c.SDL_GetRenderOutputSize(renderer, &w, &h);
    return menu.layout(w, h);
}

const colors = struct {
    const background = palette.rgb(0x000000);
    const bar = palette.rgb(0x202020);
    const dropdown = palette.rgb(0x303030);
    const border = palette.rgb(0x707070);
    const highlight = palette.rgb(0x3A5A9A);
    const text = palette.rgb(0xE8E8E8);
    /// Lignes d'information, sans effet au clic.
    const info = palette.rgb(0x909090);
    /// Barre de réglage : le fond, puis la partie remplie.
    const track = palette.rgb(0x505050);
    const fill = palette.rgb(0xE8E8E8);
};

/// Dessine une image : l'écran du jeu (la texture), le bandeau et le
/// menu ouvert.
fn draw(renderer: *c.SDL_Renderer, texture: *c.SDL_Texture, ui: *const menu.Ui, options: *const config.Config) void {
    const l = currentLayout(renderer);
    setColor(renderer, colors.background);
    _ = c.SDL_RenderClear(renderer);
    _ = c.SDL_RenderTexture(renderer, texture, null, &frect(l.game));

    fillRect(renderer, l.bar, colors.bar);
    const char = menu.font_size * l.ui;
    const margin = @divTrunc(menu.font_size, 4) * l.ui;
    if (ui.rebinding) |action| {
        var buf: [64]u8 = undefined;
        const prompt = std.fmt.bufPrint(&buf, "{s} : nouvelle touche ? (Echap)", .{menu.action_labels.get(action)}) catch "?";
        drawText(renderer, l, colors.text, char, margin, prompt);
    } else for (std.enums.values(menu.Menu)) |m| {
        const r = l.titleRect(m);
        if (ui.open == m) fillRect(renderer, r, colors.highlight);
        drawText(renderer, l, if (ui.disabled(m)) colors.info else colors.text, r.x + char, r.y + margin, m.title());
    }

    const open = ui.open orelse {
        _ = c.SDL_RenderPresent(renderer);
        return;
    };
    var buf: [menu.max_items]menu.Item = undefined;
    const items = ui.items(open, options, &buf);
    const box = l.dropdownRect(open, items);
    fillRect(renderer, box, colors.dropdown);
    setColor(renderer, colors.border);
    _ = c.SDL_RenderRect(renderer, &frect(box));
    for (items, 0..) |*item, i| {
        const r = l.itemRect(open, items, i);
        if (ui.hover == i) fillRect(renderer, r, colors.highlight);
        if (item.slider) |value| {
            const track = l.sliderRect(open, items, i);
            fillRect(renderer, track, colors.track);
            fillRect(renderer, .{ .x = track.x, .y = track.y, .w = @divTrunc(track.w * value, 100), .h = track.h }, colors.fill);
            continue;
        }
        const color = if (item.command == null) colors.info else colors.text;
        var line_buf: [64]u8 = undefined;
        const line = std.fmt.bufPrint(&line_buf, "{s} {s}", .{ item.mark.text(), item.label }) catch item.label;
        drawText(renderer, l, color, r.x + margin, r.y + margin, line);
        const detail = item.detail();
        const detail_x = r.x + r.w - margin - @as(i32, @intCast(detail.len)) * char;
        // Une valeur qui défile se lit comme le texte ; un raccourci est en gris.
        drawText(renderer, l, if (item.cycle) colors.text else colors.info, detail_x, r.y + margin, detail);
    }
    _ = c.SDL_RenderPresent(renderer);
}

fn frect(r: menu.Rect) c.SDL_FRect {
    return .{ .x = @floatFromInt(r.x), .y = @floatFromInt(r.y), .w = @floatFromInt(r.w), .h = @floatFromInt(r.h) };
}

fn setColor(renderer: *c.SDL_Renderer, color: palette.Rgba) void {
    _ = c.SDL_SetRenderDrawColor(renderer, color[0], color[1], color[2], color[3]);
}

fn fillRect(renderer: *c.SDL_Renderer, r: menu.Rect, color: palette.Rgba) void {
    setColor(renderer, color);
    _ = c.SDL_RenderFillRect(renderer, &frect(r));
}

/// Écrit `text` (ASCII) avec la police de SDL, agrandie au facteur du
/// bandeau, son coin haut gauche en (x, y).
fn drawText(renderer: *c.SDL_Renderer, l: menu.Layout, color: palette.Rgba, x: i32, y: i32, text: []const u8) void {
    var buf: [128]u8 = undefined;
    const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{text}, 0) catch return;
    const ui: f32 = @floatFromInt(l.ui);
    setColor(renderer, color);
    _ = c.SDL_SetRenderScale(renderer, ui, ui);
    _ = c.SDL_RenderDebugText(renderer, @as(f32, @floatFromInt(x)) / ui, @as(f32, @floatFromInt(y)) / ui, z);
    _ = c.SDL_SetRenderScale(renderer, 1, 1);
}

/// Exécute jusqu'à la fin de l'image en cours. Si l'écran est éteint
/// (LCDC bit 7), `frame_ready` ne passe jamais à `true` : on s'arrête
/// alors après la durée d'une image, pour que la fenêtre reste réactive.
/// En double vitesse (GBC), une image dure deux fois plus de M-cycles.
fn runFrame(gameboy: *gb.GameBoy) void {
    const ppu = &gameboy.bus.ppu;
    ppu.frame_ready = false;
    var cycles: u32 = 0;
    while (!ppu.frame_ready and cycles < m_cycles_per_frame * @as(u32, if (gameboy.bus.double_speed) 2 else 1)) {
        cycles += gameboy.step();
    }
}

/// Ouvre la sortie son et demande à l'APU d'y produire ses échantillons.
/// En cas d'échec, `null` : le jeu tourne muet.
fn openAudio(apu: *gb.Apu) ?*c.SDL_AudioStream {
    if (!c.SDL_InitSubSystem(c.SDL_INIT_AUDIO)) {
        std.debug.print("pas de son : SDL_InitSubSystem : {s}\n", .{c.SDL_GetError()});
        return null;
    }
    const spec: c.SDL_AudioSpec = .{
        .format = c.SDL_AUDIO_F32,
        .channels = audio.channels,
        .freq = audio.sample_rate,
    };
    const stream = c.SDL_OpenAudioDeviceStream(c.SDL_AUDIO_DEVICE_DEFAULT_PLAYBACK, &spec, null, null) orelse {
        std.debug.print("pas de son : SDL_OpenAudioDeviceStream : {s}\n", .{c.SDL_GetError()});
        return null;
    };
    // Le flux s'ouvre en pause.
    _ = c.SDL_ResumeAudioStreamDevice(stream);
    apu.setSampleRate(audio.sample_rate);
    return stream;
}

/// Volume de sortie : `volume` % de `audio.gain`, ou rien si `muted`.
/// Quatre canaux à fond atteignent ±1 (un peu plus avec le filtre
/// passe-haut) : `audio.gain` garde de la marge contre l'écrêtage.
fn setVolume(stream: *c.SDL_AudioStream, volume: u8, muted: bool) void {
    const fraction: f32 = if (muted) 0 else @as(f32, @floatFromInt(volume)) / 100;
    _ = c.SDL_SetAudioStreamGain(stream, audio.gain * fraction);
}

/// Pousse les échantillons de l'image qui vient d'être émulée (voir
/// audio.zig pour la réserve et les cas où ils sont jetés).
fn pushAudio(stream: *c.SDL_AudioStream, apu: *gb.Apu, turbo: bool) void {
    defer apu.clearSamples();
    if (turbo) return;
    const queued_bytes: usize = @intCast(@max(0, c.SDL_GetAudioStreamQueued(stream)));
    switch (audio.plan(queued_bytes / audio.bytes_per_frame)) {
        .drop => return,
        .reserve_then_push => _ = c.SDL_PutAudioStreamData(stream, &audio.silence, @sizeOf(@TypeOf(audio.silence))),
        .push => {},
    }
    const samples = apu.samples();
    _ = c.SDL_PutAudioStreamData(stream, samples.ptr, @intCast(samples.len * @sizeOf(f32)));
}

fn sdlError(what: []const u8) error{Sdl} {
    std.debug.print("{s} : {s}\n", .{ what, c.SDL_GetError() });
    return error.Sdl;
}

/// Plus grosse cartouche Game Boy Color (MBC5) : 8 Mio.
const max_rom_size = 8 * 1024 * 1024;
/// Plus petite cartouche (32 Kio, sans contrôleur) : en dessous, ce n'est
/// pas une ROM complète.
const min_rom_size = 32 * 1024;
