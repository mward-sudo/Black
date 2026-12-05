# Release validation and current limits

Release: **BLACK 0.10.2**, Apple Silicon. Test machine: Apple M1 Pro,
macOS 27.0.1. This is an experimental release, not a complete-game qualification.

## Frame pacing (unreleased)

The presenter used to repaint the newest guest frame every 16.7 ms on its own
timer, so a 30 fps guest's flips drifted across its samples and each frame
stayed on screen for one, two or three refreshes. `display_pacing.h` holds the
pacing math, `macos_display_pacing` checks it:

- **Fixed refresh:** the presenter waits on a `CAMetalDisplayLink` at 30 Hz
  while the guest flips about 30 times a second (60 Hz otherwise, with
  hysteresis), or at the slowest whole divisor of the panel's rate above that
  (33 Hz on a fixed 165 Hz panel). The world timer (`game_timing.c`) moves its
  next deadline by at most 0.3 ms a frame towards the midpoint between two
  link samples, only when the step is a whole number of link periods within
  0.5% (the correction can hold about 0.9%), and never with a stale sample or
  flip. The filter averages the offsets around the circle, so flips straddling
  a sample are not taken for flips at the midpoint. In the test's model (a guest with 14-22 ms of work a frame,
  sampled every other refresh of a 59.94 Hz panel) the free-running guest held
  or skipped up to 168 frames a minute, depending on the starting phase; with
  the lock it held or skipped none at any phase.
- **Adaptive sync** (`NSScreen` minimum and maximum refresh intervals differ):
  no display link, if the range includes 60 Hz. The presenter waits for each
  finished guest frame (signalled once its snapshot is ready) and presents it on
  a grid of the guest step that sits just after the latest recent finish (a late
  frame moves it later at once; it creeps back 0.02 ms a frame, or half a step
  when a frame is ready before its repeat). A 30 fps frame is presented again
  half a step later. In the test's model, frames presented as soon as they
  were ready gave 1313 intervals more than 1 ms off the step in a minute; the
  grid gave 4.

Measured on an LG ULTRAGEAR+ (165 Hz, adaptive sync 48-165 Hz), fullscreen,
launched as the app bundle (`run --game-mode`), over 15-20 s of the first
mission with `--profile-frames` (`display.csv`, the time each guest frame was
first on screen to the next; each present is labelled with the snapshot it
showed):

| Presenter | Within 1 ms of 33.3 ms | Within 2 ms | 5th-95th percentile |
| --- | --- | --- | --- |
| steady 60 Hz timer (before) | 27% | 35% | 22.9-43.5 ms |
| adaptive-sync grid, two runs | 82-84% | 94-95% | 31.9-34.4 ms |

Without the first 3 s of the mission, the grid kept 98-99% of frames within
2 ms. Runs vary: two earlier runs of the same code gave 88-89%, with more
frames shown about 3 ms late and the next one early. An A/B of the presenter's
wait (polling against the frame signal) in one build gave 95-98% and 99%
respectively, so the difference was the machine, not the wait. Two of eight
runs left the panel at a fixed 165 Hz (frames of 30.3 and 36.4 ms) although
the screen reported adaptive sync. The panel or macOS decides whether to
engage it, and the presenter cannot see the outcome.

With `--presenter-pacing link` the display link on the same panel ran at
33 Hz and showed 29.9 guest frames a second, each for 30.3 ms or, about three
times a second, 60.6 ms. Asked for exactly 30 Hz, it ran at 27.5 Hz and
showed 27.3 frames a second, dropping the rest.

Why this design for adaptive sync was chosen:

- On this panel a display link is offered only divisors of 165 Hz. Asked for
  30 Hz it ran at about 27.5 Hz (intervals of 36.4, 30.3 and 42.4 ms), even
  with 30 Hz as the range's minimum. Asked for 60 Hz it ran at 55 Hz
  (18.2 ms).
- `presentDrawable:atTime:` and `presentDrawable:afterMinimumDuration:` were
  also held to the 165 Hz grid.
- Presents 33.3 ms apart are longer than the panel's longest interval
  (20.8 ms), so they fell back to fixed refresh too.
- Only immediate presents at 48 Hz or more were followed by the panel, so the
  presenter sleeps to each grid time and presents at once.
- Launched as the bare binary, without the bundle's Game Mode, the panel
  stayed at a fixed 165 Hz with every presenter.

On the MacBook Air's built-in 60 Hz screen (2560x1664 panel, shown scaled
at 1470x956 points, fullscreen), the display link lost one frame in three or
four: 12-24% of its drawables were never shown (`presentedTime` 0), in a
steady beat, although each frame's GPU work ended about 12 ms before the
refresh it targeted. A frame latency of 2 still lost 14%. The link appeared to
run at 15 Hz, or alternated 16.7 and 50 ms frames. The steady timer lost none
(99% of frames within 1 ms of 33.3 ms after 3 s). On the LG the link lost none.
Display pacing therefore counts the link's unshown drawables and, if more
than 5% of at least 60 presents in 2 s go unshown, switches to the steady
timer for that screen. On the built-in screen it switched after its first 2 s window,
then 99% within 1 ms and no unshown drawables.

Not yet checked on hardware: ProMotion, and windowed mode on an adaptive-sync
screen. **129 CTest checks** and **49 Python tests** passed.

## Reticle Shape (0.10.0; the cross redrawn in 0.10.2)

