//! PPU (Picture Processing Unit) : la machine à états qui rythme l'écran.
//!
//! Une frame = 154 lignes de 456 dots (1 dot = 1 cycle d'horloge,
//! 4 dots par M-cycle), soit 70 224 dots.
//!
//!   lignes 0..143   (visibles) :
//!       dots   0..79   mode 2  OAM scan (recherche des sprites de la ligne)
//!       dots  80..251  mode 3  dessin (durée fixe de 172 dots pour l'instant)
//!       dots 252..455  mode 0  HBlank
//!   lignes 144..153 :          mode 1  VBlank, toute la ligne
//!
//! L'interruption VBlank part à l'entrée de la ligne 144.
//!
//! Chaque ligne visible est dessinée d'un coup dans `framebuffer` au
//! passage en mode 0 (`renderLine`), avec les registres du moment.
//!
//! La fenêtre est une seconde couche de tuiles, sans défilement, posée
//! sur le fond à partir de l'écran (WX − 7, WY) jusqu'aux bords droit et
//! bas. Elle a sa propre ligne courante (`window_line`), qui n'avance que
//! sur les lignes où elle a vraiment été dessinée : masquée quelques
//! lignes puis réaffichée, elle reprend là où elle s'était arrêtée.
//!
//! Sprites : à chaque ligne, les 10 premiers sprites de l'OAM qui la
//! couvrent en Y (quel que soit X) sont retenus. En chaque pixel, le
//! premier opaque dans l'ordre X croissant puis index OAM croissant
//! l'emporte ; la couleur 0 est transparente. Avec son bit de priorité,
//! il passe derrière les couleurs 1 à 3 du fond et de la fenêtre.
//!
//! L'interruption STAT (« LCD STAT », IF bit 1) a plusieurs sources,
//! activées par les bits 3 à 6 de STAT : mode 0, mode 1, mode 2, LY = LYC.
//! Le matériel en fait un seul fil, le OU des sources activées, et ne lève
//! l'interruption que quand ce fil passe de 0 à 1 (front montant). Tant
//! qu'une source le tient à 1, une autre source qui s'allume ne déclenche
//! rien : c'est le « STAT blocking ».
//!
//! En mode GBC (`cgb`), la ligne va dans `color_framebuffer`. Chaque
//! case des tilemaps a un octet d'attributs dans la banque 1 de la VRAM
//! (palette, banque de la tuile, retournements, priorité), et LCDC bit 0
//! ne masque plus le fond. Les sprites prennent leur palette (0 à 7) et
//! la banque de leur tuile dans les bits 0-3 de leur octet d'attributs.
//! Entre sprites, l'ordre de l'OAM décide seul (sauf OPRI bit 0 = 1).
//! Devant le fond, trois bits décident, dans cet ordre :
//!   1. LCDC bit 0 = 0 : les sprites passent devant tout ;
//!   2. couleur 0 du fond : le sprite passe devant ;
//!   3. sinon, si la case du fond (bit 7 de son attribut) ou le sprite
//!      (bit 7 du sien) demande la priorité au fond, le sprite est caché.
//!
//! Écran éteint (LCDC bit 7 = 0) : LY = 0, mode 0, le PPU ne bouge plus.
//! Au rallumage, il repart du dot 0 de la ligne 0.
//!
//! Le PPU possède aussi la VRAM (tuiles et tilemaps) et l'OAM (attributs
//! des 40 sprites) : le bus ne fait qu'aiguiller vers elles. Le CPU y a
//! accès à tout moment, même en modes 2 et 3 : le vrai matériel le
//! bloque, mais dmg-acid2 n'en a pas besoin.

const std = @import("std");
const state = @import("state.zig");

pub const Mode = enum(u2) {
    hblank = 0,
    vblank = 1,
    oam_scan = 2,
    drawing = 3,
};

/// Interruptions demandées par un `tick`. Le bus les reporte dans IF.
pub const Interrupts = struct {
    vblank: bool = false,
    /// Front montant du fil d'interruption STAT.
    stat: bool = false,
    /// Pas une interruption : le PPU vient d'entrer en mode 0 (H-Blank)
    /// sur une ligne visible. Le HDMA du mode H-Blank copie alors un bloc.
    hblank: bool = false,
};

pub const dots_per_line = 456;
pub const lines_per_frame = 154;
pub const dots_per_frame = dots_per_line * lines_per_frame;
/// Première ligne de VBlank (= nombre de lignes visibles).
pub const vblank_line = 144;

const oam_scan_end = 80;
/// Dot où reprend la ligne 0 quand l'écran est rallumé.
const lcd_on_dot = 4;
const drawing_end = oam_scan_end + 172;

/// LCDC bit 7 : écran allumé.
const lcdc_enable: u8 = 0x80;
/// STAT bit 2 : LY == LYC (lecture seule, calculé à la lecture).
const stat_coincidence: u8 = 0x04;
/// STAT bits 3 à 6 : sources de l'interruption STAT, écrites par le jeu.
const stat_irq_hblank: u8 = 0x08;
const stat_irq_vblank: u8 = 0x10;
const stat_irq_oam: u8 = 0x20;
const stat_irq_lyc: u8 = 0x40;
const stat_writable: u8 = 0x78;

/// LCDC bit 0 (DMG) : fond et fenêtre affichés.
const lcdc_bg_enable: u8 = 0x01;
/// LCDC bit 1 : sprites affichés.
const lcdc_obj_enable: u8 = 0x02;
/// LCDC bit 2 : sprites de 8 × 16 (sinon 8 × 8).
const lcdc_obj_size: u8 = 0x04;
/// LCDC bit 3 : tilemap du fond en 0x9C00 (sinon 0x9800).
const lcdc_bg_map: u8 = 0x08;
/// LCDC bit 4 : tuiles en 0x8000, index non signé (sinon base 0x9000,
/// index signé).
const lcdc_tile_data: u8 = 0x10;
/// LCDC bit 5 : fenêtre affichée.
const lcdc_window_enable: u8 = 0x20;
/// LCDC bit 6 : tilemap de la fenêtre en 0x9C00 (sinon 0x9800).
const lcdc_window_map: u8 = 0x40;

pub const screen_width = 160;
pub const screen_height = vblank_line;

/// Taille d'une banque de VRAM. La GBC en a 2, la Game Boy une seule.
pub const vram_size = 0x2000;
pub const vram_banks = 2;
pub const oam_size = 0xA0;

const sprite_count = oam_size / 4;
/// Le PPU ne retient que 10 sprites par ligne.
const max_sprites_per_line = 10;

/// Octet 3 d'un sprite dans l'OAM.
/// Bit 7 : passe derrière les couleurs 1 à 3 du fond et de la fenêtre.
const attr_bg_priority: u8 = 0x80;
const attr_y_flip: u8 = 0x40;
const attr_x_flip: u8 = 0x20;
/// Bit 4 (DMG) : palette OBP1 (sinon OBP0).
const attr_palette: u8 = 0x10;
/// Bit 3 (GBC) : tuile lue dans la banque 1 de la VRAM.
const attr_bank: u8 = 0x08;
/// Bits 0-2 (GBC) : palette couleur des sprites (OCPD), de 0 à 7.
const attr_cgb_palette: u8 = 0x07;

/// Un sprite tel que stocké dans l'OAM (4 octets). Y et X sont décalés :
/// le coin haut gauche est à l'écran en (X − 8, Y − 16), si bien que
/// Y = 0 ou X = 0 cache entièrement le sprite.
const Sprite = struct {
    y: u8,
    x: u8,
    tile: u8,
    attrs: u8,

    fn fromOam(oam: *const [oam_size]u8, index: usize) Sprite {
        const b = oam[index * 4 ..][0..4];
        return .{ .y = b[0], .x = b[1], .tile = b[2], .attrs = b[3] };
    }

    fn lessX(_: void, a: Sprite, b: Sprite) bool {
        return a.x < b.x;
    }
};

/// Octet d'attributs d'une case de tilemap (GBC) : à la même place que
/// le numéro de tuile, mais dans la banque 1 de la VRAM.
const TileAttrs = packed struct(u8) {
    /// Palette couleur du fond (BCPD), de 0 à 7.
    palette: u3,
    /// Banque de VRAM où lire la tuile.
    bank: u1,
    _unused: u1,
    x_flip: bool,
    y_flip: bool,
    /// Les couleurs 1 à 3 de la tuile passent devant les sprites.
    priority: bool,
};

/// Un pixel du fond ou de la fenêtre en mode GBC, avant palette. Les
/// sprites ont besoin de `color` et `priority` pour savoir s'ils passent
/// devant.
const BgPixel = struct {
    color: u2 = 0,
    palette: u3 = 0,
    priority: bool = false,
};

/// Couleur de la GBC : 5 bits par composante, rouge dans les bits 0-4,
/// vert dans 5-9, bleu dans 10-14.
pub const Rgb555 = u15;
pub const white: Rgb555 = 0x7FFF;

/// Une mémoire de palettes de la GBC (fond ou sprites) et son couple de
/// registres : xCPS choisit l'octet, xCPD le lit ou l'écrit.
/// 8 palettes × 4 couleurs × 2 octets (little-endian) = 64 octets.
pub const ColorPalettes = struct {
    data: [64]u8,
    /// Bits 0-5 de xCPS : l'octet que voit xCPD.
    index: u6 = 0,
    /// Bit 7 de xCPS : `index` avance après chaque écriture dans xCPD.
    auto_increment: bool = false,

    /// Toutes les couleurs à `value`.
    pub fn filled(value: Rgb555) ColorPalettes {
        var self: ColorPalettes = .{ .data = undefined };
        for (0..32) |i| std.mem.writeInt(u16, self.data[i * 2 ..][0..2], value, .little);
        return self;
    }

    /// xCPS : le bit 6 n'existe pas et se lit à 1.
    pub fn readSpec(self: *const ColorPalettes) u8 {
        return @as(u8, @intFromBool(self.auto_increment)) << 7 | 0x40 | self.index;
    }

    pub fn writeSpec(self: *ColorPalettes, value: u8) void {
        self.index = @truncate(value);
        self.auto_increment = value & 0x80 != 0;
    }

    /// xCPD. `locked` : le PPU dessine (mode 3) et occupe la mémoire des
    /// palettes ; le CPU lit 0xFF.
    pub fn readData(self: *const ColorPalettes, locked: bool) u8 {
        return if (locked) 0xFF else self.data[self.index];
    }

    /// En mode 3, l'écriture est perdue mais l'index avance quand même.
    pub fn writeData(self: *ColorPalettes, value: u8, locked: bool) void {
        if (!locked) self.data[self.index] = value;
        if (self.auto_increment) self.index +%= 1;
    }

    /// La couleur `color` (0 à 3) de la palette `palette` (0 à 7). Le
    /// bit 15 de chaque paire d'octets est ignoré.
    pub fn color(self: *const ColorPalettes, palette: u3, n: u2) Rgb555 {
        const i = (@as(usize, palette) * 4 + n) * 2;
        return @truncate(std.mem.readInt(u16, self.data[i..][0..2], .little));
    }
};

