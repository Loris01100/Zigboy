//! Frontend SDL3 : une fenêtre qui affiche l'écran du Game Boy.
//!
//! Boucle : on exécute des instructions jusqu'à la fin d'une image
//! (`frame_ready`), on convertit le framebuffer en RGBA, on l'envoie dans
//! une texture agrandie à l'échelle entière, puis on attend l'échéance
//! de l'image suivante (59,73 Hz, voir pacing.zig). Les FPS mesurés
//! s'affichent dans le titre de la fenêtre. Tab maintenu accélère.
//!
//! Options : zigboy.ini, dans le dossier courant, lu au lancement et créé
//! avec les valeurs par défaut s'il manque (config.zig) : volume, échelle,
//! palette, touches… En jeu, M coupe le son, F1 change de palette, F11
//! bascule en plein écran (touches réglables) ; ces changements ne sont
//! pas enregistrés dans le fichier.
//!
//! Cartouche à pile : la RAM est rechargée depuis <rom>.sav au démarrage
//! et réécrite ~2 s après chaque modification et à la fermeture (save.zig).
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
        .{ k.f1, c.SDLK_F1 },            .{ k.f11, c.SDLK_F11 },
    }) |pair| if (pair[0] != pair[1]) @compileError("keymap.zig : code de touche différent de SDL");
}

/// Une image dure 70 224 dots, soit 17 556 M-cycles (~16,74 ms).
const m_cycles_per_frame = gb.ppu.dots_per_frame / 4;
const ns_per_s = 1_000_000_000;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    if (args.len < 2) {
        std.debug.print("usage : {s} <rom.gb>\n", .{args[0]});
        return;
    }

    const options = loadOptions(init.io, arena);

    const path = args[1];
    const rom = std.Io.Dir.cwd().readFileAlloc(init.io, path, arena, .limited(max_rom_size + 1)) catch |err| {
        std.debug.print("impossible de lire {s} : {s}\n", .{ path, @errorName(err) });
        std.process.exit(1);
    };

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
    // Plusieurs dizaines de Kio : sur le tas plutôt que sur la pile.
    const gameboy = try arena.create(gb.GameBoy);
    gameboy.* = gb.GameBoy.init(cart);

    // Sans pile (ou sans RAM), rien à sauvegarder.
    var saver: ?Saver = null;
    if (gameboy.bus.cart.hasBattery() and gameboy.bus.cart.ram().len > 0) {
        const sav_path = try save.savePath(arena, path);
        const loaded = save.load(init.io, std.Io.Dir.cwd(), sav_path, arena, &gameboy.bus.cart) catch |err| {
            // On s'arrête plutôt que de jouer sans : la première
            // sauvegarde automatique écraserait ce fichier.
            switch (err) {
                error.SaveSizeMismatch => std.debug.print(
                    "{s} refusé : sa taille ne correspond pas à la RAM de la cartouche ({d} octets)\n",
                    .{ sav_path, gameboy.bus.cart.ram().len },
                ),
                else => std.debug.print("impossible de lire {s} : {s}\n", .{ sav_path, @errorName(err) }),
            }
            std.process.exit(1);
        };
        std.debug.print("Sauvegarde : {s}{s}\n", .{ sav_path, if (loaded) " (chargée)" else " (nouvelle)" });
        saver = .{ .io = init.io, .path = sav_path, .cart = &gameboy.bus.cart };
    }
    // À la fermeture, quelle que soit la sortie de `run` : Échap, croix
    // de la fenêtre ou erreur.
    defer if (saver) |*s| if (s.auto.pending(s.cart)) s.write();

    try run(gameboy, header.title, if (saver) |*s| s else null, &options);
}

