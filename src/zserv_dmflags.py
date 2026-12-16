"""ZDaemon mask bits and web-slot presets."""

MASK_NAMES = ("dmflags", "dmflags2", "dmflags3")
MAX_MASK = (1 << 32) - 1

# Bit positions follow the ZDaemon DMFLAGS calculator. Labels describe the
# actual set bit, including negative engine options such as sv_nojump.
OPTIONS = (
    (
        (0, "sv_nohealth", "Disable health pickups"),
        (1, "sv_noitems", "Disable powerups"),
        (2, "sv_weaponstay", "Weapons stay after pickup"),
        (3, "sv_oldfalldamage", "Old-style falling damage"),
        (4, "sv_falldamage", "Hexen-style falling damage"),
        (5, "sv_noexitkill", "Ignore forbidden exits without killing the player"),
        (6, "sv_samelevel", "Repeat the same map on exit"),
        (7, "sv_spawnfarthest", "Spawn far from opponents"),
        (8, "sv_forcerespawn", "Force respawn"),
        (9, "sv_noarmor", "Disable armor pickups"),
        (10, "sv_noexit", "Disable level exits"),
        (11, "sv_infiniteammo", "Infinite ammo"),
        (12, "sv_nomonsters", "Disable monsters"),
        (13, "sv_monsterrespawn", "Respawn monsters"),
        (14, "sv_itemrespawn", "Respawn items"),
        (15, "sv_fastmonsters", "Fast monsters"),
        (16, "sv_nojump", "Disable jumping"),
        (17, "sv_nofreelook", "Disable freelook"),
        (18, "sv_respawnsuper", "Respawn artifacts"),
        (19, "sv_nopassover", "Infinitely tall actors"),
        (20, "sv_resetinventory", "Reset inventory on map exit"),
        (21, "sv_nosuper", "Disable mega items"),
        (22, "sv_nocrosshair", "Disable crosshair"),
        (23, "sv_specteamblock", "Restrict spectator team viewing"),
        (24, "sv_allowzoom", "Allow zooming"),
        (25, "sv_newthrust", "ZDoom 2.x thrust"),
        (26, "sv_trace", "Allow shots through self-referencing sectors"),
        (27, "sv_olddeath", "Classic death camera"),
        (28, "sv_instagib", "Instagib"),
        (29, "sv_dbljump", "Allow double jumping"),
        (30, "sv_multikeybinds", "Allow multi-key bindings and aliases"),
    ),
    (
        (0, "sv_telemissiles", "Teleport missiles"),
        (1, "sv_weapondrop", "Drop weapon on death"),
        (2, "sv_samespawnspot", "Respawn where you died"),
        (3, "sv_barrelrespawn", "Respawn barrels"),
        (4, "sv_respawnprotect", "Spawn protection"),
        (5, "sv_niceweapons", "Start with a shotgun and extra ammo"),
        (6, "sv_keepkeys", "Keep keys on death"),
        (7, "sv_strong_monsters", "Double monster health"),
        (8, "sv_powerful_monsters", "Double monster damage"),
        (9, "sv_oldwepsound", "Classic pickup sounds"),
        (10, "sv_silentbfg", "Classic silent BFG"),
        (11, "sv_oldwallrun", "Classic wallrunning"),
        (12, "sv_oldsoundcut", "Classic sound range"),
        (13, "sv_olddropoff", "Classic drop-off behavior"),
        (14, "sv_berserkspawn", "Spawn with berserk"),
        (15, "sv_hide_countries", "Hide player countries"),
        (16, "sv_oldweaponswitch", "Classic weapon switching"),
        (17, "sv_allow_target_names", "Allow target names"),
        (18, "sv_fullscreen", "Use fullscreen aspect-ratio mode"),
        (19, "sv_ctf_old_convention", "Use the old CTF map convention"),
        (20, "sv_no_team_starts", "Disable team starts"),
        (21, "sv_keys_inteammodes", "Spawn keys in team modes"),
        (22, "sv_keys_teamkeys", "Assign team keys"),
        (23, "sv_keys_stay", "Leave keys after pickup"),
        (24, "sv_useblocking", "Classic use-line blocking"),
        (25, "sv_voodoo_spawns", "Spawn players at voodoo doll starts"),
        (26, "sv_vampire", "Vampire mode"),
        (27, "sv_insta_switch", "Instant weapon switching"),
        (28, "sv_oldblast", "Classic blast physics"),
        (29, "sv_oldmissileclip", "Classic missile clipping"),
        (30, "sv_brightskins", "Bright player skins"),
    ),
    (
        (0, "sv_instatele", "Instant teleports"),
        (1, "sv_nochasemode", "Disable chase mode"),
        (2, "sv_infiniteitems", "Infinite inventory items"),
        (3, "sv_noepisodereset", "Keep inventory across episode starts"),
        (4, "sv_nospy", "Disable spy mode"),
        (5, "sv_unusualgettable", "Allow unusual DeHackEd pickups"),
        (6, "sv_mismatchgettable", "Correct DeHackEd pickup mismatches"),
        (7, "sv_xwidescreen", "Enable extended widescreen"),
    ),
)

GAME_MODES = {
    0: ("Deathmatch", "PvP"), 9: ("Duel", "PvP"),
    2: ("Coop", "PvE"), 4: ("Survival", "PvE"),
    1: ("Team Deathmatch", "Team"), 3: ("CTF", "Team"),
    5: ("Double Domination", "Team"), 6: ("King of the Hill", "Team"),
}

NO_JUMP = 1 << 16
MULTI_KEY = 1 << 30
OS = (72029252, 823508480, 0)  # Official OS DeathMatch 1.0, used for OS Strict.
NS = (21700, 131072, 0)  # Official NS DeathMatch, used for NS Plus.
COOP = (278564, 1179712, 0)  # Official NS Coop, used for Normal.
PRESETS = {
    "PvP": {
        "OS": (OS[0] | MULTI_KEY, *OS[1:]),
        "OS Strict": OS,
        "NS": (NS[0] | NO_JUMP, *NS[1:]),
        "NS Plus": NS,
    },
    "PvE": {
        "Easy": (COOP[0], COOP[1] | (1 << 4) | (1 << 5), COOP[2]),
        "Normal": COOP,
        "Pain": (COOP[0] | (1 << 15), COOP[1] | (1 << 7) | (1 << 8), COOP[2]),
    },
    "Team": {},
}