pub const Ppu = struct {
    /// VRAM (0x8000..0x9FFF) : banque 0 dans `vram[0..vram_size]`,
    /// banque 1 (GBC seulement) juste après. Le rendu lit la banque 0
    /// directement ; le CPU passe par `vramIndex`.
    vram: [vram_size * vram_banks]u8 = @splat(0),
    /// VBK (0xFF4F) : la banque de VRAM que voit le CPU. Reste à 0 en
    /// mode DMG, où le bus ignore le registre.
    vram_bank: u1 = 0,
    /// Mode GBC : rendu dans `color_framebuffer`, avec les attributs de
    /// tuiles. Fixé par `GameBoy.initModel`, comme `Bus.model`, et pas
    /// dans les sauvegardes d'état.
    cgb: bool = false,
    /// OPRI (0xFF6C, GBC) bit 0 : 0 = entre sprites, l'ordre de l'OAM
    /// décide ; 1 = X d'abord, comme sur DMG. Le boot ROM de la GBC le met
    /// à 0 pour un jeu GBC. Sauvegardé par `Bus.serializeCgb` (il est
    /// arrivé avec la version 4 du format).
    opri: u1 = 0,
    /// OAM (0xFE00..0xFE9F), indexée depuis 0 : 40 sprites × 4 octets.
    oam: [oam_size]u8 = @splat(0),

    /// L'image : une teinte par pixel (0 = blanc à 3 = noir), palette
    /// déjà appliquée.
    framebuffer: [screen_height][screen_width]u2 = @splat(@splat(0)),
    /// L'image en mode GBC, couleurs déjà appliquées. Rempli seulement en
    /// mode CGB ; en mode DMG, seul `framebuffer` sert.
    color_framebuffer: [screen_height][screen_width]Rgb555 = @splat(@splat(white)),

    /// Position dans la ligne courante, de 0 à 455.
    dot: u16 = 0,
    /// LY (0xFF44) : ligne courante, de 0 à 153. Lecture seule.
    ly: u8 = 0,
    /// Au démarrage, `vblank` pour que STAT se lise 0x85 comme après le
    /// boot ROM. Incohérent avec LY = 0, mais corrigé au dot 80 de la
    /// première ligne, où le PPU passe en mode 3.
    mode: Mode = .vblank,
    /// Passe à `true` à l'entrée du VBlank : une image complète est prête.
    /// C'est à celui qui l'affiche de la remettre à `false`.
    frame_ready: bool = false,

    /// LCDC (0xFF40) : contrôle de l'écran. 0x91 après le boot ROM :
    /// écran allumé, tiles en 0x8000, fond affiché.
    lcdc: u8 = 0x91,
    /// STAT (0xFF41), bits 3 à 6 seulement (les sources d'interruption).
    /// À la lecture, les bits 0-1 viennent de `mode`, le bit 2 de
    /// LY == LYC, et le bit 7 vaut toujours 1.
    stat: u8 = 0x85 & stat_writable,
    /// LYC (0xFF45) : ligne à comparer à LY.
    lyc: u8 = 0,
    /// État actuel du fil d'interruption STAT (le OU des sources activées).
    /// On le garde pour détecter le front montant.
    stat_line: bool = false,
    /// Bit 2 de STAT (LY = LYC). La comparaison n'a lieu que l'écran
    /// allumé : éteint, le bit garde sa dernière valeur, même si LYC
    /// change ou si LY retombe à 0.
    lyc_match: bool = true,
    /// BGP (0xFF47) : palette du fond. 0xFC = 3, 3, 3, 0 (indices 3 à 0).
    bgp: u8 = 0xFC,
    /// SCY, SCX (0xFF42, 0xFF43) : défilement du fond.
    scy: u8 = 0,
    scx: u8 = 0,
    /// DMA (0xFF46) : dernière valeur écrite. La copie elle-même est
    /// faite par le bus, le seul à voir toute la mémoire.
    dma: u8 = 0xFF,
    /// OBP0, OBP1 (0xFF48, 0xFF49) : palettes des sprites (la couleur 0
    /// est transparente, ses bits sont ignorés). Le boot ROM ne les
    /// initialise pas : 0xFF, comme la plupart des émulateurs.
    obp0: u8 = 0xFF,
    obp1: u8 = 0xFF,
    /// WY, WX (0xFF4A, 0xFF4B) : position de la fenêtre (X décalé de 7).
    wy: u8 = 0,
    wx: u8 = 0,
    /// LY a valu WY depuis le début de la frame. La fenêtre ne s'affiche
    /// qu'après : remettre WY sous LY en cours de frame ne la fait pas
    /// apparaître.
    wy_triggered: bool = false,
    /// Ligne de la fenêtre à dessiner (compteur interne, distinct de LY).
    /// N'avance que sur les lignes où la fenêtre a été dessinée.
    window_line: u8 = 0,

    /// BCPS/BCPD (0xFF68, 0xFF69) : palettes du fond et de la fenêtre.
    /// Le boot ROM de la GBC les met en blanc ; sans lui, on fait pareil.
    bg_palettes: ColorPalettes = .filled(white),
    /// OCPS/OCPD (0xFF6A, 0xFF6B) : palettes des sprites. Le boot ROM ne
    /// les initialise pas : on les laisse à 0 (noir).
    obj_palettes: ColorPalettes = .{ .data = @splat(0) },

    /// Tout, framebuffer compris : après un chargement, l'écran montre
    /// l'image de la sauvegarde sans attendre la frame suivante. Sauf
    /// `cgb`, qui découle du modèle, et `opri` (voir `Bus.serializeCgb`).
    pub fn serialize(self: *const Ppu, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try state.writeFields(w, self, unsaved);
    }

    pub fn deserialize(self: *Ppu, r: *std.Io.Reader) state.ReadError!void {
        try state.readFields(r, self, unsaved);
    }

    /// `lyc_match`, ajouté en version 7, est écrit à la fin du fichier
    /// (voir `GameBoy.saveState`).
    const unsaved: []const []const u8 = &.{ "cgb", "opri", "lyc_match" };

    /// Index dans `vram` de l'adresse CPU `addr` (0x8000..0x9FFF), dans
    /// la banque choisie par VBK.
    pub fn vramIndex(self: *const Ppu, addr: u16) usize {
        return @as(usize, self.vram_bank) * vram_size + (addr - 0x8000);
    }

    /// VBK (0xFF4F) : seul le bit 0 existe, les autres se lisent à 1.
    pub fn readVbk(self: *const Ppu) u8 {
        return 0xFE | @as(u8, self.vram_bank);
    }

    pub fn writeVbk(self: *Ppu, value: u8) void {
        self.vram_bank = @truncate(value);
    }

    /// OPRI (0xFF6C) : seul le bit 0 existe, les autres se lisent à 1.
    pub fn readOpri(self: *const Ppu) u8 {
        return 0xFE | @as(u8, self.opri);
    }

    pub fn writeOpri(self: *Ppu, value: u8) void {
        self.opri = @truncate(value);
    }

    /// Le PPU lit les palettes pendant le mode 3 : le CPU n'y a pas accès.
    fn palettesLocked(self: *const Ppu) bool {
        return self.enabled() and self.mode == .drawing;
    }

    /// Registres de palettes couleur, 0xFF68..0xFF6B (GBC seulement :
    /// c'est au bus de ne pas appeler ces fonctions en mode DMG).
    pub fn readColorPalette(self: *const Ppu, addr: u16) u8 {
        return switch (addr) {
            0xFF68 => self.bg_palettes.readSpec(),
            0xFF69 => self.bg_palettes.readData(self.palettesLocked()),
            0xFF6A => self.obj_palettes.readSpec(),
            0xFF6B => self.obj_palettes.readData(self.palettesLocked()),
            else => unreachable,
        };
    }

    pub fn writeColorPalette(self: *Ppu, addr: u16, value: u8) void {
        switch (addr) {
            0xFF68 => self.bg_palettes.writeSpec(value),
            0xFF69 => self.bg_palettes.writeData(value, self.palettesLocked()),
            0xFF6A => self.obj_palettes.writeSpec(value),
            0xFF6B => self.obj_palettes.writeData(value, self.palettesLocked()),
            else => unreachable,
        }
    }

    /// Fait avancer le PPU de `dots` cycles d'horloge.
    /// Renvoie les interruptions à lever.
    pub fn tick(self: *Ppu, dots: u16) Interrupts {
        var irq: Interrupts = .{};
        if (!self.enabled()) return irq;
        var remaining = dots;
        // On saute d'une frontière (dot 80, 252 ou 456) à la suivante
        // plutôt que d'avancer dot par dot.
        while (remaining > 0) {
            const boundary: u16 = if (self.dot < oam_scan_end)
                oam_scan_end
            else if (self.dot < drawing_end)
                drawing_end
            else
                dots_per_line;
            const step = @min(remaining, boundary - self.dot);
            self.dot += step;
            remaining -= step;
            if (self.dot == boundary) {
                self.crossBoundary(&irq);
                self.updateStatLine(&irq);
            }
        }
        return irq;
    }

    // --- Bug de corruption de l'OAM (DMG) -------------------------------
    //
    // Pendant le mode 2, le PPU lit l'OAM rangée par rangée : 20 rangées
    // de 8 octets, une par M-cycle. Un accès du CPU à 0xFE00..0xFEFF au
    // même moment (lecture, écriture, ou simple incrément / décrément
    // d'un registre 16 bits qui pointe là, voir `Cpu.oamBug`) abîme la
    // rangée en cours de lecture. Les formules sont celles des Pan Docs,
    // sur des mots de 16 bits : comme elles ne font que des opérations
    // bit à bit, l'ordre des deux octets d'un mot n'a pas d'importance.
    // La GBC n'a pas ce bug.

    /// Rangée de l'OAM (0 à 19) que lit le PPU `ahead` dots après la
    /// position actuelle, ou `null` s'il n'est pas en mode 2 à ce moment.
    /// La ligne 0 qui suit l'allumage de l'écran n'a pas de mode 2.
    pub fn oamScanRow(self: *const Ppu, ahead: u16) ?u5 {
        if (self.cgb or !self.enabled()) return null;
        // La rangée n est lue entre les dots 4n + lag et 4n + lag + 3.
        // Avant `lag`, c'est encore la fin de la ligne précédente (HBlank
        // ou VBlank) : pas de corruption.
        if (self.dot + ahead < oam_row_lag) return null;
        var dot = self.dot + ahead - oam_row_lag;
        var ly = self.ly;
        // Première ligne après l'allumage : mode 0 jusqu'au dot 80.
        var first_line = self.ly == 0 and self.mode == .hblank and self.dot < oam_scan_end;
        while (dot >= dots_per_line) {
            dot -= dots_per_line;
            ly = if (ly + 1 == lines_per_frame) 0 else ly + 1;
            first_line = false;
        }
        if (ly >= vblank_line or first_line or dot >= oam_scan_end) return null;
        return @intCast(dot / 4);
    }

    /// Retard (en dots) de la lecture des rangées sur le début de la
    /// ligne, réglé sur les ROMs oam_bug de Blargg.
    const oam_row_lag = 8;

    /// Ce que le CPU fait sur le bus de l'OAM pendant un M-cycle.
    pub const OamAccess = enum {
        read,
        write,
        /// Lecture et incrément / décrément dans le même M-cycle
        /// (POP, LD A,(HL+), LD A,(HL-)...).
        read_inc,
    };

    /// Applique la corruption due à un accès `kind` du CPU `ahead` dots
    /// après la position actuelle. Rien hors du mode 2.
    pub fn oamBug(self: *Ppu, kind: OamAccess, ahead: u16) void {
        const row = self.oamScanRow(ahead) orelse return;
        switch (kind) {
            .write => self.corruptRow(row, writeGlitch),
            .read => self.corruptRow(row, readGlitch),
            .read_inc => {
                // Ni sur les 4 premières rangées, ni sur la dernière.
                if (row >= 4 and row < 19) {
                    const a = self.oamWord(row - 2, 0);
                    const b = self.oamWord(row - 1, 0);
                    const c = self.oamWord(row, 0);
                    const d = self.oamWord(row - 1, 2);
                    self.setOamWord(row - 1, 0, (b & (a | c | d)) | (a & c & d));
                    // La rangée précédente, ainsi modifiée, est recopiée
                    // dans la rangée lue et dans celle d'avant la précédente.
                    const prev = self.oam[(@as(usize, row) - 1) * 8 ..][0..8].*;
                    self.oam[@as(usize, row) * 8 ..][0..8].* = prev;
                    self.oam[(@as(usize, row) - 2) * 8 ..][0..8].* = prev;
                }
                self.corruptRow(row, readGlitch);
            },
        }
    }

    fn writeGlitch(a: u16, b: u16, c: u16) u16 {
        return ((a ^ c) & (b ^ c)) ^ c;
    }

    fn readGlitch(a: u16, b: u16, c: u16) u16 {
        return b | (a & c);
    }

    /// Corruption simple de la rangée `row` (jamais la rangée 0) : son
    /// premier mot devient `glitch(a, b, c)`, avec a son ancienne valeur,
    /// b et c les mots 0 et 2 de la rangée précédente ; ses trois autres
    /// mots sont recopiés de la rangée précédente.
    fn corruptRow(self: *Ppu, row: u5, comptime glitch: fn (u16, u16, u16) u16) void {
        if (row == 0) return;
        const a = self.oamWord(row, 0);
        const b = self.oamWord(row - 1, 0);
        const c = self.oamWord(row - 1, 2);
        self.setOamWord(row, 0, glitch(a, b, c));
        const base = @as(usize, row) * 8;
        @memcpy(self.oam[base + 2 .. base + 8], self.oam[base - 6 .. base]);
    }

    fn oamWord(self: *const Ppu, row: u5, word: u2) u16 {
        const i = @as(usize, row) * 8 + @as(usize, word) * 2;
        return std.mem.readInt(u16, self.oam[i..][0..2], .little);
    }

    fn setOamWord(self: *Ppu, row: u5, word: u2, value: u16) void {
        const i = @as(usize, row) * 8 + @as(usize, word) * 2;
        std.mem.writeInt(u16, self.oam[i..][0..2], value, .little);
    }

    pub fn enabled(self: *const Ppu) bool {
        return self.lcdc & lcdc_enable != 0;
    }

    /// Le OU des sources d'interruption STAT activées.
    fn statConditions(self: *const Ppu) bool {
        // La ligne 0 qui suit l'allumage se lit en mode 0 jusqu'au dot 80
        // (voir `write`), mais ce n'est pas un HBlank : pas d'interruption.
        const hblank = self.mode == .hblank and self.dot >= drawing_end;
        return (self.stat & stat_irq_hblank != 0 and hblank) or
            (self.stat & stat_irq_vblank != 0 and self.mode == .vblank) or
            (self.stat & stat_irq_oam != 0 and self.mode == .oam_scan) or
            (self.stat & stat_irq_lyc != 0 and self.lyc_match);
    }

    /// Recalcule le fil STAT et lève l'interruption sur front montant.
    /// À appeler après tout ce qui peut changer une source : changement
    /// de mode ou de ligne, écriture dans LCDC, STAT ou LYC.
    ///
    /// Écran éteint, rien n'est recalculé : le bit LY = LYC et le fil
    /// gardent leur valeur. Au rallumage, un front n'a lieu que si le fil
    /// était bas (mooneye ppu/stat_lyc_onoff).
    fn updateStatLine(self: *Ppu, irq: *Interrupts) void {
        if (!self.enabled()) return;
        self.lyc_match = self.ly == self.lyc;
        const line = self.statConditions();
        if (line and !self.stat_line) irq.stat = true;
        self.stat_line = line;
    }

    fn crossBoundary(self: *Ppu, irq: *Interrupts) void {
        const visible = self.ly < vblank_line;
        switch (self.dot) {
            oam_scan_end => if (visible) {
                self.mode = .drawing;
            },
            drawing_end => if (visible) {
                self.renderLine();
                self.mode = .hblank;
                irq.hblank = true;
            },
            dots_per_line => {
                self.dot = 0;
                self.ly += 1;
                if (self.ly == lines_per_frame) self.ly = 0;
                if (self.ly < vblank_line) {
                    self.mode = .oam_scan;
                } else if (self.ly == vblank_line) {
                    self.mode = .vblank;
                    self.frame_ready = true;
                    self.resetWindow();
                    irq.vblank = true;
                }
            },
            else => unreachable,
        }
    }

    /// Dessine la ligne LY dans le framebuffer (`color_framebuffer` en
    /// mode GBC).
    pub fn renderLine(self: *Ppu) void {
        if (self.ly == self.wy) self.wy_triggered = true;
        if (self.cgb) return self.renderLineCgb();
        const row = &self.framebuffer[self.ly];
        // Indices de couleur (avant BGP) du fond et de la fenêtre : la
        // priorité des sprites se décide sur eux, pas sur la teinte.
        // DMG : LCDC bit 0 = 0, couleur 0 partout, sprites par-dessus.
        var bg_colors: [screen_width]u2 = @splat(0);
        if (self.lcdc & lcdc_bg_enable != 0) self.renderBackground(u2, &bg_colors);
        for (row, bg_colors) |*pixel, color| pixel.* = applyPalette(self.bgp, color);
        if (self.lcdc & lcdc_obj_enable != 0) self.renderSprites(row, &bg_colors);
    }

    /// La ligne LY en mode GBC. Le fond est toujours dessiné : LCDC
    /// bit 0 ne le masque plus, il retire seulement sa priorité sur les
    /// sprites.
    fn renderLineCgb(self: *Ppu) void {
        const row = &self.color_framebuffer[self.ly];
        var bg: [screen_width]BgPixel = undefined;
        self.renderBackground(BgPixel, &bg);
        for (row, bg) |*pixel, p| pixel.* = self.bg_palettes.color(p.palette, p.color);
        if (self.lcdc & lcdc_obj_enable != 0) self.renderSpritesCgb(row, &bg);
    }

    /// Fond puis fenêtre de la ligne LY : indices de couleur (`u2`) en
    /// DMG, `BgPixel` en GBC.
    fn renderBackground(self: *Ppu, comptime Pixel: type, colors: *[screen_width]Pixel) void {
        // Premier pixel de l'écran couvert par la fenêtre. WX < 7 : elle
        // déborde à gauche et commence en x = 0, ses 7 − WX premières
        // colonnes cachées. WX > 166 : hors de l'écran.
        const window_start: u16 = self.wx -| 7;
        const window_shown = self.lcdc & lcdc_window_enable != 0 and
            self.wy_triggered and window_start < screen_width;

        const bg_map = mapBase(self.lcdc & lcdc_bg_map != 0);
        const window_map = mapBase(self.lcdc & lcdc_window_map != 0);
        // Coordonnées dans la carte de fond 256 × 256 : les u8 reviennent
        // à 0 après 255, comme sur le matériel.
        const bg_y = self.ly +% self.scy;
        for (colors, 0..) |*color, x| {
            color.* = if (window_shown and x >= window_start)
                // Colonne de la fenêtre : x − (WX − 7), sans passer par un
                // nombre négatif quand WX < 7.
                self.mapPixel(Pixel, window_map, @intCast(x + 7 - self.wx), self.window_line)
            else
                self.mapPixel(Pixel, bg_map, @as(u8, @intCast(x)) +% self.scx, bg_y);
        }
        if (window_shown) self.window_line +%= 1;
    }

    fn spriteHeight(self: *const Ppu) u8 {
        return if (self.lcdc & lcdc_obj_size != 0) 16 else 8;
    }

    /// Les (au plus) 10 premiers sprites de l'OAM qui couvrent la ligne
    /// LY, quel que soit leur X : un sprite hors de l'écran en X compte
    /// quand même dans la limite.
    fn selectSprites(self: *const Ppu, buf: *[max_sprites_per_line]Sprite) []Sprite {
        // Y et LY décalés de 16 : pas de nombre négatif pour un sprite
        // qui dépasse en haut de l'écran.
        const line = @as(u16, self.ly) + 16;
        const height = self.spriteHeight();
        var n: usize = 0;
        for (0..sprite_count) |i| {
            const sprite = Sprite.fromOam(&self.oam, i);
            if (line >= sprite.y and line < @as(u16, sprite.y) + height) {
                buf[n] = sprite;
                n += 1;
                if (n == max_sprites_per_line) break;
            }
        }
        return buf[0..n];
    }

    /// Sprites de la ligne LY, par-dessus `row`.
    fn renderSprites(self: *const Ppu, row: *[screen_width]u2, bg_colors: *const [screen_width]u2) void {
        var buf: [max_sprites_per_line]Sprite = undefined;
        const sprites = self.selectSprites(&buf);
        // Ordre de priorité (DMG) : X croissant, puis index OAM croissant.
        sortByX(sprites);
        for (row, bg_colors, 0..) |*pixel, bg_color, x| {
            const hit = self.spriteAt(sprites, x) orelse continue;
            const behind = hit.sprite.attrs & attr_bg_priority != 0 and bg_color != 0;
            if (!behind) {
                const palette = if (hit.sprite.attrs & attr_palette != 0) self.obp1 else self.obp0;
                pixel.* = applyPalette(palette, hit.color);
            }
        }
    }

    /// Sprites de la ligne LY en mode GBC, par-dessus `row`. `bg` donne,
    /// pour chaque pixel, la couleur et la priorité du fond.
    fn renderSpritesCgb(self: *const Ppu, row: *[screen_width]Rgb555, bg: *const [screen_width]BgPixel) void {
        var buf: [max_sprites_per_line]Sprite = undefined;
        const sprites = self.selectSprites(&buf);
        // Par défaut, l'ordre de l'OAM, déjà celui de la sélection.
        if (self.opri == 1) sortByX(sprites);
        // LCDC bit 0 = 0 : le fond perd toute priorité.
        const bg_can_win = self.lcdc & lcdc_bg_enable != 0;
        for (row, bg, 0..) |*pixel, b, x| {
            const hit = self.spriteAt(sprites, x) orelse continue;
            const bg_asks = b.priority or hit.sprite.attrs & attr_bg_priority != 0;
            if (bg_can_win and b.color != 0 and bg_asks) continue;
            const palette: u3 = @intCast(hit.sprite.attrs & attr_cgb_palette);
            pixel.* = self.obj_palettes.color(palette, hit.color);
        }
    }

    /// X croissant, puis index OAM croissant : le tri par insertion est
    /// stable et la sélection suit l'ordre de l'OAM, donc à X égal,
    /// l'ordre de l'OAM est conservé.
    fn sortByX(sprites: []Sprite) void {
        std.sort.insertion(Sprite, sprites, {}, Sprite.lessX);
    }

    const SpriteHit = struct { sprite: Sprite, color: u2 };

    /// Le sprite qui l'emporte en x : le premier opaque de `sprites`,
    /// rangés par priorité. Il gagne même s'il passe derrière le fond :
    /// ceux de priorité plus basse restent cachés.
    fn spriteAt(self: *const Ppu, sprites: []const Sprite, x: usize) ?SpriteHit {
        for (sprites) |sprite| {
            if (self.spritePixel(sprite, x)) |color| return .{ .sprite = sprite, .color = color };
        }
        return null;
    }

    /// Couleur du sprite en x sur la ligne LY, ou `null` s'il ne couvre
    /// pas ce pixel ou s'il y est transparent (couleur 0).
    fn spritePixel(self: *const Ppu, sprite: Sprite, x: usize) ?u2 {
        // À l'écran, le sprite couvre x de X − 8 à X − 1.
        if (x + 8 < sprite.x or x + 8 >= @as(usize, sprite.x) + 8) return null;
        var col: u8 = @intCast(x + 8 - sprite.x);
        const height = self.spriteHeight();
        var line: u8 = @intCast(@as(u16, self.ly) + 16 - sprite.y);
        if (sprite.attrs & attr_x_flip != 0) col = 7 - col;
        if (sprite.attrs & attr_y_flip != 0) line = height - 1 - line;
        // Toujours en 0x8000, index non signé. En 8 × 16, la tuile du
        // haut est l'index pair, celle du bas la suivante (bit 0 ignoré) :
        // ses 16 lignes sont contiguës en VRAM.
        const tile = if (height == 16) sprite.tile & 0xFE else sprite.tile;
        // GBC : la tuile peut venir de la banque 1. Sur DMG, le bit 3 des
        // attributs n'a pas de sens et est ignoré.
        const bank_base: u16 = if (self.cgb and sprite.attrs & attr_bank != 0) vram_size else 0;
        const color = self.tilePixel(bank_base + @as(u16, tile) * 16, col, line);
        return if (color == 0) null else color;
    }

    /// Nouvelle frame (ou écran éteint) : la fenêtre repart de sa ligne 0
    /// et attend de nouveau que LY atteigne WY.
    fn resetWindow(self: *Ppu) void {
        self.wy_triggered = false;
        self.window_line = 0;
    }

    /// Le pixel (x, y) d'une carte de tuiles (fond ou fenêtre)
    /// commençant en `map_base`.
    ///   - DMG (`u2`) : son indice de couleur (0 à 3, avant palette).
    ///   - GBC (`BgPixel`) : la case de la carte a aussi un octet
    ///     d'attributs dans la banque 1, qui donne la palette, la banque
    ///     de la tuile, ses retournements et sa priorité.
    fn mapPixel(self: *const Ppu, comptime Pixel: type, map_base: u16, x: u8, y: u8) Pixel {
        // La carte fait 32 × 32 tuiles de 8 × 8 pixels.
        const offset = map_base + @as(u16, y / 8) * 32 + x / 8;
        const tile_addr = self.tileAddress(self.vram[offset]);
        if (Pixel == u2) return self.tilePixel(tile_addr, x % 8, y % 8);

        const attrs: TileAttrs = @bitCast(self.vram[vram_size + offset]);
        const col = if (attrs.x_flip) 7 - x % 8 else x % 8;
        const row = if (attrs.y_flip) 7 - y % 8 else y % 8;
        const bank_base = @as(u16, attrs.bank) * vram_size;
        return .{
            .color = self.tilePixel(bank_base + tile_addr, col, row),
            .palette = attrs.palette,
            .priority = attrs.priority,
        };
    }

    /// Adresse (dans la VRAM) des 16 octets d'une tuile, selon LCDC bit 4.
    fn tileAddress(self: *const Ppu, index: u8) u16 {
        if (self.lcdc & lcdc_tile_data != 0) return @as(u16, index) * 16;
        // Base 0x9000, index de -128 à 127 : 0x8800..0x97FF.
        const signed: i16 = @as(i8, @bitCast(index));
        return @intCast(0x1000 + signed * 16);
    }

    /// Une tuile = 8 lignes de 2 octets. Le bit 7 de chaque octet est le
    /// pixel de gauche ; le premier octet donne le bit 0 de la couleur,
    /// le second le bit 1.
    fn tilePixel(self: *const Ppu, tile_addr: u16, x: u8, y: u8) u2 {
        const lo = self.vram[tile_addr + @as(u16, y) * 2];
        const hi = self.vram[tile_addr + @as(u16, y) * 2 + 1];
        const bit: u3 = @intCast(7 - x);
        const b0: u2 = @intCast((lo >> bit) & 1);
        const b1: u2 = @intCast((hi >> bit) & 1);
        return b1 << 1 | b0;
    }

    pub fn read(self: *const Ppu, addr: u16) u8 {
        return switch (addr) {
            0xFF40 => self.lcdc,
            0xFF41 => blk: {
                const coincidence: u8 = if (self.lyc_match) stat_coincidence else 0;
                break :blk 0x80 | self.stat | coincidence | @backingInt(self.mode);
            },
            0xFF42 => self.scy,
            0xFF43 => self.scx,
            0xFF44 => self.ly,
            0xFF45 => self.lyc,
            0xFF46 => self.dma,
            0xFF47 => self.bgp,
            0xFF48 => self.obp0,
            0xFF49 => self.obp1,
            0xFF4A => self.wy,
            0xFF4B => self.wx,
            else => unreachable,
        };
    }

    /// Une écriture peut lever l'interruption STAT : activer une source
    /// déjà vraie, ou écrire dans LYC la ligne en cours, fait monter le fil.
    pub fn write(self: *Ppu, addr: u16, value: u8) Interrupts {
        var irq: Interrupts = .{};
        switch (addr) {
            0xFF40 => {
                const was_on = self.enabled();
                self.lcdc = value;
                if (was_on and !self.enabled()) {
                    // Extinction : tout s'arrête en ligne 0, mode 0.
                    self.dot = 0;
                    self.ly = 0;
                    self.mode = .hblank;
                    self.resetWindow();
                } else if (!was_on and self.enabled()) {
                    // Rallumage : la ligne 0 repart du dot 4, elle dure
                    // donc 452 dots (LY passe à 1 un M-cycle plus tôt :
                    // oam_bug 1-lcd_sync de Blargg). Cette première ligne
                    // n'a pas de mode 2 : STAT lit le mode 0 jusqu'au
                    // dot 80, où commence le mode 3.
                    self.dot = lcd_on_dot;
                    self.mode = .hblank;
                }
            },
            // Seuls les bits 3 à 6 (sources de l'interruption STAT) s'écrivent.
            0xFF41 => self.stat = value & stat_writable,
            0xFF42 => self.scy = value,
            0xFF43 => self.scx = value,
            // LY est en lecture seule.
            0xFF44 => {},
            0xFF45 => self.lyc = value,
            0xFF46 => self.dma = value,
            0xFF47 => self.bgp = value,
            0xFF48 => self.obp0 = value,
            0xFF49 => self.obp1 = value,
            0xFF4A => self.wy = value,
            0xFF4B => self.wx = value,
            else => unreachable,
        }
        self.updateStatLine(&irq);
        return irq;
    }
};