/// Lit zigboy.ini, ou le crée avec les valeurs par défaut. Un fichier
/// illisible ou des lignes fautives sont signalés sans arrêter le jeu.
fn loadOptions(io: std.Io, arena: std.mem.Allocator) config.Config {
    const cwd = std.Io.Dir.cwd();
    const text = cwd.readFileAlloc(io, config.file_name, arena, .limited(64 * 1024)) catch |err| {
        if (err != error.FileNotFound) {
            std.debug.print("impossible de lire {s} ({s}) : options par défaut\n", .{ config.file_name, @errorName(err) });
        } else if (cwd.writeFile(io, .{ .sub_path = config.file_name, .data = config.default_text })) |_| {
            std.debug.print("Options : {s} (créé, valeurs par défaut)\n", .{config.file_name});
        } else |write_err| {
            std.debug.print("impossible de créer {s} ({s}) : options par défaut\n", .{ config.file_name, @errorName(write_err) });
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
    auto: save.AutoSave = .{},

    /// Écrit le fichier. Un échec est signalé sans arrêter le jeu : la RAM
    /// reste en attente et sera réessayée à la prochaine échéance.
    fn write(self: *Saver) void {
        save.write(self.io, std.Io.Dir.cwd(), self.path, self.cart.ram()) catch |err| {
            std.debug.print("impossible d'écrire {s} : {s}\n", .{ self.path, @errorName(err) });
            return;
        };
        self.auto.saved(self.cart);
    }
};

fn run(gameboy: *gb.GameBoy, title: []const u8, saver: ?*Saver, options: *const config.Config) !void {
    if (!c.SDL_Init(c.SDL_INIT_VIDEO)) return sdlError("SDL_Init");
    defer c.SDL_Quit();

    var title_buf: [96]u8 = undefined;
    const window_title = std.fmt.bufPrintSentinel(&title_buf, "Zigboy - {s}", .{title}, 0) catch "Zigboy";

    var window: ?*c.SDL_Window = null;
    var renderer: ?*c.SDL_Renderer = null;
    if (!c.SDL_CreateWindowAndRenderer(
        window_title,
        palette.width * @as(c_int, options.scale),
        palette.height * @as(c_int, options.scale),
        c.SDL_WINDOW_RESIZABLE,
        &window,
        &renderer,
    )) return sdlError("SDL_CreateWindowAndRenderer");
    defer c.SDL_DestroyWindow(window);
    defer c.SDL_DestroyRenderer(renderer);
    var fullscreen = options.fullscreen;
    if (fullscreen) _ = c.SDL_SetWindowFullscreen(window, true);
    const keys = resolveKeys(options);

    // Si la fenêtre est redimensionnée, l'image garde un facteur
    // d'échelle entier, centrée avec des bandes noires.
    if (!c.SDL_SetRenderLogicalPresentation(renderer, palette.width, palette.height, c.SDL_LOGICAL_PRESENTATION_INTEGER_SCALE))
        return sdlError("SDL_SetRenderLogicalPresentation");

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

    var muted = options.muted;
    const audio_stream = openAudio(&gameboy.bus.apu);
    defer if (audio_stream) |stream| c.SDL_DestroyAudioStream(stream);
    if (audio_stream) |stream| setVolume(stream, options.volume, muted);

    var current_palette = options.palette;
    var colors = current_palette.colors(options.custom);
    const turbo_speed: pacing.Turbo = .{ .speed = options.turbo };

    var pixels: palette.Pixels = undefined;
    var deadline = c.SDL_GetTicksNS();
    var fps_start = deadline;
    var fps_frames: u32 = 0;
    var turbo = false;
    var frame_count: u64 = 0;
    while (true) {
        var event: c.SDL_Event = undefined;
        while (c.SDL_PollEvent(&event)) {
            switch (event.type) {
                c.SDL_EVENT_QUIT => return,
                // Plein écran quitté ou demandé hors de F11 (par le
                // système) : on suit, pour que F11 bascule dans le bon sens.
                c.SDL_EVENT_WINDOW_ENTER_FULLSCREEN => fullscreen = true,
                c.SDL_EVENT_WINDOW_LEAVE_FULLSCREEN => fullscreen = false,
                c.SDL_EVENT_KEY_DOWN, c.SDL_EVENT_KEY_UP => {
                    const down = event.type == c.SDL_EVENT_KEY_DOWN;
                    if (down and event.key.key == c.SDLK_ESCAPE) return;
                    // Répétition automatique du clavier : la touche est
                    // déjà enfoncée, ce n'est pas un nouvel appui.
                    if (event.key.repeat) continue;
                    const action = keys.action(event.key.key) orelse continue;
                    if (action.button()) |button| {
                        gameboy.bus.setButton(button, down);
                        continue;
                    }
                    switch (action) {
                        .turbo => {
                            turbo = down;
                            // L'échéance repart de maintenant : sinon,
                            // restée loin dans le passé (ou calée sur
                            // l'autre vitesse), elle ferait enchaîner des
                            // images (ou se recaler) au hasard.
                            deadline = c.SDL_GetTicksNS();
                        },
                        .mute => if (down) {
                            muted = !muted;
                            if (audio_stream) |stream| setVolume(stream, options.volume, muted);
                            std.debug.print("Son : {s}\n", .{if (muted) "coupé" else "rétabli"});
                        },
                        .palette => if (down) {
                            current_palette = current_palette.next();
                            colors = current_palette.colors(options.custom);
                            std.debug.print("Palette : {s}\n", .{@tagName(current_palette)});
                        },
                        .fullscreen => if (down) {
                            _ = c.SDL_SetWindowFullscreen(window, !fullscreen);
                        },
                        else => unreachable, // les boutons, traités plus haut
                    }
                },
                else => {},
            }
        }

        try runFrame(gameboy);
        frame_count += 1;
        if (audio_stream) |stream| pushAudio(stream, &gameboy.bus.apu, turbo);
        if (saver) |s| if (s.auto.update(s.cart, c.SDL_GetTicksNS())) s.write();

        if (!turbo or frame_count % turbo_speed.presentEvery() == 0) {
            palette.toRgba(&gameboy.bus.ppu.framebuffer, &colors, &pixels);
            if (!c.SDL_UpdateTexture(texture, null, &pixels, palette.width * @sizeOf(palette.Rgba)))
                return sdlError("SDL_UpdateTexture");
            _ = c.SDL_RenderClear(renderer);
            _ = c.SDL_RenderTexture(renderer, texture, null, null);
            _ = c.SDL_RenderPresent(renderer);
        }

        var now = c.SDL_GetTicksNS();
        fps_frames += 1;
        if (now - fps_start >= ns_per_s) {
            const elapsed: f64 = @floatFromInt(now - fps_start);
            const fps = @as(f64, @floatFromInt(fps_frames)) * ns_per_s / elapsed;
            var buf: [96]u8 = undefined;
            if (std.fmt.bufPrintSentinel(&buf, "Zigboy - {s} - {d:.1} FPS{s}", .{ title, fps, if (muted) " - muet" else "" }, 0)) |t|
                _ = c.SDL_SetWindowTitle(window, t)
            else |_| {}
            fps_start = now;
            fps_frames = 0;
        }

        // FPS ci-dessus : images *émulées*, affichées ou non.
        const step = if (turbo) turbo_speed.step() orelse continue else pacing.frame_ns;
        deadline = pacing.nextDeadline(deadline, now, step);
        now = c.SDL_GetTicksNS();
        if (deadline > now) c.SDL_DelayNS(deadline - now);
    }
}

/// Exécute jusqu'à la fin de l'image en cours. Si l'écran est éteint
/// (LCDC bit 7), `frame_ready` ne passe jamais à `true` : on s'arrête
/// alors après la durée d'une image, pour que la fenêtre reste réactive.
fn runFrame(gameboy: *gb.GameBoy) !void {
    const ppu = &gameboy.bus.ppu;
    ppu.frame_ready = false;
    var cycles: u32 = 0;
    while (!ppu.frame_ready and cycles < m_cycles_per_frame) {
        cycles += gameboy.step() catch |err| {
            const cpu = &gameboy.cpu;
            std.debug.print("PC={X:0>4} opcode {X:0>2} : {s}\n", .{ cpu.pc, gameboy.bus.read(cpu.pc), @errorName(err) });
            return err;
        };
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