Off by default (`mod_reticle_shape=0`, the game's dot). The values are
0.10.0's again: dot, ring, ring with ticks, cross, chevrons, Auto (5). 0.10.1
saved `mod_reticle` with a thin cross at 3, an upward chevron at 5, an open
crosshair at 6 and Auto at 7; that key is still read until today's is saved:
the chevron becomes the dot, the crosshair the cross, Auto stays Auto
(`macos_port_settings` checks the mapping and that today's key wins).

With every weapon checked the game aims through two 32x32 cells of its 512x256
HUD atlas drawn at the HUD's centre: the dot (128..160 x 160..192) and a dim
glow (160..192 x 160..192). The same atlas holds a ring (0..64 x 0..64), a ring
with ticks (0..64 x 64..128) and four chevrons (192..256 x 0..64). The cross is
not in it: it is painted into an empty 64x64 block (320..384 x 0..64) when the
atlas texture is built (`hud_reticle.c`), at 4x with HD Reticle (2048x1024)
and at 2x without it (1024x512). The rebuild refuses if the block is not
empty, so no other sprite is overwritten.

Why one cross and no chevron or large crosshair: the reticle trace
(`BLACK_RETICLE_TRACE`) over every logged run, a manual session included,
saw the dot's quad only at the HUD's centre and only at 8x10.7 (8x8 in 4:3):
the game never moves or grows its mark, so it shows no spread. A dump of the
player's weapon and actor each frame on 12 November (stand, fire, walk,
burst) found the trigger-held time (`weapon+0xE0`) and the shot wait
(`+0xDC`), but no value that grows with firing and decays like a bloom. Ten
single pistol shots standing at a wall landed within about 0.5% of the height
of the dot sideways; their offset downward was the view kick, which the mark
follows anyway. A crosshair whose open centre is the size of Call of Duty's
(about 1.7% of the height) would show a cone two to three times the game's,
and an upward chevron drawn 13 pixels wide reads its aim point below its
blunted tip. Both were removed. The cross is drawn in the dot's own quad
(about 2.2% of the height): four white bars from 8.5 to 24.5 of 32 texels out
(an open centre about 0.6% of the height across, so the target under it stays
visible; 1.7% across in all, about Valorant's default crosshair at 1080p),
5.5 texels (about 0.19%, two pixels at 1080p) thick, in a black rim of 2.5
texels at 60% that the game's tint leaves black.

In the quad batcher (`sub_000D6C00`) a quad with the dot's uv within 48 HUD
pixels of the centre takes the chosen cell, grown 2x (ring, chevrons), 2.5x
(ring with ticks) or 1x (cross) around the same centre; the glow quad
collapses to a point. One quad, one guest draw call. The guest's tables are
put back after the call; the atlas's own cells keep their other uses, so the
medkit cross and the damage marks stay. The colour is still the game's vertex
colour. Auto reads the weapon in the player's hands (world player
`0x2D45D4`, actor `+0x30`, weapon `+0x29C`, its type in the weapon manager's
table at `0x2D12D0`) and decodes its name: SHG, RM*, GRL and RPG get the ring,
SN* keeps the game's dot, anything else the cross; a weapon it cannot read
keeps the dot.

Checked: `macos_reticle_shape` (cells, growth around the centre, corner order,
the glow, sprites away from the centre or with other uv untouched, Auto by
name) and `macos_hud_reticle` (the painted cross, its open centre and dark
rim, at 4x and 2x, the
empty-block and scale refusals, the redrawn dot, mips); `black-menu-preview`
passes; 128 CTest checks passed. Bounded first-mission runs with each shape (HD
and Original atlas) showed the ring, the ring with ticks and the chevrons at
the centre in the game's neutral tint; with Auto the pistol showed the cross
and the sniper rifle the game's own mark, and from the mission-2 checkpoint the
RPG showed the ring, the AK the cross and the RPG the ring again after
switching back. On 11 November, bounded scripted runs confirmed the weapon-bank
names in play: `BG1_SHG` (shotgun) and `BG1_GRL` (grenade launcher, mission 4)
each logged `Auto: ... -> ring`. In a first-mission run, changing Reticle Shape
from DOT to RING in the settings panel during play put the ring on screen in
the same scene without a restart; the INI was saved. A manual session on 11
November (`run-g0vm89ef`) confirmed all four colours of the mark — white, green
on an ally, red on an enemy, black on a destructible object — switched live
through RING, RING AND TICKS, CROSS, CHEVRONS and AUTO.

On 12 November the painted thin cross and chevron up were checked live in four
bounded runs, all exit 0: `run-0_ng_qto` (cross, HD), `run-ddt46jxb` (chevron,
HD), `run-mriezw0t` (cross, Original), `run-3nol839s` (chevron, Original). Each
logged `atlas 512x256 -> 2048x1024` (HD) or `-> 1024x512` (Original) with
"painted cross and chevron", and window captures showed the small thin cross /
upward tick at the HUD centre with the rest of the HUD unchanged. The cross was
reduced in size after a first capture read as too large. One earlier cross run
(`run-9z0eed3d`) stalled on the title screen at frame 273 (a PGRAPH
"not acknowledged" GPU stall); it did not reproduce on rerun and is not
attributed to the reticle change. Those runs used a larger cross and chevron
(grow 2.5x); they were then reduced to the dot's quad and the crosshair was
added. Two more bounded first-mission runs on 12 November, both exit 0, at
3840x2160 with render scale 2: `run-dwy3wf_z` (HD, logged `-> 2048x1024 ...
painted cross, chevron and crosshair`) and `run-csf_8lr9` (Original, `->
1024x512`). In both the shape was switched live in the settings panel, so one
run covered several shapes. Measured on the presented frames (pixels above
170 of 255, so the anti-aliased rim is left out): the cross 1.3% of the height
across, the upward chevron 1.0% wide, the crosshair's bars 2.7% across; red
on an enemy with the dark rim kept, white on bright and dark walls. Auto in
the Original run logged `BG1_AK1 -> cross` and `BG1_SHG -> ring`. At render
scale 2 the HUD has fewer pixels across than down on a 16:9 window, so the
crosshair's vertical bars read slightly softer than its horizontal ones.

The redrawn cross, on 12 November, in two bounded first-mission runs at
3840x2160, render scale 2, both exit 0: `run-fsmadmre` (HD, from a 0.10.1
setting `mod_reticle=6`, the old crosshair, which drew the new cross) and
`run-iig9p7c_` (Original, `mod_reticle_shape=3`). Both logged `... painted
cross`. On the presented frames the open centre measured about 0.65% of the
height and the white bars about 1.4% across (pixels above 170 of 255); the
mark read on a dark wall, bright smoke and over a soldier, whose outline
stayed visible in the centre. With the Original atlas the vertical bars are a
little dimmer than the horizontal ones (peak 151 against 200 of 255), as the
HUD has fewer pixels across than down. Not checked: Steam Deck.

**Release 0.10.2.** Built with the real DSP; 128 CTest checks (with the GPU
context) and 49 Python tests passed on the release build. The final DMG was
checked read-only in English and Russian with isolated data and system-only
PATH: both opened the settings and quit normally (exit 0, version 0.10.2 seen,
private font view made and removed), and source game files and user
preferences kept their hashes. The source archive matched the local sources
and pinned upstreams, without game or private files.

**Release 0.10.1.** Built with the real DSP; 128 CTest checks (with the GPU
context) and 49 Python tests passed on the release build. The final DMG was
checked read-only in English and Russian with isolated data and system-only
PATH: both opened the settings and quit normally (exit 0, version 0.10.1 seen,
private font view made and removed), and source game files and user
preferences kept their hashes. The source archive matched the local sources
and pinned upstreams, without game or private files.

**Release 0.10.0.** Built with the real DSP; 128 CTest checks (with the GPU
context) and 49 Python tests passed on the release build. The final DMG was
checked read-only in English and Russian with isolated data and system-only
PATH: both opened the settings and quit normally (exit 0, version 0.10.0 seen,
private font view made and removed), and source game files and user
preferences kept their hashes. The source archive matched the local sources
and pinned upstreams, without game or private files.

## HD Reticle, Performance Overlay, Black Box and the sniper in 0.9.0

**Performance Overlay.** Off, FPS or Frame Times, live; the INI key stays
`fps_counter` (0-2). Game intervals come from the guest world timer
(`sub_000BE3F0`), presentation intervals from the presenter, over a window of
240; intervals above 1 s count as a break, and the window restarts when the
settings panel opens or closes. Checked: `macos_frame_stats` (mean,
percentiles, repeated frames, breaks), `macos_port_settings`,
`black-menu-preview`. On the title screen the overlay read 60 fps; that is the
menu, not a 60 fps claim for missions.

**Black Box.** A ring of 8192 polls (about a minute at the guest's 30 Hz) of
the pad state the guest saw, after owner, keyboard and window logic; columns in
the guest's order (A, B, X, Y, Black, White, LT, RT), an unchanged hold
rewritten every 250 ms. Save Black Box writes the CSV beside the settings with
a copy of the INI and the launch options; `--black-box` streams a whole run,
`--replay-input` feeds a CSV back through `xbox_InputGetState`. Checked:
`macos_black_box`; a bounded mission-2 run from the checkpoint recorded the
scripted START, Up and A presses, and replaying that CSV with no script reached
the same restored checkpoint (exit 0). It is an input tape, not a save state.

**NV2A acknowledgement thread.** The runtime's ack thread ended each poll with
`Sleep(0)`, on macOS `sched_yield`; a 5 s sample put 586 of 918 samples there.
`cmake/BlackNv2aInterrupt.cmake` now replaces that one anchor (configure fails
unless it matches exactly once) with a 200 µs `nanosleep`; the busy-bit
thread keeps its 20 µs cadence. Same mission-2 run: CPU 115.8-117.8 % before,
30.1-55.8 % after, the game at 30.0 fps with a slowest frame of 35-39 ms in
both.

**HD Reticle.** Off by default (`hd_reticle`). The guest HUD atlas, 512x256 8-bit
paletted (key `ad6f441d17b7de95`), is rebuilt at 2048x1024 with 12 alpha-aware
mip levels: alpha-weighted upscale, hard edges (an opaque core next to a
transparent texel) pulled to about one output pixel by a weight interpolated
like the alpha, so glows and soft ramps keep their falloff without a step, and
the aiming dot,
measured on the decoded atlas (centre 143.99,176.04, radius 7.13), drawn anew.
The replacement is checked before the HD pack, so the pack's copy of this atlas
is not loaded. It is built and uploaded once and shared by every binding the
game makes of the atlas, as a pack file is; an atlas that does not match is
refused once, not on every texture the game makes. The colour stays the game's: `sub_00139BF0` picks a tint from
`0x2ADC20/30/40` or the HUD settings and the batcher packs it into the vertex
diffuse over the white atlas. A UV trace in mission 2 found the same two cells
(the dot and a dim glow) for the MP5, M249, RPG and rifle, aimed or not.
Checked: `macos_hud_reticle`; mission-2 A/B Original against HD at render
scales 2 and 4, and once with the HD pack on: the dot stays the same size and
position, 30.0 fps and a 35 ms slowest frame in every run. After the shared
texture, bounded mission-2 runs with weapon changes and aiming at scale 2 with
SMAA and the pack, the same with Original, and scale 4 with FXAA: the atlas was
built once, 30.0 fps throughout, and the slower 40-48 ms frames came at the
weapon changes with Original as with HD. The damage marks at the frame's edges
were drawn from the HD atlas as well. The developer saw
the white, green, red and black states on the HD dot and switched Original/HD
live. Not checked in motion: the rings, cross and spread scales that share the
atlas (checked offline and in the unit test); Steam Deck.

**Sniper in the First Mission.** Off by default (`mod_sniper`). A hook at
`0x1DECF9` (state 2 of `sub_001DEC70`, exactly one match) writes `BG1_SNR`,
its clip and five magazines into the second slot of the start-loadout record
that `sub_001B7800` has just filled; the game streams, creates and equips the
weapon. It writes nothing while a checkpoint is live (`0x2F3BF8`), when the
game keeps the checkpoint's loadout, or before the Mods page confirms the
revision. Checked: `macos_game_weapons`; a fresh mission-1 start logged the
grant and opened `bg1_snr.db`; a mission-2 Continue Mission with the developer
weapon variable logged "a live checkpoint keeps its loadout" and opened only
the checkpoint's weapon banks. Not checked: the pause menu's Restart, F9 /
Back + Y, and the M16A2 and M249 mods together with it.

**Tests.** Each test's directory under `/tmp` is removed at exit
(`tools/macos/test_temp.h`), also after a failing return; a full CTest run
leaves none. 127 CTest checks and 49 Python tests passed on the release build
(real DSP). The final DMG was checked read-only in English and Russian with
isolated data and system-only PATH: both opened the settings and quit normally
(exit 0, version 0.9.0 seen, private font view made and removed), and source
game files and user preferences kept their hashes. The source archive matched
the local sources and pinned upstreams, without game or private files.

## Slot records and mission statistics in 0.8.0

**Slot records.** Every successful profile save (`0x1FE713`, the hook the
checkpoints already used, now run with checkpoints off too) writes
`Data/xboxrecomp/SlotInfo/slot-N.json` and `slot-N.png` on a queue of its own,
atomically. The JSON names the slot's 0x770 payload bytes by SHA-256 and the PNG
by size and SHA-256; the Saves page shows a record only while they match. The
profile file, its format and its signature are not changed. Time in missions is
counted while a mission is played, not paused and without the panel; the
picture is the frame before SMAA and MetalFX, copied in the presenter's own
command buffer every 8 s of play and reduced once the GPU is done, through the
game's gamma ramp, 480 pixels wide at the display aspect; nearly black frames
are skipped. The boot's stage-0 mission state without a profile is not a
mission.

**Mission statistics.** A run lasts from entering a mission until a profile
save records it with a result (0-2) in the saved slot, during the run or within
60 s of leaving it; leaving from the pause menu gives it up. Deaths are Mission
Failed's Continue (`0x1240D0`, now wrapped) and Restart (`0x124190`): the
player's dying flag is also set at a mission's end. Shots are the player's
weapon updates (`0x1EEFD0`) that lengthen its wait; hit shots are the player's
bullet hits on a standing soldier (`0x1E74B0`), which land inside that update,
pellets once. Checkpoints are the game's captures (`0x1C8D20`).

Checked: `macos_slot_info`, `macos_mission_stats` and `macos_flash_menu`
(also under ASan); 123 CTest checks and 49 Python tests passed. On the
developer's own data a real autosave wrote the record and the slot page showed
it; a played mission 1 on Hard recorded `415 s, 0 deaths, 0 checkpoints,
36/486 shots hit`, shown as 6:55, 0, 7.4 %, one completion. That play first found
two bugs, fixed before release: the dying flag at a mission's end gave the run
up, and hits inside the weapon update were lost. In a sandbox, mission 2 started
at streaming unit 2 captured its checkpoint on entering unit 4 and not on 2→3
or 4→5; mission 1 has a single unit and no checkpoint. In mission, frame
grabs kept 30.0 fps with a slowest frame of 35-41 ms, as before. The title's
stock button reads Start Mission whenever checkpoints are on.

Not checked in play: a death answered with Continue or Restart, a second
completion of a mission, a save in the middle of a mission completed before
(which would count as a completion).

## Settings prompts in 0.7.1

The settings panel's layout changed: the prompts form a column one row step
apart under the description, the page sits nearer the top, and seven rows show
with a row's space before the description. A slot's checkpoint in Saves now
names the mission in campaign order (table `0x288648`) and the checkpoint
(streaming unit − 1); it showed the level number and the stage. Checked in
scripted windowed runs on every settings page shown in the README and on the
slot page; 121 CTest checks and 49 Python tests
passed, and the final DMG was checked read-only in English and Russian with
isolated data and system-only PATH (both opened the settings and quit
normally, source game files and user preferences kept their hashes). The source
archive was verified without game or private data. Everything else is 0.7.0.

## Checkpoints and display brightness in 0.7.0

**Checkpoints.** The game keeps one checkpoint in memory (live flag `0x2F3BF8`)
and loses it on quit. Its capture (`0x1C8D20`) is wrapped and the record is
written atomically to `Data/xboxrecomp/Checkpoints/` per save stamp, player
name, difficulty and mission: the player record, weapons, objective counters and
states, statistics and the streaming unit, no guest pointers (after
portingpete's `black_checkpoint.inc`, MIT). It is restored before the first
streaming unit starts (`0x1EE310`), only for a load that asked for it: the
title's Continue Mission item or F9 / Back + Y. The game's own RestartLevel
(pause, `InGameOn.bin` RestartConfirm) and RestartMission (Mission Failed) clear
the live flag and set the first unit, a restart from the start; they now also
remove the file unless F9 armed the restart. The title stamps a save's date only
into the slot copy it writes (`0x1FB3F0` → `0x1F1A00`), so after a profile save
the running game keeps the old date: the files move to the saved date and this
launch maps one to the other. A changed campaign record on save retires the
slot's checkpoints.

**Autosave.** Checkpoints are written and restored only with the game's Autosave
on (`main+0x20164`, `FE_MemcardAutosaveOn`). Options → Profile gains a
Checkpoints row: copies of the Autosave label and its On / Off values one row
lower, their tokens set again so the fields draw, the label a token of ours
answered by the string lookup in the game's language. It is a focus stop only
while Autosave is on.

**Checked.** On a validation copy of the saves, scripted runs with muted audio
and only scripted input: Continue Mission restored unit 4 of mission 2; Back + Y
in that mission opened the question, Restart from Checkpoint ran RestartLevel and
the reload restored the same checkpoint; the Profile row toggled On / Off, left
the ring with Autosave off (after the game's own confirmation) and returned with
it on, in English and Russian. Unit tests cover capture, the armed restore, both
restarts, a damaged file, F9 without a valid file, a profile save in the same
launch and the Autosave gate. Earlier the user resumed from the title item by
hand.

**Not checked.** A checkpoint reached in normal play on each mission and
difficulty, death and the game's own Continue after a restore, the game's own
Restart removing the file, a profile save in the middle of a session, F9 on the
keyboard and Back + Y on a physical controller.

**Display Brightness and Gamma.** A curve after the game's ramp: brightness
moves the black level, gamma bends the midtones; the presenter composes it into
a 16-bit lookup. At 0 / 1.00 the lookup is the game's table exactly (tested
bitwise). Checked on the main menu frames; not judged in missions.

**Tests.** 121 CTest checks and 49 Python tests passed. The final DMG was
checked read-only in English and Russian with isolated data and system-only
PATH: both opened the settings and quit normally, and source game files and user
preferences kept their hashes. The matching source archive was verified without
game or private data.

## Saves, the settings menu and the Mac window in 0.6.1

**Profile list.** The runtime kept a directory scan by handle value until it
reached the end. The game's profile list stops at the first save folder and the
next open reuses the handle value, so every later list resumed the old scan, read
a file outside the profile folder and marked all three slots damaged. The guest
`NtClose` bridge now ends the scan of the handle it closes, and
`FileAllocationInformation` reserves space as on Windows. On a copy of the
user's saves, repeated Load Profile and Save Profile kept the profile and showed
no damaged slots.

**Saves.** A profile is one signed 0x1800-byte file of three 0x778-byte slots.
An empty slot keeps its marker and sets the empty flag, as console saves from
the user show; zeroing the marker made the game report it as damaged. Edits are
applied on the game thread, only on main-menu pages and only while the game's
in-memory image equals the file, with an atomic write and a backup. The user
deleted test slots and imported a profile, and the game's own Load Profile list
then showed the slots as the page did (empty, not damaged). Export, restoring a
backup and moving backups to the Trash were exercised in development runs only. Unit tests cover
checksums, signing, slot clearing, copying and backup naming.

**Name keyboard and repeat.** On a DualSense the user deleted with Square, typed
a space with Triangle and finished with Start, and checked the d-pad step of
400/150 ms in the game's menus.

**Settings menu.** The nested menu, its resets, greyed rows for the autosave
slot and the composition beside the rail band were reviewed by the user on
screenshots from bounded windowed runs with scripted input.

**Window.** The user resized, moved, entered and left full screen and relaunched;
the window came back as left. Cmd+H, Cmd+M and the Window menu worked. A unit
test covers fitting a saved frame to changed screens. Not checked: a monitor
removed between launches on real hardware, Stage Manager, Spaces assignment.

**Tests.** 119 CTest checks and 49 Python tests passed. The final DMG was checked read-only in
English and Russian with isolated data and system-only PATH: both opened the
settings and quit normally, and source game files and user preferences kept
their hashes. The matching source archive was verified without game or private
data.

## Brightness, Home button and film skipping in 0.6.0

**Gamma ramp.** BLACK builds its ramp at `0x1762B0`:
`255 · 2.2 · (i/255)^1.2 · tint · (1 + brightness) · fade`, clamped to 255, and
queues it for the vertical blank, which loads the DAC only while a flip waits
for it. On this runtime that stops after four flips and the DAC registers are
plain RAM, so neither the curve nor the slider nor the fades reached the screen.
`cmake/BlackGameOverlay.cmake` hands each queued ramp to
`ports/macos/overrides/display_gamma.c`; the presenter applies it last, with
linear interpolation between entries (`run --gamma off` for A/B). Checked: 77
tables in a 60-second run (a fade-in in about 30 steps, then r64=106, r128=245);
frames of the title and logo films with and without the ramp; the slider at
both ends (r64=149, r128=255 at its top); fades on loading and death. Death
turns the screen red in the game's own frame, not in the ramp. The user judged
the picture in missions 1 and 8 as very close to the Xbox.

**Home / Xbox Guide / PS.** A tap toggles the settings, a 1.5-second hold opens
the quit page (`menu_input.h`, tested). In a mission Quit to Main Menu sends
START unless the pause menu is up, then calls that page's own `GoToQuitConfirm`
(`InGameOn.bin`), which opens the game's ConfirmWarning with `QuitLevel` on YES.
A scripted run (`--test-home-quit`) reached PauseMenu and ConfirmWarning, also
in the release configuration with the real DSP. While the window has focus each
controller's Home is set to `GCSystemGestureStateDisabled`; macOS honours that
only for an app declaring `GCSupportsControllerUserInteraction`, now in
`BLACK-Info.plist` (a bare executable started by `black.py run` has no
Info.plist; use `--game-mode`). The user confirmed Game Center no longer opens.

**Dock.** The host pumps events itself and never ran
`-[NSApplication finishLaunching]`, so reopen and quit Apple events went
unanswered. It now runs it and handles both: a quit event closed a test run
with exit code 0, and with the release app the user brought the game back with
a Dock click and closed it from the Dock menu. A minimized window and log out
or restart with the game open were not tried.

**Films.** Skip Films with a Button: a press the game does not answer within
10 polls while the same non-looping film plays requests the game's stop byte
(`player+0x1B9`). Scripted: the logos, the intro and the next film skipped,
the looping menu film kept; with the option off nothing is skipped. The hint
appears after 2.5 seconds (tested). PRESS START keeps the game's text.

**Effect buffers.** At scales above 1× the 64x32, 80x60, 160x120 and 320x240
glow/blur targets read with linear filtering are averaged over one Xbox texel
when copied into a texture (`xemu_effect_filter.inc`; the 160x120 depth-as-colour
target, read with box minification, is untouched; `--effect-filter off` for A/B).
The user no longer saw the grid on reloads against a bright background.

One unexplained frozen picture occurred once on a second mission start with
frame capture on; it did not recur without capture or with the new features
off. **115 CTest checks** and **49 Python tests** passed. The final DMG was
checked read-only in English and Russian with isolated data and system-only
PATH; the source archive matched the local sources and pinned upstreams.

## Frame rate, bloom and sun shafts in 0.5.5

In the first mission the user saw the game fall from 30 to 15-18 fps after the
level streamed in its next part, and stay there. Profiles of the live game
showed the emulated GPU thread busy on `glReadPixels` and `glTexImage2D` while
the game waited for it. BLACK reuses render-target memory under another format:
it reads the 640x480 Z24S8 depth buffer through an A8R8G8B8 texture header, and
it writes downsampled depth as colour into a 160x120 target that its light-cone
passes then bind as their depth buffer. Stock xemu has no GPU path for either
alias ("FIXME: Support zeta to color"), so each one went through guest RAM at
the render scale every frame, and the result of that round trip also lost the
bloom and sun shafts. `ports/macos/overrides/xemu_surface_alias.inc`, applied
to the build-local copy of xemu's `surface.c`, converts both directions with
shaders in the Xbox byte layout (A = Z[23:16], R = Z[15:8], G = Z[7:0]) for
same-sized, unswizzled A8R8G8B8 and fixed-point Z24S8 targets whose GPU copy is
current; everything else keeps the stock path.

The conversion runs from the first seconds of the first mission (the 160x120
target at `0x0365C000` changes format every frame). The bright glare in the
opening gate matches a frame of an Xbox playthrough video. The user then played
the whole first mission with the fix: no slowdown, bloom and sun shafts where
they belong, and no artefacts seen. Of 1190 two-second FPS samples in that run
one was below 25 (3 fps while a part loaded); before the fix the same area ran
at 15-18 fps. **114 CTest checks** and **49 Python tests** passed.

## Title screen text in 0.5.4

Since the first macOS build the title screen showed only the two bracket lines
where the Xbox shows PRESS START; the copyright line and the title logo were
missing too. Those fields draw with a `LEQUAL` depth test inside a depth-only
mask the menu draws first: a black triangle rectangle with colour writes off.
The pinned host's "menu black panel" workaround (`black_panel_filter`) collapsed
every such rectangle to a point before PGRAPH, a fix for an older renderer that
painted the mask black. With xemu's PGRAPH the mask only writes depth, so the
collapse hid the text. `ports/macos/overrides/main_posix.c` now turns that
filter off (`RECOMP_KEEP_BLACK_PANEL=1`) without changing the submodule. Checked
in English and Russian with the HD pack: PRESS START, the copyright and the
logo are back, and the main menu and mission select show no black panel. The
user confirmed the screen live. Later scripted captures of the options
menu, the operator profile and the pause menu in the first mission also show no
black panel.

## HD texture alpha in 0.5.3

The user reported a black grenade crate and a pale rifle in the first mission
with HD textures on. Runtime dumps identified the crate as `bp1_hgr_amo`: the
Xbox alpha shades the whole crate, while the pack file's is a cut-out of the
grenades (0 elsewhere), so scaling left the crate black and the grenades
white. A rifle lying on the ground (`bg1_ak1_lod`) has a reflection mask on
Xbox and alpha flat at 128 in the pack, which scaled to full reflection;
that was the rifle the user reported. The M16 held in the mission keeps its
correct colour. Comparing 25 first-mission pairs whose game alpha varies set the
rule: on an 8x8 grid, a mean difference over 48 with correlation under 0.8
keeps the game's texture. In the user's live session five textures fell back,
including both reported ones; the user confirmed the crate and the rifle on the
ground now look right. The other 108 pack files loaded without errors.

## Controller hotplug, Bluetooth idle and HD pack check in 0.5.2

The user checked these on the development Mac with **DualSense controllers**
(macOS 27.0.1, SDL2-compat 2.32.72, raw HID backend); each session quit
normally before its bound:

- **USB:** six connects and five disconnects in one session; held input went
  neutral, keyboard took over under Auto and the PlayStation prompts returned.
  With R2 held, fire and motors stopped on disconnect and the first shot after
  reconnecting vibrated.
- **Bluetooth:** three deliberate disconnect/reconnect cycles with R2 and a full
  left stick held; capture of a rebind was cancelled with the saved binding
  kept; vibration stopped and returned on the first shot after reconnecting.
  Disconnecting during stick calibration reported the loss and changed nothing.
- USB→Bluetooth and Bluetooth→USB in one session; manual Gamepad and Keyboard
  input choices; aiming is cancelled when the pad disconnects.
- **Two DualSense controllers** (USB and Bluetooth) in both orders: port 0 plays,
  the second does not interfere, and its disconnect/reconnect leaves port 0's
  input and vibration intact. Choosing which pad plays is not implemented.
- **Desktop return, Bluetooth:** windowed, input answered in about a second after
  up to four minutes. Fullscreen after about five minutes the first input came
  **4 s** late, with and without Game Mode, while SDL kept the same device: the
  idle pad's change-only reports let the link sleep. With full reports it came
  after about **2 s** (the user felt the two seconds); report pauses at the
  fullscreen switch remain unexplained. A complete loss of input was reported
  once on 0.5.1 and not reproduced.
- **HD texture pack:** a live Russian run showed the missing-pack dialog,
  rejected a folder without textures and a folder of unrelated pictures, linked
  the real pack into an isolated texture folder and used it without restarting;
  turning it off and on again needed no dialog.

The source passes **114 CTest checks** and GPU probes, including a synthetic
hotplug test of identity reconciliation, retry, three replacement cycles,
rumble stop/rearm, capture/calibration cancel, two pads and full reports, and
texture pack checks (empty, complete, incomplete and unrelated folders, link
replacement). All **49 Python tests** passed. The final 0.5.2 DMG was mounted
read-only and launched in English and Russian with isolated data, system-only
PATH and no DYLD_LIBRARY_PATH; both runs opened settings and quit normally, and
source game files and user preferences kept their hashes. Other controller
models remain open.

## Fixes and physical checks in 0.5.1

The user confirmed these fixes on the development Mac with a **Bluetooth
DualSense and keyboard/mouse**:

- Camera movement and mouse fire after switching from the gamepad.
- One physical Reload-to-Square button rebind, restored after the check.
- Controller vibration and disabling it through the settings menu.
- Speech no longer looping while the recomp menu is open, with normal audio
  after closing it.
- Immediate input after returning from the macOS desktop.

The final physical candidate exited normally with code 0 before its bound.
This qualifies those scenarios on that hardware, not every input effect,
controller or transport. USB and Bluetooth hotplug are covered in 0.5.2 above.

The source passes **113 CTest checks** and GPU readback/colour probes. New
production-source regressions cover the native Xbox feedback layout/completion,
menu audio fade/queue pacing/resume, focus capture and stale menu suppression.
A separate bounded scripted run submitted 724480 silent PCM frames while the
pre-mute game mixer remained nonzero; it quit normally before its limit. Dummy
audio validates the output gate, not sound quality; the user's listening check
is separate. All **43 Python packaging/disc tests** passed.

The final 0.5.1 DMG was mounted read-only. Its bundled app launched in English
and Russian with system-only PATH and no DYLD_LIBRARY_PATH, using isolated data.
Both runs opened settings, prepared the host font atlas and quit normally with
code 0 before their limits; neither required a forced kill. Private font views
were removed, and source XBE/fonts/bank and user preferences retained their
hashes. The arm64 library closure, macOS 27 minimum, app signature and
Applications link were checked. Matching source archives/checksums contain no
game or private data. These packaging checks do not qualify a clean second Mac
or a complete playthrough.

## Input and menu changes in 0.5.0

The input UI now has one **Controls** home with five rows. Device and prompt
selection are visible without scrolling; bindings, mouse response and gamepad
response open separate pages. The native Cocoa preview exercised independent
X/Y values, editor selection without a device change, page-scoped resets,
binding capture/cancel/disconnect, stable focus across input changes, return
navigation and quit. English/Russian views were inspected at 960×600 and
640×480. A bounded muted/script-only app run (`run-1uqe0py6`) verified the
actual menu, produced the updated README captures and exited through Cmd+Q
with code 0 before its limit, leaving no child. Source fonts, bank and XBE
hashes were preserved. This does not qualify physical hardware or gameplay.

Version 0.5.0 adds saved input-device selection, controller button bindings
and Auto/Xbox/PlayStation/Keyboard prompts. The README settings captures come
from the running build.
The 0.5.0 source passed **110 CTest checks**, GPU probes and **43 Python tests**.
The later physical checks and fixes are described above. [Input evidence](INPUT.md).

The intro-skip policy now also excludes menu weapon previews from the transition
that ends startup. A new regression fails on the previous policy and passes on
the fix: Mag/SMG/MP5 cannot disable the later C_/02_ skip; campaign films still
end startup. The current user's running session was retained at their request,
so the exact credits-after-preview sequence still needs a new visual check.

## Evidence

- The user confirmed combat and game menus after the NV2A FIFO handoff fix.
  A 600-second session ended at its time limit without a forced kill or observed
  crash/hang. That timeout is not a new gameplay or quit PASS.
- The user has repeatedly confirmed Cmd+Q. Separate automated local quit checks
  also exited with code 0 before their limits and left no child process.
- The user's profile was saved and the next process read the full 6,144-byte
  Profile successfully. Restoring every checkpoint/completed-mission result has
  not been independently qualified.
- The initial packaging baseline passed **100 CTest checks**, framebuffer/D3DCOLOR GPU probes and **30 Python checks**. These include native-C hook math, register preservation, race negative
  controls, settings persistence and the disc importer. They are not a substitute
  for a playthrough or physical controller testing.
- The Flash cursor opened Main → Options → Sound Setup; the wheel selected
  Music Volume, Escape returned, and profile pages opened. Keyboard entry showed
  `BLACK`; Backspace removed the last character. The test name was cancelled
  without saving a new profile.
- Game Mode was observed on in native fullscreen and off after exit, with the
  system policy unchanged at automatic. No FPS/latency benefit was measured.
- A relocated app ran with only system directories on PATH and without
  DYLD_LIBRARY_PATH. Its loaded non-system libraries came from the app bundle.
  It created a unique session log and exited normally before the external limit.
- First-run game import and a subsequent app session completed in an isolated
  test data root. The original development settings and all UserData hashes
  were preserved. The source game was not modified.
- The DMG's app signature, Applications link, Retina background and saved Finder
  icon/window layout were checked. The installed `/Applications/BLACK.app` also
  exited with code 0 before its limit, using system-only PATH and bundled dylibs.
  GUI screenshot inspection of the final Finder window was unavailable in this
  environment; this is not described as a clean-machine hardware qualification.

## Mods page and FPS counter (0.2.0)

New in 0.2.0. The settings panel gains a fourth **Mods**
page laid out like TGP's menu, and Recomp Settings → Display gains
**FPS Counter**, a small corner label counting the game's finished frames.

| Group | Mods | Takes effect |
| --- | --- | --- |
| Films | Skip Intro Movies, Skip Mission Intros (moved from Recomp Settings) | Immediately |
| Player | God Mode (health refilled every frame), Infinite Medkits (3), Infinite Grenades (9), Always Silenced (experimental) | Immediately |
| Player | Infinite Ammo through the game's own Silver Weapons reward | Next mission start or restart |
| Unlocks | All missions; Black Ops difficulty; BFG code | Saved into the profile; turning a mod off never relocks |
| Unlocks | M16A2 at mission start | Next mission start or restart |

Addresses are kept per XBE revision and chosen by the executable's header
timestamp. The Mac build runs code lifted from the USA executable, and the
supported European disc is normalized to it, so both discs report the USA
revision. An unknown executable shows `MODS OFF` and nothing is written.

- New unit tests cover revisions, both health scales, menus/loading without
  writes, unlocks, campaign-only spawn rewards and the silencer point; the menu
  preview covers all four pages. **101 CTest checks** and **30 Python checks**
  passed.
- First mission on Normal with the player mods on: the log reported the USA
  revision, `silver=1 m16a2=1` at spawn and `health=1200.0 max=1200.0
  medkits=3 grenades=9` every 150 frames. A window capture showed three medkits,
  nine grenades, 999 rounds, the M16A2 and `FPS: 29.9`.
- The packaged 0.2.0 app, run from its mounted DMG with a system-only PATH,
  enabled the DSP56300 JIT, reported the USA revision and quit normally with
  code 0 before its limit.
- Scripted pad only. Damage above the maximum in one frame can still kill.
  Always Silenced and the BFG were not exercised in combat. The trainer's weapon
  swap and faster game speed were not ported.

## Mods from TGP482/BLACK-XBERecomp PR 141 (0.3.0)

PR 141 (ported there from Black-Android) adds cheats as TGP C++ hooks. The same
USA addresses are used here through the native-C overlay: the bullet hit
0x1E74B0 and the weapon update 0x1EEFD0 are renamed and wrapped, and TGP's
RecoilDecay point 0x1E5FB7 is a verified anchor. ESP, the aimbot and the weapon
spawner were not ported (ImGui drawing, other levels' assets).

| Mod | Evidence (first mission, Normal, Metal, `--state-log`; runs under the worktree's `out/macos/user`) |
| --- | --- |
| Infinite Ammo | Fire held: off, the magazine went 15 to 0 and reloaded; on, 90 shots with the magazine at 15 throughout (`run-7czmr2hl`) |
| Rapid Fire 4X | A pistol shot every 10 frames off, every 3 on (one shot a frame is the ceiling at 30 fps, so 3X and 4X match on it; `run-7czmr2hl`) |
| No Recoil | M249 fire held: off, the view kick added up 2.4 to 7.6; on, each step started from 0 (`run-zn2kgcwv`) |
| God Mode | Own grenade at the feet: off, health 1200 to 908.8; on, 1200 throughout with the invulnerability byte set (`run-en78c3gh`) |
| One-Hit Kill | Played by hand: 8 soldiers, each `health 100.0 -> 0.0 dying=1` after one pistol shot (`run-mw8kcox1`) |
| Game Speed | 30 fps held; a shot every 18 / 10 / 5 frames at 50 / 100 / 200%; a 1.2 s walk covered 2.59 / 5.08 units at 50 / 100% (`run-3byu5png`, `run-8o6ovkx8`) |
| M249 in the First Mission | The developers' code (0x2D12AD) gave `BG1_HVY` with 600 rounds in mission 1; the gun has no texture there (`run-jriqm4ya`) |

- The game's scripts set the invulnerability byte (0x8F2 on the actor) during
  the mission intro; God Mode clears only the byte it set itself.
- New unit checks cover God Mode's byte, One-Hit Kill and its refund, ammo,
  Rapid Fire, No Recoil and the value steps; 103 CTest checks passed.
- Not checked: other weapons and missions, Rapid Fire with the under-barrel
  launcher, Game Speed above 100% in heavy scenes.

## First-time setup (0.4.0)

`black-setup-preview` with the extracted European folder, the European ISO and
the USA ISO: each was inspected (Europe 685 files / 2.21 GB with five language
banks; USA 574 files / 1.69 GB, English), stopped at a third of the copy with
the partial files kept and no `Game` folder, then resumed through the setup's own
flow and validated (USA executable hash). Both ISO SHA-256 values were unchanged
afterwards. The keyboard moved the selection; every page was drawn to PNG.

The real binary with an empty data folder and `BLACK_TEST_SETUP_SOURCE` set ran
the setup unattended (check, copy, Play), then started the game, which quit
normally at its test time with exit code 0 and no process left. A person has not
yet used the setup with a mouse or a physical controller, or dropped a file on it.
105 CTest checks passed. The settings panel kept its layout and every preview page;
its colours changed.

Language and graphics pages: the preview changed render scale with the right
arrow (saved as 3), restored the recommended set (2x, SMAA, MetalFX, game
filtering, 70 degrees) and stepped the game text, each written to its own
settings file at once. Unattended with German chosen in the setup, the real
binary installed the European folder and the game opened `MainGe.bin` on its
first start, then quit normally with exit code 0.

## Russian film subtitles (0.4.1)

The real binary with an empty data folder, Russian chosen in setup and films not
skipped: the start turned the subtitles on, the first mission's briefing film
`03_N` loaded its 35 cues and the cues changed with the film (27 selections in the
run). The person watching confirmed they showed correctly. Only that film was
watched; the other eight tracks were checked as SRT (UTF-8, ordered times).

The setup drew Cyrillic it could not take from the game's fonts in narrow DIN
Condensed. Once the disc's fonts are read it now falls back to Arial Black /
Arial Bold, as the settings panel does; `black-setup-preview` on the European ISO
showed РУССКИЙ at the width of the Latin rows.

The packaged 0.4.1 app, run from its mounted DMG with the system PATH and an
empty data folder: setup installed the European ISO with Russian chosen, the
start built the Russian bank and turned the film subtitles on, and the app quit
with exit code 0. Films were not reached in that run.

## Russian game text (0.4.0)

The fonts were found to keep their glyph records sorted by `(code & 127, code)`
with 128 bucket words pointing at each run; records placed outside that order
drew the default box, and appending records without rebuilding the buckets made
every glyph a box. With records sorted in and the buckets rebuilt, a test bank
showing А-Я in every string drew all 33 letters in both fonts next to an
unchanged English string. The full Russian bank then showed the main menu,
difficulty choice, briefing, mission objectives and pause menu in Russian.

Through the real app with an empty data folder: setup installed the European
folder with Russian chosen, the start added Cyrillic to both fonts (retail copies
kept), wrote `MainRu.bin` and made `MainUS.bin` Russian; the game ran in Russian
into the first mission and quit with exit code 0. Switching the setting to
English on the same install restored the English `MainUS.bin` without touching
the fonts again. The USA ISO, whose only bank is `MainUS.bin`, gave the same
result. 106 CTest checks passed, including `macos_translation` on synthetic
fonts and banks. Missions after the first, film subtitles and the long credits
were not checked in Russian.

The packaged 0.4.0 app, run from its mounted DMG with the system PATH: setup
installed the European ISO with English and left both fonts at their retail
hashes; switching the setting to Russian then built the Russian bank and the
Cyrillic letters on the next start, and the first mission's objective showed in
Russian. Both runs quit with exit code 0. Russian is prepared only when chosen.

## Languages (0.3.0)

The USA executable picks its string bank
`Language/Strings/Main%s.bin` from a suffix table indexed by a language word
that its start-up fixes at US. The build overlay replaces that constant (two
verified stores at 0x1F8100) with the saved Game Language, offered only when
the installed game has the bank. The game then loads the bank itself.

- French: the log reported `MainFr.bin (index 4)`, the game opened that file,
  and the difficulty menu showed French text with accents in the game's font.
  Only the front end was checked; other languages and in-mission text were not.
- Menu Language: the menu preview exercised Russian and Spanish pages. Text
  the game's font cannot draw (Cyrillic) uses a system font at the same
  capital height. French, German, Spanish and Italian labels follow TGP's
  translations; their help lines stay English.
- 102 CTest and 30 Python checks passed, including language persistence.
- German, Spanish and Italian (0.4.0):
  `tools/macos/check_languages.py` found the same 1724 string IDs in all five
  European banks and a Big.bin and Small.bin glyph for every character beyond
  English. Three muted, scripted runs with isolated saves went from the menus
  into the first mission and its pause menu; each opened its own bank, loaded
  the level and exited normally before the limit. Menus, briefing, mission
  objectives and the pause menu showed the selected language with readable
  accents and no clipped text on those screens. Other missions and the longest
  strings were not checked. 43 Python checks passed.

## HD texture replacement (0.3.0)

**Recomp Settings → Textures → Texture Replacement**
(off by default, saved as `texture_replacement` in settings.ini, applied live)
replaces game textures with files from your own copy of the PCSX2
"BLACK HD Reimagined" pack. Its files are named by PS2 hashes; portingpete's
map, shipped unchanged under MIT, names the pack file for 1161 Xbox textures.

- The key follows portingpete's renderer exactly: 64-bit FNV-1a with each
  little-endian 64-bit word of the top level, as stored in guest memory, as one
  step (DXT as stored, the I8 palette texture still swizzled, the palette
  itself excluded). Width, height and the NV2A colour format are
  separate lookup fields, not hashed.
- The pinned xemu `gl/texture.c` is patched at configure time through four
  checked anchors; the submodule is unchanged. A texture is first made from the
  game's data. Each pack file is read and decoded once on a loader thread and
  becomes one GL texture, kept and shared; it takes the original's place only
  after an error-free upload. A missing file, a decoding failure, an unsupported
  format or a GL error keeps the original.
- The first build read the file again for every remade texture. In a manual
  session the game remade some mapped textures about 60 times a second (the
  cause was not traced; the key leaves out the palette), so the originals kept
  showing while files loaded and the pack looked missing. Pack textures are now
  shared and kept up to 1 GB when unused, so a remade texture gets its HD
  replacement at once.
- Alpha follows the game's own texture. PCSX2 pictures keep the PS2's alpha,
  on which 128 is opaque, and many of the pack's pictures of opaque surfaces
  carry alpha the Xbox reads (maximum 128 in 323 mapped files, 156–157 in 323
  more). Where the game's texture is fully opaque, the replacement's alpha is
  ignored (texture swizzle); elsewhere it is scaled so its highest value matches
  the game's. Before this, a grenade crate in the first mission rendered black
  and the second mission's pine crowns vanished; with the fix, a scripted
  second-mission capture shows the crowns again, close to the original.
- Pack files are found by bare name anywhere under
  `~/Library/Application Support/BLACK/Textures/replacement/`, also through a
  folder link to another volume. DDS BC1–BC3/BC7 upload compressed; PNG is
  decoded through ImageIO without premultiplication and gets a mip chain.
- A new unit test checks the key against reference values, map parsing, the
  shipped map (1161 entries, 1007 files), DDS/PNG decoding and name lookup in a
  PCSX2-style folder layout. **103 CTest checks**, **30 Python checks** and the
  native menu preview, including the new row in Russian, passed.
- The user's copy of the pack (1324 files, all 1007 mapped files present), in
  bounded, muted, scripted first-mission runs:
  - Off: no texture-pack activity in the log.
  - On: of 191 eligible textures, 111 were replaced and 80 had no map entry;
    no failures; 382 MB of HD textures resident after loading the level. The
    game's own 30.0 FPS was unchanged. The single level-load frame took 211 ms
    (181 ms with the option off).
  - On, with an empty folder: the log reports that replacement stays off and the
    level loads normally.
  - On, after the fix, 170 seconds with longer walking: 1,462 textures were
    replaced from 127 file reads, with no failures, 448 MB resident and the
    game at 30 FPS. The slowest frame (117 ms) came while no file was loading.
  - Manual: turning the option on in the settings panel while the game ran
    loaded the pack and remade the textures without a restart.
  All runs stopped at their time limit without a forced kill. Window captures
  from the same frame show HD concrete, wood and floor art from the pack where
  the original textures were.
- The old progress counters count texture creations, including repeated
  creations of the same content. They are not a percentage of unique textures
  covered by the map. A second-mission audit found **94 unique keys: 50 mapped,
  44 unmapped**, despite the progress log reporting 1,208 creations and 1,158
  misses. Of those 44 unmapped keys, 38 exactly match original top-level bytes
  on the disc but have no map entry; the other six are outside the inspector's
  serialized top-level inventory and remain unidentified. No observed mapped
  key was lost at lookup. Files existing in a PS2 pack do not establish a
  corresponding Xbox map entry.
- A read-only inspection of the disc found 218 unique eligible top levels in
  the second mission's serialized files, of which 112 have map entries. These
  are file inventory counts, not a claim that every texture was drawn. All
  **1,007 distinct mapped pack files** decoded and uploaded through the
  production upload function in an ANGLE/Metal probe without failures. This
  checks file decoding and GPU acceptance, not every replacement's appearance.
- HD Texture Size limits replacements to 1024, 2048 or 4096 pixels (default
  2048), applied on the loader thread and on live setting changes. The option
  and its tests were integrated from the separate development worktree; a
  single-level compressed texture cannot discard a top mip and is unchanged.
- `black.py run --texture-audit` writes unique keys, dimensions, format and
  matched file name to that run's `texture-audit.csv`, without pixels. The
  diagnostic is off by default. The bounded second-mission audit quit normally
  with code 0 before its limit; 103 CTest checks, GPU probes and 30 Python checks
  passed. Each pack file stays on the GPU once used, so a level can hold
  300–800 MB of replacements.
- Not checked: the grenade crate after the alpha fix, missions after the second,
  long sessions, GPU memory on 8 GB Macs, and every mapped texture by eye. The
  map's pairs were matched by portingpete. The opt-in `--texture-dump` captures
  original top-level textures in the run's ignored output directory; it is
  bounded and is not enabled in normal play. The pack is never included in the
  repository or in downloads.
- Four additional Xbox keys are in `black-hd-reimagined-extra.map`: alternate
  encodings of the Boxes01 atlas and Recon_Secret screen. Their decoded disc
  textures were compared with the already mapped originals and HD layouts;
  the latter HD screen contains Russian text. A first-aid label, including the
  red cross, was matched from a key observed in a longer fourth-mission run.
  A door marked 1212 and its latch were matched to the same layout in the pack.
  These matches still need observation as rendered objects in gameplay. The
  extra file is loaded beside the chosen map; an available
  entry in the main map takes precedence. The upstream map is unchanged.

## Fourth-mission fixed-camera comparison

The separately developed HD size limit was incorporated before these runs.
With the same starting camera, 2× render scale, SMAA and MetalFX, scripted
muted runs on ANGLE/Metal measured 30.0 FPS without HD, 30.0 FPS at 1024
(118 MiB resident), and 29.7 FPS at 2048 (410 MiB resident). The 3× render
scale without HD measured 20.9 FPS at the same camera. Each run measures
about 26 seconds after initialization and exits normally. The native OpenGL
backend was 17.2 FPS in the same scene without HD (`run-nzbvhudr`); a process
sample found substantial time in GL draw and vertex buffer calls. The user's
long session above used OpenGL, but none of these tests reproduces its later
location; that location still needs a matched comparison.

## Fourth-mission later scene: live A/B

In a manual ANGLE/Metal run, the user reached the later location and kept the
same camera position and direction for approximately 14–15 seconds per
setting at render scale 2. Frame counts from the state trace give 28.5 FPS
with HD off, 30.0 at 2048 and 28.4 at 1024. After live toggling reloaded the
currently used pack textures, residency was about 316 MiB at 2048 and 105 MiB
at 1024; the initial 839 MiB at 2048 also included earlier areas. These are
short sequential measurements, not evidence that HD increases FPS. The
original 15 FPS was not reproduced on Metal at this view. An audit logged
map hits for Boxes01, the first-aid label, and door 1212; it does not prove
that each was visible or visually correct. The user subsequently exited normally
(exit 0, no timeout).

## Fourth-mission long session

- The user session recorded 324 unique eligible keys, 202 with map entries.
  `Boxes01` was resolved through the additional map. An audit hit identifies
  a lookup, not proof that an object was visible or looked correct.
- Game frame reports declined from about 30 FPS to 12–16 FPS around a rise in
  replacement residency from 621 to 880 MiB. This is a correlation; the log
  does not separate scene complexity, rendering, CPU, or memory pressure.
- The session ended with SIGABRT, not a timeout. Invalid GPU command data
  preceded a PROJECT2D texture with dimension 0, and its generated shader used
  an undeclared `t2`. A checked build overlay now emits the 2D fallback already
  selected by the sampler logic. A generator regression and GPU compilation of
  the captured shader with that declaration pass; this does not establish the
  cause of the invalid command data or validate the exact gameplay scene.

## Open work

- Longer combat/death/retry stress, additional missions and a complete playthrough.
- Remaining guest/interrupt/scheduler races and reached unresolved targets.
- Extended physical aiming/scopes/calibration, other controllers, analog trigger
  bindings, USB/Bluetooth hotplug, all control presets and Flash page layouts.
- Audio quality across weapons/environments and physical output-device changes.
- Long startup/gameplay frames. Neither stable 60 FPS nor unlocked-FPS physics
  is claimed; gameplay uses the original fixed step paced near 30 Hz.
- Clean-machine hardware testing beyond this Mac, lower macOS deployment targets,
  notarization, Intel, Linux and physical Steam Deck.
- New recomp settings inserted into the game's own Options/Pause Options pages;
  the native overlay is the current settings interface.

Game files and private saves/logs/captures are excluded from Git and downloads.
Per-run diagnostics and detailed development evidence remain local under `out/`.