/// Début (dans la VRAM) d'une tilemap : 0x9C00 si le bit de LCDC
/// correspondant est à 1, sinon 0x9800.
fn mapBase(high: bool) u16 {
    return if (high) 0x1C00 else 0x1800;
}

/// Une palette DMG = 4 teintes de 2 bits : bits 1-0 pour la couleur 0,
/// bits 3-2 pour la couleur 1, etc.
fn applyPalette(palette: u8, color: u2) u2 {
    return @truncate(palette >> (@as(u3, color) * 2));
}

// --- Tests -----------------------------------------------------------------

const expectEqual = std.testing.expectEqual;

test "valeurs après le boot ROM : LCDC = 0x91, STAT = 0x85, BGP = 0xFC" {
    const ppu: Ppu = .{};
    try expectEqual(@as(u8, 0x91), ppu.read(0xFF40));
    try expectEqual(@as(u8, 0x85), ppu.read(0xFF41));
    try expectEqual(@as(u8, 0xFC), ppu.read(0xFF47));
    try expectEqual(@as(u8, 0), ppu.read(0xFF44));
}

test "SCY, SCX, DMA, palettes, WY, WX : relus tels qu'écrits" {
    var ppu: Ppu = .{};
    const addrs = [_]u16{ 0xFF42, 0xFF43, 0xFF46, 0xFF47, 0xFF48, 0xFF49, 0xFF4A, 0xFF4B };
    for (addrs, 0..) |addr, i| {
        const value: u8 = @intCast(0x11 * (i + 1));
        try expectEqual(false, ppu.write(addr, value).stat);
        try expectEqual(value, ppu.read(addr));
    }
}

test "une ligne : mode 2 pendant 80 dots, 3 pendant 172, puis 0" {
    var ppu: Ppu = .{};
    _ = ppu.tick(79);
    try expectEqual(@as(u16, 79), ppu.dot);
    _ = ppu.tick(1);
    try expectEqual(Mode.drawing, ppu.mode);
    _ = ppu.tick(171);
    try expectEqual(Mode.drawing, ppu.mode);
    _ = ppu.tick(1);
    try expectEqual(Mode.hblank, ppu.mode);
    _ = ppu.tick(203);
    try expectEqual(Mode.hblank, ppu.mode);
    try expectEqual(@as(u8, 0), ppu.ly);
    _ = ppu.tick(1);
    try expectEqual(Mode.oam_scan, ppu.mode);
}

test "LY = 1 après 456 dots" {
    var ppu: Ppu = .{};
    _ = ppu.tick(455);
    try expectEqual(@as(u8, 0), ppu.ly);
    _ = ppu.tick(1);
    try expectEqual(@as(u8, 1), ppu.ly);
    try expectEqual(@as(u16, 0), ppu.dot);
}

test "VBlank levée à 144 × 456 dots" {
    var ppu: Ppu = .{};
    // Par pas de 4 dots, comme le fait le bus.
    for (0..vblank_line * dots_per_line / 4 - 1) |_| {
        try expectEqual(false, ppu.tick(4).vblank);
    }
    try expectEqual(false, ppu.frame_ready);
    try expectEqual(true, ppu.tick(4).vblank);
    try expectEqual(@as(u8, 144), ppu.ly);
    try expectEqual(Mode.vblank, ppu.mode);
    try expectEqual(true, ppu.frame_ready);
}

test "une frame complète fait 70 224 dots, puis LY revient à 0" {
    var ppu: Ppu = .{};
    var vblanks: u32 = 0;
    for (0..dots_per_frame / 4 - 1) |_| {
        if (ppu.tick(4).vblank) vblanks += 1;
    }
    try expectEqual(@as(u8, 153), ppu.ly);
    try expectEqual(Mode.vblank, ppu.mode);
    _ = ppu.tick(4);
    try expectEqual(@as(u8, 0), ppu.ly);
    try expectEqual(@as(u16, 0), ppu.dot);
    try expectEqual(Mode.oam_scan, ppu.mode);
    try expectEqual(@as(u32, 1), vblanks);
}

test "tick en gros morceaux : même résultat qu'en petits pas" {
    var a: Ppu = .{};
    var b: Ppu = .{};
    const dots = 140 * dots_per_line + 100; // ligne 140, en mode 3
    try expectEqual(false, a.tick(dots).vblank);
    for (0..dots) |_| _ = b.tick(1);
    try expectEqual(b.ly, a.ly);
    try expectEqual(b.dot, a.dot);
    try expectEqual(b.mode, a.mode);
}

test "STAT : seuls les bits 3 à 6 s'écrivent, LY est en lecture seule" {
    var ppu: Ppu = .{};
    _ = ppu.write(0xFF41, 0xFF);
    try expectEqual(@as(u8, 0xFD), ppu.read(0xFF41));
    _ = ppu.write(0xFF41, 0x00);
    try expectEqual(@as(u8, 0x85), ppu.read(0xFF41));
    _ = ppu.write(0xFF44, 0x42);
    try expectEqual(@as(u8, 0), ppu.read(0xFF44));
}

/// Avance jusqu'au dot 0 de la ligne `line` (depuis l'état de démarrage).
fn gotoLine(ppu: *Ppu, line: u8) void {
    _ = ppu.tick(@as(u16, line) * dots_per_line);
}

/// Compte les interruptions STAT levées en `dots` dots, par pas de 4.
fn countStat(ppu: *Ppu, dots: u32) u32 {
    var n: u32 = 0;
    for (0..dots / 4) |_| {
        if (ppu.tick(4).stat) n += 1;
    }
    return n;
}

test "coïncidence LY = LYC : STAT bit 2 suit LY" {
    var ppu: Ppu = .{};
    _ = ppu.write(0xFF45, 5);
    try expectEqual(@as(u8, 5), ppu.read(0xFF45));
    try expectEqual(@as(u8, 0), ppu.read(0xFF41) & 0x04);
    gotoLine(&ppu, 4);
    _ = ppu.tick(455);
    try expectEqual(@as(u8, 0), ppu.read(0xFF41) & 0x04);
    _ = ppu.tick(1); // LY = 5
    try expectEqual(@as(u8, 0x04), ppu.read(0xFF41) & 0x04);
    _ = ppu.tick(455);
    try expectEqual(@as(u8, 0x04), ppu.read(0xFF41) & 0x04);
    _ = ppu.tick(1); // LY = 6
    try expectEqual(@as(u8, 0), ppu.read(0xFF41) & 0x04);
}

test "interruption STAT LYC : une fois par frame, à l'entrée de la ligne" {
    var ppu: Ppu = .{};
    _ = ppu.write(0xFF45, 100);
    _ = ppu.write(0xFF41, 0x40);
    gotoLine(&ppu, 99);
    _ = ppu.tick(452);
    try expectEqual(true, ppu.tick(4).stat);
    try expectEqual(@as(u8, 100), ppu.ly);
    // Rien d'autre jusqu'au même point de la frame suivante.
    try expectEqual(@as(u32, 0), countStat(&ppu, dots_per_frame - 4));
    try expectEqual(true, ppu.tick(4).stat);
}

test "écrire dans LYC la ligne en cours lève l'interruption tout de suite" {
    var ppu: Ppu = .{};
    _ = ppu.write(0xFF41, 0x40);
    gotoLine(&ppu, 7);
    try expectEqual(true, ppu.write(0xFF45, 7).stat);
    // Le fil est déjà haut : réécrire la même valeur ne relève rien.
    try expectEqual(false, ppu.write(0xFF45, 7).stat);
}

test "interruption STAT mode 0 : à chaque HBlank, au dot 252" {
    var ppu: Ppu = .{};
    _ = ppu.write(0xFF41, 0x08);
    gotoLine(&ppu, 3);
    _ = ppu.tick(248);
    try expectEqual(true, ppu.tick(4).stat);
    try expectEqual(Mode.hblank, ppu.mode);
    // Une seule par ligne visible, aucune en VBlank.
    var other: Ppu = .{};
    _ = other.write(0xFF41, 0x08);
    try expectEqual(@as(u32, 144), countStat(&other, dots_per_frame));
}

test "interruption STAT mode 2 : au début de chaque ligne visible" {
    var ppu: Ppu = .{};
    _ = ppu.write(0xFF41, 0x20);
    gotoLine(&ppu, 10);
    _ = ppu.tick(452);
    try expectEqual(true, ppu.tick(4).stat);
    try expectEqual(Mode.oam_scan, ppu.mode);
    try expectEqual(@as(u8, 11), ppu.ly);
    // Lignes 1 à 143, puis ligne 0 de la frame suivante. La ligne 0 de la
    // première frame démarre en mode 1 (état du boot ROM) : pas de mode 2.
    var other: Ppu = .{};
    _ = other.write(0xFF41, 0x20);
    try expectEqual(@as(u32, 144), countStat(&other, dots_per_frame));
}

test "STAT blocking : HBlank puis LYC à la ligne suivante = une seule interruption" {
    var ppu: Ppu = .{};
    // HBlank de la ligne 9 (fil à 1), puis ligne 10 avec LY = LYC : le fil
    // reste à 1 d'un bout à l'autre, donc pas de second front.
    _ = ppu.write(0xFF45, 10);
    _ = ppu.write(0xFF41, 0x48);
    gotoLine(&ppu, 9);
    try expectEqual(@as(u32, 1), countStat(&ppu, 2 * dots_per_line));
    try expectEqual(@as(u8, 11), ppu.ly);
}

test "STAT blocking : modes 0 et 2 ensemble ne doublent pas les interruptions" {
    var ppu: Ppu = .{};
    // Le HBlank de la ligne N enchaîne sur le mode 2 de la ligne N+1 sans
    // que le fil retombe : 144 HBlank, plus le mode 2 de la ligne 0 de la
    // frame suivante (le fil est retombé pendant le VBlank). Sans blocking,
    // on en compterait 144 + 144.
    _ = ppu.write(0xFF41, 0x28);
    try expectEqual(@as(u32, 145), countStat(&ppu, dots_per_frame));
}

test "écran éteint : LY = 0, mode 0, rien n'avance" {
    var ppu: Ppu = .{};
    _ = ppu.write(0xFF41, 0x78); // toutes les sources
    gotoLine(&ppu, 50);
    _ = ppu.tick(100);
    try expectEqual(false, ppu.write(0xFF40, 0x11).stat);
    try expectEqual(@as(u8, 0), ppu.read(0xFF44));
    try expectEqual(@as(u8, 0), ppu.read(0xFF41) & 0x03);
    for (0..dots_per_frame / 4 * 2) |_| {
        const irq = ppu.tick(4);
        try expectEqual(false, irq.vblank);
        try expectEqual(false, irq.stat);
    }
    try expectEqual(@as(u8, 0), ppu.ly);
    try expectEqual(@as(u16, 0), ppu.dot);
}

test "rallumage : repart du dot 4 de la ligne 0, qui dure 452 dots" {
    var ppu: Ppu = .{};
    gotoLine(&ppu, 120);
    _ = ppu.write(0xFF40, 0x11);
    _ = ppu.tick(1000);
    _ = ppu.write(0xFF41, 0x28);
    // Pas de mode 2 sur la première ligne, et son mode 0 n'est pas un
    // HBlank : aucune interruption au rallumage.
    try expectEqual(false, ppu.write(0xFF40, 0x91).stat);
    try expectEqual(Mode.hblank, ppu.mode);
    try expectEqual(@as(u8, 0), ppu.ly);
    try expectEqual(@as(u16, lcd_on_dot), ppu.dot);
    _ = ppu.tick(oam_scan_end - lcd_on_dot);
    try expectEqual(Mode.drawing, ppu.mode);
    try expectEqual(true, ppu.tick(172).stat); // le vrai HBlank
    _ = ppu.tick(203);
    try expectEqual(@as(u8, 0), ppu.ly);
    _ = ppu.tick(1);
    try expectEqual(@as(u8, 1), ppu.ly);
    // Les lignes suivantes ont leurs 456 dots.
    _ = ppu.tick(dots_per_line - 1);
    try expectEqual(@as(u8, 1), ppu.ly);
    _ = ppu.tick(1);
    try expectEqual(@as(u8, 2), ppu.ly);
}

test "bug de l'OAM : rangée lue pendant le mode 2, DMG seulement" {
    var ppu: Ppu = .{};
    gotoLine(&ppu, 10);
    // Début de la ligne 10 : la rangée n est lue aux dots 4n + 8 à 4n + 11.
    try expectEqual(@as(?u5, null), ppu.oamScanRow(0));
    try expectEqual(@as(?u5, 0), ppu.oamScanRow(8));
    try expectEqual(@as(?u5, 1), ppu.oamScanRow(12));
    try expectEqual(@as(?u5, 19), ppu.oamScanRow(84));
    try expectEqual(@as(?u5, null), ppu.oamScanRow(88));
    // Une ligne plus loin, toujours en mode 2 ; pas en VBlank.
    try expectEqual(@as(?u5, 1), ppu.oamScanRow(dots_per_line + 12));
    var vblank: Ppu = .{};
    gotoLine(&vblank, 100);
    gotoLine(&vblank, 50); // ligne 150
    try expectEqual(@as(?u5, null), vblank.oamScanRow(12));
    // La GBC n'a pas le bug.
    var color: Ppu = .{ .cgb = true };
    gotoLine(&color, 10);
    try expectEqual(@as(?u5, null), color.oamScanRow(12));
}

test "bug de l'OAM : corruption par écriture de la rangée 1" {
    var ppu: Ppu = .{};
    for (&ppu.oam, 0..) |*byte, i| byte.* = @intCast(i);
    gotoLine(&ppu, 10);
    ppu.oamBug(.write, 12); // rangée 1
    // Premier mot : ((a ^ c) & (b ^ c)) ^ c, avec a = 0x0908, b = 0x0100,
    // c = 0x0504 ; les trois autres viennent de la rangée 0.
    const a: u16 = 0x0908;
    const b: u16 = 0x0100;
    const c: u16 = 0x0504;
    try expectEqual(((a ^ c) & (b ^ c)) ^ c, std.mem.readInt(u16, ppu.oam[8..10], .little));
    try std.testing.expectEqualSlices(u8, &.{ 2, 3, 4, 5, 6, 7 }, ppu.oam[10..16]);
    // Le reste ne bouge pas.
    try expectEqual(@as(u8, 0), ppu.oam[0]);
    try expectEqual(@as(u8, 16), ppu.oam[16]);
    // Hors du mode 2, rien.
    ppu.oamBug(.write, 200);
    try expectEqual(@as(u8, 16), ppu.oam[16]);
}

test "écran éteint : le bit LY = LYC et le fil STAT gardent leur valeur" {
    var ppu: Ppu = .{};
    _ = ppu.write(0xFF45, 0x90);
    _ = ppu.write(0xFF41, 0x40);
    gotoLine(&ppu, 0x8F);
    _ = ppu.tick(dots_per_line); // LY = 0x90
    try expectEqual(@as(u8, 0x04), ppu.read(0xFF41) & 0x04);
    _ = ppu.write(0xFF40, 0x11);
    // LY retombe à 0, LYC change : le bit ne bouge pas.
    try expectEqual(@as(u8, 0xC4), ppu.read(0xFF41));
    try expectEqual(false, ppu.write(0xFF45, 0).stat);
    try expectEqual(@as(u8, 0xC4), ppu.read(0xFF41));
    // Rallumage avec LY = LYC = 0 : le fil était déjà haut, pas de front.
    try expectEqual(false, ppu.write(0xFF40, 0x91).stat);
    try expectEqual(@as(u8, 0xC4), ppu.read(0xFF41));

    // Fil bas à l'extinction : le rallumage avec LY = LYC le fait monter.
    _ = ppu.write(0xFF45, 1);
    _ = ppu.write(0xFF40, 0x11);
    _ = ppu.write(0xFF45, 0);
    try expectEqual(@as(u8, 0xC0), ppu.read(0xFF41));
    try expectEqual(true, ppu.write(0xFF40, 0x91).stat);
    try expectEqual(@as(u8, 0xC4), ppu.read(0xFF41));
}

/// Tuile de test : chaque ligne vaut les couleurs 0, 1, 2, 3, 0, 1, 2, 3
/// de gauche à droite (octet bas 0b0101_0101, octet haut 0b0011_0011).
fn writeTestTile(ppu: *Ppu, tile_addr: u16) void {
    for (0..8) |row| {
        ppu.vram[tile_addr + row * 2] = 0x55;
        ppu.vram[tile_addr + row * 2 + 1] = 0x33;
    }
}

/// PPU avec le LCDC donné et la palette identité (couleur n = teinte n).
fn testPpu(lcdc: u8) Ppu {
    var ppu: Ppu = .{};
    ppu.lcdc = lcdc;
    ppu.bgp = 0xE4; // 3, 2, 1, 0
    return ppu;
}

const expectEqualSlices = std.testing.expectEqualSlices;

test "VBK : deux banques de VRAM, lues 0xFE | banque" {
    var ppu: Ppu = .{};
    try std.testing.expectEqual(@as(u8, 0xFE), ppu.readVbk());
    try std.testing.expectEqual(@as(usize, 0x0000), ppu.vramIndex(0x8000));
    try std.testing.expectEqual(@as(usize, 0x1FFF), ppu.vramIndex(0x9FFF));

    ppu.writeVbk(0xFF); // seul le bit 0 compte
    try std.testing.expectEqual(@as(u8, 0xFF), ppu.readVbk());
    try std.testing.expectEqual(@as(usize, 0x2000), ppu.vramIndex(0x8000));
    try std.testing.expectEqual(@as(usize, 0x3FFF), ppu.vramIndex(0x9FFF));

    ppu.writeVbk(0x02);
    try std.testing.expectEqual(@as(u8, 0xFE), ppu.readVbk());
}

test "fond : la banque 1 n'est pas dessinée, même choisie par VBK" {
    var ppu = testPpu(0x91);
    writeTestTile(&ppu, 0x0010);
    ppu.vram[vram_size + 0x1800] = 1; // tilemap de la banque 1
    ppu.writeVbk(1);
    ppu.renderLine();
    // La tilemap de la banque 0 dit tuile 0, vide.
    try expectEqualSlices(u2, &.{ 0, 0, 0, 0, 0, 0, 0, 0 }, ppu.framebuffer[0][0..8]);
}

test "palettes couleur : le fond démarre en blanc, les sprites en noir" {
    const ppu: Ppu = .{};
    for (0..8) |p| for (0..4) |n| {
        try std.testing.expectEqual(white, ppu.bg_palettes.color(@intCast(p), @intCast(n)));
        try std.testing.expectEqual(@as(Rgb555, 0), ppu.obj_palettes.color(@intCast(p), @intCast(n)));
    };
    try std.testing.expectEqual(white, ppu.color_framebuffer[0][0]);
}

test "palettes couleur : BCPS choisit l'octet, bit 6 lu à 1" {
    var ppu: Ppu = .{};
    ppu.lcdc = 0; // écran éteint : jamais en mode 3
    try std.testing.expectEqual(@as(u8, 0x40), ppu.readColorPalette(0xFF68));
    ppu.writeColorPalette(0xFF68, 0x3F | 0x40); // bit 6 ignoré
    try std.testing.expectEqual(@as(u8, 0x7F), ppu.readColorPalette(0xFF68));
    ppu.writeColorPalette(0xFF68, 0x85);
    try std.testing.expectEqual(@as(u8, 0xC5), ppu.readColorPalette(0xFF68));
}

test "palettes couleur : auto-incrément après écriture, pas après lecture" {
    var ppu: Ppu = .{};
    ppu.lcdc = 0;
    // Palette 2, couleur 1 = octet 2 × 8 + 1 × 2 = 18. Rouge pur : 0x001F.
    ppu.writeColorPalette(0xFF68, 0x80 | 18);
    ppu.writeColorPalette(0xFF69, 0x1F);
    ppu.writeColorPalette(0xFF69, 0x00);
    try std.testing.expectEqual(@as(u8, 0xC0 | 20), ppu.readColorPalette(0xFF68));
    try std.testing.expectEqual(@as(Rgb555, 0x001F), ppu.bg_palettes.color(2, 1));

    // Bleu pur (0x7C00) en sprites, palette 7 couleur 3 = octets 62-63.
    ppu.writeColorPalette(0xFF6A, 0x80 | 62);
    ppu.writeColorPalette(0xFF6B, 0x00);
    ppu.writeColorPalette(0xFF6B, 0xFC); // bit 15 à 1 : ignoré
    try std.testing.expectEqual(@as(Rgb555, 0x7C00), ppu.obj_palettes.color(7, 3));
    // L'index fait le tour : 63 + 1 = 0.
    try std.testing.expectEqual(@as(u8, 0xC0), ppu.readColorPalette(0xFF6A));

    // Sans le bit 7, l'index ne bouge pas ; la lecture ne le fait jamais.
    ppu.writeColorPalette(0xFF6A, 62);
    ppu.writeColorPalette(0xFF6B, 0x12);
    try std.testing.expectEqual(@as(u8, 0x12), ppu.readColorPalette(0xFF6B));
    try std.testing.expectEqual(@as(u8, 0x12), ppu.readColorPalette(0xFF6B));
    try std.testing.expectEqual(@as(u8, 0x40 | 62), ppu.readColorPalette(0xFF6A));
}

test "palettes couleur : inaccessibles pendant le mode 3" {
    var ppu: Ppu = .{};
    _ = ppu.tick(80); // ligne 0, début du mode 3
    try std.testing.expectEqual(Mode.drawing, ppu.mode);
    ppu.writeColorPalette(0xFF68, 0x80);
    try std.testing.expectEqual(@as(u8, 0xFF), ppu.readColorPalette(0xFF69));
    ppu.writeColorPalette(0xFF69, 0x00); // perdue, mais l'index avance
    try std.testing.expectEqual(@as(u8, 0xC1), ppu.readColorPalette(0xFF68));
    try std.testing.expectEqual(white, ppu.bg_palettes.color(0, 0));
    // Les registres xCPS restent accessibles.
    _ = ppu.tick(172); // mode 0
    try std.testing.expectEqual(@as(u8, 0x7F), ppu.readColorPalette(0xFF69));
}

test "fond : tuile 1 en 0x8010, tilemap 0x9800" {
    var ppu = testPpu(0x91);
    writeTestTile(&ppu, 0x0010);
    ppu.vram[0x1800] = 1; // tuile (0, 0) de la carte
    ppu.renderLine();
    try expectEqualSlices(u2, &.{ 0, 1, 2, 3, 0, 1, 2, 3 }, ppu.framebuffer[0][0..8]);
    // La tuile voisine (index 0, vide) : couleur 0.
    try expectEqual(@as(u2, 0), ppu.framebuffer[0][11]);
}

test "fond : BGP est appliquée" {
    var ppu = testPpu(0x91);
    ppu.bgp = 0x1B; // inversée : couleur n -> teinte 3 - n
    writeTestTile(&ppu, 0x0010);
    ppu.vram[0x1800] = 1;
    ppu.renderLine();
    try expectEqualSlices(u2, &.{ 3, 2, 1, 0, 3, 2, 1, 0 }, ppu.framebuffer[0][0..8]);
}

test "fond : la ligne est dessinée au passage en mode 0" {
    var ppu = testPpu(0x91);
    writeTestTile(&ppu, 0x0010);
    @memset(ppu.vram[0x1800..0x1C00], 1); // toute la carte
    gotoLine(&ppu, 5);
    _ = ppu.tick(drawing_end - 1);
    try expectEqual(@as(u2, 0), ppu.framebuffer[5][3]);
    _ = ppu.tick(1);
    try expectEqual(Mode.hblank, ppu.mode);
    try expectEqual(@as(u2, 3), ppu.framebuffer[5][3]);
    try expectEqual(@as(u2, 3), ppu.framebuffer[5][159]);
    try expectEqual(@as(u2, 0), ppu.framebuffer[6][3]);
}

test "fond : SCX décale vers la gauche, SCY vers le haut" {
    var ppu = testPpu(0x91);
    // Tuile (1, 1) de la carte : pixels 8 à 15 en x et en y.
    writeTestTile(&ppu, 0x0010);
    ppu.vram[0x1800 + 32 + 1] = 1;
    ppu.scx = 10;
    ppu.scy = 3;
    ppu.ly = 5; // ligne 8 de la carte
    ppu.renderLine();
    // Écran x = 0 -> carte x = 10 : 3e pixel de la tuile.
    try expectEqualSlices(u2, &.{ 2, 3, 0, 1, 2, 3 }, ppu.framebuffer[5][0..6]);
    try expectEqual(@as(u2, 0), ppu.framebuffer[5][6]); // carte x = 16
    ppu.ly = 4; // ligne 7 de la carte : au-dessus de la tuile
    ppu.renderLine();
    try expectEqual(@as(u2, 0), ppu.framebuffer[4][1]);
}

test "fond : le défilement revient à 0 après 255" {
    var ppu = testPpu(0x91);
    writeTestTile(&ppu, 0x0010);
    ppu.vram[0x1800] = 1; // tuile (0, 0)
    ppu.scx = 252;
    ppu.scy = 250;
    ppu.ly = 6; // 250 + 6 = 256 -> ligne 0 de la carte
    ppu.renderLine();
    // Écran x = 4 -> carte x = 256 -> 0.
    try expectEqualSlices(u2, &.{ 0, 1, 2, 3, 0, 1, 2, 3 }, ppu.framebuffer[6][4..12]);
    try expectEqual(@as(u2, 0), ppu.framebuffer[6][3]); // carte x = 255
}

test "fond : LCDC bit 3 choisit la tilemap 0x9C00" {
    var ppu = testPpu(0x99);
    writeTestTile(&ppu, 0x0010);
    ppu.vram[0x1C00] = 1;
    ppu.renderLine();
    try expectEqual(@as(u2, 3), ppu.framebuffer[0][3]);
    ppu.lcdc = 0x91;
    ppu.renderLine();
    try expectEqual(@as(u2, 0), ppu.framebuffer[0][3]);
}

test "fond : LCDC bit 4 = 0, index signé autour de 0x9000" {
    var ppu = testPpu(0x81);
    writeTestTile(&ppu, 0x1000); // index 0 -> 0x9000
    writeTestTile(&ppu, 0x0FF0); // index 0xFF (-1) -> 0x8FF0
    writeTestTile(&ppu, 0x0800); // index 0x80 (-128) -> 0x8800
    writeTestTile(&ppu, 0x0010); // 0x8010 : ne doit pas être lue
    ppu.vram[0x1800] = 0;
    ppu.vram[0x1801] = 0xFF;
    ppu.vram[0x1802] = 1; // -> 0x9010, vide
    ppu.vram[0x1803] = 0x80;
    ppu.renderLine();
    try expectEqual(@as(u2, 3), ppu.framebuffer[0][3]);
    try expectEqual(@as(u2, 3), ppu.framebuffer[0][11]);
    try expectEqual(@as(u2, 0), ppu.framebuffer[0][19]);
    try expectEqual(@as(u2, 3), ppu.framebuffer[0][27]);
}

test "fond : LCDC bit 0 = 0, couleur 0 partout" {
    var ppu = testPpu(0x90);
    ppu.bgp = 0x1B; // couleur 0 -> teinte 3
    writeTestTile(&ppu, 0x0010);
    @memset(ppu.vram[0x1800..0x1C00], 1);
    ppu.renderLine();
    for (ppu.framebuffer[0]) |pixel| try expectEqual(@as(u2, 3), pixel);
}

/// Tuile de test pour la fenêtre : ligne 0 en couleur 3, ligne 1 en
/// couleur 2, ligne 2 en couleur 1, le reste en couleur 0. On voit ainsi
/// quelle ligne de la fenêtre a été dessinée.
fn writeRowsTile(ppu: *Ppu, tile_addr: u16) void {
    @memset(ppu.vram[tile_addr..][0..16], 0);
    ppu.vram[tile_addr + 0] = 0xFF;
    ppu.vram[tile_addr + 1] = 0xFF;
    ppu.vram[tile_addr + 3] = 0xFF;
    ppu.vram[tile_addr + 4] = 0xFF;
}

test "fenêtre : commence en (WX − 7, WY), tilemap choisie par LCDC bit 6" {
    // Fond : carte 0x9800 à 0 (tuile vide). Fenêtre : carte 0x9C00 à 1.
    var ppu = testPpu(0xF1);
    writeTestTile(&ppu, 0x0010);
    @memset(ppu.vram[0x1C00..0x2000], 1);
    ppu.wx = 7 + 20;
    ppu.wy = 3;
    ppu.ly = 2;
    ppu.renderLine();
    for (ppu.framebuffer[2]) |pixel| try expectEqual(@as(u2, 0), pixel);
    ppu.ly = 3;
    ppu.renderLine();
    try expectEqual(@as(u2, 0), ppu.framebuffer[3][19]);
    try expectEqualSlices(u2, &.{ 0, 1, 2, 3, 0, 1, 2, 3 }, ppu.framebuffer[3][20..28]);
    try expectEqual(@as(u2, 3), ppu.framebuffer[3][159]);

    // LCDC bit 6 = 0 : la fenêtre lit la carte 0x9800, vide.
    ppu.lcdc = 0xB1;
    ppu.ly = 4;
    ppu.renderLine();
    for (ppu.framebuffer[4]) |pixel| try expectEqual(@as(u2, 0), pixel);
}

test "fenêtre : LCDC bit 5 = 0, pas de fenêtre" {
    var ppu = testPpu(0xD1);
    writeTestTile(&ppu, 0x0010);
    @memset(ppu.vram[0x1C00..0x2000], 1);
    ppu.wx = 7;
    ppu.renderLine();
    for (ppu.framebuffer[0]) |pixel| try expectEqual(@as(u2, 0), pixel);
}

test "fenêtre : WX < 7, les premières colonnes sont cachées" {
    var ppu = testPpu(0xF1);
    writeTestTile(&ppu, 0x0010);
    @memset(ppu.vram[0x1C00..0x2000], 1);
    ppu.wx = 4; // colonne 3 de la fenêtre en x = 0
    ppu.renderLine();
    try expectEqualSlices(u2, &.{ 3, 0, 1, 2, 3 }, ppu.framebuffer[0][0..5]);
}

test "fenêtre : le compteur de ligne n'avance que si elle est dessinée" {
    var ppu = testPpu(0xF1);
    writeRowsTile(&ppu, 0x0010);
    @memset(ppu.vram[0x1C00..0x2000], 1);
    ppu.wx = 7;
    ppu.renderLine(); // LY 0 : ligne 0 de la fenêtre
    try expectEqual(@as(u2, 3), ppu.framebuffer[0][0]);

    ppu.lcdc = 0xD1; // LY 1 : fenêtre masquée par LCDC
    ppu.ly = 1;
    ppu.renderLine();
    ppu.lcdc = 0xF1;
    ppu.wx = 167; // LY 2 : fenêtre hors de l'écran
    ppu.ly = 2;
    ppu.renderLine();
    try expectEqual(@as(u8, 1), ppu.window_line);

    ppu.wx = 7; // LY 3 : reprend à sa ligne 1, pas à la ligne 3
    ppu.ly = 3;
    ppu.renderLine();
    try expectEqual(@as(u2, 2), ppu.framebuffer[3][0]);
    try expectEqual(@as(u8, 2), ppu.window_line);
}

test "fenêtre : n'apparaît qu'une fois LY = WY atteint dans la frame" {
    var ppu = testPpu(0xF1);
    writeRowsTile(&ppu, 0x0010);
    @memset(ppu.vram[0x1C00..0x2000], 1);
    ppu.wx = 7;
    ppu.wy = 100;
    gotoLine(&ppu, 10);
    // WY repasse sous LY en cours de frame : LY = WY n'a jamais eu lieu.
    ppu.wy = 5;
    _ = ppu.tick(drawing_end);
    try expectEqual(@as(u2, 0), ppu.framebuffer[10][0]);
    try expectEqual(@as(u8, 0), ppu.window_line);
}

test "fenêtre : repart de sa ligne 0 à chaque frame" {
    var ppu = testPpu(0xF1);
    writeRowsTile(&ppu, 0x0010);
    @memset(ppu.vram[0x1C00..0x2000], 1);
    ppu.wx = 7;
    ppu.wy = 2;
    gotoLine(&ppu, 4); // lignes 2 et 3 dessinées avec la fenêtre
    try expectEqual(@as(u2, 0), ppu.framebuffer[1][0]);
    try expectEqual(@as(u2, 3), ppu.framebuffer[2][0]);
    try expectEqual(@as(u2, 2), ppu.framebuffer[3][0]);
    try expectEqual(@as(u8, 2), ppu.window_line);

    // Jusqu'au début de la ligne 3 de la frame suivante.
    for (0..lines_per_frame - 4 + 3) |_| _ = ppu.tick(dots_per_line);
    try expectEqual(@as(u8, 3), ppu.ly);
    try expectEqual(@as(u2, 0), ppu.framebuffer[1][0]);
    try expectEqual(@as(u2, 3), ppu.framebuffer[2][0]);
    try expectEqual(@as(u8, 1), ppu.window_line);
}

/// Écrit le sprite `index` de l'OAM.
fn setSprite(ppu: *Ppu, index: usize, y: u8, x: u8, tile: u8, attrs: u8) void {
    @memcpy(ppu.oam[index * 4 ..][0..4], &[_]u8{ y, x, tile, attrs });
}

/// PPU avec fond (vide) et sprites 8 × 8 affichés, OBP0 identité.
fn spritePpu() Ppu {
    var ppu = testPpu(0x93);
    ppu.obp0 = 0xE4;
    return ppu;
}

/// Tuile pleine de la couleur `color`.
fn writeSolidTile(ppu: *Ppu, tile_addr: u16, color: u2) void {
    const lo: u8 = if (color & 1 != 0) 0xFF else 0;
    const hi: u8 = if (color & 2 != 0) 0xFF else 0;
    for (0..8) |row| {
        ppu.vram[tile_addr + row * 2] = lo;
        ppu.vram[tile_addr + row * 2 + 1] = hi;
    }
}

test "sprites : coin haut gauche en (X − 8, Y − 16)" {
    var ppu = spritePpu();
    writeTestTile(&ppu, 0x0010);
    setSprite(&ppu, 0, 16 + 5, 8 + 20, 1, 0);
    ppu.ly = 4;
    ppu.renderLine();
    for (ppu.framebuffer[4]) |pixel| try expectEqual(@as(u2, 0), pixel);
    ppu.ly = 5;
    ppu.renderLine();
    try expectEqual(@as(u2, 0), ppu.framebuffer[5][19]);
    try expectEqualSlices(u2, &.{ 0, 1, 2, 3, 0, 1, 2, 3 }, ppu.framebuffer[5][20..28]);
    try expectEqual(@as(u2, 0), ppu.framebuffer[5][28]);
    ppu.ly = 13; // 8 lignes plus bas : sorti du sprite
    ppu.renderLine();
    try expectEqual(@as(u2, 0), ppu.framebuffer[13][23]);
}

test "sprites : à moitié hors de l'écran, à gauche et en haut" {
    var ppu = spritePpu();
    writeTestTile(&ppu, 0x0010);
    setSprite(&ppu, 0, 16 - 3, 8 - 2, 1, 0); // coin en (-2, -3)
    ppu.renderLine(); // ligne 3 du sprite, colonnes 2 à 7
    try expectEqualSlices(u2, &.{ 2, 3, 0, 1, 2, 3, 0 }, ppu.framebuffer[0][0..7]);
    ppu.ly = 5; // ligne 8 du sprite : en dehors
    ppu.renderLine();
    try expectEqual(@as(u2, 0), ppu.framebuffer[5][1]);
}

test "sprites : LCDC bit 1 = 0, pas de sprites" {
    var ppu = spritePpu();
    ppu.lcdc = 0x91;
    writeSolidTile(&ppu, 0x0010, 3);
    setSprite(&ppu, 0, 16, 8, 1, 0);
    ppu.renderLine();
    try expectEqual(@as(u2, 0), ppu.framebuffer[0][0]);
}

test "sprites : dessinés même si LCDC bit 0 = 0" {
    var ppu = spritePpu();
    ppu.lcdc = 0x92;
    writeSolidTile(&ppu, 0x0010, 2);
    setSprite(&ppu, 0, 16, 8, 1, attr_bg_priority);
    ppu.renderLine();
    // Fond éteint = couleur 0 : même un sprite « derrière » est visible.
    try expectEqual(@as(u2, 2), ppu.framebuffer[0][0]);
}

test "sprites : 10 par ligne au plus, dans l'ordre de l'OAM, X ignoré" {
    var ppu = spritePpu();
    writeSolidTile(&ppu, 0x0010, 3);
    setSprite(&ppu, 0, 16, 0, 1, 0); // X = 0 : invisible, mais compte
    setSprite(&ppu, 1, 100, 8, 1, 0); // autre ligne : ne compte pas
    for (2..12) |i| setSprite(&ppu, i, 16, @intCast(8 * i), 1, 0);
    ppu.renderLine();
    // Retenus : 0, puis 2 à 10. Le sprite 11 est le 11e : ignoré.
    for (2..11) |i| try expectEqual(@as(u2, 3), ppu.framebuffer[0][8 * i - 8]);
    try expectEqual(@as(u2, 0), ppu.framebuffer[0][8 * 11 - 8]);
}

test "sprites : 8 × 16, le bit 0 de l'index est ignoré" {
    var ppu = spritePpu();
    ppu.lcdc = 0x97;
    writeSolidTile(&ppu, 0x0020, 1); // tuile 2 : haut
    writeSolidTile(&ppu, 0x0030, 2); // tuile 3 : bas
    setSprite(&ppu, 0, 16, 8, 3, 0); // index 3 -> tuiles 2 et 3
    ppu.renderLine();
    try expectEqual(@as(u2, 1), ppu.framebuffer[0][0]);
    ppu.ly = 15;
    ppu.renderLine();
    try expectEqual(@as(u2, 2), ppu.framebuffer[15][0]);
    ppu.ly = 16;
    ppu.renderLine();
    try expectEqual(@as(u2, 0), ppu.framebuffer[16][0]);
    // En 8 × 8, la ligne 8 n'est plus couverte.
    ppu.lcdc = 0x93;
    ppu.ly = 8;
    ppu.renderLine();
    try expectEqual(@as(u2, 0), ppu.framebuffer[8][0]);
}

test "sprites : retournements X et Y" {
    var ppu = spritePpu();
    writeTestTile(&ppu, 0x0010); // colonnes 0, 1, 2, 3, 0, 1, 2, 3
    writeRowsTile(&ppu, 0x0020); // lignes 3, 2, 1, puis 0
    setSprite(&ppu, 0, 16, 8, 1, attr_x_flip);
    setSprite(&ppu, 1, 16, 8 + 8, 2, attr_y_flip);
    ppu.renderLine();
    try expectEqualSlices(u2, &.{ 3, 2, 1, 0, 3, 2, 1, 0 }, ppu.framebuffer[0][0..8]);
    try expectEqual(@as(u2, 0), ppu.framebuffer[0][8]); // ligne 7 de la tuile
    ppu.ly = 7; // ligne 0 de la tuile
    ppu.renderLine();
    try expectEqual(@as(u2, 3), ppu.framebuffer[7][8]);

    // Y retourné en 8 × 16 : la tuile du bas passe en haut.
    ppu.lcdc = 0x97;
    writeSolidTile(&ppu, 0x0040, 1);
    writeSolidTile(&ppu, 0x0050, 2);
    setSprite(&ppu, 0, 0, 0, 0, 0);
    setSprite(&ppu, 1, 16, 8, 4, attr_y_flip);
    ppu.ly = 0;
    ppu.renderLine();
    try expectEqual(@as(u2, 2), ppu.framebuffer[0][0]);
}

test "sprites : palette OBP0 ou OBP1 selon l'attribut" {
    var ppu = spritePpu();
    writeSolidTile(&ppu, 0x0010, 1);
    ppu.obp0 = 0b00_00_10_00; // couleur 1 -> teinte 2
    ppu.obp1 = 0b00_00_11_00; // couleur 1 -> teinte 3
    setSprite(&ppu, 0, 16, 8, 1, 0);
    setSprite(&ppu, 1, 16, 16, 1, attr_palette);
    ppu.renderLine();
    try expectEqual(@as(u2, 2), ppu.framebuffer[0][0]);
    try expectEqual(@as(u2, 3), ppu.framebuffer[0][8]);
}

test "sprites : bit de priorité, derrière les couleurs 1 à 3 du fond" {
    var ppu = spritePpu();
    writeTestTile(&ppu, 0x0010); // fond : 0, 1, 2, 3, ...
    ppu.vram[0x1800] = 1;
    writeSolidTile(&ppu, 0x0020, 1); // sprite : couleur 1 partout
    ppu.obp0 = 0x00; // couleur 1 -> teinte 0, pour la distinguer du fond
    setSprite(&ppu, 0, 16, 8, 2, attr_bg_priority);
    ppu.renderLine();
    try expectEqualSlices(u2, &.{ 0, 1, 2, 3, 0, 1, 2, 3 }, ppu.framebuffer[0][0..8]);
    // Sans le bit, le sprite recouvre tout.
    setSprite(&ppu, 0, 16, 8, 2, 0);
    ppu.renderLine();
    for (ppu.framebuffer[0][0..8]) |pixel| try expectEqual(@as(u2, 0), pixel);

    // La comparaison porte sur l'indice de couleur, pas sur la teinte :
    // BGP = 0x03 rend la couleur 0 noire et la couleur 1 blanche.
    ppu.bgp = 0x03;
    ppu.obp0 = 0x04; // couleur 1 -> teinte 1
    setSprite(&ppu, 0, 16, 8, 2, attr_bg_priority);
    ppu.renderLine();
    try expectEqual(@as(u2, 1), ppu.framebuffer[0][0]); // fond couleur 0 : devant
    try expectEqual(@as(u2, 0), ppu.framebuffer[0][1]); // fond couleur 1 : derrière
}

test "sprites : le X le plus petit gagne, puis l'index OAM le plus petit" {
    var ppu = spritePpu();
    writeSolidTile(&ppu, 0x0010, 1);
    writeSolidTile(&ppu, 0x0020, 2);
    writeSolidTile(&ppu, 0x0030, 3);
    // Index 0 en X = 12, index 1 en X = 10 : le second gagne malgré son
    // index plus grand.
    setSprite(&ppu, 0, 16, 12, 1, 0);
    setSprite(&ppu, 1, 16, 10, 2, 0);
    // À X égal (X = 30), l'index 2 gagne sur l'index 3.
    setSprite(&ppu, 2, 16, 30, 3, 0);
    setSprite(&ppu, 3, 16, 30, 1, 0);
    ppu.renderLine();
    try expectEqualSlices(u2, &.{ 2, 2, 2, 2, 2, 2, 2, 2, 1, 1 }, ppu.framebuffer[0][2..12]);
    for (ppu.framebuffer[0][22..30]) |pixel| try expectEqual(@as(u2, 3), pixel);
}

test "sprites : la couleur 0 laisse voir le sprite suivant" {
    var ppu = spritePpu();
    writeTestTile(&ppu, 0x0010); // 0, 1, 2, 3, ...
    writeSolidTile(&ppu, 0x0020, 1);
    ppu.obp0 = 0xE8; // couleur 1 -> teinte 2
    ppu.obp1 = 0xE4;
    setSprite(&ppu, 0, 16, 8, 1, attr_palette); // prioritaire
    setSprite(&ppu, 1, 16, 8, 2, 0);
    ppu.renderLine();
    // Pixels 0 et 4 : le sprite 0 est transparent, le sprite 1 apparaît.
    try expectEqualSlices(u2, &.{ 2, 1, 2, 3, 2, 1, 2, 3 }, ppu.framebuffer[0][0..8]);
}

test "sprites : caché derrière le fond, il cache aussi ceux de priorité plus basse" {
    var ppu = spritePpu();
    writeSolidTile(&ppu, 0x0010, 1); // fond : couleur 1 partout
    ppu.vram[0x1800] = 1;
    ppu.bgp = 0x04; // couleur 1 -> teinte 1
    writeSolidTile(&ppu, 0x0020, 3);
    setSprite(&ppu, 0, 16, 8, 2, attr_bg_priority); // gagne, mais derrière
    setSprite(&ppu, 1, 16, 9, 2, 0); // devant le fond, mais perdant
    ppu.renderLine();
    try expectEqual(@as(u2, 1), ppu.framebuffer[0][3]);
    // Au pixel 8, seul le sprite 1 couvre : il est visible.
    try expectEqual(@as(u2, 3), ppu.framebuffer[0][8]);
}

// --- Fond et fenêtre en couleur (GBC) ----------------------------------------

const black: Rgb555 = 0;
const red: Rgb555 = 0x001F;
const green: Rgb555 = 0x03E0;
const blue: Rgb555 = 0x7C00;

/// PPU en mode GBC avec le LCDC donné. La palette 3 du fond vaut noir,
/// rouge, vert, bleu (couleurs 0 à 3) ; les autres restent blanches.
fn cgbPpu(lcdc: u8) Ppu {
    var ppu: Ppu = .{ .cgb = true };
    ppu.lcdc = lcdc;
    for ([_]Rgb555{ black, red, green, blue }, 0..) |c, n| {
        std.mem.writeInt(u16, ppu.bg_palettes.data[24 + n * 2 ..][0..2], c, .little);
    }
    return ppu;
}

test "fond GBC : palette donnée par l'attribut de la case" {
    var ppu = cgbPpu(0x91);
    writeTestTile(&ppu, 0x0010);
    ppu.vram[0x1800] = 1; // case (0, 0) : tuile 1...
    ppu.vram[vram_size + 0x1800] = 3; // ... palette 3
    ppu.renderLine();
    try expectEqualSlices(Rgb555, &.{ black, red, green, blue, black, red, green, blue }, ppu.color_framebuffer[0][0..8]);
    // Case (1, 0) : tuile 0, vide, palette 0 blanche.
    try expectEqual(white, ppu.color_framebuffer[0][8]);
    // Le framebuffer DMG n'est pas touché.
    try expectEqual(@as(u2, 0), ppu.framebuffer[0][1]);
}

test "fond GBC : bit 3 de l'attribut, tuile lue dans la banque 1" {
    var ppu = cgbPpu(0x91);
    writeTestTile(&ppu, vram_size + 0x0010); // tuile 1 de la banque 1
    ppu.vram[0x1800] = 1;
    ppu.vram[vram_size + 0x1800] = 0x08 | 3;
    ppu.renderLine();
    try expectEqualSlices(Rgb555, &.{ black, red, green, blue }, ppu.color_framebuffer[0][0..4]);

    // Sans le bit 3, c'est la tuile 1 de la banque 0, vide.
    ppu.vram[vram_size + 0x1800] = 3;
    ppu.renderLine();
    try expectEqualSlices(Rgb555, &.{ black, black, black, black }, ppu.color_framebuffer[0][0..4]);
}

test "fond GBC : retournements horizontal et vertical" {
    var ppu = cgbPpu(0x91);
    writeTestTile(&ppu, 0x0010);
    writeRowsTile(&ppu, 0x0020); // lignes 0, 1, 2 : couleurs 3, 2, 1
    ppu.vram[0x1800] = 1;
    ppu.vram[0x1801] = 2;
    ppu.vram[vram_size + 0x1800] = 0x20 | 3; // tuile 1 retournée en X
    ppu.vram[vram_size + 0x1801] = 0x40 | 3; // tuile 2 retournée en Y
    ppu.renderLine();
    try expectEqualSlices(Rgb555, &.{ blue, green, red, black }, ppu.color_framebuffer[0][0..4]);
    // Ligne 0 de la tuile 2 retournée = sa ligne 7, couleur 0.
    try expectEqual(black, ppu.color_framebuffer[0][8]);
    ppu.ly = 7; // sa ligne 0, couleur 3
    ppu.renderLine();
    try expectEqual(blue, ppu.color_framebuffer[7][8]);
}

test "fond GBC : LCDC bit 0 à 0 ne masque pas le fond" {
    var ppu = cgbPpu(0x90);
    writeTestTile(&ppu, 0x0010);
    ppu.vram[0x1800] = 1;
    ppu.vram[vram_size + 0x1800] = 3;
    ppu.renderLine();
    try expectEqualSlices(Rgb555, &.{ black, red, green, blue }, ppu.color_framebuffer[0][0..4]);
}

test "fenêtre GBC : attributs lus dans sa propre tilemap" {
    // Fond : carte 0x9800, tuile 0 palette 0 (blanc). Fenêtre : carte
    // 0x9C00, tuile 1 palette 3, à partir de x = 8.
    var ppu = cgbPpu(0xF1);
    writeTestTile(&ppu, 0x0010);
    ppu.vram[0x1C00] = 1;
    ppu.vram[vram_size + 0x1C00] = 3;
    ppu.wx = 15;
    ppu.renderLine();
    try expectEqual(white, ppu.color_framebuffer[0][7]);
    try expectEqualSlices(Rgb555, &.{ black, red, green, blue }, ppu.color_framebuffer[0][8..12]);
}

test "mode DMG : les attributs de la banque 1 et color_framebuffer ignorés" {
    var ppu = testPpu(0x91);
    writeTestTile(&ppu, 0x0010);
    ppu.vram[0x1800] = 1;
    ppu.vram[vram_size + 0x1800] = 0x20 | 3; // retournement ignoré
    ppu.renderLine();
    try expectEqualSlices(u2, &.{ 0, 1, 2, 3 }, ppu.framebuffer[0][0..4]);
    try expectEqual(white, ppu.color_framebuffer[0][1]);
}

// --- Sprites en couleur (GBC) -------------------------------------------------

/// PPU en mode GBC, fond et sprites 8 × 8 affichés. La palette 5 des
/// sprites vaut rouge, vert, bleu (couleurs 1 à 3, la 0 est transparente).
fn cgbSpritePpu() Ppu {
    var ppu = cgbPpu(0x93);
    for ([_]Rgb555{ red, green, blue }, 1..) |c, n| {
        std.mem.writeInt(u16, ppu.obj_palettes.data[40 + n * 2 ..][0..2], c, .little);
    }
    return ppu;
}

test "sprites GBC : palette des bits 0-2, tuile de la banque 1 avec le bit 3" {
    var ppu = cgbSpritePpu();
    writeSolidTile(&ppu, 0x0010, 2); // tuile 1, banque 0
    writeSolidTile(&ppu, vram_size + 0x0010, 3); // tuile 1, banque 1
    setSprite(&ppu, 0, 16, 8, 1, 5);
    setSprite(&ppu, 1, 16, 16, 1, attr_bank | 5);
    ppu.renderLine();
    try expectEqual(green, ppu.color_framebuffer[0][0]);
    try expectEqual(blue, ppu.color_framebuffer[0][8]);
    // Palette 0 des sprites : noire au démarrage.
    setSprite(&ppu, 0, 16, 8, 1, 0);
    ppu.renderLine();
    try expectEqual(black, ppu.color_framebuffer[0][0]);
    // Le framebuffer DMG n'est pas touché.
    try expectEqual(@as(u2, 0), ppu.framebuffer[0][0]);
}

test "sprites GBC : l'ordre de l'OAM décide, X d'abord si OPRI = 1" {
    var ppu = cgbSpritePpu();
    writeSolidTile(&ppu, 0x0010, 1);
    writeSolidTile(&ppu, 0x0020, 2);
    // Index 0 en X = 12, index 1 en X = 10 : ils se chevauchent en 4..9.
    setSprite(&ppu, 0, 16, 12, 1, 5);
    setSprite(&ppu, 1, 16, 10, 2, 5);
    ppu.renderLine();
    try expectEqualSlices(Rgb555, &.{ green, green, red, red }, ppu.color_framebuffer[0][2..6]);

    ppu.writeOpri(0xFF);
    try expectEqual(@as(u8, 0xFF), ppu.readOpri());
    ppu.renderLine();
    try expectEqualSlices(Rgb555, &.{ green, green, green, green }, ppu.color_framebuffer[0][2..6]);
    try expectEqual(red, ppu.color_framebuffer[0][10]);
}

test "sprites GBC : priorité du fond, de la case ou du sprite, sauf couleur 0" {
    var ppu = cgbSpritePpu();
    writeTestTile(&ppu, 0x0010); // fond : 0, 1, 2, 3, ...
    writeSolidTile(&ppu, 0x0020, 1); // sprite : rouge partout
    ppu.vram[0x1800] = 1;
    ppu.vram[vram_size + 0x1800] = 3; // palette 3 : noir, rouge, vert, bleu
    setSprite(&ppu, 0, 16, 8, 2, 5);

    // Aucun bit : le sprite devant.
    ppu.renderLine();
    for (ppu.color_framebuffer[0][0..8]) |pixel| try expectEqual(red, pixel);

    // Bit 7 du sprite : derrière les couleurs 1 à 3.
    setSprite(&ppu, 0, 16, 8, 2, attr_bg_priority | 5);
    ppu.renderLine();
    try expectEqualSlices(Rgb555, &.{ red, red, green, blue }, ppu.color_framebuffer[0][0..4]);

    // Bit 7 de la case : pareil, même si le sprite ne le demande pas.
    setSprite(&ppu, 0, 16, 8, 2, 5);
    writeSolidTile(&ppu, 0x0020, 3); // sprite bleu, pour le distinguer
    ppu.vram[vram_size + 0x1800] = 0x80 | 3;
    ppu.renderLine();
    try expectEqualSlices(Rgb555, &.{ blue, red, green, blue }, ppu.color_framebuffer[0][0..4]);
}

test "sprites GBC : LCDC bit 0 = 0, sprites devant malgré les priorités" {
    var ppu = cgbSpritePpu();
    ppu.lcdc = 0x92;
    writeSolidTile(&ppu, 0x0010, 3);
    writeSolidTile(&ppu, 0x0020, 1);
    ppu.vram[0x1800] = 1;
    ppu.vram[0x1801] = 1;
    ppu.vram[vram_size + 0x1800] = 0x80 | 3;
    ppu.vram[vram_size + 0x1801] = 0x80 | 3;
    setSprite(&ppu, 0, 16, 8, 2, attr_bg_priority | 5);
    ppu.renderLine();
    try expectEqual(red, ppu.color_framebuffer[0][0]);
    // Le fond, lui, reste affiché.
    try expectEqual(blue, ppu.color_framebuffer[0][8]);
}

test "sprites GBC : LCDC bit 1 = 0, pas de sprites" {
    var ppu = cgbSpritePpu();
    ppu.lcdc = 0x91;
    writeSolidTile(&ppu, 0x0010, 3);
    setSprite(&ppu, 0, 16, 8, 1, 5);
    ppu.renderLine();
    try expectEqual(white, ppu.color_framebuffer[0][0]);
}

test "sprites DMG : bits 0-3 des attributs ignorés" {
    var ppu = spritePpu();
    writeSolidTile(&ppu, 0x0010, 1);
    writeSolidTile(&ppu, vram_size + 0x0010, 3);
    setSprite(&ppu, 0, 16, 8, 1, attr_bank | 7);
    ppu.renderLine();
    try expectEqual(@as(u2, 1), ppu.framebuffer[0][0]);
}

test "OPRI : 0 par défaut, lu 0xFE | bit 0, pas dans les sauvegardes d'état" {
    var ppu: Ppu = .{};
    try expectEqual(@as(u8, 0xFE), ppu.readOpri());
    ppu.writeOpri(0x03);
    try expectEqual(@as(u8, 0xFF), ppu.readOpri());

    var w: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer w.deinit();
    try ppu.serialize(&w.writer);
    var copy: Ppu = .{};
    var r: std.Io.Reader = .fixed(w.written());
    try copy.deserialize(&r);
    try expectEqual(@as(u1, 0), copy.opri);
}
